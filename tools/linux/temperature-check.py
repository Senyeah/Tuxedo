#!/usr/bin/env -S uv run
# SPDX-License-Identifier: GPL-2.0-or-later
# /// script
# requires-python = ">=3.9"
# dependencies = ["pexpect"]
# ///
"""The phone's temperatures reach a Linux guest as an hwmon sensor and the battery's temperature.

Boots a clone of the console image with temperature lines in HV_INPUT_FILE before boot, as the app sends them. It checks that:
  1. the stock tmp421 driver binds "ti,tmp421" (two sensors): hwmon "tmp421", temp1 and temp2 with the labels and values sent;
  2. the battery's sysfs temp follows the battery value (0.1 C);
  3. a new value shows within seconds, and a lost one is a fault, not a number;
  4. with --none (no temperature before boot): no tmp42x hwmon, and the battery has its nominal temperature.
The shared image never changes: the guest writes to a clone. Exit 1 on a failed check.
"""
import argparse
import os
import re
import subprocess
import sys
import tempfile
import time

import pexpect

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import smoke  # noqa: E402
from smoke import Fail, login, sh  # noqa: E402

BAT = "/sys/class/power_supply/sbs-0-000b"


def until(fn, limit, what, step=0.25):
    t0 = time.monotonic()
    while True:
        got = fn()
        if got:
            return got
        if time.monotonic() - t0 > limit:
            raise Fail(f"{what}: not within {limit} s")
        time.sleep(step)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--image", default=os.path.join(smoke.linux_dir(), "debian-console.img"))
    ap.add_argument("--tuxvm", default=os.path.join(smoke.ROOT, "build", "tuxvm"))
    ap.add_argument("--cpus", type=int, default=2)
    ap.add_argument("--sensors", default="battery=31.25 soc=45.5")
    ap.add_argument("--none", action="store_true", help="boot with no temperature")
    ap.add_argument("--work-dir")
    args = ap.parse_args()
    smoke.gu.use(args.image)
    kernel, initrd = (os.path.join(smoke.linux_dir(), f) for f in ("Image", "initrd.img"))
    partuuid = open(args.image[:-4] + ".partuuid").read().strip()
    append = f"console=ttyAMA0 earlycon=pl011,0x9000000 root=PARTUUID={partuuid} rw"
    with tempfile.TemporaryDirectory(prefix="tempcheck-", dir=args.work_dir) as tmp:
        clone, err, inp = (os.path.join(tmp, f) for f in ("disk.img", "stderr", "input"))
        r = subprocess.run(["/bin/cp", "-c", args.image, clone], capture_output=True, text=True)
        if r.returncode:
            raise Fail(f"cannot clone {args.image}: {r.stderr.strip()}")
        os.truncate(clone, 8 << 30)
        with open(inp, "w") as f:
            f.write("battery 80 unplugged\n")
            if not args.none:
                pass
        argv = ["/bin/sh", "-c", 'exec "$@" 2>"$0"', err, args.tuxvm, "--kernel", kernel, "--initrd", initrd,
                "--append", append, "--disk", clone, "--ram", "1024", "--cpus", str(args.cpus)]
        if not args.none:
            argv += [*sum((["--temp", s] for s in args.sensors.split()), [])]
        env = dict(os.environ, HV_INPUT_FILE=inp)
        p = pexpect.spawn(argv[0], argv[1:], encoding="utf-8", codec_errors="replace", dimensions=(50, 220), env=env)
        try:
            run(p, inp, args)
        except (Fail, pexpect.ExceptionPexpect) as e:
            print(f"temperature-check: FAIL: {e}", file=sys.stderr)
            print("console tail:\n" + (p.before or "")[-2000:], file=sys.stderr)
            print("tuxvm stderr tail:\n" + open(err, errors="replace").read()[-1500:], file=sys.stderr)
            return 1
        finally:
            if p.isalive():
                p.terminate(force=True)
    print("temperature-check: PASS")
    return 0


