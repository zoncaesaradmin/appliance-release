#!/usr/bin/env python3
"""Tests for the one- or three-server embedded-etcd target inventory."""

from __future__ import annotations

import os
import subprocess
from pathlib import Path

COMMON_SH = Path(__file__).resolve().parent / "common.sh"


def _bash(script: str) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        ["bash", "-lc", script],
        check=False,
        text=True,
        capture_output=True,
        env=os.environ.copy(),
    )


def _parse(tmp: Path, body: str, extra: str = "") -> subprocess.CompletedProcess[str]:
    cfg = tmp / "devhost.yaml"
    cfg.write_text(body, encoding="utf-8")
    return _bash(
        f'source "{COMMON_SH}"; parse_target_host_cluster "{cfg}"; {extra}'
    )


def test_one_and_three_servers_are_implicit() -> None:
    import tempfile

    with tempfile.TemporaryDirectory(prefix="target-server-inventory-") as tmp:
        result = _parse(
            Path(tmp),
            "target_host:\n  alias: zonsys@192.168.1.151,zonsys@192.168.1.152,zonsys@192.168.1.153\n",
            'printf "%s|%s|%s|%s\\n" "${TARGET_HOST}" "${TARGET_BOOTSTRAP_HOST}" '
            '"${TARGET_SERVER_COUNT}" "${TARGET_CLUSTER_KIND}"',
        )
        assert result.returncode == 0, result.stderr + result.stdout
        assert result.stdout.strip() == "zonsys@192.168.1.151|zonsys@192.168.1.151|3|multi-server-etcd"
        result = _parse(
            Path(tmp),
            "target_host:\n  alias: zonsys@192.168.1.151\n",
            'printf "%s|%s|%s\\n" "${TARGET_SERVER_COUNT}" "${TARGET_CLUSTER_KIND}" "${TARGET_PEER_SERVER_ALIASES}"',
        )
        assert result.returncode == 0, result.stderr + result.stdout
        assert result.stdout.strip() == "1|single-server-etcd|"


def test_reject_two_server_inventory() -> None:
    import tempfile

    with tempfile.TemporaryDirectory(prefix="target-two-server-") as tmp:
        result = _parse(
            Path(tmp),
            "target_host:\n  alias: zonsys@192.168.1.151,zonsys@192.168.1.152\n",
        )
        assert result.returncode != 0
        assert "exactly one or three active server targets" in result.stderr


def test_reject_obsolete_roles() -> None:
    import tempfile

    with tempfile.TemporaryDirectory(prefix="target-obsolete-roles-") as tmp:
        result = _parse(
            Path(tmp),
            "target_host:\n  alias: a@10.0.0.1,a@10.0.0.2,a@10.0.0.3\n"
            "  roles: prime,prime,prime\n",
        )
        assert result.returncode != 0
        assert "target_host.roles is obsolete" in result.stderr


def test_product_runner_requires_one_or_three_active_servers() -> None:
    import tempfile

    with tempfile.TemporaryDirectory(prefix="target-product-topology-") as tmp:
        result = _parse(
            Path(tmp),
            "target_host:\n  alias: a@10.0.0.1,a@10.0.0.2,a@10.0.0.3\n",
            "require_embedded_etcd_product_targets",
        )
        assert result.returncode == 0, result.stderr + result.stdout

        result = _parse(
            Path(tmp),
            "target_host:\n  alias: a@10.0.0.1\n",
            "require_embedded_etcd_product_targets",
        )
        assert result.returncode == 0, result.stderr + result.stdout
        result = _parse(
            Path(tmp),
            "target_host:\n  alias: a@10.0.0.1,a@10.0.0.2\n",
            "require_embedded_etcd_product_targets",
        )
        assert result.returncode != 0
        assert "exactly one or three active server targets" in result.stderr


def test_inventory_is_direct_and_host_portable() -> None:
    import json
    import tempfile

    with tempfile.TemporaryDirectory(prefix="target-ha-inventory-") as tmp:
        inventory = Path(tmp) / "inventory.json"
        result = _parse(
            Path(tmp),
            "target_host:\n  alias: a@10.0.0.1,a@10.0.0.2,a@10.0.0.3\n",
            f'write_embedded_etcd_inventory "{inventory}"',
        )
        assert result.returncode == 0, result.stderr + result.stdout
        payload = json.loads(inventory.read_text(encoding="utf-8"))
        assert payload == {
            "topology": "embedded-etcd-v1",
            "bootstrapNode": "10-0-0-1",
            "nodes": [
                {"name": "10-0-0-1", "address": "10.0.0.1"},
                {"name": "10-0-0-2", "address": "10.0.0.2"},
                {"name": "10-0-0-3", "address": "10.0.0.3"},
            ],
        }


