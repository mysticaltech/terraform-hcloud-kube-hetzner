#!/usr/bin/env python3
"""Hermetic render assertions for kube-hetzner's high-risk templates."""

from __future__ import annotations

import base64
import copy
import gzip
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path
from typing import Any


REPO_ROOT = Path(__file__).resolve().parents[1]
LOCALS_TF = REPO_ROOT / "locals.tf"
AGENTS_TF = REPO_ROOT / "agents.tf"
VARIABLES_TF = REPO_ROOT / "variables.tf"
VALIDATION_CONTRACT_TF = REPO_ROOT / "validation-contract.tf"
HOST_VARIABLES_TF = REPO_ROOT / "modules/host/variables.tf"
ANSI_RE = re.compile(r"\x1b\[[0-9;]*m")
RENDER_SSH_AUTHORIZED_KEY = (
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIKubeHetznerRenderHarness render-comment"
)

HELM_VALUE_LOCALS = [
    "cilium_values_default",
    "longhorn_values_default",
    "csi_driver_smb_values_default",
    "hetzner_csi_values_default",
    "nginx_values_default",
    "hetzner_ccm_values_default",
    "haproxy_values_default",
    "traefik_values_default",
    "rancher_values_default",
    "cert_manager_values_default",
]

INGRESS_ASSERTIONS = {
    "nginx_values_default": ("controller", "service", "annotations"),
    "haproxy_values_default": ("controller", "service", "annotations"),
    "traefik_values_default": ("service", "annotations"),
}

LB_ANNOTATION_KEYS = (
    "load-balancer.hetzner.cloud/name",
    "load-balancer.hetzner.cloud/id",
)
ADDON_DEFAULT_VERSION_RE = re.compile(r'^\s*([a-z0-9_]+)\s*=\s*"([^"]+)"\s*$')
CONCRETE_ADDON_VERSION_RE = re.compile(r"^v?[0-9]+(?:\.[0-9]+){1,3}(?:[-+][0-9A-Za-z.-]+)?$")
FLOATING_ADDON_VERSION_SENTINELS = {"", "*", "latest"}


class HarnessFailure(Exception):
    """Raised when a render check fails."""


def strip_ansi(value: str) -> str:
    return ANSI_RE.sub("", value)


def hcl_json(value: Any) -> str:
    return (
        json.dumps(value, indent=2, sort_keys=True)
        .replace("${", "$${")
        .replace("%{", "%%{")
    )


def hcl_value(value: Any) -> str:
    return (
        json.dumps(value, separators=(",", ":"), sort_keys=True)
        .replace("${", "$${")
        .replace("%{", "%%{")
    )


def hcl_string(value: Path | str) -> str:
    return json.dumps(str(value))


def print_pass(name: str, detail: str) -> None:
    print(f"PASS {name}: {detail}")


def print_skip(name: str, detail: str) -> None:
    print(f"SKIP {name}: {detail}")


def fail(name: str, detail: str) -> None:
    raise HarnessFailure(f"FAIL {name}: {detail}")


def extract_heredoc(local_name: str) -> str:
    """Extract one explicitly named heredoc body from locals.tf.

    This intentionally does not attempt general HCL parsing. The harness owns a
    small allowlist of high-risk locals and follows only their heredoc markers.
    """

    lines = LOCALS_TF.read_text(encoding="utf-8").splitlines(keepends=True)
    for index, line in enumerate(lines):
        stripped = line.strip()
        if not (stripped.startswith(f"{local_name} ") and "<<" in stripped):
            continue

        marker = stripped.split("<<", 1)[1].strip()
        if marker.startswith("-"):
            marker = marker[1:].strip()
        if not marker:
            fail(local_name, "heredoc marker is empty")

        body: list[str] = []
        for candidate in lines[index + 1 :]:
            if candidate.strip() == marker:
                return "".join(body)
            body.append(candidate)
        fail(local_name, f"unterminated heredoc marker {marker!r}")

    fail(local_name, "named heredoc not found")


def discover_local_scripts() -> dict[str, str]:
    scripts: dict[str, str] = {}
    lines = LOCALS_TF.read_text(encoding="utf-8").splitlines()
    for line in lines:
        stripped = line.strip()
        if "_script" not in stripped or "<<" not in stripped or "=" not in stripped:
            continue
        name = stripped.split("=", 1)[0].strip()
        if name.endswith("script"):
            scripts[name] = extract_heredoc(name)
    return scripts


def extract_addon_default_versions() -> dict[str, str]:
    versions: dict[str, str] = {}
    lines = LOCALS_TF.read_text(encoding="utf-8").splitlines()
    in_block = False
    found_block = False
    for line in lines:
        stripped = line.strip()
        if not in_block:
            if stripped == "addon_default_versions = {":
                in_block = True
                found_block = True
            continue

        if stripped == "}":
            in_block = False
            break
        if stripped == "" or stripped.startswith("#"):
            continue

        match = ADDON_DEFAULT_VERSION_RE.match(line)
        if match is None:
            fail("addon_default_versions", f"unparseable matrix entry: {stripped}")
        key, value = match.groups()
        if key in versions:
            fail("addon_default_versions", f"duplicate matrix key: {key}")
        versions[key] = value

    if not found_block:
        fail("addon_default_versions", "matrix local was not found")
    if in_block:
        fail("addon_default_versions", "matrix local is unterminated")
    if not versions:
        fail("addon_default_versions", "matrix local has no entries")
    return versions


def assert_addon_default_versions() -> None:
    versions = extract_addon_default_versions()
    invalid = [
        f"{name}={version!r}"
        for name, version in sorted(versions.items())
        if version.lower() in FLOATING_ADDON_VERSION_SENTINELS
        or CONCRETE_ADDON_VERSION_RE.fullmatch(version) is None
    ]
    if invalid:
        fail("addon_default_versions", f"non-concrete defaults: {', '.join(invalid)}")
    print_pass("addon_default_versions", f"{len(versions)} concrete addon defaults are pinned")


def normalize_hcl(source: str) -> str:
    """Normalize formatting for narrow source-level contract assertions."""

    return re.sub(r"\s+", "", source)


def assert_agent_floating_ip_config_contract() -> None:
    """Keep server-only Flannel flags out of generated agent config."""

    agents_source = AGENTS_TF.read_text(encoding="utf-8")
    k3s_start = agents_source.find("k3s-agent-config =")
    rke2_start = agents_source.find("rke2-agent-config =", k3s_start)
    if k3s_start == -1 or rke2_start == -1:
        fail("agent floating IP config", "could not isolate the K3s agent config local")

    k3s_source = normalize_hcl(agents_source[k3s_start:rke2_start])
    if "flannel-external-ip" in k3s_source:
        fail(
            "agent floating IP config",
            "K3s agents must not receive the server-only flannel-external-ip flag",
        )
    if "node-external-ip=local.agent_external_ip_by_node[k]" not in k3s_source:
        fail(
            "agent floating IP config",
            "floating-IP agents must retain their node-external-ip setting",
        )

    locals_source = normalize_hcl(LOCALS_TF.read_text(encoding="utf-8"))
    for fragment in (
        "agent)SERVICE_NAME=k3s-agent;;",
        "agent)SERVICE_NAME=rke2-agent;;",
        'systemctlcat"$SERVICE_NAME">/dev/null2>&1',
    ):
        if fragment not in locals_source:
            fail("agent floating IP config", f"role-aware service recovery is missing {fragment!r}")

    print_pass(
        "agent floating IP config",
        "retains node-external-ip without the server-only Flannel flag",
    )


def assert_agent_private_ipv4_contract(scratch: "TerraformScratch") -> None:
    """Protect v2 identity, external-network opt-out, and shared uniqueness."""

    agents_source = normalize_hcl(AGENTS_TF.read_text(encoding="utf-8"))
    locals_source = normalize_hcl(LOCALS_TF.read_text(encoding="utf-8"))
    required_agent_fragments = (
        "private_ipv4=each.value.network_id==0?cidrhost(",
        "hcloud_network_subnet.agent[local.use_per_nodepool_subnets?"
        "[fori,vinvar.agent_nodepools:iifv.name==each.value.nodepool_name][0]:0].ip_range",
        "(local.use_per_nodepool_subnets?each.value.index:"
        "local.shared_agent_private_ipv4_index_by_node[each.key])+"
        "(local.network_size>=16?101:floor(pow(local.subnet_size,2)*0.4))",
        "):null",
    )
    missing_agent = [fragment for fragment in required_agent_fragments if fragment not in agents_source]
    if missing_agent:
        fail("agent private IPv4 source contract", f"missing fragments: {missing_agent!r}")

    required_local_fragments = (
        "agent_node_keys_in_pool_order=flatten([",
        "forpool_index,nodepool_objinvar.agent_nodepools:concat(",
        "fornode_indexinrange(coalesce(nodepool_obj.count,0)):",
        "fornode_indexinrange(max(concat([0],[forkinkeys(coalesce(nodepool_obj.nodes,{})):floor(tonumber(k))])...)+1):[",
        "fornode_keyinkeys(coalesce(nodepool_obj.nodes,{})):",
        "iffloor(tonumber(node_key))==node_index",
        "primary_agent_node_keys_in_pool_order=[",
        "iflocal.agent_nodes[node_key].network_id==0",
        "shared_agent_private_ipv4_index_by_node={forindex,node_keyinlocal.primary_agent_node_keys_in_pool_order:node_key=>index}",
    )
    missing_locals = [fragment for fragment in required_local_fragments if fragment not in locals_source]
    if missing_locals:
        fail("agent private IPv4 source contract", f"missing local fragments: {missing_locals!r}")

    # Exercise the same pool-major/count-or-numeric-map ordering shape as the
    # production local. Lexical map order would place "10" before "2", and an
    # external-network node must not consume a shared-primary address.
    pools = [
        {"name": "pool-a", "count": 2, "network_id": 0, "nodes": {}},
        {
            "name": "pool-b",
            "count": 0,
            "network_id": 0,
            "nodes": {
                "10": {"network_id": 0},
                "2": {"network_id": 0},
                "1.5": {"network_id": 0},
                "3": {"network_id": 123},
            },
        },
    ]
    ordered_nodes_expression = (
        f"flatten([for pool_index, pool in {hcl_value(pools)} : concat("
        "[for node_index in range(pool.count) : { key = format(\"%s-%s-%s\", pool_index, node_index, pool.name), network_id = pool.network_id }],"
        "flatten([for node_index in range(max(concat([0], [for k in keys(pool.nodes) : floor(tonumber(k))])...) + 1) : [for node_key in keys(pool.nodes) : "
        "{ key = format(\"%s-%s-%s\", pool_index, node_key, pool.name), network_id = pool.nodes[node_key].network_id } "
        "if floor(tonumber(node_key)) == node_index]])"
        ")] )"
    )
    encoded_primary_nodes = scratch.console(
        f"jsonencode([for node in {ordered_nodes_expression} : node if node.network_id == 0])"
    )
    primary_nodes = json.loads(json.loads(encoded_primary_nodes))
    primary_keys = [node["key"] for node in primary_nodes]
    expected_primary_keys = ["0-0-pool-a", "0-1-pool-a", "1-1.5-pool-b", "1-2-pool-b", "1-10-pool-b"]
    if primary_keys != expected_primary_keys:
        fail("agent shared private IPv4", f"unexpected primary-node order: {primary_keys!r}")

    shared_indexes = {node_key: index for index, node_key in enumerate(primary_keys)}
    if shared_indexes != {
        "0-0-pool-a": 0,
        "0-1-pool-a": 1,
        "1-1.5-pool-b": 2,
        "1-2-pool-b": 3,
        "1-10-pool-b": 4,
    }:
        fail("agent shared private IPv4", f"unexpected global indexes: {shared_indexes!r}")

    encoded_shared_ips = scratch.console(
        'jsonencode([for index in range(5) : cidrhost("10.0.0.0/16", index + 101)])'
    )
    shared_ips = json.loads(json.loads(encoded_shared_ips))
    if shared_ips != ["10.0.0.101", "10.0.0.102", "10.0.0.103", "10.0.0.104", "10.0.0.105"]:
        fail("agent shared private IPv4", f"unexpected shared addresses: {shared_ips!r}")
    if len(shared_ips) != len(set(shared_ips)):
        fail("agent shared private IPv4", f"duplicate shared addresses: {shared_ips!r}")

    # v2.21.0 used the node's pool-local index plus the same host offset in
    # that pool's subnet. These representative pools protect that no-op math.
    encoded_per_pool_ips = scratch.console(
        'jsonencode([cidrhost("10.0.0.0/16", 0 + 101), '
        'cidrhost("10.1.0.0/16", 0 + 101), cidrhost("10.1.0.0/16", 7 + 101)])'
    )
    per_pool_ips = json.loads(json.loads(encoded_per_pool_ips))
    if per_pool_ips != ["10.0.0.101", "10.1.0.101", "10.1.0.108"]:
        fail("agent v2 private IPv4 identity", f"unexpected per-pool addresses: {per_pool_ips!r}")

    print_pass(
        "agent private IPv4 contract",
        "v2 per-pool offsets are preserved; shared primary-agent offsets are unique across pools; external agents remain unpinned",
    )


def assert_agent_extra_firewall_ids_contract(scratch: "TerraformScratch") -> None:
    """Keep scoped agent firewalls under the owning hcloud_server resource."""

    variables_source = normalize_hcl(VARIABLES_TF.read_text(encoding="utf-8"))
    validation_contract_source = normalize_hcl(VALIDATION_CONTRACT_TF.read_text(encoding="utf-8"))
    locals_source = normalize_hcl(LOCALS_TF.read_text(encoding="utf-8"))
    agents_source = normalize_hcl(AGENTS_TF.read_text(encoding="utf-8"))
    host_source = normalize_hcl((REPO_ROOT / "modules/host/main.tf").read_text(encoding="utf-8"))

    if variables_source.count("extra_firewall_ids=optional(list(number),[])") < 2:
        fail(
            "agent extra firewall IDs",
            "nodepool and map-backed node schemas must both expose extra_firewall_ids",
        )

    required_local_fragments = (
        "extra_firewall_ids:nodepool_obj.extra_firewall_ids",
        "extra_firewall_ids:distinct(concat(nodepool_obj.extra_firewall_ids,coalesce(node_obj.extra_firewall_ids,[])))",
    )
    missing_locals = [fragment for fragment in required_local_fragments if fragment not in locals_source]
    if missing_locals:
        fail("agent extra firewall IDs", f"missing local merge fragments: {missing_locals!r}")

    required_agent_fragment = (
        "extra_firewall_ids=each.value.disable_ipv4&&each.value.disable_ipv6?[]:"
        "distinct(concat(var.extra_firewall_ids,each.value.extra_firewall_ids))"
    )
    if required_agent_fragment not in agents_source:
        fail("agent extra firewall IDs", "agent host module does not merge global and scoped IDs")

    required_validation_fragments = (
        "length(distinct(var.extra_firewall_ids))<=4",
        "(agent_node.disable_ipv4&&agent_node.disable_ipv6)||length(distinct(concat(var.extra_firewall_ids,agent_node.extra_firewall_ids)))<=4",
    )
    validation_sources = variables_source + validation_contract_source
    missing_validations = [fragment for fragment in required_validation_fragments if fragment not in validation_sources]
    if missing_validations:
        fail("agent extra firewall IDs", f"missing firewall limit validations: {missing_validations!r}")
    if "length(local.effective_firewall_ids)<=5" not in host_source:
        fail("agent extra firewall IDs", "host module does not defend the provider's five-firewall limit")

    cases = (
        ("count-backed", [101], [102, 103], [], True, [101, 102, 103, 900]),
        ("map-backed", [101], [102], [103, 104], True, [101, 102, 103, 104, 900]),
        ("duplicates", [101, 102], [102, 103], [101, 104], True, [101, 102, 103, 104, 900]),
        ("private-only", [101], [102], [103], False, []),
    )
    for name, global_ids, pool_ids, node_ids, public, expected in cases:
        expression = (
            "jsonencode(tolist("
            + (
                "setunion(toset([900]),toset(distinct(concat("
                f"{hcl_value(global_ids)},{hcl_value(pool_ids)},{hcl_value(node_ids)}))))"
                if public
                else "toset([])"
            )
            + "))"
        )
        actual = sorted(json.loads(json.loads(scratch.console(expression))))
        if actual != expected:
            fail("agent extra firewall IDs", f"{name} effective set was {actual!r}, expected {expected!r}")

    print_pass(
        "agent extra firewall IDs",
        "count and map nodepools merge scoped IDs into the owning hcloud_server",
    )


def assert_hcloud_ssh_key_selector_contract(scratch: "TerraformScratch") -> None:
    """Reject unsupported label-selected keys before node bootstrap."""

    source = VALIDATION_CONTRACT_TF.read_text(encoding="utf-8")
    normalized = normalize_hcl(source)
    required_fragments = (
        "alltrue([",
        "forkeyintry(data.hcloud_ssh_keys.keys_by_selector[0].ssh_keys,[]):",
        "trimspace(key.public_key)",
        "ssh_hcloud_key_labelselectedakeywithanunsupportedormalformedOpenSSHpublickey",
    )
    missing = [fragment for fragment in required_fragments if fragment not in normalized]
    if missing:
        fail("HCloud SSH key selector", f"missing fail-fast validation fragments: {missing!r}")

    patterns: list[str] = []
    for path in (VARIABLES_TF, VALIDATION_CONTRACT_TF, HOST_VARIABLES_TF):
        for literal in re.findall(r'"(?:\\.|[^"\\])*"', path.read_text(encoding="utf-8")):
            decoded = json.loads(literal)
            if decoded.startswith("^(ssh-(rsa|ed25519)"):
                patterns.append(decoded)
    if len(patterns) != 5 or len(set(patterns)) != 1:
        fail(
            "HCloud SSH key selector",
            f"expected five identical root/selector/host key patterns, got {len(patterns)} total and {len(set(patterns))} distinct",
        )
    pattern = patterns[0]

    valid_keys = (
        "ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABAQValid comment",
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIValid",
        "ecdsa-sha2-nistp256 AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIValid",
        "sk-ssh-ed25519@openssh.com AAAAGnNrLXNzaC1lZDI1NTE5QG9wZW5zc2guY29tValid",
    )
    invalid_keys = (
        "ssh-dss AAAAB3NzaC1kc3MAAACBAInvalid",
        "ssh-ed25519-cert-v01@openssh.com AAAAHHNzaC1lZDI1NTE5LWNlcnQtdjAxInvalid",
        "sk-ssh-ed25519@opensshXcom AAAAGnNrLXNzaC1lZDI1NTE5QG9wZW5zc2guY29tInvalid",
        "not-a-public-key",
        "ssh-ed25519 invalid-body!",
        "ssh-ed25519 AAAAValid\nsecond-line",
    )

    def evaluate(keys: tuple[str, ...]) -> list[bool]:
        encoded = scratch.console(
            f"jsonencode([for key in {hcl_value(keys)} : can(regex({hcl_value(pattern)}, trimspace(key)))])"
        )
        return json.loads(json.loads(encoded))

    valid_results = evaluate(valid_keys)
    invalid_results = evaluate(invalid_keys)
    if valid_results != [True] * len(valid_keys):
        fail("HCloud SSH key selector", f"supported key results were {valid_results!r}")
    if invalid_results != [False] * len(invalid_keys):
        fail("HCloud SSH key selector", f"unsupported key results were {invalid_results!r}")

    print_pass(
        "HCloud SSH key selector",
        "keeps all five HCL key patterns identical and validates selector-derived keys before bootstrap",
    )


def assert_calico_kustomization_contract() -> None:
    """Apply the Calico patch only to the upstream k3s manifest path."""

    locals_source = normalize_hcl(LOCALS_TF.read_text(encoding="utf-8"))
    variables_source = normalize_hcl(VARIABLES_TF.read_text(encoding="utf-8"))
    required = (
        'local.kubernetes_distribution=="k3s"&&var.cni_plugin=="calico"?[{path="calico.yaml"}]:[]',
        'desired_cni_values=var.cni_plugin=="cilium"?local.cilium_values:(local.kubernetes_distribution=="k3s"?local.calico_values:"")',
    )
    missing = [fragment for fragment in required if fragment not in locals_source]
    if missing:
        fail("Calico kustomization", f"missing k3s-only patch contract: {missing!r}")
    if "ThisinputisnotconsumedbyRKE2" not in variables_source:
        fail("Calico kustomization", "calico_values does not document its k3s-only contract")
    validation_scope = (
        'condition=var.kubernetes_distribution!="k3s"||var.cni_plugin!="calico"||'
        'var.calico_values==""||try('
    )
    if validation_scope not in variables_source:
        fail(
            "Calico kustomization",
            "calico_values shape validation must run only when K3s Calico consumes the input",
        )
    for fragment in (
        "yamldecode(var.calico_values).apiVersion",
        "yamldecode(var.calico_values).kind",
        "yamldecode(var.calico_values).metadata.name",
    ):
        if fragment not in (REPO_ROOT / "variables.tf").read_text(encoding="utf-8"):
            fail("Calico kustomization", f"calico_values is missing shape validation for {fragment}")
    init_source = (REPO_ROOT / "init.tf").read_text(encoding="utf-8")
    rke2_start = init_source.find('resource "terraform_data" "rke2_kustomization"')
    if rke2_start == -1:
        fail("Calico kustomization", "could not isolate the RKE2 kustomization resource")
    rke2_source = init_source[rke2_start:]
    if "local.calico_values" in rke2_source or "templates/calico.yaml.tpl" in rke2_source:
        fail("Calico kustomization", "RKE2 still consumes the K3s-only calico_values input")
    print_pass("Calico kustomization", "k3s applies calico.yaml while RKE2 keeps its bundled Calico path")


def assert_autoscaler_network_env_contract() -> None:
    """Unset static-node network variables must not abort autoscaler bootstrap."""

    source = LOCALS_TF.read_text(encoding="utf-8")
    for variable in ("KH_NETWORK_IPV4_CIDR", "KH_NETWORK_GW_IPV4"):
        if f'$${{{variable}:-}}' not in source:
            fail(
                "autoscaler network environment",
                f"{variable} is expanded unsafely under inherited set -u",
            )
    print_pass(
        "autoscaler network environment",
        "missing static-node network variables fall back safely under strict shell mode",
    )


def assert_autoscaler_user_data_limit_contract() -> None:
    """Keep autoscaler cloud-init within Hetzner's hard server user-data limit."""

    autoscaler_source = normalize_hcl(
        (REPO_ROOT / "autoscaler-agents.tf").read_text(encoding="utf-8")
    )
    template_source = (
        REPO_ROOT / "templates/autoscaler-cloudinit.yaml.tpl"
    ).read_text(encoding="utf-8")
    locals_source = LOCALS_TF.read_text(encoding="utf-8")

    required_guard_fragments = (
        "length(node_config.cloudInit)<=32768",
        "HetznerCloud's32KiBuser_datalimit",
    )
    missing_guard = [
        fragment for fragment in required_guard_fragments if fragment not in autoscaler_source
    ]
    if missing_guard:
        fail("autoscaler user-data limit", f"missing plan guard fragments: {missing_guard!r}")

    required_template_compression = (
        "base64gzip(k3s_config)",
        "base64gzip(install_k8s_agent_script)",
    )
    missing_template = [
        fragment for fragment in required_template_compression if fragment not in template_source
    ]
    if missing_template:
        fail("autoscaler user-data limit", f"missing template compression: {missing_template!r}")

    required_shared_compression = (
        'base64gzip(file("${path.module}/scripts/reconcile-authorized-keys.sh"))',
        'base64gzip(file("${path.module}/templates/kube-hetzner-selinux.te"))',
        'base64gzip(file("${path.module}/templates/k8s-custom-policies.te"))',
    )
    missing_shared = [
        fragment for fragment in required_shared_compression if fragment not in locals_source
    ]
    if missing_shared:
        fail("autoscaler user-data limit", f"missing shared payload compression: {missing_shared!r}")

    print_pass(
        "autoscaler user-data limit",
        "large autoscaler payloads are compressed and final cloudInit is guarded at 32 KiB",
    )


def assert_static_user_data_limit_contract() -> None:
    """Keep actionable size checks on every module-created HCloud server."""

    host_source = normalize_hcl((REPO_ROOT / "modules/host/main.tf").read_text(encoding="utf-8"))
    nat_source = normalize_hcl((REPO_ROOT / "nat-router.tf").read_text(encoding="utf-8"))
    required = (
        (
            "static node",
            "length(data.cloudinit_config.config.rendered)<=32768",
            host_source,
        ),
        (
            "NAT router",
            "length(data.cloudinit_config.nat_router_config[count.index].rendered)<=32768",
            nat_source,
        ),
    )
    missing = [name for name, fragment, source in required if fragment not in source]
    if missing:
        fail("static user-data limit", f"missing pre-server size guards for {missing!r}")

    print_pass(
        "static user-data limit",
        "static nodes and NAT routers reject oversized rendered cloud-init before the HCloud server API call",
    )


