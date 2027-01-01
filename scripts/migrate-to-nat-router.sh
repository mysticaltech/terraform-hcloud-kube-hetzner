#!/usr/bin/env bash
# Serial, health-gated helper to migrate an existing public kube-hetzner cluster
# onto nat_router without power-cycling all nodes concurrently (#2283).
#
# Expected workflow:
#   Phase 1 (before running this script):
#     Add nat_router = { ..., retain_node_public_ips = true } (and
#     enable_control_plane_load_balancer = true) in kube.tf, then run:
#       terraform apply
#     This provisions the NAT router(s), attaches the 0.0.0.0/0 route, and
#     persists the NetworkManager private fallback default route on every
#     static node while verifying bastion SSH reachability.
#
#   Phase 2 (run this script):
#     Set retain_node_public_ips = false (or remove it) in kube.tf, then run:
#       scripts/migrate-to-nat-router.sh --dry-run
#       scripts/migrate-to-nat-router.sh --execute
#     This updates one node at a time (agents first, then control planes),
#     cordoning/draining agents before Hetzner's updatePublicNet reboot, then
#     verifying private default routing, live DNS/HTTPS egress, and Kubernetes
#     Readiness before moving on to the next node.

set -euo pipefail

DRY_RUN=true
CLI=""
KUBECONFIG_PATH="${KUBECONFIG:-}"
SSH_KEY=""
SSH_PORT=22
NAT_BASTION=""
NAT_USER="nat-router"
DRAIN_TIMEOUT=300
EG_TEST_URL="https://1.1.1.1"
EG_TEST_HOST="download.opensuse.org"
VERIFY_WAIT=240
AUTO_FINAL_APPLY=false

usage() {
  cat <<'EOF'
Usage: scripts/migrate-to-nat-router.sh [options]

Options:
  --dry-run                Print planned node order and commands without mutating (default)
  --execute                Perform the serial one-node-at-a-time migration
  --cli <terraform|tofu>   IaC CLI to use (default: auto-detect)
  --kubeconfig <path>      Path to kubeconfig (default: $KUBECONFIG)
  --ssh-key <path>         SSH private key for post-reboot egress verification
  --ssh-port <port>        SSH port (default: 22)
  --nat-bastion <ip>       NAT router bastion IP (auto-detected public IP; pass private IP if use_private_nat_router_bastion=true)
  --nat-user <user>        NAT bastion SSH username (default: nat-router)
  --drain-timeout <sec>    kubectl drain timeout in seconds (default: 300)
  --verify-wait <sec>      Seconds to wait for node SSH + Ready after reboot (default: 240)
  --final-apply            Run a final untargeted apply after all nodes migrate
  -h, --help               Show this help
EOF
}

require_positive_int() {
  local flag="$1"
  local val="$2"
  local max="${3:-}"
  case "$val" in
    ''|*[!0-9]*)
      echo "ERROR: $flag must be a positive integer (got '$val')." >&2
      exit 2
      ;;
  esac
  if [ "$val" -le 0 ] || { [ -n "$max" ] && [ "$val" -gt "$max" ]; }; then
    echo "ERROR: $flag out of range (got '$val'${max:+, max $max})." >&2
    exit 2
  fi
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --dry-run) DRY_RUN=true; shift ;;
    --execute) DRY_RUN=false; shift ;;
    --cli) CLI="${2:?missing value for --cli}"; shift 2 ;;
    --kubeconfig) KUBECONFIG_PATH="${2:?missing value for --kubeconfig}"; shift 2 ;;
    --ssh-key) SSH_KEY="${2:?missing value for --ssh-key}"; shift 2 ;;
    --ssh-port) SSH_PORT="${2:?missing value for --ssh-port}"; shift 2 ;;
    --nat-bastion) NAT_BASTION="${2:?missing value for --nat-bastion}"; shift 2 ;;
    --nat-user) NAT_USER="${2:?missing value for --nat-user}"; shift 2 ;;
    --drain-timeout) DRAIN_TIMEOUT="${2:?missing value for --drain-timeout}"; shift 2 ;;
    --verify-wait) VERIFY_WAIT="${2:?missing value for --verify-wait}"; shift 2 ;;
    --final-apply) AUTO_FINAL_APPLY=true; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
done

require_positive_int "--ssh-port" "$SSH_PORT" 65535
require_positive_int "--drain-timeout" "$DRAIN_TIMEOUT"
require_positive_int "--verify-wait" "$VERIFY_WAIT"

detect_cli() {
  if [ -n "$CLI" ]; then
    command -v "$CLI" >/dev/null 2>&1 || { echo "ERROR: CLI '$CLI' not found in PATH." >&2; exit 1; }
    printf '%s' "$CLI"
    return
  fi
  if command -v terraform >/dev/null 2>&1; then
    printf 'terraform'
  elif command -v tofu >/dev/null 2>&1; then
    printf 'tofu'
  else
    echo "ERROR: neither terraform nor tofu found in PATH." >&2
    exit 1
  fi
}

