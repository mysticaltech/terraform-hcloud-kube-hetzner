variable "hcloud_token" {
  description = "Hetzner Cloud API Token."
  type        = string
  sensitive   = true

  validation {
    condition     = trimspace(var.hcloud_token) != ""
    error_message = "hcloud_token must be non-empty."
  }
}

variable "kubernetes_distribution" {
  description = "Kubernetes distribution type. Can be either k3s or rke2."
  type        = string
  default     = "k3s"

  validation {
    condition     = contains(["k3s", "rke2"], var.kubernetes_distribution)
    error_message = "The Kubernetes distribution type must be either k3s or rke2."
  }
}

variable "cluster_token" {
  description = "Cluster join token (must match when restoring a cluster)."
  type        = string
  sensitive   = true
  default     = null

  validation {
    condition     = var.cluster_token == null || trimspace(var.cluster_token) != ""
    error_message = "cluster_token must be null or a non-empty token string."
  }
}

variable "robot_user" {
  type        = string
  default     = ""
  sensitive   = true
  description = "User for the Hetzner Robot webservice"
}

variable "robot_password" {
  type        = string
  default     = ""
  sensitive   = true
  description = "Password for the Hetzner Robot webservice"
}

variable "enable_robot_ccm" {
  type        = bool
  default     = false
  description = "Enables the integration of Hetzner Robot dedicated servers via the Cloud Controller Manager (CCM). If true, `robot_user` and `robot_password` must also be provided, otherwise the integration will not be activated."

}

variable "leapmicro_x86_snapshot_id" {
  description = "Leap Micro x86 snapshot ID to be used. If empty, the most recent leapmicro snapshot matching the selected kubernetes_distribution will be used."
  type        = string
  default     = ""

  validation {
    condition     = trimspace(var.leapmicro_x86_snapshot_id) == "" || can(regex("^[0-9]+$", trimspace(var.leapmicro_x86_snapshot_id)))
    error_message = "leapmicro_x86_snapshot_id must be empty or a numeric Hetzner image/snapshot ID."
  }
}

variable "leapmicro_arm_snapshot_id" {
  description = "Leap Micro ARM snapshot ID to be used. If empty, the most recent leapmicro snapshot matching the selected kubernetes_distribution will be used."
  type        = string
  default     = ""

  validation {
    condition     = trimspace(var.leapmicro_arm_snapshot_id) == "" || can(regex("^[0-9]+$", trimspace(var.leapmicro_arm_snapshot_id)))
    error_message = "leapmicro_arm_snapshot_id must be empty or a numeric Hetzner image/snapshot ID."
  }
}

variable "leap_immutable_x86_snapshot_id" {
  description = "openSUSE Leap Immutable (Leap 16.1+) x86 snapshot ID to be used. If empty, the most recent leap-immutable snapshot matching the selected kubernetes_distribution will be used."
  type        = string
  default     = ""

  validation {
    condition     = trimspace(var.leap_immutable_x86_snapshot_id) == "" || can(regex("^[0-9]+$", trimspace(var.leap_immutable_x86_snapshot_id)))
    error_message = "leap_immutable_x86_snapshot_id must be empty or a numeric Hetzner image/snapshot ID."
  }
}

variable "leap_immutable_arm_snapshot_id" {
  description = "openSUSE Leap Immutable (Leap 16.1+) ARM snapshot ID to be used. If empty, the most recent leap-immutable snapshot matching the selected kubernetes_distribution will be used."
  type        = string
  default     = ""

  validation {
    condition     = trimspace(var.leap_immutable_arm_snapshot_id) == "" || can(regex("^[0-9]+$", trimspace(var.leap_immutable_arm_snapshot_id)))
    error_message = "leap_immutable_arm_snapshot_id must be empty or a numeric Hetzner image/snapshot ID."
  }
}

variable "enabled_architectures" {
  description = "CPU architectures allowed for nodepools and snapshot lookups. Use [\"x86\"], [\"arm\"], or [\"x86\", \"arm\"]. Hetzner CAX server types are ARM; other Cloud server families are treated as x86."
  type        = list(string)
  default     = ["x86", "arm"]

  validation {
    condition = (
      length(var.enabled_architectures) > 0 &&
      length(var.enabled_architectures) == length(distinct(var.enabled_architectures)) &&
      alltrue([for architecture in var.enabled_architectures : contains(["x86", "arm"], architecture)])
    )
    error_message = "enabled_architectures must contain one or both of: x86, arm."
  }

}

variable "microos_x86_snapshot_id" {
  description = "MicroOS x86 snapshot ID to use. If empty, selects the newest available snapshot matching kubernetes_distribution, then falls back to the newest legacy snapshot without a distro label."
  type        = string
  default     = ""

  validation {
    condition     = trimspace(var.microos_x86_snapshot_id) == "" || can(regex("^[0-9]+$", trimspace(var.microos_x86_snapshot_id)))
    error_message = "microos_x86_snapshot_id must be empty or a numeric Hetzner image/snapshot ID."
  }
}

variable "microos_arm_snapshot_id" {
  description = "MicroOS ARM snapshot ID to use. If empty, selects the newest available snapshot matching kubernetes_distribution, then falls back to the newest legacy snapshot without a distro label."
  type        = string
  default     = ""

  validation {
    condition     = trimspace(var.microos_arm_snapshot_id) == "" || can(regex("^[0-9]+$", trimspace(var.microos_arm_snapshot_id)))
    error_message = "microos_arm_snapshot_id must be empty or a numeric Hetzner image/snapshot ID."
  }
}

variable "ssh_port" {
  description = "Primary SSH port configured on nodes and used by Terraform connections. For zero-lockout port changes on existing clusters, use a staged migration with ssh_additional_ports and enable_ssh_port_reconcile (see docs/ssh.md#ssh-port-lifecycle)."
  type        = number
  default     = 22

  validation {
    condition     = var.ssh_port >= 1 && var.ssh_port <= 65535 && floor(var.ssh_port) == var.ssh_port
    error_message = "The SSH port must be an integer between 1 and 65535."
  }
}

variable "ssh_additional_ports" {
  description = "Additional TCP ports that sshd and the managed firewall allow alongside ssh_port. Use for zero-lockout staged SSH port migrations on existing clusters (Step 1: add the new port here; Step 2: swap ssh_port and keep the old port here while verifying access; Step 3: clear ssh_additional_ports with enable_ssh_port_reconcile = true). Also updates autoscaler cloud-init so newly created nodes do not split the fleet."
  type        = list(number)
  default     = []
  nullable    = false

  validation {
    condition = (
      length(var.ssh_additional_ports) <= 4 &&
      length(distinct(var.ssh_additional_ports)) == length(var.ssh_additional_ports) &&
      alltrue([for p in var.ssh_additional_ports : p != null ? (p >= 1 && p <= 65535 && floor(p) == p) : false])
    )
    error_message = "ssh_additional_ports must contain at most 4 unique integers between 1 and 65535."
  }
}

variable "enable_ssh_port_reconcile" {
  description = "When true (or whenever ssh_additional_ports is non-empty), reconcile /etc/ssh/sshd_config.d/kube-hetzner.conf, SELinux ssh_port_t labels, and sshd listeners in place across existing static control planes, agents, and NAT routers with sshd -t validation and automatic rollback on failure."
  type        = bool
  default     = false
  nullable    = false
}

variable "ssh_public_key" {
  description = "Single-line OpenSSH public key used for node access."
  type        = string

  validation {
    condition = can(regex(
      "^(ssh-(rsa|ed25519)|ecdsa-sha2-nistp(256|384|521)|sk-(ssh-ed25519|ecdsa-sha2-nistp256)@openssh[.]com) [A-Za-z0-9+/=]+( [^\\r\\n]*)?$",
      trimspace(var.ssh_public_key)
    ))
    error_message = "ssh_public_key must be a single-line OpenSSH public key with a supported key type, base64 key body, and optional single-line comment."
  }
}

variable "ssh_private_key" {
  description = "SSH private Key."
  type        = string
  sensitive   = true

  validation {
    condition     = var.ssh_private_key == null || trimspace(var.ssh_private_key) != ""
    error_message = "ssh_private_key must be null for ssh-agent based authentication or a non-empty private key."
  }
}

variable "ssh_use_private_network" {
  description = "Prefer Hetzner private network IPs for Terraform SSH/provisioning to Cloud control planes and agents when the runner can reach those networks. Static-node overrides and configured Tailscale SSH transport retain precedence; nodes without private IPs fall back to public addresses. NAT bastion and Robot-node connection settings are independent."
  type        = bool
  default     = false
}

variable "ssh_hcloud_key_label" {
  description = "Additional SSH public Keys by hcloud label. e.g. role=admin"
  type        = string
  default     = ""
}

variable "ssh_additional_public_keys" {
  description = "Additional single-line OpenSSH public keys. Use them to grant other team members root access to your cluster nodes."
  type        = list(string)
  default     = []

  validation {
    condition = alltrue([
      for key in var.ssh_additional_public_keys :
      trimspace(key) == "" || can(regex(
        "^(ssh-(rsa|ed25519)|ecdsa-sha2-nistp(256|384|521)|sk-(ssh-ed25519|ecdsa-sha2-nistp256)@openssh[.]com) [A-Za-z0-9+/=]+( [^\\r\\n]*)?$",
        trimspace(key)
      ))
    ])
    error_message = "ssh_additional_public_keys entries must be empty or single-line OpenSSH public keys with a supported key type, base64 key body, and optional single-line comment."
  }
}

variable "ssh_authorized_keys_exclusive" {
  description = "Whether to manage /root/.ssh/authorized_keys exclusively on cluster nodes. The default false preserves unknown out-of-band keys while revoking module-managed keys removed from ssh_public_key or ssh_additional_public_keys. Set true to replace the file with only module-managed keys."
  type        = bool
  default     = false
  nullable    = false
}

variable "authentication_config" {
  description = "Strucutred authentication configuration. This can be used to define external authentication providers."
  type        = string
  default     = ""
}

variable "kube_apiserver_args" {
  description = "Additional raw kube-apiserver flags appended to the control-plane config.yaml (kube-apiserver-arg), e.g. [\"service-account-issuer=https://...\", \"service-account-jwks-uri=https://...\"] for OIDC workload identity. These entries are appended after module-generated apiserver args such as authentication_config and audit_policy_config; duplicate k3s/rke2 config flag keys are last-wins, so this intentionally allows overriding module defaults as an escape hatch. Applied in-place via the existing config-update script (k3s/rke2 service restart, no control-plane node recreation). Entries are \"flag=value\" without a leading \"--\"."
  type        = list(string)
  default     = []
  nullable    = false

  validation {
    condition     = alltrue([for arg in var.kube_apiserver_args : arg != null])
    error_message = "kube_apiserver_args entries must not be null."
  }

  validation {
    condition     = alltrue([for arg in var.kube_apiserver_args : try(length(trimspace(arg)) > 0, false)])
    error_message = "kube_apiserver_args entries must not be empty or whitespace-only."
  }

  validation {
    condition     = alltrue([for arg in var.kube_apiserver_args : try(arg == trimspace(arg), false)])
    error_message = "kube_apiserver_args entries must not contain leading or trailing whitespace."
  }

  validation {
    condition     = alltrue([for arg in var.kube_apiserver_args : try(!startswith(arg, "--"), false)])
    error_message = "kube_apiserver_args entries must be specified without a leading \"--\" (use \"service-account-issuer=https://...\", not \"--service-account-issuer=https://...\")."
  }
}

variable "hcloud_ssh_key_id" {
  description = "If passed, a key already registered within hetzner is used. Otherwise, a new one will be created by the module."
  type        = string
  default     = null

  validation {
    condition     = var.hcloud_ssh_key_id == null || can(regex("^[1-9][0-9]*$", trimspace(var.hcloud_ssh_key_id)))
    error_message = "hcloud_ssh_key_id must be null or a positive numeric Hetzner SSH key ID."
  }
}

variable "ssh_max_auth_tries" {
  description = "The maximum number of authentication attempts permitted per connection."
  type        = number
  default     = 2

  validation {
    condition     = var.ssh_max_auth_tries >= 1 && var.ssh_max_auth_tries <= 100 && floor(var.ssh_max_auth_tries) == var.ssh_max_auth_tries
    error_message = "ssh_max_auth_tries must be an integer between 1 and 100."
  }
}

variable "network_region" {
  description = "Default region for network."
  type        = string
  default     = "eu-central"

}
variable "existing_network" {
  description = "Existing Hetzner Cloud Network to use as the primary kube-hetzner network. If null, the module creates the primary Network. NOTE: make sure network_ipv4_cidr matches the existing Network IP range."
  type = object({
    id = number
  })
  default = null

  validation {
    condition     = var.existing_network == null || (var.existing_network.id > 0 && floor(var.existing_network.id) == var.existing_network.id)
    error_message = "existing_network.id must be a positive integer Hetzner Network ID."
  }
}

variable "extra_network_ids" {
  description = "Additional network IDs to attach to every control plane and agent node."
  type        = list(number)
  default     = []

  validation {
    condition = (
      length(var.extra_network_ids) == length(distinct(var.extra_network_ids)) &&
      alltrue([for network_id in var.extra_network_ids : network_id > 0 && floor(network_id) == network_id])
    )
    error_message = "extra_network_ids must contain distinct positive integer Hetzner Network IDs."
  }

  validation {
    condition     = length(var.extra_network_ids) <= 2
    error_message = "A Hetzner server can attach to at most 3 Networks; extra_network_ids can contain at most 2 additional Networks."
  }
}

variable "multinetwork_mode" {
  description = "Optional multinetwork topology mode. Use \"disabled\" for the existing single-private-network behavior. \"cilium_public_overlay\" is an experimental preview that lets Cilium span multiple Hetzner Networks over public node addresses with WireGuard encryption."
  type        = string
  default     = "disabled"

  validation {
    condition     = contains(["disabled", "cilium_public_overlay"], var.multinetwork_mode)
    error_message = "multinetwork_mode must be either \"disabled\" or \"cilium_public_overlay\"."
  }

}

variable "enable_experimental_cilium_public_overlay" {
  description = "Explicit opt-in gate for the experimental Cilium public-overlay multinetwork preview. This mode is not production-supported until live Cilium datapath validation passes."
  type        = bool
  default     = false
}

variable "multinetwork_transport_ip_family" {
  description = "Public transport address family for the experimental cilium_public_overlay preview. IPv4 is the conservative default; IPv6 and dualstack require public IPv6 on every node."
  type        = string
  default     = "ipv4"

  validation {
    condition     = contains(["ipv4", "ipv6", "dualstack"], var.multinetwork_transport_ip_family)
    error_message = "multinetwork_transport_ip_family must be one of: ipv4, ipv6, dualstack."
  }

}

variable "multinetwork_cilium_mtu" {
  description = "Cilium device MTU used by the experimental cilium_public_overlay preview. The default leaves room for Hetzner public networking plus Cilium tunnel and WireGuard overhead."
  type        = number
  default     = 1370

  validation {
    condition     = var.multinetwork_cilium_mtu >= 1280 && var.multinetwork_cilium_mtu <= 1450 && floor(var.multinetwork_cilium_mtu) == var.multinetwork_cilium_mtu
    error_message = "multinetwork_cilium_mtu must be an integer between 1280 and 1450."
  }
}

variable "multinetwork_cilium_peer_ipv4_cidrs" {
  description = "IPv4 source CIDRs allowed to reach Cilium public overlay peer ports on every node when the experimental cilium_public_overlay preview is enabled."
  type        = list(string)
  default     = ["0.0.0.0/0"]

  validation {
    condition = alltrue([
      for cidr in var.multinetwork_cilium_peer_ipv4_cidrs :
      can(cidrhost(cidr, 0)) && provider::assert::ipv4(cidrhost(cidr, 0))
    ])
    error_message = "multinetwork_cilium_peer_ipv4_cidrs must contain valid IPv4 CIDR blocks."
  }
}

variable "multinetwork_cilium_peer_ipv6_cidrs" {
  description = "IPv6 source CIDRs allowed to reach Cilium public overlay peer ports on every node when the experimental cilium_public_overlay preview is enabled with IPv6 or dual-stack transport."
  type        = list(string)
  default     = ["::/0"]

  validation {
    condition = alltrue([
      for cidr in var.multinetwork_cilium_peer_ipv6_cidrs :
      can(cidrhost(cidr, 0)) && provider::assert::ipv6(cidrhost(cidr, 0))
    ])
    error_message = "multinetwork_cilium_peer_ipv6_cidrs must contain valid IPv6 CIDR blocks."
  }
}

variable "node_transport_mode" {
  description = "Kubernetes node transport mode. \"hetzner_private\" keeps the classic Hetzner private Network transport. \"tailscale\" makes Tailscale the official node transport and secure Tailnet access path for single-network hardening and supported large-cluster multinetwork topologies."
  type        = string
  default     = "hetzner_private"

  validation {
    condition     = contains(["hetzner_private", "tailscale"], var.node_transport_mode)
    error_message = "node_transport_mode must be either \"hetzner_private\" or \"tailscale\"."
  }

}

