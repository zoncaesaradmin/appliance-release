#!/usr/bin/env python3
"""Local tests for verify-client-access.sh against a fake appliance HTTP API."""

from __future__ import annotations

import json
import os
import subprocess
import tempfile
import threading
import base64
import shutil
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, urlparse
from test_installed_api_checks import product_fixture


ROOT = Path(__file__).resolve().parents[4]
SCRIPT = ROOT / ".agents" / "skills" / "release" / "scripts" / "verify-client-access.sh"


def fixture_environment(workspace: Path) -> dict[str, str]:
    (workspace / "appliance-code").mkdir(exist_ok=True)
    env = {**os.environ, "ZON_WS": str(workspace)}
    for name in ("APPLIANCE_FIRST_ADMIN_PASSWORD", "APPLIANCE_FIRST_OPERATOR_PASSWORD",
                 "APPLIANCE_ACCESS_TOKEN", "APPLIANCE_OPERATOR_TOKEN"):
        env.pop(name, None)
    return env


def test_direct_origin_policy_preserves_internal_ports_only() -> None:
    for origin, termination, ip, expected in (
        ("https://public.fixture.test:8443", "cloudflare", "127.0.0.1", "http://public.fixture.test"),
        ("https://partners.fixture.test:9443", "cloudflare", "127.0.0.1", "http://partners.fixture.test"),
        ("https://staff.fixture.test:10443", "cloudflare", "127.0.0.1", "http://staff.fixture.test"),
        ("HTTPS://Partners.Example.Test:9443/", "cloudflare", "127.0.0.1", "http://partners.example.test/"),
        (" HTTPS://Partners.Example.Test:9443/ ", "cloudflare", "127.0.0.1", "http://partners.example.test/"),
        ("https://127.0.0.1:8443", "cloudflare", "127.0.0.1", "http://127.0.0.1"),
        ("https://[::1]:8443", "cloudflare", "::1", "http://[::1]"),
        ("http://127.0.0.1:8080", "cloudflare", "127.0.0.1", "http://127.0.0.1:8080"),
        ("https://staff.fixture.test:9443", "traefik", "127.0.0.1", "https://staff.fixture.test:9443"),
        ("https://staff.fixture.test:9443", "cloudflare", "", "https://staff.fixture.test:9443"),
    ):
        result = subprocess.run(["bash", "-c", 'source "$1"; verification_target_origin "$2" "$3" "$4"',
                                 "fixture", str(SCRIPT.with_name("common.sh")), origin, termination, ip],
                                capture_output=True, text=True)
        assert result.returncode == 0 and result.stdout.strip() == expected, (origin, result.stdout, result.stderr)


