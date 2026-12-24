#!/usr/bin/env python3
"""Local tests for build-and-publish.sh config fail-closed behavior."""

import os
import subprocess
import tempfile
from pathlib import Path


ROOT = Path(__file__).resolve().parents[4]
SCRIPT = ROOT / ".agents" / "skills" / "release" / "scripts" / "build-and-publish.sh"
COMMON = ROOT / ".agents" / "skills" / "release" / "scripts" / "common.sh"
RUN_BUILD = ROOT / ".agents" / "skills" / "release" / "scripts" / "run-build-and-publish-on-build-host.sh"

MINIMAL_VALID_CONFIG = """
release_workspace:
  remote_build_root: /tmp/appliance-build
  remote_repo_ref: main
release:
  publish_latest_alias: false
build_flow:
  mode: online
  target_arch: amd64
  online_image_pull:
    registry_env: ONLINE_REGISTRY
    image_repo_env: ONLINE_IMAGE_REPO
    image_name_env: ONLINE_IMAGE_NAME
    image_tag_env: ONLINE_IMAGE_TAG
    username_env: ONLINE_REGISTRY_USER
    token_env: ONLINE_REGISTRY_TOKEN
    tls_verify_env: ONLINE_REGISTRY_TLS_VERIFY
  online_dockerhub_auth:
    username_env: DOCKERHUB_USER
    token_env: DOCKERHUB_TOKEN
bundle_store:
  registry_env: DEV_REGISTRY
  username_env: DEV_REGISTRY_USER
  token_env: DEV_REGISTRY_TOKEN
  tls_verify_env: DEV_REGISTRY_TLS_VERIFY
""".lstrip()


def write(path: Path, text: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text, encoding="utf-8")


def isolated_env(tmp: Path) -> dict[str, str]:
    env = os.environ.copy()
    home = tmp / "home"
    home.mkdir(exist_ok=True)
    env["HOME"] = str(home)
    return env


def run_build_publish_config(config: Path, run_dir: Path) -> subprocess.CompletedProcess[str]:
    # These tests exercise config validation. They must never inherit an
    # operator's build-host sudo credential or terminal: an absent secret must
    # fail closed rather than prompt and hang an interactive verification run.
    env = isolated_env(config.parent)
    env.pop("APPLIANCE_BUILD_SUDO_PASSWORD", None)
    return subprocess.run(
        [
            "bash",
            str(SCRIPT),
            "--local",
            "--config",
            str(config),
            "--run-dir",
            str(run_dir),
        ],
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        check=False,
        env=env,
        stdin=subprocess.DEVNULL,
    )


def test_requires_local() -> None:
    with tempfile.TemporaryDirectory(prefix="build-and-publish-config-") as tmp_dir:
        tmp = Path(tmp_dir)
        config = tmp / "config.yaml"
        run_dir = tmp / "run"
        write(config, MINIMAL_VALID_CONFIG)
        result = subprocess.run(
            ["bash", str(SCRIPT), "--config", str(config), "--run-dir", str(run_dir)],
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            check=False,
            stdin=subprocess.DEVNULL,
        )
        if result.returncode == 0:
            raise AssertionError("--local should be required")
        if "requires --local" not in result.stdout:
            raise AssertionError(result.stdout)


def test_rejects_relative_mini_app_input_dir() -> None:
    with tempfile.TemporaryDirectory(prefix="build-and-publish-mini-apps-") as tmp_dir:
        tmp = Path(tmp_dir)
        config = tmp / "config.yaml"
        write(config, MINIMAL_VALID_CONFIG.replace("  mode: online\n", "  mode: online\n  mini_app_input_dir: reviewed\n"))
        result = run_build_publish_config(config, tmp / "run")
        if result.returncode == 0 or "build_flow.mini_app_input_dir must be an absolute build-host path" not in result.stdout:
            raise AssertionError(result.stdout)


def test_signing_config_requires_an_absolute_directory_and_upgrade_sources() -> None:
    with tempfile.TemporaryDirectory(prefix="build-and-publish-signing-") as tmp_dir:
        tmp = Path(tmp_dir)
        config = tmp / "config.yaml"
        for key_dir, message in (
            ("keys", "release.signing_key_dir must be an absolute build-host path"),
            ("/tmp/keys", "release.signing_key_dir requires release.supported_upgrade_sources"),
        ):
            write(config, MINIMAL_VALID_CONFIG.replace("release:\n", f"release:\n  signing_key_dir: {key_dir}\n"))
            result = run_build_publish_config(config, tmp / "run")
            if result.returncode == 0 or message not in result.stdout:
                raise AssertionError(result.stdout)


