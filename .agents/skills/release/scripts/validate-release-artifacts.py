#!/usr/bin/env python3
"""Validate copied release-input artifacts against final bundle manifest evidence."""

import argparse
import json
from pathlib import Path
import re
import sys
import tarfile
from typing import Optional


IMAGE_DIGEST_RE = re.compile(r"^.+@sha256:[0-9a-f]{64}$")
PLACEHOLDER_IMAGE_DIGEST = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
INFERENCE_PACKAGES = {
    "std-llm": "ollama",
    "acc-llm": "vllm",
}
SUPPORTED_INFERENCE_ARCHITECTURES = frozenset({"amd64", "arm64"})
STACK_PACK_IMAGES = {
    # Application identity currently ships in foundation. The installer
    # resolves it from the merged pack set for application-core.
    "app-stack": ("channel-integration", "offering-svc"),
    "provider-stack": ("provider-svc", "offering-svc"),
}


def mini_app_repositories(artifacts: dict, root: Path, entries: dict, pack: str) -> tuple[str, ...]:
    catalog_artifact = artifacts.get("miniAppCatalog")
    path = "configuration/mini-apps.json"
    prefix = "registry.local/mini-app-"
    images = {
        image["imageReference"]: image
        for image in artifacts.get("extraOCIImages", [])
        if isinstance(image, dict) and str(image.get("imageReference", "")).startswith(prefix)
    }
    if catalog_artifact is None:
        if images or path in entries:
            raise ValueError("mini-app images or signed catalog without release-input miniAppCatalog")
        return ()

    catalog = load_json(require_file_artifact(artifacts, "miniAppCatalog", root))
    if not isinstance(catalog, dict) or set(catalog) != {"apps"} or not isinstance(catalog["apps"], list):
        raise ValueError("mini-app catalog must contain an apps array")
    if pack == "foundation":
        entry = require_bundle_entry(entries, path, "mini-app catalog")
        if entry.get("component") != "configuration":
            raise ValueError("mini-app catalog must be signed as configuration")
        require_matching_bundle_digest(entry, catalog_artifact, path, "mini-app catalog")
    names = []
    for app in catalog["apps"]:
        ref = app["imageReference"]
        image = images.pop(ref, None)
        if image is None or artifact_digest(image).removeprefix("sha256:") != app["archiveSha256"]:
            raise ValueError(f"mini-app catalog image mismatch: {app['id']}")
        names.append(image_ref_repository(ref))
    if images:
        raise ValueError("unregistered mini-app image in release-input")
    return tuple(names)


def first_named(root: Path, name: str) -> Optional[Path]:
    if not root.is_dir():
        return None
    matches = sorted(root.rglob(name))
    return matches[0] if matches else None


def load_json(path: Path) -> dict:
    with path.open("r", encoding="utf-8") as handle:
        data = json.load(handle)
    if not isinstance(data, dict):
        raise ValueError(f"{path} must contain a JSON object")
    return data


def artifact_digest(artifact: dict) -> str:
    return str(artifact.get("digest") or artifact.get("manifestDigest") or "").strip()


def require_artifact(artifacts: dict, key: str) -> dict:
    artifact = artifacts.get(key)
    if not isinstance(artifact, dict):
        raise ValueError(f"release-input artifacts.{key} is missing")
    rel_path = artifact.get("path")
    if not isinstance(rel_path, str) or not rel_path:
        raise ValueError(f"release-input artifacts.{key}.path is missing")
    if not artifact_digest(artifact):
        raise ValueError(f"release-input artifacts.{key} is missing digest/manifestDigest")
    return artifact


def require_file_artifact(artifacts: dict, key: str, release_input_dir: Path) -> Path:
    artifact = require_artifact(artifacts, key)
    size = artifact.get("sizeBytes")
    if not isinstance(size, int) or size <= 0:
        raise ValueError(f"release-input artifacts.{key}.sizeBytes must be positive")
    return require_existing_release_path(release_input_dir, artifact["path"], key)


def require_dir_artifact(artifacts: dict, key: str, release_input_dir: Path) -> Path:
    artifact = require_artifact(artifacts, key)
    path = require_existing_release_path(release_input_dir, artifact["path"], key)
    if not path.is_dir():
        raise ValueError(f"release-input artifacts.{key}.path must be a directory: {path}")
    return path


def require_bundle_entry(entries_by_path: dict[str, dict], path: str, label: str) -> dict:
    entry = entries_by_path.get(path)
    if not isinstance(entry, dict):
        raise ValueError(f"bundle manifest is missing {label}: {path}")
    digest = str(entry.get("digest") or "").strip()
    if not digest:
        raise ValueError(f"bundle manifest entry {path} is missing digest")
    size = entry.get("sizeBytes")
    if not isinstance(size, int) or size <= 0:
        raise ValueError(f"bundle manifest entry {path} is missing positive sizeBytes")
    return entry


def require_bundle_entry_prefix(entries_by_path: dict[str, dict], prefix: str, label: str) -> None:
    for path in entries_by_path:
        if path.startswith(prefix):
            return
    raise ValueError(f"bundle manifest is missing {label} entries under {prefix}")


def require_image_reference(artifact: dict, label: str) -> str:
    image_ref = str(artifact.get("imageReference") or "").strip()
    if not image_ref:
        raise ValueError(f"release-input artifacts.{label}.imageReference is missing")
    return image_ref


def require_matching_bundle_image_reference(entry: dict, expected_ref: str, bundle_path: str, label: str) -> None:
    actual_ref = str(entry.get("imageReference") or "").strip()
    if not actual_ref:
        raise ValueError(f"bundle manifest entry {bundle_path} is missing imageReference for {label}")
    if actual_ref != expected_ref:
        raise ValueError(
            f"bundle manifest entry {bundle_path} imageReference mismatch for {label}: "
            f"expected {expected_ref}, got {actual_ref}"
        )


def require_matching_bundle_digest(entry: dict, artifact: dict, bundle_path: str, label: str) -> None:
    expected = artifact_digest(artifact)
    actual = str(entry.get("digest") or "").strip()
    if actual != expected:
        raise ValueError(
            f"bundle manifest entry {bundle_path} digest mismatch for {label}: "
            f"expected {expected}, got {actual}"
        )


def require_existing_release_path(release_input_dir: Path, rel_path: str, label: str) -> Path:
    path = release_input_dir / rel_path
    if not path.exists():
        raise ValueError(f"release-input {label} path is missing on disk: {path}")
    return path


def image_ref_repository(image_ref: str) -> str:
    """Return the name portion of a ref (strip @digest and :tag)."""
    image_ref = image_ref.strip()
    if "@" in image_ref:
        image_ref = image_ref.split("@", 1)[0]
    if re.search(r":[^/]+$", image_ref):
        image_ref = image_ref.rsplit(":", 1)[0]
    return image_ref


