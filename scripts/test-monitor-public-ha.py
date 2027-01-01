#!/usr/bin/env python3
"""Exercise the HA sampler against a disposable local HTTP fixture."""

from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
from pathlib import Path
import subprocess
import sys
import threading
import unittest
from urllib.parse import urlsplit


SCRIPT = Path(__file__).with_name("monitor-public-ha.py")


class FixtureHandler(BaseHTTPRequestHandler):
    def do_GET(self):
        routes = {
            "/": (200, "UI"),
            "/api/v1/auth/session": (401, "unauthorized"),
            "/api/v1/setup/status": (200, '{"initialized":true}'),
            "/app/mini-apps/bills/": (200, "<title>Bills</title>"),
            "/app/mini-apps/water-can/": (503, "temporarily unavailable"),
        }
        if not urlsplit(self.path).query.startswith("ha_probe="):
            self.send_error(400)
            return
        status, content = routes[urlsplit(self.path).path]
        self.send_response(status)
        self.end_headers()
        self.wfile.write(content.encode())

    def log_message(self, *_):
        pass


class MonitorPublicHATest(unittest.TestCase):
    def setUp(self):
        self.server = ThreadingHTTPServer(("127.0.0.1", 0), FixtureHandler)
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()
        self.origin = f"http://127.0.0.1:{self.server.server_port}"

    def tearDown(self):
        self.server.shutdown()
        self.server.server_close()
        self.thread.join()

    def sample(self, origin, *options):
        process = subprocess.run(
            [sys.executable, str(SCRIPT), "--origin", origin, "--duration", "0.1", *options],
            text=True, capture_output=True, check=True, timeout=10,
        )
        return json.loads(process.stdout.splitlines()[0])

    def test_routes_and_http_failure(self):
        row = self.sample(self.origin, "--mini-app", "bills=Bills", "--mini-app", "water-can=Water Can")
        for name in ("ui", "auth", "setup", "bills"):
            self.assertTrue(row[name]["contentOK"], row[name])
            self.assertEqual(row[name]["phase"], "http")
            self.assertEqual(row[name]["remoteIP"], "127.0.0.1")
        self.assertFalse(row["water-can"]["contentOK"])
        self.assertEqual(row["water-can"]["status"], 503)
        self.assertEqual(row["water-can"]["phase"], "http")

    def test_connection_failure_is_distinct_from_http_response(self):
        self.server.shutdown()
        self.server.server_close()
        row = self.sample(self.origin)
        for name in ("ui", "auth", "setup"):
            self.assertFalse(row[name]["contentOK"])
            self.assertEqual(row[name]["status"], 0)
            self.assertEqual(row[name]["phase"], "tcp")
            self.assertEqual(row[name]["curlExit"], 7)


if __name__ == "__main__":
    unittest.main()
