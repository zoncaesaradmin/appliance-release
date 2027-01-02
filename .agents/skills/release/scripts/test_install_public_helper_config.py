#!/usr/bin/env python3
"""Tests for install.image_pull_registry + related public-helper wiring."""

from __future__ import annotations

import os
import json
import re
import subprocess
import tempfile
from pathlib import Path

SCRIPT_DIR = Path(__file__).resolve().parent
COMMON_SH = SCRIPT_DIR / "common.sh"
INSTALL_HELPER = (
    SCRIPT_DIR.parents[3] / "scripts" / "install-release.sh"
)
RUN_INSTALL = SCRIPT_DIR / "run-install-via-public-helper-on-target.sh"


def test_origin_config_validation_and_lifecycle_arguments() -> None:
    text = INSTALL_HELPER.read_text()
    # Execute the real shared origin argument block used by all lifecycle modes.
    block = text[text.index('if [[ -n "${PUBLIC_ORIGIN}" ]]; then'):
                 text.index('if [[ -n "${TLS_TERMINATION}" ]]; then')]
    cases = ({}, {"public_origin": "https://app.example.test:7443",
                  "provider_origin": "https://partners.example.test:8443",
                  "operator_origin": "https://staff.example.test:9443",
                  "channel_integration_origin": "https://events.example.test:10443"},
             {"public_origin": "https://192.0.2.10", "provider_origin": "", "operator_origin": ""})
    for origins in cases:
        with tempfile.TemporaryDirectory() as raw:
            config = Path(raw) / "config.json"
            config.write_text(json.dumps({"install": origins}))
            result = _bash(f'source "{COMMON_SH}"; read_install_origins "$ORIGIN_CONFIG"; '
                           'lifecycle_args=(fixture);\n' + block + '\nprintf "%s\\0" "${lifecycle_args[@]}"',
                           {"ORIGIN_CONFIG": str(config)})
            assert result.returncode == 0, result.stderr
            args = [value for value in result.stdout.split("\0") if value][1:]
            expected = []
            for key in ("public_origin", "provider_origin", "operator_origin", "channel_integration_origin"):
                if origins.get(key):
                    expected += ["--" + key.replace("_", "-"), origins[key]]
            assert args == expected, (args, expected)
    for operation in ("stage_args=(cluster-server-stage", "finalize_args=(cluster-finalize", "upgrade_args=(upgrade"):
        assert operation + ' "${lifecycle_args[@]}"' in text
    for bad in ("http://staff.example.test", "https://staff.example.test:0", "https://staff.example.test:65536",
                "https://name:password@staff.example.test", "https://staff.example.test/path",
                "https://staff.example.test?query", "https://staff.example.test#fragment", "https://bad name.test"):
        with tempfile.TemporaryDirectory() as raw:
            config = Path(raw) / "config.json"
            config.write_text(json.dumps({"install": {"operator_origin": bad}}))
            result = _bash(f'source "{COMMON_SH}"; read_install_origins "$ORIGIN_CONFIG"',
                           {"ORIGIN_CONFIG": str(config)})
            assert result.returncode != 0, bad
            assert "install.operator_origin" in result.stderr


def test_real_target_patcher_preserves_audience_origins_and_metadata() -> None:
    text = RUN_INSTALL.read_text()
    # Extract the actual Python payload from the outer double-quoted shell
    # command, applying exactly its shell backslash unescaping rules.
    start = text.index("from pathlib import Path\nimport json\nimport os\nimport re\nimport sys\n")
    patcher = text[start:text.index("\nPY\n", start)]
    patcher = re.sub(r'\\([$`"\\\n])', lambda match: match[1], patcher)
    names = re.findall(r'os.environ\["(PATCH_[A-Z_]+)"\]', patcher)
    with tempfile.TemporaryDirectory() as raw:
        helper = Path(raw) / "helper.sh"
        helper.write_text('PUBLIC_ORIGIN=""\nPROVIDER_ORIGIN=""\nOPERATOR_ORIGIN=""\nDEPLOYMENT_CONFIG_JSON=""\n')
        env = {**os.environ, **dict.fromkeys(names, "")}
        env.update(PATCH_PUBLIC_ORIGIN="https://app.fixture.test:7443",
                   PATCH_PROVIDER_ORIGIN="https://partners.fixture.test:8443",
                   PATCH_OPERATOR_ORIGIN="https://staff.fixture.test:9443",
                   PATCH_DEPLOYMENT_CONFIG_JSON='{"workloads":{"ui-server":{"replicas":1}}}')
        result = subprocess.run(["python3", "-", str(helper), *([""] * 18), "restore-recovery-set", "/secure/set", "/secure/key", "restore-recovery-set"],
                                input=patcher, env=env, capture_output=True, text=True)
        assert result.returncode == 0, result.stderr
        body = helper.read_text()
        for name in ("PUBLIC_ORIGIN", "PROVIDER_ORIGIN", "OPERATOR_ORIGIN"):
            assert f'{name}="{env["PATCH_" + name]}"' in body
        for name, value in (("BOOTSTRAP_MODE", "restore-recovery-set"),
                            ("RECOVERY_SET_PATH", "/secure/set"),
                            ("CONFIGURATION_ARCHIVE_KEY_FILE", "/secure/key"),
                            ("CONFIRM", "restore-recovery-set")):
            assert f'{name}="{value}"' in body, (name, body)
        decoded = _bash('source "$HELPER"; printf "%s" "$DEPLOYMENT_CONFIG_JSON"', {"HELPER": str(helper)})
        assert decoded.returncode == 0, decoded.stderr
        assert json.loads(decoded.stdout) == json.loads(env["PATCH_DEPLOYMENT_CONFIG_JSON"])
    join = (SCRIPT_DIR / "join-cluster-nodes-from-devhost.sh").read_text()
    for name in ("PROVIDER_ORIGIN", "OPERATOR_ORIGIN"):
        assert f'{name} "${{{name}}}"' in join
    assert '"providerOrigin": provider_origin or None' in text
    assert '"operatorOrigin": operator_origin or None' in text