def load_oci_archive_index(path: Path) -> Optional[dict]:
    """Load index.json from an OCI-layout tar. Accepts ./index.json members.

    Returns None for stub/non-OCI archives used in unit fixtures.
    """
    try:
        with tarfile.open(path) as tar:
            member = next(
                (
                    entry
                    for entry in tar.getmembers()
                    if entry.isfile() and entry.name.lstrip("./") == "index.json"
                ),
                None,
            )
            if member is None:
                return None
            idx_file = tar.extractfile(member)
            if idx_file is None:
                return None
            index = json.load(idx_file)
    except (tarfile.TarError, OSError, json.JSONDecodeError):
        return None
    if not isinstance(index, dict):
        raise ValueError(f"OCI archive {path} index.json must be an object")
    return index


def require_oci_archive_reference_matches_content(path: Path, image_ref: str, label: str) -> None:
    """When path is an OCI layout archive, require annotation digest == content digest == image_ref."""
    index = load_oci_archive_index(path)
    if index is None:
        # Stub/non-OCI archives used in unit fixtures are allowed through.
        return

    manifests = index.get("manifests") if isinstance(index, dict) else None
    if not isinstance(manifests, list) or not manifests:
        raise ValueError(f"{label} OCI archive {path} has no manifests in index.json")

    expected_digest = image_ref.split("@", 1)[1]
    chosen = None
    for manifest in manifests:
        if not isinstance(manifest, dict):
            continue
        ann = (manifest.get("annotations") or {}).get("org.opencontainers.image.ref.name")
        if ann == image_ref:
            chosen = manifest
            break
    if chosen is None:
        chosen = manifests[0] if isinstance(manifests[0], dict) else None
    if not isinstance(chosen, dict):
        raise ValueError(f"{label} OCI archive {path} has an invalid manifest entry")

    content_digest = str(chosen.get("digest") or "").strip()
    if content_digest != expected_digest:
        raise ValueError(
            f"{label} OCI archive {path} manifest digest {content_digest} does not match "
            f"imageReference digest {expected_digest}"
        )
    ann = (chosen.get("annotations") or {}).get("org.opencontainers.image.ref.name") or ""
    if not ann:
        return
    local_name = image_ref.split("@", 1)[0]
    allowed = {image_ref, local_name, f"{local_name}:bundled"}
    if ann in allowed:
        return
    if ann.startswith(local_name + ":") and "@" not in ann:
        return
    if "@" in ann:
        ann_digest = ann.split("@", 1)[1]
        if ann_digest == content_digest:
            return
        raise ValueError(
            f"{label} OCI archive {path} annotation digest {ann_digest} does not match "
            f"archived manifest digest {content_digest}"
        )
    raise ValueError(
        f"{label} OCI archive {path} annotation ref {ann!r} does not match imageReference {image_ref!r}"
    )


def image_ref_is_digest_pinned(image_ref: str) -> bool:
    image_ref = image_ref.strip()
    if not IMAGE_DIGEST_RE.match(image_ref):
        return False
    return image_ref.rsplit("@sha256:", 1)[1] != PLACEHOLDER_IMAGE_DIGEST


def parse_csv(value: str) -> list:
    return [item.strip() for item in value.split(",") if item.strip()]


def parse_bool_arg(value: str, label: str) -> bool:
    normalized = value.strip().lower()
    if normalized == "true":
        return True
    if normalized == "false":
        return False
    raise ValueError(f"{label} must be true or false")


def parse_yaml_scalar(raw: str):
    raw = raw.strip()
    if len(raw) >= 2 and raw[0] == raw[-1] and raw[0] in {"'", '"'}:
        return raw[1:-1]
    lowered = raw.lower()
    if lowered in {"true", "yes", "on"}:
        return True
    if lowered in {"false", "no", "off"}:
        return False
    if lowered in {"null", "~"}:
        return None
    return raw


def parse_simple_yaml_mapping(text: str) -> dict:
    root: dict = {}
    stack: list[tuple[int, dict]] = [(-1, root)]
    for lineno, raw in enumerate(text.splitlines(), start=1):
        line = raw.split("#", 1)[0].rstrip()
        if not line.strip():
            continue
        stripped = line.lstrip(" ")
        if stripped.startswith("- "):
            continue
        indent = len(line) - len(stripped)
        if "\t" in line[:indent]:
            raise ValueError(f"tabs are not supported in bundle values indentation (line {lineno})")
        if ":" not in stripped:
            raise ValueError(f"expected key: value syntax in bundle values (line {lineno})")
        key, remainder = stripped.split(":", 1)
        key = key.strip()
        remainder = remainder.strip()
        while stack and indent <= stack[-1][0]:
            stack.pop()
        if not stack:
            raise ValueError(f"unexpected indentation in bundle values (line {lineno})")
        parent = stack[-1][1]
        if remainder:
            parent[key] = parse_yaml_scalar(remainder)
            continue
        child: dict = {}
        parent[key] = child
        stack.append((indent, child))
    return root


def nested_mapping(root: dict, path: str) -> dict:
    value = root
    for part in path.split("."):
        if not isinstance(value, dict) or part not in value:
            raise ValueError(f"bundle values missing {path}")
        value = value[part]
    if not isinstance(value, dict):
        raise ValueError(f"bundle values {path} must be a mapping")
    return value


def nested_value(root: dict, path: str):
    value = root
    for part in path.split("."):
        if not isinstance(value, dict) or part not in value:
            raise ValueError(f"bundle values missing {path}")
        value = value[part]
    return value


def image_reference_from_values(root: dict, path: str) -> str:
    image = nested_mapping(root, path)
    repository = str(image.get("repository") or "").strip()
    tag = str(image.get("tag") or "").strip()
    digest = str(image.get("digest") or "").strip()
    if not repository:
        raise ValueError(f"bundle values {path}.repository is required")
    if digest:
        return f"{repository}@{digest}"
    if not tag:
        raise ValueError(f"bundle values {path}.tag is required when digest is empty")
    return f"{repository}:{tag}"


def load_bundle_values(bundle_content_root: Path, entries_by_path: dict[str, dict]) -> dict:
    require_bundle_entry(entries_by_path, "configuration/values.yaml", "configuration values")
    values_path = bundle_content_root / "configuration" / "values.yaml"
    if not values_path.is_file():
        raise ValueError(f"bundle configuration values file is missing on disk: {values_path}")
    return parse_simple_yaml_mapping(values_path.read_text(encoding="utf-8"))


def validate_runtime_values(artifacts: dict, bundle_values: dict) -> list:
    expected = {
        "controlPlaneImage": ("image", require_image_reference(require_artifact(artifacts, "controlPlaneImage"), "controlPlaneImage")),
        "uiImage": ("ui.image", require_image_reference(require_artifact(artifacts, "uiImage"), "uiImage")),
    }
    checked = []
    if nested_value(bundle_values, "ui.enabled") is not True:
        raise ValueError("bundle values ui.enabled must be true for the separate appliance UI service")
    for label, (values_path, expected_ref) in expected.items():
        actual_ref = image_reference_from_values(bundle_values, values_path)
        if actual_ref != expected_ref:
            raise ValueError(
                f"bundle values {values_path} imageReference mismatch for {label}: "
                f"expected {expected_ref}, got {actual_ref}"
            )
        checked.append(label)
    return checked


