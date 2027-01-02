resource "hcloud_primary_ip" "agents_ipv4" {
  for_each = {
    for key, value in local.agent_nodes : key => value
    if var.primary_ip_pool.enable_ipv4 && !value.disable_ipv4 && value.primary_ipv4_id == null
  }

  type        = "ipv4"
  name        = "${var.cluster_name}-agent-${each.key}-ipv4"
  location    = each.value.location
  auto_delete = var.primary_ip_pool.auto_delete

  lifecycle {
    ignore_changes = [location]
  }
}

resource "hcloud_primary_ip" "agents_ipv6" {
  for_each = {
    for key, value in local.agent_nodes : key => value
    if var.primary_ip_pool.enable_ipv6 && !value.disable_ipv6 && value.primary_ipv6_id == null
  }

  type        = "ipv6"
  name        = "${var.cluster_name}-agent-${each.key}-ipv6"
  location    = each.value.location
  auto_delete = var.primary_ip_pool.auto_delete

  lifecycle {
    ignore_changes = [location]
  }
}

module "agents" {
  source = "./modules/host"

  providers = {
    hcloud = hcloud,
  }

  for_each = local.agent_nodes

  name                          = "${var.use_cluster_name_in_node_name ? "${var.cluster_name}-" : ""}${each.value.nodepool_name}${try(each.value.node_name_suffix, "")}"
  append_random_suffix          = each.value.append_random_suffix
  connection_host               = ""
  connection_host_suffix        = local.tailscale_pre_terraform_ssh_enabled ? local.tailscale_magicdns_domain : ""
  ssh_use_private_network       = local.ssh_prefer_private_network_by_agent[each.key]
  os_snapshot_id                = try(trimspace(each.value.os_snapshot_id), "") != "" ? trimspace(each.value.os_snapshot_id) : local.snapshot_id_by_os[each.value.os][substr(each.value.server_type, 0, 3) == "cax" ? "arm" : "x86"]
  os                            = each.value.os
  base_domain                   = var.base_domain
  ssh_keys                      = length(var.ssh_hcloud_key_label) > 0 ? concat([local.hcloud_ssh_key_id], data.hcloud_ssh_keys.keys_by_selector[0].ssh_keys.*.id) : [local.hcloud_ssh_key_id]
  ssh_port                      = var.ssh_port
  ssh_additional_ports          = var.ssh_additional_ports
  enable_ssh_port_reconcile     = var.enable_ssh_port_reconcile
  ssh_max_auth_tries            = var.ssh_max_auth_tries
  ssh_public_key                = local.ssh_public_key
  ssh_private_key               = var.ssh_private_key
  ssh_additional_public_keys    = length(var.ssh_hcloud_key_label) > 0 ? concat(local.ssh_additional_public_keys, [for key in data.hcloud_ssh_keys.keys_by_selector[0].ssh_keys.*.public_key : trimspace(key)]) : local.ssh_additional_public_keys
  ssh_authorized_keys_exclusive = var.ssh_authorized_keys_exclusive
  firewall_ids                  = each.value.disable_ipv4 && each.value.disable_ipv6 ? [] : [hcloud_firewall.k3s.id] # Cannot attach a firewall when public interfaces are disabled
  extra_firewall_ids            = each.value.disable_ipv4 && each.value.disable_ipv6 ? [] : distinct(concat(var.extra_firewall_ids, each.value.extra_firewall_ids))
  placement_group_id            = var.enable_placement_groups ? (each.value.placement_group == null ? hcloud_placement_group.agent[each.value.placement_group_index].id : hcloud_placement_group.agent_named[each.value.placement_group].id) : null
  location                      = each.value.location
  server_type                   = each.value.server_type
  backups                       = each.value.backups
  delete_protection             = each.value.delete_protection
  ipv4_subnet_id                = local.use_per_nodepool_subnets ? hcloud_network_subnet.agent[[for i, v in var.agent_nodepools : i if v.name == each.value.nodepool_name][0]].id : hcloud_network_subnet.agent[0].id
  dns_servers                   = var.dns_servers
  registries_config             = local.registries_config_effective
  registries_update_script      = local.k8s_registries_update_script
  cloudinit_write_files_common  = local.cloudinit_write_files_common
  metadata_route_repair_script  = local.metadata_route_repair_script
  kubelet_config                = var.kubelet_config
  kubelet_config_update_script  = local.k8s_kubelet_config_update_script
  audit_policy_config           = ""
  audit_policy_update_script    = ""
  cloudinit_runcmd_common       = local.cloudinit_runcmd_common
  cloudinit_write_files_extra   = concat(each.value.extra_write_files, local.node_annotation_write_files_by_scope["agent:${each.key}"], local.longhorn_v2_write_files_by_scope["agent:${each.key}"])
  cloudinit_runcmd_extra        = concat(local.tailscale_cloud_init_bootstrap_enabled ? [local.tailscale_bootstrap_script_static_agent_by_node[each.key]] : [], each.value.extra_runcmd, length(each.value.annotations) == 0 ? [] : local.node_annotations_enable_runcmd, local.longhorn_v2_runcmd_by_scope["agent:${each.key}"])
  swap_size                     = each.value.swap_size
  zram_size                     = each.value.zram_size
  keep_disk_size                = coalesce(each.value.keep_disk, var.keep_disk_agent_nodes)
  disable_ipv4                  = each.value.disable_ipv4
  disable_ipv6                  = each.value.disable_ipv6
  primary_ipv4_id               = each.value.primary_ipv4_id != null ? each.value.primary_ipv4_id : try(hcloud_primary_ip.agents_ipv4[each.key].id, null)
  primary_ipv6_id               = each.value.primary_ipv6_id != null ? each.value.primary_ipv6_id : try(hcloud_primary_ip.agents_ipv6[each.key].id, null)
  ssh_bastion                   = local.ssh_bastion
  node_connection_overrides     = var.node_connection_overrides
  network_id                    = local.agent_primary_network_id_by_node[each.key]
  primary_network_key           = each.value.network_id
  extra_network_ids             = local.agent_effective_extra_network_ids_by_node[each.key]
  # Pin an explicit private IPv4 for primary-network agents. The hcloud API
  # attaches a server to a Network with an optional IP, not to a subnet; with
  # no IP it selects the last subnet ordered by ip_range (the control-plane range),
  # ignoring the nodepool's subnet_ip_range (issue #2239). Mirror the
  # ipv4_subnet_id selection above. Per-nodepool mode retains v2's pool-local
  # index exactly; shared mode uses a dense cross-pool index to prevent IP
  # collisions when multiple pools contain the same node index.
  # External-network nodepools (network_id != 0) keep API auto-assignment.
  private_ipv4 = each.value.network_id == 0 ? cidrhost(
    hcloud_network_subnet.agent[local.use_per_nodepool_subnets ? [for i, v in var.agent_nodepools : i if v.name == each.value.nodepool_name][0] : 0].ip_range,
    (local.use_per_nodepool_subnets ? each.value.index : local.shared_agent_private_ipv4_index_by_node[each.key]) + (local.network_size >= 16 ? 101 : floor(pow(local.subnet_size, 2) * 0.4))
  ) : null

