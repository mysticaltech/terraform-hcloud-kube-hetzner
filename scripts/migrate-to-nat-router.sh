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
#     For each node (agents first, then control planes), this helper:
#       1. Verifies cluster health, cordons & drains agents, and labels the
#          node node.kubernetes.io/exclude-from-external-load-balancers=true
#          so hcloud-ccm detaches explicit server LB targets.
#       2. When HCloud Load Balancers are present (and HCLOUD_TOKEN or
#          TF_VAR_hcloud_token is exported), temporarily swaps the node's HCloud
#          `role` label so label_selector LB targets stop matching only this
#          server (avoiding Hetzner's 422 server_is_load_balancer_target error),
#          detaches firewalls, powers off the node, unassigns Primary IPv4/IPv6
#          (deleting only auto_delete=true IPs), powers the node back on, and
#          restores the original server labels (with automatic rollback on error).
#       3. Verifies private SSH via the NAT bastion, private default routing,
#          and live DNS/HTTPS egress.
#       4. Removes the exclude-from-external-load-balancers label, uncordons
#          agents, converges Terraform state for the node, and verifies cluster
#          Readiness before moving to the next node.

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
USE_HCLOUD_LB_DETACH="auto"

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
  --no-lb-detach           Skip HCloud API LB-target detachment and call terraform apply directly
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
    --no-lb-detach) USE_HCLOUD_LB_DETACH="false"; shift ;;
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

HAS_HCLOUD_LB=false
if printf '%s\n' "$STATE_LIST" | grep -Eq '(^|\.)hcloud_load_balancer\.'; then
  HAS_HCLOUD_LB=true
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

echo "NAT Router Serial Migration Plan (CLI=$IAC_CLI, dry_run=$DRY_RUN, hcloud_lb_detected=$HAS_HCLOUD_LB):"
echo "  NAT bastion: ${NAT_BASTION:-<not detected>}"
echo "  Agents (${#AGENT_TARGETS[@]}): ${AGENT_TARGETS[*]:-<none>}"
echo "  Control planes (${#CP_TARGETS[@]}): ${CP_TARGETS[*]:-<none>}"

if [ "$DRY_RUN" = "true" ]; then
  echo ""
  echo "Dry-run mode: no changes applied. Planned sequence:"
  for target in "${AGENT_TARGETS[@]+"${AGENT_TARGETS[@]}"}"; do
    node_name="$(extract_server_field "$target" "name" || echo "<unknown>")"
    echo "  1. [agent] cordon + drain $node_name -> detach LB targets & public IPs -> verify private route, DNS/HTTPS egress -> re-attach LB & uncordon -> $IAC_CLI apply -target='$target' -> verify Ready"
  done
  for target in "${CP_TARGETS[@]+"${CP_TARGETS[@]}"}"; do
    node_name="$(extract_server_field "$target" "name" || echo "<unknown>")"
    echo "  2. [control-plane] verify cluster Ready -> detach LB targets & public IPs -> verify private route, DNS/HTTPS egress -> re-attach LB -> $IAC_CLI apply -target='$target' -> verify Ready"
  done
  echo "  3. Final untargeted '$IAC_CLI apply' to converge firewall, RDNS, and cleanup resources."
  echo ""
  echo "Re-run with --execute (and --kubeconfig / --ssh-key if needed) to perform the migration."
  exit 0
fi

command -v kubectl >/dev/null 2>&1 || { echo "ERROR: kubectl is required for --execute." >&2; exit 1; }
[ -n "$NAT_BASTION" ] || { echo "ERROR: Could not detect NAT router IP; pass --nat-bastion <ip>." >&2; exit 1; }

