#!/usr/bin/env bash
# Serial, drain-gated helper for safely resizing, replacing, or rolling static
# kube-hetzner nodes one at a time (#2299).
#
# Use cases:
#   1. In-place server_type resize (Hetzner power-cycles the node; Terraform
#      performs an in-place update without destroying the server):
#        - Edit server_type in kube.tf
#        - scripts/roll-node.sh --nodepool agent-small --dry-run
#        - scripts/roll-node.sh --nodepool agent-small --execute
#
#   2. Serial immutable replacement (OS snapshot refresh, location change, or
#      forced node replacement via --replace):
#        - scripts/roll-node.sh --all-agents --replace --dry-run
#        - scripts/roll-node.sh --all-agents --replace --execute
#
# For every selected node (agents first, then control planes), this helper:
#   1. Verifies Kubernetes API /readyz and all nodes Ready before starting.
#   2. Cordons the node.
#   3. If Longhorn is present (unless --skip-longhorn-evict), disables Longhorn
#      scheduling, sets evictionRequested=true, and waits for 0 replicas on the
#      node (fails closed on timeout).
#   4. Runs a PodDisruptionBudget-respecting kubectl drain (fails closed).
#   5. Runs targeted terraform/tofu apply (with optional -replace).
#   6. Waits for the node to return Ready, re-enables Longhorn scheduling (if
#      the same node returned), uncordons it, and verifies cluster health before
#      moving to the next node.

set -euo pipefail

DRY_RUN=true
CLI=""
KUBECONFIG_PATH="${KUBECONFIG:-}"
DRAIN_TIMEOUT=300
VERIFY_WAIT=300
LONGHORN_NS="longhorn-system"
EVICT_LONGHORN=true
FORCE_REPLACE=false
AUTO_FINAL_APPLY=false

SELECT_ALL=false
SELECT_ALL_AGENTS=false
SELECT_ALL_CPS=false
TARGETS_EXPLICIT=()
NODES_EXPLICIT=()
NODEPOOLS=()

usage() {
  cat <<'EOF'
Usage: scripts/roll-node.sh [selection] [options]

Selection (at least one required):
  --target <tf-address>      Explicit Terraform hcloud_server address (repeatable)
  --node <k8s-node-name>     Kubernetes node name to resolve in state (repeatable)
  --nodepool <name>          Select all static nodes belonging to nodepool <name> (repeatable)
  --all-agents               Select all static agent nodes
  --all-control-planes       Select all static control-plane nodes
  --all                      Select all static agents first, then all static control planes

Options:
  --dry-run                  Print ordered plan without mutating cluster or state (default)
  --execute                  Execute the serial one-node-at-a-time roll
  --replace                  Pass -replace=<target> to terraform/tofu apply
  --cli <terraform|tofu>     IaC CLI to use (default: auto-detect)
  --kubeconfig <path>        Path to kubeconfig (default: $KUBECONFIG)
  --drain-timeout <sec>      Longhorn eviction and kubectl drain timeout in seconds (default: 300)
  --verify-wait <sec>        Seconds to wait for node and cluster readiness (default: 300)
  --longhorn-namespace <ns>  Longhorn namespace (default: longhorn-system)
  --skip-longhorn-evict      Skip Longhorn replica eviction before kubectl drain
  --final-apply              Run a final untargeted apply after all selected nodes complete
  -h, --help                 Show this help
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --dry-run) DRY_RUN=true; shift ;;
    --execute) DRY_RUN=false; shift ;;
    --replace) FORCE_REPLACE=true; shift ;;
    --cli) CLI="${2:?missing value for --cli}"; shift 2 ;;
    --kubeconfig) KUBECONFIG_PATH="${2:?missing value for --kubeconfig}"; shift 2 ;;
    --drain-timeout) DRAIN_TIMEOUT="${2:?missing value for --drain-timeout}"; shift 2 ;;
    --verify-wait) VERIFY_WAIT="${2:?missing value for --verify-wait}"; shift 2 ;;
    --longhorn-namespace) LONGHORN_NS="${2:?missing value for --longhorn-namespace}"; shift 2 ;;
    --skip-longhorn-evict) EVICT_LONGHORN=false; shift ;;
    --final-apply) AUTO_FINAL_APPLY=true; shift ;;
    --all) SELECT_ALL=true; shift ;;
    --all-agents) SELECT_ALL_AGENTS=true; shift ;;
    --all-control-planes) SELECT_ALL_CPS=true; shift ;;
    --target) TARGETS_EXPLICIT+=("${2:?missing value for --target}"); shift 2 ;;
    --node) NODES_EXPLICIT+=("${2:?missing value for --node}"); shift 2 ;;
    --nodepool) NODEPOOLS+=("${2:?missing value for --nodepool}"); shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
