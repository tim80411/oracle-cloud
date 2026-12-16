#!/usr/bin/env bash
# ──────────────────────────────────────────────
# restore-drill.sh — 在叢集外證明 etcd 備份還原得回來
# ──────────────────────────────────────────────
#
# 在管理員的電腦（不是 cp）上手動執行，用存在密碼管理員裡的 age 私鑰解密。這正是
# cp 全毀時要走的那條路，所以演練也只在叢集外做。要人提供私鑰，所以不排程。
#   1. 取得加密檔：本機檔案，或用 oci CLI（管理員憑證）下載 bucket 裡最新的一份
#   2. 比對 sha256（上傳時寫在物件 metadata 的 sha256，有的話）
#   3. age 解密 → zstd 解壓 → tar 解開到 0700 暫存目錄
#   4. sha256sum -c 檢查 SHA256SUMS；檔案數一致；必要的 PKI 與 manifests 都在
#   5. etcdutl snapshot status：revision 與 key 數必須等於 cp 備份當下記錄的值（meta.txt）
#   6. etcdutl snapshot restore 到暫存目錄，再檢查還原出來的資料庫
#   7. --deep：另外起一個暫時的 etcd（docker、沒有網路），數 /registry/ 底下的 key
#   8. 結束時刪掉所有明文（失敗時也刪）。只印數字與檔名，不印任何 key 的值
#
# 用法（macOS：先從密碼管理員複製私鑰；大括號裡先把剪貼簿送進管線，再立刻清空剪貼簿）：
#   { pbpaste; pbcopy </dev/null; } | restore-drill.sh --latest daily/
#   { pbpaste; pbcopy </dev/null; } | restore-drill.sh --file ./etcd-20270101T011500Z.tar.zst.age
#   restore-drill.sh --latest daily/    標準輸入是終端機時會提示貼上，輸入不顯示
#
# 私鑰只從標準輸入讀（AGE-SECRET-KEY-1… 那一行；其他行忽略）。不接受檔案路徑，
# 不放進命令列參數，也不寫到磁碟：只存在這個 shell 的變數裡，用管線交給 age。
#
# 選項：
#   --file PATH         使用本機已有的加密檔
#   --latest PREFIX     用 oci CLI 下載 PREFIX 底下最新的一份（daily/、weekly/、manual/<label>/）
#   --bucket NAME       bucket 名稱，預設 etcd-backups
#   --etcd-image IMAGE  覆寫 meta.txt 記錄的 etcd image（用 docker 執行 etcdutl 時）
#   --etcdutl PATH      改用本機的 etcdutl 執行檔，不用 docker
#   --deep              起一個暫時的 etcd 數 key（需要 docker）
#   --min-sealed-keys N --deep 時 sealed-secrets 金鑰至少要有幾把（預設 1）
#
# 退出碼：0 演練通過；1 演練失敗；2 參數錯誤

set -Eeuo pipefail
umask 077
export LC_ALL=C

IDENTITY_DATA=''
FILE=''
LATEST=''
BUCKET=etcd-backups
ETCD_IMAGE=''
ETCDUTL=''
DEEP=0
MIN_SEALED=1
TMP=''
CNAME=''

# 還原會改寫 members／cluster 這幾個 bucket，所以還原後的總 key 數可能和快照差幾個
readonly RESTORE_KEY_TOLERANCE=32
readonly RE_UINT='^[0-9]+$'
readonly RE_PREFIX='^(daily|weekly|manual)/([a-z0-9][a-z0-9._-]*/)?$'
# X25519 私鑰：AGE-SECRET-KEY-1 加 58 個 bech32 字元。post-quantum（AGE-SECRET-KEY-PQ-1…）
# 與 plugin 私鑰不會用在這些備份上
readonly RE_AGE_SECRET='^AGE-SECRET-KEY-1[02-9AC-HJ-NP-Z]{58}$'

log() { printf 'restore-drill: %s\n' "$*" >&2; }
fail() {
  log "FAIL: $*"
  exit 1
}
usage() { sed -n '2,/^set -Eeuo/{/^#/s/^# \{0,1\}//p;}' "$0"; }

