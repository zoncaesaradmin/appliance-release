#!/usr/bin/env python3
"""Local tests for validate-release-artifacts.py."""

import hashlib
import json
from pathlib import Path
import shutil
import subprocess
import tempfile


ROOT = Path(__file__).resolve().parents[4]
VALIDATOR = ROOT / ".agents" / "skills" / "release" / "scripts" / "validate-release-artifacts.py"


def write(path: Path, text: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text, encoding="utf-8")


def run_validator(tmp: Path, *extra_args: str) -> subprocess.CompletedProcess:
    args = list(extra_args)
    return subprocess.run(
        [
            "python3",
            str(VALIDATOR),
            "--release-input-root",
            str(tmp / "release-input"),
            "--bundle-root",
            str(tmp / "bundle"),
            *args,
        ],
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        check=False,
    )


def populate_positive_case(tmp: Path, *, include_host_packages: bool = True) -> None:
    artifact_server_digest = "sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
    dns_digest = "sha256:cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"
    host_agent_digest = "sha256:dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd"
    inference_digest = "sha256:eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"
    inference_manager_digest = "sha256:ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff"
    write(tmp / "release-input" / "images" / "control-plane.tar", "control")
    write(tmp / "release-input" / "images" / "appliance-ui.tar", "ui")
    write(tmp / "release-input" / "chart" / "appliance-chart-1.0.0.tgz", "appliance chart")
    write(tmp / "release-input" / "schemas" / "configuration.schema.json", "{}")
    write(tmp / "release-input" / "compatibility.json", "{}")
    write(tmp / "release-input" / "checksums.txt", "checksums")
    if include_host_packages:
        write(tmp / "release-input" / "host-packages" / "ubuntu" / "24.04" / "amd64" / "avahi-daemon.deb", "deb")
    write(tmp / "release-input" / "sbom" / "appliance.spdx.json", "{}")
    write(tmp / "release-input" / "provenance" / "appliance.provenance.json", "{}")
    write(tmp / "release-input" / "notices" / "THIRD-PARTY-NOTICES.txt", "notice")
    write(tmp / "release-input" / "tests" / "conformance.txt", "tests")
    write(tmp / "release-input" / "images" / "buildah.tar", "buildah")
    write(tmp / "release-input" / "chart" / "appliance-registry-2.1.11.tgz", "artifact server chart")
    write_mismatched_oci_archive(
        tmp / "release-input" / "images" / "artifact-server-image.tar",
        "registry.local/artifact-server:bundled",
        artifact_server_digest,
    )
    write(tmp / "release-input" / "chart" / "appliance-dns-1.14.4.tgz", "coredns chart")
    write_mismatched_oci_archive(
        tmp / "release-input" / "images" / "coredns-image.tar",
        "registry.local/coredns:bundled",
        dns_digest,
    )
    write(tmp / "release-input" / "chart" / "appliance-inference-0.6.5.tgz", "inference chart")
    write_mismatched_oci_archive(
        tmp / "release-input" / "images" / "inference-runtime-image.tar",
        "registry.local/inference-runtime:bundled",
        inference_digest,
    )
    write_mismatched_oci_archive(
        tmp / "release-input" / "images" / "inference-manager-image.tar",
        "registry.local/inference-manager:bundled",
        inference_manager_digest,
    )
    write_mismatched_oci_archive(
        tmp / "release-input" / "images" / "appliance-host-agent.tar",
        "registry.local/appliance-host-agent:bundled",
        host_agent_digest,
    )
    write(tmp / "release-input" / "bin" / "appliance-host-agentd", "host-agentd")
    write(tmp / "release-input" / "artifacts" / "appliance-metadata-bundle-1.0.0.0.tar.zst", "policy")
    write(
        tmp / "bundle" / "configuration" / "values.yaml",
        """
image:
  repository: internal/control-plane
  tag: "1.0.0"
  digest: ""

ui:
  enabled: true
  image:
    repository: internal/appliance-ui
    tag: "1.0.0"
    digest: ""
  service:
    port: 8080

ingress:
  enabled: true
  entryPoints:
    - websecure
""".lstrip(),
    )
    write(
        tmp / "release-input" / "release-input.json",
        """
{
  "artifacts": {
    "controlPlaneImage": {"path": "images/control-plane.tar", "digest": "sha256:control", "sizeBytes": 7, "imageReference": "internal/control-plane:1.0.0"},
    "uiImage": {"path": "images/appliance-ui.tar", "digest": "sha256:ui", "sizeBytes": 2, "imageReference": "internal/appliance-ui:1.0.0"},
    "hostAgentImage": {"path": "images/appliance-host-agent.tar", "digest": "sha256:host-agent-archive", "sizeBytes": 256, "imageReference": "registry.local/appliance-host-agent@sha256:dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd"},
    "hostAgentBinary": {"path": "bin/appliance-host-agentd", "digest": "sha256:host-agentd", "sizeBytes": 11},
    "applianceChart": {"path": "chart/appliance-chart-1.0.0.tgz", "digest": "sha256:appliance-chart", "sizeBytes": 15},
    "artifactServerImage": {"path": "images/artifact-server-image.tar", "digest": "sha256:artifact-server-archive", "sizeBytes": 1024, "imageReference": "registry.local/artifact-server@sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"},
    "artifactServerChart": {"path": "chart/appliance-registry-2.1.11.tgz", "digest": "sha256:artifact-server-chart", "sizeBytes": 9},
    "dnsImage": {"path": "images/coredns-image.tar", "digest": "sha256:dns-archive", "sizeBytes": 512, "imageReference": "registry.local/coredns@sha256:cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"},
    "dnsChart": {"path": "chart/appliance-dns-1.14.4.tgz", "digest": "sha256:dns-chart", "sizeBytes": 11},
    "inferenceRuntimeImage": {"path": "images/inference-runtime-image.tar", "digest": "sha256:inference-archive", "sizeBytes": 512, "imageReference": "registry.local/inference-runtime@sha256:eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"},
    "inferenceManagerImage": {"path": "images/inference-manager-image.tar", "digest": "sha256:inference-manager-archive", "sizeBytes": 256, "imageReference": "registry.local/inference-manager@sha256:ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff"},
    "inferenceChart": {"path": "chart/appliance-inference-0.6.5.tgz", "digest": "sha256:inference-chart", "sizeBytes": 15},
    "metadataBundle": {"path": "artifacts/appliance-metadata-bundle-1.0.0.0.tar.zst", "digest": "sha256:policy", "sizeBytes": 6},
    "configurationSchema": {"path": "schemas/configuration.schema.json", "digest": "sha256:configuration", "sizeBytes": 2},
    "compatibility": {"path": "compatibility.json", "digest": "sha256:compatibility", "sizeBytes": 2},
    "checksums": {"path": "checksums.txt", "digest": "sha256:checksums", "sizeBytes": 9},
    "sbom": {"path": "sbom", "manifestDigest": "sha256:sbom"},
    "provenance": {"path": "provenance", "manifestDigest": "sha256:provenance"},
    "notices": {"path": "notices", "manifestDigest": "sha256:notices"},
    "tests": {"path": "tests", "manifestDigest": "sha256:tests"},
    "extraOCIImages": [
      {"path": "images/buildah.tar", "digest": "sha256:buildah", "sizeBytes": 6, "imageReference": "registry.local/buildah@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}
    ]
  },
  "compatibility": {"k3sVersion": "v1.30.4+k3s1", "chartVersion": "1.0.0", "artifactServerVersion": "2.1.11", "dnsVersion": "1.14.4", "inferenceVersion": "0.6.5"}
}
""".lstrip(),
    )
    if include_host_packages:
        release_input_path = tmp / "release-input" / "release-input.json"
        release_input = json.loads(release_input_path.read_text(encoding="utf-8"))
        release_input["artifacts"]["hostPackages"] = {
            "path": "host-packages",
            "manifestDigest": "sha256:host-packages",
        }
        release_input_path.write_text(json.dumps(release_input), encoding="utf-8")
    write(
        tmp / "bundle" / "release-manifest.json",
        """
{
  "runtimes": {"inference": {"package": "std-llm", "inferenceEngine": "ollama", "architecture": "amd64"}},
  "compatibility": {"k3sVersion": "v1.30.4+k3s1", "chartVersion": "1.0.0", "artifactServerVersion": "2.1.11", "dnsVersion": "1.14.4", "inferenceVersion": "0.6.5"},
  "entries": [
    {"targetPath": "oci-images/control-plane.tar", "digest": "sha256:control", "sizeBytes": 7, "imageReference": "internal/control-plane:1.0.0"},
    {"targetPath": "oci-images/appliance-ui.tar", "digest": "sha256:ui", "sizeBytes": 2, "imageReference": "internal/appliance-ui:1.0.0"},
    {"targetPath": "oci-images/appliance-host-agent.tar", "digest": "sha256:host-agent-archive", "sizeBytes": 256, "imageReference": "registry.local/appliance-host-agent@sha256:dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd"},
    {"targetPath": "bin/appliance-host-agentd", "digest": "sha256:host-agentd", "sizeBytes": 11},
    {"targetPath": "charts/appliance-chart-1.0.0.tgz", "digest": "sha256:appliance-chart", "sizeBytes": 15},
    {"targetPath": "oci-images/artifact-server-image.tar", "digest": "sha256:artifact-server-archive", "sizeBytes": 1024, "imageReference": "registry.local/artifact-server@sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"},
    {"targetPath": "charts/appliance-registry-2.1.11.tgz", "digest": "sha256:artifact-server-chart", "sizeBytes": 9},
    {"targetPath": "oci-images/coredns-image.tar", "digest": "sha256:dns-archive", "sizeBytes": 512, "imageReference": "registry.local/coredns@sha256:cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"},
    {"targetPath": "charts/appliance-dns-1.14.4.tgz", "digest": "sha256:dns-chart", "sizeBytes": 11},
    {"targetPath": "oci-images/inference-runtime-image.tar", "digest": "sha256:inference-archive", "sizeBytes": 512, "imageReference": "registry.local/inference-runtime@sha256:eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"},
    {"targetPath": "oci-images/inference-manager-image.tar", "digest": "sha256:inference-manager-archive", "sizeBytes": 256, "imageReference": "registry.local/inference-manager@sha256:ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff"},
    {"targetPath": "charts/appliance-inference-0.6.5.tgz", "digest": "sha256:inference-chart", "sizeBytes": 15},
    {"targetPath": "artifacts/appliance-metadata-bundle-1.0.0.0.tar.zst", "digest": "sha256:policy", "sizeBytes": 6},
    {"targetPath": "configuration/values.yaml", "digest": "sha256:values", "sizeBytes": 200},
    {"targetPath": "oci-images/buildah.tar", "digest": "sha256:buildah", "sizeBytes": 6, "imageReference": "registry.local/buildah@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}
  ]
}
""".lstrip(),
    )
    if include_host_packages:
        manifest_path = tmp / "bundle" / "release-manifest.json"
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
        manifest["entries"].insert(
            4,
            {
                "targetPath": "host-packages/ubuntu/24.04/amd64/avahi-daemon.deb",
                "digest": "sha256:host-package",
                "sizeBytes": 3,
            },
        )
        manifest_path.write_text(json.dumps(manifest), encoding="utf-8")