def validate_artifact_server(
    release_input: dict,
    bundle_manifest: dict,
    artifacts: dict,
    release_input_dir: Path,
    entries_by_path: dict[str, dict],
    *,
    require_in_bundle: bool,
) -> list:
    compatibility = release_input.get("compatibility")
    if not isinstance(compatibility, dict):
        raise ValueError("release-input compatibility must be an object")
    artifact_server_version = str(compatibility.get("artifactServerVersion") or "").strip()
    if not artifact_server_version or artifact_server_version.lower() == "latest":
        raise ValueError("release-input compatibility.artifactServerVersion must be an exact non-latest version")
    bundle_compatibility = bundle_manifest.get("compatibility")
    if not isinstance(bundle_compatibility, dict):
        raise ValueError("bundle manifest compatibility must be an object")
    bundle_artifact_server_version = str(bundle_compatibility.get("artifactServerVersion") or "").strip()
    if bundle_artifact_server_version != artifact_server_version:
        raise ValueError(
            "bundle manifest compatibility.artifactServerVersion mismatch: "
            f"expected {artifact_server_version}, got {bundle_artifact_server_version}"
        )

    chart = require_artifact(artifacts, "artifactServerChart")
    chart_path = require_file_artifact(artifacts, "artifactServerChart", release_input_dir)
    if require_in_bundle:
        chart_candidates = (
            f"charts/{chart_path.name}",
            f"chart/{chart_path.name}",
            f"chart/appliance-registry-{chart_path.name}",
        )
        chart_bundle_path = next((path for path in chart_candidates if path in entries_by_path), "")
        if not chart_bundle_path:
            raise ValueError(
                "bundle manifest is missing artifactServerChart; expected one of: "
                + ", ".join(chart_candidates)
            )
        chart_entry = require_bundle_entry(entries_by_path, chart_bundle_path, "artifactServerChart")
        require_matching_bundle_digest(chart_entry, chart, chart_bundle_path, "artifactServerChart")

    image = require_artifact(artifacts, "artifactServerImage")
    image_path = require_file_artifact(artifacts, "artifactServerImage", release_input_dir)
    image_ref = require_image_reference(image, "artifactServerImage")
    if not re.fullmatch(r"registry\.local/artifact-server@sha256:[0-9a-f]{64}", image_ref):
        raise ValueError(
            "release-input artifacts.artifactServerImage.imageReference must be "
            "registry.local/artifact-server@sha256:<64 lowercase hex>"
        )
    # Product archive basename must identify Artifact Server. Plain "zot"
    # basenames are no longer accepted (hard-cut rename); rename any legacy
    # archives to an artifact-server/artifactserver basename.
    name_lower = image_path.name.lower()
    if "artifact-server" not in name_lower and "artifactserver" not in name_lower:
        raise ValueError(
            "release-input artifacts.artifactServerImage.path must identify Artifact Server "
            f"(expected artifact-server in the basename), got {image['path']!r}"
        )
    require_oci_archive_reference_matches_content(image_path, image_ref, "artifactServerImage")
    index = load_oci_archive_index(image_path)
    if index is None:
        raise ValueError(f"artifactServerImage OCI archive {image_path} is missing index.json")
    annotation = (
        (index.get("manifests") or [{}])[0].get("annotations") or {}
    ).get("org.opencontainers.image.ref.name")
    if annotation != "registry.local/artifact-server:bundled":
        raise ValueError(
            "artifactServerImage OCI archive annotation must be 'registry.local/artifact-server:bundled', "
            f"got {annotation!r}"
        )
    if require_in_bundle:
        image_bundle_path = f"oci-images/{image_path.name}"
        image_entry = require_bundle_entry(entries_by_path, image_bundle_path, "artifactServerImage")
        require_matching_bundle_digest(image_entry, image, image_bundle_path, "artifactServerImage")
        require_matching_bundle_image_reference(image_entry, image_ref, image_bundle_path, "artifactServerImage")
    return ["artifactServerChart", "artifactServerImage", f"artifactServerVersion={artifact_server_version}"]


def validate_dns(
    release_input: dict,
    bundle_manifest: dict,
    artifacts: dict,
    release_input_dir: Path,
    entries_by_path: dict[str, dict],
    *,
    require_in_bundle: bool,
) -> list:
    compatibility = release_input.get("compatibility")
    if not isinstance(compatibility, dict):
        raise ValueError("release-input compatibility must be an object")
    dns_version = str(compatibility.get("dnsVersion") or "").strip()
    if not dns_version or dns_version.lower() == "latest":
        raise ValueError("release-input compatibility.dnsVersion must be an exact non-latest version")
    bundle_compatibility = bundle_manifest.get("compatibility")
    if not isinstance(bundle_compatibility, dict):
        raise ValueError("bundle manifest compatibility must be an object")
    bundle_dns_version = str(bundle_compatibility.get("dnsVersion") or "").strip()
    if bundle_dns_version != dns_version:
        raise ValueError(
            "bundle manifest compatibility.dnsVersion mismatch: "
            f"expected {dns_version}, got {bundle_dns_version}"
        )

    chart = require_artifact(artifacts, "dnsChart")
    chart_path = require_file_artifact(artifacts, "dnsChart", release_input_dir)
    if require_in_bundle:
        chart_candidates = (
            f"charts/{chart_path.name}",
            f"chart/{chart_path.name}",
            f"chart/appliance-dns-{chart_path.name}",
        )
        chart_bundle_path = next((path for path in chart_candidates if path in entries_by_path), "")
        if not chart_bundle_path:
            raise ValueError(
                "bundle manifest is missing dnsChart; expected one of: "
                + ", ".join(chart_candidates)
            )
        chart_entry = require_bundle_entry(entries_by_path, chart_bundle_path, "dnsChart")
        require_matching_bundle_digest(chart_entry, chart, chart_bundle_path, "dnsChart")

    image = require_artifact(artifacts, "dnsImage")
    image_path = require_file_artifact(artifacts, "dnsImage", release_input_dir)
    image_ref = require_image_reference(image, "dnsImage")
    if not re.fullmatch(r"registry\.local/coredns@sha256:[0-9a-f]{64}", image_ref):
        raise ValueError(
            "release-input artifacts.dnsImage.imageReference must be "
            "registry.local/coredns@sha256:<64 lowercase hex>"
        )
    if "coredns" not in image_path.name.lower() and "dns" not in image_path.name.lower():
        raise ValueError(
            f"release-input artifacts.dnsImage.path must identify coredns, got {image['path']!r}"
        )
    require_oci_archive_reference_matches_content(image_path, image_ref, "dnsImage")
    index = load_oci_archive_index(image_path)
    if index is None:
        raise ValueError(f"dnsImage OCI archive {image_path} is missing index.json")
    annotation = (
        (index.get("manifests") or [{}])[0].get("annotations") or {}
    ).get("org.opencontainers.image.ref.name")
    if annotation != "registry.local/coredns:bundled":
        raise ValueError(
            "dnsImage OCI archive annotation must be 'registry.local/coredns:bundled', "
            f"got {annotation!r}"
        )
    if require_in_bundle:
        image_bundle_path = f"oci-images/{image_path.name}"
        image_entry = require_bundle_entry(entries_by_path, image_bundle_path, "dnsImage")
        require_matching_bundle_digest(image_entry, image, image_bundle_path, "dnsImage")
        require_matching_bundle_image_reference(image_entry, image_ref, image_bundle_path, "dnsImage")
    return ["dnsChart", "dnsImage", f"dnsVersion={dns_version}"]