def _bash(script: str, env: dict[str, str] | None = None) -> subprocess.CompletedProcess[str]:
    merged = os.environ.copy()
    if env:
        merged.update(env)
    return subprocess.run(
        ["bash", "-lc", script],
        check=False,
        text=True,
        capture_output=True,
        env=merged,
    )


def test_architecture_preflight_and_scp_layout() -> None:
    setup = f'source "{COMMON_SH}"; ' + r'''
ssh() {
  case "$*" in
    *"amd-host uname -m") echo x86_64 ;;
    *"arm-host uname -m") echo aarch64 ;;
    *) printf '%s\n' "$*" ;;
  esac
}
scp() { printf '%s\n' "$*"; }
'''
    for arch, host in (("amd64", "amd-host"), ("arm64", "arm-host")):
        result = _bash(setup + f'TARGET_HOST_ALIASES={host}; require_target_host_architectures {arch}; '
                       f'stage_target_bundle_export /tmp/export {host} /tmp/zon-appliance-bundle-test 0.1.0 {arch}')
        assert result.returncode == 0, result.stderr
        assert f"{host}:/tmp/zon-appliance-bundle-test/appliance/0.1.0/{arch}/" in result.stdout
    mixed = _bash(setup + "TARGET_HOST_ALIASES=$'amd-host\\narm-host'; require_target_host_architectures amd64")
    assert mixed.returncode != 0
    assert "target arm-host is arm64, but build_flow.target_arch selects amd64" in mixed.stderr


def test_fresh_stage_requires_original_release_id() -> None:
    text = INSTALL_HELPER.read_text()
    start = text.index('if [[ "${EMBEDDED_ETCD_OPERATION}" != "preload" && ! -f "${STATE_DIR}/installed-state.json" && -f "${STATE_DIR}/cluster-bootstrap-state.json" ]]; then')
    gate = text[start:text.index("\nfi\n", start) + len("\nfi\n")]
    with tempfile.TemporaryDirectory() as raw:
        state = Path(raw) / "state"
        bundle = Path(raw) / "bundle"
        state.mkdir()
        bundle.mkdir()
        receipt = state / "cluster-bootstrap-state.json"
        receipt.write_text(json.dumps({"releaseId": "original", "bundleVersion": "0.1.0"}))
        manifest = bundle / "release-manifest.json"
        env = {"STATE_DIR": str(state), "BUNDLE_DIR": str(bundle), "EMBEDDED_ETCD_OPERATION": "stage"}
        for release_id, allowed in (("original", True), ("other-build", False), ("", False)):
            manifest.write_text(json.dumps({"releaseId": release_id, "bundleVersion": "0.1.0"}))
            result = _bash("set -e\n" + gate, env)
            assert (result.returncode == 0) == allowed, result.stderr
            if not allowed:
                assert "resume the original signed release" in result.stderr
        # Explicit approval permits only the exact same-version replacement
        # for an unfinished enrolled stage. Different releases, recovery
        # journals and finalized stages retain the original failure gate.
        ready = {"releaseId": "original", "bundleVersion": "0.1.0",
                 "topology": "embedded-etcd-v1", "phase": "server-ready"}
        for phase, version, operation, approval, pending, allowed in (
            ("server-ready", "0.1.0", "stage", "other-build", False, True),
            ("joined", "0.1.0", "stage", "other-build", False, True),
            ("server-ready", "0.1.1", "stage", "other-build", False, False),
            ("server-ready", "0.1.0", "stage", "wrong-build", False, False),
            ("server-ready", "0.1.0", "finalize", "other-build", False, False),
            ("finalized", "0.1.0", "stage", "other-build", False, False),
            ("server-ready", "0.1.0", "stage", "other-build", True, False),
        ):
            receipt.write_text(json.dumps({**ready, "phase": phase}))
            manifest.write_text(json.dumps({"releaseId": "other-build", "bundleVersion": version}))
            journal = state / "ha-backup.json"
            if pending:
                journal.write_text("{}")
            result = _bash("set -e\n" + gate, {**env, "EMBEDDED_ETCD_OPERATION": operation,
                                                   "STAGED_RELEASE_REPLACEMENT_ID": approval})
            assert (result.returncode == 0) == allowed, result.stderr
            if pending:
                journal.unlink()
        # An enrolled server may preload a signed successor candidate. Its
        # immutable enrollment is validated by zonctl rather than this
        # fresh-stage release-ID check.
        manifest.write_text(json.dumps({"releaseId": "other-build"}))
        result = _bash("set -e\n" + gate, {**env, "EMBEDDED_ETCD_OPERATION": "preload"})
        assert result.returncode == 0, result.stderr