def populate_positive_case_with_nested_bundle(tmp: Path) -> None:
    populate_positive_case(tmp)
    nested_root = tmp / "bundle" / "appliance-0.1.0-foundation"
    nested_root.mkdir(parents=True, exist_ok=True)
    (tmp / "bundle" / "configuration").rename(nested_root / "configuration")
    (tmp / "bundle" / "release-manifest.json").rename(nested_root / "release-manifest.json")


def test_positive_case() -> None:
    with tempfile.TemporaryDirectory(prefix="release-artifact-validator-") as tmp_dir:
        tmp = Path(tmp_dir)
        populate_positive_case(tmp)
        result = run_validator(tmp)
        if result.returncode != 0:
            raise AssertionError(result.stderr)


def test_rejects_deployment_topology_mismatch() -> None:
    with tempfile.TemporaryDirectory(prefix="release-artifact-validator-") as tmp_dir:
        tmp = Path(tmp_dir)
        populate_positive_case(tmp)
        release_path = tmp / "release-input" / "release-input.json"
        release_input = json.loads(release_path.read_text(encoding="utf-8"))
        release_input["compatibility"]["deploymentTopology"] = "embedded-etcd-v1"
        release_path.write_text(json.dumps(release_input), encoding="utf-8")
        result = run_validator(tmp)
        if result.returncode == 0 or "deploymentTopology" not in result.stderr:
            raise AssertionError(result.stderr or "topology mismatch was accepted")

        write(tmp / "release-input" / "compatibility.json", '{"deploymentTopology":"embedded-etcd-v1"}')
        result = run_validator(tmp)
        if result.returncode == 0 or "deploymentTopology" not in result.stderr:
            raise AssertionError(result.stderr or "unsigned bundle topology mismatch was accepted")

        manifest_path = tmp / "bundle" / "release-manifest.json"
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
        manifest["compatibility"]["deploymentTopology"] = "embedded-etcd-v1"
        manifest_path.write_text(json.dumps(manifest), encoding="utf-8")
        result = run_validator(tmp)
        if result.returncode != 0:
            raise AssertionError(result.stderr)


