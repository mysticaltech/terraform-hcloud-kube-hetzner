# /// script
# dependencies = ["python-hcl2==7.3.1"]
# ///
"""Provider-free channel plans using production HCL and upgrade templates.

Run with uv run scripts/tests/test_kubernetes_channels.py --cli terraform
or --cli tofu. --repo allows testing an original PR head without modifying it.
"""

import argparse
import json
import os
from pathlib import Path
import subprocess
import tempfile

import hcl2


def source_nodes(repo, filename, kind):
    source = (repo / filename).read_text()
    if filename == "locals.tf":
        # Limit parsing to the reviewed release section, not unrelated shell heredocs.
        start = source.index("  k3s_channel_release_manifest = {")
        end = source.index("  required_kubernetes_artifact_architectures =", start)
        addons_start = source.index("  disable_rke2_extras =")
        addons_end = source.index("  # Determine if scheduling", addons_start)
        gateway_start = source.index("  gateway_api_crds_version ")
        gateway_end = source.index("  cilium_routing_mode_effective ", gateway_start)
        source = "locals {\n" + source[start:end] + source[addons_start:addons_end] + source[gateway_start:gateway_end] + "\n}"
    for node in hcl2.parses(source).find_data(kind):
        yield str(node.children[0].children[0]), source[node.meta.start_pos:node.meta.end_pos]


def ingress_expression(repo, filename):
    source = (repo / filename).read_text()
    if filename == "init.tf":
        start = source.index('  # Generating rke2 master config file')
        end = source.index('\n  provisioner "file"', source.index('destination = "/tmp/config.yaml"', start))
        source = source[start:end]
    else:
        start = source.index("  rke2-config =")
        end = source.index("  k3s-config =", start)
        source = "locals {\n" + source[start:end] + "\n}"
    # Check the real outer merge, then evaluate its ingress-related arguments.
    for node in hcl2.parses(source).find_data("function_call"):
        if str(node.children[0].children[0]) != "merge":
            continue
        arguments_node = next(child for child in node.children if getattr(child, "data", None) == "arguments")
        argument_nodes = [arg for arg in arguments_node.children
                          if hasattr(arg, "meta") and arg.data != "new_line_or_comment"]
        arguments = [source[arg.meta.start_pos:arg.meta.end_pos].strip() for arg in argument_nodes]
        if "var.control_planes_custom_config" not in arguments:
            continue
        assert arguments.count("local.rke2_ingress_config") == 1, filename
        assert arguments.index("local.rke2_ingress_config") < arguments.index("var.control_planes_custom_config"), filename
        base = argument_nodes[0]
        disable = [source[element.meta.start_pos:element.meta.end_pos]
                   for element in base.find_data("object_elem")
                   if source[element.meta.start_pos:element.meta.end_pos].strip().startswith("disable ")]
        assert len(disable) == 1 and "local.disable_rke2_extras" in disable[0], filename
        return "merge({" + disable[0] + "}, local.rke2_ingress_config, var.control_planes_custom_config)"
    raise AssertionError(f"No RKE2 server config merge in {filename}")