def test_approved_staged_release_replacement() -> None:
    with tempfile.TemporaryDirectory() as raw:
        root = Path(raw)
        (root / "metadata").mkdir()
        (root / "metadata/build-publish.json").write_text(json.dumps({"releaseId": "verified-build"}))
        config = root / "install.json"
        command = f'source "{COMMON_SH}"; approved_staged_release_replacement "$CONFIG" "$RUN_DIR"'
        env = {"CONFIG": str(config), "RUN_DIR": str(root)}
        for transport, approval, allowed in (
            ("devhost_scp", "verified-build", True),
            ("devhost_scp", "other-build", False),
            ("distributor", "verified-build", False),
            ("devhost_scp", "", True),
        ):
            config.write_text(json.dumps({"install": {"bundle_transport": transport, "resume_staged_release_id": approval}}))
            result = _bash(command, env)
            assert (result.returncode == 0) == allowed, result.stderr
            if allowed:
                assert result.stdout.strip() == approval


def test_install_probe_reads_interrupted_finalization() -> None:
    text = RUN_INSTALL.with_name("common.sh").read_text()
    probe = text.split("target_upgrade_probe_python='", 1)[1].split("\n}))'", 1)[0] + "\n}))"
    with tempfile.TemporaryDirectory() as raw:
        state = Path(raw)
        (state / "cluster-bootstrap-state.json").write_text('{"phase":"server-ready"}')
        for operation, status, expected in (
            ("cluster-finalize", "in-progress", True),
            ("cluster-finalize", "completed", False),
            ("cluster-server-stage", "in-progress", False),
        ):
            (state / "transaction.json").write_text(json.dumps({"type": operation, "status": status}))
            result = subprocess.run(["python3", "-c", probe, raw], capture_output=True, text=True, check=True)
            data = json.loads(result.stdout)
            assert data["bootstrapPhase"] == "server-ready"
            assert data["finalizationInterrupted"] == expected


def test_resolve_install_image_pull_registry_disabled() -> None:
    with tempfile.TemporaryDirectory(prefix="image-pull-off-") as tmp:
        cfg = Path(tmp) / "install.yaml"
        cfg.write_text("install:\n  appliance_name: x\n  dns_zone: appliance.internal\n", encoding="utf-8")
        result = _bash(
            f'source "{COMMON_SH}"; resolve_install_image_pull_registry "{cfg}"; '
            'printf "%s\\n" "${IMAGE_PULL_REGISTRY}"'
        )
        assert result.returncode == 0, result.stderr
        assert result.stdout.strip() == ""


def test_resolve_install_image_pull_registry_from_env() -> None:
    with tempfile.TemporaryDirectory(prefix="image-pull-on-") as tmp:
        cfg = Path(tmp) / "install.yaml"
        cfg.write_text(
            "\n".join(
                [
                    "install:",
                    "  appliance_name: x",
                    "  dns_zone: appliance.internal",
                    "  image_pull_registry:",
                    "    registry_env: DEV_REGISTRY",
                    "    username_env: DEV_REGISTRY_USER",
                    "    token_env: DEV_REGISTRY_TOKEN",
                    "    tls_verify_env: DEV_REGISTRY_TLS_VERIFY",
                    "",
                ]
            ),
            encoding="utf-8",
        )
        result = _bash(
            f'source "{COMMON_SH}"; resolve_install_image_pull_registry "{cfg}"; '
            'printf "%s|%s|%s|%s|%s\\n" '
            '"${IMAGE_PULL_REGISTRY}" "${IMAGE_PULL_USERNAME_ENV}" '
            '"${IMAGE_PULL_TOKEN_ENV}" "${IMAGE_PULL_TLS_VERIFY_ENV}" '
            '"${IMAGE_PULL_PRESERVE_ENV}"',
            env={
                "DEV_REGISTRY": "192.168.1.153",
                "DEV_REGISTRY_USER": "admin",
                "DEV_REGISTRY_TOKEN": "tok",
                "DEV_REGISTRY_TLS_VERIFY": "false",
            },
        )
        assert result.returncode == 0, result.stderr
        assert (
            result.stdout.strip()
            == "192.168.1.153|DEV_REGISTRY_USER|DEV_REGISTRY_TOKEN|DEV_REGISTRY_TLS_VERIFY|"
            "DEV_REGISTRY_USER,DEV_REGISTRY_TOKEN,DEV_REGISTRY_TLS_VERIFY"
        )


def test_reject_literal_image_pull_registry() -> None:
    with tempfile.TemporaryDirectory(prefix="image-pull-literal-") as tmp:
        cfg = Path(tmp) / "install.yaml"
        cfg.write_text(
            "install:\n  image_pull_registry:\n    registry: 192.168.1.153\n",
            encoding="utf-8",
        )
        result = _bash(
            f'source "{COMMON_SH}"; reject_removed_install_image_pull_literal_registry "{cfg}"'
        )
        assert result.returncode != 0
        assert "registry_env" in result.stderr


def test_partial_image_pull_registry_fails() -> None:
    with tempfile.TemporaryDirectory(prefix="image-pull-partial-") as tmp:
        cfg = Path(tmp) / "install.yaml"
        cfg.write_text(
            "install:\n  image_pull_registry:\n    username_env: DEV_REGISTRY_USER\n",
            encoding="utf-8",
        )
        result = _bash(f'source "{COMMON_SH}"; resolve_install_image_pull_registry "{cfg}"')
        assert result.returncode != 0
        assert "registry_env is required" in result.stderr


def test_resolve_install_extra_tls_sans() -> None:
    with tempfile.TemporaryDirectory(prefix="tls-sans-") as tmp:
        cfg = Path(tmp) / "install.yaml"
        cfg.write_text(
            "install:\n  additional_tls_sans_csv: 192.168.1.101, demo.example\n",
            encoding="utf-8",
        )
        result = _bash(
            f'source "{COMMON_SH}"; resolve_install_extra_tls_sans "{cfg}"; '
            'printf "%s\\n" "${EXTRA_TLS_SANS}"'
        )
        assert result.returncode == 0, result.stderr
        assert result.stdout.strip() == "192.168.1.101 demo.example"