variable "tailscale_node_transport" {
  description = "Configuration for node_transport_mode=\"tailscale\". Tailscale is used as secure node transport and Tailnet access. In multinetwork topologies it advertises node-private routes; it is not a CNI and does not manage pod networking by itself."
  type = object({
    bootstrap_mode  = optional(string, "remote_exec")
    version         = optional(string, "latest")
    magicdns_domain = optional(string, null)
    hostname_mode   = optional(string, "node_name")

    auth = optional(object({
      mode                         = optional(string, "auth_key")
      advertise_tags_control_plane = optional(list(string), [])
      advertise_tags_agent         = optional(list(string), [])
      advertise_tags_autoscaler    = optional(list(string), [])
      oauth_static_nodes_ephemeral = optional(bool, false)
      oauth_autoscaler_ephemeral   = optional(bool, true)
      oauth_preauthorized          = optional(bool, true)
    }), {})

    ssh = optional(object({
      use_tailnet_for_terraform = optional(bool, true)
      enable_tailscale_ssh      = optional(bool, false)
    }), {})

    routing = optional(object({
      advertise_node_private_routes = optional(bool, true)
      advertise_additional_routes   = optional(list(string), [])
    }), {})

    kubernetes = optional(object({
      cni_mtu             = optional(number, 1280)
      kubeconfig_endpoint = optional(string, "first_control_plane_tailnet")
    }), {})

    enable_experimental_cilium = optional(bool, false)
    enable_experimental_rke2   = optional(bool, false)
  })
  default = {}

  validation {
    condition     = contains(["remote_exec", "cloud_init", "external"], var.tailscale_node_transport.bootstrap_mode)
    error_message = "tailscale_node_transport.bootstrap_mode must be one of: remote_exec, cloud_init, external."
  }

  validation {
    condition     = var.tailscale_node_transport.version == "latest" || can(regex("^[0-9]+\\.[0-9]+\\.[0-9]+$", var.tailscale_node_transport.version))
    error_message = "tailscale_node_transport.version must be \"latest\" or a concrete Tailscale version such as \"1.96.4\"."
  }

  validation {
    condition     = contains(["auth_key", "oauth_client_secret", "external"], var.tailscale_node_transport.auth.mode)
    error_message = "tailscale_node_transport.auth.mode must be one of: auth_key, oauth_client_secret, external."
  }

  validation {
    condition = (
      var.tailscale_node_transport.auth.mode != "oauth_client_secret" ||
      (
        length(var.tailscale_node_transport.auth.advertise_tags_control_plane) > 0 &&
        length(var.tailscale_node_transport.auth.advertise_tags_agent) > 0 &&
        length(var.tailscale_node_transport.auth.advertise_tags_autoscaler) > 0
      )
    )
    error_message = "tailscale_node_transport.auth.mode=\"oauth_client_secret\" requires advertise_tags_control_plane, advertise_tags_agent, and advertise_tags_autoscaler because Tailscale OAuth auth keys must be tag-scoped."
  }

  validation {
    condition = (
      var.tailscale_node_transport.auth.mode == "oauth_client_secret" ||
      (
        var.tailscale_node_transport.auth.oauth_static_nodes_ephemeral == false &&
        var.tailscale_node_transport.auth.oauth_autoscaler_ephemeral == true &&
        var.tailscale_node_transport.auth.oauth_preauthorized == true
      )
    )
    error_message = "tailscale_node_transport.auth.oauth_* settings only apply when auth.mode=\"oauth_client_secret\". For auth_key mode, choose ephemeral/preapproved behavior when generating the Tailscale auth key."
  }

  validation {
    condition = alltrue([
      for tag in concat(
        var.tailscale_node_transport.auth.advertise_tags_control_plane,
        var.tailscale_node_transport.auth.advertise_tags_agent,
        var.tailscale_node_transport.auth.advertise_tags_autoscaler
      ) :
      can(regex("^tag:[A-Za-z0-9][A-Za-z0-9_-]*$", tag))
    ])
    error_message = "Tailscale advertise tags must start with tag: and contain only letters, numbers, underscores, or dashes after the prefix."
  }

  validation {
    condition     = contains(["node_name"], var.tailscale_node_transport.hostname_mode)
    error_message = "tailscale_node_transport.hostname_mode currently supports only \"node_name\"."
  }

  validation {
    condition     = var.tailscale_node_transport.kubernetes.cni_mtu >= 1180 && var.tailscale_node_transport.kubernetes.cni_mtu <= 1400 && floor(var.tailscale_node_transport.kubernetes.cni_mtu) == var.tailscale_node_transport.kubernetes.cni_mtu
    error_message = "tailscale_node_transport.kubernetes.cni_mtu must be an integer between 1180 and 1400."
  }

  validation {
    condition     = contains(["first_control_plane_tailnet", "explicit"], var.tailscale_node_transport.kubernetes.kubeconfig_endpoint)
    error_message = "tailscale_node_transport.kubernetes.kubeconfig_endpoint must be either \"first_control_plane_tailnet\" or \"explicit\"."
  }

  validation {
    condition = alltrue([
      for cidr in var.tailscale_node_transport.routing.advertise_additional_routes :
      can(cidrhost(cidr, 0))
    ])
    error_message = "tailscale_node_transport.routing.advertise_additional_routes must contain valid CIDR blocks."
  }
}

variable "tailscale_auth_key" {
  description = "Sensitive default Tailscale auth key used when node_transport_mode=\"tailscale\" and tailscale_node_transport.auth.mode=\"auth_key\". Role-specific keys override it. If this key is used by more than one node it must be reusable; single-use keys only register the first node. In cloud_init mode this is rendered into hcloud user_data and, for autoscaler nodes, a Kubernetes Secret."
  type        = string
  default     = null
  sensitive   = true
}

variable "tailscale_control_plane_auth_key" {
  description = "Optional control-plane-specific Tailscale auth key. Use this when static control-plane nodes need a different Tailscale key policy than agents or autoscaler-created nodes. It must be reusable if it is shared by multiple control-plane nodes."
  type        = string
  default     = null
  sensitive   = true
}

variable "tailscale_agent_auth_key" {
  description = "Optional static-agent-specific Tailscale auth key. Use this when static agents need a different Tailscale key policy than control planes or autoscaler-created nodes. It must be reusable if it is shared by multiple static agents."
  type        = string
  default     = null
  sensitive   = true
}

variable "tailscale_autoscaler_auth_key" {
  description = "Optional autoscaler-specific Tailscale auth key. Prefer a reusable, pre-approved, tagged, ephemeral key for autoscaler nodes so deleted machines do not linger in the tailnet."
  type        = string
  default     = null
  sensitive   = true
}

variable "tailscale_oauth_client_secret" {
  description = "Sensitive Tailscale OAuth client secret used when node_transport_mode=\"tailscale\" and tailscale_node_transport.auth.mode=\"oauth_client_secret\". The module appends role-specific OAuth auth-key parameters for static and autoscaler nodes. In cloud_init mode this is rendered into hcloud user_data and, for autoscaler nodes, a Kubernetes Secret."
  type        = string
  default     = null
  sensitive   = true
}

variable "network_ipv4_cidr" {
  description = "The main network cidr that all subnets will be created upon."
  type        = string
  default     = "10.0.0.0/8"

  validation {
    condition = (
      can(cidrhost(var.network_ipv4_cidr, 0)) &&
      provider::assert::ipv4(cidrhost(var.network_ipv4_cidr, 0)) &&
      (
        can(regex("^10\\.", cidrhost(var.network_ipv4_cidr, 0))) ||
        can(regex("^172\\.(1[6-9]|2[0-9]|3[0-1])\\.", cidrhost(var.network_ipv4_cidr, 0))) ||
        can(regex("^192\\.168\\.", cidrhost(var.network_ipv4_cidr, 0)))
      )
    )
    error_message = "network_ipv4_cidr must be a valid RFC1918 IPv4 CIDR."
  }
}

variable "network_subnet_mode" {
  description = "Subnet allocation mode for the primary private network. Use \"per_nodepool\" to allocate dedicated subnets per control-plane and agent nodepool. Use \"shared\" to allocate one shared agent subnet from the start of the CIDR and one shared control-plane subnet from the end."
  type        = string
  default     = "per_nodepool"
  validation {
    condition     = contains(["per_nodepool", "shared"], var.network_subnet_mode)
    error_message = "network_subnet_mode must be either \"per_nodepool\" or \"shared\"."
  }
}

variable "subnet_count" {
  description = "The amount of subnets into which the network will be split. Must be a power of 2."
  type        = number
  default     = 256
  validation {
    condition     = var.subnet_count > 0 ? floor(log(var.subnet_count, 2)) == log(var.subnet_count, 2) : false
    error_message = "Subnet amount must be a power of 2."
  }
  validation {
    condition     = var.subnet_count > 0
    error_message = "Subnet amount must be greater than 0."
  }


}

variable "cluster_ipv4_cidr" {
  description = "Internal Pod CIDR, used for the controller and currently for calico/cilium."
  type        = string
  default     = "10.42.0.0/16"

  validation {
    condition = (
      trimspace(var.cluster_ipv4_cidr) == "" ||
      provider::assert::cidrv4(var.cluster_ipv4_cidr)
    )
    error_message = "cluster_ipv4_cidr must be empty or a valid IPv4 CIDR."
  }
}

variable "service_ipv4_cidr" {
  description = "Internal Service CIDR, used for the controller and currently for calico/cilium."
  type        = string
  default     = "10.43.0.0/16"

  validation {
    condition = (
      trimspace(var.service_ipv4_cidr) == "" ||
      provider::assert::cidrv4(var.service_ipv4_cidr)
    )
    error_message = "service_ipv4_cidr must be empty or a valid IPv4 CIDR."
  }

}

variable "cluster_ipv6_cidr" {
  description = "Internal Pod IPv6 CIDR. Set together with service_ipv6_cidr to enable dual-stack or IPv6-only cluster networking."
  type        = string
  default     = null

  validation {
    condition = (
      try(trimspace(var.cluster_ipv6_cidr), "") == "" ||
      provider::assert::cidrv6(var.cluster_ipv6_cidr)
    )
    error_message = "cluster_ipv6_cidr must be null, empty, or a valid IPv6 CIDR."
  }

}

variable "service_ipv6_cidr" {
  description = "Internal Service IPv6 CIDR. Set together with cluster_ipv6_cidr to enable dual-stack or IPv6-only cluster networking."
  type        = string
  default     = null

  validation {
    condition = (
      try(trimspace(var.service_ipv6_cidr), "") == "" ||
      provider::assert::cidrv6(var.service_ipv6_cidr)
    )
    error_message = "service_ipv6_cidr must be null, empty, or a valid IPv6 CIDR."
  }

}

variable "cluster_dns_ipv4" {
  description = "Internal Service IPv4 address of core-dns."
  type        = string
  default     = null

}

variable "kubernetes_api_port" {
  description = "Kubernetes API server port used for k3s control-plane listeners, load balancer listeners, firewall rules, and default join endpoints. RKE2 currently requires the default 6443 API port; RKE2 node registration still uses supervisor port 9345."
  type        = number
  default     = 6443

  validation {
    condition     = var.kubernetes_api_port >= 1 && var.kubernetes_api_port <= 65535
    error_message = "kubernetes_api_port must be between 1 and 65535."
  }

}


variable "nat_router" {
  description = "Do you want to pipe all egress through a managed NAT router tier (1 to 3 replicas)? Note: Requires enable_control_plane_load_balancer=true unless node_transport_mode=\"tailscale\" provides the API/kubeconfig path through the tailnet. Automatically forwards kubernetes_api_port to the control plane LB when control_plane_load_balancer_enable_public_network=false. extra_runcmd commands run as root after NAT router cloud-init completes and rerun when the command list changes. For migrating an existing public cluster onto nat_router without power-cycling every node at once, first apply with retain_node_public_ips = true to provision the NAT router and persist private fallback default routes on all static nodes, then set retain_node_public_ips = false and migrate nodes serially with scripts/migrate-to-nat-router.sh."
  nullable    = true
  default     = null
  type = object({
    server_type            = string
    location               = string
    labels                 = optional(map(string), {})
    enable_sudo            = optional(bool, false)
    enable_redundancy      = optional(bool, false)
    standby_location       = optional(string, "")
    replicas               = optional(number, null)
    locations              = optional(list(string), [])
    enable_placement_group = optional(bool, false)
    retain_node_public_ips = optional(bool, false)
    extra_runcmd           = optional(list(string), [])
  })

  validation {
    condition = var.nat_router == null ? true : (
      try(var.nat_router.replicas, null) == null ? true : (floor(var.nat_router.replicas) == var.nat_router.replicas && var.nat_router.replicas >= 1 && var.nat_router.replicas <= 3)
    )
    error_message = "nat_router.replicas must be an integer between 1 and 3."
  }

  validation {
    condition = var.nat_router == null ? true : (
      !try(var.nat_router.enable_redundancy, false) ? true : (try(var.nat_router.replicas, null) == null ? true : var.nat_router.replicas >= 2)
    )
    error_message = "nat_router.enable_redundancy = true cannot be combined with nat_router.replicas = 1."
  }

  validation {
    condition = var.nat_router == null ? true : (
      !try(var.nat_router.enable_redundancy, false) ||
      length(try(var.nat_router.locations, [])) > 0 ||
      try(var.nat_router.standby_location, "") != ""
    )
    error_message = "When nat_router.enable_redundancy is true, standby_location (or nat_router.locations) must be provided."
  }

  validation {
    condition = var.nat_router == null ? true : (
      length(try(var.nat_router.locations, [])) == 0 ? true : (
        length(var.nat_router.locations) == (try(var.nat_router.replicas, null) != null ? var.nat_router.replicas : (try(var.nat_router.enable_redundancy, false) ? 2 : 1)) &&
        alltrue([for loc in var.nat_router.locations : loc != null ? trimspace(loc) != "" : false])
      )
    )
    error_message = "When nat_router.locations is non-empty, it must contain non-empty Hetzner location names matching the effective NAT router replica count."
  }

}

variable "use_private_nat_router_bastion" {
  type        = bool
  default     = false
  description = "Use the NAT router's private IP as the SSH bastion instead of its public IP. Requires the operator to have network-level access to the private network (for example Tailscale, Cloudflare Tunnel, WireGuard VPN, etc). Cloudflare here is an external access path, not kube-hetzner-managed node transport."

}

variable "nat_router_hcloud_token" {
  description = "API Token used by the nat-router to change ip assignment when nat_router redundancy is enabled (enable_redundancy = true or replicas > 1)."
  type        = string
  default     = ""
  sensitive   = true

}

variable "optional_bastion_host" {
  description = "Optional bastion host used to connect to cluster nodes. Useful when using a pre-existing NAT router."
  type = object({
    bastion_host        = string
    bastion_port        = number
    bastion_user        = string
    bastion_private_key = string
  })
  sensitive = true
  default   = null

  validation {
    condition = var.optional_bastion_host == null || (
      trimspace(var.optional_bastion_host.bastion_host) != "" &&
      trimspace(var.optional_bastion_host.bastion_user) != "" &&
      trimspace(var.optional_bastion_host.bastion_private_key) != "" &&
      var.optional_bastion_host.bastion_port >= 1 &&
      var.optional_bastion_host.bastion_port <= 65535 &&
      floor(var.optional_bastion_host.bastion_port) == var.optional_bastion_host.bastion_port
    )
    error_message = "optional_bastion_host requires non-empty host/user/private key and an integer bastion_port between 1 and 65535."
  }
}

variable "nat_router_subnet_index" {
  type        = number
  default     = 200
  description = "Subnet index for NAT router. Default 200 is safe for most deployments. Must not conflict with control plane (counting down from 255) or agent pools (counting up from 0)."

  validation {
    condition     = var.nat_router_subnet_index >= 0
    error_message = "NAT router subnet index must be zero or greater."
  }
}

variable "vswitch_subnet_index" {
  type        = number
  default     = 201
  description = "Subnet index (0-255) for vSwitch. Default 201 is safe for most deployments. Must not conflict with control plane (counting down from 255) or agent pools (counting up from 0)."

  validation {
    condition     = var.vswitch_subnet_index >= 0
    error_message = "vSwitch subnet index must be zero or greater."
  }
}

variable "vswitch_id" {
  description = "Hetzner Cloud vSwitch ID. If defined, a subnet will be created in the IP-range defined by vswitch_subnet_index. The vSwitch must exist before this module is called."
  type        = number
  default     = null

  validation {
    condition     = var.vswitch_id == null || (var.vswitch_id > 0 && floor(var.vswitch_id) == var.vswitch_id)
    error_message = "vswitch_id must be null or a positive integer Hetzner vSwitch ID."
  }

}

variable "expose_routes_to_vswitch" {
  description = "Expose primary Network routes to the coupled Robot vSwitch when vswitch_id is set and kube-hetzner manages the primary Network. Existing Networks must enable this outside the module."
  type        = bool
  default     = true

}

variable "extra_robot_nodes" {
  description = "Optional existing Hetzner Robot nodes to configure as additional k3s agents through the vSwitch subnet."
  type = list(object({
    host            = string
    private_ipv4    = string
    vlan_id         = number
    interface       = optional(string, "enp6s0")
    mtu             = optional(number, 1350)
    ssh_user        = optional(string, "root")
    ssh_port        = optional(number, 22)
    ssh_private_key = optional(string, null)
    routes          = optional(list(string), ["10.0.0.0/8"])
    labels          = optional(list(string), ["instance.hetzner.cloud/provided-by=robot"])
    taints          = optional(list(string), [])
    flannel_iface   = optional(string, null)
  }))
  default = []

  validation {
    condition = alltrue([
      for node in var.extra_robot_nodes :
      trimspace(node.host) != "" && trimspace(node.private_ipv4) != ""
    ])
    error_message = "Each extra_robot_nodes entry requires non-empty host and private_ipv4 values."
  }

  validation {
    condition = alltrue([
      for node in var.extra_robot_nodes :
      can(cidrhost("${node.private_ipv4}/32", 0))
    ])
    error_message = "Each extra_robot_nodes.private_ipv4 must be a valid IPv4 address."
  }

  validation {
    condition = alltrue([
      for node in var.extra_robot_nodes :
      node.mtu >= 576 && node.mtu <= 9000
    ])
    error_message = "Each extra_robot_nodes.mtu must be between 576 and 9000."
  }

  validation {
    condition = alltrue([
      for node in var.extra_robot_nodes :
      node.vlan_id >= 1 && node.vlan_id <= 4094 && floor(node.vlan_id) == node.vlan_id
    ])
    error_message = "Each extra_robot_nodes.vlan_id must be an integer between 1 and 4094."
  }

  validation {
    condition = alltrue([
      for node in var.extra_robot_nodes :
      node.ssh_port >= 1 && node.ssh_port <= 65535 && floor(node.ssh_port) == node.ssh_port
    ])
    error_message = "Each extra_robot_nodes.ssh_port must be an integer between 1 and 65535."
  }

  validation {
    condition = alltrue([
      for node in var.extra_robot_nodes :
      trimspace(node.interface) != "" && trimspace(node.ssh_user) != ""
    ])
    error_message = "Each extra_robot_nodes interface and ssh_user must be non-empty."
  }

  validation {
    condition = alltrue(flatten([
      for node in var.extra_robot_nodes : [
        for route in node.routes :
        can(cidrhost(route, 0)) && provider::assert::ipv4(cidrhost(route, 0))
      ]
    ]))
    error_message = "Each extra_robot_nodes.routes entry must be a valid IPv4 CIDR."
  }
}

variable "load_balancer_location" {
  description = "Default load balancer location."
  type        = string
  default     = "nbg1"

}

variable "load_balancer_type" {
  description = "Default load balancer server type."
  type        = string
  default     = "lb11"

  validation {
    condition     = can(regex("^lb[1-9][0-9]*$", var.load_balancer_type))
    error_message = "load_balancer_type must be a Hetzner Load Balancer type such as lb11, lb21, or lb31."
  }
}

variable "load_balancer_enable_ipv6" {
  description = "Enable IPv6 for the ingress load balancer."
  type        = bool
  default     = true
}

variable "load_balancer_enable_public_network" {
  description = "Enable the public network of the ingress load balancer."
  type        = bool
  default     = true
}

variable "load_balancer_algorithm_type" {
  description = "Specifies the algorithm type of the load balancer."
  type        = string
  default     = "round_robin"

  validation {
    condition     = contains(["round_robin", "least_connections"], var.load_balancer_algorithm_type)
    error_message = "load_balancer_algorithm_type must be either \"round_robin\" or \"least_connections\"."
  }
}

variable "load_balancer_health_check_interval" {
  description = "Specifies the interval at which a health check is performed. Minimum is 3s."
  type        = string
  default     = "15s"

  validation {
    condition = (
      can(regex("^[0-9]+s$", var.load_balancer_health_check_interval)) &&
      tonumber(trimsuffix(var.load_balancer_health_check_interval, "s")) >= 3
    )
    error_message = "load_balancer_health_check_interval must be a duration in seconds with a minimum of 3s, for example \"15s\"."
  }
}

