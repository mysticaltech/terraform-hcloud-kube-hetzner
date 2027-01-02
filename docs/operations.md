# Day-2 Operations

Routine access, scaling, and cluster-management procedures live here. For incident diagnosis, certificate recovery, and broken nodes, use [Troubleshooting](troubleshooting.md).

[Documentation index](index.md)

## Security

### MicroOS / Leap Micro Hardening
- **Immutable base OS:** Leap Micro (`leapmicro`), openSUSE Leap 16.1 Immutable (`leap-immutable`), and MicroOS (`microos`) use transactional updates and read-only system partitions by default, reducing host drift and limiting persistence for unauthorized changes.
- **Reduced host surface:** Cluster nodes are treated as appliance-style Kubernetes hosts; operational changes should flow through Terraform and Kubernetes manifests rather than ad-hoc host mutation.
- **SELinux integration:** The module includes SELinux handling for K3s/RKE2 bootstrap paths (including `leap-immutable` snapshots built via `packer-template/hcloud-leap-immutable-snapshots.pkr.hcl`), with explicit controls and troubleshooting guidance in [SELinux policy provenance and troubleshooting](selinux.md).

### Network Isolation
- **Default deny posture for cluster ingress:** Firewall rules are explicit and can be narrowed to trusted source ranges (`myipv4`/allowlists) for SSH and Kubernetes API exposure.
- **Private cluster topology support:** You can run with private networking and NAT routing patterns to minimize directly exposed node interfaces.
- **Load balancer boundary controls:** Control plane and ingress load balancer exposure can be restricted and combined with firewall source controls to reduce public attack surface.

#### Handoff an existing firewall attachment

Kube-hetzner manages effective server firewall IDs through `hcloud_server.firewall_ids`. Do not leave a standalone `hcloud_firewall_attachment` managing the same server/firewall relationship.

1. Back up state: `terraform state pull > terraform-state-before-firewall-handoff.json`.
2. Add the firewall ID to the appropriate module `extra_firewall_ids` scope, but do not apply yet.
3. Remove only the old attachment resource from Terraform state: `terraform state rm '<old_hcloud_firewall_attachment_address>'`. This is state-only; it does not detach the remote Firewall.
4. Remove the old resource block, run `terraform plan`, and verify the module retains the same firewall ID without a detach.
5. Apply only after the plan shows one owner and no unrelated replacement.

If one attachment resource owns multiple servers or uses label selectors, split the ownership first. Hetzner allows five Firewalls per server; kube-hetzner's own Firewall consumes one slot, leaving four unique extras across global, nodepool, and node scopes.

### RKE2 Security Posture
- **CNCF-conformant distribution option:** RKE2 is supported as a first-class Kubernetes distribution choice in this module.
- **Compliance-oriented operation:** RKE2 is designed for hardened, regulated environments and supports CIS-focused deployment patterns.
- **Certification visibility:** For current security certifications/compliance mappings, reference the upstream RKE2 documentation and release notes as authoritative sources.

## Connecting to the cluster

View cluster details:
```sh
terraform output kubeconfig
terraform output -json kubeconfig | jq
```

### Connect via SSH

```sh
ssh root@<control-plane-ip> -i /path/to/private_key -o StrictHostKeyChecking=no
```