def test_dockerhub_source_names_are_not_overwritten_before_lookup() -> None:
    """Configured DOCKERHUB_* source names must survive worker initialization."""
    with tempfile.TemporaryDirectory(prefix="build-and-publish-config-") as tmp_dir:
        tmp = Path(tmp_dir)
        config = tmp / "config.yaml"
        run_dir = tmp / "run"
        write(config, MINIMAL_VALID_CONFIG)
        env = isolated_env(tmp)
        env.pop("APPLIANCE_BUILD_SUDO_PASSWORD", None)
        env.update(
            {
                "ONLINE_REGISTRY": "ghcr.io",
                "ONLINE_IMAGE_REPO": "example/dev",
                "ONLINE_IMAGE_NAME": "dev-build",
                "ONLINE_IMAGE_TAG": "latest",
                "ONLINE_REGISTRY_USER": "example",
                "ONLINE_REGISTRY_TOKEN": "token",
                "ONLINE_REGISTRY_TLS_VERIFY": "true",
                "DEV_REGISTRY": "192.0.2.1",
                "DEV_REGISTRY_USER": "example",
                "DEV_REGISTRY_TOKEN": "token",
                "DEV_REGISTRY_TLS_VERIFY": "true",
                "DOCKERHUB_USER": "zoncaesar",
                "DOCKERHUB_TOKEN": "docker-token",
            }
        )
        result = subprocess.run(
            ["bash", str(SCRIPT), "--local", "--config", str(config), "--run-dir", str(run_dir)],
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            check=False,
            env=env,
            stdin=subprocess.DEVNULL,
        )
        if result.returncode == 0:
            raise AssertionError("worker unexpectedly ran bootstrap")
        if "missing secret APPLIANCE_BUILD_SUDO_PASSWORD" not in result.stdout:
            raise AssertionError(result.stdout)
        if "missing secret DOCKERHUB_" in result.stdout:
            raise AssertionError(result.stdout)


def test_collects_dockerhub_names_with_existing_env_forwarding_pattern() -> None:
    with tempfile.TemporaryDirectory(prefix="build-and-publish-config-") as tmp_dir:
        config = Path(tmp_dir) / "config.yaml"
        write(config, MINIMAL_VALID_CONFIG)
        result = subprocess.run(
            [
                "bash",
                "-c",
                f"source {COMMON!s} && collect_build_publish_env_names {config!s}",
            ],
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            check=False,
        )
        if result.returncode != 0:
            raise AssertionError(result.stdout)
        names = result.stdout.splitlines()
        if names.count("DOCKERHUB_USER") != 1 or names.count("DOCKERHUB_TOKEN") != 1:
            raise AssertionError(f"Docker Hub env names not forwarded exactly once: {names}")


def test_static_http_does_not_forward_bundle_store_credentials() -> None:
    with tempfile.TemporaryDirectory(prefix="build-and-publish-config-") as tmp_dir:
        config = Path(tmp_dir) / "config.yaml"
        static_config = MINIMAL_VALID_CONFIG.replace(
            "bundle_store:\n"
            "  registry_env: DEV_REGISTRY\n"
            "  username_env: DEV_REGISTRY_USER\n"
            "  token_env: DEV_REGISTRY_TOKEN\n"
            "  tls_verify_env: DEV_REGISTRY_TLS_VERIFY\n",
            "bundle_store:\n"
            "  mode: static_http\n"
            "  base_url: http://192.0.2.152:28081\n"
            "  publish_directory: /home/build/releases\n",
        )
        write(config, static_config)
        result = subprocess.run(
            [
                "bash",
                "-c",
                f"source {COMMON!s} && collect_build_publish_env_names {config!s}",
            ],
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            check=False,
        )
        if result.returncode != 0:
            raise AssertionError(result.stdout)
        names = result.stdout.splitlines()
        unexpected = {"DEV_REGISTRY", "DEV_REGISTRY_USER", "DEV_REGISTRY_TOKEN", "DEV_REGISTRY_TLS_VERIFY"}
        if unexpected.intersection(names):
            raise AssertionError(f"static HTTP unexpectedly requires bundle credentials: {names}")
        for expected in ("ONLINE_REGISTRY", "DOCKERHUB_USER", "DOCKERHUB_TOKEN", "APPLIANCE_BUILD_SUDO_PASSWORD"):
            if expected not in names:
                raise AssertionError(f"missing build env {expected}: {names}")


