# Cross-object module contract checks live here instead of input variable
# validation blocks so Terraform 1.15+ can initialize modules before every
# referenced variable/local has been evaluated. These are hard preconditions:
# invalid configurations still fail during plan before any infrastructure is
# changed.
resource "terraform_data" "agent_firewall_validation_contract" {
  input = true

  lifecycle {
    precondition {
      condition = alltrue([
        for agent_node in values(local.agent_nodes) :
        (agent_node.disable_ipv4 && agent_node.disable_ipv6) ||
        length(distinct(concat(var.extra_firewall_ids, agent_node.extra_firewall_ids))) <= 4
      ])
      error_message = "A public server can attach at most five Hetzner Firewalls. The module-managed firewall uses one slot, so global, nodepool, and node extra_firewall_ids may contain at most four unique IDs in total."
    }
  }
}

resource "terraform_data" "validation_contract" {
  input = true

  lifecycle {
    # "latest" hands the autoscaler a distro-labeled selector. Refuse it when the
    # lookup is pinned or lacks images with every selector label. Include dormant
    # pools: a later scale-up must not inherit an unusable image configuration.
    precondition {
      condition = var.cluster_autoscaler_snapshot_selection != "latest" || length(var.autoscaler_nodepools) == 0 || alltrue([
        for arch in local.autoscaler_snapshot_architectures :
        local.snapshot_id_by_os[local.first_nodepool_os][arch] != "" && (
          local.first_nodepool_os == "leapmicro" ? (arch == "arm" ? var.leapmicro_arm_snapshot_id : var.leapmicro_x86_snapshot_id) == "" && try((arch == "arm" ? data.hcloud_image.leapmicro_arm_snapshot[0] : data.hcloud_image.leapmicro_x86_snapshot[0]).type == "snapshot", false) : (
            local.first_nodepool_os == "leap-immutable" ? (arch == "arm" ? var.leap_immutable_arm_snapshot_id : var.leap_immutable_x86_snapshot_id) == "" && try((arch == "arm" ? data.hcloud_image.leap_immutable_arm_snapshot[0] : data.hcloud_image.leap_immutable_x86_snapshot[0]).type == "snapshot", false) : (arch == "arm" ? var.microos_arm_snapshot_id : var.microos_x86_snapshot_id) == "" && length([
              for image in(arch == "arm" ? local.microos_arm_distro_snapshots : local.microos_x86_distro_snapshots) : image
              if try(image.labels["kube-hetzner/os"], "") == "microos" && image.type == "snapshot"
            ]) > 0
          )
        )
      ])
      error_message = "cluster_autoscaler_snapshot_selection=\"latest\" requires available, label-based snapshots (not backups) for every configured autoscaler architecture, not pinned via *_snapshot_id. MicroOS snapshots must carry kube-hetzner/os=microos and the matching kube-hetzner/k8s-distro label (built with the v3.1+ packer template)."
    }

    precondition {
      condition = alltrue([
        for key in try(data.hcloud_ssh_keys.keys_by_selector[0].ssh_keys, []) :
        can(regex(
          "^(ssh-(rsa|ed25519)|ecdsa-sha2-nistp(256|384|521)|sk-(ssh-ed25519|ecdsa-sha2-nistp256)@openssh[.]com) [A-Za-z0-9+/=]+( [^\\r\\n]*)?$",
          trimspace(key.public_key)
        ))
      ])
      error_message = "ssh_hcloud_key_label selected a key with an unsupported or malformed OpenSSH public key. Use RSA, Ed25519, ECDSA NIST P-256/P-384/P-521, or OpenSSH FIDO keys."
    }

    # Shared subnet mode pins one dense IP per primary-network agent inside the
    # single shared agent subnet; the highest host offset must fit the subnet,
    # or cidrhost() would fail mid-plan with an opaque error (#2240 review).
    precondition {
      condition = local.use_per_nodepool_subnets || length(local.primary_agent_node_keys_in_pool_order) == 0 || (
        (local.network_size >= 16 ? 101 : floor(pow(local.subnet_size, 2) * 0.4)) +
        length(local.primary_agent_node_keys_in_pool_order) - 1
      ) < pow(2, 32 - local.subnet_size) - 1
      error_message = "network_subnet_mode=\"shared\": the shared agent subnet is too small for the number of primary-network agents at the module's IP offset. Increase network_ipv4_cidr, lower subnet_count, or use network_subnet_mode=\"per_nodepool\"."
    }

    # Moved from variable "enable_robot_ccm" validation near variables.tf:53.
    precondition {
      condition     = !var.enable_robot_ccm || (trimspace(var.robot_user) != "" && trimspace(var.robot_password) != "")
      error_message = "enable_robot_ccm requires non-empty robot_user and robot_password."
    }

    # Moved from variable "enabled_architectures" validation near variables.tf:95.
    precondition {
      condition = alltrue([
        for server_type in local.validation_all_server_types :
        contains(var.enabled_architectures, substr(server_type, 0, 3) == "cax" ? "arm" : "x86")
      ])
      error_message = "enabled_architectures must include every architecture used by control_plane_nodepools, agent_nodepools, and autoscaler_nodepools."
    }

    precondition {
      condition     = length(local.validation_generated_server_name_errors) == 0
      error_message = join("\n", concat(["Generated Hetzner server names must be 63 characters or fewer."], local.validation_generated_server_name_errors))
    }

    precondition {
      condition = (
        local.kubernetes_distribution != "rke2" ||
        alltrue([
          for node_key, reserved_memory_mi in local.validation_control_plane_reserved_memory_mi_by_node :
          reserved_memory_mi == null || try(reserved_memory_mi <= local.hcloud_server_type_memory_mi_by_name[local.control_plane_nodes[node_key].server_type] * 0.5, true)
        ])
      )
      error_message = "RKE2 control-plane kubelet reserved memory must not exceed 50% of the server type's RAM. Use a larger control-plane server_type or set custom kubelet_args with lower kube-reserved/system-reserved memory."
    }

    # Moved from variable "network_region" validation near variables.tf:217.
    precondition {
      condition     = contains(keys(local.validation_locations_by_region), var.network_region)
      error_message = "network_region must be one of: eu-central, us-east, us-west, ap-southeast."
    }

    # Moved from variable "network_region" validation near variables.tf:222.
    precondition {
      condition = alltrue([
        for location in local.validation_all_locations :
        contains(lookup(local.validation_locations_by_region, var.network_region, []), location)
      ])
      error_message = "network_region must match every configured control-plane, primary-network agent, primary-network autoscaler, NAT router, and private-network load balancer location."
    }

    # Moved from variable "network_region" validation near variables.tf:230.
    precondition {
      condition = var.network_region == var.network_region && alltrue([
        for _, attachment_count in local.validation_network_attachment_count_by_network :
        attachment_count <= 100
      ])
      error_message = "Each Hetzner private network supports at most 100 attached resources. Reduce static nodes, autoscaler max_nodes, NAT routers, load balancers, control-plane fanout, or extra_network_ids per network."
    }

    # Moved from variable "multinetwork_mode" validation near variables.tf:280.
    precondition {
      condition     = var.multinetwork_mode != "cilium_public_overlay" || var.enable_experimental_cilium_public_overlay
      error_message = "multinetwork_mode=\"cilium_public_overlay\" is experimental and not release-supported for production clusters yet. Set enable_experimental_cilium_public_overlay=true only for lab validation."
    }

    # Moved from variable "multinetwork_mode" validation near variables.tf:285.
    precondition {
      condition     = var.multinetwork_mode != "cilium_public_overlay" || var.cni_plugin == "cilium"
      error_message = "multinetwork_mode=\"cilium_public_overlay\" requires cni_plugin=\"cilium\"."
    }

    # Moved from variable "multinetwork_mode" validation near variables.tf:290.
    precondition {
      condition     = var.multinetwork_mode != "cilium_public_overlay" || var.nat_router == null
      error_message = "multinetwork_mode=\"cilium_public_overlay\" is incompatible with nat_router. Public overlay nodes need direct public transport, not private-only NAT routing."
    }

    # Moved from variable "multinetwork_mode" validation near variables.tf:295.
    precondition {
      condition = (
        var.multinetwork_mode != "cilium_public_overlay" ||
        var.control_plane_endpoint != null
      )
      error_message = "multinetwork_mode=\"cilium_public_overlay\" requires control_plane_endpoint to be set to a Kubernetes API endpoint reachable from every configured Hetzner Network."
    }

    # Moved from variable "multinetwork_mode" validation near variables.tf:303.
    precondition {
      condition = (
        var.multinetwork_mode != "cilium_public_overlay" ||
        !var.enable_control_plane_load_balancer ||
        var.control_plane_load_balancer_enable_public_network
      )
      error_message = "multinetwork_mode=\"cilium_public_overlay\" requires control_plane_load_balancer_enable_public_network=true when the module-managed control-plane load balancer is enabled."
    }

    # Moved from variable "multinetwork_mode" validation near variables.tf:312.
    precondition {
      condition = (
        var.multinetwork_mode != "cilium_public_overlay" ||
        var.ingress_controller == "none" ||
        var.ingress_controller == "custom" ||
        var.enable_klipper_metal_lb ||
        var.load_balancer_enable_public_network
      )
      error_message = "multinetwork_mode=\"cilium_public_overlay\" requires public Hetzner Load Balancers for managed ingress controllers. Set load_balancer_enable_public_network=true, use a custom/no ingress controller, or use Klipper/MetalLB."
    }

    # Moved from variable "multinetwork_mode" validation near variables.tf:323.
    precondition {
      condition = (
        var.multinetwork_mode == "disabled" ||
        var.node_transport_mode != "tailscale"
      )
      error_message = "node_transport_mode=\"tailscale\" is an alternative cross-network transport and must be used with multinetwork_mode=\"disabled\"."
    }

    # Moved from variable "multinetwork_transport_ip_family" validation near variables.tf:349.
    precondition {
      condition = (
        var.multinetwork_mode != "cilium_public_overlay" ||
        !contains(["ipv4", "dualstack"], var.multinetwork_transport_ip_family) ||
        (
          (local.autoscaler_max_count == 0 || var.autoscaler_enable_public_ipv4) &&
          alltrue([
            for _, control_plane_node in local.control_plane_nodes :
            !control_plane_node.disable_ipv4
          ]) &&
          alltrue([
            for _, agent_node in local.agent_nodes :
            !agent_node.disable_ipv4
          ])
        )
      )
      error_message = "multinetwork_mode=\"cilium_public_overlay\" with IPv4 transport requires public IPv4 enabled on all control-plane and agent nodes, plus autoscaler nodes when autoscaler_nodepools are configured."
    }

    # Moved from variable "multinetwork_transport_ip_family" validation near variables.tf:376.
    precondition {
      condition = (
        var.multinetwork_mode != "cilium_public_overlay" ||
        !contains(["ipv6", "dualstack"], var.multinetwork_transport_ip_family) ||
        (
          (local.autoscaler_max_count == 0 || var.autoscaler_enable_public_ipv6) &&
          alltrue([
            for _, control_plane_node in local.control_plane_nodes :
            !control_plane_node.disable_ipv6
          ]) &&
          alltrue([
            for _, agent_node in local.agent_nodes :
            !agent_node.disable_ipv6
          ])
        )
      )
      error_message = "multinetwork_mode=\"cilium_public_overlay\" with IPv6 or dual-stack transport requires public IPv6 enabled on all control-plane and agent nodes, plus autoscaler nodes when autoscaler_nodepools are configured."
    }

    # IPv6 pod/service CIDRs require every node to advertise an IPv6 node-ip.
    # Hetzner Cloud Networks are IPv4-only, so that address is the node's public
    # IPv6. Without it, node-ip stays IPv4-only and k3s/RKE2 refuse to start with
    # "cluster-cidr: [...] and node-ip: [...], must share the same IP version",
    # which is hard to trace back to this setting.
    precondition {
      condition = (
        try(trimspace(var.cluster_ipv6_cidr), "") == "" ||
        (
          var.nat_router == null &&
          alltrue([
            for _, control_plane_node in local.control_plane_nodes :
            !control_plane_node.disable_ipv6
          ]) &&
          alltrue([
            for _, agent_node in local.agent_nodes :
            !agent_node.disable_ipv6
          ])
        )
      )
      error_message = "cluster_ipv6_cidr/service_ipv6_cidr require effective public IPv6 on all control-plane and agent nodes, because Hetzner Cloud Networks are IPv4-only and the IPv6 half of node-ip must be the node's public address. nat_router is private-only and cannot be combined with IPv6 cluster CIDRs in this release."
    }

    precondition {
      condition = (
        try(trimspace(var.cluster_ipv6_cidr), "") == "" ||
        try(trimspace(var.cluster_ipv4_cidr), "") != "" ||
        local.multinetwork_overlay_enabled
      )
      error_message = "IPv6-only pod/service CIDRs are not supported on the standard private-network path in this release. Hetzner Cloud Networks are IPv4-only, so Cilium tunnel endpoints, cilium-health, and kubelet would move to public IPv6 without matching node-to-node firewall rules. Keep cluster_ipv4_cidr/service_ipv4_cidr set for dual-stack, or use the experimental public-overlay path."
    }

    precondition {
      condition = (
        try(trimspace(var.cluster_ipv6_cidr), "") == "" ||
        var.node_transport_mode != "tailscale"
      )
      error_message = "node_transport_mode=\"tailscale\" cannot be combined with cluster_ipv6_cidr/service_ipv6_cidr in this release. Tailscale transport currently keeps Kubernetes node IPs on Hetzner private IPv4 addresses, while IPv6 cluster CIDRs require IPv6-aware node-ip rendering and datapath validation."
    }

    # Static nodes know their public IPv6 address at plan time. Autoscaler-created
    # nodes do not in the standard private-network path. The experimental
    # public-overlay path performs runtime public node-ip detection, so keep that
    # explicitly opted-in lab path available.
    precondition {
      condition = (
        try(trimspace(var.cluster_ipv6_cidr), "") == "" ||
        local.multinetwork_overlay_enabled ||
        alltrue([
          for autoscaler_nodepool in var.autoscaler_nodepools :
          autoscaler_nodepool.max_nodes <= 0
        ])
      )
      error_message = "cluster_ipv6_cidr/service_ipv6_cidr with active autoscaler_nodepools currently requires multinetwork_mode=\"cilium_public_overlay\" so autoscaler nodes can derive a dual-stack node-ip at boot. For standard private-network dual-stack clusters, use static agent nodepools until autoscaler cloud-init supports runtime node-ip injection."
    }

    precondition {
      condition = (
        var.multinetwork_mode != "cilium_public_overlay" ||
        try(trimspace(var.cluster_ipv4_cidr), "") == "" ||
        contains(["ipv4", "dualstack"], var.multinetwork_transport_ip_family)
      )
      error_message = "multinetwork_mode=\"cilium_public_overlay\" must use IPv4 or dual-stack transport when cluster_ipv4_cidr/service_ipv4_cidr are enabled so node-ip includes the IPv4 cluster family."
    }

    precondition {
      condition = (
        var.multinetwork_mode != "cilium_public_overlay" ||
        try(trimspace(var.cluster_ipv6_cidr), "") == "" ||
        contains(["ipv6", "dualstack"], var.multinetwork_transport_ip_family)
      )
      error_message = "multinetwork_mode=\"cilium_public_overlay\" must use IPv6 or dual-stack transport when cluster_ipv6_cidr/service_ipv6_cidr are enabled so node-ip includes the IPv6 cluster family."
    }

    precondition {
      condition = (
        try(trimspace(var.cluster_ipv6_cidr), "") == "" ||
        local.cilium_routing_mode_effective != "native"
      )
      error_message = "cluster_ipv6_cidr/service_ipv6_cidr cannot be used with cilium_routing_mode=\"native\" in this release. Hetzner Cloud Networks are IPv4-only and the module does not configure native IPv6 pod CIDR routing; use the default tunnel mode."
    }

    # Moved from variable "node_transport_mode" validation near variables.tf:453.
    precondition {
      condition = (
        var.node_transport_mode != "tailscale" ||
        trimspace(var.tailscale_node_transport.magicdns_domain != null ? var.tailscale_node_transport.magicdns_domain : "") != ""
      )
      error_message = "node_transport_mode=\"tailscale\" requires tailscale_node_transport.magicdns_domain so the module can build deterministic Tailnet endpoints."
    }

    # Moved from variable "node_transport_mode" validation near variables.tf:461.
    precondition {
      condition = (
        var.node_transport_mode != "tailscale" ||
        var.tailscale_node_transport.auth.mode == "external" ||
        (
          var.tailscale_node_transport.auth.mode == "auth_key" &&
          (
            (
              var.tailscale_auth_key != null &&
              trimspace(var.tailscale_auth_key) != ""
            ) ||
            (
              var.tailscale_control_plane_auth_key != null &&
              trimspace(var.tailscale_control_plane_auth_key) != "" &&
              var.tailscale_agent_auth_key != null &&
              trimspace(var.tailscale_agent_auth_key) != ""
            )
          )
        ) ||
        (
          var.tailscale_node_transport.auth.mode == "oauth_client_secret" &&
          var.tailscale_oauth_client_secret != null &&
          trimspace(var.tailscale_oauth_client_secret) != ""
        )
      )
      error_message = "node_transport_mode=\"tailscale\" requires tailscale_auth_key or per-role Tailscale auth keys when auth.mode=\"auth_key\", tailscale_oauth_client_secret when auth.mode=\"oauth_client_secret\", or auth.mode=\"external\"."
    }

    # Moved from variable "node_transport_mode" validation near variables.tf:489.
    precondition {
      condition = (
        var.node_transport_mode != "tailscale" ||
        var.kubernetes_distribution == "k3s" ||
        (
          var.kubernetes_distribution == "rke2" &&
          var.cni_plugin == "cilium" &&
          var.tailscale_node_transport.enable_experimental_rke2 &&
          var.tailscale_node_transport.enable_experimental_cilium
        )
      )
      error_message = "Tailscale node transport is release-supported for k3s first. RKE2 requires cni_plugin=\"cilium\" plus tailscale_node_transport.enable_experimental_rke2=true and enable_experimental_cilium=true until live validation promotes it."
    }

    # Moved from variable "node_transport_mode" validation near variables.tf:503.
    precondition {
      condition = (
        var.node_transport_mode != "tailscale" ||
        var.cni_plugin == "flannel" ||
        (
          var.cni_plugin == "cilium" &&
          var.tailscale_node_transport.enable_experimental_cilium
        )
      )
      error_message = "Tailscale node transport supports cni_plugin=\"flannel\" first. Cilium requires tailscale_node_transport.enable_experimental_cilium=true until the Cilium/Tailscale datapath is live-proven. Calico is not supported yet."
    }

    # Moved from variable "node_transport_mode" validation near variables.tf:515.
    precondition {
      condition = (
        var.node_transport_mode != "tailscale" ||
        var.cni_plugin != "flannel" ||
        coalesce(var.flannel_backend, "vxlan") != "host-gw"
      )
      error_message = "Tailscale node transport cannot use flannel_backend=\"host-gw\" because Tailscale is not a shared L2 network. Use VXLAN or wireguard-native."
    }

    # Moved from variable "node_transport_mode" validation near variables.tf:524.
    precondition {
      condition = (
        var.node_transport_mode != "tailscale" ||
        length(local.validation_tailnet_ipv4_cidr_starts_inside) == 0 &&
        length(local.validation_tailnet_ipv6_cidr_starts_inside) == 0
      )
      error_message = "Tailscale node transport cannot use cluster, service, or Hetzner network CIDRs that start inside Tailscale's reserved 100.64.0.0/10 or fd7a:115c:a1e0::/48 ranges."
    }

    # Moved from variable "node_transport_mode" validation near variables.tf:533.
    precondition {
      condition = (
        var.node_transport_mode != "tailscale" ||
        var.firewall_kube_api_source == null ||
        (
          !contains(var.firewall_kube_api_source, "0.0.0.0/0") &&
          !contains(var.firewall_kube_api_source, "::/0")
        )
      )
      error_message = "node_transport_mode=\"tailscale\" must not leave the Kubernetes API open to the internet. Set firewall_kube_api_source=null to close public API access or restrict it to explicit CIDRs."
    }

    # Moved from variable "node_transport_mode" validation near variables.tf:545.
    precondition {
      condition = (
        var.node_transport_mode != "tailscale" ||
        var.firewall_ssh_source == null ||
        (
          !contains(var.firewall_ssh_source, "0.0.0.0/0") &&
          !contains(var.firewall_ssh_source, "::/0")
        )
      )
      error_message = "node_transport_mode=\"tailscale\" must not leave public SSH open to the internet. Set firewall_ssh_source=null for cloud-init/tailnet SSH paths or restrict it to explicit CIDRs for remote-exec bootstrap."
    }

    # Moved from variable "node_transport_mode" validation near variables.tf:557.
    precondition {
      condition = (
        var.node_transport_mode != "tailscale" ||
        !var.enable_control_plane_load_balancer ||
        !var.control_plane_load_balancer_enable_public_network
      )
      error_message = "node_transport_mode=\"tailscale\" supports the module-managed control-plane Load Balancer only with control_plane_load_balancer_enable_public_network=false. Keep the Kubernetes API on the Tailnet/private network or use an explicit external endpoint you secure outside kube-hetzner."
    }

    # Moved from variable "tailscale_node_transport" validation near variables.tf:671.
    precondition {
      condition = (
        var.tailscale_node_transport.kubernetes.kubeconfig_endpoint != "explicit" ||
        trimspace(var.kubeconfig_server_address) != ""
      )
      error_message = "tailscale_node_transport.kubernetes.kubeconfig_endpoint=\"explicit\" requires kubeconfig_server_address."
    }

    # Moved from variable "subnet_count" validation near variables.tf:765.
    precondition {
      # Host bits = 32 - prefix, must have enough bits to create subnet_count subnets
      condition     = can(cidrhost(var.network_ipv4_cidr, 0)) ? pow(2, 32 - tonumber(split("/", var.network_ipv4_cidr)[1])) >= var.subnet_count : true
      error_message = "The network CIDR is too small for the requested subnet amount. Reduce subnet_count or use a larger network."
    }

    # Moved from variable "subnet_count" validation near variables.tf:770.
    precondition {
      condition = var.subnet_count >= (
        (
          var.network_subnet_mode == "per_nodepool"
          ? length(var.control_plane_nodepools) + length(var.agent_nodepools)
          : 2
        ) + (var.nat_router == null ? 0 : 1)
      )
      error_message = "Subnet amount is too small for the selected network_subnet_mode and NAT router settings."
    }

    # Moved from variable "service_ipv4_cidr" validation near variables.tf:808.
    precondition {
      condition     = (trimspace(var.service_ipv4_cidr) == "") == (trimspace(var.cluster_ipv4_cidr) == "")
      error_message = "cluster_ipv4_cidr and service_ipv4_cidr must both be set for IPv4 networking, or both be empty for IPv6-only networking."
    }

    # Moved from variable "service_ipv4_cidr" validation near variables.tf:813.
    precondition {
      condition = (
        trimspace(var.service_ipv4_cidr) == "" ||
        trimspace(var.cluster_ipv4_cidr) == "" ||
        trimspace(var.service_ipv4_cidr) != trimspace(var.cluster_ipv4_cidr)
      )
      error_message = "cluster_ipv4_cidr and service_ipv4_cidr must not be identical."
    }

    # Moved from variable "cluster_ipv6_cidr" validation near variables.tf:836.
    precondition {
      condition = (
        (try(trimspace(var.cluster_ipv6_cidr), "") == "") ==
        (try(trimspace(var.service_ipv6_cidr), "") == "")
      )
      error_message = "cluster_ipv6_cidr and service_ipv6_cidr must be set together for dual-stack or IPv6-only networking."
    }

    # Moved from variable "cluster_ipv6_cidr" validation near variables.tf:844.
    precondition {
      condition     = try(trimspace(var.cluster_ipv6_cidr), "") == "" || var.cni_plugin == "cilium"
      error_message = "IPv6 and dual-stack pod/service CIDRs are currently supported only with cni_plugin = \"cilium\"."
    }

    # Moved from variable "cluster_ipv6_cidr" validation near variables.tf:849.
    precondition {
      condition = (
        try(trimspace(var.cluster_ipv6_cidr), "") == "" ||
        try(trimspace(var.service_ipv6_cidr), "") == "" ||
        trimspace(var.cluster_ipv6_cidr) != trimspace(var.service_ipv6_cidr)
      )
      error_message = "cluster_ipv6_cidr and service_ipv6_cidr must not be identical."
    }

    # Moved from variable "cluster_ipv6_cidr" validation near variables.tf:858.
    precondition {
      condition = (
        trimspace(var.cluster_ipv4_cidr) != "" ||
        try(trimspace(var.cluster_ipv6_cidr), "") != ""
      )
      error_message = "At least one pod/service IP family must be enabled. Keep IPv4 CIDRs set, or set both IPv6 CIDRs for IPv6-only mode."
    }

    # Moved from variable "cluster_dns_ipv4" validation near variables.tf:887.
    precondition {
      condition = (
        var.cluster_dns_ipv4 == null ||
        (
          provider::assert::ipv4(var.cluster_dns_ipv4) &&
          trimspace(var.service_ipv4_cidr) != ""
        )
      )
      error_message = "cluster_dns_ipv4 must be a valid IPv4 address and requires service_ipv4_cidr to be enabled."
    }

    # Moved from variable "kubernetes_api_port" validation near variables.tf:909.
    precondition {
      condition     = var.kubernetes_distribution != "rke2" || var.kubernetes_api_port == 6443
      error_message = "RKE2 currently requires kubernetes_api_port = 6443. RKE2 node registration uses supervisor port 9345, and RKE2 does not expose a supported https-listen-port equivalent for changing the Kubernetes API listener."
    }

    # Moved from variable "nat_router" validation near variables.tf:935.
    precondition {
      condition     = var.nat_router == null || var.enable_control_plane_load_balancer || var.node_transport_mode == "tailscale"
      error_message = "When nat_router is enabled, enable_control_plane_load_balancer must be set to true unless node_transport_mode=\"tailscale\" provides the API/kubeconfig path through the tailnet."
    }

    # Moved from variable "nat_router" validation near variables.tf:940.
    precondition {
      condition = (
        var.nat_router == null ||
        var.node_transport_mode != "tailscale" ||
        var.ingress_controller == "none" ||
        var.ingress_controller == "custom" ||
        var.enable_klipper_metal_lb
      )
      error_message = "nat_router with node_transport_mode=\"tailscale\" makes Terraform-managed nodes private-only. Use Klipper/MetalLB, ingress_controller=\"custom\"/\"none\", or an external load balancer instead of managed Hetzner ingress."
    }

    # Moved from variable "use_private_nat_router_bastion" validation near variables.tf:957.
    precondition {
      condition     = !var.use_private_nat_router_bastion || var.nat_router != null
      error_message = "use_private_nat_router_bastion requires nat_router to be configured."
    }

    # Moved from variable "nat_router_hcloud_token" validation near variables.tf:969.
    precondition {
      condition     = !local.validation_nat_router_is_redundant || var.nat_router_hcloud_token != ""
      error_message = "When nat_router redundancy is enabled (enable_redundancy = true or replicas > 1), nat_router_hcloud_token must be provided."
    }

    # Moved from variable "nat_router_subnet_index" validation near variables.tf:1004.
    precondition {
      condition     = var.nat_router_subnet_index >= 0 && (var.nat_router == null || var.nat_router_subnet_index < var.subnet_count)
      error_message = "NAT router subnet index must be zero or greater, and lower than subnet_count when nat_router is enabled."
    }

    # Moved from variable "nat_router_subnet_index" validation near variables.tf:1009.
    precondition {
      condition     = var.nat_router == null || !contains(local.validation_reserved_primary_network_subnet_indexes, var.nat_router_subnet_index)
      error_message = "nat_router_subnet_index must not collide with control-plane or agent subnet indexes."
    }

    # Moved from variable "nat_router_subnet_index" validation near variables.tf:1014.
    precondition {
      condition = (
        var.nat_router == null ||
        length(distinct(concat(
          local.validation_reserved_primary_network_subnet_indexes,
          [var.nat_router_subnet_index]
        ))) <= 50
      )
      error_message = "Hetzner Cloud Networks support at most 50 subnets. Disable NAT router subnet creation or reduce primary-network subnet allocations."
    }

    # Moved from variable "vswitch_subnet_index" validation near variables.tf:1031.
    precondition {
      condition     = var.vswitch_subnet_index >= 0 && (var.vswitch_id == null || var.vswitch_subnet_index < var.subnet_count)
      error_message = "vSwitch subnet index must be zero or greater, and lower than subnet_count when vswitch_id is set."
    }

    # Moved from variable "vswitch_subnet_index" validation near variables.tf:1036.
    precondition {
      condition     = var.vswitch_id == null || var.vswitch_subnet_index != var.nat_router_subnet_index || var.nat_router == null
      error_message = "vswitch_subnet_index must not equal nat_router_subnet_index when both vSwitch and nat_router are enabled."
    }

    # Moved from variable "vswitch_subnet_index" validation near variables.tf:1041.
    precondition {
      condition     = var.vswitch_id == null || !contains(local.validation_reserved_primary_network_subnet_indexes, var.vswitch_subnet_index)
      error_message = "vswitch_subnet_index must not collide with control-plane or agent subnet indexes."
    }

    # Moved from variable "vswitch_subnet_index" validation near variables.tf:1046.
    precondition {
      condition = (
        var.vswitch_id == null ||
        length(distinct(concat(
          local.validation_reserved_primary_network_subnet_indexes,
          var.nat_router == null ? [] : [var.nat_router_subnet_index],
          [var.vswitch_subnet_index]
        ))) <= 50
      )
      error_message = "Hetzner Cloud Networks support at most 50 subnets. Disable vSwitch subnet creation or reduce primary-network subnet allocations."
    }

    # Moved from variable "vswitch_id" validation near variables.tf:1069.
    precondition {
      condition     = var.vswitch_id == null || var.network_region == "eu-central"
      error_message = "Hetzner Cloud vSwitch coupling is supported only in network_region = \"eu-central\"."
    }

    # Moved from variable "expose_routes_to_vswitch" validation near variables.tf:1080.
    precondition {
      condition = (
        !var.expose_routes_to_vswitch ||
        var.vswitch_id == null ||
        var.existing_network == null
      )
      error_message = "expose_routes_to_vswitch can only be managed when kube-hetzner creates the primary Network. For existing_network, enable route exposure on that Network manually or set expose_routes_to_vswitch=false."
    }

    # Moved from variable "extra_robot_nodes" validation near variables.tf:1156.
    precondition {
      condition     = length(var.extra_robot_nodes) == 0 || var.vswitch_id != null
      error_message = "extra_robot_nodes requires vswitch_id so Robot nodes have a Cloud Network vSwitch subnet to join."
    }

    # Moved from variable "extra_robot_nodes" validation near variables.tf:1161.
    precondition {
      condition     = length(var.extra_robot_nodes) == 0 || var.kubernetes_distribution == "k3s"
      error_message = "extra_robot_nodes currently supports only kubernetes_distribution = \"k3s\"."
    }

    precondition {
      condition = (
        try(trimspace(var.cluster_ipv6_cidr), "") == "" ||
        length(var.extra_robot_nodes) == 0
      )
      error_message = "extra_robot_nodes cannot be combined with cluster_ipv6_cidr/service_ipv6_cidr in this release because Robot nodes currently render an IPv4-only node-ip from private_ipv4."
    }

    # Moved from variable "load_balancer_location" validation near variables.tf:1182.
    precondition {
      condition     = contains(flatten(values(local.validation_locations_by_region)), var.load_balancer_location)
      error_message = "load_balancer_location must be one of the supported Hetzner Cloud locations: fsn1, hel1, nbg1, ash, hil, sin."
    }

    # Moved from variable "load_balancer_health_check_timeout" validation near variables.tf:1241.
    precondition {
      condition = (
        can(regex("^[0-9]+s$", var.load_balancer_health_check_timeout)) &&
        can(regex("^[0-9]+s$", var.load_balancer_health_check_interval)) &&
        tonumber(trimsuffix(var.load_balancer_health_check_timeout, "s")) >= 1 &&
        tonumber(trimsuffix(var.load_balancer_health_check_timeout, "s")) <= tonumber(trimsuffix(var.load_balancer_health_check_interval, "s"))
      )
      error_message = "load_balancer_health_check_timeout must be a duration in seconds, at least 1s, and not greater than load_balancer_health_check_interval."
    }

    # Moved from variable "exclude_agents_from_external_load_balancers" validation near variables.tf:1274.
    precondition {
      condition = (
        !var.exclude_agents_from_external_load_balancers ||
        var.allow_scheduling_on_control_plane ||
        local.validation_is_single_node_cluster
      )
      error_message = "exclude_agents_from_external_load_balancers=true with allow_scheduling_on_control_plane=false leaves no eligible targets for CCM-managed LoadBalancer services unless this is a single-node cluster."
    }

    # Moved from variable "control_plane_nodepools" validation near variables.tf:1414.
    precondition {
      condition = (
        var.network_subnet_mode != "per_nodepool" ||
        length(var.control_plane_nodepools) + length(var.agent_nodepools) <= 50
      )
      error_message = "network_subnet_mode = \"per_nodepool\" creates one subnet per control-plane and agent nodepool, but Hetzner Cloud Networks support at most 50 subnets."
    }

    # Moved from variable "control_plane_nodepools" validation near variables.tf:1481.
    precondition {
      condition = (
        var.control_plane_endpoint != null ||
        !var.enable_control_plane_load_balancer ||
        !var.control_plane_load_balancer_enable_public_network ||
        alltrue([
          for control_plane_nodepool in var.control_plane_nodepools :
          control_plane_nodepool.join_endpoint_type != "public" &&
          alltrue([
            for _, control_plane_node in coalesce(control_plane_nodepool.nodes, {}) :
            control_plane_node.join_endpoint_type != "public"
          ])
        ])
      )
      error_message = "control_plane_nodepools join_endpoint_type=\"public\" with the module-managed control-plane load balancer requires control_plane_endpoint. Hetzner Cloud nodes are not assumed to hairpin through the load balancer public IP."
    }

    # Moved from variable "control_plane_nodepools" validation near variables.tf:1498.
    # Keep this on effective rendered nodes: nat_router and per-node overrides can
    # disable public interfaces even when declared nodepool defaults still look public.
    precondition {
      condition = (
        var.control_plane_endpoint != null ||
        (var.enable_control_plane_load_balancer && var.control_plane_load_balancer_enable_public_network) ||
        !local.public_join_endpoint_enabled ||
        alltrue([
          for _, control_plane_node in local.control_plane_nodes :
          !control_plane_node.disable_ipv4 || !control_plane_node.disable_ipv6
        ])
      )
      error_message = "A public Kubernetes join endpoint without control_plane_endpoint or a public control-plane load balancer requires effective public IPv4 or IPv6 on every control-plane node. Private-only NAT router topologies must keep join_endpoint_type=\"private\" or set an explicit reachable control_plane_endpoint."
    }

    # Moved from variable "control_plane_nodepools" validation near variables.tf:1561.
    precondition {
      condition = (
        var.node_transport_mode != "tailscale" ||
        var.tailscale_node_transport.bootstrap_mode == "external" ||
        alltrue(flatten([
          for control_plane_nodepool in var.control_plane_nodepools : concat(
            [
              for _ in range(max(0, floor(coalesce(control_plane_nodepool.count, 0)))) :
              var.nat_router != null || control_plane_nodepool.enable_public_ipv4 || control_plane_nodepool.enable_public_ipv6
            ],
            [
              for _, control_plane_node in coalesce(control_plane_nodepool.nodes, {}) :
              var.nat_router != null ||
              coalesce(control_plane_node.enable_public_ipv4, control_plane_nodepool.enable_public_ipv4) ||
              coalesce(control_plane_node.enable_public_ipv6, control_plane_nodepool.enable_public_ipv6)
            ]
          )
        ]))
      )
      error_message = "Managed Tailscale bootstrap requires every control-plane node to have internet egress via public IPv4, public IPv6, or nat_router. Use tailscale_node_transport.bootstrap_mode=\"external\" only when your own bootstrap handles this."
    }

    precondition {
      condition = (
        var.node_transport_mode != "tailscale" ||
        (
          local.validation_static_agent_network_scopes_are_explicit &&
          local.validation_autoscaler_network_scopes_are_explicit
        )
      )
      error_message = "node_transport_mode=\"tailscale\" requires network_scope=\"primary\" or network_scope=\"external\" on every active agent_nodepools entry, every explicit agent node, and every active autoscaler_nodepools entry. This keeps primary/external Network intent known during terraform plan even when network_id comes from a same-root resource."
    }

    precondition {
      condition = (
        var.node_transport_mode != "tailscale" ||
        alltrue(flatten([
          for agent_nodepool in var.agent_nodepools : concat(
            [
              for _ in range(max(0, floor(coalesce(agent_nodepool.count, 0)))) :
              agent_nodepool.network_scope != "external" ||
              agent_nodepool.network_id != null
            ],
            [
              for _, agent_node in coalesce(agent_nodepool.nodes, {}) :
              try(coalesce(agent_node.network_scope, agent_nodepool.network_scope), null) != "external" ||
              try(coalesce(agent_node.network_id, agent_nodepool.network_id), null) != null
            ]
          )
        ])) &&
        alltrue([
          for autoscaler_nodepool in var.autoscaler_nodepools :
          autoscaler_nodepool.max_nodes <= 0 ||
          autoscaler_nodepool.network_scope != "external" ||
          autoscaler_nodepool.network_id != null
        ])
      )
      error_message = "node_transport_mode=\"tailscale\" with network_scope=\"external\" requires network_id to be set. Use network_scope=\"primary\" for the primary kube-hetzner Network."
    }

    # Moved from variable "agent_nodepools" validation near variables.tf:1823.
    precondition {
      condition = (
        var.node_transport_mode != "tailscale" ||
        var.tailscale_node_transport.routing.advertise_node_private_routes ||
        local.validation_static_agents_all_primary_by_scope
      )
      error_message = "tailscale_node_transport.routing.advertise_node_private_routes can be false only when all static agent nodepools stay on the primary Hetzner Network. External agent network_id values need approved node-private routes for cross-network Kubernetes traffic."
    }

    # Moved from variable "agent_nodepools" validation near variables.tf:1844.
    precondition {
      condition = (
        var.node_transport_mode != "tailscale" ||
        var.ingress_controller == "none" ||
        var.ingress_controller == "custom" ||
        var.enable_klipper_metal_lb ||
        var.load_balancer_enable_public_network ||
        local.validation_static_agents_all_primary_by_scope
      )
      error_message = "Tailscale node transport does not make Hetzner private Load Balancers span external static agent Networks. With external agent network_id values, managed Hetzner ingress needs public Load Balancers and public node targets; otherwise use Klipper/MetalLB, ingress_controller=\"custom\"/\"none\", or an external load balancer."
    }

    # Moved from variable "agent_nodepools" validation near variables.tf:1868.
    precondition {
      condition = 1 + length(distinct(concat(
        var.extra_network_ids,
        (var.multinetwork_mode == "cilium_public_overlay" || var.node_transport_mode == "tailscale") ? [] : flatten([
          for agent_nodepool in var.agent_nodepools : concat(
            (agent_nodepool.network_scope == "primary" ? 0 : coalesce(agent_nodepool.network_id, 0)) == 0 ? [] : [coalesce(agent_nodepool.network_id, 0)],
            [
              for _, agent_node in coalesce(agent_nodepool.nodes, {}) :
              coalesce(agent_node.network_id, agent_nodepool.network_id, 0)
              if(try(coalesce(agent_node.network_scope, agent_nodepool.network_scope), null) == "primary" ? 0 : coalesce(agent_node.network_id, agent_nodepool.network_id, 0)) != 0
            ]
          )
        ])
      ))) <= 3
      error_message = "Control planes can attach to at most 3 Networks. Reduce extra_network_ids or use multinetwork_mode=\"cilium_public_overlay\" or node_transport_mode=\"tailscale\" so control planes do not fan out to every external agent Network."
    }

    # Moved from variable "agent_nodepools" validation near variables.tf:1885.
    precondition {
      condition = (
        length(distinct(concat(
          [0],
          flatten([
            for agent_nodepool in var.agent_nodepools : concat(
              [agent_nodepool.network_scope == "primary" ? 0 : coalesce(agent_nodepool.network_id, 0)],
              [
                for _, agent_node in coalesce(agent_nodepool.nodes, {}) :
                try(coalesce(agent_node.network_scope, agent_nodepool.network_scope), null) == "primary" ? 0 : coalesce(agent_node.network_id, agent_nodepool.network_id, 0)
              ]
            )
          ])
        ))) <= 1 ||
        var.control_plane_endpoint != null ||
        var.multinetwork_mode == "cilium_public_overlay" ||
        var.node_transport_mode == "tailscale"
      )
      error_message = "When using multiple primary private networks, set control_plane_endpoint, enable multinetwork_mode=\"cilium_public_overlay\", or use node_transport_mode=\"tailscale\". The module-managed Hetzner control-plane load balancer is not treated as a cross-network public join endpoint."
    }

    # Moved from variable "agent_nodepools" validation near variables.tf:1918.
    precondition {
      condition = (
        var.control_plane_endpoint != null ||
        !var.enable_control_plane_load_balancer ||
        !var.control_plane_load_balancer_enable_public_network ||
        alltrue([
          for agent_nodepool in var.agent_nodepools :
          agent_nodepool.join_endpoint_type != "public" &&
          alltrue([
            for _, agent_node in coalesce(agent_nodepool.nodes, {}) :
            agent_node.join_endpoint_type != "public"
          ])
        ])
      )
      error_message = "agent_nodepools join_endpoint_type=\"public\" with the module-managed control-plane load balancer requires control_plane_endpoint. Hetzner Cloud nodes are not assumed to hairpin through the load balancer public IP."
    }

    # Moved from variable "agent_nodepools" validation near variables.tf:1935.
    precondition {
      condition = (
        var.node_transport_mode != "tailscale" ||
        var.nat_router == null ||
        local.validation_static_agents_all_primary_by_scope
      )
      error_message = "node_transport_mode=\"tailscale\" can combine with nat_router only when all static agent nodes are on the primary Hetzner Network. The module NAT router does not provide egress for external Hetzner Networks."
    }

    # Moved from variable "agent_nodepools" validation near variables.tf:1970.
    precondition {
      condition = (
        var.node_transport_mode != "tailscale" ||
        var.tailscale_node_transport.bootstrap_mode == "external" ||
        alltrue(flatten([
          for agent_nodepool in var.agent_nodepools : concat(
            [
              for _ in range(max(0, floor(coalesce(agent_nodepool.count, 0)))) :
              (
                agent_nodepool.network_scope == "primary" &&
                var.nat_router != null
              ) || agent_nodepool.enable_public_ipv4 || agent_nodepool.enable_public_ipv6
            ],
            [
              for _, agent_node in coalesce(agent_nodepool.nodes, {}) :
              (
                try(coalesce(agent_node.network_scope, agent_nodepool.network_scope), null) == "primary" &&
                var.nat_router != null
              ) ||
              coalesce(agent_node.enable_public_ipv4, agent_nodepool.enable_public_ipv4) ||
              coalesce(agent_node.enable_public_ipv6, agent_nodepool.enable_public_ipv6)
            ]
          )
        ]))
      )
      error_message = "Managed Tailscale bootstrap requires every static agent node to have internet egress via public IPv4, public IPv6, or a nat_router on the primary Hetzner Network. External-network nodes need their own public egress unless tailscale_node_transport.bootstrap_mode=\"external\" handles bootstrap outside the module."
    }

    # Moved from variable "cluster_autoscaler_metrics_firewall_source" validation near variables.tf:2245.
    precondition {
      condition = alltrue([
        for source in var.cluster_autoscaler_metrics_firewall_source :
        source == var.myipv4_ref || can(cidrhost(source, 0))
      ])
      error_message = "cluster_autoscaler_metrics_firewall_source entries must be CIDR blocks or the myipv4_ref placeholder."
    }

    # Moved from variable "autoscaler_nodepools" validation near variables.tf:2290.
    precondition {
      condition = (
        var.node_transport_mode != "tailscale" ||
        length(var.autoscaler_nodepools) == 0 ||
        var.tailscale_node_transport.bootstrap_mode == "cloud_init"
      )
      error_message = "Tailscale node transport with autoscaler_nodepools requires tailscale_node_transport.bootstrap_mode=\"cloud_init\" because autoscaler-created nodes cannot be configured by Terraform remote-exec before joining."
    }

    # Moved from variable "autoscaler_nodepools" validation near variables.tf:2299.
    precondition {
      condition = (
        var.node_transport_mode != "tailscale" ||
        var.tailscale_node_transport.auth.mode != "auth_key" ||
        length(var.autoscaler_nodepools) == 0 ||
        (
          var.tailscale_autoscaler_auth_key != null &&
          trimspace(var.tailscale_autoscaler_auth_key) != ""
        ) ||
        (
          var.tailscale_auth_key != null &&
          trimspace(var.tailscale_auth_key) != ""
        )
      )
      error_message = "Tailscale node transport with autoscaler_nodepools and auth.mode=\"auth_key\" requires tailscale_autoscaler_auth_key or a shared tailscale_auth_key. Prefer an ephemeral, reusable, pre-approved autoscaler key."
    }

    # Moved from variable "autoscaler_nodepools" validation near variables.tf:2400.
    precondition {
      condition = (
        var.node_transport_mode != "tailscale" ||
        var.tailscale_node_transport.routing.advertise_node_private_routes ||
        local.validation_autoscalers_all_primary_by_scope
      )
      error_message = "tailscale_node_transport.routing.advertise_node_private_routes can be false only when all autoscaler nodepools stay on the primary Hetzner Network. External autoscaler network_id values need approved node-private routes for cross-network Kubernetes traffic."
    }

    # Moved from variable "autoscaler_nodepools" validation near variables.tf:2413.
    precondition {
      condition = (
        var.node_transport_mode != "tailscale" ||
        var.ingress_controller == "none" ||
        var.ingress_controller == "custom" ||
        var.enable_klipper_metal_lb ||
        var.load_balancer_enable_public_network ||
        local.validation_autoscalers_all_primary_by_scope
      )
      error_message = "Tailscale node transport does not make Hetzner private Load Balancers span external autoscaler Networks. With external autoscaler network_id values, managed Hetzner ingress needs public Load Balancers and public node targets; otherwise use Klipper/MetalLB, ingress_controller=\"custom\"/\"none\", or an external load balancer."
    }

    # Moved from variable "autoscaler_nodepools" validation near variables.tf:2448.
    precondition {
      condition = (
        var.control_plane_endpoint != null ||
        !var.enable_control_plane_load_balancer ||
        !var.control_plane_load_balancer_enable_public_network ||
        alltrue([
          for autoscaler_nodepool in var.autoscaler_nodepools :
          autoscaler_nodepool.join_endpoint_type != "public"
        ])
      )
      error_message = "autoscaler_nodepools join_endpoint_type=\"public\" with the module-managed control-plane load balancer requires control_plane_endpoint. Hetzner Cloud nodes are not assumed to hairpin through the load balancer public IP."
    }

    # Moved from variable "autoscaler_nodepools" validation near variables.tf:2461.
    precondition {
      condition = (
        length(var.autoscaler_nodepools) == 0 ||
        var.multinetwork_mode == "cilium_public_overlay" ||
        var.node_transport_mode == "tailscale" ||
        length(distinct(concat(
          [0],
          [for autoscaler_nodepool in var.autoscaler_nodepools : autoscaler_nodepool.network_scope == "primary" ? 0 : coalesce(autoscaler_nodepool.network_id, 0)],
          flatten([
            for agent_nodepool in var.agent_nodepools : concat(
              [agent_nodepool.network_scope == "primary" ? 0 : coalesce(agent_nodepool.network_id, 0)],
              [
                for _, agent_node in coalesce(agent_nodepool.nodes, {}) :
                try(coalesce(agent_node.network_scope, agent_nodepool.network_scope), null) == "primary" ? 0 : coalesce(agent_node.network_id, agent_nodepool.network_id, 0)
              ]
            )
          ])
        ))) <= 1
      )
      error_message = "Cluster autoscaler across multiple Hetzner Networks requires multinetwork_mode=\"cilium_public_overlay\" or node_transport_mode=\"tailscale\" so autoscaled nodes have a cross-network join path."
    }

    # Moved from variable "autoscaler_nodepools" validation near variables.tf:2483.
    precondition {
      condition = (
        var.node_transport_mode != "tailscale" ||
        var.nat_router == null ||
        local.validation_autoscalers_all_primary_by_scope
      )
      error_message = "node_transport_mode=\"tailscale\" can combine with nat_router only when all autoscaler nodepools are on the primary Hetzner Network. The module NAT router does not provide egress for external Hetzner Networks."
    }

    # Moved from variable "autoscaler_enable_public_ipv6" validation near variables.tf:2507.
    precondition {
      condition     = var.autoscaler_enable_public_ipv4 || var.autoscaler_enable_public_ipv6 || var.nat_router != null || var.optional_bastion_host != null || var.control_plane_endpoint != null || var.enable_control_plane_load_balancer
      error_message = "Disabling both public IPv4 and IPv6 on autoscaler nodes requires a configured private access/join path such as nat_router, optional_bastion_host, control_plane_endpoint, or enable_control_plane_load_balancer."
    }

    # Moved from variable "autoscaler_enable_public_ipv6" validation near variables.tf:2512.
    precondition {
      condition = (
        var.node_transport_mode != "tailscale" ||
        var.tailscale_node_transport.bootstrap_mode == "external" ||
        length(var.autoscaler_nodepools) == 0 ||
        alltrue([
          for autoscaler_nodepool in var.autoscaler_nodepools :
          (
            autoscaler_nodepool.network_scope == "primary" &&
            var.nat_router != null
          ) ||
          var.autoscaler_enable_public_ipv4 ||
          var.autoscaler_enable_public_ipv6
        ])
      )
      error_message = "Managed Tailscale bootstrap requires autoscaler-created nodes to have internet egress via public IPv4, public IPv6, or a nat_router on the primary Hetzner Network. External-network autoscaler nodepools need public egress unless tailscale_node_transport.bootstrap_mode=\"external\" handles bootstrap outside the module."
    }

    # Moved from variable "ingress_max_replica_count" validation near variables.tf:2631.
    precondition {
      condition     = var.ingress_replica_count == 0 || var.ingress_max_replica_count >= var.ingress_replica_count
      error_message = "ingress_max_replica_count must be greater than or equal to ingress_replica_count when ingress_replica_count is explicit."
    }

    # Moved from variable "traefik_provider_kubernetes_gateway_enabled" validation near variables.tf:2666.
    precondition {
      condition     = !var.traefik_provider_kubernetes_gateway_enabled || var.ingress_controller == "traefik"
      error_message = "traefik_provider_kubernetes_gateway_enabled requires ingress_controller = \"traefik\"."
    }

    # Moved from variable "traefik_provider_kubernetes_gateway_enabled" validation near variables.tf:2671.
    precondition {
      condition     = !(var.traefik_provider_kubernetes_gateway_enabled && var.cilium_gateway_api_enabled)
      error_message = "Choose either traefik_provider_kubernetes_gateway_enabled or cilium_gateway_api_enabled, not both. They install separate Gateway API controllers."
    }

    # Moved from variable "k3s_channel" validation near variables.tf:2863.
    precondition {
      condition = (
        var.k3s_version != "" ||
        var.k3s_bootstrap_version != "" ||
        contains(["stable", "latest", "testing", "v1.33", "v1.36", "v1.37"], var.k3s_channel)
      )
      error_message = "When k3s_version is empty and k3s_bootstrap_version is empty, k3s_channel must be stable, latest, testing, v1.33, v1.36, or v1.37. Supported channels bootstrap from the module-reviewed release; use k3s_bootstrap_version to keep channel upgrades with a custom bootstrap tag, or k3s_version for an exact release."
    }

    precondition {
      condition     = !(var.k3s_version != "" && var.k3s_bootstrap_version != "")
      error_message = "k3s_bootstrap_version cannot be set together with k3s_version. Use k3s_version to pin both bootstrap and System Upgrade Controller, or leave k3s_version empty and combine k3s_channel with k3s_bootstrap_version."
    }

    precondition {
      condition = (
        var.k3s_bootstrap_version == "" ||
        !can(regex("^v[0-9]+\\.[0-9]+$", var.k3s_channel)) ||
        startswith(var.k3s_bootstrap_version, "${var.k3s_channel}.")
      )
      error_message = "When k3s_channel is an explicit minor channel (like v1.36), k3s_bootstrap_version must match that same minor version so nodes do not bootstrap on one minor line while System Upgrade Controller tracks another."
    }

    # Moved from variable "rke2_channel" validation near variables.tf:2888.
    precondition {
      condition = (
        var.rke2_version != "" ||
        var.rke2_bootstrap_version != "" ||
        contains(["stable", "latest", "testing", "v1.36", "v1.37"], var.rke2_channel)
      )
      error_message = "When rke2_version is empty and rke2_bootstrap_version is empty, rke2_channel must be stable, latest, testing, v1.36, or v1.37. Supported channels bootstrap from the module-reviewed release; use rke2_bootstrap_version (with rke2_version = \"\") to keep channel upgrades with a custom bootstrap tag, or rke2_version for an exact release."
    }

    precondition {
      condition     = !(var.rke2_version != "" && var.rke2_bootstrap_version != "")
      error_message = "rke2_bootstrap_version cannot be set together with rke2_version. Remember rke2_version defaults to \"v1.32.5+rke2r1\", so set rke2_version = \"\" when combining rke2_channel with rke2_bootstrap_version."
    }

    precondition {
      condition = (
        var.rke2_bootstrap_version == "" ||
        !can(regex("^v[0-9]+\\.[0-9]+$", var.rke2_channel)) ||
        startswith(var.rke2_bootstrap_version, "${var.rke2_channel}.")
      )
      error_message = "When rke2_channel is an explicit minor channel (like v1.36), rke2_bootstrap_version must match that same minor version so nodes do not bootstrap on one minor line while System Upgrade Controller tracks another."
    }

    precondition {
      condition = (
        local.kubernetes_distribution != "rke2" ||
        length(local.rke2_reviewed_sha256) == 0 ||
        alltrue([
          for architecture in local.required_kubernetes_artifact_architectures :
          try(length(local.rke2_reviewed_sha256[architecture]) == 64, false)
        ])
      )
      error_message = "The reviewed RKE2 release selected for initial bootstrap does not publish artifacts for every active node architecture. Choose stable/latest, use only supported architectures, or set a custom exact rke2_version or rke2_bootstrap_version whose official release publishes the required assets. Dormant autoscaler pools with max_nodes = 0 do not require an artifact."
    }

    # Moved from variable "system_upgrade_schedule_window" validation near variables.tf:2967.
    precondition {
      condition = var.system_upgrade_schedule_window == null ? true : (
        try(provider::semvers::compare(trimprefix(var.system_upgrade_controller_version, "v"), "0.15.0"), -1) >= 0
      )
      error_message = "system_upgrade_schedule_window requires system_upgrade_controller_version v0.15.0 or newer."
    }

    # Moved from variable "extra_firewall_rules" validation near variables.tf:2986.
    precondition {
      condition = alltrue([
        for rule in var.extra_firewall_rules :
        contains(["in", "out"], lookup(rule, "direction", "")) &&
        contains(["tcp", "udp", "icmp", "esp", "gre"], lookup(rule, "protocol", "")) &&
        (
          !contains(["tcp", "udp"], lookup(rule, "protocol", "")) ||
          can(regex("^([0-9]+|[0-9]+-[0-9]+)$", tostring(lookup(rule, "port", ""))))
        ) &&
        alltrue([
          for source in lookup(rule, "source_ips", []) :
          source == var.myipv4_ref || can(cidrhost(source, 0))
        ]) &&
        alltrue([
          for destination in lookup(rule, "destination_ips", []) :
          destination == var.myipv4_ref || can(cidrhost(destination, 0))
        ])
      ])
      error_message = "extra_firewall_rules entries must use direction in/out, protocol tcp/udp/icmp/esp/gre, valid tcp/udp ports, and CIDR/myipv4 source/destination IPs."
    }

    # Moved from variable "firewall_kube_api_source" validation near variables.tf:3013.
    precondition {
      condition = var.firewall_kube_api_source == null || alltrue([
        for source in var.firewall_kube_api_source :
        source == var.myipv4_ref || can(cidrhost(source, 0))
      ])
      error_message = "firewall_kube_api_source must be null or a list of CIDR blocks/myipv4_ref placeholders."
    }

    # Moved from variable "firewall_ssh_source" validation near variables.tf:3027.
    precondition {
      condition = var.firewall_ssh_source == null || alltrue([
        for source in var.firewall_ssh_source :
        source == var.myipv4_ref || can(cidrhost(source, 0))
      ])
      error_message = "firewall_ssh_source must be null or a list of CIDR blocks/myipv4_ref placeholders."
    }

    # Moved from variable "enable_placement_groups" validation near variables.tf:3086.
    precondition {
      condition = !var.enable_placement_groups || alltrue([
        for group_key in distinct(local.validation_control_plane_placement_group_keys) :
        length([
          for existing_group_key in local.validation_control_plane_placement_group_keys :
          existing_group_key if existing_group_key == group_key
        ]) <= 10
      ])
      error_message = "Each control-plane Hetzner spread placement group can contain at most 10 servers. Split nodepools across placement_group or placement_group_index values, or disable placement groups."
    }

    # Moved from variable "enable_placement_groups" validation near variables.tf:3097.
    precondition {
      condition = !var.enable_placement_groups || alltrue([
        for group_key in distinct(local.validation_agent_placement_group_keys) :
        length([
          for existing_group_key in local.validation_agent_placement_group_keys :
          existing_group_key if existing_group_key == group_key
        ]) <= 10
      ])
      error_message = "Each agent Hetzner spread placement group can contain at most 10 servers. Split nodepools across placement_group or placement_group_index values, or disable placement groups."
    }

    # Moved from variable "enable_placement_groups" validation near variables.tf:3108.
    precondition {
      condition     = (!var.enable_placement_groups && !try(var.nat_router.enable_placement_group, false)) || local.validation_module_created_placement_group_count <= 50
      error_message = "Hetzner projects support at most 50 placement groups. Reduce static nodepool count, split across projects, use autoscaler nodepools for burst capacity, or set enable_placement_groups=false if you accept no placement-group spread for this cluster."
    }

    # Moved from variable "enable_kube_proxy" validation near variables.tf:3119.
    precondition {
      condition     = var.enable_kube_proxy || var.cni_plugin == "cilium"
      error_message = "Disabling kube-proxy requires cni_plugin = \"cilium\" in this module."
    }

    # Moved from variable "cilium_egress_gateway_enabled" validation near variables.tf:3147.
    precondition {
      condition     = !var.cilium_egress_gateway_enabled || (var.cni_plugin == "cilium" && !var.enable_kube_proxy)
      error_message = "cilium_egress_gateway_enabled requires cni_plugin = \"cilium\" and enable_kube_proxy = false because Cilium Egress Gateway requires kube-proxy replacement."
    }

    # Moved from variable "cilium_egress_gateway_ha_enabled" validation near variables.tf:3158.
    precondition {
      condition     = !var.cilium_egress_gateway_ha_enabled || var.cilium_egress_gateway_enabled
      error_message = "cilium_egress_gateway_ha_enabled requires cilium_egress_gateway_enabled = true."
    }

    # Moved from variable "cilium_gateway_api_enabled" validation near variables.tf:3169.
    precondition {
      condition     = !var.cilium_gateway_api_enabled || (var.cni_plugin == "cilium" && !var.enable_kube_proxy)
      error_message = "cilium_gateway_api_enabled requires cni_plugin = \"cilium\" and enable_kube_proxy = false because Cilium Gateway API requires kube-proxy replacement."
    }

    # Moved from variable "cilium_gateway_api_enabled" validation near variables.tf:3174.
    precondition {
      condition     = !var.cilium_gateway_api_enabled || try(provider::semvers::compare(trimprefix(var.cilium_version, "v"), "1.17.0"), -1) >= 0
      error_message = "cilium_gateway_api_enabled requires cilium_version to be an exact Cilium semver >= 1.17.0."
    }

    # Moved from variable "cilium_hubble_enabled" validation near variables.tf:3185.
    precondition {
      condition     = !var.cilium_hubble_enabled || var.cni_plugin == "cilium"
      error_message = "cilium_hubble_enabled requires cni_plugin = \"cilium\"."
    }

    # Moved from variable "cilium_hubble_metrics_enabled" validation near variables.tf:3196.
    precondition {
      condition     = length(var.cilium_hubble_metrics_enabled) == 0 || (var.cni_plugin == "cilium" && var.cilium_hubble_enabled)
      error_message = "cilium_hubble_metrics_enabled requires cni_plugin = \"cilium\" and cilium_hubble_enabled = true."
    }

    # Moved from variable "cilium_ipv4_native_routing_cidr" validation near variables.tf:3219.
    precondition {
      condition = (
        var.cilium_ipv4_native_routing_cidr == null ||
        trimspace(var.cilium_ipv4_native_routing_cidr) == "" ||
        (var.cni_plugin == "cilium" && var.cilium_routing_mode == "native")
      )
      error_message = "cilium_ipv4_native_routing_cidr is only used with cni_plugin = \"cilium\" and cilium_routing_mode = \"native\"."
    }

    # Moved from variable "enable_rancher" validation near variables.tf:3430.
    precondition {
      condition     = !var.enable_rancher || trimspace(var.rancher_hostname) != "" || trimspace(var.load_balancer_hostname) != ""
      error_message = "enable_rancher requires rancher_hostname or load_balancer_hostname to be set."
    }

    # Moved from variable "reuse_control_plane_load_balancer" validation near variables.tf:3557.
    precondition {
      condition     = !var.reuse_control_plane_load_balancer || var.enable_control_plane_load_balancer
      error_message = "reuse_control_plane_load_balancer requires enable_control_plane_load_balancer = true."
    }

    # Moved from variable "flannel_backend" validation near variables.tf:3698.
    precondition {
      condition     = var.flannel_backend == null || (var.kubernetes_distribution == "k3s" && var.cni_plugin == "flannel")
      error_message = "flannel_backend applies only when kubernetes_distribution = \"k3s\" and cni_plugin = \"flannel\"."
    }

    # Moved from variable "embedded_registry_mirror" validation near variables.tf:3778.
    precondition {
      condition = (
        !var.embedded_registry_mirror.enabled ||
        var.node_transport_mode != "tailscale" ||
        var.tailscale_node_transport.routing.advertise_node_private_routes ||
        (
          local.validation_static_agents_all_primary_by_scope &&
          local.validation_autoscalers_all_primary_by_scope
        )
      )
      error_message = "embedded_registry_mirror with Tailscale multinetwork nodepools requires tailscale_node_transport.routing.advertise_node_private_routes = true so registry peer traffic can cross Hetzner Network islands."
    }
    precondition {
      condition     = !contains(var.ssh_additional_ports, var.ssh_port)
      error_message = "ssh_additional_ports must not include ssh_port (it is already allowed as the primary SSH port)."
    }

    precondition {
      condition     = var.longhorn_data_engine == "v1" || var.enable_longhorn
      error_message = "longhorn_data_engine = \"v2\" or \"both\" requires enable_longhorn = true."
    }

    precondition {
      condition = (
        !local.longhorn_v2_enabled ||
        local.longhorn_version == "*" ||
        try(provider::semvers::compare(trimprefix(local.longhorn_version, "v"), "1.12.2"), -1) >= 0
      )
      error_message = "Longhorn V2 data engine requires longhorn_version >= v1.12.2 (or \"latest\" / \"*\") for SPDK stability and dataEngine* Helm settings."
    }

    precondition {
      condition = (
        !var.enable_longhorn ||
        local.longhorn_version == "*" ||
        try(provider::semvers::compare(trimprefix(local.longhorn_version, "v"), "1.13.0"), -1) < 0 ||
        try(tonumber(regex("^v?1\\.([0-9]+)\\.", local.kubernetes_distribution == "rke2" ? local.rke2_initial_version : local.k3s_initial_version)[0]) >= 34, true)
      )
      error_message = "Longhorn chart >= v1.13.0 requires Kubernetes >= v1.34. Set k3s_channel/k3s_version or rke2_channel/rke2_version to >= v1.34, or use longhorn_version = \"v1.12.2\"."
    }

    precondition {
      condition = (
        !local.longhorn_v2_enabled ||
        (
          length([for n in values(local.control_plane_nodes) : n if !n.disable_longhorn_v2]) +
          length([for n in values(local.agent_nodes) : n if !n.disable_longhorn_v2]) +
          length([for np in var.autoscaler_nodepools : np if !np.disable_longhorn_v2 && np.max_nodes > 0])
        ) > 0
      )
      error_message = "longhorn_data_engine = \"v2\" or \"both\" requires at least one node or active autoscaler pool without disable_longhorn_v2 = true."
    }

    precondition {
      condition = (
        !local.longhorn_v2_enabled ||
        alltrue(concat(
          [
            for n in values(local.control_plane_nodes) :
            try(local.hcloud_server_type_memory_mi_by_name[n.server_type] >= (var.longhorn_v2_hugepages_2mi * 2) + 2048, true) &&
            try(local.hcloud_server_type_cores_by_name[n.server_type] >= 2, true)
            if !n.disable_longhorn_v2
          ],
          [
            for n in values(local.agent_nodes) :
            try(local.hcloud_server_type_memory_mi_by_name[n.server_type] >= (var.longhorn_v2_hugepages_2mi * 2) + 2048, true) &&
            try(local.hcloud_server_type_cores_by_name[n.server_type] >= 2, true)
            if !n.disable_longhorn_v2
          ],
          [
            for np in var.autoscaler_nodepools :
            try(local.hcloud_server_type_memory_mi_by_name[np.server_type] >= (var.longhorn_v2_hugepages_2mi * 2) + 2048, true) &&
            try(local.hcloud_server_type_cores_by_name[np.server_type] >= 2, true)
            if !np.disable_longhorn_v2 && np.max_nodes > 0
          ],
        ))
      )
      error_message = "Every Longhorn V2-enabled node requires at least 2 vCPUs and RAM >= (longhorn_v2_hugepages_2mi * 2 MiB) + 2048 MiB. Use a larger server_type, lower longhorn_v2_hugepages_2mi, or set disable_longhorn_v2 = true on non-storage nodepools."
    }

    precondition {
      condition = alltrue([
        for slot_key, vol in var.persistent_volumes :
        length(coalesce(vol.name != null ? trimspace(vol.name) : null, "${var.cluster_name}-pv-${slot_key}")) <= 64
      ])
      error_message = "Every persistent_volumes volume name (explicit name or default '<cluster_name>-pv-<slot_key>') must be 64 characters or fewer."
    }

    precondition {
      condition = length([
        for slot_key, vol in var.persistent_volumes :
        coalesce(vol.name != null ? trimspace(vol.name) : null, "${var.cluster_name}-pv-${slot_key}")
        ]) == length(distinct([
          for slot_key, vol in var.persistent_volumes :
          coalesce(vol.name != null ? trimspace(vol.name) : null, "${var.cluster_name}-pv-${slot_key}")
      ]))
      error_message = "Effective persistent_volumes names (explicit name or default '<cluster_name>-pv-<slot_key>') must be unique across all slots."
    }

    precondition {
      condition = alltrue([
        for slot_key, matches in local.persistent_volume_candidate_agent_keys :
        length(matches) == 1
      ])
      error_message = "Every persistent_volumes[*].attach_to must resolve unambiguously to an existing static agent node (matching nodepool name and node_index). Reassign attach_to to an active agent or set attach_to = null to detach safely before retiring a server."
    }

    precondition {
      condition = alltrue([
        for slot_key, agent_key in local.persistent_volume_target_agent_key :
        var.persistent_volumes[slot_key].location == local.agent_nodes[agent_key].location
      ])
      error_message = "Hetzner Cloud Volumes can only attach to servers in the exact same location. Match persistent_volumes[*].location with the target agent node's location (or detach with attach_to = null)."
    }

    precondition {
      condition = alltrue([
        for agent_key, slot_keys in local.formatted_persistent_volume_slots_by_agent : (
          length(concat(
            (var.enable_longhorn && local.agent_nodes[agent_key].longhorn_volume_size >= 10 && local.agent_nodes[agent_key].longhorn_volume_size <= 10240 && !(var.longhorn_data_engine == "v2" && !local.agent_nodes[agent_key].disable_longhorn_v2)) ? [local.agent_nodes[agent_key].longhorn_mount_path] : [],
            [for vol in coalesce(local.agent_nodes[agent_key].attached_volumes, []) : vol.mount_path if vol.format],
            [for slot_key in slot_keys : local.persistent_volume_mount_path[slot_key]]
            )) == length(distinct(concat(
              (var.enable_longhorn && local.agent_nodes[agent_key].longhorn_volume_size >= 10 && local.agent_nodes[agent_key].longhorn_volume_size <= 10240 && !(var.longhorn_data_engine == "v2" && !local.agent_nodes[agent_key].disable_longhorn_v2)) ? [local.agent_nodes[agent_key].longhorn_mount_path] : [],
              [for vol in coalesce(local.agent_nodes[agent_key].attached_volumes, []) : vol.mount_path if vol.format],
              [for slot_key in slot_keys : local.persistent_volume_mount_path[slot_key]]
          )))
        )
        if length(slot_keys) > 0
      ])
      error_message = "Duplicate mount_path detected on an agent node combining persistent_volumes with longhorn_volume_size or attached_volumes. When attaching a formatted persistent_volumes slot at /var/longhorn, omit longhorn_volume_size (or set longhorn_volume_size = null) on that agent nodepool or use a distinct mount_path."
    }

    precondition {
      condition = alltrue(flatten([
        for agent_key, slot_keys in local.formatted_persistent_volume_slots_by_agent : [
          for pair in setproduct(
            concat(
              (var.enable_longhorn && local.agent_nodes[agent_key].longhorn_volume_size >= 10 && local.agent_nodes[agent_key].longhorn_volume_size <= 10240 && !(var.longhorn_data_engine == "v2" && !local.agent_nodes[agent_key].disable_longhorn_v2)) ? [local.agent_nodes[agent_key].longhorn_mount_path] : [],
              [for vol in coalesce(local.agent_nodes[agent_key].attached_volumes, []) : vol.mount_path if vol.format],
              [for slot_key in slot_keys : local.persistent_volume_mount_path[slot_key]]
            ),
            concat(
              (var.enable_longhorn && local.agent_nodes[agent_key].longhorn_volume_size >= 10 && local.agent_nodes[agent_key].longhorn_volume_size <= 10240 && !(var.longhorn_data_engine == "v2" && !local.agent_nodes[agent_key].disable_longhorn_v2)) ? [local.agent_nodes[agent_key].longhorn_mount_path] : [],
              [for vol in coalesce(local.agent_nodes[agent_key].attached_volumes, []) : vol.mount_path if vol.format],
              [for slot_key in slot_keys : local.persistent_volume_mount_path[slot_key]]
            )
          ) :
          pair[0] == pair[1] || !startswith(pair[1], "${pair[0]}/")
        ]
        if length(slot_keys) > 0
      ]))
      error_message = "Overlapping nested mount_path prefixes (for example /var/longhorn and /var/longhorn/sub) on the same agent node are not allowed with persistent_volumes because parallel mounts can shadow one another."
    }

    precondition {
      condition = alltrue([
        for slot_key, vol in var.persistent_volumes :
        !vol.longhorn_v2_disk ? true : (
          var.enable_longhorn &&
          local.longhorn_v2_enabled &&
          (contains(keys(local.persistent_volume_target_agent_key), slot_key) ? !local.agent_nodes[local.persistent_volume_target_agent_key[slot_key]].disable_longhorn_v2 : true)
        )
      ])
      error_message = "persistent_volumes[*].longhorn_v2_disk = true requires enable_longhorn = true, longhorn_data_engine = \"v2\" or \"both\", and a target agent without disable_longhorn_v2 = true."
    }

    precondition {
      condition = alltrue([
        for agent_key in distinct(values(local.persistent_volume_target_agent_key)) : (
          (var.enable_longhorn && local.agent_nodes[agent_key].longhorn_volume_size >= 10 && local.agent_nodes[agent_key].longhorn_volume_size <= 10240 ? 1 : 0) +
          length(coalesce(local.agent_nodes[agent_key].attached_volumes, [])) +
          length([for _, target in local.persistent_volume_target_agent_key : target if target == agent_key])
        ) <= 16
      ])
      error_message = "Hetzner Cloud servers support at most 16 attached volumes. Reduce the total number of longhorn_volume, attached_volumes, and persistent_volumes attached to a single agent."
    }
  }
}

