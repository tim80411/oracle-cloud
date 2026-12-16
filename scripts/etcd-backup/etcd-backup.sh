#!/usr/bin/env bash
# ──────────────────────────────────────────────
# etcd-backup.sh — etcd 快照備份：加密後上傳到「只能新增物件」的 bucket
# ──────────────────────────────────────────────
#
# 在 control plane 主機上以 root 執行，平常由 etcd-backup.timer 每天 01:15 UTC 觸發。
# 一次執行依序做這些事：
#   1. 用「執行中的 etcd 容器」裡的 etcdctl 拍快照（crictl exec，不經過 API server，
#      所以 API server 掛掉時也能備份；升級後 etcdctl 版本自動跟著換）
#   2. 用同一個容器裡的 etcdutl 檢查快照（bbolt 完整性、revision、key 數、大小）
#   3. 把快照、/etc/kubernetes/pki、/etc/kubernetes/manifests、kubeadm 與 kubelet
#      設定、版本資訊（meta.txt）和雜湊清單（SHA256SUMS）打包成 tar
#   4. tar | zstd | age，加密給 recipients.txt 裡的公鑰。主機上只有公鑰，解不開自己的備份
#   5. 用只能新增物件的憑證上傳：daily/，週日另存一份 weekly/，手動標籤存 manual/<label>/
#   6. 寫 node-exporter textfile 指標，清掉所有暫存檔（失敗時也清）
#
# 用法：
#   etcd-backup.sh                      例行備份（daily/，週日加 weekly/）
#   etcd-backup.sh --label <label>      手動備份到 manual/<label>/（例如升級前）
#   etcd-backup.sh --check-config       只檢查設定檔，不拍快照、不連網
#   etcd-backup.sh --selftest           上傳權限測試（套用 terraform 後、啟用 timer 前跑一次）
#   etcd-backup.sh --refresh-metrics    只重寫指標檔（install.sh 會呼叫）
#
# 設定檔（擁有者必須是 root，見 docs/guides/etcd-backup-restore.md）：
#   /etc/etcd-backup/s3.env           S3_ENDPOINT、S3_REGION、S3_BUCKET、
#                                     S3_ACCESS_KEY_ID、S3_SECRET_ACCESS_KEY；權限 0600
#   /etc/etcd-backup/recipients.txt   age X25519 公鑰（age1…），平常一把；多把時一行一把，# 開頭是註解
#
# 退出碼：0 成功；2 參數錯誤；3 設定或前置條件；4 拍快照；5 快照檢查；
#         6 打包或加密；7 上傳（--selftest：有檢查失敗）；
#         75 暫時性，稍後重跑：已有另一個備份在執行，或 --selftest 無法判定
#            （憑證還沒全面生效，請求在權限檢查之前就被擋下）
#
# ETCD_BACKUP_* 環境變數可以改路徑與門檻，給測試用；systemd unit 不設定它們。

set -Eeuo pipefail
umask 077
export LC_ALL=C

readonly FORMAT_VERSION=1