  labels = merge(local.labels, local.labels_agent_node, each.value.hcloud_labels, { "kube-hetzner/os" = each.value.os })

  automatically_upgrade_os = var.automatically_upgrade_os

  network_gw_ipv4 = local.network_gw_ipv4_by_network_id[local.agent_primary_network_id_by_node[each.key]]

  depends_on = [
    hcloud_network_subnet.agent,
    hcloud_placement_group.agent,
    hcloud_server.nat_router,
    terraform_data.nat_router_await_cloud_init,
    terraform_data.nat_router_fail2ban,
    terraform_data.nat_router_extra_runcmd,
  ]
}

locals {
  agent_override_base_names = {
    for k, v in local.agent_nodes :
    k => "${var.use_cluster_name_in_node_name ? "${var.cluster_name}-" : ""}${v.nodepool_name}${try(v.node_name_suffix, "")}"
  }

  agent_floating_ip_id_by_node = {
    for k, v in local.agent_nodes :
    k => coalesce(
      try(data.hcloud_floating_ip.agents_existing[k].id, null),
      try(hcloud_floating_ip.agents[k].id, null),
    )
    if coalesce(lookup(v, "floating_ip"), false)
  }

  agent_external_ip_by_node = {
    for k, v in local.agent_nodes :
    k => coalesce(
      try(data.hcloud_floating_ip.agents_existing[k].ip_address, null),
      try(hcloud_floating_ip.agents[k].ip_address, null),
    )
    if coalesce(lookup(v, "floating_ip"), false)
  }

  k3s-agent-config = { for k, v in local.agent_nodes : k => merge(
    {
      node-name = module.agents[k].name
      server    = local.k3s_agent_join_endpoint_by_node[k]
      token     = local.cluster_token
      # Kubelet arg precedence (last wins): local.kubelet_arg < global_kubelet_args < agent_kubelet_args < v.kubelet_args
      kubelet-arg   = local.agent_effective_kubelet_args_by_node[k]
      flannel-iface = local.flannel_iface
      node-ip       = local.multinetwork_overlay_enabled ? local.agent_public_overlay_node_ip_by_node[k] : local.agent_node_ip_by_node[k]
      node-label    = v.labels
      node-taint    = v.taints
    },
    local.multinetwork_overlay_enabled ? {
      node-external-ip = join(",", compact([local.multinetwork_transport_ipv4_enabled ? module.agents[k].ipv4_address : null, local.multinetwork_transport_ipv6_enabled ? module.agents[k].ipv6_address : null]))
      } : lookup(local.agent_external_ip_by_node, k, null) != null ? {
      node-external-ip = local.agent_external_ip_by_node[k]
    } : {},
    local.disable_default_registry_endpoint_config,
    var.agent_nodes_custom_config,
    local.prefer_bundled_bin_config,
    # Force selinux=false if enable_selinux = false.
    !var.enable_selinux
    ? { selinux = false }
    : (v.selinux == true ? { selinux = true } : {})
  ) }

  rke2-agent-config = { for k, v in local.agent_nodes : k => merge(
    {
      node-name = module.agents[k].name
      server    = local.rke2_agent_join_endpoint_by_node[k]
      token     = local.cluster_token
      # Kubelet arg precedence (last wins): local.kubelet_arg < global_kubelet_args < agent_kubelet_args < v.kubelet_args
      kubelet-arg = local.agent_effective_kubelet_args_by_node[k]
      node-ip     = local.multinetwork_overlay_enabled ? local.agent_public_overlay_node_ip_by_node[k] : local.agent_node_ip_by_node[k]
      node-label  = v.labels
      node-taint  = v.taints
    },
    local.multinetwork_overlay_enabled ? {
      node-external-ip = join(",", compact([local.multinetwork_transport_ipv4_enabled ? module.agents[k].ipv4_address : null, local.multinetwork_transport_ipv6_enabled ? module.agents[k].ipv6_address : null]))
      } : lookup(local.agent_external_ip_by_node, k, null) != null ? {
      node-external-ip = local.agent_external_ip_by_node[k]
    } : {},
    local.disable_default_registry_endpoint_config,
    var.agent_nodes_custom_config,
    local.prefer_bundled_bin_config,
    # Force selinux=false if enable_selinux = false.
    !var.enable_selinux
    ? { selinux = false }
    : (v.selinux == true ? { selinux = true } : {})
  ) }

  tailscale_agent_magicdns_hosts = {
    for k, v in module.agents :
    k => "${v.name}.${local.tailscale_magicdns_domain}"
  }

  agent_initial_ips = {
    for k, v in module.agents : k => coalesce(
      lookup(var.node_connection_overrides, v.name, null),
      lookup(var.node_connection_overrides, local.agent_override_base_names[k], null),
      local.ssh_prefer_private_network_by_agent[k] ? v.private_ssh_ipv4_address : null,
      v.ipv4_address,
      v.ipv6_address,
      local.ssh_prefer_private_network_by_agent[k] ? null : v.private_ipv4_address
    )
  }

  agent_ips = {
    for k, v in module.agents : k => coalesce(
      lookup(var.node_connection_overrides, v.name, null),
      lookup(var.node_connection_overrides, local.agent_override_base_names[k], null),
      local.tailscale_use_tailnet_for_terraform ? local.tailscale_agent_magicdns_hosts[k] : null,
      local.ssh_prefer_private_network_by_agent[k] ? v.private_ssh_ipv4_address : null,
      v.ipv4_address,
      v.ipv6_address,
      local.ssh_prefer_private_network_by_agent[k] ? null : v.private_ipv4_address
    )
  }

  attached_agent_volumes = merge([
    for node_key, node in local.agent_nodes : {
      for volume_idx, volume in coalesce(node.attached_volumes, []) :
      "${node_key}-${volume_idx}" => {
        node_key          = node_key
        volume_idx        = volume_idx
        size              = volume.size
        mount_path        = volume.mount_path
        filesystem        = volume.filesystem
        format            = volume.format
        automount         = volume.automount
        name              = volume.name
        labels            = volume.labels
        delete_protection = volume.delete_protection
      }
    }
  ]...)

  persistent_volume_candidate_agent_keys = {
    for slot_key, vol in var.persistent_volumes :
    slot_key => [
      for agent_key, agent in local.agent_nodes : agent_key
      if agent.nodepool_name == trimspace(vol.attach_to.nodepool) && tostring(agent.index) == tostring(floor(tonumber(trimspace(vol.attach_to.node_index))))
    ]
    if vol.attach_to != null
  }

  persistent_volume_target_agent_key = {
    for slot_key, matches in local.persistent_volume_candidate_agent_keys :
    slot_key => matches[0]
    if length(matches) == 1
  }

  persistent_volume_mount_path = {
    for slot_key, vol in var.persistent_volumes :
    slot_key => coalesce(vol.mount_path, "/var/longhorn")
    if vol.format
  }

  formatted_attached_persistent_volumes = {
    for slot_key, vol in var.persistent_volumes :
    slot_key => vol
    if vol.format && contains(keys(local.persistent_volume_target_agent_key), slot_key)
  }

  formatted_persistent_volume_slots_by_agent = {
    for agent_key in keys(local.agent_nodes) :
    agent_key => sort([
      for slot_key in keys(local.formatted_attached_persistent_volumes) :
      slot_key
      if local.persistent_volume_target_agent_key[slot_key] == agent_key
    ])
  }

  persistent_volume_configure_input_by_slot = {
    for slot_key, vol in local.formatted_attached_persistent_volumes : slot_key => {
      ssh_user            = "root"
      ssh_private_key     = var.ssh_private_key
      ssh_agent_identity  = local.ssh_agent_identity
      ssh_host            = local.agent_ips[local.persistent_volume_target_agent_key[slot_key]]
      ssh_port            = var.ssh_port
      ssh_timeout         = "45s"
      bastion_host        = local.ssh_bastion.bastion_host
      bastion_port        = local.ssh_bastion.bastion_port
      bastion_user        = local.ssh_bastion.bastion_user
      bastion_private_key = local.ssh_bastion.bastion_private_key
      mount_script = join("\n", [
        "bash -euo pipefail <<'KH_PV_MOUNT'",
        "DEVICE='${replace(hcloud_volume.persistent[slot_key].linux_device, "'", "'\\''")}'",
        "MOUNT_PATH='${replace(local.persistent_volume_mount_path[slot_key], "'", "'\\''")}'",
        "FSTYPE='${replace(vol.filesystem, "'", "'\\''")}'",
        local.persistent_volume_mount_script_body,
        "KH_PV_MOUNT",
      ])
      unmount_script = join("\n", [
        "bash -euo pipefail <<'KH_PV_UNMOUNT'",
        "DEVICE='${replace(hcloud_volume.persistent[slot_key].linux_device, "'", "'\\''")}'",
        "MOUNT_PATH='${replace(local.persistent_volume_mount_path[slot_key], "'", "'\\''")}'",
        local.persistent_volume_unmount_script_body,
        "KH_PV_UNMOUNT",
      ])
    }
  }

  longhorn_v2_block_disks = merge(
    {
      for k, v in local.agent_nodes :
      "longhorn-${k}" => {
        role       = "agent"
        node_key   = k
        source     = "longhorn_volume"
        source_key = k
      }
      if var.enable_longhorn && var.longhorn_data_engine == "v2" && !v.disable_longhorn_v2 && v.longhorn_volume_size >= 10 && v.longhorn_volume_size <= 10240
    },
    {
      for k, v in local.attached_agent_volumes :
      "attached-agent-${k}" => {
        role       = "agent"
        node_key   = v.node_key
        source     = "attached_agent_volume"
        source_key = k
      }
      if var.enable_longhorn && local.longhorn_v2_enabled && !local.agent_nodes[v.node_key].disable_longhorn_v2 && !v.format && try(v.labels["kube-hetzner/longhorn-v2-disk"], "") == "true"
    },
    {
      for k, v in local.attached_control_plane_volumes :
      "attached-cp-${k}" => {
        role       = "control_plane"
        node_key   = v.node_key
        source     = "attached_control_plane_volume"
        source_key = k
      }
      if var.enable_longhorn && local.longhorn_v2_enabled && !local.control_plane_nodes[v.node_key].disable_longhorn_v2 && !v.format && try(v.labels["kube-hetzner/longhorn-v2-disk"], "") == "true"
    },
    {
      for slot_key, agent_key in local.persistent_volume_target_agent_key :
      "persistent-${slot_key}" => {
        role       = "agent"
        node_key   = agent_key
        source     = "persistent_volume"
        source_key = slot_key
      }
      if var.enable_longhorn && local.longhorn_v2_enabled && !var.persistent_volumes[slot_key].format && var.persistent_volumes[slot_key].longhorn_v2_disk && !local.agent_nodes[agent_key].disable_longhorn_v2
    },
  )
}

