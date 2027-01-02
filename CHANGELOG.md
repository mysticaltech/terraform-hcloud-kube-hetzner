# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [3.8.0] - 2027-01-02

### ⚠️ Upgrade Notes

- **Zero protected cloud infrastructure replacement**: Upgrading an existing cluster from `v3.7.0` to `v3.8.0` does **not** recreate or destroy any Hetzner servers, networks, volumes, load balancers, or IPs. Existing clusters using default unset addon versions see an expected, idempotent operational `terraform_data.kustomization` + `post_install_readiness` (or `rke2_kustomization` + `rke2_post_install_readiness`, plus `configure_autoscaler` when autoscaler pools exist) replay to roll out the updated addon charts and manifests; pin any individual `*_version` variable if you want to stay on an older addon release.
- **K3s & RKE2 `stable`/`latest` channel bootstrap moved to `v1.37.4`**: Aligns fresh node & autoscaler bootstrap with upstream `update.k3s.io` / `update.rke2.io` `stable` channels (`v1.37.4+k3s1` / `v1.37.4+rke2r1`). Existing K3s static nodes and default RKE2 clusters (`rke2_version = "v1.32.5+rke2r1"`) are untouched. **Existing RKE2 clusters explicitly using `rke2_version = ""` with `rke2_channel = "stable"` or `"latest"`** will update `/etc/rancher/rke2/config.yaml` via `terraform_data.control_plane_config_rke2` (suppressing bundled `rke2-ingress-nginx` and `rke2-gateway-api-crd` via `ingress-controller: ["none"]` / `disable`) and restart `rke2-server` (or touch the Kured sentinel); review `docs/upgrades.md` before upgrading an RKE2 cluster that relies on RKE2's bundled Gateway API CRDs, or pin `rke2_channel = "v1.36"` / exact `rke2_version`. Pin `k3s_channel = "v1.36"` (now `v1.36.8+k3s1`) or `k3s_version` / `k3s_bootstrap_version` to stay on `v1.36`.
- **Hetzner CCM `1.39.3` Robot server ExternalIP cleanup**: On clusters with `enable_robot_ccm = true` and `load-balancer.hetzner.cloud/use-private-ip: "true"` (default), Hetzner CCM `1.39.1+` automatically removes leftover `ExternalIP` targets on Robot servers once private `InternalIP` targets are active; verify Robot `InternalIP` targets are healthy before upgrading, or pin `hetzner_ccm_version = "1.33.0"`.
- **Non-breaking major/minor lines intentionally preserved**: To prevent surprise breaking upgrades on existing clusters, defaults remain on non-breaking lines for Traefik (`42.4.3`, avoiding `43.x` major chart/CRD/PDB changes), HAProxy (`1.54.4` / controller `3.2.19`, avoiding `1.55+` / controller `3.4.0` removal of config snippets and `server-slots`), Cert-Manager (`v1.20.5`, avoiding `v1.21`/`v1.22` Helm schema, `TokenRequest` RBAC, and `P-256 -> P-384` curve changes), Cluster Autoscaler (`v1.34.6`, keeping DRA disabled by default so Kubernetes `v1.32`/`v1.33` clusters do not fail watching `resource.k8s.io/v1`), and Rancher (`2.14.3`, latest `2.14.x` in the `stable` chart repo). Operators who want newer major/minor lines can opt in explicitly via `traefik_version`, `haproxy_version`, `cert_manager_version`, or `cluster_autoscaler_version`.

### 🔒 Security

- **Hetzner CSI Driver `2.21.2` -> `2.25.0`**: Incorporates Go security updates addressing `CVE-2026-78663` (CRITICAL), `CVE-2026-111943`, and 7 additional Go sidecar CVEs, adds Kubernetes `v1.37` support, and supports disabling dm-crypt workqueues on LUKS volumes.
- **Hetzner Cloud Controller Manager `1.33.0` -> `1.39.3`**: Mitigates Go `CVE-2026-111943`, adds Kubernetes `v1.37` support and Load Balancer Primary IP support.
- **Cert-Manager `v1.20.3` -> `v1.20.5`**: Rebuilt on Debian 13 with Go `1.26.10` (`CVE-2026-111943` mitigation) and removes trust in the compromised eMudhra CA (`emSign ECC Root CA - G3`) on the same non-breaking `v1.20` minor line.
- **System Upgrade Controller `v0.18.0` -> `v0.21.1`**: Go `1.26.11` and `cel-go v0.30.0` security fixes plus Kubernetes `v1.36`/`v1.37` compatibility.
- **Cluster Autoscaler `v1.33.3` -> `v1.34.6`**: Rebuilt with Go `1.26.10` (`CVE-2026-111943` / `GO-2026-6809` mitigation and refreshed Distroless trust bundle) while keeping Dynamic Resource Allocation disabled by default for full Kubernetes `v1.32`–`v1.37` compatibility.
- **K3s & RKE2 channel refreshes**: Refreshed `v1.36` channels to `v1.36.8+k3s1` / `v1.36.8+rke2r1` and aligned `stable`/`latest` channels with upstream `v1.37.4+k3s1` / `v1.37.4+rke2r1` (all backed by official SHA-256 digests).

### 🔧 Changes

- **Addon & CNI patch refreshes**:
  - Cilium `1.19.3` -> `1.19.12` (same `1.19` minor line)
  - Longhorn default `v1.12.0` -> `v1.12.2` (aligns V1 default with V2 default, `kubeVersion >= 1.25.0`)
  - Calico `v3.32.1` -> `v3.32.4` (same `v3.32` minor line)
  - HAProxy Ingress Controller chart `1.52.1` -> `1.54.4` (HAProxy controller `3.2.12` -> `3.2.19`, preserving config snippets and `server-slots`, `kubeVersion >= 1.23.0`)
  - CSI Driver SMB `1.20.3` -> `1.20.4`
  - Held Rancher at `2.14.3`, Kured at `1.23.0`, NGINX Ingress at `4.15.1`, and Traefik at `42.4.3`.

## [3.7.0] - 2027-01-02

### ⚠️ Upgrade Notes

- **Zero breaking changes / zero diff on default clusters**: Existing clusters with default `persistent_volumes = {}` and `agent_drain_on_destroy = null` see zero diff and zero Hetzner server or volume changes. Existing clusters that opted into `agent_drain_on_destroy != null` see a safe in-place `input` update on `terraform_data.agent_drain_on_destroy` (no replacement, no drain triggered) to pick up the node-password secret cleanup and FD hygiene.
- **Same-name node-password secret cleanup**: When `agent_drain_on_destroy` is armed with `delete_node = true`, and during `scripts/roll-node.sh --replace`, kube-hetzner now also deletes stale `<node>.node-password.k3s` and `<node>.node-password.rke2` Secrets in `kube-system` alongside the Node object so same-name replacement nodes (`append_random_suffix = false`) rejoin cleanly.
- **Longhorn V2 SPDK raw persistent volumes**: Before moving (`attach_to` change) or detaching (`attach_to = null`) a raw V2 `persistent_volumes` slot (`format = false`, `longhorn_v2_disk = true`), evict replicas and remove the `kh-v2-<volume_id>` disk entry from the old `nodes.longhorn.io` CR so SPDK releases the raw block device cleanly. When using `scripts/roll-node.sh --replace` on a Longhorn V2 cluster, pass `--final-apply` (or run a final `terraform apply`) so `configure_longhorn_v2_disk` converges once scheduling is re-enabled.

### 🚀 New Features