def test_single_server_inventory_is_direct_and_host_portable() -> None:
    import json
    import tempfile

    with tempfile.TemporaryDirectory(prefix="target-single-server-inventory-") as tmp:
        inventory = Path(tmp) / "inventory.json"
        result = _parse(
            Path(tmp),
            "target_host:\n  alias: a@10.0.0.1\n",
            f'write_embedded_etcd_inventory "{inventory}"',
        )
        assert result.returncode == 0, result.stderr + result.stdout
        assert json.loads(inventory.read_text(encoding="utf-8")) == {
            "topology": "embedded-etcd-v1",
            "bootstrapNode": "10-0-0-1",
            "nodes": [{"name": "10-0-0-1", "address": "10.0.0.1"}],
        }


def test_cloud_inventory_uses_target_local_address_for_identity() -> None:
    """A public EC2 SSH alias must not become the local node identity."""

    import json
    import tempfile

    with tempfile.TemporaryDirectory(prefix="target-cloud-inventory-") as tmp:
        root = Path(tmp)
        fake_bin = root / "bin"
        fake_bin.mkdir()
        fake_ssh = fake_bin / "ssh"
        fake_ssh.write_text(
            "#!/usr/bin/env bash\n"
            "printf '%s\\n' '2: eth0    inet 172.31.13.84/20 scope global eth0'\n",
            encoding="utf-8",
        )
        fake_ssh.chmod(0o755)
        inventory = root / "inventory.json"
        result = _parse(
            root,
            "target_host:\n  alias: ubuntu@3.110.123.46\n",
            f'PATH="{fake_bin}:$PATH"; TARGET_REMOTE_ADDRESS_DISCOVERY=true; '
            f'write_embedded_etcd_inventory "{inventory}"',
        )
        assert result.returncode == 0, result.stderr + result.stdout
        assert json.loads(inventory.read_text(encoding="utf-8")) == {
            "topology": "embedded-etcd-v1",
            "bootstrapNode": "172-31-13-84",
            "nodes": [
                {"name": "172-31-13-84", "address": "172.31.13.84"}
            ],
        }


def test_inventory_ignores_cni_address_after_k3s_start() -> None:
    """K3s CNI addresses must not replace the host route source."""

    import json
    import tempfile

    with tempfile.TemporaryDirectory(prefix="target-cni-inventory-") as tmp:
        root = Path(tmp)
        fake_bin = root / "bin"
        fake_bin.mkdir()
        fake_ssh = fake_bin / "ssh"
        fake_ssh.write_text(
            "#!/usr/bin/env bash\n"
            "case \"$*\" in\n"
            "  *'ip -4 route get 192.168.1.155'*) printf '%s\\n' 'local 192.168.1.155 dev lo src 192.168.1.155' ;;\n"
            "  *'ip -4 route get 1.1.1.1'*) printf '%s\\n' '1.1.1.1 via 192.168.1.1 dev eth0 src 192.168.1.155' ;;\n"
            "  *) printf '%s\\n' '2: cni0    inet 10.44.0.0/16 scope global cni0' '3: eth0    inet 192.168.1.155/24 scope global eth0' ;;\n"
            "esac\n",
            encoding="utf-8",
        )
        fake_ssh.chmod(0o755)
        inventory = root / "inventory.json"
        result = _parse(
            root,
            "target_host:\n  alias: zonsys@192.168.1.155\n",
            f'PATH="{fake_bin}:$PATH"; TARGET_REMOTE_ADDRESS_DISCOVERY=true; '
            f'write_embedded_etcd_inventory "{inventory}"',
        )
        assert result.returncode == 0, result.stderr + result.stdout
        assert json.loads(inventory.read_text(encoding="utf-8"))["nodes"] == [
            {"name": "192-168-1-155", "address": "192.168.1.155"}
        ]


def test_node_name_from_ipv4_alias() -> None:
    result = _bash(
        f'source "{COMMON_SH}"; target_node_name_from_alias zonsys@192.168.1.152'
    )
    assert result.returncode == 0, result.stderr
    assert result.stdout.strip() == "192-168-1-152"


def test_append_cluster_alias_tls_sans() -> None:
    import tempfile

    with tempfile.TemporaryDirectory(prefix="target-sans-") as tmp:
        result = _parse(
            Path(tmp),
            "target_host:\n  alias: zonsys@192.168.1.151,zonsys@192.168.1.152,zonsys@192.168.1.153\n",
            'EXTRA_TLS_SANS="demo.example"; append_cluster_alias_tls_sans; '
            'printf "%s\\n" "${EXTRA_TLS_SANS}"',
        )
        assert result.returncode == 0, result.stderr + result.stdout
        parts = result.stdout.strip().split()
        assert "demo.example" in parts
        assert "192.168.1.151" in parts
        assert "192.168.1.152" in parts


