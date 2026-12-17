# ──────────────────────────────────────────────
# K8s Control Plane (2 OCPU / 8 GB)
# ──────────────────────────────────────────────

resource "oci_core_instance" "control_plane" {
  availability_domain = data.oci_identity_availability_domains.ads.availability_domains[0].name
  compartment_id      = local.compartment_id
  display_name        = "k8s-control-plane"
  shape               = "VM.Standard.A1.Flex"

  shape_config {
    ocpus         = var.control_plane_ocpus
    memory_in_gbs = var.control_plane_memory_gb
  }

  source_details {
    source_type             = "image"
    source_id               = data.oci_core_images.ubuntu_arm.images[0].id
    boot_volume_size_in_gbs = var.boot_volume_size_gb
  }

  create_vnic_details {
    subnet_id        = oci_core_subnet.public.id
    display_name     = "control-plane-vnic"
    assign_public_ip = false
    hostname_label   = "cp"
    private_ip       = "10.0.0.3"
  }

  metadata = {
    ssh_authorized_keys = var.ssh_public_key
    user_data           = base64encode(file("${path.module}/cloud-init/k8s-control-plane.yaml"))
  }

  agent_config {
    is_management_disabled = false
    is_monitoring_disabled = false
    plugins_config {
      desired_state = "ENABLED"
      name          = "Compute Instance Monitoring"
    }
    plugins_config {
      desired_state = "ENABLED"
      name          = "Bastion"
    }
  }

  # Metadata service v2 only: v2 requires an `Authorization: Bearer Oracle`
  # header, which a plain GET cannot carry. Every in-cluster consumer
  # (instance-principal signer, cloud-init, the OCI agent) already speaks v2.
  instance_options {
    are_legacy_imds_endpoints_disabled = true
  }

  is_pv_encryption_in_transit_enabled = true

  lifecycle {
    ignore_changes = [source_details[0].source_id, metadata]
  }
}

# ──────────────────────────────────────────────
# K8s Workers (1 OCPU / 8 GB each)
# ──────────────────────────────────────────────

resource "oci_core_instance" "worker" {
  count = var.worker_count

  availability_domain = data.oci_identity_availability_domains.ads.availability_domains[0].name
  compartment_id      = local.compartment_id
  display_name        = "k8s-worker-${count.index + 1}"
  shape               = "VM.Standard.A1.Flex"

  shape_config {
    ocpus         = var.worker_ocpus
    memory_in_gbs = var.worker_memory_gb
  }

  source_details {
    source_type             = "image"
    source_id               = data.oci_core_images.ubuntu_arm.images[0].id
    boot_volume_size_in_gbs = var.boot_volume_size_gb
  }

  create_vnic_details {
    subnet_id        = oci_core_subnet.public.id
    display_name     = "worker-${count.index + 1}-vnic"
    assign_public_ip = true
    hostname_label   = "w${count.index + 1}"
  }

  metadata = {
    ssh_authorized_keys = var.ssh_public_key
    user_data           = base64encode(file("${path.module}/cloud-init/k8s-base.yaml"))
  }

  agent_config {
    is_management_disabled = false
    is_monitoring_disabled = false
    plugins_config {
      desired_state = "ENABLED"
      name          = "Compute Instance Monitoring"
    }
    plugins_config {
      desired_state = "ENABLED"
      name          = "Bastion"
    }
  }

  # Metadata service v2 only: v2 requires an `Authorization: Bearer Oracle`
  # header, which a plain GET cannot carry. Every in-cluster consumer
  # (instance-principal signer, cloud-init, the OCI agent) already speaks v2.
  instance_options {
    are_legacy_imds_endpoints_disabled = true
  }

  is_pv_encryption_in_transit_enabled = true

  lifecycle {
    ignore_changes = [source_details[0].source_id, metadata]
  }
}
