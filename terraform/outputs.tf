# ──────────────────────────────────────────────
# Network
# ──────────────────────────────────────────────

output "vcn_id" {
  description = "VCN OCID"
  value       = oci_core_vcn.k8s.id
}

output "ingress_public_ip" {
  description = "Reserved public IP for K8s ingress (attached to control plane)"
  value       = oci_core_public_ip.nlb.ip_address
}

# ──────────────────────────────────────────────
# Compute
# ──────────────────────────────────────────────

output "control_plane_public_ip" {
  description = "Public IP of the K8s control plane node"
  value       = oci_core_instance.control_plane.public_ip
}

output "control_plane_private_ip" {
  description = "Private IP of the K8s control plane node"
  value       = oci_core_instance.control_plane.private_ip
}

output "worker_public_ips" {
  description = "Public IPs of K8s worker nodes"
  value       = oci_core_instance.worker[*].public_ip
}

output "worker_private_ips" {
  description = "Private IPs of K8s worker nodes"
  value       = oci_core_instance.worker[*].private_ip
}

# ──────────────────────────────────────────────
# Bastion
# ──────────────────────────────────────────────

output "bastion_id" {
  description = "Bastion OCID (use to create SSH sessions via OCI Console or CLI)"
  value       = oci_bastion_bastion.k8s.id
}

# ──────────────────────────────────────────────
# Storage
# ──────────────────────────────────────────────

output "workspace_volume_id" {
  description = "Block Volume OCID for control plane workspace"
  value       = oci_core_volume.workspace.id
}

# ──────────────────────────────────────────────
# Monitoring
# ──────────────────────────────────────────────

output "objectstorage_namespace" {
  description = "OCI Object Storage namespace (needed for Loki S3 config)"
  value       = data.oci_objectstorage_namespace.ns.namespace
}

output "loki_bucket_name" {
  description = "Loki Object Storage bucket name"
  value       = oci_objectstorage_bucket.loki.name
}

output "claude_code_jsonl_bucket_name" {
  description = "Claude Code JSONL Object Storage bucket name"
  value       = oci_objectstorage_bucket.claude_code_jsonl.name
}

# ──────────────────────────────────────────────
# Backups
# ──────────────────────────────────────────────

output "k8up_bucket_name" {
  description = "k8up backups Object Storage bucket name"
  value       = oci_objectstorage_bucket.k8up_backups.name
}

output "k8up_s3_endpoint" {
  description = "S3-compatible endpoint URL for k8up backups"
  value       = "https://${data.oci_objectstorage_namespace.ns.namespace}.compat.objectstorage.${var.region}.oraclecloud.com"
}

output "k8up_s3_access_key_id" {
  description = "S3-compat access key ID for k8up. Retrieve with: terraform output -raw k8up_s3_access_key_id"
  value       = oci_identity_customer_secret_key.k8up.id
  sensitive   = true
}

output "k8up_s3_secret_key" {
  description = "S3-compat secret key for k8up. Only retrievable at create time. Retrieve with: terraform output -raw k8up_s3_secret_key"
  value       = oci_identity_customer_secret_key.k8up.key
  sensitive   = true
}

output "etcd_backup_bucket_name" {
  description = "Object Storage bucket for encrypted etcd snapshots"
  value       = oci_objectstorage_bucket.etcd_backups.name
}

output "etcd_backup_writer_user_id" {
  description = "OCID of the create-only etcd backup user (its Customer Secret Key is created outside Terraform; see docs/guides/etcd-backup-restore.md)"
  value       = oci_identity_user.etcd_backup_writer.id
}

output "pv_backup_writer_user_id" {
  description = "OCID of the create-only pv-backup user (its Customer Secret Key is created outside Terraform; see k8s-apps docs/pv-backup.md)"
  value       = oci_identity_user.pv_backup_writer.id
}

# ──────────────────────────────────────────────
# Monitoring (Loki)
# ──────────────────────────────────────────────

output "loki_s3_access_key_id" {
  description = "S3-compat access key ID for Loki. Retrieve with: terraform output -raw loki_s3_access_key_id"
  value       = oci_identity_customer_secret_key.loki.id
  sensitive   = true
}

output "loki_s3_secret_key" {
  description = "S3-compat secret key for Loki. Only retrievable at create time. Retrieve with: terraform output -raw loki_s3_secret_key"
  value       = oci_identity_customer_secret_key.loki.key
  sensitive   = true
}

# ──────────────────────────────────────────────
# MySQL
# ──────────────────────────────────────────────

output "mysql_admin_password" {
  description = "MySQL admin password"
  value       = var.mysql_admin_password
  sensitive   = true
}

output "mysql_private_ip" {
  description = "Private IP of MySQL HeatWave DB System"
  value       = oci_mysql_mysql_db_system.vaultwarden.ip_address
}

output "mysql_port" {
  description = "MySQL port"
  value       = oci_mysql_mysql_db_system.vaultwarden.port
}