CONFIG_DIR=${ETCD_BACKUP_CONFIG_DIR:-/etc/etcd-backup}
STATE_DIR=${ETCD_BACKUP_STATE_DIR:-/var/lib/etcd-backup}
WORK_ROOT=${ETCD_BACKUP_WORK_ROOT:-$STATE_DIR/work}
TEXTFILE_DIR=${ETCD_BACKUP_TEXTFILE_DIR:-/var/lib/node_exporter/textfile_collector}
ETCD_DATA_DIR=${ETCD_BACKUP_ETCD_DATA_DIR:-/var/lib/etcd}
K8S_DIR=${ETCD_BACKUP_K8S_DIR:-/etc/kubernetes}
KUBELET_DIR=${ETCD_BACKUP_KUBELET_DIR:-/var/lib/kubelet}
DEFAULT_KUBELET_FILE=${ETCD_BACKUP_DEFAULT_KUBELET_FILE:-/etc/default/kubelet}
LOCK_FILE=${ETCD_BACKUP_LOCK_FILE:-/run/etcd-backup.lock}
CRI_ENDPOINT=${ETCD_BACKUP_CRI_ENDPOINT:-unix:///run/containerd/containerd.sock}
MIN_SNAPSHOT_BYTES=${ETCD_BACKUP_MIN_SNAPSHOT_BYTES:-5000000}
MIN_SNAPSHOT_KEYS=${ETCD_BACKUP_MIN_SNAPSHOT_KEYS:-100}

S3_ENV_FILE=$CONFIG_DIR/s3.env
RECIPIENTS_FILE=$CONFIG_DIR/recipients.txt
STATE_FILE=$STATE_DIR/state
METRICS_FILE=$TEXTFILE_DIR/etcd_backup.prom
# etcd 容器只對這個 hostPath 有寫入權，所以快照先落在這裡，拍完立刻搬走。
# 容器內外的路徑相同（kubeadm 的 etcd.yaml 把 /var/lib/etcd 掛到 /var/lib/etcd）。
ETCD_TMP=$ETCD_DATA_DIR/.etcd-backup-tmp
# 容器內 etcd client 憑證的路徑（kubeadm 預設，掛載自主機同一路徑）
readonly C_PKI=/etc/kubernetes/pki/etcd

# 正規表示式放在變數裡，bash 3.2 與 5.x 的解讀才會一致
readonly RE_AGE_X25519='^age1[02-9ac-hj-np-z]{58}$'
readonly RE_COMMENT='^[[:space:]]*#'
readonly RE_KV='^[[:space:]]*(export[[:space:]]+)?([A-Z0-9_]+)=(.*)$'
readonly RE_DQ='^"(.*)"$'
readonly RE_SQ="^'(.*)'\$"
readonly RE_LABEL='^[a-z0-9][a-z0-9._-]{0,62}$'
readonly RE_UINT='^[0-9]+$'
# https://<host>[:port]；http 只允許 loopback（本機測試用）
readonly RE_ENDPOINT='^(https://[A-Za-z0-9.-]+|http://(127\.0\.0\.1|localhost))(:[0-9]{1,5})?$'
readonly RE_REGION='^[a-z0-9-]{3,64}$'
readonly RE_BUCKET='^[A-Za-z0-9._-]{1,255}$'
readonly RE_ACCESS_KEY='^[A-Za-z0-9]{16,128}$'
readonly RE_SECRET_KEY='^[A-Za-z0-9+/=]{16,128}$'

readonly STATE_KEYS="installed_timestamp last_attempt_timestamp last_exit_code last_success_timestamp last_snapshot_size_bytes last_upload_size_bytes last_snapshot_revision last_snapshot_keys"

MODE=backup
LABEL=
STEP=init
STEP_CODE=1
RECORD_ATTEMPT=0
HAVE_LOCK=0
WORK=
RECIPIENT_COUNT=0
HTTP_CODE=000

# ──────────────────────────────────────────────
# 共用小工具
# ──────────────────────────────────────────────

log() { printf 'etcd-backup: %s\n' "$*" >&2; }

die() {
  local code=$1
  shift
  log "ERROR: $*"
  exit "$code"
}

usage() {
  sed -n '2,/^set -Eeuo/{/^#/s/^# \{0,1\}//p;}' "$0"
}

step() {
  STEP=$1
  STEP_CODE=$2
  log "step: $STEP"
}

file_size() {
  local s
  s=$(wc -c <"$1")
  echo $((s))
}

sha256_of() {
  local out
  out=$(sha256sum "$1")
  echo "${out%% *}"
}

md5_b64_of() {
  openssl dgst -md5 -binary "$1" | openssl base64 -A
}

need_cmds() {
  local c
  for c in "$@"; do
    command -v "$c" >/dev/null 2>&1 || die 3 "missing command: $c"
  done
}

require_root() {
  if [[ $(id -u) -ne 0 && ${ETCD_BACKUP_ALLOW_NON_ROOT:-} != 1 ]]; then
    die 3 "must run as root"
  fi
}

# 擁有者必須是執行者本人，而且 group/others 沒有讀寫權
check_private_file() {
  local f=$1
  [[ -f $f && ! -L $f ]] || die 3 "$f is missing or not a regular file"
  [[ -O $f ]] || die 3 "$f must be owned by uid $(id -u)"
  if [[ -n $(find "$f" -prune \( -perm -0040 -o -perm -0020 -o -perm -0004 -o -perm -0002 \) -print) ]]; then
    die 3 "$f must not be accessible by group or others (chmod 600)"
  fi
}

# 擁有者必須是執行者本人，而且 group/others 不能寫
check_owned_not_writable() {
  local p=$1
  [[ -e $p && ! -L $p ]] || die 3 "$p is missing"
  [[ -O $p ]] || die 3 "$p must be owned by uid $(id -u)"
  if [[ -n $(find "$p" -prune \( -perm -0020 -o -perm -0002 \) -print) ]]; then
    die 3 "$p must not be writable by group or others"
  fi
}

# ──────────────────────────────────────────────
# 狀態檔與 node-exporter 指標
# ──────────────────────────────────────────────
#
# 狀態檔只存整數（key=value），讓失敗的那一次也能保留「上一次成功」的數字。

state_load() {
  local k v line
  for k in $STATE_KEYS; do printf -v "S_$k" '%s' ''; done
  [[ -f $STATE_FILE ]] || return 0
  while IFS= read -r line || [[ -n $line ]]; do
    if [[ $line =~ ^([a-z_]+)=([0-9]+)$ ]]; then
      k=${BASH_REMATCH[1]}
      v=${BASH_REMATCH[2]}
      case " $STATE_KEYS " in
        *" $k "*) printf -v "S_$k" '%s' "$v" ;;
      esac
    fi
  done <"$STATE_FILE"
}

state_save() {
  local k name tmp
  install -d -m 0700 "$STATE_DIR"
  tmp=$(mktemp "$STATE_DIR/.state.XXXXXX")
  for k in $STATE_KEYS; do
    name=S_$k
    if [[ -n ${!name} ]]; then printf '%s=%s\n' "$k" "${!name}"; fi
  done >"$tmp"
  mv -f "$tmp" "$STATE_FILE"
}

metric() {
  # metric <name> <help> <value>；值是空的就不輸出（例如還沒成功過）
  if [[ -n $3 ]]; then
    printf '# HELP %s %s\n# TYPE %s gauge\n%s %s\n' "$1" "$2" "$1" "$1" "$3"
  fi
}

