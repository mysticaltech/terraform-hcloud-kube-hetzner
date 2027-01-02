locals {
  ssh_public_key             = trimspace(var.ssh_public_key)
  ssh_additional_public_keys = [for key in var.ssh_additional_public_keys : trimspace(key) if trimspace(key) != ""]
  ssh_authorized_keys        = concat([local.ssh_public_key], local.ssh_additional_public_keys)

  # ssh_agent_identity is not set if the private key is passed directly, but if ssh agent is used, the public key tells ssh agent which private key to use.
  # For terraforms provisioner.connection.agent_identity, we need the public key as a string.
  ssh_agent_identity = var.ssh_private_key == null ? local.ssh_public_key : null

  # If passed, a key already registered within hetzner is used.
  # Otherwise, a new one will be created by the module.
  hcloud_ssh_key_id = coalesce(var.hcloud_ssh_key_id, try(tostring(hcloud_ssh_key.k3s[0].id), null))

  # if given as a variable, we want to use the given token. This is needed to restore the cluster
  cluster_token = var.cluster_token == null ? random_password.k3s_token.result : var.cluster_token

  node_transport_tailscale_enabled = var.node_transport_mode == "tailscale"
  tailscale_magicdns_domain        = trim(var.tailscale_node_transport.magicdns_domain != null ? var.tailscale_node_transport.magicdns_domain : "", ".")
  tailscale_use_tailnet_for_terraform = (
    local.node_transport_tailscale_enabled &&
    var.tailscale_node_transport.ssh.use_tailnet_for_terraform
  )
  tailscale_pre_terraform_ssh_enabled = (
    local.tailscale_use_tailnet_for_terraform &&
    contains(["cloud_init", "external"], var.tailscale_node_transport.bootstrap_mode)
  )
  tailscale_remote_exec_bootstrap_enabled = (
    local.node_transport_tailscale_enabled &&
    var.tailscale_node_transport.bootstrap_mode == "remote_exec"
  )
  tailscale_cloud_init_bootstrap_enabled = (
    local.node_transport_tailscale_enabled &&
    var.tailscale_node_transport.bootstrap_mode == "cloud_init"
  )
  tailscale_managed_bootstrap_enabled = (
    local.tailscale_remote_exec_bootstrap_enabled ||
    local.tailscale_cloud_init_bootstrap_enabled
  )
  tailscale_auth_mode                        = var.tailscale_node_transport.auth.mode
  tailscale_oauth_static_auth_parameters     = "?ephemeral=${var.tailscale_node_transport.auth.oauth_static_nodes_ephemeral}&preauthorized=${var.tailscale_node_transport.auth.oauth_preauthorized}"
  tailscale_oauth_autoscaler_auth_parameters = "?ephemeral=${var.tailscale_node_transport.auth.oauth_autoscaler_ephemeral}&preauthorized=${var.tailscale_node_transport.auth.oauth_preauthorized}"
  tailscale_auth_value_control_plane = (
    local.tailscale_auth_mode == "auth_key" ? try(coalesce(var.tailscale_control_plane_auth_key, var.tailscale_auth_key), "") :
    local.tailscale_auth_mode == "oauth_client_secret" ? "${try(coalesce(var.tailscale_oauth_client_secret), "")}${local.tailscale_oauth_static_auth_parameters}" :
    ""
  )
  tailscale_auth_value_agent = (
    local.tailscale_auth_mode == "auth_key" ? try(coalesce(var.tailscale_agent_auth_key, var.tailscale_auth_key), "") :
    local.tailscale_auth_mode == "oauth_client_secret" ? "${try(coalesce(var.tailscale_oauth_client_secret), "")}${local.tailscale_oauth_static_auth_parameters}" :
    ""
  )
  tailscale_auth_value_autoscaler = (
    local.tailscale_auth_mode == "auth_key" ? try(coalesce(var.tailscale_autoscaler_auth_key, var.tailscale_auth_key), "") :
    local.tailscale_auth_mode == "oauth_client_secret" ? "${try(coalesce(var.tailscale_oauth_client_secret), "")}${local.tailscale_oauth_autoscaler_auth_parameters}" :
    ""
  )
  tailscale_auth_flag                    = local.tailscale_auth_mode == "external" ? "" : "--auth-key"
  tailscale_accept_routes                = "true"
  tailscale_advertise_node_private_route = local.node_transport_tailscale_enabled && var.tailscale_node_transport.routing.advertise_node_private_routes ? "true" : "false"
  tailscale_enable_ssh                   = var.tailscale_node_transport.ssh.enable_tailscale_ssh ? "true" : "false"
  tailscale_advertise_additional_routes  = var.tailscale_node_transport.routing.advertise_additional_routes

  kubernetes_distribution         = var.kubernetes_distribution
  secrets_encryption_config_file  = local.kubernetes_distribution == "rke2" ? "/etc/rancher/rke2/encryption-config.yaml" : "/etc/rancher/k3s/encryption-config.yaml"
  secrets_encryption_staging_file = "/root/.kube-hetzner-encryption-config.yaml"
  secrets_encryption_config = var.enable_secrets_encryption ? yamlencode({
    apiVersion = "apiserver.config.k8s.io/v1"
    kind       = "EncryptionConfiguration"
    resources = [{
      resources = ["secrets"]
      providers = [
        {
          aescbc = {
            keys = [{
              name   = "key1"
              secret = base64encode(random_password.secrets_encryption_key[0].result)
            }]
          }
        },
        {
          identity = {}
        }
      ]
    }]
  }) : ""
  secrets_encryption_install_script = <<-EOT
set -eu
KH_ENCRYPTION_STAGE="${local.secrets_encryption_staging_file}"
KH_ENCRYPTION_DEST="${local.secrets_encryption_config_file}"
KH_ENCRYPTION_REQUESTED="${var.enable_secrets_encryption}"
KH_ENCRYPTION_ROLE="$${KH_ENCRYPTION_ROLE:-control-plane}"
KH_ENCRYPTION_INSTALLED=0
KH_ENCRYPTION_TMP=""
cleanup_kh_encryption_stage() {
  rm -f "$KH_ENCRYPTION_STAGE"
  if [ -n "$KH_ENCRYPTION_TMP" ]; then
    rm -f "$KH_ENCRYPTION_TMP"
  fi
}
trap cleanup_kh_encryption_stage EXIT
trap 'cleanup_kh_encryption_stage; exit 129' HUP
trap 'cleanup_kh_encryption_stage; exit 130' INT
trap 'cleanup_kh_encryption_stage; exit 143' TERM

case "$KH_ENCRYPTION_ROLE" in
  agent | control-plane) ;;
  *)
    echo "ERROR: unsupported Kubernetes secrets-encryption node role: $KH_ENCRYPTION_ROLE" >&2
    exit 1
    ;;
esac

if [ "$KH_ENCRYPTION_ROLE" = "agent" ]; then
  if [ -s "$KH_ENCRYPTION_STAGE" ]; then
    echo "ERROR: staged Kubernetes secrets-encryption key material must never be present on an agent node." >&2
    exit 1
  fi
else
  kh_selinux_is_active() {
    if [ -r /sys/fs/selinux/enforce ] && [ "$(cat /sys/fs/selinux/enforce)" = "1" ]; then
      return 0
    fi
    command -v getenforce >/dev/null 2>&1 && [ "$(getenforce)" != "Disabled" ]
  }

  relabel_kh_encryption_config() {
    CONFIG_PATH="$1"
    if command -v restorecon >/dev/null 2>&1; then
      if restorecon -F "$CONFIG_PATH"; then
        return
      fi
      if kh_selinux_is_active; then
        echo "ERROR: SELinux is active but restorecon failed for $CONFIG_PATH." >&2
        exit 1
      fi
      echo "Info: SELinux is disabled and restorecon failed; skipping relabel for $CONFIG_PATH."
      return
    fi
    if kh_selinux_is_active; then
      echo "ERROR: SELinux is active but restorecon is unavailable; cannot install $CONFIG_PATH safely." >&2
      exit 1
    fi
    echo "Info: SELinux is disabled and restorecon is unavailable; skipping relabel for $CONFIG_PATH."
  }

  mkdir -p "$(dirname "$KH_ENCRYPTION_DEST")"
  if [ -s "$KH_ENCRYPTION_STAGE" ]; then
    if [ "$KH_ENCRYPTION_REQUESTED" != "true" ]; then
      echo "ERROR: staged Kubernetes secrets-encryption key material exists while encryption is disabled." >&2
      exit 1
    fi
    if [ -e "$KH_ENCRYPTION_DEST" ] && ! cmp -s "$KH_ENCRYPTION_STAGE" "$KH_ENCRYPTION_DEST"; then
      echo "ERROR: automatic Kubernetes secrets-encryption key rotation is not supported. Restore the previous Terraform state/key or perform a staged multi-key Kubernetes rotation before applying." >&2
      exit 1
    fi
    if [ ! -e "$KH_ENCRYPTION_DEST" ]; then
      KH_ENCRYPTION_TMP="$KH_ENCRYPTION_DEST.kube-hetzner-new"
      install -o root -g root -m 0600 "$KH_ENCRYPTION_STAGE" "$KH_ENCRYPTION_TMP"
      relabel_kh_encryption_config "$KH_ENCRYPTION_TMP"
      mv -f "$KH_ENCRYPTION_TMP" "$KH_ENCRYPTION_DEST"
      KH_ENCRYPTION_TMP=""
      relabel_kh_encryption_config "$KH_ENCRYPTION_DEST"
      KH_ENCRYPTION_INSTALLED=1
    else
      chown root:root "$KH_ENCRYPTION_DEST"
      chmod 0600 "$KH_ENCRYPTION_DEST"
      relabel_kh_encryption_config "$KH_ENCRYPTION_DEST"
    fi
  elif [ "$KH_ENCRYPTION_REQUESTED" = "true" ]; then
    if [ ! -e "$KH_ENCRYPTION_DEST" ]; then
      echo "ERROR: Kubernetes secrets encryption is configured, but $KH_ENCRYPTION_DEST and its staged replacement are both missing." >&2
      exit 1
    fi
    chown root:root "$KH_ENCRYPTION_DEST"
    chmod 0600 "$KH_ENCRYPTION_DEST"
    relabel_kh_encryption_config "$KH_ENCRYPTION_DEST"
  elif [ -e "$KH_ENCRYPTION_DEST" ]; then
    echo "ERROR: disabling Kubernetes secrets encryption in place can make existing Secrets unreadable. Keep the existing Terraform state/key or migrate workloads to a new cluster with a new key." >&2
    exit 1
  fi
fi
cleanup_kh_encryption_stage
trap - 0 1 2 15
EOT

  os_update_services_reconcile_script = <<-EOT
set -eu

unit_exists() {
  systemctl list-unit-files --no-legend "$1" 2>/dev/null | awk -v unit="$1" '$1 == unit { found = 1 } END { exit !found }'
}

legacy_cloud_init_masks_health_checker() {
  for cloud_config in \
    /var/lib/cloud/instance/cloud-config.txt \
    /var/lib/cloud/instance/user-data.txt.i
  do
    if [ -f "$cloud_config" ] && \
      grep -Fq 'systemctl mask health-checker.service' "$cloud_config" && \
      ! grep -Fq 'cloud-init-per' "$cloud_config"; then
      return 0
    fi
  done
  return 1
}

install_legacy_health_checker_restore() {
  install -d -m 0755 /usr/local/sbin
  cat > /usr/local/sbin/kube-hetzner-restore-health-checker <<'KH_HEALTH_CHECKER_RESTORE'
#!/bin/sh
set -eu

if ! systemctl list-unit-files --no-legend health-checker.service 2>/dev/null | awk '$1 == "health-checker.service" { found = 1 } END { exit !found }'; then
  exit 0
fi

boot_id=$(cat /proc/sys/kernel/random/boot_id)
checked_boot_id=$(cat /run/kube-hetzner-health-checker-boot-id 2>/dev/null || true)
systemctl unmask health-checker.service
systemctl enable health-checker.service
if [ "$checked_boot_id" != "$boot_id" ]; then
  systemctl start health-checker.service
  systemctl is-active --quiet health-checker.service
fi
systemctl is-enabled --quiet health-checker.service
KH_HEALTH_CHECKER_RESTORE
  chmod 0755 /usr/local/sbin/kube-hetzner-restore-health-checker

  install -d -m 0755 /etc/systemd/system/health-checker.service.d
  cat > /etc/systemd/system/health-checker.service.d/kube-hetzner-boot-marker.conf <<'KH_HEALTH_CHECKER_MARKER'
[Service]
ExecStartPost=/bin/sh -c 'cat /proc/sys/kernel/random/boot_id > /run/kube-hetzner-health-checker-boot-id'
KH_HEALTH_CHECKER_MARKER
  chmod 0644 /etc/systemd/system/health-checker.service.d/kube-hetzner-boot-marker.conf

  install -d -m 0755 /etc/systemd/system/cloud-final.service.d
  cat > /etc/systemd/system/cloud-final.service.d/kube-hetzner-health-checker.conf <<'KH_CLOUD_FINAL_DROPIN'
[Service]
ExecStartPost=/usr/local/sbin/kube-hetzner-restore-health-checker
KH_CLOUD_FINAL_DROPIN
  chmod 0644 /etc/systemd/system/cloud-final.service.d/kube-hetzner-health-checker.conf
  systemctl daemon-reload
  /usr/local/sbin/kube-hetzner-restore-health-checker
}

echo "Restoring transactional boot health checks after Kubernetes provisioning"
if unit_exists health-checker.service; then
  if legacy_cloud_init_masks_health_checker; then
    echo "Installing persistent health-checker repair for legacy cloud-init"
    install_legacy_health_checker_restore
  else
    systemctl unmask health-checker.service
    systemctl enable health-checker.service
    systemctl is-enabled --quiet health-checker.service
  fi
else
  echo "health-checker.service is not installed in this image; skipping restore"
fi

if unit_exists transactional-update.timer; then
  if [ "${var.automatically_upgrade_os}" = "true" ]; then
    echo "Enabling transactional-update.timer"
    systemctl enable --now transactional-update.timer
    systemctl is-enabled --quiet transactional-update.timer
    systemctl is-active --quiet transactional-update.timer
  else
    echo "Disabling transactional-update.timer"
    systemctl disable --now transactional-update.timer
    if systemctl is-enabled --quiet transactional-update.timer || systemctl is-active --quiet transactional-update.timer; then
      echo "ERROR: transactional-update.timer remained enabled or active" >&2
      exit 1
    fi
  fi
else
  echo "transactional-update.timer is not installed in this image; skipping update-policy reconciliation"
fi
EOT

  # k3s endpoint used for agent registration, respects control_plane_endpoint override
  multinetwork_overlay_enabled        = var.multinetwork_mode == "cilium_public_overlay"
  cross_network_transport_enabled     = local.multinetwork_overlay_enabled || local.node_transport_tailscale_enabled
  multi_network_hcloud_split_enabled  = local.multinetwork_overlay_enabled || local.validation_tailscale_has_external_networks
  multinetwork_transport_ipv4_enabled = contains(["ipv4", "dualstack"], var.multinetwork_transport_ip_family)
  multinetwork_transport_ipv6_enabled = contains(["ipv6", "dualstack"], var.multinetwork_transport_ip_family)
  public_endpoint_ipv4_candidate      = !local.multinetwork_overlay_enabled || local.multinetwork_transport_ipv4_enabled
  public_endpoint_ipv6_candidate      = !local.multinetwork_overlay_enabled || local.multinetwork_transport_ipv6_enabled
  multinetwork_cilium_peer_source_cidrs = compact(concat(
    local.multinetwork_transport_ipv4_enabled ? var.multinetwork_cilium_peer_ipv4_cidrs : [],
    local.multinetwork_transport_ipv6_enabled ? var.multinetwork_cilium_peer_ipv6_cidrs : []
  ))
  gateway_api_crds_derived_version    = try(provider::semvers::compare(trimprefix(var.cilium_version, "v"), "1.19.0"), 1) >= 0 ? "v1.4.1" : "v1.2.0"
  gateway_api_crds_version            = trimspace(var.gateway_api_version) != "" ? trimspace(var.gateway_api_version) : local.gateway_api_crds_derived_version
  gateway_api_crds_enabled            = var.cilium_gateway_api_enabled || var.traefik_provider_kubernetes_gateway_enabled
  gateway_api_standard_crd_names      = ["gatewayclasses", "gateways", "httproutes", "referencegrants", "grpcroutes"]
  gateway_api_standard_crds_manifest  = local.gateway_api_crds_enabled ? join("\n---\n", [for name in local.gateway_api_standard_crd_names : data.http.gateway_api_standard_crds[name].response_body]) : ""
  gateway_api_standard_crds_file      = local.gateway_api_crds_enabled ? local.gateway_api_standard_crds_manifest : "# Gateway API CRDs disabled by kube-hetzner\n"
  gateway_api_standard_crds_resources = local.gateway_api_crds_enabled ? ["gateway-api-standard-crds.yaml"] : []
  cilium_routing_mode_effective       = local.cross_network_transport_enabled ? "tunnel" : var.cilium_routing_mode
  cilium_wireguard_effective          = local.multinetwork_overlay_enabled || var.enable_cni_wireguard_encryption
  cilium_mtu_base                     = local.node_transport_tailscale_enabled ? var.tailscale_node_transport.kubernetes.cni_mtu : (local.multinetwork_overlay_enabled ? var.multinetwork_cilium_mtu : (local.use_robot_ccm ? 1350 : 1450))
  cilium_mtu_effective                = var.cni_plugin == "cilium" ? min(local.cilium_mtu_base, [for node in var.extra_robot_nodes : node.mtu]...) : local.cilium_mtu_base

  control_plane_endpoint_host = var.control_plane_endpoint != null ? one(compact(regexall("^(?:https?://)?(?:.*@)?(?:\\[([a-fA-F0-9:]+)\\]|([^:/?#]+))", var.control_plane_endpoint)[0])) : null
  control_plane_private_host  = var.enable_control_plane_load_balancer ? hcloud_load_balancer_network.control_plane.*.ip[0] : module.control_planes[keys(module.control_planes)[0]].private_ipv4_address
  control_plane_public_host = try(coalesce(
    local.control_plane_endpoint_host,
    var.enable_control_plane_load_balancer && var.control_plane_load_balancer_enable_public_network && local.public_endpoint_ipv4_candidate ? hcloud_load_balancer.control_plane.*.ipv4[0] : null,
    var.enable_control_plane_load_balancer && var.control_plane_load_balancer_enable_public_network && local.public_endpoint_ipv6_candidate ? hcloud_load_balancer.control_plane.*.ipv6[0] : null,
    local.public_endpoint_ipv4_candidate ? module.control_planes[keys(module.control_planes)[0]].ipv4_address : null,
    local.public_endpoint_ipv6_candidate ? module.control_planes[keys(module.control_planes)[0]].ipv6_address : null,
  ), null)
  control_plane_public_host_formatted = local.control_plane_public_host != null && provider::assert::ipv6(local.control_plane_public_host) ? "[${local.control_plane_public_host}]" : local.control_plane_public_host
  control_plane_private_endpoint      = "https://${local.control_plane_private_host}:${var.kubernetes_api_port}"
  control_plane_public_endpoint       = var.control_plane_endpoint != null ? var.control_plane_endpoint : (local.control_plane_public_host_formatted == null ? null : "https://${local.control_plane_public_host_formatted}:${var.kubernetes_api_port}")
  tailscale_first_control_plane_host  = local.node_transport_tailscale_enabled ? "${module.control_planes[keys(module.control_planes)[0]].name}.${local.tailscale_magicdns_domain}" : null
  tailscale_control_plane_join_host   = local.node_transport_tailscale_enabled ? module.control_planes[keys(module.control_planes)[0]].private_ipv4_address : null
  tailscale_k3s_join_endpoint         = local.node_transport_tailscale_enabled ? "https://${local.tailscale_control_plane_join_host}:${var.kubernetes_api_port}" : null
  tailscale_rke2_join_endpoint        = local.node_transport_tailscale_enabled ? "https://${local.tailscale_control_plane_join_host}:9345" : null

  # k3s endpoint used for agent registration.
  k3s_endpoint = local.node_transport_tailscale_enabled ? local.tailscale_k3s_join_endpoint : (local.multinetwork_overlay_enabled ? local.control_plane_public_endpoint : local.control_plane_private_endpoint)

  rke2_private_join_endpoint = "https://${local.control_plane_private_host}:9345"
  rke2_public_join_endpoint  = local.control_plane_public_host_formatted == null ? null : "https://${local.control_plane_public_host_formatted}:9345"
  rke2_join_endpoint         = local.node_transport_tailscale_enabled ? local.tailscale_rke2_join_endpoint : (local.multinetwork_overlay_enabled ? local.rke2_public_join_endpoint : local.rke2_private_join_endpoint)

  # Reviewed on 2027-01-02 from upstream release metadata and Helm chart indexes.
  # Unset addon version variables use this matrix; set "latest" only when an
  # install should keep following upstream latest behavior.
  addon_default_versions = {
    hetzner_ccm    = "1.39.3"
    hetzner_csi    = "2.25.0"
    kured          = "1.23.0"
    calico         = "v3.32.4"
    traefik        = "42.4.3"
    nginx          = "4.15.1"
    haproxy        = "1.54.4"
    longhorn       = "v1.12.2"
    csi_driver_smb = "1.20.4"
    cert_manager   = "v1.20.5"
    rancher        = "2.14.3"
  }

  addon_version_inputs = {
    hetzner_ccm    = try(trimspace(var.hetzner_ccm_version), "") == "" ? null : trimspace(var.hetzner_ccm_version)
    hetzner_csi    = try(trimspace(var.hetzner_csi_version), "") == "" ? null : trimspace(var.hetzner_csi_version)
    kured          = try(trimspace(var.kured_version), "") == "" ? null : trimspace(var.kured_version)
    calico         = try(trimspace(var.calico_version), "") == "" ? null : trimspace(var.calico_version)
    traefik        = try(trimspace(var.traefik_version), "") == "" ? null : trimspace(var.traefik_version)
    nginx          = try(trimspace(var.nginx_version), "") == "" ? null : trimspace(var.nginx_version)
    haproxy        = try(trimspace(var.haproxy_version), "") == "" ? null : trimspace(var.haproxy_version)
    longhorn       = try(trimspace(var.longhorn_version), "") == "" ? null : trimspace(var.longhorn_version)
    csi_driver_smb = try(trimspace(var.csi_driver_smb_version), "") == "" ? null : trimspace(var.csi_driver_smb_version)
    cert_manager   = try(trimspace(var.cert_manager_version), "") == "" ? null : trimspace(var.cert_manager_version)
    rancher        = try(trimspace(var.rancher_version), "") == "" ? null : trimspace(var.rancher_version)
  }

  ccm_version = trimprefix(coalesce(
    local.addon_version_inputs.hetzner_ccm == "latest" ? jsondecode(data.http.hetzner_ccm_release[0].response_body).tag_name : local.addon_version_inputs.hetzner_ccm,
    local.addon_default_versions.hetzner_ccm
  ), "v")
  csi_version = trimprefix(coalesce(
    local.addon_version_inputs.hetzner_csi == "latest" && var.enable_hetzner_csi ? jsondecode(data.http.hetzner_csi_release[0].response_body).tag_name : (local.addon_version_inputs.hetzner_csi == "latest" ? null : local.addon_version_inputs.hetzner_csi),
    local.addon_default_versions.hetzner_csi
  ), "v")
  kured_version = coalesce(
    local.addon_version_inputs.kured == "latest" && var.enable_kured ? jsondecode(data.http.kured_release[0].response_body).tag_name : (local.addon_version_inputs.kured == "latest" ? null : local.addon_version_inputs.kured),
    local.addon_default_versions.kured
  )
  calico_version = coalesce(
    local.addon_version_inputs.calico == "latest" && var.cni_plugin == "calico" ? jsondecode(data.http.calico_release[0].response_body).tag_name : (local.addon_version_inputs.calico == "latest" ? null : local.addon_version_inputs.calico),
    local.addon_default_versions.calico
  )
  traefik_version          = local.addon_version_inputs.traefik == "latest" ? "*" : coalesce(local.addon_version_inputs.traefik, local.addon_default_versions.traefik)
  nginx_version            = local.addon_version_inputs.nginx == "latest" ? "*" : coalesce(local.addon_version_inputs.nginx, local.addon_default_versions.nginx)
  haproxy_version          = local.addon_version_inputs.haproxy == "latest" ? "*" : coalesce(local.addon_version_inputs.haproxy, local.addon_default_versions.haproxy)
  longhorn_v2_enabled      = var.longhorn_data_engine != "v1"
  longhorn_default_version = local.longhorn_v2_enabled ? "v1.12.2" : local.addon_default_versions.longhorn
  longhorn_version         = local.addon_version_inputs.longhorn == "latest" ? "*" : coalesce(local.addon_version_inputs.longhorn, local.longhorn_default_version)
  csi_driver_smb_version   = local.addon_version_inputs.csi_driver_smb == "latest" ? "*" : coalesce(local.addon_version_inputs.csi_driver_smb, local.addon_default_versions.csi_driver_smb)
  cert_manager_version     = local.addon_version_inputs.cert_manager == "latest" ? "*" : coalesce(local.addon_version_inputs.cert_manager, local.addon_default_versions.cert_manager)
  rancher_version          = local.addon_version_inputs.rancher == "latest" ? "*" : coalesce(local.addon_version_inputs.rancher, local.addon_default_versions.rancher)

  # Charts before v40 use service.type. Newer charts and floating versions use service.spec.type.
  traefik_service_type_in_spec = try(tonumber(split(".", trimprefix(local.traefik_version, "v"))[0]) >= 40, true)

  kured_manifest_body                     = var.enable_kured ? data.http.kured_manifest[0].response_body : ""
  system_upgrade_controller_manifest_body = var.enable_system_upgrade_controller ? data.http.system_upgrade_controller_manifest[0].response_body : ""
  system_upgrade_controller_crd_body      = var.enable_system_upgrade_controller ? data.http.system_upgrade_controller_crd[0].response_body : ""

  # Determine kured YAML suffix based on version (>= 1.20.0 uses -combined.yaml, < 1.20.0 uses -dockerhub.yaml)
  kured_yaml_suffix = provider::semvers::compare(local.kured_version, "1.20.0") >= 0 ? "combined" : "dockerhub"

  cilium_ipv4_native_routing_cidr = var.cilium_ipv4_native_routing_cidr != null && trimspace(var.cilium_ipv4_native_routing_cidr) != "" ? var.cilium_ipv4_native_routing_cidr : local.cluster_ipv4_cidr_effective

  # Check if the user has set custom DNS servers.
  has_dns_servers = length(var.dns_servers) > 0

  # The conditional lives inside yamldecode() so both branches are strings:
  # `cond ? {} : yamldecode(...)` fails type unification (object({}) vs the
  # decoded object type) for any non-empty registries_config.
  registries_config_user = yamldecode(trimspace(var.registries_config) == "" ? "{}" : var.registries_config)
  embedded_registry_mirror_registries = var.embedded_registry_mirror.enabled ? [
    for registry in var.embedded_registry_mirror.registries : registry
  ] : []
  embedded_registry_mirror_mirrors = {
    for registry in local.embedded_registry_mirror_registries : registry => {}
  }
  registries_config_effective_map = var.embedded_registry_mirror.enabled ? merge(
    local.registries_config_user,
    {
      mirrors = merge(
        local.embedded_registry_mirror_mirrors,
        coalesce(try(local.registries_config_user.mirrors, null), {})
      )
    }
  ) : local.registries_config_user
  registries_config_effective = length(keys(local.registries_config_effective_map)) == 0 ? "" : yamlencode(local.registries_config_effective_map)
  embedded_registry_mirror_server_config = var.embedded_registry_mirror.enabled ? {
    "embedded-registry" = true
  } : {}
  disable_default_registry_endpoint_config = var.embedded_registry_mirror.enabled && var.embedded_registry_mirror.disable_default_endpoint ? {
    "disable-default-registry-endpoint" = true
  } : {}

  # Bit size of the "network_ipv4_cidr".
  network_size = 32 - split("/", var.network_ipv4_cidr)[1]

  # Bit size of each subnet
  subnet_size = local.network_size - log(var.subnet_count, 2)

  # Separate out IPv4 and IPv6 DNS hosts.
  dns_servers_ipv4 = [for ip in var.dns_servers : ip if provider::assert::ipv4(ip)]
  dns_servers_ipv6 = [for ip in var.dns_servers : ip if provider::assert::ipv6(ip)]

  is_ref_myipv4_used = (
    contains(coalesce(var.firewall_kube_api_source, []), var.myipv4_ref) ||
    contains(coalesce(var.firewall_ssh_source, []), var.myipv4_ref) ||
    contains(flatten([
      for rule in var.extra_firewall_rules : concat(lookup(rule, "source_ips", []), lookup(rule, "destination_ips", []))
    ]), var.myipv4_ref)
  )
  my_public_ipv4      = try(trimspace(data.http.my_ipv4[0].response_body), null)
  my_public_ipv4_cidr = can(cidrhost("${local.my_public_ipv4}/32", 0)) ? "${local.my_public_ipv4}/32" : null

  use_robot_ccm = var.enable_robot_ccm && var.robot_user != "" && var.robot_password != ""
  # Key of the kube_system_secret-items is the name of the Secret. Values of those items are the key-value pairs of Secret.
  kube_system_secrets = {
    "hcloud" = merge(
      {
        "token"   = var.hcloud_token,
        "network" = data.hcloud_network.k3s.name
      },
      local.use_robot_ccm ? {
        "robot-user"     = var.robot_user,
        "robot-password" = var.robot_password
      } : {}
    ),
    "hcloud-csi" = { "token" = var.hcloud_token }
  }

  additional_kubernetes_install_environment = join("\n",
    [
      for var_name, var_value in var.additional_kubernetes_install_environment :
      "${var_name}=\"${var_value}\""
    ]
  )
  install_additional_kubernetes_environment = <<-EOT
  cat >> /etc/environment <<EOF
  ${local.additional_kubernetes_install_environment}
  EOF
  set -a; source /etc/environment; set +a;
  EOT

  install_system_alias = <<-EOT
  cat > /etc/profile.d/00-alias.sh <<EOF
  alias k=kubectl
  EOF
  EOT

  install_kubectl_bash_completion = <<-EOT
  cat > /etc/bash_completion.d/kubectl <<EOF
  if command -v kubectl >/dev/null; then
    source <(kubectl completion bash)
    complete -o default -F __start_kubectl k
  fi
  EOF
  EOT

  tailscale_bootstrap_script_template = <<-EOT
  set -euo pipefail

  TS_VERSION='${var.tailscale_node_transport.version}'
  TS_AUTH_MODE='${local.tailscale_auth_mode}'
  TS_AUTH_FLAG='${local.tailscale_auth_flag}'
  TS_AUTH_VALUE_B64='__KH_TAILSCALE_AUTH_VALUE_B64__'
  TS_AUTH_VALUE="$(printf '%s' "$TS_AUTH_VALUE_B64" | base64 -d)"
  TS_HOSTNAME='__KH_TAILSCALE_HOSTNAME__'
  TS_ADVERTISE_TAGS='__KH_TAILSCALE_TAGS__'
  TS_ACCEPT_ROUTES='${local.tailscale_accept_routes}'
  TS_ADVERTISE_ROUTES='__KH_TAILSCALE_ADVERTISE_ROUTES__'
  TS_ADVERTISE_NODE_PRIVATE_ROUTE='__KH_TAILSCALE_ADVERTISE_NODE_PRIVATE_ROUTE__'
  TS_PRIVATE_ROUTE_PROBE='__KH_TAILSCALE_PRIVATE_ROUTE_PROBE__'
  TS_ENABLE_SSH='${local.tailscale_enable_ssh}'
  TS_TMPDIR=""
  TS_AUTH_FILE=""

  cleanup_tailscale_bootstrap() {
    if [ -n "$TS_AUTH_FILE" ]; then
      rm -f "$TS_AUTH_FILE"
    fi
    if [ -n "$TS_TMPDIR" ]; then
      rm -rf "$TS_TMPDIR"
    fi
  }
  trap cleanup_tailscale_bootstrap EXIT

  install_tailscale_static() {
    if command -v tailscale >/dev/null 2>&1 && command -v tailscaled >/dev/null 2>&1; then
      return 0
    fi

    case "$(uname -m)" in
      x86_64|amd64) TS_ARCH="amd64" ;;
      aarch64|arm64) TS_ARCH="arm64" ;;
      *) echo "Unsupported Tailscale architecture: $(uname -m)" >&2; exit 1 ;;
    esac

    if [ "$TS_VERSION" = "latest" ]; then
      TS_URL="https://pkgs.tailscale.com/stable/tailscale_latest_$${TS_ARCH}.tgz"
    else
      TS_URL="https://pkgs.tailscale.com/stable/tailscale_$${TS_VERSION}_$${TS_ARCH}.tgz"
    fi

    TS_TMPDIR="$(mktemp -d)"
    curl -fsSL "$TS_URL" -o "$TS_TMPDIR/tailscale.tgz"
    tar -xzf "$TS_TMPDIR/tailscale.tgz" -C "$TS_TMPDIR"
    TS_DIR="$(find "$TS_TMPDIR" -maxdepth 1 -type d -name 'tailscale_*' | head -n 1)"
    if [ -z "$TS_DIR" ]; then
      echo "Unable to find extracted Tailscale directory" >&2
      exit 1
    fi

    install -m 0755 "$TS_DIR/tailscale" /usr/local/bin/tailscale
    install -m 0755 "$TS_DIR/tailscaled" /usr/local/sbin/tailscaled
    mkdir -p /var/lib/tailscale

    cat >/etc/systemd/system/tailscaled.service <<'EOF'
  [Unit]
  Description=Tailscale node agent
  Documentation=https://tailscale.com/kb/
  Wants=network-online.target
  After=network-online.target

  [Service]
  Type=notify
  ExecStartPre=/sbin/modprobe tun
  ExecStart=/usr/local/sbin/tailscaled --state=/var/lib/tailscale/tailscaled.state --socket=/run/tailscale/tailscaled.sock --port=41641
  ExecStopPost=/usr/local/bin/tailscaled --cleanup
  Restart=on-failure
  RuntimeDirectory=tailscale
  RuntimeDirectoryMode=0755
  StateDirectory=tailscale
  StateDirectoryMode=0700

  [Install]
  WantedBy=multi-user.target
  EOF

    systemctl daemon-reload
    systemctl enable --now tailscaled
  }

  tailscale_is_running() {
    tailscale status --json 2>/dev/null | grep -q '"BackendState"[[:space:]]*:[[:space:]]*"Running"'
  }

  install_tailscale_static
  timeout 120 bash -c 'until systemctl is-active --quiet tailscaled; do sleep 2; done'

  if [ "$TS_ADVERTISE_NODE_PRIVATE_ROUTE" = "true" ]; then
    TS_NODE_PRIVATE_IP="$(ip -4 route get "$TS_PRIVATE_ROUTE_PROBE" 2>/dev/null | awk '{for (i=1; i<=NF; i++) if ($i == "src") {print $(i+1); exit}}')"
    if [ -z "$TS_NODE_PRIVATE_IP" ]; then
      echo "Unable to discover private IPv4 used to reach $TS_PRIVATE_ROUTE_PROBE for Tailscale route advertisement" >&2
      exit 1
    fi
    TS_NODE_PRIVATE_ROUTE="$TS_NODE_PRIVATE_IP/32"
    if [ -n "$TS_ADVERTISE_ROUTES" ]; then
      TS_ADVERTISE_ROUTES="$TS_NODE_PRIVATE_ROUTE,$TS_ADVERTISE_ROUTES"
    else
      TS_ADVERTISE_ROUTES="$TS_NODE_PRIVATE_ROUTE"
    fi
  fi

  if [ -n "$TS_ADVERTISE_ROUTES" ]; then
    cat >/etc/sysctl.d/99-kube-hetzner-tailscale-router.conf <<'EOF'
  net.ipv4.ip_forward = 1
  net.ipv6.conf.all.forwarding = 1
  EOF
    sysctl --system >/dev/null
  fi

  TS_RUNNING="false"
  if tailscale_is_running; then
    TS_RUNNING="true"
  fi

  if [ "$TS_RUNNING" != "true" ]; then
    if [ "$TS_AUTH_MODE" = "external" ]; then
      echo "Tailscale auth.mode=external but node is not already logged in" >&2
      exit 1
    fi
    if [ -z "$TS_AUTH_VALUE" ]; then
      echo "Missing Tailscale auth value for $TS_AUTH_MODE" >&2
      exit 1
    fi
  fi

  UP_ARGS=(
    "--reset"
    "--hostname=$TS_HOSTNAME"
    "--accept-routes=$TS_ACCEPT_ROUTES"
    "--accept-dns=false"
  )
  if [ "$TS_AUTH_MODE" != "external" ] && [ -n "$TS_AUTH_VALUE" ]; then
    TS_AUTH_FILE="$(mktemp /run/kube-hetzner-tailscale-auth.XXXXXX)"
    chmod 0600 "$TS_AUTH_FILE"
    printf '%s' "$TS_AUTH_VALUE" > "$TS_AUTH_FILE"
    UP_ARGS+=("$TS_AUTH_FLAG=file:$TS_AUTH_FILE")
  fi
  if [ -n "$TS_ADVERTISE_TAGS" ]; then
    UP_ARGS+=("--advertise-tags=$TS_ADVERTISE_TAGS")
  fi
  if [ -n "$TS_ADVERTISE_ROUTES" ]; then
    UP_ARGS+=("--advertise-routes=$TS_ADVERTISE_ROUTES")
    UP_ARGS+=("--snat-subnet-routes=false")
  fi
  if [ "$TS_ENABLE_SSH" = "true" ]; then
    UP_ARGS+=("--ssh")
  fi
  tailscale up "$${UP_ARGS[@]}"

  timeout 180 bash -c 'until tailscale ip -4 >/dev/null 2>&1; do sleep 2; done'
  EOT

  tailscale_bootstrap_script_static_control_plane_by_node = {
    for node_key, _ in local.control_plane_nodes :
    node_key => replace(
      replace(
        replace(
          replace(
            replace(
              replace(local.tailscale_bootstrap_script_template, "__KH_TAILSCALE_TAGS__", join(",", var.tailscale_node_transport.auth.advertise_tags_control_plane)),
              "__KH_TAILSCALE_AUTH_VALUE_B64__",
              base64encode(local.tailscale_auth_value_control_plane)
            ),
            "__KH_TAILSCALE_ADVERTISE_ROUTES__",
            join(",", local.tailscale_advertise_additional_routes)
          ),
          "__KH_TAILSCALE_ADVERTISE_NODE_PRIVATE_ROUTE__",
          local.tailscale_advertise_node_private_route
        ),
        "__KH_TAILSCALE_PRIVATE_ROUTE_PROBE__",
        local.network_gw_ipv4_by_network_id[local.control_plane_primary_network_id_by_node[node_key]]
      ),
      "TS_HOSTNAME='__KH_TAILSCALE_HOSTNAME__'",
      "TS_HOSTNAME=\"$(hostname -s)\""
    )
  }
  tailscale_bootstrap_script_static_agent_by_node = {
    for node_key, _ in local.agent_nodes :
    node_key => replace(
      replace(
        replace(
          replace(
            replace(
              replace(local.tailscale_bootstrap_script_template, "__KH_TAILSCALE_TAGS__", join(",", var.tailscale_node_transport.auth.advertise_tags_agent)),
              "__KH_TAILSCALE_AUTH_VALUE_B64__",
              base64encode(local.tailscale_auth_value_agent)
            ),
            "__KH_TAILSCALE_ADVERTISE_ROUTES__",
            join(",", local.tailscale_advertise_additional_routes)
          ),
          "__KH_TAILSCALE_ADVERTISE_NODE_PRIVATE_ROUTE__",
          local.tailscale_advertise_node_private_route
        ),
        "__KH_TAILSCALE_PRIVATE_ROUTE_PROBE__",
        local.network_gw_ipv4_by_network_id[local.agent_primary_network_id_by_node[node_key]]
      ),
      "TS_HOSTNAME='__KH_TAILSCALE_HOSTNAME__'",
      "TS_HOSTNAME=\"$(hostname -s)\""
    )
  }
  tailscale_bootstrap_script_autoscaler_by_index = {
    for index, nodepool in var.autoscaler_nodepools :
    index => replace(
      replace(
        replace(
          replace(
            replace(
              replace(local.tailscale_bootstrap_script_template, "__KH_TAILSCALE_TAGS__", join(",", var.tailscale_node_transport.auth.advertise_tags_autoscaler)),
              "__KH_TAILSCALE_AUTH_VALUE_B64__",
              base64encode(local.tailscale_auth_value_autoscaler)
            ),
            "__KH_TAILSCALE_ADVERTISE_ROUTES__",
            join(",", local.tailscale_advertise_additional_routes)
          ),
          "__KH_TAILSCALE_ADVERTISE_NODE_PRIVATE_ROUTE__",
          local.tailscale_advertise_node_private_route
        ),
        "__KH_TAILSCALE_PRIVATE_ROUTE_PROBE__",
        local.network_gw_ipv4_by_network_id[local.autoscaler_effective_network_id_by_index[index] == 0 ? data.hcloud_network.k3s.id : local.autoscaler_effective_network_id_by_index[index]]
      ),
      "TS_HOSTNAME='__KH_TAILSCALE_HOSTNAME__'",
      "TS_HOSTNAME=\"$(curl -fsS --max-time 2 http://169.254.169.254/hetzner/v1/metadata/hostname 2>/dev/null || hostname -s)\""
    )
  }

  private_default_route_repair_script = join("\n", [
    "# Ensure persistent private-network default route (Hetzner DHCP change Aug 11, 2025)",
    "set +e  # Allow idempotent network adjustments",
    "METRIC=30000",
    "if [ -z \"$${KH_NETWORK_IPV4_CIDR:-}\" ]; then KH_NETWORK_IPV4_CIDR=\"${var.network_ipv4_cidr}\"; fi",
    "if [ -z \"$${KH_NETWORK_GW_IPV4:-}\" ]; then KH_NETWORK_GW_IPV4=\"${local.network_gw_ipv4}\"; fi",
    "",
    "# Determine the private interface dynamically (no hardcoded eth1)",
    "PRIV_IF=$(ip -4 route show \"$KH_NETWORK_IPV4_CIDR\" 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i==\"dev\"){print $(i+1); exit}}' | head -n 1)",
    "if [ -z \"$PRIV_IF\" ]; then",
    "  ROUTE_LINE=$(ip -4 route get \"$KH_NETWORK_GW_IPV4\" 2>/dev/null)",
    "  if [ -n \"$ROUTE_LINE\" ] && ! echo \"$ROUTE_LINE\" | grep -q ' via '; then",
    "    PRIV_IF=$(echo \"$ROUTE_LINE\" | awk '{for(i=1;i<=NF;i++) if($i==\"dev\"){print $(i+1); exit}}' | head -n 1)",
    "  fi",
    "fi",
    "if [ -n \"$PRIV_IF\" ]; then",
    "  if systemctl is-active --quiet NetworkManager; then",
    "    NM_CONN=$(nmcli -g GENERAL.CONNECTION device show \"$PRIV_IF\" 2>/dev/null | head -1)",
    "    if [ -n \"$NM_CONN\" ]; then",
    "      # Persist a default route via the private gateway with higher metric than public NICs",
    "      ROUTE_READY=0",
    "      ROUTE_LINE=$(nmcli -g ipv4.routes connection show \"$NM_CONN\" | tr ',' '\\n' | awk -v gw=\"$KH_NETWORK_GW_IPV4\" '$1==\"0.0.0.0/0\" && $2==gw{print $0; exit}')",
    "      if [ -n \"$ROUTE_LINE\" ]; then",
    "        CUR_ROUTE_METRIC=$(echo \"$ROUTE_LINE\" | awk '{print $3}')",
    "        if [ -z \"$CUR_ROUTE_METRIC\" ] || [ \"$CUR_ROUTE_METRIC\" != \"$METRIC\" ]; then",
    "          nmcli connection modify \"$NM_CONN\" -ipv4.routes \"$ROUTE_LINE\" >/dev/null 2>&1 || true",
    "          if nmcli connection modify \"$NM_CONN\" +ipv4.routes \"0.0.0.0/0 $KH_NETWORK_GW_IPV4 $METRIC\" >/dev/null 2>&1; then",
    "            ROUTE_READY=1",
    "          else",
    "            echo \"Warning: Failed to update default route metric on $PRIV_IF. Node may be affected by Hetzner DHCP changes.\" >&2",
    "          fi",
    "        else",
    "          ROUTE_READY=1",
    "        fi",
    "      else",
    "        if nmcli connection modify \"$NM_CONN\" +ipv4.routes \"0.0.0.0/0 $KH_NETWORK_GW_IPV4 $METRIC\" >/dev/null 2>&1; then",
    "          ROUTE_READY=1",
    "        else",
    "          echo \"Warning: Failed to persist default route on $PRIV_IF. Node may be affected by Hetzner DHCP changes.\" >&2",
    "        fi",
    "      fi",
    "      if [ \"$ROUTE_READY\" -eq 1 ]; then",
    "        nmcli connection modify \"$NM_CONN\" ipv4.never-default yes >/dev/null 2>&1 || true",
    "        nmcli connection modify \"$NM_CONN\" ipv6.never-default yes >/dev/null 2>&1 || true",
    "        nmcli connection modify \"$NM_CONN\" ipv4.route-metric $METRIC >/dev/null 2>&1 || true",
    "        nmcli connection up \"$NM_CONN\" >/dev/null 2>&1 || true",
    "      fi",
    "    fi",
    "  fi",
    "  # Runtime guard to cover current leases before dispatcher hooks fire",
    "  EXISTING_RT=$(ip -4 route show default dev \"$PRIV_IF\" | awk -v gw=\"$KH_NETWORK_GW_IPV4\" '$3==gw{print $0; exit}')",
    "  if [ -n \"$EXISTING_RT\" ]; then",
    "    CUR_RT_METRIC=$(echo \"$EXISTING_RT\" | awk 'match($0,/metric ([0-9]+)/,m){print m[1]}')",
    "    if [ -z \"$CUR_RT_METRIC\" ] || [ \"$CUR_RT_METRIC\" != \"$METRIC\" ]; then",
    "      ip -4 route change default via \"$KH_NETWORK_GW_IPV4\" dev \"$PRIV_IF\" metric $METRIC 2>/dev/null || true",
    "    fi",
    "  else",
    "    ip -4 route add default via \"$KH_NETWORK_GW_IPV4\" dev \"$PRIV_IF\" metric $METRIC 2>/dev/null || true",
    "  fi",
    "else",
    "  echo \"Info: Unable to identify interface that reaches $KH_NETWORK_GW_IPV4; skipping private default route setup.\"",
    "fi",
    "",
    "set -e"
  ])

  metadata_route_repair_script = <<-EOT