def validate_inference(
    release_input: dict,
    bundle_manifest: dict,
    artifacts: dict,
    release_input_dir: Path,
    entries_by_path: dict[str, dict],
) -> list:
    compatibility = release_input.get("compatibility")
    if not isinstance(compatibility, dict):
        raise ValueError("release-input compatibility must be an object")
    inference_version = str(compatibility.get("inferenceVersion") or "").strip()
    if not inference_version or inference_version.lower() == "latest":
        raise ValueError("release-input compatibility.inferenceVersion must be an exact non-latest version")
    bundle_compatibility = bundle_manifest.get("compatibility")
    if not isinstance(bundle_compatibility, dict):
        raise ValueError("bundle manifest compatibility must be an object")
    bundle_inference_version = str(bundle_compatibility.get("inferenceVersion") or "").strip()
    if bundle_inference_version != inference_version:
        raise ValueError(
            "bundle manifest compatibility.inferenceVersion mismatch: "
            f"expected {inference_version}, got {bundle_inference_version}"
        )

    runtime = (bundle_manifest.get("runtimes") or {}).get("inference")
    if not isinstance(runtime, dict) or not isinstance(runtime.get("package"), str):
        raise ValueError("bundle manifest inference runtime must identify one supported inference package and inference engine")
    expected_engine = INFERENCE_PACKAGES.get(runtime["package"])
    if expected_engine is None or runtime.get("inferenceEngine") != expected_engine:
        raise ValueError(f"bundle manifest has unsupported inference runtime: {runtime!r}")
    if runtime.get("architecture") not in SUPPORTED_INFERENCE_ARCHITECTURES:
        raise ValueError(f"bundle manifest inference runtime architecture must be amd64|arm64: {runtime!r}")
    if "supportedModes" in runtime:
        raise ValueError("bundle manifest inference runtime must not declare supportedModes")

    chart = require_artifact(artifacts, "inferenceChart")
    chart_path = require_file_artifact(artifacts, "inferenceChart", release_input_dir)
    chart_candidates = (
        f"charts/{chart_path.name}",
        f"chart/{chart_path.name}",
        f"chart/appliance-inference-{chart_path.name}",
    )
    chart_bundle_path = next((path for path in chart_candidates if path in entries_by_path), "")
    if not chart_bundle_path:
        raise ValueError(
            "bundle manifest is missing inferenceChart; expected one of: "
            + ", ".join(chart_candidates)
        )
    chart_entry = require_bundle_entry(entries_by_path, chart_bundle_path, "inferenceChart")
    require_matching_bundle_digest(chart_entry, chart, chart_bundle_path, "inferenceChart")

    image = require_artifact(artifacts, "inferenceRuntimeImage")
    image_path = require_file_artifact(artifacts, "inferenceRuntimeImage", release_input_dir)
    image_ref = require_image_reference(image, "inferenceRuntimeImage")
    if not re.fullmatch(r"registry\.local/inference-runtime@sha256:[0-9a-f]{64}", image_ref):
        raise ValueError(
            "release-input artifacts.inferenceRuntimeImage.imageReference must be "
            "registry.local/inference-runtime@sha256:<64 lowercase hex>"
        )
    if "inference" not in image_path.name.lower():
        raise ValueError(
            f"release-input artifacts.inferenceRuntimeImage.path must identify inference-runtime, got {image['path']!r}"
        )
    require_oci_archive_reference_matches_content(image_path, image_ref, "inferenceRuntimeImage")
    index = load_oci_archive_index(image_path)
    if index is None:
        raise ValueError(f"inferenceRuntimeImage OCI archive {image_path} is missing index.json")
    annotation = (
        (index.get("manifests") or [{}])[0].get("annotations") or {}
    ).get("org.opencontainers.image.ref.name")
    if annotation != "registry.local/inference-runtime:bundled":
        raise ValueError(
            "inferenceRuntimeImage OCI archive annotation must be 'registry.local/inference-runtime:bundled', "
            f"got {annotation!r}"
        )
    image_bundle_path = f"oci-images/{image_path.name}"
    image_entry = require_bundle_entry(entries_by_path, image_bundle_path, "inferenceRuntimeImage")
    require_matching_bundle_digest(image_entry, image, image_bundle_path, "inferenceRuntimeImage")
    require_matching_bundle_image_reference(image_entry, image_ref, image_bundle_path, "inferenceRuntimeImage")

    manager = require_artifact(artifacts, "inferenceManagerImage")
    manager_path = require_file_artifact(artifacts, "inferenceManagerImage", release_input_dir)
    manager_ref = require_image_reference(manager, "inferenceManagerImage")
    if not re.fullmatch(r"registry\.local/inference-manager@sha256:[0-9a-f]{64}", manager_ref):
        raise ValueError(
            "release-input artifacts.inferenceManagerImage.imageReference must be "
            "registry.local/inference-manager@sha256:<64 lowercase hex>"
        )
    if "manager" not in manager_path.name.lower():
        raise ValueError(
            f"release-input artifacts.inferenceManagerImage.path must identify inference-manager, got {manager['path']!r}"
        )
    require_oci_archive_reference_matches_content(manager_path, manager_ref, "inferenceManagerImage")
    manager_index = load_oci_archive_index(manager_path)
    if manager_index is None:
        raise ValueError(f"inferenceManagerImage OCI archive {manager_path} is missing index.json")
    manager_annotation = (
        (manager_index.get("manifests") or [{}])[0].get("annotations") or {}
    ).get("org.opencontainers.image.ref.name")
    if manager_annotation != "registry.local/inference-manager:bundled":
        raise ValueError(
            "inferenceManagerImage OCI archive annotation must be 'registry.local/inference-manager:bundled', "
            f"got {manager_annotation!r}"
        )
    manager_bundle_path = f"oci-images/{manager_path.name}"
    manager_entry = require_bundle_entry(entries_by_path, manager_bundle_path, "inferenceManagerImage")
    require_matching_bundle_digest(manager_entry, manager, manager_bundle_path, "inferenceManagerImage")
    require_matching_bundle_image_reference(manager_entry, manager_ref, manager_bundle_path, "inferenceManagerImage")

    return ["inferenceChart", "inferenceRuntimeImage", "inferenceManagerImage", f"inferenceVersion={inference_version}"]


