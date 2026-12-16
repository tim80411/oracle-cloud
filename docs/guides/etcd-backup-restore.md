# etcd 備份與還原

etcd 是叢集唯一的資料庫，所有 K8s 物件（含 Secret）都在裡面。這份文件說明 control plane（cp）上的每日 etcd 備份：怎麼運作、怎麼安裝、平常怎麼檢查、升級前怎麼手動備份，以及怎麼在叢集外演練還原和真的還原。

## 運作方式

cp 主機上的 systemd timer 每天 01:15 UTC 執行 `etcd-backup.sh`，一次做完五件事：

1. 用執行中 etcd 容器裡的 `etcdctl` 拍快照（`crictl exec`，不經過 API server，所以 API server 掛掉時也能備份；升級後版本自動跟上）
2. 用同一個容器裡的 `etcdutl` 檢查快照（完整性、revision、key 數，小於 5 MB 視為失敗）
3. 連同 PKI、manifests、kubeadm 與 kubelet 設定打包，用 age 加密（cp 上只有公鑰；唯一的私鑰存在你的密碼管理員）
4. 用「只能新增物件」的憑證上傳到 `etcd-backups` bucket
5. 寫 node-exporter 指標，清掉所有暫存檔（失敗時也清）

| 元件 | 位置 | 說明 |
|------|------|------|
| `etcd-backup.sh` | cp：`/usr/local/sbin/` | 備份本體；`--label`、`--selftest`、`--check-config` 見下文 |
| `etcd-backup.service`、`.timer` | cp：`/etc/systemd/system/` | 每天 01:15 UTC，`Persistent=true`（關機錯過的會補跑） |
| `s3.env` | cp：`/etc/etcd-backup/`（root，0600） | S3 相容 API 的端點與憑證 |
| `recipients.txt` | cp：`/etc/etcd-backup/` | age **公鑰**，平常就一把（要加的話一行一把）；cp 上沒有任何私鑰 |
| `etcd-backups` bucket | Object Storage（`terraform/etcd-backup.tf`） | 不公開、Standard 層 |
| 指標檔 | cp：`/var/lib/node_exporter/textfile_collector/etcd_backup.prom` | node-exporter 唯讀掛載後由 Prometheus 抓取 |
| `new-age-key.sh` | 管理員的 Mac | 產生金鑰：私鑰經剪貼簿存進密碼管理員並核對，畫面上只印公鑰 |
| `restore-drill.sh` | 管理員的 Mac，手動執行 | 在叢集外下載、解密、檢查、還原到暫存目錄；私鑰從標準輸入讀 |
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
- **只有一把私鑰，存在你的密碼管理員**：不在 cp、不在叢集（Secret、SealedSecret、跑在叢集上的服務）、不在 git，也不以檔案形式留在任何電腦上。cp 上只有公鑰，cp 被入侵也解不開備份；叢集全毀時，私鑰也不會跟著不見。
- 憑證只從 `s3.env` 讀，經標準輸入交給 `curl --config -`，不會出現在程序列表。
- Customer Secret Key 不用 terraform 建立（secret 會寫進 tfstate），改用下面的 CLI 步驟。

> ⚠️ **遺失這把私鑰＝所有備份都解不開。** bucket 裡的每一份（daily、weekly、manual）都只加密給這一把公鑰：沒有備援金鑰，也沒有任何人能幫你解密。發現遺失時照「七、輪替」立刻換金鑰並手動備份一次；換金鑰之前的備份就此作廢。

## 一、產生 age 金鑰（管理員的 Mac，一次性）

只用一把金鑰。私鑰只存在你的密碼管理員：不顯示在終端機、不寫成檔案。`new-age-key.sh` 把這件事做成固定步驟：私鑰經剪貼簿進密碼管理員，再從密碼管理員複製回來核對，通過後才輸出公鑰。

**在密碼管理員所在的那一台 Mac 上執行。** 透過遠端終端機（例如 SSH 連到另一台 Mac）操作時，腳本的 `pbcopy`／`pbpaste` 用的是遠端那台的剪貼簿，和你眼前這台的剪貼簿不相通：私鑰貼不進密碼管理員，核對也會失敗。