cleanup() {
  local rc=$?
  trap - ERR
  set +eu
  IDENTITY_DATA=''
  if [[ -n $CNAME ]]; then docker rm -f "$CNAME" >/dev/null 2>&1; fi
  if [[ -n $TMP && -d $TMP ]]; then
    chmod -R u+w "$TMP" 2>/dev/null
    rm -rf -- "$TMP"
  fi
  if [[ $rc -eq 0 ]]; then
    log "PASS (decrypted files removed)"
  else
    log "drill did not pass (exit $rc); decrypted files removed"
  fi
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'log "command failed at line $LINENO: $BASH_COMMAND"; exit 1' ERR

need_cmds() {
  local c
  for c in "$@"; do command -v "$c" >/dev/null 2>&1 || fail "missing command: $c"; done
}

sha256_of() {
  local out
  out=$(sha256sum "$1")
  echo "${out%% *}"
}

# 私鑰只放在變數裡。交給其他程式一律用 printf（shell 內建，不會產生一個把私鑰
# 當參數的程序）接管線；不用 here-string，舊版 bash 會把 here-string 寫成暫存檔。
read_identity() {
  local raw=''
  if [[ -t 0 ]]; then
    log "paste the AGE-SECRET-KEY-1... line from your password manager and press Enter (input is hidden)"
    IFS= read -r -s raw || true
    printf '\n' >&2
  else
    raw=$(cat)
  fi
  IDENTITY_DATA=$(printf '%s\n' "$raw" | tr -d ' \t\r' | grep -E "$RE_AGE_SECRET" || true)
  raw=''
  if [[ -z $IDENTITY_DATA ]]; then
    log "ERROR: no AGE-SECRET-KEY-1... line on standard input. Copy the private key from your password manager, then: { pbpaste; pbcopy </dev/null; } | $0 ..."
    exit 2
  fi
}

json_uint() {
  local v
  v=$(printf '%s' "$1" | jq -er --arg f "$2" '.[$f]') || fail "etcdutl status has no field $2"
  [[ $v =~ $RE_UINT ]] || fail "etcdutl status field $2 is not an integer"
  echo "$v"
}

while [[ $# -gt 0 ]]; do
  case $1 in
    --identity)
      log "ERROR: --identity is not supported; the private key is read from standard input only (it never goes into a file or onto the command line)"
      exit 2
      ;;
    --file) FILE=${2-}; shift 2 || { usage >&2; exit 2; } ;;
    --latest) LATEST=${2-}; shift 2 || { usage >&2; exit 2; } ;;
    --bucket) BUCKET=${2-}; shift 2 || { usage >&2; exit 2; } ;;
    --etcd-image) ETCD_IMAGE=${2-}; shift 2 || { usage >&2; exit 2; } ;;
    --etcdutl) ETCDUTL=${2-}; shift 2 || { usage >&2; exit 2; } ;;
    --min-sealed-keys) MIN_SEALED=${2-}; shift 2 || { usage >&2; exit 2; } ;;
    --deep) DEEP=1; shift ;;
    -h | --help) usage; exit 0 ;;
    *) usage >&2; exit 2 ;;
  esac
done

if [[ -n $FILE && -n $LATEST ]] || [[ -z $FILE && -z $LATEST ]]; then
  log "ERROR: give exactly one of --file or --latest"
  exit 2
fi
if [[ -n $LATEST && ! $LATEST =~ $RE_PREFIX ]]; then log "ERROR: --latest must be daily/, weekly/ or manual/<label>/"; exit 2; fi
if [[ ! $MIN_SEALED =~ $RE_UINT ]]; then log "ERROR: --min-sealed-keys must be an integer"; exit 2; fi

need_cmds age age-keygen zstd tar sha256sum jq awk find grep tr
if [[ -n $LATEST ]]; then need_cmds oci; fi
if [[ -z $ETCDUTL || $DEEP == 1 ]]; then need_cmds docker; fi
if [[ -n $ETCDUTL && ! -x $ETCDUTL ]]; then fail "--etcdutl $ETCDUTL is not executable"; fi