def test_upgrade_sources_must_match_the_signed_manifest_and_compatibility_artifact() -> None:
    with tempfile.TemporaryDirectory(prefix="release-artifact-upgrade-sources-") as tmp_dir:
        root = Path(tmp_dir)
        populate_positive_case(root)
        sources = ["1.0.0-lab.20261224022253"]
        release_path = root / "release-input" / "release-input.json"
        release = json.loads(release_path.read_text())
        release["compatibility"]["supportedUpgradeSources"] = sources
        write(release_path, json.dumps(release))
        result = run_validator(root)
        assert result.returncode != 0 and "compatibility artifact supportedUpgradeSources" in result.stderr

        write(root / "release-input" / "compatibility.json", json.dumps({"supportedUpgradeSources": sources}))
        result = run_validator(root)
        assert result.returncode != 0 and "bundle manifest supportedUpgradeSources" in result.stderr

        manifest_path = root / "bundle" / "release-manifest.json"
        manifest = json.loads(manifest_path.read_text())
        manifest["compatibility"]["supportedUpgradeSources"] = sources
        write(manifest_path, json.dumps(manifest))
        result = run_validator(root)
        assert result.returncode == 0, result.stderr


def test_rejects_missing_host_packages_when_flags_false() -> None:
    """Complete product release-input always requires host-packages."""
    with tempfile.TemporaryDirectory(prefix="release-artifact-validator-") as tmp_dir:
        tmp = Path(tmp_dir)
        populate_positive_case(tmp, include_host_packages=False)
        result = run_validator(tmp)
        if result.returncode == 0:
            raise AssertionError("missing host-packages were accepted when install flags are false")
        if "hostPackages" not in result.stderr and "host-packages" not in result.stderr.lower():
            raise AssertionError(result.stderr)


def test_foundation_pack_rejects_missing_host_support_from_bundle() -> None:
    """Foundation owns the host-agent daemon and mDNS host packages."""
    with tempfile.TemporaryDirectory(prefix="release-artifact-validator-") as tmp_dir:
        tmp = Path(tmp_dir)
        populate_positive_case(tmp)
        manifest_path = tmp / "bundle" / "release-manifest.json"
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
        manifest["entries"] = [
            entry
            for entry in manifest["entries"]
            if not str(entry.get("targetPath") or "").startswith("host-packages/")
            and "host-agent" not in str(entry.get("targetPath") or "")
            and "artifact-server" not in str(entry.get("targetPath") or "")
            and "appliance-registry" not in str(entry.get("targetPath") or "")
            and "coredns" not in str(entry.get("targetPath") or "")
            and "appliance-dns" not in str(entry.get("targetPath") or "")
        ]
        manifest_path.write_text(json.dumps(manifest), encoding="utf-8")
        result = run_validator(tmp, "--pack", "foundation")
        if result.returncode == 0:
            raise AssertionError("foundation accepted missing host-agent support")
        if "hostAgentBinary" not in result.stderr and "hostPackages" not in result.stderr:
            raise AssertionError(result.stderr)


