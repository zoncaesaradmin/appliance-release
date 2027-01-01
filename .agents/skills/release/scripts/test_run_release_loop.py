#!/usr/bin/env python3
"""Smoke-test the release loop with local fake commit/release/repair commands."""

import os
import shutil
import stat
import subprocess
import tempfile
from pathlib import Path


SCRIPT = Path(__file__).with_name("run-release-loop.sh")
RUNNER = SCRIPT.with_name("run-release-from-devhost.sh")


def write_executable(path: Path, text: str) -> None:
    path.write_text(text, encoding="utf-8")
    path.chmod(path.stat().st_mode | stat.S_IXUSR)


def run_case(failure_stage="dependency", verify_local=False, target_arch="amd64", preserve=False) -> None:
    with tempfile.TemporaryDirectory(prefix="release-loop-test-") as raw:
        root = Path(raw)
        repos = root / "ws"
        repos.mkdir()
        for name in ("appliance-release", "appliance-ctl", "appliance-code", "appliance-ui"):
            (repos / name).mkdir()
        (repos / "appliance-code/Makefile").write_text('verify-api:\n\t@echo fixture-suite >> "$$SUITE_CALLS"\n')

        copied_script_dir = repos / "appliance-release" / ".agents/skills/release/scripts"
        copied_script_dir.mkdir(parents=True)
        shutil.copy2(SCRIPT, copied_script_dir / SCRIPT.name)
        shutil.copy2(SCRIPT.with_name("common.sh"), copied_script_dir / "common.sh")
        library = repos / "appliance-release/scripts/lib"
        library.mkdir(parents=True)
        shutil.copy2(SCRIPT.parents[4] / "scripts/lib/zon-workspace.sh", library)
        shutil.copy2(SCRIPT.with_name("config_query.py"), copied_script_dir / "config_query.py")
        shutil.copy2(SCRIPT.with_name("repair-release-failure.sh"), copied_script_dir / "repair-release-failure.sh")

        state = root / "state"
        state.mkdir()
        fake_bin = root / "bin"
        fake_bin.mkdir()
        commit_log = state / "commit.log"
        release_count = state / "release.count"
        runner_args = state / "runner.args"
        seeded = state / "seeded"

        commit = state / "commit.sh"
        write_executable(
            commit,
            "#!/usr/bin/env bash\n"
            "set -eu\n"
            "printf '%s\\n' \"$*\" >> \"$COMMIT_LOG\"\n",
        )
        runner = copied_script_dir / "run-release-from-devhost.sh"
        write_executable(
            runner,
            "#!/usr/bin/env bash\n"
            "set -eu\n"
            'TARGET_ARCH="$FIXTURE_TARGET_ARCH" bash "$(dirname "$0")/commit-release-repositories.sh" "$ZON_WS" main "Automated release" true\n'
            "n=0; [[ -f \"$RELEASE_COUNT\" ]] && n=$(cat \"$RELEASE_COUNT\")\n"
            "n=$((n + 1)); printf '%s' \"$n\" > \"$RELEASE_COUNT\"\n"
            "printf '%s\\n' \"$*\" >> \"$RUNNER_ARGS\"\n"
            "if [[ ! -f \"$SEEDED\" ]]; then echo 'build-full-bundle: OFFLINE_BUILD=1 and LAN build-cache miss for postgis' >&2; exit 7; fi\n"
            "echo release-success\n",
        )
        if failure_stage != "dependency":
            write_executable(runner, '''#!/usr/bin/env bash
set -eu
if [[ -z "${RELEASE_REUSE_BUILD_RUN_DIR:-}" ]]; then
    TARGET_ARCH="$FIXTURE_TARGET_ARCH" bash "$(dirname "$0")/commit-release-repositories.sh" "$ZON_WS" main "Automated release" true
fi
n=0; [[ -f "$RELEASE_COUNT" ]] && n=$(cat "$RELEASE_COUNT")
n=$((n + 1)); printf '%s' "$n" > "$RELEASE_COUNT"
printf '%s\\n' "$*" >> "$RUNNER_ARGS"
printf '%s\\n' "${RELEASE_REUSE_BUILD_RUN_DIR:-}" >> "$REUSE_DIRS"
mkdir -p "$RELEASE_RUN_DIR/metadata" "$RELEASE_RUN_DIR/artifacts/export"
printf '{}\\n' > "$RELEASE_RUN_DIR/metadata/build-publish.json"
echo "run-dir=$RELEASE_RUN_DIR"
echo '── install'
if [[ "$FAILURE_STAGE" != install ]]; then echo "── $FAILURE_STAGE"; fi
if [[ "$n" == 1 || "$FAILURE_STAGE" != install ]]; then exit 7; fi
echo release-success
''')
        ssh = fake_bin / "ssh"
        write_executable(
            ssh,
            "#!/usr/bin/env bash\n"
            "set -eu\n"
            "cmd=\"${!#}\"\n"
            "if [[ \"$cmd\" == *seed-build-deps* ]]; then\n"
            "  [[ \"$cmd\" == *\"RELEASE_WORK_ROOT='$FIXTURE_BUILD_ROOT'\"* && \"$cmd\" != *ZON_WS=* ]] || exit 2\n"
            "  touch \"$SEEDED\"; exit 0\n"
            "fi\n"
            "echo \"unexpected fake ssh command: $cmd\" >&2; exit 1\n",
        )

        (root / "devhost.yaml").write_text(
            "build_host:\n  alias: fake-build\n"
            "target_host:\n  alias: fake-target\n",
            encoding="utf-8",
        )
        (root / "build.yaml").write_text(
            "release_workspace:\n"
            f"  remote_build_root: {root / 'remote-build'}\n"
            "build_flow:\n"
            "  mode: offline\n"
            f"  target_arch: {target_arch}\n"
            "bundle_store:\n"
            "  mode: static_http\n"
            "  base_url: http://127.0.0.1:8080\n"
            f"  publish_directory: {root / 'publish'}\n",
            encoding="utf-8",
        )
        (root / "install.yaml").write_text("install: {}\n", encoding="utf-8")
        (root / "remote-build" / "release").mkdir(parents=True)
        home = root / "home"
        commit = copied_script_dir / "commit-release-repositories.sh"
        write_executable(
            commit,
            "#!/usr/bin/env bash\n"
            "set -eu\n"
            "printf '%s %s\\n' \"$TARGET_ARCH\" \"$*\" >> \"$COMMIT_LOG\"\n",
        )
        env = os.environ | {
            "COMMIT_LOG": str(commit_log),
            "RELEASE_COUNT": str(release_count),
            "RUNNER_ARGS": str(runner_args),
            "SEEDED": str(seeded),
            "APPLIANCE_BUILD_SUDO_PASSWORD": "test-password",
            "HOME": str(home),
            "ZON_WS": str(repos),
            "FIXTURE_BUILD_ROOT": str(root / "remote-build"),
            "FIXTURE_TARGET_ARCH": target_arch,
            "PATH": f"{fake_bin}:{os.environ['PATH']}",
            "FAILURE_STAGE": failure_stage,
            "SUITE_CALLS": str(state / "suite.calls"),
            "REUSE_DIRS": str(state / "reuse.dirs"),
        }
        verification_failure = failure_stage in ("targetVerify", "clientVerify")
        install_flag = "--clean-reinstall-preserve-data" if preserve else ("--clean-reinstall-discard-data" if verification_failure else "--force-application-refresh")
        result = subprocess.run(
            ["bash", str(copied_script_dir / SCRIPT.name),
                "--config",
                str(root / "devhost.yaml"),
                "--build-publish-config",
                str(root / "build.yaml"),
                "--install-config",
                str(root / "install.yaml"),
                install_flag,
                *(["--verify-local"] if verify_local else []),
            ],
            text=True,
            capture_output=True,
            env=env,
            check=False,
        )
        assert (result.returncode == 0) != verification_failure, (result.stdout, result.stderr)
        assert ("RELEASE_LOOP_OK" in result.stdout) != verification_failure
        attempts = "1" if verification_failure else "2"
        assert release_count.read_text(encoding="utf-8") == attempts
        assert all(
            install_flag in line
            for line in runner_args.read_text(encoding="utf-8").splitlines()
        )
        assert all(("--verify-local" in line) == verify_local for line in runner_args.read_text().splitlines())
        commits = commit_log.read_text(encoding="utf-8").splitlines()
        assert len(commits) == (1 if failure_stage == "install" else int(attempts))
        assert all(line.startswith(f"{target_arch} ") for line in commits), commits
        suite_calls = state / "suite.calls"
        assert (len(suite_calls.read_text().splitlines()) if suite_calls.exists() else 0) == (int(attempts) if verify_local else 0)
        assert seeded.exists() == (failure_stage == "dependency")
        if failure_stage == "install":
            assert ("resuming portable clean reinstall" if preserve else "same signed bundle") in result.stdout
            reuse_dirs = (state / "reuse.dirs").read_text().splitlines()
            assert reuse_dirs[0] == ""
            assert reuse_dirs[1].endswith("attempt-1/release-run"), reuse_dirs


