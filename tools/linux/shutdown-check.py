#!/usr/bin/env -S uv run
# SPDX-License-Identifier: GPL-2.0-or-later
# /// script
# requires-python = ">=3.9"
# dependencies = ["pexpect"]
# ///
"""The app's Shut Down always ends with Linux off (make test-linux-shutdown; docs/guest-shutdown.md).

Each run boots a clone of --image, brings it to a state, writes `shutdown` to HV_INPUT_FILE (hv_vm_shutdown, what the
app's button calls) and waits for tuxvm to end by itself. With --recovery the clone then boots again and its file
system must need no journal recovery. The image needs KDE Plasma for the Plasma states (README, Plasma). With tux-guest
1.14.0 or later the helper answers; an older image shows the fallback (the power key, then Ctrl-Alt-Del).

  plasma    the desktop is up                    locked    the screen is locked
  inhibit   a program blocks shutdown            hung      KWin, plasmashell and ksmserver are stopped (SIGSTOP)
  slowunit  a service that never ends its stop   stubborn  the same, and it ignores SIGTERM to the end
  console   right after the console login
  bootN     N seconds after the start (boot0: at once)
"""
import argparse
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time

import pexpect
import guest_user as gu

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
STATES = {
    "plasma": "true",
    "locked": "sudo loginctl lock-sessions; sleep 4",
    "inhibit": "sudo systemd-run -q --unit=tux-inhibit systemd-inhibit --what=shutdown:handle-power-key --mode=block sleep 9999",
    "hung": "sudo pkill -STOP kwin_wayland; sudo pkill -STOP plasmashell; sudo pkill -STOP ksmserver",
    "slowunit": "sudo systemd-run -q --unit=tux-slow -p KillSignal=SIGCONT -p TimeoutStopSec=600 sleep 9999",
    "stubborn": "sudo systemd-run -q --unit=tux-stubborn -p KillSignal=SIGCONT -p TimeoutStopSec=600 "
                "sh -c 'trap \"\" TERM HUP INT; while :; do sleep 1; done'",
    "console": "true",
}


class Guest:
    def __init__(self, args, disk, log, share):
        self.log = log
        self.input = log + ".input"
        open(self.input, "w").close()
        cmd = [args.tuxvm, "--firmware", os.path.join(gu.linux_dir(), "u-boot.bin"), "--disk", disk, "--ram", str(args.ram),
               "--cpus", str(args.cpus), "--share", share, *(["--gpu-accel"] if args.gpu else [])]
        self.p = pexpect.spawn("/bin/sh", ["-c", 'exec "$0" "$@" 2>"$TUX_ERR"', *cmd], encoding="utf-8", codec_errors="replace",
                               dimensions=(50, 250), env=dict(os.environ, HV_INPUT_FILE=self.input, TUX_ERR=log + ".err"))
        self.p.logfile_read = open(log + ".console", "w")

    def sh(self, cmd, limit=60):
        self.p.sendline(cmd + "; echo TUX_RC_$?")
        self.p.expect(r"TUX_RC_(\d+)\r*\n", timeout=limit)
        return re.sub(r"\x1b\[[0-9;?]*[a-zA-Z]", "", self.p.before).replace("\r", "").strip()

    def login(self):
        gu.login(self.p, 240, 60)
        self.sh("stty -echo; bind 'set enable-bracketed-paste off'; sudo dmesg -n 1")

    def desktop(self):
        for _ in range(60):
            if self.sh("pgrep -c plasmashell").split()[-1] != "0":
                time.sleep(10)
                return
            time.sleep(2)
        raise SystemExit("no plasmashell: the image has no Plasma session")

    def shut_down(self):
        with open(self.input, "a") as f:
            f.write("shutdown\n")

    def ends(self, limit):
        """Seconds until tuxvm ends, or None."""
        t = time.monotonic()
        try:
            self.p.expect(pexpect.EOF, timeout=limit)
        except pexpect.TIMEOUT:
            return None
        self.p.close()
        return time.monotonic() - t

    def stop(self):
        if self.p.closed:
            return
        if self.p.isalive():
            self.p.sendcontrol("a")
            self.p.send("x")
        if self.ends(15) is None:
            self.p.close(force=True)

    def stderr(self, pattern):
        return re.findall(pattern, open(self.log + ".err", errors="replace").read())