def test_foundation_pack_allows_catalog_optional_artifacts_absent_from_release_input() -> None:
    """Pack-selective builds omit catalog-unowned artifacts from release-input."""
    with tempfile.TemporaryDirectory(prefix="release-artifact-validator-") as tmp_dir:
        tmp = Path(tmp_dir)
        populate_positive_case(tmp)
        release_input_path = tmp / "release-input" / "release-input.json"
        release_input = json.loads(release_input_path.read_text(encoding="utf-8"))
        for key in (
            "hostAgentImage",
            "artifactServerImage",
            "artifactServerChart",
            "dnsImage",
            "dnsChart",
            "inferenceRuntimeImage",
            "inferenceManagerImage",
            "inferenceChart",
            "extraOCIImages",
        ):
            release_input["artifacts"].pop(key, None)
        release_input["compatibility"] = {
            "k3sVersion": "v1.30.4+k3s1",
            "chartVersion": "1.0.0",
        }
        release_input_path.write_text(json.dumps(release_input), encoding="utf-8")
        for relative in (
            "images/appliance-host-agent.tar",
            "images/artifact-server-image.tar",
            "chart/appliance-registry-2.1.11.tgz",
            "images/coredns-image.tar",
            "chart/appliance-dns-1.14.4.tgz",
        ):
            path = tmp / "release-input" / relative
            if path.exists():
                path.unlink()
        manifest_path = tmp / "bundle" / "release-manifest.json"
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
        manifest["compatibility"] = {
            "k3sVersion": "v1.30.4+k3s1",
            "chartVersion": "1.0.0",
        }
        manifest["entries"] = [
            entry
            for entry in manifest["entries"]
            if not any(
                token in str(entry.get("targetPath") or "")
                for token in (
                    "artifact-server",
                    "appliance-registry",
                    "coredns",
                    "appliance-dns",
                    "inference",
                    "buildah",
                )
            )
        ]
        manifest_path.write_text(json.dumps(manifest), encoding="utf-8")
        result = run_validator(tmp, "--pack", "foundation")
        if result.returncode != 0:
            raise AssertionError(result.stderr)


def test_cnpg_foundation_artifact_pairing() -> None:
    with tempfile.TemporaryDirectory(prefix="release-artifact-cnpg-") as tmp_dir:
        tmp = Path(tmp_dir)
        populate_positive_case(tmp)
        input_root = tmp / "release-input"
        bundle_root = tmp / "bundle"
        input_path = input_root / "release-input.json"
        manifest_path = bundle_root / "release-manifest.json"
        release_input = json.loads(input_path.read_text())
        manifest = json.loads(manifest_path.read_text())
        artifacts = release_input["artifacts"]
        chart = "cloudnative-pg-0.30.0.tgz"
        write(input_root / chart, "operator chart")
        write(bundle_root / "chart" / chart, "operator chart")
        artifacts["cnpgOperatorChart"] = {
            "path": chart, "digest": "sha256:" + "c" * 64, "sizeBytes": 14,
        }
        manifest["entries"].append({
            "targetPath": f"chart/{chart}", "component": "chart",
            "digest": artifacts["cnpgOperatorChart"]["digest"], "sizeBytes": 14,
        })
        for name, digit in (("cnpg-operator", "a"), ("cnpg-postgis", "b")):
            archive = f"{name}-image.tar"
            content_digest = "sha256:" + digit * 64
            reference = f"registry.local/{name}@{content_digest}"
            path = input_root / archive
            write_mismatched_oci_archive(path, f"registry.local/{name}:bundled", content_digest)
            artifact = {
                "path": archive, "digest": "sha256:" + hashlib.sha256(path.read_bytes()).hexdigest(),
                "sizeBytes": path.stat().st_size, "imageReference": reference,
            }
            artifacts["extraOCIImages"].append(artifact)
            target = f"oci-images/{archive}"
            (bundle_root / target).parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(path, bundle_root / target)
            manifest["entries"].append({
                **{key: value for key, value in artifact.items() if key != "path"},
                "targetPath": target, "component": "oci-images",
            })
        write(input_path, json.dumps(release_input))
        write(manifest_path, json.dumps(manifest))
        result = run_validator(tmp, "--pack", "foundation")
        if result.returncode != 0:
            raise AssertionError(result.stderr)
        manifest["entries"].pop()
        write(manifest_path, json.dumps(manifest))
        result = run_validator(tmp, "--pack", "foundation")
        if result.returncode == 0 or "cnpg-postgis" not in result.stderr:
            raise AssertionError(result.stderr or "CNPG operand was missing from the signed bundle")


def test_positive_case_with_nested_bundle_root() -> None:
    with tempfile.TemporaryDirectory(prefix="release-artifact-validator-") as tmp_dir:
        tmp = Path(tmp_dir)
        populate_positive_case_with_nested_bundle(tmp)
        result = run_validator(tmp)
        if result.returncode != 0:
            raise AssertionError(result.stderr)


def test_allows_empty_directory_artifacts() -> None:
    with tempfile.TemporaryDirectory(prefix="release-artifact-validator-") as tmp_dir:
        tmp = Path(tmp_dir)
        populate_positive_case(tmp)
        for name in ("sbom", "provenance", "notices", "tests"):
            directory = tmp / "release-input" / name
            for child in list(directory.rglob("*")):
                if child.is_file():
                    child.unlink()
            result = run_validator(tmp)
        if result.returncode != 0:
            raise AssertionError(result.stderr)


def test_rejects_tag_only_extra_oci_image() -> None:
    with tempfile.TemporaryDirectory(prefix="release-artifact-validator-") as tmp_dir:
        tmp = Path(tmp_dir)
        populate_positive_case(tmp)
        release_input_path = tmp / "release-input" / "release-input.json"
        release_input = json.loads(release_input_path.read_text(encoding="utf-8"))
        release_input["artifacts"]["extraOCIImages"][0]["imageReference"] = "registry.local/buildah:latest"
        release_input_path.write_text(json.dumps(release_input), encoding="utf-8")
        result = run_validator(tmp)
        if result.returncode == 0:
            raise AssertionError("tag-only extraOCIImages imageReference was accepted")
        if "must be digest-pinned" not in result.stderr:
            raise AssertionError(result.stderr)