def test_stage_plan_rejects_two_server_layout() -> None:
    import tempfile

    with tempfile.TemporaryDirectory(prefix="target-plan-") as tmp:
        result = _parse(
            Path(tmp),
            "target_host:\n  alias: zonsys@192.168.1.151,zonsys@192.168.1.152\n",
            "emit_embedded_etcd_stage_plan",
        )
        assert result.returncode != 0
        assert "requires exactly one or three active server targets" in result.stderr


def test_three_server_join_plan() -> None:
    import tempfile

    with tempfile.TemporaryDirectory(prefix="target-ha-plan-") as tmp:
        result = _parse(
            Path(tmp),
            "target_host:\n  alias: a@10.0.0.1,a@10.0.0.2,a@10.0.0.3\n",
            "emit_embedded_etcd_stage_plan",
        )
        assert result.returncode == 0, result.stderr + result.stdout
        out = result.stdout
        assert "kind=multi-server-etcd" in out
        assert "server-stage node=10-0-0-2 host=a@10.0.0.2" in out
        assert "server-stage node=10-0-0-3 host=a@10.0.0.3" in out
        assert "cluster-finalize host=a@10.0.0.1" in out


def test_single_server_finalize_plan() -> None:
    import tempfile

    with tempfile.TemporaryDirectory(prefix="target-single-server-plan-") as tmp:
        result = _parse(
            Path(tmp),
            "target_host:\n  alias: a@10.0.0.1\n",
            "emit_embedded_etcd_stage_plan",
        )
        assert result.returncode == 0, result.stderr + result.stdout
        out = result.stdout
        assert "kind=single-server-etcd" in out
        assert "server-stage node=" not in out
        assert "cluster-finalize host=a@10.0.0.1" in out


def test_snapshot_newline_list_survives_stdin_drain() -> None:
    result = _bash(
        f'source "{COMMON_SH}"; '
        'snapshot_newline_list $\'a@10.0.0.2\\na@10.0.0.3\\n\' items; '
        '{ cat >/dev/null; printf "%s," "${items[@]}"; } <<< $\'stolen\\n\''
    )
    assert result.returncode == 0, result.stderr + result.stdout
    assert result.stdout.strip() == "a@10.0.0.2,a@10.0.0.3,"


def test_run_ssh_captured_does_not_consume_stdin() -> None:
    import tempfile

    with tempfile.TemporaryDirectory(prefix="target-protected-ssh-") as raw:
        root = Path(raw)
        ssh = root / "ssh"
        ssh.write_text('#!/bin/bash\n[[ "$*" != *fixture-secret* ]] || exit 2\ncat\n')
        ssh.chmod(0o755)
        for timeout in ("0", "10"):
            result = subprocess.run(
                ["bash", "-c", '''source "$1"
while IFS= read -r alias; do
  run_ssh_captured "$alias" "$2/$alias.log" "echo fixture-secret" || exit
  printf '%s\\n' "$alias"
done''', "fixture", str(COMMON_SH), str(root)],
                env={**os.environ, "PATH": f"{root}:{os.environ['PATH']}",
                     "RUN_SSH_CAPTURED_TIMEOUT_SEC": timeout},
                input="first\nsecond\n", text=True, capture_output=True, timeout=15,
            )
            assert result.returncode == 0 and result.stdout == "first\nsecond\n", result
            for alias in ("first", "second"):
                assert (root / f"{alias}.log").read_text() == "echo fixture-secret\n"


def test_protected_ssh_receiver_preserves_program_umask() -> None:
    result = subprocess.run(
        ["bash", "-c", '''source "$1"
umask 022
bash -c "$(protected_ssh_receiver plain)" <<'PROGRAM'
umask
python3 -c 'import os, stat, sys; print(oct(stat.S_IMODE(os.stat(sys.argv[1]).st_mode)))' "$0"
PROGRAM''', "fixture", str(COMMON_SH)],
        text=True, capture_output=True, timeout=15,
    )
    assert result.returncode == 0, result.stderr
    assert result.stdout.splitlines() == ["0022", "0o600"], result


def test_verify_target_probes_every_server_ip() -> None:
    script = Path(__file__).resolve().parent / "verify-target.sh"
    text = script.read_text(encoding="utf-8")
    for want in (
        "cluster-etcd",
        "cluster-api",
        "cluster-https",
        "probe_k3s_api_ip",
        "probe_server_https_ip",
        "/readyz",
        "cluster-ha-check",
        "--pack-dir",
        "replicated ingress is not selected",
        "ingress_replica_count",
        "cloudflare-connectors.log",
    ):
        assert want in text, want
    common = COMMON_SH.read_text(encoding="utf-8")
    assert "default_release_run_dir" in common
    assert "%s-%s" in common
    assert "Path(out_path).parent.mkdir(parents=True, exist_ok=True)" in text
    assert "https://${ip}:6443/readyz" in common
    assert "401|403" in common