def one(args, state, run, work, share):
    disk = os.path.join(work, "disk.img")
    subprocess.run(["/bin/cp", "-c", args.image, disk], check=True)
    log = os.path.join(args.logs or work, f"{state}-{run}")
    g = Guest(args, disk, log, share)
    try:
        if state.startswith("boot"):
            time.sleep(float(state[4:]))
        else:
            g.login()
            if state != "console":
                g.desktop()
            g.sh(STATES[state])
        g.shut_down()
        took = g.ends(args.limit)
        steps = " > ".join(s.replace("the guest's helper: ", "").strip() for s in g.stderr(r"tuxvm: power: (.*)"))
        why = (g.stderr(r"tuxvm: stopped: (.*)") or ["-"])[-1]
    finally:
        g.stop()
    good = took is not None and why.startswith("guest shutdown")
    note = ""
    if good and args.recovery:
        g = Guest(args, disk, log + "-after", share)
        try:
            g.login()
        finally:
            g.stop()
        boot = open(log + "-after.console", errors="replace").read()  # the initrd's fsck repairs before the kernel's mount can say so
        good = ": clean," in boot and "recovering journal" not in boot
        note = ", file system clean" if good else ", FILE SYSTEM NEEDED RECOVERY"
    os.remove(disk)
    print(f"{'ok  ' if good else 'FAIL'} {state} {run + 1}: {f'off in {took:.1f} s' if took else f'still on after {args.limit} s'}, "
          f"{why}{note} ({steps})", flush=True)
    return good, took


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--image", required=True, help="a disk image with Plasma; the run uses a clone")
    ap.add_argument("--states", default="plasma,locked,inhibit,hung,slowunit,stubborn,console,boot0,boot3,boot6")
    ap.add_argument("--runs", type=int, default=1, help="runs of each state")
    ap.add_argument("--limit", type=int, default=75, help="seconds until Linux must be off")
    ap.add_argument("--recovery", action="store_true", help="boot again and look for a journal recovery")
    ap.add_argument("--tuxvm", default=os.path.join(ROOT, "build", "tuxvm"))
    ap.add_argument("--gpu", action="store_true", help="--gpu-accel (a GFX=1 build)")
    ap.add_argument("--cpus", type=int, default=4)
    ap.add_argument("--ram", type=int, default=4096)
    ap.add_argument("--work-dir", help="on the image's volume; default: beside the image")
    ap.add_argument("--logs", help="keep the logs here")
    args = ap.parse_args()
    os.environ.setdefault("TUX_GUEST_USER", gu.read(args.image)[0] if os.path.exists(re.sub(r"\.img$", "", args.image) + ".manifest") else "tux")
    gu.use(args.image)
    states = args.states.split(",")
    for s in states:
        if s not in STATES and not re.fullmatch(r"boot\d+(\.\d+)?", s):
            ap.error(f"no state {s}")
    if args.logs:
        os.makedirs(args.logs, exist_ok=True)
    work = tempfile.mkdtemp(prefix="tux-shutdown-", dir=args.work_dir or os.path.dirname(os.path.abspath(args.image)))
    share = tempfile.mkdtemp(prefix="shc-", dir="/tmp")  # short: its socket's path has a limit of 103 characters
    try:
        results = [one(args, s, r, work, share) for s in states for r in range(args.runs)]
    finally:
        shutil.rmtree(work, ignore_errors=True)
        shutil.rmtree(share, ignore_errors=True)
    times = sorted(t for good, t in results if good)
    bad = sum(not good for good, _ in results)
    if times:
        print(f"{len(results) - bad} of {len(results)} off; median {times[len(times) // 2]:.1f} s, slowest {times[-1]:.1f} s")
    return bad > 0


if __name__ == "__main__":
    sys.exit(main())