done

if [ "$SELECT_ALL" = "false" ] && [ "$SELECT_ALL_AGENTS" = "false" ] && [ "$SELECT_ALL_CPS" = "false" ] && \
   [ "${#TARGETS_EXPLICIT[@]}" -eq 0 ] && [ "${#NODES_EXPLICIT[@]}" -eq 0 ] && [ "${#NODEPOOLS[@]}" -eq 0 ]; then
  echo "ERROR: Specify at least one selector (--target, --node, --nodepool, --all-agents, --all-control-planes, or --all)." >&2
  usage >&2
  exit 2
fi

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

ALL_AGENT_TARGETS=()
ALL_CP_TARGETS=()
while IFS= read -r addr; do
  case "$addr" in
    *'.module.agents['*'].hcloud_server.server'|'module.agents['*'].hcloud_server.server')
      ALL_AGENT_TARGETS+=("$addr")
      ;;
    *'.module.control_planes['*'].hcloud_server.server'|'module.control_planes['*'].hcloud_server.server')
      ALL_CP_TARGETS+=("$addr")
      ;;
  esac
done <<< "$STATE_LIST"

SELECTED_AGENTS=()
SELECTED_CPS=()

append_unique() {
  local role="$1"
  local item="$2"
  local existing
  if [ "$role" = "agent" ]; then
    for existing in "${SELECTED_AGENTS[@]+"${SELECTED_AGENTS[@]}"}"; do
      [ "$existing" = "$item" ] && return 0
    done
    SELECTED_AGENTS+=("$item")
  else
    for existing in "${SELECTED_CPS[@]+"${SELECTED_CPS[@]}"}"; do
      [ "$existing" = "$item" ] && return 0
    done
    SELECTED_CPS+=("$item")
  fi
}

matches_nodepool() {
  local addr="$1"
  local pool="$2"
  case "$addr" in
    *'-'"$pool"'"].hcloud_server.server') return 0 ;;
    *) return 1 ;;
  esac
}

if [ "$SELECT_ALL" = "true" ] || [ "$SELECT_ALL_AGENTS" = "true" ]; then
  for addr in "${ALL_AGENT_TARGETS[@]+"${ALL_AGENT_TARGETS[@]}"}"; do
    append_unique "agent" "$addr"
  done
fi

if [ "$SELECT_ALL" = "true" ] || [ "$SELECT_ALL_CPS" = "true" ]; then
  for addr in "${ALL_CP_TARGETS[@]+"${ALL_CP_TARGETS[@]}"}"; do
    append_unique "control-plane" "$addr"
  done
fi

for pool in "${NODEPOOLS[@]+"${NODEPOOLS[@]}"}"; do
  matched=false
  for addr in "${ALL_AGENT_TARGETS[@]+"${ALL_AGENT_TARGETS[@]}"}"; do
    if matches_nodepool "$addr" "$pool"; then
      append_unique "agent" "$addr"
      matched=true
    fi
  done
  for addr in "${ALL_CP_TARGETS[@]+"${ALL_CP_TARGETS[@]}"}"; do
    if matches_nodepool "$addr" "$pool"; then
      append_unique "control-plane" "$addr"
      matched=true
    fi
  done
  if [ "$matched" = "false" ]; then
    echo "ERROR: No static servers in Terraform state matched --nodepool '$pool'." >&2
    exit 1
  fi
done

