# etcd 備份與還原

etcd 是叢集唯一的資料庫，所有 K8s 物件（含 Secret）都在裡面。這份文件說明 control plane（cp）上的每日 etcd 備份：怎麼運作、怎麼安裝、平常怎麼檢查、升級前怎麼手動備份，以及怎麼在叢集外演練還原和真的還原。

## 運作方式

cp 主機上的 systemd timer 每天 01:15 UTC 執行 `etcd-backup.sh`，一次做完五件事：

1. 用執行中 etcd 容器裡的 `etcdctl` 拍快照（`crictl exec`，不經過 API server，所以 API server 掛掉時也能備份；升級後版本自動跟上）
2. 用同一個容器裡的 `etcdutl` 檢查快照（完整性、revision、key 數，小於 5 MB 視為失敗）
3. 連同 PKI、manifests、kubeadm 與 kubelet 設定打包，用 age 加密給叢集外保管的公鑰
4. 用「只能新增物件」的憑證上傳到 `etcd-backups` bucket
5. 寫 node-exporter 指標，清掉所有暫存檔（失敗時也清）

| 元件 | 位置 | 說明 |
|------|------|------|
| `etcd-backup.sh` | cp：`/usr/local/sbin/` | 備份本體；`--label`、`--selftest`、`--check-config` 見下文 |
| `etcd-backup.service`、`.timer` | cp：`/etc/systemd/system/` | 每天 01:15 UTC，`Persistent=true`（關機錯過的會補跑） |
| `s3.env` | cp：`/etc/etcd-backup/`（root，0600） | S3 相容 API 的端點與憑證 |
| `recipients.txt` | cp：`/etc/etcd-backup/` | age **公鑰**；cp 上沒有任何私鑰 |
| `etcd-backups` bucket | Object Storage（`terraform/etcd-backup.tf`） | 不公開、Standard 層 |
| 指標檔 | cp：`/var/lib/node_exporter/textfile_collector/etcd_backup.prom` | node-exporter 唯讀掛載後由 Prometheus 抓取 |
| `restore-drill.sh` | 管理員電腦 | 在叢集外下載、解密、檢查、還原到暫存目錄 |
| `install.sh` | cp 上執行 | 安裝或更新以上元件，可以重跑 |

### 物件與保留期限

| 前綴 | 何時產生 | 保留 |
|------|---------|------|
| `daily/etcd-<UTC 時間>.tar.zst.age` | 每次例行備份 | 8 天後由 lifecycle 刪除 |
| `weekly/etcd-<UTC 時間>.tar.zst.age` | 週日（UTC）的例行備份另存一份 | 36 天後刪除 |
| `manual/<label>/etcd-<UTC 時間>.tar.zst.age` | 手動 `--label` | 不自動刪除，用完要人工清 |
| `selftest/…` | `--selftest` | 1 天後刪除 |

每月約 35 次上傳請求，Standard 用量上限約 13 份 × 快照大小（zstd 壓縮前）。

### 加密檔裡有什麼

解密、解壓後是一個目錄：

| 檔案 | 內容 |
|------|------|
| `snapshot.db` | etcd 快照 |
| `pki/` | `/etc/kubernetes/pki` 整個目錄（含 CA 私鑰：沿用同一組 CA，worker 與既有 kubeconfig 都不必重做） |
| `manifests/` | `/etc/kubernetes/manifests` |
| `kubeadm-config.yaml` | `kubeadm-config` ConfigMap 的 ClusterConfiguration（API server 掛掉時會缺，`meta.txt` 會註明） |
| `kubelet/` | `config.yaml`、`kubeadm-flags.env`、`/etc/default/kubelet` |
| `meta.txt` | 建立時間、kubeadm／kubelet／etcd image 版本、快照的 revision、key 數、sha256 |
| `SHA256SUMS` | 上面所有檔案的 sha256 |

### 權限設計

- **寫入憑證只有 `OBJECT_CREATE`**：能上傳新物件，不能覆寫、讀取、刪除、列出。cp 被入侵也刪不掉、讀不到歷史備份。保留期限交給 bucket 的 lifecycle 規則，由 Object Storage 服務自己刪除。
- **解密私鑰只在叢集外**：cp 上只有公鑰。私鑰不要放進叢集（Secret、SealedSecret、跑在叢集上的服務）、git repo 或 cp 本身，否則叢集全毀時會拿不到。
- 憑證只從 `s3.env` 讀，經標準輸入交給 `curl --config -`，不會出現在程序列表。
- Customer Secret Key 不用 terraform 建立（secret 會寫進 tfstate），改用下面的 CLI 步驟。