# 先讀私鑰再下載：貼錯東西的話馬上知道，不用等下載完
read_identity
# 私鑰讀完之後，這個腳本的標準輸入一律換成 /dev/null：之後的 oci、docker、etcdutl
# 不管會不會讀標準輸入，都讀不到私鑰（標準輸入是管線時 read_identity 已讀到 EOF，
# 是終端機時則只讀了一行）。私鑰只經由下面的 printf 管線交給 age-keygen 與 age。
exec </dev/null
id_pub=$(printf '%s\n' "$IDENTITY_DATA" | age-keygen -y) || fail "age-keygen could not read the private key"
log "private key read from standard input; its public key: $(printf '%s' "$id_pub" | tr '\n' ' ')"

TMP=$(mktemp -d "${TMPDIR:-/tmp}/etcd-drill.XXXXXX")
TMP=$(cd "$TMP" && pwd -P)
P=$TMP/plain
mkdir "$P"

# ── 1–2. 取得加密檔並比對 sha256 ──────────────
expected_sha=''
if [[ -n $LATEST ]]; then
  name=$(oci os object list --bucket-name "$BUCKET" --prefix "$LATEST" --all --fields name,timeCreated </dev/null |
    jq -r '(.data // []) | sort_by(."time-created") | last | .name // empty')
  [[ -n $name ]] || fail "no objects under $BUCKET/$LATEST"
  log "downloading $name"
  oci os object get --bucket-name "$BUCKET" --name "$name" --file "$TMP/backup.age" </dev/null >/dev/null
  expected_sha=$(oci os object head --bucket-name "$BUCKET" --name "$name" </dev/null |
    jq -r 'to_entries[] | select(.key | ascii_downcase == "opc-meta-sha256") | .value' | head -n 1 || true)
  ENC=$TMP/backup.age
else
  [[ -f $FILE ]] || fail "no such file: $FILE"
  ENC=$FILE
fi
enc_sha=$(sha256_of "$ENC")
log "encrypted file: $(wc -c <"$ENC" | tr -d ' ') bytes, sha256 $enc_sha"
if [[ -n $expected_sha ]]; then
  [[ $expected_sha == "$enc_sha" ]] || fail "sha256 differs from the object metadata ($expected_sha)"
  log "sha256 matches the object metadata"
elif [[ -n $LATEST ]]; then
  log "warning: object has no sha256 metadata; relying on age authentication and SHA256SUMS"
fi

# ── 3. 解密 ───────────────────────────────────
# age 的格式自帶驗證：金鑰不對、檔案被截斷或改過，這一步都會失敗
printf '%s\n' "$IDENTITY_DATA" | age -d -i - "$ENC" | zstd -d -q -c | tar -x -f - -C "$P"
IDENTITY_DATA=''
log "decrypted and unpacked"

# ── 4. 檔案與雜湊 ─────────────────────────────
for f in SHA256SUMS meta.txt snapshot.db; do [[ -f $P/$f ]] || fail "bundle is missing $f"; done
(cd "$P" && sha256sum -c --quiet SHA256SUMS) || fail "SHA256SUMS check failed"
listed=$(wc -l <"$P/SHA256SUMS")
actual=$(cd "$P" && find . -type f ! -name SHA256SUMS | wc -l)
[[ $((listed)) -eq $((actual)) ]] || fail "SHA256SUMS lists $((listed)) files but the bundle has $((actual))"
for f in pki/ca.crt pki/ca.key pki/etcd/ca.crt pki/etcd/ca.key pki/front-proxy-ca.crt pki/front-proxy-ca.key \
  pki/sa.key pki/sa.pub manifests/etcd.yaml manifests/kube-apiserver.yaml; do
  [[ -f $P/$f ]] || fail "bundle is missing $f"
done
log "files: $((actual)) verified against SHA256SUMS; CA keys, service-account keys and manifests present"

meta() { awk -v k="$1" 'index($0, k "=") == 1 { print substr($0, length(k) + 2); exit }' "$P/meta.txt"; }
m_rev=$(meta snapshot_revision)
m_keys=$(meta snapshot_total_keys)
m_sha=$(meta snapshot_sha256)
[[ $m_rev =~ $RE_UINT && $m_keys =~ $RE_UINT ]] || fail "meta.txt has no snapshot revision or key count"
[[ $(sha256_of "$P/snapshot.db") == "$m_sha" ]] || fail "snapshot.db sha256 differs from meta.txt"
log "backup: created=$(meta created_utc) kind=$(meta kind) label=$(meta label) kubeadm=$(meta kubeadm_version) etcd_image=$(meta etcd_image)"