def test_static_http_worker_does_not_require_bundle_store_credentials() -> None:
    with tempfile.TemporaryDirectory(prefix="build-and-publish-config-") as tmp_dir:
        tmp = Path(tmp_dir)
        config = tmp / "config.yaml"
        run_dir = tmp / "run"
        static_config = MINIMAL_VALID_CONFIG.replace(
            "bundle_store:\n"
            "  registry_env: DEV_REGISTRY\n"
            "  username_env: DEV_REGISTRY_USER\n"
            "  token_env: DEV_REGISTRY_TOKEN\n"
            "  tls_verify_env: DEV_REGISTRY_TLS_VERIFY\n",
            "bundle_store:\n"
            "  mode: static_http\n"
            "  base_url: http://192.0.2.152:28081\n"
            "  publish_directory: /home/build/releases\n",
        )
        write(config, static_config)
        env = isolated_env(tmp)
        for name in ("DEV_REGISTRY", "DEV_REGISTRY_USER", "DEV_REGISTRY_TOKEN", "DEV_REGISTRY_TLS_VERIFY", "APPLIANCE_BUILD_SUDO_PASSWORD"):
            env.pop(name, None)
        env.update(
            {
                "ONLINE_REGISTRY": "ghcr.io",
                "ONLINE_IMAGE_REPO": "example/dev",
                "ONLINE_IMAGE_NAME": "dev-build",
                "ONLINE_IMAGE_TAG": "latest",
                "ONLINE_REGISTRY_USER": "example",
                "ONLINE_REGISTRY_TOKEN": "token",
                "ONLINE_REGISTRY_TLS_VERIFY": "true",
                "DOCKERHUB_USER": "example",
                "DOCKERHUB_TOKEN": "docker-token",
            }
        )
        result = subprocess.run(
            ["bash", str(SCRIPT), "--local", "--config", str(config), "--run-dir", str(run_dir)],
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            check=False,
            env=env,
            stdin=subprocess.DEVNULL,
        )
        if result.returncode == 0:
            raise AssertionError("worker unexpectedly ran bootstrap")
        if "missing secret APPLIANCE_BUILD_SUDO_PASSWORD" not in result.stdout:
            raise AssertionError(result.stdout)
        if "bundle_store" in result.stdout and "required" in result.stdout:
            raise AssertionError(result.stdout)


def test_static_http_is_limited_to_online_bootstrap() -> None:
    with tempfile.TemporaryDirectory(prefix="build-and-publish-config-") as tmp_dir:
        tmp = Path(tmp_dir)
        config = tmp / "config.yaml"
        run_dir = tmp / "run"
        static_offline = MINIMAL_VALID_CONFIG.replace("  mode: online\n", "  mode: offline\n").replace(
            "bundle_store:\n"
            "  registry_env: DEV_REGISTRY\n"
            "  username_env: DEV_REGISTRY_USER\n"
            "  token_env: DEV_REGISTRY_TOKEN\n"
            "  tls_verify_env: DEV_REGISTRY_TLS_VERIFY\n",
            "bundle_store:\n"
            "  mode: static_http\n"
            "  base_url: http://192.0.2.152:28081\n"
            "  publish_directory: /home/build/releases\n",
        )
        write(config, static_offline)
        result = run_build_publish_config(config, run_dir)
        if result.returncode == 0:
            raise AssertionError("offline static HTTP mode was accepted")
        if "only supported for the first online appliance bootstrap" not in result.stdout:
            raise AssertionError(result.stdout)


def test_rejects_legacy_dev_image_pull() -> None:
    with tempfile.TemporaryDirectory(prefix="build-and-publish-config-") as tmp_dir:
        tmp = Path(tmp_dir)
        config = tmp / "config.yaml"
        run_dir = tmp / "run"
        write(
            config,
            """
release_workspace:
  remote_build_root: /tmp/appliance-build
  remote_repo_ref: main
release:
  publish_latest_alias: false
build_flow:
  mode: online
  dev_image_pull:
    registry_env: DEV_REGISTRY
    image_repo_env: DEV_IMAGE_REPO
    image_name_env: DEV_IMAGE_NAME
    image_tag: latest
    username_env: DEV_REGISTRY_USER
    token_env: DEV_REGISTRY_TOKEN
    tls_verify_env: DEV_REGISTRY_TLS_VERIFY
""".lstrip(),
        )
        result = run_build_publish_config(config, run_dir)
        if result.returncode == 0:
            raise AssertionError("legacy build_flow.dev_image_pull was accepted")
        if "dev_image_pull.* was removed" not in result.stdout and "dev_image_pull" not in result.stdout:
            raise AssertionError(result.stdout)