def test_cloudflare_edge_ports_map_all_probes_to_direct_http() -> None:
    class DirectHandler(FakeApplianceHandler):
        def do_GET(self):
            assert self.headers["Host"] == "console.fixture.test", self.headers["Host"]
            super().do_GET()

        def do_POST(self):
            assert self.headers["Host"] == "console.fixture.test", self.headers["Host"]
            super().do_POST()

    with tempfile.TemporaryDirectory(prefix="cloudflare-direct-ports-") as raw:
        root = Path(raw)
        server = ThreadingHTTPServer(("127.0.0.1", 0), DirectHandler)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            run = root / "run"
            settings = product_fixture(root, run)
            config = root / "install.json"
            config.write_text(json.dumps({"install": {
                "appliance_profile": "core", "tls_termination": "cloudflare", "bootstrap_operator_username": "operator",
                "public_origin": "https://customer.fixture.test:8443",
                "provider_origin": "https://partners.fixture.test:9443",
                "operator_origin": "https://staff.fixture.test:10443"},
                "client_verification": {"base_url": "https://console.fixture.test:7443", "connect_ip": "127.0.0.1"}}))
            original_config = config.read_text()
            tools = root / "bin"
            tools.mkdir()
            # Test-only dial redirection to an ephemeral listener. The script
            # must first select HTTP/default 80; preserving any edge port fails
            # these assertions before the fixture can redirect the socket.
            curl = tools / "curl"
            curl.write_text(f'''#!{sys.executable}
import json, os, pathlib, subprocess, sys
from urllib.parse import urlsplit
args = sys.argv[1:]
url = urlsplit(args[-1])
assert url.scheme == "http" and url.hostname == "console.fixture.test" and url.port is None, args[-1]
assert "console.fixture.test:80:127.0.0.1" in args
with pathlib.Path(os.environ["PROBE_LOG"]).open("a") as out: out.write(json.dumps(args[-1]) + "\\n")
raise SystemExit(subprocess.call([{shutil.which('curl')!r}, "--noproxy", "*", "--connect-to",
    "console.fixture.test:80:127.0.0.1:" + os.environ["FIXTURE_PORT"], *args]))
''')
            curl.chmod(0o755)
            python = tools / "python3"
            python.write_text(f'''#!{sys.executable}
import json, os, pathlib, sys
args = sys.argv[1:]
if args and pathlib.Path(args[0]).name == "verify-artifact-access.py":
    assert args[args.index("--base-url") + 1] == "http://console.fixture.test"
    run = pathlib.Path(args[args.index("--run-dir") + 1])
    (run / "metadata/artifact-client-verify.json").write_text(json.dumps({{"status":"passed","enabled":False}}))
    pathlib.Path(os.environ["ARTIFACT_PROBE_SEEN"]).touch()
    raise SystemExit(0)
os.execv({sys.executable!r}, [{sys.executable!r}, *args])
''')
            python.chmod(0o755)
            env = {**fixture_environment(root), **settings, "PATH": f"{tools}:{settings['PATH']}", "HOME": str(root),
                   "FIXTURE_PORT": str(server.server_port), "PROBE_LOG": str(root / "probes.jsonl"),
                   "ARTIFACT_PROBE_SEEN": str(root / "artifact-seen"),
                   "APPLIANCE_FIRST_ADMIN_PASSWORD": "fixture-password", "APPLIANCE_FIRST_OPERATOR_PASSWORD": "fixture-operator-password",
                   "PRODUCT_EXPECT_BASE_URL": "http://customer.fixture.test",
                   "PRODUCT_EXPECT_PROVIDER_ORIGIN": "http://partners.fixture.test",
                   "PRODUCT_EXPECT_OPERATOR_ORIGIN": "http://staff.fixture.test"}
            result = subprocess.run(["bash", str(SCRIPT), "--config", str(config), "--run-dir", str(run)],
                                    env=env, capture_output=True, text=True, timeout=30)
            assert result.returncode == 0, result.stderr + result.stdout
            probes = [json.loads(line) for line in (root / "probes.jsonl").read_text().splitlines()]
            assert "http://console.fixture.test/api/v1/auth/login" in probes
            assert "http://console.fixture.test/api/v1/auth/session" in probes
            assert "http://console.fixture.test/api/v1/operator/auth/login" in probes
            assert (root / "artifact-seen").exists()
            evidence = json.loads((run / "metadata/installed-api.json").read_text())
            assert evidence["baseUrl"] == "http://customer.fixture.test"
            assert evidence["providerOrigin"] == "http://partners.fixture.test"
            assert evidence["operatorOrigin"] == "http://staff.fixture.test"
            assert config.read_text() == original_config
        finally:
            server.shutdown()
            server.server_close()


def fake_jwt(payload: dict) -> str:
    header = {"alg": "none", "typ": "JWT"}
    encode = lambda value: base64.urlsafe_b64encode(  # noqa: E731
        json.dumps(value, separators=(",", ":")).encode("utf-8")
    ).decode("ascii").rstrip("=")
    return f"{encode(header)}.{encode(payload)}."


