#!/usr/bin/env python3
"""Deterministic one-layer OCI archive for the signed patched MinIO runtime."""

import argparse
import hashlib
import io
import json
from pathlib import Path
import os
import subprocess
import tarfile
import tempfile

CREATED = "2025-05-24T17:08:30Z"
# Fixed timestamp for reproducible tar metadata and gzip headers.
EPOCH = 1748106510
REFERENCE = "registry.local/blob-storage:bundled"


def json_bytes(value):
    return json.dumps(value, sort_keys=True, separators=(",", ":")).encode()


def sha256(path):
    with path.open("rb") as stream:
        digest = hashlib.sha256()
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
        return digest.hexdigest()


def add_file(tar, name, path, mode=0o644):
    info = tarfile.TarInfo(name)
    info.size, info.mode, info.mtime = path.stat().st_size, mode, EPOCH
    with path.open("rb") as stream:
        tar.addfile(info, stream)


def add_bytes(tar, name, content, mode=0o644):
    info = tarfile.TarInfo(name)
    info.size, info.mode, info.mtime = len(content), mode, EPOCH
    tar.addfile(info, io.BytesIO(content))


def assemble(binary, source, package, arch, version, patch_id, output, reference_file):
    with tempfile.TemporaryDirectory(prefix="zon-minio-oci-") as temporary:
        scratch = Path(temporary)
        layer_path = scratch / "layer.tar"
        docs = "usr/share/doc/zon-minio/"
        pins = "\n".join(line for line in (package / "pins.env").read_text().splitlines()
                         if not line.startswith(("MINIO_OCI_DIGEST_", "MINIO_ARCHIVE_SHA256_"))) + "\n"
        with tarfile.open(layer_path, "w", format=tarfile.USTAR_FORMAT) as layer:
            add_file(layer, "usr/bin/minio", binary, 0o755)
            # Preserve corresponding source, minimal patch, and rebuild recipe
            # inside the signed OCI artifact. No installer-time source fetch.
            add_file(layer, docs + "upstream.tar.gz", source)
            add_file(layer, docs + "patches/0001-dry-run-preserve-dangling.patch", package / "patches/0001-dry-run-preserve-dangling.patch")
            add_file(layer, docs + "scripts/build-binary.sh", package / "scripts/build-binary.sh", 0o755)
            add_bytes(layer, docs + "pins.env", pins.encode())
        compressed = scratch / "layer.tar.gz"
        env = {key: value for key, value in os.environ.items() if key not in {"GOOS", "GOARCH", "GOAMD64", "GOARM64"}}
        env.update(GOENV="off", GOWORK="off", GO111MODULE="off", GOTOOLCHAIN="go1.24.6", CGO_ENABLED="0", GOFLAGS="")
        subprocess.run(["go", "run", str(package / "scripts/compress-layer.go"), str(layer_path), str(compressed)], env=env, check=True)
        layer_digest = sha256(compressed)
        config = json_bytes({"architecture": arch, "os": "linux", "created": CREATED,
                             "config": {"User": "10009:10009", "Entrypoint": ["/usr/bin/minio"], "Cmd": ["server", "/data"], "ExposedPorts": {"9000/tcp": {}},
                                        "Labels": {"org.opencontainers.image.source": "https://github.com/minio/minio", "org.opencontainers.image.version": version,
                                                   "org.opencontainers.image.revision": patch_id, "org.opencontainers.image.licenses": "AGPL-3.0-only"}},
                             "rootfs": {"type": "layers", "diff_ids": ["sha256:" + sha256(layer_path)]},
                             "history": [{"created": CREATED, "created_by": "Zon pinned MinIO source build"}]})
        config_digest = hashlib.sha256(config).hexdigest()
        manifest = json_bytes({"schemaVersion": 2, "mediaType": "application/vnd.oci.image.manifest.v1+json",
                               "config": {"mediaType": "application/vnd.oci.image.config.v1+json", "size": len(config), "digest": "sha256:" + config_digest},
                               "layers": [{"mediaType": "application/vnd.oci.image.layer.v1.tar+gzip", "size": compressed.stat().st_size, "digest": "sha256:" + layer_digest}]})
        manifest_digest = hashlib.sha256(manifest).hexdigest()
        index = json_bytes({"schemaVersion": 2, "manifests": [{"mediaType": "application/vnd.oci.image.manifest.v1+json", "size": len(manifest), "digest": "sha256:" + manifest_digest,
                                                                "platform": {"architecture": arch, "os": "linux"}, "annotations": {"org.opencontainers.image.ref.name": REFERENCE}}]})
        with tarfile.open(output, "w", format=tarfile.USTAR_FORMAT) as archive:
            add_bytes(archive, "oci-layout", json_bytes({"imageLayoutVersion": "1.0.0"}))
            add_bytes(archive, "index.json", index)
            add_bytes(archive, "blobs/sha256/" + config_digest, config)
            add_bytes(archive, "blobs/sha256/" + manifest_digest, manifest)
            add_file(archive, "blobs/sha256/" + layer_digest, compressed)
        reference_file.write_text("registry.local/blob-storage@sha256:" + manifest_digest + "\n")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    parser.add_argument("source", type=Path)
    parser.add_argument("package", type=Path)
    parser.add_argument("arch", choices=("amd64", "arm64"))
    parser.add_argument("version")
    parser.add_argument("patch_id")
    parser.add_argument("output", type=Path)
    parser.add_argument("reference", type=Path)
    args = parser.parse_args()
    assemble(args.binary, args.source, args.package, args.arch, args.version, args.patch_id, args.output, args.reference)


if __name__ == "__main__":
    main()