write_metrics() {
  local tmp
  if [[ ! -d $TEXTFILE_DIR ]]; then
    log "warning: $TEXTFILE_DIR does not exist; metrics not written"
    return 0
  fi
  # 暫存檔名不以 .prom 結尾，node-exporter 不會讀到寫一半的檔案
  tmp=$(mktemp "$TEXTFILE_DIR/.etcd_backup.XXXXXX")
  {
    metric etcd_backup_installed_timestamp_seconds "Unix time the etcd backup was installed on this host." "$S_installed_timestamp"
    metric etcd_backup_last_attempt_timestamp_seconds "Unix time the last etcd backup run finished." "$S_last_attempt_timestamp"
    metric etcd_backup_last_exit_code "Exit code of the last etcd backup run (0 = success)." "$S_last_exit_code"
    metric etcd_backup_last_success_timestamp_seconds "Unix time of the last successful etcd backup." "$S_last_success_timestamp"
    metric etcd_backup_last_snapshot_size_bytes "Size of the etcd snapshot in the last successful backup." "$S_last_snapshot_size_bytes"
    metric etcd_backup_last_upload_size_bytes "Size of the encrypted object uploaded by the last successful backup." "$S_last_upload_size_bytes"
    metric etcd_backup_last_snapshot_revision "etcd revision of the snapshot in the last successful backup." "$S_last_snapshot_revision"
    metric etcd_backup_last_snapshot_keys "Total keys (etcdutl snapshot status) in the last successful backup." "$S_last_snapshot_keys"
  } >"$tmp"
  # node-exporter 以 uid 65534 執行，要讓它讀得到
  chmod 0644 "$tmp"
  mv -f "$tmp" "$METRICS_FILE"
}

# ──────────────────────────────────────────────
# 結束處理：清暫存檔、記錄這一次的結果
# ──────────────────────────────────────────────

cleanup_tmp() {
  if [[ -n $WORK && -d $WORK ]]; then rm -rf -- "$WORK"; fi
  if [[ $HAVE_LOCK == 1 && -d $ETCD_TMP ]]; then rm -rf -- "$ETCD_TMP"; fi
}

on_err() {
  log "command failed (exit $1) at line $2: $BASH_COMMAND"
  exit "$STEP_CODE"
}

on_exit() {
  local rc=$?
  trap - ERR
  set +eu
  cleanup_tmp
  if [[ $RECORD_ATTEMPT == 1 ]]; then
    S_last_attempt_timestamp=$(date -u +%s)
    S_last_exit_code=$rc
    state_save
    write_metrics
    if [[ $rc -ne 0 ]]; then log "FAILED with exit code $rc during step: $STEP"; fi
  fi
  exit "$rc"
}

trap 'on_err $? $LINENO' ERR
trap on_exit EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

acquire_lock() {
  exec 9>>"$LOCK_FILE"
  if ! flock -n 9; then
    log "another etcd-backup run holds $LOCK_FILE; exiting"
    exit 75
  fi
  HAVE_LOCK=1
}

make_workdir() {
  install -d -m 0700 "$STATE_DIR"
  install -d -m 0700 "$WORK_ROOT"
  check_owned_not_writable "$STATE_DIR"
  check_owned_not_writable "$WORK_ROOT"
  # 上一次如果被 SIGKILL 或斷電，暫存檔會留下來；持有鎖的時候清掉是安全的
  rm -rf -- "$WORK_ROOT"/run.* "$ETCD_TMP"
  WORK=$(mktemp -d "$WORK_ROOT/run.XXXXXX")
}

# ──────────────────────────────────────────────
# 設定檔
# ──────────────────────────────────────────────