resource "terraform_data" "agent_config" {
  for_each = local.agent_nodes

  triggers_replace = {
    agent_id = module.agents[each.key].id
    config   = local.kubernetes_distribution == "rke2" ? sha1(yamlencode(local.rke2-agent-config[each.key])) : sha1(yamlencode(local.k3s-agent-config[each.key]))
  }

  connection {
    user           = "root"
    private_key    = var.ssh_private_key
    agent_identity = local.ssh_agent_identity
    host           = local.agent_ips[each.key]
    port           = var.ssh_port

    bastion_host        = local.ssh_bastion.bastion_host
    bastion_port        = local.ssh_bastion.bastion_port
    bastion_user        = local.ssh_bastion.bastion_user
    bastion_private_key = local.ssh_bastion.bastion_private_key

  }

  # Generating k3s agent config file
  provisioner "file" {
    content     = local.kubernetes_distribution == "rke2" ? yamlencode(local.rke2-agent-config[each.key]) : yamlencode(local.k3s-agent-config[each.key])
    destination = "/tmp/config.yaml"
  }

  provisioner "remote-exec" {
    inline = ["export KH_ENCRYPTION_ROLE=agent", local.k8s_config_update_script]
  }

  depends_on = [
    terraform_data.tailscale_agents,
  ]
}
moved {
  from = null_resource.agent_config
  to   = terraform_data.agent_config
}

