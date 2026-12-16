#!/usr/bin/env bash
# ──────────────────────────────────────────────
# install.sh — 在 control plane 主機安裝或更新 etcd 備份（可以重跑）
# ──────────────────────────────────────────────
#
# 用法（先把整個 scripts/etcd-backup 目錄複製到 cp，再以 root 執行）：
#   sudo ./install.sh            安裝或更新腳本、systemd units、目錄；不啟用 timer
#   sudo ./install.sh --enable   另外檢查設定檔，通過後啟用 timer
#
# 會做的事：
#   - 缺 age 時用 apt 安裝（Ubuntu 24.04 的版本只支援 X25519 金鑰，正好是這裡用的）
#   - /usr/local/sbin/etcd-backup.sh、/etc/systemd/system/etcd-backup.{service,timer}
#   - /etc/etcd-backup（0700）、/var/lib/etcd-backup（0700）、
#     /var/lib/node_exporter/textfile_collector（0755，node-exporter 唯讀掛載）
#   - 寫第一份指標（etcd_backup_installed_timestamp_seconds），告警用它判斷「裝好多久了」
#
# 不會建立 /etc/etcd-backup/s3.env 與 recipients.txt 的內容：那兩個檔案由人放進去，
# 這裡只把已存在的檔案權限收緊。步驟見 docs/guides/etcd-backup-restore.md。

set -euo pipefail
umask 022

SRC_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ENABLE=0

CONFIG_DIR=/etc/etcd-backup
STATE_DIR=/var/lib/etcd-backup
TEXTFILE_DIR=/var/lib/node_exporter/textfile_collector
BIN=/usr/local/sbin/etcd-backup.sh
UNIT_DIR=/etc/systemd/system

log() { printf 'install: %s\n' "$*" >&2; }
die() {
  log "ERROR: $*"
  exit 1
}

while [[ $# -gt 0 ]]; do
  case $1 in
    --enable) ENABLE=1; shift ;;
    -h | --help)
      sed -n '2,/^set -euo/{/^#/s/^# \{0,1\}//p;}' "$0"
      exit 0
      ;;
    *) die "unknown argument: $1 (try --help)" ;;
  esac
done

[[ $(id -u) -eq 0 ]] || die "run as root (sudo ./install.sh)"
[[ $(uname -s) == Linux ]] || die "this installs onto the control plane host (Linux)"
command -v systemctl >/dev/null 2>&1 || die "systemd is required"
for f in etcd-backup.sh etcd-backup.service etcd-backup.timer; do
  [[ -f $SRC_DIR/$f ]] || die "missing $SRC_DIR/$f"
done

for c in crictl kubectl curl zstd jq openssl flock tar sha256sum; do
  command -v "$c" >/dev/null 2>&1 || die "missing command on this host: $c"
done

if ! command -v age >/dev/null 2>&1; then
  log "installing age from apt"
  DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends age >/dev/null ||
    die "apt-get install age failed (try: apt-get update)"
fi
log "age $(age --version)"

install -d -m 0700 -o root -g root "$CONFIG_DIR" "$STATE_DIR"
install -d -m 0755 -o root -g root /var/lib/node_exporter "$TEXTFILE_DIR"

install -m 0750 -o root -g root "$SRC_DIR/etcd-backup.sh" "$BIN"
install -m 0644 -o root -g root "$SRC_DIR/etcd-backup.service" "$UNIT_DIR/etcd-backup.service"
install -m 0644 -o root -g root "$SRC_DIR/etcd-backup.timer" "$UNIT_DIR/etcd-backup.timer"
systemctl daemon-reload
log "installed $BIN and systemd units"

# 已存在的設定檔：收緊擁有者與權限（內容不動）
if [[ -f $CONFIG_DIR/s3.env ]]; then
  chown root:root "$CONFIG_DIR/s3.env"
  chmod 0600 "$CONFIG_DIR/s3.env"
fi
if [[ -f $CONFIG_DIR/recipients.txt ]]; then
  chown root:root "$CONFIG_DIR/recipients.txt"
  chmod 0644 "$CONFIG_DIR/recipients.txt"
fi

"$BIN" --refresh-metrics

config_ok=0
if [[ -f $CONFIG_DIR/s3.env && -f $CONFIG_DIR/recipients.txt ]]; then
  if "$BIN" --check-config; then config_ok=1; fi
else
  [[ -f $CONFIG_DIR/recipients.txt ]] || log "missing $CONFIG_DIR/recipients.txt (the age X25519 public key age1...; one per line if there are more)"
  [[ -f $CONFIG_DIR/s3.env ]] || log "missing $CONFIG_DIR/s3.env (S3_ENDPOINT, S3_REGION, S3_BUCKET, S3_ACCESS_KEY_ID, S3_SECRET_ACCESS_KEY)"
fi

if [[ $ENABLE == 1 ]]; then
  [[ $config_ok == 1 ]] || die "config check failed; not enabling the timer"
  systemctl enable --now etcd-backup.timer
  systemctl list-timers etcd-backup.timer --no-pager
  log "timer enabled"
elif systemctl is-enabled --quiet etcd-backup.timer 2>/dev/null; then
  log "timer already enabled; units reloaded"
else
  log "timer not enabled. After '$BIN --selftest' and one manual 'systemctl start etcd-backup.service' succeed, run: sudo $SRC_DIR/install.sh --enable"
fi