EFFECTIVE_HCLOUD_TOKEN="${HCLOUD_TOKEN:-${TF_VAR_hcloud_token:-}}"
DO_LB_DETACH=false
if [ "$USE_HCLOUD_LB_DETACH" = "auto" ]; then
  if [ "$HAS_HCLOUD_LB" = "true" ]; then
    if [ -z "$EFFECTIVE_HCLOUD_TOKEN" ]; then
      echo "ERROR: Hetzner Load Balancer(s) detected in state. Hetzner Cloud forbids unassigning Primary IPs from any server currently matched by a Load Balancer (422 server_is_load_balancer_target). Export HCLOUD_TOKEN (or TF_VAR_hcloud_token) so this script can safely detach each node from LB targets during its migration window, or pass --no-lb-detach to bypass." >&2
      exit 1
    fi
    command -v python3 >/dev/null 2>&1 || { echo "ERROR: python3 is required for HCloud API LB detachment." >&2; exit 1; }
    DO_LB_DETACH=true
  elif [ -n "$EFFECTIVE_HCLOUD_TOKEN" ] && command -v python3 >/dev/null 2>&1; then
    DO_LB_DETACH=true
  fi
fi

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

detach_public_net_via_hcloud_api() {
  local server_id="$1"
  local node_name="$2"
  local has_managed_pips="false"
  if printf '%s\n' "$STATE_LIST" | grep -Eq '(^|\.)hcloud_primary_ip\.(agents|control_planes)_ipv[46]'; then
    has_managed_pips="true"
  fi

  HCLOUD_TOKEN="$EFFECTIVE_HCLOUD_TOKEN" python3 - "$server_id" "$node_name" "$has_managed_pips" <<'PY'
import json
import os
import sys
import time
import urllib.error
import urllib.request

server_id = int(sys.argv[1])
node_name = sys.argv[2]
has_managed_pips = sys.argv[3] == "true"
token = os.environ["HCLOUD_TOKEN"]
api_base = os.environ.get("KH_HCLOUD_API_URL", "https://api.hetzner.cloud/v1").rstrip("/")


def api(method: str, path: str, body=None):
    data = None if body is None else json.dumps(body).encode("utf-8")
    req = urllib.request.Request(
        f"{api_base}{path}",
        data=data,
        method=method,
        headers={
            "Authorization": f"Bearer {token}",
            "Content-Type": "application/json",
        },
    )
    try:
        with urllib.request.urlopen(req, timeout=30) as resp:
            raw = resp.read().decode("utf-8")
            return json.loads(raw) if raw else {}
    except urllib.error.HTTPError as exc:
        err_body = exc.read().decode("utf-8", errors="replace")
        raise RuntimeError(f"HCloud API {method} {path} failed ({exc.code}): {err_body}") from exc


def wait_action(action_id: int, timeout: int = 120):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        res = api("GET", f"/actions/{action_id}")
        action = res["action"]
        if action["status"] == "success":
            return
        if action["status"] == "error":
            raise RuntimeError(f"HCloud action {action_id} failed: {action.get('error')}")
        time.sleep(2)
    raise RuntimeError(f"Timed out waiting for HCloud action {action_id}")


def lb_referencing_server(sid: int) -> list[str]:
    lbs = api("GET", "/load_balancers?per_page=50").get("load_balancers", [])
    hits = []
    for lb in lbs:
        for tgt in lb.get("targets", []):
            ttype = tgt.get("type")
            if ttype == "server" and (tgt.get("server") or {}).get("id") == sid:
                hits.append(f"{lb['name']} (server target)")
            elif ttype == "label_selector":
                for sub in tgt.get("targets", []):
                    if (sub.get("server") or {}).get("id") == sid:
                        hits.append(f"{lb['name']} (label_selector)")
    return hits


srv = api("GET", f"/servers/{server_id}")["server"]
pub = srv.get("public_net") or {}
v4_id = (pub.get("ipv4") or {}).get("id")
v6_id = (pub.get("ipv6") or {}).get("id")
if v4_id is None and v6_id is None:
    print(f"  Server {node_name} (id={server_id}) already has no public IPv4/IPv6 attached.")
    sys.exit(0)

orig_labels = dict(srv.get("labels") or {})
labels_mutated = False
powered_off = False

try:
    # 1. Temporarily move server out of any label_selector LB targets by changing only its role label.
    if orig_labels.get("role") != "nat_migrating":
        temp_labels = dict(orig_labels)
        temp_labels["role"] = "nat_migrating"
        print(f"  Temporarily setting HCloud label role=nat_migrating on {node_name} (id={server_id}) to detach from label_selector LBs...")
        api("PUT", f"/servers/{server_id}", {"labels": temp_labels})
        labels_mutated = True

    # 2. Wait for all LB targets (both CCM server targets and label_selector targets) to release this server.
    deadline = time.monotonic() + 90
    while True:
        hits = lb_referencing_server(server_id)
        if not hits:
            break
        if time.monotonic() >= deadline:
            raise RuntimeError(
                f"Server {node_name} (id={server_id}) is still targeted by Load Balancer(s): {', '.join(hits)}"
            )
        print(f"  Waiting for Load Balancer target detachment on {node_name}: {', '.join(hits)}...")
        time.sleep(3)

    # 3. Detach any firewalls attached to this server (HCloud forbids firewalls on servers without public net).
    for fw in pub.get("firewalls") or []:
        fw_id = fw.get("id")
        if fw_id is not None:
            print(f"  Detaching firewall {fw_id} from {node_name}...")
            res = api(
                "POST",
                f"/firewalls/{fw_id}/actions/remove_from_resources",
                {"remove_from": [{"type": "server", "server": {"id": server_id}}]},
            )
            for act in res.get("actions", []):
                wait_action(act["id"])

    # 4. Power off server cleanly before unassigning Primary IPs.
    srv = api("GET", f"/servers/{server_id}")["server"]
    if srv.get("status") != "off":
        print(f"  Shutting down {node_name} (id={server_id}) for Primary IP detachment...")
        res = api("POST", f"/servers/{server_id}/actions/shutdown")
        wait_action(res["action"]["id"], timeout=90)
        off_deadline = time.monotonic() + 90
        while time.monotonic() < off_deadline:
            status = api("GET", f"/servers/{server_id}")["server"].get("status")
            if status == "off":
                break
            time.sleep(3)
        else:
            print(f"  ACPI shutdown timed out on {node_name}; forcing poweroff...")
            res = api("POST", f"/servers/{server_id}/actions/poweroff")
            wait_action(res["action"]["id"], timeout=60)
        powered_off = True

    # 5. Unassign Primary IPv4/IPv6 (and delete only auto_delete=true IPs when not managed by primary_ip_pool).
    for family, pip_id in (("ipv4", v4_id), ("ipv6", v6_id)):
        if pip_id is None:
            continue
        pip = api("GET", f"/primary_ips/{pip_id}")["primary_ip"]
        auto_delete = bool(pip.get("auto_delete", False))
        print(f"  Unassigning Primary {family.upper()} {pip.get('ip')} (id={pip_id}, auto_delete={auto_delete})...")
        res = api("POST", f"/primary_ips/{pip_id}/actions/unassign")
        wait_action(res["action"]["id"], timeout=60)
        if auto_delete and not has_managed_pips:
            api("DELETE", f"/primary_ips/{pip_id}")
            print(f"  Deleted auto-created Primary {family.upper()} (id={pip_id}).")

finally:
    # Always power server back on and restore original labels, even on failure.
    if powered_off:
        try:
            cur_status = api("GET", f"/servers/{server_id}")["server"].get("status")
            if cur_status != "running":
                print(f"  Powering on {node_name} (id={server_id})...")
                res = api("POST", f"/servers/{server_id}/actions/poweron")
                wait_action(res["action"]["id"], timeout=90)
        except Exception as exc:
            print(f"  WARNING: failed to power on {node_name} during cleanup: {exc}", file=sys.stderr)
    if labels_mutated:
        try:
            print(f"  Restoring original HCloud labels on {node_name} (id={server_id})...")
            api("PUT", f"/servers/{server_id}", {"labels": orig_labels})
        except Exception as exc:
            print(f"  WARNING: failed to restore labels on {node_name} during cleanup: {exc}", file=sys.stderr)
PY
}