IAC_CLI="$(detect_cli)"
KCTL=(kubectl)
if [ -n "$KUBECONFIG_PATH" ]; then
  KCTL+=(--kubeconfig "$KUBECONFIG_PATH")
fi

STATE_LIST="$("$IAC_CLI" state list 2>/dev/null || true)"
if [ -z "$STATE_LIST" ]; then
  echo "ERROR: '$IAC_CLI state list' returned no resources. Run this script from your cluster's Terraform root." >&2
  exit 1
fi

AGENT_TARGETS=()
CP_TARGETS=()
while IFS= read -r addr; do
  case "$addr" in
    *'.module.agents['*'].hcloud_server.server'|'module.agents['*'].hcloud_server.server')
      AGENT_TARGETS+=("$addr")
      ;;
    *'.module.control_planes['*'].hcloud_server.server'|'module.control_planes['*'].hcloud_server.server')
      CP_TARGETS+=("$addr")
      ;;
  esac
done <<< "$STATE_LIST"

if [ "${#AGENT_TARGETS[@]}" -eq 0 ] && [ "${#CP_TARGETS[@]}" -eq 0 ]; then
  echo "ERROR: No kube-hetzner static agent or control-plane servers found in Terraform state." >&2
  exit 1
fi

extract_server_field() {
  local target="$1"
  local field="$2"
  "$IAC_CLI" state show -no-color "$target" 2>/dev/null | awk -v key="$field" '
    $1 == key && $2 == "=" {
      val = $3
      if (val == "null") {
        exit
      }
      gsub(/^"|"$/, "", val)
      print val
      exit
    }
  '
}

if [ -z "$NAT_BASTION" ]; then
  NAT_ADDR="$(printf '%s\n' "$STATE_LIST" | grep -E '(^|\.)hcloud_server\.nat_router\[0\]$' | head -n 1 || true)"
  if [ -n "$NAT_ADDR" ]; then
    NAT_BASTION="$(extract_server_field "$NAT_ADDR" "ipv4_address" || true)"
  fi
fi

echo "NAT Router Serial Migration Plan (CLI=$IAC_CLI, dry_run=$DRY_RUN):"
echo "  NAT bastion: ${NAT_BASTION:-<not detected>}"
echo "  Agents (${#AGENT_TARGETS[@]}): ${AGENT_TARGETS[*]:-<none>}"
echo "  Control planes (${#CP_TARGETS[@]}): ${CP_TARGETS[*]:-<none>}"

if [ "$DRY_RUN" = "true" ]; then
  echo ""
  echo "Dry-run mode: no changes applied. Planned sequence:"
  for target in "${AGENT_TARGETS[@]+"${AGENT_TARGETS[@]}"}"; do
    node_name="$(extract_server_field "$target" "name" || echo "<unknown>")"
    echo "  1. [agent] cordon + drain $node_name -> $IAC_CLI apply -target='$target' -> verify private route, DNS/HTTPS egress & Ready -> uncordon"
  done
  for target in "${CP_TARGETS[@]+"${CP_TARGETS[@]}"}"; do
    node_name="$(extract_server_field "$target" "name" || echo "<unknown>")"
    echo "  2. [control-plane] verify cluster Ready -> $IAC_CLI apply -target='$target' -> verify private route, DNS/HTTPS egress & Ready"
  done
  echo "  3. Final untargeted '$IAC_CLI apply' to converge firewall, RDNS, and cleanup resources."
  echo ""
  echo "Re-run with --execute (and --kubeconfig / --ssh-key if needed) to perform the migration."
  exit 0
fi

command -v kubectl >/dev/null 2>&1 || { echo "ERROR: kubectl is required for --execute." >&2; exit 1; }
[ -n "$NAT_BASTION" ] || { echo "ERROR: Could not detect NAT router IP; pass --nat-bastion <ip>." >&2; exit 1; }

wait_cluster_healthy() {
  echo "Checking Kubernetes API and node readiness..."
  local deadline=$((SECONDS + VERIFY_WAIT))
  while [ "$SECONDS" -lt "$deadline" ]; do
    if [ "$("${KCTL[@]}" get --raw=/readyz 2>/dev/null || true)" = "ok" ]; then
      local nodes_out not_ready
      if nodes_out="$("${KCTL[@]}" get nodes --no-headers 2>/dev/null)" && [ -n "$nodes_out" ]; then
        not_ready="$(printf '%s\n' "$nodes_out" | awk '$2 !~ /^Ready/ {print $1}')"
        if [ -z "$not_ready" ]; then
          return 0
        fi
        echo "  Waiting for nodes to become Ready: $not_ready"
      else
        echo "  Waiting for kubectl get nodes..."
      fi
    else
      echo "  Waiting for Kubernetes API /readyz..."
    fi
    sleep 5
  done
  echo "ERROR: Cluster did not become healthy within ${VERIFY_WAIT}s." >&2
  return 1
}

