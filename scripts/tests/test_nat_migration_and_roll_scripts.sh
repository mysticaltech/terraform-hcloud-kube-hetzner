#!/usr/bin/env bash
# Offline mocked-CLI unit tests for scripts/migrate-to-nat-router.sh (#2283)
# and scripts/roll-node.sh (#2299), including macOS /bin/bash 3.2 compatibility
# and edge-case safety guards.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
TMP_BASE="${REPO_ROOT}/.tmp-script-tests-$$"
mkdir -p "$TMP_BASE/bin" "$TMP_BASE/logs"
trap 'rm -rf "$TMP_BASE"' EXIT

LOG_FILE="$TMP_BASE/logs/calls.log"
export KH_TEST_LOG="$LOG_FILE"
export KH_TEST_STATE_FILE="$TMP_BASE/logs/state_list"
export KH_TEST_LONGHORN_REPLICAS_FILE="$TMP_BASE/logs/lh_replicas"
export KH_TEST_POST_IPV4_FILE="$TMP_BASE/logs/post_ipv4"
export KH_TEST_KEEP_IPV4_FILE="$TMP_BASE/logs/keep_ipv4"
export KH_TEST_KUBECTL_FAIL_ONCE_FILE="$TMP_BASE/logs/kctl_fail_once"

# Mock terraform
cat > "$TMP_BASE/bin/terraform" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf 'terraform %s\n' "$*" >> "$KH_TEST_LOG"
case "${1:-}" in
  state)
    case "${2:-}" in
      list)
        cat "$KH_TEST_STATE_FILE"
        ;;
      show)
        target="${4:-${3:-}}"
        post_ipv4="$(cat "$KH_TEST_POST_IPV4_FILE" 2>/dev/null || echo '198.51.100.10')"
        case "$target" in
          *nat_router*)
            cat <<'SHOW'
resource "hcloud_server" "nat_router" {
    ipv4_address = "203.0.113.50"
    name         = "k3s-nat-router"
}
SHOW
            ;;
          *0-0-cp*)
            cat <<SHOW
resource "hcloud_server" "server" {
    ipv4_address = "${post_ipv4}"
    name         = "k3s-cp-aaa"
    network {
        ip = "10.0.0.2"
    }
}
SHOW
            ;;
          *0-1-cp*)
            cat <<SHOW
resource "hcloud_server" "server" {
    ipv4_address = "${post_ipv4}"
    name         = "k3s-cp-ddd"
    network {
        ip = "10.0.0.3"
    }
}
SHOW
            ;;
          *0-2-cp*)
            cat <<SHOW
resource "hcloud_server" "server" {
    ipv4_address = "${post_ipv4}"
    name         = "k3s-cp-eee"
    network {
        ip = "10.0.0.4"
    }
}
SHOW
            ;;
          *0-0-agent*)
            cat <<SHOW
resource "hcloud_server" "server" {
    ipv4_address = "${post_ipv4}"
    name         = "k3s-agent-bbb"
    network {
        ip = "10.0.1.101"
    }
}
SHOW
            ;;
          *0-1-agent*)
            cat <<SHOW
resource "hcloud_server" "server" {
    ipv4_address = "${post_ipv4}"
    name         = "k3s-agent-ccc"
    network {
        ip = "10.0.1.102"
    }
}
SHOW
            ;;
          *1-0-gpu-agent*)
            cat <<SHOW
resource "hcloud_server" "server" {
    ipv4_address = "${post_ipv4}"
    name         = "k3s-gpu-agent-fff"
    network {
        ip = "10.0.1.103"
    }
}
SHOW
            ;;
        esac
        ;;
    esac
    ;;
  apply)
    if [ ! -f "$KH_TEST_KEEP_IPV4_FILE" ]; then
      printf '' > "$KH_TEST_POST_IPV4_FILE"
    fi
    exit 0
    ;;
esac
EOF
chmod +x "$TMP_BASE/bin/terraform"

# Mock kubectl
cat > "$TMP_BASE/bin/kubectl" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf 'kubectl %s\n' "$*" >> "$KH_TEST_LOG"
args=("$@")
if [ "${args[0]:-}" = "--kubeconfig" ]; then
  args=("${args[@]:2}")