def test_rejects_placeholder_extra_oci_image_digest() -> None:
    with tempfile.TemporaryDirectory(prefix="release-artifact-validator-") as tmp_dir:
        tmp = Path(tmp_dir)
        populate_positive_case(tmp)
        release_input_path = tmp / "release-input" / "release-input.json"
        release_input = json.loads(release_input_path.read_text(encoding="utf-8"))
        release_input["artifacts"]["extraOCIImages"][0]["imageReference"] = "registry.local/buildah@sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
        release_input_path.write_text(json.dumps(release_input), encoding="utf-8")
        result = run_validator(tmp)
        if result.returncode == 0:
            raise AssertionError("placeholder extraOCIImages imageReference was accepted")
        if "must be digest-pinned" not in result.stderr:
            raise AssertionError(result.stderr)


def test_rejects_missing_expected_extra_oci_image_ref() -> None:
    with tempfile.TemporaryDirectory(prefix="release-artifact-validator-") as tmp_dir:
        tmp = Path(tmp_dir)
        populate_positive_case(tmp)
        result = run_validator(
            tmp,
            "--expected-extra-oci-image-refs",
            "registry.local/buildah@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa,registry.local/missing@sha256:def456",
        )
        if result.returncode == 0:
            raise AssertionError("missing expected extra OCI image ref was accepted")
        if "missing expected image refs" not in result.stderr:
            raise AssertionError(result.stderr)


def test_allows_expected_extra_oci_image_ref_with_stale_advisory_digest() -> None:
    """Config pins may lag the derived platform digest; match by repository name."""
    with tempfile.TemporaryDirectory(prefix="release-artifact-validator-") as tmp_dir:
        tmp = Path(tmp_dir)
        populate_positive_case(tmp)
        result = run_validator(
            tmp,
            "--expected-extra-oci-image-refs",
            "registry.local/buildah@sha256:ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff",
        )
        if result.returncode != 0:
            raise AssertionError(result.stderr)


def test_rejects_missing_ui_bundle_entry() -> None:
    with tempfile.TemporaryDirectory(prefix="release-artifact-validator-") as tmp_dir:
        tmp = Path(tmp_dir)
        populate_positive_case(tmp)
        manifest_path = tmp / "bundle" / "release-manifest.json"
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
        manifest["entries"] = [
            entry for entry in manifest["entries"] if entry["targetPath"] != "oci-images/appliance-ui.tar"
        ]
        manifest_path.write_text(json.dumps(manifest), encoding="utf-8")
        result = run_validator(tmp)
        if result.returncode == 0:
            raise AssertionError("missing UI image bundle entry was accepted")
        if "uiImage" not in result.stderr:
            raise AssertionError(result.stderr)


def test_deviceuser_allows_foundation_host_support_absent_from_bundle() -> None:
    with tempfile.TemporaryDirectory(prefix="release-artifact-validator-") as tmp_dir:
        tmp = Path(tmp_dir)
        populate_positive_case(tmp)
        manifest_path = tmp / "bundle" / "release-manifest.json"
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
        manifest["entries"] = [
            entry
            for entry in manifest["entries"]
            if not entry["targetPath"].startswith("host-packages/")
            and entry["targetPath"] != "bin/appliance-host-agentd"
        ]
        manifest_path.write_text(json.dumps(manifest), encoding="utf-8")
        result = run_validator(tmp, "--pack", "deviceuser")
        if result.returncode != 0:
            raise AssertionError(result.stderr)


def test_accepts_host_packages_when_install_host_flags_false() -> None:
    """Install host flags do not affect package layout validation."""
    with tempfile.TemporaryDirectory(prefix="release-artifact-validator-") as tmp_dir:
        tmp = Path(tmp_dir)
        populate_positive_case(tmp, include_host_packages=True)
        result = run_validator(tmp)
        if result.returncode != 0:
            raise AssertionError(result.stderr)


def test_rejects_mismatched_ui_bundle_image_reference() -> None:
    with tempfile.TemporaryDirectory(prefix="release-artifact-validator-") as tmp_dir:
        tmp = Path(tmp_dir)
        populate_positive_case(tmp)
        manifest_path = tmp / "bundle" / "release-manifest.json"
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
        for entry in manifest["entries"]:
            if entry["targetPath"] == "oci-images/appliance-ui.tar":
                entry["imageReference"] = "internal/appliance-ui:wrong"
        manifest_path.write_text(json.dumps(manifest), encoding="utf-8")
        result = run_validator(tmp)
        if result.returncode == 0:
            raise AssertionError("mismatched UI imageReference was accepted")
        if "imageReference mismatch" not in result.stderr or "uiImage" not in result.stderr:
            raise AssertionError(result.stderr)


def test_rejects_mismatched_ui_values_image_reference() -> None:
    with tempfile.TemporaryDirectory(prefix="release-artifact-validator-") as tmp_dir:
        tmp = Path(tmp_dir)
        populate_positive_case(tmp)
        values_path = tmp / "bundle" / "configuration" / "values.yaml"
        values_path.write_text(
            values_path.read_text(encoding="utf-8").replace(
                "repository: internal/appliance-ui", "repository: internal/appliance-ui-wrong"
            ),
            encoding="utf-8",
        )
        result = run_validator(tmp)
        if result.returncode == 0:
            raise AssertionError("mismatched UI values image reference was accepted")
        if "bundle values ui.image imageReference mismatch" not in result.stderr:
            raise AssertionError(result.stderr)


def write_mismatched_oci_archive(
    path: Path,
    annotated_ref: str,
    content_digest: str,
    *,
    member_prefix: str = "",
) -> None:
    import io
    import tarfile

    index = {
        "schemaVersion": 2,
        "mediaType": "application/vnd.oci.image.index.v1+json",
        "manifests": [
            {
                "mediaType": "application/vnd.oci.image.manifest.v1+json",
                "digest": content_digest,
                "size": 2,
                "annotations": {"org.opencontainers.image.ref.name": annotated_ref},
            }
        ],
    }
    path.parent.mkdir(parents=True, exist_ok=True)
    with tarfile.open(path, "w") as tar:
        payload = json.dumps(index).encode("utf-8")
        info = tarfile.TarInfo(name=f"{member_prefix}index.json")
        info.size = len(payload)
        tar.addfile(info, io.BytesIO(payload))