def assert_secrets_encryption_lifecycle_contract() -> None:
    """Keep encryption keys private and reject unsafe single-key rotation."""

    label = "Secrets encryption lifecycle"
    init_source = (REPO_ROOT / "init.tf").read_text(encoding="utf-8")
    control_plane_source = (REPO_ROOT / "control_planes.tf").read_text(encoding="utf-8")
    if "/tmp/encryption-config.yaml" in init_source + control_plane_source:
        fail(label, "encryption key material is still staged in shared /tmp")
    if (init_source + control_plane_source).count("local.secrets_encryption_staging_file") < 4:
        fail(label, "all k3s/RKE2 upload paths must use the root-only staging location")

    raw_script = extract_heredoc("secrets_encryption_install_script")
    temp_dir = Path(tempfile.mkdtemp(prefix="kh-encryption-lifecycle-"))
    try:
        stage = temp_dir / "stage.yaml"
        destination = temp_dir / "etc" / "encryption-config.yaml"
        script_template = raw_script.replace(
            "${local.secrets_encryption_staging_file}", str(stage)
        ).replace("${local.secrets_encryption_config_file}", str(destination))
        script_template = script_template.replace(
            "$${KH_ENCRYPTION_ROLE:-control-plane}", "${KH_ENCRYPTION_ROLE:-control-plane}"
        )
        script_template = script_template.replace(
            "/tmp/config.yaml", str(temp_dir / "config.yaml")
        ).replace(
            "/etc/rancher/k3s/config.yaml", str(temp_dir / "k3s-config.yaml")
        ).replace(
            "/etc/rancher/rke2/config.yaml", str(temp_dir / "rke2-config.yaml")
        )
        enabled_script = script_template.replace("${var.enable_secrets_encryption}", "true")
        disabled_script = script_template.replace("${var.enable_secrets_encryption}", "false")
        bash_syntax_check(label, enabled_script)
        bash_syntax_check(label, disabled_script)

        fake_bin = temp_dir / "bin"
        fake_bin.mkdir()
        restorecon = fake_bin / "restorecon"
        restorecon.write_text(
            "#!/bin/sh\n[ \"${KH_RESTORECON_FAIL:-0}\" = 1 ] && exit 1\nexit 0\n",
            encoding="utf-8",
        )
        restorecon.chmod(0o755)
        getenforce = fake_bin / "getenforce"
        getenforce.write_text(
            "#!/bin/sh\nprintf '%s\\n' \"${KH_SELINUX_MODE:-Disabled}\"\n",
            encoding="utf-8",
        )
        getenforce.chmod(0o755)
        install = fake_bin / "install"
        install.write_text(
            """#!/bin/sh
set -eu
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o|-g|-m) shift 2 ;;
    *) break ;;
  esac
done
/usr/bin/install -m 0600 "$1" "$2"
""",
            encoding="utf-8",
        )
        install.chmod(0o755)
        chown = fake_bin / "chown"
        chown.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
        chown.chmod(0o755)
        env = os.environ.copy()
        env["PATH"] = f"{fake_bin}{os.pathsep}{env['PATH']}"

        def run_script(
            *,
            encryption_requested: bool = True,
            role: str = "control-plane",
            restorecon_fails: bool = False,
            selinux_mode: str = "Disabled",
        ) -> subprocess.CompletedProcess[str]:
            run_env = env.copy()
            run_env["KH_ENCRYPTION_ROLE"] = role
            run_env["KH_RESTORECON_FAIL"] = "1" if restorecon_fails else "0"
            run_env["KH_SELINUX_MODE"] = selinux_mode
            return subprocess.run(
                ["bash"],
                input=enabled_script if encryption_requested else disabled_script,
                text=True,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                env=run_env,
            )

        agent = run_script(role="agent")
        if agent.returncode != 0 or destination.exists():
            fail(label, f"fresh encrypted agent guard failed: {agent.stderr}")

        stage.write_text("key: must-not-reach-agent\n", encoding="utf-8")
        agent_with_key = run_script(role="agent")
        if agent_with_key.returncode == 0 or stage.exists() or destination.exists():
            fail(label, "agent accepted staged encryption key material")

        stage.write_text("key: first\n", encoding="utf-8")
        created = run_script()
        if created.returncode != 0 or destination.read_text(encoding="utf-8") != "key: first\n":
            fail(label, f"fresh key installation failed: {created.stderr}")
        if stage.exists() or (destination.stat().st_mode & 0o777) != 0o600:
            fail(label, "fresh installation left staging material or incorrect permissions")

        stage.write_text("key: first\n", encoding="utf-8")
        same = run_script()
        if same.returncode != 0 or stage.exists():
            fail(label, f"idempotent key repair failed: {same.stderr}")

        (temp_dir / "config.yaml").write_text(
            f"kube-apiserver-arg:\n- encryption-provider-config={destination}\n",
            encoding="utf-8",
        )
        repeated = run_script()
        if repeated.returncode != 0 or destination.read_text(encoding="utf-8") != "key: first\n":
            fail(label, f"enabled install without repeated staging failed: {repeated.stderr}")

        stage.write_text("key: rotated\n", encoding="utf-8")
        rotated = run_script()
        if rotated.returncode == 0 or destination.read_text(encoding="utf-8") != "key: first\n" or stage.exists():
            fail(label, "unsafe single-key rotation was not rejected without modifying the installed key")

        (temp_dir / "k3s-config.yaml").write_text(
            f"kube-apiserver-arg:\n- encryption-provider-config={destination}\n",
            encoding="utf-8",
        )
        (temp_dir / "config.yaml").write_text("token: cluster-token\n", encoding="utf-8")
        stage.write_text("", encoding="utf-8")
        disabled = run_script(encryption_requested=False)
        if disabled.returncode == 0 or destination.read_text(encoding="utf-8") != "key: first\n" or stage.exists():
            fail(label, "the old installed config masked an unsafe in-place encryption disablement")

        destination.unlink()
        (temp_dir / "config.yaml").write_text(
            f"kube-apiserver-arg:\n- encryption-provider-config={destination}\n",
            encoding="utf-8",
        )
        missing = run_script()
        if missing.returncode == 0:
            fail(label, "an enabled configuration accepted a missing installed and staged key")

        (temp_dir / "config.yaml").write_text("token: cluster-token\n", encoding="utf-8")
        stage.write_text("key: relabel-disabled\n", encoding="utf-8")
        relabel_disabled = run_script(restorecon_fails=True, selinux_mode="Disabled")
        if relabel_disabled.returncode != 0 or not destination.exists():
            fail(label, f"disabled SELinux did not tolerate restorecon failure: {relabel_disabled.stderr}")

        destination.unlink()
        stage.write_text("key: relabel-enforcing\n", encoding="utf-8")
        relabel_enforcing = run_script(restorecon_fails=True, selinux_mode="Enforcing")
        if relabel_enforcing.returncode == 0 or destination.exists() or stage.exists():
            fail(label, "active SELinux accepted a failed encryption-config relabel")

        agents_source = normalize_hcl(AGENTS_TF.read_text(encoding="utf-8"))
        locals_source = normalize_hcl(LOCALS_TF.read_text(encoding="utf-8"))
        if 'inline=["exportKH_ENCRYPTION_ROLE=agent",local.k8s_config_update_script]' not in agents_source:
            fail(label, "static agent config updates do not declare the agent encryption role")
        if locals_source.count('["exportKH_ENCRYPTION_ROLE=agent"],') < 2:
            fail(label, "both k3s and RKE2 agent install paths must declare the agent encryption role")
        if locals_source.count('"set+u"') < 2:
            fail(label, "the encryption guard leaks nounset into user pre/post-install hooks")
    finally:
        shutil.rmtree(temp_dir, ignore_errors=True)

    print_pass(
        label,
        "uses explicit node roles, root-only staging, mode 0600, relabeling, cleanup, and fail-safe rotation guards",
    )


def assert_config_update_bootstrap_contract(scratch: TerraformScratch) -> None:
    """Allow config staging before install without hiding broken installations."""

    label = "Kubernetes config bootstrap ordering"
    cases = (
        (
            "k3s_config_update_script",
            "! command -v k3s",
            "[ ! -x /usr/local/bin/k3s ]",
            "Staged k3s configuration for initial installation",
            "k3s is installed, but the expected $SERVICE_NAME unit is unavailable",
        ),
        (
            "rke2_config_update_script",
            "! command -v rke2",
            "[ ! -x /usr/local/bin/rke2 ]",
            "Staged RKE2 configuration for initial installation",
            "RKE2 is installed, but the expected $SERVICE_NAME unit is unavailable",
        ),
    )
    for heredoc, command_check, binary_check, staged_message, failure_message in cases:
        script = extract_heredoc(heredoc)
        for fragment in (command_check, binary_check, staged_message, failure_message):
            if fragment not in script:
                fail(label, f"{heredoc} is missing {fragment!r}")
        if script.index(staged_message) > script.index(failure_message):
            fail(label, f"{heredoc} does not check the fresh-install path before failing")

    temp_dir = Path(tempfile.mkdtemp(prefix="kh-config-role-"))
    try:
        fake_bin = temp_dir / "bin"
        fake_bin.mkdir()
        systemctl_log = temp_dir / "systemctl.log"
        (fake_bin / "systemctl").write_text(
            """#!/bin/sh
set -eu
case "$1" in
  is-active) exit 1 ;;
  cat) exit 0 ;;
  reset-failed|restart) printf '%s %s\n' "$1" "$2" >> "$KH_SYSTEMCTL_LOG" ;;
esac
""",
            encoding="utf-8",
        )
        (fake_bin / "systemctl").chmod(0o755)
        (fake_bin / "install").write_text(
            """#!/bin/sh
set -eu
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o|-g|-m) shift 2 ;;
    *) break ;;
  esac
done
/usr/bin/install -m 0600 "$1" "$2"
""",
            encoding="utf-8",
        )
        (fake_bin / "install").chmod(0o755)

        for heredoc, distribution, expected_services in (
            ("k3s_config_update_script", "k3s", {"agent": "k3s-agent", "control-plane": "k3s"}),
            (
                "rke2_config_update_script",
                "rke2",
                {"agent": "rke2-agent", "control-plane": "rke2-server"},
            ),
        ):
            rendered = scratch.render_string(scratch.write_template(heredoc, extract_heredoc(heredoc)))
            source = temp_dir / f"{distribution}-source.yaml"
            destination = temp_dir / f"{distribution}-config.yaml"
            encryption_stage = temp_dir / f"{distribution}-encryption-stage.yaml"
            encryption_dest = temp_dir / f"{distribution}-encryption.yaml"
            rendered = (
                rendered.replace("/tmp/config.yaml", str(source))
                .replace(f"/etc/rancher/{distribution}/config.yaml", str(destination))
                .replace(
                    f"mkdir -p /etc/rancher/{distribution}",
                    f"mkdir -p {temp_dir / distribution}",
                )
                .replace("/tmp/kh-render-harness-encryption-stage.yaml", str(encryption_stage))
                .replace("/tmp/kh-render-harness-encryption.yaml", str(encryption_dest))
            )
            bash_syntax_check(f"{heredoc} role selection", rendered)
            for role, expected_service in expected_services.items():
                source.write_text("node-label:\n- changed=true\n", encoding="utf-8")
                destination.write_text("node-label:\n- changed=false\n", encoding="utf-8")
                systemctl_log.unlink(missing_ok=True)
                encryption_stage.unlink(missing_ok=True)
                encryption_dest.unlink(missing_ok=True)
                env = os.environ.copy()
                env["PATH"] = f"{fake_bin}{os.pathsep}{env['PATH']}"
                env["KH_ENCRYPTION_ROLE"] = role
                env["KH_SYSTEMCTL_LOG"] = str(systemctl_log)
                result = subprocess.run(
                    ["bash"],
                    input=rendered,
                    text=True,
                    stdout=subprocess.PIPE,
                    stderr=subprocess.PIPE,
                    env=env,
                )
                restarted = systemctl_log.read_text(encoding="utf-8").splitlines() if systemctl_log.exists() else []
                expected_systemctl = [
                    f"reset-failed {expected_service}",
                    f"restart {expected_service}",
                ]
                if result.returncode != 0 or restarted != expected_systemctl:
                    fail(
                        label,
                        f"{heredoc} role={role} systemctl calls {restarted!r}, expected {expected_systemctl!r}: {result.stderr}",
                    )
    finally:
        shutil.rmtree(temp_dir, ignore_errors=True)

    print_pass(
        label,
        "K3s and RKE2 stage fresh-node config before install but reject missing units after installation",
    )


def assert_kured_sentinel_host_path_contract(scratch: TerraformScratch) -> None:
    """Config updates must touch the host path that the kured pod mounts at /sentinel."""

    label = "Kured sentinel host path"
    locals_source = LOCALS_TF.read_text(encoding="utf-8")
    if locals_source.count('SENTINEL="${local.kured_reboot_sentinel_host}"') != 2:
        fail(label, "k3s and RKE2 config update scripts must both use the host sentinel path")
    match = re.search(r"^\s*kured_reboot_sentinel_host\s*=\s*(.+)$", locals_source, re.MULTILINE)
    if not match:
        fail(label, "kured_reboot_sentinel_host local not found")
    cases = (
        ("/sentinel/reboot-required", "/var/run/reboot-required"),
        ("/sentinel/custom/reboot", "/var/run/custom/reboot"),
        ("/run/custom-reboot-required", "/run/custom-reboot-required"),
    )
    for sentinel, expected in cases:
        expression = match.group(1).replace("local.kured_reboot_sentinel", hcl_string(sentinel))
        actual = json.loads(json.loads(scratch.console(f"jsonencode({expression})")))
        if actual != expected:
            fail(label, f"{sentinel!r} mapped to {actual!r}, expected {expected!r}")

    print_pass(label, "pod sentinel paths under /sentinel map to the host /var/run mount")


def assert_upgrade_window_contract(scratch: TerraformScratch) -> None:
    """system-upgrade-controller never opens a window that lacks days, startTime or endTime."""

    label = "upgrade window"
    every_day = ["monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday"]
    full = {"days": ["monday"], "startTime": "22:00", "endTime": "23:00", "timeZone": "UTC"}
    windows = (
        full,
        {**full, "days": []},
        {**full, "startTime": "", "endTime": ""},
        {**full, "days": [], "endTime": ""},
        {**full, "days": [], "startTime": ""},
        {**full, "startTime": "", "timeZone": ""},
    )
    for template_name in ("plans.yaml.tpl", "plans_rke2.yaml.tpl"):
        template = hcl_string(REPO_ROOT / "templates" / template_name)
        null_vars = hcl_value(
            {"channel": "stable", "version": "", "disable_eviction": False, "drain": True, "upgrade_window": None}
        )
        null_manifest = json.loads(json.loads(scratch.console(f"jsonencode(templatefile({template}, {null_vars}))")))
        for document in split_yaml_documents(null_manifest):
            if "window" in scratch.decode_yaml_string(document)["spec"]:
                fail(label, f"{template_name} unexpectedly rendered spec.window when upgrade_window is null")
        for window in windows:
            template_vars = hcl_value(
                {"channel": "stable", "version": "", "disable_eviction": False, "drain": True, "upgrade_window": window}
            )
            manifest = json.loads(json.loads(scratch.console(f"jsonencode(templatefile({template}, {template_vars}))")))
            expected = {
                "days": window["days"] or every_day,
                "startTime": window["startTime"] or "00:00",
                "endTime": window["endTime"] or "23:59:59",
            }
            if window["timeZone"]:
                expected["timeZone"] = window["timeZone"]
            for document in split_yaml_documents(manifest):
                actual = scratch.decode_yaml_string(document)["spec"].get("window")
                if actual != expected:
                    fail(label, f"{template_name} rendered {actual!r} for {window!r}, expected {expected!r}")

    print_pass(label, "k3s and RKE2 plans always render days, startTime and endTime")


def assert_tailscale_single_network_ccm_contract(scratch: TerraformScratch) -> None:
    """Single-network Tailscale clusters must keep CCM networking and private LB targets enabled."""

    label = "Tailscale single-network CCM/LB contract"
    locals_source = LOCALS_TF.read_text(encoding="utf-8")
    init_source = (REPO_ROOT / "init.tf").read_text(encoding="utf-8")
    val_source = (REPO_ROOT / "validation-locals.tf").read_text(encoding="utf-8")

    expected_locals = (
        "multi_network_hcloud_split_enabled  = local.multinetwork_overlay_enabled || local.validation_tailscale_has_external_networks",
        "hetzner_ccm_networking_enabled       = local.cluster_has_ipv4 && !local.multi_network_hcloud_split_enabled",
    )
    for needle in expected_locals:
        if normalize_hcl(needle) not in normalize_hcl(locals_source):
            fail(label, f"locals.tf missing expected contract: {needle}")
    if normalize_hcl("count = local.has_external_load_balancer || local.multi_network_hcloud_split_enabled ? 0 : 1") not in normalize_hcl(init_source):
        fail(label, "init.tf hcloud_load_balancer_network must attach for single-network Tailscale clusters")
    if normalize_hcl("use_private_ip = !local.multi_network_hcloud_split_enabled") not in normalize_hcl(init_source):
        fail(label, "init.tf hcloud_load_balancer_target must use private IPs for single-network Tailscale clusters")
    if "validation_tailscale_has_external_networks" not in val_source:
        fail(label, "validation-locals.tf must compute validation_tailscale_has_external_networks")

    ccm_tpl = scratch.write_template("hetzner_ccm_tailscale", extract_heredoc("hetzner_ccm_values_default"))
    traefik_tpl = scratch.write_template("traefik_tailscale", extract_heredoc("traefik_values_default"))

    # Single-network Tailscale: cross_network_transport_enabled=true, split=false, ccm_networking=true
    single_override = (
        "merge(local.render_vars, { local = merge(local.render_vars.local, {"
        " cross_network_transport_enabled = true,"
        " multi_network_hcloud_split_enabled = false,"
        " hetzner_ccm_networking_enabled = true"
        " }) })"
    )
    single_ccm = json.loads(json.loads(scratch.console(f"jsonencode(yamldecode(templatefile({hcl_string(ccm_tpl)}, {single_override})))")))
    if single_ccm["networking"]["enabled"] is not True:
        fail(label, f"single-network Tailscale CCM networking must be enabled, got {single_ccm['networking']!r}")
    if single_ccm["env"]["HCLOUD_LOAD_BALANCERS_USE_PRIVATE_IP"]["value"] != "true":
        fail(label, "single-network Tailscale CCM must set HCLOUD_LOAD_BALANCERS_USE_PRIVATE_IP=true")
    if single_ccm["env"].get("HCLOUD_NETWORK_ROUTES_ENABLED", {}).get("value") != "false":
        fail(label, "single-network Tailscale CCM must keep HCLOUD_NETWORK_ROUTES_ENABLED=false")
    single_traefik = json.loads(json.loads(scratch.console(f"jsonencode(yamldecode(templatefile({hcl_string(traefik_tpl)}, {single_override})))")))
    if single_traefik["service"]["annotations"]["load-balancer.hetzner.cloud/use-private-ip"] != "true":
        fail(label, "single-network Tailscale Traefik must set load-balancer.hetzner.cloud/use-private-ip=true")

    # Multinetwork Tailscale: cross_network_transport_enabled=true, split=true, ccm_networking=false
    multi_override = (
        "merge(local.render_vars, { local = merge(local.render_vars.local, {"
        " cross_network_transport_enabled = true,"
        " multi_network_hcloud_split_enabled = true,"
        " hetzner_ccm_networking_enabled = false"
        " }) })"
    )
    multi_ccm = json.loads(json.loads(scratch.console(f"jsonencode(yamldecode(templatefile({hcl_string(ccm_tpl)}, {multi_override})))")))
    if multi_ccm["networking"]["enabled"] is not False:
        fail(label, f"multinetwork Tailscale CCM networking must stay disabled, got {multi_ccm['networking']!r}")
    if multi_ccm["env"]["HCLOUD_LOAD_BALANCERS_USE_PRIVATE_IP"]["value"] != "false":
        fail(label, "multinetwork Tailscale CCM must keep HCLOUD_LOAD_BALANCERS_USE_PRIVATE_IP=false")
    multi_traefik = json.loads(json.loads(scratch.console(f"jsonencode(yamldecode(templatefile({hcl_string(traefik_tpl)}, {multi_override})))")))
    if multi_traefik["service"]["annotations"]["load-balancer.hetzner.cloud/use-private-ip"] != "false":
        fail(label, "multinetwork Tailscale Traefik must keep load-balancer.hetzner.cloud/use-private-ip=false")

    print_pass(label, "single-network Tailscale keeps CCM networking and private LB targets; multinetwork stays split")


def assert_opensuse_ssh_cloudinit_contract() -> None:
    """Protect the openSUSE SSH/PAM fix from regressing silently."""

    locals_source = LOCALS_TF.read_text(encoding="utf-8")
    normalized = normalize_hcl(locals_source)
    required_fragments = (
        "path:/etc/ssh/sshd_config.d/kube-hetzner.conf",
        "Port${var.ssh_port}",
        "UsePAMyes",
        "PasswordAuthenticationno",
        "KbdInteractiveAuthenticationno",
        "AuthorizedKeysFile.ssh/authorized_keys",
    )
    missing = [fragment for fragment in required_fragments if fragment not in normalized]
    if missing:
        fail("openSUSE SSH cloud-init contract", f"missing fragments: {missing!r}")
    for template in (
        REPO_ROOT / "modules/host/templates/cloudinit.yaml.tpl",
        REPO_ROOT / "templates/autoscaler-cloudinit.yaml.tpl",
        REPO_ROOT / "templates/nat-router-cloudinit.yaml.tpl",
    ):
        if "ssh_pwauth" in template.read_text(encoding="utf-8"):
            fail(
                "openSUSE SSH cloud-init contract",
                f"ssh_pwauth must remain absent from {template.relative_to(REPO_ROOT)}",
            )
    print_pass(
        "openSUSE SSH cloud-init contract",
        "shared drop-in keeps PAM and disables password/keyboard-interactive auth without ssh_pwauth",
    )


def assert_baked_selinux_package_contract() -> None:
    """Keep distro installers from fetching SELinux RPMs during node bootstrap."""

    locals_source = normalize_hcl(LOCALS_TF.read_text(encoding="utf-8"))
    installer_source = normalize_hcl(
        (REPO_ROOT / "scripts/install-verified-kubernetes.sh").read_text(encoding="utf-8")
    )
    required_fragments = (
        "INSTALL_K3S_SKIP_SELINUX_RPM=true",
        "INSTALL_RKE2_METHOD=tar",
        "var.enable_selinux?local.require_k3s_selinux:[]",
        "var.enable_selinux?local.require_rke2_selinux:[]",
        "rpm-qk3s-selinux",
        "rpm-qrke2-selinux",
        "-s/usr/share/selinux/packages/k3s.pp",
        "-s/usr/share/selinux/packages/rke2.pp",
    )
    install_sources = locals_source + installer_source
    missing = [fragment for fragment in required_fragments if fragment not in install_sources]
    if missing:
        fail("baked SELinux package contract", f"missing fragments: {missing!r}")

    rke2_post_install = extract_heredoc("common_post_install_rke2_commands")
    bash_syntax_check("RKE2 SELinux install-path relabel", rke2_post_install)
    normalized_post_install = normalize_hcl(rke2_post_install)
    required_rke2_relabel = (
        "semanagefcontext-a-tcontainer_runtime_exec_t'/opt/rke2/bin/rke2'",
        "semanagefcontext-m-tcontainer_runtime_exec_t'/opt/rke2/bin/rke2'",
        "stat-c'%C'/opt/rke2/bin/rke2",
        "ERROR:/opt/rke2/bin/rke2isnotlabeledcontainer_runtime_exec_t",
    )
    missing_relabel = [
        fragment for fragment in required_rke2_relabel if fragment not in normalized_post_install
    ]
    if missing_relabel:
        fail("RKE2 SELinux install-path relabel", f"missing fragments: {missing_relabel!r}")

    temp_dir = Path(tempfile.mkdtemp(prefix="kh-rke2-selinux-relabel-"))
    try:
        rke2_binary = temp_dir / "opt" / "rke2" / "bin" / "rke2"
        rke2_binary.parent.mkdir(parents=True)
        rke2_binary.touch()
        executable_script = "set -eu\n" + rke2_post_install.replace(
            "/opt/rke2/bin/rke2", str(rke2_binary)
        )

        fake_bin = temp_dir / "bin"
        fake_bin.mkdir()
        command_log = temp_dir / "commands.log"
        fake_commands = {
            "getenforce": "#!/bin/sh\nprintf '%s\\n' \"${KH_SELINUX_MODE:-Disabled}\"\n",
            "restorecon": (
                "#!/bin/sh\n"
                "printf 'restorecon %s\\n' \"$*\" >> \"$KH_COMMAND_LOG\"\n"
                "exit \"${KH_RESTORECON_EXIT:-0}\"\n"
            ),
            "semanage": (
                "#!/bin/sh\n"
                "printf 'semanage %s\\n' \"$*\" >> \"$KH_COMMAND_LOG\"\n"
                "[ \"${2:-}\" = -a ] && exit 1\n"
                "exit \"${KH_SEMANAGE_MODIFY_EXIT:-0}\"\n"
            ),
            "stat": "#!/bin/sh\nprintf '%s\\n' 'system_u:object_r:container_runtime_exec_t:s0'\n",
        }
        for name, source in fake_commands.items():
            command = fake_bin / name
            command.write_text(source, encoding="utf-8")
            command.chmod(0o755)

        base_env = os.environ.copy()
        base_env["PATH"] = f"{fake_bin}{os.pathsep}{base_env['PATH']}"
        base_env["KH_COMMAND_LOG"] = str(command_log)

        def run_relabel(
            *,
            selinux_mode: str,
            restorecon_exit: int = 0,
            semanage_modify_exit: int = 0,
        ) -> subprocess.CompletedProcess[str]:
            env = base_env.copy()
            env["KH_SELINUX_MODE"] = selinux_mode
            env["KH_RESTORECON_EXIT"] = str(restorecon_exit)
            env["KH_SEMANAGE_MODIFY_EXIT"] = str(semanage_modify_exit)
            command_log.write_text("", encoding="utf-8")
            return subprocess.run(
                ["bash"],
                input=executable_script,
                text=True,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                env=env,
            )

        disabled = run_relabel(
            selinux_mode="Disabled",
            restorecon_exit=1,
            semanage_modify_exit=1,
        )
        if disabled.returncode != 0 or "semanage " in command_log.read_text(encoding="utf-8"):
            fail(
                "RKE2 SELinux install-path relabel",
                f"disabled SELinux path was not lenient: {disabled.stderr}",
            )

        enforcing = run_relabel(selinux_mode="Enforcing")
        enforcing_log = command_log.read_text(encoding="utf-8")
        if enforcing.returncode != 0 or "fcontext -a" not in enforcing_log or "fcontext -m" not in enforcing_log:
            fail(
                "RKE2 SELinux install-path relabel",
                f"enforcing SELinux path did not persist and verify the mapping: {enforcing.stderr}",
            )

        failed_mapping = run_relabel(selinux_mode="Enforcing", semanage_modify_exit=1)
        if failed_mapping.returncode == 0 or "failed to persist" not in failed_mapping.stderr:
            fail(
                "RKE2 SELinux install-path relabel",
                "enforcing SELinux accepted a failed persistent file-context mapping",
            )
    finally:
        shutil.rmtree(temp_dir, ignore_errors=True)

    print_pass(
        "baked SELinux package contract",
        "k3s and RKE2 require baked policy packages, and /opt RKE2 relabeling is strict only under active SELinux",
    )


def assert_kubernetes_artifact_architecture_contract() -> None:
    """Exclude dormant autoscaler pools from required payload digest architectures."""

    locals_source = normalize_hcl(LOCALS_TF.read_text(encoding="utf-8"))
    installer_source = normalize_hcl(
        (REPO_ROOT / "scripts/install-verified-kubernetes.sh").read_text(encoding="utf-8")
    )
    robot_source = normalize_hcl((REPO_ROOT / "robot-nodes.tf").read_text(encoding="utf-8"))
    active_autoscaler_fragment = (
        '[fornodepoolinvar.autoscaler_nodepools:'
        'substr(nodepool.server_type,0,3)=="cax"?"arm64":"amd64"'
        'ifnodepool.max_nodes>0]'
    )
    if active_autoscaler_fragment not in locals_source:
        fail(
            "Kubernetes artifact architecture contract",
            "autoscaler digest architectures must be derived only from pools with max_nodes > 0",
        )
    required_installer_fragments = (
        "resolve_release_payload_sha256(){",
        "usingitsexactofficialreleasechecksumpublication",
    )
    missing = [
        fragment
        for fragment in required_installer_fragments
        if fragment not in installer_source
    ]
    if missing:
        fail(
            "Kubernetes artifact architecture contract",
            f"custom exact versions must preserve the official-checksum compatibility path; missing {missing!r}",
        )
    if "install_sha=" in robot_source:
        fail(
            "Kubernetes artifact architecture contract",
            "installer implementation changes must not reprovision existing Robot nodes",
        )
    print_pass(
        "Kubernetes artifact architecture contract",
        "dormant pools add no digest requirement, custom exact versions retain official-checksum compatibility, and Robot nodes are not replayed",
    )


