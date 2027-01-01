#!/usr/bin/env python3
"""Fail closed if any OCI build-cache pin/remap omits an architecture scope.

LAN Artifact Server tags are single-arch. Sharing one tag across amd64/arm64
lets the last seed win and breaks cross-arch packaging (wrong-arch image →
buildah "image not known" / CrashLoop). Every arch-specific OCI seed must
encode TARGET_ARCH (or HOST_ARCH for compile-only bases) in the tag or name.
"""

from __future__ import annotations

import re
import sys
import os
import subprocess
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
DEPS = ROOT / "deps"
BUNDLE = ROOT / "scripts" / "build-full-bundle.sh"

# Packages that publish arch-specific OCI images into build-cache/.
# Exceptions:
#   - development-container: tags are already latest-<arch> / <ver>-<arch>
#   - host-packages / platform-inputs: files API paths include TARGET_ARCH
#   - zot: arch is in the image *name* (zot-linux-${TARGET_ARCH})
REQUIRED_CACHE_TAG_BASE = {
    "dns": "CACHE_TAG_BASE",
    "message-broker": "CACHE_TAG_BASE",
	"postgis": "CACHE_TAG_BASE",
    "inference": "CACHE_TAG_BASE",  # ollama; vLLM tags already encode arch
}

REQUIRED_SERVICE_BUILD_BASES = (
    "GOLANG_CACHE_TAG_BASE",
    "NODE_CACHE_TAG_BASE",
    "ALPINE_CACHE_TAG_BASE",
)

REQUIRED_ARTIFACT_DEBIAN = "DEBIAN_CACHE_TAG_BASE"

# Offline remaps in build-full-bundle.sh must include ${TARGET_ARCH} or
# ${HOST_ARCH}, or already embed arch in the name/tag literal.
REQUIRED_LAN_CACHE_SNIPPETS = [
    'lan_cache_ref nats "2.10.26-alpine-${TARGET_ARCH}"',
    'lan_cache_ref coredns "v${DNS_VERSION}-${TARGET_ARCH}"',
    'lan_cache_ref ollama "${INFERENCE_VERSION}-${TARGET_ARCH}"',
    'lan_cache_ref golang "1.26-${HOST_ARCH}"',
    'lan_cache_ref alpine-3.24.1-runtime "3.24.1-${TARGET_ARCH}"',
    'lan_cache_ref node "22-alpine-${HOST_ARCH}"',
    'lan_cache_ref open-webui-node "22-alpine3.20-${HOST_ARCH}"',
    'lan_cache_ref open-webui-python "3.11-slim-bookworm-${TARGET_ARCH}"',
    'lan_cache_ref open-webui-uv "0.12.10-${TARGET_ARCH}"',
    'lan_cache_ref controlplane-ui-web-deps "${UI_WEB_DEPS_CACHE_TAG}"',
    'lan_cache_ref debian-bookworm-slim-runtime "bookworm-slim-${TARGET_ARCH}"',
    'lan_cache_ref "zot-linux-${TARGET_ARCH}"',
]


def fail(msg: str) -> None:
    print(f"test-arch-scoped-build-cache-tags: {msg}", file=sys.stderr)
    raise SystemExit(1)