`firewall_ssh_source` defaults to `["0.0.0.0/0", "::/0"]` so initial access is not locked out. Restrict it to `myipv4` or trusted CIDRs as soon as SSH access is proven. For CI/CD runners, include the runner CIDRs. See [SSH docs](ssh.md#firewall-ssh-source-and-changing-ips) for dynamic IP handling.

### Connect via Kube API

```sh
kubectl --kubeconfig clustername_kubeconfig.yaml get nodes
```

Or set it as your default:
```sh
export KUBECONFIG=/<path-to>/clustername_kubeconfig.yaml
```

> **Tip:** If `create_kubeconfig = false`, generate it manually: `terraform output --raw kubeconfig > clustername_kubeconfig.yaml`

---

## CoreDNS AAAA filtering

On IPv4-only K3s and RKE2 clusters, kube-hetzner suppresses CoreDNS AAAA answers by default.
Clusters with IPv6 skip this filter.

Set `enable_ipv4_only_coredns_aaaa_filter = false` to skip filter installation and its CoreDNS restart before and after Kustomize.
The setting applies when post-installation commands run.
This setting does not remove an existing filter or prevent other CoreDNS changes from Helm or Kustomize.

## CNI Options

Default is **Flannel**. Switch by setting `cni_plugin` to `"calico"` or `"cilium"`.

### Cilium Configuration

Customize via `cilium_values` with [Cilium helm values](https://github.com/cilium/cilium/blob/master/install/kubernetes/cilium/values.yaml).

| Feature | Variable |
|---------|----------|
| Full kube-proxy replacement | `enable_kube_proxy = false` |
| Hubble observability | `cilium_hubble_enabled = true` |

Access Hubble UI:
```sh
kubectl port-forward -n kube-system service/hubble-ui 12000:80
# or with Cilium CLI:
cilium hubble ui
```

---

## Scaling

### Manual Scaling

Adjust `count` in any nodepool and run `terraform apply`. Constraints:

- First control-plane nodepool minimum: **1**
- Drain the exact nodes selected by the plan before removing them: `kubectl drain <node-name> --ignore-daemonsets`
- Only remove nodepools from the **end** of the list
- Rename nodepools only when count is **0**

**Advanced:** Replace `count` with a `nodes` map for individual node control—see `kube.tf.example`.

### Resizing or Retiring Longhorn Agents

Terraform does not automatically cordon, drain, or evacuate Longhorn replicas before agent deletion or a `server_type` update. The hcloud provider powers off a running server before changing its type, even when the plan says **update in place**. A pool-wide type change can interrupt several storage nodes together. `terraform apply -parallelism=1` limits concurrent Terraform operations but does not wait for Kubernetes readiness, workload recovery, or Longhorn replica health between nodes. Kubernetes upgrade drain settings and Kured do not wrap these Terraform operations.

Resizing is limited to the same CPU architecture and a target plan whose disk can hold the server's current disk. `keep_disk = true` avoids enlarging the disk during an upscale; it does not shrink an already enlarged disk, preserve it after server deletion, or enable an Arm/x86 transition. See the [Hetzner rescale constraints](https://docs.hetzner.com/cloud/servers/faq/) and [provider resize implementation](https://github.com/hetznercloud/terraform-provider-hcloud/blob/v1.70.0/internal/server/resource.go).

For permanent retirement or an incompatible hardware move, use an operator-controlled migration:

1. Verify independent, restorable backups. Add the replacement storage pool at the end of the list without changing the old pool's positions or names. Apply that addition separately and wait for its Kubernetes nodes and Longhorn disks to be ready and schedulable, with enough capacity and suitable replica placement to evacuate the old nodes.
2. Review a plan for a **single** old node's removal. Count-based pools remove the highest index first; match the planned server ID/name to the Kubernetes node, rather than choosing an arbitrary node to drain. Keep emptied middle pools at `count = 0`. Stop if unrelated servers, networks, or volumes would be removed or replaced.
3. Cordon that node, disable its Longhorn scheduling, and request replica eviction in the Longhorn UI. Wait until all its replicas and backing images have moved off every disk, affected volumes have their required healthy replicas elsewhere, and workloads have a viable destination. The [Longhorn graceful removal guide](https://longhorn.io/docs/1.12.1/nodes-and-volumes/nodes/graceful-node-removal/) describes the checks. Insufficient capacity, anti-affinity constraints, or faulted volumes are reasons to stop, not skip eviction.
4. Drain the node with the Kubernetes eviction API, for example `kubectl drain <node-name> --ignore-daemonsets --timeout=10m`. If it fails or times out, **do not apply the removal**. Resolve the blocking workload/PDB or storage condition first. Do not use `--disable-eviction` to bypass PDBs; `--force` permits unmanaged pods but does not bypass PDBs. Deleting `emptyDir` data requires a separate, deliberate decision. A successful drain alone does not copy local-path data or prove Longhorn disk evacuation.
5. Only after those gates, deliberately disable applicable delete protection while the resources still exist in the configuration, apply that protection change separately, and re-plan the single-node removal. The module-managed Hetzner Volume for that removed agent key is deleted too; migrate the data before allowing this. Apply the reviewed removal, then clean up any stale Kubernetes Node and Longhorn Node metadata after the server is gone, following Longhorn's prerequisites. Wait for workload recovery and required Longhorn replica health before starting another node.

Longhorn's default `block-if-contains-last-replica` drain policy blocks when the last healthy replica would be disrupted; it is not automatic evacuation. `block-for-eviction-if-contains-last-replica` evacuates replicas without a healthy counterpart, not every replica. `block-for-eviction` evacuates all replicas, but still needs viable destinations. Inspect the actual setting and placement, not just the configured replica count. See [Longhorn drain policies](https://longhorn.io/docs/1.12.1/references/settings/#node-drain-policy).

For an in-place resize, drain only the node being changed, resize it, verify it returns Ready with its expected storage mounted, then uncordon it and wait for workload and replica recovery before proceeding. An existing `nodes` map can express per-node `server_type` overrides while leaving other nodes unchanged. Do not convert a count-based pool to a map blindly: node names and other derived configuration can change, so first verify the resulting plan. This remains a manual maintenance procedure, not a module-managed rolling resize.

Two existing deletion safeguards are independent: `delete_protection = true` on a `control_plane_nodepools` or `agent_nodepools` entry (or per-node `nodes.<key>.delete_protection = true` override, where `null` inherits the pool default) protects its servers; `enable_delete_protection = { volume = true }` protects managed Hetzner Volumes. Current hcloud provider deletion paths do not automatically lift those protections ([upstream tracking issue](https://github.com/hetznercloud/terraform-provider-hcloud/issues/1206)). Server protection alone does not protect its volume, and neither option blocks resize poweroff or makes a whole apply/destroy atomic. The provider can detach a protected volume before its deletion is rejected. The provider version matters because the module specifies a minimum, not an exact pin.

Managed Longhorn Volumes follow the agent resource key. Removing that key or removing its dedicated-volume configuration plans volume deletion; a same-key server replacement does not necessarily replace the Volume, so inspect both resources. A preserved or externally managed disk is not a guarantee that Longhorn will reuse its replicas on a different node identity.

#### Opt-in destroy-time drain guard (`agent_drain_on_destroy`)

`agent_drain_on_destroy` defaults to `null`, which creates zero extra resources and produces zero diff on existing clusters. When you want Terraform itself to guard static agent scale-downs or replacements against undrained Longhorn/PDB disruptions, enable it explicitly:

```hcl
agent_drain_on_destroy = {
  enabled         = true
  timeout_seconds = 300
  evict_longhorn  = true
  delete_node     = true
}
```

When `enabled = true`, destroying or replacing a static agent (or its attached Longhorn/extra Hetzner volumes) triggers `terraform_data.agent_drain_on_destroy` on the first control plane before Terraform deletes the server or volumes. It serializes parallel destroys via `flock`, verifies `/readyz` is reachable, cordons the node, disables Longhorn scheduling and waits for replica eviction (when Longhorn is present and `evict_longhorn = true`), runs a PodDisruptionBudget-respecting `kubectl drain` (no `--force`, failing closed on timeout or PDB blocks), and optionally deletes the Kubernetes Node object (`delete_node = true`).

To disarm safely before a full cluster destroy (`scripts/destroy.sh` / `terraform destroy`) or before removing the `agent_drain_on_destroy` block while the first control plane is SSH-reachable:

1. Set `agent_drain_on_destroy = { enabled = false }` and run `terraform apply` (this updates `terraform_data.agent_drain_on_destroy` inputs in place with zero drain).
2. Run your cluster destroy, or remove the block / set `agent_drain_on_destroy = null` in a follow-up apply.

If SSH to the first control plane (or its NAT bastion) is completely unreachable, `remote-exec` cannot connect to check `enabled = false`; remove the drain guard instances from state first (`terraform state rm 'module.kube-hetzner.terraform_data.agent_drain_on_destroy["..."]'`).

#### Serial one-node-at-a-time resize or replacement (`scripts/roll-node.sh`)

For in-place `server_type` resizes (which Hetzner power-cycles) or serial immutable node replacements (`--replace`) without parallel disruption, use `scripts/roll-node.sh` from your cluster's Terraform root:

```sh
# Preview serial roll for one nodepool (dry-run is the default)
/path/to/kube-hetzner/scripts/roll-node.sh --nodepool agent-small --dry-run

# Execute serial in-place resize after updating server_type in kube.tf
/path/to/kube-hetzner/scripts/roll-node.sh --nodepool agent-small --execute --kubeconfig clustername_kubeconfig.yaml

# Execute serial immutable replacement across all static agents
/path/to/kube-hetzner/scripts/roll-node.sh --all-agents --replace --execute --kubeconfig clustername_kubeconfig.yaml --final-apply
```

Supported selectors include `--nodepool <name>`, `--node <k8s-node-name>`, `--target <tf-address>`, `--all-agents`, `--all-control-planes`, and `--all` (agents always roll before control planes; `--replace` refuses to replace a sole control plane to protect etcd). Before mutating each node, the script verifies `/readyz` and all nodes `Ready`, cordons the node, evicts Longhorn replicas on agents (unless `--skip-longhorn-evict`), runs a PDB-respecting `kubectl drain`, applies the targeted Terraform/OpenTofu update, waits for the node to return `Ready`, and restores scheduling/uncordons on in-place updates before moving to the next node.

For staged public-cluster to `nat_router` migrations without concurrent node power-cycles, use `nat_router.retain_node_public_ips` with `scripts/migrate-to-nat-router.sh`; see [Private-network egress](private-network-egress.md#staged-migration-from-a-public-cluster-to-nat_router).

#### Decoupled persistent storage slots (`persistent_volumes`) and same-name node replacement

`persistent_volumes` (Proposal B for [#2299](https://github.com/kube-hetzner/terraform-hcloud-kube-hetzner/issues/2299)) declares standalone location-scoped `hcloud_volume.persistent` slots (default `{}` for zero diff on existing clusters; default `delete_protection = true` per slot) attached separately via `hcloud_volume_attachment.persistent`:

- **Move storage across servers, nodepools, or architectures:** Update `attach_to = { nodepool = "<pool>", node_index = "<idx>" }` to move a volume to another static agent in the same Hetzner `location` (for example x86 to Arm or an old pool to a new pool) without deleting the volume. Set `attach_to = null` to detach cleanly (formatted slots run `sync`, require a clean fail-closed `umount`, and remove their `/etc/fstab` entry before detaching) while keeping the volume and its data intact. If the previous server is permanently dead/unreachable and cannot be SSH-unmounted, remove `terraform_data.configure_persistent_volume["<slot>"]` from state with `terraform state rm` so Terraform can detach and re-attach the volume to the replacement server.
- **Online volume growth:** Increasing `persistent_volumes[*].size` triggers `terraform_data.resize_persistent_volume` (`resize2fs` for `ext4`, `xfs_growfs` for `xfs`) without triggering `terraform_data.configure_persistent_volume` unmount/detach.
- **Same-name node replacement (`append_random_suffix = false`):** When replacing an agent that keeps its Kubernetes node name via `scripts/roll-node.sh --replace` (or `agent_drain_on_destroy` with `delete_node = true`), kube-hetzner automatically deletes both the stale Kubernetes `Node` object and stale `<node>.node-password.k3s` / `<node>.node-password.rke2` `Secret`s in `kube-system` so the replacement joins cleanly under the same node name. `scripts/roll-node.sh --replace` targets attached `hcloud_volume_attachment.persistent`, mount, and resize resources while refusing any plan that would destroy `hcloud_volume.persistent` or mutate unselected attachments. Formatted `/var/longhorn` slots mount by verified existing filesystem UUID before `k3s-agent`/`rke2-agent` starts so Longhorn can reuse existing replicas on the same disk UUID.
- **Longhorn V1/V2 caveats:** Omit `longhorn_volume_size` (or set `longhorn_volume_size = null`) on any agent pool mounting a formatted `persistent_volumes` slot at `/var/longhorn` to avoid mount-path collisions (`longhorn_volume_size = 0` is rejected by variable validation). When moving a disk between **distinct** Kubernetes node names (rather than same-name replacement), drain and evict Longhorn replicas first rather than expecting a differently named node to adopt replicas automatically; for raw Longhorn V2 SPDK slots (`format = false`, `longhorn_v2_disk = true`), evict replicas and remove the `kh-v2-<volume_id>` disk entry from the old `nodes.longhorn.io` CR before changing `attach_to` or detaching (SPDK keeps the raw bdev open until removed), and pass `--final-apply` (or run a final `terraform apply`) after `scripts/roll-node.sh --replace` so `configure_longhorn_v2_disk` converges once scheduling is re-enabled.

### Autoscaling

Enable with `autoscaler_nodepools`. Powered by [Cluster Autoscaler](https://github.com/kubernetes/autoscaler).

> ⚠️ Autoscaled nodes use the effective autoscaler OS snapshot. Ensure it fits every pool's server disk.
> Longhorn storage should stay on static agent nodepools. Autoscaled Longhorn volumes require a write-capable Hetzner token in node user-data and leave detached volumes behind on scale-down.

Cluster Autoscaler will not scale down nodes that run pods with local storage unless explicitly configured to do so. For disposable local data, add `--skip-nodes-with-local-storage=false` to `cluster_autoscaler_extra_args` or annotate individual pods with `cluster-autoscaler.kubernetes.io/safe-to-evict: "true"`.

Hetzner Cloud limits server `user_data` to 32 KiB. Kube-hetzner compresses its large autoscaler cloud-init payloads and rejects an oversized rendered node configuration during `terraform plan`. The v3.2 release canary measured 29,520 bytes before user customizations, so keep custom payloads small and treat the plan guard as a hard API limit. If that guard fails, reduce custom `agent_nodes_custom_config`, `kubelet_config`, `registries_config`, node annotations, or extra bootstrap commands instead of bypassing the limit.

#### Snapshot selection and rollback

`cluster_autoscaler_snapshot_selection = "id"` is the default: keep the selected snapshot while the autoscaler uses its numeric ID, or re-apply the autoscaler configuration before retiring it. With opt-in `"latest"`, each server create selects the newest available snapshot matching `<os>-snapshot=yes,kube-hetzner/os=<os>,kube-hetzner/k8s-distro=<distro>` and the server's actual architecture. The current Packer templates produce these labels for MicroOS and Leap Micro, with `selinux_package_to_install` selecting `k3s` or `rke2`. No additional Terraform/provider version is required; the pinned official autoscaler `v1.33.3` supports this selector contract. Verify custom autoscaler builds separately.

Only configured autoscaler architectures participate, including pools with `min_nodes = max_nodes = 0`. Do not set global `*_snapshot_id` pins for those OS/architecture pairs in `"latest"` mode; static-only architectures can remain pinned. A MicroOS legacy or partially labeled image cannot satisfy the selector.

Static nodes continue to use numeric plan-time IDs. However, `"latest"` adds an available-image filter to the shared Leap Micro lookup for the autoscaler's OS/architecture. This can change the numeric image selected for a newly created static node sharing that pair, for example when a newer matching image is unavailable but an older one is available. Default `"id"` lookup behavior is unchanged. Existing static servers ignore image changes rather than rebuilding automatically.

Publish matching labels only after testing a new image: `"latest"` lets it reach new autoscaled nodes without a Terraform apply gate. Multiple matching snapshots are expected; the API's `created` time, not the `built-at` or `build-id` label, controls selection. Equal creation times have no guaranteed tie-breaker. Keep a known-good matching snapshot for each architecture. Deleting an older image is safe for future selector-based creates only while another compatible match remains; no match fails scale-up, and deletion during a create can still race the API request.

To roll back future creates, exclude the bad image from the selector (for example, remove its `<os>-snapshot=yes` label) and verify the newest remaining match for each architecture. This does not change or repair existing nodes, and an in-flight create may already have selected the bad image. Handle those nodes separately. Switching back to `"id"` pins the current plan-time selection, not automatically the previous good image; inspect the full plan before applying. Static nodes retain numeric IDs, and existing static servers ignore image changes rather than rebuilding automatically. Labels express operator intent, not image provenance: restrict snapshot/label write access in the HCloud project.

#### Repair existing autoscaler update services

New autoscaler nodes restore `health-checker.service` after first boot and match `transactional-update.timer` to `automatically_upgrade_os`. Existing static nodes are repaired automatically on the next apply, including a persistent post-cloud-init repair for legacy payloads that mask the checker again on every boot. Existing autoscaler nodes retain their original cloud-init, so repair them in place one at a time over SSH:

```sh
systemctl unmask health-checker.service
systemctl enable health-checker.service
systemctl is-enabled --quiet health-checker.service

# automatically_upgrade_os = true
systemctl enable --now transactional-update.timer
systemctl is-enabled --quiet transactional-update.timer
systemctl is-active --quiet transactional-update.timer

# automatically_upgrade_os = false: use this instead of the three timer commands above
systemctl disable --now transactional-update.timer
```

Do not start `health-checker.service` manually during the same boot; enabling it restores the next-boot rollback check without evaluating an already-running system as a fresh boot. Autoscaler servers can be selected in HCloud by `hcloud/node-group=<cluster-prefix><pool-name>`.

## Upgrade Repairs

### Repair an existing Hetzner metadata route

The v3.2 metadata fix runs during cloud-init on new and replaced nodes. It changes only a directly connected public-gateway path; private-only nodes and indirect routes remain untouched. On an existing affected node, first confirm the failure:

```sh
ip route get 169.254.169.254
curl --fail --max-time 5 http://169.254.169.254/hetzner/v1/metadata/instance-id
```

If the selected `/32` route points directly at the private gateway and metadata fails, either repair the active public NetworkManager profile to persist `169.254.169.254/32` through `172.31.1.1` with metric `100`, then `nmcli device reapply` and rerun both checks, or replace nodes one at a time after draining them. Do not force this route on NAT/private-only nodes or when `172.31.1.1` is reached through another gateway.

### Migrate an existing K3s Calico IPPool

`calico_values` is a K3s-only strategic-merge patch. Applying or changing it rolls the cluster-wide `calico-node` DaemonSet, so use a maintenance window and verify every Calico pod and node network before continuing. The patch does not mutate an existing IPPool CIDR. Follow Calico's controlled IPPool migration: create the replacement pool, disable allocation from the old pool, move workloads gradually, verify routing and policy, and remove the old pool only after no workload IPs use it. Never delete the active default pool as a shortcut. RKE2 uses its bundled Calico chart and ignores `calico_values`.

### Rotate Secrets encryption keys

Kube-hetzner rejects in-place replacement or disablement of its Terraform-managed one-key EncryptionConfiguration because either can make existing Secrets unreadable. This release does not provide an ownership handoff or multi-key rotation input. Keep the original Terraform state and key. If rotation is required, the supported path is a new cluster with a new key followed by a controlled workload and Secret migration; do not manually replace the file and then continue applying the same configuration.

---

## High Availability

| Control Planes | Recommendation |
|----------------|----------------|
| 3+ (odd numbers) | Full HA with quorum maintenance |
| 2 | Disable auto OS upgrades, manual maintenance |
| 1 | Development only, disable auto upgrades |

See [Rancher's HA documentation](https://rancher.com/docs/k3s/latest/en/installation/ha-embedded/).

### NAT Router High Availability (1–3 Replicas)

`nat_router` supports 1 to 3 replicas via `nat_router.replicas` (defaults to `1`, or `2` when legacy `enable_redundancy = true`), optional per-replica Hetzner locations via `nat_router.locations` (length matching the effective replica count), and an opt-in spread placement group via `nat_router.enable_placement_group = true` (defaults to `false`, leaving existing NAT routers untouched; enabling it on live NAT servers briefly powers them off/on in-place, so stagger with `-target` on redundant clusters if zero-downtime egress is required).

For multi-replica NAT tiers (`replicas > 1`), `keepalived` coordinates active/standby failover with an N-peer converging VIP handoff (`hcloud-alias-failover.sh` removes the VIP from whichever peers hold it, preserves non-VIP aliases, serializes concurrent transitions with `flock`, and recovers stranded/unowned VIPs) and `hcloud-alias-selfheal.timer` (reconciles drifted VIP ownership every 20 seconds on the active VRRP master with zero Hetzner API calls from standbys). Scaling redundant replicas (for example `2` to `3`) also re-renders `keepalived.conf` via `wait-for-private-ip.service` during reconciliation (note: transitioning an existing live `1`-replica NAT router to `2+` cannot happen in-place because `hcloud_server.nat_router` ignores `network` changes and replica `0` would retain `.1` instead of `.2`). One active router handles egress at a time (`nopreempt` prevents automatic failback on recovery).

## Bootstrap Version Overrides

When following a release channel (`k3s_channel` or `rke2_channel` with `rke2_version = ""`) with System Upgrade Controller enabled, set `k3s_bootstrap_version` or `rke2_bootstrap_version` to pin the exact release tag used for initial node and autoscaler bootstrap (verified against reviewed digests or `*_artifact_sha256` / official checksums) while System Upgrade Controller continues tracking the configured channel. Bootstrap overrides are mutually exclusive with `k3s_version` / `rke2_version` and must match the minor version when paired with an explicit minor channel (such as `"v1.36"`).

## Longhorn V2 SPDK Data Engine

Classic Longhorn V1 (`longhorn_data_engine = "v1"`) remains the default. Set `longhorn_data_engine = "v2"` (or `"both"` to run V1 and V2 side by side) with `enable_longhorn = true` to enable the SPDK userspace block engine:

- **Pre-kubelet node setup:** V2-enabled nodes load `nvme_tcp` (fail-closed) and reserve `longhorn_v2_hugepages_2mi` 2 MiB hugepages (default `1024` = `2048 MiB`) via cloud-init before `kubelet` starts, and Longhorn receives `v1DataEngine`, `v2DataEngine`, `dataEngineHugepageEnabled`, `dataEngineMemorySize`, `dataEngineInterruptModeEnabled` (`longhorn_v2_interrupt_mode = true` by default), and `dataEngineCPUMask` (`longhorn_v2_cpu_mask = "0x3"` by default) plus a `longhorn-v2` `StorageClass`.
- **Chart & Kubernetes versions:** Leaving `longhorn_version` unset defaults to `v1.12.2` when V2 is enabled (keeping `v1.12.0` for V1-only clusters). Optional `v1.13.1` (any chart `>= v1.13.0`) requires Kubernetes `>= v1.34`.
- **RAM/CPU contract & `disable_longhorn_v2`:** Every V2-enabled node requires at least `2` vCPUs and RAM `>= (longhorn_v2_hugepages_2mi * 2 MiB) + 2048 MiB`. Set `disable_longhorn_v2 = true` on non-storage agent/autoscaler pools (or per-node `nodes.<key>.disable_longhorn_v2`) to skip hugepages/`nvme_tcp` setup and label those nodes `node.longhorn.io/disable-v2-data-engine=true`; control planes default to `!allow_scheduling_on_control_plane`.
- **Raw block disk registration:** In `"v2"` mode, static agent `longhorn_volume_size` Hetzner Volumes are left raw/unformatted and automatically registered as Longhorn V2 block disks (`diskType: block`, `diskDriver: auto`). In `"both"` mode, keep `longhorn_volume_size` for V1 and attach raw `attached_volumes` (`format = false`, `mount_path` omitted) with `labels = { "kube-hetzner/longhorn-v2-disk" = "true" }` for automatic V2 block disk registration.
- **Migrating an existing Longhorn V1 cluster to V2 (important):**
  - Do **not** switch an existing `longhorn_data_engine = "v1"` cluster that uses `longhorn_volume_size` directly to `"v2"`: changing `hcloud_volume.longhorn_volume.format` from `"ext4"`/`"xfs"` to `null` forces Hetzner volume replacement (data loss). Instead, switch to `longhorn_data_engine = "both"`, add new V2-capable nodepools or raw `attached_volumes` (`format = false`, `labels = { "kube-hetzner/longhorn-v2-disk" = "true" }`), migrate workloads to `longhorn-v2`, and retire old V1 volumes afterward.
  - Because `hcloud_server` ignores `user_data` changes after initial creation (`ignore_changes = [user_data]`), flipping `longhorn_data_engine` on an existing cluster does not retroactively configure `nvme_tcp` or `vm.nr_hugepages` on existing static nodes; either roll/replace those nodes (for example via `scripts/roll-node.sh --replace`) or configure `/etc/modules-load.d/99-longhorn-v2.conf` and `/etc/sysctl.d/99-longhorn-v2-hugepages.conf` manually and reboot before scheduling V2 replicas on them.
- **Changing `longhorn-v2` StorageClass parameters:** Kubernetes treats `StorageClass.parameters` as immutable. If you later change `longhorn_replica_count` or `longhorn_fstype` on a V2-enabled cluster, delete the existing `longhorn-v2` `StorageClass` (`kubectl delete sc longhorn-v2`) before re-applying so `kubectl apply -k /var/post_install` recreates it cleanly.

---

## Dedicated Servers

Integrate Hetzner Robot servers via [the dedicated server guide](add-robot-server.md).

---

## Adding Extras

Use [Kustomize](https://kustomize.io) for additional deployments:

1. Create a source folder (default: `extra-manifests`) with your `kustomization.yaml.tpl` and manifests.
2. Configure one or more ordered sets with `user_kustomizations`.
3. Each set supports template parameters, optional pre-commands, and post-commands.
4. Sets are applied sequentially with `kubectl apply -k`.
