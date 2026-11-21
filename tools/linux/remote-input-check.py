#!/usr/bin/env -S uv run
# SPDX-License-Identifier: GPL-2.0-or-later
# /// script
# requires-python = ">=3.9"
# dependencies = ["pexpect"]
# ///
"""The remote screen's USB devices reach the guest (make test-linux-remote-input).

Boots a clone of a Debian image on `tuxvm` and drives the hot-plug devices with rplug, rts, rtsframe,
rtscancel and rmouse lines in HV_INPUT_FILE. In the guest it checks:
- nothing named "Tuxedo Remote" exists at boot;
- after `rplug 1` a hid-multitouch device appears for "Tuxedo Remote Touchscreen" (INPUT_PROP_DIRECT,
  multitouch axes 0..32767, 10 slots) and an evdev mouse for "Tuxedo Remote Mouse" (five buttons,
  REL_WHEEL_HI_RES and REL_HWHEEL_HI_RES);
- touches, moves and lifts, relative motion, all five buttons, the wheel and the pan read back as sent,
  with the hi-res events adding up and the whole-notch events following from them;
- 20 cycles of unplug and plug, each waiting for the nodes to go and to come back, then 10 quick cycles
  without waiting; afterwards both devices still work and dmesg has no xhci error.
"""
import argparse
import json
import os
import re
import subprocess
import sys
import tempfile
import time

import pexpect

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import smoke  # noqa: E402
from smoke import Fail, login, send_file  # noqa: E402
from smoke import sh as _sh  # noqa: E402

HERE = os.path.dirname(os.path.abspath(__file__))
EV_KEY, EV_REL, EV_ABS = 1, 2, 3
REL_X, REL_Y, REL_HWHEEL, REL_WHEEL, REL_WHEEL_HI, REL_HWHEEL_HI = 0, 1, 6, 8, 0x0b, 0x0c
BTNS = [(0x110, "left"), (0x111, "right"), (0x112, "middle"), (0x113, "back"), (0x114, "forward")]
ABS_SLOT, ABS_X, ABS_Y, ABS_TRACK, BTN_TOUCH = 0x2f, 0x35, 0x36, 0x39, 0x14a
NAMES = ("Tuxedo Remote Touchscreen", "Tuxedo Remote Mouse")


def sh(p, cmd, limit=30):
    return _sh(p, cmd, limit)


def feed(path, lines):
    with open(path, "a") as f:
        f.write("".join(l + "\n" for l in lines))


def present(p):
    out, _ = sh(p, "grep -c 'Name=\"Tuxedo Remote' /proc/bus/input/devices; true")
    return int(out.strip().splitlines()[-1])


def wait_count(p, want, limit=60):
    end = time.monotonic() + limit
    while time.monotonic() < end:
        if present(p) == want:
            return
        time.sleep(0.3)
    raise Fail(f"{want} Tuxedo Remote input devices did not show within {limit} s (have {present(p)})")


def nodes(p, want=2, limit=30):
    end, found = time.monotonic() + limit, {}
    while time.monotonic() < end and len(found) < want:
        out, _ = sh(p, "sudo python3 /tmp/remote-probe.py find 2>&1")
        found = {}
        for l in out.splitlines():
            if l.startswith("{"):
                d = json.loads(l)
                found[d["name"]] = d
        if len(found) < want:
            time.sleep(1)
    return found


def capture(p, infile, node, lines, secs=5):
    """The node's events while lines are fed: a list of frames, each a list of (type, code, value)."""
    sh(p, f"sudo sh -c 'python3 /tmp/remote-probe.py read {node} {secs} > /tmp/ev.txt 2>&1 &'; sleep 1")
    feed(infile, lines)
    time.sleep(secs)
    out, _ = sh(p, "cat /tmp/ev.txt", 30)
    frames, cur = [], []
    for l in out.splitlines():
        if l == "SYN":
            frames.append(cur)
            cur = []
        elif re.fullmatch(r"\d+ \d+ -?\d+", l.strip()):
            t, c, v = map(int, l.split())
            if t != 4:  # MSC_TIMESTAMP
                cur.append((t, c, v))
    return frames


def flat(frames):
    return [e for f in frames for e in f]


def results(checks):
    bad = [w for w, ok in checks if not ok]
    for what, ok in checks:
        print(("ok   " if ok else "FAIL ") + what)
    if bad:
        raise Fail("failed: " + "; ".join(bad))