def test_install_retry_reuses_build_artifacts() -> None:
    loop_text = SCRIPT.read_text(encoding="utf-8")
    runner_text = RUNNER.read_text(encoding="utf-8")
    assert "reusable_build_run_dir" in loop_text
    assert "RELEASE_REUSE_BUILD_RUN_DIR" in loop_text
    assert "same signed bundle" in loop_text
    assert "reusing previously verified build/publish artifacts" in runner_text
    assert "buildPublish: skipped (reusing existing build/publish artifacts)" in runner_text
    assert 'RELEASE_RUN_DIR="${attempt_run_dir}"' in loop_text
    assert 'RELEASE_RUN_DIR="${RELEASE_RUN_DIR:-}"' in runner_text
    assert "outside all four repositories" in loop_text
    assert "make clean" in loop_text


def test_discard_data_flag_is_forwarded_and_exclusive() -> None:
    loop_text = SCRIPT.read_text(encoding="utf-8")
    runner_text = RUNNER.read_text(encoding="utf-8")
    assert "--clean-reinstall-discard-data" in loop_text
    assert "--clean-reinstall-discard-data" in runner_text
    assert "cannot be combined with a clean-reinstall flag" in runner_text
    assert "--clean-reinstall-preserve-data and --clean-reinstall-discard-data are mutually exclusive" in loop_text