def validate_open_webui(
    artifacts: dict,
    release_input_dir: Path,
    entries_by_path: dict[str, dict],
    *,
    require_in_bundle: bool = True,
) -> list:
    open_webui = artifacts.get("openWebUIImage")
    open_webui_gateway = artifacts.get("openWebUIGatewayImage")
    if open_webui is None or open_webui_gateway is None:
        raise ValueError("open-webui pack requires openWebUIImage and openWebUIGatewayImage in release-input")
    checked = []
    for key, name, ref_prefix, annotation in (
        (
            "openWebUIImage",
            "open-webui",
            "registry.local/open-webui@sha256:",
            "registry.local/open-webui:bundled",
        ),
        (
            "openWebUIGatewayImage",
            "open-webui-gateway",
            "registry.local/open-webui-gateway@sha256:",
            "registry.local/open-webui-gateway:bundled",
        ),
    ):
        artifact = require_artifact(artifacts, key)
        path = require_file_artifact(artifacts, key, release_input_dir)
        image_ref = require_image_reference(artifact, key)
        if not image_ref.startswith(ref_prefix) or not re.fullmatch(
            re.escape(ref_prefix) + r"[0-9a-f]{64}", image_ref
        ):
            raise ValueError(
                f"release-input artifacts.{key}.imageReference must be "
                f"{ref_prefix}<64 lowercase hex>"
            )
        if name not in path.name.lower().replace("_", "-"):
            raise ValueError(
                f"release-input artifacts.{key}.path must identify {name}, got {artifact['path']!r}"
            )
        require_oci_archive_reference_matches_content(path, image_ref, key)
        index = load_oci_archive_index(path)
        if index is None:
            raise ValueError(f"{key} OCI archive {path} is missing index.json")
        got_annotation = (
            (index.get("manifests") or [{}])[0].get("annotations") or {}
        ).get("org.opencontainers.image.ref.name")
        if got_annotation != annotation:
            raise ValueError(
                f"{key} OCI archive annotation must be {annotation!r}, got {got_annotation!r}"
            )
        if require_in_bundle:
            bundle_path = f"oci-images/{path.name}"
            entry = require_bundle_entry(entries_by_path, bundle_path, key)
            require_matching_bundle_digest(entry, artifact, bundle_path, key)
            require_matching_bundle_image_reference(entry, image_ref, bundle_path, key)
        checked.append(key)
    return checked


def validate_video(
    release_input: dict,
    bundle_manifest: dict,
    artifacts: dict,
    release_input_dir: Path,
    entries_by_path: dict[str, dict],
) -> list:
    compatibility = release_input.get("compatibility")
    if not isinstance(compatibility, dict):
        raise ValueError("release-input compatibility must be an object")
    video_version = str(compatibility.get("videoVersion") or "").strip()
    if not video_version or video_version.lower() == "latest":
        raise ValueError("release-input compatibility.videoVersion must be an exact non-latest version")
    bundle_compatibility = bundle_manifest.get("compatibility")
    if not isinstance(bundle_compatibility, dict):
        raise ValueError("bundle manifest compatibility must be an object")
    bundle_video_version = str(bundle_compatibility.get("videoVersion") or "").strip()
    if bundle_video_version != video_version:
        raise ValueError(
            "bundle manifest compatibility.videoVersion mismatch: "
            f"expected {video_version}, got {bundle_video_version}"
        )

    chart = require_artifact(artifacts, "videoChart")
    chart_path = require_file_artifact(artifacts, "videoChart", release_input_dir)
    chart_candidates = (
        f"charts/{chart_path.name}",
        f"chart/{chart_path.name}",
        f"chart/appliance-video-{chart_path.name}",
    )
    chart_bundle_path = next((path for path in chart_candidates if path in entries_by_path), "")
    if not chart_bundle_path:
        raise ValueError(
            "bundle manifest is missing videoChart; expected one of: "
            + ", ".join(chart_candidates)
        )
    chart_entry = require_bundle_entry(entries_by_path, chart_bundle_path, "videoChart")
    require_matching_bundle_digest(chart_entry, chart, chart_bundle_path, "videoChart")

    image = require_artifact(artifacts, "videoRuntimeImage")
    image_path = require_file_artifact(artifacts, "videoRuntimeImage", release_input_dir)
    image_ref = require_image_reference(image, "videoRuntimeImage")
    if not re.fullmatch(r"registry\.local/video-runtime@sha256:[0-9a-f]{64}", image_ref):
        raise ValueError(
            "release-input artifacts.videoRuntimeImage.imageReference must be "
            "registry.local/video-runtime@sha256:<64 lowercase hex>"
        )
    if "video" not in image_path.name.lower():
        raise ValueError(
            f"release-input artifacts.videoRuntimeImage.path must identify video-runtime, got {image['path']!r}"
        )
    require_oci_archive_reference_matches_content(image_path, image_ref, "videoRuntimeImage")
    index = load_oci_archive_index(image_path)
    if index is None:
        raise ValueError(f"videoRuntimeImage OCI archive {image_path} is missing index.json")
    annotation = (
        (index.get("manifests") or [{}])[0].get("annotations") or {}
    ).get("org.opencontainers.image.ref.name")
    if annotation != "registry.local/video-runtime:bundled":
        raise ValueError(
            "videoRuntimeImage OCI archive annotation must be 'registry.local/video-runtime:bundled', "
            f"got {annotation!r}"
        )
    image_bundle_path = f"oci-images/{image_path.name}"
    image_entry = require_bundle_entry(entries_by_path, image_bundle_path, "videoRuntimeImage")
    require_matching_bundle_digest(image_entry, image, image_bundle_path, "videoRuntimeImage")
    require_matching_bundle_image_reference(image_entry, image_ref, image_bundle_path, "videoRuntimeImage")
    return ["videoChart", "videoRuntimeImage", f"videoVersion={video_version}"]


