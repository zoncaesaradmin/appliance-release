#!/usr/bin/env python3
"""Publish one reviewed workspace Zonapp and optionally refresh it through Hermes."""

import argparse
import fcntl
import json
import os
from pathlib import Path
import re
import runpy
import shlex
import subprocess
import sys
import tarfile
import tempfile


ROOT = Path(__file__).resolve().parents[1]
VERSION = re.compile(r"(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)")
APP_ID = re.compile(r"[a-z][a-z0-9]*(?:-[a-z0-9]+)*")
SSH_HOST = re.compile(r"[a-zA-Z0-9_][a-zA-Z0-9._@:-]*")
KIT_SOURCE = "mini-apps/kit"
KIT_ARCHIVE = "zonapp-kit-v1.tar.gz"
INSTALL_RUNNER = r'''set -eu
directory="$HOME/.local/bin"
mkdir -p "$directory"
temporary=$(mktemp "$directory/.appliance-run.XXXXXXXX")
trap 'rm -f -- "$temporary"' EXIT
cat > "$temporary"
chmod 0750 "$temporary"
mv -f -- "$temporary" "$directory/appliance-run"
'''


def git(repo, *args):
    return subprocess.check_output(["git", "-C", repo, *args], text=True).strip()


def version_tuple(version):
    if not isinstance(version, str) or not VERSION.fullmatch(version):
        raise ValueError(f"expected a MAJOR.MINOR.PATCH version, got {version!r}")
    return tuple(map(int, version.split(".")))


def next_patch(version):
    major, minor, patch = version
    return f"{major}.{minor}.{patch + 1}"


def dirty(repo, *paths):
    return git(repo, "status", "--porcelain", "--untracked-files=normal", "--", *paths)


def commit(repo, message, *paths, kit_version=None, allow_empty=False):
    if not allow_empty and not dirty(repo, *paths):
        return
    git(repo, "diff", "--check", "--", *paths)
    git(repo, "add", "-A", "--", *paths)
    git(repo, "diff", "--cached", "--check", "--", *paths)
    trailer = ["-m", f"Zonapp-Kit: {kit_version}"] if kit_version else []
    scope = ["--only", "--", *paths] if paths else []
    empty = ["--allow-empty"] if allow_empty else []
    print(git(repo, "commit", *empty, "-m", message, *trailer, *scope), flush=True)


def installed_kit(workspace):
    kit = workspace / "zonapp-kit"
    if not all((kit / name).is_file() for name in ("kit.mjs", "build-app.sh", "go/go.mod", "VERSION", "SOURCE_COMMIT")):
        return None
    return (kit / "VERSION").read_text().strip(), (kit / "SOURCE_COMMIT").read_text().strip()


def kit_source_changed(code, installed):
    version, source = installed
    if (code / KIT_SOURCE / "VERSION").read_text().strip() != version:
        return True
    result = subprocess.run(["git", "-C", code, "diff", "--quiet", source, "HEAD", "--", KIT_SOURCE],
                            check=False)
    if result.returncode not in (0, 1):
        raise ValueError(f"cannot compare installed kit source {source} with appliance-code HEAD")
    return result.returncode == 1


def refresh_kit(workspace, force):
    code = workspace / "appliance-code"
    website = workspace / "zonity-website"
    installed = installed_kit(workspace)
    changes = dirty(code, KIT_SOURCE)
    if not (force or changes or installed is None or kit_source_changed(code, installed)):
        print(f"Using Zonapp Kit {installed[0]}", flush=True)
        return installed[0], False

    if dirty(code, ".", f":(exclude){KIT_SOURCE}"):
        raise ValueError("release-zonapp-kit.sh requires appliance-code to be clean outside mini-apps/kit")

    version_file = code / KIT_SOURCE / "VERSION"
    version = version_file.read_text().strip()
    downloads = website / "downloads/zonapp-kit"
    archive = downloads / version / KIT_ARCHIVE
    head = git(code, "rev-parse", "HEAD")
    archive_source = None
    if archive.is_file():
        with tarfile.open(archive, "r:gz") as package:
            archive_source = package.extractfile("zonapp-kit-v1/SOURCE_COMMIT").read().decode().strip()
    used = [version_tuple(path.parent.name) for path in downloads.glob(f"*/{KIT_ARCHIVE}")
            if VERSION.fullmatch(path.parent.name)]
    if installed:
        used.append(version_tuple(installed[0]))
    current = version_tuple(version)
    latest = max(used, default=current)
    existing_source = archive_source or (installed[1] if installed and installed[0] == version else None)
    if current < latest or (current == latest and (changes or existing_source not in (None, head))):
        version = next_patch(latest)
        version_file.write_text(version + "\n")
    commit(code, f"Release Zonapp Kit {version}", KIT_SOURCE)
    subprocess.run(["bash", ROOT / "scripts/release-zonapp-kit.sh"], check=True,
                   env=dict(os.environ, ZON_WS=str(workspace)))
    return version, installed != installed_kit(workspace)


