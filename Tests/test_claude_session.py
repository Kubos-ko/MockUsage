"""Offline renewal tests. No real CLI, provider requests or container access."""
import fcntl
import json
import os
import pathlib
import subprocess
import tempfile
import time
import unittest
from unittest.mock import patch

from test_collector import c


class ClaudeSessionTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.home = pathlib.Path(directory.name)
        self.credentials = self.home / ".credentials.json"
        self.marker = self.home / ".mockusage-renewal"
        self.write_session()
        self.start(patch.dict(os.environ, {"CLAUDE_CONFIG_DIR": directory.name}, clear=True))
        self.start(patch.object(c, "detect_runtime_version", return_value="2.1.352"))
        self.start(patch.object(c.subprocess, "run", return_value=subprocess.CompletedProcess([], 0, "2.1.352")))
        self.cli = self.start(patch.object(c.subprocess, "Popen"))
        self.process = self.cli.return_value.__enter__.return_value
        self.process.poll.return_value = 0
        self.read = self.start(patch.object(c, "request", side_effect=[{"five_hour": {"utilization": 42}}, {}]))
        self.submit = self.start(patch.object(c, "submit_once", side_effect=AssertionError("Unexpected submission")))

    def start(self, patcher):
        self.addCleanup(patcher.stop)
        return patcher.start()

    def tearDown(self):
        self.submit.assert_not_called()

    def write_session(self, **overrides):
        fields = dict(accessToken="synthetic-old", refreshToken="synthetic-renewal", expiresAt=1)
        fields.update(overrides)
        self.credentials.write_text(json.dumps({"claudeAiOauth": fields}))

    def rotate(self):
        self.write_session(accessToken="synthetic-new", expiresAt=(time.time() + 3600) * 1000)

    def assert_failure(self, expected, operation=None):
        with self.assertRaises(c.FetchError) as error:
            (operation or (lambda: c.collect("claude")))()
        self.assertEqual(error.exception.code, expected)

    def test_expired_session_sends_only_initialize_and_reads_new_credentials(self):
        self.process.poll.return_value = None
        self.process.stdin.flush.side_effect = self.rotate
        result = c.collect("claude")
        self.assertEqual(result["windows"][0]["usedPercent"], 42)
        self.assertNotIn("synthetic-", json.dumps(result))
        self.cli.assert_called_once()
        command = self.cli.call_args.args[0]
        for flag in ["--safe-mode", "--strict-mcp-config", "--no-session-persistence", "--no-chrome"]:
            self.assertIn(flag, command)
        self.assertEqual(command[command.index("--tools") + 1], "")
        self.assertEqual(self.cli.call_args.kwargs["stdout"], subprocess.DEVNULL)
        self.assertEqual(self.cli.call_args.kwargs["stderr"], subprocess.DEVNULL)
        self.assertEqual(self.cli.call_args.kwargs["env"]["DISABLE_AUTOUPDATER"], "1")
        self.process.stdin.write.assert_called_once()
        self.assertEqual(json.loads(self.process.stdin.write.call_args.args[0]), {
            "type": "control_request", "request_id": "session", "request": {"subtype": "initialize"}})
        self.assertEqual(self.read.call_count, 2)
        for call in self.read.call_args_list:
            self.assertEqual(call.args[1]["Authorization"], "Bearer synthetic-new")
        self.assertEqual(self.marker.read_bytes(), b"1")
        self.assertEqual(self.marker.stat().st_mode & 0o777, 0o600)

    def test_failed_cli_backs_off_but_new_login_is_recognized_immediately(self):
        self.assert_failure("renewal_pending")
        self.assert_failure("renewal_pending")
        self.cli.assert_called_once()
        self.read.assert_not_called()
        self.rotate()
        self.assertEqual(c.collect("claude")["provider"], "claude")
        self.cli.assert_called_once()

    def test_timeout_and_later_retry_are_bounded(self):
        self.process.communicate.side_effect = subprocess.TimeoutExpired("claude", 2)
        self.assert_failure("renewal_pending")
        self.process.kill.assert_called_once()
        self.process.wait.assert_called_once()
        os.utime(self.marker, (1, 1))
        self.process.communicate.side_effect = None
        self.process.stdin.flush.side_effect = self.rotate
        self.assertEqual(c.collect("claude")["provider"], "claude")
        self.assertEqual(self.cli.call_count, 2)

    def test_shared_login_cannot_start_two_renewals(self):
        with self.marker.open("wb") as marker:
            fcntl.flock(marker, fcntl.LOCK_EX)
            self.assert_failure("renewal_pending")
        self.cli.assert_not_called()
        self.read.assert_not_called()

    def test_ended_missing_and_overridden_sessions_stay_manual(self):
        for fields, code in [({"loginEnded": True}, "login_ended"), ({"accessToken": None}, "missing_credentials"),
                             ({"refreshToken": None}, "credentials_expired")]:
            self.write_session(**fields)
            self.assert_failure(code)
        self.write_session()
        with patch.dict(os.environ, {"ANTHROPIC_AUTH_TOKEN": "fixture"}):
            self.assert_failure("credentials_expired")
        self.cli.assert_not_called()
        self.read.assert_not_called()

    def test_only_verified_usage_reads_can_renew(self):
        for version in ["2.1.325", "2.1.352-beta", "unknown"]:
            with patch.object(c, "detect_runtime_version", return_value=version):
                self.assert_failure("credentials_expired")
        self.assert_failure("credentials_expired", lambda: c.collect_models("claude", "unavailable"))
        self.assert_failure("credentials_expired", lambda: c.claude_headers(time.time()))
        with patch.dict(c.READ_ONLY_FALLBACKS, {"claude": "claude-oauth-v2"}), \
                patch.object(c, "detect_runtime_version", return_value="unknown"):
            self.assert_failure("credentials_expired")
        self.cli.assert_not_called()
        self.read.assert_not_called()

    def test_rejection_of_an_unexpired_token_is_not_replayed(self):
        self.rotate()
        self.read.side_effect = c.FetchError("http_401")
        self.assert_failure("http_401")
        self.cli.assert_not_called()
        self.read.assert_called_once()
