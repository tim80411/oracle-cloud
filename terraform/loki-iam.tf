# ──────────────────────────────────────────────
# Monitoring – Loki dedicated IAM user
# ──────────────────────────────────────────────
#
# Target consumer: Loki running in the K8s cluster.
#
# Replaces the tenancy admin's Customer Secret Key with a dedicated
# IAM user that can only reach the Loki bucket (loki-chunks), so a
# leaked key cannot touch other buckets and can be revoked on its own.

resource "oci_identity_user" "loki" {
  compartment_id = var.tenancy_ocid
  name           = "loki"
  description    = "Service user for Loki (S3-compat access to loki-chunks bucket)"
  email          = var.loki_user_email
}

resource "oci_identity_group" "loki" {
  compartment_id = var.tenancy_ocid
  name           = "loki"
  description    = "Group granting bucket access to the Loki service user"
}

resource "oci_identity_user_group_membership" "loki" {
  user_id  = oci_identity_user.loki.id
  group_id = oci_identity_group.loki.id
}

resource "oci_identity_policy" "loki" {
  compartment_id = var.tenancy_ocid
  name           = "loki-bucket-access"
  description    = "Read/write objects in the loki-chunks bucket"
  statements = [
    "Allow group ${oci_identity_group.loki.name} to read buckets in tenancy where target.bucket.name = '${oci_objectstorage_bucket.loki.name}'",
    "Allow group ${oci_identity_group.loki.name} to manage objects in tenancy where target.bucket.name = '${oci_objectstorage_bucket.loki.name}'",
  ]
}

resource "oci_identity_customer_secret_key" "loki" {
  user_id      = oci_identity_user.loki.id
  display_name = "loki-chunks"
}