def test_join_script_exists() -> None:
    script = Path(__file__).resolve().parent / "join-cluster-nodes-from-devhost.sh"
    text = script.read_text(encoding="utf-8")
    for want in (
        "snapshot_newline_list",
        "</dev/null",
        "run_embedded_etcd_flow",
        "cluster-server-enrollment-create",
        "EMBEDDED_ETCD_OPERATION stage",
        "EMBEDDED_ETCD_OPERATION finalize",
        "target-embedded-etcd-enrollment-mode-",
        "chmod 0600 \"${enrollment_local}\"",
        "peer_cleanup=",
        "trap \\\"${peer_cleanup}\\\" EXIT",
        "require_embedded_etcd_product_targets",
        "emit_embedded_etcd_stage_plan",
    ):
        assert want in text, want
    for forbidden in (
        "cluster-enrollment-create",
        "cluster-node-register",
        "JOIN_ENROLLMENT_FILE",
        "--worker-role",
        "target-cluster-enroll-",
        "target-cluster-register-",
    ):
        assert forbidden not in text, forbidden
    assert "sudo -n zonctl" not in text
    assert 'done <<<"${TARGET_PEER_SERVER_ALIASES:-}"' not in text
    assert 'done <<<"${TARGET_MEMBER_ALIASES:-}"' not in text


def test_finalize_forwards_auth_otp_delivery_mode() -> None:
    import re

    script = Path(__file__).resolve().parent / "join-cluster-nodes-from-devhost.sh"
    text = script.read_text(encoding="utf-8")
    assert '"install.auth_service_otp_delivery_mode"' in text
    assert 'install.auth_service_otp_delivery_mode must be local or event' in text
    assignment = next(line.strip() for line in text.splitlines()
                      if line.strip().startswith('helper_env="$(append_env_assignments')
                      and 'BASE_URL ' in line)
    names = set(re.findall(r'\$\{([A-Z][A-Z0-9_]*)\}', assignment))
    initialize = "\n".join(f'{name}=""' for name in names)
    for mode in ("local", "event", ""):
        result = _bash(
            f'source "{COMMON_SH}"; {initialize}; helper_env=""; '
            f'AUTH_SERVICE_OTP_DELIVERY_MODE="{mode}"; {assignment}; '
            'eval "set -- ${helper_env}"; '
            'for arg in "$@"; do [[ "$arg" == AUTH_SERVICE_OTP_DELIVERY_MODE=* ]] && printf "%s\\n" "$arg"; done; true'
        )
        assert result.returncode == 0, result.stderr
        assert result.stdout.strip() == (f"AUTH_SERVICE_OTP_DELIVERY_MODE={mode}" if mode else "")
    assert text.index(assignment) < text.index('EMBEDDED_ETCD_OPERATION finalize')


def test_release_runner_cannot_select_a_legacy_target_shape() -> None:
    runner = Path(__file__).resolve().parent / "run-release-from-devhost.sh"
    text = runner.read_text(encoding="utf-8")
    assert "parse_target_host_cluster \"${DEVHOST_CONFIG}\"" in text
    assert "require_embedded_etcd_product_targets" in text
    assert text.index("require_embedded_etcd_product_targets") < text.index('log "── buildPublish"')
    assert "clusterStageFinalize (embedded etcd: one or three active servers)" in text
    assert "clusterJoin (legacy prime/member extra hosts)" not in text

    installer = Path(__file__).resolve().parent / "run-install-via-public-helper-on-target.sh"
    installer_text = installer.read_text(encoding="utf-8")
    assert "require_embedded_etcd_product_targets" in installer_text
    assert "uninstalling members and extra primes before advertised prime reinstall" not in installer_text


def main() -> None:
    test_one_and_three_servers_are_implicit()
    test_reject_two_server_inventory()
    test_reject_obsolete_roles()
    test_product_runner_requires_one_or_three_active_servers()
    test_inventory_is_direct_and_host_portable()
    test_single_server_inventory_is_direct_and_host_portable()
    test_cloud_inventory_uses_target_local_address_for_identity()
    test_node_name_from_ipv4_alias()
    test_append_cluster_alias_tls_sans()
    test_stage_plan_rejects_two_server_layout()
    test_three_server_join_plan()
    test_single_server_finalize_plan()
    test_snapshot_newline_list_survives_stdin_drain()
    test_run_ssh_captured_does_not_consume_stdin()
    test_protected_ssh_receiver_preserves_program_umask()
    test_verify_target_probes_every_server_ip()
    test_join_script_exists()
    test_finalize_forwards_auth_otp_delivery_mode()
    test_release_runner_cannot_select_a_legacy_target_shape()
    print("target host cluster tests passed")


if __name__ == "__main__":
    main()
