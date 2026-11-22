#!/usr/bin/env -S uv run --script
# SPDX-License-Identifier: GPL-2.0-or-later
# /// script
# requires-python = ">=3.11"
# dependencies = []
# ///
"""Tests of the first-start steps of tools/linux/additions/agent: network wait, apt options, repair, step order,
codes and percent, cancel, free space, the log scrub. The unit tests use the fake host and runner of
test_additions_agent.py with a fake clock. The process tests start fake apt-get, dpkg and useradd programs
(small shell scripts on PATH) through the real Runner."""
import os
import sys
import unittest

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import test_additions_agent as base  # noqa: E402

agent, caps_mod, ADD = base.agent, base.caps_mod, base.ADD
APT_STEP = {"action": "apps.install", "ids": ["git"]}
WAIT = "Waiting for the internet"


class NetworkWait(base.Case):
    def setUp(self):
        super().setUp()
        self.make_root(tux_user=True)

    def waits(self):
        return [e for e in self.host.of("step") if e["msg"] == WAIT]

    def test_network_back_at_60_seconds_runs_the_step(self):
        t0 = self.clk.t
        self.net = lambda: self.clk.t - t0 >= 60
        self.run_job([APT_STEP])
        self.assertEqual(self.final()[0][0], "ok")
        self.assertEqual(len(self.waits()), 6)  # at 0, 10 ... 50 s
        self.assertTrue(all(e["status"] == "running" and e["i"] == 0 for e in self.waits()))
        self.assertLess(sum(self.clk.slept), 90)
        self.assertEqual(len(self.runner.called("apt-get", "install")), 1)

    def test_network_never_back_fails_with_no_network_after_180_seconds(self):
        self.net = False
        self.run_job([APT_STEP, {"action": "hostname.set", "name": "later"}])
        failed = [e for e in self.host.of("step") if e["status"] == "failed"][0]
        self.assertEqual((failed["msg"], failed["code"]), ("No network", "no_network"))
        self.assertGreaterEqual(sum(self.clk.slept), 180)
        self.assertLess(sum(self.clk.slept), 200)
        self.assertEqual(self.runner.called("apt-get"), [])
        self.assertEqual(len(self.waits()), 18)
        self.assertEqual(self.final()[1][0], "ok")  # the host name step needs no network

    def test_a_step_that_needs_no_network_does_not_wait(self):
        self.net = False
        self.run_job([{"action": "hostname.set", "name": "x"}])
        self.assertEqual(self.clk.slept, [])


class AptOptions(base.Case):
    def test_every_apt_call_has_retries_and_a_lock_timeout(self):
        self.make_root(tux_user=True)
        self.run_job([APT_STEP, {"action": "system.update"}])
        calls = self.runner.called("apt-get")
        self.assertEqual([c.argv[1] for c in calls], ["update", "install", "update", "upgrade"])
        for c in calls:
            joined = " ".join(c.argv)
            self.assertIn("-o Acquire::Retries=3", joined, c.argv)
            self.assertIn("-o DPkg::Lock::Timeout=120", joined, c.argv)


class Dependencies(base.Case):
    def make_blocked_account(self):
        """An account of another id: user.setup refuses it."""
        self.make_root()
        with open(self.root / "etc/passwd", "a") as f:
            f.write("bob:x:1001:1001::/home/bob:/bin/bash\n")

    def test_a_failed_account_step_skips_only_the_desktop_and_the_key(self):
        self.make_blocked_account()
        self.run_job([{"action": "user.setup", "name": "bob", "password": "pw-1234"},
                      {"action": "hostname.set", "name": "boxy"},
                      {"action": "desktop.install", "id": "labwc"},
                      {"action": "ssh.configure", "enabled": False, "authorized_key": base.KEY},
                      {"action": "ssh.configure", "enabled": False},
                      APT_STEP, {"action": "system.update"}])
        f = self.final()
        self.assertEqual([f[i][0] for i in range(7)], ["failed", "ok", "skipped", "skipped", "ok", "ok", "ok"])
        self.assertIn("step 1", f[2][1])
        self.assertIn("Setting up the account", f[2][1])
        self.assertEqual(f[2][1], f[3][1])
        failed = [e for e in self.host.of("step") if e["status"] == "failed"]
        self.assertEqual([(e["i"], e["code"]) for e in failed], [(0, "account_refused")])
        self.assertFalse(self.host.of("done")[0]["ok"])
        self.assertEqual(self.runner.called("apt-get", "install")[0].argv[-1], "git")
        self.assertEqual(len(self.runner.called("apt-get", "install")), 1)  # the desktop did not install

    def test_apps_and_update_do_not_need_the_desktop(self):
        self.make_root(tux_user=True)
        self.runner.when(["apt-get", "install"], rc=100, out="E: broken\n")
        self.run_job([{"action": "desktop.install", "id": "labwc"}, APT_STEP, {"action": "system.update"}])
        f = self.final()
        self.assertEqual([f[i][0] for i in range(3)], ["failed", "failed", "ok"])
        self.assertEqual(len(self.runner.called("apt-get", "install")), 2)

    def test_a_skipped_step_does_not_hide_a_later_independent_one(self):
        self.make_blocked_account()
        self.run_job([{"action": "user.setup", "name": "bob"}, {"action": "desktop.install", "id": "labwc"},
                      {"action": "hostname.set", "name": "later"}])
        self.assertEqual([self.final()[i][0] for i in range(3)], ["failed", "skipped", "ok"])

    def test_the_account_step_that_works_lets_the_desktop_run(self):
        self.make_root(tux_user=True)
        self.run_job([{"action": "user.setup", "name": "tux", "password": "pw-1234"},
                      {"action": "desktop.install", "id": "labwc"}])
        self.assertEqual([self.final()[i][0] for i in range(2)], ["ok", "ok"])

    def test_bad_input_has_a_code(self):
        self.make_root(tux_user=True)
        self.run_job([{"action": "user.setup", "name": "Bad Name"}, {"action": "user.setup", "name": "ok", "password": "a\x01bcd"}])
        codes = [(e["i"], e["code"]) for e in self.host.of("step") if e["status"] == "failed"]
        self.assertEqual(codes, [(0, "account_refused"), (1, "password_refused")])


if __name__ == "__main__":
    unittest.main()