variable "load_balancer_health_check_timeout" {
  description = "Specifies the timeout of a single health check. Must not be greater than the health check interval. Minimum is 1s."
  type        = string
  default     = "10s"

}

variable "load_balancer_health_check_retries" {
  description = "Specifies the number of times a health check is retried before a target is marked as unhealthy."
  type        = number
  default     = 3

  validation {
    condition     = var.load_balancer_health_check_retries >= 1 && floor(var.load_balancer_health_check_retries) == var.load_balancer_health_check_retries
    error_message = "load_balancer_health_check_retries must be a positive integer."
  }
}

variable "enable_load_balancer_monitoring" {
  description = "Enable ServiceMonitor and PrometheusRule resources for Hetzner CCM load balancer metrics. Requires Prometheus Operator CRDs."
  type        = bool
  default     = false
}

variable "exclude_agents_from_external_load_balancers" {
  description = "Add node.kubernetes.io/exclude-from-external-load-balancers=true label to agent nodes. Enable this if you use both the Terraform-managed ingress LB and CCM-managed LoadBalancer services, and want to prevent double-registration of agents to the CCM LBs. Note: This excludes agents from ALL CCM-managed LoadBalancer services, not just ingress."
  type        = bool
  default     = false

}

variable "primary_ip_pool" {
  type = object({
    enable_ipv4 = optional(bool, false)
    enable_ipv6 = optional(bool, false)
    auto_delete = optional(bool, false)
  })
  default     = {}
  description = "Module-managed Primary IP pool settings. When enabled, kube-hetzner creates and assigns one Primary IP per node for the selected IP families."

  validation {
    condition     = !var.primary_ip_pool.auto_delete || var.primary_ip_pool.enable_ipv4 || var.primary_ip_pool.enable_ipv6
    error_message = "primary_ip_pool.auto_delete has an effect only when enable_ipv4 or enable_ipv6 is true."
  }
}

variable "control_plane_nodepools" {
  description = "Control plane nodepools. Optional annotations are Kubernetes Node annotations applied once by a node-local systemd oneshot when each node joins; later map changes affect only newly created or replaced nodes and do not remove annotations from existing Nodes. Per-node annotations merge with and override nodepool annotations."
  type = list(object({
    name                  = string
    server_type           = string
    location              = string
    backups               = optional(bool)
    floating_ip           = optional(bool, false)
    floating_ip_id        = optional(number, null)
    labels                = list(string)
    annotations           = optional(map(string), {})
    hcloud_labels         = optional(map(string), {})
    taints                = list(string)
    delete_protection     = optional(bool, false)
    disable_longhorn_v2   = optional(bool, null)
    count                 = optional(number, null)
    append_random_suffix  = optional(bool, true)
    swap_size             = optional(string, "")
    zram_size             = optional(string, "")
    kubelet_args          = optional(list(string), ["kube-reserved=cpu=250m,memory=1500Mi,ephemeral-storage=1Gi", "system-reserved=cpu=250m,memory=300Mi"])
    selinux               = optional(bool, true)
    placement_group_index = optional(number, 0)
    placement_group       = optional(string, null)
    os                    = optional(string)
    os_snapshot_id        = optional(string, null)
    enable_public_ipv4    = optional(bool, true)
    enable_public_ipv6    = optional(bool, true)
    primary_ipv4_id       = optional(number, null)
    primary_ipv6_id       = optional(number, null)
    keep_disk             = optional(bool)
    join_endpoint_type    = optional(string, "private")
    extra_write_files     = optional(list(any), [])
    extra_runcmd          = optional(list(any), [])
    attached_volumes = optional(list(object({
      size              = number
      mount_path        = optional(string, null)
      filesystem        = optional(string, "ext4")
      format            = optional(bool, true)
      automount         = optional(bool, true)
      name              = optional(string, null)
      labels            = optional(map(string), {})
      delete_protection = optional(bool, null)
    })), [])
    nodes = optional(map(object({
      server_type           = optional(string)
      location              = optional(string)
      backups               = optional(bool)
      floating_ip           = optional(bool)
      floating_ip_id        = optional(number, null)
      labels                = optional(list(string))
      annotations           = optional(map(string), {})
      hcloud_labels         = optional(map(string), {})
      taints                = optional(list(string))
      delete_protection     = optional(bool, null)
      disable_longhorn_v2   = optional(bool, null)
      append_random_suffix  = optional(bool)
      swap_size             = optional(string, "")
      zram_size             = optional(string, "")
      kubelet_args          = optional(list(string), ["kube-reserved=cpu=250m,memory=1500Mi,ephemeral-storage=1Gi", "system-reserved=cpu=250m,memory=300Mi"])
      selinux               = optional(bool, true)
      placement_group_index = optional(number, null)
      placement_group       = optional(string, null)
      os                    = optional(string)
      os_snapshot_id        = optional(string, null)
      enable_public_ipv4    = optional(bool)
      enable_public_ipv6    = optional(bool)
      primary_ipv4_id       = optional(number, null)
      primary_ipv6_id       = optional(number, null)
      keep_disk             = optional(bool)
      join_endpoint_type    = optional(string, null)
      extra_write_files     = optional(list(any), [])
      extra_runcmd          = optional(list(any), [])
      attached_volumes = optional(list(object({
        size              = number
        mount_path        = optional(string, null)
        filesystem        = optional(string, "ext4")
        format            = optional(bool, true)
        automount         = optional(bool, true)
        name              = optional(string, null)
        labels            = optional(map(string), {})
        delete_protection = optional(bool, null)
      })), [])
    })))
  }))
  default = []
  validation {
    condition = length(
      [for control_plane_nodepool in var.control_plane_nodepools : control_plane_nodepool.name]
      ) == length(
      distinct(
        [for control_plane_nodepool in var.control_plane_nodepools : control_plane_nodepool.name]
      )
    )
    error_message = "Names in control_plane_nodepools must be unique."
  }

  validation {
    condition = alltrue([
      for control_plane_nodepool in var.control_plane_nodepools :
      control_plane_nodepool.os == null || control_plane_nodepool.os == "microos" || control_plane_nodepool.os == "leapmicro" || control_plane_nodepool.os == "leap-immutable"
    ])
    error_message = "The os must be one of 'microos', 'leapmicro', or 'leap-immutable'."
  }

  validation {
    condition = alltrue([
      for control_plane_nodepool in var.control_plane_nodepools :
      alltrue([
        for _, control_plane_node in coalesce(control_plane_nodepool.nodes, {}) :
        control_plane_node.os == null || control_plane_node.os == "microos" || control_plane_node.os == "leapmicro" || control_plane_node.os == "leap-immutable"
      ])
    ])
    error_message = "The node os must be one of 'microos', 'leapmicro', or 'leap-immutable'."
  }

  validation {
    condition = alltrue([
      for control_plane_nodepool in var.control_plane_nodepools :
      can(regex("^[a-z0-9]([a-z0-9-]*[a-z0-9])?$", control_plane_nodepool.name))
    ])
    error_message = "Names in control_plane_nodepools must use lowercase alphanumeric characters and dashes, and must not start or end with a dash."
  }

  validation {
    condition = alltrue(flatten([
      for control_plane_nodepool in var.control_plane_nodepools : concat(
        [
          for key, _ in control_plane_nodepool.annotations :
          length(split("/", key)) <= 2 &&
          can(regex("^(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)*/)?[A-Za-z0-9](?:[A-Za-z0-9._-]{0,61}[A-Za-z0-9])?$", key)) &&
          (length(split("/", key)) == 1 || length(split("/", key)[0]) <= 253)
        ],
        flatten([
          for _, control_plane_node in coalesce(control_plane_nodepool.nodes, {}) : [
            for key, _ in control_plane_node.annotations :
            length(split("/", key)) <= 2 &&
            can(regex("^(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)*/)?[A-Za-z0-9](?:[A-Za-z0-9._-]{0,61}[A-Za-z0-9])?$", key)) &&
            (length(split("/", key)) == 1 || length(split("/", key)[0]) <= 253)
          ]
        ])
      )
    ]))
    error_message = "control_plane_nodepools annotations keys must be valid Kubernetes qualified names: optional DNS-1123 prefix and '/', then a name of 1-63 alphanumeric, '.', '_' or '-' characters starting and ending alphanumeric."
  }

  validation {
    condition = alltrue(flatten([
      for control_plane_nodepool in var.control_plane_nodepools : concat(
        [
          for _, value in control_plane_nodepool.annotations :
          !can(regex("[\\r\\n]", value))
        ],
        flatten([
          for _, control_plane_node in coalesce(control_plane_nodepool.nodes, {}) : [
            for _, value in control_plane_node.annotations :
            !can(regex("[\\r\\n]", value))
          ]
        ])
      )
    ]))
    error_message = "control_plane_nodepools annotations values must be single-line strings without carriage returns or newlines."
  }

  validation {
    condition     = alltrue([for control_plane_nodepool in var.control_plane_nodepools : (control_plane_nodepool.count == null) != (control_plane_nodepool.nodes == null)])
    error_message = "Set either nodes or count per control_plane_nodepool, not both."
  }

  validation {
    condition = alltrue([
      for control_plane_nodepool in var.control_plane_nodepools :
      control_plane_nodepool.count == null || (
        control_plane_nodepool.count >= 0 &&
        control_plane_nodepool.count == floor(control_plane_nodepool.count)
      )
    ])
    error_message = "Each control_plane_nodepool count must be a non-negative integer."
  }

  validation {
    condition = alltrue([for control_plane_nodepool in var.control_plane_nodepools :
      alltrue([for control_plane_key, _ in coalesce(control_plane_nodepool.nodes, {}) : can(tonumber(control_plane_key)) && tonumber(control_plane_key) == floor(tonumber(control_plane_key)) && 0 <= tonumber(control_plane_key) && tonumber(control_plane_key) < 154])
    ])
    # 154 because the private ip is derived from tonumber(key) + 101. See private_ipv4 in control_planes.tf
    error_message = "The key for each individual control plane node in a nodepool must be a stable integer in the range [0, 153] cast as a string."
  }

  validation {
    condition     = length(var.control_plane_nodepools) > 0
    error_message = "At least one control plane nodepool is required. Kubernetes cannot run without control plane nodes."
  }
  validation {
    condition     = length(var.control_plane_nodepools) == 0 || sum([for v in var.control_plane_nodepools : length(coalesce(v.nodes, {})) + coalesce(v.count, 0)]) >= 1
    error_message = "At least one control plane node is required (total count across all control_plane_nodepools must be >= 1)."
  }

  validation {
    condition = (
      (length(var.control_plane_nodepools) == 0 ? 0 : sum([
        for control_plane_nodepool in var.control_plane_nodepools :
        length(coalesce(control_plane_nodepool.nodes, {})) + coalesce(control_plane_nodepool.count, 0)
      ])) == 1 ||
      (length(var.control_plane_nodepools) == 0 ? 0 : sum([
        for control_plane_nodepool in var.control_plane_nodepools :
        length(coalesce(control_plane_nodepool.nodes, {})) + coalesce(control_plane_nodepool.count, 0)
      ])) % 2 == 1
    )
    error_message = "Control plane node count must be 1 or an odd number for etcd quorum safety."
  }

  validation {
    condition = alltrue([
      for control_plane_nodepool in var.control_plane_nodepools :
      contains(["private", "public"], control_plane_nodepool.join_endpoint_type) &&
      alltrue([
        for _, control_plane_node in coalesce(control_plane_nodepool.nodes, {}) :
        control_plane_node.join_endpoint_type == null || contains(["private", "public"], control_plane_node.join_endpoint_type)
      ])
    ])
    error_message = "control_plane_nodepools join_endpoint_type must be either \"private\" or \"public\"."
  }

  validation {
    condition = alltrue([
      for control_plane_nodepool in var.control_plane_nodepools :
      (control_plane_nodepool.primary_ipv4_id == null || (control_plane_nodepool.enable_public_ipv4 && control_plane_nodepool.primary_ipv4_id > 0)) &&
      (control_plane_nodepool.primary_ipv6_id == null || (control_plane_nodepool.enable_public_ipv6 && control_plane_nodepool.primary_ipv6_id > 0)) &&
      alltrue([
        for _, control_plane_node in coalesce(control_plane_nodepool.nodes, {}) :
        (
          control_plane_node.primary_ipv4_id == null ||
          (coalesce(control_plane_node.enable_public_ipv4, control_plane_nodepool.enable_public_ipv4) && control_plane_node.primary_ipv4_id > 0)
          ) && (
          control_plane_node.primary_ipv6_id == null ||
          (coalesce(control_plane_node.enable_public_ipv6, control_plane_nodepool.enable_public_ipv6) && control_plane_node.primary_ipv6_id > 0)
        )
      ])
    ])
    error_message = "primary_ipv4_id/primary_ipv6_id values must be positive and require the matching public IP family to be enabled."
  }

  validation {
    condition = alltrue([
      for control_plane_nodepool in var.control_plane_nodepools :
      (
        control_plane_nodepool.placement_group == null ||
        control_plane_nodepool.count == null ||
        control_plane_nodepool.count <= 10
      )
    ])
    error_message = "A Hetzner spread placement group supports at most 10 servers. Split count-based control-plane nodepools with an explicit placement_group into groups of 10 or fewer."
  }

  validation {
    condition = alltrue(flatten([
      for np in var.control_plane_nodepools : concat(
        [
          for vol in coalesce(np.attached_volumes, []) : (
            vol.size >= 10 &&
            vol.size <= 10240 &&
            (
              vol.format ? (
                contains(["ext4", "xfs"], vol.filesystem) && (
                  vol.mount_path == null ? false : (
                    can(regex("^/var/[a-zA-Z0-9._-]+(/[a-zA-Z0-9._-]+)*$", vol.mount_path)) &&
                    !contains(split("/", vol.mount_path), "..") &&
                    !contains(split("/", vol.mount_path), ".")
                  )
                )
                ) : (
                vol.mount_path == null || vol.mount_path == ""
              )
            )
          )
        ],
        flatten([
          for node in values(coalesce(np.nodes, {})) : [
            for vol in coalesce(node.attached_volumes, []) : (
              vol.size >= 10 &&
              vol.size <= 10240 &&
              (
                vol.format ? (
                  contains(["ext4", "xfs"], vol.filesystem) && (
                    vol.mount_path == null ? false : (
                      can(regex("^/var/[a-zA-Z0-9._-]+(/[a-zA-Z0-9._-]+)*$", vol.mount_path)) &&
                      !contains(split("/", vol.mount_path), "..") &&
                      !contains(split("/", vol.mount_path), ".")
                    )
                  )
                  ) : (
                  vol.mount_path == null || vol.mount_path == ""
                )
              )
            )
          ]
        ])
      )
    ]))
    error_message = "Each attached_volumes entry in control_plane_nodepools must have size between 10 and 10240 GB; formatted volumes (format = true) require filesystem in [ext4,xfs] and a mount_path under /var without '.' or '..', while raw block volumes (format = false) must omit mount_path."
  }

  validation {
    condition = alltrue(flatten([
      for np in var.control_plane_nodepools : concat(
        [
          can(regex("^$|[1-9][0-9]{0,3}(G|M)$", np.swap_size)),
          can(regex("^$|[1-9][0-9]{0,3}(G|M)$", np.zram_size))
        ],
        flatten([
          for node in values(coalesce(np.nodes, {})) : [
            can(regex("^$|[1-9][0-9]{0,3}(G|M)$", node.swap_size)),
            can(regex("^$|[1-9][0-9]{0,3}(G|M)$", node.zram_size))
          ]
        ])
      )
    ]))
    error_message = "control_plane_nodepools swap_size and zram_size must be empty or match sizes like 512M, 1G, or 32G."
  }
}