fi
case "${args[0]:-}" in
  get)
    if [ "${args[1]:-}" = "--raw=/readyz" ]; then
      printf 'ok\n'
      exit 0
    fi
    if [ "${args[1]:-}" = "nodes" ]; then
      if [ -f "$KH_TEST_KUBECTL_FAIL_ONCE_FILE" ]; then
        rm -f "$KH_TEST_KUBECTL_FAIL_ONCE_FILE"
        echo "transient apiserver error" >&2
        exit 1
      fi
      printf 'k3s-cp-aaa Ready control-plane 10m v1.36.8+k3s1\n'
      printf 'k3s-cp-ddd Ready control-plane 10m v1.36.8+k3s1\n'
      printf 'k3s-cp-eee Ready control-plane 10m v1.36.8+k3s1\n'
      printf 'k3s-agent-bbb Ready <none> 10m v1.36.8+k3s1\n'
      printf 'k3s-agent-ccc Ready <none> 10m v1.36.8+k3s1\n'
      printf 'k3s-gpu-agent-fff Ready <none> 10m v1.36.8+k3s1\n'
      exit 0
    fi
    if [ "${args[1]:-}" = "node" ]; then
      exit 0
    fi
    ;;
  -n)
    if [ "${args[2]:-}" = "get" ] && [ "${args[3]:-}" = "nodes.longhorn.io" ]; then
      exit 0
    fi
    if [ "${args[2]:-}" = "patch" ] && [ "${args[3]:-}" = "nodes.longhorn.io" ]; then
      printf '' > "$KH_TEST_LONGHORN_REPLICAS_FILE"
      exit 0
    fi
    if [ "${args[2]:-}" = "get" ] && [ "${args[3]:-}" = "replicas.longhorn.io" ]; then
      cat "$KH_TEST_LONGHORN_REPLICAS_FILE" 2>/dev/null || true
      exit 0
    fi
    ;;
  cordon|drain|uncordon|delete)
    exit 0
    ;;
esac
EOF
chmod +x "$TMP_BASE/bin/kubectl"

# Mock ssh and fast sleep for retry testing
cat > "$TMP_BASE/bin/ssh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf 'ssh %s\n' "$*" >> "$KH_TEST_LOG"
cat >/dev/null
exit 0
EOF
chmod +x "$TMP_BASE/bin/ssh"

cat > "$TMP_BASE/bin/sleep" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod +x "$TMP_BASE/bin/sleep"

export PATH="$TMP_BASE/bin:$PATH"

write_default_state() {
  cat > "$KH_TEST_STATE_FILE" <<'STATE'
module.kube-hetzner.hcloud_server.nat_router[0]
module.kube-hetzner.module.control_planes["0-0-cp"].hcloud_server.server
module.kube-hetzner.module.agents["0-0-agent"].hcloud_server.server
module.kube-hetzner.module.agents["0-0-agent"].hcloud_rdns.server[0]
module.kube-hetzner.module.agents["0-1-agent"].hcloud_server.server
module.kube-hetzner.module.agents["1-0-gpu-agent"].hcloud_server.server
module.kube-hetzner.terraform_data.agent_config["0-0-agent"]
module.kube-hetzner.terraform_data.agents["0-0-agent"]
module.kube-hetzner.hcloud_volume.attached_agent_volume["0-0-agent-0"]
module.kube-hetzner.terraform_data.configure_attached_agent_volume["0-0-agent-0"]
module.kube-hetzner.hcloud_floating_ip_assignment.agents["0-0-agent"]
module.kube-hetzner.terraform_data.configure_floating_ip["0-0-agent"]
module.kube-hetzner.terraform_data.agent_drain_on_destroy["0-0-agent"]
STATE
}

write_default_state

echo "=== Test 1: migrate-to-nat-router.sh --dry-run (incl. 0-agent CP-only state under /bin/bash) ==="
: > "$LOG_FILE"
printf '198.51.100.10' > "$KH_TEST_POST_IPV4_FILE"
dry_out="$(/bin/bash "$REPO_ROOT/scripts/migrate-to-nat-router.sh" --dry-run)"
printf '%s\n' "$dry_out" | grep -Fq 'NAT bastion: 203.0.113.50'
printf '%s\n' "$dry_out" | grep -Fq '[agent] cordon + drain k3s-agent-bbb'
! grep -Fq 'terraform apply' "$LOG_FILE"