def configuration(repo):
    variables = [text for kind, text in source_nodes(repo, "variables.tf", "block")
                 if kind == "variable" and any(text.startswith(f'variable "{name}"')
                     for name in ("k3s_channel", "k3s_version", "k3s_bootstrap_version",
                                  "rke2_channel", "rke2_version", "rke2_bootstrap_version",
                                  "control_planes_custom_config", "ingress_controller",
                                  "gateway_api_version", "cilium_gateway_api_enabled",
                                  "traefik_provider_kubernetes_gateway_enabled"))]
    conditions = [text for kind, text in source_nodes(repo, "validation-contract.tf", "block")
                  if kind == "precondition" and any(
                      marker in text for d in ("k3s", "rke2") for marker in (
                          f'"When {d}_version is empty',
                          f'"{d}_bootstrap_version cannot be set together',
                          f'"When {d}_channel is an explicit minor channel',
                      ))]
    names = {f"{d}_{suffix}" for d in ("k3s", "rke2") for suffix in
             ("channel_release_manifest", "release_sha256_manifest", "initial_version", "reviewed_sha256")}
    names.update(("disable_rke2_extras", "rke2_ingress_config"))
    names.update(("gateway_api_crds_version", "gateway_api_crds_enabled", "gateway_api_standard_crds_resources"))
    # Preserve expression spelling, including quoted tuple elements, via AST positions.
    locals_source = [text for name, text in source_nodes(repo, "locals.tf", "attribute") if name in names]
    assert len(variables) == 11 and len(conditions) == 6 and len(locals_source) == 13
    outputs = {}
    for distro, template in (("k3s", "plans.yaml.tpl"), ("rke2", "plans_rke2.yaml.tpl")):
        outputs[distro] = {
            "version": f"${{local.{distro}_initial_version}}",
            "digests": f"${{local.{distro}_reviewed_sha256}}",
            "plans": '${templatefile(' + json.dumps(str(repo / "templates" / template)) + ', {'
                     f'channel = var.{distro}_channel, version = var.{distro}_version, '
                     'drain = false, disable_eviction = false, upgrade_window = null})}',
        }
    for filename, name in (("init.tf", "bootstrap_ingress"), ("control_planes.tf", "steady_ingress")):
        outputs["rke2"][name] = "${" + ingress_expression(repo, filename) + "}"
    outputs["rke2"]["gateway"] = {
        "enabled": "${local.gateway_api_crds_enabled}",
        "version": "${local.gateway_api_crds_version}",
        "resources": "${local.gateway_api_standard_crds_resources}",
    }
    # Gateway cases use explicit pins; this fixture does not test semvers-derived versions.
    locals_source.append('gateway_api_crds_derived_version = "fixture-not-a-derived-version"')
    return ("\n".join(variables) + '\nlocals {\n' + "\n".join(locals_source) +
            '\n}\nresource "terraform_data" "channels" {\n lifecycle {\n' +
            "\n".join(conditions) + "\n}\n}\n", {"output": {"channels": {"value": outputs}}})


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--cli", choices=("terraform", "tofu"), default="terraform")
    parser.add_argument("--repo", type=Path, default=Path(__file__).resolve().parents[2])
    args = parser.parse_args()
    repo = args.repo.resolve()
    env = {key: value for key, value in os.environ.items() if key in {"PATH", "HOME", "TMPDIR"}}
    env.update(TF_CLI_CONFIG_FILE="/dev/null", TF_IN_AUTOMATION="1")
    with tempfile.TemporaryDirectory(prefix="kh-channel-", dir="/tmp") as directory:
        root = Path(directory)
        source, outputs = configuration(repo)
        (root / "main.tf").write_text(source)
        (root / "outputs.tf.json").write_text(json.dumps(outputs))

        def run(*command):
            return subprocess.run([args.cli, *command], cwd=root, env=env, text=True, capture_output=True)

        def checked(*command):
            result = run(*command)
            assert result.returncode == 0, result.stdout + result.stderr
            return result.stdout

        checked("fmt")
        checked("init", "-backend=false", "-input=false")
        checked("validate", "-no-color")

        plan_count = 0

        def plan(values, error=None):
            nonlocal plan_count
            plan_count += 1
            result = run("plan", "-refresh=false", "-input=false", "-no-color", "-out=plan",
                         *(f"-var={key}={value}" for key, value in values.items()))
            if error:
                assert result.returncode != 0 and error in result.stdout + result.stderr, result.stdout + result.stderr
                return None
            assert result.returncode == 0, result.stdout + result.stderr
            data = json.loads(checked("show", "-json", "plan"))
            assert all("delete" not in change["change"]["actions"] for change in data["resource_changes"])
            return data["planned_values"]["outputs"]["channels"]["value"]

        defaults = plan({})
        assert defaults["k3s"]["version"] == "v1.37.4+k3s1"
        assert defaults["rke2"]["version"] == "v1.32.5+rke2r1"
        assert defaults["k3s"]["plans"].count("channels/stable") == 2
        assert defaults["rke2"]["plans"].count("version: v1.32.5+rke2r1") == 2
        legacy_ingress = {"disable": ["rke2-ingress-nginx"]}
        assert defaults["rke2"]["bootstrap_ingress"] == defaults["rke2"]["steady_ingress"] == legacy_ingress
        assert plan({"rke2_channel": "v1.36"}) == defaults
        print(f"PASS {args.cli}: K3s stable boots v1.37.4+k3s1; RKE2 exact default still overrides channel")

        minor_channels = {
            "k3s": {"v1.36": "v1.36.8+k3s1", "v1.37": "v1.37.4+k3s1"},
            "rke2": {"v1.36": "v1.36.8+rke2r1", "v1.37": "v1.37.4+rke2r1"},
        }
        expected_channels = {
            "k3s": {"stable": "v1.37.4+k3s1", "latest": "v1.37.4+k3s1", **minor_channels["k3s"]},
            "rke2": {"stable": "v1.37.4+rke2r1", "latest": "v1.37.4+rke2r1", **minor_channels["rke2"]},
        }
        for distro, minors in minor_channels.items():
            release = minors["v1.36"]
            for channel in ("stable", "latest", "testing", *minors):
                result = plan({f"{distro}_channel": channel, f"{distro}_version": ""})[distro]
                assert result["plans"].count(f"channel: https://update.{distro}.io/v1-release/channels/{channel}") == 2
                if channel in expected_channels[distro]:
                    pinned = expected_channels[distro][channel]
                    assert result["version"] == pinned
                    assert set(result["digests"]) == {"amd64", "arm64"}
                    assert all(len(digest) == 64 for digest in result["digests"].values())
                    exact = plan({f"{distro}_channel": channel, f"{distro}_version": pinned})[distro]
                    assert exact["version"] == pinned and exact["digests"] == result["digests"]
                    assert exact["plans"].count(f"version: {pinned}") == 2
                    assert "channel: https://" not in exact["plans"]
                if distro == "rke2":
                    minor = int(result["version"].split(".")[1])
                    expected = {"disable": legacy_ingress["disable"] + (["rke2-gateway-api-crd"] if minor >= 37 else [])}
                    if minor >= 36:
                        expected["ingress-controller"] = ["none"]
                    assert result["bootstrap_ingress"] == result["steady_ingress"] == expected
            plan({f"{distro}_channel": "v1.38", f"{distro}_version": ""}, "Invalid value for variable")
            plan({f"{distro}_channel": "v1.35", f"{distro}_version": ""}, f"When {distro}_version is empty")
            custom = plan({f"{distro}_channel": "v1.35", f"{distro}_version": release})[distro]
            assert custom["version"] == release and custom["plans"].count(f"version: {release}") == 2
            print(f"PASS {args.cli} {distro}: supported channels, pinned bootstrap/digests, exact precedence, unsupported channels")
        preserved = plan({"k3s_channel": "v1.33", "k3s_version": ""})["k3s"]
        assert preserved["version"] == "v1.33.13+k3s2"
        assert preserved["plans"].count("channels/v1.33") == 2
        print(f"PASS {args.cli}: K3s v1.33 preservation channel")

        # Separate bootstrap version overrides (#2317): pin initial/autoscaler bootstrap while SUC follows channel
        for k3s_boot_ver in ("v1.36.7+k3s1", "v1.36.8+k3s1"):
            k3s_boot = plan({"k3s_channel": "v1.36", "k3s_bootstrap_version": k3s_boot_ver})["k3s"]
            assert k3s_boot["version"] == k3s_boot_ver
            assert set(k3s_boot["digests"]) == {"amd64", "arm64"}
            assert k3s_boot["plans"].count("channel: https://update.k3s.io/v1-release/channels/v1.36") == 2
        k3s_boot_135 = plan({"k3s_channel": "v1.35", "k3s_bootstrap_version": "v1.35.12+k3s1"})["k3s"]
        assert k3s_boot_135["version"] == "v1.35.12+k3s1"
        assert set(k3s_boot_135["digests"]) == {"amd64", "arm64"}
        assert k3s_boot_135["plans"].count("channel: https://update.k3s.io/v1-release/channels/v1.35") == 2
        k3s_boot_unlisted = plan({"k3s_channel": "v1.35", "k3s_bootstrap_version": "v1.35.4+k3s1"})["k3s"]
        assert k3s_boot_unlisted["version"] == "v1.35.4+k3s1"
        assert k3s_boot_unlisted["plans"].count("channel: https://update.k3s.io/v1-release/channels/v1.35") == 2
        for rke2_boot_ver in ("v1.36.7+rke2r1", "v1.36.8+rke2r1"):
            rke2_boot = plan({"rke2_version": "", "rke2_channel": "v1.36", "rke2_bootstrap_version": rke2_boot_ver})["rke2"]
            assert rke2_boot["version"] == rke2_boot_ver
            assert set(rke2_boot["digests"]) == {"amd64", "arm64"}
            assert rke2_boot["plans"].count("channel: https://update.rke2.io/v1-release/channels/v1.36") == 2
            assert rke2_boot["bootstrap_ingress"] == {"disable": ["rke2-ingress-nginx"], "ingress-controller": ["none"]}
        rke2_boot_135 = plan({"rke2_version": "", "rke2_channel": "v1.35", "rke2_bootstrap_version": "v1.35.12+rke2r1"})["rke2"]
        assert rke2_boot_135["version"] == "v1.35.12+rke2r1"
        assert set(rke2_boot_135["digests"]) == {"amd64", "arm64"}
        assert rke2_boot_135["plans"].count("channel: https://update.rke2.io/v1-release/channels/v1.35") == 2
        plan({"k3s_version": "v1.36.3+k3s1", "k3s_bootstrap_version": "v1.36.7+k3s1"},
             "k3s_bootstrap_version cannot be set together with k3s_version")
        plan({"rke2_bootstrap_version": "v1.36.7+rke2r1"},
             "rke2_bootstrap_version cannot be set together with rke2_version")
        plan({"k3s_channel": "v1.36", "k3s_bootstrap_version": "v1.37.3+k3s1"},
             "must match that same minor version")
        plan({"rke2_version": "", "rke2_channel": "v1.36", "rke2_bootstrap_version": "v1.37.3+rke2r1"},
             "must match that same minor version")
        print(f"PASS {args.cli}: k3s/rke2_bootstrap_version separates bootstrap pin from live SUC channel with mutual-exclusion & minor-alignment guards")
        for version in ("v1.35.0+rke2r1", "v1.36.0+rke2r1", "v1.37.0+rke2r1"):
            result = plan({"rke2_version": version})["rke2"]
            expected = {"disable": legacy_ingress["disable"] + (["rke2-gateway-api-crd"] if "v1.37." in version else [])}
            if "v1.35." not in version:
                expected["ingress-controller"] = ["none"]
            assert result["bootstrap_ingress"] == result["steady_ingress"] == expected
        override = plan({"rke2_version": "v1.37.0+rke2r1",
                         "control_planes_custom_config": '{"ingress-controller"=["traefik"]}'})["rke2"]
        assert override["bootstrap_ingress"]["ingress-controller"] == override["steady_ingress"]["ingress-controller"] == ["traefik"]
        for controller in ("traefik", "nginx", "none"):
            result = plan({"rke2_version": "v1.37.0+rke2r1", "ingress_controller": controller})["rke2"]
            expected = {"disable": ["rke2-ingress-nginx", "rke2-gateway-api-crd"], "ingress-controller": ["none"]}
            assert result["bootstrap_ingress"] == result["steady_ingress"] == expected
        for version in ("v1.36.3+rke2r1", "v1.37.0+rke2r1"):
            for provider in (None, "cilium_gateway_api_enabled", "traefik_provider_kubernetes_gateway_enabled"):
                for pin in ("v1.4.1", "v1.6.1"):
                    values = {"rke2_version": version, "gateway_api_version": pin}
                    if provider:
                        values[provider] = "true"
                    result = plan(values)["rke2"]
                    assert result["gateway"] == {
                        "enabled": provider is not None, "version": pin,
                        "resources": ["gateway-api-standard-crds.yaml"] if provider else [],
                    }
                    expected = {"disable": legacy_ingress["disable"] + (["rke2-gateway-api-crd"] if "v1.37." in version else []),
                                "ingress-controller": ["none"]}
                    assert result["bootstrap_ingress"] == result["steady_ingress"] == expected
        override = plan({"rke2_version": "v1.37.0+rke2r1",
                         "control_planes_custom_config": '{"disable"=["operator-addon"]}'})["rke2"]
        assert override["bootstrap_ingress"]["disable"] == override["steady_ingress"]["disable"] == ["operator-addon"]
        print(f"PASS {args.cli}: both RKE2 writers suppress bundled ingress on v1.36+ and bundled Gateway CRDs on v1.37+; legacy YAML, KH Gateway pins/providers and explicit overrides preserved; {plan_count} provider-free plan cases")


if __name__ == "__main__":
    main()
