"""Acquire disposable mini-app sessions through the normal local OTP flow."""

from contextlib import contextmanager
import http.client
from http.cookies import CookieError, SimpleCookie
import ipaddress
import json
import os
from pathlib import Path
import re
import shlex
import socket
import ssl
import stat
import subprocess
import sys
import tempfile
from urllib.parse import urlsplit


def read_actors(path, apps):
    path = Path(path)
    if not path.is_absolute():
        raise ValueError("local OTP actor file must use an absolute path")
    with os.fdopen(os.open(path, os.O_RDONLY | os.O_NONBLOCK), "rb") as f:
        info = os.fstat(f.fileno())
        if not stat.S_ISREG(info.st_mode) or info.st_mode & 0o077 or info.st_size > 32768:
            raise ValueError("local OTP actors require a protected regular file")
        actors = json.load(f)
    if not isinstance(actors, dict) or set(actors) - {"customer", "provider", "bills"}:
        raise ValueError("invalid local OTP actor file")
    required = ["customer"] + (["provider"] if "water-can" in apps else []) + (["bills"] if "bills" in apps else [])
    selected = {}
    for name in required:
        actor = actors.get(name)
        keys = {"phone", "providerId", "zonityId", "deniedScopeId"} if name == "bills" else {"phone"}
        if (not isinstance(actor, dict) or set(actor) - keys or not isinstance(actor.get("phone"), str)
                or not re.fullmatch(r"\+[1-9][0-9]{7,14}", actor["phone"])):
            raise ValueError(f"missing or invalid local OTP {name} actor")
        if name == "bills":
            scopes = [key for key in ("providerId", "zonityId") if actor.get(key)]
            if (len(scopes) != 1 or not actor.get("deniedScopeId") or actor[scopes[0]] == actor["deniedScopeId"]
                    or any(not isinstance(actor.get(key), str) or not re.fullmatch(r"[A-Za-z0-9_-]{1,128}", actor[key])
                           for key in scopes + ["deniedScopeId"])):
                raise ValueError("local OTP Bills actor requires distinct authorized and denied scope IDs")
        selected[name] = actor
    return selected


