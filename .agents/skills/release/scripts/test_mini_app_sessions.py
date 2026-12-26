#!/usr/bin/env python3
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import Mock, patch
from urllib.parse import urlsplit

import mini_app_sessions as sessions


class LocalMiniAppSessionsTest(unittest.TestCase):
    def test_selected_actors_get_temporary_sessions_and_logout(self):
        with tempfile.TemporaryDirectory() as directory:
            actors = Path(directory) / "actors.json"
            actors.write_text(json.dumps({
                "customer": {"phone": "+12025550101"},
                "provider": {"phone": "+12025550102"},
                "bills": {"phone": "+12025550103", "zonityId": "zone-a", "deniedScopeId": "zone-b"},
            }))
            actors.chmod(0o600)
            fake = Mock()
            fake.origins = {"app": urlsplit("https://app.lab.test"), "provider": urlsplit("https://staff.lab.test")}
            fake.login.side_effect = lambda audience, phone: ("cookie", "fixture-" + phone)
            with patch.object(sessions, "LocalOTP", return_value=fake):
                with sessions.local_otp_sessions(actors, ["bills"], "tester@192.0.2.1", "192.0.2.1", True) as filename:
                    path = Path(filename)
                    self.assertEqual(path.stat().st_mode & 0o777, 0o600)
                    data = json.loads(path.read_text())
                    self.assertEqual(set(data), {"customer", "bills"})
                    self.assertEqual(data["bills"]["deniedScopeId"], "zone-b")
                    self.assertNotIn("phone", data["customer"])
                self.assertFalse(path.exists())
                self.assertEqual([call.args for call in fake.login.call_args_list], [("app", "+12025550101"), ("provider", "+12025550103")])
                self.assertEqual([call.args[:4] for call in fake.post.call_args_list], [("app", "logout", {}, 200), ("provider", "logout", {}, 200)])

    def test_real_delivery_mode_is_rejected_before_login(self):
        config = Mock(stdout="hostname 192.0.2.1\n")
        with patch.object(sessions.subprocess, "run", return_value=config), \
                patch.object(sessions.socket, "getaddrinfo", return_value=[(0, 0, 0, "", ("192.0.2.1", 0))]), \
                patch.object(sessions.LocalOTP, "remote", return_value="event\nhttps://app.lab.test\nhttps://staff.lab.test"):
            with self.assertRaisesRegex(ValueError, "installed auth service's local delivery mode"):
                sessions.LocalOTP("tester@192.0.2.1", "192.0.2.1", True)

    def test_invalid_scope_or_unprotected_actor_file_is_rejected(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "actors.json"
            path.write_text(json.dumps({"customer": {"phone": "+12025550101"},
                "bills": {"phone": "+12025550102", "zonityId": "same", "deniedScopeId": "same"}}))
            path.chmod(0o644)
            with self.assertRaisesRegex(ValueError, "protected regular file"):
                sessions.read_actors(path, ["bills"])
            path.chmod(0o600)
            with self.assertRaisesRegex(ValueError, "distinct authorized and denied scope IDs"):
                sessions.read_actors(path, ["bills"])


if __name__ == "__main__":
    unittest.main()