set -eu
METADATA_IP=169.254.169.254
PUBLIC_GW=172.31.1.1
METADATA_METRIC=100
DESIRED_ROUTE="$METADATA_IP/32 $PUBLIC_GW $METADATA_METRIC"

# Healthy public nodes need no profile or runtime-route mutation. Retry briefly
# so one transient metadata response cannot trigger an unnecessary profile
# rewrite on an otherwise healthy node.
for ATTEMPT in 1 2 3; do
  if curl -fsS --connect-timeout 2 --max-time 5 \
    "http://$METADATA_IP/hetzner/v1/metadata/instance-id" >/dev/null; then
    echo "Hetzner metadata is already reachable; no route repair needed."
    exit 0
  fi
  [ "$ATTEMPT" -eq 3 ] || sleep 1
done

# The public gateway is valid only when it is directly connected. A route that
# contains "via" is an indirect private/default path and must never be treated
# as proof that this node has public IPv4 connectivity.
PUBLIC_ROUTE=$(ip -4 route get "$PUBLIC_GW" 2>/dev/null || true)
case "$PUBLIC_ROUTE" in
  ""|*" via "*)
    echo "Info: no directly connected public IPv4 gateway; leaving $METADATA_IP routing unchanged."
    exit 0
    ;;
esac

PUB_IF=$(printf '%s\n' "$PUBLIC_ROUTE" | awk '{for (i = 1; i <= NF; i++) if ($i == "dev") {print $(i + 1); exit}}')
if [ -z "$PUB_IF" ] || ! ip -o -4 addr show dev "$PUB_IF" scope global | grep -q ' inet '; then
  echo "Info: the directly connected gateway has no public IPv4 interface; leaving $METADATA_IP routing unchanged."
  exit 0
fi

if ! systemctl is-active --quiet NetworkManager; then
  echo "ERROR: NetworkManager is not active; cannot persist the Hetzner metadata route." >&2
  exit 1
fi

PUB_UUID=$(nmcli -g GENERAL.CON-UUID device show "$PUB_IF" 2>/dev/null | head -n 1)
if [ -z "$PUB_UUID" ] || [ "$PUB_UUID" = "--" ]; then
  echo "ERROR: no active NetworkManager connection UUID found for $PUB_IF." >&2
  exit 1
fi

# Remove every persisted route for this destination before adding the exact
# desired tuple. This converges stale gateway/metric/table variants and cannot
# accumulate duplicates across repeated cloud-init or manual repair runs.
PERSISTED_ROUTES=$(nmcli -g ipv4.routes connection show "$PUB_UUID" 2>/dev/null || true)
printf '%s\n' "$PERSISTED_ROUTES" | tr ',' '\n' | while IFS= read -r ROUTE; do
  ROUTE=$(printf '%s\n' "$ROUTE" | awk '{$1=$1; print}')
  case "$ROUTE" in
    "$METADATA_IP/32"*)
      nmcli connection modify "$PUB_UUID" -ipv4.routes "$ROUTE"
      ;;
  esac
done
nmcli connection modify "$PUB_UUID" +ipv4.routes "$DESIRED_ROUTE"
nmcli device reapply "$PUB_IF"

ip -4 route replace "$METADATA_IP/32" via "$PUBLIC_GW" dev "$PUB_IF" onlink metric "$METADATA_METRIC"
SELECTED_ROUTE=$(ip -4 route get "$METADATA_IP" 2>/dev/null || true)
case "$SELECTED_ROUTE" in
  "$METADATA_IP via $PUBLIC_GW dev $PUB_IF "*) ;;
  *)
    echo "ERROR: metadata route postcondition failed: $SELECTED_ROUTE" >&2
    exit 1
    ;;
esac

for ATTEMPT in 1 2 3 4 5 6 7 8 9 10; do
  if curl -fsS --interface "$PUB_IF" --connect-timeout 2 --max-time 5 \
    "http://$METADATA_IP/hetzner/v1/metadata/instance-id" >/dev/null; then
    exit 0
  fi
  sleep 2
done
echo "ERROR: Hetzner metadata remained unreachable through $PUB_IF after route repair." >&2
exit 1
EOT

  common_pre_install_k3s_commands = concat(
    [
      "set -ex",
      # rename the private network interface to eth1
      "/etc/cloud/rename_interface.sh",
      # prepare the k3s config directory
      "mkdir -p /etc/rancher/k3s",
      local.secrets_encryption_install_script,
      # The guard uses nounset internally; preserve v3.1 hook semantics.
      "set +u",
      # move the config file into place and adjust permissions
      "[ -f /tmp/config.yaml ] && mv /tmp/config.yaml /etc/rancher/k3s/config.yaml",
      "chmod 0600 /etc/rancher/k3s/config.yaml",
      # if the server has already been initialized just stop here
      "[ -e /etc/rancher/k3s/k3s.yaml ] && exit 0",
      local.install_additional_kubernetes_environment,
      local.install_system_alias,
      local.install_kubectl_bash_completion,
    ],
    local.has_dns_servers ? [
      join("\n", compact([
        "# Wait for NetworkManager to be ready",
        "if ! timeout 60 bash -c 'until systemctl is-active --quiet NetworkManager; do echo \"Waiting for NetworkManager to be ready...\"; sleep 2; done'; then",
        "  echo \"ERROR: NetworkManager is not active after timeout\" >&2",
        "  exit 0  # Don't fail cloud-init",
        "fi",
        "# Get the default interface",
        "IFACE=$(ip route show default 2>/dev/null | awk '/^default/ && /dev/ {for(i=1;i<=NF;i++) if($i==\"dev\") {print $(i+1); exit}}')",
        "if [ -z \"$IFACE\" ]; then",
        "  # Fallback: try to get any interface that's up and has an IP",
        "  IFACE=$(ip route show 2>/dev/null | awk '!/^default/ && /dev/ {for(i=1;i<=NF;i++) if($i==\"dev\") {print $(i+1); exit}}')",
        "fi",
        "if [ -n \"$IFACE\" ]; then",
        "  CONNECTION=$(nmcli -g GENERAL.CONNECTION device show \"$IFACE\" 2>/dev/null | head -1)",
        "  if [ -n \"$CONNECTION\" ]; then",
        "    # Disable auto-DNS for both protocols when custom DNS servers are provided",
        "    nmcli con mod \"$CONNECTION\" ipv4.ignore-auto-dns yes ipv6.ignore-auto-dns yes",
        length(local.dns_servers_ipv4) > 0 ? "    nmcli con mod \"$CONNECTION\" ipv4.dns ${join(",", local.dns_servers_ipv4)}" : "",
        length(local.dns_servers_ipv6) > 0 ? "    nmcli con mod \"$CONNECTION\" ipv6.dns ${join(",", local.dns_servers_ipv6)}" : "",
        "  fi",
        "fi"
      ]))
    ] : [],
    local.has_dns_servers ? ["systemctl restart NetworkManager"] : [],
    [local.private_default_route_repair_script],
    # User-defined commands to execute just before installing k3s.
    var.preinstall_exec,
    # Wait for a successful connection to the internet.
    ["timeout 180s /bin/sh -c 'while ! ping -c 1 ${var.address_for_connectivity_test} >/dev/null 2>&1; do echo \"Ready for k3s installation, waiting for a successful connection to the internet...\"; sleep 5; done; echo Connected'"]
  )

  common_pre_install_rke2_commands = concat(
    [
      "set -ex",
      # rename the private network interface to eth1
      "/etc/cloud/rename_interface.sh",
      # prepare the rke2 config directory
      "mkdir -p /etc/rancher/rke2",
      local.secrets_encryption_install_script,
      # The guard uses nounset internally; preserve v3.1 hook semantics.
      "set +u",
      # move the config file into place and adjust permissions
      "[ -f /tmp/config.yaml ] && mv /tmp/config.yaml /etc/rancher/rke2/config.yaml",
      "chmod 0600 /etc/rancher/rke2/config.yaml",
      # if the server has already been initialized just stop here
      "[ -e /etc/rancher/rke2/rke2.yaml ] && exit 0",
      local.install_additional_kubernetes_environment,
      local.install_system_alias,
      local.install_kubectl_bash_completion,
    ],
    local.has_dns_servers ? [
      join("\n", compact([
        "# Wait for NetworkManager to be ready",
        "if ! timeout 60 bash -c 'until systemctl is-active --quiet NetworkManager; do echo \"Waiting for NetworkManager to be ready...\"; sleep 2; done'; then",
        "  echo \"ERROR: NetworkManager is not active after timeout\" >&2",
        "  exit 0  # Don't fail cloud-init",
        "fi",
        "# Get the default interface",
        "IFACE=$(ip route show default 2>/dev/null | awk '/^default/ && /dev/ {for(i=1;i<=NF;i++) if($i==\"dev\") {print $(i+1); exit}}')",
        "if [ -z \"$IFACE\" ]; then",
        "  # Fallback: try to get any interface that's up and has an IP",
        "  IFACE=$(ip route show 2>/dev/null | awk '!/^default/ && /dev/ {for(i=1;i<=NF;i++) if($i==\"dev\") {print $(i+1); exit}}')",
        "fi",
        "if [ -n \"$IFACE\" ]; then",
        "  CONNECTION=$(nmcli -g GENERAL.CONNECTION device show \"$IFACE\" 2>/dev/null | head -1)",
        "  if [ -n \"$CONNECTION\" ]; then",
        "    nmcli con mod \"$CONNECTION\" ipv4.ignore-auto-dns yes ipv6.ignore-auto-dns yes",
        length(local.dns_servers_ipv4) > 0 ? "    nmcli con mod \"$CONNECTION\" ipv4.dns ${join(",", local.dns_servers_ipv4)}" : "",
        length(local.dns_servers_ipv6) > 0 ? "    nmcli con mod \"$CONNECTION\" ipv6.dns ${join(",", local.dns_servers_ipv6)}" : "",
        "  fi",
        "fi"
      ]))
    ] : [],
    local.has_dns_servers ? ["systemctl restart NetworkManager"] : [],
    [local.private_default_route_repair_script],
    # User-defined commands to execute just before installing rke2.
    var.preinstall_exec,
    # Wait for a successful connection to the internet.
    ["timeout 180s /bin/sh -c 'while ! ping -c 1 ${var.address_for_connectivity_test} >/dev/null 2>&1; do echo \"Ready for rke2 installation, waiting for a successful connection to the internet...\"; sleep 5; done; echo Connected'"]
  )

  common_pre_install_k8s_commands = var.kubernetes_distribution == "rke2" ? local.common_pre_install_rke2_commands : local.common_pre_install_k3s_commands

  common_post_install_k3s_commands = concat(var.postinstall_exec, ["restorecon -v /usr/local/bin/k3s"])
  common_post_install_rke2_commands = concat(var.postinstall_exec, [<<-EOT
if command -v restorecon >/dev/null 2>&1; then
  [ -f /usr/local/bin/rke2 ] && restorecon -v /usr/local/bin/rke2 || true
  if [ -f /opt/rke2/bin/rke2 ]; then
    SELINUX_ACTIVE=false
    if command -v getenforce >/dev/null 2>&1; then
      [ "$(getenforce)" = "Disabled" ] || SELINUX_ACTIVE=true
    elif command -v selinuxenabled >/dev/null 2>&1 && selinuxenabled; then
      echo "ERROR: SELinux is active but getenforce is unavailable" >&2
      exit 1
    fi

    if [ "$SELINUX_ACTIVE" = true ]; then
      if ! command -v semanage >/dev/null 2>&1; then
        echo "ERROR: semanage is required to confine RKE2 installed under /opt" >&2
        exit 1
      fi
      if ! semanage fcontext -a -t container_runtime_exec_t '/opt/rke2/bin/rke2' 2>/dev/null; then
        if ! semanage fcontext -m -t container_runtime_exec_t '/opt/rke2/bin/rke2'; then
          echo "ERROR: failed to persist the RKE2 SELinux file-context mapping" >&2
          exit 1
        fi
      fi
      restorecon -v /opt/rke2/bin/rke2
      RKE2_CONTEXT=$(stat -c '%C' /opt/rke2/bin/rke2 2>/dev/null || true)
      case "$RKE2_CONTEXT" in
        *:container_runtime_exec_t:*) ;;
        *)
          echo "ERROR: /opt/rke2/bin/rke2 is not labeled container_runtime_exec_t" >&2
          exit 1
          ;;
      esac
    else
      restorecon -v /opt/rke2/bin/rke2 || true
    fi
  fi
  [ -d /var/lib/rancher/rke2 ] && restorecon -RF /var/lib/rancher/rke2 || true
else
  echo "restorecon not available; skipping RKE2 relabel"
