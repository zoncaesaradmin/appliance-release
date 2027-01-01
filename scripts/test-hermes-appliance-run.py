import hashlib
import io
import json
import os
from pathlib import Path
import platform
import subprocess
import tarfile
import tempfile
import unittest


RUNNER = Path(__file__).resolve().parent / "hermes" / "appliance-run"
REPOSITORY = "registry.local/mini-app-water-can"
OLD_IMAGE = f"{REPOSITORY}@sha256:{'0' * 64}"
TARGET = "ubuntu@test-appliance"
BUILD_HOST = "builder@test-build-host"
REFRESH_SERVICES = "ui,channel-integration,offering-svc,provider-svc"

FAKE_COMMAND = """#!/usr/bin/env python3
import os
from pathlib import Path
import shutil
import sys

cmd = Path(sys.argv[0]).name
args = sys.argv[1:]
root = Path(os.environ["TEST_ROOT"])
app = os.environ["TEST_APP"]

def log(event):
    with (root / "events").open("a") as events:
        print(event, file=events)

if cmd == "flock":
    sys.exit(0)
if cmd == "curl":
    url = args[-1]
    repository = os.environ.get("TEST_REPOSITORY", f"zoncaesaradmin/zonapp-{app}")
    assert url.startswith(f"https://github.com/{repository}/releases/download/v0.1.7/{app}-amd64.")
    shutil.copyfile(root / url.rsplit("/", 1)[-1], args[args.index("--output") + 1])
    sys.exit(0)
if cmd == "ssh":
    assert args[-2] == "ubuntu@test-appliance", args
    log("ssh")
    os.execvp("bash", ["bash", "-c", args[-1]])
if cmd == "sudo":
    assert args[:3] == ["-n", "-p", ""], args
    os.execvp(args[3], args[3:])

image = os.environ["TEST_IMAGE"]
old_image = os.environ["TEST_OLD_IMAGE"]
if args[:4] == ["ctr", "-n", "k8s.io", "images"]:
    if args[4:] == ["import", "--digests", "-"]:
        assert sys.stdin.buffer.read() == (root / f"{app}-amd64.oci.tar").read_bytes()
        log("import")
    elif args[4:] == ["ls"]:
        print(f"registry.local/mini-app-{app}:bundled manifest {old_image.split('@')[1]}")
        print(f"docker.io/library/import-test manifest {image.split('@')[1]}")
    elif args[4:] == ["tag", "--force", "docker.io/library/import-test", image]:
        log("tag " + image)
    else:
        raise AssertionError(args)
    sys.exit(0)

namespace = os.environ.get("TEST_MINI_APPS_NAMESPACE", "ace-apps-mini")
deployment = os.environ.get("TEST_DEPLOYMENT", app)
assert args[:2] == ["kubectl", "-n"], args
action, *rest = args[3:]
assert args[2] == namespace, args
if action == "get" and rest[:1] == ["deployment"]:
    assert rest[1] == deployment, args
    current = (root / "current-image").read_text()
    if rest[-1].endswith(".spec.replicas}"):
        print(os.environ.get("TEST_REPLICAS", "1"), end="")
    elif rest[-1].endswith(".env[*].name}"):
        print("ZONAPP_DATABASE_DSN" if app == "bills" else "", end="")
    elif rest[-1].endswith(".persistentVolumeClaim.claimName}"):
        print("", end="")
    else:
        print(current if rest[-1].endswith(".image}") else "Never", end="")
elif action == "patch":
    assert rest[:2] == ["deployment", deployment], args
    assert '"imagePullPolicy":"Never"' in rest[-1], args
elif action == "set":
    assert rest[:2] == ["image", "deployment/" + deployment], args
    assert rest[2] in ("app=" + image, "app=" + old_image), args
    (root / "current-image").write_text(rest[2].removeprefix("app="))
    log("set " + rest[2])
elif action == "rollout":
    assert rest[:2] == ["status", "deployment/" + deployment], args
    current = (root / "current-image").read_text()
    log("rollout " + current)
    sys.exit(int(os.environ.get("TEST_FAIL_ROLLOUT") == current))
elif action in ("get", "describe", "logs"):
    pass
else:
    raise AssertionError(args)
"""