class FakeApplianceHandler(BaseHTTPRequestHandler):
    server_version = "FakeAppliance/1.0"

    def log_message(self, _format: str, *_args: object) -> None:
        return

    def _write_json(self, status: int, payload: dict, headers: dict[str, str] | None = None) -> None:
        body = json.dumps(payload, separators=(",", ":")).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", getattr(self.server, "json_media_type", "application/json"))
        self.send_header("Content-Length", str(len(body)))
        for key, value in (headers or {}).items():
            self.send_header(key, value)
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self) -> None:
        parsed = urlparse(self.path)
        artifact_enabled = bool(getattr(self.server, "artifact_enabled", False))
        if parsed.path == "/v2/":
            if not artifact_enabled:
                self._write_json(404, {"code": "not_found"})
                return
            if getattr(self.server, "artifact_v2_html", False):
                body = b"<!doctype html><html><body>ui</body></html>"
                self.send_response(200)
                self.send_header("Content-Type", "text/html; charset=utf-8")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
                return
            self._write_json(
                401,
                {"errors": [{"code": "UNAUTHORIZED"}]},
                {"WWW-Authenticate": 'Bearer realm="/api/v1/registry/token",service="artifact-server"'},
            )
            return
        if parsed.path == "/api/v1/registry/repositories":
            if not artifact_enabled:
                self._write_json(404, {"code": "not_found"})
            elif self.headers.get("Authorization", "").startswith("Bearer "):
                self._write_json(200, {"repositories": []})
            else:
                self._write_json(401, {"code": "unauthorized"})
            return
        if parsed.path == "/api/v1/registry/token" and artifact_enabled:
            scope = (parse_qs(parsed.query).get("scope") or [""])[0]
            if getattr(self.server, "artifact_token_revoked", False):
                self._write_json(401, {"code": "unauthorized"})
            elif scope.startswith("repository:denied/"):
                if getattr(self.server, "artifact_denied_scope_returns_token", False):
                    actions = (
                        ["pull", "push"]
                        if getattr(self.server, "artifact_denied_scope_granted_actions", False)
                        else []
                    )
                    self._write_json(
                        200,
                        {
                            "token": fake_jwt(
                                {
                                    "access": [
                                        {
                                            "type": "repository",
                                            "name": "denied/release-smoke",
                                            "actions": actions,
                                        }
                                    ]
                                }
                            )
                        },
                    )
                else:
                    self._write_json(403, {"code": "denied"})
            else:
                self._write_json(200, {"token": "signed-registry-token"})
            return
        if self.path == "/api/v1/auth/session":
            self._write_json(getattr(self.server, "session_status", 200),
                             getattr(self.server, "session_body", {"username": getattr(self.server, "login_username", "admin"), "authMethod": "session"}))
            return
        if self.path == "/api/v1/operators":
            self._write_json(getattr(self.server, "operators_status", 200),
                             getattr(self.server, "operators_body", {"items": [{"username": "admin"}]}))
            return
        self._write_json(404, {"code": "not_found"})

    def do_POST(self) -> None:
        length = int(self.headers.get("Content-Length", "0"))
        raw = self.rfile.read(length) if length else b"{}"
        payload = json.loads(raw.decode("utf-8") or "{}")

        if self.path == "/api/v1/operator/auth/login":
            self.server.operator_login_username = payload.get("username")
            self._write_json(getattr(self.server, "operator_login_status", 200), {"accessToken": "fake-operator-token"})
            return

        if self.path == "/api/v1/auth/login":
            self.server.login_username = payload.get("username")
            headers = {"Set-Cookie": getattr(self.server, "login_cookie", "fixture-cookie")}
            if hasattr(self.server, "login_raw_body"):
                body = self.server.login_raw_body
                self.send_response(getattr(self.server, "login_status", 200))
                self.send_header("Content-Type", "application/json")
                self.send_header("Set-Cookie", headers["Set-Cookie"])
                self.send_header("Content-Length", str(len(body) + (5 if getattr(self.server, "login_incomplete", False) else 0)))
                self.end_headers()
                self.wfile.write(body)
                return
            self._write_json(getattr(self.server, "login_status", 200),
                             getattr(self.server, "login_body", {"accessToken": "fake-access-token"}), headers)
            return
        if self.path == "/api/v1/tokens" and getattr(self.server, "artifact_enabled", False):
            self._write_json(201, {"id": "token-1", "token": "apt_fake.registry-token"})
            return

        if self.path == "/mcp":
            method = payload.get("method")
            if method == "initialize":
                self._write_json(
                    200,
                    {
                        "jsonrpc": "2.0",
                        "id": payload.get("id"),
                        "result": {"protocolVersion": "2025-11-25"},
                    },
                    {"Mcp-Session-Id": "fake-mcp-session"},
                )
                return
            if method == "tools/list":
                self._write_json(200, {"jsonrpc": "2.0", "id": payload.get("id"), "result": {"tools": []}})
                return
            if method == "tools/call":
                self._write_json(
                    200,
                    {
                        "jsonrpc": "2.0",
                        "id": payload.get("id"),
                        "error": {"code": -32601, "message": "Tool not found"},
                    },
                )
                return
        self._write_json(404, {"code": "not_found"})

    def do_DELETE(self) -> None:
        if self.path == "/api/v1/tokens/token-1" and getattr(self.server, "artifact_enabled", False):
            self.server.artifact_token_revoked = True
            self.send_response(204)
            self.end_headers()
            return
        self._write_json(404, {"code": "not_found"})