def test_four_repo_commits_and_pinned_source_transfer() -> None:
    def git(repo, *args):
        return subprocess.run(["git", "-C", str(repo), *args], text=True, capture_output=True, check=True).stdout.strip()

    with tempfile.TemporaryDirectory(prefix="release-source-handoff-") as tmp:
        root = Path(tmp)
        workspace = root / "ws"
        workspace.mkdir()
        names = ("appliance-code", "appliance-ctl", "appliance-ui", "appliance-release")
        for name in names:
            repo = workspace / name
            origin = root / f"{name}.git"
            git(root, "init", "--bare", "--initial-branch=main", str(origin))
            git(workspace, "clone", str(origin), name)
            git(repo, "config", "user.name", "Release Fixture")
            git(repo, "config", "user.email", "release@example.invalid")
            if name != "appliance-ui":
                (repo / "Makefile").write_text("clean:\n\t@true\n")
            (repo / "tracked").write_text("initial\n")
            if name == "appliance-code":
                contract = repo / "docs/openapi/public/api-contract-v1.json"
                contract.parent.mkdir(parents=True)
                contract.write_text("{}\n")
                (repo / "docs/openapi/control-plane-v1.yaml").write_text("openapi: 3.0.3\n")
                (repo / "docs/openapi/provider-settings-schema.generated.mjs").write_text("export default {}\n")
                catalog = repo / "docs/openapi/public/api-contracts/v1"
                catalog.mkdir(parents=True)
                (catalog / "operator.json").write_text("{}\n")
            elif name == "appliance-ui":
                (repo / "openapi").mkdir()
                (repo / "openapi/PLATFORM_REVISION").write_text(platform + "\n")
                (repo / "public").mkdir()
                (repo / "public/api-contract-v1.json").write_text("{}\n")
                (repo / "openapi/control-plane-v1.yaml").write_text("openapi: 3.0.3\n")
                catalog = repo / "public/api-contracts/v1"
                catalog.mkdir(parents=True)
                (catalog / "operator.json").write_text("{}\n")
                schema = repo / "src/workspaces/provider/api"
                schema.mkdir(parents=True)
                (schema / "provider-settings-schema.generated.mjs").write_text("export default {}\n")
                (repo / "scripts").mkdir()
                (repo / "scripts/import-platform-contract.sh").write_text("""#!/bin/bash
set -eu
git -C "$1" show "$2:docs/openapi/control-plane-v1.yaml" > openapi/control-plane-v1.yaml
git -C "$1" show "$2:docs/openapi/public/api-contract-v1.json" > public/api-contract-v1.json
git -C "$1" show "$2:docs/openapi/public/api-contracts/v1/operator.json" > public/api-contracts/v1/operator.json
git -C "$1" show "$2:docs/openapi/provider-settings-schema.generated.mjs" > src/workspaces/provider/api/provider-settings-schema.generated.mjs
printf '%s\\n' "$2" > openapi/PLATFORM_REVISION
""")
                (repo / ".gitignore").write_text("node_modules/\n")
                binary = repo / "node_modules/.bin/openapi-typescript"
                binary.parent.mkdir(parents=True)
                write_executable(binary, "#!/bin/bash\nexit 0\n")
            elif name == "appliance-release":
                (repo / "configs").mkdir()
                (repo / "configs/signed-sources.env").write_text(
                    f"PLATFORM_GIT_REVISION={platform}\nUI_GIT_REVISION={original_ui}\n")
                (repo / "configs/zonapps.lock.json").write_text('{"fixture":true}\n')
                (repo / ".gitignore").write_text(".run/\n")
                (repo / "Makefile").write_text("clean:\n\trm -rf .run\n")
            git(repo, "add", "-A")
            git(repo, "commit", "-m", "Initial")
            git(repo, "push", "origin", "main")
            if name == "appliance-code":
                platform = git(repo, "rev-parse", "HEAD")
            elif name == "appliance-ui":
                original_ui = git(repo, "rev-parse", "HEAD")

        for name in names:
            (workspace / name / "tracked").write_text("reviewed\n")
        ui = workspace / "appliance-ui"
        release = workspace / "appliance-release"
        helper = SCRIPT.with_name("commit-release-repositories.sh")
        cmd = ["bash", str(helper), str(workspace), "main", "Automated release"]
        protected = ui / ".env"
        protected.write_text("FIXTURE_ONLY=test\n")
        denied = subprocess.run(cmd, capture_output=True, text=True)
        assert denied.returncode != 0 and "likely secret" in denied.stderr, denied.stdout + denied.stderr
        assert git(ui, "rev-parse", "HEAD") == original_ui
        protected.unlink()

        ctl = workspace / "appliance-ctl"
        fixture_path = "vendor/github.com/minio/minio-go/v7/pkg/credentials/credentials.json"
        fixture = ctl / fixture_path
        fixture.parent.mkdir(parents=True)
        # Exact credential-process example from minio-go/v7 v7.0.90.
        fixture_text = '''{
    "Version": 1,
    "SessionToken": "token",
    "AccessKeyId": "accessKey",
    "SecretAccessKey": "secret",
    "Expiration": "9999-04-27T16:02:25.000Z"
}
'''
        original_ctl = git(ctl, "rev-parse", "HEAD")
        fixture.write_text(fixture_text.replace('"secret"', '"changed-fixture-value"'))
        denied = subprocess.run(cmd, capture_output=True, text=True)
        assert denied.returncode != 0 and fixture_path in denied.stderr, denied.stdout + denied.stderr
        assert git(ctl, "rev-parse", "HEAD") == original_ctl
        fixture.write_text(fixture_text)

        other_credentials = ctl / "credentials.json"
        other_credentials.write_text(fixture_text)
        denied = subprocess.run(cmd, capture_output=True, text=True)
        assert denied.returncode != 0 and "pending paths: credentials.json" in denied.stderr
        assert git(ctl, "rev-parse", "HEAD") == original_ctl
        other_credentials.unlink()

        git(ui, "remote", "rename", "origin", "fixture-origin")
        denied = subprocess.run(cmd, capture_output=True, text=True)
        assert denied.returncode != 0 and "appliance-ui needs an origin remote" in denied.stderr
        assert git(ui, "rev-parse", "HEAD") == original_ui
        git(ui, "remote", "rename", "fixture-origin", "origin")

        peer = root / "peer-ui"
        git(root, "clone", str(root / "appliance-ui.git"), str(peer))
        (peer / "peer-change").write_text("Published by another UI contributor\n")
        git(peer, "add", "peer-change")
        git(peer, "-c", "user.name=Release Fixture", "-c", "user.email=release@example.invalid",
            "commit", "-m", "Published UI change")
        git(peer, "push", "origin", "main")
        git(ui, "fetch", "origin")
        denied = subprocess.run(cmd, capture_output=True, text=True)
        assert denied.returncode != 0 and "appliance-ui must include origin/main" in denied.stderr
        assert git(ui, "rev-parse", "HEAD") == original_ui
        git(ui, "merge", "--ff-only", "origin/main")

        original_pins = git(release, "show", "HEAD:configs/signed-sources.env")
        unignored_run = release / "custom-report"
        unignored_run.mkdir()
        (unignored_run / "log.txt").write_text("fixture evidence\n")
        denied = subprocess.run(cmd, capture_output=True, text=True, env={
            **os.environ, "RELEASE_SOURCE_RUN_DIR": str(unignored_run)
        })
        assert denied.returncode != 0 and "Git-ignored" in denied.stderr, denied.stdout + denied.stderr
        assert git(release, "show", "HEAD:configs/signed-sources.env") == original_pins
        shutil.rmtree(unignored_run)
        # Explicit hold preserves the original signed pair.
        result = subprocess.run(cmd + ["false"], capture_output=True, text=True)
        assert result.returncode == 0, result.stdout + result.stderr
        for name in names:
            repo = workspace / name
            assert git(repo, "log", "-1", "--format=%s") == "Automated release"
            assert git(root / f"{name}.git", "rev-parse", "main") == git(repo, "rev-parse", "HEAD")
        assert git(ctl, "show", f"HEAD:{fixture_path}") == fixture_text.strip()
        ui_commit = git(ui, "rev-parse", "HEAD")
        assert git(release, "show", "HEAD:configs/signed-sources.env") == original_pins

        active_report = release / ".run/current"
        active_report.mkdir(parents=True)
        evidence = active_report / "log.txt"
        evidence.write_text("keep report\n")
        result = subprocess.run(cmd, capture_output=True, text=True, env={
            **os.environ, "RELEASE_SOURCE_RUN_DIR": str(active_report),
        })
        assert result.returncode == 0, result.stdout + result.stderr
        assert evidence.read_text() == "keep report\n"
        assert "importing UI contract" not in result.stdout
        platform = git(workspace / "appliance-code", "rev-parse", "HEAD")
        ui_commit = git(ui, "rev-parse", "HEAD")
        assert git(ui, "show", "HEAD:openapi/PLATFORM_REVISION") == platform
        assert git(release, "show", "HEAD:configs/signed-sources.env") == (
            f"PLATFORM_GIT_REVISION={platform}\nUI_GIT_REVISION={ui_commit}")
        assert git(root / "appliance-release.git", "rev-parse", "main") == git(release, "rev-parse", "HEAD")
        assert git(root / "appliance-ui.git", "rev-parse", "main") == ui_commit

        # A changed generated API is imported from the actual committed platform
        # and the resulting UI commit is used in the release pin.
        code = workspace / "appliance-code"
        (code / "docs/openapi/public/api-contract-v1.json").write_text('{"changed":true}\n')
        (code / "docs/openapi/public/api-contracts/v1/operator.json").write_text('{"changed":true}\n')
        (ui / "tracked").write_text("reviewed UI improvement\n")
        result = subprocess.run(cmd, capture_output=True, text=True)
        assert result.returncode == 0, result.stdout + result.stderr
        assert "importing UI contract" in result.stdout
        platform = git(code, "rev-parse", "HEAD")
        ui_commit = git(ui, "rev-parse", "HEAD")
        assert git(ui, "show", "HEAD:openapi/PLATFORM_REVISION") == platform
        assert git(ui, "show", "HEAD:public/api-contract-v1.json") == '{"changed":true}'
        assert git(ui, "show", "HEAD:public/api-contracts/v1/operator.json") == '{"changed":true}'
        assert git(release, "show", "HEAD:configs/signed-sources.env") == (
            f"PLATFORM_GIT_REVISION={platform}\nUI_GIT_REVISION={ui_commit}")
        assert git(release, "show", "HEAD:configs/zonapps.lock.json") == '{"fixture":true}'
        assert git(ui, "show", "HEAD:tracked") == "reviewed UI improvement"
        for name in names:
            git(workspace / name, "remote", "set-url", "origin", str(root / "unavailable"))
        result = subprocess.run(cmd, capture_output=True, text=True)
        assert result.returncode == 0, result.stdout + result.stderr

        (ui / "tracked").write_text("uncommitted work\n")
        (ui / "untracked").write_text("untracked work\n")
        fake_bin = root / "bin"
        fake_bin.mkdir()
        write_executable(fake_bin / "ssh", '#!/bin/bash\nexec bash -c "${!#}"\n')
        dest = root / "build host/sources/appliance-ui"
        helper = SCRIPT.with_name("sync-release-source.sh")
        cmd = ["bash", "-c", 'source "$1"; source "$2"; sync_release_source fixture "$3" "$4" "$5"',
               "fixture", str(SCRIPT.with_name("common.sh")), str(helper), str(ui), ui_commit, str(dest)]
        env = os.environ | {"PATH": f"{fake_bin}:{os.environ['PATH']}"}
        result = subprocess.run(cmd, env=env, capture_output=True, text=True)
        assert result.returncode == 0, result.stdout + result.stderr
        assert git(dest, "rev-parse", "HEAD") == ui_commit
        assert (dest / "tracked").read_text() == "reviewed UI improvement\n"
        assert not (dest / "untracked").exists()
        assert not git(dest, "remote")
        assert git(dest, "rev-parse", "--is-shallow-repository") == "true"
        staged = root / "packaging/appliance-ui"
        stage_helper = SCRIPT.parents[4] / "scripts/lib/pinned-source.sh"
        result = subprocess.run(
            ["bash", "-c", 'source "$1"; stage_pinned_source "$2" "$3" "$4"',
             "fixture", str(stage_helper), str(dest), ui_commit, str(staged)],
            capture_output=True, text=True,
        )
        assert result.returncode == 0, result.stdout + result.stderr
        assert git(staged, "rev-parse", "HEAD") == ui_commit


if __name__ == "__main__":
    run_case()
    run_case(verify_local=True, target_arch="arm64")
    for stage in ("install", "targetVerify", "clientVerify"):
        run_case(stage)
    run_case("install", preserve=True)
    run_case("targetVerify", preserve=True)
    test_install_retry_reuses_build_artifacts()
    test_discard_data_flag_is_forwarded_and_exclusive()
    test_four_repo_commits_and_pinned_source_transfer()
    print("run-release-loop smoke test passed")