variable "agent_nodepools" {
  description = "Agent nodepools. Optional annotations are Kubernetes Node annotations applied once by a node-local systemd oneshot when each node joins; later map changes affect only newly created or replaced nodes and do not remove annotations from existing Nodes. Per-node annotations merge with and override nodepool annotations."
  type = list(object({
    name                  = string
    server_type           = string
    location              = string
    backups               = optional(bool)
    floating_ip           = optional(bool)
    floating_ip_type      = optional(string, "ipv4")
    floating_ip_id        = optional(number, null)
    floating_ip_rdns      = optional(string, null)
    labels                = list(string)
    annotations           = optional(map(string), {})
    hcloud_labels         = optional(map(string), {})
    extra_firewall_ids    = optional(list(number), [])
    taints                = list(string)
    longhorn_volume_size  = optional(number)
    longhorn_mount_path   = optional(string, "/var/longhorn")
    disable_longhorn_v2   = optional(bool, false)
    delete_protection     = optional(bool, false)
    append_random_suffix  = optional(bool, true)
    swap_size             = optional(string, "")
    zram_size             = optional(string, "")
    kubelet_args          = optional(list(string), ["kube-reserved=cpu=50m,memory=300Mi,ephemeral-storage=1Gi", "system-reserved=cpu=250m,memory=300Mi"])
    selinux               = optional(bool, true)
    placement_group_index = optional(number, 0)
    placement_group       = optional(string, null)
    subnet_ip_range       = optional(string, null)
    os                    = optional(string)
    os_snapshot_id        = optional(string, null)
    count                 = optional(number, null)
    enable_public_ipv4    = optional(bool, true)
    enable_public_ipv6    = optional(bool, true)
    primary_ipv4_id       = optional(number, null)
    primary_ipv6_id       = optional(number, null)
    network_id            = optional(number, null)
    network_scope         = optional(string, null)
    keep_disk             = optional(bool)
    join_endpoint_type    = optional(string, "private")
    extra_write_files     = optional(list(any), [])
    extra_runcmd          = optional(list(any), [])
    attached_volumes = optional(list(object({
      size              = number
      mount_path        = optional(string, null)
      filesystem        = optional(string, "ext4")
      format            = optional(bool, true)
      automount         = optional(bool, true)
      name              = optional(string, null)
      labels            = optional(map(string), {})
      delete_protection = optional(bool, null)
    })), [])
    nodes = optional(map(object({
      server_type               = optional(string)
      location                  = optional(string)
      backups                   = optional(bool)
      floating_ip               = optional(bool)
      floating_ip_type          = optional(string, null)
      floating_ip_id            = optional(number, null)
      floating_ip_rdns          = optional(string, null)
      labels                    = optional(list(string))
      annotations               = optional(map(string), {})
      hcloud_labels             = optional(map(string), {})
      extra_firewall_ids        = optional(list(number), [])
      taints                    = optional(list(string))
      longhorn_volume_size      = optional(number)
      longhorn_mount_path       = optional(string, null)
      disable_longhorn_v2       = optional(bool, null)
      delete_protection         = optional(bool, null)
      append_random_suffix      = optional(bool)
      swap_size                 = optional(string, "")
      zram_size                 = optional(string, "")
      kubelet_args              = optional(list(string), ["kube-reserved=cpu=50m,memory=300Mi,ephemeral-storage=1Gi", "system-reserved=cpu=250m,memory=300Mi"])
      selinux                   = optional(bool, true)
      placement_group_index     = optional(number, null)
      placement_group           = optional(string, null)
      append_index_to_node_name = optional(bool, true)
      os                        = optional(string)
      os_snapshot_id            = optional(string, null)
      enable_public_ipv4        = optional(bool)
      enable_public_ipv6        = optional(bool)
      primary_ipv4_id           = optional(number, null)
      primary_ipv6_id           = optional(number, null)
      network_id                = optional(number)
      network_scope             = optional(string, null)
      keep_disk                 = optional(bool)
      join_endpoint_type        = optional(string, null)
      extra_write_files         = optional(list(any), [])
      extra_runcmd              = optional(list(any), [])
      attached_volumes = optional(list(object({
        size              = number
        mount_path        = optional(string, null)
        filesystem        = optional(string, "ext4")
        format            = optional(bool, true)
        automount         = optional(bool, true)
        name              = optional(string, null)
        labels            = optional(map(string), {})
        delete_protection = optional(bool, null)
      })), [])
    })))
  }))
  default = []

  validation {
    condition = length(
      [for agent_nodepool in var.agent_nodepools : agent_nodepool.name]
      ) == length(
      distinct(
        [for agent_nodepool in var.agent_nodepools : agent_nodepool.name]
      )
    )
    error_message = "Names in agent_nodepools must be unique."
  }

  validation {
    condition = alltrue(flatten([
      for agent_nodepool in var.agent_nodepools : concat(
        [for firewall_id in agent_nodepool.extra_firewall_ids : firewall_id > 0 && firewall_id == floor(firewall_id)],
        flatten([
          for agent_node in values(coalesce(agent_nodepool.nodes, {})) : [
            for firewall_id in agent_node.extra_firewall_ids : firewall_id > 0 && firewall_id == floor(firewall_id)
          ]
        ])
      )
    ]))
    error_message = "agent_nodepools extra_firewall_ids values must be positive integer Hetzner Firewall IDs."
  }

  validation {
    condition = alltrue([
      for agent_nodepool in var.agent_nodepools :
      agent_nodepool.os == null || agent_nodepool.os == "microos" || agent_nodepool.os == "leapmicro" || agent_nodepool.os == "leap-immutable"
    ])
    error_message = <<-EOF
    Invalid 'os' value at the nodepool level. The 'os' for each 'agent_nodepool' must be one of 'microos', 'leapmicro', or 'leap-immutable'.
    Please correct the nodepool 'os' value.
    EOF
  }

  validation {
    condition = alltrue([
      for agent_nodepool in var.agent_nodepools :
      alltrue([
        for _, agent_node in coalesce(agent_nodepool.nodes, {}) :
        agent_node.os == null || agent_node.os == "microos" || agent_node.os == "leapmicro" || agent_node.os == "leap-immutable"
      ])
    ])
    error_message = <<-EOF
    Invalid 'os' value at the node level. Each node's 'os' within a nodepool must be one of 'microos', 'leapmicro', 'leap-immutable', or unset.
    Please correct any invalid node 'os' values.
    EOF
  }

  validation {
    condition = alltrue([
      for agent_nodepool in var.agent_nodepools :
      can(regex("^[a-z0-9]([a-z0-9-]*[a-z0-9])?$", agent_nodepool.name))
    ])
    error_message = "Names in agent_nodepools must use lowercase alphanumeric characters and dashes, and must not start or end with a dash."
  }

  validation {
    condition = alltrue(flatten([
      for agent_nodepool in var.agent_nodepools : concat(
        [
          for key, _ in agent_nodepool.annotations :
          length(split("/", key)) <= 2 &&
          can(regex("^(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)*/)?[A-Za-z0-9](?:[A-Za-z0-9._-]{0,61}[A-Za-z0-9])?$", key)) &&
          (length(split("/", key)) == 1 || length(split("/", key)[0]) <= 253)
        ],
        flatten([
          for _, agent_node in coalesce(agent_nodepool.nodes, {}) : [
            for key, _ in agent_node.annotations :
            length(split("/", key)) <= 2 &&
            can(regex("^(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)*/)?[A-Za-z0-9](?:[A-Za-z0-9._-]{0,61}[A-Za-z0-9])?$", key)) &&
            (length(split("/", key)) == 1 || length(split("/", key)[0]) <= 253)
          ]
        ])
      )
    ]))
    error_message = "agent_nodepools annotations keys must be valid Kubernetes qualified names: optional DNS-1123 prefix and '/', then a name of 1-63 alphanumeric, '.', '_' or '-' characters starting and ending alphanumeric."
  }

  validation {
    condition = alltrue(flatten([
      for agent_nodepool in var.agent_nodepools : concat(
        [
          for _, value in agent_nodepool.annotations :
          !can(regex("[\\r\\n]", value))
        ],
        flatten([
          for _, agent_node in coalesce(agent_nodepool.nodes, {}) : [
            for _, value in agent_node.annotations :
            !can(regex("[\\r\\n]", value))
          ]
        ])
      )
    ]))
    error_message = "agent_nodepools annotations values must be single-line strings without carriage returns or newlines."
  }

  validation {
    condition = alltrue([
      for agent_nodepool in var.agent_nodepools :
      contains(["ipv4", "ipv6"], coalesce(agent_nodepool.floating_ip_type, "ipv4")) &&
      alltrue([
        for _, agent_node in coalesce(agent_nodepool.nodes, {}) :
        agent_node.floating_ip_type == null || contains(["ipv4", "ipv6"], agent_node.floating_ip_type)
      ])
    ])
    error_message = "floating_ip_type must be either \"ipv4\" or \"ipv6\" at nodepool and node level."
  }

  validation {
    condition     = alltrue([for agent_nodepool in var.agent_nodepools : (agent_nodepool.count == null) != (agent_nodepool.nodes == null)])
    error_message = "Set either nodes or count per agent_nodepool, not both."
  }

  validation {
    condition = alltrue([
      for agent_nodepool in var.agent_nodepools :
      agent_nodepool.count == null || (
        agent_nodepool.count >= 0 &&
        agent_nodepool.count == floor(agent_nodepool.count)
      )
    ])
    error_message = "Each agent_nodepool count must be a non-negative integer."
  }

  validation {
    condition = alltrue([for agent_nodepool in var.agent_nodepools :
      alltrue([for agent_key, agent_node in coalesce(agent_nodepool.nodes, {}) : can(tonumber(agent_key)) && tonumber(agent_key) == floor(tonumber(agent_key)) && 0 <= tonumber(agent_key) && tonumber(agent_key) < 154])
    ])
    # 154 because the private ip is derived from tonumber(key) + 101. See private_ipv4 in agents.tf
    error_message = "The key for each individual node in a nodepool must be a stable integer in the range [0, 153] cast as a string."
  }

  validation {
    condition = alltrue([
      for network_id in distinct([
        for agent_nodepool in var.agent_nodepools :
        agent_nodepool.network_scope == "primary" ? 0 : coalesce(agent_nodepool.network_id, 0)
      ]) :
      sum([
        for agent_nodepool in var.agent_nodepools :
        (agent_nodepool.network_scope == "primary" ? 0 : coalesce(agent_nodepool.network_id, 0)) == network_id ? (length(coalesce(agent_nodepool.nodes, {})) + coalesce(agent_nodepool.count, 0)) : 0
      ]) <= 100
    ])
    error_message = "Each Hetzner private network supports at most 100 attached servers. Use different network_id values to spread larger clusters."
  }

  validation {
    condition = alltrue([
      for agent_nodepool in var.agent_nodepools :
      (agent_nodepool.network_id == null || (agent_nodepool.network_id > 0 && floor(agent_nodepool.network_id) == agent_nodepool.network_id)) &&
      alltrue([
        for _, agent_node in coalesce(agent_nodepool.nodes, {}) :
        agent_node.network_id == null || (agent_node.network_id > 0 && floor(agent_node.network_id) == agent_node.network_id)
      ])
    ])
    error_message = "agent_nodepools network_id values must be null/omitted for the primary kube-hetzner network or positive integer Hetzner Network IDs."
  }

  validation {
    condition = alltrue([
      for agent_nodepool in var.agent_nodepools :
      (agent_nodepool.network_scope == null || contains(["primary", "external"], agent_nodepool.network_scope)) &&
      alltrue([
        for _, agent_node in coalesce(agent_nodepool.nodes, {}) :
        agent_node.network_scope == null || contains(["primary", "external"], agent_node.network_scope)
      ])
    ])
    error_message = "agent_nodepools network_scope must be null/omitted or one of: primary, external."
  }

  validation {
    condition = alltrue([
      for agent_nodepool in var.agent_nodepools :
      (agent_nodepool.network_scope != "primary" || agent_nodepool.network_id == null) &&
      (agent_nodepool.network_scope != "external" || agent_nodepool.network_id != null) &&
      alltrue([
        for _, agent_node in coalesce(agent_nodepool.nodes, {}) :
        (try(coalesce(agent_node.network_scope, agent_nodepool.network_scope), null) != "primary" || agent_node.network_id == null) &&
        (try(coalesce(agent_node.network_scope, agent_nodepool.network_scope), null) != "external" || try(coalesce(agent_node.network_id, agent_nodepool.network_id), null) != null)
      ])
    ])
    error_message = "agent_nodepools network_scope=\"primary\" must not set network_id, and network_scope=\"external\" requires network_id."
  }

  validation {
    condition = alltrue([
      for agent_nodepool in var.agent_nodepools :
      contains(["private", "public"], agent_nodepool.join_endpoint_type) &&
      alltrue([
        for _, agent_node in coalesce(agent_nodepool.nodes, {}) :
        agent_node.join_endpoint_type == null || contains(["private", "public"], agent_node.join_endpoint_type)
      ])
    ])
    error_message = "agent_nodepools join_endpoint_type must be either \"private\" or \"public\"."
  }

  validation {
    condition = alltrue([
      for agent_nodepool in var.agent_nodepools :
      (agent_nodepool.primary_ipv4_id == null || (agent_nodepool.enable_public_ipv4 && agent_nodepool.primary_ipv4_id > 0)) &&
      (agent_nodepool.primary_ipv6_id == null || (agent_nodepool.enable_public_ipv6 && agent_nodepool.primary_ipv6_id > 0)) &&
      alltrue([
        for _, agent_node in coalesce(agent_nodepool.nodes, {}) :
        (
          agent_node.primary_ipv4_id == null ||
          (coalesce(agent_node.enable_public_ipv4, agent_nodepool.enable_public_ipv4) && agent_node.primary_ipv4_id > 0)
          ) && (
          agent_node.primary_ipv6_id == null ||
          (coalesce(agent_node.enable_public_ipv6, agent_nodepool.enable_public_ipv6) && agent_node.primary_ipv6_id > 0)
        )
      ])
    ])
    error_message = "primary_ipv4_id/primary_ipv6_id values must be positive and require the matching public IP family to be enabled."
  }

  validation {
    condition = alltrue([
      for agent_nodepool in var.agent_nodepools :
      (
        agent_nodepool.placement_group == null ||
        agent_nodepool.count == null ||
        agent_nodepool.count <= 10
      )
    ])
    error_message = "A Hetzner spread placement group supports at most 10 servers. Split count-based agent nodepools with an explicit placement_group into groups of 10 or fewer."
  }

  validation {
    condition = alltrue(flatten([
      for np in var.agent_nodepools : concat(
        [
          can(regex("^/var/[a-zA-Z0-9._-]+(/[a-zA-Z0-9._-]+)*$", np.longhorn_mount_path)) &&
          !contains(split("/", np.longhorn_mount_path), "..") &&
          !contains(split("/", np.longhorn_mount_path), ".")
        ],
        [
          for node in values(coalesce(np.nodes, {})) : (
            node.longhorn_mount_path == null || (
              can(regex("^/var/[a-zA-Z0-9._-]+(/[a-zA-Z0-9._-]+)*$", node.longhorn_mount_path)) &&
              !contains(split("/", node.longhorn_mount_path), "..") &&
              !contains(split("/", node.longhorn_mount_path), ".")
            )
          )
        ]
      )
    ]))
    error_message = "Each longhorn_mount_path must be a valid, absolute path within a subdirectory of '/var/', not contain '.' or '..' components, and not end with a slash. This applies to both nodepool-level and node-level settings."
  }

  validation {
    condition = alltrue([
      for np in var.agent_nodepools : (
        (
          coalesce(np.floating_ip, false) ?
          (coalesce(np.floating_ip_type, "ipv4") == "ipv4" ? np.enable_public_ipv4 : np.enable_public_ipv6)
          : true
        ) &&
        alltrue([
          for _, node in coalesce(np.nodes, {}) : (
            coalesce(node.floating_ip, np.floating_ip, false) ?
            (
              coalesce(node.floating_ip_type, np.floating_ip_type, "ipv4") == "ipv4" ?
              coalesce(node.enable_public_ipv4, np.enable_public_ipv4) :
              coalesce(node.enable_public_ipv6, np.enable_public_ipv6)
            )
            : true
          )
        ])
      )
    ])
    error_message = "floating_ip_type requires the matching public IP family to be enabled on the nodepool."
  }

  validation {
    condition = alltrue(flatten([
      for np in var.agent_nodepools : concat(
        [
          np.longhorn_volume_size == null || (np.longhorn_volume_size >= 10 && np.longhorn_volume_size <= 10240)
        ],
        [
          for node in values(coalesce(np.nodes, {})) :
          node.longhorn_volume_size == null || (node.longhorn_volume_size >= 10 && node.longhorn_volume_size <= 10240)
        ]
      )
    ]))
    error_message = "longhorn_volume_size must be null or between 10 and 10240 GB at nodepool and node level."
  }

  validation {
    condition = alltrue(flatten([
      for np in var.agent_nodepools : concat(
        [
          can(regex("^$|[1-9][0-9]{0,3}(G|M)$", np.swap_size)),
          can(regex("^$|[1-9][0-9]{0,3}(G|M)$", np.zram_size))
        ],
        flatten([
          for node in values(coalesce(np.nodes, {})) : [
            can(regex("^$|[1-9][0-9]{0,3}(G|M)$", node.swap_size)),
            can(regex("^$|[1-9][0-9]{0,3}(G|M)$", node.zram_size))
          ]
        ])
      )
    ]))
    error_message = "agent_nodepools swap_size and zram_size must be empty or match sizes like 512M, 1G, or 32G."
  }

  validation {
    condition = alltrue(flatten([
      for np in var.agent_nodepools : concat(
        [
          for vol in coalesce(np.attached_volumes, []) : (
            vol.size >= 10 &&
            vol.size <= 10240 &&
            (
              vol.format ? (
                contains(["ext4", "xfs"], vol.filesystem) && (
                  vol.mount_path == null ? false : (
                    can(regex("^/var/[a-zA-Z0-9._-]+(/[a-zA-Z0-9._-]+)*$", vol.mount_path)) &&
                    !contains(split("/", vol.mount_path), "..") &&
                    !contains(split("/", vol.mount_path), ".")
                  )
                )
                ) : (
                vol.mount_path == null || vol.mount_path == ""
              )
            )
          )
        ],
        flatten([
          for node in values(coalesce(np.nodes, {})) : [
            for vol in coalesce(node.attached_volumes, []) : (
              vol.size >= 10 &&
              vol.size <= 10240 &&
              (
                vol.format ? (
                  contains(["ext4", "xfs"], vol.filesystem) && (
                    vol.mount_path == null ? false : (
                      can(regex("^/var/[a-zA-Z0-9._-]+(/[a-zA-Z0-9._-]+)*$", vol.mount_path)) &&
                      !contains(split("/", vol.mount_path), "..") &&
                      !contains(split("/", vol.mount_path), ".")
                    )
                  )
                  ) : (
                  vol.mount_path == null || vol.mount_path == ""
                )
              )
            )
          ]
        ])
      )
    ]))
    error_message = "Each attached_volumes entry in agent_nodepools must have size between 10 and 10240 GB; formatted volumes (format = true) require filesystem in [ext4,xfs] and a mount_path under /var without '.' or '..', while raw block volumes (format = false) must omit mount_path."
  }

}

variable "agent_drain_on_destroy" {
  description = "Optional destroy-time guard for static agent nodes (#2299). Default null creates zero extra resources (zero diff on existing clusters). When set with enabled = true, scaling down or replacing a static agent node first acquires an exclusive lock on the first control plane, cordons the node, optionally disables Longhorn scheduling and waits for replica eviction, runs a PodDisruptionBudget-respecting kubectl drain, and optionally deletes the Kubernetes Node object — failing closed before Terraform destroys the server or attached volumes. To disarm safely before a full cluster destroy or before removing this block while the first control plane is SSH-reachable, first apply with agent_drain_on_destroy = { enabled = false } (in-place update, no drain), then destroy or set back to null; if SSH itself is unreachable, remove the drain guards from state with 'terraform state rm'."
  nullable    = true
  default     = null
  type = object({
    enabled         = optional(bool, false)
    timeout_seconds = optional(number, 300)
    evict_longhorn  = optional(bool, true)
    delete_node     = optional(bool, true)
  })

  validation {
    condition     = var.agent_drain_on_destroy == null ? true : (coalesce(var.agent_drain_on_destroy.timeout_seconds, 300) >= 30 && coalesce(var.agent_drain_on_destroy.timeout_seconds, 300) <= 3600 && floor(coalesce(var.agent_drain_on_destroy.timeout_seconds, 300)) == coalesce(var.agent_drain_on_destroy.timeout_seconds, 300))
    error_message = "agent_drain_on_destroy.timeout_seconds must be an integer between 30 and 3600."
  }
}