## 一、準備 age 金鑰（管理員電腦，一次性）

用兩把金鑰，任一把都能獨立解密：

| 金鑰 | 放哪裡 | 用途 |
|------|--------|------|
| R1 日常 | 管理員電腦 `~/.config/etcd-backup/identity.txt`（0600），可再用 `age -p` 加一層密碼 | 每月演練、平常還原 |
| R2 break-glass | 紙本或離線 USB，放實體保險處；不留在任何電腦上 | R1 遺失時；每年演練一次 |

cp 用 apt 安裝的 age 不支援 post-quantum 金鑰，所以產生金鑰時要加 `-pq=false`（age 1.3 起預設是 post-quantum）：

```bash
install -d -m 700 ~/.config/etcd-backup
age-keygen -pq=false -o ~/.config/etcd-backup/identity.txt      # R1
age-keygen -y ~/.config/etcd-backup/identity.txt                 # 印出 R1 公鑰（age1…，62 字元）

age-keygen -pq=false    # R2：私鑰與「# public key:」都印在終端機，抄到紙本或存進離線 USB 後清掉畫面
```

把兩把公鑰寫進本機的 `~/.config/etcd-backup/recipients.txt`（一行一把，`#` 開頭是註解）。公鑰不是機密。

## 二、安裝

依序執行；第 1–2、5、9 步在管理員電腦（需要管理員 OCI 憑證），其餘在 cp。

1. 在 `terraform/terraform.tfvars` 加上 `etcd_backup_user_email`（見 `terraform.tfvars.example`），然後套用：

   ```bash
   cd terraform && tf-oci plan     # 預期只有 etcd-backup.tf 的 7 個新資源
   tf-oci apply
   ```

2. 收斂服務帳號的能力，只留 Customer Secret Key：

   ```bash
   USER_ID=$(cd terraform && tf-oci output -raw etcd_backup_writer_user_id)
   oci iam user update-user-capabilities --user-id "$USER_ID" \
     --can-use-customer-secret-keys true \
     --can-use-api-keys false --can-use-auth-tokens false --can-use-console-password false \
     --can-use-smtp-credentials false --can-use-db-credentials false --can-use-o-auth2-client-credentials false
   oci iam user get --user-id "$USER_ID" --query 'data.capabilities'   # 讀回確認
   ```

3. 把腳本複製到 cp 並安裝（缺 age 時會用 apt 安裝；不會啟用 timer）：

   ```bash
   scp -r scripts/etcd-backup oci-cp:etcd-backup-src
   ssh oci-cp 'sudo ~/etcd-backup-src/install.sh'
   ```

4. 放公鑰：

   ```bash
   ssh oci-cp 'sudo tee /etc/etcd-backup/recipients.txt >/dev/null' < ~/.config/etcd-backup/recipients.txt
   ```

5. 建立 Customer Secret Key，直接寫進 cp 的 `s3.env`。secret 只在建立時回傳一次，這條管線不會把它印在畫面上或存到本機：

   ```bash
   NS=$(cd terraform && tf-oci output -raw objectstorage_namespace)
   oci iam customer-secret-key create --user-id "$USER_ID" --display-name etcd-backup-cp \
     | jq -r --arg ns "$NS" '"S3_ENDPOINT=https://\($ns).compat.objectstorage.ap-singapore-1.oraclecloud.com
   S3_REGION=ap-singapore-1
   S3_BUCKET=etcd-backups
   S3_ACCESS_KEY_ID=\(.data.id)
   S3_SECRET_ACCESS_KEY=\(.data.key)"' \
     | ssh oci-cp 'sudo sh -c "umask 077; cat > /etc/etcd-backup/s3.env"'
   ```

   管線中途失敗的話，key 可能已經建立但沒寫進去：用 `oci iam customer-secret-key list --user-id "$USER_ID"` 找到它、`oci iam customer-secret-key delete` 刪掉再重來（每個使用者最多 2 把）。

6. 檢查設定（不連網）：

   ```bash
   ssh oci-cp 'sudo /usr/local/sbin/etcd-backup.sh --check-config'
   ```

7. **權限測試**（正式啟用前一定要跑）。它會上傳一個加密過的測試物件到 `selftest/`，然後確認同一把憑證**不能**覆寫、讀取、讀 metadata、刪除、列出，並故意送錯 `Content-MD5` 與 `x-amz-content-sha256`，確認伺服器會拒收：

   ```bash
   ssh oci-cp 'sudo /usr/local/sbin/etcd-backup.sh --selftest'
   ```

   全部 `PASS` 才繼續。結果的意義：

   | 項目 | 預期 | 不符時 |
   |------|------|--------|
   | create new object | HTTP 200 | 見「疑難排解」 |
   | overwrite／GET／HEAD／DELETE／list | 4xx | 憑證權限過大：檢查 policy 是否被改過，**不要啟用** |
   | wrong Content-MD5／wrong x-amz-content-sha256 | 4xx | 兩個都沒被拒收時測試失敗：代表 HTTP 200 無法證明內容完整 |