fi
EOT
  ])
  common_post_install_k8s_commands = var.kubernetes_distribution == "rke2" ? local.common_post_install_rke2_commands : local.common_post_install_k3s_commands

  kustomization_backup_yaml = yamlencode({
    apiVersion = "kustomize.config.k8s.io/v1beta1"
    kind       = "Kustomization"
    resources = concat(
      var.enable_kured ? ["kured-base.yaml"] : [],
      var.enable_system_upgrade_controller ? [
        "system-upgrade-controller.yaml",
        "system-upgrade-controller-crd.yaml"
      ] : [],
      ["hcloud-ccm-helm.yaml"],
      local.gateway_api_standard_crds_resources,
      var.enable_load_balancer_monitoring ? ["load_balancer_monitoring.yaml"] : [],
      var.enable_hetzner_csi ? ["hcloud-csi.yaml"] : [],
      lookup(local.ingress_controller_install_resources, var.ingress_controller, []),
      local.kubernetes_distribution == "k3s" ? lookup(local.cni_install_resources, var.cni_plugin, []) : [],
      var.cni_plugin == "cilium" && var.cilium_egress_gateway_enabled && var.cilium_egress_gateway_ha_enabled ? ["cilium_egress_gateway_ha.yaml"] : [],
      local.kubernetes_distribution == "k3s" && var.cni_plugin == "flannel" ? ["flannel-rbac.yaml"] : [],
      var.enable_longhorn ? ["longhorn.yaml"] : [],
      var.enable_csi_driver_smb ? ["csi-driver-smb.yaml"] : [],
      var.enable_cert_manager || var.enable_rancher ? ["cert_manager.yaml"] : [],
      var.enable_rancher ? ["rancher.yaml"] : [],
      var.rancher_registration_manifest_url != "" ? [var.rancher_registration_manifest_url] : []
    ),
    patches = concat(
      var.enable_system_upgrade_controller ? [
        {
          target = {
            group     = "apps"
            version   = "v1"
            kind      = "Deployment"
            name      = "system-upgrade-controller"
            namespace = "system-upgrade"
          }
          patch = file("${path.module}/kustomize/system-upgrade-controller.yaml")
        }
      ] : [],
      var.enable_kured ? [{ path = "kured.yaml" }] : [],
      local.kubernetes_distribution == "k3s" && var.cni_plugin == "calico" ? [{ path = "calico.yaml" }] : []
    )
  })

  apply_k3s_selinux = [<<-EOT
echo "Checking k3s SELinux policy status..."
if command -v semodule >/dev/null 2>&1 && command -v rpm >/dev/null 2>&1 && rpm -q k3s-selinux >/dev/null 2>&1; then
  if [ -f /usr/share/selinux/packages/k3s.pp ]; then
    echo "Applying k3s SELinux policy..."
    semodule -v -i /usr/share/selinux/packages/k3s.pp || true
  else
    echo "k3s SELinux policy file not found at /usr/share/selinux/packages/k3s.pp; skipping"
  fi

  if command -v getenforce >/dev/null 2>&1 && [ "$(getenforce)" = "Enforcing" ]; then
    if ! semodule -l 2>/dev/null | awk '{print $1}' | grep -qx "k3s"; then
      echo "ERROR: SELinux is enforcing but k3s module is not loaded"
      exit 1
    fi
  fi
else
  echo "k3s-selinux package or semodule not available; skipping"
fi
EOT
  ]
  apply_rke2_selinux = [<<-EOT
echo "Checking rke2 SELinux policy status..."
if command -v semodule >/dev/null 2>&1 && command -v rpm >/dev/null 2>&1; then
  if rpm -q rke2-selinux >/dev/null 2>&1; then
    if [ -f /usr/share/selinux/packages/rke2.pp ]; then
      echo "Applying rke2 SELinux policy..."
      semodule -v -i /usr/share/selinux/packages/rke2.pp || true
    else
      echo "rke2 SELinux policy file not found at /usr/share/selinux/packages/rke2.pp; skipping"
    fi
  else
    echo "rke2-selinux package not installed; skipping policy apply"
  fi

  if command -v getenforce >/dev/null 2>&1 && [ "$(getenforce)" = "Enforcing" ]; then
    if ! semodule -l 2>/dev/null | awk '{print $1}' | grep -qx "rke2"; then
      echo "ERROR: SELinux is enforcing but rke2 module is not loaded"
      exit 1
    fi
  fi
else
  echo "rpm or semodule not available; skipping rke2 SELinux policy checks"
fi
EOT
  ]
  require_k3s_selinux = [<<-EOT
echo "Verifying baked k3s SELinux policy package..."
if ! command -v rpm >/dev/null 2>&1 || ! rpm -q k3s-selinux >/dev/null 2>&1 || [ ! -s /usr/share/selinux/packages/k3s.pp ]; then
  echo "ERROR: the selected transactional OS snapshot must contain the baked k3s-selinux package and policy"
  exit 1
fi
EOT
  ]
  require_rke2_selinux = [<<-EOT
echo "Verifying baked RKE2 SELinux policy package..."
if ! command -v rpm >/dev/null 2>&1 || ! rpm -q rke2-selinux >/dev/null 2>&1 || [ ! -s /usr/share/selinux/packages/rke2.pp ]; then
  echo "ERROR: the selected transactional OS snapshot must contain the baked rke2-selinux package and policy"
  exit 1
fi
EOT
  ]
  swap_node_label                 = ["node.kubernetes.io/server-swap=enabled"]
  longhorn_v2_disabled_node_label = ["node.longhorn.io/disable-v2-data-engine=true"]

  # Initial channel installs are snapshots reviewed with this module release.
  # Future upstream channel movement must arrive through a module update instead
  # of silently changing root-executed bytes during node bootstrap.
  k3s_channel_release_manifest = {
    stable  = "v1.37.4+k3s1"
    latest  = "v1.37.4+k3s1"
    testing = "v1.18.2-rc3+k3s1"
    "v1.33" = "v1.33.13+k3s2"
    "v1.36" = "v1.36.8+k3s1"
    "v1.37" = "v1.37.4+k3s1"
  }
  rke2_channel_release_manifest = {
    stable  = "v1.37.4+rke2r1"
    latest  = "v1.37.4+rke2r1"
    testing = "v1.18.9-beta22+rke2"
    "v1.36" = "v1.36.8+rke2r1"
    "v1.37" = "v1.37.4+rke2r1"
  }

  # Digests were captured from the official GitHub release assets/checksum
  # files and are independent of the immutable installer script pins.
  k3s_release_sha256_manifest = {
    "v1.37.4+k3s1" = tomap({
      amd64 = "ad6b0a993104a25431e33689048daa021c446e0dbe084da22ab3efe4cea65107"
      arm64 = "01b36617b995c4f796072a711c52eb82631cb7340e0de07884b80ff6125118f0"
    })
    "v1.37.3+k3s1" = tomap({
      amd64 = "08ff1663d3e1aa392785c3d8928a33b296ccb6753037e00b490ce35a9810ec3c"
      arm64 = "7bbdc4f00188922273a26ab6309a9faa5ae197bd9665a2c30f9449a51693af84"
    })
    "v1.37.0+k3s1" = tomap({
      amd64 = "39eed8f53f277497dfc2542f66eab0ed68a94dfc598946dbebfb50366916c7a2"
      arm64 = "9bc2c128a597bf7c10ee45df844f2838251ba53806f7673d7fea24a6cb1b6a99"
    })
    "v1.36.8+k3s1" = tomap({
      amd64 = "6f549a6b19f92a3626de9490ac63ae5286504e42de05aca58de85a7d95ac0ae8"
      arm64 = "dff6dde891bb7f08b23b78380e000514688c02253843a3790e3ea917ddb1c233"
    })
    "v1.36.7+k3s1" = tomap({
      amd64 = "4fb5ac92de0e3a374e84120d2b4b593aa70e2b48a15a5f75fe5b609bf056122f"
      arm64 = "07c1f431b6fb6a809092a530fe3050215592b6a853f1918b8273dcfc9406b21b"
    })
    "v1.36.3+k3s1" = tomap({
      amd64 = "2f98a9f8fe5782479ee2d54e70a1b10a7f6fd4cae8d38ed3098452dc6eed76b5"
      arm64 = "c9a209103f480f163b7c6a56f00862b4481927b284dc29a3716bb70d886691a8"
    })
    "v1.35.12+k3s1" = tomap({
      amd64 = "441bc6a6df0a6a6dae20a7519ac574b4c460676c5e910bdfe4e4218c74e33d24"
      arm64 = "9897d9a2f17870384a4360368b9b73d1ab15b719d870c2c6d750ccba6267e333"
    })
    "v1.33.13+k3s2" = tomap({
      amd64 = "1572f0f23bd5a844bd405b71875877aacacc7ab79e279d3d73735654c37c7735"
      arm64 = "cf6afb3944f9ecf120fa2837b542479018c08f9ea1d1d181d4a68445e7717a8d"
    })
    "v1.18.2-rc3+k3s1" = tomap({
      amd64 = "812205e670eaf20cc81b0b6123370edcf84914e16a2452580285367d23525d0f"
      arm64 = "2e12d21ed85db1e688cc651b2eb6fa4fe8ef2ee15409356ee4be556fcccbef2e"
    })
  }
  rke2_release_sha256_manifest = {
    "v1.37.4+rke2r1" = tomap({
      amd64 = "8af15059d5073d958b6f235357a4e80833aa564b795c98a0912c515b22349d70"
      arm64 = "d8717cbe0b37c24c28de113558dd82613a632e766bab5637ed32e0884e41fd8d"
    })
    "v1.37.3+rke2r1" = tomap({
      amd64 = "500f3c7721f56b9a7765de6936995138e230022b94dee3b52fd2bec5eaa4eb51"
      arm64 = "35d46007bdcffe84a8ecfacce02cf15a133e91a594951168065c248fbe7ed460"
    })
    "v1.37.0+rke2r1" = tomap({
      amd64 = "57eed94ca59e1245234ad1f97d84a29a31c0b02a59760af3b7d4338c40d5b513"
      arm64 = "fe98d738ee2b052674cd59ac6f28ffb3c28bf9e9cfdb025cf6ae1e03971ffd10"
    })
    "v1.36.8+rke2r1" = tomap({
      amd64 = "5f457ef0b33c4f4e43b7418538bc4dea9d4aef111961a5adb691ee625feb8132"
      arm64 = "5c1292af9075aedcb19bdc9a58cf20873268b1ffa0c8eca1cb8b55586f325870"
    })
    "v1.36.7+rke2r1" = tomap({
      amd64 = "0248a218604ad73efc65fe76563abc80e4dde4283164a3e20d2af5a78b363bbf"
      arm64 = "ff73f9f7fa84632aa6875c4917222901ff58b3270b6ffba8361a3dc48594c44d"
    })
    "v1.35.12+rke2r1" = tomap({
      amd64 = "4aebccc2e94a577e3a28790073e41024a6acc70e071a6e3a039c1906ba89c29d"
      arm64 = "38e352a78e65ce0e86e7fc6ada2ddf8b9e5a6ec8e4097e040ab6ed352019bad6"
    })
    "v1.32.5+rke2r1" = tomap({
      amd64 = "ea3d90462a9fcc3825ebff121e3654af657f3cbfae783c403594216a299a5c8f"
      arm64 = "42f89ee6564da9cb8c22d510895e16ab4e175b82ada2e4527b44d351029150fc"
    })
    "v1.35.7+rke2r1" = tomap({
      amd64 = "7a29a6fbf512903a6a4611a289bcb3bdf01ddeea9df1a09b1bd1f210f3d6948a"
      arm64 = "0887d7b1e08dc7eb5ec57ad1db2d38149d879d224ddaf6f808e31dfa36ba1c9f"
    })
    "v1.36.3+rke2r1" = tomap({
      amd64 = "5bbc6315131af7f435385d0ed63f14788ef2a858ac482f8b9146cf3a1a1582d3"
      arm64 = "af50c3352ccb4d86c1fda24424707f9d4078b2a296245d832143ae283cd5fdbd"
    })
    "v1.18.9-beta22+rke2" = tomap({
      amd64 = "798abf7a0d857ecd447254d685d1e4f86b7b1b1f288c4ae031f5b747bebcefec"
    })
  }

  k3s_initial_version   = var.k3s_version != "" ? var.k3s_version : (var.k3s_bootstrap_version != "" ? var.k3s_bootstrap_version : lookup(local.k3s_channel_release_manifest, var.k3s_channel, ""))
  rke2_initial_version  = var.rke2_version != "" ? var.rke2_version : (var.rke2_bootstrap_version != "" ? var.rke2_bootstrap_version : lookup(local.rke2_channel_release_manifest, var.rke2_channel, ""))
  k3s_reviewed_sha256   = lookup(local.k3s_release_sha256_manifest, local.k3s_initial_version, tomap({}))
  rke2_reviewed_sha256  = lookup(local.rke2_release_sha256_manifest, local.rke2_initial_version, tomap({}))
  k3s_effective_sha256  = length(local.k3s_reviewed_sha256) > 0 ? local.k3s_reviewed_sha256 : var.k3s_artifact_sha256
  rke2_effective_sha256 = length(local.rke2_reviewed_sha256) > 0 ? local.rke2_reviewed_sha256 : var.rke2_artifact_sha256

  required_kubernetes_artifact_architectures = distinct(concat(
    [for node in values(local.control_plane_nodes) : substr(node.server_type, 0, 3) == "cax" ? "arm64" : "amd64"],
    [for node in values(local.agent_nodes) : substr(node.server_type, 0, 3) == "cax" ? "arm64" : "amd64"],
    [for nodepool in var.autoscaler_nodepools : substr(nodepool.server_type, 0, 3) == "cax" ? "arm64" : "amd64" if nodepool.max_nodes > 0],
    length(var.extra_robot_nodes) > 0 ? ["amd64"] : [],
  ))

  verified_kubernetes_installer_b64    = base64encode(file("${path.module}/scripts/install-verified-kubernetes.sh"))
  verified_kubernetes_installer_prefix = "KH_INSTALLER=$(mktemp /tmp/kh-kubernetes-install.XXXXXXXXXX) && trap 'rm -f \"$KH_INSTALLER\"' EXIT && printf '%s' '${local.verified_kubernetes_installer_b64}' | base64 --decode > \"$KH_INSTALLER\" && chmod 0700 \"$KH_INSTALLER\" &&"
  k3s_install_server_command = format(
    "%s \"$KH_INSTALLER\" k3s '%s' '%s' '%s' '%s'",
    local.verified_kubernetes_installer_prefix,
    local.k3s_initial_version,
    lookup(local.k3s_effective_sha256, "amd64", ""),
    lookup(local.k3s_effective_sha256, "arm64", ""),
    base64encode("server ${var.control_plane_exec_args}"),
  )
  k3s_install_agent_command = format(
    "%s \"$KH_INSTALLER\" k3s '%s' '%s' '%s' '%s'",
    local.verified_kubernetes_installer_prefix,
    local.k3s_initial_version,
    lookup(local.k3s_effective_sha256, "amd64", ""),
    lookup(local.k3s_effective_sha256, "arm64", ""),
    base64encode("agent ${var.agent_exec_args}"),
  )
  k3s_install_external_agent_command = format(
    "K3S_URL=$(printf '%%s' '%s' | base64 --decode) && K3S_TOKEN=$(printf '%%s' '%s' | base64 --decode) && KH_K3S_EXTERNAL_NODE_IP='<PUBLIC_NODE_IP>' && export K3S_URL K3S_TOKEN KH_K3S_EXTERNAL_NODE_IP && %s \"$KH_INSTALLER\" k3s '%s' '%s' '%s' '%s'",
    base64encode(local.k3s_endpoint),
    base64encode(local.cluster_token),
    local.verified_kubernetes_installer_prefix,
    local.k3s_initial_version,
    lookup(local.k3s_effective_sha256, "amd64", ""),
    lookup(local.k3s_effective_sha256, "arm64", ""),
    base64encode("agent ${var.agent_exec_args}"),
  )
  rke2_install_server_command = format(
    "%s \"$KH_INSTALLER\" rke2 '%s' '%s' '%s' '%s'",
    local.verified_kubernetes_installer_prefix,
    local.rke2_initial_version,
    lookup(local.rke2_effective_sha256, "amd64", ""),
    lookup(local.rke2_effective_sha256, "arm64", ""),
    base64encode("server ${var.control_plane_exec_args}"),
  )
  rke2_install_agent_command = format(
    "%s \"$KH_INSTALLER\" rke2 '%s' '%s' '%s' '%s'",
    local.verified_kubernetes_installer_prefix,
    local.rke2_initial_version,
    lookup(local.rke2_effective_sha256, "amd64", ""),
    lookup(local.rke2_effective_sha256, "arm64", ""),
    base64encode("agent ${var.agent_exec_args}"),
  )

  install_k3s_server = concat(
    local.common_pre_install_k3s_commands,
    var.enable_selinux ? local.require_k3s_selinux : [],
    [local.k3s_install_server_command],
    var.enable_selinux ? local.apply_k3s_selinux : [],
    local.common_post_install_k8s_commands
  )
  install_rke2_server = concat(
    local.common_pre_install_k8s_commands,
    var.enable_selinux ? local.require_rke2_selinux : [],
    [local.rke2_install_server_command],
    var.enable_selinux ? local.apply_rke2_selinux : [],
    local.common_post_install_k8s_commands
  )

  install_k3s_agent = concat(
    ["export KH_ENCRYPTION_ROLE=agent"],
    local.common_pre_install_k3s_commands,
    var.enable_selinux ? local.require_k3s_selinux : [],
    [local.k3s_install_agent_command],
    var.enable_selinux ? local.apply_k3s_selinux : [],
    local.common_post_install_k3s_commands
  )
  install_rke2_agent = concat(
    ["export KH_ENCRYPTION_ROLE=agent"],
    local.common_pre_install_k8s_commands,
    var.enable_selinux ? local.require_rke2_selinux : [],
    [local.rke2_install_agent_command],
    var.enable_selinux ? local.apply_rke2_selinux : [],
    local.common_post_install_k8s_commands
  )

  install_k8s_server = var.kubernetes_distribution == "rke2" ? local.install_rke2_server : local.install_k3s_server
  install_k8s_agent  = var.kubernetes_distribution == "rke2" ? local.install_rke2_agent : local.install_k3s_agent
  kubectl_cli        = var.kubernetes_distribution == "rke2" ? "/var/lib/rancher/rke2/bin/kubectl --kubeconfig /etc/rancher/rke2/rke2.yaml" : "kubectl"

  # Used for mapping existing node names back into nodepool names. Matching below
  # handles optional random suffixes via longest-prefix semantics.
  cluster_prefix_for_node_names = var.use_cluster_name_in_node_name ? "${var.cluster_name}-" : ""

  configured_control_plane_nodepool_names = distinct([for np in var.control_plane_nodepools : np.name])
  configured_agent_nodepool_names         = distinct([for np in var.agent_nodepools : np.name])

  # Union for any cluster-wide checks.
  configured_nodepool_names = distinct(concat(
    local.configured_control_plane_nodepool_names,
    local.configured_agent_nodepool_names,
  ))

  existing_control_plane_servers_info = [
    for s in data.hcloud_servers.existing_control_plane_nodes.servers : {
      name_base = trimprefix(s.name, local.cluster_prefix_for_node_names)

      # Optional: populated after the first apply on this version. Missing labels => treated as unknown.
      os_label = contains(["microos", "leapmicro", "leap-immutable"], try(s.labels["kube-hetzner/os"], "")) ? try(s.labels["kube-hetzner/os"], null) : null
    }
  ]

  existing_agent_servers_info = [
    for s in data.hcloud_servers.existing_agent_nodes.servers : {
      name_base = trimprefix(s.name, local.cluster_prefix_for_node_names)

      # Optional: populated after the first apply on this version. Missing labels => treated as unknown.
      os_label = contains(["microos", "leapmicro", "leap-immutable"], try(s.labels["kube-hetzner/os"], "")) ? try(s.labels["kube-hetzner/os"], null) : null
    }
  ]

  existing_servers_info = concat(local.existing_control_plane_servers_info, local.existing_agent_servers_info)

  existing_control_plane_servers_nodepool_os = [
    for s in local.existing_control_plane_servers_info : merge(s, {
      # Choose the best-matching nodepool for this server name ("longest prefix wins") so that:
      # - node name suffixes (e.g. "-0") don't break matching
      # - nodepool "auto" doesn't incorrectly match "auto-large"
      nodepool = (
        length([
          for np in local.configured_control_plane_nodepool_names :
          np
          if startswith(s.name_base, np) && (length(s.name_base) == length(np) || substr(s.name_base, length(np), 1) == "-")
        ]) > 0
        ? one([
          for np in local.configured_control_plane_nodepool_names :
          np
          if(
            startswith(s.name_base, np)
            && (length(s.name_base) == length(np) || substr(s.name_base, length(np), 1) == "-")
            && length(np) == max([
              for np2 in local.configured_control_plane_nodepool_names :
              length(np2)
              if startswith(s.name_base, np2) && (length(s.name_base) == length(np2) || substr(s.name_base, length(np2), 1) == "-")
            ]...)
          )
        ])
        : null
      )
    })
  ]

  existing_agent_servers_nodepool_os = [
    for s in local.existing_agent_servers_info : merge(s, {
      # Choose the best-matching nodepool for this server name ("longest prefix wins") so that:
      # - node name suffixes (e.g. "-0") don't break matching
      # - nodepool "auto" doesn't incorrectly match "auto-large"
      nodepool = (
        length([
          for np in local.configured_agent_nodepool_names :
          np
          if startswith(s.name_base, np) && (length(s.name_base) == length(np) || substr(s.name_base, length(np), 1) == "-")
        ]) > 0
        ? one([
          for np in local.configured_agent_nodepool_names :
          np
          if(
            startswith(s.name_base, np)
            && (length(s.name_base) == length(np) || substr(s.name_base, length(np), 1) == "-")
            && length(np) == max([
              for np2 in local.configured_agent_nodepool_names :
              length(np2)
              if startswith(s.name_base, np2) && (length(s.name_base) == length(np2) || substr(s.name_base, length(np2), 1) == "-")
            ]...)
          )
        ])
        : null
      )
    })
  ]

  existing_control_plane_nodepool_names = distinct(compact([for s in local.existing_control_plane_servers_nodepool_os : s.nodepool]))
  existing_agent_nodepool_names         = distinct(compact([for s in local.existing_agent_servers_nodepool_os : s.nodepool]))

  existing_os_labels_by_control_plane_nodepool = {
    for np in local.configured_control_plane_nodepool_names :
    np => distinct(compact([for s in local.existing_control_plane_servers_nodepool_os : s.os_label if s.nodepool == np]))
  }

  existing_os_labels_by_agent_nodepool = {
    for np in local.configured_agent_nodepool_names :
    np => distinct(compact([for s in local.existing_agent_servers_nodepool_os : s.os_label if s.nodepool == np]))
  }

  existing_cluster_os_labels = distinct(compact([for s in local.existing_servers_info : s.os_label]))

  control_plane_nodepool_default_os = {
    for nodepool_name in local.configured_control_plane_nodepool_names :
    nodepool_name => (
      !contains(local.existing_control_plane_nodepool_names, nodepool_name)
      ? "leapmicro"
      : (
        length(local.existing_os_labels_by_control_plane_nodepool[nodepool_name]) == 1
        ? local.existing_os_labels_by_control_plane_nodepool[nodepool_name][0]
        : "microos"
      )
    )
  }

  agent_nodepool_default_os = {
    for nodepool_name in local.configured_agent_nodepool_names :
    nodepool_name => (
      !contains(local.existing_agent_nodepool_names, nodepool_name)
      ? "leapmicro"
      : (
        length(local.existing_os_labels_by_agent_nodepool[nodepool_name]) == 1
        ? local.existing_os_labels_by_agent_nodepool[nodepool_name][0]
        : "microos"
      )
    )
  }

  # Compare these defaults with jsonencode at substitution sites: optional(list(string))
  # materializes as list(string), while these literals are tuples, and Terraform == is
  # type-strict across list/tuple even when the values are byte-identical.
  control_plane_schema_default_kubelet_args = ["kube-reserved=cpu=250m,memory=1500Mi,ephemeral-storage=1Gi", "system-reserved=cpu=250m,memory=300Mi"]
  agent_schema_default_kubelet_args         = ["kube-reserved=cpu=50m,memory=300Mi,ephemeral-storage=1Gi", "system-reserved=cpu=250m,memory=300Mi"]
  system_reserved_default_kubelet_arg       = "system-reserved=cpu=250m,memory=300Mi"
  control_plane_safe_fallback_kubelet_args  = ["kube-reserved=cpu=250m,memory=512Mi,ephemeral-storage=1Gi", local.system_reserved_default_kubelet_arg]

  hcloud_server_type_memory_gb_by_name = {
    for server_type in data.hcloud_server_types.all.server_types :
    server_type.name => server_type.memory
  }

  hcloud_server_type_cores_by_name = {
    for server_type in data.hcloud_server_types.all.server_types :
    server_type.name => server_type.cores
  }

  hcloud_server_type_memory_mi_by_name = {
    for server_type, memory_gb in local.hcloud_server_type_memory_gb_by_name :
    server_type => memory_gb * 1024
  }

  control_plane_kube_reserved_memory_mi_by_server_type = {
    for server_type, memory_gb in local.hcloud_server_type_memory_gb_by_name :
    server_type => memory_gb >= 16 ? 1500 : (memory_gb >= 8 ? 1024 : 512)
  }

  control_plane_size_aware_kubelet_args_by_server_type = {
    for server_type, memory_mi in local.control_plane_kube_reserved_memory_mi_by_server_type :
    server_type => ["kube-reserved=cpu=250m,memory=${memory_mi}Mi,ephemeral-storage=1Gi", local.system_reserved_default_kubelet_arg]
  }

  agent_size_aware_kubelet_args_by_server_type = {
    for server_type, _ in local.hcloud_server_type_memory_gb_by_name :
    server_type => local.agent_schema_default_kubelet_args
  }

  control_plane_nodes_from_integer_counts = merge([
    for pool_index, nodepool_obj in var.control_plane_nodepools : {
      for node_index in range(coalesce(nodepool_obj.count, 0)) :
      format("%s-%s-%s", pool_index, node_index, nodepool_obj.name) => {
        nodepool_name : nodepool_obj.name,
        server_type : nodepool_obj.server_type,
        location : nodepool_obj.location,
        labels : concat(local.default_control_plane_labels, nodepool_obj.swap_size != "" || nodepool_obj.zram_size != "" ? local.swap_node_label : [], local.longhorn_v2_enabled && coalesce(nodepool_obj.disable_longhorn_v2, !local.allow_scheduling_on_control_plane) && !contains(nodepool_obj.labels, "node.longhorn.io/disable-v2-data-engine=true") ? local.longhorn_v2_disabled_node_label : [], nodepool_obj.labels),
        annotations : nodepool_obj.annotations,
        hcloud_labels : nodepool_obj.hcloud_labels,
        taints : compact(concat(local.default_control_plane_taints, nodepool_obj.taints)),
        kubelet_args : jsonencode(nodepool_obj.kubelet_args) == jsonencode(local.control_plane_schema_default_kubelet_args) ? try(local.control_plane_size_aware_kubelet_args_by_server_type[nodepool_obj.server_type], local.control_plane_safe_fallback_kubelet_args) : nodepool_obj.kubelet_args,
        backups : nodepool_obj.backups,
        delete_protection : coalesce(nodepool_obj.delete_protection, false),
        disable_longhorn_v2 : coalesce(nodepool_obj.disable_longhorn_v2, !local.allow_scheduling_on_control_plane),
        floating_ip : nodepool_obj.floating_ip,
        floating_ip_id : nodepool_obj.floating_ip_id,
        append_random_suffix : nodepool_obj.append_random_suffix,
        swap_size : nodepool_obj.swap_size,
        zram_size : nodepool_obj.zram_size,
        index : node_index
        selinux : nodepool_obj.selinux
        os : coalesce(nodepool_obj.os, local.control_plane_nodepool_default_os[nodepool_obj.name])
        os_snapshot_id : nodepool_obj.os_snapshot_id
        placement_group_index : nodepool_obj.placement_group == null ? nodepool_obj.placement_group_index + floor(node_index / 10) : nodepool_obj.placement_group_index,
        placement_group : nodepool_obj.placement_group,
        disable_ipv4 : !nodepool_obj.enable_public_ipv4 || local.nat_router_force_private_nodes,
        disable_ipv6 : !nodepool_obj.enable_public_ipv6 || local.nat_router_force_private_nodes,
        primary_ipv4_id : nodepool_obj.primary_ipv4_id,
        primary_ipv6_id : nodepool_obj.primary_ipv6_id,
        network_id : 0,
        keep_disk : nodepool_obj.keep_disk,
        join_endpoint_type : nodepool_obj.join_endpoint_type,
        extra_write_files : nodepool_obj.extra_write_files,
        extra_runcmd : nodepool_obj.extra_runcmd,
        attached_volumes : nodepool_obj.attached_volumes,
      }
    }
  ]...)

  control_plane_nodes_from_maps_for_counts = merge([
    for pool_index, nodepool_obj in var.control_plane_nodepools : {
      for node_key, node_obj in coalesce(nodepool_obj.nodes, {}) :
      format("%s-%s-%s", pool_index, node_key, nodepool_obj.name) => merge(
        {
          nodepool_name : nodepool_obj.name,
          server_type : nodepool_obj.server_type,
          append_random_suffix : nodepool_obj.append_random_suffix,
          location : nodepool_obj.location,
          floating_ip : nodepool_obj.floating_ip,
          floating_ip_id : nodepool_obj.floating_ip_id,
          labels : concat(local.default_control_plane_labels, nodepool_obj.swap_size != "" || nodepool_obj.zram_size != "" ? local.swap_node_label : [], nodepool_obj.labels),
          annotations : nodepool_obj.annotations,
          hcloud_labels : nodepool_obj.hcloud_labels,
          taints : compact(concat(local.default_control_plane_taints, nodepool_obj.taints)),
          kubelet_args : jsonencode(nodepool_obj.kubelet_args) == jsonencode(local.control_plane_schema_default_kubelet_args) ? try(local.control_plane_size_aware_kubelet_args_by_server_type[nodepool_obj.server_type], local.control_plane_safe_fallback_kubelet_args) : nodepool_obj.kubelet_args,
          backups : nodepool_obj.backups,
          delete_protection : coalesce(nodepool_obj.delete_protection, false),
          disable_longhorn_v2 : coalesce(nodepool_obj.disable_longhorn_v2, !local.allow_scheduling_on_control_plane),
          swap_size : nodepool_obj.swap_size,
          zram_size : nodepool_obj.zram_size,
          selinux : nodepool_obj.selinux,
          os : coalesce(nodepool_obj.os, local.control_plane_nodepool_default_os[nodepool_obj.name]),
          os_snapshot_id : nodepool_obj.os_snapshot_id,
          placement_group_index : nodepool_obj.placement_group_index,
          placement_group : nodepool_obj.placement_group,
          index : floor(tonumber(node_key)),
          disable_ipv4 : !nodepool_obj.enable_public_ipv4 || local.nat_router_force_private_nodes,
          disable_ipv6 : !nodepool_obj.enable_public_ipv6 || local.nat_router_force_private_nodes,
          primary_ipv4_id : nodepool_obj.primary_ipv4_id,
          primary_ipv6_id : nodepool_obj.primary_ipv6_id,
          network_id : 0,
          keep_disk : nodepool_obj.keep_disk,
          join_endpoint_type : nodepool_obj.join_endpoint_type,
          extra_write_files : nodepool_obj.extra_write_files,
          extra_runcmd : nodepool_obj.extra_runcmd,
          attached_volumes : nodepool_obj.attached_volumes,
        },
        { for key, value in node_obj : key => value if value != null },
        {
          labels : concat(local.default_control_plane_labels, nodepool_obj.swap_size != "" || nodepool_obj.zram_size != "" ? local.swap_node_label : [], local.longhorn_v2_enabled && coalesce(node_obj.disable_longhorn_v2, nodepool_obj.disable_longhorn_v2, !local.allow_scheduling_on_control_plane) && !contains(concat(nodepool_obj.labels, coalesce(node_obj.labels, [])), "node.longhorn.io/disable-v2-data-engine=true") ? local.longhorn_v2_disabled_node_label : [], nodepool_obj.labels, coalesce(node_obj.labels, [])),
          annotations : merge(nodepool_obj.annotations, coalesce(node_obj.annotations, {})),
          hcloud_labels : merge(nodepool_obj.hcloud_labels, coalesce(node_obj.hcloud_labels, {})),
          taints : compact(concat(local.default_control_plane_taints, nodepool_obj.taints, coalesce(node_obj.taints, []))),
          disable_ipv4 : !coalesce(node_obj.enable_public_ipv4, nodepool_obj.enable_public_ipv4) || local.nat_router_force_private_nodes,
          disable_ipv6 : !coalesce(node_obj.enable_public_ipv6, nodepool_obj.enable_public_ipv6) || local.nat_router_force_private_nodes,
          extra_write_files : concat(nodepool_obj.extra_write_files, coalesce(node_obj.extra_write_files, [])),
          extra_runcmd : concat(nodepool_obj.extra_runcmd, coalesce(node_obj.extra_runcmd, [])),
          attached_volumes : concat(nodepool_obj.attached_volumes, coalesce(node_obj.attached_volumes, [])),
          kubelet_args : jsonencode(node_obj.kubelet_args) == jsonencode(local.control_plane_schema_default_kubelet_args) ? try(local.control_plane_size_aware_kubelet_args_by_server_type[coalesce(node_obj.server_type, nodepool_obj.server_type)], local.control_plane_safe_fallback_kubelet_args) : node_obj.kubelet_args,
        }
      )
    }
  ]...)

  control_plane_nodes = merge(
    local.control_plane_nodes_from_integer_counts,
    local.control_plane_nodes_from_maps_for_counts,
  )

  control_plane_effective_kubelet_args_by_node = {
    for node_key, node in local.control_plane_nodes :
    node_key => concat(local.kubelet_arg, node.swap_size != "" || node.zram_size != "" ? ["fail-swap-on=false"] : [], var.global_kubelet_args, var.control_plane_kubelet_args, node.kubelet_args)
  }

  agent_nodes_from_integer_counts = merge([
    for pool_index, nodepool_obj in var.agent_nodepools : {
      # coalesce(nodepool_obj.count, 0) means we select those nodepools who's size is set by an integer count.
      for node_index in range(coalesce(nodepool_obj.count, 0)) :
      format("%s-%s-%s", pool_index, node_index, nodepool_obj.name) => {
        nodepool_name : nodepool_obj.name,
        server_type : nodepool_obj.server_type,
        longhorn_volume_size : coalesce(nodepool_obj.longhorn_volume_size, 0),
        longhorn_mount_path : nodepool_obj.longhorn_mount_path,
        floating_ip : lookup(nodepool_obj, "floating_ip", false),
        floating_ip_type : nodepool_obj.floating_ip_type,
        floating_ip_id : lookup(nodepool_obj, "floating_ip_id", null),
        floating_ip_rdns : lookup(nodepool_obj, "floating_ip_rdns", false),
        location : nodepool_obj.location,
        labels : concat(local.default_agent_labels, nodepool_obj.swap_size != "" || nodepool_obj.zram_size != "" ? local.swap_node_label : [], local.longhorn_v2_enabled && coalesce(nodepool_obj.disable_longhorn_v2, false) && !contains(nodepool_obj.labels, "node.longhorn.io/disable-v2-data-engine=true") ? local.longhorn_v2_disabled_node_label : [], nodepool_obj.labels),
        annotations : nodepool_obj.annotations,
        hcloud_labels : nodepool_obj.hcloud_labels,
        extra_firewall_ids : nodepool_obj.extra_firewall_ids,
        taints : compact(concat(local.default_agent_taints, nodepool_obj.taints)),
        kubelet_args : jsonencode(nodepool_obj.kubelet_args) == jsonencode(local.agent_schema_default_kubelet_args) ? try(local.agent_size_aware_kubelet_args_by_server_type[nodepool_obj.server_type], local.agent_schema_default_kubelet_args) : nodepool_obj.kubelet_args,
        backups : lookup(nodepool_obj, "backups", false),
        delete_protection : coalesce(nodepool_obj.delete_protection, false),
        disable_longhorn_v2 : coalesce(nodepool_obj.disable_longhorn_v2, false),
        append_random_suffix : nodepool_obj.append_random_suffix,
        swap_size : nodepool_obj.swap_size,
        zram_size : nodepool_obj.zram_size,
        index : node_index
        selinux : nodepool_obj.selinux
        os : coalesce(nodepool_obj.os, local.agent_nodepool_default_os[nodepool_obj.name])
        os_snapshot_id : nodepool_obj.os_snapshot_id
        placement_group_index : nodepool_obj.placement_group == null ? nodepool_obj.placement_group_index + floor(node_index / 10) : nodepool_obj.placement_group_index,
        placement_group : nodepool_obj.placement_group,
        disable_ipv4 : !nodepool_obj.enable_public_ipv4 || local.nat_router_force_private_nodes,
        disable_ipv6 : !nodepool_obj.enable_public_ipv6 || local.nat_router_force_private_nodes,
        primary_ipv4_id : nodepool_obj.primary_ipv4_id,
        primary_ipv6_id : nodepool_obj.primary_ipv6_id,
        network_scope : nodepool_obj.network_scope,
        network_id : nodepool_obj.network_scope == "primary" ? 0 : coalesce(nodepool_obj.network_id, 0),
        keep_disk : nodepool_obj.keep_disk,
        join_endpoint_type : nodepool_obj.join_endpoint_type,
        extra_write_files : nodepool_obj.extra_write_files,
        extra_runcmd : nodepool_obj.extra_runcmd,
        attached_volumes : nodepool_obj.attached_volumes,
      }
    }
  ]...)

  agent_nodes_from_maps_for_counts = merge([
    for pool_index, nodepool_obj in var.agent_nodepools : {
      # coalesce(nodepool_obj.nodes, {}) means we select those nodepools who's size is set by an integer count.
      for node_key, node_obj in coalesce(nodepool_obj.nodes, {}) :
      format("%s-%s-%s", pool_index, node_key, nodepool_obj.name) => merge(
        {
          nodepool_name : nodepool_obj.name,
          server_type : nodepool_obj.server_type,
          longhorn_volume_size : coalesce(nodepool_obj.longhorn_volume_size, 0),
          longhorn_mount_path : nodepool_obj.longhorn_mount_path,
          floating_ip : lookup(nodepool_obj, "floating_ip", false),
          floating_ip_type : nodepool_obj.floating_ip_type,
          floating_ip_id : lookup(nodepool_obj, "floating_ip_id", null),
          floating_ip_rdns : lookup(nodepool_obj, "floating_ip_rdns", false),
          location : nodepool_obj.location,
          labels : concat(local.default_agent_labels, nodepool_obj.swap_size != "" || nodepool_obj.zram_size != "" ? local.swap_node_label : [], nodepool_obj.labels),
          annotations : nodepool_obj.annotations,
          hcloud_labels : nodepool_obj.hcloud_labels,
          extra_firewall_ids : nodepool_obj.extra_firewall_ids,
          taints : compact(concat(local.default_agent_taints, nodepool_obj.taints)),
          kubelet_args : jsonencode(nodepool_obj.kubelet_args) == jsonencode(local.agent_schema_default_kubelet_args) ? try(local.agent_size_aware_kubelet_args_by_server_type[nodepool_obj.server_type], local.agent_schema_default_kubelet_args) : nodepool_obj.kubelet_args,
          backups : lookup(nodepool_obj, "backups", false),
          delete_protection : coalesce(nodepool_obj.delete_protection, false),
          disable_longhorn_v2 : coalesce(nodepool_obj.disable_longhorn_v2, false),
          append_random_suffix : nodepool_obj.append_random_suffix,
          swap_size : nodepool_obj.swap_size,
          zram_size : nodepool_obj.zram_size,
          selinux : nodepool_obj.selinux,
          os : coalesce(nodepool_obj.os, local.agent_nodepool_default_os[nodepool_obj.name]),
          os_snapshot_id : nodepool_obj.os_snapshot_id,
          placement_group_index : nodepool_obj.placement_group_index,
          placement_group : nodepool_obj.placement_group,
          index : floor(tonumber(node_key)),
          disable_ipv4 : !nodepool_obj.enable_public_ipv4 || local.nat_router_force_private_nodes,
          disable_ipv6 : !nodepool_obj.enable_public_ipv6 || local.nat_router_force_private_nodes,
          primary_ipv4_id : nodepool_obj.primary_ipv4_id,
          primary_ipv6_id : nodepool_obj.primary_ipv6_id,
          network_scope : nodepool_obj.network_scope,
          network_id : nodepool_obj.network_scope == "primary" ? 0 : coalesce(nodepool_obj.network_id, 0),
          keep_disk : nodepool_obj.keep_disk,
          join_endpoint_type : nodepool_obj.join_endpoint_type,
          extra_write_files : nodepool_obj.extra_write_files,
          extra_runcmd : nodepool_obj.extra_runcmd,
          attached_volumes : nodepool_obj.attached_volumes,
        },
        { for key, value in node_obj : key => value if value != null },
        {
          labels : concat(local.default_agent_labels, nodepool_obj.swap_size != "" || nodepool_obj.zram_size != "" ? local.swap_node_label : [], local.longhorn_v2_enabled && coalesce(node_obj.disable_longhorn_v2, nodepool_obj.disable_longhorn_v2, false) && !contains(concat(nodepool_obj.labels, coalesce(node_obj.labels, [])), "node.longhorn.io/disable-v2-data-engine=true") ? local.longhorn_v2_disabled_node_label : [], nodepool_obj.labels, coalesce(node_obj.labels, [])),
          annotations : merge(nodepool_obj.annotations, coalesce(node_obj.annotations, {})),
          hcloud_labels : merge(nodepool_obj.hcloud_labels, coalesce(node_obj.hcloud_labels, {})),
          extra_firewall_ids : distinct(concat(nodepool_obj.extra_firewall_ids, coalesce(node_obj.extra_firewall_ids, []))),
          taints : compact(concat(local.default_agent_taints, nodepool_obj.taints, coalesce(node_obj.taints, []))),
          disable_ipv4 : !coalesce(node_obj.enable_public_ipv4, nodepool_obj.enable_public_ipv4) || local.nat_router_force_private_nodes,
          disable_ipv6 : !coalesce(node_obj.enable_public_ipv6, nodepool_obj.enable_public_ipv6) || local.nat_router_force_private_nodes,
          network_scope : try(coalesce(node_obj.network_scope, nodepool_obj.network_scope), null),
          network_id : try(coalesce(node_obj.network_scope, nodepool_obj.network_scope), null) == "primary" ? 0 : coalesce(node_obj.network_id, nodepool_obj.network_id, 0),
          extra_write_files : concat(nodepool_obj.extra_write_files, coalesce(node_obj.extra_write_files, [])),
          extra_runcmd : concat(nodepool_obj.extra_runcmd, coalesce(node_obj.extra_runcmd, [])),
          attached_volumes : concat(nodepool_obj.attached_volumes, coalesce(node_obj.attached_volumes, [])),
          kubelet_args : jsonencode(node_obj.kubelet_args) == jsonencode(local.agent_schema_default_kubelet_args) ? try(local.agent_size_aware_kubelet_args_by_server_type[coalesce(node_obj.server_type, nodepool_obj.server_type)], local.agent_schema_default_kubelet_args) : node_obj.kubelet_args,
        },
        (
          node_obj.append_index_to_node_name ? { node_name_suffix : "-${floor(tonumber(node_key))}" } : {}
        )
      )
    }
  ]...)


  agent_nodes = merge(
    local.agent_nodes_from_integer_counts,
    local.agent_nodes_from_maps_for_counts,
  )

  # Shared mode needs an index that is unique across nodepools; node.index is
  # intentionally pool-local to preserve the released v2 per-nodepool IP
  # contract. Keep this ordering pool-major so appending a nodepool does not
  # renumber existing shared-subnet agents. Map-backed nodes are ordered by
  # their validated numeric key rather than lexical map order.
  agent_node_keys_in_pool_order = flatten([
    for pool_index, nodepool_obj in var.agent_nodepools : concat(
      [
        for node_index in range(coalesce(nodepool_obj.count, 0)) :
        format("%s-%s-%s", pool_index, node_index, nodepool_obj.name)
      ],
      flatten([
        # Range-scan numeric sort of map keys; the bound derives from the keys
        # themselves so no valid key can silently fall outside it.
        for node_index in range(max(concat([0], [for k in keys(coalesce(nodepool_obj.nodes, {})) : floor(tonumber(k))])...) + 1) : [
          for node_key in keys(coalesce(nodepool_obj.nodes, {})) :
          format("%s-%s-%s", pool_index, node_key, nodepool_obj.name)
          if floor(tonumber(node_key)) == node_index
        ]
      ])
    )
  ])

  primary_agent_node_keys_in_pool_order = [
    for node_key in local.agent_node_keys_in_pool_order : node_key
    if local.agent_nodes[node_key].network_id == 0
  ]

  shared_agent_private_ipv4_index_by_node = {
    for index, node_key in local.primary_agent_node_keys_in_pool_order :
    node_key => index
  }

  agent_effective_kubelet_args_by_node = {
    for node_key, node in local.agent_nodes :
    node_key => concat(local.kubelet_arg, node.swap_size != "" || node.zram_size != "" ? ["fail-swap-on=false"] : [], var.global_kubelet_args, var.agent_kubelet_args, node.kubelet_args)
  }

  autoscaler_nodepool_kubelet_args = [
    for nodepool in var.autoscaler_nodepools :
    jsonencode(nodepool.kubelet_args) == jsonencode(local.agent_schema_default_kubelet_args) ? try(local.agent_size_aware_kubelet_args_by_server_type[nodepool.server_type], local.agent_schema_default_kubelet_args) : nodepool.kubelet_args
  ]

  autoscaler_effective_kubelet_args = [
    for index, nodepool in var.autoscaler_nodepools :
    concat(local.kubelet_arg, nodepool.swap_size != "" || nodepool.zram_size != "" ? ["fail-swap-on=false"] : [], var.global_kubelet_args, var.autoscaler_kubelet_args, local.autoscaler_nodepool_kubelet_args[index])
  ]

  node_annotations_apply_script = <<-EOT