def touch_check(p, infile, dev, label):
    node = dev["node"]
    fr = capture(p, infile, node, [
        "msleep 300",
        "rts 0 0 1000 2000", "rts 1 0 30000 5000", "rtsframe", "msleep 60",
        "rts 0 1 1500 2500", "rtsframe", "msleep 60",
        "rts 0 2 0 0", "rts 1 2 0 0", "rtsframe",
    ])
    ev = flat(fr)
    xs = [v for t, c, v in ev if t == EV_ABS and c == ABS_X]
    ys = [v for t, c, v in ev if t == EV_ABS and c == ABS_Y]
    downs = [v for t, c, v in ev if t == EV_ABS and c == ABS_TRACK and v >= 0]
    ups = [v for t, c, v in ev if t == EV_ABS and c == ABS_TRACK and v < 0]
    touch = [v for t, c, v in ev if t == EV_KEY and c == BTN_TOUCH]
    results([
        (f"{label} touch: two contacts down (tracking IDs {downs})", len(downs) == 2 and downs[0] != downs[1]),
        (f"{label} touch: X {xs}", xs[:2] == [1000, 30000] and 1500 in xs),
        (f"{label} touch: Y {ys}", ys[:2] == [2000, 5000] and 2500 in ys),
        (f"{label} touch: both lifted", len(ups) == 2),
        (f"{label} touch: BTN_TOUCH {touch}", touch == [1, 0]),
        (f"{label} touch: three frames", len(fr) == 3),
    ])
    fr = capture(p, infile, node, ["msleep 300", "rts 2 0 100 100", "rts 3 0 200 200", "rtsframe", "msleep 100", "rtscancel"], 4)
    ev = flat(fr)
    results([(f"{label} touch: cancel lifts both", sum(1 for t, c, v in ev if t == EV_ABS and c == ABS_TRACK and v < 0) == 2)])


def mouse_check(p, infile, dev, label):
    node = dev["node"]
    fr = capture(p, infile, node, [
        "msleep 300",
        "rmouse 10 -5 0 0 0", "rmouse -300 400 0 0 0",
        *[l for i in range(5) for l in (f"rmouse 0 0 {1 << i} 0 0", "rmouse 0 0 0 0 0")],
        "rmouse 0 0 0 120 0", "rmouse 0 0 0 30 0", "rmouse 0 0 0 30 0", "rmouse 0 0 0 30 0", "rmouse 0 0 0 30 0",
        "rmouse 0 0 0 200 0",
        "rmouse 0 0 0 -120 0", "rmouse 0 0 0 -200 0", "rmouse 0 0 0 -120 0",
        "rmouse 0 0 0 0 120", "rmouse 0 0 0 0 60", "rmouse 0 0 0 0 60", "rmouse 0 0 0 0 -240",
    ], 6)
    ev = flat(fr)
    print(f"{label} mouse events: " + " ".join(f"{t}/{c}={v}" for t, c, v in ev))
    s = lambda code: sum(v for t, c, v in ev if t == EV_REL and c == code)
    keys = [(c, v) for t, c, v in ev if t == EV_KEY]
    want = [(code, v) for code, _ in BTNS for v in (1, 0)]
    results([
        (f"{label} mouse: REL_X sums to -290 ({s(REL_X)})", s(REL_X) == -290),
        (f"{label} mouse: REL_Y sums to 395 ({s(REL_Y)})", s(REL_Y) == 395),
        (f"{label} mouse: five buttons down and up in order ({keys})", keys == want),
        (f"{label} mouse: REL_WHEEL_HI_RES sums to 0 ({s(REL_WHEEL_HI)}): +440 and -440", s(REL_WHEEL_HI) == 0),
        (f"{label} mouse: REL_WHEEL_HI_RES carries 120 in one event", (EV_REL, REL_WHEEL_HI, 120) in ev),
        (f"{label} mouse: REL_WHEEL_HI_RES carries 30 in one event", (EV_REL, REL_WHEEL_HI, 30) in ev),
        (f"{label} mouse: 200 goes out as 127 and 73 (one report holds 8 bits), -200 as -127 and -73",
         all((EV_REL, REL_WHEEL_HI, v) in ev for v in (127, 73, -127, -73))),
        (f"{label} mouse: whole notches follow, +3 then -3 ({s(REL_WHEEL)})", s(REL_WHEEL) == 0 and
         sum(v for t, c, v in ev if t == EV_REL and c == REL_WHEEL and v > 0) == 3),
        (f"{label} mouse: REL_HWHEEL_HI_RES sums to 0 ({s(REL_HWHEEL_HI)}): +240 and -240", s(REL_HWHEEL_HI) == 0 and
         all((EV_REL, REL_HWHEEL_HI, v) in ev for v in (120, 60, -127, -113))),
        (f"{label} mouse: pan notches follow, +2 then -2 ({s(REL_HWHEEL)})", s(REL_HWHEEL) == 0 and
         sum(v for t, c, v in ev if t == EV_REL and c == REL_HWHEEL and v > 0) == 2),
    ])