FAKE_IMAGE_COMMAND = """#!/usr/bin/env python3
import hashlib
import json
import os
from pathlib import Path
import sys

command = Path(sys.argv[0]).name
args = sys.argv[1:]
root = Path(os.environ["TEST_ROOT"])

def log(*event):
    with (root / "events").open("a") as events:
        print(json.dumps(event), file=events)

def image_digest(image):
    return "sha256:" + hashlib.sha256(image.encode()).hexdigest()

if command == "flock":
    sys.exit(0)
if command == "ssh":
    assert args[-2] in ("builder@test-build-host", "ubuntu@test-appliance"), args
    os.execvp("bash", ["bash", "-c", args[-1]])
if command == "sudo":
    assert args[:3] == ["-n", "-p", ""], args
    os.execvp(args[3], args[3:])
if command == "refresh-test-build":
    log("build", str(Path.cwd()), *args)
    sys.exit(0)
if command == "skopeo":
    src, dest = args[-2:]
    image = src.removeprefix("containers-storage:")
    path, tag = dest.removeprefix("oci-archive:").split(":", 1)
    assert tag == image, args
    Path(path).write_text(image)
    Path(args[args.index("--digestfile") + 1]).write_text(image_digest(image))
    log("archive", image)
    sys.exit(0)
if command == "buildah":
    if args[0] == "push":
        image, dest = args[-2:]
        assert dest.startswith("docker://"), args
        Path(args[args.index("--digestfile") + 1]).write_text(image_digest(image))
        log("push", image, dest.removeprefix("docker://"))
    else:
        assert args[0] in ("tag", "rmi"), args
    sys.exit(0)
if args[:4] == ["ctr", "-n", "k8s.io", "images"]:
    if args[4:] == ["import", "--digests", "-"]:
        image = sys.stdin.read()
        (root / "imported").write_text(image)
        log("import", image)
    else:
        image = (root / "imported").read_text()
        ref = f"{image.split(':', 1)[0]}@{image_digest(image)}"
        assert args[4:] == ["tag", "--force", image, ref], args
        log("digest", ref)
    sys.exit(0)

assert args[:3] == ["kubectl", "-n", "ace-apps"], args
action, *rest = args[3:]
deployment = rest[1].removeprefix("deployment/")
state = root / f"deployed-{deployment}"
if action == "get" and rest[0] == "deployment":
    value = state.read_text() if state.exists() else "localhost/previous:bundled"
    print(value if rest[-1].endswith(".image}") else "Never", end="")
elif action == "get" and rest[0] == "pods":
    pass
elif action == "patch":
    log("policy", deployment, json.loads(rest[-1])["spec"]["template"]["spec"]["containers"][0]["imagePullPolicy"])
elif action == "set":
    container, image = rest[2].split("=", 1)
    state.write_text(image)
    log("deploy", deployment, container, image)
elif action == "rollout":
    log("ready", deployment, state.read_text())
else:
    raise AssertionError(args)
"""


def make_package(root, app):
    repository = f"registry.local/mini-app-{app}"
    archive_path = root / f"{app}-amd64.oci.tar"
    with tarfile.open(archive_path, "w") as archive:
        def put(path, document):
            data = json.dumps(document).encode()
            digest = hashlib.sha256(data).hexdigest()
            entry = tarfile.TarInfo(path or f"blobs/sha256/{digest}")
            entry.size = len(data)
            archive.addfile(entry, io.BytesIO(data))
            return f"sha256:{digest}"

        config = put(None, {"os": "linux", "architecture": "amd64"})
        digest = put(None, {"config": {"digest": config}})
        put("index.json", {"manifests": [{
            "mediaType": "application/vnd.oci.image.manifest.v1+json",
            "digest": digest,
            "annotations": {"org.opencontainers.image.ref.name": f"{repository}:bundled"},
        }]})
    image = f"{repository}@{digest}"
    (root / f"{app}-amd64.release.json").write_text(json.dumps({
        "id": app, "version": "0.1.7", "architecture": "amd64",
        "storage": "postgres" if app == "bills" else "stateless", "replicaSafe": True,
        "imageReference": image, "archiveSha256": hashlib.sha256(archive_path.read_bytes()).hexdigest(),
    }))
    return image


class ZonappRefreshTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.image = make_package(self.root, "water-can")
        (self.root / "current-image").write_text(OLD_IMAGE)
        commands = self.root / "bin"
        commands.mkdir()
        fake = commands / "fake"
        fake.write_text(FAKE_COMMAND)
        fake.chmod(0o755)
        for name in ("curl", "flock", "ssh", "sudo", "k3s"):
            (commands / name).symlink_to(fake)
        self.env = dict(os.environ, PATH=f"{commands}:{os.environ['PATH']}", TEST_ROOT=str(self.root),
                        TEST_APP="water-can", TEST_IMAGE=self.image, TEST_OLD_IMAGE=OLD_IMAGE, APPLIANCE_TARGET_ARCH="amd64",
                        APPLIANCE_AUTOMATION_STATE_DIR=str(self.root / "state"))

    def run_refresh(self, *options):
        return subprocess.run(["bash", RUNNER, "zonapp-refresh", "--app", self.env["TEST_APP"], "--version", "0.1.7",
                               "--target", TARGET, *options], env=self.env, capture_output=True, text=True, timeout=15)

    def test_imports_and_refreshes_the_existing_deployment_by_digest(self):
        for app in ("water-can", "bills", "inventory-tools"):
            with self.subTest(app=app):
                image = make_package(self.root, app)
                old_image = f"registry.local/mini-app-{app}@sha256:{'0' * 64}"
                self.env.update(TEST_APP=app, TEST_IMAGE=image, TEST_OLD_IMAGE=old_image)
                (self.root / "current-image").write_text(old_image)
                events = self.root / "events"
                events.unlink(missing_ok=True)
                options = []
                if app == "inventory-tools":
                    repository = "example-org/inventory"
                    self.env["TEST_REPOSITORY"] = repository
                    options = ["--repository", repository]
                result = self.run_refresh(*options)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertEqual([event for event in events.read_text().splitlines() if event != "ssh"],
                                 ["import", f"tag {image}", f"set app={image}", f"rollout {image}"])

    def test_restores_previous_image_when_rollout_fails(self):
        self.env["TEST_FAIL_ROLLOUT"] = self.image
        result = self.run_refresh()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("restoring previous image", result.stdout + result.stderr)
        self.assertEqual((self.root / "current-image").read_text(), OLD_IMAGE)
        self.assertIn(f"rollout {OLD_IMAGE}", (self.root / "events").read_text())

    def test_replicated_zonapps_require_the_signed_release(self):
        self.env["TEST_REPLICAS"] = "2"
        result = self.run_refresh()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Use the signed release loop", result.stdout + result.stderr)
        self.assertEqual((self.root / "current-image").read_text(), OLD_IMAGE)

    def test_rejects_a_mismatched_archive_before_connecting(self):
        (self.root / "water-can-amd64.oci.tar").write_bytes(b"changed archive")
        result = self.run_refresh()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("OCI archive checksum differs", result.stdout + result.stderr)
        self.assertFalse((self.root / "events").exists())

    def test_dry_run_works_without_connecting_or_downloading(self):
        (self.root / "water-can-amd64.release.json").unlink()
        result = self.run_refresh("--dry-run")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("version=0.1.7", result.stdout)
        self.assertFalse((self.root / "events").exists())
        self.assertFalse((self.root / "state").exists())

    def test_rejects_invalid_app_ids_and_repositories(self):
        for options in (("--app", "../bills"), ("--app", "Bad-App"),
                        ("--app", "a" * 41), ("--repository", "../another"),
                        ("--repository", "https://example.org/repo")):
            with self.subTest(options=options):
                result = self.run_refresh(*options, "--dry-run")
                self.assertNotEqual(result.returncode, 0)
                self.assertFalse((self.root / "state").exists())

    def test_provider_service_is_accepted_in_an_archive_refresh_batch(self):
        password = self.root / "target.sudo"
        password.write_text("fixture\n")
        password.chmod(0o600)
        services = REFRESH_SERVICES
        result = subprocess.run(["bash", RUNNER, "image-refresh", "--service", services,
                                 "--source-ref", "main", "--transport", "archive", "--target", TARGET, "--dry-run"],
                                env={**self.env, "APPLIANCE_SUDO_PASSWORD_FILE": str(password),
                                     "APPLIANCE_BUILD_REPO": "/home/zonsys/appliance-build/repos/appliance-code",
                                     "APPLIANCE_UI_BUILD_REPO": ""},
                                capture_output=True, text=True, timeout=15)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn(f"services={services} source=main transport=archive", result.stdout)
        self.assertIn("repo=/home/zonsys/appliance-build/repos/appliance-ui ref=main", result.stdout)
        self.assertIn("service=provider-svc dry-run only", result.stdout)
        self.assertFalse((self.root / "events").exists())


class CodeImageRefreshTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        commands = self.root / "bin"
        commands.mkdir()
        fake = commands / "fake"
        fake.write_text(FAKE_IMAGE_COMMAND)
        fake.chmod(0o755)
        for name in ("flock", "ssh", "sudo", "k3s", "refresh-test-build", "skopeo", "buildah"):
            (commands / name).symlink_to(fake)
        password = self.root / "target.sudo"
        password.write_text("fixture\n")
        password.chmod(0o600)

        repositories = self.root / "build repos"
        self.backend = repositories / "appliance-code"
        self.ui = repositories / "appliance-ui"
        self.backend_commit = self.make_checkout(self.backend, {
            f"services/{service}/Makefile": "image-local:\n"
            f"\trefresh-test-build {service} '$(SERVICE_IMAGE_NAME):$(SERVICE_IMAGE_TAG)' '$(TARGET_ARCH)' '$(COMMIT)'\n"
            for service in ("channel-integration", "offering-svc", "provider-svc")
        })
        self.ui_commit = self.make_checkout(self.ui, {
            "Makefile": "image:\n"
            "\trefresh-test-build ui '$(UI_IMAGE)' '$(TARGET_ARCH)' '$(COMMIT)' '$(CONTAINER_RUNTIME)' '$(BUILDPLATFORM)'\n",
        })
        self.env = dict(os.environ, PATH=f"{commands}:{os.environ['PATH']}", TEST_ROOT=str(self.root),
                        APPLIANCE_BUILD_REPO=str(self.backend), APPLIANCE_BUILD_HOST=BUILD_HOST,
                        APPLIANCE_REGISTRY_HOST="test-registry", APPLIANCE_TARGET_ARCH="amd64",
                        APPLIANCE_SUDO_PASSWORD_FILE=str(password), APPLIANCE_AUTOMATION_STATE_DIR=str(self.root / "state"))
        self.env.pop("APPLIANCE_UI_BUILD_REPO", None)

    def git(self, repo, *args):
        return subprocess.check_output(["git", "-C", repo, "-c", "user.name=Fixture", "-c", "user.email=test@example.invalid",
                                        "-c", "commit.gpgSign=false", *args], text=True).strip()

    def make_checkout(self, repo, files):
        repo.mkdir(parents=True)
        self.git(repo, "init", "-q", "-b", "main")
        for name, body in files.items():
            path = repo / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(body)
        self.git(repo, "add", ".")
        self.git(repo, "commit", "-qm", "Fixture source")
        self.git(repo, "remote", "add", "origin", ".")
        return self.git(repo, "rev-parse", "HEAD")

    def run_refresh(self, services, *options):
        return subprocess.run(["bash", RUNNER, "image-refresh", "--service", services,
                               "--source-ref", "main", "--target", TARGET, *options],
                              env=self.env, capture_output=True, text=True, timeout=30)

    def events(self):
        return [json.loads(line) for line in (self.root / "events").read_text().splitlines()]

    def test_archive_batch_builds_each_repo_and_rolls_out_imported_digests(self):
        result = self.run_refresh(REFRESH_SERVICES, "--transport", "archive")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        expected = []
        machine = platform.machine()
        build_arch = {"x86_64": "amd64", "aarch64": "arm64"}.get(machine, machine)
        for service in REFRESH_SERVICES.split(","):
            ui = service == "ui"
            commit = self.ui_commit if ui else self.backend_commit
            name = "appliance-ui" if ui else f"appliance-{service}"
            deployment = "ui-server" if ui else service
            container = "appliance-ui" if ui else service
            image_name = f"localhost/{name}"
            image = f"{image_name}:image-refresh-{service}-{commit[:12]}"
            digest = f"{image_name}@sha256:{hashlib.sha256(image.encode()).hexdigest()}"
            expected += [
                ["build", str(self.ui if ui else self.backend / "services" / service), service, image, "amd64",
                 commit if ui else commit[:12], *(["buildah", f"linux/{build_arch}"] if ui else [])],
                ["archive", image], ["import", image], ["digest", digest],
                ["policy", deployment, "Never"], ["deploy", deployment, container, digest], ["ready", deployment, digest]
            ]
        self.assertEqual(self.events(), expected)

    def test_ui_can_use_a_separate_ref_and_checkout_with_registry_transport(self):
        relocated_ui = self.root / "reviewed UI"
        self.ui.rename(relocated_ui)
        self.env["APPLIANCE_UI_BUILD_REPO"] = str(relocated_ui)
        self.git(relocated_ui, "switch", "-q", "-c", "reviewed")
        self.git(relocated_ui, "commit", "--allow-empty", "-qm", "Reviewed UI")
        review = self.git(relocated_ui, "rev-parse", "HEAD")
        result = self.run_refresh("ui,provider-svc", "--ui-source-ref", "reviewed")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        builds = [event for event in self.events() if event[0] == "build"]
        self.assertEqual([(event[1], event[2], event[5]) for event in builds],
                         [(str(relocated_ui), "ui", review), (str(self.backend / "services/provider-svc"), "provider-svc", self.backend_commit[:12])])
        self.assertTrue(any(event[0] == "push" and event[2].startswith("test-registry/appliance-images/appliance-ui:")
                            for event in self.events()))
        self.assertEqual([event[2] for event in self.events() if event[0] == "policy"], ["IfNotPresent", "IfNotPresent"])

    def test_ui_ref_without_standalone_sources_stops_the_ordered_batch(self):
        self.git(self.ui, "rm", "Makefile")
        self.git(self.ui, "commit", "-qm", "Ref without UI sources")
        result = self.run_refresh(REFRESH_SERVICES, "--transport", "archive")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("appliance-ui ref main has no root Makefile", result.stdout + result.stderr)
        self.assertFalse((self.root / "events").exists())


if __name__ == "__main__":
    unittest.main()
