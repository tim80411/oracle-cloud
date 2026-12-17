# ──────────────────────────────────────────────
# Backups – PocketID PV data (create-only writer)
# ──────────────────────────────────────────────
#
# Target consumer: k8s-apps 的 apps/pv-backup（pocket-id namespace 的 pv-backup CronJob）。
# 模型同 etcd-backup.tf：寫入憑證只能新增物件；保留期限交給 lifecycle 規則；
# 物件在 pod 裡先用 age 加密，私鑰不在叢集。Customer Secret Key 不在這裡建
# （secret 會進 tfstate），由使用者用 oci CLI 建，直接 pipe 給 k8s-apps 的
# scripts/seal_pv_backup_writer.sh。
#
# 套用：tfstate 與現況有漂移，不要直接 apply；只 target 這個檔案的 7 個資源。
# 計畫檔寫在 repo 外（*.tfplan 沒有被 gitignore），套用後刪掉。
#
#   cd terraform
#   tf-oci plan -out="$TMPDIR/pv-backup.tfplan" \
#     -target=oci_objectstorage_bucket.pv_backups \
#     -target=oci_objectstorage_object_lifecycle_policy.pv_backups \
#     -target=oci_identity_policy.objectstorage_lifecycle_pv_backups \
#     -target=oci_identity_user.pv_backup_writer \
#     -target=oci_identity_group.pv_backup_writer \
#     -target=oci_identity_user_group_membership.pv_backup_writer \
#     -target=oci_identity_policy.pv_backup_writer
#   # 必須看到：Plan: 7 to add, 0 to change, 0 to destroy.（另有 -target 的警告，正常）
#   tf-oci apply "$TMPDIR/pv-backup.tfplan" && rm -f "$TMPDIR/pv-backup.tfplan"

resource "oci_objectstorage_bucket" "pv_backups" {
  compartment_id = local.compartment_id
  namespace      = data.oci_objectstorage_namespace.ns.namespace
  name           = "pv-backups"
  access_type    = "NoPublicAccess"
  storage_tier   = "Standard"
  # 寫入者不能覆寫，所以不會產生舊版本，不需要 versioning
  versioning = "Disabled"
}

# 物件名稱：daily/<app>-<UTC>.tar.zst.age，週日另存 weekly/，每月 1 號另存 monthly/。
resource "oci_objectstorage_object_lifecycle_policy" "pv_backups" {
  namespace = data.oci_objectstorage_namespace.ns.namespace
  bucket    = oci_objectstorage_bucket.pv_backups.name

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

  rules {
    name        = "delete-monthly-after-95d"
    action      = "DELETE"
    time_amount = 95
    time_unit   = "DAYS"
    is_enabled  = true
    target      = "objects"

    object_name_filter {
      inclusion_prefixes = ["monthly/"]
    }
  }

  # pv_backup.py selftest 留下的測試物件（寫入者自己刪不掉，這正是測試要證明的）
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

  depends_on = [oci_identity_policy.objectstorage_lifecycle_pv_backups]
}

resource "oci_identity_policy" "objectstorage_lifecycle_pv_backups" {
  compartment_id = var.tenancy_ocid
  name           = "objectstorage-lifecycle-pv-backups"
  description    = "Let Object Storage lifecycle rules delete expired objects in pv-backups"
  statements = [
    "Allow service objectstorage-${var.region} to manage object-family in tenancy where target.bucket.name = '${oci_objectstorage_bucket.pv_backups.name}'",
  ]
}

resource "oci_identity_user" "pv_backup_writer" {
  compartment_id = var.tenancy_ocid
  name           = "pv-backup-writer"
  description    = "Service user for the in-cluster pocket-id pv-backup CronJob (create-only S3-compat access to pv-backups)"
  email          = var.pv_backup_user_email
}

resource "oci_identity_group" "pv_backup_writer" {
  compartment_id = var.tenancy_ocid
  name           = "pv-backup-writer"
  description    = "Group granting create-only object access to the pv-backups bucket"
}

resource "oci_identity_user_group_membership" "pv_backup_writer" {
  user_id  = oci_identity_user.pv_backup_writer.id
  group_id = oci_identity_group.pv_backup_writer.id
}

# 只有 OBJECT_CREATE（理由見 etcd-backup.tf 同一段）。上傳腳本只用單次 PUT。
resource "oci_identity_policy" "pv_backup_writer" {
  compartment_id = var.tenancy_ocid
  name           = "pv-backup-writer-create-only"
  description    = "Create new objects in the pv-backups bucket; no read, overwrite, delete or list"
  statements = [
    "Allow group ${oci_identity_group.pv_backup_writer.name} to manage objects in tenancy where all {target.bucket.name = '${oci_objectstorage_bucket.pv_backups.name}', request.permission = 'OBJECT_CREATE'}",
  ]
}