def check_caps(devs):
    t, m = devs.get(NAMES[0]), devs.get(NAMES[1])
    if not t or not m:
        raise Fail(f"want both devices, have {sorted(devs)}")
    results([
        ("touchscreen: INPUT_PROP_DIRECT", 1 in t["props"]),
        ("touchscreen: ABS_MT_POSITION_X 0..32767", t["abs"].get(str(ABS_X), [])[:2] == [0, 32767]),
        ("touchscreen: ABS_MT_POSITION_Y 0..32767", t["abs"].get(str(ABS_Y), [])[:2] == [0, 32767]),
        ("touchscreen: 10 slots", t["abs"].get(str(ABS_SLOT), [0, 0])[1] == 9),
        ("touchscreen: BTN_TOUCH", BTN_TOUCH in t["key"]),
        ("touchscreen: not a pointer", EV_REL not in t["ev"]),
        ("mouse: no INPUT_PROP_DIRECT", 1 not in m["props"]),
        ("mouse: REL_X and REL_Y", REL_X in m["rel"] and REL_Y in m["rel"]),
        ("mouse: REL_WHEEL and REL_HWHEEL", REL_WHEEL in m["rel"] and REL_HWHEEL in m["rel"]),
        ("mouse: REL_WHEEL_HI_RES and REL_HWHEEL_HI_RES", REL_WHEEL_HI in m["rel"] and REL_HWHEEL_HI in m["rel"]),
        ("mouse: five buttons", all(code in m["key"] for code, _ in BTNS)),
    ])
    print(f"touchscreen {t['node']} vendor {t['vendor']:#06x} product {t['product']:#06x} abs {t['abs']}")
    print(f"mouse {m['node']} vendor {m['vendor']:#06x} product {m['product']:#06x} rel {m['rel']} keys {[hex(k) for k in m['key']]}")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--tuxvm", default=os.path.join(smoke.ROOT, "build", "tuxvm"))
    ap.add_argument("--linux-dir")
    ap.add_argument("--image", help="disk to clone (default debian-console.img in the linux dir)")
    ap.add_argument("--work-dir", help="where the clone goes (the image's APFS volume)")
    ap.add_argument("--save", help="write the console log and the host stderr to this file")
    ap.add_argument("--cycles", type=int, default=20)
    ap.add_argument("--quick", type=int, default=10, help="plug and unplug cycles without waiting")
    ap.add_argument("--cpus", type=int, default=2)
    args = ap.parse_args()
    d = args.linux_dir or smoke.linux_dir()
    image = args.image or os.path.join(d, "debian-console.img")
    smoke.gu.use(image)
    kernel, initrd = (os.path.join(d, f) for f in ("Image", "initrd.img"))
    pu = image[:-4] + ".partuuid"
    for f in (args.tuxvm, kernel, initrd, image, pu):
        if not os.path.exists(f):
            raise Fail(f"missing {f}")
    partuuid = open(pu).read().strip()
    append = f"console=ttyAMA0 earlycon=pl011,0x9000000 root=PARTUUID={partuuid} rw"
    with tempfile.TemporaryDirectory(prefix="remote-input-", dir=args.work_dir) as tmp:
        clone, infile, err = (os.path.join(tmp, n) for n in ("disk.img", "input", "stderr"))
        open(infile, "w").close()
        r = subprocess.run(["/bin/cp", "-c", image, clone], capture_output=True, text=True)
        if r.returncode:
            raise Fail(f"cannot clone {image}: {r.stderr.strip()}")
        argv = ["/bin/sh", "-c", 'exec "$@" 2>"$0"', err, args.tuxvm, "--kernel", kernel, "--initrd", initrd,
                "--append", append, "--disk", clone, "--ram", "1024", "--cpus", str(args.cpus)]
        log = open(os.path.join(tmp, "console.log"), "w")
        p = pexpect.spawn(argv[0], argv[1:], encoding="utf-8", codec_errors="replace", dimensions=(50, 200),
                          env=dict(os.environ, HV_INPUT_FILE=infile), logfile=log)
        try:
            login(p, None, 200)
            run(p, args, infile, err)
        except (pexpect.TIMEOUT, pexpect.EOF) as e:
            raise Fail(f"{type(e).__name__}; tail:\n" + (p.before or "")[-1500:])
        finally:
            if p.isalive():
                p.terminate(force=True)
            log.flush()
            if args.save:
                with open(args.save, "w") as out:
                    out.write(open(log.name, errors="replace").read() + "\n--- host stderr ---\n" +
                              (open(err, errors="replace").read() if os.path.exists(err) else ""))
    print("PASS")