cat > "$KH_TEST_STATE_FILE" <<'STATE'
module.kube-hetzner.hcloud_server.nat_router[0]
module.kube-hetzner.module.control_planes["0-0-cp"].hcloud_server.server
STATE
zero_agent_out="$(/bin/bash "$REPO_ROOT/scripts/migrate-to-nat-router.sh" --dry-run)"
printf '%s\n' "$zero_agent_out" | grep -Fq 'Agents (0): <none>'
printf '%s\n' "$zero_agent_out" | grep -Fq 'Control planes (1):'

echo "=== Test 2: migrate-to-nat-router.sh --execute (ordering, RDNS target, retry on kubectl error, fail-closed post_ipv4) ==="
write_default_state
: > "$LOG_FILE"
printf '198.51.100.10' > "$KH_TEST_POST_IPV4_FILE"
touch "$KH_TEST_KUBECTL_FAIL_ONCE_FILE"
/bin/bash "$REPO_ROOT/scripts/migrate-to-nat-router.sh" --execute --final-apply --ssh-key "$TMP_BASE/id ed25519" >/dev/null
[ ! -f "$KH_TEST_KUBECTL_FAIL_ONCE_FILE" ]
# Agents must migrate before control planes
agent_line="$(grep -n 'apply -auto-approve -input=false -target=module.kube-hetzner.module.agents\["0-0-agent"\].hcloud_server.server' "$LOG_FILE" | head -n1 | cut -d: -f1)"
cp_line="$(grep -n 'apply -auto-approve -input=false -target=module.kube-hetzner.module.control_planes\["0-0-cp"\].hcloud_server.server' "$LOG_FILE" | head -n1 | cut -d: -f1)"
[ -n "$agent_line" ] && [ -n "$cp_line" ] && [ "$agent_line" -lt "$cp_line" ]
# RDNS must be co-targeted when present
grep -Fq -- '-target=module.kube-hetzner.module.agents["0-0-agent"].hcloud_rdns.server[0]' "$LOG_FILE"
# Final untargeted apply must run after all nodes
grep -Fxq 'terraform apply -auto-approve -input=false' "$LOG_FILE"
# Fail closed when retain_node_public_ips was left true (post_ipv4 still present)
printf '198.51.100.10' > "$KH_TEST_POST_IPV4_FILE"
touch "$KH_TEST_KEEP_IPV4_FILE"
if /bin/bash "$REPO_ROOT/scripts/migrate-to-nat-router.sh" --execute >/dev/null 2>&1; then
  echo "ERROR: migrate-to-nat-router.sh must fail closed when ipv4_address remains set after apply!" >&2
  exit 1
fi
rm -f "$KH_TEST_KEEP_IPV4_FILE"

echo "=== Test 3: roll-node.sh --nodepool exact match (no gpu-agent suffix collision) ==="
write_default_state
: > "$LOG_FILE"
roll_dry="$(/bin/bash "$REPO_ROOT/scripts/roll-node.sh" --nodepool agent --dry-run)"
printf '%s\n' "$roll_dry" | grep -Fq 'Agents (2):'
! printf '%s\n' "$roll_dry" | grep -Fq 'gpu-agent'
! grep -Fq 'terraform apply' "$LOG_FILE"

echo "=== Test 4: roll-node.sh --execute (resize with Longhorn eviction + PDB drain + kubectl retry) ==="
: > "$LOG_FILE"
printf 'pvc-rep-1 k3s-agent-bbb\n' > "$KH_TEST_LONGHORN_REPLICAS_FILE"
touch "$KH_TEST_KUBECTL_FAIL_ONCE_FILE"
/bin/bash "$REPO_ROOT/scripts/roll-node.sh" --node k3s-agent-bbb --execute >/dev/null
[ ! -f "$KH_TEST_KUBECTL_FAIL_ONCE_FILE" ]
grep -Fq 'kubectl cordon k3s-agent-bbb' "$LOG_FILE"
grep -Fq 'kubectl -n longhorn-system patch nodes.longhorn.io k3s-agent-bbb --type=merge -p {"spec":{"allowScheduling":false,"evictionRequested":true}}' "$LOG_FILE"
grep -Fq 'kubectl drain k3s-agent-bbb --ignore-daemonsets --delete-emptydir-data --timeout=300s' "$LOG_FILE"
grep -Fq 'terraform apply -auto-approve -input=false -target=module.kube-hetzner.module.agents["0-0-agent"].hcloud_server.server' "$LOG_FILE"
grep -Fq 'kubectl uncordon k3s-agent-bbb' "$LOG_FILE"
grep -Fq 'kubectl -n longhorn-system patch nodes.longhorn.io k3s-agent-bbb --type=merge -p {"spec":{"allowScheduling":true,"evictionRequested":false}}' "$LOG_FILE"

