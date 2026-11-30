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
FAKE_SH = r"""#!/bin/sh
PATH=/bin:/usr/bin
F=$FAKE_DIR
echo "sh $*" >> $F/calls
mode=ok; [ -r $F/sh.mode ] && mode=$(cat $F/sh.mode)
case $mode in
  term_ok) touch $F/started; trap 'touch $F/got_term; exit 0' TERM; i=0; while [ $i -lt 300 ]; do sleep 0.1; i=$((i+1)); done;;
esac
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
        self.assertEqual(f[2][1], "Skipped: it needs the account step")
        self.assertEqual(f[2][1], f[3][1])
        self.assertFalse(any(ch.isdigit() for ch in f[2][1]))
        skipped = [e for e in self.host.of("step") if e["status"] == "skipped"]
        self.assertEqual([(e["i"], e["needs"]) for e in skipped], [(2, "user.setup"), (3, "user.setup")])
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
        kw.setdefault("apt_grace", 1)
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

    def test_a_media_app_has_the_media_repository_for_its_install_only(self):
        a = self.agent()
        src = self.root / "etc/apt/sources.list.d/tux-additions-media.list"
        seen = {}
        self.runner.hooks.append(lambda argv: seen.setdefault(argv[1], src.read_text() if src.exists() else None)
                                 if argv[0] == "apt-get" else None)
        self.go(a, [{"action": "apps.install", "ids": ["insights", "git"]}])
        self.assertEqual([e["status"] for e in self.host.of("step")], ["running", "ok"])
        want = "deb [signed-by=/usr/share/keyrings/tux-archive.gpg] file:%s/apt trixie main\n" % a.tree
        self.assertEqual((seen.get("update"), seen.get("install")), (want, want))
        self.assertFalse(src.exists())

    def test_a_media_source_left_by_a_killed_job_goes_at_the_next_job(self):
        a = self.agent()
        src = self.root / "etc/apt/sources.list.d/tux-additions-media.list"
        src.parent.mkdir(parents=True, exist_ok=True)
        src.write_text("deb [signed-by=/usr/share/keyrings/tux-archive.gpg] file:/var/lib/tux/additions/gone/apt trixie main\n")
        seen = []
        self.runner.hooks.append(lambda argv: seen.append(src.exists()) if argv[0] == "apt-get" else None)
        self.go(a, [APT_STEP])
        self.assertEqual(set(seen), {False})
        self.assertFalse(src.exists())

    def test_an_app_not_on_the_media_adds_no_repository(self):
        a = self.agent()
        src = self.root / "etc/apt/sources.list.d/tux-additions-media.list"
        seen = []
        self.runner.hooks.append(lambda argv: seen.append(src.exists()) if argv[0] == "apt-get" else None)
        self.go(a, [APT_STEP])
        self.assertEqual(set(seen), {False})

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

    def test_a_tick_sends_the_text_that_waits_when_the_interval_is_over(self):
        out, now = [], [0.0]
        sink = agent.LogSink(out.append, [], interval=1.0, clock=lambda: now[0])
        sink.add("Need to get 300 MB\n")
        sink.tick()
        self.assertEqual(out, [])  # the interval is not over
        now[0] = 1.5
        sink.tick()
        self.assertEqual(out, ["Need to get 300 MB\n"])
        sink.tick()
        self.assertEqual(len(out), 1)  # nothing new

    def test_a_password_of_3_characters_is_not_a_secret_and_4_is(self):
        self.assertEqual(agent.secrets_of([{"password": "abc"}, {"password": "abcd"}]), ["abcd"])
        self.assertEqual(agent.scrub("a abcd b", ["abcd"]), "a *** b")
        self.assertEqual(agent.scrub("x ab.* y", ["ab.*"]), "x *** y")  # not a pattern

    def test_the_account_marker_and_the_report_hold_no_password(self):
        self.run_with("a1b2", None)
        for rel in ("var/lib/tux/account.json", "var/lib/tux/additions.json"):
            self.assertNotIn("a1b2", self.read(rel))


class RepairSafety(base.Case):
    def setUp(self):
        super().setUp()
        self.make_root(tux_user=True)
        self.audit = lambda: self.runner.when(["dpkg", "--audit"], out="The following packages are only half configured:\n x\n")

    def test_the_repair_call_cannot_remove_a_package(self):
        self.audit()
        self.run_job([APT_STEP])
        fix = self.runner.called("apt-get", "-f", "install")[0]
        for flag in ("--no-remove", "--no-install-recommends", "-y"):
            self.assertIn(flag, fix.argv)
        self.assertLess(fix.argv.index("install"), fix.argv.index("--no-remove"))

    def test_repair_calls_have_a_short_timeout_and_a_long_grace(self):
        self.audit()
        self.run_job([APT_STEP])
        cfg = self.runner.called("dpkg", "--configure", "-a")[0]
        fix = self.runner.called("apt-get", "-f", "install")[0]
        self.assertEqual((cfg.timeout, fix.timeout), (600, 600))
        self.assertEqual((cfg.grace, fix.grace), (agent.APT_GRACE, agent.APT_GRACE))
        self.assertEqual(agent.APT_GRACE, 60)
        for c in self.runner.called("apt-get", "install") + self.runner.called("apt-get", "update"):
            self.assertEqual((c.timeout, c.grace), (agent.APT_TIMEOUT, 60))

    def test_a_failed_repair_blocks_only_the_apt_steps_and_says_why(self):
        self.audit()
        self.runner.when(["apt-get", "-f", "install"], rc=100, out="E: Unmet dependencies\n")
        self.run_job([{"action": "hostname.set", "name": "plain"}, APT_STEP, SYSTEM])
        f = [e for e in self.host.of("step") if e["status"] == "failed"]
        self.assertEqual([(e["i"], e["code"], e["msg"]) for e in f],
                         [(1, "apt", "Linux could not finish an interrupted install"),
                          (2, "apt", "Linux could not finish an interrupted install")])
        self.assertEqual(self.final()[0][0], "ok")
        self.assertEqual(len(self.runner.called("apt-get", "-f", "install")), 1)  # the second step does not try again
        self.assertEqual(self.runner.called("apt-get", "install"), [])

    def test_a_failed_repair_with_no_network_says_the_install_needs_the_internet(self):
        self.audit()
        self.net = lambda: not self.runner.called("apt-get", "-f", "install")  # gone once the repair has failed
        self.runner.when(["apt-get", "-f", "install"], rc=100, out="E: Failed to fetch\n")
        self.run_job([APT_STEP])
        f = [e for e in self.host.of("step") if e["status"] == "failed"]
        self.assertEqual((f[0]["code"], f[0]["msg"]), ("apt", "An interrupted install needs the internet to finish"))

    def test_the_local_ssh_install_repairs_only_when_audit_lists_something(self):
        self.runner.packages.pop("openssh-server", None)
        step = {"action": "ssh.configure", "enabled": True, "port": 22}
        self.run_job([step])
        self.assertEqual(self.runner.called("dpkg", "--configure"), [])
        self.assertEqual(self.runner.called("apt-get", "-f"), [])
        self.assertEqual(self.final()[0][0], "ok")
        self.setUp_again()
        self.audit()
        self.net = False
        self.runner.when(["apt-get", "-f", "install"], rc=100, out="E: no archive\n")
        self.run_job([step])
        f = [e for e in self.host.of("step") if e["status"] == "failed"]
        self.assertEqual(f[0]["msg"], "An interrupted install needs the internet to finish")
        self.assertEqual(self.runner.called("apt-get", "update"), [])  # the local install did not start


class RunnerSafety(unittest.TestCase):
    PIDFILE = None

    def runner(self, **kw):
        r = caps_mod.Runner(**kw)
        r.PATH = "/bin:/usr/bin"
        return r

    def alive(self, pid):
        end = time.time() + 3
        while time.time() < end:
            try:
                os.kill(pid, 0)
            except ProcessLookupError:
                return False
            time.sleep(0.05)
        return True

    def pid_of(self, path):
        end = time.time() + 3
        while time.time() < end:
            try:
                return int(Path(path).read_text().strip())
            except (OSError, ValueError):
                time.sleep(0.02)
        self.fail("no pid file")

    def test_an_exception_out_of_cancel_leaves_no_child(self):
        with tempfile.TemporaryDirectory() as d:
            pf = os.path.join(d, "pid")

            def cancel():
                raise ValueError("the link sent a broken answer")
            t0 = time.time()
            with self.assertRaises(ValueError):
                self.runner(cancel_every=0.1).run(["/bin/sh", "-c", "echo $$ > %s; exec sleep 20" % pf], cancel=cancel)
            self.assertLess(time.time() - t0, 5, "run() waited for the child")
            self.assertFalse(self.alive(self.pid_of(pf)), "the child still runs")

    def test_an_exception_out_of_on_output_or_on_status_leaves_no_child(self):
        for kw in ({"on_output": lambda t: 1 / 0}, {"on_status": lambda t: 1 / 0}):
            with tempfile.TemporaryDirectory() as d:
                pf = os.path.join(d, "pid")
                script = "echo $$ > %s; echo hello; %ssleep 30" % (pf, "printf 'a:1\\n' >&%s; " % caps_mod.STATUS_FD if "on_status" in kw else "")
                script = script.replace("sleep 30", "sleep 20")
                t0 = time.time()
                with self.assertRaises(ZeroDivisionError):
                    self.runner().run(["/bin/sh", "-c", script], **kw)
                self.assertLess(time.time() - t0, 5, "run() waited for the child")
                self.assertFalse(self.alive(self.pid_of(pf)), kw)

    def test_the_group_dies_with_its_leader_not_only_the_leader(self):
        with tempfile.TemporaryDirectory() as d:
            pf = os.path.join(d, "pid")
            script = "sleep 30 & echo $! > %s; wait" % pf
            res = self.runner(cancel_every=0.1, grace=1).run(["/bin/sh", "-c", script], cancel=lambda: os.path.exists(pf))
            self.assertTrue(res.cancelled)
            self.assertFalse(self.alive(self.pid_of(pf)), "the grandchild still runs")

    def test_a_program_that_ends_with_code_0_after_the_term_is_not_cancelled(self):
        res = self.runner(cancel_every=0.1).run(["/bin/sh", "-c", "trap 'exit 0' TERM; sleep 30 & wait"], cancel=lambda: True)
        self.assertEqual((res.rc, res.cancelled), (0, False))
        res = self.runner(cancel_every=0.1).run(["/bin/sh", "-c", "trap 'exit 3' TERM; sleep 30 & wait"], cancel=lambda: True)
        self.assertEqual((res.rc, res.cancelled), (3, True))

    def test_the_next_ask_counts_from_the_end_of_the_last_poll(self):
        starts = []

        def cancel():
            starts.append(time.time())
            time.sleep(1.2)
            return len(starts) >= 2
        self.runner(cancel_every=2.0, grace=1).run(["sleep", "30"], cancel=cancel)
        self.assertGreaterEqual(starts[1] - starts[0], 3.1)  # 1.2 s poll, then 2 s

    def test_the_last_status_lines_are_read_when_stdout_closes_first(self):
        lines = []
        script = "exec >&- 2>&-; sleep 0.3; printf 'a:1\\nb:2\\n' >&%s" % caps_mod.STATUS_FD  # stdout ends first
        self.runner().run(["/bin/sh", "-c", script], on_status=lines.append)
        self.assertEqual(lines, ["a:1", "b:2"])


class CancelDetails(base.Case):
    def test_the_cancel_poll_is_short_and_a_bad_answer_is_no_cancel(self):
        import http.client

        class Link:
            timeouts = []

            def get(self, since=None, timeout=None):
                self.timeouts.append(timeout)
                raise http.client.IncompleteRead(b"x")
        a = self.agent(link=Link())
        a.job_id = "j"
        self.assertFalse(a.cancel_requested())
        self.assertEqual(Link.timeouts, [2])

    def test_a_cancel_inside_the_network_wait_ends_the_step(self):
        self.make_root(tux_user=True)
        self.net = False
        self.host.after["step"] = lambda: self.host.set_cancel() if self.host.of("step")[-1]["msg"] == WAIT else None
        self.run_job([APT_STEP])
        f = [e for e in self.host.of("step") if e["status"] == "failed"]
        self.assertEqual([(e["code"], e["msg"]) for e in f], [("cancelled", "Cancelled")])
        self.assertLess(sum(self.clk.slept), 30)


class NetworkRules(base.Case):
    def setUp(self):
        super().setUp()
        self.make_root(tux_user=True)

    def test_the_end_of_the_wait_sends_one_plain_running_event(self):
        t0 = self.clk.t
        self.net = lambda: self.clk.t - t0 >= 25
        self.run_job([APT_STEP])
        msgs = [e["msg"] for e in self.host.of("step") if e["status"] == "running"]
        self.assertEqual(msgs, ["Installing applications"] + [WAIT] * 3 + ["Installing applications"])

    def test_no_wait_means_no_extra_event(self):
        self.run_job([APT_STEP])
        self.assertEqual([e["msg"] for e in self.host.of("step") if e["status"] == "running"], ["Installing applications"])

    def test_a_job_waits_for_the_network_once(self):
        self.net = False
        self.run_job([APT_STEP, SYSTEM, {"action": "desktop.install", "id": "labwc"}])
        f = [e for e in self.host.of("step") if e["status"] == "failed"]
        self.assertEqual([e["code"] for e in f], ["no_network"] * 3)
        self.assertLess(sum(self.clk.slept), 200)
        self.assertEqual(len([e for e in self.host.of("step") if e["msg"] == WAIT]), 18)

    def test_the_next_job_waits_again(self):
        self.net = False
        a = self.agent()
        a.run_job({"id": "j-1", "steps": [APT_STEP]})
        before = sum(self.clk.slept)
        self.net = True
        a.run_job({"id": "j-2", "steps": [APT_STEP]})
        self.assertEqual(sum(self.clk.slept), before)
        self.assertEqual(self.host.of("step")[-1]["status"], "ok")


class AccountRetry(base.Case):
    def with_account(self, line, groups=True, home=True):
        self.make_root()
        with open(self.root / "etc/passwd", "a") as f:
            f.write(line)
        name, uid = line.split(":")[0], line.split(":")[2]
        if groups:
            g = (self.root / "etc/group").read_text().replace("audio:x:29:", "audio:x:29:" + name).replace("video:x:44:", "video:x:44:" + name)
            (self.root / "etc/group").write_text(g)
        if home:
            (self.root / ("home/" + name)).mkdir(parents=True, exist_ok=True)

    def setup_job(self, name="bob"):
        self.run_job([{"action": "user.setup", "name": name, "password": "retry-pw"}])
        return self.final()[0]

    def test_the_retry_takes_the_account_that_this_setup_made(self):
        self.with_account("bob:x:1001:1001::/home/bob:/bin/bash\n")
        s, m = self.setup_job()
        self.assertEqual(s, "ok", m)
        self.assertEqual(self.runner.called("useradd"), [])
        self.assertEqual([c.input for c in self.runner.called("chpasswd")], ["bob:retry-pw\n"])

    def test_it_still_refuses_what_that_setup_cannot_have_made(self):
        cases = (("bob:x:1001:1001::/home/bob:/bin/bash\n", dict(groups=False)),
                 ("bob:x:1001:1001::/home/bob:/bin/bash\n", dict(home=False)),
                 ("bob:x:1001:1001::/home/bob:/usr/sbin/nologin\n", {}),
                 ("bob:x:999:999::/home/bob:/bin/bash\n", {}),
                 ("daemon:x:1:1:daemon:/usr/sbin:/usr/sbin/nologin\n", {}),
                 ("bob:x:65534:65534::/home/bob:/bin/bash\n", {}))
        for line, kw in cases:
            self.setUp_again()
            self.with_account(line, **kw)
            name = line.split(":")[0]
            s, m = self.setup_job(name)
            self.assertEqual((s, [e["code"] for e in self.host.of("step") if e["status"] == "failed"]),
                             ("failed", ["account_refused"]), line)
            self.assertEqual(self.runner.called("chpasswd"), [], line)


class SpaceRules(base.Case):
    def setUp(self):
        super().setUp()
        self.make_root(tux_user=True)

    def check(self, free, items):
        a = self.agent(free_mb=lambda: free)
        a.need_space(items)

    def test_the_boundary(self):
        item = [{"installed_mb": 100}]
        self.check(100, item)  # as much as needed is enough
        with self.assertRaises(agent.StepError) as cm:
            self.check(99, item)
        self.assertEqual(cm.exception.code, "no_space")

    def test_the_download_size_counts_when_given(self):
        item = [{"installed_mb": 100, "download_mb": 40}]
        self.check(140, item)
        with self.assertRaises(agent.StepError):
            self.check(139, item)
        self.check(5, [{"download_mb": 400}])  # a download size alone is no known size
        self.check(5, [{"title": "x"}])

    def test_a_disk_that_cannot_be_read_skips_the_check(self):
        self.check(None, [{"installed_mb": 100}])
        self.assertIsNone(caps_mod.disk_free_mb("/no/such/root/ever"))
        self.assertEqual(caps_mod.build_caps(self.runner, "/no/such/root/ever", agent.load_catalogue(str(ADD)),
                                             lambda *a: False)["disk_free_mb"], 0)


class ScrubRules(unittest.TestCase):
    def sink(self, secrets):
        out = []
        return out, agent.LogSink(out.append, secrets, interval=0)

    def test_the_hold_back_is_the_secret_length_minus_one(self):
        for first, second in (("pre abc", "d post"), ("pre a", "bcd post"), ("pre ab", "cd post")):
            out, sink = self.sink(["abcd"])
            sink.add(first)
            sink.add(second)
            sink.flush()
            self.assertEqual("".join(out), "pre *** post", (first, second))

    def test_the_longest_secret_goes_first(self):
        self.assertEqual(agent.scrub("x abcdefgh y", ["abcd", "abcdefgh"]), "x *** y")

    def test_output_without_a_secret_is_not_delayed_past_flush(self):
        out, sink = self.sink([])
        sink.add("plain")
        self.assertEqual("".join(out), "plain")  # no secret, nothing held


class LoggedLines(ProcCase):
    def test_the_logged_command_has_no_status_option(self):
        self.run_job([APT_STEP])
        logs = "".join(e["text"] for e in self.host.of("log"))
        self.assertIn("$ apt-get update", logs)
        self.assertNotIn("Status-Fd", logs)
        self.assertNotIn("@status-fd@", logs)

    def test_a_program_that_exits_0_on_term_ends_its_step_ok_and_the_cancel_applies_next(self):
        self.script(Path(self.fake) / "bin" / "sh", FAKE_SH)
        (self.fake / "sh.mode").write_text("term_ok")
        t, box = self.start_job([{"action": "additions.install"}, {"action": "hostname.set", "name": "later"}])
        self.wait_for_file("started")
        self.host.set_cancel()
        self.finish_job(t, box)
        self.assertTrue((self.fake / "got_term").exists())
        self.assertEqual([self.final()[0], self.final()[1]], [("ok", "Tuxedo Additions are installed"), ("skipped", "Cancelled")])


class HostnameShortcut(base.Case):
    def test_a_name_that_is_set_leaves_both_files_alone(self):
        self.make_root(tux_user=True)
        hosts = self.root / "etc/hosts"
        hosts.write_text("127.0.0.1\tlocalhost\n127.0.1.1\ttux\n")
        os.utime(hosts, ns=(10**9, 10**9))
        self.agent().run_job({"id": "j-1", "steps": [{"action": "hostname.set", "name": "tux"}]})
        self.assertEqual(self.runner.called("hostnamectl"), [])
        self.assertEqual(hosts.stat().st_mtime_ns, 10**9)
        self.assertEqual(self.final()[0][1], "Host name is tux already")


class SwapDevice(base.Case):
    def setUp(self):
        super().setUp()
        self.make_root(tux_user=True)
        r = self.root
        for d in ("etc/udev/rules.d", "etc/systemd/system", "usr/local/bin", "proc", "sys/class/block/vda", "sys/class/block/vdb"):
            (r / d).mkdir(parents=True, exist_ok=True)
        (r / "sys/class/block/vda/serial").write_text("tuxvm-disk\n")
        (r / "etc/fstab").write_text("PARTUUID=x / ext4 defaults 0 1\n/swapfile none swap sw 0 0\n")
        (r / "swapfile").write_bytes(b"\0" * 4096)
        (r / "proc/swaps").write_text("Filename Type Size Used Priority\n/swapfile file 8388604 868000 -2\n")

    def job(self, remove):
        self.agent().run_job({"id": "j-1", "steps": [{"action": "swap.device", "remove": remove}]})
        return self.final()[0]

    def test_the_report_lists_the_old_swap_and_no_tux_disk(self):
        s = agent.caps_mod.swap_caps(self.runner, str(self.root))
        self.assertEqual([(d["path"], d["kind"], d["active"], d["fstab"], d["size_mb"]) for d in s["devices"]],
                         [("/swapfile", "file", True, True, 8191)])
        self.assertFalse(s["tux_installed"] or s["tux_device"] or s["tux_active"])

    def test_with_no_disk_yet_the_files_go_in_and_the_old_file_goes(self):
        status, msg = self.job(["/swapfile"])
        self.assertEqual(status, "ok", msg)
        self.assertIn("after a restart", msg)
        self.assertTrue((self.root / "etc/udev/rules.d/60-tux-swap.rules").is_file())
        self.assertEqual(stat.S_IMODE((self.root / "usr/local/bin/tux-swap").stat().st_mode), 0o755)
        self.assertEqual(self.runner.called("swapoff", "/swapfile")[0].argv, ["swapoff", "/swapfile"])
        self.assertFalse((self.root / "swapfile").exists())
        self.assertIn("# removed by Tuxedo", self.read("etc/fstab"))
        self.assertNotIn("\n/swapfile none swap", self.read("etc/fstab"))
        self.assertEqual(self.runner.called("systemctl", "restart", "tux-swap.service"), [])

    def test_a_file_in_use_goes_at_the_next_start(self):
        self.runner.when(["swapoff"], rc=255, out="swapoff: /swapfile: Cannot allocate memory\n")
        status, msg = self.job(["/swapfile"])
        self.assertEqual(status, "ok", msg)
        self.assertTrue((self.root / "swapfile").exists())
        self.assertEqual(self.read("etc/tux/swap-remove"), "/swapfile\n")
        self.assertIn("# removed by Tuxedo", self.read("etc/fstab"))

    def test_keep_leaves_the_old_swap(self):
        status, msg = self.job([])
        self.assertEqual(status, "ok", msg)
        self.assertTrue((self.root / "swapfile").exists())
        self.assertEqual(self.runner.called("swapoff"), [])
        self.assertNotIn("# removed", self.read("etc/fstab"))

    def test_a_path_that_is_not_a_swap_is_refused_and_nothing_changes(self):
        (self.root / "etc/passwd.bak").write_text("x")
        status, msg = self.job(["/etc/passwd.bak"])
        self.assertEqual(status, "failed")
        self.assertTrue((self.root / "etc/passwd.bak").exists())
        self.assertFalse((self.root / "etc/udev/rules.d/60-tux-swap.rules").exists())

    def test_a_bad_list_is_refused(self):
        for bad in ("/swapfile", ["rel"], ["/a/../etc/passwd"], ["/x\ny"]):
            with self.assertRaises(agent.StepError):
                agent.validate_step({"action": "swap.device", "remove": bad}, {})

    def test_with_the_disk_present_it_starts_now(self):
        (self.root / "sys/class/block/vdb/serial").write_text("tux-swap\n")
        status, msg = self.job([])
        self.assertEqual(status, "ok", msg)
        self.assertIn("is on", msg)
        self.assertEqual(len(self.runner.called("systemctl", "restart", "tux-swap.service")), 1)
        self.assertEqual(agent.caps_mod.tux_swap_device(str(self.root)), "/dev/vdb")


class PercentRules(unittest.TestCase):
    def test_a_value_out_of_range_is_clamped_in_its_phase(self):
        for line, want in (("pmstatus:a:-4:x", 50), ("pmstatus:a:900:x", 100), ("dlstatus:1:100000:x", 50), ("dlstatus:1:-9:x", 10)):
            out = []
            agent.Progress(out.append, lambda: 0.0, 0).line(line)
            self.assertEqual(out, [want], line)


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
