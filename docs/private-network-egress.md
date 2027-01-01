# Private Network Egress & Hetzner DHCP (Aug 2025)

On **August 11, 2025**, Hetzner Cloud removed the legacy DHCP *Router option (code 3)* on private networks and now relies solely on *Classless Static Route (option 121)*. Any node that forwards outbound traffic through a NAT or VPN gateway on the private network must therefore install and persist a default route to the virtual gateway (typically the first IP of the prefix, e.g. `10.0.0.1`).

Starting with this module version:

- All nodes that attach to the Hetzner private network detect the relevant interface dynamically (no hardcoded `eth1`) and persist a `0.0.0.0/0` route via `${local.network_gw_ipv4}` in the active NetworkManager connection.
- A runtime guard (`ip route add` with a high metric) ensures nodes regain egress immediately, even before NetworkManager reapplies the profile, without disturbing an existing public default route.
- The route uses a higher metric so the public interface continues to be preferred on mixed deployments.

No manual `ip route add` commands are needed after reboots or DHCP renewals. If you roll your own images or bootstrap logic, make sure an equivalent persistent route exists or the nodes will lose outbound connectivity the next time the DHCP lease renews.

## Staged migration from a public cluster to `nat_router`

Switching an existing public cluster directly to `nat_router` causes Hetzner Cloud's `updatePublicNet` API to power-cycle every static node concurrently while removing public IPs. To migrate serially without cluster-wide downtime or losing node egress before private routing is persisted:

### Phase 1: Provision the NAT router and persist private fallback routes

Add `nat_router` with `retain_node_public_ips = true` (and `enable_control_plane_load_balancer = true`, unless `node_transport_mode = "tailscale"` provides the API/kubeconfig path), then apply:

```hcl
enable_control_plane_load_balancer = true

nat_router = {
  server_type            = "cax21"
  location               = "nbg1"
  retain_node_public_ips = true
}
```

```sh
terraform apply
```

This deploys the NAT router(s) and attaches the `0.0.0.0/0` network route while keeping every existing static node's public IP online (zero node reboots). It also runs `terraform_data.nat_router_cp_route_reconcile` and `terraform_data.nat_router_agent_route_reconcile` over the NAT bastion to persist the NetworkManager private fallback default route (`0.0.0.0/0` via the private virtual gateway with metric `30000`) and verify NAT gateway reachability before any public IP is withdrawn.

### Phase 2: Migrate nodes serially with `scripts/migrate-to-nat-router.sh`

Set `retain_node_public_ips = false` (or remove the attribute) in your configuration, preview the sequence with `--dry-run`, and execute the serial migration:

```sh
/path/to/kube-hetzner/scripts/migrate-to-nat-router.sh --dry-run
export HCLOUD_TOKEN="<your-hetzner-token>"
/path/to/kube-hetzner/scripts/migrate-to-nat-router.sh --execute --kubeconfig clustername_kubeconfig.yaml --ssh-key ~/.ssh/id_ed25519 --final-apply
```

`scripts/migrate-to-nat-router.sh` migrates one static node at a time (agents first with `kubectl cordon` and `kubectl drain --ignore-daemonsets --delete-emptydir-data`, then control planes). Because Hetzner Cloud rejects Primary IP detachment while a server is targeted by any Load Balancer (`422 server_is_load_balancer_target`), the script uses `HCLOUD_TOKEN` (or `TF_VAR_hcloud_token`) alongside `node.kubernetes.io/exclude-from-external-load-balancers=true` to temporarily detach only the migrating server from CCM and `label_selector` Load Balancer targets, unassign its Primary IPs (deleting only `auto_delete = true` IPs), power it back on, restore its original labels (with automatic rollback on failure), verify private SSH via the NAT bastion, private default route, live DNS/HTTPS egress, and Kubernetes API `/readyz` plus all nodes `Ready`, and converge Terraform state before proceeding to the next node. Pass `--final-apply` (or run a final untargeted `terraform apply`) to converge remaining firewall, RDNS, and reconciliation resources. If `use_private_nat_router_bastion = true`, pass `--nat-bastion <nat-router-private-ip>` explicitly (auto-detection uses `nat_router[0].ipv4_address`).
