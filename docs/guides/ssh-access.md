# SSH 連線到節點

節點的 security list 不對公網開放 SSH 22 埠，所以 `ssh ubuntu@<public-ip>` 連不上。有兩種連線方式：

| 情境 | 方式 |
|------|------|
| 新建或重建的節點（cloud-init 不會安裝 Tailscale） | OCI Bastion port-forwarding（下方步驟） |
| 已自行在節點上安裝 Tailscale（選用） | 直接 `ssh ubuntu@<節點的 Tailscale 位址>` |
| Tailscale 故障 | 回到 OCI Bastion |

Bastion 走 VCN 內部規則，不受 22 埠關閉影響。對外讀者不需要 Tailscale，照下面的 Bastion 步驟即可。

## 透過 OCI Bastion 連線

前置：已安裝並設定 `oci` CLI；`terraform output` 可取得 `bastion_id`、`control_plane_private_ip`、`worker_private_ips`。以下 `<私鑰>` / `<公鑰>` 是 VM 使用的 SSH 金鑰對（`scripts/setup.sh` 預設為 `~/.ssh/id_ed25519_oracle_cloud` 與 `.pub`）。

1. 建立 port-forwarding session：

   ```bash
   oci bastion session create-port-forwarding \
     --bastion-id <BASTION_OCID> \
     --key-type PUB --ssh-public-key-file <公鑰> \
     --target-private-ip <節點私有 IP> --target-port 22 \
     --session-ttl 1800 --wait-for-state SUCCEEDED
   ```

2. session 變成 ACTIVE 後再等約 15 秒（金鑰要同步，太早連會得到 `Permission denied (publickey)`）。
3. 開啟通道（閒置約 5 分鐘會斷，所以加 `ServerAliveInterval`）：

   ```bash
   ssh -i <私鑰> -o ServerAliveInterval=60 -N -L 2222:<節點私有 IP>:22 -p 22 \
     <SESSION_OCID>@host.bastion.<region>.oci.oraclecloud.com
   ```

4. 另開終端機連進節點：

   ```bash
   ssh -i <私鑰> -p 2222 -o HostKeyAlias=<節點名稱> ubuntu@127.0.0.1
   ```

   三台節點都經由 `127.0.0.1:2222` 連線，known_hosts 只會記下一把主機金鑰；不加 `HostKeyAlias`（例如 `oci-cp`、`oci-worker-1`、`oci-worker-2`）的話，換連第二台時 SSH 會報 `REMOTE HOST IDENTIFICATION HAS CHANGED` 並拒絕連線。

5. 用完刪除 session：`oci bastion session delete --session-id <SESSION_OCID>`。

連不同節點時，重複以上步驟並換 `<節點私有 IP>`（Control Plane 固定為 `10.0.0.3`）。節點重建後 host key 會變，連線前先 `ssh-keygen -R <節點名稱>`（即當時用的 `HostKeyAlias`）。
