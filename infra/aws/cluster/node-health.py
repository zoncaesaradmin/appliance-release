#!/usr/bin/env python3
"""Small, private ALB health responder using node-local readiness only."""

from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import socket
import subprocess


def local_address():
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as route:
        route.connect(("169.254.169.254", 80))
        return route.getsockname()[0]


def succeeds(args, timeout=1.5):
    try:
        return subprocess.run(args, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                              check=True, timeout=timeout).stdout.strip()
    except (OSError, subprocess.SubprocessError):
        return None


def ready(hostname, address):
    if succeeds(["/usr/local/sbin/zon-aws-disks", "verify"]) is None:
        return False
    if succeeds(["k3s", "kubectl", "--kubeconfig", "/etc/rancher/k3s/k3s.yaml",
                 "--server=https://127.0.0.1:6443", "--request-timeout=1s", "get", "--raw=/readyz"]) != b"ok":
        return False
    # ServiceLB with Local traffic policy routes this private node address only
    # through its local ingress replica. Require real route responses as well.
    for path, expected in (("/", {b"200"}), ("/api/v1/auth/session", {b"401", b"403"})):
        response = succeeds(["curl", "-ksS", "--connect-timeout", "0.5", "--max-time", "1",
                             "--resolve", f"{hostname}:443:{address}", "-o", "/dev/null", "-w",
                             "%{http_code}", f"https://{hostname}{path}"], timeout=1.2)
        if response not in expected:
            return False
    return True


def serve():
    hostname = Path("/etc/zon/aws/app-host").read_text().strip()
    address = local_address()

    class Handler(BaseHTTPRequestHandler):
        def do_GET(self):
            if self.path != "/ready":
                status = 404
            else:
                status = 200 if ready(hostname, address) else 503
            self.send_response(status)
            self.send_header("Content-Length", "0")
            self.end_headers()

        def log_message(self, *_args):
            pass

    with ThreadingHTTPServer((address, 8444), Handler) as server:
        server.serve_forever()


if __name__ == "__main__":
    serve()