def test_resolve_install_bundle_transport_defaults_and_validates() -> None:
    with tempfile.TemporaryDirectory(prefix="bundle-transport-") as tmp:
        cfg = Path(tmp) / "install.yaml"
        cfg.write_text("install:\n  appliance_name: x\n", encoding="utf-8")
        result = _bash(
            f'source "{COMMON_SH}"; resolve_install_bundle_transport "{cfg}"'
        )
        assert result.returncode == 0, result.stderr
        assert result.stdout.strip() == "distributor"

        cfg.write_text("install:\n  bundle_transport: devhost_scp\n", encoding="utf-8")
        result = _bash(
            f'source "{COMMON_SH}"; resolve_install_bundle_transport "{cfg}"'
        )
        assert result.returncode == 0, result.stderr
        assert result.stdout.strip() == "devhost_scp"

        cfg.write_text("install:\n  bundle_transport: ftp\n", encoding="utf-8")
        result = _bash(
            f'source "{COMMON_SH}"; resolve_install_bundle_transport "{cfg}"'
        )
        assert result.returncode != 0
        assert "distributor or devhost_scp" in result.stderr


def test_resolve_target_bundle_export_dir_requires_signed_foundation_inputs() -> None:
    with tempfile.TemporaryDirectory(prefix="bundle-export-") as tmp:
        run_dir = Path(tmp)
        export_dir = run_dir / "artifacts" / "export"
        export_dir.mkdir(parents=True)
        for name in ("release-index.yaml", "release-signing.pub", "sha256sum.txt", "appliance-0.1.0-foundation.tar.gz"):
            (export_dir / name).write_text("x\n", encoding="utf-8")
        result = _bash(
            f'source "{COMMON_SH}"; resolve_target_bundle_export_dir "{run_dir}"'
        )
        assert result.returncode == 0, result.stderr
        assert result.stdout.strip() == str(export_dir)


def test_install_release_wires_image_pull_flags() -> None:
    text = INSTALL_HELPER.read_text(encoding="utf-8")
    assert 'IMAGE_PULL_REGISTRY="${IMAGE_PULL_REGISTRY:-}"' in text
    assert "--image-pull-registry" in text
    assert "--preserve-env=" in text
    assert "image-pull-registry:" in text
    assert "embedded-etcd upgrade preserves the existing image-pull registry" in text
    assert 'IMAGE_PULL_REGISTRY=""' in text


def test_install_release_has_explicit_embedded_etcd_lifecycle_modes() -> None:
    text = INSTALL_HELPER.read_text(encoding="utf-8")
    for want in (
        'EMBEDDED_ETCD_OPERATION="${EMBEDDED_ETCD_OPERATION:-}"',
        'APPLICATION_ONLY_REFRESH="${APPLICATION_ONLY_REFRESH:-0}"',
        'CLUSTER_INVENTORY_FILE="${CLUSTER_INVENTORY_FILE:-}"',
        'CLUSTER_SIGNER_FINGERPRINT="${CLUSTER_SIGNER_FINGERPRINT:-}"',
        "cluster-server-stage",
        'upgrade_args=(upgrade',
        '--application-only',
        "cluster-finalize",
        "SERVER_ENROLLMENT_FILE",
        "Embedded-etcd appliance finalization completed",
    ):
        assert want in text, want


def test_install_release_wires_recovery_restore_finalization() -> None:
    text = INSTALL_HELPER.read_text(encoding="utf-8")
    for want in (
        'BOOTSTRAP_MODE="${BOOTSTRAP_MODE:-fresh}"',
        'RECOVERY_SET_PATH="${RECOVERY_SET_PATH:-}"',
        'CONFIGURATION_ARCHIVE_KEY_FILE="${CONFIGURATION_ARCHIVE_KEY_FILE:-}"',
        'CONFIRM="${CONFIRM:-}"',
        "BOOTSTRAP_MODE=restore-recovery-set",
        "--bootstrap-mode restore-recovery-set",
        "--recovery-set",
        "--configuration-archive-key-file",
        "--confirm restore-recovery-set",
        "--acknowledge-data-loss",
    ):
        assert want in text, want


def test_install_release_has_no_legacy_single_host_or_join_path() -> None:
    text = INSTALL_HELPER.read_text(encoding="utf-8")
    assert "requires EMBEDDED_ETCD_OPERATION=stage, preload, upgrade, or finalize" in text
    for forbidden in (
        "JOIN_ENROLLMENT_FILE",
        "cluster-join",
        '"${ZONCTL}" install',
        "public fresh-install helper behavior",
    ):
        assert forbidden not in text, forbidden

    standalone = subprocess.run(
        ["bash", str(INSTALL_HELPER), "--appliance-name", "test-appliance"],
        check=False,
        text=True,
        capture_output=True,
        env=os.environ.copy(),
    )
    assert standalone.returncode == 2
    assert "requires EMBEDDED_ETCD_OPERATION=stage, preload, upgrade, or finalize" in standalone.stderr


