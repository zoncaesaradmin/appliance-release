#!/usr/bin/env python3
"""Validate the reviewed standalone UI archive before release-input assembly."""

import argparse
import hashlib
import json
import re
import tarfile
from pathlib import Path


def sha256_file(stream):
    digest = hashlib.sha256()
    for chunk in iter(lambda: stream.read(1024 * 1024), b""):
        digest.update(chunk)
    return digest.hexdigest()


def read_document(archive, name, expected_digest=None):
    member = archive.getmember(name)
    if not member.isfile() or member.size > 1024 * 1024:
        raise ValueError(f"invalid OCI metadata member {name}")
    content = archive.extractfile(member).read()
    if expected_digest and "sha256:" + hashlib.sha256(content).hexdigest() != expected_digest:
        raise ValueError(f"OCI metadata digest mismatch for {name}")
    return json.loads(content)


def read_blob(archive, descriptor):
    digest = descriptor["digest"]
    if not re.fullmatch(r"sha256:[0-9a-f]{64}", digest):
        raise ValueError("OCI descriptor requires a SHA-256 digest")
    return read_document(archive, digest.replace("sha256:", "blobs/sha256/"), digest)


def validate(archive_path, sha256, arch, image, platform_revision, contract):
    with archive_path.open("rb") as stream:
        if sha256_file(stream) != sha256:
            raise ValueError("archive SHA-256 does not match the reviewed pin")
        stream.seek(0)
        with tarfile.open(fileobj=stream, mode="r:") as archive:
            manifests = read_document(archive, "index.json")["manifests"]
            if len(manifests) != 1 or manifests[0]["mediaType"] != "application/vnd.oci.image.manifest.v1+json":
                raise ValueError("expected one OCI platform manifest")
            descriptor = manifests[0]
            if descriptor.get("annotations", {}).get("org.opencontainers.image.ref.name") != image:
                raise ValueError(f"archive must carry the candidate image reference {image}")
            manifest = read_blob(archive, descriptor)
            config = read_blob(archive, manifest["config"])
    if (config["os"], config["architecture"]) != ("linux", arch):
        raise ValueError(f"candidate image must target linux/{arch}")
    labels = config["config"]["Labels"]
    if not re.fullmatch(r"[0-9a-f]{40}", labels.get("org.opencontainers.image.revision", "")):
        raise ValueError("candidate UI image must come from a clean Git commit")
    if labels.get("com.zonited.platform.revision") != platform_revision:
        raise ValueError("candidate UI was built against a different platform revision")
    with contract.open("rb") as stream:
        if labels.get("com.zonited.platform.contract-sha256") != sha256_file(stream):
            raise ValueError("candidate UI was built against a different platform API contract")
    return labels["org.opencontainers.image.revision"], descriptor["digest"]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("archive_path", type=Path)
    parser.add_argument("sha256")
    parser.add_argument("arch", choices=("amd64", "arm64"))
    parser.add_argument("image")
    parser.add_argument("platform_revision")
    parser.add_argument("contract", type=Path)
    args = parser.parse_args()
    try:
        revision, manifest = validate(**vars(args))
    except (KeyError, TypeError, ValueError, OSError, tarfile.TarError) as error:
        parser.exit(1, f"UI candidate rejected: {error}\n")
    print(f"UI candidate verified: {args.image} from {revision} ({manifest})")


if __name__ == "__main__":
    main()