1. 如果有剪貼簿歷史工具，先暫停它（它會記下私鑰）。
2. 執行：

   ```bash
   scripts/etcd-backup/new-age-key.sh
   ```

3. 畫面印出公鑰（`public key: age1…`，62 字元），私鑰已經在剪貼簿裡、不會顯示。在密碼管理員新增一筆（例如「etcd backup age key」）：私鑰貼進密碼欄位，公鑰可以記在備註（公鑰不是機密，之後換金鑰時用來辨認）。儲存後回終端機按 Enter，腳本清空剪貼簿。
4. 從密碼管理員那一筆**複製私鑰**，回終端機按 Enter。腳本讀剪貼簿後立刻清空，用讀到的私鑰算出公鑰，必須和第 3 步相同，才印出 `check passed` 並把公鑰輸出到標準輸出。這一步證明密碼管理員裡存的那份是對的。
5. 不相同時，腳本會把私鑰再放進剪貼簿讓你修正那一筆，最多 3 次。3 次都不符就停止：刪掉那一筆重跑，**不要**把這把公鑰放到 cp。

腳本結束時（包括 Ctrl-C、失敗）一定清空剪貼簿。「通用剪貼簿」會把剪貼簿短暫同步到同一帳號的其他裝置；介意的話執行前先關掉 Handoff。

`age-keygen` 不加參數就產生 X25519 金鑰（`age1…`），不要加 `-pq`：cp 用 apt 安裝的 age（1.1.1）不支援 post-quantum 金鑰（`age1pq1…`），`etcd-backup.sh` 遇到會直接失敗。`new-age-key.sh` 也會檢查產生出來的格式。

## 二、安裝

先完成「一、產生 age 金鑰」。以下都從管理員的 Mac 執行（需要管理員 OCI 憑證）；第 3、4、6–8、10 步透過 `ssh oci-cp` 在 cp 上執行。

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