#!/bin/bash
set -euo pipefail

ANNOTATIONS_FILE="/etc/kube-hetzner/node-annotations.b64"
DEADLINE=$((SECONDS + 600))
SLEEP_SECONDS=15

log() {
  echo "kh-annotate-node: $*"
}

decode_b64() {
  printf '%s' "$1" | base64 -d
}

find_kubeconfig() {
  if [ -r /var/lib/rancher/k3s/agent/kubelet.kubeconfig ] && { systemctl is-active --quiet k3s || systemctl is-active --quiet k3s-agent; }; then
    printf '%s\n' /var/lib/rancher/k3s/agent/kubelet.kubeconfig
    return 0
  fi

  if [ -r /var/lib/rancher/rke2/agent/kubelet.kubeconfig ] && { systemctl is-active --quiet rke2-server || systemctl is-active --quiet rke2-agent; }; then
    printf '%s\n' /var/lib/rancher/rke2/agent/kubelet.kubeconfig
    return 0
  fi

  return 1
}

find_kubectl() {
  if command -v kubectl >/dev/null 2>&1; then
    kubectl_cmd=(kubectl)
    return 0
  fi

  if command -v k3s >/dev/null 2>&1; then
    kubectl_cmd=(k3s kubectl)
    return 0
  fi

  if [ -x /var/lib/rancher/rke2/bin/kubectl ]; then
    kubectl_cmd=(/var/lib/rancher/rke2/bin/kubectl)
    return 0
  fi

  if [ -x /opt/rke2/bin/kubectl ]; then
    kubectl_cmd=(/opt/rke2/bin/kubectl)
    return 0
  fi

  if [ -x /var/lib/rancher/k3s/data/current/bin/kubectl ]; then
    kubectl_cmd=(/var/lib/rancher/k3s/data/current/bin/kubectl)
    return 0
  fi

  return 1
}

if [ ! -s "$ANNOTATIONS_FILE" ]; then
  log "no annotation payload found; nothing to apply"
  exit 0
fi

annotation_args=()
annotation_count=0
while IFS=' ' read -r key_b64 value_b64 extra; do
  [ -n "$key_b64" ] || continue
  if [ -n "$extra" ]; then
    log "invalid annotation payload line with more than two fields"
    exit 1
  fi

  key="$(decode_b64 "$key_b64")"
  value="$(decode_b64 "$value_b64")"
  annotation_args+=("$key=$value")
  annotation_count=$((annotation_count + 1))
done < "$ANNOTATIONS_FILE"

if [ "$annotation_count" -eq 0 ]; then
  log "annotation payload decoded to zero annotations; nothing to apply"
  exit 0
fi

node_name="$(hostname)"

while [ "$SECONDS" -le "$DEADLINE" ]; do
  kubeconfig=""
  if kubeconfig="$(find_kubeconfig)" && find_kubectl; then
    if "$${kubectl_cmd[@]}" --kubeconfig "$kubeconfig" annotate --overwrite node "$node_name" "$${annotation_args[@]}"; then
      log "applied $annotation_count annotation(s) to node $node_name"
      exit 0
    fi
  else
    log "waiting for active k3s/rke2 service, kubelet kubeconfig, and kubectl"
  fi

  sleep "$SLEEP_SECONDS"
done

log "timed out after 600s applying annotations to node $node_name"
exit 1
EOT

  node_annotations_systemd_unit = <<-EOT
[Unit]
Description=Apply kube-hetzner declarative Kubernetes Node annotations
Documentation=https://github.com/kube-hetzner/terraform-hcloud-kube-hetzner/issues/2198
After=network-online.target k3s.service k3s-agent.service rke2-server.service rke2-agent.service
Wants=network-online.target
ConditionPathExists=/etc/kube-hetzner/node-annotations.b64

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/bin/kh-annotate-node.sh

[Install]
WantedBy=k3s.service k3s-agent.service rke2-server.service rke2-agent.service
EOT

  node_annotations_enable_runcmd = [
    "systemctl daemon-reload",
    "systemctl enable kh-annotate-node.service",
  ]

  node_annotations_by_cloudinit_scope = merge(
    {
      for node_key, node in local.control_plane_nodes :
      "control-plane:${node_key}" => node.annotations
    },
    {
      for node_key, node in local.agent_nodes :
      "agent:${node_key}" => node.annotations
    },
    {
      for index, nodepool in var.autoscaler_nodepools :
      "autoscaler:${index}" => nodepool.annotations
    },
  )

  node_annotation_write_files_by_scope = {
    for scope, annotations in local.node_annotations_by_cloudinit_scope :
    scope => length(annotations) == 0 ? [] : [
      {
        path        = "/etc/kube-hetzner/node-annotations.b64"
        owner       = "root:root"
        permissions = "0600"
        encoding    = "gzip+base64"
        content = base64gzip(format("%s\n", join("\n", [
          for key in sort(keys(annotations)) : "${base64encode(key)} ${base64encode(annotations[key])}"
        ])))
      },
      {
        path        = "/usr/local/bin/kh-annotate-node.sh"
        owner       = "root:root"
        permissions = "0755"
        content     = local.node_annotations_apply_script
      },
      {
        path        = "/etc/systemd/system/kh-annotate-node.service"
        owner       = "root:root"
        permissions = "0644"
        content     = local.node_annotations_systemd_unit
      },
    ]
  }

  autoscaler_node_annotation_write_files_yaml = [
    for index, _ in var.autoscaler_nodepools :
    length(local.node_annotation_write_files_by_scope["autoscaler:${index}"]) == 0 ? "" : yamlencode(local.node_annotation_write_files_by_scope["autoscaler:${index}"])
  ]

  autoscaler_node_annotation_runcmd_yaml = [
    for index, _ in var.autoscaler_nodepools :
    length(local.node_annotation_write_files_by_scope["autoscaler:${index}"]) == 0 ? "" : yamlencode(local.node_annotations_enable_runcmd)
  ]

  longhorn_v2_cloudinit_write_files = [
    {
      path        = "/etc/modules-load.d/99-longhorn-v2.conf"
      owner       = "root:root"
      permissions = "0644"
      content     = "nvme_tcp\n"
    },
    {
      path        = "/etc/sysctl.d/99-longhorn-v2-hugepages.conf"
      owner       = "root:root"
      permissions = "0644"
      content     = "vm.nr_hugepages = ${var.longhorn_v2_hugepages_2mi}\n"
    },
  ]

  longhorn_v2_cloudinit_runcmd = [
    <<-EOT
      bash -euo pipefail -c '
        for mod in uio_pci_generic vfio_pci; do
          if modprobe "$mod" 2>/dev/null; then
            grep -Fxq "$mod" /etc/modules-load.d/99-longhorn-v2.conf || printf "%s\n" "$mod" >> /etc/modules-load.d/99-longhorn-v2.conf
          else
            echo "WARN: optional Longhorn V2 kernel module $mod not loaded" >&2
          fi
        done
        modprobe nvme_tcp || { echo "ERROR: required kernel module nvme_tcp failed to load for Longhorn V2" >&2; exit 1; }
        sysctl -p /etc/sysctl.d/99-longhorn-v2-hugepages.conf
        actual_hp="$(cat /proc/sys/vm/nr_hugepages 2>/dev/null || echo 0)"
        if [ "$actual_hp" -lt "${var.longhorn_v2_hugepages_2mi}" ]; then
          echo "ERROR: requested ${var.longhorn_v2_hugepages_2mi} 2MiB hugepages for Longhorn V2, got $actual_hp" >&2
          exit 1
        fi
      ' || exit 1
    EOT
  ]

  longhorn_v2_enabled_by_cloudinit_scope = merge(
    {
      for node_key, node in local.control_plane_nodes :
      "control-plane:${node_key}" => local.longhorn_v2_enabled && !node.disable_longhorn_v2
    },
    {
      for node_key, node in local.agent_nodes :
      "agent:${node_key}" => local.longhorn_v2_enabled && !node.disable_longhorn_v2
    },
    {
      for index, nodepool in var.autoscaler_nodepools :
      "autoscaler:${index}" => local.longhorn_v2_enabled && !nodepool.disable_longhorn_v2
    },
  )

  longhorn_v2_write_files_by_scope = {
    for scope, enabled in local.longhorn_v2_enabled_by_cloudinit_scope :
    scope => enabled ? local.longhorn_v2_cloudinit_write_files : []
  }

  longhorn_v2_runcmd_by_scope = {
    for scope, enabled in local.longhorn_v2_enabled_by_cloudinit_scope :
    scope => enabled ? local.longhorn_v2_cloudinit_runcmd : []
  }

  autoscaler_longhorn_v2_write_files_yaml = [
    for index, _ in var.autoscaler_nodepools :
    length(local.longhorn_v2_write_files_by_scope["autoscaler:${index}"]) == 0 ? "" : yamlencode(local.longhorn_v2_write_files_by_scope["autoscaler:${index}"])
  ]

  autoscaler_longhorn_v2_runcmd_yaml = [
    for index, _ in var.autoscaler_nodepools :
    length(local.longhorn_v2_runcmd_by_scope["autoscaler:${index}"]) == 0 ? "" : yamlencode(local.longhorn_v2_runcmd_by_scope["autoscaler:${index}"])
  ]

  autoscaler_longhorn_v2_labels_by_index = [
    for _, nodepool in var.autoscaler_nodepools :
    local.longhorn_v2_enabled && nodepool.disable_longhorn_v2 ? { "node.longhorn.io/disable-v2-data-engine" = "true" } : {}
  ]

  longhorn_v2_disk_register_script = <<-EOT
    set -euo pipefail

    case "$DISK_NAME" in
      ''|*[!a-z0-9-]*)
        echo "ERROR: invalid Longhorn V2 disk name: $DISK_NAME" >&2
        exit 1
        ;;
    esac
    case "$DISK_PATH" in
      /dev/*) ;;
      *)
        echo "ERROR: invalid Longhorn V2 block device path: $DISK_PATH" >&2
        exit 1
        ;;
    esac

    read -r -a KCTL <<< "$KUBECTL"

    echo "Waiting for Longhorn Node CR '$NODE_NAME' in namespace '$LONGHORN_NS'..."
    node_found=false
    for _ in $(seq 1 60); do
      if "$${KCTL[@]}" -n "$LONGHORN_NS" get nodes.longhorn.io "$NODE_NAME" >/dev/null 2>&1; then
        node_found=true
        break
      fi
      sleep 5
    done
    if [ "$node_found" != "true" ]; then
      echo "ERROR: Longhorn Node CR '$NODE_NAME' did not appear within 300s" >&2
      "$${KCTL[@]}" -n "$LONGHORN_NS" get nodes.longhorn.io -o wide >&2 || true
      exit 1
    fi

    LOCK_FILE="$${KH_LONGHORN_V2_LOCK_FILE:-/run/kube-hetzner-longhorn-v2-disk.lock}"
    exec 9>"$LOCK_FILE"
    if ! flock -w 120 9; then
      echo "ERROR: timed out waiting for Longhorn V2 disk registration lock ($LOCK_FILE)" >&2
      exec 9>&-
      exit 1
    fi

    skip_custom_owner=false
    existing_same_name="$("$${KCTL[@]}" -n "$LONGHORN_NS" get nodes.longhorn.io "$NODE_NAME" -o jsonpath="{.spec.disks['$DISK_NAME'].path}" 9>&- 2>/dev/null || true)"
    all_paths="$("$${KCTL[@]}" -n "$LONGHORN_NS" get nodes.longhorn.io "$NODE_NAME" -o jsonpath='{range .spec.disks.*}{.path}{"\n"}{end}' 9>&- 2>/dev/null || true)"
    if [ "$existing_same_name" = "$DISK_PATH" ]; then
      echo "Longhorn V2 block disk '$DISK_NAME' ($DISK_PATH) already registered on '$NODE_NAME'; preserving existing disk settings."
    elif [ -z "$existing_same_name" ] && printf '%s\n' "$all_paths" | grep -Fxq "$DISK_PATH"; then
      echo "Longhorn V2 block device '$DISK_PATH' is already registered under another disk name on '$NODE_NAME'; skipping duplicate patch."
      skip_custom_owner=true
    else
      patch_payload="$(printf '{"spec":{"disks":{"%s":{"diskType":"block","diskDriver":"auto","path":"%s","allowScheduling":true,"evictionRequested":false,"storageReserved":0,"tags":[]}}}}' "$DISK_NAME" "$DISK_PATH")"
      patched=false
      for _ in $(seq 1 36); do
        patch_err=""
        if patch_err="$("$${KCTL[@]}" -n "$LONGHORN_NS" patch nodes.longhorn.io "$NODE_NAME" --type=merge -p "$patch_payload" 9>&- 2>&1)"; then
          patched=true
          break
        fi
        case "$patch_err" in
          *"being syncing"*|*"retry later"*|*"connection refused"*|*"no endpoints available"*|*"ServiceUnavailable"*|*"InternalError"*|*"timed out"*)
            echo "Transient Longhorn webhook/sync response while registering '$DISK_NAME' on '$NODE_NAME'; retrying in 5s: $patch_err" >&2
            sleep 5
            ;;
          *)
            echo "ERROR: permanent failure registering Longhorn V2 disk '$DISK_NAME' on '$NODE_NAME': $patch_err" >&2
            flock -u 9 || true
            exec 9>&-
            exit 1
            ;;
        esac
      done
      if [ "$patched" != "true" ]; then
        echo "ERROR: timed out waiting for Longhorn admission webhook to accept disk '$DISK_NAME' on '$NODE_NAME'" >&2
        flock -u 9 || true
        exec 9>&-
        exit 1
      fi
    fi

    flock -u 9 || true
    exec 9>&-

    if [ "$skip_custom_owner" = "true" ]; then
      exit 0
    fi

    echo "Waiting for Longhorn V2 block disk '$DISK_NAME' ($DISK_PATH) on '$NODE_NAME' to become Ready and Schedulable..."
    for _ in $(seq 1 36); do
      ready="$("$${KCTL[@]}" -n "$LONGHORN_NS" get nodes.longhorn.io "$NODE_NAME" -o jsonpath="{.status.diskStatus['$DISK_NAME'].conditions[?(@.type==\"Ready\")].status}" 2>/dev/null || true)"
      sched="$("$${KCTL[@]}" -n "$LONGHORN_NS" get nodes.longhorn.io "$NODE_NAME" -o jsonpath="{.status.diskStatus['$DISK_NAME'].conditions[?(@.type==\"Schedulable\")].status}" 2>/dev/null || true)"
      if [ "$ready" = "True" ] && [ "$sched" = "True" ]; then
        echo "Longhorn V2 block disk '$DISK_NAME' on '$NODE_NAME' is Ready and Schedulable."
        exit 0
      fi
      sleep 5
    done
    echo "ERROR: Longhorn V2 block disk '$DISK_NAME' ($DISK_PATH) on '$NODE_NAME' did not become Ready and Schedulable within 180s" >&2
    "$${KCTL[@]}" -n "$LONGHORN_NS" get nodes.longhorn.io "$NODE_NAME" -o yaml >&2 || true
    "$${KCTL[@]}" -n "$LONGHORN_NS" get pods -l app=longhorn-instance-manager -o wide >&2 || true
    exit 1
  EOT

  default_autoscaler_os = length(local.existing_servers_info) == 0 ? "leapmicro" : (
    length(local.existing_cluster_os_labels) == 1 ? local.existing_cluster_os_labels[0] : "microos"
  )

  autoscaler_nodepools_os = [
    for np in var.autoscaler_nodepools :
    coalesce(np.os, local.default_autoscaler_os)
  ]

  node_os_arch_pairs = concat(
    [
      for n in values(local.control_plane_nodes) :
      {
        os           = n.os
        arch         = substr(n.server_type, 0, 3) == "cax" ? "arm" : "x86"
        needs_lookup = try(trimspace(n.os_snapshot_id), "") == ""
      }
    ],
    [
      for n in values(local.agent_nodes) :
      {
        os           = n.os
        arch         = substr(n.server_type, 0, 3) == "cax" ? "arm" : "x86"
        needs_lookup = try(trimspace(n.os_snapshot_id), "") == ""
      }
    ],
    [
      for np in var.autoscaler_nodepools :
      {
        os           = coalesce(np.os, local.default_autoscaler_os)
        arch         = substr(np.server_type, 0, 3) == "cax" ? "arm" : "x86"
        needs_lookup = true
      }
    ],
  )

  os_arch_requirements = {
    microos = {
      arm = anytrue([for p in local.node_os_arch_pairs : p.needs_lookup && p.os == "microos" && p.arch == "arm"])
      x86 = anytrue([for p in local.node_os_arch_pairs : p.needs_lookup && p.os == "microos" && p.arch == "x86"])
    }
    leapmicro = {
      arm = anytrue([for p in local.node_os_arch_pairs : p.needs_lookup && p.os == "leapmicro" && p.arch == "arm"])
      x86 = anytrue([for p in local.node_os_arch_pairs : p.needs_lookup && p.os == "leapmicro" && p.arch == "x86"])
    }
    leap_immutable = {
      arm = anytrue([for p in local.node_os_arch_pairs : p.needs_lookup && p.os == "leap-immutable" && p.arch == "arm"])
      x86 = anytrue([for p in local.node_os_arch_pairs : p.needs_lookup && p.os == "leap-immutable" && p.arch == "x86"])
    }
  }

  # New MicroOS snapshots are distro-specific because they contain exactly one
  # baked SELinux policy. Prefer that explicit contract, but retain unlabeled
  # pre-v3.1 snapshots as a compatibility fallback. Never select an image
  # explicitly labeled for the other Kubernetes distribution.
  microos_x86_snapshots = try(data.hcloud_images.microos_x86_snapshots[0].images, [])
  microos_arm_snapshots = try(data.hcloud_images.microos_arm_snapshots[0].images, [])
  microos_x86_distro_snapshots = [
    for image in local.microos_x86_snapshots : image
    if try(image.labels["kube-hetzner/k8s-distro"], "") == local.kubernetes_distribution
  ]
  microos_arm_distro_snapshots = [
    for image in local.microos_arm_snapshots : image
    if try(image.labels["kube-hetzner/k8s-distro"], "") == local.kubernetes_distribution
  ]
  microos_x86_legacy_snapshots = [
    for image in local.microos_x86_snapshots : image
    if try(image.labels["kube-hetzner/k8s-distro"], "") == ""
  ]
  microos_arm_legacy_snapshots = [
    for image in local.microos_arm_snapshots : image
    if try(image.labels["kube-hetzner/k8s-distro"], "") == ""
  ]

  snapshot_id_by_os = {
    leapmicro = {
      arm = var.leapmicro_arm_snapshot_id != "" ? var.leapmicro_arm_snapshot_id : try(data.hcloud_image.leapmicro_arm_snapshot[0].id, "")
      x86 = var.leapmicro_x86_snapshot_id != "" ? var.leapmicro_x86_snapshot_id : try(data.hcloud_image.leapmicro_x86_snapshot[0].id, "")
    }
    leap-immutable = {
      arm = var.leap_immutable_arm_snapshot_id != "" ? var.leap_immutable_arm_snapshot_id : try(data.hcloud_image.leap_immutable_arm_snapshot[0].id, "")
      x86 = var.leap_immutable_x86_snapshot_id != "" ? var.leap_immutable_x86_snapshot_id : try(data.hcloud_image.leap_immutable_x86_snapshot[0].id, "")
    }
    microos = {
      arm = var.microos_arm_snapshot_id != "" ? var.microos_arm_snapshot_id : try(concat(local.microos_arm_distro_snapshots, local.microos_arm_legacy_snapshots)[0].id, "")
      x86 = var.microos_x86_snapshot_id != "" ? var.microos_x86_snapshot_id : try(concat(local.microos_x86_distro_snapshots, local.microos_x86_legacy_snapshots)[0].id, "")
    }
  }

  k3s_control_plane_kube_proxy_verify_script = <<-EOT
bash -euo pipefail <<'KH_K3S_CP_KUBE_PROXY_VERIFY'
if ! systemctl is-active --quiet k3s; then
  echo "ERROR: k3s.service is not active on this control plane while verifying enable_kube_proxy=false." >&2
  exit 1
fi
if ! command -v ss >/dev/null 2>&1; then
  echo "WARN: ss is unavailable; skipping TCP :10256 embedded kube-proxy check." >&2
  exit 0
fi
if [ "$(id -u)" -ne 0 ]; then
  echo "ERROR: root privileges are required for ss -p inspection of TCP :10256." >&2
  exit 1
fi
for _ in $(seq 1 30); do
  if ! SS_OUT="$(ss -tlnHp '( sport = :10256 )')"; then
    echo "ERROR: ss failed while inspecting TCP :10256 on control plane." >&2
    exit 1
  fi
  if ! printf '%s\n' "$SS_OUT" | grep -Eq 'users:\(\("k3s'; then
    echo "Control plane k3s has released TCP :10256 (disable-kube-proxy active)."
    exit 0
  fi
  sleep 2
done
echo "ERROR: k3s on this control plane is still listening on TCP :10256 (embedded kube-proxy is still active)." >&2
echo "If kubernetes_config_updates_use_kured_sentinel=true deferred restarts, wait for Kured to reboot all control planes (or restart k3s) and re-run terraform apply before agents and Cilium reconcile." >&2
exit 1
KH_K3S_CP_KUBE_PROXY_VERIFY
  EOT

  k3s_agent_kube_proxy_reconcile_script = <<-EOT
bash -euo pipefail <<'KH_K3S_AGENT_KUBE_PROXY_RECONCILE'
if [ "$(id -u)" -eq 0 ]; then
  SS_CMD=(ss)
  SYSCTL_CMD=(systemctl)
elif command -v sudo >/dev/null 2>&1 && sudo -n true >/dev/null 2>&1; then
  SS_CMD=(sudo -n ss)
  SYSCTL_CMD=(sudo -n systemctl)
else
  echo "ERROR: root or passwordless sudo is required to inspect TCP :10256 and reconcile k3s-agent." >&2
  exit 1
fi

if ! "$${SYSCTL_CMD[@]}" is-active --quiet k3s-agent; then
  echo "k3s-agent is not active yet; initial bootstrap will inherit disable-kube-proxy=true from the control plane."
  exit 0
fi
if ! command -v ss >/dev/null 2>&1; then
  echo "WARN: ss is unavailable; restarting k3s-agent to pick up disable-kube-proxy=true." >&2
  "$${SYSCTL_CMD[@]}" restart k3s-agent
  exit 0
fi

check_k3s_holding_10256() {
  local ss_out
  if ! ss_out="$("$${SS_CMD[@]}" -tlnHp '( sport = :10256 )')"; then
    echo "ERROR: ss failed while inspecting TCP :10256 on agent." >&2
    return 2
  fi
  if printf '%s\n' "$ss_out" | grep -Eq 'users:\(\("k3s'; then
    return 0
  fi
  return 1
}

rc=0
check_k3s_holding_10256 || rc=$?
if [ "$rc" -eq 2 ]; then
  exit 1
elif [ "$rc" -eq 1 ]; then
  echo "k3s-agent already has embedded kube-proxy disabled (TCP :10256 not held by k3s); no restart needed."
  exit 0
fi

echo "k3s-agent is still running embedded kube-proxy on TCP :10256; restarting k3s-agent to pick up disable-kube-proxy=true..."
"$${SYSCTL_CMD[@]}" restart k3s-agent
# Allow k3s-agent to finish supervisor sync and async kube-proxy startup (if any) before declaring :10256 clear.
sleep 5
CLEAN_STREAK=0
for _ in $(seq 1 20); do
  if "$${SYSCTL_CMD[@]}" is-active --quiet k3s-agent; then
    rc=0
    check_k3s_holding_10256 || rc=$?
    if [ "$rc" -eq 2 ]; then
      exit 1
    elif [ "$rc" -eq 1 ]; then
      CLEAN_STREAK=$((CLEAN_STREAK + 1))
      if [ "$CLEAN_STREAK" -ge 2 ]; then
        echo "k3s-agent restarted and released TCP :10256."
        exit 0
      fi
      sleep 5
      continue
    fi
  fi
  CLEAN_STREAK=0
  sleep 2
done
echo "ERROR: k3s-agent is still listening on TCP :10256 after restart. Ensure every k3s control-plane supervisor has restarted with disable-kube-proxy: true before re-running terraform apply." >&2
exit 1
KH_K3S_AGENT_KUBE_PROXY_RECONCILE
  EOT

  use_existing_network = var.existing_network != null

  nat_router_node_route_reconcile_script = <<-EOT
bash -euo pipefail <<'KH_NAT_ROUTE_RECONCILE'
: "$${KH_NETWORK_IPV4_CIDR:?KH_NETWORK_IPV4_CIDR must be set}"
: "$${KH_NETWORK_GW_IPV4:?KH_NETWORK_GW_IPV4 must be set}"
: "$${KH_NAT_GATEWAY_IP:?KH_NAT_GATEWAY_IP must be set}"
METRIC=30000

normalize_nm_routes() {
  awk '
    function emit(rec,   dst, nh, mt, n, parts, i) {
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", rec)
      if (rec == "") return
      if (index(rec, "ip =") > 0 || index(rec, "ip=") > 0) {
        dst = ""; nh = ""; mt = ""
        gsub(/[{}]/, "", rec)
        n = split(rec, parts, ",")
        for (i = 1; i <= n; i++) {
          gsub(/^[[:space:]]+|[[:space:]]+$/, "", parts[i])
          if (parts[i] ~ /^ip[[:space:]]*=/) { sub(/^ip[[:space:]]*=[[:space:]]*/, "", parts[i]); dst = parts[i] }
          else if (parts[i] ~ /^nh[[:space:]]*=/) { sub(/^nh[[:space:]]*=[[:space:]]*/, "", parts[i]); nh = parts[i] }
          else if (parts[i] ~ /^mt[[:space:]]*=/) { sub(/^mt[[:space:]]*=[[:space:]]*/, "", parts[i]); mt = parts[i] }
        }
        if (dst != "") {
          if (mt != "") printf "%s %s %s\n", dst, nh, mt
          else printf "%s %s\n", dst, nh
        }
      } else {
        n = split(rec, parts, /[[:space:]]+/)
        if (n >= 3) printf "%s %s %s\n", parts[1], parts[2], parts[3]
        else if (n == 2) printf "%s %s\n", parts[1], parts[2]
      }
    }
    {
      if (index($0, "{") > 0) {
        n = split($0, blocks, "}")
        for (i = 1; i <= n; i++) {
          sub(/^[[:space:],;]*/, "", blocks[i])
          if (blocks[i] != "") emit(blocks[i])
        }
      } else {
        n = split($0, blocks, ",")
        for (i = 1; i <= n; i++) emit(blocks[i])
      }
    }
  '
}