def main() -> None:
    # Exercise explicit workstation and build-host checkout resolution.
    with tempfile.TemporaryDirectory() as temp:
        base = Path(temp)
        workspace = base / "workspace with spaces"
        remote_root = base / "remote-build"
        suffix = Path("appliance-ui")
        local_ui = workspace / suffix
        remote_ui = remote_root / "sources" / suffix
        for ui in (local_ui, remote_ui):
            ui.mkdir(parents=True)
            for name in ("package.json", "package-lock.json"):
                (ui / name).write_text("{}", encoding="utf-8")
        env = {k: v for k, v in os.environ.items() if k not in ("UI_NPM_SOURCE_DIR", "ZON_WS", "RELEASE_WORK_ROOT")}
        command = ['bash', '-c', 'source "$1"; ui_npm_deps_source_dir', '_', str(ROOT / 'scripts/lib/ui-npm-deps.sh')]
        result = subprocess.run(command, env=env, capture_output=True, text=True)
        if result.returncode == 0 or "Set ZON_WS" not in result.stderr:
            fail("UI source discovery must require ZON_WS for workstation builds")
        env['ZON_WS'] = str(workspace)
        result = subprocess.run(command, env=env, capture_output=True, text=True)
        if result.returncode or Path(result.stdout.strip()) != local_ui.resolve():
            fail(f"UI source discovery failed for the configured workstation: {result.stderr}")
        env['RELEASE_WORK_ROOT'] = str(remote_root)
        result = subprocess.run(command, env=env, capture_output=True, text=True)
        if result.returncode or Path(result.stdout.strip()) != remote_ui.resolve():
            fail(f"UI source discovery failed for the configured build host: {result.stderr}")
        env['RELEASE_WORK_ROOT'] = str(base / 'missing')
        if subprocess.run(command, env=env, capture_output=True).returncode == 0:
            fail("UI source discovery must reject a missing explicitly configured build root")

    for pkg, key in REQUIRED_CACHE_TAG_BASE.items():
        pins = DEPS / pkg / "pins.env"
        text = pins.read_text(encoding="utf-8")
        if f"{key}=" not in text:
            fail(f"{pins}: missing {key}= (arch-suffixed seed tag base)")
        if re.search(r"(?m)^CACHE_TAG=", text):
            fail(f"{pins}: bare CACHE_TAG= is forbidden; use {key} + -${{TARGET_ARCH}}")

    sbb = (DEPS / "service-build-bases" / "pins.env").read_text(encoding="utf-8")
    for key in REQUIRED_SERVICE_BUILD_BASES:
        if f"{key}=" not in sbb:
            fail(f"service-build-bases/pins.env: missing {key}=")

    for script_name in ("build.sh", "push.sh"):
        script = (DEPS / "service-build-bases" / "scripts" / script_name).read_text(encoding="utf-8")
        if 'ui_npm_deps_cache_tag "${UI_NPM_SOURCE_DIR}" "${TARGET_ARCH}"' not in script:
            fail(f"service-build-bases/scripts/{script_name}: UI deps cache tag must be lockfile-content-addressed")

    asb = (DEPS / "artifact-server-bases" / "pins.env").read_text(encoding="utf-8")
    if f"{REQUIRED_ARTIFACT_DEBIAN}=" not in asb:
        fail(f"artifact-server-bases/pins.env: missing {REQUIRED_ARTIFACT_DEBIAN}=")

    # Scripts must append TARGET_ARCH for every CACHE_TAG_BASE package.
    for pkg in REQUIRED_CACHE_TAG_BASE:
        for script_name in ("build.sh", "push.sh"):
            script = DEPS / pkg / "scripts" / script_name
            text = script.read_text(encoding="utf-8")
            if 'CACHE_TAG="${CACHE_TAG_BASE}-${TARGET_ARCH}"' not in text:
                fail(f"{script}: must set CACHE_TAG=\"${{CACHE_TAG_BASE}}-${{TARGET_ARCH}}\"")

    bundle = BUNDLE.read_text(encoding="utf-8")
    if 'ui_npm_deps_cache_tag "${UI_NPM_SOURCE_DIR}" "${HOST_ARCH}"' not in bundle:
        fail("build-full-bundle.sh must derive the UI deps cache tag from the synchronized appliance-code lockfile")
    tooling = (ROOT / "scripts" / "run-in-dev-build.sh").read_text(encoding="utf-8")
    if 'UI_NPM_SOURCE_DIR=/workspace/.ui-npm-source' not in tooling:
        fail("run-in-dev-build.sh must mount an explicit UI npm source for the nested service-build-bases seed")
    for snippet in REQUIRED_LAN_CACHE_SNIPPETS:
        if snippet not in bundle:
            fail(f"build-full-bundle.sh missing offline remap: {snippet}")

    # Blob storage seeds the exact architecture-specific OCI archive. Online
    # and offline packaging must consume the same reviewed source artifact.
    blob_push = (DEPS / "blob-storage" / "scripts" / "push.sh").read_text(encoding="utf-8")
    if 'blob-storage/${MINIO_RELEASE}/${TARGET_ARCH}/blob-storage-image.tar' not in blob_push:
        fail("blob-storage seed must publish an architecture-specific file")
    if 'files_api_download "blob-storage/${BLOB_STORAGE_VERSION}/${TARGET_ARCH}/blob-storage-image.tar"' not in bundle:
        fail("blob-storage offline packaging must fetch the exact seeded archive")
    if 'zon-minio-builder/scripts/build-archive.sh' not in bundle:
        fail("blob-storage online packaging must use the shared source builder")
    if 'verify_patched_blob_archive' not in bundle or 'BLOB_STORAGE_ARCHIVE_SHA256' not in bundle:
        fail("blob-storage consumers must verify the pinned archive")
    if 'BLOB_STORAGE_BINARY_URL=' in bundle or 'BLOB_STORAGE_SOURCE_IMAGE=' in bundle:
        fail("blob-storage packaging still accepts an unpatched binary or tag")

    # Forbid legacy non-arch offline remaps that used to collide.
    forbidden = [
        'lan_cache_ref alpine-git "${ALPINE_GIT_CACHE_TAG}"',
        'lan_cache_ref coredns "v${DNS_VERSION}"',
        'lan_cache_ref nats "2.10.26-alpine"',
        'lan_cache_ref ollama "${INFERENCE_VERSION}"',
        'lan_cache_ref debian-bookworm-slim-runtime bookworm-slim',
        'lan_cache_ref golang 1.26)',
        'lan_cache_ref golang "1.26"',
    ]
    for snippet in forbidden:
        if snippet in bundle:
            fail(f"build-full-bundle.sh still has non-arch-scoped remap: {snippet}")

    print("test-arch-scoped-build-cache-tags: ok")


if __name__ == "__main__":
    main()