def test_rejects_missing_mode() -> None:
    with tempfile.TemporaryDirectory(prefix="build-and-publish-config-") as tmp_dir:
        tmp = Path(tmp_dir)
        config = tmp / "config.yaml"
        run_dir = tmp / "run"
        write(
            config,
            MINIMAL_VALID_CONFIG.replace("  mode: online\n", ""),
        )
        result = run_build_publish_config(config, run_dir)
        if result.returncode == 0:
            raise AssertionError("missing build_flow.mode was accepted")
        if "build_flow.mode is required" not in result.stdout:
            raise AssertionError(result.stdout)


def test_rejects_missing_target_arch() -> None:
    with tempfile.TemporaryDirectory(prefix="build-and-publish-config-") as tmp_dir:
        tmp = Path(tmp_dir)
        config = tmp / "config.yaml"
        run_dir = tmp / "run"
        write(
            config,
            MINIMAL_VALID_CONFIG.replace("  target_arch: amd64\n", ""),
        )
        result = run_build_publish_config(config, run_dir)
        if result.returncode == 0:
            raise AssertionError("missing build_flow.target_arch was accepted")
        if "build_flow.target_arch is required" not in result.stdout:
            raise AssertionError(result.stdout)


def test_rejects_removed_remote_release_input_and_bundle_overrides() -> None:
    with tempfile.TemporaryDirectory(prefix="build-and-publish-config-") as tmp_dir:
        tmp = Path(tmp_dir)
        config = tmp / "config.yaml"
        run_dir = tmp / "run"
        write(
            config,
            MINIMAL_VALID_CONFIG.replace(
                "  remote_repo_ref: main",
                "  remote_repo_ref: main\n  remote_release_input_path: /tmp/release-input.tar.gz",
            ),
        )
        result = run_build_publish_config(config, run_dir)
        if result.returncode == 0:
            raise AssertionError("removed remote release-input override was accepted")
        if "remote_release_input_path and remote_bundle_dir were removed" not in result.stdout:
            raise AssertionError(result.stdout)


def test_rejects_offline_archive_path_inputs() -> None:
    with tempfile.TemporaryDirectory(prefix="build-and-publish-config-") as tmp_dir:
        tmp = Path(tmp_dir)
        config = tmp / "config.yaml"
        run_dir = tmp / "run"
        write(
            config,
            MINIMAL_VALID_CONFIG.replace(
                "build_flow:",
                "build_flow:\n  zot:\n    image_archive_source: /tmp/zot.oci.tar",
            ),
        )
        result = run_build_publish_config(config, run_dir)
        if result.returncode == 0:
            raise AssertionError("offline image_archive_source was accepted")
        if "offline/local archive path inputs under build_flow were removed" not in result.stdout:
            raise AssertionError(result.stdout)


def test_rejects_skill_fixed_build_commands_and_sudo_flags() -> None:
    with tempfile.TemporaryDirectory(prefix="build-and-publish-config-") as tmp_dir:
        tmp = Path(tmp_dir)
        config = tmp / "config.yaml"
        run_dir = tmp / "run"
        write(
            config,
            MINIMAL_VALID_CONFIG.replace(
                "build_flow:",
                """build_flow:
  bootstrap_needs_sudo: true
  build_needs_sudo: true
  build_command: bash scripts/build-full-bundle.sh
  publish_command: bash scripts/publish-release.sh""",
            ),
        )
        result = run_build_publish_config(config, run_dir)
        if result.returncode == 0:
            raise AssertionError("skill-fixed build keys were accepted")
        if "build_command and build_flow.publish_command were removed" not in result.stdout and \
                "bootstrap_needs_sudo and build_flow.build_needs_sudo were removed" not in result.stdout:
            raise AssertionError(result.stdout)