class LocalOTP:
    def __init__(self, target, connect_ip, insecure):
        # The OTP inbox and HTTPS requests must belong to the same appliance.
        if not target or target.startswith("-"):
            raise ValueError("local OTP verification requires a target SSH alias")
        try:
            self.ip = str(ipaddress.ip_address(connect_ip))
            config = subprocess.run(["ssh", "-G", "--", target], capture_output=True, text=True, timeout=10, check=True)
            host = next(line.split(None, 1)[1] for line in config.stdout.splitlines() if line.startswith("hostname "))
            addresses = {str(ipaddress.ip_address(row[4][0])) for row in socket.getaddrinfo(host, None)}
        except (OSError, subprocess.SubprocessError, StopIteration, ValueError):
            raise ValueError("local OTP requires the direct IP of the configured SSH target") from None
        if self.ip not in addresses:
            raise ValueError("local OTP connect IP must match the configured SSH target")
        self.target = target
        self.context = ssl.create_default_context()
        if insecure:
            self.context.check_hostname = False
            self.context.verify_mode = ssl.CERT_NONE
        names = ("AUTH_SERVICE_OTP_DELIVERY_MODE", "AUTH_SERVICE_ORIGIN", "AUTH_SERVICE_PROVIDER_ORIGIN")
        jsonpath = '{"\\n"}'.join('{.spec.template.spec.containers[?(@.name=="auth-service")].env[?(@.name=="' + name + '")].value}' for name in names)
        values = self.remote("get", "deployment", "auth-service", "-o", "jsonpath=" + jsonpath).splitlines()
        if len(values) != 3 or values[0] != "local":
            raise ValueError("local OTP verification requires the installed auth service's local delivery mode")
        self.origins = {"app": self.origin(values[1]), "provider": self.origin(values[2])}

    @staticmethod
    def origin(value):
        try:
            origin = urlsplit(value)
            port = origin.port
        except ValueError:
            raise ValueError("local OTP verification requires installed HTTPS workspace origins") from None
        if (origin.scheme != "https" or not origin.hostname or "@" in origin.netloc or
                origin.path not in ("", "/") or "?" in value or "#" in value or port == 0):
            raise ValueError("local OTP verification requires installed HTTPS workspace origins")
        return origin

    def remote(self, *args):
        password = os.environ.get("APPLIANCE_TARGET_SUDO_PASSWORD", "")
        sudo = ["sudo", "-S", "-p", ""] if password else ["sudo", "-n"]
        command = shlex.join([*sudo, "k3s", "kubectl", "-n", "ace-core", *args])
        try:
            result = subprocess.run(["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=8", "--", self.target, command],
                                    input=password + "\n" if password else "", capture_output=True, text=True, timeout=30, check=True)
        except (OSError, subprocess.SubprocessError):
            raise ValueError("local OTP inbox or auth deployment inspection failed") from None
        return result.stdout.strip()

    def post(self, audience, operation, payload, want, cookie=None):
        origin = self.origins[audience]
        connection = http.client.HTTPSConnection(origin.hostname, origin.port or 443, timeout=15, context=self.context)
        # Dial the verified target IP and retain the installed origin's TLS SNI / Host.
        sock = None
        try:
            sock = socket.create_connection((self.ip, origin.port or 443), timeout=15)
            connection.sock = self.context.wrap_socket(sock, server_hostname=origin.hostname)
            headers = {"Origin": origin.geturl().rstrip("/"), "Content-Type": "application/json"}
            if cookie:
                headers["Cookie"] = f"{cookie[0]}={cookie[1]}"
            connection.request("POST", f"/api/{audience}/v1/auth/{operation}", body=json.dumps(payload), headers=headers)
            response = connection.getresponse()
            if response.status != want or response.getheader("Content-Type", "").split(";")[0].strip() != "application/json":
                raise ValueError(f"local OTP {audience} {operation} returned HTTP {response.status}")
            payload = response.read(32769)
            if len(payload) > 32768:
                raise ValueError("local OTP response exceeded its size limit")
            body = json.loads(payload)
            if not isinstance(body, dict):
                raise ValueError("invalid local OTP response")
            return body, response.getheaders()
        except (OSError, http.client.HTTPException, json.JSONDecodeError):
            raise ValueError(f"local OTP {audience} {operation} request failed") from None
        finally:
            connection.close()
            if sock is not None:
                sock.close()

    def login(self, audience, phone):
        body, _ = self.post(audience, "otp/challenges", {"phone": phone}, 201)
        challenge = body.get("challenge_id")
        if not isinstance(challenge, str) or not re.fullmatch(r"[0-9a-f]{32}", challenge):
            raise ValueError("invalid local OTP challenge")
        code = self.remote("exec", "deploy/auth-service", "--", "sh", "-ec",
                           'socket=$(find /var/run/zon-auth -name inbox.sock -print -quit); test -n "$socket"; exec /auth-service take-code --socket "$socket" --phone "$1"', "take-code", phone)
        if not re.fullmatch(r"[0-9]{6}", code):
            raise ValueError("local OTP inbox did not return a code")
        _, headers = self.post(audience, "otp/verify", {"challenge_id": challenge, "code": code}, 200)
        name = "__Host-app_session" if audience == "app" else "__Host-provider_session"
        cookies = SimpleCookie()
        try:
            for key, value in headers:
                if key.lower() == "set-cookie":
                    cookies.load(value)
        except CookieError:
            raise ValueError("invalid local OTP session cookie") from None
        cookie = cookies.get(name)
        if (cookie is None or not re.fullmatch(r"[A-Za-z0-9_-]{43}", cookie.value) or not cookie["secure"] or
                not cookie["httponly"] or cookie["path"] != "/" or cookie["domain"]):
            raise ValueError("local OTP did not return the expected host-only session")
        return name, cookie.value


@contextmanager
def local_otp_sessions(path, apps, target, connect_ip, insecure):
    actors = read_actors(path, apps)
    login = LocalOTP(target, connect_ip, insecure)
    sessions = {}
    issued = {}
    try:
        for name, actor in actors.items():
            audience = "app" if name == "customer" else "provider"
            key = (audience, actor["phone"])
            if key not in issued:
                issued[key] = login.login(audience, actor["phone"])
            _, value = issued[key]
            sessions[name] = {"origin": login.origins[audience].geturl().rstrip("/"), "session": value,
                              **{k: v for k, v in actor.items() if k != "phone"}}
        with tempfile.TemporaryDirectory(prefix="zon-mini-app-sessions-") as directory:
            path = Path(directory) / "sessions.json"
            with os.fdopen(os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "w") as f:
                json.dump(sessions, f)
            yield str(path)
    finally:
        cleanup_failed = False
        for (audience, _), cookie in issued.items():
            try:
                login.post(audience, "logout", {}, 200, cookie)
            except ValueError:
                cleanup_failed = True
        if cleanup_failed and sys.exc_info()[0] is None:
            raise ValueError("could not revoke a temporary mini-app verification session")
