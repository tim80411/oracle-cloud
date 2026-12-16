# ──────────────────────────────────────────────
# Backups – etcd snapshots (create-only writer)
# ──────────────────────────────────────────────
#
# Target consumer: scripts/etcd-backup/etcd-backup.sh, run by a systemd timer
# on the control plane host (outside the cluster, so it also works when the
# API server is down).
#
# 寫入憑證只能「新增」物件：不能讀、不能覆寫、不能刪除、不能列出。保留期限由
# 下面的 lifecycle 規則交給 Object Storage 服務自己刪，主機永遠不需要刪除權限。
# 物件在主機上就先用 age 加密；解密用的私鑰不在主機上，也不在叢集裡。
#
# Customer Secret Key 刻意不在這裡建立：用 terraform 建的話，secret 會寫進
# tfstate。建立方式與使用者能力（capabilities）的收斂步驟見
# docs/guides/etcd-backup-restore.md。

resource "oci_objectstorage_bucket" "etcd_backups" {
  compartment_id = local.compartment_id
  namespace      = data.oci_objectstorage_namespace.ns.namespace
  name           = "etcd-backups"
  access_type    = "NoPublicAccess"
  storage_tier   = "Standard"
  # 寫入者不能覆寫，所以不會產生舊版本，不需要 versioning
  versioning = "Disabled"
}

# 物件名稱：daily/etcd-<UTC>.tar.zst.age、weekly/…（週日）、manual/<label>/…（手動）。
# 天數以物件的 Last-Modified 起算，進位到 UTC 午夜。manual/ 沒有規則，要人自己清。
resource "oci_objectstorage_object_lifecycle_policy" "etcd_backups" {
  namespace = data.oci_objectstorage_namespace.ns.namespace
  bucket    = oci_objectstorage_bucket.etcd_backups.name

  rules {
    name        = "delete-daily-after-8d"
    action      = "DELETE"
    time_amount = 8
    time_unit   = "DAYS"
    is_enabled  = true
    target      = "objects"

    object_name_filter {
      inclusion_prefixes = ["daily/"]
    }
  }

  rules {
    name        = "delete-weekly-after-36d"
    action      = "DELETE"
    time_amount = 36
    time_unit   = "DAYS"
    is_enabled  = true
    target      = "objects"

    object_name_filter {
      inclusion_prefixes = ["weekly/"]
    }
  }

  # etcd-backup.sh --selftest 留下的測試物件（寫入者自己刪不掉，這正是測試要證明的）
  rules {
    name        = "delete-selftest-after-1d"
    action      = "DELETE"
    time_amount = 1
    time_unit   = "DAYS"
    is_enabled  = true
    target      = "objects"

    object_name_filter {
      inclusion_prefixes = ["selftest/"]
    }
  }

  depends_on = [oci_identity_policy.objectstorage_lifecycle_etcd_backups]
}

# Lifecycle 規則由 Object Storage 服務本身代為刪除物件，需要明確授權（寫法同 monitoring.tf）。
resource "oci_identity_policy" "objectstorage_lifecycle_etcd_backups" {
  compartment_id = var.tenancy_ocid
  name           = "objectstorage-lifecycle-etcd-backups"
  description    = "Let Object Storage lifecycle rules delete expired objects in etcd-backups"
  statements = [
    "Allow service objectstorage-${var.region} to manage object-family in tenancy where target.bucket.name = '${oci_objectstorage_bucket.etcd_backups.name}'",
  ]
}

resource "oci_identity_user" "etcd_backup_writer" {
  compartment_id = var.tenancy_ocid
  name           = "etcd-backup-writer"
  description    = "Service user for the control plane etcd backup timer (create-only S3-compat access to etcd-backups)"
  email          = var.etcd_backup_user_email
}

resource "oci_identity_group" "etcd_backup_writer" {
  compartment_id = var.tenancy_ocid
  name           = "etcd-backup-writer"
  description    = "Group granting create-only object access to the etcd-backups bucket"
}

resource "oci_identity_user_group_membership" "etcd_backup_writer" {
  user_id  = oci_identity_user.etcd_backup_writer.id
  group_id = oci_identity_group.etcd_backup_writer.id
}

# 只有 OBJECT_CREATE。PutObject 對「還不存在的物件」只需要 OBJECT_CREATE；
# 覆寫要 OBJECT_OVERWRITE、讀要 OBJECT_READ、刪要 OBJECT_DELETE、列出要
# OBJECT_INSPECT，這裡都沒有。分段上傳（multipart）需要 OBJECT_OVERWRITE，
# 所以上傳腳本只用單次 PUT。
resource "oci_identity_policy" "etcd_backup_writer" {
  compartment_id = var.tenancy_ocid
  name           = "etcd-backup-writer-create-only"
  description    = "Create new objects in the etcd-backups bucket; no read, overwrite, delete or list"
  statements = [
    "Allow group ${oci_identity_group.etcd_backup_writer.name} to manage objects in tenancy where all {target.bucket.name = '${oci_objectstorage_bucket.etcd_backups.name}', request.permission = 'OBJECT_CREATE'}",
  ]
}