def test_rejects_packaging_pin_keys() -> None:
    with tempfile.TemporaryDirectory(prefix="build-and-publish-config-") as tmp_dir:
        tmp = Path(tmp_dir)
        config = tmp / "config.yaml"
        run_dir = tmp / "run"
        write(
            config,
            MINIMAL_VALID_CONFIG.replace(
                "build_flow:",
                "build_flow:\n  zot:\n    version: 2.0.0\n",
            ),
        )
        result = run_build_publish_config(config, run_dir)
        if result.returncode == 0:
            raise AssertionError("build_flow.zot pin keys were accepted")
        if "Zot/DNS pin keys were removed" not in result.stdout:
            raise AssertionError(result.stdout)


def test_rejects_removed_build_publish_path_keys() -> None:
    removed_cases = [
        (
            "release_workspace.remote_repo_path",
            "  remote_repo_path: /tmp/appliance-release\n",
        ),
        (
            "release_workspace.remote_export_dir",
            "  remote_export_dir: /tmp/export\n",
        ),
    ]
    for label, snippet in removed_cases:
        with tempfile.TemporaryDirectory(prefix="build-and-publish-config-") as tmp_dir:
            tmp = Path(tmp_dir)
            config = tmp / "config.yaml"
            run_dir = tmp / "run"
            config_text = MINIMAL_VALID_CONFIG.replace(
                "  remote_build_root: /tmp/appliance-build\n",
                f"  remote_build_root: /tmp/appliance-build\n{snippet}",
            )
            write(config, config_text)
            result = run_build_publish_config(config, run_dir)
            if result.returncode == 0:
                raise AssertionError(f"{label} was accepted")
            if label not in result.stdout:
                raise AssertionError(f"expected rejection of {label}; got:\n{result.stdout}")
            if "release_workspace.remote_build_root" not in result.stdout:
                raise AssertionError(f"expected layout hint for remote_build_root; got:\n{result.stdout}")


def test_rejects_literal_image_tag() -> None:
    with tempfile.TemporaryDirectory(prefix="build-and-publish-config-") as tmp_dir:
        tmp = Path(tmp_dir)
        config = tmp / "config.yaml"
        run_dir = tmp / "run"
        write(
            config,
            MINIMAL_VALID_CONFIG.replace(
                "    image_tag_env: ONLINE_IMAGE_TAG",
                "    image_tag: latest",
            ),
        )
        result = run_build_publish_config(config, run_dir)
        if result.returncode == 0:
            raise AssertionError("literal image_tag was accepted")
        if "image_tag literal was removed" not in result.stdout:
            raise AssertionError(result.stdout)


def test_resolve_appliance_packs_from_config() -> None:
    with tempfile.TemporaryDirectory(prefix="build-and-publish-packs-") as tmp_dir:
        tmp = Path(tmp_dir)

        def resolve(config_text: str) -> str:
            config = tmp / "config.yaml"
            write(config, config_text)
            cmd = f"source {COMMON} && resolve_appliance_packs_from_config {config}"
            result = subprocess.run(
                ["bash", "-c", cmd],
                text=True,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                check=False,
            )
            if result.returncode != 0:
                raise AssertionError(result.stdout)
            return result.stdout.strip()

        assert resolve(MINIMAL_VALID_CONFIG) == "all"
        assert (
            resolve(
                MINIMAL_VALID_CONFIG.replace(
                    "build_flow:\n  mode: online\n",
                    "build_flow:\n  mode: online\n  appliance_packs: all\n",
                )
            )
            == "all"
        )
        assert (
            resolve(
                MINIMAL_VALID_CONFIG.replace(
                    "build_flow:\n  mode: online\n",
                    "build_flow:\n  mode: online\n  appliance_packs: foundation\n",
                )
            )
            == "foundation"
        )
        assert (
            resolve(
                MINIMAL_VALID_CONFIG.replace(
                    "build_flow:\n  mode: online\n",
                    "build_flow:\n  mode: online\n  appliance_packs: foundation,storage-network\n",
                )
            )
            == "foundation,storage-network"
        )


def test_rejects_appliance_packs_env() -> None:
    with tempfile.TemporaryDirectory(prefix="build-and-publish-packs-env-") as tmp_dir:
        tmp = Path(tmp_dir)
        config = tmp / "config.yaml"
        run_dir = tmp / "run"
        write(
            config,
            MINIMAL_VALID_CONFIG.replace(
                "build_flow:\n  mode: online\n",
                "build_flow:\n  mode: online\n  appliance_packs_env: APPLIANCE_PACKS\n",
            ),
        )
        result = run_build_publish_config(config, run_dir)
        if result.returncode == 0:
            raise AssertionError("appliance_packs_env was accepted")
        if "appliance_packs_env was removed" not in result.stdout:
            raise AssertionError(result.stdout)