def test_positive_artifact_access_is_verified() -> None:
    with tempfile.TemporaryDirectory(prefix="verify-artifact-access-") as tmp_dir:
        tmp = Path(tmp_dir)
        server = ThreadingHTTPServer(("127.0.0.1", 0), FakeApplianceHandler)
        server.artifact_enabled = True
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            run_dir = tmp / "run"
            env = fixture_environment(tmp)
            env["APPLIANCE_ACCESS_TOKEN"] = "session-token"
            result = subprocess.run(
                [
                    "python3",
                    str(ROOT / ".agents/skills/release/scripts/verify-artifact-access.py"),
                    "--base-url",
                    f"http://127.0.0.1:{server.server_port}",
                    "--username",
                    "admin",
                    "--run-dir",
                    str(run_dir),
                    "--enabled",
                ],
                env=env,
                text=True,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
            )
        finally:
            server.shutdown()
            server.server_close()
        if result.returncode != 0:
            raise AssertionError(result.stdout)
        evidence = json.loads(
            (run_dir / "metadata" / "artifact-client-verify.json").read_text(encoding="utf-8")
        )
        if evidence.get("tokenIssued") is not True or evidence.get("deniedScopeStatusCode") != 403:
            raise AssertionError(evidence)


def test_artifact_access_reports_html_v2_misroute() -> None:
    with tempfile.TemporaryDirectory(prefix="verify-artifact-access-") as tmp_dir:
        tmp = Path(tmp_dir)
        server = ThreadingHTTPServer(("127.0.0.1", 0), FakeApplianceHandler)
        server.artifact_enabled = True
        server.artifact_v2_html = True
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            run_dir = tmp / "run"
            env = fixture_environment(tmp)
            env["APPLIANCE_ACCESS_TOKEN"] = "session-token"
            result = subprocess.run(
                [
                    "python3",
                    str(ROOT / ".agents/skills/release/scripts/verify-artifact-access.py"),
                    "--base-url",
                    f"http://127.0.0.1:{server.server_port}",
                    "--username",
                    "admin",
                    "--run-dir",
                    str(run_dir),
                    "--enabled",
                ],
                env=env,
                text=True,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
            )
        finally:
            server.shutdown()
            server.server_close()
        if result.returncode == 0:
            raise AssertionError("expected verify-artifact-access to fail when /v2/ serves HTML")
        if "resolved to HTML instead of the OCI registry" not in result.stdout:
            raise AssertionError(result.stdout)


