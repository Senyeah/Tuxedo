#!/usr/bin/env -S uv run --script
# SPDX-License-Identifier: GPL-2.0-or-later
# /// script
# requires-python = ">=3.11"
# dependencies = []
# ///
"""Tests of the first-start steps of tools/linux/additions/agent: network wait, apt options, repair, step order,
codes and percent, cancel, free space, the log scrub. The unit tests use the fake host and runner of
test_additions_agent.py with a fake clock. The process tests start fake apt-get, dpkg and useradd programs
(small shell scripts, the only programs on PATH) through the real Runner."""
import json
import os
import stat
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import test_additions_agent as base  # noqa: E402

agent, caps_mod, ADD = base.agent, base.caps_mod, base.ADD
APT_STEP = {"action": "apps.install", "ids": ["git"]}
WAIT = "Waiting for the internet"
SYSTEM = {"action": "system.update"}

# Fake programs for the real Runner. $FAKE_DIR holds their state: calls (one line for each call), apt.mode and flags.
APT_GET = r"""#!/bin/sh
PATH=/bin:/usr/bin
F=$FAKE_DIR
echo "apt-get $*" >> $F/calls
fd=; lockopt=0; sub=
for a in "$@"; do
  case $a in
    APT::Status-Fd=*) fd=${a#APT::Status-Fd=};;
    DPkg::Lock::Timeout=*) lockopt=1;;
    update|install|upgrade) [ -n "$sub" ] || sub=$a;;
  esac
done
st() { [ -n "$fd" ] && printf '%s\n' "$1" >&$fd; return 0; }
mode=ok; [ -r $F/apt.mode ] && mode=$(cat $F/apt.mode)
case " $* " in *" -f "*) if [ -e $F/fixfail ]; then echo "E: Unmet dependencies. Try 'apt --fix-broken install'."; exit 100; fi;; esac
case $mode in
  nospace)
    echo "dpkg: error processing archive /var/cache/apt/archives/x.deb (--unpack):"
    echo " failed to write (No space left on device)"
    exit 100;;
  lock)
    if [ -e $F/lock ]; then
      if [ $lockopt = 1 ]; then n=0; while [ -e $F/lock ] && [ $n -lt ${FAKE_LOCK_WAIT:-30} ]; do sleep 0.1; n=$((n+1)); done; fi
      if [ -e $F/lock ]; then echo "E: Could not get lock /var/lib/dpkg/lock-frontend. It is held by process 99 (apt-get)"; exit 100; fi
    fi;;
  slow|stubborn)
    touch $F/started $F/dpkg.broken
    if [ $mode = stubborn ]; then trap '' TERM; else trap 'touch $F/got_term; exit 143' TERM; fi
    echo "Unpacking something big"
    i=0; while [ $i -lt 300 ]; do sleep 0.1; i=$((i+1)); done
    exit 0;;
  echo)
    s=$(cat $F/secret); h=$(( ${#s} / 2 ))
    printf 'password was: %s' "$(printf '%s' "$s" | cut -c1-$h)"; sleep 0.4
    printf '%s\n' "$(printf '%s' "$s" | cut -c$((h+1))-)"
    exit 0;;
esac
case $sub in
  update) for i in 0 25 50 75 100; do st "dlstatus:1:$i.0000:Retrieving"; done;;
  install|upgrade)
    for i in 0 20 40 60 80 100; do st "dlstatus:1:$i.0000:Retrieving file 1 of 1"; done
    st "dlstatus:2:10.0000:the next file starts at a lower value"
    st "pmstatus:dpkg-exec:0:Running dpkg"
    for i in 10 30 50 70 90 100; do st "pmstatus:pkg:$i.5:Installing pkg"; done
    st "pmstatus:x:150:over"; st "pmstatus:x:-5:under"; st "pmstatus:x:abc:junk"; st "garbage"
    echo "Setting up the packages";;
esac
exit 0
"""
DPKG = r"""#!/bin/sh
PATH=/bin:/usr/bin
echo "dpkg $*" >> $FAKE_DIR/calls
case "$1" in
  --audit) if [ -e $FAKE_DIR/dpkg.broken ]; then echo "The following packages are only half configured:"; echo " tux-fake  a package"; fi;;
  --configure) rm -f $FAKE_DIR/dpkg.broken;;
esac
exit 0
"""
USERADD = r"""#!/bin/sh
PATH=/bin:/usr/bin
echo "useradd $*" >> $FAKE_DIR/calls
for a; do name=$a; done
echo "$name:x:1000:1000::/home/$name:/bin/bash" >> $FAKE_ROOT/etc/passwd
mkdir -p $FAKE_ROOT/home/$name
exit 0
"""
DPKG_QUERY = r"""#!/bin/sh
PATH=/bin:/usr/bin
[ -r $FAKE_DIR/packages ] && while read n v; do printf 'ii \t%s\t%s\n' "$n" "$v"; done < $FAKE_DIR/packages
exit 0
"""
QUIET = ("chpasswd passwd systemctl hostnamectl usermod gpasswd pgrep loginctl pkill umount systemd-escape ssh-keygen "
         "sshd ip groupmod").split()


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
        self.run_job([APT_STEP, SYSTEM])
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
                      APT_STEP, SYSTEM])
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
        self.run_job([{"action": "desktop.install", "id": "labwc"}, APT_STEP, SYSTEM])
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
        self.run_job([{"action": "user.setup", "name": "Bad Name"},
                      {"action": "user.setup", "name": "ok", "password": "a\x01bcd"}])
        codes = [(e["i"], e["code"]) for e in self.host.of("step") if e["status"] == "failed"]
        self.assertEqual(codes, [(0, "account_refused"), (1, "password_refused")])