load_config() {
  local line key val n=0
  check_owned_not_writable "$CONFIG_DIR"
  check_private_file "$S3_ENV_FILE"
  S3_ENDPOINT='' S3_REGION='' S3_BUCKET='' S3_ACCESS_KEY_ID='' S3_SECRET_ACCESS_KEY=''
  while IFS= read -r line || [[ -n $line ]]; do
    n=$((n + 1))
    line=${line%$'\r'}
    if [[ -z ${line//[[:space:]]/} || $line =~ $RE_COMMENT ]]; then continue; fi
    # 錯誤訊息只報行號和 key 名稱，不印值（值可能是密鑰）
    [[ $line =~ $RE_KV ]] || die 3 "$S3_ENV_FILE line $n: expected KEY=VALUE"
    key=${BASH_REMATCH[2]}
    val=${BASH_REMATCH[3]}
    if [[ $val =~ $RE_DQ || $val =~ $RE_SQ ]]; then val=${BASH_REMATCH[1]}; fi
    case $key in
      S3_ENDPOINT | S3_REGION | S3_BUCKET | S3_ACCESS_KEY_ID | S3_SECRET_ACCESS_KEY)
        printf -v "$key" '%s' "$val"
        ;;
      *) die 3 "$S3_ENV_FILE line $n: unknown key $key" ;;
    esac
  done <"$S3_ENV_FILE"
  S3_ENDPOINT=${S3_ENDPOINT%/}
  # 這些格式檢查同時保證值裡沒有引號、反斜線或換行，可以安全地寫進 curl 設定
  [[ $S3_ENDPOINT =~ $RE_ENDPOINT ]] || die 3 "S3_ENDPOINT must look like https://<namespace>.compat.objectstorage.<region>.oraclecloud.com"
  [[ $S3_REGION =~ $RE_REGION ]] || die 3 "S3_REGION is missing or malformed"
  [[ $S3_BUCKET =~ $RE_BUCKET ]] || die 3 "S3_BUCKET is missing or malformed"
  [[ $S3_ACCESS_KEY_ID =~ $RE_ACCESS_KEY ]] || die 3 "S3_ACCESS_KEY_ID is missing or malformed"
  [[ $S3_SECRET_ACCESS_KEY =~ $RE_SECRET_KEY ]] || die 3 "S3_SECRET_ACCESS_KEY is missing or malformed"
}

# 只接受傳統 X25519 公鑰（age1 開頭、共 62 字元）：主機上 apt 版的 age（1.1.1）不支援
# post-quantum 金鑰（age1pq1…，用 age-keygen -pq 產生的）。平常用一把公鑰就好，
# 多把時一行一把，任何一把的私鑰都能解密。
# 有任何一行看不懂就整個失敗，不會「略過壞行、少加密給一把」。
check_recipients() {
  local line n=0
  RECIPIENT_COUNT=0
  [[ -f $RECIPIENTS_FILE ]] || die 3 "missing $RECIPIENTS_FILE; refusing to continue (backups are never uploaded unencrypted)"
  check_owned_not_writable "$RECIPIENTS_FILE"
  while IFS= read -r line || [[ -n $line ]]; do
    n=$((n + 1))
    line=${line%$'\r'}
    if [[ -z ${line//[[:space:]]/} || $line =~ $RE_COMMENT ]]; then continue; fi
    if [[ $line == age1pq1* ]]; then
      die 3 "$RECIPIENTS_FILE line $n is a post-quantum recipient (age1pq1...); the age on this host cannot encrypt to it. Generate the key with plain age-keygen (without -pq)"
    fi
    [[ $line =~ $RE_AGE_X25519 ]] || die 3 "$RECIPIENTS_FILE line $n is not an age X25519 public key (age1..., 62 characters)"
    RECIPIENT_COUNT=$((RECIPIENT_COUNT + 1))
  done <"$RECIPIENTS_FILE"
  [[ $RECIPIENT_COUNT -gt 0 ]] || die 3 "$RECIPIENTS_FILE has no recipients; refusing to continue (backups are never uploaded unencrypted)"
}

check_numeric_settings() {
  [[ $MIN_SNAPSHOT_BYTES =~ $RE_UINT ]] || die 3 "ETCD_BACKUP_MIN_SNAPSHOT_BYTES must be an integer"
  [[ $MIN_SNAPSHOT_KEYS =~ $RE_UINT ]] || die 3 "ETCD_BACKUP_MIN_SNAPSHOT_KEYS must be an integer"
}

# 上傳前的最後一道關：檔案必須是 age 格式，而且每把公鑰都有一個 X25519 stanza
verify_age_file() {
  local f=$1 first='' stanzas
  IFS= read -r first <"$f" || true
  [[ $first == "age-encryption.org/v1" ]] || die 6 "$(basename "$f") does not start with the age header; refusing to upload"
  stanzas=$(sed -n -e '/^---/q' -e '/^-> X25519 /p' "$f" | wc -l)
  stanzas=$((stanzas))
  [[ $stanzas -eq $RECIPIENT_COUNT ]] || die 6 "age header has $stanzas X25519 recipients, expected $RECIPIENT_COUNT; refusing to upload"
}

# ──────────────────────────────────────────────
# S3 相容 API（curl --aws-sigv4）
# ──────────────────────────────────────────────
#
# 憑證只經過標準輸入餵給 `curl --config -`，不會出現在程序列表（argv）裡。
# `-q` 必須是第一個參數：不讀 root 的 ~/.curlrc。

curl_credentials() {
  printf 'user = "%s:%s"\naws-sigv4 = "aws:amz:%s:s3"\n' \
    "$S3_ACCESS_KEY_ID" "$S3_SECRET_ACCESS_KEY" "$S3_REGION"
}

# s3_call METHOD PATH [curl 參數...]：印出 HTTP 狀態碼（連線失敗時是 000）
# PATH 接在 bucket 後面，例如 /daily/etcd-….age 或 ?list-type=2
s3_call() {
  local method=$1 path=$2 code
  shift 2
  : >"$WORK/resp.body"
  : >"$WORK/resp.headers"
  if [[ $method == HEAD ]]; then set -- --head "$@"; else set -- --request "$method" "$@"; fi
  if ! code=$(curl_credentials | curl -q --config - \
    --silent --show-error \
    --connect-timeout 20 --max-time 900 --retry 2 --retry-delay 10 \
    --url "${S3_ENDPOINT}/${S3_BUCKET}${path}" \
    --output "$WORK/resp.body" --dump-header "$WORK/resp.headers" \
    --write-out '%{http_code}' "$@"); then
    code=000
  fi
  printf '%s' "${code:-000}"
}

resp_header() {
  # resp_header <name>：取最後一個同名回應標頭（跳過 100 Continue 那段）
  awk -v n="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')" '
    { line = $0; sub(/\r$/, "", line) }
    tolower(substr(line, 1, length(n) + 1)) == n ":" { v = substr(line, length(n) + 2); sub(/^[ \t]+/, "", v) }
    END { if (v != "") print v }
  ' "$WORK/resp.headers"
}

resp_error_code() {
  awk 'match($0, /<Code>[^<]*<\/Code>/) { print substr($0, RSTART + 6, RLENGTH - 13); exit }' "$WORK/resp.body"
}

# 身分驗證錯誤：伺服器還沒認出這把憑證，請求在權限檢查之前就被擋下。新建立的
# Customer Secret Key 大約要 3–5 分鐘才會全面生效，這段期間會間歇出現
# SignatureDoesNotMatch。這類回應證明不了「權限拒絕」。
readonly RE_AUTH_ERROR='^(SignatureDoesNotMatch|InvalidAccessKeyId|AuthorizationHeaderMalformed|RequestTimeTooSkewed|MissingSecurityHeader|InvalidSecurity|InvalidToken|ExpiredToken|NotAuthenticated)$'

# classify_denial HTTP_CODE ERROR_CODE：一個「應該被拒絕」的請求，回應算哪一種
#   allowed       被允許了（2xx）：權限太大
#   denied        權限檢查確實拒絕了
#   inconclusive  請求沒走到權限檢查，或看不出來
# 規則：
#   - 2xx                                 → allowed
#   - 身分驗證錯誤碼、401                  → inconclusive
#   - 404（有無錯誤碼都算；HEAD 沒有 body）→ denied。OCI 對沒有權限的請求回
#     404 NoSuchBucket，不透露 bucket 存不存在；同一個 bucket 剛剛才建立物件成功，
#     所以這裡的 404 只可能是權限拒絕
#   - 其他 4xx 帶有非身分驗證的錯誤碼（例如 403 AccessDenied）→ denied
#   - 其他 4xx 沒有錯誤碼（例如 HEAD 的 403：分不出是簽章失敗還是拒絕）→ inconclusive
#   - 000（連不上）、3xx、5xx             → inconclusive
classify_denial() {
  local code=$1 err=$2
  if [[ $code =~ ^2[0-9][0-9]$ ]]; then echo allowed; return; fi
  if [[ $code == 401 || ( -n $err && $err =~ $RE_AUTH_ERROR ) ]]; then echo inconclusive; return; fi
  if [[ $code == 404 ]]; then echo denied; return; fi
  if [[ $code =~ ^4[0-9][0-9]$ && -n $err ]]; then echo denied; return; fi
  echo inconclusive
}

# s3_put KEY FILE MD5_B64 SHA256_HEX：設定 HTTP_CODE
# Content-MD5 讓伺服器端驗證收到的位元組；x-amz-content-sha256 放真實雜湊並納入簽章；
# x-amz-meta-sha256 讓叢集外的演練可以比對下載下來的檔案。
s3_put() {
  local key=$1 file=$2 md5=$3 sha=$4
  verify_age_file "$file"
  HTTP_CODE=$(s3_call PUT "/$key" \
    --upload-file "$file" \
    --header "Content-Type: application/octet-stream" \
    --header "Content-MD5: $md5" \
    --header "x-amz-content-sha256: $sha" \
    --header "x-amz-meta-sha256: $sha")
}

# 上傳一個物件並確認成功。憑證沒有讀取權限，所以「成功」的證據是：
#   (1) HTTP 200；(2) 伺服器已用 Content-MD5 驗過內容（不符會回 400）；
#   (3) 回應若帶 opc-content-md5，必須跟本機算的一樣。
# 叢集外的還原演練（restore-drill.sh）再用管理員憑證下載、比對 sha256、解密，是最終證明。
upload_object() {
  local key=$1 file=$2 md5=$3 sha=$4 got_md5 etag req_id
  log "uploading $key ($(file_size "$file") bytes)"
  s3_put "$key" "$file" "$md5" "$sha"
  if [[ $HTTP_CODE != 200 ]]; then
    die 7 "upload of $key failed: HTTP $HTTP_CODE $(resp_error_code)"
  fi
  got_md5=$(resp_header opc-content-md5)
  if [[ -n $got_md5 && $got_md5 != "$md5" ]]; then
    die 7 "upload of $key: server reported Content-MD5 $got_md5, expected $md5"
  fi
  etag=$(resp_header etag)
  req_id=$(resp_header opc-request-id)
  [[ -n $req_id ]] || req_id=$(resp_header x-amz-request-id)
  log "uploaded $key (HTTP 200, etag=${etag:-none}, request-id=${req_id:-none})"
}

# ──────────────────────────────────────────────
# etcd 快照
# ──────────────────────────────────────────────

crictl_cmd() {
  crictl --config "$WORK/crictl.yaml" --runtime-endpoint "$CRI_ENDPOINT" --image-endpoint "$CRI_ENDPOINT" "$@"
}

write_crictl_config() {
  # 明確指定 endpoint，crictl 就不會去猜、也不會在 stderr 印一堆 warning
  printf 'runtime-endpoint: %s\nimage-endpoint: %s\ntimeout: 30\n' "$CRI_ENDPOINT" "$CRI_ENDPOINT" >"$WORK/crictl.yaml"
}

check_free_space() {
  local db=$ETCD_DATA_DIR/member/snap/db db_kb=0 need_kb avail_kb p
  if [[ -f $db ]]; then db_kb=$(($(file_size "$db") / 1024)); fi
  # 快照（約等於 db 大小）先落在 etcd 的磁碟，再搬到工作目錄並產生加密檔；
  # 留三倍加 256 MiB，避免備份把 etcd 所在的磁碟寫滿
  need_kb=$((db_kb * 3 + 262144))
  for p in "$ETCD_DATA_DIR" "$WORK_ROOT"; do
    avail_kb=$(df -Pk "$p" | awk 'NR == 2 { print $4 }')
    [[ $avail_kb =~ $RE_UINT ]] || die 3 "cannot read free space of $p"
    [[ $avail_kb -ge $need_kb ]] || die 3 "not enough free space on $p: ${avail_kb} KiB available, ${need_kb} KiB needed"
  done
}

find_etcd_container() {
  local ids count
  ids=$(crictl_cmd ps --quiet --state running --name '^etcd$' --label io.kubernetes.pod.namespace=kube-system)
  count=$(printf '%s\n' "$ids" | grep -c . || true)
  [[ $count -eq 1 ]] || die 4 "expected exactly one running etcd container in kube-system, found $count"
  ETCD_CID=$ids
}

take_snapshot() {
  install -d -m 0700 "$ETCD_TMP"
  crictl_cmd exec --sync --timeout 600 "$ETCD_CID" etcdctl \
    --endpoints=https://127.0.0.1:2379 \
    --cacert="$C_PKI/ca.crt" \
    --cert="$C_PKI/healthcheck-client.crt" \
    --key="$C_PKI/healthcheck-client.key" \
    snapshot save "$ETCD_TMP/snapshot.db" >&2 ||
    die 4 "etcdctl snapshot save failed"
  [[ -f $ETCD_TMP/snapshot.db ]] || die 4 "snapshot not found at $ETCD_TMP/snapshot.db on the host (is $ETCD_DATA_DIR mounted at the same path in the etcd container?)"
}

json_uint() {
  # json_uint <json> <field>：取出非負整數欄位，取不到就失敗
  local v
  v=$(printf '%s' "$1" | jq -er --arg f "$2" '.[$f]') || die 5 "etcdutl status has no field $2"
  [[ $v =~ $RE_UINT ]] || die 5 "etcdutl status field $2 is not an integer"
  echo "$v"
}

check_snapshot() {
  local status
  # etcdutl 會先跑 bbolt 的完整性檢查，檔案壞掉會直接失敗
  status=$(crictl_cmd exec --sync --timeout 300 "$ETCD_CID" etcdutl snapshot status "$ETCD_TMP/snapshot.db" --write-out=json) ||
    die 5 "etcdutl snapshot status failed"
  SNAP_REVISION=$(json_uint "$status" revision)
  SNAP_KEYS=$(json_uint "$status" totalKey)
  SNAP_TOTAL_SIZE=$(json_uint "$status" totalSize)
  SNAP_HASH=$(json_uint "$status" hash)
  SNAP_BYTES=$(file_size "$ETCD_TMP/snapshot.db")
  log "snapshot: revision=$SNAP_REVISION keys=$SNAP_KEYS size=$SNAP_BYTES"
  [[ $SNAP_REVISION -gt 0 ]] || die 5 "snapshot revision is 0"
  [[ $SNAP_BYTES -ge $MIN_SNAPSHOT_BYTES ]] || die 5 "snapshot is too small: $SNAP_BYTES bytes < $MIN_SNAPSHOT_BYTES"
  [[ $SNAP_KEYS -ge $MIN_SNAPSHOT_KEYS ]] || die 5 "snapshot has too few keys: $SNAP_KEYS < $MIN_SNAPSHOT_KEYS"
}

# ──────────────────────────────────────────────
# 打包與加密
# ──────────────────────────────────────────────

gather_bundle() {
  local b=$WORK/bundle f etcd_image kubeadm_cfg=included
  mkdir -m 0700 "$b" "$b/kubelet"
  mv "$ETCD_TMP/snapshot.db" "$b/snapshot.db"
  rm -rf -- "$ETCD_TMP"
  SNAP_SHA256=$(sha256_of "$b/snapshot.db")

  # CA 私鑰在這裡：沿用同一組 CA，worker 與既有的 kubeconfig 都不用重做
  cp -pR "$K8S_DIR/pki" "$b/pki"
  cp -pR "$K8S_DIR/manifests" "$b/manifests"
  for f in config.yaml kubeadm-flags.env; do
    if [[ -f $KUBELET_DIR/$f ]]; then cp -p "$KUBELET_DIR/$f" "$b/kubelet/$f"; fi
  done
  if [[ -f $DEFAULT_KUBELET_FILE ]]; then cp -p "$DEFAULT_KUBELET_FILE" "$b/kubelet/default-kubelet"; fi

  # ClusterConfiguration 也存在 etcd 裡；這裡另存一份方便 kubeadm init 使用。
  # API server 掛掉時拿不到，不影響備份。
  if ! kubectl --kubeconfig "$K8S_DIR/admin.conf" --cache-dir "$WORK/kube-cache" --request-timeout=20s \
    -n kube-system get configmap kubeadm-config -o 'jsonpath={.data.ClusterConfiguration}' \
    >"$b/kubeadm-config.yaml" 2>"$WORK/kubectl.err" || [[ ! -s $b/kubeadm-config.yaml ]]; then
    log "warning: could not read kubeadm-config ConfigMap (API server down?); continuing without it"
    rm -f "$b/kubeadm-config.yaml"
    kubeadm_cfg=unavailable
  fi

  etcd_image=$(awk '/^[[:space:]]*image:/ { print $2; exit }' "$K8S_DIR/manifests/etcd.yaml" 2>/dev/null || true)
  {
    echo "format_version=$FORMAT_VERSION"
    echo "created_utc=$NOW_ISO"
    echo "kind=$KIND"
    echo "label=$LABEL"
    echo "hostname=$(hostname)"
    echo "kubeadm_version=$(kubeadm version -o short 2>/dev/null || echo unknown)"
    echo "kubelet_version=$(kubelet --version 2>/dev/null || echo unknown)"
    echo "etcd_image=${etcd_image:-unknown}"
    echo "snapshot_revision=$SNAP_REVISION"
    echo "snapshot_total_keys=$SNAP_KEYS"
    echo "snapshot_total_size=$SNAP_TOTAL_SIZE"
    echo "snapshot_hash=$SNAP_HASH"
    echo "snapshot_file_bytes=$SNAP_BYTES"
    echo "snapshot_sha256=$SNAP_SHA256"
    echo "kubeadm_cluster_configuration=$kubeadm_cfg"
  } >"$b/meta.txt"

  # 檔案清單與雜湊；還原前用 sha256sum -c 檢查
  (cd "$b" && find . -type f | sort | while IFS= read -r f; do sha256sum "$f"; done) >"$WORK/SHA256SUMS"
  mv "$WORK/SHA256SUMS" "$b/SHA256SUMS"
}

encrypt_bundle() {
  ENC_FILE=$WORK/$OBJECT_NAME
  tar -C "$WORK/bundle" --numeric-owner -cf - . | zstd -q -9 -c | age -R "$RECIPIENTS_FILE" -o "$ENC_FILE"
  rm -rf -- "$WORK/bundle"
  verify_age_file "$ENC_FILE"
  ENC_BYTES=$(file_size "$ENC_FILE")
  ENC_SHA256=$(sha256_of "$ENC_FILE")
  ENC_MD5=$(md5_b64_of "$ENC_FILE")
  log "encrypted: $OBJECT_NAME bytes=$ENC_BYTES sha256=$ENC_SHA256 recipients=$RECIPIENT_COUNT"
}

# ──────────────────────────────────────────────
# 模式
# ──────────────────────────────────────────────

set_clock() {
  local d
  d=$(date -u '+%Y%m%dT%H%M%SZ %u %Y-%m-%dT%H:%M:%SZ')
  read -r TS DOW NOW_ISO <<<"$d"
}

run_backup() {
  require_root
  acquire_lock
  state_load
  if [[ -z $S_installed_timestamp ]]; then S_installed_timestamp=$(date -u +%s); fi
  # 從這裡開始，不論成功或失敗，結束時都會記錄這一次的結果與指標
  RECORD_ATTEMPT=1

  step config 3
  check_numeric_settings
  need_cmds crictl kubectl age zstd tar curl jq openssl sha256sum flock awk sed find df
  load_config
  check_recipients
  make_workdir
  write_crictl_config
  check_free_space
  set_clock
  OBJECT_NAME="etcd-$TS.tar.zst.age"
  if [[ -n $LABEL ]]; then KIND=manual; else KIND=daily; fi

  step snapshot 4
  find_etcd_container
  take_snapshot

  step verify 5
  check_snapshot

  step package 6
  gather_bundle
  encrypt_bundle

  step upload 7
  if [[ $KIND == manual ]]; then
    upload_object "manual/$LABEL/$OBJECT_NAME" "$ENC_FILE" "$ENC_MD5" "$ENC_SHA256"
  else
    upload_object "daily/$OBJECT_NAME" "$ENC_FILE" "$ENC_MD5" "$ENC_SHA256"
    # 週日另存一份到 weekly/，保留期較長（lifecycle 規則見 terraform/etcd-backup.tf）
    if [[ $DOW == 7 ]]; then
      upload_object "weekly/$OBJECT_NAME" "$ENC_FILE" "$ENC_MD5" "$ENC_SHA256"
    fi
  fi

  S_last_success_timestamp=$(date -u +%s)
  S_last_snapshot_size_bytes=$SNAP_BYTES
  S_last_upload_size_bytes=$ENC_BYTES
  S_last_snapshot_revision=$SNAP_REVISION
  S_last_snapshot_keys=$SNAP_KEYS
  STEP=finished
  log "backup ok: kind=$KIND object=$OBJECT_NAME revision=$SNAP_REVISION keys=$SNAP_KEYS snapshot_bytes=$SNAP_BYTES encrypted_bytes=$ENC_BYTES sha256=$ENC_SHA256"
}

run_check_config() {
  require_root
  need_cmds age zstd tar curl jq openssl sha256sum flock
  load_config
  check_recipients
  log "config ok: endpoint host=${S3_ENDPOINT#*://} region=$S3_REGION bucket=$S3_BUCKET recipients=$RECIPIENT_COUNT"
}

run_refresh_metrics() {
  require_root
  state_load
  if [[ -z $S_installed_timestamp ]]; then
    S_installed_timestamp=$(date -u +%s)
    state_save
  fi
  write_metrics
  log "metrics written to $METRICS_FILE"
}

# 套用 terraform 後、啟用 timer 前跑一次，證明這把憑證「只能新增」：
# 能上傳新物件，不能覆寫、讀取、刪除、列出；另外確認伺服器真的有驗 Content-MD5 與
# x-amz-content-sha256（上傳成功的證據靠它們）。測試物件放在 selftest/，
# lifecycle 會在一天後刪掉；憑證本身刪不掉它，這正是要證明的事。
run_selftest() {
  local canary key md5 sha bad code err verdict
  local fails=0 integrity=0 integrity_unknown=0 inconclusive=0
  require_root
  acquire_lock
  need_cmds age curl openssl sha256sum flock awk sed
  load_config
  check_recipients
  make_workdir
  set_clock

  canary=$WORK/selftest.age
  openssl rand 256 | age -R "$RECIPIENTS_FILE" -o "$canary"
  verify_age_file "$canary"
  md5=$(md5_b64_of "$canary")
  sha=$(sha256_of "$canary")
  key="selftest/etcd-backup-selftest-$TS-$(openssl rand -hex 4).age"

  expect_denied() {
    # expect_denied <說明> <HTTP 狀態碼>（錯誤碼從這次的回應 body 讀）
    err=$(resp_error_code)
    verdict=$(classify_denial "$2" "$err")
    case $verdict in
      denied) log "PASS  $1: HTTP $2 ${err:-(no body)} (denied as expected)" ;;
      allowed)
        log "FAIL  $1: HTTP $2 (allowed; this key has more than create permission)"
        fails=$((fails + 1))
        ;;
      *)
        log "INCONCLUSIVE  $1: HTTP $2 ${err:-(no body)} (rejected before the permission check, or cannot tell; not proof of a denial)"
        inconclusive=$((inconclusive + 1))
        ;;
    esac
  }
  integrity_check() {
    # integrity_check <說明>：用剛剛那次 s3_put 的結果。只有「帶非身分驗證錯誤碼的
    # 4xx（404 除外）」算伺服器因為雜湊不符而拒收；SignatureDoesNotMatch 可能只是
    # 憑證還沒生效，也可能是伺服器把內容雜湊算進簽章，兩者分不出來
    err=$(resp_error_code)
    if [[ $HTTP_CODE =~ ^4[0-9][0-9]$ && $HTTP_CODE != 404 && -n $err && ! $err =~ $RE_AUTH_ERROR ]]; then
      log "PASS  $1 rejected: HTTP $HTTP_CODE $err"
      integrity=$((integrity + 1))
    elif [[ $HTTP_CODE =~ ^2[0-9][0-9]$ ]]; then
      log "WARN  $1 was accepted: HTTP $HTTP_CODE"
    else
      log "WARN  $1: HTTP $HTTP_CODE ${err:-(no body)} (cannot tell whether the server checked the hash)"
      integrity_unknown=$((integrity_unknown + 1))
    fi
  }

  s3_put "$key" "$canary" "$md5" "$sha"
  err=$(resp_error_code)
  if [[ $HTTP_CODE == 200 ]]; then
    log "PASS  create new object $key: HTTP 200"
  elif [[ $HTTP_CODE == 401 || ( -n $err && $err =~ $RE_AUTH_ERROR ) || ( $HTTP_CODE == 403 && -z $err ) ]]; then
    log "INCONCLUSIVE  create new object: HTTP $HTTP_CODE ${err:-(no body)}"
    die 75 "selftest inconclusive: the server did not accept this key yet. A new Customer Secret Key takes about 3-5 minutes to work everywhere; rerun --selftest in a few minutes. If it keeps failing after that, check S3_SECRET_ACCESS_KEY and S3_REGION"
  else
    log "FAIL  create new object $key: HTTP $HTTP_CODE ${err:-(no body)} (expected 200)"
    die 7 "cannot create objects; check the policy, the key, S3_ENDPOINT and S3_REGION before anything else"
  fi

  s3_put "$key" "$canary" "$md5" "$sha"
  expect_denied "overwrite existing object" "$HTTP_CODE"
  code=$(s3_call GET "/$key")
  expect_denied "read object (GET)" "$code"
  code=$(s3_call HEAD "/$key")
  expect_denied "read object metadata (HEAD)" "$code"
  code=$(s3_call DELETE "/$key")
  expect_denied "delete object" "$code"
  code=$(s3_call GET "?list-type=2")
  expect_denied "list bucket" "$code"

  # 完整性：故意送錯的雜湊，伺服器應該拒收（新的物件名稱，跟覆寫無關）
  bad=$(printf 'not-the-payload' | openssl dgst -md5 -binary | openssl base64 -A)
  s3_put "${key%.age}-badmd5.age" "$canary" "$bad" "$sha"
  integrity_check "wrong Content-MD5"
  bad=$(printf 'not-the-payload' | sha256sum)
  bad=${bad%% *}
  s3_put "${key%.age}-badsha.age" "$canary" "$md5" "$bad"
  integrity_check "wrong x-amz-content-sha256"
  if [[ $integrity -eq 0 ]]; then
    if [[ $integrity_unknown -gt 0 ]]; then
      log "INCONCLUSIVE  could not show that the server verifies Content-MD5 or x-amz-content-sha256"
      inconclusive=$((inconclusive + 1))
    else
      log "FAIL  the server verified neither Content-MD5 nor x-amz-content-sha256; HTTP 200 would not prove the bytes arrived intact"
      fails=$((fails + 1))
    fi
  fi

  if [[ $fails -gt 0 ]]; then
    if [[ $inconclusive -gt 0 ]]; then
      die 7 "selftest: $fails check(s) failed and $inconclusive inconclusive; do not enable the timer"
    fi
    die 7 "selftest: $fails check(s) failed; do not enable the timer"
  fi
  if [[ $inconclusive -gt 0 ]]; then
    die 75 "selftest inconclusive: $inconclusive check(s) could not be decided (authentication errors such as SignatureDoesNotMatch, or no error code), so they prove nothing. A new Customer Secret Key takes about 3-5 minutes to work everywhere; rerun --selftest in a few minutes. If it persists, check S3_SECRET_ACCESS_KEY and S3_REGION"
  fi
  log "selftest ok: this key can create objects but cannot overwrite, read, delete or list"
  log "leftover test objects under selftest/ are removed by the bucket lifecycle rule after one day"
}

# ──────────────────────────────────────────────
# 參數
# ──────────────────────────────────────────────

while [[ $# -gt 0 ]]; do
  case $1 in
    --label)
      [[ $# -ge 2 ]] || {
        usage >&2
        exit 2
      }
      LABEL=$2
      shift 2
      ;;
    --label=*)
      LABEL=${1#*=}
      shift
      ;;
    --selftest) MODE=selftest; shift ;;
    --check-config) MODE=check-config; shift ;;
    --refresh-metrics) MODE=refresh-metrics; shift ;;
    -h | --help)
      usage
      exit 0
      ;;
    *)
      usage >&2
      exit 2
      ;;
  esac
done

if [[ -n $LABEL ]]; then
  [[ $MODE == backup ]] || {
    log "ERROR: --label only applies to a backup run"
    exit 2
  }
  [[ $LABEL =~ $RE_LABEL ]] || {
    log "ERROR: label must match $RE_LABEL"
    exit 2
  }
fi

case $MODE in
  backup) run_backup ;;
  check-config) run_check_config ;;
  refresh-metrics) run_refresh_metrics ;;
  selftest) run_selftest ;;
esac
