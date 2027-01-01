#!/usr/bin/env bash
# Offline mocked-CLI unit tests for scripts/migrate-to-nat-router.sh (#2283)
# and scripts/roll-node.sh (#2299).

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
TMP_BASE="${REPO_ROOT}/.tmp-script-tests-$$"
mkdir -p "$TMP_BASE/bin" "$TMP_BASE/logs"
trap 'rm -rf "$TMP_BASE"' EXIT

LOG_FILE="$TMP_BASE/logs/calls.log"
export KH_TEST_LOG="$LOG_FILE"
export KH_TEST_LONGHORN_REPLICAS_FILE="$TMP_BASE/logs/lh_replicas"
export KH_TEST_POST_IPV4_FILE="$TMP_BASE/logs/post_ipv4"

# Mock terraform
cat > "$TMP_BASE/bin/terraform" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf 'terraform %s\n' "$*" >> "$KH_TEST_LOG"
case "${1:-}" in
  state)
    case "${2:-}" in
      list)
        cat <<'STATE'
module.kube-hetzner.hcloud_server.nat_router[0]
module.kube-hetzner.module.control_planes["0-0-cp"].hcloud_server.server
module.kube-hetzner.module.agents["0-0-agent"].hcloud_server.server
module.kube-hetzner.module.agents["0-1-agent"].hcloud_server.server
module.kube-hetzner.terraform_data.agent_config["0-0-agent"]
module.kube-hetzner.terraform_data.agents["0-0-agent"]
STATE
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
          *control_planes*)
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
        esac
        ;;
    esac
    ;;
  apply)
    printf '' > "$KH_TEST_POST_IPV4_FILE"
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
# Strip optional --kubeconfig <path>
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
      printf 'k3s-cp-aaa Ready control-plane 10m v1.36.8+k3s1\n'
      printf 'k3s-agent-bbb Ready <none> 10m v1.36.8+k3s1\n'
      printf 'k3s-agent-ccc Ready <none> 10m v1.36.8+k3s1\n'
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
      # Simulate replica eviction completing once patched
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

# Mock ssh
cat > "$TMP_BASE/bin/ssh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf 'ssh %s\n' "$*" >> "$KH_TEST_LOG"
cat >/dev/null
exit 0
EOF
chmod +x "$TMP_BASE/bin/ssh"

export PATH="$TMP_BASE/bin:$PATH"

echo "=== Test 1: migrate-to-nat-router.sh --dry-run ==="
: > "$LOG_FILE"
printf '198.51.100.10' > "$KH_TEST_POST_IPV4_FILE"
dry_out="$("$REPO_ROOT/scripts/migrate-to-nat-router.sh" --dry-run)"
printf '%s\n' "$dry_out" | grep -Fq 'NAT bastion: 203.0.113.50'
printf '%s\n' "$dry_out" | grep -Fq '[agent] cordon + drain k3s-agent-bbb'
printf '%s\n' "$dry_out" | grep -Fq '[control-plane] verify cluster Ready'
! grep -Fq 'terraform apply' "$LOG_FILE"

echo "=== Test 2: migrate-to-nat-router.sh --execute --final-apply ==="
: > "$LOG_FILE"
printf '198.51.100.10' > "$KH_TEST_POST_IPV4_FILE"
"$REPO_ROOT/scripts/migrate-to-nat-router.sh" --execute --final-apply --ssh-key "$TMP_BASE/id ed25519" >/dev/null
# Agents must migrate before control planes
agent_line="$(grep -n 'apply -auto-approve -input=false -target=module.kube-hetzner.module.agents\["0-0-agent"\]' "$LOG_FILE" | head -n1 | cut -d: -f1)"
cp_line="$(grep -n 'apply -auto-approve -input=false -target=module.kube-hetzner.module.control_planes\["0-0-cp"\]' "$LOG_FILE" | head -n1 | cut -d: -f1)"
[ -n "$agent_line" ] && [ -n "$cp_line" ] && [ "$agent_line" -lt "$cp_line" ]
# Final untargeted apply must run after all nodes
grep -Fxq 'terraform apply -auto-approve -input=false' "$LOG_FILE"
# ProxyCommand must escape spaces in SSH key path and connect via nat-router@203.0.113.50
grep -Fq 'nat-router@203.0.113.50' "$LOG_FILE"

echo "=== Test 3: roll-node.sh --dry-run and --nodepool selector ==="
: > "$LOG_FILE"
roll_dry="$("$REPO_ROOT/scripts/roll-node.sh" --nodepool agent --dry-run)"
printf '%s\n' "$roll_dry" | grep -Fq 'Agents (2):'
printf '%s\n' "$roll_dry" | grep -Fq 'Control planes (0):'
! grep -Fq 'terraform apply' "$LOG_FILE"

echo "=== Test 4: roll-node.sh --execute (resize with Longhorn eviction + PDB drain) ==="
: > "$LOG_FILE"
printf 'pvc-rep-1 k3s-agent-bbb\n' > "$KH_TEST_LONGHORN_REPLICAS_FILE"
"$REPO_ROOT/scripts/roll-node.sh" --node k3s-agent-bbb --execute >/dev/null
grep -Fq 'kubectl cordon k3s-agent-bbb' "$LOG_FILE"
grep -Fq 'kubectl -n longhorn-system patch nodes.longhorn.io k3s-agent-bbb --type=merge -p {"spec":{"allowScheduling":false,"evictionRequested":true}}' "$LOG_FILE"
grep -Fq 'kubectl drain k3s-agent-bbb --ignore-daemonsets --delete-emptydir-data --timeout=300s' "$LOG_FILE"
grep -Fq 'terraform apply -auto-approve -input=false -target=module.kube-hetzner.module.agents["0-0-agent"].hcloud_server.server' "$LOG_FILE"
grep -Fq 'kubectl uncordon k3s-agent-bbb' "$LOG_FILE"
grep -Fq 'kubectl -n longhorn-system patch nodes.longhorn.io k3s-agent-bbb --type=merge -p {"spec":{"allowScheduling":true,"evictionRequested":false}}' "$LOG_FILE"

echo "=== Test 5: roll-node.sh --replace includes bootstrap targets and refuses sole CP replace ==="
: > "$LOG_FILE"
"$REPO_ROOT/scripts/roll-node.sh" --node k3s-agent-bbb --replace --execute >/dev/null
grep -Fq 'kubectl delete node k3s-agent-bbb --ignore-not-found=true' "$LOG_FILE"
grep -Fq -- '-replace=module.kube-hetzner.module.agents["0-0-agent"].hcloud_server.server' "$LOG_FILE"
grep -Fq -- '-target=module.kube-hetzner.terraform_data.agents["0-0-agent"]' "$LOG_FILE"

if "$REPO_ROOT/scripts/roll-node.sh" --all-control-planes --replace --execute >/dev/null 2>&1; then
  echo "ERROR: roll-node.sh must refuse --replace on a sole control plane!" >&2
  exit 1
fi

echo "PASS: migrate-to-nat-router.sh and roll-node.sh unit tests succeeded."