def test_disabled_artifact_access_rejects_ui_catchall_html() -> None:
    class HTMLDisabledHandler(FakeApplianceHandler):
        def do_GET(self) -> None:  # noqa: N802
            parsed = urlparse(self.path)
            if parsed.path == "/v2/":
                body = b"<!doctype html><html><body>ui</body></html>"
                self.send_response(200)
                self.send_header("Content-Type", "text/html; charset=utf-8")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
                return
            if parsed.path == "/api/v1/registry/repositories":
                self._write_json(404, {"code": "not_found"})
                return
            super().do_GET()

    with tempfile.TemporaryDirectory(prefix="verify-artifact-access-") as tmp_dir:
        tmp = Path(tmp_dir)
        server = ThreadingHTTPServer(("127.0.0.1", 0), HTMLDisabledHandler)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            run_dir = tmp / "run"
            env = fixture_environment(tmp)
            env["APPLIANCE_ACCESS_TOKEN"] = "session-token"
            result = subprocess.run(
                [
                    "python3",
                    str(ROOT / ".agents" / "skills" / "release" / "scripts" / "verify-artifact-access.py"),
                    "--base-url",
                    f"http://127.0.0.1:{server.server_port}",
                    "--username",
                    "admin",
                    "--run-dir",
                    str(run_dir),
                ],
                env=env,
                text=True,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
            )
        finally:
            server.shutdown()
            server.server_close()
        if result.returncode == 0:
            raise AssertionError("expected disabled /v2 HTML catch-all to fail")
        if "UI catch-all" not in result.stdout:
            raise AssertionError(result.stdout)


def test_positive_artifact_access_accepts_denied_scope_token_with_empty_actions() -> None:
    with tempfile.TemporaryDirectory(prefix="verify-artifact-access-") as tmp_dir:
        tmp = Path(tmp_dir)
        server = ThreadingHTTPServer(("127.0.0.1", 0), FakeApplianceHandler)
        server.artifact_enabled = True
        server.artifact_denied_scope_returns_token = True
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            run_dir = tmp / "run"
            env = fixture_environment(tmp)
            env["APPLIANCE_ACCESS_TOKEN"] = "session-token"
            result = subprocess.run(
                [
                    "python3",
                    str(ROOT / ".agents/skills/release/scripts/verify-artifact-access.py"),
                    "--base-url",
                    f"http://127.0.0.1:{server.server_port}",
                    "--username",
                    "admin",
                    "--run-dir",
                    str(run_dir),
                    "--enabled",
                ],
                env=env,
                text=True,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
            )
        finally:
            server.shutdown()
            server.server_close()
        if result.returncode != 0:
            raise AssertionError(result.stdout)
        evidence = json.loads(
            (run_dir / "metadata" / "artifact-client-verify.json").read_text(encoding="utf-8")
        )
        if evidence.get("deniedScopeStatusCode") != 200 or evidence.get("deniedScopeGranted") is not False:
            raise AssertionError(evidence)


def test_verify_client_access_defaults_admin_denied_scope_to_informational() -> None:
    with tempfile.TemporaryDirectory(prefix="verify-client-access-") as tmp_dir:
        tmp = Path(tmp_dir)
        server = ThreadingHTTPServer(("127.0.0.1", 0), FakeApplianceHandler)
        server.artifact_enabled = True
        server.artifact_denied_scope_returns_token = True
        server.artifact_denied_scope_granted_actions = True
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            base_url = f"http://127.0.0.1:{server.server_port}"
            config_path = tmp / "config.json"
            run_dir = tmp / "run"
            config_path.write_text(
                json.dumps(
                    {
                        "client_verification": {
                            "base_url": base_url,
                            "username": "admin",
                            "artifact": {"enabled": True},
                        }
                    }
                ),
                encoding="utf-8",
            )
            env = fixture_environment(tmp)
            env["APPLIANCE_FIRST_ADMIN_PASSWORD"] = "fake-password"
            env.update(product_fixture(tmp, run_dir))
            result = subprocess.run(
                [
                    "bash",
                    str(SCRIPT),
                    "--config",
                    str(config_path),
                    "--run-dir",
                    str(run_dir),
                    "--appliance-profile",
                    "storage",
                    "--final-ok",
                ],
                cwd=ROOT,
                env=env,
                text=True,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
            )
        finally:
            server.shutdown()
            server.server_close()

        if result.returncode != 0:
            raise AssertionError(result.stdout)

        metadata = json.loads((run_dir / "metadata" / "client-verify.json").read_text(encoding="utf-8"))
        artifact = metadata["checks"]["artifact"]
        if artifact["deniedScopeEnforced"] is not False:
            raise AssertionError(artifact)
        if artifact["deniedScopeGranted"] is not True:
            raise AssertionError(artifact)