def test_accepts_dot_slash_prefixed_dns_oci_archive() -> None:
    """GNU tar packing with '.' can emit ./index.json; validators must accept it."""
    with tempfile.TemporaryDirectory(prefix="release-artifact-validator-") as tmp_dir:
        tmp = Path(tmp_dir)
        populate_positive_case(tmp)
        archive_path = tmp / "release-input" / "images" / "coredns-image.tar"
        write_mismatched_oci_archive(
            archive_path,
            "registry.local/coredns:bundled",
            "sha256:cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc",
            member_prefix="./",
        )
        release_input_path = tmp / "release-input" / "release-input.json"
        release_input = json.loads(release_input_path.read_text(encoding="utf-8"))
        release_input["artifacts"]["dnsImage"]["sizeBytes"] = archive_path.stat().st_size
        release_input_path.write_text(json.dumps(release_input), encoding="utf-8")
        result = run_validator(tmp)
        if result.returncode != 0:
            raise AssertionError(result.stderr or result.stdout)


def test_rejects_artifact_server_annotation_and_version_mismatch() -> None:
    with tempfile.TemporaryDirectory(prefix="release-artifact-validator-") as tmp_dir:
        tmp = Path(tmp_dir)
        populate_positive_case(tmp)
        write_mismatched_oci_archive(
            tmp / "release-input" / "images" / "artifact-server-image.tar",
            "registry.local/artifact-server:wrong",
            "sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
        )
        result = run_validator(tmp)
        if result.returncode == 0 or "annotation must be" not in result.stderr:
            raise AssertionError(result.stderr or "wrong artifact-server annotation accepted")

        populate_positive_case(tmp)
        manifest_path = tmp / "bundle" / "release-manifest.json"
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
        manifest["compatibility"]["artifactServerVersion"] = "2.1.12"
        manifest_path.write_text(json.dumps(manifest), encoding="utf-8")
        result = run_validator(tmp)
        if result.returncode == 0 or "artifactServerVersion mismatch" not in result.stderr:
            raise AssertionError(result.stderr or "wrong artifact-server version accepted")


def test_rejects_dns_annotation_and_version_mismatch() -> None:
    with tempfile.TemporaryDirectory(prefix="release-artifact-validator-") as tmp_dir:
        tmp = Path(tmp_dir)
        populate_positive_case(tmp)
        write_mismatched_oci_archive(
            tmp / "release-input" / "images" / "coredns-image.tar",
            "registry.local/coredns:wrong",
            "sha256:cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc",
        )
        result = run_validator(tmp)
        if result.returncode == 0 or "annotation must be" not in result.stderr:
            raise AssertionError(result.stderr or "wrong dns annotation accepted")

        populate_positive_case(tmp)
        manifest_path = tmp / "bundle" / "release-manifest.json"
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
        manifest["compatibility"]["dnsVersion"] = "1.14.5"
        manifest_path.write_text(json.dumps(manifest), encoding="utf-8")
        result = run_validator(tmp)
        if result.returncode == 0 or "dnsVersion mismatch" not in result.stderr:
            raise AssertionError(result.stderr or "wrong dns version accepted")


def test_cpu_llm_pack_requires_verified_runtime() -> None:
    with tempfile.TemporaryDirectory(prefix="release-std-llm-validator-") as tmp_dir:
        tmp = Path(tmp_dir)
        populate_positive_case(tmp)
        result = run_validator(tmp, "--pack", "std-llm")
        if result.returncode != 0:
            raise AssertionError(result.stderr)
        manifest_path = tmp / "bundle" / "release-manifest.json"
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
        manifest["entries"] = [entry for entry in manifest["entries"] if "inference-runtime" not in entry.get("targetPath", "")]
        manifest_path.write_text(json.dumps(manifest), encoding="utf-8")
        result = run_validator(tmp, "--pack", "std-llm")
        if result.returncode == 0 or "inferenceRuntimeImage" not in result.stderr:
            raise AssertionError(result.stderr or "std-llm accepted without runtime image")
        result = run_validator(tmp, "--pack", "inference")
        if result.returncode == 0 or "invalid choice" not in result.stderr:
            raise AssertionError(result.stderr or "legacy inference pack accepted")


def test_inference_runtime_contract() -> None:
    cases = [
        ("std-llm", "ollama", "amd64"),
        ("acc-llm", "vllm", "amd64"),
        ("acc-llm", "vllm", "arm64"),
    ]
    with tempfile.TemporaryDirectory(prefix="release-inference-contract-") as tmp_dir:
        tmp = Path(tmp_dir)
        populate_positive_case(tmp)
        manifest_path = tmp / "bundle" / "release-manifest.json"
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
        for package, engine, architecture in cases:
            runtime = {"package": package, "inferenceEngine": engine, "architecture": architecture}
            manifest["runtimes"]["inference"] = runtime
            manifest_path.write_text(json.dumps(manifest), encoding="utf-8")
            result = run_validator(tmp, "--pack", package)
            if result.returncode != 0:
                raise AssertionError(result.stderr)
            for mutation in (
                {"architecture": "invalid"},
                {"inferenceEngine": "invalid"},
                {"package": "unknown"},
                {"supportedModes": ["cpu"]},
                {"supportedModes": ["cpu", "cuda"]},
            ):
                manifest["runtimes"]["inference"] = {**runtime, **mutation}
                manifest_path.write_text(json.dumps(manifest), encoding="utf-8")
                result = run_validator(tmp, "--pack", package)
                if result.returncode == 0:
                    raise AssertionError(f"invalid inference runtime accepted: {mutation}")
            manifest["runtimes"]["inference"] = runtime
            manifest_path.write_text(json.dumps(manifest), encoding="utf-8")
            other_pack = "acc-llm" if package != "acc-llm" else "std-llm"
            result = run_validator(tmp, "--pack", other_pack)
            if result.returncode == 0 or "must match selected pack" not in result.stderr:
                raise AssertionError(result.stderr or "mismatched inference pack accepted")