- **Opt-In Decoupled Persistent Storage Volume Slots (`persistent_volumes`)** — Resolves the remaining storage-decoupling half of [#2299](https://github.com/kube-hetzner/terraform-hcloud-kube-hetzner/issues/2299) (thanks `@clemlesne`!) with zero breaking changes on existing v3 clusters: declare standalone location-scoped `hcloud_volume.persistent` slots (default `delete_protection = true`) attached dynamically via `hcloud_volume_attachment.persistent` to any static agent (`{ nodepool, node_index }`) or detached (`attach_to = null`) without deleting data. Formatted `ext4`/`xfs` slots mount by verified existing filesystem UUID before `k3s-agent`/`rke2-agent` starts (never reformatting on re-attach), grow online without unmounting (`terraform_data.resize_persistent_volume`, with virtio-scsi rescan), serialize `/etc/fstab` edits with `flock`, and cleanly flush/unmount/clean `/etc/fstab` before detach. Raw slots (`format = false`, `longhorn_v2_disk = true`) register automatically as Longhorn V2 SPDK block disks. Includes `output.persistent_volumes` and plan-time location, unique effective volume name, mount-path collision/prefix overlap, V2, and 16-volume-per-server contract guards.
- **Same-Name Node Rejoin & Persistent-Volume-Aware `scripts/roll-node.sh --replace`** — `agent_drain_on_destroy` (when `delete_node = true`) and `scripts/roll-node.sh --replace` now remove stale `<node>.node-password.k3s` and `<node>.node-password.rke2` Secrets in `kube-system` alongside the Node object so replacement nodes using `append_random_suffix = false` rejoin cleanly under the same node name. `scripts/roll-node.sh --replace` automatically targets attached `hcloud_volume_attachment.persistent`, mount, and resize resources for the replaced agent, clears `evictionRequested` on the empty Longhorn node CR before same-name rejoin, refreshes state between rolled nodes, and refuses any plan that would destroy `hcloud_volume.persistent` or mutate unselected `hcloud_server` / `hcloud_volume_attachment.persistent` resources.

### 📚 Documentation

- Documented decoupled `persistent_volumes`, cross-node/cross-architecture storage moves, and same-name replacement in `docs/operations.md`, `docs/llms.md`, `kube.tf.example`, and `.claude/skills/kh-assistant/SKILL.md`.

## [3.6.0] - 2027-01-02

### ⚠️ Upgrade Notes

- **Zero breaking changes / byte-identical default behavior**: Existing Leap Micro (`leapmicro`) and MicroOS (`microos`) clusters, as well as default Longhorn V1 (`longhorn_data_engine = "v1"`) clusters, retain 100% byte-identical defaults, cloud-init payloads, and Terraform plans with zero Hetzner server replacement ([issue #2316](https://github.com/kube-hetzner/terraform-hcloud-kube-hetzner/issues/2316), [issue #2310](https://github.com/kube-hetzner/terraform-hcloud-kube-hetzner/issues/2310)).
- **Opt-in Longhorn V2 SPDK requirements**: Enabling `longhorn_data_engine = "v2"` or `"both"` requires `enable_longhorn = true`, `longhorn_version >= v1.12.2` (defaults to `v1.12.2` when unset; optional `v1.13.1` / any `>= v1.13.0` requires Kubernetes `>= v1.34`), at least one V2-enabled node or active autoscaler pool (`disable_longhorn_v2 = false`), and `>= 2` vCPUs plus `RAM >= (longhorn_v2_hugepages_2mi * 2 MiB) + 2048 MiB` on every V2-enabled node. Existing Longhorn V1 clusters with `longhorn_volume_size` must **not** flip directly from `"v1"` to `"v2"` (`hcloud_volume.format` forces volume recreation); transition via `"both"` + raw `attached_volumes` or new V2 nodepools, and roll/replace existing static nodes because `hcloud_server` ignores `user_data` updates ([issue #2310](https://github.com/kube-hetzner/terraform-hcloud-kube-hetzner/issues/2310)).

### 🚀 New Features

- **Opt-in openSUSE Leap 16.1 Immutable OS support (`os = "leap-immutable"`)**: Added verified Packer template [`packer-template/hcloud-leap-immutable-snapshots.pkr.hcl`](https://github.com/kube-hetzner/terraform-hcloud-kube-hetzner/blob/master/packer-template/hcloud-leap-immutable-snapshots.pkr.hcl) and verifier `packer-template/scripts/verify-leap-immutable-image.sh` pinned to GPG-verified openSUSE Leap 16.1 Immutable `x86_64` / `aarch64` Base-qcow digests, along with `leap_immutable_x86_snapshot_id`, `leap_immutable_arm_snapshot_id`, count-gated `hcloud_image` lookups, autoscaler snapshot selection, and SELinux cloud-init parity while keeping `leapmicro` as the unchanged default ([issue #2316](https://github.com/kube-hetzner/terraform-hcloud-kube-hetzner/issues/2316); thanks `@pschiffe`).
- **Opt-in Longhorn V2 SPDK data engine & raw block disk registration**: Added `longhorn_data_engine` (`"v1"` | `"v2"` | `"both"`, default `"v1"`), `longhorn_v2_hugepages_2mi` (default `1024` = `2048 MiB`), `longhorn_v2_cpu_mask` (default `"0x3"`), `longhorn_v2_interrupt_mode` (default `true`), and per-nodepool/per-node `disable_longhorn_v2` overrides (control planes default to `!allow_scheduling_on_control_plane`). V2-enabled static and autoscaler nodes load `nvme_tcp` (fail-closed) and configure `vm.nr_hugepages` before `kubelet` starts, emit Longhorn `DataEngineSpecific` Helm settings and a `longhorn-v2` `StorageClass`, leave `longhorn_volume` raw in `"v2"` mode, and automatically register raw `longhorn_volume` and `kube-hetzner/longhorn-v2-disk = "true"` raw `attached_volumes` via `terraform_data.configure_longhorn_v2_disk` ([issue #2310](https://github.com/kube-hetzner/terraform-hcloud-kube-hetzner/issues/2310); thanks `@clemlesne`).

### 📚 Documentation

- Documented openSUSE Leap 16.1 Immutable (`os = "leap-immutable"`, `leap_immutable_x86_snapshot_id`, `leap_immutable_arm_snapshot_id`) and opt-in Longhorn V2 SPDK (`longhorn_data_engine`, `longhorn_v2_hugepages_2mi`, `longhorn_v2_cpu_mask`, `longhorn_v2_interrupt_mode`, `disable_longhorn_v2`, and `kube-hetzner/longhorn-v2-disk = "true"` raw `attached_volumes`) across `kube.tf.example`, `docs/llms.md`, `docs/support-matrix.md`, `docs/operations.md`, and `.claude/skills/kh-assistant/SKILL.md`; updated release references to `v3.6.0` in `README.md`, `kube.tf.example`, `docs/llms.md`, `docs/v2-to-v3-migration.md`, and `.claude/skills/kh-assistant/SKILL.md`, and regenerated `docs/terraform.md` and `site-docs/`.

## [3.5.0] - 2027-01-01

### ⚠️ Upgrade Notes

- **K3s `enable_kube_proxy = false` clusters**: Existing K3s clusters with `enable_kube_proxy = false` add `terraform_data.k3s_control_plane_kube_proxy_verify`, `terraform_data.k3s_agent_kube_proxy_reconcile`, and `terraform_data.k3s_robot_agent_kube_proxy_reconcile` before `terraform_data.kustomization` with zero Hetzner server replacement. Already-converged control planes and static/Robot agents already off port `:10256` pass as a zero-restart no-op; clusters with default `enable_kube_proxy = true` or running RKE2 have zero diff. When `kubernetes_config_updates_use_kured_sentinel = true` deferred control-plane restarts during an in-place `true -> false` transition, `k3s_control_plane_kube_proxy_verify` fails closed until Kured reboots all control planes. Existing autoscaler nodes are not restarted in place by Terraform and must be recycled if transitioned in place ([issue #2288](https://github.com/kube-hetzner/terraform-hcloud-kube-hetzner/issues/2288)).
- **`agent_drain_on_destroy` and `nat_router.retain_node_public_ips` opt-in defaults**: Both `agent_drain_on_destroy` (`null`) and `nat_router.retain_node_public_ips` (`false`) default to zero-diff no-ops on existing clusters. When `agent_drain_on_destroy = { enabled = true }` is active, disarm it first (`agent_drain_on_destroy = { enabled = false }` + `terraform apply`) while the first control plane is SSH-reachable before running a full cluster destroy or removing the block, or remove the drain guard from state with `terraform state rm` if SSH itself is unreachable ([issue #2299](https://github.com/kube-hetzner/terraform-hcloud-kube-hetzner/issues/2299), [issue #2283](https://github.com/kube-hetzner/terraform-hcloud-kube-hetzner/issues/2283)).

### 🚀 New Features

- **Staged public-cluster to `nat_router` migration**: Added `nat_router.retain_node_public_ips` (default `false`), in-place private route reconcilers (`terraform_data.nat_router_cp_route_reconcile` and `terraform_data.nat_router_agent_route_reconcile`) that connect over the NAT bastion to persist the NetworkManager private fallback default route (`0.0.0.0/0 <gw> metric 30000`) and verify NAT gateway reachability while keeping public IPs online, and `scripts/migrate-to-nat-router.sh` (`--dry-run`, `--execute`, `--final-apply`) to withdraw public IPs one node at a time (agents with cordon/drain, then control planes) with post-reboot egress and Kubernetes Ready verification ([issue #2283](https://github.com/kube-hetzner/terraform-hcloud-kube-hetzner/issues/2283); thanks `@clemlesne`).
- **Opt-in destroy-time static agent drain guard & serial node roll helper**: Added `agent_drain_on_destroy` (`nullable = true`, default `null`) to run `flock`-serialized Longhorn replica eviction, PodDisruptionBudget-respecting `kubectl drain`, and optional Node deletion on the first control plane (failing closed) before Terraform destroys a static agent server or its attached volumes, plus `scripts/roll-node.sh` (`--dry-run`, `--execute`, `--nodepool`, `--node`, `--target`, `--all-agents`, `--all-control-planes`, `--all`, `--replace`, `--final-apply`) for safe one-node-at-a-time in-place `server_type` resizes and serial immutable replacements ([issue #2299](https://github.com/kube-hetzner/terraform-hcloud-kube-hetzner/issues/2299); thanks `@clemlesne`).
- **Opt-in HAProxy node public-IP PROXY-protocol allowlist**: Added `haproxy_trust_node_public_ips` (`bool`, default `false`) to append active static control-plane and agent public IPv4 (`/32`) and IPv6 (`/128`) addresses (deduplicated) to HAProxy's `controller.config.proxy-protocol` allowlist alongside `127.0.0.1/32`, `10.0.0.0/8`, and `haproxy_additional_proxy_protocol_ips` for public-IP Cilium + `enable_kube_proxy = true` same-node hairpin traffic ([issue #2288](https://github.com/kube-hetzner/terraform-hcloud-kube-hetzner/issues/2288); thanks `@ChrisKretschmer`).

### 🐛 Bug Fixes

- **K3s `enable_kube_proxy = false` agent reconciliation**: Added `terraform_data.k3s_control_plane_kube_proxy_verify`, `terraform_data.k3s_agent_kube_proxy_reconcile`, and `terraform_data.k3s_robot_agent_kube_proxy_reconcile` ordered before `terraform_data.kustomization` so static and Robot K3s agents restart and release TCP `:10256` after control planes converge with `disable-kube-proxy: true`, preventing Cilium `CrashLoopBackOff` on `kubeProxyReplacement: true` (`0.0.0.0:10256`) during in-place transitions ([issue #2288](https://github.com/kube-hetzner/terraform-hcloud-kube-hetzner/issues/2288); thanks `@ChrisKretschmer`).

### 📚 Documentation

- Documented the staged public-to-`nat_router` migration workflow in [`docs/private-network-egress.md`](https://github.com/kube-hetzner/terraform-hcloud-kube-hetzner/blob/master/docs/private-network-egress.md), `agent_drain_on_destroy` and `scripts/roll-node.sh` in [`docs/operations.md`](https://github.com/kube-hetzner/terraform-hcloud-kube-hetzner/blob/master/docs/operations.md), `haproxy_trust_node_public_ips` in [`docs/haproxy-proxy-protocol.md`](https://github.com/kube-hetzner/terraform-hcloud-kube-hetzner/blob/master/docs/haproxy-proxy-protocol.md), and K3s `enable_kube_proxy = false` reconciliation in [`docs/cilium-upgrades.md`](https://github.com/kube-hetzner/terraform-hcloud-kube-hetzner/blob/master/docs/cilium-upgrades.md) and [`docs/troubleshooting.md`](https://github.com/kube-hetzner/terraform-hcloud-kube-hetzner/blob/master/docs/troubleshooting.md); synchronized `README.md`, `kube.tf.example`, `docs/llms.md`, `docs/v2-to-v3-migration.md`, `docs/terraform.md`, `site-docs/`, and `.claude/skills/kh-assistant/SKILL.md`.

## [3.4.1] - 2027-01-01

### ⚠️ Upgrade Notes

- **`system_upgrade_schedule_window` with `startTime`/`endTime` but no `days`**: System Upgrade Controller never opened that window, so no upgrades ran. They now run every day inside the window after the next apply, which replays `terraform_data.kustomization`/`rke2_kustomization` and `post_install_readiness`/`rke2_post_install_readiness` with zero HCloud infrastructure replacement. A cluster that has fallen behind goes straight to the configured channel or version, and Kubernetes upgrades must not skip minor versions, so check the running version before applying ([PR #2330](https://github.com/kube-hetzner/terraform-hcloud-kube-hetzner/pull/2330)).
- **Existing NAT router clusters**: Adding `reconcile_sha` to `terraform_data.nat_router_config.triggers_replace` triggers a one-time idempotent `terraform_data.nat_router_config` replay on apply with zero Hetzner server replacement and zero `nat_router_await_cloud_init` replay; on redundant NAT pairs/trios `keepalived` restarts briefly, so apply in a maintenance window or one router at a time if zero-blip egress matters ([issue #2331](https://github.com/kube-hetzner/terraform-hcloud-kube-hetzner/issues/2331)).
- **Traefik security advisory**: The reviewed default Traefik chart remains on `42.4.3` (Proxy `v3.7.20`) to preserve Gateway API `v1.4.1` and Cilium compatibility without forcing a breaking CRD jump to Gateway API `v1.7.0` (required by Traefik chart `43.x` / Proxy `v3.8.x`). Because Traefik Proxy `v3.7.21` and `v3.7.23` fix 7 high-severity CVEs (`GHSA-h422-c34x-hh7w`, `GHSA-m3gr-xf9r-m4pm`, `GHSA-mr26-95m4-7g93`, `GHSA-wggr-xpvg-397w`, `GHSA-7vpc-68c2-vjw4`, `GHSA-h7j7-gm2j-mq6j`, `GHSA-jh7r-pf92-7jp8`), operators using Traefik on chart `42.4.3` are strongly encouraged to set `traefik_image_tag = "v3.7.23"` and review [Traefik v3.7 migration notes](https://doc.traefik.io/traefik/v3.7/migrate/v3/).

### 🔒 Security

- Added official `amd64` and `arm64` SHA-256 digests for `v1.36.8+k3s1`, `v1.35.12+k3s1`, `v1.36.8+rke2r1`, and `v1.35.12+rke2r1` so operators can pin them via `k3s_bootstrap_version` / `rke2_bootstrap_version` or exact version overrides without altering existing channel manifests.
- Refreshed GPG-verified openSUSE MicroOS Tumbleweed x86 (2026-12-30) and ARM (2026-12-24) rolling appliance SHA-256 pins (`packer-template/hcloud-microos-snapshots.pkr.hcl` and `packer-template/security-bundle.sha256`).

### 🐛 Bug Fixes

- `system_upgrade_schedule_window` no longer fails the plan when `startTime` or `endTime` is omitted (or `timeZone` is `""`); omitted `days` now defaults to every day and omitted `startTime`/`endTime` default to `00:00`/`23:59:59` across both K3s and RKE2 upgrade plans ([PR #2330](https://github.com/kube-hetzner/terraform-hcloud-kube-hetzner/pull/2330); thanks `@Neaj-Morshad-101`).
- `terraform_data.nat_router_config` now hashes the rendered `templates/nat-router-reconcile.sh.tpl` (`reconcile_sha`) in `triggers_replace` so toggling `enable_ssh_port_reconcile` on an existing NAT router cluster (or shipping future reconcile script updates) reliably triggers NAT router reconciliation without replacing NAT servers ([issue #2331](https://github.com/kube-hetzner/terraform-hcloud-kube-hetzner/issues/2331); thanks `@yuxino`).

### 📚 Documentation

- Fixed `system_upgrade_schedule_window` field names in `docs/llms.md` (`startTime`, `endTime`, `timeZone`), synchronized variable/example/generated docs and release baseline references for `v3.4.1`, and refreshed maintainer skills (`.claude/skills/`).

## [3.4.0] - 2026-12-19

### ⚠️ Upgrade Notes

- **Existing 2-replica NAT router clusters**: `terraform_data.nat_router_await_cloud_init` and `terraform_data.nat_router_config` replay once on apply to install the N-peer converging VIP handoff (`hcloud-alias-failover.sh`) and `hcloud-alias-selfheal.timer` with zero Hetzner server replacement. Single-router NAT clusters (`replicas = 1` / `enable_redundancy = false`) keep byte-identical templates ([issue #2282](https://github.com/kube-hetzner/terraform-hcloud-kube-hetzner/issues/2282)).
- **Existing `v1.37` channel clusters with `autoscaler_nodepools`**: Because the `v1.37` bootstrap channel manifest advances from `v1.37.3` to `v1.37.4`, clusters tracking `k3s_channel = "v1.37"` or `rke2_channel = "v1.37"` (with `rke2_version = ""`) that also define `autoscaler_nodepools` experience a one-time `terraform_data.configure_autoscaler` replay (zero server replacement). Clusters wanting to keep autoscaler bootstrap on `v1.37.3` can pin `k3s_bootstrap_version = "v1.37.3+k3s1"` or `rke2_bootstrap_version = "v1.37.3+rke2r1"`; all other clusters (`stable`, `latest`, `v1.36`, or exact pins) have zero diff.

### 🔒 Security

- Added official `v1.37.4+k3s1` and `v1.37.4+rke2r1` (`amd64` and `arm64`) SHA-256 digests and updated the `v1.37` bootstrap channel manifest to `v1.37.4`, retaining earlier reviewed digests and keeping `stable`, `latest`, and `v1.36` untouched.
- Refreshed GPG-verified openSUSE MicroOS Tumbleweed x86 and ARM rolling image SHA-256 pins (`packer-template/hcloud-microos-snapshots.pkr.hcl` and `packer-template/security-bundle.sha256`).

### 🚀 New Features

- **N-replica self-healing NAT router**: Extended `nat_router` with `replicas` (`1` to `3`, defaulting to `1` or `2` when `enable_redundancy = true`), per-replica `locations`, and opt-in `enable_placement_group` (default `false` so existing NAT servers are untouched; enabling on live NAT routers briefly powers servers off/on in-place via Hetzner's placement-group API). Upgraded `hcloud-alias-failover.sh` (both cloud-init and reconcile paths) to an `flock`-serialized N-peer converging handoff that clears the VIP from whichever peers currently hold it, preserves non-VIP aliases, and recovers stranded/unowned VIPs or deleted peers; added `hcloud-alias-selfheal.timer` for 20-second active-master drift recovery with zero API calls on standbys; and re-rendered `keepalived.conf` via `wait-for-private-ip.service` when scaling replicas ([issue #2282](https://github.com/kube-hetzner/terraform-hcloud-kube-hetzner/issues/2282); thanks `@clemlesne`).
- **Staged zero-lockout `ssh_port` migration & in-place reconciliation**: Added `ssh_additional_ports` (up to 4 unique ports excluding `ssh_port`) and `enable_ssh_port_reconcile` (default `false`) across firewall rules, static and autoscaler cloud-init drop-ins, SELinux `ssh_port_t` labeling (preventing autoscaler fleet splits), in-place `terraform_data.ssh_port_reconcile` on static control planes and agents (`sshd -t`, `ss -tlnHp` (`sshd|systemd`) listener verification, and automatic rollback), and in-place NAT router SSH reconciliation without server replacement ([issue #2285](https://github.com/kube-hetzner/terraform-hcloud-kube-hetzner/issues/2285); thanks `@clemlesne`).
- **Autoscaler cloud-init hooks & raw block `attached_volumes`**: Added `extra_write_files` and `extra_runcmd` (executed before `install-k8s-agent.sh` so hugepages, sysctls, and kernel modules apply before `kubelet` starts) to `autoscaler_nodepools`. Added `format = optional(bool, true)` and optional `mount_path` when `format = false` to `attached_volumes` on control-plane and agent pools (pool-level and `nodes` map overrides) for raw, unformatted, unmounted block devices (such as Longhorn V2 SPDK, Ceph, ZFS, or custom LVM) ([issue #2310](https://github.com/kube-hetzner/terraform-hcloud-kube-hetzner/issues/2310); thanks `@clemlesne`).
- **Separate Kubernetes bootstrap version overrides**: Added `k3s_bootstrap_version` and `rke2_bootstrap_version` (default `""`) to pin the exact initial/autoscaler bootstrap release (verified against reviewed digests or `*_artifact_sha256` / official checksums) while System Upgrade Controller continues tracking `k3s_channel` / `rke2_channel`. Mutually exclusive with `k3s_version` / `rke2_version` and requires minor-version alignment with explicit minor channels ([discussion #2317](https://github.com/kube-hetzner/terraform-hcloud-kube-hetzner/discussions/2317); thanks `@loxy`).

### 🔧 Changes

- Bumped `astral-sh/setup-uv` CI action from `v7.6.0` to `v10.4.2` ([PR #2327](https://github.com/kube-hetzner/terraform-hcloud-kube-hetzner/pull/2327)).

### 📚 Documentation

- Documented the 3-step zero-lockout `ssh_port` migration workflow in [`docs/ssh.md`](https://github.com/kube-hetzner/terraform-hcloud-kube-hetzner/blob/master/docs/ssh.md#ssh-port-lifecycle), N-replica NAT router operations and bootstrap overrides in [`docs/operations.md`](https://github.com/kube-hetzner/terraform-hcloud-kube-hetzner/blob/master/docs/operations.md), and synchronized variable/example/generated docs (`docs/llms.md`, `kube.tf.example`, `docs/terraform.md`, `site-docs/`, and release baseline references) for `v3.4.0`.

## [3.3.0] - 2026-12-15

### ⚠️ Upgrade Notes

- **Traefik default chart update (`41.7.0` -> `42.4.3`)**: The reviewed default Traefik chart updates from `41.7.0` (Proxy `v3.7.14`) to `42.4.3` (Proxy `v3.7.20`). Chart `42.4.3` requires Kubernetes `>= 1.30.0`, adds a 5-second graceful shutdown (`requestAcceptGraceTimeout: 5s`), and chart `42.3.1+` strictly rejects the removed legacy `service.type` key (custom `traefik_values` or `traefik_merge_values` must use `service.spec.type`). This update causes expected operational `terraform_data` replays (`kustomization`/`rke2_kustomization` and `post_install_readiness`) with zero HCloud infrastructure replacement. `traefik_image_tag` remains empty by default; operators wanting `v3.7.22` can explicitly set `traefik_image_tag = "v3.7.22"`. Review [chart CRD upgrade instructions](https://github.com/traefik/traefik-helm-chart/tree/v42.4.3#upgrading) and [Traefik migration notes](https://doc.traefik.io/traefik/v3.7/migrate/v3/) before upgrading.
- **Provider lockfile refresh (`loafoe/ssh` `2.7.0` -> `2.9.0`)**: Existing deployments should run `terraform init -upgrade` (or `tofu init -upgrade`) when upgrading to `v3.3.0` so the provider lockfile updates to `loafoe/ssh` `2.9.0`. Upgrading `loafoe/ssh` also causes a harmless one-time replacement of the SSH kubeconfig-fetch resource (`ssh_sensitive_resource.kubeconfig`) and `local_sensitive_file.kubeconfig` with zero Hetzner Cloud infrastructure impact (#2307).
- RKE2 v1.36+ server configuration now explicitly disables distribution-bundled ingress so it cannot compete with KH's selected controller. Existing v1.36+ configurations may require a managed server-config rollout; inspect the saved plan and use the serial upgrade procedure in [the upgrade guide](https://github.com/kube-hetzner/terraform-hcloud-kube-hetzner/blob/master/docs/upgrades.md). The older pinned default remains unchanged. Explicit custom server-config overrides are not rewritten.
- Resolved initial RKE2 v1.37+ configurations also disable the independent bundled Gateway API CRD chart, keeping KH's selected bundle/provider authoritative. If that chart is already installed, stop before rollout and verify the [CRD-retaining ownership handover](https://github.com/kube-hetzner/terraform-hcloud-kube-hetzner/blob/master/docs/upgrades.md#rke2-bundled-gateway-api-crds); do not uninstall CRDs or silently downgrade a newer schema. Automated upgrades do not recompute this initial-version guard.

### 🔒 Security

- Updated the default Traefik Helm chart from `41.7.0` to `42.4.3` (Traefik Proxy `v3.7.20`), incorporating upstream security fixes from [`v3.7.15`](https://github.com/traefik/traefik/releases/tag/v3.7.15), [`v3.7.16`](https://github.com/traefik/traefik/releases/tag/v3.7.16), and [`v3.7.20`](https://github.com/traefik/traefik/releases/tag/v3.7.20) while preserving explicit user chart/image pins and the empty `traefik_image_tag` default.
- Refreshed verified official SHA-256 digests for `v1.37.3+k3s1`, `v1.37.3+rke2r1`, `v1.36.7+k3s1`, and `v1.36.7+rke2r1`.

### 🚀 New Features

- Accept the `v1.37` channel for K3s and RKE2 without changing defaults; the new `v1.37` channel bootstraps on reviewed `v1.37.3+k3s1` / `v1.37.3+rke2r1` (#2294; thanks @steache).
- Add `delete_protection` for `control_plane_nodepools` (default `false`) and per-node map-backed `nodes.<key>.delete_protection` overrides (default `null`, inheriting the pool value) on both `control_plane_nodepools` and `agent_nodepools` (#2315; thanks @DanielHons).
- Add `ssh_use_private_network` to prefer Hetzner private-network IPs for Terraform SSH/provisioning from runners with private-network access. Default is off. API endpoints, Kubernetes advertise addresses, and control-plane config/SAN inputs keep their existing selection; opting in can replace the SSH kubeconfig-fetch resource when its host changes (not Cloud-server destruction) (#2297; thanks @krisztiansala).
- Add opt-in `cluster_autoscaler_snapshot_selection = "latest"` to resolve the newest available OS/distro-labeled snapshot for each new autoscaled node. Rebuilds need no re-apply, but operators must vet snapshots before publishing matching labels and retain known-good images for rollback. No matching snapshot still fails scale-up. Default `"id"` behavior is unchanged; static nodes continue to use numeric plan-time IDs. In `"latest"` mode, the shared Leap Micro lookup filters to available images and can change the numeric image selected for new static nodes sharing the autoscaler's OS/architecture. Existing static servers ignore image changes (#2295; thanks @knuurr).
- Add `enable_ipv4_only_coredns_aaaa_filter` (default `true`) for K3s and RKE2. Set `false` to skip filter installation and its CoreDNS restart on IPv4-only clusters. Existing filters remain unchanged, and IPv6 clusters continue to skip the filter (#2320; thanks @acschm1d).

### 🔧 Changes

- Bumped the `loafoe/ssh` provider constraint from `2.7.0` to `2.9.0` (#2307).

### 🐛 Bug Fixes

- Suppress RKE2 v1.36+ bundled ingress in both first-server bootstrap and managed control-plane configuration, including when KH uses another controller or none (#2294).
- Suppress RKE2 v1.37+ standalone bundled Gateway CRDs without changing older/1.36 server YAML, KH Gateway provider selection, explicit CRD pins, or custom server-config precedence (#2294).

## [3.2.2] - 2026-12-15

### ⚠️ Upgrade Notes

- **Traefik default chart security refresh**: The reviewed default Traefik chart updates from `41.0.1` (Proxy `v3.7.5`) to `41.7.0` (Proxy `v3.7.14`). Explicit chart/image pins and custom Helm image values are unchanged and should be reviewed separately. Review [chart CRD upgrade instructions](https://github.com/traefik/traefik-helm-chart/tree/v41.7.0#upgrading) and [Traefik migration notes](https://doc.traefik.io/traefik/v3.7/migrate/v3/) for custom routing/Gateway setups. This update causes expected operational `terraform_data` replays (`kustomization`/`rke2_kustomization` and `post_install_readiness`) with zero HCloud infrastructure replacement.
- **Traefik v40+ `service.spec.type` schema**: Traefik chart v40+ uses `service.spec.type`; custom `traefik_values` or `traefik_merge_values` must use the chart-native path, while earlier chart pins still use `service.type` (#2296, #2319).
- **Single-network Tailscale clusters using the #2303 CCM workaround**: Single-network Tailscale clusters (`network_scope = "primary"` across all active pools) now enable Hetzner CCM networking and attach the managed ingress load balancer to the primary network automatically. If you previously added `hetzner_ccm_merge_values` to enable `networking.enabled: true`, remove that override; if CCM already attached your ingress load balancer to the primary network outside Terraform, import `module.<name>.hcloud_load_balancer_network.cluster[0]` before applying (#2303).
- **Redundant NAT pairs**: Existing redundant NAT pairs replay readiness and reconciliation because the rendered cloud-init hash changes. Reconciliation restarts keepalived, and both routers can restart concurrently during a normal apply; review a saved populated-state plan and use a controlled one-router-at-a-time maintenance window when upgrading redundant NAT pairs (Refs #2282).

### 🔒 Security

- Updated the default Traefik Helm chart from `41.0.1` to `41.7.0` (Traefik Proxy `v3.7.14`), incorporating upstream security fixes from [`v3.7.13`](https://github.com/traefik/traefik/releases/tag/v3.7.13) and [`v3.7.14`](https://github.com/traefik/traefik/releases/tag/v3.7.14) while preserving explicit user chart/image pins and the empty `traefik_image_tag` default.

### 🐛 Bug Fixes

- Refreshed both reviewed MicroOS x86 and ARM rolling appliance SHA-256 pins after independent GPG signature verification against the vendored openSUSE signing key (`AD485664E901B867051AB15F35A2F86E29B700A4`).
- Relaxed the Packer CLI constraint in the Packer templates and plugin installer from exact `= 1.16.0` to `>= 1.16.0, < 2.0.0` so current Packer 1.16.x+ releases from Homebrew, zypper, and apt work out of the box while keeping the exact `hcloud` plugin `1.7.2` SHA-256 and metadata verification intact (#2309; thanks @jidckii).
- Enabled Hetzner CCM networking (`HCLOUD_NETWORK`) and private-IP ingress load-balancer targets for single-network Tailscale clusters (`network_scope = "primary"` on all active nodepools), fixing control planes remaining stuck with `node.cloudprovider.kubernetes.io/uninitialized` and ingress LB health checks timing out against closed public firewalls; multinetwork Tailscale and `cilium_public_overlay` remain split (#2303).
- Selected Traefik's `service.spec.type` values path for chart v40+ (and `latest`/`*`) while preserving `service.type` for earlier pins (#2296, #2319; thanks @loxy and @acschm1d).
- With `kubernetes_config_updates_use_kured_sentinel = true`, config updates now touch the kured sentinel on the host (`/var/run/reboot-required` by default) instead of the path inside the kured pod, so kured sees it and reboots the node (#2321, #2322; thanks @nikolaszimmermann).
- Fixed planning failures ("Inconsistent conditional result types") when mixing `count`-based and `nodes`-map-based agent or control-plane nodepools (#2312, #2313, #2314; thanks @raphaelhohmann and @knuurr).
- Omit `HCLOUD_FIREWALL` for private-only Cluster Autoscaler nodes, including NAT-router configurations; public autoscaler nodes retain the configured firewall (#2318; thanks @acschm1d).
- The post-install readiness gate now accepts a rolled-out DaemonSet when a managed ingress controller runs with `kind: DaemonSet` and no Deployment of that name exists, instead of timing out after 600 seconds (#2304, #2308; thanks @mshestalyuk, @sarankumar1325, and @pschiffe).
- Cap the inferred Cilium base MTU at the smallest declared `extra_robot_nodes[].mtu`, including when Robot CCM is disabled. Cloud-only defaults and explicit Helm overrides are unchanged. Manually joined nodes still require an explicit underlay budget, and existing pods need controlled recreation to pick up changed MTUs; see [Cilium MTU diagnostics](https://github.com/kube-hetzner/terraform-hcloud-kube-hetzner/blob/master/docs/cilium-upgrades.md#use-the-smallest-underlay) (Refs #2286; thanks @ChrisKretschmer).
- Wait for the two-router alias handoff's asynchronous actions, retain terminal responses received at the deadline, reject mismatched/malformed action and alias readback responses, and bound further observation requests (Refs #2282; thanks @clemlesne).
- NAT bootstrap readiness no longer masks cloud-init failures: exit 0 remains unchanged, fatal exit 1 stops dependent work, and exit 2 is accepted only for structured completed/enabled runs with `WARNING`-only entries (Refs #2283; thanks @clemlesne).

### 🔧 Changes

- Updated `dflook/terraform-fmt-check` CI action from `3.0.1` to `3.1.3` (#2311).
- Added network-attachment boundary regression tests preserving Hetzner's 100-attachment limit with autoscaler caps and named static nodes (Refs #2298).

### 📚 Documentation

- Clarified Longhorn agent retirement and in-place resize limits in `docs/operations.md` and `docs/llms.md` (Refs #2299; thanks @clemlesne).
- Expanded Cilium smallest-underlay MTU documentation for manually joined Robot/vSwitch nodes in `docs/cilium-upgrades.md` (Refs #2286; thanks @ChrisKretschmer).

## [3.2.1] - 2026-09-09

### ⚠️ Upgrade Notes

- The migration plan auditor now blocks standalone server-network detachment and flags in-place private/public networking changes. A plan with no server replacement is not sufficient proof of IP/MAC preservation, guest routing, or quorum-safe rollout. The underlying v2 attachment migration and existing-cluster NAT transitions still require separate operator review (#2277, #2283).
- Cilium users migrating from v2 must compare effective kube-proxy replacement, BPF masquerading, and tunnel settings. Unchanged inputs can change those settings in v3; changing `enable_kube_proxy` alone does not restart existing K3s agents. Current v3 defaults are unchanged (#2287, #2288).

### 🚀 New Features

- Accept the v1.36 channel for K3s and RKE2 without changing defaults; explicitly approved for inclusion in 3.2.1 (#2276; thanks @steache).

### 🐛 Bug Fixes

- Refresh both reviewed MicroOS appliance digests after the publisher rotated its rolling images. Independent signature, artifact-identity and complete-image checks preserve fail-closed verification for new snapshot builds.
- Allow slow Leap Micro and MicroOS appliance downloads with separate DNS/connect/read timeouts and sanitized failure diagnostics, preserving signatures, digest pins, and mirror authentication safeguards (#2284; thanks @clemlesne).
- Detect network attachment deletion and in-place server networking risks in saved migration plans, including unknown planned values (#2277, #2283; thanks @robsumoza and @clemlesne).
- Warn about Cilium datapath migration even when the scanner finds no legacy inputs; add device-versus-route MTU diagnostics without changing runtime MTU defaults (#2286, #2287, #2288; thanks @ChrisKretschmer).

### 📚 Documentation

- Clarify HAProxy's required PROXY-protocol transport peers and replace misleading CDN-range examples with exact-peer diagnostics. Trusted networks and ingress defaults are unchanged (#2288; thanks @ChrisKretschmer).
- Warn that changing `ssh_port` alone does not migrate existing listeners and may interrupt management access; document recovery limits for mixed fleets and NAT routers (#2285; thanks @clemlesne).
- Clarify that NAT redundancy provides active/standby failover, not additional egress capacity, and explain `nopreempt` recovery behavior (#2281; thanks @clemlesne).

---

## [3.2.0] - 2026-08-31

### ⚠️ Upgrade Notes

- **Force cleanup scope and timeout:** `cleanupkh` now treats the HCloud project selected by the Terraform token as dedicated to one cluster and proposes deleting every runtime resource in that project, including unrelated resources. It defaults to a dry run; persistent data remains opt-in. Existing v3.1.0 K3s and RKE2 clusters also show an expected in-place update to the ingress load balancer destroy-cleanup `terraform_data` on the next apply. That apply must persist the new 45-second SSH timeout before a later destroy can use it.
- **Additional firewall ownership:** `extra_firewall_ids` are authoritative through each module-managed server. If the same server/firewall relationship is currently managed by a standalone `hcloud_firewall_attachment`, follow the state-only ownership handoff in [`docs/operations.md`](docs/operations.md#handoff-an-existing-firewall-attachment) before applying; two Terraform resources must not manage the same attachment.
- **Label-selected SSH keys:** every key matched by `ssh_hcloud_key_label` must be a valid RSA, Ed25519, ECDSA NIST P-256/P-384/P-521, or OpenSSH FIDO public key. Unsupported legacy DSA keys, OpenSSH certificates, and malformed key lines now fail during plan instead of failing node bootstrap.
- **Existing autoscaler nodes:** new autoscaler nodes restore both `health-checker.service` and the configured `transactional-update.timer` state after bootstrap. Existing autoscaler nodes retain their original cloud-init; use the in-place service repair in [`docs/operations.md`](docs/operations.md#repair-existing-autoscaler-update-services) or recycle them gradually. Static nodes are repaired automatically on the next apply. Restoring `health-checker.service` also restores the next-boot transactional snapshot health validation and automatic rollback semantics that are deliberately suppressed during first-boot Kubernetes provisioning.
- **Existing metadata routes:** the metadata-route correction is cloud-init behavior for new or replaced nodes. Existing affected nodes must be repaired in place or replaced one at a time; see [`docs/operations.md`](docs/operations.md#repair-an-existing-hetzner-metadata-route).
- **Existing K3s Calico clusters:** `calico_values` now reaches the K3s Kustomization and the patch is applied on the next run, rolling the cluster-wide `calico-node` DaemonSet. Use a maintenance window and verify node networking. An existing Calico IPPool CIDR is not changed automatically; use Calico's controlled IPPool migration procedure rather than deleting an in-use pool. RKE2 does not consume `calico_values`.
- **Secrets encryption:** existing control planes repair the EncryptionConfiguration owner, mode, and SELinux context during the next configuration run. In-place key replacement or disabling encryption is rejected because a one-key swap can make existing Secrets unreadable. This release has no ownership handoff or multi-key input; keep the original Terraform state/key or migrate to a new cluster when rotation is required.

### 🚀 New Features

- Static agent nodepools and individual map-backed agent nodes can now add scoped `extra_firewall_ids`. The effective list is the union of global, nodepool, and node IDs, with plan-time enforcement of Hetzner's five-firewall-per-server limit (#2271; thanks @tiran133).
- Added an opt-in per-nodepool `delete_protection` setting for static agent servers. It enables Hetzner delete and rebuild protection without changing existing clusters; it is an API safety control, not a backup or Terraform `prevent_destroy` replacement (#2264; thanks @stefan-sommer-osp).

### 🐛 Bug Fixes

- Refreshed the independently reviewed SHA-256 pins for the publisher-signed rolling MicroOS x86 and ARM appliances, fixed their first boot hanging in cloud-init after `dhcpcd` acquired its Hetzner lease, and label verified RKE2 tar installs under `/opt` for Rancher's confined runtime domain. Snapshot builds now select cloud-init's bundled `udhcpc` client for metadata discovery before first boot without weakening the fail-closed signature, filename, or exact-byte checks; fresh MicroOS/RKE2 nodes no longer leave HCloud CSI Unix-socket traffic blocked under enforcing SELinux.
- Kept autoscaler-created server `user_data` below Hetzner Cloud's 32 KiB API limit by compressing large cloud-init payloads before embedding them. Oversized autoscaler configuration now fails during plan; static-node and NAT-router cloud-init has the same exact-size guard before the HCloud server API call, once rendered network values are known.
- Fixed fresh Leap Micro/MicroOS nodes rejecting Terraform's first SSH connection when an image snapshot retained the same root public key with a forced-command restriction. First boot now replaces stale options by key identity while preserving unrelated operator keys, both Packer finalizers remove bootstrap authorized keys from the persistent `/root` subvolume before image capture, and unsupported label-selected Hetzner keys fail during plan instead of node bootstrap.
- Fixed K3s agents with floating IPs receiving the server-only `flannel-external-ip` flag, which prevented the agent service from starting. Existing static agents reconcile their config and restart in place without HCloud server replacement (#2270, #2272; thanks @redcapcloud and @tiran133).
- Restored `health-checker.service` and the requested `transactional-update.timer` state after static and autoscaler bootstrap, with fail-closed verification instead of silently suppressing service errors. Existing static nodes are repaired persistently on the next apply, including legacy cloud-init that masked the checker on every boot (#2266, #2267; thanks @LilDjaga).
- Kept the Hetzner metadata service reachable when private-network DHCP advertises a black-holed direct `/32` route for `169.254.169.254`. New nodes reconcile the exact NetworkManager route through the public gateway, reapply the profile, verify the selected route, and verify metadata access; indirect/private-only paths remain untouched (#2268, #2269; thanks @karsten42).
- Applied `calico_values` as a K3s-only Kustomization patch instead of uploading and then ignoring it, with plan-time rejection of malformed Kubernetes patch documents only when K3s Calico consumes the input. RKE2 continues to use its bundled Calico chart and ignores legacy `calico_values` (#2265; thanks @beslovas).
- Hardened RKE2 and K3s Secrets EncryptionConfiguration handling: explicit control-plane/agent roles keep key material off agents; control planes enforce root-only staging and destination permissions, SELinux-aware labeling, key-change/disablement rejection, cleanup on failure, and config rollback when a restart fails. This also fixes RKE2 bootstrap on SELinux-enforcing nodes (#2263; thanks @antony-jr).
- Made the generated-site contract test portable to clean GitHub Actions runners instead of requiring undeclared `rg`. CI installs Zsh and Fish and fails closed when a documented shell verifier is missing; local runs print an explicit skip when an optional shell is unavailable.

### 🔧 Changes

- Rebuilt `cleanupkh` as a fail-closed, project-aware CLI. It ignores ambient HCloud credentials, pins every API call to the Terraform token, verifies and activates the cluster-named context, inventories all runtime resources and snapshots before mutation, filters empty CLI rows, handles delete protection, separates persistent-data choices, and verifies the final inventory. Best-effort ingress cleanup now gives up on unreachable SSH after 45 seconds instead of retrying for ten minutes.
- Kept GitHub CI focused on cheap required lint, documentation drift, and tag publication; HCloud smoke, credentials, cluster inspection, and teardown now remain local. Tag publication rejects missing release notes.
- Restored the one-command `createkh` and `cleanupkh` flows for Bash/Zsh and Fish. `scripts/create.sh` again works when downloaded directly, while manifest verification and atomic Packer bundle publication stay behind the simple entrypoint.

### 📚 Documentation

- Reorganized the README into a concise visual overview, four-step Quick Start, and documentation index; moved upgrades, support details, day-2 operations, recipes, and troubleshooting into focused guides while preserving the project-support and Hetzner acknowledgement footer.
- Added the K3s certificate-expiry recovery step for retrieving a renewed admin kubeconfig over SSH from a healthy control-plane node and replacing its loopback API endpoint locally.

---

## [3.1.0] - 2026-08-08

### ⚠️ Upgrade Notes

- **IPv6/dual-stack clusters:** static control-plane and agent nodes now render `node-ip` values that match the configured cluster CIDR families when `cluster_ipv6_cidr` / `service_ipv6_cidr` are set. Do not enable dual-stack in-place on an existing IPv4-only k3s/RKE2 cluster; cluster/service CIDR families are bootstrap-time choices and require a new cluster or blue/green migration. This adds new plan-time rejections for configurations that previously planned but could not boot correctly: missing effective public IPv6 on any static HCloud node, IPv6-only pod/service CIDRs on the standard private-network path, active autoscaler nodepools on the standard private-network path, `nat_router` with IPv6 cluster CIDRs, `extra_robot_nodes` with IPv6 cluster CIDRs, `node_transport_mode = "tailscale"` with IPv6 cluster CIDRs, public-overlay transport families that omit an enabled cluster CIDR family, and Cilium native routing with IPv6 cluster CIDRs. Use dual-stack, the default Cilium tunnel mode, static HCloud nodes, and public IPv6-enabled nodepools for the standard path.
- **Experimental public-overlay node IPs:** existing `multinetwork_mode = "cilium_public_overlay"` clusters may see control-plane `node-ip` change from private IPv4 to public overlay addresses and a k3s/RKE2 config restart, even with IPv4-only cluster CIDRs. This lab-only path is still not production-supported.
- **openSUSE SSH access on new/replaced nodes:** cloud-init no longer writes the `ssh_pwauth` override that shadowed openSUSE's vendor `sshd_config`, and kube-hetzner's SSH drop-in now explicitly keeps `UsePAM yes` while disabling keyboard-interactive authentication. This applies to newly provisioned or replaced openSUSE nodes; already affected nodes may need manual SSH rescue remediation or replacement.
- **Autoscaler node IPs on existing nodes:** the standard autoscaler now writes private `node-ip` during bootstrap for new/replaced autoscaled nodes, replacing the previous public IPv4 auto-detection on default public-route pools. Already-running autoscaled nodes keep their existing kubelet config until the autoscaler recycles them or you drain/delete them intentionally; top-level `node-ip` values in `agent_nodes_custom_config` remain unsupported and are overridden on autoscaler-created nodes.
- **Custom Leap Micro Packer mirrors:** custom `opensuse_leapmicro_*_mirror_link` values now require the matching publisher-signed checksum/signature sidecars and an independent `opensuse_leapmicro_*_expected_sha256` pin. Query-bearing image URLs must also set explicit `*_checksum_link` and `*_signature_link` values. Put credentials in the architecture-specific `opensuse_leapmicro_x86_mirror_authorization_header` or `opensuse_leapmicro_arm_mirror_authorization_header` only when that architecture's three URLs share one HTTPS origin; authenticated redirects, cross-origin sidecars, URL userinfo credentials, and unsigned/unpinned custom images are rejected.
- **Custom MicroOS Packer mirrors:** custom `opensuse_microos_*_mirror_link` values require explicit matching checksum/signature sidecars and an independent `opensuse_microos_*_expected_sha256` pin. Use the architecture-specific sensitive mirror authorization header only for a single HTTPS origin; redirects, cross-origin sidecars, URL userinfo credentials, and unsigned/unpinned custom images are rejected.
- **Transactional OS SELinux packages:** new k3s/RKE2 nodes with SELinux enabled now require the matching `k3s-selinux` or `rke2-selinux` package and policy to be baked into the selected Leap Micro or MicroOS snapshot. RKE2 bootstrap uses its tar installer so it cannot silently replace the reviewed image package through a live RPM repository. Rebuild custom/legacy snapshots with the current distro-specific Packer matrix before replacing or adding nodes.

### 🚀 New Features

- Static control-plane and agent nodes now advertise dual-stack `node-ip` values that match configured cluster CIDR families, making the existing Cilium IPv6 CIDR inputs plan-validated on the standard private-network topology where validation passes (#2170, #2244, #2245; thanks @mgazza, @bkero).

### 🐛 Bug Fixes

- Fixed non-empty `registries_config` rendering with Terraform/OpenTofu by keeping the conditional result type consistent (#2241, #2242; thanks @prochac).
- Fixed private-only clusters whose public control-plane host is intentionally absent so plans no longer fail with a `coalesce` error (#2248, #2249; thanks @elkh510).
- Fixed new/replaced openSUSE nodes losing SSH access when cloud-init generated a minimal `/etc/ssh/sshd_config` from `ssh_pwauth: false`, which hid the vendor `UsePAM yes` setting (#2252; thanks @steache).
- Fixed IPv6/dual-stack validation so dormant `count = 0` control-plane or agent nodepools do not block otherwise valid plans.
- Fixed private-only NAT-router/control-plane-load-balancer topologies so `join_endpoint_type = "public"` now fails at plan time instead of rendering a null Kubernetes server URL.
- Fixed standard autoscaler-created nodes so they render their private `node-ip` before k3s/RKE2 starts, restoring metrics-server scrapes by `InternalIP`.
- Fixed experimental public-overlay autoscaler bootstrap so it retries and fails closed unless every required public IP family is discovered before writing `node-ip`.
- Fixed repeat Leap Micro snapshot builds by giving each generated image a UTC timestamp plus collision-resistant build ID, allowing operators to refresh stale OS images without deleting snapshots used by running nodes.
- Fixed `scripts/create.sh` so the Leap Micro Packer template and every required trust artifact come from one consistent source snapshot, existing user files remain untouched, and download/Packer failures stop the workflow instead of falling through to success guidance.
- Prevented Packer's Leap Micro provisioning trace from printing the generated root bootstrap password and hash into build logs.
- Authenticated Leap Micro appliances and Rancher SELinux RPMs against vendored full-fingerprint trust anchors, fail-closed key/signature lifecycle checks, exact artifact identity, and reviewed exact-byte SHA-256 pins before Packer writes or installs them.
- Authenticated rolling MicroOS appliances with the same vendored-trust-anchor and independent-digest model, baked the verified distro-specific Rancher SELinux RPM into a committed transactional snapshot, and made automatic image lookup prefer the matching `kube-hetzner/k8s-distro` label while retaining only unlabeled legacy snapshots as fallback.
- Committed final Leap Micro and MicroOS image cleanup inside transactional snapshots so SSH host-key removal, NetworkManager state, and timezone survive image capture without baking regenerated host keys into clones.
- Fixed post-install readiness failing when Helm replaced an addon deployment between the existence and availability checks; the gate now retries that race against its original timeout.
- Prevented RKE2 bootstrap from downloading `rke2-selinux` at runtime; both distributions now fail closed before installation unless the matching verified policy package is already baked into the selected transactional OS snapshot.
- Replaced mutable root execution of `get.k3s.io`/`get.rke2.io` across HCloud, autoscaler, Robot, and generated external-node join paths with pinned official installer bytes. Reviewed channel payloads and explicit operator digests are independently pinned; existing custom exact-version configurations remain compatible through strict parsing of that exact official release's checksum publication. Payloads are verified before installation, inherited installer-path controls are neutralized, baked SELinux preflights remain mandatory, and RKE2 stays on its tar path. The generated external helper also fails closed on missing SELinux policy/context setup and starts the verified agent service.
- Rejected reviewed RKE2 channel releases at plan time when they do not publish artifacts for every active node architecture, while excluding dormant autoscaler pools and preserving custom exact-version checksum fallback.
- Replaced the moving-ref/raw-script setup bootstrap with one immutable Codeload archive whose reviewed SHA-256 is verified before extraction or execution, independently pinned the Packer manifest, and neutralized inherited source-directory overrides.

### 🔧 Changes

- Removed stale `staging` branch guidance from contributor docs, documentation CI triggers, and agent skills; release work now targets explicit release-candidate branches before merge (#2246; thanks @bkero).
- Updated `dflook/terraform-fmt-check` from 2.2.3 to 3.0.0 (#2243; thanks @dependabot).
- Added least-privilege PR gates for Packer formatting/validation, trust-anchor lifecycle, adversarial appliance and installer fixtures, shell analysis, a pinned/checksummed tokenless tfsec scan, and real signed Rancher SELinux RPMs; PR-controlled jobs no longer inherit a writable token or persisted checkout credentials.
- Added optional `k3s_artifact_sha256` and `rke2_artifact_sha256` maps for operators who want independent payload pins on custom exact Kubernetes releases, without adding a plan-time upgrade requirement to existing configurations.
- Protected the release control plane outside mutable workflow files: `master` now requires maintainer PR integration, the HCloud secret environment accepts only default-branch runs with maintainer approval and no admin bypass, `v*` tags are administrator-protected, and release publishing is tag-only.
- Added adversarial live-control contracts that reject release-tag exclusions, extra bypass actors, additional HCloud reviewers or secrets, alternate repositories, and incomplete branch/tag rules instead of accepting merely present controls.
- Enforced the immutable release tree in pull-request CI and tag publication: the tagged tree must descend from the canary-tested functional commit and may differ only at the three reviewed README bootstrap pins.
- Regenerated the public quick-start site from the verified README bootstrap, added a drift/moving-source CI rejection, and routed operator snapshot refreshes through the manifest-bound generated bundle and verified Packer plugin matrix.

### 📚 Documentation

- Cleaned up stale README/site wording around Ansible, MetalLB, and Hetzner firewall defaults (#2247; thanks @SnoozeFreddo).
- Updated v2 → v3 migration and LLM guidance to target v3.1.0/current v3 releases instead of the known-regression v3.0.0 baseline.
- Clarified that the retired KH Assistant Custom GPT is no longer the supported assistant channel; users should install the `/kh-assistant` agent skill suite.

---

## [3.0.1] - 2026-07-13

### ⚠️ Upgrade Notes

- **Upgrading from v2.x?** This is the v3 line — do not blind-apply. Start with [`MIGRATION.md`](https://github.com/kube-hetzner/terraform-hcloud-kube-hetzner/blob/master/MIGRATION.md) (variable rename map, compatibility freeze table, production safety model with the no-destroy plan gate) and the pinned upgrade guide in [#2232](https://github.com/kube-hetzner/terraform-hcloud-kube-hetzner/issues/2232). The `/migrate-v2-to-v3` agent skill (Claude Code, Codex, Cursor) automates the whole flow.
- **Clusters first created with v3.0.0**: static agents were auto-assigned IPs in the control-plane subnet (#2239). Applying v3.0.1 moves each affected agent to its correct nodepool subnet: an in-place private-NIC detach/reattach plus a `node-ip` config rewrite and k3s/RKE2 restart (no server replacement, no data loss; verified live — in our test both agents returned `Ready` on their new IPs without manual intervention, and the follow-up plan converged to zero changes). For production, still treat it as rolling maintenance: cordon/drain one agent, apply with a target on that agent, verify `Ready` on the intended subnet, uncordon, continue. If a node misbehaves after the NIC reattach, reboot it so `kh-rename-interface.service` verifies the interface mapping. Clusters upgraded from v2.x are unaffected (same IP formula as v2 — a no-op).
- **`network_subnet_mode = "shared"` address stability**: shared-mode agent IPs are assigned by a dense cross-pool index. Appending new nodepools at the end is stable, but resizing or removing an *earlier* pool (or toggling a node between primary and external network) renumbers later agents' IPs with the same NIC-reattach behavior described above. Prefer append-only nodepool changes in shared mode; `per_nodepool` mode (the default) keeps v2's stable per-pool addressing.

### 🐛 Bug Fixes

- **Static Agent Private IPv4 Placement** - Restored the v2 explicit private-IP formula for primary-network agents so per-nodepool agents honor their subnet (including `subnet_ip_range`) and v2 upgrades keep the same IPs. Shared-subnet mode now assigns a deterministic cross-pool index to prevent duplicate private IPs when node indices repeat across pools. Verified live: v3.0.0 cluster migrated in place, agents moved to their pool subnets, all nodes Ready (#2239, #2240, thanks @boy51, @danmarsic).
- **`scripts/destroy.sh` engine detection** - The teardown wrapper now detects whether a root was initialized with Terraform or OpenTofu from its provider tree instead of always preferring `tofu`, which failed init on terraform-initialized roots. Found by live use.
- **Zero-agent clusters: post-apply plans no longer fail** - On v3.0.0, clusters with `agent_nodepools = []` failed every plan after the first apply with `no change found for terraform_data.agents`, because post-install readiness listed a zero-instance `for_each` resource in `replace_triggered_by`. Readiness now reacts through a single-instance aggregator of agent ids. Upgrading creates one new internal resource and does **not** replace or re-run post-install readiness; future agent additions/removals/replacements re-run only the read-only readiness waits. Fixes #2236, #2238 (#2237, thanks @nikolauspschuetz, @tauhir, @h-mergel).

---

## [3.0.0] - 2026-07-06

### ⚠️ v3.0.0 Upgrade Notes

This is the v3 major-release line. Before upgrading from any `v2.x` release:

1. Pin and review:
   - Set module version to `3.0.0` (or your targeted v3 tag).
   - Read `docs/v2-to-v3-migration.md` and `MIGRATION.md` end-to-end.
   - Fastest path: with Claude Code or a compatible agent, run the `/migrate-v2-to-v3` agent skill from a checkout of this repo — it applies the variable rename map, runs the protected-infrastructure plan gate, and reviews the upgrade plan with you (see the README section "AI-assisted migration").
2. Run safe upgrade flow:
   - `terraform init -upgrade`
   - `terraform plan`
   - Apply only after reviewing all resource actions.
3. If you use private-network NAT routers created before v2.19.0, check for primary IP replacement and perform state migration first (see migration notes).
4. Networking behavior changed in v3: nodepool `network_id` is active and control-plane attachment behavior is explicit. Cilium public overlay remains an experimental preview gated by `enable_experimental_cilium_public_overlay` until live cross-network datapath validation passes. Prefer blue/green migration for custom/private/Robot/multinetwork topologies; do not apply plans that unexpectedly destroy or recreate network subnets.
5. New clusters and normal in-place v2 upgrades use `network_subnet_mode = "per_nodepool"`, matching the released v2 subnet topology. Optional `network_subnet_mode = "shared"` is for new clusters or intentional topology changes only.
6. Several public inputs were renamed or removed in v3 to clean up the module contract. See `MIGRATION.md` for the old-to-new variable map, especially the inverted positive booleans (`enable_hetzner_csi`, `enable_placement_groups`, `allow_inbound_icmp`, `enable_kube_proxy`, `enable_network_policy`, `enable_selinux`, nodepool `enable_public_ipv4`/`enable_public_ipv6`, autoscaler public-IP flags, and load-balancer enable flags).
7. The v2 `k3s_channel` default was `v1.33`; v3 defaults to the upstream `stable` channel while automatic Kubernetes upgrades still default on. Before the first v3 apply, either pin `k3s_version`, set `k3s_channel = "v1.33"` to keep the v2 minor channel intentionally, or consciously accept following `stable`.
8. Addon version defaults are deterministic in v3. Unset addon version variables now use a reviewed module matrix instead of upstream latest/floating behavior; set `latest` to keep fetching upstream latest releases or following latest Helm charts intentionally.

#### Version Requirements

- Minimum Terraform/OpenTofu version: `1.10.1`
- Minimum hcloud provider version: `1.62.0`

### 💥 Breaking Changes

- **Public input cleanup** - Renamed Kubernetes distribution, install, audit, load-balancer, Robot, CCM, WireGuard, firewall, placement group, public-IP, kube-proxy, SELinux, and storage inputs to a consistent v3 contract. Removed obsolete inputs such as `enable_iscsid`, `extra_kustomize_*`, `autoscaler_labels`, `autoscaler_taints`, and the old CCM deployment-mode switch. See `MIGRATION.md`.
- **Hetzner CCM HelmChart only** - Removed the legacy raw-manifest Hetzner CCM path. v3 always renders the CCM HelmChart manifest and removes old non-Helm CCM objects during addon reconciliation.
- **Existing Network shape** - Replaced `existing_network_id` with `existing_network = { id = 1234567 }`; `network_id = 0` is no longer a valid user value, and omitted/null `network_id` means the primary kube-hetzner Network.
- **Nodepool network behavior** - Agent and autoscaler `network_id` values are now active. Control planes stay on the primary Network and do not accept `network_id`.
- **Subnet allocation modes** - New v3 clusters and normal in-place v2 upgrades use `network_subnet_mode = "per_nodepool"`, matching the released v2 subnet topology. Added optional `network_subnet_mode = "shared"` for compact new-cluster layouts that intentionally use one shared agent subnet and one shared control-plane subnet.
- **Minimum tool versions** - Terraform/OpenTofu `>= 1.10.1` and hcloud provider `>= 1.62.0` are required.
- **Default/architecture changes** - New nodes default to Leap Micro, architecture selection is consolidated into `enabled_architectures`, and default behavior moved to explicit positive booleans.

### 🚀 New Features

- **Declarative Node Annotations** - Added create-only Kubernetes Node annotations on control-plane, agent, per-node agent/control-plane overrides, and autoscaler nodepools. Non-empty maps render a node-local cloud-init systemd oneshot that waits for k3s/RKE2, uses the node kubelet kubeconfig, and patches only its own Node; empty maps render no unit or payload, preserving existing cluster user-data. This covers Longhorn default-disk bootstrap annotations and autoscaler-created nodes without adding an ongoing reconciler (#2198, requested by @clemlesne).
- **Optional Upgrade Tooling Deployment** - Added `enable_kured` and `enable_system_upgrade_controller` toggles for clusters that manage reboot orchestration or system-upgrade-controller externally. Disabling these flags omits the resources from future kustomization applies but does not prune already-deployed kured/system-upgrade-controller objects from existing clusters; remove those manually if needed. The k3s and RKE2 kustomization trigger state includes these toggles and the rendered addon payload, so future toggle flips rerun the relevant provisioners (#2223).
- **Per-Set User Kustomization Apply Flags** - Added `user_kustomizations[*].apply_options` for passing validated `kubectl apply` flags such as server-side apply to individual ordered user kustomization sets (#2218).
- **Raw kube-apiserver Args Passthrough** - Added `kube_apiserver_args` (list of strings, default `[]`) to append arbitrary apiserver flags to the control-plane `config.yaml` `kube-apiserver-arg` (e.g. `service-account-issuer` / `service-account-jwks-uri` for OIDC workload identity) for options without a dedicated module variable. Applied in-place via the existing config-update provisioner (k3s/rke2 service restart, no control-plane node recreation); entries must omit the leading `--`, enforced by input validation.
- **Leap Micro Support (Stable Default OS)** - Added `os` selector for control plane, agent, and autoscaler nodepools (plus per-node agent overrides). New nodepools default to `leapmicro`; existing nodepools remain on MicroOS by default on upgrade to avoid recreation. New variables: `leapmicro_x86_snapshot_id`, `leapmicro_arm_snapshot_id`. Added packer template `packer-template/hcloud-leapmicro-snapshots.pkr.hcl` and automatic OS detection via the `kube-hetzner/os` server label.
- **Agent Floating IP Family Selection** - Added `floating_ip_type` (`ipv4`/`ipv6`) to agent nodepools and node overrides, including IPv6-aware NetworkManager reconfiguration logic.
- **Cilium Egress Gateway HA Reconciler** - New `cilium_egress_gateway_ha_enabled` option to deploy a lightweight controller that keeps labeled `CiliumEgressGatewayPolicy` objects pinned to a Ready egress node.
- **Cilium v3 Dual-Stack Defaults** - Cilium now renders IPv4/IPv6 Helm values from the configured cluster CIDRs and keeps kube-proxy replacement tied to `enable_kube_proxy = false` (#2170, #2178).
- **Cilium Gateway API Support** - Added `cilium_gateway_api_enabled` to install standard Gateway API CRDs for the selected Cilium line, enable Cilium `gatewayAPI.enabled`, and wire cert-manager Gateway API support. Added `examples/cilium-gateway-api`.
- **Cilium Multinetwork Public Overlay Preview** - Added gated `multinetwork_mode = "cilium_public_overlay"` plumbing for Cilium-only clusters spanning multiple Hetzner Networks, including public IPv4/IPv6/dual-stack transport selection, WireGuard/tunnel defaults, public load-balancer targeting, control-plane fanout removal, and one Cluster Autoscaler Deployment per effective `network_id`. This path now requires `enable_experimental_cilium_public_overlay = true` and is not production-supported until the live datapath E2E passes.
- **Tailscale Node Transport** - Added opt-in `node_transport_mode = "tailscale"` for secure single-network clusters and supported private multinetwork scale-out. The module can bootstrap Tailscale, use MagicDNS for Terraform/kubeconfig access, optionally advertise each node's Hetzner private `/32` route with subnet-route SNAT disabled, keep Kubernetes node IPs on Hetzner private addresses, validate Tailnet/firewall/CNI/load-balancer constraints at plan time with explicit nodepool `network_scope`, and render autoscaler nodes with per-Network Tailscale bootstrap. Flannel is the first supported CNI; Cilium remains gated as experimental for this transport until live datapath coverage promotes it.
- **Embedded Registry Mirror** - Added `embedded_registry_mirror` for trusted large clusters, enabling k3s/RKE2's embedded Spegel mirror while preserving user `registries_config` entries.
- **Placement Group Auto-Sharding** - Count-based nodepools without an explicit `placement_group` now shard implicit Hetzner spread placement groups every 10 servers; explicit placement groups still fail validation above Hetzner's 10-server limit.
- **Large-Scale Tailscale Examples** - Added +100-node and 10,000-total-node Tailscale node-transport reference examples that account for Hetzner Network attachment limits, placement-group limits, autoscaler shards, and the public-IP/Tailnet exposure model.
- **Endpoint Introspection Outputs** - Added outputs for the effective kubeconfig API endpoint, node join endpoint, node transport mode, and Tailscale MagicDNS hostnames.
- **v3 Topology Recommendations** - Added `docs/v3-topology-recommendations.md` covering the recommended dev, HA, NAT, Tailscale, +100 node, 10k reference, RKE2, Cilium dual-stack, Gateway API, Robot/vSwitch, and registry mirror shapes.
- **Multiple Attached Volumes Per Node** - Added `attached_volumes` support for control plane and agent nodepools (including per-node overrides) to provision and mount multiple Hetzner Volumes per node.
- **NAT Router Customization** - Added NAT-router `extra_runcmd` and `use_private_nat_router_bastion` support for private-network bastion hardening (#2165, #2166).
- **External Overlay Access Hooks** - Added and documented the provider-agnostic `node_connection_overrides` pattern for Tailscale, ZeroTier, Cloudflare WARP, and similar overlays. Use this for user-owned operator access or post-bootstrap overlay features; use `node_transport_mode = "tailscale"` when Tailscale should be the official Kubernetes node transport.
- **Per-Nodepool Snapshot Overrides** - Added `os_snapshot_id` overrides to control-plane and agent nodepools and node overrides (#2158).
- **Plan-Time Configuration Guardrails** - Added Terraform/OpenTofu cross-variable validation for architecture toggles, network regions/CIDRs, nodepool topology, load balancers, autoscaler settings, CCM/Robot, Cilium-only features, firewall sources, and multi-volume attachments so invalid combinations fail during `terraform plan`.
- **Robot vSwitch Route Exposure Control** - Added `expose_routes_to_vswitch` to manage Hetzner Cloud route exposure to coupled Robot vSwitches when kube-hetzner creates the primary Network.
- **v2-to-v3 Migration Assistant** - Added a read-only audit script, project skill, and migration playbook for guided v2 configuration rewrites, plan review, and state-safety checks.
- **OpenTofu Support** - Documented OpenTofu as a supported engine and expanded Hetzner CI presets to run both Terraform and OpenTofu apply/health/destroy paths.

### 🐛 Bug Fixes

- **Shell-Safe User Input Hardening** - SSH keys, Kubernetes install environment values, install exec/version inputs, Cluster Autoscaler extra args, and user kustomization template filenames are now validated or YAML-encoded before root bootstrap/rendering. Unsafe quotes, newlines, shell metacharacters, YAML syntax, and path traversal in those inputs are intentionally rejected.
- **Kubeconfig Structural Rename Safety** - Rewrote generated kubeconfig endpoint and identity renames through parsed YAML so certificate blobs and other fields containing `default` are no longer mutated by global string replacement.
- **Ingress Load Balancer Destroy Cleanup** - Added fail-open destroy-time cleanup for module-managed ingress LoadBalancer Services across k3s and RKE2 so Hetzner CCM removes the adopted ingress load balancer before Terraform tears down nodes and network attachments. Found by the v3 live gate after a surviving nginx LB blocked network/subnet destroy.
- **Ingress Load Balancer Destroy Retry** - CI now retries `terraform destroy` once to absorb the known already-detaching race between Hetzner CCM deleting an adopted ingress LoadBalancer and Terraform detaching the same LB network attachment; plan 011 tracks the longer-term single-ownership design.
- **Ingress Hook Bootstrap Scheduling** - Added hook-scoped bootstrap tolerations to ingress-nginx admission patch jobs and the HAProxy CRD hook so managed ingress Helm installs can finish when v3 bootstraps kustomizations before agent nodes join. Controller Deployments intentionally keep their existing scheduling semantics. Found by the live CI gate via the nginx admission hook deadlock.
- **Ingress Load Balancer Annotation Rendering** - Fixed ingress-nginx, Traefik, and HAProxy Helm values templates so Hetzner Load Balancer adoption annotations stay nested at the chart-specific Service annotation path instead of being stripped to the values document root by Terraform template trim markers. Found by the v3 CI gate, with a new plan-time semantic contract for the rendered values.
- **NAT Router Reconciliation Safety** - Reworked the NAT router reconcile provisioner so fresh v3 routers no longer write script text into `sshd_config.d/kube-hetzner.conf` through unterminated nested heredocs, preventing sshd from failing and permanently cutting off the router. Found by the v3 live gate.
- **Size-Aware Control-Plane Kubelet Reservations** - Control-plane nodepools that still use the legacy kubelet reservation default now compute `kube-reserved` memory from the selected Hetzner server type, preventing small RKE2 control planes such as `cx23` from rejecting scheduler static pods during bootstrap. Added an RKE2 validation guardrail for parseable reservations above 50% of server RAM. Credits the live-gate finding from fresh v3 RKE2 cluster validation.
- **SSH Authorized Keys Upgrade Safety** - Host SSH reconciliation now preserves out-of-band root authorized keys by default while revoking module-managed keys removed from `ssh_public_key` or `ssh_additional_public_keys`. Set `ssh_authorized_keys_exclusive = true` for strict replacement with only module-managed keys.
- **NAT Router Failover Peer Scoping** - NAT routers now carry the standard cluster identity labels and redundant failover peer discovery filters by `role=nat_router,cluster=<cluster_name>`, preventing foreign NAT routers in the same Hetzner project from being selected.
- **Agent Bootstrap Ordering** - Ordered agents after k3s/RKE2 kustomization bootstrap, moved post-install readiness waits after agent join, and kept observable agent start failures for default multi-node clusters (#2215, #2220, #2221).
- **Control Plane LB Health Check** - Kept the control-plane load balancer health check on HTTP protocol with TLS enabled for the Kubernetes `/readyz` endpoint, avoiding invalid Hetzner `https` protocol validation failures (#2188, #2199, #2200, #2205).
- **Autoscaler Large Configs and DRA RBAC** - Cluster Autoscaler now reads the generated Hetzner cluster config from a Secret-backed file, uses server-side apply for its manifest, and has read-only RBAC for Kubernetes Dynamic Resource Allocation resources (#2194, #2195, #2202).
- **Kured on Tainted Nodes** - Added a universal toleration to Kured so OS reboot management still runs on tainted nodes (#2196).
- **Subnet Validation Contract** - Kept NAT router and vSwitch subnet-index upper bounds conditional on those features being enabled, preserving small `subnet_count` validation compatibility while still failing invalid enabled configurations (#2197).
- **External Manifest Fetch Resilience** - Added retry blocks to GitHub and public-IP HTTP data sources so transient TLS handshake timeouts do not fail plans, applies, or destroys.
- **Autoscaler CA Root Loading** - Removed the `/etc/ssl/certs` hostPath mount from Cluster Autoscaler so RKE2/Leap Micro clusters use the image's bundled CA roots instead of hitting host certificate directory permission failures.
- **Terraform 1.15 Validation Compatibility** - Moved cross-variable and local-dependent module contract checks from input-variable validation blocks into a hard `terraform_data.validation_contract` precondition surface, preserving plan-time failures while allowing Terraform 1.15.0 to initialize and validate the module.
- **Tailscale Volume Provisioning Ordering** - Agent Longhorn and attached-volume configuration now waits for Tailscale agent bootstrap before using Tailnet MagicDNS SSH targets.
- **Tailscale Auth-Key Ergonomics** - `auth_key` mode no longer advertises kube-hetzner tags by default, so simple pre-auth keys work without Tailnet `tagOwners`; tagged nodes remain an explicit opt-in and OAuth mode now validates that tag-scoped auth is configured.
- **Tailscale Single-Network Ergonomics** - Tailscale mode now cleanly supports ordinary single-network clusters: node-private route advertisement can be disabled when no `network_scope = "external"` nodepools are used, private control-plane Load Balancers are allowed, and private managed ingress Load Balancers are rejected only for external-network scale-out.
- **Tailscale Same-Root Network Validation** - Tailscale static agent and autoscaler nodepools now use explicit `network_scope = "primary" | "external"` intent, so invalid same-root external Network configurations fail during `terraform plan` even when `network_id` is not known until apply.
- **Placement Group Disable/Limit Semantics** - `enable_placement_groups = false` now stops creating unused placement-group resources, and plan-time validation enforces Hetzner's 50-placement-group project limit before large static topologies hit provider errors.
- **Same-Root Tailscale External Networks** - In Tailscale transport mode, nodepool `network_id` values can come from Hetzner Network resources created in the same Terraform root because control planes no longer need apply-time fanout attachments to every external agent Network.
- **Cloud-Init Health-Checker Race** - Host and autoscaler cloud-init now masks Leap Micro/MicroOS `health-checker.service` before `cloud-final` to prevent a systemd ordering-cycle race that can skip first-boot Kubernetes bootstrap on autoscaled nodes.
- **Cilium Multinetwork Bootstrap** - Public-overlay clusters now allow restricted outbound Kubernetes API traffic and keep Hetzner CCM network-aware while route reconciliation stays disabled, so control planes can remain on their private node identity and external-network agents can join over the public overlay.
- **Cilium Default Bootstrap** - Cilium now enables eBPF masquerading only when kube-proxy replacement is enabled, matching Cilium's BPF NodePort dependency and preventing default Cilium clusters from CrashLooping on startup.
- **Interface Rename Self-Heal** - Added a boot-time `kh-rename-interface.service` and stale udev MAC refresh so private NIC renames survive MAC changes and reboots (#2182).
- **User Kustomization Redeploys** - User kustomization uploads and deploys now rerun after first control-plane replacement (#2160).
- **Custom Ingress Mode** - `ingress_controller = "custom"` now skips managed ingress Service lookup/wait logic (#2173).
- **Autoscaler Without Public IPv4** - Autoscaler cloud-init now routes IPv4 through the private gateway when public IPv4 is disabled, while keeping public IPv6 routing when enabled (#2154).
- **Hetzner CCM Dual-Stack Address Family** - Hetzner CCM now keeps route reconciliation on the IPv4 pod CIDR and sets `HCLOUD_INSTANCES_ADDRESS_FAMILY` for IPv6/dual-stack clusters (#2170).
- **Cilium Egress Gateway Validation** - Enforces `enable_kube_proxy = false` when Cilium Egress Gateway is enabled, matching Cilium's kube-proxy replacement requirement (#2178).
- **Cilium Egress Gateway HA Reconciler** - Treats `CiliumEgressGatewayPolicy` as cluster-scoped when retargeting labeled policies (#2178).
- **Upgrade-Safe Ingress Namespace Defaults** - Restored legacy nginx default namespace (`nginx`) to avoid Helm ownership conflicts during upgrades from v2.19.x clusters.
- **CCM Ownership Compatibility** - Keeps Hetzner CCM on the existing HelmChart manifest flow, avoiding release-name collisions with already-installed CCM chart instances.
- **CCM Helm Migration Cleanup** - v3 now removes the full legacy non-Helm Hetzner CCM RBAC surface before installing the Helm-managed CCM, while preserving Helm-owned CCM resources on later applies.
- **Upgrade-Safe Hetzner SSH Key State** - Preserves the v2-managed `hcloud_ssh_key.k3s` resource during v3 upgrades instead of auto-adopting the same key through a data source and planning key deletion.
- **Addon Manifest Fetch Stability** - Terraform now fetches kured and system-upgrade-controller release manifests and uploads them as local kustomize resources, avoiding control-plane kustomize failures on GitHub release-asset URLs.
- **Subnet Topology Compatibility** - Restored per-nodepool control-plane/agent subnet resources and nodepool subnet attachment while keeping auto-assigned private IPv4 behavior.
- **RKE2 SELinux Apply Parity** - Wired RKE2 server/agent install flows to apply the `rke2-selinux` policy module when available and added safe post-install `restorecon` relabeling for RKE2 binaries.
- **LeapMicro SELinux Snapshot Matrix (k3s/rke2 x x86/arm)** - LeapMicro packer now builds distro-specific SELinux snapshots (`selinux_package_to_install`), labels snapshots with `kube-hetzner/k8s-distro` and architecture, and auto-selection now matches `kubernetes_distribution` to prevent k3s/rke2 SELinux RPM conflicts.
- **MicroOS Packer SELinux Scope** - Removed `rke2-selinux` preinstall from the MicroOS packer template; it now only preinstalls and locks `k3s-selinux`.
- **LeapMicro SELinux Policy De-duplication** - Moved `k8s_custom_policies` into a shared template consumed by both host and autoscaler cloud-init paths to prevent policy drift.
- **RKE2 SELinux Enforcing Guardrail** - Added an explicit enforcing-mode validation that fails provisioning if the `rke2` SELinux module is still not loaded.
- **Longhorn iSCSI SELinux Capability** - Added `iscsid_t` `dac_override` permission to the shared kube-hetzner SELinux module.
- **RKE2 TLS SAN Endpoint Parity** - `control_plane_config_rke2` now includes `local.kubeconfig_server_address` in `tls-san`, preserving SAN coverage for NAT-router/private-LB kubeconfig endpoints.
- **Hetzner CI LeapMicro Snapshot Gate** - Hetzner test prerequisites now accept LeapMicro snapshot secrets (with MicroOS fallback) instead of requiring MicroOS-only secrets.
- **Autoscaler Nodepool Parity/Validation** - Added autoscaler nodepool validation guards (unique names, integer min/max bounds, taint effect and swap/zram format checks) and aligned RKE2 autoscaled node labeling/taint rendering with the k3s autoscaler path.
- **RKE2 User Kustomizations** - Switched user kustomization apply path to distribution-aware `kubectl_cli`, fixing apply failures in RKE2 clusters.
- **extra_network_ids Attachment** - Wired `extra_network_ids` into host provisioning so additional Hetzner networks are actually attached to control-plane and agent nodes.
- **Connection Override Consistency** - Unified control-plane and agent `node_connection_overrides` resolution so provisioning and follow-up operations honor the same override key strategy (including suffixed node names).
- **RKE2 TLS SAN Parity (No LB)** - Added kubeconfig/control-plane advertised endpoints to RKE2 non-LB TLS SAN generation to prevent certificate mismatch on custom kubeconfig server addresses.
- **Control Plane Bootstrap Config Files** - First-node k3s/RKE2 bootstrap now installs authentication and audit policy config files before starting the API server when the matching API-server args are enabled.
- **RKE2 First Bootstrap Parity** - RKE2 first bootstrap now respects `enable_selinux` and uses the effective kubeconfig/control-plane endpoints in its initial `tls-san` list, matching steady-state config.
- **Attached Volume Mount Safety** - Attached control-plane and agent volumes now rerun mount configuration on size changes, resize XFS via mount path, and persist fstab entries by filesystem UUID instead of mutable device paths.
- **K3s Channel Guardrail** - Default `k3s_channel` now uses the live `stable` channel, and plan-time validation rejects minor live channels except the explicit `v1.33` v2-preservation path unless an exact `k3s_version`/`rke2_version` is set, avoiding broken upstream minor-channel installer resolution.
- **API Port Consistency** - k3s first bootstrap now honors `kubernetes_api_port`, the control-plane LB health check/backend follows the configured listener port, IPv6 kubeconfig endpoints are bracketed correctly, and RKE2 now rejects unsupported non-6443 API port settings.
- **RKE2 Apply Parity** - RKE2 kustomization triggers now include CCM values and system-upgrade drain/eviction/window settings, readiness waits evaluate dynamically, deployment/job waits match k3s, and RKE2 secret deployment uses the shared file-based secret path instead of shell argv literals.
- **Node Route Robustness** - Host cloud-init now handles public-IPv6-only nodes by routing IPv4 through the private gateway while preserving public IPv6 routing, matching autoscaler behavior.
- **Leap Micro First-Boot Readiness** - Host provisioning now resets and tolerates the known non-critical `transactional-update.service` first-boot failure while still blocking on other failed systemd units.
- **Upgrade-Safe Detection/Provisioning** - Existing hyphenated nodepool names without random suffixes are detected correctly for OS defaults, NAT routers no longer recreate for image/user-data drift, and RKE2 autoscaler SSH keys use the normalized authorized-key list.
- **RKE2 Replacement/Reapply Safety** - RKE2 first-node bootstrap now retriggers on first control-plane replacement, and RKE2 addon application hashes the rendered kustomization payload so template/resource toggles are reapplied.
- **Per-Network Route/Floating IP Detection** - Install-time private-route repair and floating IP public-NIC detection now use each node's actual private network CIDR/gateway instead of the primary cluster network.
- **NAT Router Config Reconciliation** - Existing NAT routers now reconcile cloud-init-owned SSH, DNS, iptables, and keepalived config through Terraform provisioners while connection-critical SSH/user/key changes force router replacement.
- **Hetzner CI Presets** - CI preset tests now use a compact local-checkout fixture, sanitize preset-derived cluster names, and cover Terraform apply, Kubernetes health checks, and Terraform destroy for default, nginx, and RKE2 presets.
- **RKE2 Registry Bootstrap** - Initial cloud-init now writes `registries_config` to `/etc/rancher/rke2/registries.yaml` for RKE2 clusters instead of the k3s path, so custom registries are available before first RKE2 start.

### 🔧 Changes
- **SSH Port Validation** - Tightened `ssh_port` input validation so port `0` and fractional values fail early.
- **SMB CSI Chart Pinning** - Pinned the `csi_driver_smb_version` default to reviewed chart `1.20.3` while preserving `"*"` as an explicit floating opt-in, and removed the unused NFS CSI template scaffold.
- 🔧 **Disabled Addon Fetch Gating** - `enable_kured = false` and `enable_system_upgrade_controller = false` now skip the corresponding GitHub release/manifest HTTP data sources entirely; disabled clusters may see one idempotent kustomization re-run as addon trigger state normalizes disabled remote manifest inputs to empty strings.
- **Sensitive Kustomization Backup** - The generated kustomization backup now uses Terraform's sensitive local-file resource so Rancher registration manifest URLs are treated as sensitive on disk; rotate any Rancher registration token that may have been written by an earlier backup.

- **Hetzner CI Orphan Sweeper** - Added a scheduled/manual sweeper for stale `kh-ci-*` Hetzner CI resources. It skips active Hetzner test runs, defaults to dry-run, and requires prefix-anchored names plus age gates before deletion.
- **Render Harness CI Gate** - Added a hermetic rendered-template harness and negative validation-contract plan fixture so Helm values, ingress LB annotations, cloud-init YAML, shell templates, and key v3 validation preconditions are checked before live cluster gates.
- **Explicit Provider Constraints** - Pinned the previously implicit Kubernetes, Helm, Random, and CloudInit provider requirements and expanded CI validation across Terraform 1.10.5, 1.14.9, 1.15.0, and OpenTofu 1.11.6.
- **iSCSI Daemon Defaults** - `iscsid` is now enabled on all nodes by default, and the `enable_iscsid` input was removed.
- **Cilium Default Version** - Updated the default Cilium version to `1.19.3` so v3 defaults align with the current Gateway API-supported Cilium line.
- **Gateway API CRD Version Override** - Restored the `gateway_api_version` input for users who need to pin the standard Gateway API CRD bundle independently of `cilium_version`, matching the v2 pinning capability. The default empty value keeps v3's Cilium-derived CRD version behavior.
- **Primary IP Provider Cleanup** - Removed now-unused `assignee_type = "server"` attributes from hcloud Primary IP resources and raised the hcloud provider minimum to `1.62.0`.
- **Cloudflare Zero Trust Support Boundary** - Documented Cloudflare Access/Tunnel as a user-managed external access pattern for kube API, SSH, Rancher, and ingress, while explicitly keeping Cloudflare Mesh/WARP out of the v3 node-transport support contract. Use Tailscale for supported secure node transport.
- **Release Attribution Robustness** - Release workflow now maps commits to associated PR authors (including squash merges) when generating contributor credits, so original implementers are preserved.
- **v3 Migration Skill Update** - Updated the repo-local migrate-v2-to-v3 agent skill with live-upgrade lessons, the destroy retry caveat, and the final Tailscale support wording.

---



---

## [2.21.0] - 2026-07-04

### ⚠️ Upgrade Notes

- **One-time kustomization re-run**: the kustomization trigger state now includes the new deploy toggles and the rendered `kustomization.yaml` hash, so the first `terraform apply` after upgrading re-runs the post-install kustomization once (an idempotent `kubectl apply -k` — no resources are destroyed or recreated). Verified on a live fresh-apply gate: all nodes Ready, upgrade tooling deployed under defaults, toggle flips correctly re-run the kustomization.
- Both new features preserve existing behavior at their defaults (`kustomize_apply_options = ["--wait=true"]`, both toggles `true`).

### 🚀 New Features

- **Configurable User Kustomization Apply Flags** - Added `kustomize_apply_options` for passing validated `kubectl apply` flags such as server-side apply to user kustomizations. Defaults to `["--wait=true"]` to preserve existing behavior (#2218).
- **Optional Upgrade Tooling Deployment** - Added `enable_kured` and `enable_system_upgrade_controller` toggles for clusters that manage reboot orchestration or system-upgrade-controller externally. Disabling these flags omits the resources from future kustomization applies but does not prune already-deployed kured/system-upgrade-controller objects from existing clusters; remove those manually if needed. The kustomization trigger state now includes these toggles and the rendered `kustomization.yaml` hash, so existing clusters will see one idempotent `kubectl apply -k` re-run on upgrade; future toggle flips correctly re-run the kustomization provisioners (#2223).

---

## [2.20.1] - 2026-07-04

### ⚠️ Upgrade Notes

- This is a pure bug-fix patch: existing clusters should see a **no-op `terraform plan`** after upgrading (verified against v2.20.0 — no resource changes, no recreation). The agent-startup and kustomization fixes take effect on fresh applies and node replacements; the SELinux fix applies to newly provisioned/replaced nodes only.

### 🐛 Bug Fixes

- **Traefik Gateway API CRDs** - Install the Kubernetes Gateway API standard CRDs before Traefik when `traefik_provider_kubernetes_gateway_enabled` is enabled, preventing Helm install failures for `GatewayClass` and `Gateway` resources (#2211).
- **Agent Startup Race on Fresh Deploys** - Agent nodes now start only after the kustomization that deploys the Hetzner CCM, fixing consistent `exit 124` timeouts on fresh single-apply deployments. The agent start is also observable now: on failure it dumps `systemctl status` and journal output instead of failing silently (#2215, #2220).
- **User Kustomization Failures No Longer Masked** - A failed `kubectl apply -k` in the user kustomization deploy now fails the apply loudly instead of being masked by trailing `extra_kustomize_deployment_commands` (#2225).
- **Packer Snapshot Build Overrides** - The MicroOS snapshot template now exposes `x86_server_type`, `x86_location`, `arm_server_type`, and `arm_location` packer variables, so builds can be pointed at available server types/locations with `-var` instead of editing the template when Hetzner capacity shifts (#2214).
- **SELinux: CSI Liveness Probes** - Added `allow container_t kernel_t:tcp_socket { read write }` to the kube-hetzner SELinux policy, fixing hcloud-csi-driver (and similar CSI) crash-loops caused by liveness-probe denials under enforcing SELinux. Applies to newly provisioned/replaced nodes; on existing nodes either replace nodes or apply the module manually as described in #2203.

---

## [2.20.0] - 2026-06-02

### ⚠️ Upgrade Notes

- **Cluster Autoscaler Config File** - Autoscaler nodepools now mount the generated Hetzner cluster config through a Secret-backed file to avoid Kubernetes annotation size failures on large configurations. If `autoscaler_nodepools` is enabled and you override `cluster_autoscaler_version`, use `v1.33.0` or newer. The module default remains compatible.

### 🚀 New Features

- **Autoscaler DRA Permissions** - Added read-only Cluster Autoscaler RBAC for Kubernetes Dynamic Resource Allocation resources (`deviceclasses`, `resourceclaims`, `resourceslices`) (#2202).

### 🐛 Bug Fixes

- **Control Plane LB Health Check** - Fixed the Hetzner control-plane load balancer health check to use HTTP protocol with TLS enabled for the Kubernetes `/readyz` endpoint, avoiding invalid `https` protocol validation failures (#2188, #2199, #2200, #2205).
- **Terraform 1.11 Null Validation Compatibility** - Fixed null-safe NAT router and flannel backend validation paths so Terraform 1.11 can initialize and validate default configurations without `nat_router` or `flannel_backend` set (#2197).
- **Subnet Validation Contract** - Preserved hard validation for `subnet_amount` and `network_ipv4_cidr` cross-variable constraints without using Terraform variable validations that fail during module initialization under Terraform 1.11.
- **NAT Router Primary IP Drift** - Removed the deprecated fixed `assignee_type` argument from NAT router primary IP resources to avoid provider warnings and future drift (#2201).
- **MicroOS Snapshot Lookup** - Made default MicroOS snapshot lookup architecture-aware so ARM autoscaler pools do not depend on x86-only snapshot data sources (#2206).
- **Autoscaler Large Configs** - Moved large autoscaler cluster config JSON out of the Deployment environment and into a mounted Secret file, and switched apply to server-side field management to avoid annotation size limits (#2194, #2195).
- **Kured on Tainted Nodes** - Added a universal toleration to Kured so OS reboot management still runs on tainted nodes (#2196).
- **Kustomize Release Assets** - Upload Kured, system-upgrade-controller, and non-Helm CCM release manifests locally before running Kustomize, avoiding remote-base build failures on nodes without sufficient network access (#2186).

### 📚 Documentation

- Clarified Cluster Autoscaler scale-down behavior for pods using local storage and the safe overrides available for intentional eviction (#2187).
- Clarified that `ingress_controller = "nginx"` installs Kubernetes ingress-nginx, not the F5 NGINX Ingress Controller; use `ingress_controller = "none"` when installing F5 independently (#2204).
- Fixed the `kube.tf.example` HA control-plane example so every nodepool name is unique and the example validates as a root Terraform configuration.

---

## [2.19.3] - 2026-04-25

### 📋 v2.19.3 Patch Release

This is a patch release for the v2.19 series focused on upgrade-safe reliability fixes.

**Patch fixes:**
- **Terraform Legacy Module Regression** - Removed the child-module GitHub provider configuration that prevented callers from using `count`, `for_each`, or `depends_on`; release lookups now use unauthenticated HTTP requests instead (#2155).
- **SSH Public Key Normalization** - Trimmed trailing whitespace from SSH public keys to avoid Hetzner provider apply inconsistencies when users pass keys with `file(...)`.
- **NAT Router Validation** - Made NAT router validations null-safe when `nat_router = null` (#2152, #2153).
- **Autoscaler ZRAM Bootstrap** - Fixed autoscaler nodes hanging in cloud-init when `zram_size` is configured (#2161, #2162).
- **NAT Router Fail2ban** - Fixed the Debian 12 SSH jail by applying journald/systemd backend support and starting/restarting fail2ban during NAT router provisioning (#2163).
- **MicroOS Snapshot Growth** - Reduced snapper timeline retention to avoid disk pressure on small nodes (#2167).
- **Longhorn Volume Reconfiguration** - Re-runs Longhorn volume setup on volume identity/size/path/fstype changes, grows filesystems correctly, and stores fstab entries by filesystem UUID instead of mutable Hetzner volume device IDs (#2174, #2180).
- **System Upgrade Plans** - Re-applies system-upgrade-controller Plans when `system_upgrade_use_drain` or `system_upgrade_enable_eviction` changes after initial provisioning (#2172).
- **Control Plane LB Health Check** - Added an explicit HTTPS `/readyz` health check for the control-plane load balancer while keeping the service TCP passthrough (#2176).
- **Hetzner CSI Values Docs** - Documented existing `hetzner_csi_values` support for custom CSI Helm values (#2168).
- **Longhorn RWX Guidance** - Documented the upstream Longhorn RWX/NFS 4.1 issue and the NFS 4.0 workaround (#2169).

---

## [2.19.2] - 2026-02-17

_See [GitHub release v2.19.2](https://github.com/mysticaltech/terraform-hcloud-kube-hetzner/releases/tag/v2.19.2)._

---

## [2.19.1] - 2026-02-02

### 📋 v2.19.1 Patch Release

This is a patch release for v2.19.0. **If upgrading from v2.18.x**, please review the full release notes below including upgrade notes, new features, and breaking changes.

**Patch fix:**
- **Audit Policy Bastion Connection** - Fixed missing bastion SSH settings in `audit_policy` provisioner, enabling audit policy deployment for NAT router / private network setups (#2042) - thanks @CounterClops

---

## [2.19.0] - 2026-02-01

### ⚠️ Upgrade Notes (from v2.18.x)

#### NAT Router Users (created before v2.19.0)

If you created a NAT router **before v2.19.0** (when the hcloud provider used the now-deprecated `datacenter` attribute), you may see Terraform wanting to recreate your NAT router primary IPs. This would result in new IP addresses.

**To check if you're affected**, run `terraform plan` and look for changes to:
- `hcloud_primary_ip.nat_router_primary_ipv4`
- `hcloud_primary_ip.nat_router_primary_ipv6`

**If Terraform shows replacement**, you have two options:

1. **Allow the recreation** (simplest, but IPs will change):
   ```bash
   terraform apply
   ```

2. **Migrate state manually** (preserves IPs):
   ```bash
   # Remove old state entries
   terraform state rm 'module.kube-hetzner.hcloud_primary_ip.nat_router_primary_ipv4[0]'
   terraform state rm 'module.kube-hetzner.hcloud_primary_ip.nat_router_primary_ipv6[0]'

   # Import with current IPs (get IDs from Hetzner Cloud Console)
   terraform import 'module.kube-hetzner.hcloud_primary_ip.nat_router_primary_ipv4[0]' <ipv4-id>
   terraform import 'module.kube-hetzner.hcloud_primary_ip.nat_router_primary_ipv6[0]' <ipv6-id>

   terraform apply
   ```

#### Version Requirements

- Minimum Terraform version: `1.10.1`
- Minimum hcloud provider version: `1.59.0`

### 🚀 New Features

- **Hetzner Robot Integration** - Manage dedicated Robot servers via vSwitch and Cloud Controller Manager. New variables: `robot_ccm_enabled`, `robot_user`, `robot_password`, `vswitch_id`, `vswitch_subnet_index` (#1916)
- **Audit Logging** - Kubernetes audit logs with configurable policy via `k3s_audit_policy_config` and log rotation settings (#1825)
- **Control Plane Endpoint** - New `control_plane_endpoint` variable for stable external API server endpoint (e.g., external load balancers) (#1911)
- **NAT Router Control Plane Access** - Automatic port 6443 forwarding on NAT router when `control_plane_lb_enable_public_interface` is false (#2015)
- **Smaller Networks** - New `subnet_amount` variable enables networks smaller than /16 (#1971)
- **Custom Subnet Ranges** - Added `subnet_ip_range` to agent_nodepools for manual CIDR assignment (#1903)
- **Autoscaler Swap/ZRAM** - Added `swap_size` and `zram_size` support for autoscaler node pools (#2008)
- **Autoscaler Resources** - New `cluster_autoscaler_replicas`, `cluster_autoscaler_resource_limits`, `cluster_autoscaler_resource_values` (#2025)
- **Flannel Backend** - New `flannel_backend` variable to override flannel backend (wireguard-native, host-gw, etc.)
- **Cilium XDP Acceleration** - New `cilium_loadbalancer_acceleration_mode` variable (native, best-effort, disabled)
- **K3s v1.35 Support** - Added support for k3s v1.35 channel (#2029)
- **Packer Enhancements** - Configurable `kernel_type`, `sysctl_config_file`, and `timezone` for MicroOS snapshots (#2009, #2010)

### 🐛 Bug Fixes

- **Audit Policy Bastion Connection** _(v2.19.1)_ - Fixed missing bastion SSH settings in `audit_policy` provisioner, enabling audit policy deployment for NAT router / private network setups (#2042)
- **Longhorn Hotfix Tag Guidance** - Clarified `longhorn_version` as chart version and documented `longhorn_merge_values` for targeted Longhorn image hotfix tags (e.g. manager/instance-manager) (#2054)
- **Traefik v34 Compatibility** - Fixed HTTP to HTTPS redirection config for Traefik Helm Chart v34+ (#2028)
- **NAT Router IP Drift** - Fixed infinite replacement cycle by migrating from deprecated `datacenter` to `location` (#2021)
- **SELinux YAML Parsing** - Fixed cloud-init SCHEMA_ERROR caused by improper YAML formatting of SELinux policy
- **SELinux Missing Rules** - Added rules for JuiceFS (sock_file write) and SigNoz (blk_file getattr)
- **Kured Version Null** - Fixed potential null value issues with `kured_version` logic (#2032)

### 🔧 Changes

- **Default K3s Channel** - Bumped from the v1.33 minor channel to the upstream `stable` channel after upstream minor-channel resolution stopped being a reliable install-time contract (#2030)
- **Default System Upgrade Controller** - Bumped to v0.18.0
- **SELinux Policy Extraction** - Moved to dedicated template file for maintainability
- **terraform_data Migration** - Migrated from null_resource to terraform_data with automatic state migration (#1548)
- **remote-exec Refactor** - Improved provisioner compatibility with Terraform Stacks (#1893)
- **Custom GPT Updated** - [KH Assistant](https://chatgpt.com/g/g-67df95cd1e0c8191baedfa3179061581-kh-assistant) updated with v2.19.0 features, improved knowledge base, and cost calculator

---

## [2.18.5] - 2026-01-15

_See [GitHub releases](https://github.com/kube-hetzner/terraform-hcloud-kube-hetzner/releases) for earlier versions._