# ── 5–6. etcdutl ──────────────────────────────
image=${ETCD_IMAGE:-$(meta etcd_image)}
if [[ -z $ETCDUTL && ( -z $image || $image == unknown ) ]]; then fail "no etcd image in meta.txt; pass --etcd-image"; fi
etcdutl_run() {
  if [[ -n $ETCDUTL ]]; then
    "$ETCDUTL" "$@" </dev/null
  else
    docker run --rm --network none --user "$(id -u):$(id -g)" -v "$TMP:$TMP" --entrypoint etcdutl "$image" "$@" </dev/null
  fi
}

status=$(etcdutl_run snapshot status "$P/snapshot.db" --write-out=json)
s_rev=$(json_uint "$status" revision)
s_keys=$(json_uint "$status" totalKey)
[[ $s_rev -eq $m_rev ]] || fail "snapshot revision $s_rev differs from the value recorded at backup time ($m_rev)"
[[ $s_keys -eq $m_keys ]] || fail "snapshot key count $s_keys differs from the value recorded at backup time ($m_keys)"
log "snapshot status: revision=$s_rev keys=$s_keys (matches the backup host)"

etcdutl_run snapshot restore "$P/snapshot.db" --data-dir "$TMP/restore" --name drill \
  --initial-cluster drill=http://127.0.0.1:2380 \
  --initial-advertise-peer-urls http://127.0.0.1:2380 \
  --initial-cluster-token etcd-restore-drill >&2
[[ -f $TMP/restore/member/snap/db ]] || fail "etcdutl restore did not produce member/snap/db"
r_status=$(etcdutl_run snapshot status "$TMP/restore/member/snap/db" --write-out=json)
r_rev=$(json_uint "$r_status" revision)
r_keys=$(json_uint "$r_status" totalKey)
[[ $r_rev -eq $s_rev ]] || fail "restored revision $r_rev differs from the snapshot ($s_rev)"
[[ $r_keys -gt 0 && $((r_keys + RESTORE_KEY_TOLERANCE)) -ge $s_keys ]] || fail "restored database has $r_keys keys, snapshot has $s_keys"
log "restore: revision=$r_rev keys=$r_keys"

# ── 7. --deep：真的起一個 etcd 數 key ──────────
if [[ $DEEP == 1 ]]; then
  CNAME=etcd-restore-drill-$$
  docker run -d --name "$CNAME" --network none --user "$(id -u):$(id -g)" -v "$TMP:$TMP" \
    --entrypoint etcd "$image" \
    --name drill --data-dir "$TMP/restore" \
    --listen-client-urls http://127.0.0.1:2379 --advertise-client-urls http://127.0.0.1:2379 \
    --listen-peer-urls http://127.0.0.1:2380 --initial-advertise-peer-urls http://127.0.0.1:2380 \
    --initial-cluster drill=http://127.0.0.1:2380 >/dev/null
  healthy=0
  for _ in $(seq 1 30); do
    if docker exec "$CNAME" etcdctl --endpoints=http://127.0.0.1:2379 endpoint health >/dev/null 2>&1; then
      healthy=1
      break
    fi
    sleep 1
  done
  if [[ $healthy != 1 ]]; then
    docker logs --tail 20 "$CNAME" >&2 || true
    fail "temporary etcd did not become healthy"
  fi
  count_prefix() {
    docker exec "$CNAME" etcdctl --endpoints=http://127.0.0.1:2379 get "$1" --prefix --count-only --write-out=fields </dev/null |
      awk -F ' : ' '$1 == "\"Count\"" && $2 ~ /^[0-9]+$/ { print $2; found = 1 } END { exit !found }'
  }
  total=$(count_prefix /registry/)
  namespaces=$(count_prefix /registry/namespaces/)
  sealed=$(count_prefix /registry/secrets/kube-system/sealed-secrets-key)
  log "deep: /registry keys=$total namespaces=$namespaces sealed-secrets keys=$sealed"
  [[ $total -gt 0 && $namespaces -gt 0 ]] || fail "restored etcd has no Kubernetes objects"
  [[ $sealed -ge $MIN_SEALED ]] || fail "expected at least $MIN_SEALED sealed-secrets keys, found $sealed"
fi