def test_run_install_patches_image_pull_and_dns() -> None:
    text = RUN_INSTALL.read_text(encoding="utf-8")
    assert "resolve_install_image_pull_registry" in text
    assert "resolve_install_extra_tls_sans" in text
    assert "install.dns_zone" in text
    assert "IMAGE_PULL_REGISTRY" in text
    assert "DNS_ZONE" in text
    assert "EXTRA_TLS_SANS" in text
    assert "OUT_DIR" in text
    assert "--preserve-env=" in text
    assert "LOCAL_HELPER" in text
    assert "scp -q" in text
    assert "require_embedded_etcd_product_targets" in text
    assert 'EMBEDDED_ETCD_OPERATION="stage"' in text
    assert "--force-application-refresh" in text
    assert "--clean-reinstall-preserve-data" in text
    assert "--clean-reinstall-discard-data" in text
    assert "--force-data-loss" in text
    assert "--force-geo-data-loss" not in text
    cutover = (SCRIPT_DIR / "clean-reinstall.sh").read_text(encoding="utf-8")
    assert "--portable-recovery --keep-writers-fenced" in cutover
    assert "--recovery-data-only" not in cutover
    assert "--confirm portable-recovery-reset" in cutover
    assert "--configuration-archive-key-file" in cutover
    assert "--force-data-loss" not in cutover
    assert "run_clean_reinstall_recovery" in text
    assert 'BUNDLE_TRANSPORT=devhost_scp' in text
    assert 'PORTABLE_RECOVERY_PATH="${RECOVERY_SET_REMOTE}"' in text
    assert 'PORTABLE_RECOVERY_KEY_FILE="${RECOVERY_KEY_REMOTE}"' in text
    assert 'BOOTSTRAP_MODE="restore-recovery-set"' in text
    assert "target has a pending portable clean reinstall" in text
    assert "could not read the target lifecycle receipts" in text
    assert "target is already clean; proceeding with fresh install" in text
    assert "target-clean-reinstall-discard-reset-${node_name}.log" in text
    assert "appliance data discarded after explicit clean-reinstall-discard-data request" in text
    assert "finalized embedded-etcd bootstrap receipt but no installed receipt" in text
    fresh_resume = text.split('elif [[ "${target_bootstrap_phase}" == "server-ready" ]]; then', 1)[1].split('elif [[ "${target_bootstrap_phase}" == "finalized"', 1)[0]
    assert 'EMBEDDED_ETCD_OPERATION="stage"' in fresh_resume
    assert 'if [[ "${target_finalization_interrupted}" == "true" && -z "${STAGED_RELEASE_REPLACEMENT_ID}" ]]' in fresh_resume
    assert 'EMBEDDED_ETCD_OPERATION="finalize"' in fresh_resume
    join_text = (SCRIPT_DIR / "join-cluster-nodes-from-devhost.sh").read_text(encoding="utf-8")
    assert 'PORTABLE_RECOVERY_PATH="${RECOVERY_SET_REMOTE}"' in join_text
    assert 'PORTABLE_RECOVERY_KEY_FILE="${RECOVERY_KEY_REMOTE}"' in join_text
    assert "clean_reinstall_finish" in join_text
    assert 'CONFIGURATION_ARCHIVE_KEY_FILE "${PORTABLE_RECOVERY_KEY_FILE}"' in join_text
    assert "RECOVERY_CONFIGURATION_ENDPOINT" not in text
    assert "RECOVERY_CONFIGURATION_TOKEN_FILE" not in text
    assert "RECOVERY_CONFIGURATION_ARCHIVE_KEY_FILE" not in text
    assert "application refresh requested for installed release" in text
    assert "EMBEDDED_ETCD_OPERATION preload" in text
    assert text.index("target-application-preload-") < text.index('if ! run_ssh_logged "${TARGET_HOST}" "${install_log}"')
    assert 'APPLICATION_ONLY_REFRESH="1"' in text
    assert 'set_assign(text, \\\"APPLICATION_ONLY_REFRESH\\\"' in text
    assert "embedded-etcd upgrade preserves the target image-pull registry" in text
    assert 'IMAGE_PULL_USERNAME_ENV=""' in text
    for setting in (
        "PUBLIC_ORIGIN",
        "CHANNEL_INTEGRATION_ORIGIN",
        "TLS_TERMINATION",
        "TLS_SECRET_NAME",
        "CHANNEL_INTEGRATION_RUNTIME_FILE",
        "CLOUDFLARE_TUNNEL_TOKEN_FILE",
        "TLS_CERT_FILE",
        "TLS_KEY_FILE",
        "GEO_SNAPSHOT_ENABLED",
        "GEO_SNAPSHOT_ENDPOINT",
        "GEO_SNAPSHOT_BUCKET",
        "GEO_SNAPSHOT_REGION",
        "GEO_SNAPSHOT_PREFIX",
        "GEO_SNAPSHOT_CONSUMER",
        "GEO_SNAPSHOT_SYNC_INTERVAL",
        "GEO_SNAPSHOT_CREDENTIALS_FILE",
    ):
        assert f'set_assign(text, \\\"{setting}\\\"' in text
    assert "uploading protected channel integration runtime" in text
    assert "uploading protected Cloudflare tunnel token" in text
    for env_name in (
        "PATCH_PUBLIC_ORIGIN",
        "PATCH_CHANNEL_INTEGRATION_ORIGIN",
        "PATCH_TLS_TERMINATION",
        "PATCH_TLS_SECRET_NAME",
        "PATCH_CHANNEL_INTEGRATION_RUNTIME_FILE",
        "PATCH_CLOUDFLARE_TUNNEL_TOKEN_FILE",
        "PATCH_TLS_CERT_FILE",
        "PATCH_TLS_KEY_FILE",
        "PATCH_GEO_SNAPSHOT_ENABLED",
        "PATCH_GEO_SNAPSHOT_ENDPOINT",
        "PATCH_GEO_SNAPSHOT_BUCKET",
        "PATCH_GEO_SNAPSHOT_REGION",
        "PATCH_GEO_SNAPSHOT_PREFIX",
        "PATCH_GEO_SNAPSHOT_CONSUMER",
        "PATCH_GEO_SNAPSHOT_SYNC_INTERVAL",
        "PATCH_GEO_SNAPSHOT_CREDENTIALS_FILE",
    ):
        assert f'os.environ[\\\"{env_name}\\\"]' in text
    assert "installedReleaseId" in text
    assert "CANDIDATE_RELEASE_ID" in text
    assert "same-version refresh" in text
    # Patched into the downloaded helper on the target (escaped inside remote_cmd).
    assert 'set_assign(text, \\"IMAGE_PULL_REGISTRY\\"' in text
    assert 'set_assign(text, \\"DNS_ZONE\\"' in text
    assert 'set_assign(text, \\"EXTRA_TLS_SANS\\"' in text
    assert 'set_assign(text, \\"OUT_DIR\\"' in text
    # The install metadata writer records the operation and both release IDs.
    assert ") = sys.argv[1:]" in text