variable "persistent_volumes" {
  description = "Optional map of standalone Hetzner Cloud Volumes decoupled from server lifecycle (#2299). Default {} creates zero extra resources (zero diff on existing clusters). Each map key is a stable storage slot whose underlying hcloud_volume (with delete_protection = true by default; set delete_protection = false and apply before intentionally deleting a volume) survives agent server replacement, nodepool retirement, cross-architecture migration, or temporary detachment (attach_to = null). Attachments are managed separately via hcloud_volume_attachment. Supports formatted ext4/xfs volumes mounted by filesystem UUID (never reformatted on re-attach, with online filesystem growth) and raw Longhorn V2 SPDK block disks (format = false, longhorn_v2_disk = true)."
  type = map(object({
    size     = number
    location = string
    attach_to = optional(object({
      nodepool   = string
      node_index = string
    }), null)
    format            = optional(bool, true)
    filesystem        = optional(string, "ext4")
    mount_path        = optional(string, null)
    longhorn_v2_disk  = optional(bool, false)
    delete_protection = optional(bool, true)
    name              = optional(string, null)
    labels            = optional(map(string), {})
  }))
  default  = {}
  nullable = false

  validation {
    condition = alltrue([
      for slot_key, _ in var.persistent_volumes :
      can(regex("^[a-z0-9]([-a-z0-9]*[a-z0-9])?$", slot_key)) && length(slot_key) <= 40
    ])
    error_message = "Each persistent_volumes map key must be a lowercase DNS-safe slot name (a-z, 0-9, '-', starting/ending with alphanumeric) up to 40 characters."
  }

  validation {
    condition = alltrue([
      for vol in values(var.persistent_volumes) :
      vol.size != null ? (vol.size >= 10 && vol.size <= 10240 && floor(vol.size) == vol.size) : false
    ])
    error_message = "Each persistent_volumes entry must have an integer size between 10 and 10240 GB."
  }

  validation {
    condition = alltrue([
      for vol in values(var.persistent_volumes) :
      vol.location != null ? contains(["fsn1", "hel1", "nbg1", "ash", "hil", "sin"], vol.location) : false
    ])
    error_message = "Each persistent_volumes entry location must be a supported Hetzner Cloud location: fsn1, hel1, nbg1, ash, hil, sin."
  }

  validation {
    condition = alltrue([
      for vol in values(var.persistent_volumes) :
      vol.attach_to == null ? true : ((vol.attach_to.nodepool != null && vol.attach_to.node_index != null) ? (trimspace(vol.attach_to.nodepool) != "" && can(regex("^[0-9]+$", trimspace(vol.attach_to.node_index)))) : false)
    ])
    error_message = "When persistent_volumes[*].attach_to is set, nodepool must be non-empty and node_index must be a non-negative integer string (e.g. \"0\")."
  }

  validation {
    condition = alltrue([
      for vol in values(var.persistent_volumes) :
      (vol.format == null || vol.longhorn_v2_disk == null) ? false : (vol.format ? ((vol.filesystem != null ? contains(["ext4", "xfs"], vol.filesystem) : false) && !vol.longhorn_v2_disk && (vol.mount_path == null ? true : (can(regex("^/var/[a-zA-Z0-9._-]+(/[a-zA-Z0-9._-]+)*$", vol.mount_path)) && !contains(split("/", vol.mount_path), "..") && !contains(split("/", vol.mount_path), ".")))) : (vol.mount_path == null || vol.mount_path == ""))
    ])
    error_message = "Formatted persistent_volumes (format = true) require filesystem in [ext4, xfs], longhorn_v2_disk = false, and mount_path omitted (defaults to /var/longhorn) or a safe absolute path under /var without '.' or '..'. Raw block persistent_volumes (format = false) must omit mount_path."
  }

  validation {
    condition = alltrue([
      for vol in values(var.persistent_volumes) :
      vol.name == null ? true : can(regex("^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$", trimspace(vol.name)))
    ])
    error_message = "When persistent_volumes[*].name is set, it must be 1 to 64 characters starting with an alphanumeric character and containing only letters, digits, '.', '_', or '-'."
  }

  validation {
    condition = length([
      for vol in values(var.persistent_volumes) : trimspace(vol.name)
      if vol.name != null
      ]) == length(distinct([
        for vol in values(var.persistent_volumes) : trimspace(vol.name)
        if vol.name != null
    ]))
    error_message = "Explicit persistent_volumes[*].name values must be unique across all slots."
  }
}

variable "cluster_autoscaler_image" {
  type        = string
  default     = "registry.k8s.io/autoscaling/cluster-autoscaler"
  description = "Image of Kubernetes Cluster Autoscaler for Hetzner Cloud to be used."
}

variable "cluster_autoscaler_version" {
  type        = string
  default     = "v1.34.6"
  description = "Version of Kubernetes Cluster Autoscaler for Hetzner Cloud. Should be aligned with Kubernetes version. Available versions for the official image can be found at https://explore.ggcr.dev/?repo=registry.k8s.io%2Fautoscaling%2Fcluster-autoscaler."
}

variable "cluster_autoscaler_log_level" {
  description = "Verbosity level of the logs for cluster-autoscaler"
  type        = number
  default     = 4

  validation {
    condition     = var.cluster_autoscaler_log_level >= 0 && var.cluster_autoscaler_log_level <= 5
    error_message = "The log level must be between 0 and 5."
  }
}

variable "cluster_autoscaler_log_to_stderr" {
  description = "Determines whether to log to stderr or not"
  type        = bool
  default     = true
}

variable "cluster_autoscaler_stderr_threshold" {
  description = "Severity level above which logs are sent to stderr instead of stdout"
  type        = string
  default     = "INFO"

  validation {
    condition     = var.cluster_autoscaler_stderr_threshold == "INFO" || var.cluster_autoscaler_stderr_threshold == "WARNING" || var.cluster_autoscaler_stderr_threshold == "ERROR" || var.cluster_autoscaler_stderr_threshold == "FATAL"
    error_message = "The stderr threshold must be one of the following: INFO, WARNING, ERROR, FATAL."
  }
}

variable "cluster_autoscaler_extra_args" {
  type        = list(string)
  default     = []
  description = "Extra arguments for the Cluster Autoscaler deployment."

  validation {
    condition = alltrue([
      for arg in var.cluster_autoscaler_extra_args :
      !startswith(arg, "--v=") &&
      !startswith(arg, "--logtostderr") &&
      !startswith(arg, "--stderrthreshold") &&
      !startswith(arg, "--cloud-provider") &&
      !startswith(arg, "--nodes") &&
      !startswith(arg, "--leader-elect-resource-name") &&
      !startswith(arg, "--status-config-map-name")
    ])
    error_message = "cluster_autoscaler_extra_args must not include arguments managed by the module: --v, --logtostderr, --stderrthreshold, --cloud-provider, --nodes, --leader-elect-resource-name, or --status-config-map-name."
  }
}

variable "cluster_autoscaler_tolerations" {
  description = "Additional tolerations to append to the cluster-autoscaler deployment."
  type = list(object({
    key               = optional(string)
    operator          = optional(string)
    value             = optional(string)
    effect            = optional(string)
    tolerationSeconds = optional(number)
  }))
  default = []
}

variable "cluster_autoscaler_server_creation_timeout" {
  type        = number
  default     = 15
  description = "Timeout (in minutes) until which a newly created server/node has to become available before giving up and destroying it."
}

variable "cluster_autoscaler_snapshot_selection" {
  type        = string
  default     = "id"
  description = "How the Cluster Autoscaler picks the OS snapshot for new nodes. \"id\" pins the plan-time snapshot. \"latest\" selects the newest available matching OS/distro snapshot at each server create, without a Terraform apply gate. Requires label-based snapshots for every configured autoscaler architecture, including dormant pools. Keep known-good snapshots for rollback; no match fails scale-up. Static nodes keep plan-time IDs."

  validation {
    condition     = contains(["id", "latest"], var.cluster_autoscaler_snapshot_selection)
    error_message = "cluster_autoscaler_snapshot_selection must be \"id\" or \"latest\"."
  }
}

variable "cluster_autoscaler_replicas" {
  type        = number
  default     = 1
  description = "Number of replicas for the cluster autoscaler deployment. Multiple replicas use leader election for HA."

  validation {
    condition     = var.cluster_autoscaler_replicas >= 1 && floor(var.cluster_autoscaler_replicas) == var.cluster_autoscaler_replicas
    error_message = "Number of cluster autoscaler replicas must be a positive integer."
  }
}

variable "cluster_autoscaler_resource_limits" {
  type        = bool
  default     = true
  description = "Should cluster autoscaler enable default resource requests and limits. Default values are requests: 10m & 64Mi and limits: 100m & 300Mi."
}

variable "cluster_autoscaler_resource_values" {
  type = object({
    requests = object({
      cpu    = string
      memory = string
    })
    limits = object({
      cpu    = string
      memory = string
    })
  })
  default = {
    requests = {
      cpu    = "10m"
      memory = "64Mi"
    }
    limits = {
      cpu    = "100m"
      memory = "300Mi"
    }
  }
  description = "Requests and limits for Cluster Autoscaler."
}

variable "cluster_autoscaler_metrics_firewall_source" {
  type        = list(string)
  default     = []
  description = "Optional source CIDRs allowed to scrape cluster-autoscaler metrics through NodePort 30085 (maps to pod port 8085)."

}

variable "autoscaler_nodepools" {
  description = "Cluster autoscaler nodepools. Optional annotations are Kubernetes Node annotations applied once by autoscaler node cloud-init when each node joins; later map changes affect only newly created or replaced autoscaler nodes and do not remove annotations from existing Nodes."
  type = list(object({
    name               = string
    server_type        = string
    location           = string
    min_nodes          = number
    max_nodes          = number
    labels             = optional(map(string), {})
    annotations        = optional(map(string), {})
    server_labels      = optional(map(string), {})
    kubelet_args       = optional(list(string), ["kube-reserved=cpu=50m,memory=300Mi,ephemeral-storage=1Gi", "system-reserved=cpu=250m,memory=300Mi"])
    os                 = optional(string)
    network_id         = optional(number, null)
    network_scope      = optional(string, null)
    subnet_ip_range    = optional(string, null)
    join_endpoint_type = optional(string, null)
    taints = optional(list(object({
      key    = string
      value  = string
      effect = string
    })), [])
    swap_size           = optional(string, "")
    zram_size           = optional(string, "")
    disable_longhorn_v2 = optional(bool, false)
    extra_write_files   = optional(list(any), [])
    extra_runcmd        = optional(list(any), [])
  }))
  default = []

  validation {
    condition = alltrue([
      for autoscaler_nodepool in var.autoscaler_nodepools :
      autoscaler_nodepool.os == null || autoscaler_nodepool.os == "microos" || autoscaler_nodepool.os == "leapmicro" || autoscaler_nodepool.os == "leap-immutable"
    ])
    error_message = <<-EOF
    Invalid 'os' value at the autoscaler nodepool level. The 'os' for each 'autoscaler_nodepool' must be one of 'microos', 'leapmicro', or 'leap-immutable'.
    Please correct the autoscaler nodepool 'os' value.
    EOF
  }

  validation {
    condition = (
      length(compact([
        for autoscaler_nodepool in var.autoscaler_nodepools : autoscaler_nodepool.os
      ])) == 0 ||
      length(compact([
        for autoscaler_nodepool in var.autoscaler_nodepools : autoscaler_nodepool.os
      ])) == length(var.autoscaler_nodepools)
    )
    error_message = "Set os explicitly on every autoscaler_nodepool, or omit os on every autoscaler_nodepool so the module can choose one effective OS."
  }

  validation {
    condition = length(distinct(compact([
      for autoscaler_nodepool in var.autoscaler_nodepools : autoscaler_nodepool.os
    ]))) <= 1
    error_message = "All autoscaler_nodepools with explicit os must use the same value."
  }

  validation {
    condition = length(
      [for autoscaler_nodepool in var.autoscaler_nodepools : autoscaler_nodepool.name]
      ) == length(
      distinct(
        [for autoscaler_nodepool in var.autoscaler_nodepools : autoscaler_nodepool.name]
      )
    )
    error_message = "Names in autoscaler_nodepools must be unique."
  }

  validation {
    condition = alltrue([
      for autoscaler_nodepool in var.autoscaler_nodepools :
      can(regex("^[a-z0-9]([a-z0-9-]*[a-z0-9])?$", autoscaler_nodepool.name))
    ])
    error_message = "Names in autoscaler_nodepools must use lowercase alphanumeric characters and dashes, and must not start or end with a dash."
  }

  validation {
    condition = alltrue(flatten([
      for autoscaler_nodepool in var.autoscaler_nodepools : [
        for key, _ in autoscaler_nodepool.annotations :
        length(split("/", key)) <= 2 &&
        can(regex("^(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)*/)?[A-Za-z0-9](?:[A-Za-z0-9._-]{0,61}[A-Za-z0-9])?$", key)) &&
        (length(split("/", key)) == 1 || length(split("/", key)[0]) <= 253)
      ]
    ]))
    error_message = "autoscaler_nodepools annotations keys must be valid Kubernetes qualified names: optional DNS-1123 prefix and '/', then a name of 1-63 alphanumeric, '.', '_' or '-' characters starting and ending alphanumeric."
  }

  validation {
    condition = alltrue(flatten([
      for autoscaler_nodepool in var.autoscaler_nodepools : [
        for _, value in autoscaler_nodepool.annotations :
        !can(regex("[\\r\\n]", value))
      ]
    ]))
    error_message = "autoscaler_nodepools annotations values must be single-line strings without carriage returns or newlines."
  }

  validation {
    condition = alltrue([
      for autoscaler_nodepool in var.autoscaler_nodepools :
      autoscaler_nodepool.min_nodes >= 0 &&
      autoscaler_nodepool.max_nodes >= 0 &&
      autoscaler_nodepool.min_nodes == floor(autoscaler_nodepool.min_nodes) &&
      autoscaler_nodepool.max_nodes == floor(autoscaler_nodepool.max_nodes) &&
      autoscaler_nodepool.min_nodes <= autoscaler_nodepool.max_nodes
    ])
    error_message = "Each autoscaler_nodepool must define non-negative integer min_nodes/max_nodes with min_nodes <= max_nodes."
  }

  validation {
    condition = alltrue(flatten([
      for autoscaler_nodepool in var.autoscaler_nodepools : [
        for autoscaler_taint in autoscaler_nodepool.taints :
        contains(["NoSchedule", "PreferNoSchedule", "NoExecute"], autoscaler_taint.effect)
      ]
    ]))
    error_message = "Each autoscaler taint effect must be one of: NoSchedule, PreferNoSchedule, NoExecute."
  }

  validation {
    condition = alltrue([
      for autoscaler_nodepool in var.autoscaler_nodepools :
      can(regex("^$|[1-9][0-9]{0,3}(G|M)$", autoscaler_nodepool.swap_size))
    ])
    error_message = "Each autoscaler_nodepool swap_size must be empty or match sizes like 512M, 1G, or 32G."
  }

  validation {
    condition = alltrue([
      for autoscaler_nodepool in var.autoscaler_nodepools :
      can(regex("^$|[1-9][0-9]{0,3}(G|M)$", autoscaler_nodepool.zram_size))
    ])
    error_message = "Each autoscaler_nodepool zram_size must be empty or match sizes like 512M, 1G, or 32G."
  }

  validation {
    condition = alltrue([
      for autoscaler_nodepool in var.autoscaler_nodepools :
      autoscaler_nodepool.network_id == null || (autoscaler_nodepool.network_id > 0 && floor(autoscaler_nodepool.network_id) == autoscaler_nodepool.network_id)
    ])
    error_message = "autoscaler_nodepools network_id values must be null/omitted for the primary kube-hetzner network or positive integer Hetzner Network IDs."
  }

  validation {
    condition = alltrue([
      for autoscaler_nodepool in var.autoscaler_nodepools :
      autoscaler_nodepool.network_scope == null || contains(["primary", "external"], autoscaler_nodepool.network_scope)
    ])
    error_message = "autoscaler_nodepools network_scope must be null/omitted or one of: primary, external."
  }

  validation {
    condition = alltrue([
      for autoscaler_nodepool in var.autoscaler_nodepools :
      (autoscaler_nodepool.network_scope != "primary" || autoscaler_nodepool.network_id == null) &&
      (autoscaler_nodepool.network_scope != "external" || autoscaler_nodepool.network_id != null)
    ])
    error_message = "autoscaler_nodepools network_scope=\"primary\" must not set network_id, and network_scope=\"external\" requires network_id."
  }

  validation {
    condition = alltrue([
      for autoscaler_nodepool in var.autoscaler_nodepools :
      autoscaler_nodepool.subnet_ip_range == null || (
        can(cidrhost(autoscaler_nodepool.subnet_ip_range, 0)) &&
        provider::assert::ipv4(cidrhost(autoscaler_nodepool.subnet_ip_range, 0))
      )
    ])
    error_message = "autoscaler_nodepools subnet_ip_range must be null or a valid IPv4 CIDR block inside the selected Hetzner private Network."
  }

  validation {
    condition = alltrue([
      for autoscaler_nodepool in var.autoscaler_nodepools :
      autoscaler_nodepool.join_endpoint_type == null || contains(["private", "public"], autoscaler_nodepool.join_endpoint_type)
    ])
    error_message = "autoscaler_nodepools join_endpoint_type must be null, \"private\", or \"public\"."
  }

}

variable "autoscaler_enable_public_ipv4" {
  description = "Enable public IPv4 on nodes created by the Cluster Autoscaler."
  type        = bool
  default     = true
}

variable "autoscaler_enable_public_ipv6" {
  description = "Enable public IPv6 on nodes created by the Cluster Autoscaler."
  type        = bool
  default     = true

}

variable "hetzner_ccm_version" {
  type        = string
  default     = null
  description = "Version of Kubernetes Cloud Controller Manager for Hetzner Cloud. Unset uses the reviewed module default; set a concrete version to pin; set \"latest\" to resolve the upstream GitHub latest release at plan time. See https://github.com/hetznercloud/hcloud-cloud-controller-manager/releases for available versions."
}

variable "hetzner_csi_version" {
  type        = string
  default     = null
  description = "Version of Container Storage Interface driver for Hetzner Cloud. Unset uses the reviewed module default; set a concrete version to pin; set \"latest\" to resolve the upstream GitHub latest release at plan time. See https://github.com/hetznercloud/csi-driver/releases for available versions."
}

variable "hetzner_csi_values" {
  type        = string
  default     = ""
  description = "Additional helm values file to pass to hetzner csi as 'valuesContent' at the HelmChart."
}

variable "hetzner_csi_merge_values" {
  type        = string
  default     = ""
  description = "Additional Helm values to merge with defaults (or hetzner_csi_values if set). User values take precedence. Requires valid YAML format."

  validation {
    condition     = var.hetzner_csi_merge_values == "" || can(yamldecode(var.hetzner_csi_merge_values))
    error_message = "hetzner_csi_merge_values must be valid YAML format or empty string."
  }
}


variable "restrict_outbound_traffic" {
  type        = bool
  default     = true
  description = "Whether or not to restrict the outbound traffic."
}

variable "enable_klipper_metal_lb" {
  type        = bool
  default     = false
  description = "Use klipper load balancer."
}

variable "etcd_s3_backup" {
  description = "Etcd cluster state backup to S3 storage"
  type        = map(any)
  sensitive   = true
  default     = {}

  validation {
    condition = length(keys(var.etcd_s3_backup)) == 0 || alltrue([
      for key in [
        "etcd-s3-endpoint",
        "etcd-s3-access-key",
        "etcd-s3-secret-key",
        "etcd-s3-bucket"
      ] :
      trimspace(tostring(lookup(var.etcd_s3_backup, key, ""))) != ""
    ])
    error_message = "etcd_s3_backup requires non-empty etcd-s3-endpoint, etcd-s3-access-key, etcd-s3-secret-key, and etcd-s3-bucket values when enabled."
  }
}

variable "enable_secrets_encryption" {
  description = "Enable API server EncryptionConfiguration for Kubernetes Secrets at rest. In-place key rotation or disablement is rejected because a single-key replacement can make existing Secrets unreadable; use an explicit staged multi-key Kubernetes rotation procedure."
  type        = bool
  default     = false
}