class Shapes(base.Case):
    """The events the app parses: old fields stay, the new ones are optional."""

    def test_events_without_a_reason_have_the_old_shape(self):
        self.make_root(tux_user=True)
        self.run_job([{"action": "hostname.set", "name": "plain"}, {"action": "format.disk"}, SYSTEM])
        for e in self.host.of("step"):
            extra = set(e) - {"t", "job", "i", "status", "msg"}
            if e["status"] == "failed":
                self.assertEqual(extra, {"code"} & set(e), e)
            else:
                self.assertEqual(extra, set(), e)  # ok, skipped and running have no code and, with no apt output, no pct

    def test_pct_only_on_running_events_and_code_only_on_failed(self):
        self.make_root(tux_user=True)
        a = self.agent()
        a.job_id, a.sink = "j", agent.LogSink(lambda t: None, [])
        a.step_i = 3
        a.progress = agent.Progress(lambda pct: a.step_event(3, "running", "Installing applications", pct=pct), a.clock, 0)
        a.progress.line("pmstatus:p:42:Installing p")
        a.step_event(3, "failed", "x", "apt")
        a.step_event(3, "ok", "done")
        evs = self.host.events
        self.assertEqual(evs[0], {"t": "step", "job": "j", "i": 3, "status": "running", "msg": "Installing applications", "pct": 71})
        self.assertEqual(evs[1], {"t": "step", "job": "j", "i": 3, "status": "failed", "msg": "x", "code": "apt"})
        self.assertEqual(evs[2], {"t": "step", "job": "j", "i": 3, "status": "ok", "msg": "done"})


class ProgressRules(unittest.TestCase):
    def make(self, gap=2.0):
        self.out, self.now = [], [0.0]
        return agent.Progress(self.out.append, lambda: self.now[0], gap)

    def test_ranges_and_order(self):
        p = self.make(0)
        p.mode = "update"
        p.line("dlstatus:1:100.0000:Retrieving")
        p.mode = "install"
        for line in ("dlstatus:1:0:x", "dlstatus:1:100:x", "pmstatus:a:0:x", "pmstatus:a:100:x"):
            p.line(line)
        self.assertEqual(self.out, [10, 50, 100])

    def test_a_lower_value_never_goes_out(self):
        p = self.make(0)
        for line in ("pmstatus:a:80:x", "pmstatus:a:20:x", "pmstatus:a:90:x"):
            p.line(line)
        self.assertEqual(self.out, [90, 95])

    def test_junk_is_ignored_and_values_are_clamped(self):
        p = self.make(0)
        for line in ("", "garbage", "pmstatus:a", "pmstatus:a:nan:x", "pmstatus:a:inf:x", "dlstatus:1:x:y", "pmerror:a:50:x",
                     "pmstatus:a:900:x", "pmstatus:a:-4:x"):
            p.line(line)
        self.assertEqual(self.out, [100])

    def test_events_are_spaced_by_the_gap(self):
        p = self.make(2.0)
        p.line("pmstatus:a:10:x")
        p.line("pmstatus:a:20:x")  # 0 s later: held back
        self.now[0] = 1.0
        p.line("pmstatus:a:30:x")
        self.assertEqual(len(self.out), 1)
        self.now[0] = 2.5
        p.line("pmstatus:a:40:x")
        self.assertEqual(self.out, [55, 70])


