# ──────────────────────────────────────────────
# Security List (K8s nodes — public subnet)
# ──────────────────────────────────────────────

resource "oci_core_security_list" "k8s" {
  compartment_id = local.compartment_id
  vcn_id         = oci_core_vcn.k8s.id
  display_name   = "k8s-security-list"

  # ── Ingress ──

  # Allow all traffic within VCN (node-to-node K8s communication)
  ingress_security_rules {
    protocol    = "all"
    source      = local.vcn_cidr
    source_type = "CIDR_BLOCK"
    stateless   = false
  }

  # Allow HTTP from internet (traffic to the ingress controller)
  ingress_security_rules {
    protocol    = "6" # TCP
    source      = "0.0.0.0/0"
    source_type = "CIDR_BLOCK"
    stateless   = false
    tcp_options {
      min = 80
      max = 80
    }
  }

  # Allow HTTPS from internet
  ingress_security_rules {
    protocol    = "6"
    source      = "0.0.0.0/0"
    source_type = "CIDR_BLOCK"
    stateless   = false
    tcp_options {
      min = 443
      max = 443
    }
  }

  # SSH is intentionally NOT open to the internet.
  # Day-to-day SSH goes over Tailscale (private network, no inbound rule needed).
  # Emergency access goes through the OCI Bastion Service, whose sessions
  # originate inside the VCN and are already allowed by the VCN rule above.

  # ── Egress ──

  # Allow all outbound
  egress_security_rules {
    protocol         = "all"
    destination      = "0.0.0.0/0"
    destination_type = "CIDR_BLOCK"
    stateless        = false
  }
}

# ──────────────────────────────────────────────
# Security List (MySQL — private subnet)
# ──────────────────────────────────────────────

resource "oci_core_security_list" "mysql" {
  compartment_id = local.compartment_id
  vcn_id         = oci_core_vcn.k8s.id
  display_name   = "mysql-security-list"

  # Allow MySQL from VCN (K8s nodes + bastion)
  ingress_security_rules {
    protocol    = "6" # TCP
    source      = local.vcn_cidr
    source_type = "CIDR_BLOCK"
    stateless   = false
    tcp_options {
      min = 3306
      max = 3306
    }
  }

  # Allow all outbound to VCN
  egress_security_rules {
    protocol         = "all"
    destination      = local.vcn_cidr
    destination_type = "CIDR_BLOCK"
    stateless        = false
  }
}
