#!/usr/bin/env python3
"""Stage or mirror the locked Zonapp artifacts for one appliance architecture."""
import argparse
from contextlib import contextmanager
import hashlib
import json
import os
import re
import subprocess
import sys
import tempfile
from pathlib import Path
from urllib.parse import urlsplit

ARCHITECTURES = {"amd64", "arm64"}
RELEASE_FILES = ("oci.tar", "openapi.json", "release.json")
LOCK = Path(__file__).resolve().parent.parent / "configs/zonapps.lock.json"


def validate_selection(lock, arch):
    if lock["schemaVersion"] != 1 or set(lock["architectures"]) != ARCHITECTURES:
        raise ValueError("invalid Zonapp lock schema or architecture selection")
    selection = lock["architectures"][arch]
    if not isinstance(selection, list):
        raise ValueError(f"invalid Zonapp selection for {arch}")
    seen = set()
    for app in selection:
        app_id = app["id"]
        if (not re.fullmatch(r"[a-z][a-z0-9]*(?:-[a-z0-9]+)*", app_id) or len(app_id) > 40
                or app_id in seen):
            raise ValueError(f"invalid or duplicate Zonapp ID: {app_id}")
        seen.add(app_id)
        if not re.fullmatch(r"[a-zA-Z0-9][a-zA-Z0-9-]*/[a-zA-Z0-9][a-zA-Z0-9_.-]*", app["repository"]):
            raise ValueError(f"invalid GitHub repository for {app_id}")
        if not re.fullmatch(r"(?:0|[1-9][0-9]*)(?:\.(?:0|[1-9][0-9]*)){2}", app["version"]):
            raise ValueError(f"invalid Zonapp version for {app_id}")
        if not re.fullmatch(r"[0-9a-f]{40}", app["commit"]):
            raise ValueError(f"invalid source commit for {app_id}")
        if set(app["sha256"]) != set(RELEASE_FILES) or any(
                not re.fullmatch(r"[0-9a-f]{64}", digest) for digest in app["sha256"].values()):
            raise ValueError(f"incomplete or invalid checksums for {app_id}")
    return selection


def file_sha256(path):
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1 << 20), b""):
            digest.update(block)
    return digest.hexdigest()


def asset_name(app, arch, extension):
    return f"{app['id']}-{arch}.{extension}"


def github_directory(app):
    return f"https://github.com/{app['repository']}/releases/download/v{app['version']}"


def lan_base():
    registry = os.environ.get("DEV_REGISTRY", "").strip().removeprefix("https://").removeprefix("http://").rstrip("/")
    origin = urlsplit(f"https://{registry}")
    token = os.environ.get("DEV_REGISTRY_TOKEN", "").strip()
    if not origin.hostname or origin.path or origin.username or origin.query or origin.fragment or not token:
        raise ValueError("Zonapp files API requires a DEV_REGISTRY host and DEV_REGISTRY_TOKEN")
    return f"https://{registry}/api/v1/files"


def lan_directory(base, app, arch):
    return f"{base}/zonapps/{app['id']}/v{app['version']}/{arch}"


def transfer(url, path, *, lan=False, upload=False, allow_missing=False):
    # Read credentials on stdin and leave redirects disabled for the LAN API.
    args = ["curl", "--disable", "--silent", "--show-error", "--proto", "=https",
            "--retry", "3", "--retry-delay", "1", "--connect-timeout", "15",
            "--max-time", "300", "--write-out", "%{http_code}"]
    auth = None
    if lan:
        token = os.environ["DEV_REGISTRY_TOKEN"].strip()
        auth = f"Authorization: Bearer {token}\n"
        args.extend(["--header", "@-"])
        if os.environ.get("DEV_REGISTRY_TLS_VERIFY", "true").lower() in {"0", "false", "no", "off"}:
            args.append("--insecure")
    else:
        args.extend(["--location", "--proto-redir", "=https"])
    if upload:
        args.extend(["--request", "POST", "--header", "Content-Type: application/octet-stream",
                     "--upload-file", str(path), "--output", os.devnull])
    else:
        args.extend(["--output", str(path)])
    result = subprocess.run([*args, url], input=auth, text=True, capture_output=True, check=False)
    if allow_missing and result.returncode == 0 and result.stdout == "404":
        return False
    accepted = {"200", "201", "204"} if upload else {"200"}
    if result.returncode or result.stdout not in accepted:
        # Avoid printing response bodies, credentials or signed redirect URLs.
        raise ValueError(f"Zonapp transfer failed for {url} (curl {result.returncode}, HTTP {result.stdout or 'unknown'})")
    return True