variable "ingress_controller" {
  type        = string
  default     = "traefik"
  description = "The name of the ingress controller."

  validation {
    condition     = contains(["traefik", "nginx", "haproxy", "none", "custom"], var.ingress_controller)
    error_message = "Must be one of \"traefik\" or \"nginx\" or \"haproxy\" or \"none\" or \"custom\""
  }
}

variable "ingress_replica_count" {
  type        = number
  default     = 0
  description = "Number of replicas per ingress controller. 0 means autodetect based on the number of agent nodes."

  validation {
    condition     = var.ingress_replica_count >= 0
    error_message = "Number of ingress replicas can't be below 0."
  }
}

variable "ingress_max_replica_count" {
  type        = number
  default     = 10
  description = "Number of maximum replicas per ingress controller. Used for ingress HPA. Must be higher than number of replicas."

  validation {
    condition     = var.ingress_max_replica_count >= 0
    error_message = "Number of ingress maximum replicas can't be below 0."
  }

}

variable "traefik_image_tag" {
  type        = string
  default     = ""
  description = "Traefik image tag. Empty uses the selected chart's appVersion, not a floating latest image. Explicit tags and custom Helm image values are preserved; operators must review their pinned image for security updates."
}

variable "traefik_autoscaling" {
  type        = bool
  default     = true
  description = "Should traefik enable Horizontal Pod Autoscaler."
}

variable "traefik_redirect_to_https" {
  type        = bool
  default     = true
  description = "Should traefik redirect http traffic to https."
}

variable "traefik_pod_disruption_budget" {
  type        = bool
  default     = true
  description = "Should traefik enable pod disruption budget. Default values are maxUnavailable: 33% and minAvailable: 1."
}

variable "traefik_provider_kubernetes_gateway_enabled" {
  type        = bool
  default     = false
  description = "Should traefik enable the kubernetes gateway provider. Default is false."

}

variable "gateway_api_version" {
  type        = string
  default     = ""
  description = "Standard Gateway API CRD release tag to fetch from kubernetes-sigs/gateway-api when Cilium Gateway API or Traefik's Kubernetes Gateway provider is enabled. Default empty string keeps the v3 behavior of deriving the CRD bundle from cilium_version; set this to a release tag such as v1.5.1 to pin the Gateway API CRDs independently."

  validation {
    condition     = trimspace(var.gateway_api_version) == "" || can(regex("^v[0-9]+\\.[0-9]+\\.[0-9]+([+-][0-9A-Za-z.-]+)?$", trimspace(var.gateway_api_version)))
    error_message = "gateway_api_version must be empty or a Gateway API release tag such as v1.5.1."
  }

}

variable "traefik_resource_limits" {
  type        = bool
  default     = true
  description = "Should traefik enable default resource requests and limits. Default values are requests: 100m & 50Mi and limits: 300m & 150Mi."
}

variable "traefik_resource_values" {
  type = object({
    requests = object({
      cpu    = string
      memory = string
    })
    limits = object({
      cpu    = string
      memory = string
    })
  })
  default = {
    requests = {
      memory = "50Mi"
      cpu    = "100m"
    }
    limits = {
      memory = "150Mi"
      cpu    = "300m"
    }
  }
  description = "Requests and limits for Traefik."
}

variable "traefik_additional_ports" {
  type = list(object({
    name        = string
    port        = number
    exposedPort = number
    protocol    = optional(string, "TCP")
  }))
  default     = []
  description = "Additional ports to pass to Traefik. These are the ones that go into the ports section of the Traefik helm values file."

  validation {
    condition = alltrue([
      for option in var.traefik_additional_ports :
      contains(["TCP", "UDP"], upper(option.protocol))
    ])
    error_message = "Each traefik_additional_ports item must set protocol to either TCP or UDP."
  }
}

variable "traefik_additional_options" {
  type        = list(string)
  default     = []
  description = "Additional options to pass to Traefik as a list of strings. These are the ones that go into the additionalArguments section of the Traefik helm values file."
}

variable "traefik_additional_trusted_ips" {
  type        = list(string)
  default     = []
  description = "Additional Trusted IPs to pass to Traefik. These are the ones that go into the trustedIPs section of the Traefik helm values file."

  validation {
    condition = alltrue([
      for source in var.traefik_additional_trusted_ips :
      can(cidrhost(source, 0))
    ])
    error_message = "traefik_additional_trusted_ips entries must be valid CIDR blocks."
  }
}

variable "traefik_version" {
  type        = string
  default     = null
  description = "Version of Traefik helm chart. Unset uses the reviewed module default; set a concrete chart version to pin; set \"latest\" or legacy \"*\" to let the Helm controller follow the latest chart. See https://github.com/traefik/traefik-helm-chart/releases for available versions."
}

variable "traefik_values" {
  type        = string
  default     = ""
  description = "Additional helm values file to pass to Traefik as 'valuesContent' at the HelmChart."
}

variable "traefik_merge_values" {
  type        = string
  default     = ""
  description = "Additional Helm values to merge with defaults (or traefik_values if set). User values take precedence. Requires valid YAML format."

  validation {
    condition     = var.traefik_merge_values == "" || can(yamldecode(var.traefik_merge_values))
    error_message = "traefik_merge_values must be valid YAML format or empty string."
  }
}

variable "nginx_version" {
  type        = string
  default     = null
  description = "Version of Nginx helm chart. Unset uses the reviewed module default; set a concrete chart version to pin; set \"latest\" or legacy \"*\" to let the Helm controller follow the latest chart. See https://github.com/kubernetes/ingress-nginx?tab=readme-ov-file#supported-versions-table for available versions."
}

variable "nginx_values" {
  type        = string
  default     = ""
  description = "Additional helm values file to pass to nginx as 'valuesContent' at the HelmChart."
}

variable "nginx_merge_values" {
  type        = string
  default     = ""
  description = "Additional Helm values to merge with defaults (or nginx_values if set). User values take precedence. Requires valid YAML format."

  validation {
    condition     = var.nginx_merge_values == "" || can(yamldecode(var.nginx_merge_values))
    error_message = "nginx_merge_values must be valid YAML format or empty string."
  }
}

variable "haproxy_requests_cpu" {
  type        = string
  default     = "250m"
  description = "Setting for HAProxy controller.resources.requests.cpu"
}

variable "haproxy_requests_memory" {
  type        = string
  default     = "400Mi"
  description = "Setting for HAProxy controller.resources.requests.memory"
}

variable "haproxy_additional_proxy_protocol_ips" {
  type        = list(string)
  default     = []
  description = "Additional transport-peer CIDRs required to send PROXY protocol to HAProxy. Use verified peer /32 or /128 addresses, not client or CDN ranges; ordinary HTTP/TLS from matching peers will fail. See docs/haproxy-proxy-protocol.md."

  validation {
    condition = alltrue([
      for source in var.haproxy_additional_proxy_protocol_ips :
      can(cidrhost(source, 0))
    ])
    error_message = "haproxy_additional_proxy_protocol_ips entries must be valid CIDR blocks."
  }
}

variable "haproxy_trust_node_public_ips" {
  type        = bool
  default     = false
  nullable    = false
  description = "Opt-in: append every active static control-plane and agent node's public IPv4 (/32) and IPv6 (/128) to HAProxy's proxy-protocol allowlist alongside 127.0.0.1/32, 10.0.0.0/8, and haproxy_additional_proxy_protocol_ips. Useful with Cilium + enable_kube_proxy = true on public-IP nodes where same-node NodePort hairpin masquerades to the node's public IP. WARNING: HAProxy requires a PROXY protocol header on every connection from listed peers, so plain non-PROXY HTTP/TLS from those node IPs to HAProxy will be rejected."
}

variable "haproxy_version" {
  type        = string
  default     = null
  description = "Version of HAProxy Kubernetes Ingress helm chart. Unset uses the reviewed module default; set a concrete chart version to pin; set \"latest\" or legacy \"*\" to let the Helm controller follow the latest chart."
}

variable "haproxy_values" {
  type        = string
  default     = ""
  description = "Helm values file to pass to haproxy as 'valuesContent' at the HelmChart, overriding the default."
}

variable "haproxy_merge_values" {
  type        = string
  default     = ""
  description = "Additional Helm values to merge with defaults (or haproxy_values if set). User values take precedence. Requires valid YAML format."

  validation {
    condition     = var.haproxy_merge_values == "" || can(yamldecode(var.haproxy_merge_values))
    error_message = "haproxy_merge_values must be valid YAML format or empty string."
  }
}

variable "allow_scheduling_on_control_plane" {
  type        = bool
  default     = false
  description = "Whether to allow non-control-plane workloads to run on the control-plane nodes."
}

variable "enable_metrics_server" {
  type        = bool
  default     = true
  description = "Whether to enable or disable k3s metric server."
}

variable "k3s_channel" {
  type        = string
  default     = "stable" # Please update kube.tf.example too when changing this variable
  description = "Selects the k3s channel. Initial bootstrap uses the exact channel release reviewed with this module version; System Upgrade Controller plans can continue following the live channel. v1.33, v1.36 and v1.37 are accepted for explicit minor-line pinning; use k3s_version for an exact release."

  validation {
    condition     = contains(["stable", "latest", "testing", "v1.16", "v1.17", "v1.18", "v1.19", "v1.20", "v1.21", "v1.22", "v1.23", "v1.24", "v1.25", "v1.26", "v1.27", "v1.28", "v1.29", "v1.30", "v1.31", "v1.32", "v1.33", "v1.34", "v1.35", "v1.36", "v1.37"], var.k3s_channel)
    error_message = "The initial k3s channel must be one of stable, latest or testing, or any of the minor kube versions like v1.26."
  }

}

variable "k3s_version" {
  type        = string
  default     = ""
  description = "Allows you to specify the k3s version (Example: v1.29.6+k3s2). Supersedes k3s_channel for both initial bootstrap and System Upgrade Controller plans. See https://github.com/k3s-io/k3s/releases for available versions."

  validation {
    condition     = var.k3s_version == "" || can(regex("^v[0-9]+\\.[0-9]+\\.[0-9]+(-[A-Za-z0-9.-]+)?\\+k3s[0-9]+$", var.k3s_version))
    error_message = "k3s_version must be empty or a single release tag like v1.29.6+k3s2."
  }
}

variable "k3s_bootstrap_version" {
  type        = string
  default     = ""
  nullable    = false
  description = "Optional exact k3s release tag (for example v1.36.7+k3s1) used only for initial node and autoscaler bootstrap while System Upgrade Controller continues following k3s_channel. Cannot be combined with k3s_version; when k3s_channel is a minor line like v1.36, must match that minor line."

  validation {
    condition     = var.k3s_bootstrap_version == "" || can(regex("^v[0-9]+\\.[0-9]+\\.[0-9]+(-[A-Za-z0-9.-]+)?\\+k3s[0-9]+$", var.k3s_bootstrap_version))
    error_message = "k3s_bootstrap_version must be empty or a single release tag like v1.36.7+k3s1."
  }
}

variable "k3s_artifact_sha256" {
  type        = map(string)
  default     = {}
  description = "Optional independently reviewed SHA-256 digests for an exact k3s_version or k3s_bootstrap_version not included in this module's release manifest. Include each architecture you want independently pinned. Missing architectures preserve existing custom-version behavior by using the exact official release checksum publication. Built-in reviewed versions ignore this override."

  validation {
    condition = alltrue([
      for architecture, digest in var.k3s_artifact_sha256 :
      contains(["amd64", "arm64"], architecture) &&
      can(regex("^[0-9a-f]{64}$", digest)) &&
      digest != "0000000000000000000000000000000000000000000000000000000000000000"
    ])
    error_message = "k3s_artifact_sha256 keys must be amd64 or arm64 and values must be non-zero lowercase 64-character SHA-256 digests."
  }
}

variable "rke2_channel" {
  type        = string
  default     = "v1.32" # Please update kube.tf.example too when changing this variable
  description = "Selects the RKE2 channel when rke2_version is empty. Initial bootstrap uses the exact channel release reviewed with this module version; System Upgrade Controller plans can continue following the live channel. v1.36 and v1.37 are accepted for minor-line pinning; explicitly clear the default rke2_version to follow a channel. Use rke2_version for an exact release."

  validation {
    condition     = contains(["stable", "latest", "testing", "v1.18", "v1.19", "v1.20", "v1.21", "v1.22", "v1.23", "v1.24", "v1.25", "v1.26", "v1.27", "v1.28", "v1.29", "v1.30", "v1.31", "v1.32", "v1.33", "v1.34", "v1.35", "v1.36", "v1.37"], var.rke2_channel)
    error_message = "The initial rke2 channel must be one of stable, latest or testing, or any of the minor kube versions like v1.31."
  }

}

variable "rke2_version" {
  type        = string
  default     = "v1.32.5+rke2r1"
  description = "Allows you to specify the rke2 version (Example: v1.32.5+rke2r1). Supersedes rke2_channel for both initial bootstrap and System Upgrade Controller plans. See https://github.com/rancher/rke2/releases for available versions."

  validation {
    condition     = var.rke2_version == "" || can(regex("^v[0-9]+\\.[0-9]+\\.[0-9]+(-[A-Za-z0-9.-]+)?\\+rke2r[0-9]+$", var.rke2_version))
    error_message = "rke2_version must be empty or a single release tag like v1.32.5+rke2r1."
  }
}

variable "rke2_bootstrap_version" {
  type        = string
  default     = ""
  nullable    = false
  description = "Optional exact RKE2 release tag (for example v1.36.7+rke2r1) used only for initial node and autoscaler bootstrap while System Upgrade Controller continues following rke2_channel. Requires rke2_version = \"\"; when rke2_channel is a minor line like v1.36, must match that minor line."

  validation {
    condition     = var.rke2_bootstrap_version == "" || can(regex("^v[0-9]+\\.[0-9]+\\.[0-9]+(-[A-Za-z0-9.-]+)?\\+rke2r[0-9]+$", var.rke2_bootstrap_version))
    error_message = "rke2_bootstrap_version must be empty or a single release tag like v1.36.7+rke2r1."
  }
}

variable "rke2_artifact_sha256" {
  type        = map(string)
  default     = {}
  description = "Optional independently reviewed SHA-256 digests for an exact rke2_version or rke2_bootstrap_version not included in this module's release manifest. Include each architecture you want independently pinned. Missing architectures preserve existing custom-version behavior by using the exact official release checksum publication. Built-in reviewed versions ignore this override."

  validation {
    condition = alltrue([
      for architecture, digest in var.rke2_artifact_sha256 :
      contains(["amd64", "arm64"], architecture) &&
      can(regex("^[0-9a-f]{64}$", digest)) &&
      digest != "0000000000000000000000000000000000000000000000000000000000000000"
    ])
    error_message = "rke2_artifact_sha256 keys must be amd64 or arm64 and values must be non-zero lowercase 64-character SHA-256 digests."
  }
}

variable "system_upgrade_enable_eviction" {
  type        = bool
  default     = true
  description = "Whether to directly delete pods during Kubernetes system upgrades or evict them. Defaults to true. Disable this on small clusters to avoid system upgrades hanging since pods resisting eviction keep nodes unschedulable forever. NOTE: turning this off introduces potential downtime for services on upgraded nodes."
}

variable "system_upgrade_use_drain" {
  type        = bool
  default     = true
  description = "Wether using drain (true, the default), which will deletes and transfers all pods to other nodes before a node is being upgraded, or cordon (false), which just prevents schedulung new pods on the node during upgrade and keeps all pods running"
}

variable "automatically_upgrade_kubernetes" {
  type        = bool
  default     = true
  description = "Whether to automatically upgrade Kubernetes based on the selected channel. This controls the upgrade node label and upgrade activity; it does not control deployment of the system-upgrade-controller. If enable_system_upgrade_controller is false while this remains true, nodes can keep harmless inert upgrade labels because no controller/plans act on them."
}

variable "enable_system_upgrade_controller" {
  type        = bool
  default     = true
  nullable    = false
  description = "Whether to include the system-upgrade-controller, its CRDs, and upgrade plans in the module kustomization used for automated Kubernetes upgrades. Set to false to skip deploying it on new clusters or on the next kustomization re-run, for example when it is managed externally (GitOps/ArgoCD). Disabling this does not prune/remove system-upgrade-controller resources already applied to an existing cluster. If automatically_upgrade_kubernetes is true while this is false, nodes can keep harmless inert upgrade labels because no controller/plans act on them."
}

variable "enable_kured" {
  type        = bool
  default     = true
  nullable    = false
  description = "Whether to include kured (the Kubernetes Reboot Daemon) in the module kustomization used to perform safe, HA-aware node reboots after OS updates. Set to false to skip deploying it on new clusters or on the next kustomization re-run, for example when it is managed externally (GitOps/ArgoCD). Disabling this does not prune/remove kured resources already applied to an existing cluster. WARNING: if automatically_upgrade_os is true while this is false, host transactional-update timers remain active but there is no module-managed reboot orchestration."
}

variable "system_upgrade_schedule_window" {
  type = object({
    days      = optional(list(string), [])
    startTime = optional(string, "")
    endTime   = optional(string, "")
    timeZone  = optional(string, "UTC")
  })
  default     = null
  description = "Schedule window for automated Kubernetes upgrades managed by system-upgrade-controller v0.15.0+. When set, upgrade jobs will only be created within the specified time window. 'days' accepts lowercase day names (e.g. [\"monday\",\"tuesday\"]). 'startTime'/'endTime' use HH:MM format. 'timeZone' defaults to UTC. Omitted 'days' means every day, and an omitted 'startTime' or 'endTime' means the start or end of the day."

  validation {
    condition = var.system_upgrade_schedule_window == null ? true : (
      length(try(var.system_upgrade_schedule_window.days, [])) > 0 ||
      (try(var.system_upgrade_schedule_window.startTime, null) != null ? try(var.system_upgrade_schedule_window.startTime, "") : "") != "" ||
      (try(var.system_upgrade_schedule_window.endTime, null) != null ? try(var.system_upgrade_schedule_window.endTime, "") : "") != ""
    )
    error_message = "system_upgrade_schedule_window must have at least one of 'days', 'startTime', or 'endTime' set when not null."
  }

  validation {
    condition = var.system_upgrade_schedule_window == null ? true : alltrue([
      for day in try(var.system_upgrade_schedule_window.days, []) :
      can(regex("^(monday|tuesday|wednesday|thursday|friday|saturday|sunday)$", day))
    ])
    error_message = "system_upgrade_schedule_window.days must contain lowercase day names (monday-sunday)."
  }

  validation {
    condition = var.system_upgrade_schedule_window == null ? true : alltrue([
      for time_value in [
        try(var.system_upgrade_schedule_window.startTime, null) != null ? try(var.system_upgrade_schedule_window.startTime, "") : "",
        try(var.system_upgrade_schedule_window.endTime, null) != null ? try(var.system_upgrade_schedule_window.endTime, "") : ""
      ] :
      time_value == "" || can(regex("^([01][0-9]|2[0-3]):[0-5][0-9]$", time_value))
    ])
    error_message = "system_upgrade_schedule_window.startTime and endTime must use 24-hour HH:MM format when set."
  }

  validation {
    condition = var.system_upgrade_schedule_window == null ? true : (
      (try(var.system_upgrade_schedule_window.timeZone, null) != null ? try(var.system_upgrade_schedule_window.timeZone, "") : "") == "" ||
      can(regex("^[A-Za-z_]+(?:/[A-Za-z0-9_+\\-]+)*$", try(var.system_upgrade_schedule_window.timeZone, null) != null ? try(var.system_upgrade_schedule_window.timeZone, "") : ""))
    )
    error_message = "system_upgrade_schedule_window.timeZone must be a valid IANA timezone name (for example, UTC or Europe/Budapest)."
  }

}