8. 第一次正式備份，看 log：

   ```bash
   ssh oci-cp 'sudo systemctl start etcd-backup.service; sudo journalctl -u etcd-backup.service -n 30 --no-pager'
   ```

   最後一行應該是 `etcd-backup: backup ok: kind=daily object=etcd-<時間>.tar.zst.age …`。

9. 在管理員電腦確認物件存在並演練一次還原（見「四、還原演練」），同時清掉 `selftest/` 的測試物件（不清也會在一天後自動刪除）：

   ```bash
   oci os object list -bn etcd-backups --prefix selftest/ --query 'data[].name'
   oci os object delete -bn etcd-backups --object-name <name> --force
   scripts/etcd-backup/restore-drill.sh --identity ~/.config/etcd-backup/identity.txt --latest daily/
   ```

10. 啟用 timer：

    ```bash
    ssh oci-cp 'sudo ~/etcd-backup-src/install.sh --enable'
    ```

11. 告警（k8s-apps：node-exporter textfile collector 與 `etcd-backup` 規則群組）在第一次備份成功之後再部署，否則「指標不存在」的告警會在安裝前就響。

> cp 重建後要重做第 3、4、5（或保留舊的 `s3.env` 備份）、6、8、10 步；cloud-init 不會安裝這套備份。

## 三、日常檢查

```bash
systemctl list-timers etcd-backup.timer --no-pager
journalctl -u etcd-backup.service --since -2d --no-pager
cat /var/lib/node_exporter/textfile_collector/etcd_backup.prom
```

| 指標 | 意義 |
|------|------|
| `etcd_backup_last_success_timestamp_seconds` | 上次成功的時間 |
| `etcd_backup_last_attempt_timestamp_seconds`、`etcd_backup_last_exit_code` | 上次執行的時間與退出碼（0 = 成功） |
| `etcd_backup_last_snapshot_size_bytes`、`_keys`、`_revision` | 上次成功的快照大小、key 數、revision |
| `etcd_backup_last_upload_size_bytes` | 上次上傳的加密檔大小 |
| `etcd_backup_installed_timestamp_seconds` | 安裝時間；告警用它判斷「裝好之後一直沒成功過」 |

退出碼：

| 碼 | 階段 | 常見原因 |
|----|------|---------|
| 2 | 參數 | `--label` 格式不對（小寫英數與 `.`、`_`、`-`） |
| 3 | 設定、前置條件 | `recipients.txt` 不存在或沒有有效公鑰、`s3.env` 權限不是 600、缺指令、磁碟空間不足 |
| 4 | 拍快照 | 找不到執行中的 etcd 容器、`etcdctl snapshot save` 失敗 |
| 5 | 快照檢查 | 快照小於 5 MB、key 太少、`etcdutl` 檢查失敗 |
| 6 | 打包、加密 | 加密後的檔案不是 age 格式（拒絕上傳） |
| 7 | 上傳 | HTTP 不是 200、連不上端點 |
| 75 | — | 另一個備份正在執行 |

## 四、手動備份（升級前）

```bash
sudo /usr/local/sbin/etcd-backup.sh --label pre-upgrade-1.33
```

會上傳到 `manual/pre-upgrade-1.33/`，不會被 lifecycle 刪除；確認升級成功後用管理員憑證刪掉。`kubeadm upgrade` 前另外對 cp 做一份 boot volume 備份當整機還原點（etcd 備份只能退回叢集資料，不能退回 kubeadm／kubelet 執行檔）。

## 五、還原演練（每月，管理員電腦）

需要：`oci` CLI（管理員憑證）、docker、age、zstd、jq。

```bash
scripts/etcd-backup/restore-drill.sh \
  --identity ~/.config/etcd-backup/identity.txt \
  --latest daily/ --deep --min-sealed-keys <叢集目前的 sealed-secrets 金鑰數>
```