verify_node_private_egress() {
  local priv_ip="$1"
  local node_name="$2"
  local ssh_opts=(-o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=10 -p "$SSH_PORT")
  if [ -n "$SSH_KEY" ]; then
    ssh_opts+=(-i "$SSH_KEY")
  fi
  local proxy_cmd
  proxy_cmd="ssh -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=10 -p $(printf '%q' "$SSH_PORT")"
  if [ -n "$SSH_KEY" ]; then
    proxy_cmd+=" -i $(printf '%q' "$SSH_KEY")"
  fi
  proxy_cmd+=" -W %h:%p $(printf '%q' "${NAT_USER}@${NAT_BASTION}")"
  ssh_opts+=(-o "ProxyCommand=${proxy_cmd}")

  echo "Verifying private SSH, default route, and DNS/HTTPS egress on $node_name ($priv_ip) via NAT bastion $NAT_BASTION..."
  local deadline=$((SECONDS + VERIFY_WAIT))
  while [ "$SECONDS" -lt "$deadline" ]; do
    if ssh "${ssh_opts[@]}" "root@${priv_ip}" bash -euo pipefail -s -- "$priv_ip" "$EG_TEST_HOST" "$EG_TEST_URL" <<'REMOTE_VERIFY'
      priv_ip="$1"
      host="$2"
      url="$3"
      priv_dev="$(ip -o -4 addr show | awk -v ip="$priv_ip" '$4 ~ ("^" ip "/") {print $2; exit}')"
      [ -n "$priv_dev" ] || { echo "Private interface holding $priv_ip not found"; ip -o -4 addr show; exit 1; }
      ip -4 route show default dev "$priv_dev" | grep -q '^default via ' || { echo "Missing private default route on $priv_dev"; ip -4 route show; exit 1; }
      getent hosts "$host" >/dev/null || { echo "DNS lookup failed for $host"; exit 1; }
      curl -fsS --connect-timeout 5 --max-time 10 -o /dev/null "$url" || { echo "HTTPS egress failed for $url"; exit 1; }
REMOTE_VERIFY
    then
      echo "  Verified private default route + DNS + HTTPS egress on $node_name."
      return 0
    fi
    sleep 5
  done
  echo "ERROR: Failed to verify private SSH/egress on $node_name ($priv_ip) within ${VERIFY_WAIT}s." >&2
  return 1
}

migrate_single_node() {
  local role="$1"
  local target="$2"
  local node_name priv_ip
  node_name="$(extract_server_field "$target" "name")"
  priv_ip="$(extract_server_field "$target" "ip")"
  [ -n "$node_name" ] || { echo "ERROR: Could not read node name for $target." >&2; exit 1; }
  [ -n "$priv_ip" ] || { echo "ERROR: Could not read private IP for $target." >&2; exit 1; }

  echo ""
  echo "=== Migrating $role node: $node_name ($priv_ip) [$target] ==="
  wait_cluster_healthy

  if [ "$role" = "agent" ]; then
    echo "Cordoning and draining agent $node_name..."
    "${KCTL[@]}" cordon "$node_name"
    "${KCTL[@]}" drain "$node_name" --ignore-daemonsets --delete-emptydir-data --timeout="${DRAIN_TIMEOUT}s"
  fi

  local host_mod="${target%.hcloud_server.server}"
  local apply_args=(apply -auto-approve -input=false "-target=$target")
  local rdns_cand
  for rdns_cand in "${host_mod}.hcloud_rdns.server[0]" "${host_mod}.hcloud_rdns.server_ipv6[0]"; do
    if printf '%s\n' "$STATE_LIST" | grep -Fxq "$rdns_cand"; then
      apply_args+=("-target=$rdns_cand")
    fi
  done

  echo "Applying public-IP withdrawal on $target..."
  "$IAC_CLI" "${apply_args[@]}"

  local post_ipv4
  post_ipv4="$(extract_server_field "$target" "ipv4_address" || true)"
  if [ -n "$post_ipv4" ]; then
    echo "ERROR: $node_name still reports public ipv4_address=$post_ipv4 after targeted apply. Set nat_router.retain_node_public_ips = false (or remove it) before running --execute." >&2
    exit 1
  fi

  verify_node_private_egress "$priv_ip" "$node_name"

  if [ "$role" = "agent" ]; then
    echo "Uncordoning agent $node_name..."
    "${KCTL[@]}" uncordon "$node_name"
  fi

  wait_cluster_healthy
  echo "=== Completed $role node: $node_name ==="
}

for target in "${AGENT_TARGETS[@]+"${AGENT_TARGETS[@]}"}"; do
  migrate_single_node "agent" "$target"
done

for target in "${CP_TARGETS[@]+"${CP_TARGETS[@]}"}"; do
  migrate_single_node "control-plane" "$target"
done

if [ "$AUTO_FINAL_APPLY" = "true" ]; then
  echo ""
  echo "=== Running final untargeted $IAC_CLI apply ==="
  "$IAC_CLI" apply -auto-approve -input=false
  wait_cluster_healthy
else
  echo ""
  echo "All static nodes migrated serially! Run a final '$IAC_CLI apply' to converge remaining firewall, route-reconciler, and cleanup resources."
fi