def test_existing_install_requires_qualified_migration() -> None:
    text = RUN_INSTALL.read_text(encoding="utf-8")
    assert "factory-reset --confirm yes --acknowledge-data-loss --force-data-loss" not in text
    # Cloud devhost_scp cleanup removes only its run-scoped temporary bundle;
    # it must not turn the existing-install gate into a factory reset.
    assert "cleanup_target_bundle_export" in text
    assert "REMOTE_BUNDLE_ROOT" in text
    assert "will not factory-reset it" in text
    assert "qualified migration/recovery workflow" in text


def test_resume_gate_is_escaped_inside_generated_remote_command() -> None:
    """The remote command is an outer double-quoted shell string."""
    text = RUN_INSTALL.read_text(encoding="utf-8")
    assert (
        r'if [[ \"\${embedded_etcd_operation}\" == \"stage\" || \"\${embedded_etcd_operation}\" == \"upgrade\" || \"\${embedded_etcd_operation}\" == \"finalize\" ]] && printf '
        r"'%s\\n' ${quoted_sudo_password} | sudo -S -p '' test -f "
        r'\"$(default_appliance_state_dir)/cluster-bootstrap-state.json\"; then'
    ) in text
    assert r'echo \"resuming an existing embedded-etcd lifecycle operation: \${embedded_etcd_operation}\"' in text


def test_helper_patch_assign_roundtrip() -> None:
    """Mirror the Python patcher used on the target for install knobs."""
    with tempfile.TemporaryDirectory(prefix="helper-patch-") as tmp:
        helper = Path(tmp) / "install-release.sh"
        helper.write_text(
            "\n".join(
                [
                    'DNS_ZONE="appliance.internal"',
                    'EXTRA_TLS_SANS=""',
                    'OUT_DIR=""',
                    'IMAGE_PULL_REGISTRY=""',
                    'IMAGE_PULL_USERNAME_ENV=""',
                    'IMAGE_PULL_TOKEN_ENV=""',
                    'IMAGE_PULL_TLS_VERIFY_ENV=""',
                    "",
                ]
            ),
            encoding="utf-8",
        )
        patched = subprocess.run(
            [
                "python3",
                "-",
                str(helper),
                "https://192.168.1.153/api/v1/files",
                "tok",
                "1",
                "0.1.0",
                "appliance",
                "lab.internal",
                "192.168.1.101",
                "/tmp/appliance-0.1.0",
                "192.168.1.153",
                "DEV_REGISTRY_USER",
                "DEV_REGISTRY_TOKEN",
                "DEV_REGISTRY_TLS_VERIFY",
            ],
            input="\n".join(
                [
                    "from pathlib import Path",
                    "import json",
                    "import re",
                    "import sys",
                    "",
                    "(",
                    "    path,",
                    "    base_url,",
                    "    bearer,",
                    "    tls_insecure,",
                    "    version,",
                    "    prefix,",
                    "    dns_zone,",
                    "    extra_tls_sans,",
                    "    out_dir,",
                    "    image_pull_registry,",
                    "    image_pull_username_env,",
                    "    image_pull_token_env,",
                    "    image_pull_tls_verify_env,",
                    ") = sys.argv[1:14]",
                    'text = Path(path).read_text(encoding="utf-8")',
                    "",
                    "def set_assign(text, name, value):",
                    "    pat = re.compile(r\"^\" + re.escape(name) + r\"=.*$\", re.M)",
                    '    repl = f"{name}={json.dumps(value)}"',
                    "    if pat.search(text):",
                    "        return pat.sub(repl, text, count=1)",
                    '    return text + ("" if text.endswith("\\n") else "\\n") + repl + "\\n"',
                    "",
                    'text = set_assign(text, "DNS_ZONE", dns_zone)',
                    'text = set_assign(text, "EXTRA_TLS_SANS", extra_tls_sans)',
                    'text = set_assign(text, "OUT_DIR", out_dir)',
                    'text = set_assign(text, "IMAGE_PULL_REGISTRY", image_pull_registry)',
                    'text = set_assign(text, "IMAGE_PULL_USERNAME_ENV", image_pull_username_env)',
                    'text = set_assign(text, "IMAGE_PULL_TOKEN_ENV", image_pull_token_env)',
                    'text = set_assign(text, "IMAGE_PULL_TLS_VERIFY_ENV", image_pull_tls_verify_env)',
                    'Path(path).write_text(text, encoding="utf-8")',
                    "",
                ]
            ),
            check=False,
            text=True,
            capture_output=True,
        )
        assert patched.returncode == 0, patched.stderr
        body = helper.read_text(encoding="utf-8")
        assert 'DNS_ZONE="lab.internal"' in body
        assert 'EXTRA_TLS_SANS="192.168.1.101"' in body
        assert 'OUT_DIR="/tmp/appliance-0.1.0"' in body
        assert 'IMAGE_PULL_REGISTRY="192.168.1.153"' in body
        assert 'IMAGE_PULL_USERNAME_ENV="DEV_REGISTRY_USER"' in body
        assert 'IMAGE_PULL_TOKEN_ENV="DEV_REGISTRY_TOKEN"' in body
        assert 'IMAGE_PULL_TLS_VERIFY_ENV="DEV_REGISTRY_TLS_VERIFY"' in body