# Reconciles existing K3s static agents before kustomization rolls out Cilium
# kube-proxy replacement so agents release TCP :10256 after control planes have
# converged with disable-kube-proxy=true (#2288). Fresh agents are not active
# yet at this phase and pass cleanly as a no-op before terraform_data.agents
# bootstraps them.
resource "terraform_data" "k3s_agent_kube_proxy_reconcile" {
  for_each = { for k, v in local.agent_nodes : k => v if local.kubernetes_distribution == "k3s" && !var.enable_kube_proxy }

  triggers_replace = {
    agent_id          = module.agents[each.key].id
    enable_kube_proxy = tostring(var.enable_kube_proxy)
  }

  connection {
    user           = "root"
    private_key    = var.ssh_private_key
    agent_identity = local.ssh_agent_identity
    host           = local.agent_ips[each.key]
    port           = var.ssh_port

    bastion_host        = local.ssh_bastion.bastion_host
    bastion_port        = local.ssh_bastion.bastion_port
    bastion_user        = local.ssh_bastion.bastion_user
    bastion_private_key = local.ssh_bastion.bastion_private_key
  }

  provisioner "remote-exec" {
    inline = [local.k3s_agent_kube_proxy_reconcile_script]
  }

  depends_on = [
    terraform_data.k3s_control_plane_kube_proxy_verify,
    terraform_data.agent_config,
    terraform_data.tailscale_agents,
  ]
}

resource "terraform_data" "agents" {
  for_each = local.agent_nodes

  triggers_replace = {
    agent_id = module.agents[each.key].id
  }

  connection {
    user           = "root"
    private_key    = var.ssh_private_key
    agent_identity = local.ssh_agent_identity
    host           = local.agent_ips[each.key]
    port           = var.ssh_port

    bastion_host        = local.ssh_bastion.bastion_host
    bastion_port        = local.ssh_bastion.bastion_port
    bastion_user        = local.ssh_bastion.bastion_user
    bastion_private_key = local.ssh_bastion.bastion_private_key

  }

  # Install k3s agent
  provisioner "remote-exec" {
    inline = concat(local.k8s_install_network_env_by_agent[each.key], local.install_k8s_agent)
  }

  # Start the k3s agent and wait for it to have started
  provisioner "remote-exec" {
    inline = concat(["systemctl enable --now iscsid"], local.kubernetes_distribution == "rke2" ? [
      "systemctl enable rke2-agent",
      <<-EOT
      # Clear any failed unit state left by a prior attempt so the start is not
      # blocked by start-limit rate limiting, then kick the agent off without
      # blocking and wait for it to actually settle.
      systemctl reset-failed rke2-agent 2> /dev/null || true
      systemctl start --no-block rke2-agent
      if ! timeout 600 bash -c 'until systemctl is-active --quiet rke2-agent; do if systemctl is-failed --quiet rke2-agent; then exit 1; fi; echo "Waiting for the rke2 agent to start..."; sleep 5; done'; then
        echo "ERROR: rke2-agent did not become active within 600s. Dumping diagnostics:" >&2
        systemctl status rke2-agent --no-pager -l || true
        journalctl -u rke2-agent -n 80 --no-pager || true
        exit 1
      fi
      EOT
      ] : [
      <<-EOT
      # Clear any failed unit state left by a prior attempt so the start is not
      # blocked by start-limit rate limiting, then kick the agent off without
      # blocking and wait for it to actually settle.
      systemctl reset-failed k3s-agent 2> /dev/null || true
      systemctl start --no-block k3s-agent
      if ! timeout 600 bash -c 'until systemctl is-active --quiet k3s-agent; do if systemctl is-failed --quiet k3s-agent; then exit 1; fi; echo "Waiting for the k3s agent to start..."; sleep 5; done'; then
        echo "ERROR: k3s-agent did not become active within 600s. Dumping diagnostics:" >&2
        systemctl status k3s-agent --no-pager -l || true
        journalctl -u k3s-agent -n 80 --no-pager || true
        exit 1
      fi
      EOT
    ])
  }

  depends_on = [
    terraform_data.first_control_plane,
    terraform_data.control_planes_rke2,
    terraform_data.tailscale_agents,
    terraform_data.agent_config,
    hcloud_load_balancer_service.control_plane,
    hcloud_load_balancer_service.control_plane_rke2_supervisor,
    hcloud_network_subnet.control_plane,
    # CCM (deployed by the distribution-specific kustomization bootstrap) is
    # what untaints freshly-joined agents. Without this edge, agents start
    # concurrently with the kustomization and race the untaint, so the agent
    # never settles and the start provisioner times out (exit 124) on a fresh
    # single apply. The k3s/RKE2 resources are count-gated; only one exists.
    terraform_data.kustomization,
    terraform_data.rke2_kustomization,
  ]

  # Ensure any formatted decoupled persistent_volumes attached to this agent
  # are mounted (e.g. /var/longhorn) before k3s-agent/rke2-agent starts, while
  # preserving zero diff when var.persistent_volumes is empty.
  lifecycle {
    precondition {
      condition = alltrue([
        for slot_key in local.formatted_persistent_volume_slots_by_agent[each.key] :
        terraform_data.configure_persistent_volume[slot_key].id != ""
      ])
      error_message = "Formatted persistent_volumes attached to this agent must finish mounting before k3s-agent/rke2-agent starts."
    }
  }
}
moved {
  from = null_resource.agents
  to   = terraform_data.agents
}

resource "terraform_data" "agent_os_update_services" {
  for_each = local.agent_nodes

  triggers_replace = {
    agent_id         = module.agents[each.key].id
    os_upgrade_state = var.automatically_upgrade_os ? "enabled" : "disabled"
    service_policy   = "post-kubernetes-bootstrap-v4"
  }

  connection {
    user           = "root"
    private_key    = var.ssh_private_key
    agent_identity = local.ssh_agent_identity
    host           = local.agent_ips[each.key]
    port           = var.ssh_port

    bastion_host        = local.ssh_bastion.bastion_host
    bastion_port        = local.ssh_bastion.bastion_port
    bastion_user        = local.ssh_bastion.bastion_user
    bastion_private_key = local.ssh_bastion.bastion_private_key
  }

  provisioner "remote-exec" {
    inline = [local.os_update_services_reconcile_script]
  }

  depends_on = [terraform_data.agents]
}