def test_allows_omitted_inference_without_require_flag() -> None:
    with tempfile.TemporaryDirectory(prefix="release-artifact-validator-") as tmp_dir:
        tmp = Path(tmp_dir)
        populate_positive_case(tmp)
        release_input_path = tmp / "release-input" / "release-input.json"
        release_input = json.loads(release_input_path.read_text(encoding="utf-8"))
        del release_input["artifacts"]["inferenceRuntimeImage"]
        del release_input["artifacts"]["inferenceChart"]
        del release_input["compatibility"]["inferenceVersion"]
        release_input_path.write_text(json.dumps(release_input), encoding="utf-8")
        result = run_validator(tmp)
        if result.returncode != 0:
            raise AssertionError(result.stderr)
        result = run_validator(tmp, "--require-inference")
        if result.returncode == 0:
            raise AssertionError("missing inference accepted with --require-inference")


def test_rejects_inference_annotation_and_version_mismatch() -> None:
    with tempfile.TemporaryDirectory(prefix="release-artifact-validator-") as tmp_dir:
        tmp = Path(tmp_dir)
        populate_positive_case(tmp)
        write_mismatched_oci_archive(
            tmp / "release-input" / "images" / "inference-runtime-image.tar",
            "registry.local/inference-runtime:wrong",
            "sha256:eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee",
        )
        result = run_validator(tmp, "--require-inference")
        if result.returncode == 0 or "annotation must be" not in result.stderr:
            raise AssertionError(result.stderr or "wrong inference annotation accepted")

        populate_positive_case(tmp)
        manifest_path = tmp / "bundle" / "release-manifest.json"
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
        manifest["compatibility"]["inferenceVersion"] = "0.6.6"
        manifest_path.write_text(json.dumps(manifest), encoding="utf-8")
        result = run_validator(tmp, "--require-inference")
        if result.returncode == 0 or "inferenceVersion mismatch" not in result.stderr:
            raise AssertionError(result.stderr or "wrong inference version accepted")


def test_rejects_legacy_zot_image_path_name() -> None:
    """Hard-cut rename: plain "zot" basenames are no longer accepted."""
    with tempfile.TemporaryDirectory(prefix="release-artifact-validator-") as tmp_dir:
        tmp = Path(tmp_dir)
        populate_positive_case(tmp)
        old = tmp / "release-input" / "images" / "artifact-server-image.tar"
        new = tmp / "release-input" / "images" / "zot-image.tar"
        old.rename(new)
        release_input_path = tmp / "release-input" / "release-input.json"
        release_input = json.loads(release_input_path.read_text(encoding="utf-8"))
        release_input["artifacts"]["artifactServerImage"]["path"] = "images/zot-image.tar"
        release_input_path.write_text(json.dumps(release_input), encoding="utf-8")
        manifest_path = tmp / "bundle" / "release-manifest.json"
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
        for entry in manifest["entries"]:
            if entry.get("targetPath") == "oci-images/artifact-server-image.tar":
                entry["targetPath"] = "oci-images/zot-image.tar"
        manifest_path.write_text(json.dumps(manifest), encoding="utf-8")
        result = run_validator(tmp)
        if result.returncode == 0 or "must identify Artifact Server" not in result.stderr:
            raise AssertionError(result.stderr or "legacy zot-only basename was accepted")


def test_rejects_unidentified_artifact_server_image_path() -> None:
    with tempfile.TemporaryDirectory(prefix="release-artifact-validator-") as tmp_dir:
        tmp = Path(tmp_dir)
        populate_positive_case(tmp)
        old = tmp / "release-input" / "images" / "artifact-server-image.tar"
        new = tmp / "release-input" / "images" / "registry-image.tar"
        old.rename(new)
        release_input_path = tmp / "release-input" / "release-input.json"
        release_input = json.loads(release_input_path.read_text(encoding="utf-8"))
        release_input["artifacts"]["artifactServerImage"]["path"] = "images/registry-image.tar"
        release_input_path.write_text(json.dumps(release_input), encoding="utf-8")
        manifest_path = tmp / "bundle" / "release-manifest.json"
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
        for entry in manifest["entries"]:
            if entry.get("targetPath") == "oci-images/artifact-server-image.tar":
                entry["targetPath"] = "oci-images/registry-image.tar"
        manifest_path.write_text(json.dumps(manifest), encoding="utf-8")
        result = run_validator(tmp)
        if result.returncode == 0 or "must identify Artifact Server" not in result.stderr:
            raise AssertionError(result.stderr or "unidentified Artifact Server path accepted")


def test_storage_network_pack_is_independent_of_optional_packs() -> None:
    with tempfile.TemporaryDirectory(prefix="release-storage-pack-") as tmp_dir:
        tmp = Path(tmp_dir)
        populate_positive_case(tmp)
        manifest_path = tmp / "bundle" / "release-manifest.json"
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
        prefixes = ("oci-images/artifact-server", "charts/appliance-registry",
                    "oci-images/coredns", "charts/appliance-dns")
        manifest["entries"] = [
            entry for entry in manifest["entries"]
            if str(entry.get("targetPath") or "").startswith(prefixes)
        ]
        manifest_path.write_text(json.dumps(manifest), encoding="utf-8")
        result = run_validator(tmp, "--pack", "storage-network")
        if result.returncode != 0:
            raise AssertionError(result.stderr)
        manifest["entries"] = [
            entry for entry in manifest["entries"]
            if not str(entry.get("targetPath") or "").startswith("oci-images/coredns")
        ]
        manifest_path.write_text(json.dumps(manifest), encoding="utf-8")
        if run_validator(tmp, "--pack", "storage-network").returncode == 0:
            raise AssertionError("storage-network accepted missing CoreDNS")