has_runtime_fallback_route() {
  ip -4 route show default dev "$PRIV_IF" 2>/dev/null | awk -v gw="$KH_NETWORK_GW_IPV4" -v mt="$METRIC" '
    {
      gw_ok = 0; mt_ok = 0
      for (i = 1; i <= NF; i++) {
        if ($i == "via" && $(i + 1) == gw) gw_ok = 1
        if ($i == "metric" && $(i + 1) == mt) mt_ok = 1
      }
      if (gw_ok && mt_ok) found = 1
    }
    END { exit !found }
  '
}

PRIV_IF=$(ip -4 route show "$KH_NETWORK_IPV4_CIDR" 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}' | head -n 1)
if [ -z "$PRIV_IF" ]; then
  ROUTE_LINE=$(ip -4 route get "$KH_NETWORK_GW_IPV4" 2>/dev/null || true)
  if [ -n "$ROUTE_LINE" ] && ! printf '%s\n' "$ROUTE_LINE" | grep -q ' via '; then
    PRIV_IF=$(printf '%s\n' "$ROUTE_LINE" | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}' | head -n 1)
  fi
fi
if [ -z "$PRIV_IF" ]; then
  echo "ERROR: Could not determine private network interface for $KH_NETWORK_IPV4_CIDR ($KH_NETWORK_GW_IPV4)." >&2
  exit 1
fi

if ! systemctl is-active --quiet NetworkManager; then
  echo "ERROR: NetworkManager is not active; cannot persist private fallback default route for NAT router migration." >&2
  exit 1
fi

NM_UUID=$(nmcli -g GENERAL.CON-UUID device show "$PRIV_IF" 2>/dev/null | head -n 1)
if [ -z "$NM_UUID" ] || [ "$NM_UUID" = "--" ]; then
  echo "ERROR: No active NetworkManager connection UUID found for $PRIV_IF." >&2
  exit 1
fi

PERSISTED_ROUTES=$(nmcli -g ipv4.routes connection show "$NM_UUID" 2>/dev/null || true)
printf '%s\n' "$PERSISTED_ROUTES" | normalize_nm_routes | while IFS= read -r ROUTE; do
  case "$ROUTE" in
    "0.0.0.0/0 "*)
      nmcli connection modify "$NM_UUID" -ipv4.routes "$ROUTE"
      ;;
  esac
done

nmcli connection modify "$NM_UUID" +ipv4.routes "0.0.0.0/0 $KH_NETWORK_GW_IPV4 $METRIC"
nmcli connection modify "$NM_UUID" ipv4.never-default yes
nmcli connection modify "$NM_UUID" ipv6.never-default yes
nmcli connection modify "$NM_UUID" ipv4.route-metric "$METRIC"
nmcli device reapply "$PRIV_IF" >/dev/null 2>&1 || nmcli connection up "$NM_UUID" >/dev/null

if ! nmcli -g ipv4.routes connection show "$NM_UUID" | normalize_nm_routes | awk -v gw="$KH_NETWORK_GW_IPV4" -v mt="$METRIC" '$1=="0.0.0.0/0" && $2==gw && $3==mt {found=1} END {exit !found}'; then
  echo "ERROR: Persisted NetworkManager fallback route verification failed on $PRIV_IF ($NM_UUID)." >&2
  exit 1
fi

if ! has_runtime_fallback_route; then
  ip -4 route replace default via "$KH_NETWORK_GW_IPV4" dev "$PRIV_IF" metric "$METRIC"
fi
if ! has_runtime_fallback_route; then
  echo "ERROR: Runtime fallback default route via $KH_NETWORK_GW_IPV4 metric $METRIC on $PRIV_IF is missing." >&2
  exit 1
fi

PING_OK=false
for _ in $(seq 1 15); do
  if ping -c 1 -W 2 "$KH_NAT_GATEWAY_IP" >/dev/null 2>&1; then
    PING_OK=true
    break
  fi
  sleep 2
done
if [ "$PING_OK" != "true" ]; then
  echo "ERROR: NAT gateway $KH_NAT_GATEWAY_IP is not reachable over private interface $PRIV_IF." >&2
  exit 1
fi

echo "Verified persisted private fallback default route (0.0.0.0/0 via $KH_NETWORK_GW_IPV4 metric $METRIC on $PRIV_IF) and NAT gateway reachability ($KH_NAT_GATEWAY_IP)."
KH_NAT_ROUTE_RECONCILE
  EOT

  use_nat_router                           = var.nat_router != null
  nat_router_retain_node_public_ips        = var.nat_router != null && coalesce(try(var.nat_router.retain_node_public_ips, null), false)
  nat_router_force_private_nodes           = local.use_nat_router && !local.nat_router_retain_node_public_ips
  ssh_prefer_private_network_control_plane = var.ssh_use_private_network || local.nat_router_retain_node_public_ips
  ssh_prefer_private_network_by_agent = {
    for k, v in local.agent_nodes :
    k => var.ssh_use_private_network || (local.nat_router_retain_node_public_ips && v.network_id == 0)
  }

  use_per_nodepool_subnets = var.network_subnet_mode == "per_nodepool"

  control_plane_primary_network_id_by_node = {
    for node_key, node in local.control_plane_nodes :
    node_key => (node.network_id == 0 ? data.hcloud_network.k3s.id : node.network_id)
  }

  agent_primary_network_id_by_node = {
    for node_key, node in local.agent_nodes :
    node_key => (node.network_id == 0 ? data.hcloud_network.k3s.id : node.network_id)
  }

  cluster_primary_network_keys = toset(concat(
    [for _, node in local.control_plane_nodes : node.network_id],
    [for _, node in local.agent_nodes : node.network_id],
  ))

  nodepool_network_refs = merge(
    {
      for node_key, node in local.control_plane_nodes :
      "control-plane:${node_key}" => node.network_id
    },
    {
      for node_key, node in local.agent_nodes :
      "agent:${node_key}" => node.network_id
    },
    {
      for index, nodepool in var.autoscaler_nodepools :
      "autoscaler:${index}" => local.autoscaler_effective_network_id_by_index[index]
    }
  )

  network_gw_ipv4_by_network_id = merge(
    { (data.hcloud_network.k3s.id) = cidrhost(data.hcloud_network.k3s.ip_range, 1) },
    [
      for _, network in data.hcloud_network.additional_nodepool_networks :
      { (network.id) = cidrhost(network.ip_range, 1) }
    ]...
  )

  network_ipv4_cidr_by_network_id = merge(
    { (data.hcloud_network.k3s.id) = data.hcloud_network.k3s.ip_range },
    [
      for _, network in data.hcloud_network.additional_nodepool_networks :
      { (network.id) = network.ip_range }
    ]...
  )

  k8s_install_network_env_by_control_plane = {
    for node_key, network_id in local.control_plane_primary_network_id_by_node :
    node_key => [
      "KH_NETWORK_IPV4_CIDR='${local.network_ipv4_cidr_by_network_id[network_id]}'",
      "KH_NETWORK_GW_IPV4='${local.network_gw_ipv4_by_network_id[network_id]}'",
    ]
  }

  k8s_install_network_env_by_agent = {
    for node_key, network_id in local.agent_primary_network_id_by_node :
    node_key => [
      "KH_NETWORK_IPV4_CIDR='${local.network_ipv4_cidr_by_network_id[network_id]}'",
      "KH_NETWORK_GW_IPV4='${local.network_gw_ipv4_by_network_id[network_id]}'",
    ]
  }

  external_agent_network_ids = distinct([
    for _, node in local.agent_nodes :
    node.network_id
    if node.network_id != 0
  ])

  control_plane_effective_extra_network_ids_by_node = {
    for node_key, node in local.control_plane_nodes :
    node_key => distinct([
      for network_id in concat(var.extra_network_ids, local.cross_network_transport_enabled ? [] : local.external_agent_network_ids) :
      network_id
      if network_id != 0 && network_id != node.network_id
    ])
  }

  agent_effective_extra_network_ids_by_node = {
    for node_key, node in local.agent_nodes :
    node_key => distinct([
      for network_id in var.extra_network_ids : network_id
      if network_id != 0 && network_id != node.network_id
    ])
  }

  uses_multi_primary_network = length(local.cluster_primary_network_keys) > 1

  control_plane_total_network_attachments_by_node = {
    for node_key, node in local.control_plane_nodes :
    node_key => 1 + length(local.control_plane_effective_extra_network_ids_by_node[node_key])
  }

  agent_total_network_attachments_by_node = {
    for node_key, node in local.agent_nodes :
    node_key => 1 + length(local.agent_effective_extra_network_ids_by_node[node_key])
  }

  control_plane_effective_join_endpoint_type_by_node = {
    for node_key, node in local.control_plane_nodes :
    node_key => local.multinetwork_overlay_enabled ? "public" : node.join_endpoint_type
  }

  agent_effective_join_endpoint_type_by_node = {
    for node_key, node in local.agent_nodes :
    node_key => local.multinetwork_overlay_enabled ? "public" : node.join_endpoint_type
  }

  autoscaler_effective_join_endpoint_type_by_index = {
    for index, nodepool in var.autoscaler_nodepools :
    index => local.multinetwork_overlay_enabled ? "public" : coalesce(nodepool.join_endpoint_type, "private")
  }

  k3s_agent_join_endpoint_by_node = {
    for node_key, _ in local.agent_nodes :
    node_key => local.node_transport_tailscale_enabled ? local.tailscale_k3s_join_endpoint : (local.agent_effective_join_endpoint_type_by_node[node_key] == "public" ? local.control_plane_public_endpoint : local.control_plane_private_endpoint)
  }

  rke2_agent_join_endpoint_by_node = {
    for node_key, _ in local.agent_nodes :
    node_key => local.node_transport_tailscale_enabled ? local.tailscale_rke2_join_endpoint : (local.agent_effective_join_endpoint_type_by_node[node_key] == "public" ? local.rke2_public_join_endpoint : local.rke2_private_join_endpoint)
  }

  public_join_endpoint_enabled = anytrue(concat(
    [for _, endpoint_type in local.control_plane_effective_join_endpoint_type_by_node : endpoint_type == "public"],
    [for _, endpoint_type in local.agent_effective_join_endpoint_type_by_node : endpoint_type == "public"],
    [for _, endpoint_type in local.autoscaler_effective_join_endpoint_type_by_index : endpoint_type == "public"]
  ))

  public_overlay_outbound_firewall_rules = concat(
    local.public_join_endpoint_enabled ? [
      {
        description     = "Allow Outbound Kubernetes API Requests"
        direction       = "out"
        protocol        = "tcp"
        port            = tostring(var.kubernetes_api_port)
        destination_ips = ["0.0.0.0/0", "::/0"]
      }
    ] : [],
    local.node_transport_tailscale_enabled ? [
      {
        description     = "Allow Outbound Tailscale Direct WireGuard"
        direction       = "out"
        protocol        = "udp"
        port            = "41641"
        destination_ips = ["0.0.0.0/0", "::/0"]
      },
      {
        description     = "Allow Outbound Tailscale STUN"
        direction       = "out"
        protocol        = "udp"
        port            = "3478"
        destination_ips = ["0.0.0.0/0", "::/0"]
      }
    ] : [],
    local.multinetwork_overlay_enabled ? [
      {
        description     = "Allow Outbound Kubelet API for public overlay nodes"
        direction       = "out"
        protocol        = "tcp"
        port            = "10250"
        destination_ips = ["0.0.0.0/0", "::/0"]
      },
      {
        description     = "Allow Outbound Cilium Health for public overlay nodes"
        direction       = "out"
        protocol        = "tcp"
        port            = "4240"
        destination_ips = ["0.0.0.0/0", "::/0"]
      },
      {
        description     = "Allow Outbound Cilium WireGuard public overlay peer traffic"
        direction       = "out"
        protocol        = "udp"
        port            = "51871"
        destination_ips = ["0.0.0.0/0", "::/0"]
      },
      {
        description     = "Allow Outbound Cilium Geneve public overlay peer traffic"
        direction       = "out"
        protocol        = "udp"
        port            = "6081"
        destination_ips = ["0.0.0.0/0", "::/0"]
      }
    ] : []
  )

  restricted_outbound_firewall_rules = flatten([
    [
      {
        description     = "Allow Outbound ICMP Ping Requests"
        direction       = "out"
        protocol        = "icmp"
        port            = ""
        destination_ips = ["0.0.0.0/0", "::/0"]
      },
      {
        description     = "Allow Outbound TCP DNS Requests"
        direction       = "out"
        protocol        = "tcp"
        port            = "53"
        destination_ips = ["0.0.0.0/0", "::/0"]
      },
      {
        description     = "Allow Outbound UDP DNS Requests"
        direction       = "out"
        protocol        = "udp"
        port            = "53"
        destination_ips = ["0.0.0.0/0", "::/0"]
      },
      {
        description     = "Allow Outbound HTTP Requests"
        direction       = "out"
        protocol        = "tcp"
        port            = "80"
        destination_ips = ["0.0.0.0/0", "::/0"]
      },
      {
        description     = "Allow Outbound HTTPS Requests"
        direction       = "out"
        protocol        = "tcp"
        port            = "443"
        destination_ips = ["0.0.0.0/0", "::/0"]
      }
    ],
    local.public_overlay_outbound_firewall_rules,
    [
      {
        description     = "Allow Outbound UDP NTP Requests"
        direction       = "out"
        protocol        = "udp"
        port            = "123"
        destination_ips = ["0.0.0.0/0", "::/0"]
      }
    ]
  ])

  k3s_private_join_host_by_control_plane = {
    for node_key, _ in local.control_plane_nodes :
    node_key => (
      var.enable_control_plane_load_balancer ? local.control_plane_private_host : (
        length(local.control_plane_nodes) <= 1 ? null : (
          module.control_planes[node_key].private_ipv4_address == module.control_planes[keys(module.control_planes)[0]].private_ipv4_address ?
          module.control_planes[keys(module.control_planes)[1]].private_ipv4_address :
          module.control_planes[keys(module.control_planes)[0]].private_ipv4_address
        )
      )
    )
  }

  k3s_control_plane_join_endpoint_by_node = {
    for node_key, _ in local.control_plane_nodes :
    node_key => (
      local.control_plane_effective_join_endpoint_type_by_node[node_key] == "public"
      ? local.control_plane_public_endpoint
      : (
        var.control_plane_endpoint != null
        ? var.control_plane_endpoint
        : (local.k3s_private_join_host_by_control_plane[node_key] == null ? null : "https://${local.k3s_private_join_host_by_control_plane[node_key]}:${var.kubernetes_api_port}")
      )
    )
  }

  rke2_control_plane_join_endpoint_by_node = {
    for node_key, _ in local.control_plane_nodes :
    node_key => local.control_plane_effective_join_endpoint_type_by_node[node_key] == "public" ? local.rke2_public_join_endpoint : local.rke2_private_join_endpoint
  }

  k3s_autoscaler_join_endpoint_by_index = {
    for index, _ in var.autoscaler_nodepools :
    index => local.node_transport_tailscale_enabled ? local.tailscale_k3s_join_endpoint : (local.autoscaler_effective_join_endpoint_type_by_index[index] == "public" ? local.control_plane_public_endpoint : local.control_plane_private_endpoint)
  }

  rke2_autoscaler_join_endpoint_by_index = {
    for index, _ in var.autoscaler_nodepools :
    index => local.node_transport_tailscale_enabled ? local.tailscale_rke2_join_endpoint : (local.autoscaler_effective_join_endpoint_type_by_index[index] == "public" ? local.rke2_public_join_endpoint : local.rke2_private_join_endpoint)
  }

  ssh_bastion = coalesce(
    local.use_nat_router ? {
      bastion_host        = var.use_private_nat_router_bastion ? local.nat_router_ip[0] : hcloud_server.nat_router[0].ipv4_address
      bastion_port        = var.ssh_port
      bastion_user        = "nat-router"
      bastion_private_key = var.ssh_private_key
    } : null,
    var.optional_bastion_host,
    {
      bastion_host        = null
      bastion_port        = null
      bastion_user        = null
      bastion_private_key = null
    }
  )

  # Create subnets from the base network CIDR.
  # Control planes allocate from the end of the range and agents from the start (0, 1, 2...)
  network_ipv4_subnets = [for index in range(var.subnet_count) : cidrsubnet(var.network_ipv4_cidr, log(var.subnet_count, 2), index)]

  cluster_ipv4_cidr_effective = var.cluster_ipv4_cidr != null && trimspace(var.cluster_ipv4_cidr) != "" ? var.cluster_ipv4_cidr : null
  service_ipv4_cidr_effective = var.service_ipv4_cidr != null && trimspace(var.service_ipv4_cidr) != "" ? var.service_ipv4_cidr : null
  cluster_ipv6_cidr_effective = var.cluster_ipv6_cidr != null && trimspace(var.cluster_ipv6_cidr) != "" ? var.cluster_ipv6_cidr : null
  service_ipv6_cidr_effective = var.service_ipv6_cidr != null && trimspace(var.service_ipv6_cidr) != "" ? var.service_ipv6_cidr : null
  cluster_has_ipv4            = local.cluster_ipv4_cidr_effective != null
  cluster_has_ipv6            = local.cluster_ipv6_cidr_effective != null

  # k3s/RKE2 require node-ip to advertise the same address families as the
  # cluster-cidr/service-cidr:
  #   "cluster-cidr: [...] and node-ip: [...], must share the same IP version"
  # Hetzner Cloud Networks are IPv4-only, so the IPv6 half of node-ip is necessarily
  # the node's public IPv6 address. compact() keeps this a no-op when a node has no
  # public IPv6 (enable_public_ipv6 = false), which the validation contract rejects
  # up front for dual-stack clusters.
  control_plane_node_ip_by_node = {
    for k, v in module.control_planes :
    k => join(",", compact([
      local.cluster_has_ipv4 ? v.private_ipv4_address : null,
      local.cluster_has_ipv6 ? v.ipv6_address : null,
    ]))
  }
  agent_node_ip_by_node = {
    for k, v in module.agents :
    k => join(",", compact([
      local.cluster_has_ipv4 ? v.private_ipv4_address : null,
      local.cluster_has_ipv6 ? v.ipv6_address : null,
    ]))
  }
  control_plane_public_overlay_node_ip_by_node = {
    for k, v in module.control_planes :
    k => join(",", compact([
      local.cluster_has_ipv4 ? v.ipv4_address : null,
      local.cluster_has_ipv6 ? v.ipv6_address : null,
    ]))
  }
  agent_public_overlay_node_ip_by_node = {
    for k, v in module.agents :
    k => join(",", compact([
      local.cluster_has_ipv4 ? v.ipv4_address : null,
      local.cluster_has_ipv6 ? v.ipv6_address : null,
    ]))
  }

  cluster_cidrs = compact([
    local.cluster_ipv4_cidr_effective,
    local.cluster_ipv6_cidr_effective,
  ])
  service_cidrs = compact([
    local.service_ipv4_cidr_effective,
    local.service_ipv6_cidr_effective,
  ])

  cluster_cidr = join(",", local.cluster_cidrs)
  service_cidr = join(",", local.service_cidrs)

  # By convention the DNS service (usually core-dns) is assigned the 10th IP address in the service CIDR block
  cluster_dns_ipv4 = var.cluster_dns_ipv4 != null ? var.cluster_dns_ipv4 : (local.service_ipv4_cidr_effective != null ? cidrhost(local.service_ipv4_cidr_effective, 10) : null)
  cluster_dns_ipv6 = local.service_ipv6_cidr_effective != null ? cidrhost(local.service_ipv6_cidr_effective, 10) : null
  cluster_dns_values = compact([
    local.cluster_dns_ipv4,
    local.cluster_dns_ipv6,
  ])
  cluster_dns                          = join(",", local.cluster_dns_values)
  ipv4_only_coredns_aaaa_filter_script = <<-EOT