variable "automatically_upgrade_os" {
  type        = bool
  default     = true
  description = "Whether to enable or disable automatic OS updates through the host transactional-update timer. Defaults to true. Should be disabled for single-node clusters. This does not control deployment of kured. WARNING: if enable_kured is false while this remains true, updates can keep running but there is no module-managed reboot orchestration."
}

variable "extra_firewall_rules" {
  type        = list(any)
  default     = []
  description = "Additional firewall rules to apply to the cluster."

}

variable "firewall_kube_api_source" {
  type        = list(string)
  default     = ["0.0.0.0/0", "::/0"]
  description = "Source networks that have Kube API access to the servers. WARNING: the 'myipv4' placeholder (auto-detected via icanhazip.com) can return an incorrect IP behind VPNs, proxies, CDNs, or CI/CD runners, silently locking you out. We recommend deploying with open access first, then tightening to your known CIDRs after the cluster is up."

}

variable "firewall_ssh_source" {
  type        = list(string)
  default     = ["0.0.0.0/0", "::/0"]
  description = "Source networks that have SSH access to the servers. WARNING: the 'myipv4' placeholder (auto-detected via icanhazip.com) can return an incorrect IP behind VPNs, proxies, CDNs, or CI/CD runners, causing provisioning to hang indefinitely. We recommend deploying with open access first, then tightening to your known CIDRs after the cluster is up."

}

variable "extra_firewall_ids" {
  type        = list(number)
  default     = []
  description = "Additional existing Hetzner Firewall IDs to attach to every public control-plane and agent server. The module-managed firewall uses one of Hetzner's five server firewall slots, leaving at most four unique extra IDs across all scopes."

  validation {
    condition     = alltrue([for firewall_id in var.extra_firewall_ids : firewall_id > 0 && firewall_id == floor(firewall_id)])
    error_message = "extra_firewall_ids values must be positive integer Hetzner Firewall IDs."
  }

  validation {
    condition     = length(distinct(var.extra_firewall_ids)) <= 4
    error_message = "A public server can attach at most five Hetzner Firewalls. The module-managed firewall uses one slot, so extra_firewall_ids may contain at most four unique IDs."
  }
}

variable "myipv4_ref" {
  type        = string
  default     = "myipv4"
  description = "Placeholder string that can be used in firewall source/destination IP lists and will be replaced by the apply runner's public IPv4 /32."

  validation {
    condition     = trimspace(var.myipv4_ref) != ""
    error_message = "myipv4_ref must be a non-empty placeholder string."
  }
}

variable "use_cluster_name_in_node_name" {
  type        = bool
  default     = true
  description = "Whether to use the cluster name in the node name."
}

variable "cluster_name" {
  type        = string
  default     = "k3s"
  description = "Name of the cluster."

  validation {
    condition     = can(regex("^[a-z0-9\\-]+$", var.cluster_name))
    error_message = "The cluster name must be in the form of lowercase alphanumeric characters and/or dashes."
  }
}

variable "base_domain" {
  type        = string
  default     = ""
  description = "Base domain of the cluster, used for reverse dns."

  validation {
    condition     = can(regex("^(?:(?:(?:[A-Za-z0-9])|(?:[A-Za-z0-9](?:[A-Za-z0-9\\-]+)?[A-Za-z0-9]))+(\\.))+([A-Za-z]{2,})([\\/?])?([\\/?][A-Za-z0-9\\-%._~:\\/?#\\[\\]@!\\$&\\'\\(\\)\\*\\+,;=]+)?$", var.base_domain)) || var.base_domain == ""
    error_message = "It must be a valid domain name (FQDN)."
  }
}

variable "enable_placement_groups" {
  type        = bool
  default     = true
  description = "Whether to enable Hetzner spread placement groups. Hetzner spread groups support at most 10 servers per group and 50 placement groups per project; count-based static nodepools without an explicit placement_group are auto-sharded every 10 servers."

}

variable "enable_kube_proxy" {
  type        = bool
  default     = true
  description = "Enable kube-proxy. Set false only with Cilium kube-proxy replacement."

}

variable "enable_network_policy" {
  type        = bool
  default     = true
  description = "Enable the built-in K3s network policy controller for Flannel. Calico and Cilium force the built-in controller off."
}

variable "cni_plugin" {
  type        = string
  default     = "flannel"
  description = "CNI plugin for k3s."

  validation {
    condition     = contains(["flannel", "calico", "cilium"], var.cni_plugin)
    error_message = "The cni_plugin must be one of \"flannel\", \"calico\", or \"cilium\"."
  }
}

variable "cilium_egress_gateway_enabled" {
  type        = bool
  default     = false
  description = "Enables egress gateway to redirect and SNAT the traffic that leaves the cluster."

}

variable "cilium_egress_gateway_ha_enabled" {
  type        = bool
  default     = false
  description = "Deploys a lightweight controller that keeps CiliumEgressGatewayPolicy node selectors pointed at a currently Ready egress node."

}

variable "cilium_gateway_api_enabled" {
  type        = bool
  default     = false
  description = "Enable Cilium's Gateway API controller and install the standard Gateway API CRDs. Requires Cilium with kube-proxy replacement."

}

variable "cilium_hubble_enabled" {
  type        = bool
  default     = false
  description = "Enables Hubble Observability to collect and visualize network traffic."

}

variable "cilium_hubble_metrics_enabled" {
  type        = list(string)
  default     = []
  description = "Configures the list of Hubble metrics to collect"

}

variable "cilium_ipv4_native_routing_cidr" {
  type        = string
  default     = null
  description = "Used when Cilium is configured in native routing mode. The CNI assumes that the underlying network stack will forward packets to this destination without the need to apply SNAT. Default: value of \"cluster_ipv4_cidr\""

  validation {
    condition = (
      var.cilium_ipv4_native_routing_cidr == null ||
      trimspace(var.cilium_ipv4_native_routing_cidr) == "" ||
      (
        can(cidrhost(var.cilium_ipv4_native_routing_cidr, 0)) &&
        provider::assert::ipv4(cidrhost(var.cilium_ipv4_native_routing_cidr, 0))
      )
    )
    error_message = "cilium_ipv4_native_routing_cidr must be null, empty, or a valid IPv4 CIDR."
  }

}

variable "cilium_routing_mode" {
  type        = string
  default     = "tunnel"
  description = "Set native-routing mode (\"native\") or tunneling mode (\"tunnel\")."

  validation {
    condition     = contains(["tunnel", "native"], var.cilium_routing_mode)
    error_message = "The cilium_routing_mode must be one of \"tunnel\" or \"native\"."
  }
}

variable "cilium_load_balancer_acceleration_mode" {
  type        = string
  default     = "best-effort"
  description = "Set Cilium loadBalancer.acceleration. Supported values are \"disabled\", \"native\" and \"best-effort\"."

  validation {
    condition     = contains(["disabled", "native", "best-effort"], var.cilium_load_balancer_acceleration_mode)
    error_message = "The cilium_load_balancer_acceleration_mode must be one of \"disabled\", \"native\" or \"best-effort\"."
  }
}

variable "cilium_values" {
  type        = string
  default     = ""
  description = "Additional helm values file to pass to Cilium as 'valuesContent' at the HelmChart."
}

variable "cilium_merge_values" {
  type        = string
  default     = ""
  description = "Additional Helm values to merge with defaults (or cilium_values if set). User values take precedence. Requires valid YAML format."

  validation {
    condition     = var.cilium_merge_values == "" || can(yamldecode(var.cilium_merge_values))
    error_message = "cilium_merge_values must be valid YAML format or empty string."
  }
}

variable "cilium_version" {
  type        = string
  default     = "1.19.12"
  description = "Version of Cilium. See https://github.com/cilium/cilium/releases for the available versions."
}

variable "calico_values" {
  type        = string
  default     = ""
  description = "Replacement strategic-merge patch for the upstream Calico manifest installed by k3s. This input is not consumed by RKE2, which uses its bundled Calico chart."

  validation {
    condition = var.kubernetes_distribution != "k3s" || var.cni_plugin != "calico" || var.calico_values == "" || try(
      trimspace(yamldecode(var.calico_values).apiVersion) != "" &&
      trimspace(yamldecode(var.calico_values).kind) != "" &&
      trimspace(yamldecode(var.calico_values).metadata.name) != "",
      false
    )
    error_message = "calico_values must be empty or a valid Kubernetes strategic-merge patch with apiVersion, kind, and metadata.name."
  }
}

variable "enable_longhorn" {
  type        = bool
  default     = false
  description = "Whether or not to enable Longhorn."
}

variable "longhorn_version" {
  type        = string
  default     = null
  description = "Longhorn Helm chart version. Unset uses the reviewed module default; set a concrete chart version to pin; set \"latest\" or legacy \"*\" to let the Helm controller follow the latest chart."
}

variable "longhorn_helmchart_bootstrap" {
  type        = bool
  default     = false
  description = "Whether the HelmChart longhorn shall be run on control-plane nodes."
}

variable "longhorn_repository" {
  type        = string
  default     = "https://charts.longhorn.io"
  description = "By default the official chart which may be incompatible with rancher is used. If you need to fully support rancher switch to https://charts.rancher.io."
}

variable "longhorn_namespace" {
  type        = string
  default     = "longhorn-system"
  description = "Namespace for longhorn deployment, defaults to 'longhorn-system'"
}

variable "longhorn_fstype" {
  type        = string
  default     = "ext4"
  description = "The longhorn fstype."

  validation {
    condition     = contains(["ext4", "xfs"], var.longhorn_fstype)
    error_message = "Must be one of \"ext4\" or \"xfs\""
  }
}

variable "longhorn_replica_count" {
  type        = number
  default     = 3
  description = "Number of replicas per longhorn volume."

  validation {
    condition     = var.longhorn_replica_count > 0
    error_message = "Number of longhorn replicas can't be below 1."
  }
}

variable "longhorn_data_engine" {
  type        = string
  default     = "v1"
  nullable    = false
  description = "Longhorn data engine mode: \"v1\" (default classic filesystem engine), \"v2\" (SPDK userspace block data engine), or \"both\" (run V1 and V2 side by side)."

  validation {
    condition     = contains(["v1", "v2", "both"], var.longhorn_data_engine)
    error_message = "longhorn_data_engine must be one of \"v1\", \"v2\", or \"both\"."
  }
}

variable "longhorn_v2_hugepages_2mi" {
  type        = number
  default     = 1024
  nullable    = false
  description = "Number of 2MiB hugepages reserved on Longhorn V2-enabled nodes (default 1024 = 2048 MiB, Longhorn's documented SPDK minimum). Applied via cloud-init before kubelet starts and reflected in defaultSettings.dataEngineMemorySize."

  validation {
    condition     = var.longhorn_v2_hugepages_2mi >= 1024 && var.longhorn_v2_hugepages_2mi <= 65536 && floor(var.longhorn_v2_hugepages_2mi) == var.longhorn_v2_hugepages_2mi
    error_message = "longhorn_v2_hugepages_2mi must be an integer between 1024 (2 GiB) and 65536 (128 GiB)."
  }
}

variable "longhorn_v2_cpu_mask" {
  type        = string
  default     = "0x3"
  nullable    = false
  description = "Hexadecimal CPU bitmask for Longhorn V2 SPDK reactor threads (defaultSettings.dataEngineCPUMask). Defaults to \"0x3\" (2 CPU cores)."

  validation {
    condition     = can(regex("^0x[0-9a-fA-F]+$", var.longhorn_v2_cpu_mask)) && !can(regex("^0x0+$", var.longhorn_v2_cpu_mask))
    error_message = "longhorn_v2_cpu_mask must be a non-zero hexadecimal CPU bitmask such as \"0x3\" or \"0xf\"."
  }
}

variable "longhorn_v2_interrupt_mode" {
  type        = bool
  default     = true
  nullable    = false
  description = "Enable Longhorn V2 SPDK interrupt mode (defaultSettings.dataEngineInterruptModeEnabled) so SPDK avoids 100% idle CPU busy-polling on shared/virtualized vCPUs."
}

variable "longhorn_values" {
  type        = string
  default     = ""
  description = "Helm values passed as valuesContent to the Longhorn HelmChart. When set, this replaces the module defaults."
}

variable "longhorn_merge_values" {
  type        = string
  default     = ""
  description = "Helm values to merge with defaults (or longhorn_values if set). User values take precedence. Use for targeted overrides like image tags. Requires valid YAML format."

  validation {
    condition     = var.longhorn_merge_values == "" || can(yamldecode(var.longhorn_merge_values))
    error_message = "longhorn_merge_values must be valid YAML format or empty string."
  }
}

variable "enable_hetzner_csi" {
  type        = bool
  default     = true
  description = "Enable the Hetzner CSI driver."
}

variable "enable_csi_driver_smb" {
  type        = bool
  default     = false
  description = "Whether or not to enable csi-driver-smb."
}

variable "csi_driver_smb_version" {
  type        = string
  default     = null
  description = "Version of the csi-driver-smb Helm chart. Unset uses the reviewed module default; set a concrete chart version to pin; set \"latest\" or legacy \"*\" to let the Helm controller follow the latest chart available from the upstream repo."
}

variable "csi_driver_smb_helmchart_bootstrap" {
  type        = bool
  default     = false
  description = "Whether the HelmChart csi_driver_smb shall be run on control-plane nodes."
}

variable "csi_driver_smb_values" {
  type        = string
  default     = ""
  description = "Additional helm values file to pass to csi-driver-smb as 'valuesContent' at the HelmChart."
}

variable "csi_driver_smb_merge_values" {
  type        = string
  default     = ""
  description = "Additional Helm values to merge with defaults (or csi_driver_smb_values if set). User values take precedence. Requires valid YAML format."

  validation {
    condition     = var.csi_driver_smb_merge_values == "" || can(yamldecode(var.csi_driver_smb_merge_values))
    error_message = "csi_driver_smb_merge_values must be valid YAML format or empty string."
  }
}

variable "enable_cert_manager" {
  type        = bool
  default     = true
  description = "Enable cert manager."
}

variable "cert_manager_version" {
  type        = string
  default     = null
  description = "Version of the cert-manager Helm chart. Unset uses the reviewed module default; set a concrete chart version to pin; set \"latest\" or legacy \"*\" to let the Helm controller follow the latest chart."
}

variable "cert_manager_helmchart_bootstrap" {
  type        = bool
  default     = false
  description = "Whether the HelmChart cert_manager shall be run on control-plane nodes."
}

variable "cert_manager_values" {
  type        = string
  default     = ""
  description = "Additional helm values file to pass to Cert-Manager as 'valuesContent' at the HelmChart. Defaults are set in locals.tf. For cert-manager versions prior to v1.15.0, you need to set 'installCRDs: true'."
}

variable "cert_manager_merge_values" {
  type        = string
  default     = ""
  description = "Additional Helm values to merge with defaults (or cert_manager_values if set). User values take precedence. Requires valid YAML format."

  validation {
    condition     = var.cert_manager_merge_values == "" || can(yamldecode(var.cert_manager_merge_values))
    error_message = "cert_manager_merge_values must be valid YAML format or empty string."
  }
}

variable "enable_rancher" {
  type        = bool
  default     = false
  description = "Enable rancher."

}

variable "rancher_version" {
  type        = string
  default     = null
  description = "Version of the Rancher Helm chart. Unset uses the reviewed module default; set a concrete chart version to pin; set \"latest\" or legacy \"*\" to let the Helm controller follow the latest chart in rancher_install_channel."
}

variable "rancher_helmchart_bootstrap" {
  type        = bool
  default     = false
  description = "Whether the HelmChart rancher shall be run on control-plane nodes."
}

variable "rancher_install_channel" {
  type        = string
  default     = "stable"
  description = "The rancher installation channel."

  validation {
    condition     = contains(["stable", "latest"], var.rancher_install_channel)
    error_message = "The allowed values for the Rancher install channel are stable or latest."
  }
}

variable "rancher_hostname" {
  type        = string
  default     = ""
  description = "The rancher hostname."

  validation {
    condition     = can(regex("^(?:(?:(?:[A-Za-z0-9])|(?:[A-Za-z0-9](?:[A-Za-z0-9\\-]+)?[A-Za-z0-9]))+(\\.))+([A-Za-z]{2,})([\\/?])?([\\/?][A-Za-z0-9\\-%._~:\\/?#\\[\\]@!\\$&\\'\\(\\)\\*\\+,;=]+)?$", var.rancher_hostname)) || var.rancher_hostname == ""
    error_message = "It must be a valid domain name (FQDN)."
  }
}

variable "load_balancer_hostname" {
  type        = string
  default     = ""
  description = "The Hetzner Load Balancer hostname, for either Traefik, HAProxy or Ingress-Nginx."

  validation {
    condition     = can(regex("^(?:(?:(?:[A-Za-z0-9])|(?:[A-Za-z0-9](?:[A-Za-z0-9\\-]+)?[A-Za-z0-9]))+(\\.))+([A-Za-z]{2,})([\\/?])?([\\/?][A-Za-z0-9\\-%._~:\\/?#\\[\\]@!\\$&\\'\\(\\)\\*\\+,;=]+)?$", var.load_balancer_hostname)) || var.load_balancer_hostname == ""
    error_message = "It must be a valid domain name (FQDN)."
  }
}

variable "kubeconfig_server_address" {
  type        = string
  default     = ""
  description = "The hostname used for kubeconfig."
}

variable "rancher_registration_manifest_url" {
  type        = string
  description = "The url of a rancher registration manifest to apply. (see https://rancher.com/docs/rancher/v2.6/en/cluster-provisioning/registered-clusters/)."
  default     = ""
  sensitive   = true
}

variable "rancher_bootstrap_password" {
  type        = string
  default     = ""
  description = "Rancher bootstrap password."
  sensitive   = true

  validation {
    condition     = (length(var.rancher_bootstrap_password) >= 48) || (length(var.rancher_bootstrap_password) == 0)
    error_message = "The Rancher bootstrap password must be at least 48 characters long."
  }
}

variable "rancher_values" {
  type        = string
  default     = ""
  description = "Additional helm values file to pass to Rancher as 'valuesContent' at the HelmChart."
}