for target in "${TARGETS_EXPLICIT[@]+"${TARGETS_EXPLICIT[@]}"}"; do
  if ! printf '%s\n' "$STATE_LIST" | grep -Fxq "$target"; then
    echo "ERROR: Explicit --target '$target' was not found in Terraform state." >&2
    exit 1
  fi
  case "$target" in
    *'.module.control_planes['*'].hcloud_server.server'|'module.control_planes['*'].hcloud_server.server')
      append_unique "control-plane" "$target"
      ;;
    *'.module.agents['*'].hcloud_server.server'|'module.agents['*'].hcloud_server.server')
      append_unique "agent" "$target"
      ;;
    *)
      echo "ERROR: Target '$target' is not a kube-hetzner static control-plane or agent hcloud_server." >&2
      exit 1
      ;;
  esac
done

for node_req in "${NODES_EXPLICIT[@]+"${NODES_EXPLICIT[@]}"}"; do
  found=false
  for addr in "${ALL_AGENT_TARGETS[@]+"${ALL_AGENT_TARGETS[@]}"}"; do
    if [ "$(extract_server_field "$addr" "name" || true)" = "$node_req" ]; then
      append_unique "agent" "$addr"
      found=true
      break
    fi
  done
  if [ "$found" = "false" ]; then
    for addr in "${ALL_CP_TARGETS[@]+"${ALL_CP_TARGETS[@]}"}"; do
      if [ "$(extract_server_field "$addr" "name" || true)" = "$node_req" ]; then
        append_unique "control-plane" "$addr"
        found=true
        break
      fi
    done
  fi
  if [ "$found" = "false" ]; then
    echo "ERROR: Node '$node_req' did not match any static server in Terraform state." >&2
    exit 1
  fi
done