class ProcCase(base.Case):
    """The agent with its real Runner, and fake programs as the only programs on PATH (nothing of the Mac runs)."""

    def setUp(self):
        super().setUp()
        self.make_root()
        self.fake = Path(self.tmp) / "fake"
        bindir = self.fake / "bin"
        bindir.mkdir(parents=True)
        for name, text in (("apt-get", APT_GET), ("dpkg", DPKG), ("useradd", USERADD), ("dpkg-query", DPKG_QUERY)):
            self.script(bindir / name, text)
        for name in QUIET:
            self.script(bindir / name, '#!/bin/sh\necho "%s $*" >> $FAKE_DIR/calls\nexit 0\n' % name)
        os.environ["FAKE_DIR"], os.environ["FAKE_ROOT"] = str(self.fake), str(self.root)
        os.environ.pop("FAKE_LOCK_WAIT", None)
        self.runner = caps_mod.Runner(cancel_every=0.2, grace=1.0)
        self.runner.PATH = str(bindir)

    @staticmethod
    def script(path, text):
        path.write_text(text)
        path.chmod(path.stat().st_mode | stat.S_IXUSR)

    def mode(self, name):
        (self.fake / "apt.mode").write_text(name)

    def flag(self, name, on=True):
        (self.fake / name).unlink(missing_ok=True)
        if on:
            (self.fake / name).write_text("")

    def calls(self):
        f = self.fake / "calls"
        return f.read_text().splitlines() if f.exists() else []

    def agent(self, **kw):
        kw.setdefault("progress_gap", 0)
        return super().agent(**kw)

    def start_job(self, steps, **kw):
        """run_job in a thread, for a test that acts while the job runs."""
        box = {}

        def go():
            try:
                self.run_job(steps, **kw)
            except BaseException as e:  # noqa: BLE001
                box["exc"] = e
        t = threading.Thread(target=go, daemon=True)
        t.start()
        return t, box

    def finish_job(self, t, box):
        t.join(30)
        self.assertFalse(t.is_alive(), "the job did not end")
        if "exc" in box:
            raise box["exc"]

    def wait_for_file(self, name, timeout=10):
        end = time.time() + timeout
        while not (self.fake / name).exists():
            self.assertLess(time.time(), end, "%s never came" % name)
            time.sleep(0.02)

    def failed(self):
        return [e for e in self.host.of("step") if e["status"] == "failed"]

    def pcts(self, i=None):
        return [e["pct"] for e in self.host.of("step") if "pct" in e and (i is None or e["i"] == i)]

    def next_run(self):
        """A second job on a new host link, as the next start of the machine."""
        self.host.close()
        self.host = base.FakeHost()
        os.environ["TUX_ADDITIONS_HOST"], os.environ["TUX_ADDITIONS_PORT"] = "127.0.0.1", str(self.host.port)


