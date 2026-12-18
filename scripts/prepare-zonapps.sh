#!/usr/bin/env bash
# Prepare reviewed app artifacts and update the local appliance release lock.
set -euo pipefail

RELEASE_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
mini_app_config=""
build_publish_config=""
while (($#)); do
  case "$1" in
    --mini-app-config|--build-publish-config)
      (($# >= 2)) && [[ -n "$2" && "$2" != --* ]] || { echo "$1 requires a path" >&2; exit 2; }
      if [[ "$1" == --mini-app-config ]]; then mini_app_config="$2"; else build_publish_config="$2"; fi
      shift 2
      ;;
    --help|-h)
      cat <<'HELP'
usage: prepare-zonapps.sh --mini-app-config PATH --build-publish-config PATH

Prepare the configured apps and update configs/zonapps.lock.json. A path selects
the newest published release for the architecture, or publishes committed HEAD
when it has a newer app version. Set path and ref to select a specific commit.
Offline mode also mirrors the selected pins to the configured LAN Artifact
Server. GITHUB_TOKEN (or GH_TOKEN) must have permission to publish app releases.

Run the appliance release separately to commit the lock and deploy the bundle.
HELP
      exit 0
      ;;
    *)
      echo "prepare-zonapps: unknown argument $1 (see --help)" >&2
      exit 2
      ;;
  esac
done
[[ -n "$mini_app_config" && -n "$build_publish_config" ]] || {
  echo "prepare-zonapps: --mini-app-config and --build-publish-config are required" >&2
  exit 2
}

python3 - "$RELEASE_ROOT" "$mini_app_config" "$build_publish_config" <<'PYTHON'
import fcntl
import json
import os
from pathlib import Path
import re
import runpy
import subprocess
import sys
import tempfile
from urllib.error import HTTPError
from urllib.request import Request, urlopen

ROOT, mini_config, build_config = map(lambda arg: Path(arg).expanduser().resolve(), sys.argv[1:])
load_config = runpy.run_path(str(ROOT / ".agents/skills/release/scripts/config_query.py"))["load_config"]
staging = runpy.run_path(str(ROOT / "scripts/stage-zonapps.py"))
LOCK = staging["LOCK"]
EXTENSIONS = staging["RELEASE_FILES"]
APP_ID = re.compile(r"[a-z][a-z0-9]*(?:-[a-z0-9]+)*")
VERSION = re.compile(r"(?:0|[1-9][0-9]*)(?:\.(?:0|[1-9][0-9]*)){2}")
ORIGIN = re.compile(
    r"(?:https://github\.com/|git@github\.com:|ssh://git@github\.com/)"
    r"([A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9][A-Za-z0-9_.-]*)"
)


def git(repo, *args):
    return subprocess.check_output(["git", "-C", str(repo), *args], text=True).strip()


def api(path, *, method="GET", data=None, filename=None, missing_ok=False):
    url = f"https://api.github.com/{path}"
    headers = {"Accept": "application/vnd.github+json", "X-GitHub-Api-Version": "2022-11-28",
               "User-Agent": "appliance-prepare-zonapps"}
    if filename:
        url = f"https://uploads.github.com/{path}?name={filename.name}"
        headers.update({"Content-Type": "application/octet-stream", "Content-Length": str(filename.stat().st_size)})
    elif data is not None:
        headers["Content-Type"] = "application/json"
        data = json.dumps(data).encode()

    def request(body):
        req = Request(url, data=body, headers=headers, method=method)
        req.add_unredirected_header("Authorization", f"Bearer {token}")
        try:
            with urlopen(req, timeout=120) as response:
                return json.load(response)
        except HTTPError as error:
            if missing_ok and error.code == 404:
                return None
            raise ValueError(f"GitHub {method} {path} returned HTTP {error.code}") from error

    if filename:
        with filename.open("rb") as stream:
            return request(stream)
    return request(data)


def repository_name(url):
    match = ORIGIN.fullmatch(url.removesuffix(".git"))
    if not match:
        raise ValueError("Zonapp origin must be a GitHub repository URL")
    return match[1]


def app_source(app_id, repo, locked, ref=None):
    if Path(git(repo, "rev-parse", "--show-toplevel")).resolve() != repo:
        raise ValueError(f"{repo}: expected the root of a Zonapp checkout")
    repository = repository_name(git(repo, "remote", "get-url", "origin"))
    if repository.lower() != repository_name(git(repo, "remote", "get-url", "--push", "origin")).lower():
        raise ValueError(f"{repo}: fetch and push origins must identify the same GitHub repo")
    if any(row["id"] == app_id and row["repository"].lower() != repository.lower() for row in locked):
        raise ValueError(f"{app_id}: app origin does not match the released repository")
    revision = ref if ref is not None else "HEAD"
    try:
        commit = git(repo, "rev-parse", "--quiet", "--verify", "--end-of-options", f"{revision}^{{commit}}")
    except subprocess.CalledProcessError as error:
        raise ValueError(f"{repo}: {revision!r} does not resolve to a local Git commit") from error
    manifest = json.loads(git(repo, "show", f"{commit}:app.json"))
    if manifest["id"] != app_id or not VERSION.fullmatch(manifest["version"]):
        raise ValueError(f"{repo}: expected app ID {app_id} and a semantic version in app.json")
    return {"id": app_id, "repository": repository, "version": manifest["version"], "commit": commit}


def tag_commit(repo, tag_ref):
    output = git(repo, "ls-remote", "--tags", "origin", tag_ref, tag_ref + "^{}")
    refs = {ref: sha for sha, ref in (line.split() for line in output.splitlines())}
    return refs.get(tag_ref + "^{}") or refs.get(tag_ref)


def github_releases(endpoint):
    for page in range(1, 1_001):
        entries = api(f"{endpoint}/releases?per_page=100&page={page}")
        yield from entries
        if len(entries) < 100:
            return
    raise ValueError(f"could not enumerate GitHub releases for {endpoint}")


def find_release(endpoint, tag):
    release = api(f"{endpoint}/releases/tags/{tag}", missing_ok=True)
    if release is not None:
        return release
    # Drafts may be absent from the tag lookup. Find them on interrupted runs.
    return next((entry for entry in github_releases(endpoint) if entry["tag_name"] == tag), None)


def version_key(version):
    return tuple(map(int, version.split(".")))


def latest_published_release(endpoint, app_id, arch):
    required = {staging["asset_name"]({"id": app_id}, arch, ext) for ext in EXTENSIONS}
    candidates = []
    for release in github_releases(endpoint):
        tag = release["tag_name"]
        if (release["draft"] or release["prerelease"] or not tag.startswith("v")
                or not VERSION.fullmatch(tag[1:])):
            continue
        if required <= {asset["name"] for asset in release["assets"]}:
            candidates.append((tag[1:], release))
    return max(candidates, key=lambda candidate: version_key(candidate[0]), default=(None, None))


def build_package(app_id, repo, commit, arch, kit, work):
    print(f"Building {app_id} {arch} from {commit}", flush=True)
    checkout = work / app_id
    checkout.mkdir()
    with (work / f"{app_id}.source.tar").open("wb") as archive:
        subprocess.run(["git", "-C", str(repo), "archive", commit], stdout=archive, check=True)
    subprocess.run(["tar", "-xf", str(work / f"{app_id}.source.tar"), "-C", str(checkout)], check=True)
    manifest, contract = checkout / "app.json", checkout / "openapi.json"
    subprocess.run(["node", str(kit), "validate", str(manifest), str(contract)], check=True)
    subprocess.run(["make", "package", f"KIT={kit.parent}", f"TARGET_ARCH={arch}"], cwd=checkout, check=True)
    submission = checkout / "release" / arch
    verified = checkout / "verified.release.json"
    subprocess.run(["node", str(kit), "package", str(manifest),
                    str(submission / f"{app_id}.oci.tar"), arch, str(verified)], check=True)
    if (json.loads(verified.read_text()) != json.loads((submission / f"{app_id}.release.json").read_text())
            or contract.read_bytes() != (submission / f"{app_id}.openapi.json").read_bytes()):
        raise ValueError(f"{app_id}: packaged descriptor or OpenAPI differs from the validated app")
    files = {}
    for ext in EXTENSIONS:
        path = work / f"{app_id}-{arch}.{ext}"
        (submission / f"{app_id}.{ext}").rename(path)
        files[ext] = path
    return files


def asset_digests(entry, arch, release):
    names = {staging["asset_name"](entry, arch, ext): ext for ext in EXTENSIONS}
    digests = {}
    for asset in release["assets"] if release else []:
        if asset["name"] in names:
            digest = asset.get("digest") or ""
            if not re.fullmatch(r"sha256:[0-9a-f]{64}", digest):
                raise ValueError(f"GitHub release asset has no valid SHA-256: {asset['name']}")
            digests[names[asset["name"]]] = digest.removeprefix("sha256:")
    return digests


def plan_app(app_id, repo, arch, kit, work, current, locked, ref=None):
    entry = app_source(app_id, repo, locked, ref)
    endpoint = "repos/" + entry["repository"]
    version, release = latest_published_release(endpoint, app_id, arch) if ref is None else (None, None)
    use_published = version is not None and version_key(version) >= version_key(entry["version"])
    selected_version = version if use_published else entry["version"]
    if ref is None and current and version_key(selected_version) < version_key(current["version"]):
        raise ValueError(f"{app_id}: automatic selection v{selected_version} would downgrade the "
                         f"{arch} lock from v{current['version']}; restore the locked release or prepare a newer version")

    tag = "v" + selected_version
    remote = tag_commit(repo, "refs/tags/" + tag)
    if not use_published:
        if remote is not None and remote != entry["commit"]:
            raise ValueError(f"{app_id} {tag} points to another commit; bump app.json and OpenAPI versions")
        release = find_release(endpoint, tag)
    if release and not remote:
        raise ValueError(f"{app_id} {tag}: a GitHub release exists without a matching source tag")
    if use_published:
        if entry["commit"] != remote:
            print(f"{app_id}: using published {tag} for {arch}; checkout HEAD v{entry['version']} "
                  "is outside this release. Bump app.json and OpenAPI versions to publish local changes.", flush=True)
        entry.update(version=selected_version, commit=remote)
    published = asset_digests(entry, arch, release)
    files = {}
    if set(published) == set(EXTENSIONS):
        entry["sha256"] = published
    else:
        if ref is None and git(repo, "status", "--porcelain", "--untracked-files=normal"):
            raise ValueError(f"{repo}: commit app changes and use a clean checkout to publish {tag}")
        files = build_package(app_id, repo, entry["commit"], arch, kit, work)
        checksums = {ext: staging["file_sha256"](file) for ext, file in files.items()}
        if any(checksums[ext] != digest for ext, digest in published.items()):
            raise ValueError(f"{app_id} {tag}: existing release assets differ; use a new app version")
        entry["sha256"] = checksums
    if current and current["version"] == entry["version"] and current != entry:
        raise ValueError(f"{app_id} {tag}: the current lock pins different bytes or source for that version")
    return entry, repo, release, files


def publish(plan, arch):
    entry, repo, release, files = plan
    tag = "v" + entry["version"]
    ref = "refs/tags/" + tag
    remote = tag_commit(repo, ref)
    if remote is None and release is None:
        subprocess.run(["git", "-C", str(repo), "push", "origin", f"{entry['commit']}:{ref}"], check=True)
        remote = tag_commit(repo, ref)
    if remote != entry["commit"]:
        raise ValueError(f"{entry['id']} {tag}: source tag does not match the packaged commit")
    endpoint = "repos/" + entry["repository"]
    if not release:
        release = api(endpoint + "/releases", method="POST",
                      data={"tag_name": tag, "name": tag, "draft": True, "make_latest": "false"})
    existing = asset_digests(entry, arch, release)
    if any(entry["sha256"][ext] != digest for ext, digest in existing.items()):
        raise ValueError(f"{entry['id']} {tag}: GitHub assets changed before publication")
    for ext in EXTENSIONS:
        if ext in existing:
            continue
        asset = api(f"{endpoint}/releases/{release['id']}/assets", method="POST", filename=files[ext])
        if asset.get("digest") != "sha256:" + entry["sha256"][ext]:
            raise ValueError(f"GitHub did not verify the uploaded checksum for {files[ext].name}")
    action = "Published" if files or release["draft"] else "Reused"
    if release["draft"]:
        api(f"{endpoint}/releases/{release['id']}", method="PATCH",
            data={"draft": False, "make_latest": "false"})
    print(f"{action} {entry['repository']} {tag} for {arch}", flush=True)


def configure_mirror(source):
    env = {}
    for key, target in (("registry_env", "DEV_REGISTRY"), ("token_env", "DEV_REGISTRY_TOKEN"),
                        ("tls_verify_env", "DEV_REGISTRY_TLS_VERIFY")):
        name = source[key]
        if not os.environ.get(name):
            raise ValueError(f"missing offline registry environment variable {name}")
        env[target] = os.environ[name]
    os.environ.update(env)
    staging["lan_base"]()


def app_checkout(app_id, source):
    if isinstance(source, str) and source.strip():
        path, ref = source, None
    elif (isinstance(source, dict) and set(source) == {"path", "ref"}
          and all(isinstance(value, str) and value.strip() for value in source.values())):
        path, ref = source["path"], source["ref"]
    else:
        raise ValueError(f"apps.{app_id} must specify a checkout path or a mapping with path and ref")
    return (mini_config.parent / Path(path).expanduser()).resolve(strict=True), ref


def prepare():
    config = load_config(mini_config)
    if set(config) != {"kit_dir", "apps"}:
        raise ValueError("mini-app YAML must specify kit_dir and apps")
    apps = config["apps"]
    if not isinstance(apps, dict) or not apps or any(not 2 <= len(name) <= 40 or not APP_ID.fullmatch(name) for name in apps):
        raise ValueError("apps must map Zonapp IDs to local Git checkouts")
    checkouts = {name: app_checkout(name, source) for name, source in apps.items()}
    kit = (mini_config.parent / Path(config["kit_dir"]).expanduser() / "kit.mjs").resolve(strict=True)
    flow = load_config(build_config)["build_flow"]
    arch = flow["target_arch"]
    mode = flow["mode"].strip().lower()
    if arch not in staging["ARCHITECTURES"] or mode not in {"online", "offline"}:
        raise ValueError("build_flow requires a supported target_arch and an online or offline mode")
    if not token:
        raise ValueError("set GITHUB_TOKEN or GH_TOKEN with permission to publish app releases")
    if mode == "offline":
        configure_mirror(flow["offline_image_pull"])

    with tempfile.TemporaryDirectory(prefix="prepare-zonapps-") as directory:
        work = Path(directory)
        original = LOCK.read_bytes()
        lock = json.loads(original)
        current = {row["id"]: row for row in staging["load_selection"](LOCK, arch)}
        locked = [row for rows in lock["architectures"].values() for row in rows]
        plans = [plan_app(name, repo, arch, kit, work, current.get(name), locked, ref)
                 for name, (repo, ref) in checkouts.items()]
        updates = {entry["id"]: entry for entry, _, _, _ in plans}
        current.update(updates)
        lock["architectures"][arch] = list(current.values())
        candidate = work / "candidate.lock.json"
        candidate.write_text(json.dumps(lock, indent=2) + "\n")
        staging["load_selection"](candidate, arch)
        for plan in plans:
            publish(plan, arch)
        if mode == "offline":
            staging["mirror"](list(updates.values()), arch)
        else:
            staging["stage"](list(updates.values()), arch, work / "verified", lan=False)

        # Serialize writers without leaving a lock file in the release checkout.
        fd = os.open(LOCK.parent, os.O_RDONLY)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX)
            if LOCK.read_bytes() != original:
                raise ValueError("the release lock changed during preparation; rerun with the current lock")
            if lock != json.loads(original):
                with tempfile.NamedTemporaryFile(dir=LOCK.parent, prefix=".zonapps-", delete=False) as output:
                    output.write(candidate.read_bytes())
                replacement = Path(output.name)
                try:
                    replacement.chmod(LOCK.stat().st_mode & 0o777)
                    os.replace(replacement, LOCK)
                finally:
                    replacement.unlink(missing_ok=True)
        finally:
            os.close(fd)
    print(f"Prepared {arch} apps in {LOCK}. Run the regular appliance release next.", flush=True)


if __name__ == "__main__":
    token = (os.environ.get("GITHUB_TOKEN") or os.environ.get("GH_TOKEN") or "").strip()
    try:
        prepare()
    except (KeyError, TypeError, ValueError, OSError, subprocess.CalledProcessError) as error:
        sys.exit(f"prepare-zonapps: {error}")
PYTHON