migrate_single_node() {
  local role="$1"
  local target="$2"
  local node_name priv_ip server_id
  node_name="$(extract_server_field "$target" "name")"
  priv_ip="$(extract_server_field "$target" "ip")"
  server_id="$(extract_server_field "$target" "id")"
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
  local rdns_args=()
  local rdns_cand
  for rdns_cand in "${host_mod}.hcloud_rdns.server[0]" "${host_mod}.hcloud_rdns.server_ipv6[0]"; do
    if printf '%s\n' "$STATE_LIST" | grep -Fxq "$rdns_cand"; then
      rdns_args+=("-target=$rdns_cand")
    fi
  done

  if [ "$DO_LB_DETACH" = "true" ]; then
    [ -n "$server_id" ] || { echo "ERROR: Could not read HCloud server ID for $target." >&2; exit 1; }
    local pre_ipv4
    pre_ipv4="$(extract_server_field "$target" "ipv4_address" || true)"
    if [ -n "$pre_ipv4" ]; then
      local plan_out
      plan_out="$("$IAC_CLI" plan -input=false -no-color "-target=$target" 2>&1)" || {
        echo "ERROR: Pre-flight '$IAC_CLI plan -target=$target' failed:" >&2
        printf '%s\n' "$plan_out" >&2
        return 1
      }
      if ! printf '%s\n' "$plan_out" | grep -Eq 'ipv4_enabled[[:space:]]*=[[:space:]]*(true[[:space:]]*->[[:space:]]*)?false'; then
        echo "ERROR: Pre-flight plan for $target does not disable public IPv4. Set nat_router.retain_node_public_ips = false (or remove it) before running --execute." >&2
        return 1
      fi
    fi
    if [ "${#rdns_args[@]}" -gt 0 ]; then
      echo "Removing RDNS entries before Primary IP detachment..."
      "$IAC_CLI" apply -auto-approve -input=false "${rdns_args[@]}"
    fi
    echo "Temporarily excluding $node_name from external CCM Load Balancers..."
    "${KCTL[@]}" label node "$node_name" node.kubernetes.io/exclude-from-external-load-balancers=true --overwrite

    if ! detach_public_net_via_hcloud_api "$server_id" "$node_name"; then
      "${KCTL[@]}" label node "$node_name" node.kubernetes.io/exclude-from-external-load-balancers- >/dev/null 2>&1 || true
      return 1
    fi

    verify_node_private_egress "$priv_ip" "$node_name"

    echo "Converging Terraform state for $target..."
    "$IAC_CLI" apply -auto-approve -input=false "-target=$target" "${rdns_args[@]+"${rdns_args[@]}"}"

    echo "Restoring external CCM Load Balancer membership on $node_name..."
    # Wait for API /readyz first (important on single-CP clusters right after CP reboot).
    local lb_deadline=$((SECONDS + VERIFY_WAIT))
    while [ "$SECONDS" -lt "$lb_deadline" ]; do
      if "${KCTL[@]}" label node "$node_name" node.kubernetes.io/exclude-from-external-load-balancers- >/dev/null 2>&1; then
        break
      fi
      sleep 5
    done
  else
    echo "Applying public-IP withdrawal on $target..."
    "$IAC_CLI" apply -auto-approve -input=false "-target=$target" "${rdns_args[@]+"${rdns_args[@]}"}"
    verify_node_private_egress "$priv_ip" "$node_name"
  fi

  local post_ipv4
  post_ipv4="$(extract_server_field "$target" "ipv4_address" || true)"
  if [ -n "$post_ipv4" ]; then
    echo "ERROR: $node_name still reports public ipv4_address=$post_ipv4 after targeted apply. Set nat_router.retain_node_public_ips = false (or remove it) before running --execute." >&2
    exit 1
  fi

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