class AptProcess(ProcCase):
    def test_pct_grows_and_stays_between_0_and_100(self):
        self.run_job([APT_STEP, SYSTEM])
        self.assertEqual([self.final()[i][0] for i in range(2)], ["ok", "ok"])
        for i in (0, 1):
            p = self.pcts(i)
            self.assertGreater(len(set(p)), 4, p)
            self.assertEqual(p, sorted(p), "the percent went down: %r" % p)
            self.assertTrue(all(isinstance(x, int) and 0 <= x <= 100 for x in p), p)
            self.assertEqual(p[-1], 100)
        # the lines that the fake apt wrote to the status pipe never reach the log
        self.assertNotIn("pmstatus", "".join(e["text"] for e in self.host.of("log")))

    def test_the_status_pipe_is_an_open_descriptor_for_apt(self):
        self.run_job([APT_STEP])
        opt = [c for c in self.calls() if c.startswith("apt-get update")][0]
        self.assertRegex(opt, r"APT::Status-Fd=\d+")
        self.assertNotIn("@status-fd@", opt)

    def test_no_space_in_apt_output_is_no_space(self):
        self.mode("nospace")
        self.run_job([APT_STEP, {"action": "hostname.set", "name": "after"}])
        f = self.failed()
        self.assertEqual([(e["i"], e["code"]) for e in f], [(0, "no_space")])
        self.assertEqual(f[0]["msg"], "The disk is full")
        self.assertIn("No space left on device", "".join(e["text"] for e in self.host.of("log")))
        self.assertEqual(self.final()[1][0], "ok")

    def test_a_held_lock_that_goes_in_time_does_not_fail(self):
        self.mode("lock")
        self.flag("lock")
        threading.Timer(0.6, lambda: self.flag("lock", False)).start()
        self.run_job([APT_STEP])
        self.assertEqual(self.final()[0][0], "ok")
        self.assertIn("DPkg::Lock::Timeout=120", [c for c in self.calls() if c.startswith("apt-get update")][0])

    def test_a_lock_that_stays_fails_with_the_apt_code_and_a_plain_message(self):
        self.mode("lock")
        self.flag("lock")
        os.environ["FAKE_LOCK_WAIT"] = "3"
        self.run_job([APT_STEP])
        f = self.failed()
        self.assertEqual([(e["i"], e["code"], e["msg"]) for e in f],
                         [(0, "apt_update", "Another program is using the package manager")])

    def test_without_the_option_the_fake_lock_fails_at_once(self):
        # the fake waits only when it gets DPkg::Lock::Timeout, so the test above does show the option matters
        self.mode("lock")
        self.flag("lock")
        os.environ["FAKE_LOCK_WAIT"] = "30"
        t0 = time.time()
        r = self.runner.run(["apt-get", "update"])
        self.assertEqual(r.rc, 100)
        self.assertLess(time.time() - t0, 2)

    def test_the_failed_code_of_each_apt_step(self):
        self.make_root(tux_user=True)
        self.mode("nospace")
        self.run_job([{"action": "desktop.install", "id": "labwc"}])
        self.assertEqual(self.failed()[0]["code"], "no_space")

    def test_apt_failure_without_a_known_text_is_apt_or_apt_update(self):
        ra = base.FakeRunner(self.root, self.host)
        ra.packages = {"tux-guest": "1.11.0"}
        self.runner = ra
        ra.when(["apt-get", "update"], rc=100, out="E: some trouble\n")
        self.run_job([APT_STEP])
        self.assertEqual([(e["code"], e["msg"]) for e in self.failed()], [("apt_update", "apt-get update failed")])
        self.setUp_again()
        ra = base.FakeRunner(self.root, self.host)
        self.runner = ra
        ra.when(["apt-get", "upgrade"], rc=100, out="E: some trouble\n")
        self.run_job([SYSTEM])
        self.assertEqual([e["code"] for e in self.failed()], ["apt"])


class Repair(ProcCase):
    def test_a_broken_state_is_repaired_before_the_first_apt_call(self):
        self.flag("dpkg.broken")
        self.run_job([APT_STEP])
        c = self.calls()
        self.assertEqual(self.final()[0][0], "ok")
        i_audit = c.index("dpkg --audit")
        i_cfg = [i for i, x in enumerate(c) if x.startswith("dpkg --configure -a")][0]
        i_fix = [i for i, x in enumerate(c) if x.startswith("apt-get -f install")][0]
        i_up = [i for i, x in enumerate(c) if x.startswith("apt-get update")][0]
        self.assertLess(i_audit, i_cfg)
        self.assertLess(i_cfg, i_fix)
        self.assertLess(i_fix, i_up)
        self.assertIn("--force-confdef", c[i_cfg])
        self.assertIn("--force-confold", c[i_cfg])
        self.assertIn("Dpkg::Options::=--force-confdef", c[i_fix])
        self.assertIn("-y", c[i_fix].split())

    def test_a_clean_state_is_only_audited(self):
        self.run_job([APT_STEP])
        c = self.calls()
        self.assertEqual(c.count("dpkg --audit"), 1)
        self.assertFalse([x for x in c if x.startswith("dpkg --configure")])
        self.assertFalse([x for x in c if x.startswith("apt-get -f")])

    def test_every_apt_step_audits_again(self):
        self.run_job([APT_STEP, SYSTEM, {"action": "hostname.set", "name": "plain"}])
        self.assertEqual(self.calls().count("dpkg --audit"), 2)  # a step that runs no apt does not audit

    def test_a_repair_that_fails_fails_the_step_with_a_code(self):
        self.flag("dpkg.broken")
        self.flag("fixfail")
        self.run_job([APT_STEP, {"action": "hostname.set", "name": "after"}])
        f = self.failed()
        self.assertEqual([(e["i"], e["code"]) for e in f], [(0, "apt")])
        self.assertIn("interrupted", f[0]["msg"])
        self.assertFalse([x for x in self.calls() if x.startswith("apt-get update")])
        self.assertEqual(self.final()[1][0], "ok")


