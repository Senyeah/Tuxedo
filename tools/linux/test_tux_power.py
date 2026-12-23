#!/usr/bin/env -S uv run
# SPDX-License-Identifier: GPL-2.0-or-later
# /// script
# requires-python = ">=3.9"
# dependencies = []
# ///
"""Tests tux-power (tux-guest 1.14.0) with a device in memory: it waits, asks, and goes on to the next step when one fails or hangs.
Nothing here turns this computer off: every command is a stand-in. The real path is checked in a guest by shutdown-check.py."""
import http.server
import importlib.machinery
import importlib.util
import os
import threading
import time
import unittest
from unittest import mock

HERE = os.path.dirname(os.path.abspath(__file__))
path = os.path.join(HERE, "tux-guest", "usr", "lib", "tux", "tux-power")
spec = importlib.util.spec_from_loader("tux_power", importlib.machinery.SourceFileLoader("tux_power", path))
tp = importlib.util.module_from_spec(spec)
spec.loader.exec_module(tp)


class Done(BaseException):
    """Ends the helper's endless loop."""


class Steps(unittest.TestCase):
    def turn_off(self, rc=0):
        """The steps in order, with the logout, the commands and the waits replaced."""
        did = []
        with mock.patch.object(tp, "say", lambda s: did.append(s)), \
                mock.patch.object(tp, "log_out", lambda: did.append("log_out")), \
                mock.patch.object(tp, "run", lambda cmd, t, **k: (did.append(" ".join(cmd)), (rc, ""))[1]), \
                mock.patch.object(tp.os, "sync", lambda: None), mock.patch.object(tp, "sysrq", lambda: did.append("sysrq")), \
                mock.patch.object(tp.time, "sleep", lambda s: did.append(s)):
            tp.turn_off()
        return did

    def test_every_step_in_order(self):
        self.assertEqual(self.turn_off(), [
            "asked", "logout", "log_out", "stopping", "systemctl --no-block --no-wall --ignore-inhibitors poweroff", tp.STOP_S,
            "forced", "systemctl kill --signal=KILL user.slice system.slice", "systemctl --no-wall --force poweroff", tp.FORCE_S, "sysrq"])

    def test_a_refusal_by_logind_goes_to_systemd_and_units_keep_their_time(self):
        did = self.turn_off(rc=1)
        i = did.index("systemctl --no-block --job-mode=replace-irreversibly start poweroff.target")
        self.assertEqual(did[i + 1:i + 3], [tp.STOP_S, "forced"])

    def test_a_systemctl_that_hangs_is_forced(self):
        self.assertIn("systemctl --no-wall --force poweroff", self.turn_off(rc=None))

    def test_never_forced_twice(self):
        """--force --force cuts the power with file systems mounted."""
        self.assertFalse([s for s in self.turn_off() if str(s).count("--force") > 1])

    def test_run_has_a_limit(self):
        t = time.monotonic()
        self.assertEqual(tp.run(["sleep", "5"], 0.2), (None, ""))
        self.assertLess(time.monotonic() - t, 2)
        self.assertEqual(tp.run(["/nonexistent"], 1), (None, ""))


class Logout(unittest.TestCase):
    def log_out(self, answers, limit=0.6):
        calls = []

        def user_bus(bus, args, deadline):
            calls.append(args[-1])
            return 0, answers(args[-1], len(calls))
        t = time.monotonic()
        with mock.patch.object(tp.glob, "glob", lambda p: ["/run/user/1000/bus"]), mock.patch.object(tp, "user_bus", user_bus):
            tp.log_out(limit)
        return calls, time.monotonic() - t

    def test_plasma_logs_out_and_ends(self):
        calls, took = self.log_out(lambda name, n: "b false" if name == "org.kde.KWin" else "b true")
        self.assertEqual(calls, ["org.kde.ksmserver", "logout", "org.kde.KWin"])
        self.assertLess(took, 0.5)

    def test_another_desktop_is_left_alone(self):
        self.assertEqual(self.log_out(lambda name, n: "b false")[0], ["org.kde.ksmserver"])

    def test_a_desktop_that_stays_loses_its_turn(self):
        self.assertLess(self.log_out(lambda name, n: "b true")[1], 1.5)


class Device(http.server.BaseHTTPRequestHandler):
    answers = []  # (status, seq, body)
    seen = []

    def do_GET(self):
        Device.seen.append(self.path)
        status, seq, body = Device.answers.pop(0) if Device.answers else (503, 0, "")
        self.send_response(status)
        self.send_header("X-Tux-Seq", str(seq))
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body.encode())

    def log_message(self, *a):
        pass


class Loop(unittest.TestCase):
    def setUp(self):
        self.server = http.server.HTTPServer(("127.0.0.1", 0), Device)
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.addCleanup(self.server.server_close)
        self.addCleanup(self.server.shutdown)

    def loop(self, answers):
        Device.answers, Device.seen = list(answers), []
        slept = []

        def sleep(s):
            slept.append(s)
            if not Device.answers:
                raise Done
        off = mock.Mock(side_effect=Done)
        with mock.patch.multiple(tp, HOST="127.0.0.1", PORT=self.server.server_port, turn_off=off), \
                mock.patch.object(tp.time, "sleep", sleep), self.assertRaises(Done):
            tp.main()
        return off.called, slept

    def test_turns_off_only_when_asked(self):
        called, _ = self.loop([(200, 4, "off 0\n"), (200, 5, "off 1\n")])
        self.assertTrue(called)
        self.assertEqual(Device.seen, ["/.tux/power?since=0", "/.tux/power?since=4"])

    def test_an_older_device_is_left_in_peace(self):
        called, slept = self.loop([(404, 0, "")])
        self.assertFalse(called)
        self.assertEqual(slept, [600])


if __name__ == "__main__":
    unittest.main(verbosity=2)