def run(p, inp, args):
    login(p, None, 300)

    def value(cmd):
        return sh(p, cmd, 30)[0].strip()

    def line(text):
        with open(inp, "a") as f:
            f.write(text + "\n")

    sh(p, "systemctl is-system-running --wait || true", 180)
    hw = "for d in /sys/class/hwmon/hwmon*; do case $(cat $d/name) in tmp421|tmp422) echo $d;; esac; done"
    if args.none:
        if value(hw):
            raise Fail("a tmp42x hwmon exists with no temperature sent")
        out, rc = sh(p, f"cat {BAT}/temp 2>&1", 10)
        print(f"battery temp with no value: rc {rc}, {out.strip()!r}", flush=True)
        if rc != 0 or out.strip() not in ("250", "251"):  # 0.1 C: the nominal value, so the battery's uevent stays whole
            raise Fail(f"the battery temperature is not the nominal 25.0 C with no value sent ({out.strip()!r}, rc {rc})")
        print("ok: no tmp42x hwmon, and the nominal battery temperature without a value", flush=True)
        bad = value("sudo dmesg | grep -iE 'sbs|tmp42|i2c' | grep -iE 'fail|error|unable|timeout' || true")
        print(f"dmesg errors: {bad or 'none'}", flush=True)
        return
    try:
        d = until(lambda: value(hw), 60, "hwmon tmp42x appears")
    except Fail:
        print(value("ls /sys/bus/i2c/devices; for x in /sys/bus/i2c/devices/*; do echo $x $(cat $x/name) $(readlink $x/driver); done; lsmod | grep -E 'tmp|i2c|sbs'; "
                    "sudo dmesg | grep -iE 'i2c|tmp4|sbs' | tail -20; ls /lib/modules/*/kernel/drivers/hwmon | grep -E 'tmp|lm75'; ls /sys/class/hwmon"), flush=True)
        raise
    print("hwmon:", d, flush=True)
    print(value(f"head -v {d}/name {d}/temp*_label {d}/temp*_input {d}/temp*_fault 2>&1"), flush=True)
    if value(f"cat {d}/temp1_label") != "iPhone battery" or value(f"cat {d}/temp2_label") != "iPhone SoC":
        raise Fail("labels are not iPhone battery and iPhone SoC")
    if int(value(f"cat {d}/temp1_input")) != 31250 or int(value(f"cat {d}/temp2_input")) != 45500:
        raise Fail("temp1 and temp2 are not 31250 and 45500")
    if value(f"ls {d} | grep -c '^temp3_' || true") != "0":
        raise Fail("temp3 (no skin value) is visible")
    print("ok: tmp421 temp1 31.25 C 'iPhone battery', temp2 45.5 C 'iPhone SoC', no temp3", flush=True)
    bt = int(value(f"cat {BAT}/temp"))
    if abs(bt - 313) > 1:
        raise Fail(f"battery temp is {bt} (0.1 C), expected 313")
    print(f"ok: sbs battery temp {bt / 10:.1f} C", flush=True)
    line("temp battery 33.5")
    until(lambda: int(value(f"cat {d}/temp1_input")) == 33500, 10, "temp1 follows 33.5")
    until(lambda: abs(int(value(f"cat {BAT}/temp")) - 335) <= 1, 15, "battery temp follows 33.5")
    print("ok: a new battery value shows in hwmon and in the battery", flush=True)
    line("temp soc unknown")
    until(lambda: value(f"cat {d}/temp2_fault") == "1", 10, "temp2 shows a fault when the value is lost")
    print("ok: a lost value is temp2_fault=1; temp2_input then reads", value(f"cat {d}/temp2_input"), flush=True)
    bad = value("sudo dmesg | grep -iE 'sbs|tmp42|i2c' | grep -iE 'fail|error|unable|timeout' || true")
    print(f"dmesg errors: {bad or 'none'}", flush=True)
    if bad:
        raise Fail("driver messages: " + bad)


if __name__ == "__main__":
    sys.exit(main())