它會依序：下載最新一份 → 比對上傳時記錄的 sha256 → 解密 → `sha256sum -c` → 確認 CA 私鑰、service account 金鑰與 manifests 都在 → 用 meta.txt 記錄的 etcd image 跑 `etcdutl snapshot status`，revision 與 key 數必須和 cp 上備份當下的一致 → `etcdutl snapshot restore` 到暫存目錄 → `--deep` 時起一個沒有網路的暫時 etcd，數 `/registry/` 底下的 key、namespace 與 sealed-secrets 金鑰。只印數字與檔名，結束時刪掉所有明文。最後一行是 `restore-drill: PASS` 才算通過。

每年用 R2 演練一次，私鑰從標準輸入貼上（不會存檔）：

```bash
scripts/etcd-backup/restore-drill.sh --identity - --latest weekly/
```

## 六、災難還原：cp 全毀（草稿，需演練確認）

依 Kubernetes 官方〈Operating etcd clusters for Kubernetes〉：還原前停掉 API server，還原 etcd，再啟動 API server；etcd 3.5 起還原用 `etcdutl`。

1. `tf-oci taint oci_core_instance.control_plane` 後 `tf-oci apply` 重建 cp（私有 IP 固定 `10.0.0.3`），等 cloud-init 完成。確認 kubeadm／kubelet 版本和備份裡 `meta.txt` 記錄的一致；不一致就先裝對版本。
2. 在管理員電腦下載並解密最新一份（`restore-drill.sh` 的前半段可以先驗證檔案沒問題），把整個目錄傳到新 cp 的 root 專用目錄。
3. 把 `pki/` 放回 `/etc/kubernetes/pki`，再用同一組參數 `kubeadm init`（kubeadm 遇到已存在的 CA 會沿用）。**不要**再跑 `init-control-plane.sh` 的 addon 安裝，那些都在 etcd 裡。
4. 把 `kube-apiserver.yaml`、`etcd.yaml` 移出 `/etc/kubernetes/manifests`，等 API server 與 etcd 停下來。
5. 還原到新目錄：

   ```bash
   etcdutl snapshot restore snapshot.db --name cp \
     --initial-cluster cp=https://10.0.0.3:2380 \
     --initial-advertise-peer-urls https://10.0.0.3:2380 \
     --data-dir /var/lib/etcd-restored
   ```

   `etcdutl` 可以從同版本的 etcd image 取得（image 裡有 `etcd`、`etcdctl`、`etcdutl`）。
6. 把 `etcd.yaml` 的 data hostPath 改成 `/var/lib/etcd-restored`（或對調目錄名稱），兩個 manifest 放回去，重啟 kubelet、controller-manager、scheduler。
7. 驗證：三個節點 Ready（CA 沒換，worker 會自己接回）、sealed-secrets controller 能解密、ArgoCD 的 app 都是 Synced。
8. 重新安裝這套備份（「二、安裝」第 3–10 步），並視需要重新登入 Tailscale（見 [ssh-access.md](ssh-access.md)）。

## 七、輪替

- **S3 憑證**：用「二、安裝」第 5 步建一把新的寫進 `s3.env`，跑 `--selftest`，再用 `oci iam customer-secret-key delete` 刪舊的。
- **age 金鑰**：新公鑰加進 `recipients.txt`；舊私鑰要留到用它加密的備份都過期為止（weekly 36 天；`manual/` 不會自動過期，要一起處理）。

## 疑難排解

| 症狀 | 處理 |
|------|------|
| `--selftest` 的 create 回 403 `SignatureDoesNotMatch` | `S3_REGION` 或端點的 region 不對，或 secret 抄錯 |
| create 回 403／404，key 與端點確認無誤 | IAM 變更要幾分鐘才生效，稍後重試；也確認第 2 步沒有把 `can-use-customer-secret-keys` 關掉。仍然不行時，代表 S3 相容 API 寫入時還要 bucket 權限：在 `etcd-backup.tf` 的 policy 加 `Allow group etcd-backup-writer to inspect buckets in tenancy where target.bucket.name = 'etcd-backups'`（不行再改成 `read buckets`，只含 bucket metadata，不含物件內容）再測 |
| 退出碼 3：`recipients.txt … not an age X25519 public key` | 該行不是 `age1` 開頭、62 字元的公鑰；post-quantum（`age1pq1…`）公鑰在 cp 的 age 版本不能用，改用 `age-keygen -pq=false` |
| 退出碼 4：`expected exactly one running etcd container` | `crictl -r unix:///run/containerd/containerd.sock ps --name etcd` 看容器狀態 |
| 退出碼 7：`HTTP 000` | 連不上端點：DNS、出站網路或 `S3_ENDPOINT` 打錯 |
| 演練失敗在 `snapshot key count … differs` | 下載的檔案不是 cp 當時產生的那一份，或快照在傳輸後被改過；換前一份再試並保留這份做調查 |