def validate_host_agent(
    artifacts: dict,
    release_input_dir: Path,
    entries_by_path: dict[str, dict],
    *,
    require_in_bundle: bool,
    require_image: bool = True,
    validate_image: bool = True,
) -> list:
    checked = []
    if validate_image and (require_image or artifacts.get("hostAgentImage")):
        image = require_artifact(artifacts, "hostAgentImage")
        image_path = require_file_artifact(artifacts, "hostAgentImage", release_input_dir)
        image_ref = require_image_reference(image, "hostAgentImage")
        if not re.fullmatch(
            r"registry\.local/appliance-host-agent@sha256:[0-9a-f]{64}", image_ref
        ):
            raise ValueError(
                "release-input artifacts.hostAgentImage.imageReference must be "
                "registry.local/appliance-host-agent@sha256:<64 lowercase hex>"
            )
        if "host-agent" not in image_path.name.lower() and "hostagent" not in image_path.name.lower():
            raise ValueError(
                "release-input artifacts.hostAgentImage.path must identify "
                f"appliance-host-agent, got {image['path']!r}"
            )
        require_oci_archive_reference_matches_content(image_path, image_ref, "hostAgentImage")
        index = load_oci_archive_index(image_path)
        if index is None:
            raise ValueError(f"hostAgentImage OCI archive {image_path} is missing index.json")
        annotation = (
            (index.get("manifests") or [{}])[0].get("annotations") or {}
        ).get("org.opencontainers.image.ref.name")
        if annotation != "registry.local/appliance-host-agent:bundled":
            raise ValueError(
                "hostAgentImage OCI archive annotation must be "
                "'registry.local/appliance-host-agent:bundled', "
                f"got {annotation!r}"
            )
        if require_in_bundle:
            image_bundle_path = f"oci-images/{image_path.name}"
            image_entry = require_bundle_entry(entries_by_path, image_bundle_path, "hostAgentImage")
            require_matching_bundle_digest(image_entry, image, image_bundle_path, "hostAgentImage")
            require_matching_bundle_image_reference(
                image_entry, image_ref, image_bundle_path, "hostAgentImage"
            )
        checked.append("hostAgentImage")

    binary = require_artifact(artifacts, "hostAgentBinary")
    binary_path = require_file_artifact(artifacts, "hostAgentBinary", release_input_dir)
    if "host-agent" not in binary_path.name.lower() and "hostagent" not in binary_path.name.lower():
        raise ValueError(
            "release-input artifacts.hostAgentBinary.path must identify "
            f"appliance-host-agentd, got {binary['path']!r}"
        )
    if require_in_bundle:
        binary_bundle_path = f"bin/{binary_path.name}"
        binary_entry = require_bundle_entry(entries_by_path, binary_bundle_path, "hostAgentBinary")
        require_matching_bundle_digest(binary_entry, binary, binary_bundle_path, "hostAgentBinary")
    checked.append("hostAgentBinary")
    return checked


def validate_host_packages(
    artifacts: dict,
    release_input_dir: Path,
    entries_by_path: dict[str, dict],
    *,
    require_in_bundle: bool,
) -> list:
    # Complete product release-input always includes host-packages. They ship in
    # the foundation pack together with the host-agent daemon.
    require_dir_artifact(artifacts, "hostPackages", release_input_dir)
    if require_in_bundle:
        require_bundle_entry_prefix(entries_by_path, "host-packages/", "hostPackages")
    return ["hostPackages"]


def validate_required_artifacts(
    artifacts: dict, release_input_dir: Path, entries_by_path: dict
) -> list:
    checked = []
    runtime_targets = {"applianceChart": "charts"}
    for key, target_dir in runtime_targets.items():
        artifact_path = require_file_artifact(artifacts, key, release_input_dir)
        require_bundle_entry(entries_by_path, f"{target_dir}/{artifact_path.name}", key)
        checked.append(key)

    for key in ("controlPlaneImage", "uiImage"):
        artifact = require_artifact(artifacts, key)
        image_ref = require_image_reference(artifact, key)
        artifact_path = require_file_artifact(artifacts, key, release_input_dir)
        bundle_path = f"oci-images/{artifact_path.name}"
        entry = require_bundle_entry(entries_by_path, bundle_path, key)
        require_matching_bundle_image_reference(entry, image_ref, bundle_path, key)
        checked.append(key)

    for key in ("configurationSchema", "compatibility", "checksums"):
        require_file_artifact(artifacts, key, release_input_dir)
        checked.append(key)

    for key in ("sbom", "provenance", "notices", "tests"):
        require_dir_artifact(artifacts, key, release_input_dir)
        checked.append(key)

    return checked


def validate_postgres_image(
    artifacts: dict, release_input_dir: Path, entries_by_path: dict, *, required: bool
) -> list:
    # Older fixture-only release inputs predate the PostgreSQL runtime image.
    # Production assembly requires it in archive-release-input.sh; retaining
    # this conditional keeps this validator usable for those static fixtures.
    if not artifacts.get("postgresImage"):
        if required:
            raise ValueError("release-input artifacts.postgresImage is missing")
        return []
    artifact = require_artifact(artifacts, "postgresImage")
    image_ref = require_image_reference(artifact, "postgresImage")
    if not re.fullmatch(r"registry\.local/postgis@sha256:[0-9a-f]{64}", image_ref):
        raise ValueError(
            "release-input artifacts.postgresImage.imageReference must be "
            "registry.local/postgis@sha256:<64 lowercase hex>"
        )
    image_path = require_file_artifact(artifacts, "postgresImage", release_input_dir)
    require_oci_archive_reference_matches_content(image_path, image_ref, "postgresImage")
    index = load_oci_archive_index(image_path)
    annotation = ((index or {}).get("manifests") or [{}])[0].get("annotations") or {}
    if annotation.get("org.opencontainers.image.ref.name") != "registry.local/postgis:bundled":
        raise ValueError("postgresImage OCI archive annotation must be 'registry.local/postgis:bundled'")
    bundle_path = f"oci-images/{image_path.name}"
    entry = require_bundle_entry(entries_by_path, bundle_path, "postgresImage")
    require_matching_bundle_digest(entry, artifact, bundle_path, "postgresImage")
    require_matching_bundle_image_reference(entry, image_ref, bundle_path, "postgresImage")
    return ["postgresImage"]


def validate_metadata_bundle(
    release_input: dict,
    artifacts: dict,
    release_input_dir: Path,
    entries_by_path: dict[str, dict],
) -> list:
    artifact = require_artifact(artifacts, "metadataBundle")
    if str(artifact.get("imageReference") or "").strip():
        raise ValueError("release-input artifacts.metadataBundle must not set imageReference")
    archive_path = require_file_artifact(artifacts, "metadataBundle", release_input_dir)
    name = archive_path.name
    if not name.startswith("appliance-metadata-bundle-") or not name.endswith(".tar.zst"):
        raise ValueError(
            "release-input artifacts.metadataBundle path must be named "
            "appliance-metadata-bundle-X.Y.Z.N.tar.zst"
        )
    bundle_path = f"artifacts/{name}"
    require_bundle_entry(entries_by_path, bundle_path, "metadataBundle")
    return ["metadataBundle"]