def base_render_vars() -> dict[str, Any]:
    rendered_encryption_install_script = (
        extract_heredoc("secrets_encryption_install_script")
        .replace(
            "${local.secrets_encryption_staging_file}",
            "/tmp/kh-render-harness-encryption-stage.yaml",
        )
        .replace(
            "${local.secrets_encryption_config_file}",
            "/tmp/kh-render-harness-encryption.yaml",
        )
        .replace("${var.enable_secrets_encryption}", "false")
        .replace("$${KH_ENCRYPTION_ROLE:-control-plane}", "${KH_ENCRYPTION_ROLE:-control-plane}")
    )
    var_values = {
        "automatically_upgrade_os": True,
        "audit_log_path": "/var/log/kubernetes/audit.log",
        "audit_policy_config": "",
        "autoscaler_nodepools": [],
        "cilium_egress_gateway_enabled": False,
        "cilium_gateway_api_enabled": True,
        "cilium_hubble_enabled": True,
        "cilium_hubble_metrics_enabled": ["dns", "drop", "tcp", "flow", "icmp", "http"],
        "cilium_load_balancer_acceleration_mode": "best-effort",
        "enable_selinux": True,
        "enable_secrets_encryption": False,
        "enable_hetzner_csi": True,
        "enable_kube_proxy": False,
        "haproxy_additional_proxy_protocol_ips": ["192.0.2.0/24"],
        "haproxy_trust_node_public_ips": False,
        "haproxy_requests_cpu": "250m",
        "haproxy_requests_memory": "400Mi",
        "ingress_controller": "nginx",
        "kubernetes_api_port": 6443,
        "kubernetes_config_updates_use_kured_sentinel": False,
        "load_balancer_algorithm_type": "round_robin",
        "load_balancer_enable_ipv6": True,
        "load_balancer_enable_public_network": True,
        "load_balancer_health_check_interval": "15s",
        "load_balancer_health_check_retries": 3,
        "load_balancer_health_check_timeout": "10s",
        "load_balancer_hostname": "",
        "load_balancer_location": "nbg1",
        "load_balancer_type": "lb11",
        "longhorn_data_engine": "v1",
        "longhorn_fstype": "ext4",
        "longhorn_replica_count": 1,
        "longhorn_v2_cpu_mask": "0x3",
        "longhorn_v2_hugepages_2mi": 1024,
        "longhorn_v2_interrupt_mode": True,
        "nat_router": {"extra_runcmd": ["echo render-harness"]},
        "rancher_bootstrap_password": "",
        "rancher_hostname": "",
        "ssh_additional_ports": [],
        "ssh_authorized_keys_exclusive": False,
        "ssh_port": 22,
        "enable_ssh_port_reconcile": False,
        "traefik_additional_options": ["--log.level=INFO"],
        "traefik_additional_ports": [],
        "traefik_additional_trusted_ips": ["192.0.2.0/24"],
        "traefik_autoscaling": True,
        "traefik_image_tag": "v3.3.5",
        "traefik_pod_disruption_budget": True,
        "traefik_provider_kubernetes_gateway_enabled": True,
        "traefik_redirect_to_https": True,
        "traefik_resource_limits": True,
        "traefik_resource_values": {
            "requests": {"cpu": "100m", "memory": "50Mi"},
            "limits": {"cpu": "300m", "memory": "150Mi"},
        },
    }

    local_values = {
        "agent_service_name": "k3s-agent",
        "allow_scheduling_on_control_plane": False,
        "authentication_config_file": "/etc/rancher/k3s/authentication_config.yaml",
        "audit_policy_file": "/etc/rancher/k3s/audit-policy.yaml",
        "cilium_ipv4_native_routing_cidr": "10.244.0.0/16",
        "cilium_mtu_effective": 1450,
        "cilium_routing_mode_effective": "native",
        "cilium_wireguard_effective": False,
        "cluster_has_ipv4": True,
        "cluster_has_ipv6": False,
        "cluster_ipv6_cidr_effective": "fd00:10:244::/56",
        "combine_load_balancers_effective": False,
        "control_plane_nodes": {"0-0-cp": {"name": "cp"}},
        "control_plane_service_name": "k3s",
        "cross_network_transport_enabled": False,
        "multi_network_hcloud_split_enabled": False,
        "gateway_api_crds_enabled": True,
        "haproxy_node_public_proxy_protocol_ips": [],
        "hetzner_ccm_instances_address_family": "ipv4",
        "hetzner_ccm_networking_enabled": True,
        "hetzner_ccm_route_cluster_cidr": "10.244.0.0/16",
        "ingress_controller_namespace": "nginx",
        "ingress_load_balancer_destroy_cleanup_service_names": (
            "nginx-ingress-nginx-controller traefik haproxy-kubernetes-ingress"
        ),
        "ingress_max_replica_count": 3,
        "ingress_replica_count": 2,
        "kubernetes_distribution": "k3s",
        "kubectl_cli": "kubectl",
        "kured_reboot_sentinel_host": "/var/run/reboot-required",
        "load_balancer_name": "render-harness-nginx",
        "longhorn_v2_enabled": False,
        "multinetwork_overlay_enabled": False,
        "multinetwork_transport_ipv4_enabled": False,
        "multinetwork_transport_ipv6_enabled": False,
        "metadata_route_repair_script": extract_heredoc("metadata_route_repair_script"),
        "secrets_encryption_config_file": "/tmp/kh-render-harness-encryption.yaml",
        "secrets_encryption_install_script": rendered_encryption_install_script,
        "secrets_encryption_staging_file": "/tmp/kh-render-harness-encryption-stage.yaml",
        "traefik_service_type_in_spec": True,
        "post_install_readiness_wait_deployment_commands": "true",
        "post_install_readiness_wait_helm_job_commands_300": "true",
        "post_install_readiness_wait_helm_job_commands_900": "true",
        "use_robot_ccm": False,
        "using_klipper_lb": False,
    }

    top_level = {
        "automatically_upgrade_os": True,
        "cloudinit_runcmd_common": "- echo render-harness-common",
        "cloudinit_runcmd_extra": [],
        "cloudinit_write_files_common": (
            "- path: /root/k8s_custom_policies.te\n"
            "  permissions: '0644'\n"
            "  content: |\n"
            "    module k8s_custom_policies 1.0;\n"
        ),
        "cloudinit_write_files_extra": [],
        "cluster_name": "render-harness",
        "cp_lb_private_ip": "10.0.0.10",
        "dns_servers": ["1.1.1.1", "2606:4700:4700::1111"],
        "enable_cp_lb_port_forward": True,
        "enable_redundancy": True,
        "enable_ssh_port_reconcile": False,
        "enable_sudo": True,
        "has_dns_servers": True,
        "hcloud_token": "render-token",
        "hostname": "render-node-0",
        "install_k8s_agent_script": "#!/bin/bash\nset -e\necho install agent\n",
        "k3s_config": "server: https://10.0.0.10:6443\n",
        "kubernetes_api_port": 6443,
        "cluster_has_ipv4": True,
        "cluster_has_ipv6": False,
        "multinetwork_public_overlay_enabled": False,
        "multinetwork_transport_ipv4_enabled": False,
        "multinetwork_transport_ipv6_enabled": False,
        "my_private_ip": "10.0.0.2",
        "nat_gateway_ip": "10.0.0.1",
        "network_gw_ipv4": "10.0.0.1",
        "network_id": 12345,
        "metadata_route_repair_script": extract_heredoc("metadata_route_repair_script"),
        "os": "leapmicro",
        "peer_private_ip": "10.0.0.3",
        "peer_private_ips": ["10.0.0.3"],
        "private_ipv4_default_route": False,
        "private_network_ipv4_range": "10.0.0.0/16",
        "priority": 150,
        "public_ipv4_default_route": True,
        "public_ipv6_default_route": True,
        "sshAuthorizedKeysYaml": f'- "{RENDER_SSH_AUTHORIZED_KEY}"\n',
        "sshAuthorizedKeysContent": f"{RENDER_SSH_AUTHORIZED_KEY}\n",
        "ssh_additional_ports": [],
        "ssh_max_auth_tries": 3,
        "ssh_port": 22,
        "swap_size": "",
        "tailscale_bootstrap_script": "",
        "vip": "10.0.0.1",
        "vip_auth_pass": "renderpass",
        "zram_size": "",
    }

    return {
        **top_level,
        "hcloud_load_balancer": {"control_plane": [{"id": "123456"}]},
        "local": local_values,
        "resource": {"random_password": {"rancher_bootstrap": [{"result": "render-harness-password"}]}},
        "var": var_values,
    }


class TerraformScratch:
    def __init__(self, root: Path, render_vars: dict[str, Any]) -> None:
        self.root = root
        (root / "main.tf").write_text(
            "\n".join(
                [
                    'terraform { required_version = ">= 1.10.1" }',
                    "locals {",
                    "  render_vars = jsondecode(<<JSON",
                    hcl_json(render_vars),
                    "JSON",
                    "  )",
                    "}",
                    "",
                ]
            ),
            encoding="utf-8",
        )

    def write_template(self, name: str, body: str) -> Path:
        path = self.root / f"{name}.tftpl"
        path.write_text(body, encoding="utf-8")
        return path

    def console(self, expression: str) -> str:
        env = os.environ.copy()
        env["TF_IN_AUTOMATION"] = "1"
        env["TF_CLI_ARGS"] = "-no-color"
        try:
            result = subprocess.run(
                ["terraform", "console"],
                cwd=self.root,
                input=f"{expression}\n",
                text=True,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                env=env,
                timeout=300,
            )
        except subprocess.TimeoutExpired as exc:
            raise HarnessFailure(
                "FAIL terraform-console: timed out after 300s waiting for output. "
                "terraform console reads the expression from stdin; wrappers that "
                "do not forward stdin (e.g. hashicorp/setup-terraform with "
                "terraform_wrapper enabled) hang here forever.\n"
                f"expression: {expression}"
            ) from exc
        stdout = strip_ansi(result.stdout).strip()
        stderr = strip_ansi(result.stderr).strip()
        if result.returncode != 0:
            raise HarnessFailure(
                "FAIL terraform-console: provider-free scratch evaluation failed\n"
                f"expression: {expression}\nstdout:\n{stdout}\nstderr:\n{stderr}"
            )
        return stdout

    def render_string(self, template_path: Path) -> str:
        encoded = self.console(
            f"jsonencode(templatefile({hcl_string(template_path)}, local.render_vars))"
        )
        return json.loads(json.loads(encoded))

    def render_yaml(self, template_path: Path) -> Any:
        encoded = self.console(
            f"jsonencode(yamldecode(templatefile({hcl_string(template_path)}, local.render_vars)))"
        )
        return json.loads(json.loads(encoded))

    def decode_yaml_string(self, value: str) -> Any:
        encoded = self.console(f"jsonencode(yamldecode({hcl_string(value)}))")
        return json.loads(json.loads(encoded))

    def yamlencode(self, value: Any) -> str:
        encoded = self.console(f"jsonencode(yamlencode({hcl_value(value)}))")
        return json.loads(json.loads(encoded))


def nested_get(value: Any, path: tuple[str, ...]) -> Any:
    current = value
    for key in path:
        if not isinstance(current, dict) or key not in current:
            fail("structure", f"missing {'.'.join(path)}")
        current = current[key]
    return current


def assert_lb_annotation(name: str, document: Any, path: tuple[str, ...]) -> None:
    annotations = nested_get(document, path)
    if not isinstance(annotations, dict):
        fail(name, f"{'.'.join(path)} is not a mapping")
    if not any(str(annotations.get(key, "")).strip() for key in LB_ANNOTATION_KEYS):
        fail(name, f"{'.'.join(path)} has no non-empty Hetzner LB adoption annotation")
    print_pass(name, f"{'.'.join(path)} contains a Hetzner LB adoption annotation")


def assert_cilium_shape(name: str, document: Any) -> None:
    if not isinstance(document, dict):
        fail(name, "decoded document is not a mapping")
    for key in ("routingMode", "k8sServicePort"):
        if key not in document:
            fail(name, f"missing root key {key}")
    print_pass(name, "root routingMode and k8sServicePort are present")