class CancelProcess(ProcCase):
    def test_a_cancel_in_a_long_apt_run_ends_it_with_sigterm_and_the_next_run_repairs(self):
        self.mode("slow")
        t, box = self.start_job([APT_STEP, SYSTEM, {"action": "hostname.set", "name": "later"}])
        self.wait_for_file("started")
        t0 = time.time()
        self.host.set_cancel()
        self.finish_job(t, box)
        self.assertLess(time.time() - t0, 6, "the cancel waited for the whole apt run")
        self.assertTrue((self.fake / "got_term").exists(), "apt-get got no SIGTERM")
        f = self.failed()
        self.assertEqual([(e["i"], e["msg"], e["code"]) for e in f], [(0, "Cancelled", "cancelled")])
        self.assertEqual([self.final()[i] for i in (1, 2)], [("skipped", "Cancelled")] * 2)
        self.assertFalse(self.host.of("done")[0]["ok"])
        self.assertTrue((self.fake / "dpkg.broken").exists())
        # the next start of the machine
        self.mode("ok")
        self.flag("started", False)
        self.next_run()
        before = len(self.calls())
        self.run_job([APT_STEP], jid="j-2")
        later = [c for c in self.calls()[before:] if c.startswith(("dpkg", "apt-get"))]
        self.assertEqual(self.final()[0][0], "ok")
        self.assertEqual(later[0], "dpkg --audit")
        self.assertTrue(later[1].startswith("dpkg --configure -a"), later[:3])
        self.assertTrue(later[2].startswith("apt-get -f install"), later[:4])
        self.assertFalse((self.fake / "dpkg.broken").exists())

    def test_a_program_that_ignores_sigterm_gets_sigkill_after_the_grace_time(self):
        self.mode("stubborn")
        t, box = self.start_job([APT_STEP])
        self.wait_for_file("started")
        t0 = time.time()
        self.host.set_cancel()
        self.finish_job(t, box)
        took = time.time() - t0
        self.assertGreaterEqual(took, 0.9, "it ended before the grace time")
        self.assertLess(took, 8)
        self.assertEqual([e["code"] for e in self.failed()], ["cancelled"])

    def test_the_cancel_flag_is_asked_while_a_program_runs(self):
        calls = []
        r = caps_mod.Runner(cancel_every=0.2, grace=1.0)
        r.PATH = "/bin:/usr/bin"

        def cancel():
            calls.append(time.time())
            return len(calls) >= 3
        res = r.run(["sleep", "20"], cancel=cancel)
        self.assertTrue(res.cancelled)
        self.assertEqual(len(calls), 3)
        self.assertLess(calls[-1] - calls[0], 2)
        self.assertLess(res.rc, 0)  # ended by a signal

    def test_a_stopping_agent_cancels_the_program(self):
        a = self.agent()
        a.stopping = True
        with self.assertRaises(agent.Cancelled):
            a.apt(["apt-get", "install"])
        self.assertEqual(self.calls(), [])