variable "rancher_merge_values" {
  type        = string
  default     = ""
  description = "Additional Helm values to merge with defaults (or rancher_values if set). User values take precedence. Requires valid YAML format."

  validation {
    condition     = var.rancher_merge_values == "" || can(yamldecode(var.rancher_merge_values))
    error_message = "rancher_merge_values must be valid YAML format or empty string."
  }
}

variable "kured_version" {
  type        = string
  default     = null
  description = "Version of Kured. Unset uses the reviewed module default; set a concrete release version to pin; set \"latest\" to resolve the upstream GitHub latest release at plan time. See https://github.com/kubereboot/kured/releases for available versions."
}

variable "kured_options" {
  type    = map(string)
  default = {}
}

variable "kubernetes_config_updates_use_kured_sentinel" {
  type        = bool
  default     = false
  description = "When true, k3s/rke2 config updates trigger Kured via reboot sentinel instead of immediate service restarts."
}

variable "allow_inbound_icmp" {
  type        = bool
  default     = false
  description = "Allow inbound ICMP ping."
}

variable "enable_control_plane_load_balancer" {
  type        = bool
  default     = false
  description = "Creates a dedicated load balancer for the Kubernetes API (kubernetes_api_port). When enabled, kubectl and other API clients connect through this LB instead of directly to the first control plane node. Recommended for production clusters with multiple control plane nodes for high availability. Note: This is separate from the ingress load balancer for HTTP/HTTPS traffic."
}

variable "reuse_control_plane_load_balancer" {
  type        = bool
  default     = false
  description = "Reuse the control plane load balancer for ingress services as well. Requires enable_control_plane_load_balancer=true."

}

variable "control_plane_load_balancer_type" {
  type        = string
  default     = "lb11"
  description = "The type of load balancer to use for the control plane load balancer. Defaults to lb11, which is the cheapest one."

  validation {
    condition     = can(regex("^lb[1-9][0-9]*$", var.control_plane_load_balancer_type))
    error_message = "control_plane_load_balancer_type must be a Hetzner Load Balancer type such as lb11, lb21, or lb31."
  }
}

variable "control_plane_load_balancer_enable_public_network" {
  type        = bool
  default     = true
  description = "Enable the public interface for the control plane load balancer. Defaults to true. When disabled with nat_router enabled, the NAT router automatically forwards kubernetes_api_port to the private control plane load balancer."
}

variable "enable_ipv4_only_coredns_aaaa_filter" {
  type        = bool
  default     = true
  nullable    = false
  description = "Suppress all CoreDNS AAAA answers on IPv4-only clusters. False skips filter installation and its CoreDNS restart, but does not remove a pre-existing filter. IPv6 clusters always skip this filter."
}

variable "dns_servers" {
  type = list(string)

  default = [
    "185.12.64.1",
    "185.12.64.2",
    "2a01:4ff:ff00::add:1",
  ]
  description = "IP Addresses to use for the DNS Servers, set to an empty list to use the ones provided by Hetzner. The length is limited to 3 entries, more entries is not supported by kubernetes"

  validation {
    condition     = length(var.dns_servers) <= 3
    error_message = "The list must have no more than 3 items."
  }

  validation {
    condition     = alltrue([for ip in var.dns_servers : provider::assert::ip(ip)])
    error_message = "Some IP addresses are incorrect."
  }
}

variable "address_for_connectivity_test" {
  description = "The address to test for external connectivity before proceeding with the installation. Defaults to Google's public DNS."
  type        = string
  default     = "8.8.8.8"

  validation {
    condition     = trimspace(var.address_for_connectivity_test) != "" && can(regex("^[A-Za-z0-9_.:-]+$", var.address_for_connectivity_test))
    error_message = "address_for_connectivity_test must be a non-empty IP address or DNS hostname."
  }
}

variable "additional_kubernetes_install_environment" {
  type        = map(any)
  default     = {}
  description = "Additional environment variables for the k3s binary. Values are written to /etc/environment and must not contain double quotes, backslashes, newlines, dollar signs, or backticks. See for example https://docs.k3s.io/advanced#configuring-an-http-proxy ."

  validation {
    condition = alltrue([
      for key, value in var.additional_kubernetes_install_environment :
      can(regex("^[A-Za-z_][A-Za-z0-9_]*$", key)) &&
      try(
        value != null &&
        !strcontains(tostring(value), "\"") &&
        !strcontains(tostring(value), "\\") &&
        !strcontains(tostring(value), "\r") &&
        !strcontains(tostring(value), "\n") &&
        !strcontains(tostring(value), "$") &&
        !strcontains(tostring(value), "`"),
        false
      )
    ])
    error_message = "additional_kubernetes_install_environment keys must be valid environment variable names and values must be non-null shell-safe strings without double quotes, backslashes, newlines, dollar signs, or backticks."
  }
}

variable "preinstall_exec" {
  type        = list(string)
  default     = []
  description = "Additional to execute before the install calls, for example fetching and installing certs."
}

variable "postinstall_exec" {
  type        = list(string)
  default     = []
  description = "Additional to execute after the install calls, for example restoring a backup."
}

variable "user_kustomizations" {
  type = map(object({
    source_folder        = optional(string, "")
    kustomize_parameters = optional(map(any), {})
    pre_commands         = optional(string, "")
    post_commands        = optional(string, "")
    apply_options        = optional(list(string), [])
    allow_empty          = optional(bool, false)
  }))
  default = {
    "1" = {
      source_folder        = "extra-manifests"
      kustomize_parameters = {}
      pre_commands         = ""
      post_commands        = ""
      apply_options        = []
      allow_empty          = true
    }
  }
  description = "Map of Kustomization-set entries, where key is the order number. Each non-empty set must point source_folder at templates including a rendered kustomization file; set allow_empty = true only for intentional no-op sets."

  validation {
    condition = alltrue([
      for key in keys(var.user_kustomizations) :
      can(regex("^[0-9]+$", key)) && tonumber(key) > 0
    ])
    error_message = "All keys in user_kustomizations must be positive numeric strings (e.g., '1', '2')."
  }

  validation {
    condition = alltrue(flatten([
      for _, kustomization in var.user_kustomizations : [
        for option in kustomization.apply_options :
        can(regex("^--[A-Za-z0-9][A-Za-z0-9-]*(=[^\\s'\"$;&|<>`\\\\]*)?$", option))
      ]
    ]))
    error_message = "Every user_kustomizations apply_options entry must be a single kubectl flag token, for example \"--server-side\" or \"--field-manager=kube-hetzner\". Whitespace and shell metacharacters are not allowed."
  }
}

variable "create_kubeconfig" {
  type        = bool
  default     = true
  description = "Create the kubeconfig as a local file resource. Should be disabled for automatic runs."
}

variable "create_kustomization" {
  type        = bool
  default     = true
  description = "Create the kustomization backup as a local file resource. Should be disabled for automatic runs."
}

variable "export_values" {
  type        = bool
  default     = false
  description = "Export for deployment used values.yaml-files as local files."
}

variable "enable_cni_wireguard_encryption" {
  type        = bool
  default     = false
  description = "Enable WireGuard encryption in supported CNI integrations. For Flannel this selects wireguard-native unless flannel_backend is set explicitly."
}

variable "flannel_backend" {
  type        = string
  default     = null
  description = "Override the flannel backend used by k3s. When set, this takes precedence over enable_cni_wireguard_encryption. Valid values: vxlan, host-gw, wireguard-native. See https://docs.k3s.io/networking/basic-network-options for details. Use wireguard-native for Robot nodes with vSwitch to avoid MTU issues."

  validation {
    condition     = var.flannel_backend == null || contains(["vxlan", "host-gw", "wireguard-native"], var.flannel_backend)
    error_message = "The flannel_backend must be one of: vxlan, host-gw, wireguard-native."
  }

}

variable "control_planes_custom_config" {
  type        = any
  default     = {}
  description = "Additional configuration for control planes that will be added to the selected Kubernetes distribution's config.yaml. E.g. to allow etcd monitoring."
}

variable "agent_nodes_custom_config" {
  type        = any
  default     = {}
  description = "Additional configuration for agent nodes and autoscaler nodes that will be added to the selected Kubernetes distribution's config.yaml. E.g. to allow kube-proxy monitoring."
}

variable "registries_config" {
  description = "Kubernetes distribution registries.yaml contents, used to configure private registries and registry mirrors."
  default     = " "
  type        = string

  validation {
    condition     = trimspace(var.registries_config) == "" || can(yamldecode(var.registries_config))
    error_message = "registries_config must be empty or valid YAML."
  }

  validation {
    condition     = trimspace(var.registries_config) == "" || can(keys(yamldecode(var.registries_config)))
    error_message = "registries_config must decode to a YAML mapping."
  }
}

variable "embedded_registry_mirror" {
  type = object({
    enabled                  = optional(bool, false)
    registries               = optional(list(string), ["docker.io", "registry.k8s.io", "ghcr.io", "quay.io"])
    disable_default_endpoint = optional(bool, false)
  })
  default = {
    enabled                  = false
    registries               = ["docker.io", "registry.k8s.io", "ghcr.io", "quay.io"]
    disable_default_endpoint = false
  }
  description = "Opt-in k3s/RKE2 embedded distributed registry mirror (Spegel). Adds empty mirror entries for selected registries and enables the embedded-registry server setting."

  validation {
    condition     = !var.embedded_registry_mirror.enabled || length(var.embedded_registry_mirror.registries) > 0
    error_message = "embedded_registry_mirror.registries must contain at least one registry when embedded_registry_mirror.enabled = true."
  }

  validation {
    condition = alltrue([
      for registry in var.embedded_registry_mirror.registries :
      trimspace(registry) == registry && registry != ""
    ])
    error_message = "embedded_registry_mirror.registries must not contain empty strings or leading/trailing whitespace."
  }

  validation {
    condition = length(distinct([
      for registry in var.embedded_registry_mirror.registries : lower(registry)
    ])) == length(var.embedded_registry_mirror.registries)
    error_message = "embedded_registry_mirror.registries must not contain duplicates."
  }

  validation {
    condition = alltrue([
      for registry in var.embedded_registry_mirror.registries :
      registry == "*" || can(regex("^(?:[a-z0-9](?:[a-z0-9-]*[a-z0-9])?\\.)*[a-z0-9](?:[a-z0-9-]*[a-z0-9])?(?::[1-9][0-9]{0,4})?$", registry))
    ])
    error_message = "embedded_registry_mirror.registries entries must be registry hostnames, optional host:port values, or the wildcard \"*\"."
  }

  validation {
    condition     = var.embedded_registry_mirror.enabled || !var.embedded_registry_mirror.disable_default_endpoint
    error_message = "embedded_registry_mirror.disable_default_endpoint can be true only when embedded_registry_mirror.enabled = true."
  }

}

variable "kubelet_config" {
  description = "Kubernetes distribution kubelet-config.yaml contents. Used to configure the kubelet."
  default     = ""
  type        = string

  validation {
    condition     = trimspace(var.kubelet_config) == "" || can(yamldecode(var.kubelet_config))
    error_message = "kubelet_config must be empty or valid YAML."
  }
}

variable "audit_policy_config" {
  description = "Kubernetes distribution audit-policy.yaml contents. Used to configure Kubernetes audit logging."
  default     = ""
  type        = string

  validation {
    condition     = trimspace(var.audit_policy_config) == "" || can(yamldecode(var.audit_policy_config))
    error_message = "audit_policy_config must be empty or valid YAML."
  }
}

variable "audit_log_path" {
  description = "Path where audit logs will be stored on control plane nodes"
  default     = "/var/log/k3s-audit/audit.log"
  type        = string

  validation {
    condition     = can(regex("^/[^\\x00]*[^/]$", var.audit_log_path))
    error_message = "audit_log_path must be an absolute file path and must not end with a slash."
  }
}

variable "audit_log_max_age" {
  description = "Maximum number of days to retain audit log files"
  default     = 30
  type        = number

  validation {
    condition     = var.audit_log_max_age >= 0 && floor(var.audit_log_max_age) == var.audit_log_max_age
    error_message = "audit_log_max_age must be a non-negative integer."
  }
}

variable "audit_log_max_backups" {
  description = "Maximum number of audit log files to retain"
  default     = 10
  type        = number

  validation {
    condition     = var.audit_log_max_backups >= 0 && floor(var.audit_log_max_backups) == var.audit_log_max_backups
    error_message = "audit_log_max_backups must be a non-negative integer."
  }
}

variable "audit_log_max_size" {
  description = "Maximum size in megabytes of the audit log file before rotation"
  default     = 100
  type        = number

  validation {
    condition     = var.audit_log_max_size >= 1 && floor(var.audit_log_max_size) == var.audit_log_max_size
    error_message = "audit_log_max_size must be a positive integer."
  }
}

variable "additional_tls_sans" {
  description = "Additional TLS SANs to allow connection to control-plane through it."
  default     = []
  type        = list(string)

  validation {
    condition = alltrue([
      for san in var.additional_tls_sans :
      trimspace(san) != "" &&
      (
        can(provider::assert::ip(san)) ||
        can(regex("^(?:(?:[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?)\\.)+[A-Za-z]{2,}$", san))
      )
    ])
    error_message = "additional_tls_sans entries must be non-empty IP addresses or DNS names."
  }
}

variable "calico_version" {
  type        = string
  default     = null
  description = "Version of Calico. Unset uses the reviewed module default; set a concrete release version to pin; set \"latest\" to resolve the upstream GitHub latest release at plan time. See https://github.com/projectcalico/calico/releases for available versions."
}

variable "control_plane_exec_args" {
  type        = string
  default     = ""
  description = "The control plane is started with `k3s server {control_plane_exec_args}`. Values are embedded in a single-quoted shell context, so single quotes and newlines are not allowed. Use this to add kube-apiserver-arg for example."

  validation {
    condition     = !strcontains(var.control_plane_exec_args, "'") && !strcontains(var.control_plane_exec_args, "\r") && !strcontains(var.control_plane_exec_args, "\n")
    error_message = "control_plane_exec_args must be a single line and must not contain single quotes."
  }
}

variable "agent_exec_args" {
  type        = string
  default     = ""
  description = "Agents nodes are started with `k3s agent {agent_exec_args}`. Values are embedded in a single-quoted shell context, so single quotes and newlines are not allowed. Use this to add kubelet-arg for example."

  validation {
    condition     = !strcontains(var.agent_exec_args, "'") && !strcontains(var.agent_exec_args, "\r") && !strcontains(var.agent_exec_args, "\n")
    error_message = "agent_exec_args must be a single line and must not contain single quotes."
  }
}

variable "prefer_bundled_bin" {
  type        = bool
  default     = false
  description = "Whether to use the bundled k3s mount binary instead of the one from the distro's util-linux package."
}

variable "global_kubelet_args" {
  type        = list(string)
  default     = []
  description = "Global kubelet args for all nodes."
}

variable "control_plane_kubelet_args" {
  type        = list(string)
  default     = []
  description = "Kubelet args for control plane nodes."
}

variable "agent_kubelet_args" {
  type        = list(string)
  default     = []
  description = "Kubelet args for agent nodes."
}

variable "autoscaler_kubelet_args" {
  type        = list(string)
  default     = []
  description = "Kubelet args for autoscaler nodes."
}

variable "ingress_target_namespace" {
  type        = string
  default     = ""
  description = "The namespace to deploy the ingress controller to. Defaults to ingress name."
}

variable "ingress_controller_use_system_namespace" {
  type        = bool
  default     = false
  description = "Deploy the selected ingress controller into kube-system unless ingress_target_namespace is explicitly set."
}

variable "enable_local_storage" {
  type        = bool
  default     = false
  description = "Whether to enable or disable k3s local-storage. Warning: when enabled, there will be two default storage classes: \"local-path\" and \"hcloud-volumes\"!"
}

variable "enable_selinux" {
  type        = bool
  default     = true
  description = "Enable SELinux on nodes that also have nodepool-level selinux enabled."
}

variable "enable_delete_protection" {
  type = object({
    floating_ip   = optional(bool, false)
    load_balancer = optional(bool, false)
    volume        = optional(bool, false)
  })
  default = {
    floating_ip   = false
    load_balancer = false
    volume        = false
  }
  description = "Enable or disable delete protection for resources in Hetzner Cloud."
}

variable "keep_disk_agent_nodes" {
  type        = bool
  default     = false
  description = "Whether to keep OS disks of nodes the same size when upgrading an agent node"
}

variable "keep_disk_control_plane_nodes" {
  type        = bool
  default     = false
  description = "Whether to keep OS disks of nodes the same size when upgrading a control-plane node"
}


variable "system_upgrade_controller_version" {
  type        = string
  default     = "v0.21.1"
  description = "Version of the System Upgrade Controller for automated Kubernetes upgrades. v0.15.0+ supports the 'window' parameter for scheduling upgrades. See https://github.com/rancher/system-upgrade-controller/releases for available versions."
}

variable "hetzner_ccm_values" {
  type        = string
  default     = ""
  description = "Additional helm values file to pass to Hetzner Controller Manager as 'valuesContent' at the HelmChart."
}

variable "hetzner_ccm_merge_values" {
  type        = string
  default     = ""
  description = "Additional Helm values to merge with defaults (or hetzner_ccm_values if set). User values take precedence. Requires valid YAML format."

  validation {
    condition     = var.hetzner_ccm_merge_values == "" || can(yamldecode(var.hetzner_ccm_merge_values))
    error_message = "hetzner_ccm_merge_values must be valid YAML format or empty string."
  }
}

variable "control_plane_endpoint" {
  type        = string
  description = "Optional external control plane endpoint URL (e.g. https://myapi.domain.com:6443). Used as the k3s 'server' value for agents and secondary control planes. If kubernetes_api_port is overridden, use the same port in this URL."
  default     = null
  validation {
    condition     = var.control_plane_endpoint == null || can(regex("^https?://(?:(?:[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?\\.)*[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?|(?:[0-9]{1,3}\\.){3}[0-9]{1,3}|\\[[0-9a-fA-F:]+\\])(?::[0-9]{1,5})?(?:/.*)?$", var.control_plane_endpoint))
    error_message = "The control_plane_endpoint must be null or a valid URL (e.g., https://my-api.example.com:6443, or your configured kubernetes_api_port)."
  }
}

variable "node_connection_overrides" {
  type        = map(string)
  default     = {}
  description = "Optional map of node name => SSH host override. Use this to route Terraform SSH/provisioning through external access or overlay networks managed outside this module (for example ZeroTier, WireGuard, or Cloudflare Tunnel/WARP). For kube-hetzner-managed Tailscale node transport, use node_transport_mode=\"tailscale\". Cloudflare Access/Tunnel is external access only; Cloudflare Mesh/WARP is not a supported v3 node transport."

  validation {
    condition = alltrue([
      for host in values(var.node_connection_overrides) : trimspace(host) != ""
    ])
    error_message = "All node_connection_overrides values must be non-empty hostnames or IP addresses."
  }
}