TOTAL_SELECTED=$(( ${#SELECTED_AGENTS[@]} + ${#SELECTED_CPS[@]} ))
if [ "$TOTAL_SELECTED" -eq 0 ]; then
  echo "ERROR: No static servers matched the requested selection." >&2
  exit 1
fi

echo "Serial Node Roll Plan (CLI=$IAC_CLI, dry_run=$DRY_RUN, replace=$FORCE_REPLACE, evict_longhorn=$EVICT_LONGHORN):"
echo "  Agents (${#SELECTED_AGENTS[@]}): ${SELECTED_AGENTS[*]:-<none>}"
echo "  Control planes (${#SELECTED_CPS[@]}): ${SELECTED_CPS[*]:-<none>}"

if [ "$DRY_RUN" = "true" ]; then
  echo ""
  echo "Dry-run mode: no changes applied. Planned sequence:"
  step=1
  for target in "${SELECTED_AGENTS[@]+"${SELECTED_AGENTS[@]}"}"; do
    node_name="$(extract_server_field "$target" "name" || echo "<unknown>")"
    replace_flag=""
    [ "$FORCE_REPLACE" = "true" ] && replace_flag=" -replace='$target'"
    echo "  ${step}. [agent] health-check -> cordon $node_name -> Longhorn eviction (if present) -> PDB-respecting drain -> $IAC_CLI apply${replace_flag} -target='$target' -> wait Ready -> re-enable scheduling / uncordon"
    step=$((step + 1))
  done
  for target in "${SELECTED_CPS[@]+"${SELECTED_CPS[@]}"}"; do
    node_name="$(extract_server_field "$target" "name" || echo "<unknown>")"
    replace_flag=""
    [ "$FORCE_REPLACE" = "true" ] && replace_flag=" -replace='$target'"
    echo "  ${step}. [control-plane] health-check -> cordon $node_name -> PDB-respecting drain -> $IAC_CLI apply${replace_flag} -target='$target' -> wait Ready -> uncordon"
    step=$((step + 1))
  done
  if [ "$AUTO_FINAL_APPLY" = "true" ]; then
    echo "  ${step}. Final untargeted '$IAC_CLI apply' to converge dependent resources."
  fi
  echo ""
  echo "Re-run with --execute (and --kubeconfig if needed) to run the serial roll."
  exit 0
fi

command -v kubectl >/dev/null 2>&1 || { echo "ERROR: kubectl is required for --execute." >&2; exit 1; }

wait_cluster_healthy() {
  local expected_node="${1:-}"
  echo "Checking Kubernetes API and node readiness..."
  local deadline=$((SECONDS + VERIFY_WAIT))
  while [ "$SECONDS" -lt "$deadline" ]; do
    if [ "$("${KCTL[@]}" get --raw=/readyz 2>/dev/null || true)" = "ok" ]; then
      local not_ready
      not_ready="$("${KCTL[@]}" get nodes --no-headers 2>/dev/null | awk '$2 !~ /^Ready/ {print $1}' || true)"
      if [ -z "$not_ready" ]; then
        if [ -z "$expected_node" ] || "${KCTL[@]}" get node "$expected_node" >/dev/null 2>&1; then
          return 0
        fi
        echo "  Waiting for node $expected_node to register..."
      else
        echo "  Waiting for nodes to become Ready: $not_ready"
      fi
    else
      echo "  Waiting for Kubernetes API /readyz..."
    fi
    sleep 5
  done
  echo "ERROR: Cluster did not become healthy within ${VERIFY_WAIT}s." >&2
  return 1
}

evict_longhorn_node() {
  local node_name="$1"
  if [ "$EVICT_LONGHORN" != "true" ]; then
    return 0
  fi
  if ! "${KCTL[@]}" -n "$LONGHORN_NS" get nodes.longhorn.io "$node_name" >/dev/null 2>&1; then
    return 0
  fi

  echo "Disabling Longhorn scheduling and evicting replicas from $node_name (namespace=$LONGHORN_NS)..."
  "${KCTL[@]}" -n "$LONGHORN_NS" patch nodes.longhorn.io "$node_name" --type=merge \
    -p '{"spec":{"allowScheduling":false,"evictionRequested":true}}'

  local deadline=$((SECONDS + DRAIN_TIMEOUT))
  while true; do
    local raw replicas rem_count
    if ! raw="$("${KCTL[@]}" -n "$LONGHORN_NS" get replicas.longhorn.io -o custom-columns=NAME:.metadata.name,NODE:.spec.nodeID --no-headers 2>&1)"; then
      if [ "$SECONDS" -ge "$deadline" ]; then
        echo "ERROR: Timed out querying Longhorn replicas for $node_name: $raw" >&2
        return 1
      fi
      sleep 5
      continue
    fi
    replicas="$(printf '%s\n' "$raw" | awk -v node="$node_name" '$2 == node {print $1}')"
    if [ -z "$replicas" ]; then
      echo "  All Longhorn replicas evicted from $node_name."
      return 0
    fi
    if [ "$SECONDS" -ge "$deadline" ]; then
      echo "ERROR: Timed out after ${DRAIN_TIMEOUT}s waiting for Longhorn replicas to evict from $node_name:" >&2
      printf '%s\n' "$replicas" >&2
      return 1
    fi
    rem_count="$(printf '%s\n' "$replicas" | wc -l | tr -d ' ')"
    echo "  Waiting for $rem_count Longhorn replica(s) on $node_name to evict..."
    sleep 5
  done
}

roll_single_node() {
  local role="$1"
  local target="$2"
  local node_name post_name
  node_name="$(extract_server_field "$target" "name")"
  [ -n "$node_name" ] || { echo "ERROR: Could not read node name for $target." >&2; return 1; }

  if [ "$role" = "control-plane" ] && [ "$FORCE_REPLACE" = "true" ] && [ "${#ALL_CP_TARGETS[@]}" -le 1 ]; then
    echo "ERROR: Refusing to --replace the sole control-plane server ($node_name); replacing it would destroy etcd state." >&2
    return 1
  fi

  echo ""
  echo "=== Rolling $role node: $node_name [$target] ==="
  wait_cluster_healthy "$node_name"

  echo "Cordoning $node_name..."
  "${KCTL[@]}" cordon "$node_name"

  if [ "$role" = "agent" ]; then
    evict_longhorn_node "$node_name"
  fi

  echo "Draining $node_name (timeout=${DRAIN_TIMEOUT}s, respecting PodDisruptionBudgets)..."
  "${KCTL[@]}" drain "$node_name" \
    --ignore-daemonsets \
    --delete-emptydir-data \
    --timeout="${DRAIN_TIMEOUT}s"

  local apply_args=(apply -auto-approve -input=false)
  if [ "$FORCE_REPLACE" = "true" ]; then
    echo "Deleting stale Kubernetes node object $node_name prior to replacement..."
    "${KCTL[@]}" delete node "$node_name" --ignore-not-found=true
    apply_args+=("-replace=$target")
    apply_args+=("-target=$target")

    # Include per-node bootstrap/reattachment resources so the replacement node
    # finishes joining Kubernetes before wait_cluster_healthy checks it.
    local mod_prefix="" node_key="" cand
    if [ "$role" = "agent" ]; then
      mod_prefix="${target%%module.agents\[*}"
      node_key="${target#*module.agents\[}"
      node_key="${node_key%%\].hcloud_server.server}"
      for cand in \
        "${mod_prefix}terraform_data.tailscale_agents[${node_key}]" \
        "${mod_prefix}terraform_data.agent_config[${node_key}]" \
        "${mod_prefix}terraform_data.agents[${node_key}]" \
        "${mod_prefix}hcloud_volume.longhorn_volume[${node_key}]" \
        "${mod_prefix}terraform_data.configure_longhorn_volume[${node_key}]" \
        "${mod_prefix}terraform_data.agent_os_update_services[${node_key}]"; do
        if printf '%s\n' "$STATE_LIST" | grep -Fxq "$cand"; then
          apply_args+=("-target=$cand")
        fi
      done
    else
      mod_prefix="${target%%module.control_planes\[*}"
      node_key="${target#*module.control_planes\[}"
      node_key="${node_key%%\].hcloud_server.server}"
      for cand in \
        "${mod_prefix}terraform_data.tailscale_control_planes[${node_key}]" \
        "${mod_prefix}terraform_data.control_plane_config[${node_key}]" \
        "${mod_prefix}terraform_data.control_plane_config_rke2[${node_key}]" \
        "${mod_prefix}terraform_data.control_planes[${node_key}]" \
        "${mod_prefix}terraform_data.control_planes_rke2[${node_key}]" \
        "${mod_prefix}terraform_data.control_plane_os_update_services[${node_key}]"; do
        if printf '%s\n' "$STATE_LIST" | grep -Fxq "$cand"; then
          apply_args+=("-target=$cand")
        fi
      done
    fi
  else
    apply_args+=("-target=$target")
  fi

  echo "Running: $IAC_CLI ${apply_args[*]}"
  "$IAC_CLI" "${apply_args[@]}"

  post_name="$(extract_server_field "$target" "name" || echo "$node_name")"
  wait_cluster_healthy "$post_name"

  if [ "$post_name" = "$node_name" ] && [ "$FORCE_REPLACE" != "true" ]; then
    echo "Uncordoning $post_name..."
    "${KCTL[@]}" uncordon "$post_name"
    if [ "$role" = "agent" ] && [ "$EVICT_LONGHORN" = "true" ] && \
       "${KCTL[@]}" -n "$LONGHORN_NS" get nodes.longhorn.io "$post_name" >/dev/null 2>&1; then
      echo "Re-enabling Longhorn scheduling on $post_name..."
      "${KCTL[@]}" -n "$LONGHORN_NS" patch nodes.longhorn.io "$post_name" --type=merge \
        -p '{"spec":{"allowScheduling":true,"evictionRequested":false}}'
    fi
  fi

  echo "=== Completed $role node: $post_name ==="
}

for target in "${SELECTED_AGENTS[@]+"${SELECTED_AGENTS[@]}"}"; do
  roll_single_node "agent" "$target"
done

for target in "${SELECTED_CPS[@]+"${SELECTED_CPS[@]}"}"; do
  roll_single_node "control-plane" "$target"
done

if [ "$AUTO_FINAL_APPLY" = "true" ]; then
  echo ""
  echo "=== Running final untargeted $IAC_CLI apply ==="
  "$IAC_CLI" apply -auto-approve -input=false
  wait_cluster_healthy
else
  echo ""
  echo "Serial node roll completed! Run a final '$IAC_CLI apply' if dependent resources also need convergence."
fi
