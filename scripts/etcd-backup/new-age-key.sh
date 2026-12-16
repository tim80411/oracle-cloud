#!/usr/bin/env bash
# ──────────────────────────────────────────────
# new-age-key.sh — 產生 etcd 備份用的 age 金鑰，私鑰只進密碼管理員（macOS）
# ──────────────────────────────────────────────
#
# 管理員自己在 Mac 上執行。私鑰不顯示在終端機、不寫成檔案，只經過剪貼簿進到你的
# 密碼管理員；畫面上只印公鑰。
#   1. age-keygen 產生 X25519 金鑰。私鑰只放在這個 shell 的變數裡
#   2. 私鑰複製到剪貼簿 → 你貼進密碼管理員、儲存（公鑰也可以記在同一筆的備註裡）→ 按 Enter
#   3. 清空剪貼簿
#   4. 你從密碼管理員把私鑰複製回來 → 按 Enter。腳本讀剪貼簿、立刻清空，用讀到的私鑰
#      算出公鑰，必須和第 1 步相同。這一步證明密碼管理員裡存的那份是對的
#   5. 不相同時可以重來（再複製一次私鑰讓你修正那筆項目），最多 3 次
#   6. 通過後把公鑰印到標準輸出。標準輸出只會有這一行，可以直接接到 cp 的 recipients.txt
#
# 用法：
#   scripts/etcd-backup/new-age-key.sh
#
# 結束時（包括 Ctrl-C、失敗）一定清空剪貼簿。剪貼簿歷史工具會記下私鑰，執行前先暫停它；
# 「通用剪貼簿」也會把剪貼簿短暫同步到同一帳號的其他裝置。
#
# 只有一把私鑰：遺失就沒有任何一份備份解得開。換金鑰的步驟見
# docs/guides/etcd-backup-restore.md。
#
# 退出碼：0 核對通過；1 失敗（不要使用這把金鑰，刪掉密碼管理員裡那筆後重跑）

set -euo pipefail
umask 077
export LC_ALL=C

readonly RE_AGE_SECRET='^AGE-SECRET-KEY-1[02-9AC-HJ-NP-Z]{58}$'
readonly RE_AGE_X25519='^age1[02-9ac-hj-np-z]{58}$'
readonly MAX_TRIES=3

SECRET=''
CLIPBOARD_TOUCHED=0

say() { printf '%s\n' "$*" >&2; }
die() {
  say "new-age-key: ERROR: $*"
  exit 1
}

clear_clipboard() { pbcopy </dev/null; }

on_exit() {
  local rc=$?
  set +eu
  SECRET=''
  if [[ $CLIPBOARD_TOUCHED == 1 ]]; then clear_clipboard; fi
  if [[ $rc -ne 0 ]]; then say "new-age-key: stopped (exit $rc); clipboard cleared"; fi
  exit "$rc"
}
trap on_exit EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

wait_enter() {
  say ""
  say ">> $1"
  local _
  IFS= read -r _ || die "no input; stopping"
}

# 私鑰 → 公鑰。私鑰一律用 printf（shell 內建）接管線，不放進任何程序的參數，
# 也不用 here-string（舊版 bash 會把 here-string 寫成暫存檔）。
public_key_of() {
  printf '%s\n' "$1" | age-keygen -y 2>/dev/null
}

for c in age-keygen pbcopy pbpaste grep tr; do
  command -v "$c" >/dev/null 2>&1 || die "missing command: $c"
done

# ── 1. 產生 ───────────────────────────────────
# 不加 -pq：cp 上的 age（1.1.1）只認 X25519。萬一哪天 age-keygen 的預設變了，
# 下面的格式檢查會擋下來，不會產生一把主機用不了的金鑰。
SECRET=$(age-keygen 2>/dev/null | grep -E "$RE_AGE_SECRET" || true)
[[ -n $SECRET ]] || die "age-keygen did not produce an X25519 private key (AGE-SECRET-KEY-1...)"
PUB=$(public_key_of "$SECRET") || die "age-keygen -y failed"
[[ $PUB =~ $RE_AGE_X25519 ]] || die "unexpected public key format (expected age1..., 62 characters, not age1pq1...)"

say "new age key generated (X25519). The private key is NOT shown."
say "public key: $PUB"

# ── 2–5. 存進密碼管理員並核對 ─────────────────
try=1
while :; do
  CLIPBOARD_TOUCHED=1
  printf '%s' "$SECRET" | pbcopy
  wait_enter "The private key is on the clipboard. Paste it into a new entry in your password manager, save it, then press Enter."
  clear_clipboard
  say "clipboard cleared."

  wait_enter "Now copy the private key back FROM the password manager entry, then press Enter."
  # 先把剪貼簿讀進管線，再立刻清空剪貼簿；只保留 AGE-SECRET-KEY-1 那一行
  got=$({ pbpaste; clear_clipboard; } | tr -d ' \t\r' | grep -E "$RE_AGE_SECRET" | age-keygen -y 2>/dev/null || true)
  say "clipboard cleared."

  if [[ $got == "$PUB" ]]; then
    break
  fi
  if [[ -z $got ]]; then
    say "check failed: the clipboard did not contain an AGE-SECRET-KEY-1... line."
  else
    say "check failed: the copy in the password manager gives a different public key ($got)."
  fi
  if [[ $try -ge $MAX_TRIES ]]; then
    die "the password manager entry does not hold this key after $MAX_TRIES tries. Delete that entry; do not put this public key on cp."
  fi
  try=$((try + 1))
  say "The private key will be copied to the clipboard again so you can fix the entry (try $try of $MAX_TRIES)."
done

SECRET=''
say ""
say "check passed: the password manager entry decrypts backups made for $PUB"
say "Keep that entry safe. It is the only key: if it is lost, no backup can be decrypted."
printf '%s\n' "$PUB"