def validate_descriptor(app, arch, output):
    descriptor = json.loads((output / f"{app['id']}.release.json").read_text())
    if descriptor.get("storage") not in ("stateless", "postgres") or descriptor.get("replicaSafe") is not True:
        raise ValueError(f"Zonapp descriptor requires shared storage and replica safety: {app['id']}")
    if (descriptor["id"], descriptor["version"], descriptor["architecture"], descriptor["archiveSha256"]) != (
            app["id"], app["version"], arch, app["sha256"]["oci.tar"]):
        raise ValueError(f"Zonapp descriptor does not match the lock: {app['id']}")


def stage_files(selection, arch, output, lan):
    base = lan_base() if selection and lan else ""
    for app in selection:
        directory = lan_directory(base, app, arch) if lan else github_directory(app)
        for extension in RELEASE_FILES:
            source = f"{directory}/{asset_name(app, arch, extension)}"
            dest = output / f"{app['id']}.{extension}"
            transfer(source, dest, lan=lan)
            if file_sha256(dest) != app["sha256"][extension]:
                raise ValueError(f"Zonapp checksum mismatch: {app['id']} {arch} {extension}")
        validate_descriptor(app, arch, output)
        print(f"verified Zonapp {app['id']} {app['version']} {arch} from {'LAN files' if lan else 'GitHub'} (locked source {app['commit']})",
              file=sys.stderr)


@contextmanager
def staged_directory(destination):
    if destination is not None:
        if destination.exists() or destination.is_symlink():
            raise ValueError(f"Zonapp staging destination already exists: {destination}")
        destination.parent.mkdir(parents=True, exist_ok=True)
    parent = destination.parent if destination is not None else None
    with tempfile.TemporaryDirectory(prefix=".zonapps-", dir=parent) as temporary:
        verified = Path(temporary) / "reviewed"
        verified.mkdir()
        yield verified
        if destination is not None:
            verified.rename(destination)


def stage(selection, arch, dest, lan):
    if not selection:
        print(f"Zonapp lock selects no apps for {arch}", file=sys.stderr)
        return
    with staged_directory(dest) as verified:
        stage_files(selection, arch, verified, lan)


def mirror(selection, arch):
    if not selection:
        return
    base = lan_base()
    with staged_directory(None) as source:
        for app in selection:
            missing = []
            for extension in RELEASE_FILES:
                dest = f"{lan_directory(base, app, arch)}/{asset_name(app, arch, extension)}"
                local = source / f"{app['id']}.{extension}"
                if not transfer(dest, local, lan=True, allow_missing=True):
                    missing.append(extension)
                    continue
                if file_sha256(local) != app["sha256"][extension]:
                    raise ValueError(f"Zonapp mirror checksum mismatch: {app['id']} {arch} {extension}")
                print(f"already mirrored {asset_name(app, arch, extension)}")
            if missing:
                stage_files([app], arch, source, lan=False)
                for extension in missing:
                    dest = f"{lan_directory(base, app, arch)}/{asset_name(app, arch, extension)}"
                    local = source / f"{app['id']}.{extension}"
                    transfer(dest, local, lan=True, upload=True)
                    check = source.parent / "mirror-check"
                    transfer(dest, check, lan=True)
                    if file_sha256(check) != app["sha256"][extension]:
                        raise ValueError(f"Zonapp mirror checksum mismatch: {app['id']} {arch} {extension}")
                    print(f"mirrored {asset_name(app, arch, extension)}")
            validate_descriptor(app, arch, source)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--lock", type=Path, default=LOCK)
    parser.add_argument("--arch", required=True, choices=sorted(ARCHITECTURES))
    commands = parser.add_subparsers(dest="command", required=True)
    fetch = commands.add_parser("stage", help="stage the reviewed files for bundle assembly")
    fetch.add_argument("--source", required=True, choices=("github", "lan"))
    fetch.add_argument("--destination", type=Path, required=True)
    commands.add_parser("mirror", help="mirror verified GitHub artifacts into the existing LAN files API")
    args = parser.parse_args()
    try:
        selection = validate_selection(json.loads(args.lock.read_text()), args.arch)
        if args.command == "stage":
            stage(selection, args.arch, args.destination, args.source == "lan")
        else:
            mirror(selection, args.arch)
    except (KeyError, TypeError, ValueError, OSError) as error:
        sys.exit(f"stage-zonapps: {error}")


if __name__ == "__main__":
    main()
