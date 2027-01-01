#!/usr/bin/env bash
# Stage the public download and refresh the local kit from that same archive.
set -euo pipefail

exec python3 - "$@" <<'PYTHON'
import argparse
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
from tempfile import TemporaryDirectory

VERSION = r"(?:0|[1-9][0-9]*)(?:\.(?:0|[1-9][0-9]*)){2}"
ARCHIVE = "zonapp-kit-v1.tar.gz"
CHECKSUM = ARCHIVE + ".sha256"
RECEIPT = "RELEASE.json"


def git(source, *args):
    return subprocess.check_output(["git", "-C", str(source), *args], text=True).strip()


def update_page(html, version):
    downloads = re.findall(rf'href="/downloads/zonapp-kit/({VERSION})/{re.escape(ARCHIVE)}"', html)
    if len(downloads) != 1:
        raise ValueError("expected one kit download link on developers/index.html")
    current = downloads[0]
    if tuple(map(int, version.split("."))) < tuple(map(int, current.split("."))):
        raise ValueError(f"kit version {version} is older than the website version {current}")
    for name in (ARCHIVE, CHECKSUM):
        old_link = f'href="/downloads/zonapp-kit/{current}/{name}"'
        new_link = f'href="/downloads/zonapp-kit/{version}/{name}"'
        if html.count(old_link) != 1:
            raise ValueError(f"expected one {name} link on developers/index.html")
        html = html.replace(old_link, new_link)
    old_label = f"Download Zonapp Kit {current}"
    if html.count(old_label) != 1:
        raise ValueError("expected one version label on developers/index.html")
    return html.replace(old_label, f"Download Zonapp Kit {version}")


def stage_kit(args, workspace, website):
    source = workspace / "zonapp-kit-src"
    local_kit = workspace / "zonapp-kit"
    commit = git(source, "rev-parse", "HEAD")
    if git(source, "status", "--porcelain"):
        raise ValueError("commit the zonapp-kit source changes before staging the kit")
    version = args.version if args.version is not None else git(source, "show", "HEAD:VERSION")
    if not re.fullmatch(VERSION, version):
        raise ValueError("kit version must be MAJOR.MINOR.PATCH")

    if local_kit.is_symlink() or (local_kit / ".git").exists() or (local_kit.exists() and not (local_kit / RECEIPT).is_file()):
        raise ValueError(f"{local_kit} already exists outside the kit workflow; move it before staging")
    page = website / "developers/index.html"
    original_page = page.read_text()
    updated_page = update_page(original_page, version)
    destination = website / "downloads/zonapp-kit" / version
    if not destination.exists():
        subprocess.run(["make", "-C", str(website), "stage-app-kit", f"KIT_VERSION={version}",
                        f"KIT_SOURCE_COMMIT={commit}"], check=True)

    archive = destination / ARCHIVE
    digest = hashlib.sha256(archive.read_bytes()).hexdigest()
    if (destination / CHECKSUM).read_text().split() != [digest, ARCHIVE]:
        raise ValueError(f"kit checksum mismatch in {destination}")
    with TemporaryDirectory(prefix=".zonapp-kit-", dir=workspace) as temporary:
        work = Path(temporary)
        subprocess.run(["tar", "-xzf", str(archive), "-C", str(work)], check=True)
        extracted = work / "zonapp-kit-v1"
        if (not (extracted / "VERSION").is_file() or not (extracted / "SOURCE_COMMIT").is_file() or
                (extracted / "VERSION").read_text().strip() != version or
                (extracted / "SOURCE_COMMIT").read_text().strip() != commit):
            raise ValueError(f"{destination} belongs to another kit build; select a new version")
        subprocess.run(["node", str(extracted / "kit.mjs"), "validate",
                        str(extracted / "starter/openapi.json")], check=True, stdout=subprocess.DEVNULL)
        api = json.loads((extracted / "api/lock.json").read_text())
        if hashlib.sha256((extracted / "api/api-contract-v1.json").read_bytes()).hexdigest() != api["sha256"]:
            raise ValueError("kit API contract differs from its pin")
        if git(source, "rev-parse", "HEAD") != commit or git(source, "status", "--porcelain"):
            raise ValueError("zonapp-kit source changed during the kit build")
        (extracted / RECEIPT).write_text(json.dumps({"version": version, "sourceCommit": commit,
                                                   "archiveSha256": digest,
                                                   "apiRevision": api["revision"], "apiContractSha256": api["sha256"]}, indent=2) + "\n")

        with TemporaryDirectory(prefix=".kit-page-", dir=page.parent) as page_directory:
            candidate = Path(page_directory) / page.name
            candidate.write_text(updated_page)
            shutil.copymode(page, candidate)
            if page.read_text() != original_page:
                raise ValueError("developers/index.html changed during the kit build; rerun to use the updated page")
            previous = work / "previous-kit"
            if local_kit.exists():
                local_kit.rename(previous)
            installed = False
            try:
                extracted.rename(local_kit)
                installed = True
                if updated_page != original_page:
                    candidate.replace(page)
            except OSError:
                if installed:
                    local_kit.rename(extracted)
                if previous.exists():
                    previous.rename(local_kit)
                raise

    print(f"Staged kit {version} from {commit} in {destination}")
    print(f"Refreshed {local_kit} from archive SHA-256 {digest}")
    print("Review and commit the website changes for the normal deployment.")


parser = argparse.ArgumentParser(prog="release-zonapp-kit.sh",
                                description="Stage the kit download and refresh $ZON_WS/zonapp-kit locally from the committed source.",
                                epilog="Set ZON_WS to the absolute path containing zonapp-kit-src, appliance-code and zonity-website.")
parser.add_argument("--version", metavar="MAJOR.MINOR.PATCH",
                    help="select the committed version in zonapp-kit-src/VERSION")
args = parser.parse_args()
try:
    workspace = Path(os.environ.get("ZON_WS", ""))
    if not workspace.is_absolute():
        raise ValueError('set ZON_WS to an absolute workspace directory, such as export ZON_WS="$HOME/ws"')
    workspace = workspace.resolve()
    if not workspace.is_dir():
        raise ValueError(f"ZON_WS directory does not exist: {workspace}")
    for name in ("appliance-code", "zonapp-kit-src", "zonity-website"):
        if not (workspace / name).is_dir():
            raise ValueError(f"missing {name} checkout under ZON_WS: {workspace / name}")
    website = workspace / "zonity-website"
    fd = os.open(website, os.O_RDONLY)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX)
        stage_kit(args, workspace, website)
    finally:
        os.close(fd)
except (OSError, ValueError, subprocess.CalledProcessError) as error:
    sys.exit(f"release-zonapp-kit: {error}")
PYTHON