def test_resolve_third_party_freeze_from_config() -> None:
    with tempfile.TemporaryDirectory(prefix="tpf-config-") as tmp_dir:
        tmp = Path(tmp_dir)

        config = tmp / "ignore.yaml"
        write(config, MINIMAL_VALID_CONFIG)
        cmd = (
            f"source {COMMON} && resolve_third_party_freeze_from_config {config} "
            f"&& printf '%s|%s' \"$THIRD_PARTY_FREEZE_MODE\" \"$THIRD_PARTY_FREEZE_ROOT\""
        )
        result = subprocess.run(["bash", "-c", cmd], text=True, capture_output=True, check=False)
        if result.returncode != 0:
            raise AssertionError(result.stdout + result.stderr)
        if result.stdout.strip() != "ignore|":
            raise AssertionError(f"expected ignore|, got {result.stdout!r}")

        config = tmp / "auto.yaml"
        write(
            config,
            MINIMAL_VALID_CONFIG.replace(
                "  target_arch: amd64\n",
                "  target_arch: amd64\n  third_party_freeze:\n    mode: auto\n"
                "    root: /var/cache/zon-third-party\n",
            ),
        )
        cmd = (
            f"source {COMMON} && resolve_third_party_freeze_from_config {config} "
            f"&& printf '%s|%s' \"$THIRD_PARTY_FREEZE_MODE\" \"$THIRD_PARTY_FREEZE_ROOT\""
        )
        result = subprocess.run(["bash", "-c", cmd], text=True, capture_output=True, check=False)
        if result.returncode != 0:
            raise AssertionError(result.stdout + result.stderr)
        if result.stdout.strip() != "auto|/var/cache/zon-third-party":
            raise AssertionError(f"expected auto|root, got {result.stdout!r}")

        config = tmp / "bad.yaml"
        write(
            config,
            MINIMAL_VALID_CONFIG.replace(
                "  target_arch: amd64\n",
                "  target_arch: amd64\n  third_party_freeze:\n    mode: require\n",
            ),
        )
        cmd = f"source {COMMON} && resolve_third_party_freeze_from_config {config}"
        result = subprocess.run(["bash", "-c", cmd], text=True, capture_output=True, check=False)
        if result.returncode == 0:
            raise AssertionError("require without root was accepted")
        if "third_party_freeze.root is required" not in (result.stdout + result.stderr):
            raise AssertionError(result.stdout + result.stderr)


def test_build_runner_collects_published_export_for_target_transport() -> None:
    text = RUN_BUILD.read_text(encoding="utf-8")
    for want in (
        'REMOTE_EXPORT_DIR="$(derive_remote_export_dir_from_build_root',
        'local_export_dir="${RUN_DIR}/artifacts/export"',
        "published bundle export is missing",
        'scp -q -r "${BUILD_HOST}:${REMOTE_EXPORT_DIR}/." "${local_export_dir}/"',
        "bundle export collected to",
    ):
        if want not in text:
            raise AssertionError(want)


def main() -> None:
    test_requires_local()
    test_rejects_relative_mini_app_input_dir()
    test_signing_config_requires_an_absolute_directory_and_upgrade_sources()
    test_dockerhub_source_names_are_not_overwritten_before_lookup()
    test_collects_dockerhub_names_with_existing_env_forwarding_pattern()
    test_static_http_does_not_forward_bundle_store_credentials()
    test_static_http_worker_does_not_require_bundle_store_credentials()
    test_static_http_is_limited_to_online_bootstrap()
    test_rejects_legacy_dev_image_pull()
    test_rejects_literal_image_tag()
    test_rejects_missing_mode()
    test_rejects_missing_target_arch()
    test_rejects_removed_remote_release_input_and_bundle_overrides()
    test_rejects_offline_archive_path_inputs()
    test_rejects_skill_fixed_build_commands_and_sudo_flags()
    test_rejects_packaging_pin_keys()
    test_rejects_removed_build_publish_path_keys()
    test_resolve_appliance_packs_from_config()
    test_rejects_appliance_packs_env()
    test_resolve_third_party_freeze_from_config()
    test_build_runner_collects_published_export_for_target_transport()
    print("build-and-publish config tests passed")


if __name__ == "__main__":
    main()