class FreeSpace(base.Case):
    def setUp(self):
        super().setUp()
        self.make_root(tux_user=True)

    def with_sizes(self, free, desktop=None, apps=None, **kw):
        a = self.agent(free_mb=lambda: free, **kw)
        if desktop is not None:
            for d in a.cat["desktops"]:
                d["installed_mb"] = desktop
        for app in a.cat["apps"]:
            if apps and app["id"] in apps:
                app["installed_mb"] = apps[app["id"]]
        return a

    def go(self, a, steps):
        a.run_job({"id": "j-1", "steps": steps})

    def test_desktop_with_too_little_space_fails_early_with_no_space(self):
        self.net = False  # the check comes before the wait for the network
        a = self.with_sizes(500, desktop=2000)
        self.go(a, [{"action": "desktop.install", "id": "plasma"}])
        f = [e for e in self.host.of("step") if e["status"] == "failed"]
        self.assertEqual([e["code"] for e in f], ["no_space"])
        self.assertIn("2000", f[0]["msg"])
        self.assertEqual(self.clk.slept, [])
        self.assertEqual(self.runner.called("apt-get"), [])

    def test_apps_with_too_little_space_fail_and_enough_space_installs(self):
        a = self.with_sizes(100, apps={"git": 60, "htop": 60})
        self.go(a, [{"action": "apps.install", "ids": ["git", "htop"]}])
        self.assertEqual([e["code"] for e in self.host.of("step") if e["status"] == "failed"], ["no_space"])
        self.setUp_again()
        a = self.with_sizes(121, apps={"git": 60, "htop": 60})
        self.go(a, [{"action": "apps.install", "ids": ["git", "htop"]}])
        self.assertEqual([e["status"] for e in self.host.of("step")], ["running", "ok"])

    def test_no_installed_mb_means_no_check(self):
        a = self.with_sizes(0)
        self.go(a, [{"action": "desktop.install", "id": "plasma"}, APT_STEP])
        self.assertEqual([e["status"] for e in self.host.of("step") if e["status"] != "running"], ["ok", "ok"])

    def test_an_app_that_is_installed_already_needs_no_space(self):
        self.runner.packages["git"] = "1"
        a = self.with_sizes(1, apps={"git": 500})
        self.go(a, [APT_STEP])
        self.assertEqual([e["status"] for e in self.host.of("step") if e["status"] != "running"], ["ok"])

    def test_the_default_free_space_is_the_disk_of_the_root(self):
        a = self.agent()
        self.assertEqual(a.free_mb(), caps_mod.disk_free_mb(str(self.root)))
        self.assertGreater(a.free_mb(), 0)


class Idempotent(base.Case):
    def jobs(self, a, password):
        a.run_job({"id": "j-%d" % (len(self.host.of("done")) + 1),
                   "steps": [{"action": "user.setup", "name": "alice", "password": password},
                             {"action": "hostname.set", "name": "alicebox"},
                             {"action": "desktop.install", "id": "labwc"}]})

    def test_a_second_run_reuses_the_account_and_resets_the_password(self):
        self.make_root()
        self.runner.when(["hostnamectl"], fn=lambda argv, _: (self.root / "etc/hostname").write_text(argv[-1] + "\n"))
        self.jobs(self.agent(), "first-pass")
        self.assertEqual(self.runner.called("useradd")[0].argv[-1], "alice")
        self.runner.calls.clear()
        self.jobs(self.agent(), "second-pass")
        self.assertEqual(self.runner.called("useradd"), [])
        self.assertEqual([c.input for c in self.runner.called("chpasswd")], ["alice:second-pass\n"])
        self.assertEqual(self.runner.called("hostnamectl"), [])  # the host name is set already
        self.assertEqual(self.runner.called("apt-get", "install"), [])  # the desktop is there already
        self.assertEqual(len(self.runner.called("passwd", "-l", "root")), 1)
        self.assertEqual([s for e in self.host.of("step") for s in [e["status"]] if s in ("ok", "failed")], ["ok"] * 6)
        self.assertEqual(json.loads(self.read("var/lib/tux/account.json"))["name"], "alice")
        self.assertEqual([l for l in self.read("etc/passwd").splitlines() if l.startswith("alice:")].__len__(), 1)

    def test_a_second_run_with_a_new_host_name_sets_it(self):
        self.make_root(tux_user=True)
        a = self.agent()
        a.run_job({"id": "j-1", "steps": [{"action": "hostname.set", "name": "one"}]})
        (self.root / "etc/hostname").write_text("one\n")
        self.runner.calls.clear()
        a.run_job({"id": "j-2", "steps": [{"action": "hostname.set", "name": "two"}]})
        self.assertEqual(len(self.runner.called("hostnamectl")), 1)

    def test_a_desktop_that_is_half_installed_is_installed_again(self):
        self.make_root(tux_user=True)
        self.runner.packages["labwc"] = "1"  # one of its packages only
        self.agent().run_job({"id": "j-1", "steps": [{"action": "desktop.install", "id": "labwc"}]})
        self.assertEqual(len(self.runner.called("apt-get", "install")), 1)