def test_deployment_config_json() -> None:
    with tempfile.TemporaryDirectory() as raw:
        config = Path(raw) / "install.yaml"
        config.write_text("install:\n  appliance_profile: application-core\n  deployment:\n    environment: lan\n    workloads:\n      ui-server:\n        replicas: 1\n")
        result = _bash(f'source "{COMMON_SH}"; deployment_config_json "$CONFIG"', {"CONFIG": str(config)})
        assert result.returncode == 0, result.stderr
        assert json.loads(result.stdout) == {"environment": "lan", "workloads": {"ui-server": {"replicas": 1}}}
        config.write_text("install:\n  deployment:\n    profile: cnpg-postgres-v1\n    messaging:\n      mode: clustered\n    blob_storage:\n      mode: distributed\n      storage_size: 100Gi\n    workloads:\n      controlplane:\n        replicas: 2\n")
        result = _bash(f'source "{COMMON_SH}"; deployment_config_json "$CONFIG"', {"CONFIG": str(config)})
        assert result.returncode == 0, result.stderr
        assert json.loads(result.stdout) == {
            "profile": "cnpg-postgres-v1",
            "messaging": {"mode": "clustered"},
            "blob_storage": {"mode": "distributed", "storage_size": "100Gi"},
            "workloads": {"controlplane": {"replicas": 2}},
        }
        config.write_text("install:\n  appliance_profile: core\n")
        result = _bash(f'source "{COMMON_SH}"; deployment_config_json "$CONFIG"', {"CONFIG": str(config)})
        assert result.returncode == 0 and not result.stdout, result.stderr
        config.write_text("install:\n  deployment: invalid\n")
        result = _bash(f'source "{COMMON_SH}"; deployment_config_json "$CONFIG"', {"CONFIG": str(config)})
        assert result.returncode != 0



def test_deployment_policy_inherited_from_receipt() -> None:
    with tempfile.TemporaryDirectory() as raw:
        receipt = Path(raw) / "receipt.json"
        deployment = {"profile": "cnpg-postgres-v1", "messaging": {"mode": "clustered"},
                      "workloads": {"ui-server": {"replicas": 2}}}
        receipt.write_text(json.dumps({"installedDeployment": deployment}))
        for requested, want in (("", deployment), ('{"workloads":{}}', {"workloads": {}})):
            result = _bash(f'source "{COMMON_SH}"; deployment_config_for_receipt "$REQUESTED" "$RECEIPT"',
                           {"REQUESTED": requested, "RECEIPT": str(receipt)})
            assert result.returncode == 0, result.stderr
            assert json.loads(result.stdout) == want
        receipt.write_text('{"installedDeployment":null}')
        result = _bash(f'source "{COMMON_SH}"; deployment_config_for_receipt "" "$RECEIPT"',
                       {"RECEIPT": str(receipt)})
        assert result.returncode == 0 and not result.stdout


def test_standalone_retained_discard_receipt() -> None:
    with tempfile.TemporaryDirectory() as raw:
        receipt = Path(raw) / "receipt.json"
        for nodes, availability, messaging, blob, expected in (
            (1, "standard", "standalone", "standalone", "true"),
            (3, "standard", "standalone", "standalone", "false"),
            (1, "ha", "standalone", "standalone", "false"),
            (1, "standard", "clustered", "standalone", "false"),
            (1, "standard", "standalone", "distributed", "false"),
        ):
            receipt.write_text(json.dumps({
                "installedClusterTopology": "embedded-etcd-v1",
                "installedClusterNodeCount": nodes,
                "installedDeployment": {"availability": availability, "messaging": {"mode": messaging}, "blob_storage": {"mode": blob}},
            }))
            result = _bash(f'source "{COMMON_SH}"; standalone_retained_discard_allowed "$RECEIPT"', {"RECEIPT": str(receipt)})
            assert result.returncode == 0, result.stderr
            assert result.stdout.strip() == expected
        receipt.write_text('{"preparedInfrastructurePolicy":"nats:2Gi"}')
        result = _bash(f'source "{COMMON_SH}"; standalone_retained_discard_allowed "$RECEIPT"', {"RECEIPT": str(receipt)})
        assert result.returncode == 0 and result.stdout.strip() == "false", result.stderr