def test_verify_client_access_prefers_bootstrap_admin_username() -> None:
    with tempfile.TemporaryDirectory(prefix="verify-client-access-") as tmp_dir:
        tmp = Path(tmp_dir)
        server = ThreadingHTTPServer(("127.0.0.1", 0), FakeApplianceHandler)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            config_path = tmp / "config.json"
            run_dir = tmp / "run"
            config_path.write_text(
                json.dumps(
                    {
                        "install": {"bootstrap_admin_username": "platform-admin", "bootstrap_operator_username": "operator-1"},
                        "client_verification": {
                            "base_url": f"http://127.0.0.1:{server.server_port}",
                            "username": "admin",
                        },
                    }
                ),
                encoding="utf-8",
            )
            env = fixture_environment(tmp)
            env["APPLIANCE_FIRST_ADMIN_PASSWORD"] = "fake-password"
            env.update(product_fixture(tmp, run_dir))
            env["APPLIANCE_FIRST_OPERATOR_PASSWORD"] = "fake-operator-password"
            env["PRODUCT_EXPECT_OPERATOR_TOKEN"] = "true"
            result = subprocess.run(
                [
                    "bash",
                    str(SCRIPT),
                    "--config",
                    str(config_path),
                    "--run-dir",
                    str(run_dir),
                    "--final-ok",
                ],
                cwd=ROOT,
                env=env,
                text=True,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
            )
        finally:
            server.shutdown()
            server.server_close()

        if result.returncode != 0:
            raise AssertionError(result.stdout)
        if getattr(server, "login_username", None) != "platform-admin":
            raise AssertionError(f"login used stale username: {getattr(server, 'login_username', None)!r}")
        assert server.operator_login_username == "operator-1"
        assert "fake-access-token" not in (run_dir / "logs/client-login-body.json").read_text()