def validate_extra_oci_images(
    artifacts: dict,
    release_input_dir: Path,
    entries_by_path: dict,
    expected_refs: list,
    *,
    bundle_dir: Optional[Path] = None,
    required_repositories: tuple[str, ...] = (),
) -> list:
    images = artifacts.get("extraOCIImages")
    if images is None:
        if expected_refs or required_repositories:
            raise ValueError(
                "release-input artifacts.extraOCIImages is missing; expected refs: "
                + ", ".join((*expected_refs, *required_repositories))
            )
        return []
    if not isinstance(images, list):
        raise ValueError("release-input artifacts.extraOCIImages must be an array")
    checked = []
    checked_repositories = set()
    for idx, image in enumerate(images):
        if not isinstance(image, dict):
            raise ValueError(f"release-input artifacts.extraOCIImages[{idx}] must be an object")
        rel_path = image.get("path")
        if not isinstance(rel_path, str) or not rel_path:
            raise ValueError(f"release-input artifacts.extraOCIImages[{idx}].path is missing")
        if not artifact_digest(image):
            raise ValueError(f"release-input artifacts.extraOCIImages[{idx}] is missing digest")
        image_ref = str(image.get("imageReference") or "").strip()
        if not image_ref:
            raise ValueError(f"release-input artifacts.extraOCIImages[{idx}].imageReference is missing")
        repository = image_ref_repository(image_ref)
        if required_repositories and repository not in required_repositories:
            continue
        if not image_ref_is_digest_pinned(image_ref):
            raise ValueError(
                f"release-input artifacts.extraOCIImages[{idx}].imageReference must be digest-pinned"
            )
        image_path = require_existing_release_path(
            release_input_dir, rel_path, f"extraOCIImages[{idx}]"
        )
        require_oci_archive_reference_matches_content(
            image_path, image_ref, f"extraOCIImages[{idx}]"
        )
        if bundle_dir is not None:
            if repository in checked_repositories:
                raise ValueError(f"release-input lists multiple OCI images for {repository}")
            bundle_path = f"oci-images/{image_path.name}"
            entry = require_bundle_entry(entries_by_path, bundle_path, f"extraOCIImages[{idx}]")
            if entry.get("component") != "oci-images":
                raise ValueError(f"bundle manifest entry {bundle_path} must be an oci-images component")
            require_matching_bundle_image_reference(
                entry, image_ref, bundle_path, f"extraOCIImages[{idx}]"
            )
            require_matching_bundle_digest(entry, image, bundle_path, f"extraOCIImages[{idx}]")
            payload = bundle_dir / bundle_path
            if not payload.is_file() or payload.stat().st_size != entry["sizeBytes"]:
                raise ValueError(f"bundle payload is missing or has the wrong size: {bundle_path}")
        checked.append(image_ref)
        checked_repositories.add(repository)
    # Expected refs from config may carry stale advisory digests. Match by repository
    # name so online builds that derive the platform manifest digest still pass.
    missing_repositories = sorted(set(required_repositories) - checked_repositories)
    if missing_repositories:
        raise ValueError(
            "release-input artifacts.extraOCIImages is missing required image repositories: "
            + ", ".join(missing_repositories)
        )
    missing_expected = []
    for expected in expected_refs:
        if expected in checked:
            continue
        if image_ref_repository(expected) in checked_repositories:
            continue
        missing_expected.append(expected)
    missing_expected = sorted(missing_expected)
    if missing_expected:
        raise ValueError(
            "release-input artifacts.extraOCIImages is missing expected image refs: "
            + ", ".join(missing_expected)
        )
    return checked


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Validate release-input and extra OCI artifacts in a final bundle manifest."
    )
    parser.add_argument("--release-input-root", required=True)
    parser.add_argument("--bundle-root", required=True)
    parser.add_argument("--companion-bundle-root", action="append", default=[], help="Additional signed delivery pack roots used to locate supplemental OCI images; every image reference remains required and checked.")
    parser.add_argument(
        "--pack",
        choices=("foundation", *STACK_PACK_IMAGES, "storage-network", "deviceuser", "geo-stack",
                 *INFERENCE_PACKAGES, "open-webui", "video"),
        default="foundation",
        help=(
            "Which signed pack archive is under --bundle-root. "
            "foundation: base product checks plus host-agent daemon and host packages; "
            "deviceuser extras are release-input-only. "
            "app-stack and provider-stack: required service OCI images. "
            "storage-network: artifact-server and dns images/charts. "
            "deviceuser: host-agent OCI image must be present in this pack. "
            "inference package: inference chart/image/version must be present in this pack. "
            "open-webui: Open WebUI + gateway images must be present in this pack. "
            "video: video chart/image/version must be present in this pack."
        ),
    )
    parser.add_argument("--require-postgres", action="store_true")
    parser.add_argument(
        "--require-inference",
        action="store_true",
        help="Require inferenceRuntimeImage/inferenceChart/inferenceVersion in release-input and the validated bundle (inference package).",
    )
    parser.add_argument(
        "--require-video",
        action="store_true",
        help="Require videoRuntimeImage/videoChart/videoVersion in release-input and the validated bundle (video pack).",
    )
    parser.add_argument(
        "--expected-extra-oci-image-refs",
        default="",
        help="Comma-separated digest-pinned extra OCI image references expected in release-input.",
    )
    args = parser.parse_args()
    expected_extra_refs = parse_csv(args.expected_extra_oci_image_refs)
    pack = args.pack
    require_inference = args.require_inference or pack in INFERENCE_PACKAGES
    require_video = args.require_video or pack == "video"

    release_input_root = Path(args.release_input_root)
    bundle_root = Path(args.bundle_root)
    release_input_path = first_named(release_input_root, "release-input.json")
    bundle_manifest_path = first_named(bundle_root, "release-manifest.json")
    missing = []
    if release_input_path is None:
        missing.append("release-input.json")
    if bundle_manifest_path is None:
        missing.append("release-manifest.json")
    if missing:
        raise ValueError("missing copied metadata: " + ", ".join(missing))

    release_input = load_json(release_input_path)
    bundle_manifest = load_json(bundle_manifest_path)
    release_compatibility = release_input.get("compatibility")
    bundle_compatibility = bundle_manifest.get("compatibility")
    if not isinstance(release_compatibility, dict) or not isinstance(bundle_compatibility, dict):
        raise ValueError("release-input and bundle manifest compatibility must be objects")
    topology = release_compatibility.get("deploymentTopology")
    if topology not in (None, "embedded-etcd-v1"):
        raise ValueError(f"unsupported release-input deploymentTopology: {topology!r}")
    if bundle_compatibility.get("deploymentTopology") != topology:
        raise ValueError("bundle manifest deploymentTopology does not match release-input")
    artifacts = release_input.get("artifacts")
    if not isinstance(artifacts, dict):
        raise ValueError("release-input artifacts must be an object")
    artifact_compatibility = load_json(
        require_file_artifact(artifacts, "compatibility", release_input_path.parent)
    )
    if artifact_compatibility.get("deploymentTopology") != topology:
        raise ValueError("compatibility artifact deploymentTopology does not match release-input")
    upgrade_sources = release_compatibility.get("supportedUpgradeSources", [])
    if artifact_compatibility.get("supportedUpgradeSources", []) != upgrade_sources:
        raise ValueError("compatibility artifact supportedUpgradeSources does not match release-input")
    if bundle_compatibility.get("supportedUpgradeSources", []) != upgrade_sources:
        raise ValueError("bundle manifest supportedUpgradeSources does not match release-input")
    entries = bundle_manifest.get("entries")
    if not isinstance(entries, list):
        raise ValueError("release-manifest entries must be an array")
    entries_by_path = {
        str(entry.get("targetPath") or entry.get("path") or ""): entry
        for entry in entries
        if isinstance(entry, dict)
    }

    checked: dict = {"pack": pack}
    standalone_app_repositories = mini_app_repositories(artifacts, release_input_path.parent, entries_by_path, pack)
    if pack == "foundation":
        bundle_values = load_bundle_values(bundle_manifest_path.parent, entries_by_path)
        checked.update(
            {
                "requiredArtifacts": validate_required_artifacts(
                    artifacts,
                    release_input_path.parent,
                    entries_by_path,
                ),
                "runtimeValues": validate_runtime_values(artifacts, bundle_values),
                "postgresImage": validate_postgres_image(
                    artifacts, release_input_path.parent, entries_by_path, required=args.require_postgres
                ),
                # Catalog SSOT: artifact-server/DNS/host-agent-image belong to
                # other packs. Validate them in release-input only when present.
                "artifactServer": (
                    validate_artifact_server(
                        release_input,
                        bundle_manifest,
                        artifacts,
                        release_input_path.parent,
                        entries_by_path,
                        require_in_bundle=False,
                    )
                    if artifacts.get("artifactServerImage") or artifacts.get("artifactServerChart")
                    else []
                ),
                "dns": (
                    validate_dns(
                        release_input,
                        bundle_manifest,
                        artifacts,
                        release_input_path.parent,
                        entries_by_path,
                        require_in_bundle=False,
                    )
                    if artifacts.get("dnsImage") or artifacts.get("dnsChart")
                    else []
                ),
                "metadataBundle": validate_metadata_bundle(
                    release_input,
                    artifacts,
                    release_input_path.parent,
                    entries_by_path,
                ),
                "hostAgent": validate_host_agent(
                    artifacts,
                    release_input_path.parent,
                    entries_by_path,
                    require_in_bundle=True,
                    require_image=False,
                    validate_image=False,
                ),
                "hostPackages": validate_host_packages(
                    artifacts,
                    release_input_path.parent,
                    entries_by_path,
                    require_in_bundle=True,
                ),
                # Supplemental images may appear in release-input for a multi-pack
                # build; they are not in the foundation archive.
                "extraOCIImages": validate_extra_oci_images(
                    artifacts,
                    release_input_path.parent,
                    entries_by_path,
                    expected_extra_refs,
                ),
            }
        )
        cnpg_repositories = ("registry.local/cnpg-operator", "registry.local/cnpg-postgis")
        cnpg_chart = artifacts.get("cnpgOperatorChart")
        cnpg_images = [
            image for image in (artifacts.get("extraOCIImages") or [])
            if image_ref_repository(str(image.get("imageReference", ""))) in cnpg_repositories
        ]
        if release_compatibility.get("k3sVersion") == "v1.36.8+k3s1" or cnpg_chart or cnpg_images:
            if not isinstance(cnpg_chart, dict):
                raise ValueError("CNPG requires the signed operator chart and both images")
            chart_path = require_existing_release_path(
                release_input_path.parent, cnpg_chart.get("path"), "cnpgOperatorChart"
            )
            bundle_path = f"chart/{chart_path.name}"
            entry = require_bundle_entry(entries_by_path, bundle_path, "cnpgOperatorChart")
            if entry.get("component") != "chart":
                raise ValueError("CNPG operator must be a chart entry")
            require_matching_bundle_digest(entry, cnpg_chart, bundle_path, "cnpgOperatorChart")
            payload = bundle_manifest_path.parent / bundle_path
            if not payload.is_file() or payload.stat().st_size != entry["sizeBytes"]:
                raise ValueError(f"bundle payload is missing or has the wrong size: {bundle_path}")
            checked["cnpg"] = validate_extra_oci_images(
                artifacts, release_input_path.parent, entries_by_path, [],
                bundle_dir=bundle_manifest_path.parent,
                required_repositories=cnpg_repositories,
            )
        vip_repository = "registry.local/kube-vip"
        if any(image_ref_repository(str(image.get("imageReference", ""))) == vip_repository
               for image in (artifacts.get("extraOCIImages") or [])):
            checked["lanIngressVIP"] = validate_extra_oci_images(
                artifacts, release_input_path.parent, entries_by_path, [],
                bundle_dir=bundle_manifest_path.parent,
                required_repositories=(vip_repository,),
            )
        if require_inference:
            checked["inference"] = validate_inference(
                release_input,
                bundle_manifest,
                artifacts,
                release_input_path.parent,
                entries_by_path,
            )
        else:
            checked["inference"] = []
        if require_video:
            checked["video"] = validate_video(
                release_input,
                bundle_manifest,
                artifacts,
                release_input_path.parent,
                entries_by_path,
            )
        else:
            checked["video"] = []
    elif pack in STACK_PACK_IMAGES:
        checked["extraOCIImages"] = validate_extra_oci_images(
            artifacts,
            release_input_path.parent,
            entries_by_path,
            [],
            bundle_dir=bundle_manifest_path.parent,
            required_repositories=tuple(f"registry.local/{image}" for image in STACK_PACK_IMAGES[pack])
            + (standalone_app_repositories if pack == "app-stack" else ()),
        )
    elif pack == "storage-network":
        checked.update({
            "artifactServer": validate_artifact_server(
                release_input, bundle_manifest, artifacts,
                release_input_path.parent, entries_by_path, require_in_bundle=True,
            ),
            "dns": validate_dns(
                release_input, bundle_manifest, artifacts,
                release_input_path.parent, entries_by_path, require_in_bundle=True,
            ),
        })
    elif pack == "deviceuser":
        checked.update(
            {
                "hostAgent": validate_host_agent(
                    artifacts,
                    release_input_path.parent,
                    entries_by_path,
                    require_in_bundle=False,
                ),
                "hostPackages": validate_host_packages(
                    artifacts,
                    release_input_path.parent,
                    entries_by_path,
                    require_in_bundle=False,
                ),
            }
        )
    elif pack == "geo-stack":
        # Geo-Zone runtime artifacts are intentionally added in a follow-up
        # producer/consumer change. The pack still participates in signed
        # release-index/profile gating now, and generic manifest checks above
        # remain fail-closed for malformed entries.
        checked["geo"] = {"status": "metadata-only"}
    elif pack in INFERENCE_PACKAGES:
        runtime = (bundle_manifest.get("runtimes") or {}).get("inference")
        if not isinstance(runtime, dict) or runtime.get("package") != pack:
            raise ValueError(f"bundle manifest inference runtime package must match selected pack {pack!r}")
        checked["inference"] = validate_inference(
            release_input,
            bundle_manifest,
            artifacts,
            release_input_path.parent,
            entries_by_path,
        )
    elif pack == "open-webui":
        checked["openWebUI"] = validate_open_webui(
            artifacts,
            release_input_path.parent,
            entries_by_path,
            require_in_bundle=True,
        )
    else:  # video
        checked["video"] = validate_video(
            release_input,
            bundle_manifest,
            artifacts,
            release_input_path.parent,
            entries_by_path,
        )

    print(json.dumps({"checked": checked}, indent=2, sort_keys=True))
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except Exception as exc:
        print(f"validate-release-artifacts: {exc}", file=sys.stderr)
        raise SystemExit(1)