resource "hcloud_volume" "longhorn_volume" {
  for_each = { for k, v in local.agent_nodes : k => v if((v.longhorn_volume_size >= 10) && (v.longhorn_volume_size <= 10240) && var.enable_longhorn) }

  labels = {
    provisioner = "terraform"
    cluster     = var.cluster_name
    scope       = "longhorn"
  }
  name              = "${var.cluster_name}-longhorn-${module.agents[each.key].name}"
  size              = local.agent_nodes[each.key].longhorn_volume_size
  server_id         = module.agents[each.key].id
  automount         = var.longhorn_data_engine == "v2" && !each.value.disable_longhorn_v2 ? false : true
  format            = var.longhorn_data_engine == "v2" && !each.value.disable_longhorn_v2 ? null : var.longhorn_fstype
  delete_protection = var.enable_delete_protection.volume
}

resource "terraform_data" "configure_longhorn_volume" {
  for_each = { for k, v in local.agent_nodes : k => v if((v.longhorn_volume_size >= 10) && (v.longhorn_volume_size <= 10240) && var.enable_longhorn && !(var.longhorn_data_engine == "v2" && !v.disable_longhorn_v2)) }

  triggers_replace = {
    agent_id             = module.agents[each.key].id
    longhorn_fstype      = var.longhorn_fstype
    longhorn_mount_path  = each.value.longhorn_mount_path
    longhorn_volume_size = hcloud_volume.longhorn_volume[each.key].size
    volume_id            = hcloud_volume.longhorn_volume[each.key].id
  }

  # Configure and resize the longhorn volume
  provisioner "remote-exec" {
    inline = [
      <<-EOT
      set -e

      device='${hcloud_volume.longhorn_volume[each.key].linux_device}'
      mount_path='${each.value.longhorn_mount_path}'
      fstype='${var.longhorn_fstype}'

      mkdir -p "$mount_path" >/dev/null
      uuid="$(blkid -s UUID -o value "$device")"
      if [ -z "$uuid" ]; then
        echo "Unable to determine filesystem UUID for $device" >&2
        exit 1
      fi

      {
        findmnt -rn -S "$device" -o TARGET || true
        findmnt -rn -S "UUID=$uuid" -o TARGET || true
      } | sort -u | while read -r current_mount; do
        if [ -n "$current_mount" ] && [ "$current_mount" != "$mount_path" ]; then
          umount "$current_mount"
        fi
      done

      if mountpoint -q "$mount_path"; then
        mounted_source="$(findmnt -rn -T "$mount_path" -o SOURCE)"
        mounted_uuid="$(blkid -s UUID -o value "$mounted_source" 2>/dev/null || true)"
        if [ "$mounted_uuid" != "$uuid" ]; then
          umount "$mount_path"
        fi
      fi

      mountpoint -q "$mount_path" || mount -o discard,defaults "$device" "$mount_path"

      case "$fstype" in
        ext4) resize2fs "$device" ;;
        xfs) xfs_growfs "$mount_path" ;;
        *) echo "Unsupported Longhorn filesystem type: $fstype" >&2; exit 1 ;;
      esac

      tmp_fstab="$(mktemp)"
      awk -v path="$mount_path" -v uuid="$uuid" -v device="$device" '$0 ~ /^#/ || ($1 != "UUID=" uuid && $1 != device && $2 != path) { print }' /etc/fstab > "$tmp_fstab"
      cat "$tmp_fstab" > /etc/fstab
      rm -f "$tmp_fstab"
      printf 'UUID=%s %s %s discard,nofail,defaults 0 0\n' "$uuid" "$mount_path" "$fstype" >> /etc/fstab
      EOT
    ]
  }

  connection {
    user           = "root"
    private_key    = var.ssh_private_key
    agent_identity = local.ssh_agent_identity
    host           = local.agent_ips[each.key]
    port           = var.ssh_port

    bastion_host        = local.ssh_bastion.bastion_host
    bastion_port        = local.ssh_bastion.bastion_port
    bastion_user        = local.ssh_bastion.bastion_user
    bastion_private_key = local.ssh_bastion.bastion_private_key

  }

  depends_on = [
    hcloud_volume.longhorn_volume,
    terraform_data.tailscale_agents
  ]
}
moved {
  from = null_resource.configure_longhorn_volume
  to   = terraform_data.configure_longhorn_volume
}

resource "hcloud_volume" "attached_agent_volume" {
  for_each = local.attached_agent_volumes

  labels = merge(
    {
      provisioner = "terraform"
      cluster     = var.cluster_name
      scope       = "attached-volume"
      role        = "agent"
    },
    each.value.labels
  )

  name              = coalesce(each.value.name, "${var.cluster_name}-agent-${module.agents[each.value.node_key].name}-vol-${each.value.volume_idx}")
  size              = each.value.size
  server_id         = module.agents[each.value.node_key].id
  automount         = each.value.format ? each.value.automount : false
  format            = each.value.format ? each.value.filesystem : null
  delete_protection = coalesce(each.value.delete_protection, var.enable_delete_protection.volume)
}

resource "terraform_data" "configure_attached_agent_volume" {
  for_each = {
    for k, v in local.attached_agent_volumes : k => v
    if v.format
  }

  triggers_replace = {
    agent_id    = module.agents[each.value.node_key].id
    volume_id   = hcloud_volume.attached_agent_volume[each.key].id
    volume_size = hcloud_volume.attached_agent_volume[each.key].size
    mount_path  = each.value.mount_path
    filesystem  = each.value.filesystem
    volume_name = hcloud_volume.attached_agent_volume[each.key].name
  }

  provisioner "remote-exec" {
    inline = [
      <<-EOT
      set -e
      systemctl enable --now iscsid

      device='${hcloud_volume.attached_agent_volume[each.key].linux_device}'
      mount_path='${each.value.mount_path}'
      fstype='${each.value.filesystem}'

      mkdir -p "$mount_path" >/dev/null
      uuid="$(blkid -s UUID -o value "$device")"
      if [ -z "$uuid" ]; then
        echo "Unable to determine filesystem UUID for $device" >&2
        exit 1
      fi

      if mountpoint -q "$mount_path"; then
        mounted_source="$(findmnt -rn -T "$mount_path" -o SOURCE)"
        mounted_uuid="$(blkid -s UUID -o value "$mounted_source" 2>/dev/null || true)"
        if [ "$mounted_uuid" != "$uuid" ]; then
          umount "$mount_path"
        fi
      fi

      mountpoint -q "$mount_path" || mount -o discard,defaults "$device" "$mount_path"

      case "$fstype" in
        ext4) resize2fs "$device" ;;
        xfs) xfs_growfs "$mount_path" ;;
        *) echo "Unsupported attached volume filesystem type: $fstype" >&2; exit 1 ;;
      esac

      tmp_fstab="$(mktemp)"
      awk -v path="$mount_path" -v uuid="$uuid" -v device="$device" '$0 ~ /^#/ || ($1 != "UUID=" uuid && $1 != device && $2 != path) { print }' /etc/fstab > "$tmp_fstab"
      cat "$tmp_fstab" > /etc/fstab
      rm -f "$tmp_fstab"
      printf 'UUID=%s %s %s discard,nofail,defaults 0 0\n' "$uuid" "$mount_path" "$fstype" >> /etc/fstab
      EOT
    ]
  }

  connection {
    user           = "root"
    private_key    = var.ssh_private_key
    agent_identity = local.ssh_agent_identity
    host           = local.agent_ips[each.value.node_key]
    port           = var.ssh_port

    bastion_host        = local.ssh_bastion.bastion_host
    bastion_port        = local.ssh_bastion.bastion_port
    bastion_user        = local.ssh_bastion.bastion_user
    bastion_private_key = local.ssh_bastion.bastion_private_key
  }

  depends_on = [
    hcloud_volume.attached_agent_volume,
    terraform_data.tailscale_agents
  ]
}