def remote_tags(repo):
    tags = {}
    pattern = re.compile(r"refs/tags/v([^\^]+)(\^\{\})?")
    for line in git(repo, "ls-remote", "--tags", "origin", "refs/tags/v*").splitlines():
        sha, ref = line.split()
        match = pattern.fullmatch(ref)
        if match and VERSION.fullmatch(match[1]):
            version = version_tuple(match[1])
            if match[2] or version not in tags:
                tags[version] = sha
    return tags


def app_revision(repo, app, kit_version, rebuild):
    file = repo / "app.json"
    if file.is_file():
        manifest = json.loads(file.read_text())
    else:
        file = repo / "openapi.json"
        manifest = json.loads(file.read_text())["info"]
    version = manifest["version"]
    current = version_tuple(version)
    tags = remote_tags(repo)
    head = git(repo, "rev-parse", "HEAD")
    app_dirty = dirty(repo)
    recorded_kit = git(repo, "log", "-1", "--format=%(trailers:key=Zonapp-Kit,valueonly)")
    rebuild = (rebuild or bool(recorded_kit)) and recorded_kit != kit_version
    latest = max(tags, default=current)
    if current < latest and tags.get(current) == head and not (app_dirty or rebuild):
        raise ValueError(f"{app} checkout is behind the newest release tag")
    if current < latest or (current in tags and (tags[current] != head or app_dirty or rebuild)):
        if latest in tags and tags[latest] != head:
            upstream = ".".join(map(str, latest))
            git(repo, "fetch", "--no-tags", "origin", f"refs/tags/v{upstream}")
            ancestry = subprocess.run(["git", "-C", repo, "merge-base", "--is-ancestor", "FETCH_HEAD", head],
                                      check=False)
            if ancestry.returncode:
                raise ValueError(f"integrate {app} v{upstream} before publishing a newer version")
        new_version = next_patch(max(current, latest))
        text = re.sub(r'("version"\s*:\s*)"' + re.escape(version) + '"',
                      lambda match: f'{match[1]}"{new_version}"', file.read_text(), count=1)
        document = json.loads(text)
        if document.get("info", document)["version"] != new_version:
            raise ValueError(f"could not update the app version in {file}")
        file.write_text(text)
        version = new_version
    commit(repo, f"Release {app} {version}", kit_version=kit_version, allow_empty=rebuild and not dirty(repo))
    return version, git(repo, "rev-parse", "HEAD")


def app_branch(repo):
    branch = git(repo, "symbolic-ref", "--quiet", "HEAD")
    upstream = git(repo, "for-each-ref", "--format=%(upstream:remotename) %(upstream:remoteref)", branch)
    if not upstream:
        return branch
    remote, ref = upstream.split()
    if remote != "origin" or not ref.startswith("refs/heads/"):
        raise ValueError(f"{repo}: the app branch must track a branch on origin")
    return ref


def push_app_revision(repo, revision, branch):
    print(f"Pushing {repo.name} {revision} to origin/{branch.removeprefix('refs/heads/')}", flush=True)
    subprocess.run(["git", "-C", repo, "push", "origin", f"{revision}:{branch}"], check=True)
    if git(repo, "ls-remote", "--refs", "origin", branch) != f"{revision}\t{branch}":
        raise ValueError(f"{repo}: published commit could not be verified on origin/{branch.removeprefix('refs/heads/')}")