def test_stack_packs_require_their_own_service_images() -> None:
    with tempfile.TemporaryDirectory(prefix="release-stack-pack-") as tmp_dir:
        tmp = Path(tmp_dir)
        populate_positive_case(tmp)
        release_path = tmp / "release-input" / "release-input.json"
        release_input = json.loads(release_path.read_text(encoding="utf-8"))
        manifest_path = tmp / "bundle" / "release-manifest.json"
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
        images = {}
        entries = {}
        (tmp / "bundle" / "oci-images").mkdir()
        for image in ("channel-integration", "offering-svc", "provider-svc", "application-identity", "mini-app-pilot-notes"):
            digest = "sha256:" + "a" * 64
            ref = f"registry.local/{image}@{digest}"
            name = f"{image}-image.tar"
            source = tmp / "release-input" / "images" / name
            write_mismatched_oci_archive(source, ref, digest)
            digest = "sha256:" + hashlib.sha256(source.read_bytes()).hexdigest()
            details = {"digest": digest, "sizeBytes": source.stat().st_size, "imageReference": ref}
            images[image] = {"path": f"images/{name}", **details}
            entries[image] = {"path": f"oci-images/{name}", "component": "oci-images", **details}
            shutil.copyfile(source, tmp / "bundle" / entries[image]["path"])

        release_input["artifacts"]["extraOCIImages"] = list(images.values())
        pilot = images["mini-app-pilot-notes"]
        catalog_text = json.dumps({"apps": [{"id": "pilot-notes", "imageReference": pilot["imageReference"], "archiveSha256": pilot["digest"].removeprefix("sha256:")}]})
        write(tmp / "release-input" / "mini-apps.json", catalog_text)
        release_input["artifacts"]["miniAppCatalog"] = {
            "path": "mini-apps.json", "sizeBytes": len(catalog_text),
            "digest": "sha256:" + hashlib.sha256(catalog_text.encode()).hexdigest(),
        }
        write(release_path, json.dumps(release_input))
        for pack, required in (
            ("app-stack", ("channel-integration", "offering-svc", "mini-app-pilot-notes")),
            ("provider-stack", ("provider-svc", "offering-svc")),
        ):
            manifest["entries"] = [entries[image] for image in required]
            write(manifest_path, json.dumps(manifest))
            result = run_validator(tmp, "--pack", pack)
            if result.returncode != 0:
                raise AssertionError(result.stderr)
            payload = tmp / "bundle" / entries[required[0]]["path"]
            payload.rename(payload.with_suffix(".missing"))
            result = run_validator(tmp, "--pack", pack)
            if result.returncode == 0 or "bundle payload is missing" not in result.stderr:
                raise AssertionError(result.stderr or f"{pack} accepted a missing payload")
            payload.with_suffix(".missing").rename(payload)
            for image in required:
                manifest["entries"] = [entries[name] for name in required if name != image]
                write(manifest_path, json.dumps(manifest))
                result = run_validator(tmp, "--pack", pack)
                if result.returncode == 0 or entries[image]["path"] not in result.stderr:
                    raise AssertionError(result.stderr or f"{pack} accepted missing {image}")
            manifest["entries"] = [entries[image] for image in required]
            manifest["entries"][0] = {**manifest["entries"][0], "digest": "sha256:" + "b" * 64}
            write(manifest_path, json.dumps(manifest))
            result = run_validator(tmp, "--pack", pack)
            if result.returncode == 0 or "digest mismatch" not in result.stderr:
                raise AssertionError(result.stderr or f"{pack} accepted altered digest")


def main() -> None:
    test_stack_packs_require_their_own_service_images()
    test_storage_network_pack_is_independent_of_optional_packs()
    test_positive_case()
    test_cnpg_foundation_artifact_pairing()
    test_rejects_deployment_topology_mismatch()
    test_upgrade_sources_must_match_the_signed_manifest_and_compatibility_artifact()
    test_rejects_missing_host_packages_when_flags_false()
    test_foundation_pack_rejects_missing_host_support_from_bundle()
    test_foundation_pack_allows_catalog_optional_artifacts_absent_from_release_input()
    test_positive_case_with_nested_bundle_root()
    test_allows_empty_directory_artifacts()
    test_rejects_tag_only_extra_oci_image()
    test_rejects_placeholder_extra_oci_image_digest()
    test_rejects_missing_expected_extra_oci_image_ref()
    test_allows_expected_extra_oci_image_ref_with_stale_advisory_digest()
    test_accepts_dot_slash_prefixed_dns_oci_archive()
    test_rejects_artifact_server_annotation_and_version_mismatch()
    test_rejects_dns_annotation_and_version_mismatch()
    test_cpu_llm_pack_requires_verified_runtime()
    test_inference_runtime_contract()
    test_allows_omitted_inference_without_require_flag()
    test_rejects_inference_annotation_and_version_mismatch()
    test_rejects_legacy_zot_image_path_name()
    test_rejects_unidentified_artifact_server_image_path()
    test_rejects_missing_ui_bundle_entry()
    test_deviceuser_allows_foundation_host_support_absent_from_bundle()
    test_accepts_host_packages_when_install_host_flags_false()
    test_rejects_mismatched_ui_bundle_image_reference()
    test_rejects_mismatched_ui_values_image_reference()
    print("validate-release-artifacts tests passed")


if __name__ == "__main__":
    main()