# Standalone Hetzner Cloud Volumes decoupled from server lifecycle (#2299).
# Keyed by stable slot name and scoped by location (no inline server_id) so
# replacing an agent server, migrating nodepools, or setting attach_to = null
# never destroys or recreates the underlying volume.
resource "hcloud_volume" "persistent" {
  for_each = var.persistent_volumes

  name              = coalesce(each.value.name != null ? trimspace(each.value.name) : null, "${var.cluster_name}-pv-${each.key}")
  size              = each.value.size
  location          = each.value.location
  format            = each.value.format ? each.value.filesystem : null
  delete_protection = coalesce(each.value.delete_protection, true)

  labels = merge(
    coalesce(each.value.labels, {}),
    {
      provisioner = "terraform"
      cluster     = var.cluster_name
      scope       = "persistent-volume"
      slot        = each.key
    }
  )
}

resource "hcloud_volume_attachment" "persistent" {
  for_each = local.persistent_volume_target_agent_key

  volume_id = hcloud_volume.persistent[each.key].id
  server_id = module.agents[each.value].id
  automount = false
}

# Mounts formatted persistent_volumes by existing filesystem UUID without ever
# formatting on re-attach, and cleanly flushes + unmounts + cleans /etc/fstab
# before detachment when moving across servers or replacing the attached agent.
resource "terraform_data" "configure_persistent_volume" {
  for_each = local.formatted_attached_persistent_volumes

  triggers_replace = {
    agent_id      = module.agents[local.persistent_volume_target_agent_key[each.key]].id
    volume_id     = hcloud_volume.persistent[each.key].id
    attachment_id = hcloud_volume_attachment.persistent[each.key].id
    mount_path    = local.persistent_volume_mount_path[each.key]
    filesystem    = each.value.filesystem
  }

  input = local.persistent_volume_configure_input_by_slot[each.key]

  connection {
    user           = self.input.ssh_user
    private_key    = self.input.ssh_private_key
    agent_identity = self.input.ssh_agent_identity
    host           = self.input.ssh_host
    port           = self.input.ssh_port
    timeout        = self.input.ssh_timeout

    bastion_host        = self.input.bastion_host
    bastion_port        = self.input.bastion_port
    bastion_user        = self.input.bastion_user
    bastion_private_key = self.input.bastion_private_key
  }

  provisioner "remote-exec" {
    inline = [self.input.mount_script]
  }

  provisioner "remote-exec" {
    when       = destroy
    on_failure = continue
    inline     = [self.input.unmount_script]
  }

  lifecycle {
    precondition {
      condition     = local.tailscale_remote_exec_bootstrap_enabled ? terraform_data.tailscale_agents[local.persistent_volume_target_agent_key[each.key]].id != "" : true
      error_message = "Tailscale agent bootstrap must complete before configuring persistent volumes."
    }
  }
}

# Online filesystem growth when persistent_volumes[*].size increases, isolated
# from configure_persistent_volume so growing a live volume never triggers
# unmount/detach.
resource "terraform_data" "resize_persistent_volume" {
  for_each = local.formatted_attached_persistent_volumes

  triggers_replace = {
    agent_id    = module.agents[local.persistent_volume_target_agent_key[each.key]].id
    volume_id   = hcloud_volume.persistent[each.key].id
    volume_size = hcloud_volume.persistent[each.key].size
    mount_path  = local.persistent_volume_mount_path[each.key]
    filesystem  = each.value.filesystem
  }

  connection {
    user           = "root"
    private_key    = var.ssh_private_key
    agent_identity = local.ssh_agent_identity
    host           = local.agent_ips[local.persistent_volume_target_agent_key[each.key]]
    port           = var.ssh_port

    bastion_host        = local.ssh_bastion.bastion_host
    bastion_port        = local.ssh_bastion.bastion_port
    bastion_user        = local.ssh_bastion.bastion_user
    bastion_private_key = local.ssh_bastion.bastion_private_key
  }

  provisioner "remote-exec" {
    inline = [
      join("\n", [
        "bash -euo pipefail <<'KH_PV_RESIZE'",
        "DEVICE='${replace(hcloud_volume.persistent[each.key].linux_device, "'", "'\\''")}'",
        "MOUNT_PATH='${replace(local.persistent_volume_mount_path[each.key], "'", "'\\''")}'",
        "FSTYPE='${replace(each.value.filesystem, "'", "'\\''")}'",
        local.persistent_volume_resize_script_body,
        "KH_PV_RESIZE",
      ])
    ]
  }

  lifecycle {
    precondition {
      condition     = terraform_data.configure_persistent_volume[each.key].id != ""
      error_message = "Persistent volume mount must complete before online filesystem resize."
    }
  }
}