def test_coordinated_application_preload_peer_order() -> None:
    text = RUN_INSTALL.read_text()
    start = text.index("# Every enrolled server must have")
    block = text[start:text.index("\nstage_bundle_for_target\n", start)]
    setup = f'source "{COMMON_SH}"; ' + r"""
set -euo pipefail
exec 3>&1
stage_target_bundle_export() { echo "stage:$2"; }
cleanup_target_bundle_export() { echo "cleanup:$1" >&3; }
target_node_name_for_alias() { echo "$1"; }
scp() { :; }
run_ssh_logged() {
  printf 'preload:%s %s\n' "$1" "$3"
  [[ "$1" != "${FAIL_PEER:-}" ]]
}
log() { :; }
BUNDLE_TRANSPORT=devhost_scp
BUNDLE_EXPORT_DIR=/tmp/export
REMOTE_BUNDLE_ROOT=/tmp/bundle
RELEASE_VERSION=1.0.0
RELEASE_ARCH=amd64
BASE_URL=file:///tmp/bundle
BEARER_TOKEN=''
TLS_INSECURE=0
PATH_PREFIX=appliance
DNS_ZONE=fixture.internal
OUT_DIR=/tmp/extracted
DEPLOYMENT_CONFIG_JSON='{"profile":"cnpg-postgres-v1"}'
AUTH_SERVICE_OTP_DELIVERY_MODE=event
RUN_DIR=/tmp/run
LOCAL_HELPER=/tmp/helper.sh
SCRIPT_PATH=/tmp/remote-helper.sh
CLUSTER_INVENTORY_LOCAL=/tmp/inventory.json
CLUSTER_INVENTORY_REMOTE=/tmp/remote-inventory.json
APPLIANCE_NAME=fixture
APPLIANCE_PROFILE=application-core
target_sudo_password=fixture
quoted_sudo_password=fixture
EMBEDDED_ETCD_OPERATION=upgrade
"""
    peers = "server-b\nserver-c"
    result = _bash(setup + block, {"TARGET_PEER_SERVER_ALIASES": peers})
    assert result.returncode == 0, result.stderr
    lines = result.stdout.splitlines()
    assert lines[0] == "stage:server-b" and lines[2] == "cleanup:server-b"
    assert lines[3] == "stage:server-c" and lines[5] == "cleanup:server-c"
    for node, line in (("server-b", lines[1]), ("server-c", lines[4])):
        assert line.startswith(f"preload:{node} ")
        assert "EMBEDDED_ETCD_OPERATION=" in line and "preload" in line and f"NODE_NAME={node}" in line
    single = _bash(setup + block, {"TARGET_PEER_SERVER_ALIASES": ""})
    assert single.returncode == 0 and single.stdout == "", single.stderr
    failed = _bash(setup + block, {"TARGET_PEER_SERVER_ALIASES": peers, "FAIL_PEER": "server-b"})
    assert failed.returncode != 0 and "cleanup:server-b" in failed.stdout and "stage:server-c" not in failed.stdout

def test_ingress_replica_policy_and_protected_token() -> None:
    for deployment, nodes, expected in (
        ("", 1, 1), ("{}", 3, 1),
        ('{"availability":"ha"}', 3, 3),
        ('{"availability":"ha","ingress":{"replicas":2}}', 3, 2),
        ('{"ingress":{"replicas":1}}', 3, 1),
    ):
        result = _bash(f'source "{COMMON_SH}"; deployment_ingress_replica_count "$DEPLOYMENT" "$NODES"',
                       {"DEPLOYMENT": deployment, "NODES": str(nodes)})
        assert result.returncode == 0 and int(result.stdout) == expected, result.stderr
    bad = _bash(f'source "{COMMON_SH}"; deployment_ingress_replica_count "$DEPLOYMENT" 1',
                {"DEPLOYMENT": '{"ingress":{"replicas":3}}'})
    assert bad.returncode != 0
    with tempfile.TemporaryDirectory() as raw:
        token_file = Path(raw) / "token"
        token_file.write_text("fixture-tunnel-token")
        result = _bash(f'source "{COMMON_SH}"; ' + r"""
ssh() {
  [[ "$*" != *fixture-tunnel-token* ]] || return 1
  [[ "$*" == *'umask 077'* ]] || return 1
  [[ "$(cat)" == fixture-tunnel-token ]] || return 1
  printf '%s\n' /tmp/zon-cloudflared-token.Abc12345
}
stage_cloudflare_token fixture "$TOKEN_FILE"
""", {"TOKEN_FILE": str(token_file)})
        assert result.returncode == 0, result.stderr
        assert result.stdout.strip() == "/tmp/zon-cloudflared-token.Abc12345"


def main() -> None:
    test_standalone_retained_discard_receipt()
    test_deployment_config_json()
    test_ingress_replica_policy_and_protected_token()
    test_deployment_policy_inherited_from_receipt()
    test_coordinated_application_preload_peer_order()
    test_origin_config_validation_and_lifecycle_arguments()
    test_real_target_patcher_preserves_audience_origins_and_metadata()
    test_architecture_preflight_and_scp_layout()
    test_fresh_stage_requires_original_release_id()
    test_approved_staged_release_replacement()
    test_install_probe_reads_interrupted_finalization()
    test_resolve_install_image_pull_registry_disabled()
    test_resolve_install_image_pull_registry_from_env()
    test_reject_literal_image_pull_registry()
    test_partial_image_pull_registry_fails()
    test_resolve_install_extra_tls_sans()
    test_install_release_wires_image_pull_flags()
    test_install_release_has_explicit_embedded_etcd_lifecycle_modes()
    test_install_release_has_no_legacy_single_host_or_join_path()
    test_run_install_patches_image_pull_and_dns()
    test_existing_install_requires_qualified_migration()
    test_resume_gate_is_escaped_inside_generated_remote_command()
    test_helper_patch_assign_roundtrip()
    print("install public helper config tests passed")


if __name__ == "__main__":
    main()