def bash_syntax_check(name: str, script: str) -> None:
    result = subprocess.run(
        ["bash", "-n"],
        input=script,
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    if result.returncode != 0:
        fail(name, strip_ansi(result.stderr).strip() or "bash -n failed")
    print_pass(name, "bash -n accepted rendered shell")


def run_autoscaler_overlay_retry_simulation(overlay_script: str) -> None:
    temp_dir = Path(tempfile.mkdtemp(prefix="kh-render-overlay-retry-"))
    try:
        fake_bin = temp_dir / "bin"
        state_dir = temp_dir / "state"
        fake_bin.mkdir()
        state_dir.mkdir()

        (fake_bin / "ip").write_text(
            """#!/bin/sh
set -eu
state="${KH_FAKE_IP_STATE:?}"
case "$*" in
  "-4 route get 172.31.1.1")
    file="$state/v4-route"
    count=$(cat "$file" 2>/dev/null || echo 0)
    count=$((count + 1))
    echo "$count" > "$file"
    [ "$count" -gt 1 ] || exit 2
    echo "172.31.1.1 dev eth0 src 192.0.2.10"
    ;;
  "-o -4 addr show dev eth0 scope global")
    echo "2: eth0    inet 192.0.2.10/32 scope global eth0"
    ;;
  "-6 route show default")
    file="$state/v6-route"
    count=$(cat "$file" 2>/dev/null || echo 0)
    count=$((count + 1))
    echo "$count" > "$file"
    [ "$count" -gt 1 ] || exit 2
    echo "default via fe80::1 dev eth0 proto ra metric 1024"
    ;;
  "-o -6 addr show scope global")
    exit 2
    ;;
  "-o -6 addr show dev eth0 scope global")
    echo "2: eth0    inet6 2001:db8::10/64 scope global"
    ;;
  *)
    echo "unexpected ip invocation: $*" >&2
    exit 1
    ;;
esac
""",
            encoding="utf-8",
        )
        (fake_bin / "curl").write_text("#!/bin/sh\nexit 22\n", encoding="utf-8")
        (fake_bin / "sleep").write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
        (fake_bin / "sed").write_text(
            """#!/bin/sh
set -eu
if [ "$1" = "-i" ] && [ "$2" = '/^node-ip:/d;/^"node-ip":/d;/^node-external-ip:/d;/^"node-external-ip":/d' ]; then
  awk '$0 !~ /^node-ip:/ && $0 !~ /^"node-ip":/ && $0 !~ /^node-external-ip:/ && $0 !~ /^"node-external-ip":/' "$3" > "$3.tmp"
  mv "$3.tmp" "$3"
  exit 0
fi
exec /usr/bin/sed "$@"
""",
            encoding="utf-8",
        )
        for path in fake_bin.iterdir():
            path.chmod(0o755)

        config_path = temp_dir / "config.yaml"
        config_path.write_text('"node-ip": "old"\n"node-external-ip": "old"\n', encoding="utf-8")
        simulation_script = overlay_script.replace("/tmp/config.yaml", str(config_path))
        simulation_script += '\n: "$KH_RENDER_STRICT_LEAK_PROBE"\n'
        env = os.environ.copy()
        env["PATH"] = f"{fake_bin}{os.pathsep}{env['PATH']}"
        env["KH_FAKE_IP_STATE"] = str(state_dir)
        env.pop("KH_RENDER_STRICT_LEAK_PROBE", None)
        result = subprocess.run(
            ["bash"],
            input=simulation_script,
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            env=env,
        )
        if result.returncode != 0:
            fail(
                "autoscaler overlay retry simulation",
                strip_ansi((result.stdout + "\n" + result.stderr).strip()) or "simulation failed",
            )
        rendered = config_path.read_text(encoding="utf-8")
        expected_lines = (
            'node-ip: "192.0.2.10,2001:db8::10"',
            'node-external-ip: "192.0.2.10,2001:db8::10"',
        )
        missing = [line for line in expected_lines if line not in rendered]
        if missing:
            fail("autoscaler overlay retry simulation", f"missing rendered config lines: {missing!r}; got {rendered!r}")
        if "old" in rendered:
            fail("autoscaler overlay retry simulation", f"old node-ip lines were not removed: {rendered!r}")
        print_pass(
            "autoscaler overlay retry simulation",
            "transient route failures retry, config is written, and strict mode does not leak",
        )
    finally:
        shutil.rmtree(temp_dir, ignore_errors=True)


def run_post_install_readiness_deployment_retry_simulation(script: str) -> None:
    temp_dir = Path(tempfile.mkdtemp(prefix="kh-render-readiness-retry-"))
    try:
        fake_bin = temp_dir / "bin"
        state_dir = temp_dir / "state"
        fake_bin.mkdir()
        state_dir.mkdir()

        (fake_bin / "kubectl").write_text(
            """#!/bin/sh
set -eu
state="${KH_FAKE_KUBECTL_STATE:?}"
case "$*" in
  "--request-timeout=30s get ns cert-manager")
    exit 0
    ;;
  "--request-timeout=30s -n cert-manager get deployment/cert-manager-cainjector")
    exit 0
    ;;
  "--request-timeout=30s -n cert-manager wait --for=condition=Available --timeout=30s deployment/cert-manager-cainjector")
    file="$state/wait-count"
    count=$(cat "$file" 2>/dev/null || echo 0)
    count=$((count + 1))
    echo "$count" > "$file"
    if [ "$count" -eq 1 ]; then
      echo 'Error from server (NotFound): deployments.apps "cert-manager-cainjector" not found' >&2
      exit 1
    fi
    exit 0
    ;;
  *)
    echo "unexpected kubectl invocation: $*" >&2
    exit 1
    ;;
esac
""",
            encoding="utf-8",
        )
        (fake_bin / "date").write_text("#!/bin/sh\necho 100\n", encoding="utf-8")
        (fake_bin / "sleep").write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
        for path in fake_bin.iterdir():
            path.chmod(0o755)

        simulation_script = script.replace('__KUBECTL__', 'kubectl')
        simulation_script += "\nwait_deployment cert-manager cert-manager-cainjector 30\n"
        env = os.environ.copy()
        env["PATH"] = f"{fake_bin}{os.pathsep}{env['PATH']}"
        env["KH_FAKE_KUBECTL_STATE"] = str(state_dir)
        result = subprocess.run(
            ["bash", "-e"],
            input=simulation_script,
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            env=env,
        )
        if result.returncode != 0:
            fail(
                "post-install readiness deployment retry simulation",
                strip_ansi((result.stdout + "\n" + result.stderr).strip()) or "simulation failed",
            )
        wait_count = (state_dir / "wait-count").read_text(encoding="utf-8").strip()
        if wait_count != "2":
            fail(
                "post-install readiness deployment retry simulation",
                f"expected two availability waits after transient NotFound, got {wait_count!r}",
            )
        print_pass(
            "post-install readiness deployment retry simulation",
            "a deployment replaced between get and wait is retried against the fixed deadline",
        )
    finally:
        shutil.rmtree(temp_dir, ignore_errors=True)


def run_post_install_readiness_daemonset_simulation(script: str) -> None:
    temp_dir = Path(tempfile.mkdtemp(prefix="kh-render-readiness-daemonset-"))
    try:
        fake_bin = temp_dir / "bin"
        fake_bin.mkdir()
        kubectl_log = temp_dir / "kubectl.log"

        (fake_bin / "kubectl").write_text(
            """#!/bin/sh
set -eu
printf '%s\\n' "$*" >> "${KH_FAKE_KUBECTL_LOG:?}"
case "$*" in
  "--request-timeout=30s get ns nginx")
    exit 0
    ;;
  "--request-timeout=30s -n nginx get deployment/nginx-ingress-nginx-controller")
    echo 'Error from server (NotFound): deployments.apps "nginx-ingress-nginx-controller" not found' >&2
    exit 1
    ;;
  "--request-timeout=30s -n nginx get daemonset/nginx-ingress-nginx-controller")
    exit 0
    ;;
  "--request-timeout=30s -n nginx rollout status --timeout=30s daemonset/nginx-ingress-nginx-controller")
    exit 0
    ;;
  *)
    echo "unexpected kubectl invocation: $*" >&2
    exit 97
    ;;
esac
""",
            encoding="utf-8",
        )
        (fake_bin / "date").write_text("#!/bin/sh\necho 100\n", encoding="utf-8")
        (fake_bin / "sleep").write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
        for path in fake_bin.iterdir():
            path.chmod(0o755)

        simulation_script = script.replace("__KUBECTL__", "kubectl")
        simulation_script += "\nwait_deployment nginx nginx-ingress-nginx-controller 30\n"
        env = os.environ.copy()
        env["PATH"] = f"{fake_bin}{os.pathsep}{env['PATH']}"
        env["KH_FAKE_KUBECTL_LOG"] = str(kubectl_log)
        result = subprocess.run(
            ["bash", "-e"],
            input=simulation_script,
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            env=env,
        )
        if result.returncode != 0:
            fail(
                "post-install readiness daemonset simulation",
                strip_ansi((result.stdout + "\n" + result.stderr).strip()) or "simulation failed",
            )
        expected_calls = (
            "--request-timeout=30s get ns nginx\n"
            "--request-timeout=30s -n nginx get deployment/nginx-ingress-nginx-controller\n"
            "--request-timeout=30s -n nginx get daemonset/nginx-ingress-nginx-controller\n"
            "--request-timeout=30s -n nginx rollout status --timeout=30s daemonset/nginx-ingress-nginx-controller\n"
        )
        if kubectl_log.read_text(encoding="utf-8") != expected_calls:
            fail(
                "post-install readiness daemonset simulation",
                f"unexpected kubectl calls: {kubectl_log.read_text(encoding='utf-8')!r}",
            )
        print_pass(
            "post-install readiness daemonset simulation",
            "an ingress controller deployed as a DaemonSet satisfies the readiness gate",
        )
    finally:
        shutil.rmtree(temp_dir, ignore_errors=True)


def run_post_install_readiness_deadline_simulation(script: str) -> None:
    temp_dir = Path(tempfile.mkdtemp(prefix="kh-render-readiness-deadline-"))
    try:
        fake_bin = temp_dir / "bin"
        fake_bin.mkdir()

        (fake_bin / "date").write_text(
            """#!/bin/sh
set -eu
state="${KH_FAKE_DATE_STATE:?}"
count=$(cat "$state" 2>/dev/null || echo 0)
count=$((count + 1))
echo "$count" > "$state"
case "${KH_FAKE_DATE_MODE:?}:$count" in
  request:1|request:2|request:3) echo 100 ;;
  request:4) echo 110 ;;
  request:*) echo 120 ;;
  sleep:1|sleep:2|sleep:3) echo 100 ;;
  sleep:4) echo 103 ;;
  sleep:*) echo 105 ;;
esac
""",
            encoding="utf-8",
        )
        (fake_bin / "kubectl").write_text(
            """#!/bin/sh
set -eu
printf '%s\n' "$*" >> "${KH_FAKE_KUBECTL_LOG:?}"
case "${KH_FAKE_DATE_MODE:?}:$*" in
  "request:--request-timeout=30s get ns cert-manager"|\
  "request:--request-timeout=20s -n cert-manager get deployment/cert-manager-cainjector"|\
  "request:--request-timeout=10s -n cert-manager wait --for=condition=Available --timeout=10s deployment/cert-manager-cainjector")
    exit 0
    ;;
  "sleep:--request-timeout=5s get ns cert-manager")
    exit 1
    ;;
  *)
    echo "unexpected kubectl invocation: $*" >&2
    exit 97
    ;;
esac
""",
            encoding="utf-8",
        )
        (fake_bin / "sleep").write_text(
            "#!/bin/sh\nset -eu\nprintf '%s\\n' \"$1\" >> \"${KH_FAKE_SLEEP_LOG:?}\"\n",
            encoding="utf-8",
        )
        for path in fake_bin.iterdir():
            path.chmod(0o755)

        simulation_script = script.replace("__KUBECTL__", "kubectl")
        env = os.environ.copy()
        env["PATH"] = f"{fake_bin}{os.pathsep}{env['PATH']}"

        request_state = temp_dir / "request-date-state"
        request_log = temp_dir / "request-kubectl.log"
        request_sleep_log = temp_dir / "request-sleep.log"
        request_sleep_log.touch()
        request_env = env | {
            "KH_FAKE_DATE_MODE": "request",
            "KH_FAKE_DATE_STATE": str(request_state),
            "KH_FAKE_KUBECTL_LOG": str(request_log),
            "KH_FAKE_SLEEP_LOG": str(request_sleep_log),
        }
        request_result = subprocess.run(
            ["bash", "-e"],
            input=simulation_script + "\nwait_deployment cert-manager cert-manager-cainjector 30\n",
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            env=request_env,
        )
        if request_result.returncode != 0:
            fail(
                "post-install readiness absolute request deadline simulation",
                strip_ansi((request_result.stdout + "\n" + request_result.stderr).strip()) or "simulation failed",
            )
        expected_requests = (
            "--request-timeout=30s get ns cert-manager\n"
            "--request-timeout=20s -n cert-manager get deployment/cert-manager-cainjector\n"
            "--request-timeout=10s -n cert-manager wait --for=condition=Available --timeout=10s deployment/cert-manager-cainjector\n"
        )
        if request_log.read_text(encoding="utf-8") != expected_requests:
            fail(
                "post-install readiness absolute request deadline simulation",
                f"request timeouts did not shrink against one deadline: {request_log.read_text(encoding='utf-8')!r}",
            )
        if request_sleep_log.read_text(encoding="utf-8"):
            fail("post-install readiness absolute request deadline simulation", "successful wait unexpectedly slept")

        sleep_state = temp_dir / "sleep-date-state"
        sleep_log = temp_dir / "sleep.log"
        kubectl_log = temp_dir / "sleep-kubectl.log"
        sleep_env = env | {
            "KH_FAKE_DATE_MODE": "sleep",
            "KH_FAKE_DATE_STATE": str(sleep_state),
            "KH_FAKE_KUBECTL_LOG": str(kubectl_log),
            "KH_FAKE_SLEEP_LOG": str(sleep_log),
        }
        sleep_result = subprocess.run(
            ["bash", "-e"],
            input=(
                simulation_script
                + "\nif wait_deployment cert-manager cert-manager-cainjector 5; then exit 98; fi\n"
            ),
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            env=sleep_env,
        )
        if sleep_result.returncode != 0:
            fail(
                "post-install readiness absolute sleep deadline simulation",
                strip_ansi((sleep_result.stdout + "\n" + sleep_result.stderr).strip()) or "simulation failed",
            )
        if sleep_log.read_text(encoding="utf-8") != "2\n":
            fail(
                "post-install readiness absolute sleep deadline simulation",
                f"retry sleep was not capped to the remaining budget: {sleep_log.read_text(encoding='utf-8')!r}",
            )
        print_pass(
            "post-install readiness absolute deadline simulation",
            "each API call and retry sleep is capped to the remaining fixed deadline",
        )
    finally:
        shutil.rmtree(temp_dir, ignore_errors=True)


def run_autoscaler_standard_node_ip_simulation(node_ip_script: str) -> None:
    temp_dir = Path(tempfile.mkdtemp(prefix="kh-render-standard-node-ip-"))
    try:
        fake_bin = temp_dir / "bin"
        state_dir = temp_dir / "state"
        fake_bin.mkdir()
        state_dir.mkdir()

        (fake_bin / "ip").write_text(
            """#!/bin/sh
set -eu
state="${KH_FAKE_IP_STATE:?}"
case "$*" in
  "-4 route get 10.0.0.1")
    file="$state/private-route"
    count=$(cat "$file" 2>/dev/null || echo 0)
    count=$((count + 1))
    echo "$count" > "$file"
    [ "$count" -gt 1 ] || exit 2
    echo "10.0.0.1 dev eth1 src 10.0.0.42"
    ;;
  "-o -4 addr show dev eth1 scope global")
    echo "3: eth1    inet 10.0.0.42/16 scope global eth1"
    ;;
  *)
    echo "unexpected ip invocation: $*" >&2
    exit 1
    ;;
esac
""",
            encoding="utf-8",
        )
        (fake_bin / "sleep").write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
        (fake_bin / "sed").write_text(
            """#!/bin/sh
set -eu
if [ "$1" = "-i" ] && [ "$2" = '/^node-ip:/d;/^"node-ip":/d' ]; then
  awk '$0 !~ /^node-ip:/ && $0 !~ /^"node-ip":/' "$3" > "$3.tmp"
  mv "$3.tmp" "$3"
  exit 0
fi
exec /usr/bin/sed "$@"
""",
            encoding="utf-8",
        )
        for path in fake_bin.iterdir():
            path.chmod(0o755)

        config_path = temp_dir / "config.yaml"
        config_path.write_text('server: https://10.0.0.10:9345\n"node-ip": "old"\n', encoding="utf-8")
        simulation_script = node_ip_script.replace("/tmp/config.yaml", str(config_path))
        simulation_script += '\n: "$KH_RENDER_STRICT_LEAK_PROBE"\n'
        env = os.environ.copy()
        env["PATH"] = f"{fake_bin}{os.pathsep}{env['PATH']}"
        env["KH_FAKE_IP_STATE"] = str(state_dir)
        env.pop("KH_RENDER_STRICT_LEAK_PROBE", None)
        result = subprocess.run(
            ["bash"],
            input=simulation_script,
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            env=env,
        )
        if result.returncode != 0:
            fail(
                "autoscaler standard node-ip simulation",
                strip_ansi((result.stdout + "\n" + result.stderr).strip()) or "simulation failed",
            )
        rendered = config_path.read_text(encoding="utf-8")
        if 'node-ip: "10.0.0.42"' not in rendered:
            fail("autoscaler standard node-ip simulation", f"private node-ip was not written: {rendered!r}")
        if "old" in rendered:
            fail("autoscaler standard node-ip simulation", f"old node-ip line was not removed: {rendered!r}")
        print_pass(
            "autoscaler standard node-ip simulation",
            "transient private route failures retry, config is written, and strict mode does not leak",
        )
    finally:
        shutil.rmtree(temp_dir, ignore_errors=True)


def run_autoscaler_standard_public_fallback_failure_simulation(node_ip_script: str) -> None:
    temp_dir = Path(tempfile.mkdtemp(prefix="kh-render-standard-node-ip-public-fallback-"))
    try:
        fake_bin = temp_dir / "bin"
        fake_bin.mkdir()

        (fake_bin / "ip").write_text(
            """#!/bin/sh
set -eu
case "$*" in
  "-4 route get 10.0.0.1")
    echo "10.0.0.1 via 172.31.1.1 dev eth0 src 203.0.113.10"
    ;;
  "-4 route show scope link")
    echo "172.31.1.1 dev eth0 proto kernel scope link src 203.0.113.10"
    ;;
  "-o -4 addr show dev eth0 scope global")
    echo "2: eth0    inet 203.0.113.10/32 scope global eth0"
    ;;
  *)
    echo "unexpected ip invocation: $*" >&2
    exit 1
    ;;
esac
""",
            encoding="utf-8",
        )
        (fake_bin / "sleep").write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
        (fake_bin / "sed").write_text(
            """#!/bin/sh
set -eu
if [ "$1" = "-i" ] && [ "$2" = '/^node-ip:/d;/^"node-ip":/d' ]; then
  awk '$0 !~ /^node-ip:/ && $0 !~ /^"node-ip":/' "$3" > "$3.tmp"
  mv "$3.tmp" "$3"
  exit 0
fi
exec /usr/bin/sed "$@"
""",
            encoding="utf-8",
        )
        for path in fake_bin.iterdir():
            path.chmod(0o755)

        config_path = temp_dir / "config.yaml"
        config_path.write_text('server: https://10.0.0.10:9345\n', encoding="utf-8")
        simulation_script = node_ip_script.replace("/tmp/config.yaml", str(config_path))
        env = os.environ.copy()
        env["PATH"] = f"{fake_bin}{os.pathsep}{env['PATH']}"
        result = subprocess.run(
            ["bash"],
            input=simulation_script,
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            env=env,
        )
        if result.returncode == 0:
            fail(
                "autoscaler standard public fallback simulation",
                f"public default-route fallback wrote config instead of failing closed: {config_path.read_text(encoding='utf-8')!r}",
            )
        rendered = config_path.read_text(encoding="utf-8")
        if "203.0.113.10" in rendered:
            fail("autoscaler standard public fallback simulation", f"public IPv4 leaked into node-ip: {rendered!r}")
        print_pass(
            "autoscaler standard public fallback simulation",
            "public default-route lookup is rejected until the private route is on-link",
        )
    finally:
        shutil.rmtree(temp_dir, ignore_errors=True)


def run_autoscaler_standard_node_ip_checks() -> None:
    standard_vars = base_render_vars()
    rendered, document = render_cloudinit_with_vars(
        standard_vars,
        REPO_ROOT / "templates/autoscaler-cloudinit.yaml.tpl",
    )
    runcmd = document.get("runcmd")
    if not isinstance(runcmd, list):
        fail("autoscaler standard node-ip cloud-init", "runcmd is not a list")
    node_ip_script = next(
        (item for item in runcmd if isinstance(item, str) and "AUTOSCALER_NODE_PRIVATE_IP" in item),
        "",
    )
    if not node_ip_script:
        fail("autoscaler standard node-ip cloud-init", "rendered runcmd has no standard node-ip script")
    if any(isinstance(item, str) and "OVERLAY_NODE_IPS" in item for item in runcmd):
        fail("autoscaler standard node-ip cloud-init", "standard render unexpectedly includes overlay node-ip script")
    bash_syntax_check("autoscaler standard node-ip cloud-init", node_ip_script)
    snippets = {
        "strict shell mode": "set -euo pipefail",
        "strict shell mode scoped": ") || exit 1",
        "private IPv4 retry loop": "for attempt in $(seq 1 60); do",
        "private route probe tolerates retry": "ip -4 route get '10.0.0.1' 2>/dev/null || true",
        "public fallback route rejection": '*" via "*) AUTOSCALER_NODE_PRIVATE_ROUTE="" ;;',
        "private node-ip fail-closed check": "could not determine private IPv4 node-ip",
        "old node-ip removal": "sed -i '/^node-ip:/d;/^\"node-ip\":/d' /tmp/config.yaml",
        "node-ip write": 'printf \'node-ip: "%s"\\n\' "$AUTOSCALER_NODE_PRIVATE_IP"',
    }
    for label, snippet in snippets.items():
        if snippet not in node_ip_script:
            fail("autoscaler standard node-ip cloud-init", f"missing {label}: {snippet}")
    if "WARN: could not determine private IPv4 node-ip" in node_ip_script:
        fail("autoscaler standard node-ip cloud-init", "private node-ip discovery still only warns")
    run_autoscaler_standard_node_ip_simulation(node_ip_script)
    run_autoscaler_standard_public_fallback_failure_simulation(node_ip_script)
    print_pass(
        "autoscaler standard node-ip cloud-init",
        "renders fail-closed private IPv4 node-ip discovery for non-overlay autoscaler nodes",
    )


def assert_health_checker_first_boot_contract() -> None:
    label = "health-checker first-boot mask"
    for template_path in (
        REPO_ROOT / "modules/host/templates/cloudinit.yaml.tpl",
        REPO_ROOT / "templates/autoscaler-cloudinit.yaml.tpl",
    ):
        _, document = render_cloudinit_with_vars(base_render_vars(), template_path)
        bootcmd = document.get("bootcmd")
        if not isinstance(bootcmd, list):
            fail(label, f"{template_path.relative_to(REPO_ROOT)} bootcmd is not a list")
        health_entries = [entry for entry in bootcmd if "health-checker.service" in str(entry)]
        if len(health_entries) != 1:
            fail(label, f"{template_path.relative_to(REPO_ROOT)} has {len(health_entries)} health-checker boot entries")
        entry = health_entries[0]
        if not isinstance(entry, list) or entry[:3] != [
            "cloud-init-per",
            "instance",
            "kube-hetzner-disable-health-checker",
        ]:
            fail(label, f"{template_path.relative_to(REPO_ROOT)} mask is not scoped to first boot: {entry!r}")
        command = " ".join(str(part) for part in entry)
        for fragment in (
            "disable --now health-checker.service",
            "mask health-checker.service",
        ):
            if fragment not in command:
                fail(label, f"{template_path.relative_to(REPO_ROOT)} is missing {fragment!r}")
    print_pass(label, "static and autoscaler nodes mask health-checker only on first boot")


def assert_static_os_update_service_ordering_contract() -> None:
    label = "static OS update service ordering"
    agents_source = normalize_hcl(AGENTS_TF.read_text(encoding="utf-8"))
    control_planes_source = normalize_hcl((REPO_ROOT / "control_planes.tf").read_text(encoding="utf-8"))
    host_source = normalize_hcl((REPO_ROOT / "modules/host/main.tf").read_text(encoding="utf-8"))
    locals_source = extract_heredoc("os_update_services_reconcile_script")
    bash_syntax_check(label, locals_source)
    required = (
        (agents_source, 'resource"terraform_data""agent_os_update_services"'),
        (agents_source, "depends_on=[terraform_data.agents]"),
        (control_planes_source, 'resource"terraform_data""control_plane_os_update_services"'),
        (control_planes_source, "terraform_data.control_planes_rke2"),
        (control_planes_source, "terraform_data.control_planes"),
        (agents_source + control_planes_source, "inline=[local.os_update_services_reconcile_script]"),
        (agents_source + control_planes_source, 'service_policy="post-kubernetes-bootstrap-v4"'),
        (locals_source, "unit_exists transactional-update.timer"),
        (locals_source, "legacy_cloud_init_masks_health_checker"),
        (locals_source, "/etc/systemd/system/health-checker.service.d/kube-hetzner-boot-marker.conf"),
        (locals_source, "/etc/systemd/system/cloud-final.service.d/kube-hetzner-health-checker.conf"),
        (locals_source, "ExecStartPost=/usr/local/sbin/kube-hetzner-restore-health-checker"),
        (locals_source, "/run/kube-hetzner-health-checker-boot-id"),
        (host_source, "cloud-final.servicefailed;recentdiagnosticsfollow:"),
        (host_source, "journalctl-ucloud-final.service-n80--no-pager"),
    )
    for source, fragment in required:
        if fragment not in source:
            fail(label, f"missing post-install ordering fragment {fragment!r}")
    if "systemctlunmaskhealth-checker.service" in host_source:
        fail(label, "the child host module still restores update services before Kubernetes bootstrap")
    if "transactional-update.timer" in host_source:
        fail(label, "the child host module still changes the update timer before Kubernetes bootstrap")
    print_pass(label, "static service restoration runs only after the root Kubernetes install resources")


def run_autoscaler_os_upgrade_timer_checks() -> None:
    label = "autoscaler OS upgrade timer cloud-init"
    timer_command = "systemctl enable --now transactional-update.timer"
    health_checker_command = "systemctl unmask health-checker.service"
    metadata_command = "METADATA_IP=169.254.169.254"
    agent_install = "/var/pre_install/install-k8s-agent.sh"

    def runcmd_for(upgrade_os: bool) -> list:
        render_vars = base_render_vars()
        render_vars["automatically_upgrade_os"] = upgrade_os
        _, document = render_cloudinit_with_vars(
            render_vars,
            REPO_ROOT / "templates/autoscaler-cloudinit.yaml.tpl",
        )
        runcmd = document.get("runcmd")
        if not isinstance(runcmd, list):
            fail(label, f"runcmd is not a list for automatically_upgrade_os={upgrade_os}")
        return runcmd

    enabled = runcmd_for(True)

    def index_of(runcmd: list, needle: str) -> int:
        for position, item in enumerate(runcmd):
            if isinstance(item, str) and needle in item:
                return position
            if isinstance(item, list) and any(needle in part for part in item):
                return position
        return -1

    timer_index = index_of(enabled, timer_command)
    if timer_index < 0:
        fail(label, "autoscaler nodes never re-enable transactional-update.timer")
    metadata_index = index_of(enabled, metadata_command)
    if metadata_index != len(enabled) - 1:
        fail(label, "the fail-closed metadata probe must be the last runcmd entry")
    if timer_index >= metadata_index:
        fail(label, "the update policy must be restored before the final metadata probe")

    health_checker_index = index_of(enabled, health_checker_command)
    if health_checker_index != timer_index:
        fail(label, "health-checker and the update timer must be restored atomically")

    agent_index = index_of(enabled, agent_install)
    if agent_index < 0:
        fail(label, "rendered runcmd has no agent install entry")
    if timer_index < agent_index:
        fail(label, "re-enabling the timer must not race the Kubernetes bootstrap")

    disabled = runcmd_for(False)
    if index_of(disabled, timer_command) >= 0:
        fail(label, "automatically_upgrade_os = false must not re-enable the timer")
    disabled_metadata_index = index_of(disabled, metadata_command)
    if disabled_metadata_index != len(disabled) - 1:
        fail(label, "the disabled-update render must still run the metadata probe last")
    if index_of(disabled, health_checker_command) >= disabled_metadata_index:
        fail(label, "health-checker must be restored even when automatic updates are disabled")

    policy_script = enabled[timer_index]
    if not isinstance(policy_script, str):
        fail(label, "final update-policy runcmd entry is not a shell script")
    bash_syntax_check(label, policy_script)
    if "|| true" in policy_script:
        fail(label, "update-policy restoration must not suppress systemd failures")
    if not policy_script.strip().startswith("("):
        fail(label, "strict shell options must be scoped to the update-policy subshell")
    for fragment in ('KH_UPDATE_POLICY_STATUS=$?', 'exit "$KH_UPDATE_POLICY_STATUS"'):
        if fragment not in policy_script:
            fail(label, f"update-policy restoration does not propagate failure via {fragment!r}")

    temp_dir = Path(tempfile.mkdtemp(prefix="kh-update-policy-"))
    try:
        systemctl = temp_dir / "systemctl"
        systemctl.write_text(
            """#!/bin/sh
if [ "$1" = "list-unit-files" ]; then
  if [ "${KH_UNITS_MISSING:-0}" = "0" ]; then
    printf '%s enabled\n' "$3"
  fi
  exit 0
fi
if [ "${KH_FAIL_TIMER:-0}" = "1" ] && [ "$*" = "enable --now transactional-update.timer" ]; then
  exit 1
fi
exit 0
""",
            encoding="utf-8",
        )
        systemctl.chmod(0o755)
        env = os.environ.copy()
        env["PATH"] = f"{temp_dir}{os.pathsep}{env['PATH']}"
        env["KH_FAIL_TIMER"] = "1"
        failed = subprocess.run(
            ["bash"],
            input=policy_script + "\nprintf 'later command ran\\n'\n",
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            env=env,
        )
        if failed.returncode == 0:
            fail(label, "a failed timer restore was silently accepted")
        if "later command ran" in failed.stdout:
            fail(label, "a failed timer restore allowed later cloud-init commands to run")

        missing_env = env.copy()
        missing_env["KH_FAIL_TIMER"] = "0"
        missing_env["KH_UNITS_MISSING"] = "1"
        missing = subprocess.run(
            ["bash"],
            input=policy_script,
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            env=missing_env,
        )
        if missing.returncode != 0:
            fail(label, f"custom snapshots without update units failed: {missing.stderr}")
    finally:
        shutil.rmtree(temp_dir, ignore_errors=True)

    print_pass(
        label,
        "restores boot health checks after agent install and enforces the requested update policy",
    )


def run_metadata_route_repair_checks() -> None:
    label = "Hetzner metadata route repair"
    script = extract_heredoc("metadata_route_repair_script")
    bash_syntax_check(label, script)

    temp_dir = Path(tempfile.mkdtemp(prefix="kh-metadata-route-"))
    try:
        fake_bin = temp_dir / "bin"
        fake_bin.mkdir()
        log_path = temp_dir / "mutations.log"
        (fake_bin / "ip").write_text(
            """#!/bin/sh
set -eu
case "$*" in
  "-4 route get 172.31.1.1")
    case "${KH_ROUTE_MODE:-direct}" in
      direct|stale|nm-down) echo "172.31.1.1 dev eth0 src 203.0.113.10" ;;
      indirect) echo "172.31.1.1 via 10.0.0.1 dev eth1 src 10.0.0.2" ;;
      none) exit 2 ;;
      no-public-address) echo "172.31.1.1 dev eth0" ;;
    esac
    ;;
  "-o -4 addr show dev eth0 scope global")
    [ "${KH_ROUTE_MODE:-direct}" = "no-public-address" ] || echo "2: eth0 inet 203.0.113.10/32 scope global eth0"
    ;;
  "-4 route replace 169.254.169.254/32 via 172.31.1.1 dev eth0 onlink metric 100")
    printf 'ip-replace %s\n' "$*" >> "$KH_ROUTE_LOG"
    ;;
  "-4 route get 169.254.169.254")
    echo "169.254.169.254 via 172.31.1.1 dev eth0 src 203.0.113.10"
    ;;
  *)
    echo "unexpected ip invocation: $*" >&2
    exit 1
    ;;
esac
""",
            encoding="utf-8",
        )
        (fake_bin / "systemctl").write_text(
            """#!/bin/sh
[ "${KH_ROUTE_MODE:-direct}" != "nm-down" ]
""",
            encoding="utf-8",
        )
        (fake_bin / "nmcli").write_text(
            """#!/bin/sh
set -eu
case "$*" in
  "-g GENERAL.CON-UUID device show eth0") echo "11111111-2222-3333-4444-555555555555" ;;
  "-g ipv4.routes connection show 11111111-2222-3333-4444-555555555555")
    [ "${KH_ROUTE_MODE:-direct}" = "stale" ] && echo "192.0.2.0/24 172.31.1.1 50, 169.254.169.254/32 10.0.0.1 400" || true
    ;;
  connection\\ modify*|device\\ reapply*) printf 'nmcli %s\n' "$*" >> "$KH_ROUTE_LOG" ;;
  *) echo "unexpected nmcli invocation: $*" >&2; exit 1 ;;
esac
""",
            encoding="utf-8",
        )
        (fake_bin / "curl").write_text(
            """#!/bin/sh
case "$*" in
  *--interface*) exit 0 ;;
esac
case "${KH_ROUTE_MODE:-healthy}" in
  healthy) exit 0 ;;
  transient)
    ATTEMPT=$(cat "$KH_ROUTE_CURL_COUNT" 2>/dev/null || printf '0')
    ATTEMPT=$((ATTEMPT + 1))
    printf '%s\n' "$ATTEMPT" > "$KH_ROUTE_CURL_COUNT"
    [ "$ATTEMPT" -ge 3 ]
    ;;
  *) exit 1 ;;
esac
""",
            encoding="utf-8",
        )
        (fake_bin / "sleep").write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
        for path in fake_bin.iterdir():
            path.chmod(0o755)

        def simulate(mode: str) -> tuple[subprocess.CompletedProcess[str], str]:
            log_path.write_text("", encoding="utf-8")
            curl_count_path = temp_dir / "curl-count"
            curl_count_path.unlink(missing_ok=True)
            env = os.environ.copy()
            env["PATH"] = f"{fake_bin}{os.pathsep}{env['PATH']}"
            env["KH_ROUTE_MODE"] = mode
            env["KH_ROUTE_LOG"] = str(log_path)
            env["KH_ROUTE_CURL_COUNT"] = str(curl_count_path)
            result = subprocess.run(
                ["bash"],
                input=script,
                text=True,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                env=env,
            )
            return result, log_path.read_text(encoding="utf-8")

        healthy, healthy_log = simulate("healthy")
        if healthy.returncode != 0 or healthy_log:
            fail(label, f"healthy metadata path must not mutate routes; rc={healthy.returncode}, mutations={healthy_log!r}")

        transient, transient_log = simulate("transient")
        if transient.returncode != 0 or transient_log:
            fail(label, f"transient metadata failure must recover without route mutation; rc={transient.returncode}, mutations={transient_log!r}")

        direct, direct_log = simulate("stale")
        if direct.returncode != 0:
            fail(label, f"direct public route simulation failed: {direct.stderr}")
        required_mutations = (
            "-ipv4.routes 169.254.169.254/32 10.0.0.1 400",
            "+ipv4.routes 169.254.169.254/32 172.31.1.1 100",
            "device reapply eth0",
            "ip-replace",
        )
        missing = [item for item in required_mutations if item not in direct_log]
        if missing:
            fail(label, f"direct route did not converge stale state: missing {missing!r} in {direct_log!r}")

        for mode in ("indirect", "none", "no-public-address"):
            result, mutation_log = simulate(mode)
            if result.returncode != 0 or mutation_log:
                fail(label, f"{mode} path must skip safely; rc={result.returncode}, mutations={mutation_log!r}")

        nm_down, _ = simulate("nm-down")
        if nm_down.returncode == 0 or "NetworkManager is not active" not in nm_down.stderr:
            fail(label, "supported public nodes must fail visibly when route persistence is unavailable")
    finally:
        shutil.rmtree(temp_dir, ignore_errors=True)

    print_pass(label, "repairs only directly connected public IPv4 nodes and converges stale profile state")


def run_autoscaler_tailscale_bootstrap_scope_checks() -> None:
    tailscale_vars = base_render_vars()
    tailscale_vars["tailscale_bootstrap_script"] = """set -euo pipefail
trap 'true' EXIT
cat >/tmp/kh-tailscale-scope-check <<'EOF'
tailscale heredoc payload
EOF
"""
    _, document = render_cloudinit_with_vars(
        tailscale_vars,
        REPO_ROOT / "templates/autoscaler-cloudinit.yaml.tpl",
    )
    runcmd = document.get("runcmd")
    if not isinstance(runcmd, list):
        fail("autoscaler Tailscale bootstrap cloud-init", "runcmd is not a list")
    tailscale_script = next(
        (item for item in runcmd if isinstance(item, str) and "kh-tailscale-scope-check" in item),
        "",
    )
    if not tailscale_script:
        fail("autoscaler Tailscale bootstrap cloud-init", "rendered runcmd has no Tailscale bootstrap script")
    bash_syntax_check("autoscaler Tailscale bootstrap cloud-init", tailscale_script)
    if ") || exit 1" not in tailscale_script:
        fail("autoscaler Tailscale bootstrap cloud-init", "Tailscale bootstrap strict mode is not subshell-scoped")
    print_pass(
        "autoscaler Tailscale bootstrap cloud-init",
        "wraps Tailscale strict mode without breaking heredoc syntax",
    )


def run_helm_checks(scratch: TerraformScratch) -> None:
    rendered: dict[str, Any] = {}
    for local_name in HELM_VALUE_LOCALS:
        body = extract_heredoc(local_name)
        path = scratch.write_template(local_name, body)
        if body.strip() == "":
            print_pass(local_name, "empty values document is allowed by the contract")
            continue
        document = scratch.render_yaml(path)
        rendered[local_name] = document
        print_pass(local_name, "yamldecode accepted rendered Helm values")

    for local_name, path in INGRESS_ASSERTIONS.items():
        assert_lb_annotation(local_name, rendered[local_name], path)

    assert_cilium_shape("cilium_values_default", rendered["cilium_values_default"])

    cilium_body = extract_heredoc("cilium_values_default")
    mutated = cilium_body.replace("\nroutingMode:", "\n  routingMode:", 1)
    if mutated == cilium_body:
        fail("cilium historical mutation", "could not inject routingMode indentation mutation")
    mutated_path = scratch.write_template("cilium_values_default_mutated", mutated)
    try:
        mutated_doc = scratch.render_yaml(mutated_path)
        assert_cilium_shape("cilium_values_default_mutated", mutated_doc)
    except HarnessFailure as exc:
        print_pass(
            "cilium historical mutation",
            f"temp-only routingMode indentation mutation failed as expected ({str(exc).splitlines()[0]})",
        )
    else:
        fail("cilium historical mutation", "mutated Cilium values unexpectedly passed")


def run_cloudinit_checks(scratch: TerraformScratch) -> None:
    templates = [
        REPO_ROOT / "modules/host/templates/cloudinit.yaml.tpl",
        REPO_ROOT / "templates/autoscaler-cloudinit.yaml.tpl",
        REPO_ROOT / "templates/nat-router-cloudinit.yaml.tpl",
    ]
    for template_path in templates:
        document = scratch.render_yaml(template_path)
        if not isinstance(document, dict):
            fail(str(template_path.relative_to(REPO_ROOT)), "decoded cloud-init is not a mapping")
        for key in ("write_files", "runcmd"):
            if key not in document:
                fail(str(template_path.relative_to(REPO_ROOT)), f"missing {key}")
        print_pass(str(template_path.relative_to(REPO_ROOT)), "yamldecode accepted cloud-init structure")

        if template_path.name == "nat-router-cloudinit.yaml.tpl":
            users = document.get("users")
            if not isinstance(users, list) or not users:
                fail(str(template_path.relative_to(REPO_ROOT)), "missing users[0]")
            keys = users[0].get("ssh_authorized_keys")
        else:
            keys = document.get("ssh_authorized_keys")
        if keys != [RENDER_SSH_AUTHORIZED_KEY]:
            fail(
                str(template_path.relative_to(REPO_ROOT)),
                f"authorized keys decoded to {keys!r}",
            )
        print_pass(
            str(template_path.relative_to(REPO_ROOT)),
            "authorized key list decodes to the expected single-line key",
        )

        if template_path.name != "nat-router-cloudinit.yaml.tpl":
            write_files = document.get("write_files")
            if not isinstance(write_files, list):
                fail(str(template_path.relative_to(REPO_ROOT)), "write_files is not a list")
            managed_key_files = [
                item
                for item in write_files
                if isinstance(item, dict)
                and item.get("path") == "/etc/kube-hetzner/managed-authorized-keys"
            ]
            if len(managed_key_files) != 1:
                fail(
                    str(template_path.relative_to(REPO_ROOT)),
                    f"expected one effective managed-key file, got {len(managed_key_files)}",
                )
            managed_content = base64.b64decode(
                str(managed_key_files[0].get("content", "")), validate=True
            ).decode("utf-8")
            if managed_content != f"{RENDER_SSH_AUTHORIZED_KEY}\n":
                fail(
                    str(template_path.relative_to(REPO_ROOT)),
                    f"managed SSH key content was {managed_content!r}",
                )

            runcmd = document.get("runcmd")
            if not isinstance(runcmd, list):
                fail(str(template_path.relative_to(REPO_ROOT)), "runcmd is not a list")
            metadata_scripts = [
                item
                for item in runcmd
                if isinstance(item, str) and "METADATA_IP=169.254.169.254" in item
            ]
            if len(metadata_scripts) != 1:
                fail(
                    str(template_path.relative_to(REPO_ROOT)),
                    f"expected one rendered metadata repair block, got {len(metadata_scripts)}",
                )
            metadata_script = metadata_scripts[0]
            if runcmd[-1] != metadata_script:
                fail(
                    str(template_path.relative_to(REPO_ROOT)),
                    "fail-closed metadata repair must be the final cloud-init command",
                )
            bash_syntax_check(
                f"{template_path.relative_to(REPO_ROOT)} metadata repair",
                metadata_script,
            )
            if not metadata_script.lstrip().startswith("(") or ") || exit 1" not in metadata_script:
                fail(
                    str(template_path.relative_to(REPO_ROOT)),
                    "metadata repair must be scoped and fail the final command visibly",
                )
            key_reconcile = [
                item
                for item in runcmd
                if isinstance(item, list)
                and item
                and item[0] == "/usr/local/sbin/kube-hetzner-reconcile-authorized-keys"
            ]
            if len(key_reconcile) != 1:
                fail(
                    str(template_path.relative_to(REPO_ROOT)),
                    "missing first-boot SSH key identity reconciliation",
                )
            print_pass(
                str(template_path.relative_to(REPO_ROOT)),
                "renders effective SSH keys and runs scoped metadata repair last",
            )


def node_annotation_write_files(scratch: TerraformScratch) -> list[dict[str, str]]:
    annotations = {
        "node.longhorn.io/default-disks-config": '[{"path":"/var/lib/longhorn","allowScheduling":true}]',
        "example.com/storage-tier": "fast local disk",
    }
    payload = "\n".join(
        f"{base64.b64encode(key.encode()).decode()} {base64.b64encode(value.encode()).decode()}"
        for key, value in sorted(annotations.items())
    )
    return [
        {
            "path": "/etc/kube-hetzner/node-annotations.b64",
            "owner": "root:root",
            "permissions": "0600",
            "encoding": "gzip+base64",
            "content": base64.b64encode(gzip.compress(f"{payload}\n".encode())).decode(),
        },
        {
            "path": "/usr/local/bin/kh-annotate-node.sh",
            "owner": "root:root",
            "permissions": "0755",
            "content": scratch.render_string(
                scratch.write_template(
                    "node_annotations_apply_script_cloudinit",
                    extract_heredoc("node_annotations_apply_script"),
                )
            ),
        },
        {
            "path": "/etc/systemd/system/kh-annotate-node.service",
            "owner": "root:root",
            "permissions": "0644",
            "content": extract_heredoc("node_annotations_systemd_unit"),
        },
    ]


def render_cloudinit_with_vars(render_vars: dict[str, Any], template_path: Path) -> tuple[str, Any]:
    temp_dir = Path(tempfile.mkdtemp(prefix="kh-render-annotations-"))
    try:
        scratch = TerraformScratch(temp_dir, render_vars)
        return scratch.render_string(template_path), scratch.render_yaml(template_path)
    finally:
        shutil.rmtree(temp_dir, ignore_errors=True)


def assert_node_annotation_payload(name: str, document: Any, rendered: str) -> None:
    if not isinstance(document, dict):
        fail(name, "decoded cloud-init is not a mapping")

    write_files = document.get("write_files")
    if not isinstance(write_files, list):
        fail(name, "write_files is not a list")

    by_path = {
        entry.get("path"): entry
        for entry in write_files
        if isinstance(entry, dict) and isinstance(entry.get("path"), str)
    }
    for path in (
        "/etc/kube-hetzner/node-annotations.b64",
        "/usr/local/bin/kh-annotate-node.sh",
        "/etc/systemd/system/kh-annotate-node.service",
    ):
        if path not in by_path:
            fail(name, f"missing annotation write_files entry {path}")

    payload_entry = by_path["/etc/kube-hetzner/node-annotations.b64"]
    if payload_entry.get("encoding") != "gzip+base64":
        fail(name, "annotation payload file is not gzip+base64-encoded")
    payload = gzip.decompress(base64.b64decode(str(payload_entry["content"]))).decode()
    decoded = {}
    for line in payload.splitlines():
        key_b64, value_b64 = line.split(" ", 1)
        decoded[base64.b64decode(key_b64).decode()] = base64.b64decode(value_b64).decode()

    if decoded != {
        "example.com/storage-tier": "fast local disk",
        "node.longhorn.io/default-disks-config": '[{"path":"/var/lib/longhorn","allowScheduling":true}]',
    }:
        fail(name, f"decoded annotation payload was {decoded!r}")

    script = str(by_path["/usr/local/bin/kh-annotate-node.sh"].get("content", ""))
    unit = str(by_path["/etc/systemd/system/kh-annotate-node.service"].get("content", ""))
    if "/var/lib/rancher/k3s/agent/kubelet.kubeconfig" not in script:
        fail(name, "script does not reference the k3s kubelet kubeconfig")
    if "/var/lib/rancher/rke2/agent/kubelet.kubeconfig" not in script:
        fail(name, "script does not reference the rke2 kubelet kubeconfig")
    if "--overwrite" not in script or 'node "$node_name"' not in script:
        fail(name, "script does not annotate the local node with overwrite")
    if "WantedBy=k3s.service k3s-agent.service rke2-server.service rke2-agent.service" not in unit:
        fail(name, "systemd unit is not wanted by the k3s/rke2 node services")

    runcmd = document.get("runcmd")
    if not isinstance(runcmd, list):
        fail(name, "runcmd is not a list")
    if "systemctl enable kh-annotate-node.service" not in runcmd:
        fail(name, "runcmd does not enable the annotation unit")
    if "systemctl enable --now kh-annotate-node.service" in runcmd:
        fail(name, "runcmd starts the annotation unit too early")

    for raw in (
        "node.longhorn.io/default-disks-config",
        '[{"path":"/var/lib/longhorn","allowScheduling":true}]',
    ):
        if raw in rendered:
            fail(name, f"raw annotation text leaked into rendered cloud-init: {raw}")

    print_pass(name, "annotation payload, script, unit, and enable-only runcmd render correctly")


def run_node_annotation_cloudinit_checks(scratch: TerraformScratch) -> None:
    templates = [
        REPO_ROOT / "modules/host/templates/cloudinit.yaml.tpl",
        REPO_ROOT / "templates/autoscaler-cloudinit.yaml.tpl",
    ]
    for template_path in templates:
        rendered, _ = render_cloudinit_with_vars(base_render_vars(), template_path)
        for forbidden in ("kh-annotate-node", "node-annotations.b64"):
            if forbidden in rendered:
                fail(
                    f"node annotations empty {template_path.relative_to(REPO_ROOT)}",
                    f"empty annotation map rendered {forbidden}",
                )
        print_pass(
            f"node annotations empty {template_path.relative_to(REPO_ROOT)}",
            "empty annotation map renders no annotation unit or payload",
        )

    write_files = node_annotation_write_files(scratch)
    runcmd = ["systemctl daemon-reload", "systemctl enable kh-annotate-node.service"]

    host_vars = base_render_vars()
    host_vars["cloudinit_write_files_extra"] = write_files
    host_vars["cloudinit_runcmd_extra"] = runcmd
    rendered, document = render_cloudinit_with_vars(
        host_vars,
        REPO_ROOT / "modules/host/templates/cloudinit.yaml.tpl",
    )
    assert_node_annotation_payload("node annotations host cloud-init", document, rendered)

    autoscaler_vars = base_render_vars()
    autoscaler_vars["cloudinit_write_files_common"] += scratch.yamlencode(write_files)
    autoscaler_vars["cloudinit_runcmd_common"] += scratch.yamlencode(runcmd)
    rendered, document = render_cloudinit_with_vars(
        autoscaler_vars,
        REPO_ROOT / "templates/autoscaler-cloudinit.yaml.tpl",
    )
    assert_node_annotation_payload("node annotations autoscaler cloud-init", document, rendered)


def run_autoscaler_overlay_node_ip_checks() -> None:
    overlay_vars = base_render_vars()
    overlay_vars.update(
        {
            "cluster_has_ipv4": True,
            "cluster_has_ipv6": True,
            "multinetwork_public_overlay_enabled": True,
            "multinetwork_transport_ipv4_enabled": True,
            "multinetwork_transport_ipv6_enabled": True,
        }
    )
    rendered, document = render_cloudinit_with_vars(
        overlay_vars,
        REPO_ROOT / "templates/autoscaler-cloudinit.yaml.tpl",
    )
    runcmd = document.get("runcmd")
    if not isinstance(runcmd, list):
        fail("autoscaler overlay dual-stack cloud-init", "runcmd is not a list")
    overlay_script = next(
        (item for item in runcmd if isinstance(item, str) and "OVERLAY_NODE_IPS" in item),
        "",
    )
    if not overlay_script:
        fail("autoscaler overlay dual-stack cloud-init", "rendered runcmd has no overlay node-ip script")
    if any(isinstance(item, str) and "AUTOSCALER_NODE_PRIVATE_IP" in item for item in runcmd):
        fail("autoscaler overlay dual-stack cloud-init", "overlay render unexpectedly includes standard node-ip script")
    bash_syntax_check("autoscaler overlay dual-stack cloud-init", overlay_script)
    snippets = {
        "strict shell mode": "set -euo pipefail",
        "strict shell mode scoped": ") || exit 1",
        "IPv4 retry loop": "for attempt in $(seq 1 60); do",
        "IPv4 route probe tolerates retry": "ip -4 route get 172.31.1.1 2>/dev/null | route_dev || true",
        "IPv6 route probe tolerates retry": "ip -6 route show default 2>/dev/null | route_dev || true",
        "IPv4 fail-closed check": "requires a public IPv4 address",
        "IPv6 fail-closed check": "requires a public IPv6 address",
        "IPv4 cluster-family node-ip assignment": 'OVERLAY_NODE_IPS="$PUB4_IP"',
        "IPv6 cluster-family node-ip append": 'OVERLAY_NODE_IPS="$OVERLAY_NODE_IPS,$PUB6_IP"',
        "transport-family node-external-ip assignment": 'OVERLAY_NODE_EXTERNAL_IPS="$PUB4_IP"',
        "transport-family node-external-ip append": 'OVERLAY_NODE_EXTERNAL_IPS="$OVERLAY_NODE_EXTERNAL_IPS,$PUB6_IP"',
        "node-ip write": 'printf \'node-ip: "%s"\\n\' "$OVERLAY_NODE_IPS"',
        "node-external-ip write": 'printf \'node-external-ip: "%s"\\n\' "$OVERLAY_NODE_EXTERNAL_IPS"',
        "old node-ip removal": 'sed -i \'/^node-ip:/d;/^"node-ip":/d;/^node-external-ip:/d;/^"node-external-ip":/d\' /tmp/config.yaml',
    }
    for label, snippet in snippets.items():
        if snippet not in overlay_script:
            fail("autoscaler overlay dual-stack cloud-init", f"missing {label}: {snippet}")
    if "WARN: cilium_public_overlay could not determine a public node IP" in overlay_script:
        fail("autoscaler overlay dual-stack cloud-init", "partial public node-ip discovery still only warns")
    run_autoscaler_overlay_retry_simulation(overlay_script)
    print_pass(
        "autoscaler overlay dual-stack cloud-init",
        "renders fail-closed IPv4/IPv6 discovery before writing node-ip and node-external-ip",
    )


def split_yaml_documents(manifest: str) -> list[str]:
    documents: list[str] = []
    current: list[str] = []
    for line in manifest.splitlines():
        if line.strip() == "---":
            if any(candidate.strip() for candidate in current):
                documents.append("\n".join(current) + "\n")
            current = []
            continue
        current.append(line)
    if any(candidate.strip() for candidate in current):
        documents.append("\n".join(current) + "\n")
    return documents


def run_autoscaler_manifest_checks(scratch: TerraformScratch) -> None:
    extra_args = [
        "--scan-interval=10s",
        "--node-group-auto-discovery=label:kh=render # not yaml comment",
    ]
    render_vars = {
        "autoscaler_name": "cluster-autoscaler",
        "leader_election_resource_name": "cluster-autoscaler",
        "metrics_node_port": 30085,
        "cloudinit_config": "cmVuZGVy",
        "ca_image": "registry.k8s.io/autoscaling/cluster-autoscaler",
        "ca_version": "v1.32.0",
        "ca_replicas": 1,
        "ca_resource_limits": True,
        "ca_resources": {
            "limits": {"cpu": "100m", "memory": "300Mi"},
            "requests": {"cpu": "100m", "memory": "300Mi"},
        },
        "cluster_autoscaler_extra_args_yaml": scratch.yamlencode(extra_args),
        "cluster_autoscaler_tolerations": [],
        "cluster_autoscaler_log_level": 4,
        "cluster_autoscaler_log_to_stderr": True,
        "cluster_autoscaler_stderr_threshold": "INFO",
        "cluster_autoscaler_server_creation_timeout": "",
        "ssh_key": "123",
        "ipv4_subnet_id": "456",
        "snapshot_id": "789",
        "cluster_config": "e30=",
        "cluster_config_sha256": "abc123",
        "firewall_id": "321",
        "cluster_name": "render-",
        "node_pools": [
            {
                "min_nodes": 0,
                "max_nodes": 3,
                "server_type": "cpx21",
                "location": "nbg1",
                "name": "agent",
            }
        ],
        "enable_ipv4": True,
        "enable_ipv6": False,
    }

    path = scratch.write_template(
        "autoscaler_manifest",
        (REPO_ROOT / "templates/autoscaler.yaml.tpl").read_text(encoding="utf-8"),
    )
    (scratch.root / "autoscaler_manifest.tf").write_text(
        "\n".join(
            [
                "locals {",
                "  autoscaler_manifest_vars = jsondecode(<<JSON",
                hcl_json(render_vars),
                "JSON",
                "  )",
                "}",
                "",
            ]
        ),
        encoding="utf-8",
    )
    manifest = scratch.console(
        f"jsonencode(templatefile({hcl_string(path)}, local.autoscaler_manifest_vars))"
    )
    rendered = json.loads(json.loads(manifest))
    documents = [
        scratch.decode_yaml_string(document)
        for document in split_yaml_documents(rendered)
    ]
    deployment = next(
        (
            document
            for document in documents
            if isinstance(document, dict) and document.get("kind") == "Deployment"
        ),
        None,
    )
    if deployment is None:
        fail("autoscaler extra args", "rendered manifest has no Deployment document")
    containers = nested_get(
        deployment,
        ("spec", "template", "spec", "containers"),
    )
    if not isinstance(containers, list) or not containers:
        fail("autoscaler extra args", "Deployment has no containers")
    command = containers[0].get("command")
    if not isinstance(command, list):
        fail("autoscaler extra args", "Deployment container command is not a list")
    if command[-2:] != extra_args:
        fail("autoscaler extra args", f"decoded extra args tail was {command[-2:]!r}")
    print_pass("autoscaler extra args", "YAML-sensitive extra args decode as exact command list items")

    # Evaluate the caller's expressions so NAT overrides use production code.
    source = (REPO_ROOT / "autoscaler-agents.tf").read_text(encoding="utf-8")
    public_flags = {}
    for name in ("enable_ipv4", "enable_ipv6"):
        matches = re.findall(rf"^\s*{name}\s*=\s*(.+)$", source, re.MULTILINE)
        if len(matches) != 1:
            fail("autoscaler firewall", f"expected one {name} assignment")
        public_flags[name] = matches[0]
    flags = ", ".join(f"{name} = {expression}" for name, expression in public_flags.items())

    for nat in (False, True):
        for ipv4 in (False, True):
            for ipv6 in (False, True):
                label = f"autoscaler firewall (ipv4={ipv4}, ipv6={ipv6}, nat={nat})"
                (scratch.root / "autoscaler_network.tf.json").write_text(json.dumps({
                    "variable": {
                        "autoscaler_enable_public_ipv4": {"default": ipv4},
                        "autoscaler_enable_public_ipv6": {"default": ipv6},
                    },
                    "locals": {"use_nat_router": nat},
                }), encoding="utf-8")
                encoded = scratch.console(
                    'jsonencode([for document in split("\\n---\\n", templatefile('
                    f'{hcl_string(path)}, merge(local.autoscaler_manifest_vars, {{{flags}}}))) '
                    ': yamldecode(document)])'
                )
                documents = json.loads(json.loads(encoded))
                deployment = next(doc for doc in documents if doc["kind"] == "Deployment")
                entries = deployment["spec"]["template"]["spec"]["containers"][0]["env"]
                env = {entry["name"]: entry.get("value") for entry in entries}
                if len(env) != len(entries):
                    fail(label, "duplicate environment variable names")
                effective_ipv4, effective_ipv6 = ipv4 and not nat, ipv6 and not nat
                expected = {
                    "HCLOUD_PUBLIC_IPV4": str(effective_ipv4).lower(),
                    "HCLOUD_PUBLIC_IPV6": str(effective_ipv6).lower(),
                    "HCLOUD_NETWORK": render_vars["ipv4_subnet_id"],
                }
                for name, value in expected.items():
                    if env.get(name) != value:
                        fail(label, f"expected {name}={value!r}, got {env.get(name)!r}")
                if effective_ipv4 or effective_ipv6:
                    if env.get("HCLOUD_FIREWALL") != render_vars["firewall_id"]:
                        fail(label, "public nodes must retain the configured firewall")
                elif "HCLOUD_FIREWALL" in env:
                    fail(label, "private-only nodes must omit HCLOUD_FIREWALL")
                print_pass(label, "effective public flags and firewall match")


def run_kubeconfig_checks(scratch: TerraformScratch) -> None:
    cert_blob = "ZGVmYXVsdAdefaultXYZ"
    kubeconfig_sample = """apiVersion: v1
kind: Config
clusters:
- name: default
  cluster:
    server: https://127.0.0.1:6443
    certificate-authority-data: ZGVmYXVsdAdefaultXYZ
contexts:
- name: default
  context:
    cluster: default
    user: default
current-context: default
users:
- name: default
  user:
    client-certificate-data: Y2xpZW50ZGVmYXVsdAdefaultXYZ
    client-key-data: a2V5ZGVmYXVsdAdefaultXYZ
"""
    (scratch.root / "kubeconfig_check.tf").write_text(
        "\n".join(
            [
                "locals {",
                f"  kubeconfig_check_sample = {hcl_string(kubeconfig_sample)}",
                '  kubeconfig_check_cluster_name = "mycluster"',
                '  kubeconfig_check_server = "https://203.0.113.10:6443"',
                "  kubeconfig_check_raw = yamldecode(local.kubeconfig_check_sample)",
                "  kubeconfig_check_rewritten = merge(local.kubeconfig_check_raw, {",
                "    clusters = [",
                "      for index, cluster in local.kubeconfig_check_raw[\"clusters\"] : index == 0 ? merge(cluster, {",
                "        name = cluster[\"name\"] == \"default\" ? local.kubeconfig_check_cluster_name : cluster[\"name\"]",
                "        cluster = merge(cluster[\"cluster\"], {",
                "          server = local.kubeconfig_check_server",
                "        })",
                "      }) : cluster",
                "    ]",
                "    contexts = [",
                "      for index, context in local.kubeconfig_check_raw[\"contexts\"] : index == 0 ? merge(context, {",
                "        name = context[\"name\"] == \"default\" ? local.kubeconfig_check_cluster_name : context[\"name\"]",
                "        context = merge(context[\"context\"], {",
                "          cluster = context[\"context\"][\"cluster\"] == \"default\" ? local.kubeconfig_check_cluster_name : context[\"context\"][\"cluster\"]",
                "          user    = context[\"context\"][\"user\"] == \"default\" ? local.kubeconfig_check_cluster_name : context[\"context\"][\"user\"]",
                "        })",
                "      }) : context",
                "    ]",
                "    users = [",
                "      for index, user in local.kubeconfig_check_raw[\"users\"] : index == 0 ? merge(user, {",
                "        name = user[\"name\"] == \"default\" ? local.kubeconfig_check_cluster_name : user[\"name\"]",
                "      }) : user",
                "    ]",
                "    \"current-context\" = local.kubeconfig_check_raw[\"current-context\"] == \"default\" ? local.kubeconfig_check_cluster_name : local.kubeconfig_check_raw[\"current-context\"]",
                "  })",
                "}",
                "",
            ]
        ),
        encoding="utf-8",
    )

    encoded = scratch.console("jsonencode(local.kubeconfig_check_rewritten)")
    rewritten = json.loads(json.loads(encoded))
    if rewritten["clusters"][0]["name"] != "mycluster":
        fail("kubeconfig structural rewrite", "cluster name was not rewritten")
    if rewritten["contexts"][0]["name"] != "mycluster":
        fail("kubeconfig structural rewrite", "context name was not rewritten")
    if rewritten["users"][0]["name"] != "mycluster":
        fail("kubeconfig structural rewrite", "user name was not rewritten")
    if rewritten["contexts"][0]["context"]["cluster"] != "mycluster":
        fail("kubeconfig structural rewrite", "context cluster reference was not rewritten")
    if rewritten["contexts"][0]["context"]["user"] != "mycluster":
        fail("kubeconfig structural rewrite", "context user reference was not rewritten")
    if rewritten["current-context"] != "mycluster":
        fail("kubeconfig structural rewrite", "current-context was not rewritten")
    if rewritten["clusters"][0]["cluster"]["server"] != "https://203.0.113.10:6443":
        fail("kubeconfig structural rewrite", "cluster server was not rewritten")
    if rewritten["clusters"][0]["cluster"]["certificate-authority-data"] != cert_blob:
        fail("kubeconfig structural rewrite", "certificate-authority-data was mutated")

    print_pass(
        "kubeconfig structural rewrite",
        "renamed only kubeconfig identity fields and preserved certificate data containing defaultXYZ",
    )


def run_shell_checks(scratch: TerraformScratch) -> None:
    required_standalone_scripts = {
        "k3s_config_update_script",
        "rke2_config_update_script",
        "secrets_encryption_install_script",
    }
    for template_path in sorted((REPO_ROOT / "templates").glob("*.sh.tpl")):
        script = scratch.render_string(template_path)
        bash_syntax_check(str(template_path.relative_to(REPO_ROOT)), script)

    for name, body in sorted(discover_local_scripts().items()):
        path = scratch.write_template(name, body)
        try:
            script = scratch.render_string(path)
        except HarnessFailure as exc:
            if name in required_standalone_scripts:
                fail(name, f"required standalone render unavailable: {str(exc).splitlines()[0]}")
            print_skip(name, f"standalone render unavailable: {str(exc).splitlines()[0]}")
            continue
        bash_syntax_check(name, script)


def assert_control_plane_delete_protection_contract() -> None:
    cp_tf = (REPO_ROOT / "control_planes.tf").read_text(encoding="utf-8")
    cp_block_start = cp_tf.index('module "control_planes" {')
    cp_block_end = cp_tf.index("\n}\n", cp_block_start)
    cp_block = cp_tf[cp_block_start:cp_block_end]
    if "delete_protection" not in cp_block or "each.value.delete_protection" not in cp_block:
        fail("control_plane delete_protection", 'module "control_planes" must pass delete_protection = each.value.delete_protection')

    locals_src = LOCALS_TF.read_text(encoding="utf-8")
    for block_name in (
        "control_plane_nodes_from_integer_counts",
        "control_plane_nodes_from_maps_for_counts",
        "agent_nodes_from_integer_counts",
        "agent_nodes_from_maps_for_counts",
    ):
        start = locals_src.index(f"  {block_name} =")
        end = locals_src.index("  ]...)", start)
        block = locals_src[start:end]
        if "delete_protection : coalesce(nodepool_obj.delete_protection, false)" not in block:
            fail("control_plane delete_protection", f"{block_name} missing coalesce(nodepool_obj.delete_protection, false)")

    vars_src = VARIABLES_TF.read_text(encoding="utf-8")
    cp_var_start = vars_src.index('variable "control_plane_nodepools"')
    cp_var_end = vars_src.index("\nvariable ", cp_var_start + 1)
    cp_var = vars_src[cp_var_start:cp_var_end]
    if "delete_protection     = optional(bool, false)" not in cp_var:
        fail("control_plane delete_protection", "control_plane_nodepools must declare pool-level delete_protection = optional(bool, false)")
    if "nodes = optional(map(object({" not in cp_var:
        fail("control_plane delete_protection", "control_plane_nodepools nodes map not found")
    cp_nodes_section = cp_var[cp_var.index("nodes = optional(map(object({"):]
    if "delete_protection     = optional(bool, null)" not in cp_nodes_section:
        fail("control_plane delete_protection", "control_plane_nodepools.nodes must declare delete_protection = optional(bool, null)")

    agent_var_start = vars_src.index('variable "agent_nodepools"')
    agent_var_end = vars_src.index("\nvariable ", agent_var_start + 1)
    agent_var = vars_src[agent_var_start:agent_var_end]
    agent_nodes_section = agent_var[agent_var.index("nodes = optional(map(object({"):]
    if "delete_protection         = optional(bool, null)" not in agent_nodes_section:
        fail("control_plane delete_protection", "agent_nodepools.nodes must declare delete_protection = optional(bool, null)")

    print_pass("control_plane delete_protection", "pool default (false) and per-node map override wired symmetrically for control planes and agents")


def run_coredns_aaaa_filter_checks() -> None:
    """Evaluate the four production guards with the actual input declaration."""
    flag = "enable_ipv4_only_coredns_aaaa_filter"
    script_name = "ipv4_only_coredns_aaaa_filter_script"
    source = (REPO_ROOT / "init.tf").read_text(encoding="utf-8")
    declaration = re.search(
        rf'variable "{flag}" \{{[^}}]*\}}', VARIABLES_TF.read_text(encoding="utf-8")
    )
    if declaration is None:
        fail("CoreDNS AAAA filter", f"missing input {flag}")
    for contract in ("type=bool", "nullable=false"):
        if contract not in normalize_hcl(declaration.group()):
            fail("CoreDNS AAAA filter", f"input requires {contract}")

    callers = []
    clis = ("kubectl", "/opt/bin/kubectl --kubeconfig=/etc/rancher/rke2/rke2.yaml")
    for resource in ("kustomization", "rke2_kustomization"):
        start = source.index(f'resource "terraform_data" "{resource}" {{')
        end = source.find('\nresource "', start + 1)
        block = source[start:end if end != -1 else len(source)]
        matches = list(re.finditer(
            rf"^[ \t]*([^\n]+\?\s*\[\]\s*:\s*\[\s*\n"
            rf"\s*replace\(local\.{script_name},[^\n]+\)\s*\n\s*\])",
            block, re.MULTILINE,
        ))
        if len(matches) != 2 or block.count(f"local.{script_name}") != 2:
            fail("CoreDNS AAAA filter", f"{resource}: expected two guarded calls")
        apply_cli = "kubectl" if resource == "kustomization" else "${local.kubectl_cli}"
        apply = block.index(f'"{apply_cli} apply -k /var/post_install"')
        if not matches[0].end() < apply < matches[1].start():
            fail("CoreDNS AAAA filter", f"{resource}: expected calls before and after apply")
        callers.extend(match.group(1) for match in matches)
    if source.count(f"local.{script_name}") != 4:
        fail("CoreDNS AAAA filter", "expected exactly four production calls")

    script = extract_heredoc(script_name)
    with tempfile.TemporaryDirectory(prefix="kh-coredns-") as directory:
        root = Path(directory)
        scratch = TerraformScratch(root, {})
        (root / "coredns.tf").write_text(
            declaration.group() + '\nvariable "test_ipv6" { type = bool }\n'
            + "locals {\n  cluster_has_ipv6 = var.test_ipv6\n"
            + f"  kubectl_cli = {hcl_value(clis[1])}\n"
            + f"  {script_name} = {hcl_value(script)}\n}}\n",
            encoding="utf-8",
        )
        expression = "jsonencode([" + ", ".join(callers).replace("\n", " ") + "])"
        for enabled in ("omitted", False, True, None):
            for ipv6 in (False, True):
                inputs = {"test_ipv6": ipv6}
                if enabled != "omitted":
                    inputs[flag] = enabled
                (root / "terraform.tfvars.json").write_text(json.dumps(inputs), encoding="utf-8")
                calls = json.loads(json.loads(scratch.console(expression)))
                active = enabled is not False and not ipv6
                expected = [[script.replace("__KUBECTL__", cli)] if active else []
                            for cli in clis for _ in range(2)]
                if calls != expected:
                    fail("CoreDNS AAAA filter", f"flag={enabled}, ipv6={ipv6}: unexpected commands")
    print_pass("CoreDNS AAAA filter", "four guards: false/true/omitted/null × IPv4/IPv6; K3s and RKE2")


def run_kustomization_path_checks(scratch: TerraformScratch) -> None:
    suffix = json.loads(
        json.loads(
            scratch.console(
                'jsonencode(replace("a.tpl.d/b.yaml.tpl", "/\\\\.tpl$/", ""))'
            )
        )
    )
    if suffix != "a.tpl.d/b.yaml":
        fail("kustomization tpl suffix strip", f"got {suffix!r}")

    paths = [
        "kustomization.yaml.tpl",
        "a.tpl.d/b.yaml.tpl",
        "evil$(touch x).tpl",
        "../escape.tpl",
        "safe/nested/resource.yml.tpl",
    ]
    invalid = json.loads(
        json.loads(
            scratch.console(
                "jsonencode(sort(["
                f"for file_path in {hcl_value(paths)} : file_path "
                'if !can(regex("^[A-Za-z0-9._/-]+$", file_path)) || contains(split("/", file_path), "..")'
                "]))"
            )
        )
    )
    if invalid != ["../escape.tpl", "evil$(touch x).tpl"]:
        fail("kustomization path validation", f"invalid paths were {invalid!r}")
    print_pass(
        "kustomization path validation",
        "suffix strip is trailing-only and unsafe template paths are detected",
    )


def assert_ssh_port_migration_contract(scratch: "TerraformScratch") -> None:
    """Verify zero-lockout staged SSH port migration wiring and template parity."""

    label = "SSH port migration contract"
    variables_source = normalize_hcl(VARIABLES_TF.read_text(encoding="utf-8"))
    validation_source = normalize_hcl(VALIDATION_CONTRACT_TF.read_text(encoding="utf-8"))
    host_source = (REPO_ROOT / "modules/host/main.tf").read_text(encoding="utf-8")
    nat_source = normalize_hcl((REPO_ROOT / "nat-router.tf").read_text(encoding="utf-8"))

    for fragment in (
        'variable"ssh_additional_ports"',
        'variable"enable_ssh_port_reconcile"',
    ):
        if fragment not in variables_source:
            fail(label, f"missing variable declaration {fragment!r}")
    if "!contains(var.ssh_additional_ports,var.ssh_port)" not in validation_source:
        fail(label, "missing cross-variable check preventing duplicate ssh_port in ssh_additional_ports")
    if 'resource "terraform_data" "ssh_port_reconcile"' not in host_source:
        fail(label, "missing modules/host ssh_port_reconcile resource")
    for fragment in ("sshd -t", "rollback()", "restore_conf()", "ss -tlnHp", 'users:\\(\\(\"(sshd|systemd)\"'):
        if fragment not in host_source:
            fail(label, f"host ssh_port_reconcile missing safeguard {fragment!r}")
    if "nat_router_connection_contract[count.index].input.enable_sudo" not in nat_source:
        fail(label, "NAT router replace_triggered_by must not replace servers on ssh_port migration")
    if "reconcile_sha=sha256(local.nat_router_reconcile_scripts[count.index])" not in nat_source:
        fail(label, "NAT router nat_router_config triggers_replace must hash local.nat_router_reconcile_scripts")

    # Stateful provider-free plan check: verify replace_triggered_by attribute traversal
    # keeps NAT servers untouched on ssh_port changes and still replaces on enable_sudo
    # or ssh_authorized_keys_sha changes, AND toggling enable_ssh_port_reconcile triggers
    # nat_router_config replacement without replacing nat_router (#2331).
    reconcile_tpl_hcl = hcl_string(REPO_ROOT / "templates/nat-router-reconcile.sh.tpl")
    with tempfile.TemporaryDirectory() as directory:
        state_dir = Path(directory)
        (state_dir / "main.tf").write_text(
            f"""
variable "ssh_port" {{ default = 22 }}
variable "enable_sudo" {{ default = false }}
variable "keys_sha" {{ default = "abc" }}
variable "enable_ssh_port_reconcile" {{ default = false }}
variable "enable_redundancy" {{ default = true }}
variable "hcloud_token" {{
  default   = "dummy-token-for-sensitivity-test"
  sensitive = true
}}
variable "vip_auth_pass" {{
  default   = "12345678"
  sensitive = true
}}

locals {{
  reconcile_script = templatefile({reconcile_tpl_hcl}, {{
    ssh_port                   = var.ssh_port
    ssh_additional_ports       = []
    enable_ssh_port_reconcile  = var.enable_ssh_port_reconcile
    ssh_max_auth_tries         = 3
    enable_sudo                = var.enable_sudo
    has_dns_servers            = false
    dns_servers                = []
    private_network_ipv4_range = "10.0.0.0/16"
    cp_lb_private_ip           = ""
    kubernetes_api_port        = 6443
    enable_cp_lb_port_forward  = false
    enable_redundancy          = var.enable_redundancy
    my_private_ip              = "10.0.1.2"
    peer_private_ips           = var.enable_redundancy ? ["10.0.1.3"] : []
    priority                   = 150
    nat_gateway_ip             = "10.0.1.1"
    vip_auth_pass              = var.enable_redundancy ? var.vip_auth_pass : ""
    network_id                 = "12345"
    cluster_name               = "test"
    hcloud_token               = var.enable_redundancy ? var.hcloud_token : ""
  }})
}}

resource "terraform_data" "nat_router_connection_contract" {{
  count = 1
  input = {{
    ssh_port                = var.ssh_port
    enable_sudo             = var.enable_sudo
    ssh_authorized_keys_sha = var.keys_sha
  }}
}}

resource "terraform_data" "nat_router" {{
  count = 1
  input = "router-v1"
  lifecycle {{
    replace_triggered_by = [
      terraform_data.nat_router_connection_contract[count.index].input.enable_sudo,
      terraform_data.nat_router_connection_contract[count.index].input.ssh_authorized_keys_sha,
    ]
  }}
}}

resource "terraform_data" "nat_router_config" {{
  count = 1
  triggers_replace = {{
    server_id     = terraform_data.nat_router[count.index].id
    config_sha    = sha256("static-cloudinit-baseline")
    reconcile_sha = sha256(local.reconcile_script)
  }}
}}
""",
            encoding="utf-8",
        )
        tf_env = {k: v for k, v in os.environ.items() if k in {"PATH", "HOME", "TMPDIR"}}
        tf_env.update(TF_CLI_CONFIG_FILE="/dev/null", TF_IN_AUTOMATION="1")
        for cmd in (["terraform", "init", "-input=false", "-no-color"], ["terraform", "apply", "-auto-approve", "-input=false", "-no-color"]):
            res = subprocess.run(cmd, cwd=state_dir, env=tf_env, text=True, capture_output=True)
            if res.returncode != 0:
                fail(label, f"stateful replace_triggered_by setup failed: {res.stdout}{res.stderr}")

        def plan_actions(*extra_args: str) -> dict[str, list[str]]:
            plan_file = state_dir / "plan.out"
            res = subprocess.run(
                ["terraform", "plan", "-input=false", "-no-color", f"-out={plan_file}", *extra_args],
                cwd=state_dir, env=tf_env, text=True, capture_output=True,
            )
            if res.returncode != 0:
                fail(label, f"stateful plan failed ({extra_args}): {res.stdout}{res.stderr}")
            shown = subprocess.run(
                ["terraform", "show", "-json", str(plan_file)],
                cwd=state_dir, env=tf_env, text=True, capture_output=True, check=True,
            )
            data = json.loads(shown.stdout)
            return {rc["address"]: rc["change"]["actions"] for rc in data.get("resource_changes", [])}

        noop_actions = plan_actions()
        if noop_actions.get("terraform_data.nat_router_config[0]") != ["no-op"]:
            fail(label, f"unchanged NAT config unexpectedly planned replacement: {noop_actions!r}")
        reconcile_toggle_actions = plan_actions("-var=enable_ssh_port_reconcile=true")
        if reconcile_toggle_actions.get("terraform_data.nat_router[0]") != ["no-op"]:
            fail(label, f"enable_ssh_port_reconcile toggle unexpectedly altered nat_router: {reconcile_toggle_actions!r}")
        if sorted(reconcile_toggle_actions.get("terraform_data.nat_router_config[0]", [])) != ["create", "delete"]:
            fail(label, f"enable_ssh_port_reconcile toggle failed to trigger nat_router_config replacement (#2331): {reconcile_toggle_actions!r}")
        # Apply enable_ssh_port_reconcile=true and verify reverse toggle (true -> false) also triggers nat_router_config cleanly.
        res = subprocess.run(
            ["terraform", "apply", "-auto-approve", "-input=false", "-no-color", "-var=enable_ssh_port_reconcile=true"],
            cwd=state_dir, env=tf_env, text=True, capture_output=True,
        )
        if res.returncode != 0:
            fail(label, f"stateful apply with enable_ssh_port_reconcile=true failed: {res.stdout}{res.stderr}")
        reverse_toggle_actions = plan_actions("-var=enable_ssh_port_reconcile=false")
        if reverse_toggle_actions.get("terraform_data.nat_router[0]") != ["no-op"]:
            fail(label, f"reverse enable_ssh_port_reconcile toggle unexpectedly altered nat_router: {reverse_toggle_actions!r}")
        if sorted(reverse_toggle_actions.get("terraform_data.nat_router_config[0]", [])) != ["create", "delete"]:
            fail(label, f"reverse enable_ssh_port_reconcile toggle failed to trigger nat_router_config replacement (#2331): {reverse_toggle_actions!r}")
        ssh_port_actions = plan_actions("-var=ssh_port=2222")
        if ssh_port_actions.get("terraform_data.nat_router[0]") != ["no-op"]:
            fail(label, f"ssh_port change unexpectedly altered nat_router: {ssh_port_actions!r}")
        for var_change in ("-var=enable_sudo=true", "-var=keys_sha=def"):
            actions = plan_actions(var_change)
            if sorted(actions.get("terraform_data.nat_router[0]", [])) != ["create", "delete"]:
                fail(label, f"{var_change} failed to trigger nat_router replacement: {actions!r}")

    # Verify multi-port rendering across common cloud-init and NAT reconcile templates.
    multi_vars = base_render_vars()
    multi_vars["ssh_port"] = 22
    multi_vars["ssh_additional_ports"] = [2222]
    multi_vars["enable_ssh_port_reconcile"] = True
    multi_vars["var"]["ssh_port"] = 22
    multi_vars["var"]["ssh_additional_ports"] = [2222]
    multi_vars["var"]["enable_ssh_port_reconcile"] = True
    multi_vars["var"]["ssh_max_auth_tries"] = 3
    with tempfile.TemporaryDirectory() as directory:
        multi_scratch = TerraformScratch(Path(directory), multi_vars)
        runcmd = multi_scratch.render_string(
            multi_scratch.write_template("ssh-runcmd", extract_heredoc("cloudinit_runcmd_common"))
        )
        if "semanage port -a -t ssh_port_t -p tcp 2222" not in runcmd:
            fail(label, "cloudinit_runcmd_common did not label ssh_additional_ports with semanage")
        nat_doc = multi_scratch.render_yaml(REPO_ROOT / "templates/nat-router-cloudinit.yaml.tpl")
        nat_files = {entry["path"]: entry["content"] for entry in nat_doc["write_files"]}
        sshd_conf = nat_files["/etc/ssh/sshd_config.d/kube-hetzner.conf"]
        if "Port 22\n" not in sshd_conf or "Port 2222\n" not in sshd_conf:
            fail(label, f"NAT cloud-init sshd drop-in missing dual ports: {sshd_conf!r}")
        if "port = 22,2222\n" not in nat_files["/etc/fail2ban/jail.d/sshd.local"]:
            fail(label, "NAT fail2ban jail missing additional SSH port")
        nat_reconcile = multi_scratch.render_string(REPO_ROOT / "templates/nat-router-reconcile.sh.tpl")
        bash_syntax_check(f"{label} (nat reconcile)", nat_reconcile)
        for fragment in ("Port 22\n", "Port 2222\n", "sshd -t", "ss -tlnHp", 'users:\\(\\(\"(sshd|systemd)\"', "kh_restore_sshd_conf"):
            if fragment not in nat_reconcile:
                fail(label, f"NAT reconcile missing {fragment!r}")
        if nat_reconcile.index("KH_SSHD_CONF=") < nat_reconcile.index("systemctl restart keepalived"):
            fail(label, "NAT reconcile must write kube-hetzner.conf right before sshd -t/restart validation")

    print_pass(
        label,
        "staged multi-port listeners, SELinux labels, sshd -t rollback, and in-place NAT reconciliation verified",
    )


def assert_autoscaler_hooks_and_raw_volumes_contract() -> None:
    """Verify autoscaler extra cloud-init hooks and raw attached_volumes support (#2310)."""

    label = "autoscaler hooks and raw volumes"
    # Verify empty extra hooks preserve exact whitespace/blank lines (zero diff for existing clusters).
    empty_rendered, _ = render_cloudinit_with_vars(
        base_render_vars(),
        REPO_ROOT / "templates/autoscaler-cloudinit.yaml.tpl",
    )
    if "module k8s_custom_policies 1.0;\n\n\n- path: /usr/local/bin/apply-k8s-selinux-policy.sh" not in empty_rendered:
        fail(label, "empty autoscaler extra_write_files altered whitespace around cloudinit_write_files_common")
    if "  ) || exit 1\n\n\n\n\n\n# Start the Kubernetes agent install script" not in empty_rendered:
        fail(label, "empty autoscaler extra_runcmd altered whitespace before install-k8s-agent.sh")

    autoscaler_vars = base_render_vars()
    autoscaler_vars["cloudinit_write_files_extra"] = [
        {
            "path": "/etc/modules-load.d/spdk.conf",
            "permissions": "0644",
            "content": "nvme-tcp\n",
        }
    ]
    autoscaler_vars["cloudinit_runcmd_extra"] = [
        ["sysctl", "-w", "vm.nr_hugepages=1024"],
    ]
    rendered, document = render_cloudinit_with_vars(
        autoscaler_vars,
        REPO_ROOT / "templates/autoscaler-cloudinit.yaml.tpl",
    )
    write_paths = [entry["path"] for entry in document.get("write_files", [])]
    if "/etc/modules-load.d/spdk.conf" not in write_paths:
        fail(label, "autoscaler extra_write_files entry was not rendered into write_files")
    runcmd = document.get("runcmd", [])
    extra_index = next(
        (idx for idx, entry in enumerate(runcmd) if "vm.nr_hugepages=1024" in str(entry)),
        None,
    )
    agent_install_index = next(
        (idx for idx, entry in enumerate(runcmd) if "/var/pre_install/install-k8s-agent.sh" in str(entry)),
        None,
    )
    if extra_index is None or agent_install_index is None or extra_index >= agent_install_index:
        fail(
            label,
            f"autoscaler extra_runcmd must run before install-k8s-agent.sh (extra={extra_index}, install={agent_install_index})",
        )

    # Verify raw volume wiring in both agents.tf and control_planes.tf
    for path in (AGENTS_TF, REPO_ROOT / "control_planes.tf"):
        normalized = normalize_hcl(path.read_text(encoding="utf-8"))
        for fragment in (
            "automount=each.value.format?each.value.automount:false",
            "format=each.value.format?each.value.filesystem:null",
            "ifv.format",
        ):
            if fragment not in normalized:
                fail(label, f"{path.name} missing raw volume contract fragment {fragment!r}")

    print_pass(
        label,
        "autoscaler extra_write_files/extra_runcmd run before agent install and raw attached_volumes skip formatting/mounting",
    )


def assert_k3s_kube_proxy_and_haproxy_trust_contract() -> None:
    """Verify K3s enable_kube_proxy=false agent reconciliation and opt-in HAProxy node public IP trust (#2288)."""

    label = "K3s kube-proxy reconcile and HAProxy trust"
    vars_norm = normalize_hcl(VARIABLES_TF.read_text(encoding="utf-8"))
    cp_norm = normalize_hcl((REPO_ROOT / "control_planes.tf").read_text(encoding="utf-8"))
    agents_tf = AGENTS_TF.read_text(encoding="utf-8")
    agents_norm = normalize_hcl(agents_tf)
    robot_norm = normalize_hcl((REPO_ROOT / "robot-nodes.tf").read_text(encoding="utf-8"))
    init_tf = (REPO_ROOT / "init.tf").read_text(encoding="utf-8")

    for fragment in ('variable"haproxy_trust_node_public_ips"', "type=bool", "default=false", "nullable=false"):
        if fragment not in vars_norm:
            fail(label, f"variables.tf missing haproxy_trust_node_public_ips fragment {fragment!r}")
    if 'resource"terraform_data""k3s_control_plane_kube_proxy_verify"' not in cp_norm:
        fail(label, "control_planes.tf missing k3s_control_plane_kube_proxy_verify")
    if 'resource"terraform_data""k3s_agent_kube_proxy_reconcile"' not in agents_norm:
        fail(label, "agents.tf missing k3s_agent_kube_proxy_reconcile")
    if 'resource"terraform_data""k3s_robot_agent_kube_proxy_reconcile"' not in robot_norm:
        fail(label, "robot-nodes.tf missing k3s_robot_agent_kube_proxy_reconcile")

    # Verify agent reconcile does NOT depend on terraform_data.agents (would cycle with kustomization).
    rec_start = agents_tf.index('resource "terraform_data" "k3s_agent_kube_proxy_reconcile"')
    rec_end = agents_tf.index('resource "terraform_data" "agents"', rec_start)
    rec_block = normalize_hcl(agents_tf[rec_start:rec_end])
    if "terraform_data.agents" in rec_block:
        fail(label, "k3s_agent_kube_proxy_reconcile must not depend on terraform_data.agents (dependency cycle)")
    for dep in ("terraform_data.k3s_control_plane_kube_proxy_verify", "terraform_data.agent_config"):
        if dep not in rec_block:
            fail(label, f"k3s_agent_kube_proxy_reconcile missing dependency {dep}")

    # Verify kustomization waits on all three kube-proxy reconcile/verify resources.
    kust_start = init_tf.index('resource "terraform_data" "kustomization"')
    kust_end = init_tf.index('resource "terraform_data" "agents_replacement_trigger"', kust_start)
    kust_block = normalize_hcl(init_tf[kust_start:kust_end])
    for dep in (
        "terraform_data.k3s_control_plane_kube_proxy_verify",
        "terraform_data.k3s_agent_kube_proxy_reconcile",
        "terraform_data.k3s_robot_agent_kube_proxy_reconcile",
    ):
        if dep not in kust_block:
            fail(label, f"kustomization missing dependency {dep}")

    cp_script = extract_heredoc("k3s_control_plane_kube_proxy_verify_script")
    agent_script = extract_heredoc("k3s_agent_kube_proxy_reconcile_script").replace("$$", "$")
    bash_syntax_check(f"{label} (cp verify)", cp_script)
    bash_syntax_check(f"{label} (agent reconcile)", agent_script)
    for fragment in (":10256", 'users:\\(\\(\\"k3s'):
        if fragment.replace('\\"', '"') not in cp_script or fragment.replace('\\"', '"') not in agent_script:
            fail(label, f"kube-proxy verify/reconcile script missing {fragment!r}")
    if 'restart k3s-agent' not in agent_script or 'CLEAN_STREAK' not in agent_script:
        fail(label, "k3s_agent_kube_proxy_reconcile_script must restart k3s-agent and verify sustained :10256 release")

    # Mocked execution tests for k3s_agent_kube_proxy_reconcile_script:
    # (1) ss failure must fail closed, (2) active k3s holding :10256 restarts & settles cleanly.
    with tempfile.TemporaryDirectory(prefix="kh-kp-sim-") as directory:
        sim_dir = Path(directory)
        bin_dir = sim_dir / "bin"
        bin_dir.mkdir()
        state_file = sim_dir / "restarted"
        ss_mode_file = sim_dir / "ss_mode"
        (bin_dir / "id").write_text("#!/bin/sh\necho 0\n", encoding="utf-8")
        (bin_dir / "sleep").write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
        (bin_dir / "systemctl").write_text(
            f"#!/bin/sh\n"
            f"if [ \"$1\" = \"is-active\" ]; then exit 0; fi\n"
            f"if [ \"$1\" = \"restart\" ]; then echo 1 > {state_file}; exit 0; fi\n"
            f"exit 0\n",
            encoding="utf-8",
        )
        (bin_dir / "ss").write_text(
            f"#!/bin/sh\n"
            f"mode=$(cat {ss_mode_file})\n"
            f"if [ \"$mode\" = \"error\" ]; then echo 'netlink error' >&2; exit 2; fi\n"
            f"if [ \"$mode\" = \"held\" ] && [ ! -f {state_file} ]; then\n"
            f"  echo 'LISTEN 0 4096 0.0.0.0:10256 0.0.0.0:* users:((\"k3s-agent\",pid=123,fd=9))'\n"
            f"fi\n"
            f"exit 0\n",
            encoding="utf-8",
        )
        for tool in ("id", "sleep", "systemctl", "ss"):
            (bin_dir / tool).chmod(0o755)
        sim_env = {"PATH": f"{bin_dir}:{os.environ['PATH']}"}

        ss_mode_file.write_text("error", encoding="utf-8")
        res = subprocess.run(["sh", "-c", agent_script], env=sim_env, text=True, capture_output=True)
        if res.returncode == 0:
            fail(label, "k3s_agent_kube_proxy_reconcile_script failed open when ss returned non-zero")

        ss_mode_file.write_text("held", encoding="utf-8")
        res = subprocess.run(["sh", "-c", agent_script], env=sim_env, text=True, capture_output=True)
        if res.returncode != 0 or not state_file.exists():
            fail(label, f"k3s_agent_kube_proxy_reconcile_script failed to restart & release :10256: {res.stdout}{res.stderr}")

    print_pass(
        label,
        "CP verify -> agent/robot reconcile -> kustomization ordering, fail-closed :10256 settle check, and haproxy_trust_node_public_ips verified",
    )


def assert_nat_router_staged_migration_contract() -> None:
    """Verify staged public->NAT router migration with retain_node_public_ips and fail-closed guest route reconciler (#2283)."""

    label = "NAT router staged migration contract"
    vars_src = VARIABLES_TF.read_text(encoding="utf-8")
    locals_norm = normalize_hcl(LOCALS_TF.read_text(encoding="utf-8"))
    nat_tf = (REPO_ROOT / "nat-router.tf").read_text(encoding="utf-8")
    nat_norm = normalize_hcl(nat_tf)

    if "retain_node_public_ips = optional(bool, false)" not in vars_src:
        fail(label, "variables.tf nat_router missing retain_node_public_ips = optional(bool, false)")
    for fragment in (
        "nat_router_retain_node_public_ips=var.nat_router!=null&&coalesce(try(var.nat_router.retain_node_public_ips,null),false)",
        "nat_router_force_private_nodes=local.use_nat_router&&!local.nat_router_retain_node_public_ips",
        "ssh_prefer_private_network_control_plane=var.ssh_use_private_network||local.nat_router_retain_node_public_ips",
    ):
        if fragment not in locals_norm:
            fail(label, f"locals.tf missing {fragment!r}")
    for res in (
        'resource"terraform_data""nat_router_cp_route_reconcile"',
        'resource"terraform_data""nat_router_agent_route_reconcile"',
        "for_each=local.nat_router_retain_node_public_ips?local.control_plane_nodes:{}",
        "for_each=local.nat_router_retain_node_public_ips?{fork,vinlocal.agent_nodes:k=>vifv.network_id==0}:{}",
        "host=module.control_planes[each.key].private_ipv4_address",
        "host=module.agents[each.key].private_ipv4_address",
        "data.hcloud_network.k3s.ip_range",
    ):
        if res not in nat_norm:
            fail(label, f"nat-router.tf missing {res!r}")

    route_script = extract_heredoc("nat_router_node_route_reconcile_script").replace("$$", "$")
    bash_syntax_check(label, route_script)
    for fragment in ("METRIC=30000", "normalize_nm_routes", "ipv4.never-default yes", "ping -c 1"):
        if fragment not in route_script:
            fail(label, f"nat_router_node_route_reconcile_script missing {fragment!r}")

    # Mocked execution test across BOTH NetworkManager route output formats:
    # (1) structured `{ ip = ..., nh = ..., mt = ... }` (Leap Micro / MicroOS NM 1.40+)
    # (2) plain space-separated `0.0.0.0/0 10.0.0.1 30000`
    for fmt_name, initial_routes, persisted_after_add in (
        (
            "nm-structured-dict",
            "{ ip = 0.0.0.0/0, nh = 10.0.0.1, mt = 100 }, { ip = 10.99.0.0/16, nh = 10.0.0.1, mt = 200 }",
            "{ ip = 10.99.0.0/16, nh = 10.0.0.1, mt = 200 }, { ip = 0.0.0.0/0, nh = 10.0.0.1, mt = 30000 }",
        ),
        (
            "nm-plain",
            "0.0.0.0/0 10.0.0.1 100, 10.99.0.0/16 10.0.0.1 200",
            "10.99.0.0/16 10.0.0.1 200, 0.0.0.0/0 10.0.0.1 30000",
        ),
    ):
        with tempfile.TemporaryDirectory(prefix="kh-nm-sim-") as directory:
            sim_dir = Path(directory)
            bin_dir = sim_dir / "bin"
            bin_dir.mkdir()
            nm_log = sim_dir / "nm.log"
            added_flag = sim_dir / "added"
            rt_flag = sim_dir / "rt_replaced"
            (bin_dir / "systemctl").write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
            (bin_dir / "ping").write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
            (bin_dir / "ip").write_text(
                f"#!/bin/sh\n"
                f"if [ \"$1\" = \"-4\" ] && [ \"$2\" = \"route\" ] && [ \"$3\" = \"show\" ] && [ \"$4\" = \"10.0.0.0/16\" ]; then\n"
                f"  echo '10.0.0.0/16 via 10.0.0.1 dev eth1 proto dhcp metric 100'\n"
                f"  exit 0\n"
                f"fi\n"
                f"if [ \"$1\" = \"-4\" ] && [ \"$2\" = \"route\" ] && [ \"$3\" = \"show\" ] && [ \"$4\" = \"default\" ]; then\n"
                f"  if [ -f {rt_flag} ]; then echo 'default via 10.0.0.1 dev eth1 metric 30000'; else echo 'default via 10.0.0.1 dev eth1 metric 100'; fi\n"
                f"  exit 0\n"
                f"fi\n"
                f"if [ \"$1\" = \"-4\" ] && [ \"$2\" = \"route\" ] && [ \"$3\" = \"replace\" ]; then\n"
                f"  echo 1 > {rt_flag}\n"
                f"  exit 0\n"
                f"fi\n"
                f"exit 0\n",
                encoding="utf-8",
            )
            (bin_dir / "nmcli").write_text(
                f"#!/bin/sh\n"
                f"echo \"$*\" >> {nm_log}\n"
                f"if [ \"$1\" = \"-g\" ] && [ \"$2\" = \"GENERAL.CON-UUID\" ]; then echo 'uuid-eth1'; exit 0; fi\n"
                f"if [ \"$1\" = \"-g\" ] && [ \"$2\" = \"ipv4.routes\" ]; then\n"
                f"  if [ -f {added_flag} ]; then printf '%s\\n' '{persisted_after_add}'; else printf '%s\\n' '{initial_routes}'; fi\n"
                f"  exit 0\n"
                f"fi\n"
                f"if [ \"$1\" = \"connection\" ] && [ \"$2\" = \"modify\" ] && [ \"$4\" = \"+ipv4.routes\" ]; then echo 1 > {added_flag}; fi\n"
                f"exit 0\n",
                encoding="utf-8",
            )
            for tool in ("systemctl", "ping", "ip", "nmcli"):
                (bin_dir / tool).chmod(0o755)
            sim_env = {
                "PATH": f"{bin_dir}:{os.environ['PATH']}",
                "KH_NETWORK_IPV4_CIDR": "10.0.0.0/16",
                "KH_NETWORK_GW_IPV4": "10.0.0.1",
                "KH_NAT_GATEWAY_IP": "10.0.255.1",
            }
            res = subprocess.run(["sh", "-c", route_script], env=sim_env, text=True, capture_output=True)
            if res.returncode != 0:
                fail(label, f"nat_router_node_route_reconcile_script failed for {fmt_name}: {res.stdout}{res.stderr}")
            nm_calls = nm_log.read_text(encoding="utf-8")
            if "connection modify uuid-eth1 -ipv4.routes 0.0.0.0/0 10.0.0.1 100" not in nm_calls:
                fail(label, f"{fmt_name}: stale 0.0.0.0/0 route was not removed: {nm_calls!r}")
            if not rt_flag.exists():
                fail(label, f"{fmt_name}: stale metric-100 runtime default route was not replaced with metric 30000")

    print_pass(
        label,
        "retain_node_public_ips staging, structured/plain NM route parsing, runtime metric enforcement, and private-SSH routing verified",
    )


def assert_agent_drain_on_destroy_contract() -> None:
    """Verify opt-in agent_drain_on_destroy guard, safe disarm, flock serialization, and fail-closed Longhorn+PDB drain (#2299)."""

    label = "agent_drain_on_destroy contract"
    vars_src = VARIABLES_TF.read_text(encoding="utf-8")
    agents_tf = AGENTS_TF.read_text(encoding="utf-8")

    var_start = vars_src.index('variable "agent_drain_on_destroy"')
    var_end = vars_src.index("\nvariable ", var_start + 1)
    var_raw = vars_src[var_start:var_end]
    var_block = normalize_hcl(var_raw)
    for fragment in (
        "nullable=true",
        "default=null",
        "enabled=optional(bool,false)",
        "timeout_seconds=optional(number,300)",
        "evict_longhorn=optional(bool,true)",
        "delete_node=optional(bool,true)",
    ):
        if fragment not in var_block:
            fail(label, f"variable agent_drain_on_destroy missing {fragment!r}")

    res_start = agents_tf.index('resource "terraform_data" "agent_drain_on_destroy"')
    res_block = normalize_hcl(agents_tf[res_start:])
    if "on_failure=continue" in res_block:
        fail(label, "agent_drain_on_destroy must fail closed (must not set on_failure = continue)")
    for fragment in (
        "for_each=var.agent_drain_on_destroy!=null?local.agent_nodes:{}",
        "agent_id=module.agents[each.key].id",
        "when=destroy",
        "module.agents",
        "terraform_data.agents",
        "hcloud_volume.longhorn_volume",
        "hcloud_volume.attached_agent_volume",
        "hcloud_floating_ip_assignment.agents",
        "terraform_data.configure_floating_ip",
        "terraform_data.control_planes",
        "hcloud_server.nat_router",
    ):
        if fragment not in res_block:
            fail(label, f"agent_drain_on_destroy resource missing {fragment!r}")

    drain_body = extract_heredoc("agent_drain_on_destroy_script_body").replace("$$", "$")
    bash_syntax_check(label, drain_body)
    for fragment in (
        "flock -w",
        "/readyz",
        "cordon",
        "nodes.longhorn.io",
        "evictionRequested",
        "replicas.longhorn.io",
        "drain",
        "--ignore-daemonsets",
        "--delete-emptydir-data",
    ):
        if fragment not in drain_body:
            fail(label, f"agent_drain_on_destroy_script_body missing {fragment!r}")
    for forbidden in ("--force", "--disable-eviction"):
        if forbidden in drain_body:
            fail(label, f"agent_drain_on_destroy_script_body must not bypass PDB/safety with {forbidden!r}")

    # Mocked execution tests for agent_drain_on_destroy_script_body:
    # (1) disarmed exits 0 without touching kubectl, (2) armed runs cordon -> Longhorn eviction -> drain -> delete node,
    # (3) unreachable /readyz fails closed.
    with tempfile.TemporaryDirectory(prefix="kh-drain-sim-") as directory:
        sim_dir = Path(directory)
        bin_dir = sim_dir / "bin"
        bin_dir.mkdir()
        klog = sim_dir / "kctl.log"
        readyz_file = sim_dir / "readyz"
        lh_patched = sim_dir / "lh_patched"
        (bin_dir / "sleep").write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
        (bin_dir / "flock").write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
        (bin_dir / "kubectl").write_text(
            f"#!/bin/sh\n"
            f"echo \"$*\" >> {klog}\n"
            f"if [ \"$1\" = \"get\" ] && [ \"$2\" = \"--raw=/readyz\" ]; then cat {readyz_file}; exit 0; fi\n"
            f"if [ \"$1\" = \"-n\" ] && [ \"$3\" = \"patch\" ]; then echo 1 > {lh_patched}; exit 0; fi\n"
            f"if [ \"$1\" = \"-n\" ] && [ \"$3\" = \"get\" ] && [ \"$4\" = \"replicas.longhorn.io\" ]; then\n"
            f"  if [ ! -f {lh_patched} ]; then echo 'rep-1 agent-a'; fi\n"
            f"  exit 0\n"
            f"fi\n"
            f"exit 0\n",
            encoding="utf-8",
        )
        for tool in ("sleep", "flock", "kubectl"):
            (bin_dir / tool).chmod(0o755)
        # Override LOCK_FILE to writable tempdir for non-root test execution
        test_body = drain_body.replace('LOCK_FILE="/run/kh-agent-drain.lock"', f'LOCK_FILE="{sim_dir}/drain.lock"')
        sim_env = {"PATH": f"{bin_dir}:{os.environ['PATH']}"}

        # Case 1: disarmed
        klog.write_text("", encoding="utf-8")
        disarm_script = "set -euo pipefail\nENABLED='false'\nNODE_NAME='agent-a'\nTIMEOUT='300'\nEVICT_LONGHORN='true'\nDELETE_NODE='true'\nKUBECTL='kubectl'\nLONGHORN_NS='longhorn-system'\n" + test_body
        res = subprocess.run(["bash", "-c", disarm_script], env=sim_env, text=True, capture_output=True)
        if res.returncode != 0 or klog.read_text(encoding="utf-8").strip() != "":
            fail(label, f"disarmed drain script unexpectedly ran kubectl or failed: {res.stdout}{res.stderr}")

        # Case 2: armed happy path
        klog.write_text("", encoding="utf-8")
        readyz_file.write_text("ok\n", encoding="utf-8")
        armed_script = disarm_script.replace("ENABLED='false'", "ENABLED='true'")
        res = subprocess.run(["bash", "-c", armed_script], env=sim_env, text=True, capture_output=True)
        if res.returncode != 0:
            fail(label, f"armed drain script failed: {res.stdout}{res.stderr}")
        calls = klog.read_text(encoding="utf-8")
        for expected_call in (
            "cordon agent-a",
            "-n longhorn-system patch nodes.longhorn.io agent-a",
            "drain agent-a --ignore-daemonsets --delete-emptydir-data --timeout=300s",
            "delete node agent-a --ignore-not-found=true",
            "-n kube-system delete secret agent-a.node-password.k3s agent-a.node-password.rke2 --ignore-not-found=true",
        ):
            if expected_call not in calls:
                fail(label, f"armed drain script missing expected kubectl call {expected_call!r}: {calls!r}")

        # Case 3: unreachable /readyz fails closed
        readyz_file.write_text("error\n", encoding="utf-8")
        res = subprocess.run(["bash", "-c", armed_script], env=sim_env, text=True, capture_output=True)
        if res.returncode == 0:
            fail(label, "armed drain script failed open when /readyz was unreachable")

    # Stateful provider-free check + real variable validation negative checks (29, 3601, 300.5).
    with tempfile.TemporaryDirectory(prefix="kh-drain-state-") as directory:
        state_dir = Path(directory)
        (state_dir / "main.tf").write_text(
            f"""
variable "agent_keys" {{
  type    = set(string)
  default = ["0-0-agent", "0-1-agent"]
}}

{var_raw}

resource "terraform_data" "agent_server" {{
  for_each = var.agent_keys
  input    = each.key
}}

resource "terraform_data" "agent_drain_on_destroy" {{
  for_each = var.agent_drain_on_destroy != null ? var.agent_keys : toset([])
  triggers_replace = {{
    agent_id = terraform_data.agent_server[each.key].id
  }}
  input = {{
    enabled = coalesce(var.agent_drain_on_destroy.enabled, false)
    timeout = coalesce(var.agent_drain_on_destroy.timeout_seconds, 300)
  }}
}}
""",
            encoding="utf-8",
        )
        tf_env = {k: v for k, v in os.environ.items() if k in {"PATH", "HOME", "TMPDIR"}}
        tf_env.update(TF_CLI_CONFIG_FILE="/dev/null", TF_IN_AUTOMATION="1")

        def run_tf(*args: str) -> subprocess.CompletedProcess[str]:
            res = subprocess.run(["terraform", *args], cwd=state_dir, env=tf_env, text=True, capture_output=True)
            if res.returncode != 0:
                fail(label, f"terraform {' '.join(args)} failed: {res.stdout}{res.stderr}")
            return res

        def plan_actions(*extra: str) -> dict[str, list[str]]:
            plan_file = state_dir / "plan.out"
            run_tf("plan", "-input=false", "-no-color", f"-out={plan_file}", *extra)
            shown = run_tf("show", "-json", str(plan_file))
            data = json.loads(shown.stdout)
            return {rc["address"]: rc["change"]["actions"] for rc in data.get("resource_changes", [])}

        run_tf("init", "-input=false", "-no-color")
        default_actions = plan_actions()
        if any("agent_drain_on_destroy" in addr for addr in default_actions):
            fail(label, f"default null agent_drain_on_destroy created unexpected resources: {default_actions!r}")

        for bad_timeout in ("29", "3601", "300.5"):
            bad = subprocess.run(
                ["terraform", "plan", "-input=false", "-no-color", f"-var=agent_drain_on_destroy={{enabled=true,timeout_seconds={bad_timeout}}}"],
                cwd=state_dir, env=tf_env, text=True, capture_output=True,
            )
            if bad.returncode == 0 or "integer between 30 and 3600" not in " ".join((bad.stdout + bad.stderr).split()):
                fail(label, f"agent_drain_on_destroy validation failed to reject timeout_seconds={bad_timeout}")

        run_tf("apply", "-auto-approve", "-input=false", "-no-color", "-var=agent_drain_on_destroy={enabled=true}")
        disarm_actions = plan_actions("-var=agent_drain_on_destroy={enabled=false}")
        for key in ("0-0-agent", "0-1-agent"):
            addr = f'terraform_data.agent_drain_on_destroy["{key}"]'
            if disarm_actions.get(addr) != ["update"]:
                fail(label, f"disarming agent_drain_on_destroy must update in-place without destroy: {addr}={disarm_actions.get(addr)!r}")

        scale_actions = plan_actions("-var=agent_drain_on_destroy={enabled=true}", '-var=agent_keys=["0-0-agent"]')
        if scale_actions.get('terraform_data.agent_drain_on_destroy["0-1-agent"]') != ["delete"]:
            fail(label, f"scaling down agent must destroy its drain guard: {scale_actions!r}")
        if scale_actions.get('terraform_data.agent_drain_on_destroy["0-0-agent"]') != ["no-op"]:
            fail(label, f"surviving agent drain guard must remain no-op: {scale_actions!r}")

    print_pass(
        label,
        "null default zero-diff, timeout validation negatives, flock+Longhorn+PDB mock execution, and in-place disarm verified",
    )


def assert_leap_immutable_contract(scratch: TerraformScratch) -> None:
    """Verify Leap 16.1 Immutable SELinux cloud-init parity and selector wiring (#2316)."""

    label = "Leap 16.1 Immutable OS support (#2316)"
    data_source = (REPO_ROOT / "data.tf").read_text(encoding="utf-8")
    autoscaler_source = (REPO_ROOT / "autoscaler-agents.tf").read_text(encoding="utf-8")
    for fragment in (
        'data "hcloud_image" "leap_immutable_x86_snapshot"',
        'data "hcloud_image" "leap_immutable_arm_snapshot"',
        'leap-immutable-snapshot=yes,kube-hetzner/os=leap-immutable,kube-hetzner/k8s-distro=${local.kubernetes_distribution}',
    ):
        if fragment not in data_source:
            fail(label, f"data.tf missing Leap Immutable lookup fragment: {fragment}")
    if 'for os in ["microos", "leapmicro", "leap-immutable"]' not in autoscaler_source:
        fail(label, "autoscaler-agents.tf missing leap-immutable in autoscaler_snapshot_selector")

    host_tpl = REPO_ROOT / "modules/host/templates/cloudinit.yaml.tpl"
    autoscaler_tpl = REPO_ROOT / "templates/autoscaler-cloudinit.yaml.tpl"
    leap_vars = copy.deepcopy(base_render_vars())
    leap_vars["os"] = "leap-immutable"
    with tempfile.TemporaryDirectory(prefix="kh-leap-immutable-") as directory:
        leap_scratch = TerraformScratch(Path(directory), leap_vars)
        host_doc = leap_scratch.render_string(host_tpl)
        autoscaler_doc = leap_scratch.render_string(autoscaler_tpl)
        for doc_name, tpl, doc in (
            ("host cloud-init", host_tpl, host_doc),
            ("autoscaler cloud-init", autoscaler_tpl, autoscaler_doc),
        ):
            parsed = leap_scratch.render_yaml(tpl)
            if not isinstance(parsed, dict):
                fail(label, f"{doc_name} did not parse as YAML mapping")
            for required in (
                "/usr/local/bin/apply-k8s-selinux-policy.sh",
                "/etc/systemd/system/k8s-selinux-policy.service",
                "systemctl start k8s-selinux-policy.service",
                "systemctl disable --now firewalld.service",
                "systemctl mask firewalld.service",
            ):
                if required not in doc:
                    fail(label, f"{doc_name} for leap-immutable missing {required!r}")

    print_pass(
        label,
        "count-gated snapshot lookups, autoscaler selector, and static/autoscaler SELinux cloud-init parity verified",
    )


def assert_longhorn_v2_data_engine_contract(scratch: TerraformScratch) -> None:
    """Verify Longhorn V2 SPDK Helm values, StorageClass, disk registration, and validations (#2310)."""

    label = "Longhorn V2 SPDK data engine (#2310)"
    longhorn_values_tpl = scratch.write_template(
        "longhorn_values_v2_check",
        extract_heredoc("longhorn_values_default"),
    )
    longhorn_manifest_tpl = REPO_ROOT / "templates/longhorn.yaml.tpl"

    # 1. Default V1 mode must stay 100% free of V2 settings and StorageClass.
    v1_values = scratch.render_yaml(longhorn_values_tpl)
    for forbidden in (
        "v1DataEngine",
        "v2DataEngine",
        "dataEngineHugepageEnabled",
        "dataEngineMemorySize",
        "dataEngineInterruptModeEnabled",
        "dataEngineCPUMask",
    ):
        if forbidden in v1_values.get("defaultSettings", {}):
            fail(label, f"default v1 mode leaked V2 setting {forbidden}")
    if "dataEngine" in v1_values.get("persistence", {}):
        fail(label, "default v1 mode leaked persistence.dataEngine")

    v1_manifest_vars = {
        "longhorn_namespace": "longhorn-system",
        "longhorn_repository": "https://charts.longhorn.io",
        "version": "v1.12.0",
        "bootstrap": False,
        "values": "defaultSettings: {}",
        "longhorn_v2_enabled": False,
        "longhorn_replica_count": 3,
        "longhorn_fstype": "ext4",
    }
    with tempfile.TemporaryDirectory(prefix="kh-longhorn-v2-") as directory:
        root = Path(directory)
        m_v1_dir = root / "m-v1"
        m_v1_dir.mkdir()
        v1_manifest = TerraformScratch(m_v1_dir, v1_manifest_vars).render_string(longhorn_manifest_tpl)
        if "StorageClass" in v1_manifest or "longhorn-v2" in v1_manifest:
            fail(label, "default v1 mode must not emit longhorn-v2 StorageClass")

        # 2. V2 and "both" modes emit valid YAML with Longhorn DataEngineSpecific JSON maps.
        for mode, expect_v1, expect_sc_default_v2 in (("v2", False, True), ("both", True, False)):
            v2_vars = copy.deepcopy(base_render_vars())
            v2_vars["var"]["longhorn_data_engine"] = mode
            v2_vars["var"]["longhorn_v2_hugepages_2mi"] = 2048
            v2_vars["var"]["longhorn_v2_cpu_mask"] = "0xf"
            v2_vars["var"]["longhorn_v2_interrupt_mode"] = True
            v2_vars["local"]["longhorn_v2_enabled"] = True
            vals_dir = root / f"vals-{mode}"
            vals_dir.mkdir()
            v2_scratch = TerraformScratch(vals_dir, v2_vars)
            decoded = v2_scratch.render_yaml(longhorn_values_tpl)
            ds = decoded["defaultSettings"]
            if ds.get("v1DataEngine") is not expect_v1 or ds.get("v2DataEngine") is not True:
                fail(label, f"mode={mode} wrong v1/v2 flags: {ds!r}")
            for key, expected_val in (
                ("dataEngineHugepageEnabled", {"v2": "true"}),
                ("dataEngineMemorySize", {"v2": "4096"}),
                ("dataEngineInterruptModeEnabled", {"v2": "true"}),
                ("dataEngineCPUMask", {"v2": "0xf"}),
            ):
                if json.loads(ds.get(key, "")) != expected_val:
                    fail(label, f"mode={mode} wrong {key}: {ds.get(key)!r}")
            if expect_sc_default_v2:
                if decoded["persistence"].get("dataEngine") != "v2":
                    fail(label, f"mode=v2 must set persistence.dataEngine=v2: {decoded['persistence']!r}")
            elif "dataEngine" in decoded["persistence"]:
                fail(label, f"mode=both must keep default StorageClass on v1: {decoded['persistence']!r}")

        m_v2_dir = root / "m-v2"
        m_v2_dir.mkdir()
        v2_manifest = TerraformScratch(
            m_v2_dir,
            v1_manifest_vars | {"version": "v1.12.2", "longhorn_v2_enabled": True, "longhorn_replica_count": 2},
        ).render_string(longhorn_manifest_tpl)
        for required in (
            "kind: StorageClass",
            "name: longhorn-v2",
            "provisioner: driver.longhorn.io",
            'dataEngine: "v2"',
            'numberOfReplicas: "2"',
            'fsType: "ext4"',
        ):
            if required not in v2_manifest:
                fail(label, f"v2 longhorn.yaml missing {required!r}")

        # 3. Validate bash syntax + mocked execution of longhorn_v2_disk_register_script.
        register_script = extract_heredoc("longhorn_v2_disk_register_script").replace("$${KCTL[@]}", "${KCTL[@]}")
        register_script = register_script.replace("$${KH_LONGHORN_V2_LOCK_FILE:-/run/kube-hetzner-longhorn-v2-disk.lock}", "${KH_LONGHORN_V2_LOCK_FILE:-/run/kube-hetzner-longhorn-v2-disk.lock}")
        syntax = subprocess.run(["bash", "-n"], input=register_script, text=True, capture_output=True)
        if syntax.returncode != 0:
            fail(label, f"bash -n failed on longhorn_v2_disk_register_script: {syntax.stderr}")

        fake_bin = root / "bin"
        fake_bin.mkdir()
        (fake_bin / "sleep").write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
        (fake_bin / "flock").write_text(
            "#!/bin/sh\nif [ \"${KH_FAIL_FLOCK:-0}\" = \"1\" ]; then exit 1; fi\nexit 0\n",
            encoding="utf-8",
        )
        (fake_bin / "kubectl").write_text(
            """#!/usr/bin/env bash
set -euo pipefail
printf '%s\\n' "$*" >> "${KH_LOG:?}"
mode="${KH_MODE:?}"
state="${KH_STATE:?}"
n="$(cat "$state" 2>/dev/null || echo 0)"
n=$((n + 1))
echo "$n" > "$state"
case "$*" in
  *" get nodes.longhorn.io "*" -o jsonpath="*".spec.disks['"*)
    if [ "$mode" = "same-name" ]; then
      echo "/dev/disk/by-id/scsi-0HC_Volume_42"
    else
      echo ""
    fi
    ;;
  *" get nodes.longhorn.io "*" -o jsonpath="*"{range .spec.disks.*}"*)
    if [ "$mode" = "custom" ] || [ "$mode" = "same-name" ]; then
      echo "/dev/disk/by-id/scsi-0HC_Volume_42"
    fi
    ;;
  *" get nodes.longhorn.io "*" -o jsonpath="*"Ready"*)
    echo "True"
    ;;
  *" get nodes.longhorn.io "*" -o jsonpath="*"Schedulable"*)
    echo "True"
    ;;
  *" get nodes.longhorn.io "*)
    if [ "$mode" = "happy" ] && [ "$n" -eq 1 ]; then
      exit 1
    fi
    echo "node-ok"
    ;;
  *" patch nodes.longhorn.io "*)
    if [ "$mode" = "happy" ] && [ "$n" -eq 5 ]; then
      echo 'Error from server (Forbidden): admission webhook "validator.longhorn.io" denied the request: spec and status of disks on node agent-0 are being syncing and please retry later.' >&2
      exit 1
    fi
    echo "patched"
    ;;
  *)
    echo "unexpected kubectl call: $*" >&2
    exit 99
    ;;
esac
""",
            encoding="utf-8",
        )
        for path in fake_bin.iterdir():
            path.chmod(0o755)

        sim_script = register_script
        base_env = os.environ.copy() | {
            "PATH": f"{fake_bin}{os.pathsep}{os.environ['PATH']}",
            "KH_LONGHORN_V2_LOCK_FILE": str(root / "disk.lock"),
        }

        # 3a. Happy path: retries get node, applies block/auto patch, verifies Ready+Schedulable.
        happy_log = root / "happy.log"
        res = subprocess.run(
            ["bash", "-c", sim_script],
            env=base_env | {
                "KH_MODE": "happy",
                "KH_LOG": str(happy_log),
                "KH_STATE": str(root / "happy.state"),
                "NODE_NAME": "agent-0",
                "DISK_NAME": "kh-v2-42",
                "DISK_PATH": "/dev/disk/by-id/scsi-0HC_Volume_42",
                "LONGHORN_NS": "longhorn-system",
                "KUBECTL": "kubectl",
            },
            text=True,
            capture_output=True,
        )
        if res.returncode != 0:
            fail(label, f"happy disk registration failed: {res.stdout}{res.stderr}")
        happy_calls = happy_log.read_text(encoding="utf-8")
        if '"diskType":"block","diskDriver":"auto","path":"/dev/disk/by-id/scsi-0HC_Volume_42"' not in happy_calls:
            fail(label, f"happy disk registration missed expected merge patch: {happy_calls!r}")

        # 3b. Existing managed disk with same name/path must preserve operator-tuned settings (no overwrite patch) and still check Ready+Schedulable.
        same_log = root / "same.log"
        res = subprocess.run(
            ["bash", "-c", sim_script],
            env=base_env | {
                "KH_MODE": "same-name",
                "KH_LOG": str(same_log),
                "KH_STATE": str(root / "same.state"),
                "NODE_NAME": "agent-0",
                "DISK_NAME": "kh-v2-42",
                "DISK_PATH": "/dev/disk/by-id/scsi-0HC_Volume_42",
                "LONGHORN_NS": "longhorn-system",
                "KUBECTL": "kubectl",
            },
            text=True,
            capture_output=True,
        )
        same_calls = same_log.read_text(encoding="utf-8")
        if res.returncode != 0 or " patch nodes.longhorn.io " in same_calls or "Ready" not in same_calls:
            fail(label, f"same-name idempotency check failed: rc={res.returncode}, calls={same_calls!r}")

        # 3c. Custom existing disk path must skip duplicate patch.
        custom_log = root / "custom.log"
        res = subprocess.run(
            ["bash", "-c", sim_script],
            env=base_env | {
                "KH_MODE": "custom",
                "KH_LOG": str(custom_log),
                "KH_STATE": str(root / "custom.state"),
                "NODE_NAME": "agent-0",
                "DISK_NAME": "kh-v2-42",
                "DISK_PATH": "/dev/disk/by-id/scsi-0HC_Volume_42",
                "LONGHORN_NS": "longhorn-system",
                "KUBECTL": "kubectl",
            },
            text=True,
            capture_output=True,
        )
        if res.returncode != 0 or " patch nodes.longhorn.io " in custom_log.read_text(encoding="utf-8"):
            fail(label, f"existing custom disk path was not skipped cleanly: rc={res.returncode}")

        # 3d. flock timeout must fail closed without patching.
        flock_log = root / "flock.log"
        res = subprocess.run(
            ["bash", "-c", sim_script],
            env=base_env | {
                "KH_MODE": "happy",
                "KH_FAIL_FLOCK": "1",
                "KH_LOG": str(flock_log),
                "KH_STATE": str(root / "flock.state"),
                "NODE_NAME": "agent-0",
                "DISK_NAME": "kh-v2-42",
                "DISK_PATH": "/dev/disk/by-id/scsi-0HC_Volume_42",
                "LONGHORN_NS": "longhorn-system",
                "KUBECTL": "kubectl",
            },
            text=True,
            capture_output=True,
        )
        if res.returncode == 0 or " patch nodes.longhorn.io " in flock_log.read_text(encoding="utf-8"):
            fail(label, f"flock failure did not fail closed: rc={res.returncode}")

        # 3c. Reject unsafe disk names or non-/dev/ paths fail-closed.
        for bad_name, bad_path in (("BAD_NAME", "/dev/sdb"), ("kh-v2-1", "/tmp/evil")):
            bad_res = subprocess.run(
                ["bash", "-c", sim_script],
                env=base_env | {
                    "KH_MODE": "happy",
                    "KH_LOG": str(root / "bad.log"),
                    "KH_STATE": str(root / "bad.state"),
                    "NODE_NAME": "agent-0",
                    "DISK_NAME": bad_name,
                    "DISK_PATH": bad_path,
                    "LONGHORN_NS": "longhorn-system",
                    "KUBECTL": "kubectl",
                },
                text=True,
                capture_output=True,
            )
            if bad_res.returncode == 0:
                fail(label, f"register script accepted invalid input {bad_name!r} / {bad_path!r}")

        # 4. Variable validation negative tests (provider-free).
        variables_text = VARIABLES_TF.read_text(encoding="utf-8")
        extracted_vars = []
        for var_name in (
            "longhorn_data_engine",
            "longhorn_v2_hugepages_2mi",
            "longhorn_v2_cpu_mask",
            "longhorn_v2_interrupt_mode",
        ):
            start = variables_text.index(f'variable "{var_name}"')
            depth = 0
            end = start
            for idx in range(start, len(variables_text)):
                ch = variables_text[idx]
                if ch == "{":
                    depth += 1
                elif ch == "}":
                    depth -= 1
                    if depth == 0:
                        end = idx + 1
                        break
            extracted_vars.append(variables_text[start:end])

        val_dir = root / "var-val"
        val_dir.mkdir()
        (val_dir / "main.tf").write_text("\n\n".join(extracted_vars) + "\n", encoding="utf-8")
        tf_env = {k: v for k, v in os.environ.items() if k in {"PATH", "HOME", "TMPDIR"}}
        tf_env.update(TF_CLI_CONFIG_FILE="/dev/null", TF_IN_AUTOMATION="1")
        subprocess.run(["terraform", "init", "-input=false", "-no-color"], cwd=val_dir, env=tf_env, check=True, capture_output=True)
        for bad_var, expected_msg in (
            ("longhorn_data_engine=v3", 'one of "v1", "v2", or "both"'),
            ("longhorn_v2_hugepages_2mi=512", "integer between 1024"),
            ("longhorn_v2_hugepages_2mi=1024.5", "integer between 1024"),
            ("longhorn_v2_cpu_mask=0x0", "non-zero hexadecimal CPU bitmask"),
            ("longhorn_v2_cpu_mask=3", "non-zero hexadecimal CPU bitmask"),
        ):
            bad_plan = subprocess.run(
                ["terraform", "plan", "-input=false", "-no-color", f"-var={bad_var}"],
                cwd=val_dir, env=tf_env, text=True, capture_output=True,
            )
            normalized_err = " ".join((bad_plan.stdout + bad_plan.stderr).split())
            if bad_plan.returncode == 0 or expected_msg not in normalized_err:
                fail(label, f"variable validation failed to reject {bad_var}: {normalized_err}")

    print_pass(
        label,
        "V1 zero-diff, V2/both Helm multiTypeSetting JSON, longhorn-v2 StorageClass, mock disk registration, and variable negatives verified",
    )


def assert_persistent_volumes_contract() -> None:
    """Verify opt-in decoupled persistent_volumes slots, safe non-formatting mount/unmount/resize scripts, and zero-diff default (#2299)."""

    label = "persistent_volumes contract"
    vars_src = VARIABLES_TF.read_text(encoding="utf-8")
    agents_tf = AGENTS_TF.read_text(encoding="utf-8")
    contract_tf = (REPO_ROOT / "validation-contract.tf").read_text(encoding="utf-8")

    var_start = vars_src.index('variable "persistent_volumes"')
    var_end = vars_src.index("\nvariable ", var_start + 1)
    var_raw = vars_src[var_start:var_end]
    var_block = normalize_hcl(var_raw)
    for fragment in (
        "default={}",
        "nullable=false",
        "format=optional(bool,true)",
        'filesystem=optional(string,"ext4")',
        "mount_path=optional(string,null)",
        "longhorn_v2_disk=optional(bool,false)",
        "delete_protection=optional(bool,true)",
    ):
        if fragment not in var_block:
            fail(label, f"variable persistent_volumes missing {fragment!r}")

    for fragment in (
        'resource"hcloud_volume""persistent"',
        'resource"hcloud_volume_attachment""persistent"',
        'resource"terraform_data""configure_persistent_volume"',
        'resource"terraform_data""resize_persistent_volume"',
        "hcloud_volume_attachment.persistent",
        "terraform_data.configure_persistent_volume",
        "terraform_data.resize_persistent_volume",
        "formatted_persistent_volume_slots_by_agent",
    ):
        if fragment not in normalize_hcl(agents_tf):
            fail(label, f"agents.tf missing {fragment!r}")

    # Verify hcloud_volume.persistent never sets inline server_id (would destroy volume on server replacement)
    pv_res_start = agents_tf.index('resource "hcloud_volume" "persistent"')
    pv_res_end = agents_tf.index('resource "hcloud_volume_attachment" "persistent"', pv_res_start)
    if "server_id" in agents_tf[pv_res_start:pv_res_end]:
        fail(label, "hcloud_volume.persistent must not set inline server_id")

    for fragment in (
        "persistent_volumes[*].attach_to must resolve unambiguously",
        "Hetzner Cloud Volumes can only attach to servers in the exact same location",
        "Duplicate mount_path detected on an agent node combining persistent_volumes",
        "persistent_volumes[*].longhorn_v2_disk = true requires",
        "Hetzner Cloud servers support at most 16 attached volumes",
    ):
        if fragment not in contract_tf:
            fail(label, f"validation-contract.tf missing precondition message {fragment!r}")

    # Validate bash syntax + safety invariants on mount, resize, and unmount scripts
    mount_body = extract_heredoc("persistent_volume_mount_script_body").replace("$$", "$")
    resize_body = extract_heredoc("persistent_volume_resize_script_body").replace("$$", "$")
    unmount_body = extract_heredoc("persistent_volume_unmount_script_body").replace("$$", "$")
    bash_syntax_check(label, mount_body)
    bash_syntax_check(label, resize_body)
    bash_syntax_check(label, unmount_body)
    # Verify configure_persistent_volume fails closed before detach (never skips busy unmount via on_failure = continue or umount -l)
    cfg_pv_start = agents_tf.index('resource "terraform_data" "configure_persistent_volume"')
    cfg_pv_end = agents_tf.index('resource "terraform_data" "resize_persistent_volume"', cfg_pv_start)
    if "on_failure=continue" in normalize_hcl(agents_tf[cfg_pv_start:cfg_pv_end]):
        fail(label, "configure_persistent_volume must fail closed on busy unmount (must not set on_failure = continue)")
    if "umount -l" in unmount_body or "umount --lazy" in unmount_body:
        fail(label, "persistent_volume_unmount_script_body must require a clean unmount (no lazy umount)")

    for forbidden in ("mkfs", "wipefs"):
        if forbidden in mount_body or forbidden in resize_body or forbidden in unmount_body:
            fail(label, f"persistent volume scripts must never format/wipe data ({forbidden!r})")

    # Mocked execution test: mount refuses mismatched fstype, refuses missing UUID, succeeds on matching ext4,
    # and unmount strips only matching UUID/device without harming an unrelated volume mounted at the same path.
    with tempfile.TemporaryDirectory(prefix="kh-pv-sim-") as directory:
        sim_dir = Path(directory)
        bin_dir = sim_dir / "bin"
        bin_dir.mkdir()
        fake_dev = sim_dir / "fake-dev"
        fake_dev.write_text("", encoding="utf-8")
        fake_mount = sim_dir / "var-longhorn"
        fake_fstab = sim_dir / "fstab"
        fake_fstab.write_text("# initial fstab\nUUID=9999-other /var/other ext4 discard,nofail,defaults 0 0\n", encoding="utf-8")
        blkid_type = sim_dir / "blkid_type"
        blkid_uuid = sim_dir / "blkid_uuid"
        log_file = sim_dir / "calls.log"
        for tool, body in (
            ("systemctl", "#!/bin/sh\nexit 0\n"),
            ("sleep", "#!/bin/sh\nexit 0\n"),
            ("udevadm", "#!/bin/sh\nexit 0\n"),
            ("flock", "#!/bin/sh\nexit 0\n"),
            ("sync", f"#!/bin/sh\necho sync >> {log_file}\nexit 0\n"),
            (
                "blkid",
                f"#!/bin/sh\ncase \"$*\" in *-s\\ TYPE*) cat {blkid_type};; *) cat {blkid_uuid};; esac\n",
            ),
            ("findmnt", "#!/bin/sh\nexit 1\n"),
            ("mountpoint", "#!/bin/sh\nexit 1\n"),
            ("mount", f"#!/bin/sh\necho \"mount $*\" >> {log_file}\nexit 0\n"),
            ("resize2fs", f"#!/bin/sh\necho \"resize2fs $*\" >> {log_file}\nexit 0\n"),
            ("xfs_growfs", f"#!/bin/sh\necho \"xfs_growfs $*\" >> {log_file}\nexit 0\n"),
            ("umount", f"#!/bin/sh\necho \"umount $*\" >> {log_file}\nexit 0\n"),
        ):
            p = bin_dir / tool
            p.write_text(body, encoding="utf-8")
            p.chmod(0o755)
        patched_mount = (
            mount_body.replace('[ -b "$DEVICE" ]', '[ -e "$DEVICE" ]')
            .replace("/etc/fstab", str(fake_fstab))
        )
        sim_env = {"PATH": f"{bin_dir}:{os.environ['PATH']}", "KH_FSTAB_LOCK": str(sim_dir / "fstab.lock")}
        # 1) Mismatched filesystem rejected
        blkid_type.write_text("xfs\n", encoding="utf-8")
        blkid_uuid.write_text("1111-2222\n", encoding="utf-8")
        bad_fs = subprocess.run(
            ["bash", "-euo", "pipefail", "-c", f"DEVICE='{fake_dev}'; MOUNT_PATH='{fake_mount}'; FSTYPE='ext4'\n{patched_mount}"],
            env=sim_env,
            text=True,
            capture_output=True,
        )
        if bad_fs.returncode == 0 or "does not match configured filesystem" not in bad_fs.stderr:
            fail(label, f"mount script failed to reject mismatched fstype: {bad_fs.stdout}{bad_fs.stderr}")
        # 2) Matching ext4 mounts, grows, and writes UUID to fstab (preserving unrelated entries)
        blkid_type.write_text("ext4\n", encoding="utf-8")
        ok_fs = subprocess.run(
            ["bash", "-euo", "pipefail", "-c", f"DEVICE='{fake_dev}'; MOUNT_PATH='{fake_mount}'; FSTYPE='ext4'\n{patched_mount}"],
            env=sim_env,
            text=True,
            capture_output=True,
        )
        if ok_fs.returncode != 0:
            fail(label, f"mount script failed on valid ext4: {ok_fs.stdout}{ok_fs.stderr}")
        fstab_txt = fake_fstab.read_text(encoding="utf-8")
        if f"UUID=1111-2222 {fake_mount} ext4 discard,nofail,defaults 0 0" not in fstab_txt or "UUID=9999-other" not in fstab_txt:
            fail(label, f"mount script fstab unexpected: {fstab_txt!r}")
        # 3) Unmount removes matching UUID and preserves unrelated UUID at the same mount_path
        fake_fstab.write_text(
            f"# initial fstab\nUUID=1111-2222 {fake_mount} ext4 discard,nofail,defaults 0 0\nUUID=3333-replacement {fake_mount} ext4 discard,nofail,defaults 0 0\n",
            encoding="utf-8",
        )
        patched_unmount = (
            unmount_body.replace('[ -b "$DEVICE" ]', '[ -e "$DEVICE" ]')
            .replace("/etc/fstab", str(fake_fstab))
        )
        ok_umount = subprocess.run(
            ["bash", "-euo", "pipefail", "-c", f"DEVICE='{fake_dev}'; MOUNT_PATH='{fake_mount}'\n{patched_unmount}"],
            env=sim_env,
            text=True,
            capture_output=True,
        )
        if ok_umount.returncode != 0:
            fail(label, f"unmount script failed: {ok_umount.stdout}{ok_umount.stderr}")
        post_fstab = fake_fstab.read_text(encoding="utf-8")
        if "1111-2222" in post_fstab or "UUID=3333-replacement" not in post_fstab:
            fail(label, f"unmount script did not preserve unrelated UUID at same path: {post_fstab!r}")
        # 4) Busy mount fails closed and leaves /etc/fstab untouched
        fake_fstab.write_text(
            f"# initial fstab\nUUID=1111-2222 {fake_mount} ext4 discard,nofail,defaults 0 0\n",
            encoding="utf-8",
        )
        (bin_dir / "mountpoint").write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
        (bin_dir / "findmnt").write_text(f"#!/bin/sh\necho '{fake_dev}'\n", encoding="utf-8")
        (bin_dir / "umount").write_text("#!/bin/sh\nexit 1\n", encoding="utf-8")
        busy_umount = subprocess.run(
            ["bash", "-euo", "pipefail", "-c", f"DEVICE='{fake_dev}'; MOUNT_PATH='{fake_mount}'\n{patched_unmount}"],
            env=sim_env,
            text=True,
            capture_output=True,
        )
        if busy_umount.returncode == 0 or "still busy" not in busy_umount.stderr:
            fail(label, f"unmount script must fail closed on busy mount: {busy_umount.stdout}{busy_umount.stderr}")
        if "UUID=1111-2222" not in fake_fstab.read_text(encoding="utf-8"):
            fail(label, "unmount script must keep /etc/fstab intact when unmount fails closed")

    # Stateful provider-free Terraform check: variable negatives + real agents.tf & validation-contract.tf
    # detached/unresolved/collision/overlap evaluation + move/detach/online-resize graph checks!
    agents_pv_locals = agents_tf[
        agents_tf.index("  persistent_volume_candidate_agent_keys = {"):
        agents_tf.index("  persistent_volume_configure_input_by_slot = {")
    ]
    agents_v2_local = agents_tf[
        agents_tf.index("  longhorn_v2_block_disks = merge("):
        agents_tf.index("\n}\n\nresource \"terraform_data\" \"agent_config\"")
    ]
    pv_preconditions = contract_tf[
        contract_tf.index("    precondition {\n      condition = alltrue([\n        for slot_key, vol in var.persistent_volumes :\n        length(coalesce("):
        contract_tf.index("\n  }\n}\n\n# Guard: every rendered/merged Helm values")
    ]

    with tempfile.TemporaryDirectory(prefix="kh-pv-state-") as directory:
        state_dir = Path(directory)
        (state_dir / "main.tf").write_text(
            f"""
variable "cluster_name" {{
  type    = string
  default = "k3s"
}}
variable "enable_longhorn" {{
  type    = bool
  default = false
}}
variable "longhorn_data_engine" {{
  type    = string
  default = "v1"
}}
variable "agent_keys" {{
  type    = set(string)
  default = ["0-0-storage", "0-1-storage"]
}}

{var_raw}

locals {{
  longhorn_v2_enabled = var.longhorn_data_engine != "v1"
  control_plane_nodes = {{}}
  attached_agent_volumes = {{}}
  attached_control_plane_volumes = {{}}
  agent_nodes = {{
    for k in var.agent_keys : k => {{
      nodepool_name        = "storage"
      index                = tonumber(split("-", k)[1])
      location             = "fsn1"
      longhorn_volume_size = 0
      longhorn_mount_path  = "/var/longhorn"
      disable_longhorn_v2  = false
      attached_volumes     = []
    }}
  }}
{agents_pv_locals}
{agents_v2_local}
}}

resource "terraform_data" "validation_contract" {{
  input = true
  lifecycle {{
{pv_preconditions}
  }}
}}

resource "terraform_data" "agent" {{
  for_each = var.agent_keys
  input    = each.key
}}

resource "terraform_data" "pv" {{
  for_each = var.persistent_volumes
  input    = {{ size = each.value.size, location = each.value.location }}
}}

resource "terraform_data" "pv_attachment" {{
  for_each = local.persistent_volume_target_agent_key
  triggers_replace = {{
    volume_id = terraform_data.pv[each.key].id
    server_id = terraform_data.agent[each.value].id
  }}
}}

resource "terraform_data" "pv_configure" {{
  for_each = local.formatted_attached_persistent_volumes
  triggers_replace = {{
    agent_id      = terraform_data.agent[local.persistent_volume_target_agent_key[each.key]].id
    volume_id     = terraform_data.pv[each.key].id
    attachment_id = terraform_data.pv_attachment[each.key].id
    mount_path    = local.persistent_volume_mount_path[each.key]
    filesystem    = each.value.filesystem
  }}
}}

resource "terraform_data" "pv_resize" {{
  for_each = local.formatted_attached_persistent_volumes
  triggers_replace = {{
    agent_id    = terraform_data.agent[local.persistent_volume_target_agent_key[each.key]].id
    volume_id   = terraform_data.pv[each.key].id
    volume_size = each.value.size
    mount_path  = local.persistent_volume_mount_path[each.key]
    filesystem  = each.value.filesystem
  }}
}}
""",
            encoding="utf-8",
        )
        tf_env = {k: v for k, v in os.environ.items() if k in {"PATH", "HOME", "TMPDIR"}}
        tf_env.update(TF_CLI_CONFIG_FILE="/dev/null", TF_IN_AUTOMATION="1")

        def run_tf(*args: str) -> subprocess.CompletedProcess[str]:
            res = subprocess.run(["terraform", *args], cwd=state_dir, env=tf_env, text=True, capture_output=True)
            if res.returncode != 0:
                fail(label, f"terraform {' '.join(args)} failed: {res.stdout}{res.stderr}")
            return res

        def plan_actions(*extra: str) -> dict[str, list[str]]:
            plan_file = state_dir / "plan.out"
            run_tf("plan", "-input=false", "-no-color", f"-out={plan_file}", *extra)
            shown = run_tf("show", "-json", str(plan_file))
            data = json.loads(shown.stdout)
            return {rc["address"]: rc["change"]["actions"] for rc in data.get("resource_changes", [])}

        run_tf("init", "-input=false", "-no-color")
        default_actions = plan_actions()
        if any("pv" in addr for addr in default_actions):
            fail(label, f"default empty persistent_volumes created unexpected resources: {default_actions!r}")

        # Negative tests against BOTH variables.tf AND real validation-contract.tf preconditions
        for bad_var, expected_msg in (
            ('persistent_volumes={"Bad_Slot"={size=20,location="fsn1"}}', "lowercase DNS-safe slot name"),
            ('persistent_volumes={"s0"={size=null,location="fsn1"}}', "integer size between 10 and 10240"),
            ('persistent_volumes={"s0"={size=5,location="fsn1"}}', "integer size between 10 and 10240"),
            ('persistent_volumes={"s0"={size=20.5,location="fsn1"}}', "integer size between 10 and 10240"),
            ('persistent_volumes={"s0"={size=20,location="mars1"}}', "supported Hetzner Cloud location"),
            ('persistent_volumes={"s0"={size=20,location="fsn1",attach_to={nodepool=null,node_index="0"}}}', "non-negative integer string"),
            ('persistent_volumes={"s0"={size=20,location="fsn1",attach_to={nodepool="storage",node_index="abc"}}}', "non-negative integer string"),
            ('persistent_volumes={"s0"={size=20,location="fsn1",format=true,longhorn_v2_disk=true}}', "longhorn_v2_disk = false"),
            ('persistent_volumes={"s0"={size=20,location="fsn1",format=false,mount_path="/var/longhorn"}}', "must omit mount_path"),
            ('persistent_volumes={"s0"={size=20,location="fsn1",format=true,mount_path="/etc/bad"}}', "safe absolute path under /var"),
            ('persistent_volumes={"s0"={size=20,location="fsn1",name="bad name/1"}}', "1 to 64 characters starting with an alphanumeric"),
            ('persistent_volumes={"s0"={size=20,location="fsn1",name="dup"},"s1"={size=20,location="fsn1",name="dup"}}', "must be unique across all slots"),
            ('persistent_volumes={"s0"={size=20,location="fsn1"},"other"={size=20,location="fsn1",name="k3s-pv-s0"}}', "Effective persistent_volumes names"),
            ('persistent_volumes={"s0"={size=20,location="fsn1",attach_to={nodepool="missing",node_index="0"}}}', "must resolve unambiguously to an existing static agent"),
            ('persistent_volumes={"s0"={size=20,location="nbg1",attach_to={nodepool="storage",node_index="0"}}}', "exact same location"),
            ('persistent_volumes={"s0"={size=20,location="fsn1",attach_to={nodepool="storage",node_index="0"},mount_path="/var/longhorn"},"s1"={size=20,location="fsn1",attach_to={nodepool="storage",node_index="0"},mount_path="/var/longhorn/sub"}}', "Overlapping nested mount_path prefixes"),
            ('persistent_volumes={"s0"={size=20,location="fsn1",format=false,longhorn_v2_disk=true}}', "longhorn_v2_disk = true requires"),
        ):
            bad = subprocess.run(
                ["terraform", "plan", "-input=false", "-no-color", f"-var={bad_var}"],
                cwd=state_dir,
                env=tf_env,
                text=True,
                capture_output=True,
            )
            norm = " ".join((bad.stdout + bad.stderr).split())
            if bad.returncode == 0 or expected_msg not in norm:
                fail(label, f"persistent_volumes validation failed to reject {bad_var}: {norm}")

        # Verify detached (attach_to = null) passes cleanly with REAL agents.tf + validation-contract.tf (regression guard for P0-1/P0-2!)
        pv_detached = 'persistent_volumes={"s0"={size=20,location="fsn1",attach_to=null}}'
        detached_init_actions = plan_actions(f"-var={pv_detached}")
        if detached_init_actions.get('terraform_data.pv["s0"]') != ["create"]:
            fail(label, f"detached persistent volume failed to plan cleanly: {detached_init_actions!r}")

        # Apply attached to node 0, then move to node 1: pv must stay no-op!
        pv_node0 = 'persistent_volumes={"s0"={size=20,location="fsn1",attach_to={nodepool="storage",node_index="0"}}}'
        pv_node1 = 'persistent_volumes={"s0"={size=20,location="fsn1",attach_to={nodepool="storage",node_index="1"}}}'
        pv_grown = 'persistent_volumes={"s0"={size=40,location="fsn1",attach_to={nodepool="storage",node_index="0"}}}'
        run_tf("apply", "-auto-approve", "-input=false", "-no-color", f"-var={pv_node0}")

        move_actions = plan_actions(f"-var={pv_node1}")
        if move_actions.get('terraform_data.pv["s0"]') != ["no-op"]:
            fail(label, f"moving persistent volume across servers must not touch underlying volume: {move_actions!r}")
        if move_actions.get('terraform_data.pv_attachment["s0"]') != ["delete", "create"]:
            fail(label, f"moving persistent volume must replace attachment: {move_actions!r}")

        # Growing size must NOT replace pv_configure (no unmount!), only pv_resize!
        grow_actions = plan_actions(f"-var={pv_grown}")
        if grow_actions.get('terraform_data.pv_configure["s0"]') != ["no-op"]:
            fail(label, f"online volume growth must not replace configure_persistent_volume (no unmount!): {grow_actions!r}")
        if grow_actions.get('terraform_data.pv_resize["s0"]') != ["delete", "create"]:
            fail(label, f"online volume growth must trigger resize_persistent_volume: {grow_actions!r}")

        # Detaching (attach_to = null) deletes attachment & configure, keeps pv untouched!
        detach_actions = plan_actions(f"-var={pv_detached}")
        if detach_actions.get('terraform_data.pv["s0"]') != ["no-op"]:
            fail(label, f"detaching persistent volume must keep underlying volume intact: {detach_actions!r}")
        if detach_actions.get('terraform_data.pv_attachment["s0"]') != ["delete"]:
            fail(label, f"detaching persistent volume must delete attachment: {detach_actions!r}")

    print_pass(
        label,
        "zero-diff empty default, real-module detached/unresolved/overlap contract checks, flock-locked non-formatting mount/unmount, move/detach preservation, and no-unmount online resize verified",
    )


def main() -> int:
    if shutil.which("terraform") is None:
        print("FAIL terraform: terraform binary not found", file=sys.stderr)
        return 1
    if shutil.which("bash") is None:
        print("FAIL bash: bash binary not found", file=sys.stderr)
        return 1

    temp_dir = Path(tempfile.mkdtemp(prefix="kh-render-harness-"))
    try:
        render_vars = base_render_vars()
        bootstrap_scratch = TerraformScratch(temp_dir, render_vars)
        render_vars["cloudinit_runcmd_common"] = bootstrap_scratch.render_string(
            bootstrap_scratch.write_template(
                "cloudinit_runcmd_common",
                extract_heredoc("cloudinit_runcmd_common"),
            )
        )
        scratch = TerraformScratch(temp_dir, render_vars)
        assert_addon_default_versions()
        assert_agent_floating_ip_config_contract()
        assert_agent_private_ipv4_contract(scratch)
        assert_agent_extra_firewall_ids_contract(scratch)
        assert_hcloud_ssh_key_selector_contract(scratch)
        assert_autoscaler_network_env_contract()
        assert_autoscaler_user_data_limit_contract()
        assert_static_user_data_limit_contract()
        assert_calico_kustomization_contract()
        assert_secrets_encryption_lifecycle_contract()
        assert_config_update_bootstrap_contract(scratch)
        assert_kured_sentinel_host_path_contract(scratch)
        assert_upgrade_window_contract(scratch)
        assert_tailscale_single_network_ccm_contract(scratch)
        assert_opensuse_ssh_cloudinit_contract()
        assert_baked_selinux_package_contract()
        assert_kubernetes_artifact_architecture_contract()
        run_helm_checks(scratch)
        run_shell_checks(scratch)
        post_install_readiness_script = scratch.render_string(
            scratch.write_template(
                "post_install_readiness_retry",
                extract_heredoc("post_install_readiness_wait_script"),
            )
        )
        run_post_install_readiness_deployment_retry_simulation(post_install_readiness_script)
        run_post_install_readiness_deadline_simulation(post_install_readiness_script)
        run_post_install_readiness_daemonset_simulation(post_install_readiness_script)
        run_cloudinit_checks(scratch)
        assert_health_checker_first_boot_contract()
        assert_static_os_update_service_ordering_contract()
        run_metadata_route_repair_checks()
        run_node_annotation_cloudinit_checks(scratch)
        run_autoscaler_standard_node_ip_checks()
        run_autoscaler_tailscale_bootstrap_scope_checks()
        run_autoscaler_os_upgrade_timer_checks()
        run_autoscaler_overlay_node_ip_checks()
        run_autoscaler_manifest_checks(scratch)
        run_kubeconfig_checks(scratch)
        assert_control_plane_delete_protection_contract()
        run_coredns_aaaa_filter_checks()
        run_kustomization_path_checks(scratch)
        assert_ssh_port_migration_contract(scratch)
        assert_autoscaler_hooks_and_raw_volumes_contract()
        assert_k3s_kube_proxy_and_haproxy_trust_contract()
        assert_nat_router_staged_migration_contract()
        assert_agent_drain_on_destroy_contract()
        assert_leap_immutable_contract(scratch)
        assert_longhorn_v2_data_engine_contract(scratch)
        assert_persistent_volumes_contract()
    except HarnessFailure as exc:
        print(str(exc), file=sys.stderr)
        return 1
    finally:
        shutil.rmtree(temp_dir, ignore_errors=True)

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
