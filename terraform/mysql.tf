# ──────────────────────────────────────────────
# MySQL HeatWave DB System (Always Free)
# ──────────────────────────────────────────────

resource "oci_mysql_mysql_db_system" "vaultwarden" {
  compartment_id      = local.compartment_id
  display_name        = "vaultwarden-mysql"
  shape_name          = "MySQL.Free"
  subnet_id           = oci_core_subnet.private.id
  availability_domain = data.oci_identity_availability_domains.ads.availability_domains[0].name

  admin_username = "admin"
  admin_password = var.mysql_admin_password

  data_storage_size_in_gb = 50

  # prevent_destroy only guards `terraform destroy`; the console and the API can
  # still delete the DB system. Deletion protection closes that path: a delete
  # is refused until this flag is switched off first. If a delete does go
  # through, a final backup is taken and the automatic backups are kept.
  # (Always Free keeps a final backup for 7 days.)
  #
  # backup_policy is deliberately absent: on Always Free the automatic backup
  # plan is fixed (1-day retention, no manual backups, no cross-region copy,
  # no PITR) and the API rejects changes to it.
  deletion_policy {
    is_delete_protected        = true
    final_backup               = "REQUIRE_FINAL_BACKUP"
    automatic_backup_retention = "RETAIN"
  }

  lifecycle {
    prevent_destroy = true
  }
}