KUBECTL="__KUBECTL__"
for COREDNS_CONFIGMAP in coredns rke2-coredns-rke2-coredns; do
  COREFILE="$($KUBECTL -n kube-system get configmap "$COREDNS_CONFIGMAP" -o jsonpath='{.data.Corefile}' 2>/dev/null || true)"
  if [ -n "$COREFILE" ] && ! printf '%s\n' "$COREFILE" | grep -q 'kube-hetzner-disable-ipv6-dns'; then
    printf '%s\n' "$COREFILE" | awk '
      BEGIN { inserted = 0 }
      /^\.:53[[:space:]]*\{/ && inserted == 0 {
        print
        print "    # kube-hetzner-disable-ipv6-dns"
        print "    template IN AAAA . {"
        print "        rcode NOERROR"
        print "    }"
        inserted = 1
        next
      }
      { print }
    ' > /tmp/kube-hetzner-Corefile
    $KUBECTL -n kube-system create configmap "$COREDNS_CONFIGMAP" --from-file=Corefile=/tmp/kube-hetzner-Corefile --dry-run=client -o yaml | $KUBECTL apply -f -
    $KUBECTL -n kube-system rollout restart "deployment/$COREDNS_CONFIGMAP" >/dev/null 2>&1 || true
  fi
done
EOT

  legacy_hetzner_ccm_cleanup_script = <<-EOT
KUBECTL="__KUBECTL__"

delete_legacy_ccm_resource() {
  resource="$1"
  name="$2"
  namespace="$${3:-}"

  if [ -n "$namespace" ]; then
    managed_by="$($KUBECTL -n "$namespace" get "$resource/$name" -o jsonpath='{.metadata.labels.app\.kubernetes\.io/managed-by}' 2>/dev/null || true)"
  else
    managed_by="$($KUBECTL get "$resource/$name" -o jsonpath='{.metadata.labels.app\.kubernetes\.io/managed-by}' 2>/dev/null || true)"
  fi

  if [ "$managed_by" = "Helm" ]; then
    echo "Keeping Helm-managed $resource/$name"
    return 0
  fi

  if [ -n "$namespace" ]; then
    $KUBECTL -n "$namespace" delete "$resource/$name" --ignore-not-found
  else
    $KUBECTL delete "$resource/$name" --ignore-not-found
  fi
}

delete_legacy_ccm_resource serviceaccount hcloud-cloud-controller-manager kube-system
delete_legacy_ccm_resource deployment hcloud-cloud-controller-manager kube-system
delete_legacy_ccm_resource clusterrole system:hcloud-cloud-controller-manager
delete_legacy_ccm_resource clusterrolebinding system:hcloud-cloud-controller-manager
delete_legacy_ccm_resource clusterrolebinding system:hcloud-cloud-controller-manager:restricted
EOT

  post_install_readiness_deployments = concat(
    [
      {
        namespace = "kube-system"
        name      = "hcloud-cloud-controller-manager"
      }
    ],
    var.enable_hetzner_csi ? [
      {
        namespace = "kube-system"
        name      = "hcloud-csi-controller"
      }
    ] : [],
    var.cni_plugin == "cilium" ? [
      {
        namespace = "kube-system"
        name      = "cilium-operator"
      }
    ] : [],
    var.cni_plugin == "cilium" && var.cilium_egress_gateway_enabled && var.cilium_egress_gateway_ha_enabled ? [
      {
        namespace = "kube-system"
        name      = "cilium-egress-ha"
      }
    ] : [],
    local.is_managed_ingress_controller ? [
      {
        namespace = local.ingress_controller_namespace
        name      = local.ingress_controller_service_names[var.ingress_controller]
      }
    ] : [],
    var.enable_cert_manager || var.enable_rancher ? [
      {
        namespace = "cert-manager"
        name      = "cert-manager"
      },
      {
        namespace = "cert-manager"
        name      = "cert-manager-cainjector"
      },
      {
        namespace = "cert-manager"
        name      = "cert-manager-webhook"
      }
    ] : [],
    var.enable_longhorn ? [
      {
        namespace = var.longhorn_namespace
        name      = "longhorn-driver-deployer"
      },
      {
        namespace = var.longhorn_namespace
        name      = "longhorn-ui"
      }
    ] : [],
    var.enable_system_upgrade_controller ? [
      {
        namespace = "system-upgrade"
        name      = "system-upgrade-controller"
      }
    ] : []
  )

  post_install_readiness_helm_chart_names = concat(
    ["hcloud-cloud-controller-manager"],
    var.enable_hetzner_csi ? ["hcloud-csi"] : [],
    local.is_managed_ingress_controller ? [var.ingress_controller] : [],
    var.cni_plugin == "cilium" ? ["cilium"] : [],
    var.enable_longhorn ? ["longhorn"] : [],
    var.enable_csi_driver_smb ? ["csi-driver-smb"] : [],
    var.enable_cert_manager || var.enable_rancher ? ["cert-manager"] : [],
    var.enable_rancher ? ["rancher"] : []
  )

  post_install_readiness_wait_deployment_commands = join("\n", [
    for target in local.post_install_readiness_deployments :
    "wait_deployment ${jsonencode(target.namespace)} ${jsonencode(target.name)} 600"
  ])

  post_install_readiness_wait_helm_job_commands_900 = join("\n", [
    for chart_name in local.post_install_readiness_helm_chart_names :
    "wait_helm_install_job \"kube-system\" ${jsonencode(chart_name)} 900"
  ])

  post_install_readiness_wait_helm_job_commands_300 = join("\n", [
    for chart_name in local.post_install_readiness_helm_chart_names :
    "wait_helm_install_job \"kube-system\" ${jsonencode(chart_name)} 300"
  ])

  post_install_readiness_wait_script = <<-EOT
KUBECTL="__KUBECTL__"

wait_deployment() {
  ns="$1"
  name="$2"
  timeout_seconds="$3"

  deadline="$(($(date +%s) + timeout_seconds))"

  request_timeout_before_deadline() {
    request_now="$(date +%s)"
    [ "$request_now" -lt "$deadline" ] || return 1

    request_remaining="$((deadline - request_now))"
    if [ "$request_remaining" -lt 30 ]; then
      printf '%s\n' "$request_remaining"
    else
      printf '30\n'
    fi
  }

  while true; do
    now="$(date +%s)"
    if [ "$now" -ge "$deadline" ]; then
      echo "Timed out waiting for deployment/$name (or daemonset/$name) to become available in namespace $ns"
      return 1
    fi

    request_seconds="$(request_timeout_before_deadline)" || continue
    if $KUBECTL --request-timeout="$${request_seconds}s" get ns "$ns" >/dev/null 2>&1; then
      request_seconds="$(request_timeout_before_deadline)" || continue
      if $KUBECTL --request-timeout="$${request_seconds}s" -n "$ns" get "deployment/$name" >/dev/null 2>&1; then
        echo "Waiting for deployment/$name in namespace $ns"
        request_seconds="$(request_timeout_before_deadline)" || continue
        if $KUBECTL --request-timeout="$${request_seconds}s" -n "$ns" wait --for=condition=Available --timeout="$${request_seconds}s" "deployment/$name"; then
          return 0
        fi
      else
        # Ingress controllers can run as a DaemonSet (for example
        # controller.kind=DaemonSet), in which case no Deployment exists.
        request_seconds="$(request_timeout_before_deadline)" || continue
        if $KUBECTL --request-timeout="$${request_seconds}s" -n "$ns" get "daemonset/$name" >/dev/null 2>&1; then
          echo "Waiting for daemonset/$name in namespace $ns"
          request_seconds="$(request_timeout_before_deadline)" || continue
          if $KUBECTL --request-timeout="$${request_seconds}s" -n "$ns" rollout status --timeout="$${request_seconds}s" "daemonset/$name"; then
            return 0
          fi
        fi
      fi
    fi

    now="$(date +%s)"
    [ "$now" -lt "$deadline" ] || continue
    remaining_seconds="$((deadline - now))"
    sleep_seconds=5
    if [ "$remaining_seconds" -lt "$sleep_seconds" ]; then
      sleep_seconds="$remaining_seconds"
    fi

    # Helm can replace a deployment between get and wait. Retry that race
    # against the original deadline instead of treating NotFound as terminal.
    sleep "$sleep_seconds"
  done
}

wait_helm_install_job() {
  ns="$1"
  chart_name="$2"
  timeout_seconds="$3"

  $KUBECTL --request-timeout=30s get ns "$ns" >/dev/null 2>&1 || return 0

  jobs="$($KUBECTL --request-timeout=30s -n "$ns" get job -o name 2>/dev/null | grep -E "^job.batch/helm-install-$chart_name($|-)" || true)"
  if [ -z "$jobs" ]; then
    return 0
  fi

  echo "Waiting for Helm install job(s) for $chart_name in namespace $ns"
  printf '%s\n' "$jobs" | xargs $KUBECTL --request-timeout="$${timeout_seconds}s" -n "$ns" wait --for=condition=Complete --timeout="$${timeout_seconds}s"
}

${local.post_install_readiness_wait_helm_job_commands_900}

${local.post_install_readiness_wait_deployment_commands}

${local.post_install_readiness_wait_helm_job_commands_300}
EOT

  hetzner_ccm_networking_enabled       = local.cluster_has_ipv4 && !local.multi_network_hcloud_split_enabled
  hetzner_ccm_route_cluster_cidr       = local.cluster_ipv4_cidr_effective != null ? local.cluster_ipv4_cidr_effective : ""
  hetzner_ccm_instances_address_family = local.cluster_has_ipv6 ? (local.cluster_has_ipv4 ? "dualstack" : "ipv6") : "ipv4"

  # Keep the legacy single-network value available for templates that still
  # assume one primary network.
  network_gw_ipv4 = local.network_gw_ipv4_by_network_id[data.hcloud_network.k3s.id]

  # if we are in a single cluster config, we use the default klipper lb instead of Hetzner LB
  control_plane_count    = length(var.control_plane_nodepools) > 0 ? sum([for v in var.control_plane_nodepools : length(coalesce(v.nodes, {})) + coalesce(v.count, 0)]) : 0
  agent_count            = length(var.agent_nodepools) > 0 ? sum([for v in var.agent_nodepools : length(coalesce(v.nodes, {})) + coalesce(v.count, 0)]) : 0
  autoscaler_max_count   = length(var.autoscaler_nodepools) > 0 ? sum([for v in var.autoscaler_nodepools : v.max_nodes]) : 0
  is_single_node_cluster = (local.control_plane_count + local.agent_count + local.autoscaler_max_count) == 1

  using_klipper_lb = var.enable_klipper_metal_lb || local.is_single_node_cluster

  has_external_load_balancer_base = local.using_klipper_lb || var.ingress_controller == "none"
  combine_load_balancers_effective = (
    var.reuse_control_plane_load_balancer &&
    var.enable_control_plane_load_balancer &&
    !local.has_external_load_balancer_base
  )
  has_external_load_balancer = local.has_external_load_balancer_base || local.combine_load_balancers_effective
  skip_ingress_lb_wait       = local.has_external_load_balancer_base || var.ingress_controller == "custom"
  load_balancer_name         = "${var.cluster_name}-${var.ingress_controller}"
  managed_ingress_controllers = [
    "traefik",
    "nginx",
    "haproxy"
  ]
  is_managed_ingress_controller = contains(local.managed_ingress_controllers, var.ingress_controller)

  ingress_controller_service_names = {
    "traefik" = "traefik"
    "nginx"   = "nginx-ingress-nginx-controller"
    "haproxy" = "haproxy-kubernetes-ingress"
  }

  ingress_load_balancer_destroy_cleanup_enabled       = local.is_managed_ingress_controller && !local.has_external_load_balancer
  ingress_load_balancer_destroy_cleanup_service_names = join(" ", sort(distinct(values(local.ingress_controller_service_names))))
  ingress_load_balancer_destroy_cleanup_script        = <<-EOT
set +e

timeout 120 bash <<'KH_INGRESS_LB_CLEANUP' || true
set +e
KUBECTL=${jsonencode(local.kubectl_cli)}
INGRESS_NAMESPACE=${jsonencode(local.ingress_controller_namespace)}
INGRESS_SERVICE_NAMES=${jsonencode(local.ingress_load_balancer_destroy_cleanup_service_names)}

if [ -z "$INGRESS_NAMESPACE" ] || [ -z "$INGRESS_SERVICE_NAMES" ]; then
  echo "No module-managed ingress LoadBalancer Service cleanup target is configured."
  exit 0
fi

if ! $KUBECTL get namespace "$INGRESS_NAMESPACE" >/dev/null 2>&1; then
  echo "Namespace $INGRESS_NAMESPACE is already absent; skipping ingress LoadBalancer Service cleanup."
  exit 0
fi

for service_name in $INGRESS_SERVICE_NAMES; do
  if ! $KUBECTL -n "$INGRESS_NAMESPACE" get "service/$service_name" >/dev/null 2>&1; then
    echo "service/$service_name is already absent in namespace $INGRESS_NAMESPACE."
    continue
  fi

  echo "Deleting module-managed ingress LoadBalancer service/$service_name in namespace $INGRESS_NAMESPACE."
  $KUBECTL -n "$INGRESS_NAMESPACE" delete "service/$service_name" --ignore-not-found=true --wait=false || true
  $KUBECTL -n "$INGRESS_NAMESPACE" wait --for=delete "service/$service_name" --timeout=120s || true
done

# NOTE deliberately NO settle wait here: once the Service is gone the CCM
# deletes the adopted LB asynchronously. Waiting for that deletion makes
# terraform's own hcloud_load_balancer_network detach fail hard (422
# resource not found, observed 6/6 in CI); not waiting leaves only a benign
# already-detaching race that an idempotent destroy retry absorbs. The real
# fix is single-ownership of the ingress LB (tracked as a post-v3.0 design item).
exit 0
KH_INGRESS_LB_CLEANUP

exit 0
EOT
  ingress_load_balancer_destroy_cleanup_input = {
    ssh_user            = "root"
    ssh_private_key     = var.ssh_private_key
    ssh_agent_identity  = local.ssh_agent_identity
    ssh_host            = local.first_control_plane_ip
    ssh_port            = var.ssh_port
    ssh_timeout         = "45s"
    bastion_host        = local.ssh_bastion.bastion_host
    bastion_port        = local.ssh_bastion.bastion_port
    bastion_user        = local.ssh_bastion.bastion_user
    bastion_private_key = local.ssh_bastion.bastion_private_key
    cleanup_script      = local.ingress_load_balancer_destroy_cleanup_script
  }

  agent_drain_on_destroy_script_body = <<-EOT
if [ "$ENABLED" != "true" ]; then
  echo "agent_drain_on_destroy is disarmed (enabled=$ENABLED); skipping drain for $NODE_NAME."
  exit 0
fi

read -r -a KCTL <<< "$KUBECTL"

LOCK_FILE="/run/kh-agent-drain.lock"
LOCK_WAIT=$((TIMEOUT > 600 ? TIMEOUT * 4 : 2400))
if command -v flock >/dev/null 2>&1; then
  exec 9>"$LOCK_FILE"
  if ! flock -w "$LOCK_WAIT" 9; then
    echo "ERROR: Timed out waiting for drain serialization lock $LOCK_FILE before draining $NODE_NAME." >&2
    exit 1
  fi
fi

API_READY=false
for _ in $(seq 1 15); do
  if [ "$("$${KCTL[@]}" get --raw=/readyz 9>&- 2>/dev/null || true)" = "ok" ]; then
    API_READY=true
    break
  fi
  sleep 2
done

if [ "$API_READY" != "true" ]; then
  echo "ERROR: Kubernetes API /readyz is unreachable; refusing to destroy agent $NODE_NAME undrained. If the first control plane is still SSH-reachable and you are intentionally tearing down the cluster, disarm first (agent_drain_on_destroy = { enabled = false } + terraform apply); if SSH itself is unreachable, remove the drain guard from state with 'terraform state rm'." >&2
  exit 1
fi

if ! "$${KCTL[@]}" get node "$NODE_NAME" 9>&- >/dev/null 2>&1; then
  echo "Kubernetes node $NODE_NAME is already absent; nothing to drain."
  if [ "$DELETE_NODE" = "true" ]; then
    "$${KCTL[@]}" -n kube-system delete secret "$${NODE_NAME}.node-password.k3s" "$${NODE_NAME}.node-password.rke2" --ignore-not-found=true 9>&- >/dev/null 2>&1 || true
  fi
  exit 0
fi

echo "Cordoning Kubernetes node $NODE_NAME before destroy..."
"$${KCTL[@]}" cordon "$NODE_NAME" 9>&-

if [ "$EVICT_LONGHORN" = "true" ] && "$${KCTL[@]}" -n "$LONGHORN_NS" get nodes.longhorn.io "$NODE_NAME" 9>&- >/dev/null 2>&1; then
  echo "Disabling Longhorn scheduling and requesting replica eviction on $NODE_NAME (namespace=$LONGHORN_NS)..."
  "$${KCTL[@]}" -n "$LONGHORN_NS" patch nodes.longhorn.io "$NODE_NAME" --type=merge -p '{"spec":{"allowScheduling":false,"evictionRequested":true}}' 9>&-

  DEADLINE=$((SECONDS + TIMEOUT))
  while true; do
    if ! REPLICAS_RAW="$("$${KCTL[@]}" -n "$LONGHORN_NS" get replicas.longhorn.io -o custom-columns=NAME:.metadata.name,NODE:.spec.nodeID --no-headers 9>&- 2>&1)"; then
      if [ "$SECONDS" -ge "$DEADLINE" ]; then
        echo "ERROR: Timed out querying Longhorn replicas for $NODE_NAME: $REPLICAS_RAW" >&2
        exit 1
      fi
      echo "Warning: transient error querying Longhorn replicas; retrying..."
      sleep 5
      continue
    fi

    REPLICAS="$(printf '%s\n' "$REPLICAS_RAW" | awk -v node="$NODE_NAME" '$2 == node {print $1}')"
    if [ -z "$REPLICAS" ]; then
      echo "All Longhorn replicas have been evicted from $NODE_NAME."
      break
    fi

    if [ "$SECONDS" -ge "$DEADLINE" ]; then
      echo "ERROR: Timed out after $${TIMEOUT}s waiting for Longhorn replicas to evict from $NODE_NAME:" >&2
      printf '%s\n' "$REPLICAS" >&2
      exit 1
    fi

    REM_COUNT="$(printf '%s\n' "$REPLICAS" | wc -l | tr -d ' ')"
    echo "Waiting for $REM_COUNT Longhorn replica(s) on $NODE_NAME to evict..."
    sleep 5
  done
fi

echo "Draining Kubernetes node $NODE_NAME (timeout=$${TIMEOUT}s, respecting PodDisruptionBudgets)..."
"$${KCTL[@]}" drain "$NODE_NAME" \
  --ignore-daemonsets \
  --delete-emptydir-data \
  --timeout="$${TIMEOUT}s" 9>&-

if [ "$DELETE_NODE" = "true" ]; then
  echo "Deleting Kubernetes node object $NODE_NAME and stale node-password secret(s)..."
  "$${KCTL[@]}" delete node "$NODE_NAME" --ignore-not-found=true 9>&-
  "$${KCTL[@]}" -n kube-system delete secret "$${NODE_NAME}.node-password.k3s" "$${NODE_NAME}.node-password.rke2" --ignore-not-found=true 9>&-
  if [ "$EVICT_LONGHORN" = "true" ] && "$${KCTL[@]}" -n "$LONGHORN_NS" get nodes.longhorn.io "$NODE_NAME" 9>&- >/dev/null 2>&1; then
    "$${KCTL[@]}" -n "$LONGHORN_NS" patch nodes.longhorn.io "$NODE_NAME" --type=merge -p '{"spec":{"evictionRequested":false}}' 9>&- || true
  fi
fi

echo "Successfully drained $NODE_NAME prior to destroy."
EOT

  persistent_volume_mount_script_body = <<-EOT
systemctl enable --now iscsid >/dev/null 2>&1 || true

dev_ready=false
for _ in $(seq 1 30); do
  if [ -b "$DEVICE" ]; then
    dev_ready=true
    break
  fi
  sleep 2
done
if [ "$dev_ready" != "true" ]; then
  echo "ERROR: Persistent volume block device $DEVICE did not appear within 60s." >&2
  exit 1
fi

detected_fstype=""
uuid=""
for _ in $(seq 1 15); do
  detected_fstype="$(blkid -c /dev/null -s TYPE -o value "$DEVICE" 2>/dev/null || true)"
  uuid="$(blkid -c /dev/null -s UUID -o value "$DEVICE" 2>/dev/null || true)"
  if [ -n "$detected_fstype" ] && [ -n "$uuid" ]; then
    break
  fi
  udevadm settle >/dev/null 2>&1 || true
  sleep 2
done

if [ -z "$uuid" ] || [ -z "$detected_fstype" ]; then
  echo "ERROR: No existing filesystem/UUID detected on persistent volume $DEVICE; refusing to format automatically." >&2
  exit 1
fi

if [ "$detected_fstype" != "$FSTYPE" ]; then
  echo "ERROR: Detected filesystem '$detected_fstype' on $DEVICE does not match configured filesystem '$FSTYPE'; refusing to mount." >&2
  exit 1
fi

mkdir -p "$MOUNT_PATH" >/dev/null

{
  findmnt -rn -S "$DEVICE" -o TARGET || true
  findmnt -rn -S "UUID=$uuid" -o TARGET || true
} | sort -u | while read -r current_mount; do
  if [ -n "$current_mount" ] && [ "$current_mount" != "$MOUNT_PATH" ]; then
    umount "$current_mount"
  fi
done

if mountpoint -q "$MOUNT_PATH"; then
  mounted_source="$(findmnt -rn -M "$MOUNT_PATH" -o SOURCE 2>/dev/null | head -n 1 || true)"
  mounted_uuid="$(blkid -c /dev/null -s UUID -o value "$mounted_source" 2>/dev/null || true)"
  if [ "$mounted_uuid" != "$uuid" ]; then
    echo "ERROR: $MOUNT_PATH is already mounted by a different device ($mounted_source, UUID=$mounted_uuid != $uuid); refusing to overwrite mount." >&2
    exit 1
  fi
fi

mountpoint -q "$MOUNT_PATH" || mount -t "$FSTYPE" -o discard,defaults "$DEVICE" "$MOUNT_PATH"

dev_real="$(basename "$(readlink -f "$DEVICE" 2>/dev/null || true)")"
if [ -n "$dev_real" ] && [ -w "/sys/class/block/$dev_real/device/rescan" ]; then
  echo 1 > "/sys/class/block/$dev_real/device/rescan" 2>/dev/null || true
  udevadm settle >/dev/null 2>&1 || true
fi

case "$FSTYPE" in
  ext4) resize2fs "$DEVICE" ;;
  xfs) xfs_growfs "$MOUNT_PATH" ;;
  *) echo "ERROR: Unsupported persistent volume filesystem type: $FSTYPE" >&2; exit 1 ;;
esac

FSTAB_LOCK="$${KH_FSTAB_LOCK:-/run/kh-fstab.lock}"
if command -v flock >/dev/null 2>&1; then
  exec 8>"$FSTAB_LOCK"
  flock -w 60 8
fi
tmp_fstab="$(mktemp)"
awk -v path="$MOUNT_PATH" -v uuid="$uuid" -v device="$DEVICE" '$0 ~ /^#/ || ($1 != "UUID=" uuid && $1 != device && $2 != path) { print }' /etc/fstab > "$tmp_fstab"
printf 'UUID=%s %s %s discard,nofail,defaults 0 0\n' "$uuid" "$MOUNT_PATH" "$FSTYPE" >> "$tmp_fstab"
cat "$tmp_fstab" > /etc/fstab
rm -f "$tmp_fstab"
if command -v flock >/dev/null 2>&1; then
  flock -u 8 || true
  exec 8>&-
fi
EOT

  persistent_volume_resize_script_body = <<-EOT
if [ ! -b "$DEVICE" ]; then
  echo "ERROR: Persistent volume block device $DEVICE is not present for resize." >&2
  exit 1
fi
if ! mountpoint -q "$MOUNT_PATH"; then
  echo "ERROR: Persistent volume mount path $MOUNT_PATH is not mounted for resize." >&2
  exit 1
fi
dev_real="$(basename "$(readlink -f "$DEVICE" 2>/dev/null || true)")"
if [ -n "$dev_real" ] && [ -w "/sys/class/block/$dev_real/device/rescan" ]; then
  echo 1 > "/sys/class/block/$dev_real/device/rescan" 2>/dev/null || true
  udevadm settle >/dev/null 2>&1 || true
fi
case "$FSTYPE" in
  ext4) resize2fs "$DEVICE" ;;
  xfs) xfs_growfs "$MOUNT_PATH" ;;
  *) echo "ERROR: Unsupported persistent volume filesystem type: $FSTYPE" >&2; exit 1 ;;
esac
EOT

  persistent_volume_unmount_script_body = <<-EOT
uuid=""
if [ -b "$DEVICE" ]; then
  uuid="$(blkid -c /dev/null -s UUID -o value "$DEVICE" 2>/dev/null || true)"
fi

sync || true