# Registers raw unformatted Hetzner volumes as Longhorn V2 SPDK block disks on
# the owning nodes.longhorn.io CR (#2310). Empty when longhorn_data_engine = "v1".
resource "terraform_data" "configure_longhorn_v2_disk" {
  for_each = local.longhorn_v2_block_disks

  triggers_replace = {
    node_id            = each.value.role == "control_plane" ? module.control_planes[each.value.node_key].id : module.agents[each.value.node_key].id
    node_name          = each.value.role == "control_plane" ? module.control_planes[each.value.node_key].name : module.agents[each.value.node_key].name
    volume_id          = each.value.source == "longhorn_volume" ? hcloud_volume.longhorn_volume[each.value.source_key].id : (each.value.source == "attached_agent_volume" ? hcloud_volume.attached_agent_volume[each.value.source_key].id : (each.value.source == "persistent_volume" ? hcloud_volume.persistent[each.value.source_key].id : hcloud_volume.attached_control_plane_volume[each.value.source_key].id))
    linux_device       = each.value.source == "longhorn_volume" ? hcloud_volume.longhorn_volume[each.value.source_key].linux_device : (each.value.source == "attached_agent_volume" ? hcloud_volume.attached_agent_volume[each.value.source_key].linux_device : (each.value.source == "persistent_volume" ? hcloud_volume.persistent[each.value.source_key].linux_device : hcloud_volume.attached_control_plane_volume[each.value.source_key].linux_device))
    longhorn_namespace = var.longhorn_namespace
    data_engine        = var.longhorn_data_engine
  }

  connection {
    user           = "root"
    private_key    = var.ssh_private_key
    agent_identity = local.ssh_agent_identity
    host           = local.first_control_plane_ip
    port           = var.ssh_port

    bastion_host        = local.ssh_bastion.bastion_host
    bastion_port        = local.ssh_bastion.bastion_port
    bastion_user        = local.ssh_bastion.bastion_user
    bastion_private_key = local.ssh_bastion.bastion_private_key
  }

  provisioner "remote-exec" {
    inline = [
      join("\n", [
        "export NODE_NAME='${replace(each.value.role == "control_plane" ? module.control_planes[each.value.node_key].name : module.agents[each.value.node_key].name, "'", "'\\''")}'",
        "export DISK_NAME='kh-v2-${replace(tostring(each.value.source == "longhorn_volume" ? hcloud_volume.longhorn_volume[each.value.source_key].id : (each.value.source == "attached_agent_volume" ? hcloud_volume.attached_agent_volume[each.value.source_key].id : (each.value.source == "persistent_volume" ? hcloud_volume.persistent[each.value.source_key].id : hcloud_volume.attached_control_plane_volume[each.value.source_key].id))), "'", "'\\''")}'",
        "export DISK_PATH='${replace(each.value.source == "longhorn_volume" ? hcloud_volume.longhorn_volume[each.value.source_key].linux_device : (each.value.source == "attached_agent_volume" ? hcloud_volume.attached_agent_volume[each.value.source_key].linux_device : (each.value.source == "persistent_volume" ? hcloud_volume.persistent[each.value.source_key].linux_device : hcloud_volume.attached_control_plane_volume[each.value.source_key].linux_device)), "'", "'\\''")}'",
        "export LONGHORN_NS='${replace(var.longhorn_namespace, "'", "'\\''")}'",
        "export KUBECTL='${replace(local.kubectl_cli, "'", "'\\''")}'",
        "bash -euo pipefail <<'KH_LONGHORN_V2_DISK'",
        local.longhorn_v2_disk_register_script,
        "KH_LONGHORN_V2_DISK",
      ])
    ]
  }

  depends_on = [
    terraform_data.post_install_readiness,
    terraform_data.rke2_post_install_readiness,
    terraform_data.agents,
    hcloud_volume.longhorn_volume,
    hcloud_volume.attached_agent_volume,
    hcloud_volume.attached_control_plane_volume,
    hcloud_volume.persistent,
    hcloud_volume_attachment.persistent,
  ]
}

resource "hcloud_floating_ip" "agents" {
  for_each = {
    for k, v in local.agent_nodes : k => v
    if coalesce(lookup(v, "floating_ip"), false) && lookup(v, "floating_ip_id", null) == null
  }

  type              = local.agent_nodes[each.key].floating_ip_type
  labels            = local.labels
  home_location     = each.value.location
  delete_protection = var.enable_delete_protection.floating_ip
}

data "hcloud_floating_ip" "agents_existing" {
  for_each = {
    for k, v in local.agent_nodes : k => v
    if coalesce(lookup(v, "floating_ip"), false) && lookup(v, "floating_ip_id", null) != null
  }

  id = each.value.floating_ip_id
}

resource "hcloud_floating_ip_assignment" "agents" {
  for_each = { for k, v in local.agent_nodes : k => v if coalesce(lookup(v, "floating_ip"), false) }

  floating_ip_id = local.agent_floating_ip_id_by_node[each.key]
  server_id      = module.agents[each.key].id

  depends_on = [
    terraform_data.agents
  ]
}

resource "hcloud_rdns" "agents" {
  for_each = {
    for k, v in local.agent_nodes : k => v
    if coalesce(lookup(v, "floating_ip"), false) && lookup(v, "floating_ip_rdns", null) != null
  }

  floating_ip_id = local.agent_floating_ip_id_by_node[each.key]
  ip_address     = local.agent_external_ip_by_node[each.key]
  dns_ptr        = local.agent_nodes[each.key].floating_ip_rdns

  depends_on = [
    hcloud_floating_ip_assignment.agents
  ]
}