4. 放公鑰（只放 `new-age-key.sh` 核對通過後印出的那一把）：

   ```bash
   PUB='age1…'    # 核對通過後印出的公鑰；密碼管理員那一筆的備註裡也有
   printf '# etcd backup key, added %s\n%s\n' "$(date -u +%F)" "$PUB" \
     | ssh oci-cp 'sudo tee /etc/etcd-backup/recipients.txt >/dev/null'
   ssh oci-cp 'cat /etc/etcd-backup/recipients.txt'    # 讀回確認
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

   新建立的 key 大約要 3–5 分鐘才會全部生效，第 7 步的權限測試至少等 5 分鐘再跑。

6. 檢查設定（不連網）：

   ```bash
   ssh oci-cp 'sudo /usr/local/sbin/etcd-backup.sh --check-config'
   ```

7. **權限測試**（正式啟用前一定要跑）。它會上傳一個加密過的測試物件到 `selftest/`，然後確認同一把憑證**不能**覆寫、讀取、讀 metadata、刪除、列出，並故意送錯 `Content-MD5` 與 `x-amz-content-sha256`，確認伺服器會拒收：

   ```bash
   ssh oci-cp 'sudo /usr/local/sbin/etcd-backup.sh --selftest'
   ```

   全部 `PASS`、退出碼 0 才繼續。每一項的判定：

   | 項目 | `PASS` | `FAIL` | `INCONCLUSIVE`（無法判定） |
   |------|--------|--------|---------------------------|
   | create new object | HTTP 200 | 其他回應，見「疑難排解」 | 身分驗證錯誤（`SignatureDoesNotMatch` 等）、沒有錯誤碼的 403。這時後面的項目不跑 |
   | overwrite／GET／HEAD／DELETE／list | 被權限拒絕。OCI 實測回 `404 NoSuchBucket`；HEAD 沒有 body，只有 404 | 2xx：憑證權限過大，檢查 policy 是否被改過，**不要啟用** | 身分驗證錯誤；沒有錯誤碼的 403（例如 HEAD）；5xx；連不上 |
   | wrong Content-MD5／wrong x-amz-content-sha256 | 至少一個被拒收（帶錯誤碼的 4xx，例如 `400 BadDigest`） | 兩個都被接受：HTTP 200 無法證明內容完整 | 兩個都沒被拒收，且至少一個的回應看不出伺服器有沒有驗（身分驗證錯誤、沒有錯誤碼、5xx） |

   退出碼：0 全部通過；7 至少一項 `FAIL`；75 沒有 `FAIL` 但有 `INCONCLUSIVE`。

   **新憑證要等 3–5 分鐘才會全部生效。** 這段期間 OCI 會間歇回 `403 SignatureDoesNotMatch`，不代表 secret 抄錯。這個錯誤發生在權限檢查之前，證明不了「被拒絕」，所以腳本把它算成 `INCONCLUSIVE` 並以退出碼 75 結束，訊息會提示稍後重跑。拿到 75 就過幾分鐘再跑一次，直到全部 `PASS`。

   拒絕項目顯示 `404 NoSuchBucket` 是正常的：OCI 對沒有權限的請求一律回這個，不透露 bucket 存不存在。同一次測試剛在這個 bucket 建立物件成功，所以這裡的 404 只可能是權限拒絕。

8. 第一次正式備份，看 log：

   ```bash
   ssh oci-cp 'sudo systemctl start etcd-backup.service; sudo journalctl -u etcd-backup.service -n 30 --no-pager'
   ```

   最後一行應該是 `etcd-backup: backup ok: kind=daily object=etcd-<時間>.tar.zst.age …`。

9. 清掉 `selftest/` 的測試物件（不清也會在一天後自動刪除），再演練一次還原（見「五、還原演練」）。在密碼管理員那台 Mac 上，先從密碼管理員複製私鑰：

   ```bash
   oci os object list -bn etcd-backups --prefix selftest/ --query 'data[].name'
   oci os object delete -bn etcd-backups --object-name <name> --force
   { pbpaste; pbcopy </dev/null; } | scripts/etcd-backup/restore-drill.sh --latest daily/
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
| 7 | 上傳 | HTTP 不是 200、連不上端點；`--selftest` 有一項 `FAIL` |
| 75 | — | 另一個備份正在執行；`--selftest` 無法判定（新憑證還沒全部生效，稍後重跑） |

## 四、手動備份（升級前）

```bash
sudo /usr/local/sbin/etcd-backup.sh --label pre-upgrade-1.33
```

會上傳到 `manual/pre-upgrade-1.33/`，不會被 lifecycle 刪除；確認升級成功後用管理員憑證刪掉。`kubeadm upgrade` 前另外對 cp 做一份 boot volume 備份當整機還原點（etcd 備份只能退回叢集資料，不能退回 kubeadm／kubelet 執行檔）。

## 五、還原演練（手動，管理員的 Mac）

演練要人從密碼管理員提供私鑰，所以不排程，手動執行。它同時證明兩件事：備份還原得回來，以及密碼管理員裡那把私鑰還在、還是對的。

| 時機 | 演練哪一份 |
|------|-----------|
| 每月一次 | `--latest daily/ --deep` |
| 換金鑰之後 | 換金鑰後的第一份（見「七、輪替」） |
| `kubeadm upgrade` 前 | 升級前手動備份的 `manual/<label>/` |

需要：macOS（`pbpaste`、`pbcopy`）、`oci` CLI（管理員憑證）、docker、age、zstd、jq。

**在密碼管理員所在的那一台 Mac 上執行。** 透過遠端終端機操作時，`pbpaste` 讀的是遠端那台的剪貼簿，和你從密碼管理員複製的那台不相通，演練通常會停在退出碼 2（讀不到私鑰）。

1. 從密碼管理員那一筆複製私鑰。
2. 執行。大括號裡先把剪貼簿送進管線，再立刻清空剪貼簿：

   ```bash
   { pbpaste; pbcopy </dev/null; } | scripts/etcd-backup/restore-drill.sh \
     --latest daily/ --deep --min-sealed-keys <叢集目前的 sealed-secrets 金鑰數>
   ```