# Guard: every rendered/merged Helm values document must be parseable YAML.
# A single mis-indented line in a values template otherwise ships as a
# HelmChart valuesContent that crash-loops the helm-install job at runtime
# (seen live with cilium routingMode indentation). Failing at plan time is
# strictly better.
locals {
  validation_hetzner_lb_adoption_annotation_keys = [
    "load-balancer.hetzner.cloud/name",
    "load-balancer.hetzner.cloud/id",
  ]
}

resource "terraform_data" "helm_values_yaml_contract" {
  input = true

  lifecycle {
    precondition {
      condition = alltrue([
        for name, doc in {
          cilium         = local.cilium_values
          longhorn       = local.longhorn_values
          csi_driver_smb = local.csi_driver_smb_values
          hetzner_csi    = local.hetzner_csi_values
          nginx          = local.nginx_values
          hetzner_ccm    = local.hetzner_ccm_values
          haproxy        = local.haproxy_values
          traefik        = local.traefik_values
          rancher        = local.rancher_values
          cert_manager   = local.cert_manager_values
        } : trimspace(doc) == "" || can(yamldecode(doc))
      ])
      error_message = "One of the rendered Helm values documents (cilium, longhorn, csi_driver_smb, hetzner_csi, nginx, hetzner_ccm, haproxy, traefik, rancher, cert_manager) is not valid YAML. Inspect the corresponding *_values local / *_merge_values input."
    }

    precondition {
      condition = (
        local.using_klipper_lb ||
        var.ingress_controller != "nginx" ||
        anytrue([
          for annotation_key in local.validation_hetzner_lb_adoption_annotation_keys :
          try(trimspace(tostring(yamldecode(local.nginx_values).controller.service.annotations[annotation_key])) != "", false)
        ])
      )
      error_message = "ingress_controller=\"nginx\" with Hetzner Load Balancer mode requires local.nginx_values to include a non-empty load-balancer.hetzner.cloud/name or load-balancer.hetzner.cloud/id annotation under controller.service.annotations. Preserve that chart path when using nginx_values/nginx_merge_values so Hetzner CCM can adopt the Terraform-managed Load Balancer."
    }

    precondition {
      condition = (
        local.using_klipper_lb ||
        var.ingress_controller != "traefik" ||
        anytrue([
          for annotation_key in local.validation_hetzner_lb_adoption_annotation_keys :
          try(trimspace(tostring(yamldecode(local.traefik_values).service.annotations[annotation_key])) != "", false)
        ])
      )
      error_message = "ingress_controller=\"traefik\" with Hetzner Load Balancer mode requires local.traefik_values to include a non-empty load-balancer.hetzner.cloud/name or load-balancer.hetzner.cloud/id annotation under service.annotations. Preserve that chart path when using traefik_values/traefik_merge_values so Hetzner CCM can adopt the Terraform-managed Load Balancer."
    }

    precondition {
      condition = (
        local.using_klipper_lb ||
        var.ingress_controller != "haproxy" ||
        anytrue([
          for annotation_key in local.validation_hetzner_lb_adoption_annotation_keys :
          try(trimspace(tostring(yamldecode(local.haproxy_values).controller.service.annotations[annotation_key])) != "", false)
        ])
      )
      error_message = "ingress_controller=\"haproxy\" with Hetzner Load Balancer mode requires local.haproxy_values to include a non-empty load-balancer.hetzner.cloud/name or load-balancer.hetzner.cloud/id annotation under controller.service.annotations. Preserve that chart path when using haproxy_values/haproxy_merge_values so Hetzner CCM can adopt the Terraform-managed Load Balancer."
    }
  }
}