resource "terraform_data" "configure_floating_ip" {
  for_each = { for k, v in local.agent_nodes : k => v if coalesce(lookup(v, "floating_ip"), false) }

  triggers_replace = {
    agent_id       = module.agents[each.key].id
    floating_ip_id = local.agent_floating_ip_id_by_node[each.key]
  }

  provisioner "remote-exec" {
    inline = [
      # Reconfigure the public interface for floating IP takeover.
      # - IPv4 floating IPs: assign floating + node public IPv4 and set gw4.
      # - IPv6 floating IPs: assign floating + node public IPv6 addresses.
      # The configuration is stored in file /etc/NetworkManager/system-connections/cloud-init-eth0.nmconnection
      <<-EOT
	      route_dev() {
	          awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}'
	      }

	      detect_public_ipv4_interface() {
	          PRIV_IF=$(ip -4 route show ${local.network_ipv4_cidr_by_network_id[local.agent_primary_network_id_by_node[each.key]]} 2>/dev/null | route_dev)
	          PUB_IF=$(ip -4 route get 172.31.1.1 2>/dev/null | route_dev)
	          if [ -n "$PRIV_IF" ] && [ "$PUB_IF" = "$PRIV_IF" ]; then
	              PUB_IF=""
	          fi
	          if [ -z "$PUB_IF" ]; then
	              PUB_IF=$(ip -o -4 addr show scope global 2>/dev/null | awk -v priv="$PRIV_IF" '$2 != priv {print $2; exit}')
	          fi
	          if [ -z "$PUB_IF" ]; then
	              PUB_IF=$(ip -o link show up 2>/dev/null | awk -F': ' -v priv="$PRIV_IF" '$2 != "lo" && $2 != priv {print $2; exit}')
	          fi
	          printf '%s\n' "$PUB_IF"
	      }

	      detect_public_ipv6_interface() {
	          PRIV_IF=$(ip -4 route show ${local.network_ipv4_cidr_by_network_id[local.agent_primary_network_id_by_node[each.key]]} 2>/dev/null | route_dev)
	          PUB_IF=$(ip -6 route show default 2>/dev/null | route_dev)
	          if [ -n "$PRIV_IF" ] && [ "$PUB_IF" = "$PRIV_IF" ]; then
	              PUB_IF=""
	          fi
	          if [ -z "$PUB_IF" ]; then
	              PUB_IF=$(ip -o -6 addr show scope global 2>/dev/null | awk -v priv="$PRIV_IF" '$2 != priv && $2 !~ /^(flannel|cilium|lxc|veth)/ {print $2; exit}')
	          fi
	          printf '%s\n' "$PUB_IF"
	      }

	      if [ "${local.agent_nodes[each.key].floating_ip_type}" = "ipv6" ]; then
	          ETH=$(detect_public_ipv6_interface)
	          if [ -z "$ETH" ]; then
	              echo "ERROR: Could not detect public IPv6 interface for floating IP configuration" >&2
	              exit 1
	          fi
	          NM_CONNECTION=$(nmcli -g GENERAL.CONNECTION device show "$ETH" 2>/dev/null | head -1)
	          if [ -z "$NM_CONNECTION" ]; then
	              echo "ERROR: No NetworkManager connection found for $ETH" >&2
	              exit 1
	          fi
	          if [ -z "${module.agents[each.key].ipv6_address}" ]; then
	              echo "ERROR: Floating IPv6 is enabled but node has no public IPv6 address" >&2
	              exit 1
	          fi

          nmcli connection modify "$NM_CONNECTION" \
              ipv6.method manual \
              ipv6.addresses ${local.agent_external_ip_by_node[each.key]}/128,${module.agents[each.key].ipv6_address}/64 \
              ipv6.route-metric 100 \
	          && nmcli connection up "$NM_CONNECTION"
	      else
	          ETH=$(detect_public_ipv4_interface)
	          if [ -z "$ETH" ]; then
	              echo "ERROR: Could not detect public IPv4 interface for floating IP configuration" >&2
	              exit 1
	          fi
	          NM_CONNECTION=$(nmcli -g GENERAL.CONNECTION device show "$ETH" 2>/dev/null | head -1)
	          if [ -z "$NM_CONNECTION" ]; then
	              echo "ERROR: No NetworkManager connection found for $ETH" >&2
	              exit 1
	          fi
	          if [ -z "${module.agents[each.key].ipv4_address}" ]; then
	              echo "ERROR: Floating IPv4 is enabled but node has no public IPv4 address" >&2
	              exit 1
          fi

          nmcli connection modify "$NM_CONNECTION" \
              ipv4.method manual \
              ipv4.addresses ${local.agent_external_ip_by_node[each.key]}/32,${module.agents[each.key].ipv4_address}/32 gw4 172.31.1.1 \
              ipv4.route-metric 100 \
          && nmcli connection up "$NM_CONNECTION"
      fi
      EOT
    ]
  }

  connection {
    user           = "root"
    private_key    = var.ssh_private_key
    agent_identity = local.ssh_agent_identity
    host           = local.agent_ips[each.key]
    port           = var.ssh_port

    bastion_host        = local.ssh_bastion.bastion_host
    bastion_port        = local.ssh_bastion.bastion_port
    bastion_user        = local.ssh_bastion.bastion_user
    bastion_private_key = local.ssh_bastion.bastion_private_key

  }

  depends_on = [
    hcloud_floating_ip_assignment.agents
  ]
}
moved {
  from = null_resource.configure_floating_ip
  to   = terraform_data.configure_floating_ip
}

# Opt-in destroy-time drain guard for static agent nodes (#2299).
# Default var.agent_drain_on_destroy = null creates zero resources (zero diff).
# When enabled, runs serialized Longhorn replica eviction + PDB-respecting
# kubectl drain on the first control plane BEFORE Terraform destroys the agent
# server or its attached Hetzner volumes. Fail-closed on drain/eviction errors.
# To disarm safely before full cluster destroy or removing the block, first
# apply with agent_drain_on_destroy = { enabled = false } (in-place input update).
resource "terraform_data" "agent_drain_on_destroy" {
  for_each = var.agent_drain_on_destroy != null ? local.agent_nodes : {}

  triggers_replace = {
    agent_id = module.agents[each.key].id
  }

  input = local.agent_drain_on_destroy_input_by_node[each.key]

  connection {
    user           = self.input.ssh_user
    private_key    = self.input.ssh_private_key
    agent_identity = self.input.ssh_agent_identity
    host           = self.input.ssh_host
    port           = self.input.ssh_port
    timeout        = self.input.ssh_timeout

    bastion_host        = self.input.bastion_host
    bastion_port        = self.input.bastion_port
    bastion_user        = self.input.bastion_user
    bastion_private_key = self.input.bastion_private_key
  }

  provisioner "remote-exec" {
    when   = destroy
    inline = [self.input.drain_script]
  }

  depends_on = [
    module.agents,
    terraform_data.agents,
    hcloud_volume.longhorn_volume,
    terraform_data.configure_longhorn_volume,
    terraform_data.configure_longhorn_v2_disk,
    hcloud_volume.attached_agent_volume,
    terraform_data.configure_attached_agent_volume,
    hcloud_volume_attachment.persistent,
    terraform_data.configure_persistent_volume,
    terraform_data.resize_persistent_volume,
    hcloud_floating_ip_assignment.agents,
    terraform_data.configure_floating_ip,
    terraform_data.control_planes,
    terraform_data.control_planes_rke2,
    terraform_data.kustomization,
    terraform_data.rke2_kustomization,
    terraform_data.tailscale_control_planes,
    hcloud_server.nat_router,
  ]
}