def test_optional_bootstrap_verification_scopes() -> None:
    origin_cases = ("public-origin", "derived-origin", "cloudflare-origin", "cloudflare-fallback", "audience-origins", "cloudflare-audiences")
    console_cases = ("console-only", *origin_cases)
    for case in ("no-accounts", "console-only", "operator-only", *origin_cases, "public-failure", "invalid-operator", "required-admin", "required-operator"):
        with tempfile.TemporaryDirectory(prefix="optional-bootstrap-checks-") as tmp_dir:
            tmp = Path(tmp_dir)
            server = ThreadingHTTPServer(("127.0.0.1", 0), FakeApplianceHandler)
            threading.Thread(target=server.serve_forever, daemon=True).start()
            try:
                config_path, run_dir = tmp / "config.json", tmp / "run"
                config = {
                    "install": {"appliance_profile": "core", "bootstrap_admin": case == "required-admin",
                                "bootstrap_operator": case == "required-operator", "bootstrap_operator_username": "operator-1"},
                    "client_verification": {"base_url": f"http://127.0.0.1:{server.server_port}"}}
                if case in ("public-origin", "cloudflare-origin"):
                    config["install"]["public_origin"] = "https://application.fixture.test"
                if case in ("cloudflare-origin", "cloudflare-fallback"):
                    config["install"]["tls_termination"] = "cloudflare"
                if case in ("audience-origins", "cloudflare-audiences"):
                    config["install"].update(public_origin="https://customer.fixture.test",
                                             provider_origin="https://partners.fixture.test:8443",
                                             operator_origin="https://staff.fixture.test:9443")
                    if case == "cloudflare-audiences":
                        config["install"]["tls_termination"] = "cloudflare"
                if case == "derived-origin":
                    config["install"].update(appliance_name="fixture-appliance", dns_zone="fixture.test")
                config_path.write_text(json.dumps(config))
                env = {**fixture_environment(tmp), **product_fixture(tmp, run_dir), "HOME": str(tmp)}
                if case in console_cases:
                    env["APPLIANCE_FIRST_ADMIN_PASSWORD"] = "console-password"
                if case == "public-origin":
                    env["PRODUCT_EXPECT_BASE_URL"] = config["install"]["public_origin"]
                if case == "derived-origin":
                    env["PRODUCT_EXPECT_BASE_URL"] = "https://fixture-appliance.fixture.test"
                if case == "cloudflare-origin":
                    env["PRODUCT_EXPECT_BASE_URL"] = "http://application.fixture.test"
                if case == "cloudflare-fallback":
                    env["PRODUCT_EXPECT_BASE_URL"] = config["client_verification"]["base_url"]
                if case in ("audience-origins", "cloudflare-audiences"):
                    scheme = "http" if case == "cloudflare-audiences" else "https"
                    env["PRODUCT_EXPECT_BASE_URL"] = f"{scheme}://customer.fixture.test"
                    env["PRODUCT_EXPECT_PROVIDER_ORIGIN"] = f"{scheme}://partners.fixture.test" + ("" if case == "cloudflare-audiences" else ":8443")
                    env["PRODUCT_EXPECT_OPERATOR_ORIGIN"] = f"{scheme}://staff.fixture.test" + ("" if case == "cloudflare-audiences" else ":9443")
                if case in ("operator-only", "invalid-operator"):
                    env["APPLIANCE_FIRST_OPERATOR_PASSWORD"] = "operator-password"
                    env["PRODUCT_EXPECT_OPERATOR_TOKEN"] = "true"
                if case == "public-failure":
                    env["PRODUCT_FIXTURE_FAILURE"] = "contract404"
                if case == "invalid-operator":
                    server.operator_login_status = 401
                # A failed rerun must replace earlier successful evidence.
                (run_dir / "metadata/client-verify.json").write_text('{"status":"passed"}')
                result = subprocess.run(["bash", str(SCRIPT), "--config", str(config_path), "--run-dir", str(run_dir)],
                                        stdin=subprocess.DEVNULL, env=env, capture_output=True, text=True, timeout=30)
                success = case in ("no-accounts", "operator-only", *console_cases)
                assert (result.returncode == 0) == success, (case, result.stderr)
                client = json.loads((run_dir / "metadata/client-verify.json").read_text())
                assert client["status"] == ("passed" if case in console_cases else "warning" if success else "failed"), (case, client)
                assert hasattr(server, "login_username") == (case in console_cases), case
                if case in origin_cases:
                    assert client["checks"]["productAPI"]["baseUrl"] == env["PRODUCT_EXPECT_BASE_URL"]
                if case in ("no-accounts", "operator-only"):
                    assert client["unrunAuthenticatedChecks"] == ["login", "session", "operators", "builder", "artifact"]
                    product = client["checks"]["productAPI"]
                    assert product["status"] == "warning" and product["unrunChecks"] == ["console-session"], product
            finally:
                server.shutdown()
                server.server_close()


def test_artifact_access_fails_when_denied_scope_is_enforced() -> None:
    with tempfile.TemporaryDirectory(prefix="verify-artifact-access-") as tmp_dir:
        tmp = Path(tmp_dir)
        server = ThreadingHTTPServer(("127.0.0.1", 0), FakeApplianceHandler)
        server.artifact_enabled = True
        server.artifact_denied_scope_returns_token = True
        server.artifact_denied_scope_granted_actions = True
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            run_dir = tmp / "run"
            env = fixture_environment(tmp)
            env["APPLIANCE_ACCESS_TOKEN"] = "session-token"
            result = subprocess.run(
                [
                    "python3",
                    str(ROOT / ".agents/skills/release/scripts/verify-artifact-access.py"),
                    "--base-url",
                    f"http://127.0.0.1:{server.server_port}",
                    "--username",
                    "non-admin",
                    "--run-dir",
                    str(run_dir),
                    "--enabled",
                    "--expect-denied-scope",
                ],
                env=env,
                text=True,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
            )
        finally:
            server.shutdown()
            server.server_close()
        if result.returncode == 0:
            raise AssertionError("expected verify-artifact-access to fail when denied scope is enforced")
        if "denied registry scope token granted pull/push actions" not in result.stdout:
            raise AssertionError(result.stdout)