if mountpoint -q "$MOUNT_PATH"; then
  mounted_source="$(findmnt -rn -M "$MOUNT_PATH" -o SOURCE 2>/dev/null | head -n 1 || true)"
  mounted_uuid="$(blkid -c /dev/null -s UUID -o value "$mounted_source" 2>/dev/null || true)"
  resolved_src="$(readlink -f "$mounted_source" 2>/dev/null || true)"
  resolved_dev="$(readlink -f "$DEVICE" 2>/dev/null || true)"
  should_unmount=false
  if [ -n "$uuid" ] && [ "$mounted_uuid" = "$uuid" ]; then
    should_unmount=true
  elif [ -n "$mounted_source" ] && [ "$mounted_source" = "$DEVICE" ]; then
    should_unmount=true
  elif [ -n "$resolved_dev" ] && [ -n "$resolved_src" ] && [ "$resolved_src" = "$resolved_dev" ]; then
    should_unmount=true
  elif [ ! -b "$DEVICE" ] && [ -n "$mounted_source" ] && [ ! -b "$mounted_source" ]; then
    case "$mounted_source" in
      /dev/*) should_unmount=true ;;
    esac
  fi
  if [ "$should_unmount" = "true" ]; then
    unmounted=false
    for _ in 1 2 3 4 5; do
      sync || true
      if umount "$MOUNT_PATH" 2>/dev/null; then
        unmounted=true
        break
      fi
      sleep 2
    done
    if [ "$unmounted" != "true" ]; then
      echo "ERROR: $MOUNT_PATH is still busy and could not be cleanly unmounted before detaching $DEVICE; refusing to detach a mounted filesystem with active writers. Drain workloads or stop processes holding $MOUNT_PATH open and retry (if this server is permanently unreachable, remove configure_persistent_volume from state with 'terraform state rm')." >&2
      exit 1
    fi
  fi
fi

if [ -f /etc/fstab ]; then
  FSTAB_LOCK="$${KH_FSTAB_LOCK:-/run/kh-fstab.lock}"
  if command -v flock >/dev/null 2>&1; then
    exec 8>"$FSTAB_LOCK"
    flock -w 60 8
  fi
  tmp_fstab="$(mktemp)"
  awk -v uuid="$uuid" -v device="$DEVICE" '
    $0 ~ /^#/ { print; next }
    device != "" && $1 == device { next }
    uuid != "" && $1 == "UUID=" uuid { next }
    { print }
  ' /etc/fstab > "$tmp_fstab"
  cat "$tmp_fstab" > /etc/fstab
  rm -f "$tmp_fstab"
  if command -v flock >/dev/null 2>&1; then
    flock -u 8 || true
    exec 8>&-
  fi
fi
sync || true
EOT

  agent_drain_on_destroy_input_by_node = var.agent_drain_on_destroy == null ? {} : {
    for k, _ in local.agent_nodes : k => {
      ssh_user            = "root"
      ssh_private_key     = var.ssh_private_key
      ssh_agent_identity  = local.ssh_agent_identity
      ssh_host            = local.first_control_plane_ip
      ssh_port            = var.ssh_port
      ssh_timeout         = "45s"
      bastion_host        = local.ssh_bastion.bastion_host
      bastion_port        = local.ssh_bastion.bastion_port
      bastion_user        = local.ssh_bastion.bastion_user
      bastion_private_key = local.ssh_bastion.bastion_private_key
      drain_script = join("\n", [
        "bash -euo pipefail <<'KH_AGENT_DRAIN'",
        "ENABLED='${replace(tostring(coalesce(var.agent_drain_on_destroy.enabled, false)), "'", "'\\''")}'",
        "NODE_NAME='${replace(module.agents[k].name, "'", "'\\''")}'",
        "TIMEOUT='${replace(tostring(coalesce(var.agent_drain_on_destroy.timeout_seconds, 300)), "'", "'\\''")}'",
        "EVICT_LONGHORN='${replace(tostring(coalesce(var.agent_drain_on_destroy.evict_longhorn, true)), "'", "'\\''")}'",
        "DELETE_NODE='${replace(tostring(coalesce(var.agent_drain_on_destroy.delete_node, true)), "'", "'\\''")}'",
        "KUBECTL='${replace(local.kubectl_cli, "'", "'\\''")}'",
        "LONGHORN_NS='${replace(var.longhorn_namespace, "'", "'\\''")}'",
        local.agent_drain_on_destroy_script_body,
        "KH_AGENT_DRAIN",
      ])
    }
  }

  ingress_controller_install_resources = {
    "traefik" = ["traefik_ingress.yaml"]
    "nginx"   = ["nginx_ingress.yaml"]
    "haproxy" = ["haproxy_ingress.yaml"]
  }

  default_ingress_namespace_mapping = {
    "traefik" = "traefik"
    "nginx"   = "nginx"
    "haproxy" = "haproxy"
  }

  ingress_controller_namespace = var.ingress_target_namespace != "" ? var.ingress_target_namespace : (
    var.ingress_controller_use_system_namespace ? "kube-system" : lookup(local.default_ingress_namespace_mapping, var.ingress_controller, "")
  )
  ingress_replica_count     = (var.ingress_replica_count > 0) ? var.ingress_replica_count : (local.agent_count > 2) ? 3 : (local.agent_count == 2) ? 2 : 1
  ingress_max_replica_count = (var.ingress_max_replica_count > local.ingress_replica_count) ? var.ingress_max_replica_count : local.ingress_replica_count

  # Disable distribution-bundled addons that kube-hetzner replaces or manages.
  disable_extras = concat(var.enable_local_storage ? [] : ["local-storage"], local.using_klipper_lb ? [] : ["servicelb"], ["traefik"], var.enable_metrics_server ? [] : ["metrics-server"])
  # RKE2 v1.37 adds an independent Gateway CRD chart; KH owns its selected bundle.
  disable_rke2_extras = concat(["rke2-ingress-nginx"], try(tonumber(regex("^v?1\\.([0-9]+)\\.", local.rke2_initial_version)[0]) >= 37, false) ? ["rke2-gateway-api-crd"] : [])
  # RKE2 v1.36+ defaults to bundled Traefik; KH owns ingress chart selection.
  # Leave older server YAML unchanged to avoid an unrelated configuration rollout.
  rke2_ingress_config = try(tonumber(regex("^v?1\\.([0-9]+)\\.", local.rke2_initial_version)[0]) >= 36, false) ? {
    ingress-controller = ["none"]
  } : {}

  # Determine if scheduling should be allowed on control plane nodes, which will be always true for single node clusters and clusters or if scheduling is allowed on control plane nodes
  allow_scheduling_on_control_plane = local.is_single_node_cluster ? true : var.allow_scheduling_on_control_plane
  # Determine if loadbalancer target should be allowed on control plane nodes, which will be always true for single node clusters or if scheduling is allowed on control plane nodes
  allow_loadbalancer_target_on_control_plane = local.is_single_node_cluster ? true : var.allow_scheduling_on_control_plane

  # Build list of label maps to include in LB target selector based on allow_loadbalancer_target_on_control_plane
  lb_target_groups = (
    local.allow_loadbalancer_target_on_control_plane ?
    [local.labels_control_plane_node, local.labels_agent_node] :
    [local.labels_agent_node]
  )

  upgrade_label = local.kubernetes_distribution == "rke2" ? "rke2_upgrade=true" : "k3s_upgrade=true"

  # Default node labels
  default_agent_labels = concat(
    var.exclude_agents_from_external_load_balancers ? ["node.kubernetes.io/exclude-from-external-load-balancers=true"] : [],
    var.automatically_upgrade_kubernetes ? [local.upgrade_label] : []
  )
  default_control_plane_labels = concat(local.allow_loadbalancer_target_on_control_plane ? [] : ["node.kubernetes.io/exclude-from-external-load-balancers=true"], var.automatically_upgrade_kubernetes ? [local.upgrade_label] : [])
  default_autoscaler_labels    = concat([], var.automatically_upgrade_kubernetes ? [local.upgrade_label] : [])

  # Default k3s node taints
  default_control_plane_taints = concat([], local.allow_scheduling_on_control_plane ? [] : ["node-role.kubernetes.io/control-plane:NoSchedule"])
  default_agent_taints         = concat([], var.cni_plugin == "cilium" ? ["node.cilium.io/agent-not-ready:NoExecute"] : [])

  base_firewall_rules = concat(
    var.firewall_ssh_source == null ? [] : concat(
      [
        # Allow all traffic to the ssh port
        {
          description = "Allow Incoming SSH Traffic"
          direction   = "in"
          protocol    = "tcp"
          port        = var.ssh_port
          source_ips  = var.firewall_ssh_source
        },
      ],
      [
        for extra_port in var.ssh_additional_ports : {
          description = "Allow Incoming SSH Traffic (additional port ${extra_port})"
          direction   = "in"
          protocol    = "tcp"
          port        = tostring(extra_port)
          source_ips  = var.firewall_ssh_source
        }
      ]
    ),
    var.firewall_kube_api_source == null ? [] : [
      {
        description = "Allow Incoming Requests to Kube API Server"
        direction   = "in"
        protocol    = "tcp"
        port        = tostring(var.kubernetes_api_port)
        source_ips  = var.firewall_kube_api_source
      }
    ],
    length(var.cluster_autoscaler_metrics_firewall_source) == 0 || length(var.autoscaler_nodepools) == 0 ? [] : [
      for metrics_node_port in local.cluster_autoscaler_metrics_node_ports :
      {
        description = "Allow Incoming Requests to Cluster Autoscaler Metrics NodePort"
        direction   = "in"
        protocol    = "tcp"
        port        = tostring(metrics_node_port)
        source_ips  = var.cluster_autoscaler_metrics_firewall_source
      }
    ],
    local.node_transport_tailscale_enabled ? [
      {
        description = "Allow Incoming Tailscale Direct WireGuard"
        direction   = "in"
        protocol    = "udp"
        port        = "41641"
        source_ips  = ["0.0.0.0/0", "::/0"]
      }
    ] : [],
    local.multinetwork_overlay_enabled ? [
      {
        description = "Allow Cilium WireGuard public overlay peer traffic"
        direction   = "in"
        protocol    = "udp"
        port        = "51871"
        source_ips  = local.multinetwork_cilium_peer_source_cidrs
      },
      {
        description = "Allow Cilium Geneve public overlay peer traffic"
        direction   = "in"
        protocol    = "udp"
        port        = "6081"
        source_ips  = local.multinetwork_cilium_peer_source_cidrs
      },
      {
        description = "Allow Kubelet API for public overlay nodes"
        direction   = "in"
        protocol    = "tcp"
        port        = "10250"
        source_ips  = local.multinetwork_cilium_peer_source_cidrs
      },
      {
        description = "Allow Cilium Health for public overlay nodes"
        direction   = "in"
        protocol    = "tcp"
        port        = "4240"
        source_ips  = local.multinetwork_cilium_peer_source_cidrs
      }
    ] : [],
    !var.restrict_outbound_traffic ? [] : local.restricted_outbound_firewall_rules,
    !local.using_klipper_lb ? [] : [
      # Allow incoming web traffic for single node clusters, because we are using k3s servicelb there,
      # not an external load-balancer.
      {
        description = "Allow Incoming HTTP Connections"
        direction   = "in"
        protocol    = "tcp"
        port        = "80"
        source_ips  = ["0.0.0.0/0", "::/0"]
      },
      {
        description = "Allow Incoming HTTPS Connections"
        direction   = "in"
        protocol    = "tcp"
        port        = "443"
        source_ips  = ["0.0.0.0/0", "::/0"]
      }
    ],
    var.allow_inbound_icmp ? [
      {
        description = "Allow Incoming ICMP Ping Requests"
        direction   = "in"
        protocol    = "icmp"
        port        = ""
        source_ips  = ["0.0.0.0/0", "::/0"]
      }
    ] : []
  )

  # create a new firewall list based on base_firewall_rules but with direction-protocol-port as key
  # this is needed to avoid duplicate rules
  firewall_rules = { for rule in local.base_firewall_rules : format("%s-%s-%s", lookup(rule, "direction", "null"), lookup(rule, "protocol", "null"), lookup(rule, "port", "null")) => rule }

  # do the same for var.extra_firewall_rules
  extra_firewall_rules = { for rule in var.extra_firewall_rules : format("%s-%s-%s", lookup(rule, "direction", "null"), lookup(rule, "protocol", "null"), lookup(rule, "port", "null")) => rule }

  # merge the two lists
  firewall_rules_merged = merge(local.firewall_rules, local.extra_firewall_rules)

  # convert the merged map back to a list and resolve the myipv4 placeholder
  firewall_rules_list = [for _, rule in local.firewall_rules_merged : {
    description     = rule.description
    direction       = rule.direction
    protocol        = rule.protocol
    port            = lookup(rule, "port", null)
    source_ips      = compact([for ip in lookup(rule, "source_ips", []) : ip == var.myipv4_ref ? local.my_public_ipv4_cidr : ip])
    destination_ips = compact([for ip in lookup(rule, "destination_ips", []) : ip == var.myipv4_ref ? local.my_public_ipv4_cidr : ip])
  } if rule != null]

  labels = {
    "provisioner" = "terraform",
    "engine"      = local.kubernetes_distribution
    "cluster"     = var.cluster_name
  }

  labels_control_plane_node = {
    role = "control_plane_node"
  }
  labels_control_plane_lb = {
    role = "control_plane_lb"
  }

  labels_agent_node = {
    role = "agent_node"
  }

  labels_nat_router = {
    role = "nat_router"
  }

  cni_install_resources = {
    "calico" = ["https://raw.githubusercontent.com/projectcalico/calico/${local.calico_version}/manifests/calico.yaml"]
    "cilium" = ["cilium.yaml"]
  }

  prefer_bundled_bin_config = var.prefer_bundled_bin ? { "prefer-bundled-bin" = true } : {}

  cni_k3s_settings = {
    "flannel" = {
      disable-network-policy = !var.enable_network_policy
      flannel-backend        = var.flannel_backend != null ? var.flannel_backend : (var.enable_cni_wireguard_encryption ? "wireguard-native" : "vxlan")
    }
    "calico" = {
      disable-network-policy = true
      flannel-backend        = "none"
    }
    "cilium" = {
      disable-network-policy = true
      flannel-backend        = "none"
    }
  }

  etcd_s3_snapshots = length(keys(var.etcd_s3_backup)) > 0 ? merge(
    {
      "etcd-s3" = true
    },
  var.etcd_s3_backup) : {}

  registries_config_file      = local.kubernetes_distribution == "rke2" ? "/etc/rancher/rke2/registries.yaml" : "/etc/rancher/k3s/registries.yaml"
  kubelet_config_file         = local.kubernetes_distribution == "rke2" ? "/etc/rancher/rke2/kubelet-config.yaml" : "/etc/rancher/k3s/kubelet-config.yaml"
  kubelet_arg                 = concat(["cloud-provider=external", "volume-plugin-dir=/var/lib/kubelet/volumeplugins"], var.kubelet_config != "" ? ["config=${local.kubelet_config_file}"] : [])
  kube_controller_manager_arg = "flex-volume-plugin-dir=/var/lib/kubelet/volumeplugins"
  flannel_iface               = "eth1"
  authentication_config_file  = local.kubernetes_distribution == "rke2" ? "/etc/rancher/rke2/authentication_config.yaml" : "/etc/rancher/k3s/authentication_config.yaml"
  audit_policy_file           = local.kubernetes_distribution == "rke2" ? "/etc/rancher/rke2/audit-policy.yaml" : "/etc/rancher/k3s/audit-policy.yaml"
  control_plane_service_name  = local.kubernetes_distribution == "rke2" ? "rke2-server" : "k3s"
  agent_service_name          = local.kubernetes_distribution == "rke2" ? "rke2-agent" : "k3s-agent"

  kube_apiserver_arg = concat(
    var.authentication_config != "" ? ["authentication-config=${local.authentication_config_file}"] : [],
    var.audit_policy_config != "" ? [
      "audit-policy-file=${local.audit_policy_file}",
      "audit-log-path=${var.audit_log_path}",
      "audit-log-maxage=${var.audit_log_max_age}",
      "audit-log-maxbackup=${var.audit_log_max_backups}",
      "audit-log-maxsize=${var.audit_log_max_size}"
    ] : [],
    var.kube_apiserver_args
  )

  cilium_values_default = <<EOT
# Enable Kubernetes host-scope IPAM mode (required for K3s + Hetzner CCM)
ipam:
  mode: kubernetes
k8s:
%{if local.cluster_has_ipv4}
  requireIPv4PodCIDR: true
%{endif}
%{if local.cluster_has_ipv6}
  requireIPv6PodCIDR: true
%{endif}

ipv4:
  enabled: ${local.cluster_has_ipv4}
ipv6:
  enabled: ${local.cluster_has_ipv6}

# Replace kube-proxy with Cilium only when kube-proxy is disabled in k3s/rke2.
kubeProxyReplacement: ${!var.enable_kube_proxy}

%{if !var.enable_kube_proxy}
# Enable health check server (healthz) for the kube-proxy replacement
kubeProxyReplacementHealthzBindAddr: "0.0.0.0:10256"
%{endif~}

# Access to Kube API Server (mandatory if kube-proxy is disabled)
k8sServiceHost: "127.0.0.1"
k8sServicePort: "${local.kubernetes_distribution == "rke2" ? tostring(var.kubernetes_api_port) : "6444"}"

# Set Tunnel Mode or Native Routing Mode. Cross-network transports force tunnel mode.
routingMode: "${local.cilium_routing_mode_effective}"
%{if local.cilium_routing_mode_effective == "native"}
%{if local.cluster_has_ipv4}
# Set the native routable CIDR
ipv4NativeRoutingCIDR: "${local.cilium_ipv4_native_routing_cidr}"
%{endif}
%{if local.cluster_has_ipv6}
ipv6NativeRoutingCIDR: "${local.cluster_ipv6_cidr_effective}"
%{endif}

# Bypass iptables Connection Tracking for Pod traffic (only works in Native Routing Mode)
installNoConntrackIptablesRules: true
%{endif~}
%{if local.cilium_routing_mode_effective == "tunnel" && local.cilium_wireguard_effective}
tunnelProtocol: "geneve"
%{endif~}
%{if local.multinetwork_overlay_enabled}
nodePort:
  addresses:
%{if local.multinetwork_transport_ipv4_enabled}
    - "0.0.0.0/0"
%{endif}
%{if local.multinetwork_transport_ipv6_enabled}
    - "::/0"
%{endif}
%{endif~}

# Perform a gradual roll out on config update.
rollOutCiliumPods: true

endpointRoutes:
  # Enable use of per endpoint routes instead of routing via the cilium_host interface.
  enabled: true

loadBalancer:
  # Enable LoadBalancer & NodePort XDP Acceleration (direct routing (routingMode=native) is recommended to achieve optimal performance)
  acceleration: "${var.cilium_load_balancer_acceleration_mode}"

bpf:
  # Cilium's eBPF masquerading depends on Cilium's BPF NodePort datapath.
  # Keep it off when kube-proxy owns NodePort to avoid Cilium startup failures.
  masquerade: ${!var.enable_kube_proxy}
%{if local.cilium_wireguard_effective}
encryption:
  enabled: true
  # Enable node encryption for node-to-node traffic
  nodeEncryption: true
  type: wireguard
%{endif~}
%{if var.cilium_gateway_api_enabled}
gatewayAPI:
  enabled: true
%{endif~}
%{if var.cilium_egress_gateway_enabled}
egressGateway:
  enabled: true
%{endif~}

%{if var.cilium_hubble_enabled}
hubble:
  relay:
    enabled: true
  ui:
    enabled: true
  metrics:
    enabled:
%{for metric in var.cilium_hubble_metrics_enabled}
      - "${metric}"
%{endfor}
%{endif~}


MTU: ${local.cilium_mtu_effective}
  EOT

  cilium_values = module.values_merger_cilium.values

  # Not to be confused with the other helm values, this is used for the calico.yaml kustomize patch
  # It also serves as a stub for a potential future use via helm values
  calico_values = var.calico_values != "" ? var.calico_values : <<EOT
kind: DaemonSet
apiVersion: apps/v1
metadata:
  name: calico-node
  namespace: kube-system
  labels:
    k8s-app: calico-node
spec:
  template:
    spec:
      volumes:
        - name: flexvol-driver-host
          hostPath:
            type: DirectoryOrCreate
            path: /var/lib/kubelet/volumeplugins/nodeagent~uds
      containers:
        - name: calico-node
          env:
            - name: CALICO_IPV4POOL_CIDR
              value: "${var.cluster_ipv4_cidr}"
            - name: FELIX_WIREGUARDENABLED
              value: "${var.enable_cni_wireguard_encryption}"

  EOT

  desired_cni_values  = var.cni_plugin == "cilium" ? local.cilium_values : (local.kubernetes_distribution == "k3s" ? local.calico_values : "")
  desired_cni_version = var.cni_plugin == "cilium" ? var.cilium_version : local.calico_version
  # RKE2 supports built-in CNI selections. We only inject a custom manifest for cilium.
  rke2_cni = (
    var.cni_plugin == "cilium"
    ? "none"
    : (var.cni_plugin == "calico" ? "calico" : "canal")
  )
  rke2_manifest_cni_plugin = var.cni_plugin == "cilium" ? "cilium" : "rke2-noop"

  rke2_cni_config_manifest = (
    local.kubernetes_distribution == "rke2" && var.cni_plugin == "flannel"
    ? <<-EOT
apiVersion: helm.cattle.io/v1
kind: HelmChartConfig
metadata:
  name: rke2-canal
  namespace: kube-system
spec:
  valuesContent: |-
    flannel:
      iface: "${local.flannel_iface}"
EOT
    : <<-EOT
# kube-hetzner: no bundled RKE2 CNI HelmChartConfig is required for ${var.cni_plugin}.
EOT
  )

  longhorn_values_default = <<EOT
defaultSettings:
%{if length(var.autoscaler_nodepools) != 0}
  kubernetesClusterAutoscalerEnabled: true
%{endif}
  defaultDataPath: /var/longhorn%{if local.longhorn_v2_enabled}
  v1DataEngine: ${var.longhorn_data_engine != "v2"}
  v2DataEngine: true
  dataEngineHugepageEnabled: '{"v2":"true"}'
  dataEngineMemorySize: '{"v2":"${var.longhorn_v2_hugepages_2mi * 2}"}'
  dataEngineInterruptModeEnabled: '{"v2":"${var.longhorn_v2_interrupt_mode}"}'
  dataEngineCPUMask: '{"v2":"${var.longhorn_v2_cpu_mask}"}'%{endif}
persistence:
  defaultFsType: ${var.longhorn_fstype}
  defaultClassReplicaCount: ${var.longhorn_replica_count}
  %{if !var.enable_hetzner_csi~}defaultClass: true%{else~}defaultClass: false%{endif~}%{if var.longhorn_data_engine == "v2"}
  dataEngine: v2%{endif}
  EOT

  longhorn_values = module.values_merger_longhorn.values

  csi_driver_smb_values_default = <<EOT
EOT

  csi_driver_smb_values = module.values_merger_csi_driver_smb.values

  hetzner_csi_values_default = <<-EOT
node:
  affinity:
    nodeAffinity:
      requiredDuringSchedulingIgnoredDuringExecution:
        nodeSelectorTerms:
          - matchExpressions:
%{if !local.allow_scheduling_on_control_plane}
              - key: "node-role.kubernetes.io/control-plane"
                operator: DoesNotExist
%{endif}
              - key: "instance.hetzner.cloud/provided-by"
                operator: NotIn
                values:
                  - robot
EOT

  hetzner_csi_values = module.values_merger_hetzner_csi.values

  nginx_values_default = <<EOT
controller:
  watchIngressWithoutClass: "true"
  kind: "Deployment"
  replicaCount: ${local.ingress_replica_count}
  config:
    "use-forwarded-headers": "true"
    "compute-full-forwarded-for": "true"
    "use-proxy-protocol": "${!local.using_klipper_lb}"
  # Bootstrap scheduling help is intentionally hook-scoped: the LB-IP wait only
  # needs Helm to finish creating the Service, while controller tolerations would
  # permanently change where the data-plane Deployment can run.
  admissionWebhooks:
    patch:
      tolerations:
        - key: "node-role.kubernetes.io/control-plane"
          operator: "Exists"
          effect: "NoSchedule"
        - key: "node-role.kubernetes.io/master"
          operator: "Exists"
          effect: "NoSchedule"
        - key: "CriticalAddonsOnly"
          operator: "Exists"
        - key: "node.cloudprovider.kubernetes.io/uninitialized"
          operator: "Exists"
          effect: "NoSchedule"
%{if !local.using_klipper_lb}
  service:
    annotations:
%{if local.combine_load_balancers_effective}
      "load-balancer.hetzner.cloud/id": "${hcloud_load_balancer.control_plane.*.id[0]}"
%{else}
      "load-balancer.hetzner.cloud/name": "${local.load_balancer_name}"
%{endif}
      "load-balancer.hetzner.cloud/use-private-ip": "${!local.multi_network_hcloud_split_enabled}"
      "load-balancer.hetzner.cloud/disable-private-ingress": "true"
      "load-balancer.hetzner.cloud/disable-public-network": "${!var.load_balancer_enable_public_network}"
      "load-balancer.hetzner.cloud/ipv6-disabled": "${!var.load_balancer_enable_ipv6}"
      "load-balancer.hetzner.cloud/location": "${var.load_balancer_location}"
      "load-balancer.hetzner.cloud/type": "${var.load_balancer_type}"
      "load-balancer.hetzner.cloud/uses-proxyprotocol": "${!local.using_klipper_lb}"
      "load-balancer.hetzner.cloud/algorithm-type": "${var.load_balancer_algorithm_type}"
      "load-balancer.hetzner.cloud/health-check-interval": "${var.load_balancer_health_check_interval}"
      "load-balancer.hetzner.cloud/health-check-timeout": "${var.load_balancer_health_check_timeout}"
      "load-balancer.hetzner.cloud/health-check-retries": "${var.load_balancer_health_check_retries}"
%{if var.load_balancer_hostname != ""}
      "load-balancer.hetzner.cloud/hostname": "${var.load_balancer_hostname}"
%{endif~}
%{endif~}
  EOT

  nginx_values = module.values_merger_nginx.values

  hetzner_ccm_values_default = <<EOT
networking:
  enabled: ${local.hetzner_ccm_networking_enabled}
%{if local.hetzner_ccm_networking_enabled}
  clusterCIDR: "${local.hetzner_ccm_route_cluster_cidr}"
%{endif~}
%{if local.use_robot_ccm~}
robot:
  enabled: true
%{endif~}

args:
  cloud-provider: hcloud
  allow-untagged-cloud: ""
  route-reconciliation-period: 30s
  webhook-secure-port: "0"
%{if local.using_klipper_lb}
  secure-port: "10288"
%{endif~}
env:
  HCLOUD_LOAD_BALANCERS_LOCATION:
    value: "${var.load_balancer_location}"
  HCLOUD_LOAD_BALANCERS_USE_PRIVATE_IP:
    value: "${!local.multi_network_hcloud_split_enabled}"
  HCLOUD_LOAD_BALANCERS_ENABLED:
    value: "${!local.using_klipper_lb}"
  HCLOUD_LOAD_BALANCERS_DISABLE_PRIVATE_INGRESS:
    value: "true"
%{if local.use_robot_ccm || local.cross_network_transport_enabled}
  HCLOUD_NETWORK_ROUTES_ENABLED:
    value: "false"
%{endif~}
%{if local.hetzner_ccm_instances_address_family != "ipv4"}
  HCLOUD_INSTANCES_ADDRESS_FAMILY:
    value: "${local.hetzner_ccm_instances_address_family}"
%{endif~}
# Use host network to avoid circular dependency with CNI
hostNetwork: true
%{if local.cross_network_transport_enabled~}

# In public-overlay preview mode, external-network agents are not attached to
# the primary Hetzner Network. Pin CCM to control planes so its HCLOUD_NETWORK
# initialization sees the primary Network and can remove cloud taints.
nodeSelector:
  node-role.kubernetes.io/control-plane: "true"
%{endif~}

# The chart hardcodes base tolerations in its template and uses
# additionalTolerations for extras. The defaults miss not-ready:NoSchedule
# and cilium agent-not-ready, creating a bootstrap deadlock on fresh clusters
# where nodes are NotReady (no CNI) and Cilium hasn't started.
additionalTolerations:
  - key: "node.kubernetes.io/not-ready"
    effect: "NoSchedule"
  - key: "node.cilium.io/agent-not-ready"
    effect: "NoSchedule"
  - key: "node.cilium.io/agent-not-ready"
    effect: "NoExecute"
  EOT

  hetzner_ccm_values = module.values_merger_hetzner_ccm.values

  haproxy_node_public_proxy_protocol_ips = var.haproxy_trust_node_public_ips && var.ingress_controller == "haproxy" ? distinct(compact(concat(
    [for v in values(module.control_planes) : v.ipv4_address != null && v.ipv4_address != "" ? "${v.ipv4_address}/32" : null],
    [for v in values(module.control_planes) : v.ipv6_address != null && v.ipv6_address != "" ? "${v.ipv6_address}/128" : null],
    [for v in values(module.agents) : v.ipv4_address != null && v.ipv4_address != "" ? "${v.ipv4_address}/32" : null],
    [for v in values(module.agents) : v.ipv6_address != null && v.ipv6_address != "" ? "${v.ipv6_address}/128" : null],
  ))) : []

  # Matching transport peers must send PROXY protocol; this is not optional
  # forwarded-header trust. Do not automatically add node or CDN networks unless
  # explicitly opted in via haproxy_trust_node_public_ips.
  haproxy_values_default = <<EOT
controller:
  kind: "Deployment"
  replicaCount: ${local.ingress_replica_count}
  ingressClass: null
  resources:
    requests:
      cpu: "${var.haproxy_requests_cpu}"
      memory: "${var.haproxy_requests_memory}"
  config:
    ssl-redirect: "false"
    forwarded-for: "true"
%{if !local.using_klipper_lb}
    proxy-protocol: "${join(
  ", ",
  distinct(concat(
    ["127.0.0.1/32", "10.0.0.0/8"],
    local.haproxy_node_public_proxy_protocol_ips,
    var.haproxy_additional_proxy_protocol_ips
  ))
)}"
%{endif}
  service:
    type: LoadBalancer
    enablePorts:
      quic: false
      stat: false
      prometheus: false
%{if !local.using_klipper_lb}
    annotations:
%{if local.combine_load_balancers_effective}
      "load-balancer.hetzner.cloud/id": "${hcloud_load_balancer.control_plane.*.id[0]}"
%{else}
      "load-balancer.hetzner.cloud/name": "${local.load_balancer_name}"
%{endif}
      "load-balancer.hetzner.cloud/use-private-ip": "${!local.multi_network_hcloud_split_enabled}"
      "load-balancer.hetzner.cloud/disable-private-ingress": "true"
      "load-balancer.hetzner.cloud/disable-public-network": "${!var.load_balancer_enable_public_network}"
      "load-balancer.hetzner.cloud/ipv6-disabled": "${!var.load_balancer_enable_ipv6}"
      "load-balancer.hetzner.cloud/location": "${var.load_balancer_location}"
      "load-balancer.hetzner.cloud/type": "${var.load_balancer_type}"
      "load-balancer.hetzner.cloud/uses-proxyprotocol": "${!local.using_klipper_lb}"
      "load-balancer.hetzner.cloud/algorithm-type": "${var.load_balancer_algorithm_type}"
      "load-balancer.hetzner.cloud/health-check-interval": "${var.load_balancer_health_check_interval}"
      "load-balancer.hetzner.cloud/health-check-timeout": "${var.load_balancer_health_check_timeout}"
      "load-balancer.hetzner.cloud/health-check-retries": "${var.load_balancer_health_check_retries}"
%{if var.load_balancer_hostname != ""}
      "load-balancer.hetzner.cloud/hostname": "${var.load_balancer_hostname}"
%{endif~}
%{endif~}
crdjob:
  # HAProxy's CRD hook is also hook-scoped; keep bootstrap tolerations off the
  # controller Deployment so the data plane stays on the user topology.
  tolerations:
    - key: "node-role.kubernetes.io/control-plane"
      operator: "Exists"
      effect: "NoSchedule"
    - key: "node-role.kubernetes.io/master"
      operator: "Exists"
      effect: "NoSchedule"
    - key: "CriticalAddonsOnly"
      operator: "Exists"
    - key: "node.cloudprovider.kubernetes.io/uninitialized"
      operator: "Exists"
      effect: "NoSchedule"
  EOT

haproxy_values = module.values_merger_haproxy.values

traefik_values_default = <<EOT
image:
  tag: ${var.traefik_image_tag}
deployment:
  replicas: ${local.ingress_replica_count}
service:
  enabled: true
%{if local.traefik_service_type_in_spec~}
  spec:
    type: LoadBalancer
%{else~}
  type: LoadBalancer
%{endif~}
%{if !local.using_klipper_lb}
  annotations:
%{if local.combine_load_balancers_effective}
    "load-balancer.hetzner.cloud/id": "${hcloud_load_balancer.control_plane.*.id[0]}"
%{else}
    "load-balancer.hetzner.cloud/name": "${local.load_balancer_name}"
%{endif}
    "load-balancer.hetzner.cloud/use-private-ip": "${!local.multi_network_hcloud_split_enabled}"
    "load-balancer.hetzner.cloud/disable-private-ingress": "true"
    "load-balancer.hetzner.cloud/disable-public-network": "${!var.load_balancer_enable_public_network}"
    "load-balancer.hetzner.cloud/ipv6-disabled": "${!var.load_balancer_enable_ipv6}"
    "load-balancer.hetzner.cloud/location": "${var.load_balancer_location}"
    "load-balancer.hetzner.cloud/type": "${var.load_balancer_type}"
    "load-balancer.hetzner.cloud/uses-proxyprotocol": "${!local.using_klipper_lb}"
    "load-balancer.hetzner.cloud/algorithm-type": "${var.load_balancer_algorithm_type}"
    "load-balancer.hetzner.cloud/health-check-interval": "${var.load_balancer_health_check_interval}"
    "load-balancer.hetzner.cloud/health-check-timeout": "${var.load_balancer_health_check_timeout}"
    "load-balancer.hetzner.cloud/health-check-retries": "${var.load_balancer_health_check_retries}"
%{if var.load_balancer_hostname != ""}
    "load-balancer.hetzner.cloud/hostname": "${var.load_balancer_hostname}"
%{endif~}
%{endif~}
ports:
%{if var.traefik_redirect_to_https || !local.using_klipper_lb}
  web:
%{if var.traefik_redirect_to_https}
    http:
      redirections:
        entryPoint:
          to: websecure
          scheme: https
          permanent: true
%{endif}
%{if !local.using_klipper_lb}
    proxyProtocol:
      trustedIPs:
        - 127.0.0.1/32
        - 10.0.0.0/8
%{for ip in var.traefik_additional_trusted_ips}
        - "${ip}"
%{endfor}
    forwardedHeaders:
      trustedIPs:
        - 127.0.0.1/32
        - 10.0.0.0/8
%{for ip in var.traefik_additional_trusted_ips}
        - "${ip}"
%{endfor}
%{endif}
%{endif}
%{if !local.using_klipper_lb}
  websecure:
    proxyProtocol:
      trustedIPs:
        - 127.0.0.1/32
        - 10.0.0.0/8
%{for ip in var.traefik_additional_trusted_ips}
        - "${ip}"
%{endfor}
    forwardedHeaders:
      trustedIPs:
        - 127.0.0.1/32
        - 10.0.0.0/8
%{for ip in var.traefik_additional_trusted_ips}
        - "${ip}"
%{endfor}
%{endif}
%{if var.traefik_additional_ports != ""}
%{for option in var.traefik_additional_ports}
  ${option.name}:
    port: ${option.port}
    expose:
      default: true
    exposedPort: ${option.exposedPort}
    protocol: ${upper(option.protocol)}
    observability:
      metrics: false
      accessLogs: false
      tracing: false
%{if !local.using_klipper_lb}
    proxyProtocol:
      trustedIPs:
        - 127.0.0.1/32
        - 10.0.0.0/8
%{for ip in var.traefik_additional_trusted_ips}
        - "${ip}"
%{endfor}
    forwardedHeaders:
      trustedIPs:
        - 127.0.0.1/32
        - 10.0.0.0/8
%{for ip in var.traefik_additional_trusted_ips}
        - "${ip}"
%{endfor}
%{endif}
%{endfor}
%{endif}
%{if var.traefik_pod_disruption_budget~}
podDisruptionBudget:
  enabled: true
  maxUnavailable: 33%
%{endif~}
%{if var.traefik_provider_kubernetes_gateway_enabled~}
providers:
  kubernetesGateway:
    enabled: true
%{endif~}
additionalArguments:
  - "--providers.kubernetesingress.ingressendpoint.publishedservice=${local.ingress_controller_namespace}/traefik"
%{for option in var.traefik_additional_options}
  - "${option}"
%{endfor}
%{if var.traefik_resource_limits~}
resources:
  requests:
    cpu: "${var.traefik_resource_values.requests.cpu}"
    memory: "${var.traefik_resource_values.requests.memory}"
  limits:
    cpu: "${var.traefik_resource_values.limits.cpu}"
    memory: "${var.traefik_resource_values.limits.memory}"
%{endif~}
%{if var.traefik_autoscaling~}
autoscaling:
  enabled: true
  minReplicas: ${local.ingress_replica_count}
  maxReplicas: ${local.ingress_max_replica_count}
%{endif~}
EOT

traefik_values = module.values_merger_traefik.values

rancher_values_default = <<EOT
hostname: "${var.rancher_hostname != "" ? var.rancher_hostname : var.load_balancer_hostname}"
replicas: ${length(local.control_plane_nodes)}
bootstrapPassword: "${length(var.rancher_bootstrap_password) == 0 ? resource.random_password.rancher_bootstrap[0].result : var.rancher_bootstrap_password}"
global:
  cattle:
    psp:
      enabled: false
  EOT

rancher_values = module.values_merger_rancher.values

cert_manager_values_default = <<EOT
crds:
  enabled: true
  keep: true
%{if local.gateway_api_crds_enabled~}
config:
  apiVersion: controller.config.cert-manager.io/v1alpha1
  kind: ControllerConfiguration
  enableGatewayAPI: true
%{endif~}
%{if var.ingress_controller == "nginx"~}
extraArgs:
  - --feature-gates=ACMEHTTP01IngressPathTypeExact=false
%{endif~}
  EOT

cert_manager_values = module.values_merger_cert_manager.values

kured_options = merge({
  "reboot-command" : "/usr/bin/systemctl reboot",
  "pre-reboot-node-labels" : "kured=rebooting",
  "post-reboot-node-labels" : "kured=done",
  "period" : "5m",
  "reboot-sentinel" : "/sentinel/reboot-required"
}, var.kured_options)
kured_reboot_sentinel = lookup(local.kured_options, "reboot-sentinel", "/sentinel/reboot-required")
# The kured DaemonSet mounts the host /var/run at /sentinel, so node-side
# scripts must write the host path of the sentinel.
kured_reboot_sentinel_host = startswith(local.kured_reboot_sentinel, "/sentinel/") ? "/var/run/${trimprefix(local.kured_reboot_sentinel, "/sentinel/")}" : local.kured_reboot_sentinel

k3s_registries_update_script = <<EOF
DATE=`date +%Y-%m-%d_%H-%M-%S`
mkdir -p /etc/rancher/k3s
if cmp -s /tmp/registries.yaml /etc/rancher/k3s/registries.yaml; then
  echo "No update required to the registries.yaml file"
else
  if [ -f /etc/rancher/k3s/registries.yaml ]; then
    echo "Backing up /etc/rancher/k3s/registries.yaml to /tmp/registries_$DATE.yaml"
    cp /etc/rancher/k3s/registries.yaml /tmp/registries_$DATE.yaml
  fi
  echo "Updated registries.yaml detected, restart of k3s service required"
  cp /tmp/registries.yaml /etc/rancher/k3s/registries.yaml
  if systemctl is-active --quiet k3s; then
    systemctl restart k3s || (echo "Error: Failed to restart k3s. Restoring /etc/rancher/k3s/registries.yaml from backup" && cp /tmp/registries_$DATE.yaml /etc/rancher/k3s/registries.yaml && systemctl restart k3s)
  elif systemctl is-active --quiet k3s-agent; then
    systemctl restart k3s-agent || (echo "Error: Failed to restart k3s-agent. Restoring /etc/rancher/k3s/registries.yaml from backup" && cp /tmp/registries_$DATE.yaml /etc/rancher/k3s/registries.yaml && systemctl restart k3s-agent)
  else
    echo "No active k3s or k3s-agent service found"
  fi
  echo "k3s service or k3s-agent service restarted successfully"
fi
EOF

k3s_kubelet_config_update_script = <<EOF
set -e
DATE=`date +%Y-%m-%d_%H-%M-%S`
BACKUP_FILE="/tmp/kubelet-config_$DATE.yaml"
HAS_BACKUP=false
mkdir -p /etc/rancher/k3s

if cmp -s /tmp/kubelet-config.yaml /etc/rancher/k3s/kubelet-config.yaml; then
  echo "No update required to the kubelet-config.yaml file"
else
  if [ -f "/etc/rancher/k3s/kubelet-config.yaml" ]; then
    echo "Backing up /etc/rancher/k3s/kubelet-config.yaml to $BACKUP_FILE"
    cp /etc/rancher/k3s/kubelet-config.yaml "$BACKUP_FILE"
    HAS_BACKUP=true
  fi
  echo "Updated kubelet-config.yaml detected, restart of k3s service required"
  cp /tmp/kubelet-config.yaml /etc/rancher/k3s/kubelet-config.yaml

  restart_failed() {
    local SERVICE_NAME="$1"
    echo "Error: Failed to restart $SERVICE_NAME"
    if [ "$HAS_BACKUP" = true ]; then
      echo "Restoring from backup $BACKUP_FILE"
      cp "$BACKUP_FILE" /etc/rancher/k3s/kubelet-config.yaml
      echo "Attempting to restart $SERVICE_NAME with restored config..."
      systemctl restart "$SERVICE_NAME" || echo "Warning: Restart after restore also failed"
    else
      echo "No backup available to restore (first-time config)"
      rm -f /etc/rancher/k3s/kubelet-config.yaml
      echo "Attempting to restart $SERVICE_NAME without kubelet config..."
      systemctl restart "$SERVICE_NAME" || echo "Warning: Restart without config also failed"
    fi
    exit 1
  }

  if systemctl is-active --quiet k3s; then
    systemctl restart k3s || restart_failed k3s
  elif systemctl is-active --quiet k3s-agent; then
    systemctl restart k3s-agent || restart_failed k3s-agent
  else
    echo "Warning: No active k3s or k3s-agent service found, skipping restart"
  fi
  echo "k3s service or k3s-agent service (re)started successfully"
fi
EOF

rke2_kubelet_config_update_script = <<EOF
set -e
DATE=`date +%Y-%m-%d_%H-%M-%S`
BACKUP_FILE="/tmp/kubelet-config_$DATE.yaml"
HAS_BACKUP=false
mkdir -p /etc/rancher/rke2

if cmp -s /tmp/kubelet-config.yaml /etc/rancher/rke2/kubelet-config.yaml; then
  echo "No update required to the kubelet-config.yaml file"
else
  if [ -f "/etc/rancher/rke2/kubelet-config.yaml" ]; then
    echo "Backing up /etc/rancher/rke2/kubelet-config.yaml to $BACKUP_FILE"
    cp /etc/rancher/rke2/kubelet-config.yaml "$BACKUP_FILE"
    HAS_BACKUP=true
  fi
  echo "Updated kubelet-config.yaml detected, restart of rke2 service required"
  cp /tmp/kubelet-config.yaml /etc/rancher/rke2/kubelet-config.yaml

  restart_failed() {
    local SERVICE_NAME="$1"
    echo "Error: Failed to restart $SERVICE_NAME"
    if [ "$HAS_BACKUP" = true ]; then
      echo "Restoring from backup $BACKUP_FILE"
      cp "$BACKUP_FILE" /etc/rancher/rke2/kubelet-config.yaml
      echo "Attempting to restart $SERVICE_NAME with restored config..."
      systemctl restart "$SERVICE_NAME" || echo "Warning: Restart after restore also failed"
    else
      echo "No backup available to restore (first-time config)"
      rm -f /etc/rancher/rke2/kubelet-config.yaml
      echo "Attempting to restart $SERVICE_NAME without kubelet config..."
      systemctl restart "$SERVICE_NAME" || echo "Warning: Restart without config also failed"
    fi
    exit 1
  }

  if systemctl is-active --quiet rke2-server; then
    systemctl restart rke2-server || restart_failed rke2-server
  elif systemctl is-active --quiet rke2-agent; then
    systemctl restart rke2-agent || restart_failed rke2-agent
  else
    echo "Warning: No active rke2-server or rke2-agent service found, skipping restart"
  fi
  echo "rke2-server service or rke2-agent service (re)started successfully"
fi
EOF

k3s_config_update_script = <<EOF
set -eu
DATE=$(date +%Y-%m-%d_%H-%M-%S)
CONFIG_SOURCE=/tmp/config.yaml
CONFIG_DEST=/etc/rancher/k3s/config.yaml
CONFIG_BACKUP="/tmp/k3s-config_$DATE.yaml"
HAS_CONFIG_BACKUP=false
CONFIG_CHANGED=false
mkdir -p /etc/rancher/k3s

${local.secrets_encryption_install_script}

restart_or_signal_update() {
  SERVICE_NAME="$1"
  if ${var.kubernetes_config_updates_use_kured_sentinel}; then
    SENTINEL="${local.kured_reboot_sentinel_host}"
    mkdir -p "$(dirname "$SENTINEL")"
    touch "$SENTINEL"
    echo "Triggered Kured reboot sentinel at $SENTINEL instead of restarting $SERVICE_NAME"
    return 0
  fi
  systemctl reset-failed "$SERVICE_NAME" >/dev/null 2>&1 || true
  systemctl restart "$SERVICE_NAME"
}

rollback_k3s_config() {
  if [ "$HAS_CONFIG_BACKUP" = true ]; then
    install -o root -g root -m 0600 "$CONFIG_BACKUP" "$CONFIG_DEST"
  else
    rm -f "$CONFIG_DEST"
  fi
  if [ "$KH_ENCRYPTION_INSTALLED" -eq 1 ]; then
    rm -f "$KH_ENCRYPTION_DEST"
  fi
}

if cmp -s "$CONFIG_SOURCE" "$CONFIG_DEST"; then
  echo "No update required to the config.yaml file"
else
  if [ -f "$CONFIG_DEST" ]; then
    cp -p "$CONFIG_DEST" "$CONFIG_BACKUP"
    HAS_CONFIG_BACKUP=true
  fi
  install -o root -g root -m 0600 "$CONFIG_SOURCE" "$CONFIG_DEST"
  CONFIG_CHANGED=true
fi

if [ "$KH_ENCRYPTION_INSTALLED" -eq 1 ]; then
  CONFIG_CHANGED=true
fi

if [ "$CONFIG_CHANGED" = false ]; then
  echo "No k3s configuration update required"
else
  case "$KH_ENCRYPTION_ROLE" in
    agent) SERVICE_NAME=k3s-agent ;;
    control-plane) SERVICE_NAME=k3s ;;
  esac

  if systemctl is-active --quiet "$SERVICE_NAME" || systemctl cat "$SERVICE_NAME" >/dev/null 2>&1; then
    :
  elif ! command -v k3s >/dev/null 2>&1 && [ ! -x /usr/local/bin/k3s ]; then
    rm -f "$CONFIG_BACKUP"
    echo "Staged k3s configuration for initial installation"
    exit 0
  else
    echo "ERROR: k3s is installed, but the expected $SERVICE_NAME unit is unavailable after installing configuration" >&2
    rollback_k3s_config
    exit 1
  fi

  if ! restart_or_signal_update "$SERVICE_NAME"; then
    echo "ERROR: failed to restart $SERVICE_NAME; restoring the previous configuration" >&2
    rollback_k3s_config
    restart_or_signal_update "$SERVICE_NAME" || true
    exit 1
  fi
  rm -f "$CONFIG_BACKUP"
  echo "$SERVICE_NAME configuration update completed successfully"
fi
EOF

k3s_audit_policy_update_script = <<EOF
DATE=`date +%Y-%m-%d_%H-%M-%S`
AUDIT_POLICY_FILE="${local.audit_policy_file}"
SERVICE_NAME="${local.control_plane_service_name}"
BACKUP_FILE="/tmp/audit-policy_$DATE.yaml"
HAS_BACKUP=false
mkdir -p "$(dirname "$AUDIT_POLICY_FILE")"

if [ -z "${var.audit_policy_config}" ] || [ "${var.audit_policy_config}" = " " ]; then
  echo "No audit policy config provided via Terraform, skipping audit policy setup"
  # Note: We intentionally DO NOT remove existing audit policies here.
  # This preserves any manually-configured audit policies for backward compatibility.
  exit 0
fi

# Config is provided, proceed with audit policy setup
if cmp -s /tmp/audit-policy.yaml "$AUDIT_POLICY_FILE"; then
  echo "No update required to the audit-policy.yaml file"
else
  if [ -f "$AUDIT_POLICY_FILE" ]; then
    echo "Backing up $AUDIT_POLICY_FILE to $BACKUP_FILE"
    cp "$AUDIT_POLICY_FILE" "$BACKUP_FILE"
    HAS_BACKUP=true
  fi
  echo "Updated audit-policy.yaml detected, restart of $SERVICE_NAME service required"
  cp /tmp/audit-policy.yaml "$AUDIT_POLICY_FILE"
  if systemctl is-active --quiet "$SERVICE_NAME"; then
    if ! systemctl restart "$SERVICE_NAME"; then
      echo "Error: Failed to restart $SERVICE_NAME"
      if [ "$HAS_BACKUP" = true ]; then
        echo "Restoring $AUDIT_POLICY_FILE from backup $BACKUP_FILE"
        cp "$BACKUP_FILE" "$AUDIT_POLICY_FILE"
        systemctl restart "$SERVICE_NAME" || true
      fi
      exit 1
    fi
  else
    echo "$SERVICE_NAME is not active, skipping restart"
  fi
  echo "$SERVICE_NAME restarted successfully with new audit policy"
fi

# Ensure audit log directory exists with proper permissions
mkdir -p $(dirname ${var.audit_log_path})
chmod 750 $(dirname ${var.audit_log_path})
chown root:root $(dirname ${var.audit_log_path})
EOF

bootstrap_control_plane_api_config_script = <<EOF
if [ -s /tmp/authentication_config.yaml ]; then
  install -D -m 0600 /tmp/authentication_config.yaml "${local.authentication_config_file}"
fi

if [ -s /tmp/audit-policy.yaml ]; then
  install -D -m 0600 /tmp/audit-policy.yaml "${local.audit_policy_file}"
  mkdir -p "$(dirname "${var.audit_log_path}")"
  chmod 750 "$(dirname "${var.audit_log_path}")"
  chown root:root "$(dirname "${var.audit_log_path}")"
fi
EOF

k3s_authentication_config_update_script = <<EOF
DATE=`date +%Y-%m-%d_%H-%M-%S`
mkdir -p "$(dirname "${local.authentication_config_file}")"
if cmp -s /tmp/authentication_config.yaml ${local.authentication_config_file}; then
  echo "No update required to the authentication_config.yaml file"
else
  if [ -f "${local.authentication_config_file}" ]; then
    echo "Backing up ${local.authentication_config_file} to /tmp/authentication_config_$DATE.yaml"
    cp "${local.authentication_config_file}" /tmp/authentication_config_$DATE.yaml
  fi
  echo "Updated authentication_config.yaml detected, restart of kubernetes service required"
  cp /tmp/authentication_config.yaml "${local.authentication_config_file}"
  if systemctl is-active --quiet ${local.control_plane_service_name}; then
    systemctl restart ${local.control_plane_service_name} || (echo "Error: Failed to restart ${local.control_plane_service_name}. Restoring ${local.authentication_config_file} from backup" && cp /tmp/authentication_config_$DATE.yaml "${local.authentication_config_file}" && systemctl restart ${local.control_plane_service_name})
  elif systemctl is-active --quiet ${local.agent_service_name}; then
    systemctl restart ${local.agent_service_name} || (echo "Error: Failed to restart ${local.agent_service_name}. Restoring ${local.authentication_config_file} from backup" && cp /tmp/authentication_config_$DATE.yaml "${local.authentication_config_file}" && systemctl restart ${local.agent_service_name})
  else
    echo "No active ${local.control_plane_service_name} or ${local.agent_service_name} service found"
  fi
  echo "${local.control_plane_service_name} service or ${local.agent_service_name} service (re)started successfully"
fi
EOF

rke2_registries_update_script = <<EOF
DATE=`date +%Y-%m-%d_%H-%M-%S`
mkdir -p /etc/rancher/rke2
if cmp -s /tmp/registries.yaml /etc/rancher/rke2/registries.yaml; then
  echo "No update required to the registries.yaml file"
else
  if [ -f /etc/rancher/rke2/registries.yaml ]; then
    echo "Backing up /etc/rancher/rke2/registries.yaml to /tmp/registries_$DATE.yaml"
    cp /etc/rancher/rke2/registries.yaml /tmp/registries_$DATE.yaml
  fi
  echo "Updated registries.yaml detected, restart of rke2 service required"
  cp /tmp/registries.yaml /etc/rancher/rke2/registries.yaml
  if systemctl is-active --quiet rke2-server; then
    systemctl restart rke2-server || (echo "Error: Failed to restart rke2-server. Restoring /etc/rancher/rke2/registries.yaml from backup" && cp /tmp/registries_$DATE.yaml /etc/rancher/rke2/registries.yaml && systemctl restart rke2-server)
  elif systemctl is-active --quiet rke2-agent; then
    systemctl restart rke2-agent || (echo "Error: Failed to restart rke2-agent. Restoring /etc/rancher/rke2/registries.yaml from backup" && cp /tmp/registries_$DATE.yaml /etc/rancher/rke2/registries.yaml && systemctl restart rke2-agent)
  else
    echo "No active rke2-server or rke2-agent service found"
  fi
  echo "rke2-server service or rke2-agent service restarted successfully"
fi
EOF

rke2_config_update_script = <<EOF
set -eu
DATE=$(date +%Y-%m-%d_%H-%M-%S)
CONFIG_SOURCE=/tmp/config.yaml
CONFIG_DEST=/etc/rancher/rke2/config.yaml
CONFIG_BACKUP="/tmp/rke2-config_$DATE.yaml"
HAS_CONFIG_BACKUP=false
CONFIG_CHANGED=false
mkdir -p /etc/rancher/rke2

${local.secrets_encryption_install_script}

restart_or_signal_update() {
  SERVICE_NAME="$1"
  if ${var.kubernetes_config_updates_use_kured_sentinel}; then
    SENTINEL="${local.kured_reboot_sentinel_host}"
    mkdir -p "$(dirname "$SENTINEL")"
    touch "$SENTINEL"
    echo "Triggered Kured reboot sentinel at $SENTINEL instead of restarting $SERVICE_NAME"
    return 0
  fi
  systemctl reset-failed "$SERVICE_NAME" >/dev/null 2>&1 || true
  systemctl restart "$SERVICE_NAME"
}

rollback_rke2_config() {
  if [ "$HAS_CONFIG_BACKUP" = true ]; then
    install -o root -g root -m 0600 "$CONFIG_BACKUP" "$CONFIG_DEST"
  else
    rm -f "$CONFIG_DEST"
  fi
  if [ "$KH_ENCRYPTION_INSTALLED" -eq 1 ]; then
    rm -f "$KH_ENCRYPTION_DEST"
  fi
}

if cmp -s "$CONFIG_SOURCE" "$CONFIG_DEST"; then
  echo "No update required to the config.yaml file"
else
  if [ -f "$CONFIG_DEST" ]; then
    cp -p "$CONFIG_DEST" "$CONFIG_BACKUP"
    HAS_CONFIG_BACKUP=true
  fi
  install -o root -g root -m 0600 "$CONFIG_SOURCE" "$CONFIG_DEST"
  CONFIG_CHANGED=true
fi

if [ "$KH_ENCRYPTION_INSTALLED" -eq 1 ]; then
  CONFIG_CHANGED=true
fi

if [ "$CONFIG_CHANGED" = false ]; then
  echo "No RKE2 configuration update required"
else
  case "$KH_ENCRYPTION_ROLE" in
    agent) SERVICE_NAME=rke2-agent ;;
    control-plane) SERVICE_NAME=rke2-server ;;
  esac

  if systemctl is-active --quiet "$SERVICE_NAME" || systemctl cat "$SERVICE_NAME" >/dev/null 2>&1; then
    :
  elif ! command -v rke2 >/dev/null 2>&1 && [ ! -x /usr/local/bin/rke2 ] && [ ! -x /var/lib/rancher/rke2/bin/rke2 ] && [ ! -x /opt/rke2/bin/rke2 ]; then
    rm -f "$CONFIG_BACKUP"
    echo "Staged RKE2 configuration for initial installation"
    exit 0
  else
    echo "ERROR: RKE2 is installed, but the expected $SERVICE_NAME unit is unavailable after installing configuration" >&2
    rollback_rke2_config
    exit 1
  fi

  if ! restart_or_signal_update "$SERVICE_NAME"; then
    echo "ERROR: failed to restart $SERVICE_NAME; restoring the previous configuration" >&2
    rollback_rke2_config
    restart_or_signal_update "$SERVICE_NAME" || true
    exit 1
  fi
  rm -f "$CONFIG_BACKUP"
  echo "$SERVICE_NAME configuration update completed successfully"
fi
EOF

rke2_authentication_config_update_script = <<EOF
DATE=`date +%Y-%m-%d_%H-%M-%S`
mkdir -p /etc/rancher/rke2
if cmp -s /tmp/authentication_config.yaml /etc/rancher/rke2/authentication_config.yaml; then
  echo "No update required to the authentication_config.yaml file"
else
  if [ -f "/etc/rancher/rke2/authentication_config.yaml" ]; then
    echo "Backing up /etc/rancher/rke2/authentication_config.yaml to /tmp/authentication_config_$DATE.yaml"
    cp /etc/rancher/rke2/authentication_config.yaml /tmp/authentication_config_$DATE.yaml
  fi
  echo "Updated authentication_config.yaml detected, restart of rke2-server service required"
  cp /tmp/authentication_config.yaml /etc/rancher/rke2/authentication_config.yaml
  if systemctl is-active --quiet rke2-server; then
    systemctl restart rke2-server || (echo "Error: Failed to restart rke2-server. Restoring /etc/rancher/rke2/authentication_config.yaml from backup" && cp /tmp/authentication_config_$DATE.yaml /etc/rancher/rke2/authentication_config.yaml && systemctl restart rke2-server)
  elif systemctl is-active --quiet rke2-agent; then
    systemctl restart rke2-agent || (echo "Error: Failed to restart rke2-agent. Restoring /etc/rancher/rke2/authentication_config.yaml from backup" && cp /tmp/authentication_config_$DATE.yaml /etc/rancher/rke2/authentication_config.yaml && systemctl restart rke2-agent)
  else
    echo "No active rke2-server or rke2-agent service found"
  fi
  echo "rke2-server service or rke2-agent service (re)started successfully"
fi
EOF

k8s_registries_update_script            = local.kubernetes_distribution == "k3s" ? local.k3s_registries_update_script : local.rke2_registries_update_script
k8s_kubelet_config_update_script        = local.kubernetes_distribution == "k3s" ? local.k3s_kubelet_config_update_script : local.rke2_kubelet_config_update_script
k8s_config_update_script                = local.kubernetes_distribution == "k3s" ? local.k3s_config_update_script : local.rke2_config_update_script
k8s_authentication_config_update_script = local.kubernetes_distribution == "k3s" ? local.k3s_authentication_config_update_script : local.rke2_authentication_config_update_script

cloudinit_write_files_common = <<EOT
- path: /usr/local/sbin/kube-hetzner-reconcile-authorized-keys
  content: ${base64gzip(file("${path.module}/scripts/reconcile-authorized-keys.sh"))}
  encoding: gzip+base64
  owner: root:root
  permissions: "0755"

# Keep NetworkManager away from CNI-owned interfaces. RKE2 explicitly
# recommends this for Canal/Calico/Flannel interfaces, and it is harmless for
# k3s clusters using the same interface families.
- path: /etc/NetworkManager/conf.d/kube-hetzner-cni.conf
  content: |
    [keyfile]
    unmanaged-devices=interface-name:flannel*;interface-name:cali*;interface-name:tunl*;interface-name:vxlan.calico;interface-name:vxlan-v6.calico;interface-name:wireguard.cali;interface-name:wg-v6.cali;interface-name:cilium*;interface-name:lxc*;interface-name:veth*
  permissions: "0644"

# Script to rename the private interface to eth1 and unify NetworkManager connection naming
- path: /etc/cloud/rename_interface.sh
  content: |
    #!/bin/bash
    set -euo pipefail
    sleep 8

    myinit() {
      # wait for a bit
      sleep 3

      # Somehow sometimes on private-ip only setups, the interface may already
      # be correctly named. Still refresh the udev rule so a stale MAC doesn't
      # break the next boot.
      if ip link show eth1 >/dev/null 2>&1; then
        MAC=$(cat /sys/class/net/eth1/address) || return 1
        echo "SUBSYSTEM==\"net\", ACTION==\"add\", DRIVERS==\"?*\", ATTR{address}==\"$MAC\", NAME=\"eth1\"" > /etc/udev/rules.d/70-persistent-net.rules
      else
        # Find the private network interface by name, falling back to original logic.
        # The output of 'ip link show' is stored to avoid multiple calls.
        # Use '|| true' to prevent grep from causing script failure when no matches found
        IP_LINK_NO_FLANNEL=$(ip link show | grep -v 'flannel' || true)

        # Try to find an interface with a predictable name, e.g., enp1s0
        # Anchor pattern to second field to avoid false matches
        INTERFACE=$(awk '$2 ~ /^enp[0-9]+s[0-9]+:$/{sub(/:/,"",$2); print $2; exit}' <<< "$IP_LINK_NO_FLANNEL")

        # If no predictable name is found, use original logic as fallback
        if [ -z "$INTERFACE" ]; then
          INTERFACE=$(awk '/^3:/{p=$2} /^2:/{s=$2} END{iface=p?p:s; sub(/:/,"",iface); print iface}' <<< "$IP_LINK_NO_FLANNEL")
        fi

        # Ensure an interface was found
        if [ -z "$INTERFACE" ]; then
          echo "ERROR: Failed to detect network interface for renaming to eth1" >&2
          echo "Available interfaces:" >&2
          echo "$IP_LINK_NO_FLANNEL" >&2
          return 1
        fi

        MAC=$(cat "/sys/class/net/$INTERFACE/address") || return 1

        echo "SUBSYSTEM==\"net\", ACTION==\"add\", DRIVERS==\"?*\", ATTR{address}==\"$MAC\", NAME=\"eth1\"" > /etc/udev/rules.d/70-persistent-net.rules

        ip link set "$INTERFACE" down
        ip link set "$INTERFACE" name eth1
        ip link set eth1 up
      fi

      return 0
    }

    myrepeat () {
        # Current time + 300 seconds (5 minutes)
        local END_SECONDS=$((SECONDS + 300))
        while true; do
            >&2 echo "loop"
            if (( "$SECONDS" > "$END_SECONDS" )); then
                >&2 echo "timeout reached"
                exit 1
            fi
            # run command and check return code
            if $@ ; then
                >&2 echo "break"
                break
            else
                >&2 echo "got failure exit code, repeating"
                sleep 0.5
            fi
        done
    }

    myrename () {
        local eth="$1"
        local eth_connection

        # In case of a private-only network, eth0 may not exist
        if ip link show "$eth" &>/dev/null; then
            eth_connection=$(nmcli -g GENERAL.CONNECTION device show "$eth" || echo '')
            nmcli connection modify "$eth_connection" \
              con-name "$eth" \
              connection.interface-name "$eth"
        fi
    }

    myrepeat myinit
    myrepeat myrename eth0
    myrepeat myrename eth1

    systemctl restart NetworkManager
  permissions: "0744"

# Lightweight wrapper invoked on every boot by kh-rename-interface.service.
# Fast-paths the common case (eth1 already present and the udev rule's MAC
# matches the current MAC) so subsequent boots pay no measurable cost. Only
# when the rule is stale (e.g. Hetzner reassigned the private NIC's MAC) do
# we fall through to the full rename_interface.sh — which handles detection,
# udev rule rewrite, and NetworkManager restart.
- path: /etc/cloud/rename_interface_boot.sh
  content: |
    #!/bin/bash
    set -eu

    UDEV_RULE=/etc/udev/rules.d/70-persistent-net.rules

    if ip link show eth1 >/dev/null 2>&1; then
      MAC=$(cat /sys/class/net/eth1/address)
      if [ -r "$UDEV_RULE" ] && grep -q "ATTR{address}==\"$MAC\"" "$UDEV_RULE"; then
        exit 0
      fi
    fi

    exec /etc/cloud/rename_interface.sh
  permissions: "0744"

# Systemd oneshot that self-heals the eth1 rename on every boot. The cloud-init
# run above only fires at first boot and freezes the current NIC MAC into
# /etc/udev/rules.d/70-persistent-net.rules. If Hetzner later reassigns that
# MAC (NIC detach/reattach, network reconfig, MicroOS transactional-update
# wiping the overlay, etc.) the udev rule no longer matches, eth1 never
# appears, and k3s/rke2 fails with `unable to find interface eth1`.
#
# Ordered After=NetworkManager.service because rename_interface.sh uses
# `nmcli` and restarts NetworkManager — running Before= would deadlock the
# boot. Ordered Before=k3s/rke2 so the rename (when needed) completes before
# the kubernetes services try to bind flannel-iface=eth1.
- path: /etc/systemd/system/kh-rename-interface.service
  content: |
    [Unit]
    Description=Ensure Hetzner private NIC is renamed to eth1
    After=systemd-udev-settle.service NetworkManager.service
    Before=k3s.service k3s-agent.service rke2-server.service rke2-agent.service
    ConditionPathExists=/etc/cloud/rename_interface_boot.sh

    [Service]
    Type=oneshot
    RemainAfterExit=yes
    ExecStart=/etc/cloud/rename_interface_boot.sh

    [Install]
    WantedBy=multi-user.target
  permissions: "0644"

# Disable ssh password authentication
- content: |
    Port ${var.ssh_port}
%{for extra_port in var.ssh_additional_ports~}
    Port ${extra_port}
%{endfor~}
    UsePAM yes
    PasswordAuthentication no
    KbdInteractiveAuthentication no
    X11Forwarding no
    MaxAuthTries ${var.ssh_max_auth_tries}
    AllowTcpForwarding no
    AllowAgentForwarding no
    AuthorizedKeysFile .ssh/authorized_keys
  path: /etc/ssh/sshd_config.d/kube-hetzner.conf

# Set reboot method as "kured"
- content: |
    REBOOT_METHOD=kured
  path: /etc/transactional-update.conf

# Create Rancher repo config
- content: |
    [rancher-k3s-common-stable]
    name=Rancher K3s Common (stable)
    baseurl=https://rpm.rancher.io/k3s/stable/common/microos/noarch
    enabled=1
    gpgcheck=1
    repo_gpgcheck=0
    gpgkey=https://rpm.rancher.io/public.key
  path: /etc/zypp/repos.d/rancher-k3s-common.repo

# Create the kube_hetzner_selinux.te file, that allows in SELinux to not interfere with various needed services
- path: /root/kube_hetzner_selinux.te
  encoding: gzip+base64
  content: ${base64gzip(file("${path.module}/templates/kube-hetzner-selinux.te"))}

# Shared Leap Micro policy used by host and autoscaler templates
- path: /root/k8s_custom_policies.te
  encoding: gzip+base64
  content: ${base64gzip(file("${path.module}/templates/k8s-custom-policies.te"))}

# Create the distribution-specific registries file before Kubernetes starts.
%{if local.registries_config_effective != ""}
- content: ${base64gzip(local.registries_config_effective)}
  encoding: gzip+base64
  path: ${local.registries_config_file}
%{endif}

# Create the distribution-specific kubelet config file if needed.
%{if var.kubelet_config != ""}
- content: ${base64gzip(var.kubelet_config)}
  encoding: gzip+base64
  path: ${local.kubelet_config_file}
%{endif}
EOT

cloudinit_runcmd_common = <<EOT
# Replace stale options on module-managed SSH identities before Terraform's
# first connection, while preserving unrelated operator keys by default.
- [/usr/local/sbin/kube-hetzner-reconcile-authorized-keys, /etc/kube-hetzner/managed-authorized-keys, /root/.ssh/authorized_keys, /root/.ssh/authorized_keys.kube-hetzner, '${var.ssh_authorized_keys_exclusive}']
- [sed, '-i', 's/^root:!/root:/', '/etc/shadow']
- [systemctl, 'restart', 'sshd']

# ensure that /var uses full available disk size, thanks to btrfs this is easy
- [btrfs, 'filesystem', 'resize', 'max', '/var']

# ensure iSCSI daemon is always enabled for storage workloads
- [systemctl, enable, '--now', iscsid]

# SELinux permission for the SSH alternative port
%{if var.ssh_port != 22}
# SELinux permission for the SSH alternative port.
- |
  semanage port -a -t ssh_port_t -p tcp ${var.ssh_port} 2>/dev/null || \
  semanage port -m -t ssh_port_t -p tcp ${var.ssh_port} 2>/dev/null || \
  echo "Port ${var.ssh_port} already configured for SSH"
%{endif}
%{for extra_port in var.ssh_additional_ports~}
%{if extra_port != 22~}
- |
  semanage port -a -t ssh_port_t -p tcp ${extra_port} 2>/dev/null || \
  semanage port -m -t ssh_port_t -p tcp ${extra_port} 2>/dev/null || \
  echo "Port ${extra_port} already configured for SSH"
%{endif~}
%{endfor~}

# Create and apply the necessary SELinux module for kube-hetzner
- [checkmodule, '-M', '-m', '-o', '/root/kube_hetzner_selinux.mod', '/root/kube_hetzner_selinux.te']
- ['semodule_package', '-o', '/root/kube_hetzner_selinux.pp', '-m', '/root/kube_hetzner_selinux.mod']
- [semodule, '-i', '/root/kube_hetzner_selinux.pp']
- [setsebool, '-P', 'virt_use_samba', '1']
- [setsebool, '-P', 'domain_kernel_load_modules', '1']

# Disable rebootmgr service as we use kured instead
- [systemctl, disable, '--now', 'rebootmgr.service']

# Disable transactional updates during first boot. The root module reconciles
# the requested timer state after Kubernetes installation; keeping it active
# during cloud-init can race Kubernetes bootstrap on Leap Micro.
- |
  systemctl disable --now transactional-update.timer || true
  systemctl stop transactional-update.service || true
  rm -f /var/run/reboot-required /var/run/reboot-required.pkgs

# Bounds the amount of logs that can survive on the system
- |
  if [ -f /etc/systemd/journald.conf ]; then
    sed -i 's/#SystemMaxUse=/SystemMaxUse=3G/g' /etc/systemd/journald.conf
    sed -i 's/#MaxRetentionSec=/MaxRetentionSec=1week/g' /etc/systemd/journald.conf
  elif [ -f /usr/lib/systemd/journald.conf ]; then
    mkdir -p /etc/systemd/journald.conf.d/
    printf '%s\n' "[Journal]" "SystemMaxUse=3G" "MaxRetentionSec=1week" > /etc/systemd/journald.conf.d/kube-hetzner.conf
  else
    echo "journald.conf not found, skipping journal size configuration"
  fi

# Reduces snapper limits to avoid disk pressure on small Hetzner VMs.
- |
  if [ -f /etc/snapper/configs/root ]; then
    sed -i 's/^NUMBER_LIMIT=".*"/NUMBER_LIMIT="4"/' /etc/snapper/configs/root
    sed -i 's/^NUMBER_LIMIT_IMPORTANT=".*"/NUMBER_LIMIT_IMPORTANT="3"/' /etc/snapper/configs/root
    sed -i 's/^TIMELINE_LIMIT_HOURLY=".*"/TIMELINE_LIMIT_HOURLY="0"/' /etc/snapper/configs/root
    sed -i 's/^TIMELINE_LIMIT_DAILY=".*"/TIMELINE_LIMIT_DAILY="3"/' /etc/snapper/configs/root
    sed -i 's/^TIMELINE_LIMIT_MONTHLY=".*"/TIMELINE_LIMIT_MONTHLY="0"/' /etc/snapper/configs/root
    sed -i 's/^TIMELINE_LIMIT_YEARLY=".*"/TIMELINE_LIMIT_YEARLY="0"/' /etc/snapper/configs/root
    systemctl disable --now snapper-timeline.timer || true
  else
    echo "Snapper config not found, skipping snapshot limit configuration"
  fi

# Allow network interface
- [chmod, '+x', '/etc/cloud/rename_interface.sh']
- [chmod, '+x', '/etc/cloud/rename_interface_boot.sh']

# Enable the self-heal oneshot so it runs on every subsequent boot. We don't
# start it here — first-boot rename happens via remote-exec before k3s/rke2
# install, and starting it now while eth1 already exists is a no-op.
- [systemctl, daemon-reload]
- [systemctl, enable, kh-rename-interface.service]

# Ensure sshd includes config.d directory and restart to apply the new config
- |
  if ! grep -q "^Include /etc/ssh/sshd_config.d/\\*.conf" /etc/ssh/sshd_config 2>/dev/null; then
    echo "Include /etc/ssh/sshd_config.d/*.conf" >> /etc/ssh/sshd_config
  fi
- [systemctl, 'restart', 'sshd']

# Make sure the network is up
- [systemctl, restart, NetworkManager]
- [systemctl, status, NetworkManager]

# Cleanup some logs
- [truncate, '-s', '0', '/var/log/audit/audit.log']

# Create audit log directory for k3s
- [mkdir, '-p', '${dirname(var.audit_log_path)}']
- [chmod, '750', '${dirname(var.audit_log_path)}']
- [chown, 'root:root', '${dirname(var.audit_log_path)}']

# Add logic to truly disable SELinux if enable_selinux = false.
# We'll do it by appending to cloudinit_runcmd_common.
%{if !var.enable_selinux}
- [sed, '-i', '-E', 's/^SELINUX=[a-z]+/SELINUX=disabled/', '/etc/selinux/config']
- [setenforce, '0']
%{endif}

EOT

}

# Cross-variable validations should live in variable validation blocks where possible.