def publish(workspace, app, revision, config, arch):
    lock = "configs/zonapps.lock.json"
    lock_has_edits = bool(dirty(ROOT, lock))
    with tempfile.TemporaryDirectory(prefix="update-zonapp-") as directory:
        selection = Path(directory) / "mini-app.json"
        selection.write_text(json.dumps({"kit_dir": "zonapp-kit", "apps": {
            app: {"path": f"zonapp-{app}", "ref": revision},
        }}))
        subprocess.run(["bash", ROOT / "scripts/prepare-zonapps.sh", "--mini-app-config", selection,
                        "--build-publish-config", config], check=True, env=dict(os.environ, ZON_WS=str(workspace)))
    if lock_has_edits:
        print(f"Review the existing changes to {lock} before committing the updated pin.", flush=True)
    else:
        commit(ROOT, f"Pin {app} after publication", lock)
    for entry in json.loads((ROOT / lock).read_text())["architectures"][arch]:
        if entry["id"] == app and entry["commit"] == revision:
            return entry["repository"]
    raise ValueError(f"{app}: published revision {revision} is missing from the {arch} release lock")


def refresh_appliance(app, version, arch, hermes, target, repository):
    refresh = shlex.join(["zonapp-refresh", "--app", app, "--version", version,
                          "--repository", repository, "--target", target])
    command = INSTALL_RUNNER + f'APPLIANCE_TARGET_ARCH={arch} "$directory/appliance-run" {refresh}\n'
    with (ROOT / "scripts/hermes/appliance-run").open("rb") as runner:
        subprocess.run(["ssh", "-T", "-o", "BatchMode=yes", hermes, command], stdin=runner, check=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", required=True, metavar="ID", help="Zonapp ID (checkout at ZON_WS/zonapp-ID)")
    parser.add_argument("--build-publish-config", type=Path, default=Path.home() / "ec2-build-publish.yaml")
    parser.add_argument("--hermes", default=os.environ.get("ZON_HERMES_HOST"), help="SSH destination for Hermes")
    parser.add_argument("--target", default=os.environ.get("APPLIANCE_TARGET_HOST"), help="appliance SSH destination as seen from Hermes")
    parser.add_argument("--refresh-kit", action="store_true",
                        help="refresh the local SDK and rebuild the app with it, leaving website edits for manual publication")
    parser.add_argument("--publish-only", action="store_true", help="publish without connecting to Hermes")
    args = parser.parse_args()
    if not 2 <= len(args.app) <= 40 or not APP_ID.fullmatch(args.app):
        parser.error("--app must be a valid Zonapp ID (2–40 lowercase letters, digits and hyphens, starting with a letter)")
    if not args.publish_only and not all(host and SSH_HOST.fullmatch(host) for host in (args.hermes, args.target)):
        parser.error("set --hermes and --target to SSH destinations, or use --publish-only")
    try:
        workspace = Path(os.environ.get("ZON_WS", Path.home() / "ws")).resolve(strict=True)
        config = args.build_publish_config.expanduser().resolve(strict=True)
        load_config = runpy.run_path(str(ROOT / ".agents/skills/release/scripts/config_query.py"))["load_config"]
        arch = load_config(config)["build_flow"]["target_arch"]
        if arch not in ("amd64", "arm64"):
            raise ValueError(f"unsupported architecture {arch!r}")
        if not any(os.environ.get(name, "").strip() for name in ("GITHUB_TOKEN", "GH_TOKEN")):
            raise ValueError("set GITHUB_TOKEN or GH_TOKEN with permission to publish app releases")
        repo = (workspace / f"zonapp-{args.app}").resolve(strict=True)
        fd = os.open(workspace, os.O_RDONLY)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            branch = app_branch(repo)
            kit_version, updated = refresh_kit(workspace, args.refresh_kit)
            version, revision = app_revision(repo, args.app, kit_version, updated or args.refresh_kit)
            print(f"Preparing {args.app} {version} ({revision}) for {arch}", flush=True)
            repository = publish(workspace, args.app, revision, config, arch)
            push_app_revision(repo, revision, branch)
            if not args.publish_only:
                refresh_appliance(args.app, version, arch, args.hermes, args.target, repository)
        finally:
            os.close(fd)
    except (KeyError, OSError, ValueError, subprocess.CalledProcessError, tarfile.TarError) as error:
        parser.exit(1, f"update-zonapp: {error}\n")


if __name__ == "__main__":
    main()