私鑰只從標準輸入讀：不接受檔案路徑，不出現在命令列參數，也不寫到磁碟。開頭會印出這把私鑰對應的公鑰，可以和 cp 上的 `recipients.txt` 比對。不接管線直接執行時，腳本會提示貼上（輸入不顯示），這時記得自己清空剪貼簿：`pbcopy </dev/null`。

它會依序：下載最新一份 → 比對上傳時記錄的 sha256 → 解密 → `sha256sum -c` → 確認 CA 私鑰、service account 金鑰與 manifests 都在 → 用 meta.txt 記錄的 etcd image 跑 `etcdutl snapshot status`，revision 與 key 數必須和 cp 上備份當下的一致 → `etcdutl snapshot restore` 到暫存目錄 → `--deep` 時起一個沒有網路的暫時 etcd，數 `/registry/` 底下的 key、namespace 與 sealed-secrets 金鑰。只印數字與檔名，結束時刪掉所有明文。最後一行是 `restore-drill: PASS` 才算通過。

## 六、災難還原：cp 全毀（草稿，需演練確認）

依 Kubernetes 官方〈Operating etcd clusters for Kubernetes〉：還原前停掉 API server，還原 etcd，再啟動 API server；etcd 3.5 起還原用 `etcdutl`。

1. `tf-oci taint oci_core_instance.control_plane` 後 `tf-oci apply` 重建 cp（私有 IP 固定 `10.0.0.3`），等 cloud-init 完成。確認 kubeadm／kubelet 版本和備份裡 `meta.txt` 記錄的一致；不一致就先裝對版本。
2. 在管理員的 Mac 先用 `restore-drill.sh` 確認最新一份沒問題，再下載並解密（先從密碼管理員複製私鑰；`-i -` 代表私鑰從標準輸入讀）：

   ```bash
   oci os object get -bn etcd-backups --name daily/etcd-<時間>.tar.zst.age --file backup.age
   mkdir -m 700 restore
   { pbpaste; pbcopy </dev/null; } | age -d -i - backup.age | zstd -d -q -c | tar -x -f - -C restore
   ```

   `restore/` 裡是明文的 CA 私鑰與 Secret：整個目錄傳到新 cp 的 root 專用目錄後，從 Mac 刪掉。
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

### S3 憑證

用「二、安裝」第 5 步建一把新的寫進 `s3.env`，等約 5 分鐘讓它全部生效，跑 `--selftest`（退出碼 75 就稍後重跑），再用 `oci iam customer-secret-key delete` 刪舊的。

### age 金鑰（換金鑰）

要換的時機：私鑰遺失、可能外洩，或定期更換。

1. 用 `new-age-key.sh` 產生新金鑰，存成密碼管理員裡**新的一筆**（不要覆蓋舊的），核對通過。
2. 把 cp 的 `recipients.txt` 換成新公鑰（同「二、安裝」第 4 步），再跑 `--check-config`。
3. 手動備份一次，用**新**私鑰演練：

   ```bash
   ssh oci-cp 'sudo /usr/local/sbin/etcd-backup.sh --label key-rotation-<日期>'
   { pbpaste; pbcopy </dev/null; } | scripts/etcd-backup/restore-drill.sh --latest manual/key-rotation-<日期>/
   ```

4. 從這之後的新備份只需要新私鑰。舊備份仍然只有舊私鑰解得開，所以舊的那一筆要留到舊備份全部過期：`daily/` 8 天、`weekly/` 36 天。`manual/` 不會自動過期：先刪掉換金鑰前的 `manual/` 物件（或在那之前留著舊私鑰），之後才刪除舊的那一筆。

| 情況 | 舊備份 | 要做的事 |
|------|--------|---------|
| 定期更換 | 舊私鑰還在，照常可用到過期 | 1–4 |
| 私鑰遺失 | 全部解不開，已經作廢 | 立刻做 1–3，讓 bucket 裡馬上有一份解得開的備份；舊備份等 lifecycle 刪除 |
| 私鑰可能外洩 | 拿到私鑰又讀得到 bucket 的人能解開 | 立刻做 1–3，再用管理員憑證提早刪掉換金鑰前的備份 |