def test_rejects_unexpected_status_and_shape() -> None:
    cases = [
        {"login_status": 302}, {"login_status": 201},
        {"session_status": 302}, {"session_status": 401},
        {"operators_status": 202}, {"operators_status": 403},
        {"session_body": {"username": "wrong-user", "authMethod": "session"}},
        {"operators_body": {"error": "wrong-shape"}},
        {"json_media_type": "text/html"},
    ]
    for case in cases:
        with tempfile.TemporaryDirectory(prefix="verify-api-rejection-") as tmp:
            root = Path(tmp)
            server = ThreadingHTTPServer(("127.0.0.1", 0), FakeApplianceHandler)
            for key, value in case.items():
                setattr(server, key, value)
            thread = threading.Thread(target=server.serve_forever, daemon=True)
            thread.start()
            try:
                config = root / "config.json"
                config.write_text(json.dumps({"client_verification": {
                    "base_url": f"http://127.0.0.1:{server.server_port}", "username": "admin"}}))
                result = subprocess.run(["bash", str(SCRIPT), "--config", str(config),
                                         "--run-dir", str(root / "run"), "--appliance-profile", "core"],
                                        env={**fixture_environment(root), "APPLIANCE_FIRST_ADMIN_PASSWORD": "fixture-password"},
                                        text=True, capture_output=True, timeout=30)
                assert result.returncode != 0, (case, result.stdout)
            finally:
                server.shutdown()
                server.server_close()


def test_login_failure_headers_are_always_redacted() -> None:
    cases = [
        {"login_status": 302}, {"login_status": 201},
        {"login_raw_body": b'{"accessToken":"private-body-token",'},
        {"login_body": {}},
        {"login_raw_body": b"{}", "login_incomplete": True},
    ]
    for case in cases:
        with tempfile.TemporaryDirectory(prefix="login-header-redaction-") as tmp:
            root = Path(tmp)
            run_dir = root / "run"
            server = ThreadingHTTPServer(("127.0.0.1", 0), FakeApplianceHandler)
            server.login_cookie = "session=private-cookie-value; HttpOnly; Secure"
            for key, value in case.items():
                setattr(server, key, value)
            threading.Thread(target=server.serve_forever, daemon=True).start()
            try:
                config = root / "config.json"
                config.write_text(json.dumps({"client_verification": {
                    "base_url": f"http://127.0.0.1:{server.server_port}", "username": "admin"}}))
                result = subprocess.run(["bash", str(SCRIPT), "--config", str(config),
                    "--run-dir", str(run_dir), "--appliance-profile", "core"],
                    env={**fixture_environment(root), "APPLIANCE_FIRST_ADMIN_PASSWORD": "fixture-password"},
                    capture_output=True, text=True, timeout=30)
                assert result.returncode != 0, (case, result.stdout)
                meta = (run_dir / "logs/client-login-meta.txt").read_text()
                assert f"HTTP/1.0 {case.get('login_status', 200)}" in meta, meta
                assert "Set-Cookie: <redacted>" in meta, meta
                assert "Content-Type: application/json" in meta, meta
                retained = result.stdout + result.stderr + "".join(
                    path.read_text() for path in run_dir.rglob("*") if path.is_file())
                assert "private-cookie-value" not in retained, (case, retained)
                assert "private-body-token" not in retained, (case, retained)
                assert not list((run_dir / "logs").glob(".client-login-headers.*"))
            finally:
                server.shutdown()
                server.server_close()


if __name__ == "__main__":
    test_direct_origin_policy_preserves_internal_ports_only()
    test_cloudflare_edge_ports_map_all_probes_to_direct_http()
    test_positive_artifact_access_is_verified()
    test_artifact_access_reports_html_v2_misroute()
    test_disabled_artifact_access_rejects_ui_catchall_html()
    test_positive_artifact_access_accepts_denied_scope_token_with_empty_actions()
    test_verify_client_access_defaults_admin_denied_scope_to_informational()
    test_artifact_access_fails_when_denied_scope_is_enforced()
    test_verify_client_access_prefers_bootstrap_admin_username()
    test_optional_bootstrap_verification_scopes()
    test_rejects_unexpected_status_and_shape()
    test_login_failure_headers_are_always_redacted()
    print("verify-client-access tests passed")