def run(p, args, infile, err):
    send_file(p, os.path.join(HERE, "remote-probe.py"), "/tmp/remote-probe.py")
    n = present(p)
    results([("nothing named Tuxedo Remote at boot", n == 0)])

    feed(infile, ["rplug 1"])
    wait_count(p, 2)
    out, _ = sh(p, "sudo dmesg | grep -iE 'Tuxedo Remote|hid-multitouch|1209:0001'")
    print("--- dmesg ---\n" + out.strip())
    out, _ = sh(p, "for d in /sys/bus/hid/devices/*; do echo $(basename $d) $(grep HID_NAME $d/uevent) "
                   "driver=$(basename $(readlink $d/driver 2>/dev/null) 2>/dev/null); done")
    print("--- hid devices ---\n" + out.strip())
    mt = [l for l in out.splitlines() if "Tuxedo Remote Touchscreen" in l]
    results([("a hid-multitouch driver is bound to the touchscreen", bool(mt) and "driver=hid-multitouch" in mt[0])])
    out, _ = sh(p, "grep -A12 'Name=\"Tuxedo Remote' /proc/bus/input/devices")
    print("--- /proc/bus/input/devices ---\n" + out.strip())
    devs = nodes(p)
    check_caps(devs)
    touch_check(p, infile, devs[NAMES[0]], "first")
    mouse_check(p, infile, devs[NAMES[1]], "first")

    for i in range(args.cycles):
        feed(infile, ["rplug 0"])
        wait_count(p, 0)
        feed(infile, ["rplug 1"])
        wait_count(p, 2)
        print(f"cycle {i + 1}/{args.cycles}: gone and back")
    if args.quick:
        for i in range(args.quick):
            feed(infile, ["rplug 0", "msleep 150", "rplug 1", "msleep 150"])
        feed(infile, ["rplug 1"])
        time.sleep(0.3 * args.quick + 2) # the input thread takes the lines one at a time; do not mistake a middle plug for the last
        wait_count(p, 2, 90)
        time.sleep(3)
        wait_count(p, 2, 10)
        print(f"{args.quick} quick cycles done")
    devs = nodes(p)
    check_caps(devs)
    touch_check(p, infile, devs[NAMES[0]], "after the cycles")
    mouse_check(p, infile, devs[NAMES[1]], "after the cycles")

    feed(infile, ["rplug 0"])
    wait_count(p, 0)
    out, _ = sh(p, "sudo dmesg | grep -iE 'xhci|usb 1-|hid-multitouch' | tail -60")
    print("--- dmesg tail ---\n" + out.strip())
    bad = [l for l in out.splitlines() if re.search(r"xhci_hcd.*(error|died|dead|halt|timeout)|HC died|Host halt|unable to enumerate|"
                                                      r"cannot enable|device not accepting|can't set config", l, re.I)]
    results([("no xHCI error in dmesg", not bad)])
    log = open(err, errors="replace").read()
    host_bad = [l for l in log.splitlines() if re.search(r"out of memory|ERR_|fail|unhandled", l, re.I)]
    results([("no host error on stderr", not host_bad)])
    p.sendline("sudo poweroff")
    p.expect(pexpect.EOF, timeout=60)
    p.close()
    if p.exitstatus != 0:
        raise Fail(f"power off gave exit status {p.exitstatus}")


if __name__ == "__main__":
    try:
        main()
    except Fail as e:
        print(f"FAIL {e}", file=sys.stderr)
        sys.exit(1)