echo "=== Test 5: roll-node.sh --replace full module + attached volumes + floating IP + drain guard + Longhorn re-enable ==="
: > "$LOG_FILE"
/bin/bash "$REPO_ROOT/scripts/roll-node.sh" --node k3s-agent-bbb --replace --execute >/dev/null
grep -Fq 'kubectl delete node k3s-agent-bbb --ignore-not-found=true' "$LOG_FILE"
grep -Fq -- '-replace=module.kube-hetzner.module.agents["0-0-agent"].hcloud_server.server' "$LOG_FILE"
grep -Fq -- '-target=module.kube-hetzner.module.agents["0-0-agent"]' "$LOG_FILE"
grep -Fq -- '-target=module.kube-hetzner.hcloud_volume.attached_agent_volume["0-0-agent-0"]' "$LOG_FILE"
grep -Fq -- '-target=module.kube-hetzner.terraform_data.configure_attached_agent_volume["0-0-agent-0"]' "$LOG_FILE"
grep -Fq -- '-target=module.kube-hetzner.hcloud_floating_ip_assignment.agents["0-0-agent"]' "$LOG_FILE"
grep -Fq -- '-target=module.kube-hetzner.terraform_data.configure_floating_ip["0-0-agent"]' "$LOG_FILE"
grep -Fq -- '-target=module.kube-hetzner.terraform_data.agent_drain_on_destroy["0-0-agent"]' "$LOG_FILE"
# Same node name returned (append_random_suffix=false case): Longhorn scheduling must be re-enabled!
grep -Fq 'kubectl -n longhorn-system patch nodes.longhorn.io k3s-agent-bbb --type=merge -p {"spec":{"allowScheduling":true,"evictionRequested":false}}' "$LOG_FILE"

echo "=== Test 6: roll-node.sh --replace CP quorum & RKE2 CP0 split-brain guards ==="
# 2-CP cluster must refuse --replace
cat > "$KH_TEST_STATE_FILE" <<'STATE'
module.kube-hetzner.module.control_planes["0-0-cp"].hcloud_server.server
module.kube-hetzner.module.control_planes["0-1-cp"].hcloud_server.server
STATE
if /bin/bash "$REPO_ROOT/scripts/roll-node.sh" --node k3s-cp-ddd --replace --dry-run >/dev/null 2>&1; then
  echo "ERROR: roll-node.sh must refuse --replace on a 2-CP cluster!" >&2
  exit 1
fi

# 3-CP RKE2 cluster: must refuse CP0, allow CP1
cat > "$KH_TEST_STATE_FILE" <<'STATE'
module.kube-hetzner.terraform_data.first_control_plane_rke2[0]
module.kube-hetzner.module.control_planes["0-0-cp"].hcloud_server.server
module.kube-hetzner.module.control_planes["0-1-cp"].hcloud_server.server
module.kube-hetzner.module.control_planes["0-2-cp"].hcloud_server.server
STATE
if /bin/bash "$REPO_ROOT/scripts/roll-node.sh" --node k3s-cp-aaa --replace --dry-run >/dev/null 2>&1; then
  echo "ERROR: roll-node.sh must refuse --replace on initial RKE2 CP0!" >&2
  exit 1
fi
/bin/bash "$REPO_ROOT/scripts/roll-node.sh" --node k3s-cp-ddd --replace --dry-run >/dev/null

echo "=== Test 7: strict numeric flag validation ==="
for bad in "0" "abc" "1+1" "99999"; do
  if /bin/bash "$REPO_ROOT/scripts/migrate-to-nat-router.sh" --ssh-port "$bad" --dry-run >/dev/null 2>&1; then
    echo "ERROR: migrate-to-nat-router.sh accepted invalid --ssh-port $bad" >&2
    exit 1
  fi
done
for bad in "0" "abc" "1+1"; do
  if /bin/bash "$REPO_ROOT/scripts/roll-node.sh" --all-agents --drain-timeout "$bad" --dry-run >/dev/null 2>&1; then
    echo "ERROR: roll-node.sh accepted invalid --drain-timeout $bad" >&2
    exit 1
  fi
done

echo "PASS: migrate-to-nat-router.sh and roll-node.sh unit tests succeeded (including macOS /bin/bash 3.2)."