## 疑難排解

| 症狀 | 處理 |
|------|------|
| `--selftest` 退出碼 75（`selftest inconclusive`），項目顯示 `403 SignatureDoesNotMatch` 或沒有錯誤碼的 403 | 新建立的 Customer Secret Key 大約要 3–5 分鐘才會全部生效，這段期間間歇回 `SignatureDoesNotMatch` 是正常的，不代表 secret 抄錯。過幾分鐘重跑 `--selftest`。超過 10 分鐘仍然如此，才檢查 `S3_REGION`、端點裡的 region 與 secret |
| `--selftest` 的拒絕項目顯示 `HTTP 404 NoSuchBucket` | 正常，這就是 OCI 的權限拒絕（不透露 bucket 存不存在）。`PASS` 就不用處理 |
| create 回 403 `AccessDenied`／404 `NoSuchBucket`，key 與端點確認無誤 | IAM 變更要幾分鐘才生效，稍後重試；也確認第 2 步沒有把 `can-use-customer-secret-keys` 關掉。仍然不行時，代表 S3 相容 API 寫入時還要 bucket 權限：在 `etcd-backup.tf` 的 policy 加 `Allow group etcd-backup-writer to inspect buckets in tenancy where target.bucket.name = 'etcd-backups'`（不行再改成 `read buckets`，只含 bucket metadata，不含物件內容）再測 |
| 退出碼 3：`recipients.txt … not an age X25519 public key` | 該行不是 `age1` 開頭、62 字元的公鑰（常見：貼成了私鑰、少貼字元） |
| 退出碼 3：`recipients.txt … is a post-quantum recipient (age1pq1...)` | 產生金鑰時加了 `-pq`，cp 的 age 不能用。用 `new-age-key.sh`（或不加參數的 `age-keygen`）重新產生 |
| 演練退出碼 2：`no AGE-SECRET-KEY-1... line on standard input` | 剪貼簿裡不是私鑰（已被清空、或複製到公鑰）：從密碼管理員重新複製私鑰再跑。透過遠端終端機執行時，遠端那台讀不到你這台的剪貼簿：改在密碼管理員那台 Mac 上執行 |
| 演練失敗在 `age: error: no identity matched any of the recipients` | 這份備份不是加密給這把私鑰：比對演練開頭印出的公鑰與 cp 上的 `recipients.txt`；換過金鑰的話，舊備份要用舊私鑰 |
| 退出碼 4：`expected exactly one running etcd container` | `crictl -r unix:///run/containerd/containerd.sock ps --name etcd` 看容器狀態 |
| 退出碼 7：`HTTP 000` | 連不上端點：DNS、出站網路或 `S3_ENDPOINT` 打錯 |
| 退出碼 7：`upload of … failed: HTTP 4xx`，但上傳其實可能已經成功 | 上傳逾時或連線中斷時 curl 會重試（最多 2 次）。憑證不能覆寫，所以「第一次其實寫進去了、只是回應沒收到」時，重試會被拒，這次備份就被記成失敗。分辨方法：在 cp 的 `journalctl -u etcd-backup.service` 找這次的 `encrypted: etcd-<時間>.tar.zst.age … sha256=<值>`，再用管理員憑證 `oci os object head -bn etcd-backups --name daily/etcd-<時間>.tar.zst.age`。物件存在且 `opc-meta-sha256` 等於那個值（沒有這個欄位就下載下來算 `sha256sum`）→ 備份是好的，只是被記成失敗；告警在下一次成功後會消，要馬上消就手動 `systemctl start etcd-backup.service`。物件不存在 → 真的沒上傳，照一般上傳失敗處理 |
| 演練失敗在 `snapshot key count … differs` | 下載的檔案不是 cp 當時產生的那一份，或快照在傳輸後被改過；換前一份再試並保留這份做調查 |