class Scrub(ProcCase):
    # a short password, one with the characters of a shell, and one with the characters of a regular expression
    PASSWORDS = ("a1b2", "p@$$ w0rd'\"\\.*+?[]{}()|^&;$(id)`x`<>~!#%", r"^(a|b)+\d{3}$")

    def all_text(self):
        return b"".join(self.host.bodies).decode("utf-8", "replace") + "".join(self.calls())

    def run_with(self, pw, step_log):
        (self.fake / "secret").write_text(pw)
        self.mode("echo")
        self.run_job([{"action": "user.setup", "name": "tux", "password": pw}, SYSTEM])

    def test_the_password_is_in_no_event_and_no_log(self):
        for pw in self.PASSWORDS:
            self.setUp_again()
            self.setUp()  # a clean fake dir
            self.run_with(pw, None)
            text = self.all_text()
            self.assertNotIn(pw, text, pw)
            logs = "".join(e["text"] for e in self.host.of("log"))
            self.assertIn("password was: ***", logs, pw)  # the program printed it, the log shows stars
            self.assertEqual(self.final()[0][0], "ok")

    def test_the_password_in_one_line_across_two_reads_is_found(self):
        pw = "split-me-in-two"
        self.run_with(pw, None)
        logs = "".join(e["text"] for e in self.host.of("log"))
        self.assertNotIn(pw[:7], logs)
        self.assertNotIn(pw[7:], logs)
        self.assertIn("password was: ***", logs)

    def test_the_message_of_an_event_never_holds_the_password_even_when_it_is_cut(self):
        a = self.agent()
        a.secrets = ["secret-pass"]
        a.job_id = "j"
        a.step_event(0, "failed", "x" * (agent.MSG_MAX - 3 - 8) + "secret-pass tail")  # the cut falls inside the password
        msg = self.host.events[-1]["msg"]
        self.assertNotIn("secret", msg)
        self.assertNotIn("pass", msg)

    def test_the_sink_finds_a_password_that_two_adds_cut_in_half(self):
        out = []
        sink = agent.LogSink(out.append, ["split-me-in-two"], interval=0)  # every add sends at once
        for part in ("pre split-m", "e-in-", "two post\n"):
            sink.add(part)
        sink.flush()
        text = "".join(out)
        self.assertEqual(text, "pre *** post\n")

    def test_a_password_of_3_characters_is_not_a_secret_and_4_is(self):
        self.assertEqual(agent.secrets_of([{"password": "abc"}, {"password": "abcd"}]), ["abcd"])
        self.assertEqual(agent.scrub("a abcd b", ["abcd"]), "a *** b")
        self.assertEqual(agent.scrub("x ab.* y", ["ab.*"]), "x *** y")  # not a pattern

    def test_the_account_marker_and_the_report_hold_no_password(self):
        self.run_with("a1b2", None)
        for rel in ("var/lib/tux/account.json", "var/lib/tux/additions.json"):
            self.assertNotIn("a1b2", self.read(rel))


class Machinery(unittest.TestCase):
    def test_the_agent_without_the_new_fields_in_the_caps_file_still_runs(self):
        r = caps_mod.Runner()
        res = r.run(["/bin/echo", "hi"])
        self.assertEqual((res.rc, res.out, res.cancelled), (0, "hi\n", False))
        self.assertEqual(tuple(res)[:2], (0, "hi\n"))

    def test_the_runner_reads_the_status_pipe_after_the_program_ends(self):
        lines = []
        r = caps_mod.Runner()
        res = r.run(["/bin/sh", "-c", 'printf "a:1\\nb:2\\npartial" >&@status-fd@'], on_status=lines.append)
        self.assertEqual(res.rc, 0)
        self.assertEqual(lines, ["a:1", "b:2"])  # a line with no end of line is not a line


if __name__ == "__main__":
    unittest.main()
