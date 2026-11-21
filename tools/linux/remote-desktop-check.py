#!/usr/bin/env -S uv run
# SPDX-License-Identifier: GPL-2.0-or-later
# /// script
# requires-python = ">=3.9"
# dependencies = ["pexpect"]
# ///
"""The remote screen's USB touchscreen and mouse work in the desktop (make test-linux-remote-desktop).

Boots a clone of debian-desktop.img on `tuxvm` (labwc) and drives rplug, rts, rtsframe, rtscancel and
rmouse lines. In the guest, for each of two set-ups (plug after the desktop is up, with a mode change
and a replug; plug before the desktop starts) it checks:
- udev marks "Tuxedo Remote Touchscreen" ID_INPUT_TOUCHSCREEN=1 and the mouse ID_INPUT_MOUSE=1, and
  libinput lists them as touch and pointer devices, with the virtio touchscreen still there;
- a full-screen Wayland client (touchprobe.py) gets wl_touch down events within 2 logical pixels of
  remote taps at 10% and 90% of each axis, and the virtio touchscreen still lands at the same pixels;
- remote mouse motion clamps to each screen corner, a click lands there, and the wheel reaches
  libinput as hi-res steps and wl_pointer as axis events in both directions.
- a remote touch drag with a 200 ms host gap every 500 ms (hid-multitouch lets go of a contact after 100 ms without a
  report) reaches the probe as one touch: one down, motion only to the right, one up, no cancel.
Modes: 1920x1080 at scale 1, then 2264x1488 (the iPad's size) at scale 2 (set A) or 1 (set B).
"""
import argparse
import importlib.util
import os
import re
import subprocess
import sys
import tempfile
import time

import pexpect

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import smoke  # noqa: E402
from smoke import Fail, login, send_file  # noqa: E402

_spec = importlib.util.spec_from_file_location("touch_check", os.path.join(HERE, "touch-check.py"))
tc = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(tc)
sh, feed, at, ENV, MAXV = tc.sh, tc.feed, tc.at, tc.ENV, tc.MAXV


def rtap(fx, fy, hold=30, slot=0):
    x, y = at(fx), at(fy)
    return [f"rts {slot} 0 {x} {y}", "rtsframe", f"msleep {hold}", f"rts {slot} 2 {x} {y}", "rtsframe"]


def drag_lines(cycles=6, moves=19, step=16, gap=200):
    """A drag at about 60 Hz from 20% to 80% of the width, the host silent for gap ms at the end of each cycle."""
    n, y = cycles * moves, at(0.5)
    xs = [at(0.2) + (at(0.8) - at(0.2)) * i // n for i in range(n + 1)]
    lines = ["msleep 300", f"rts 0 0 {xs[0]} {y}", "rtsframe", f"msleep {step}"]
    for c in range(cycles):
        for i in range(1, moves + 1):
            lines += [f"rts 0 1 {xs[c * moves + i]} {y}", "rtsframe", f"msleep {step}"]
        lines.append(f"msleep {gap}")
    return lines + ["rts 0 2 0 0", "rtsframe"]


def drag(p, infile, label, ev):
    before = len(tc.probe_lines(p))
    feed(infile, drag_lines())
    time.sleep(3.6)  # the host lines take about 3.4 s; then wait until the probe is quiet
    end, n, quiet = time.monotonic() + 15, -1, 0
    while time.monotonic() < end and quiet < 2:
        time.sleep(0.6)
        new = tc.probe_lines(p)[before:]
        quiet = quiet + 1 if len(new) == n else 0
        n = len(new)
    ev.append(f"{label} remote drag:\n" + "\n".join(new))
    downs = [l for l in new if l.startswith("down ")]
    ups = [l for l in new if l.startswith("up ")]
    cancels = [l for l in new if l == "cancel"]
    xs = [float(l.split()[2]) for l in new if l.startswith("motion ")]
    print(f"     {label}: remote drag gave {len(downs)} down, {len(xs)} motion, {len(ups)} up, {len(cancels)} cancel")
    if len(downs) != 1 or len(ups) != 1 or cancels:
        raise Fail(f"{label}: the drag was not one touch ({len(downs)} downs, {len(ups)} ups, {len(cancels)} cancels); the probe printed:\n"
                   + "\n".join(new[:40]))
    if len(xs) < 60 or any(b < a for a, b in zip(xs, xs[1:])):
        raise Fail(f"{label}: the drag's motion is not a steady move to the right ({len(xs)} events): {xs[:20]}")
    print(f"ok   {label}: a remote drag with 200 ms host gaps is one touch ({len(xs)} motion events)")


def node_of(p, name):
    out, _ = sh(p, f"for e in /sys/class/input/event*; do grep -qx '{name}' $e/device/name && echo /dev/input/${{e##*/}}; done; true")
    return out.strip().splitlines()[-1] if out.strip() else ""


def wait_node(p, name, limit=40):
    end = time.monotonic() + limit
    while time.monotonic() < end:
        n = node_of(p, name)
        if re.fullmatch(r"/dev/input/event\d+", n):
            return n
        time.sleep(0.5)
    raise Fail(f"no event node for {name} within {limit} s")


def devices(p, label, ev):
    """udev and libinput's view of the three input devices."""
    node = wait_node(p, "Tuxedo Remote Touchscreen")
    mouse = wait_node(p, "Tuxedo Remote Mouse")
    time.sleep(2)  # udev settles after the node shows
    for n, want in ((node, "ID_INPUT_TOUCHSCREEN=1"), (mouse, "ID_INPUT_MOUSE=1")):
        out, _ = sh(p, f"udevadm info --query=property --name={n} | grep -E '^(ID_INPUT|LIBINPUT)'")
        print(f"--- udev {n} ({label}) ---\n" + out.strip())
        ev.append(f"udev {n} ({label}):\n{out}")
        if want not in out:
            raise Fail(f"{label}: udev does not mark {n} {want}")
    out, _ = sh(p, "sudo libinput list-devices 2>&1")
    ev.append(out)
    for name, cap in (("Tuxedo Remote Touchscreen", "touch"), ("Tuxedo Remote Mouse", "pointer"), ("TuxVM Touchscreen", "touch")):
        block = re.search(rf"Device:\s+{name}\n(?:.+\n)+", out + "\n")
        print(f"--- libinput {name} ({label}) ---\n" + (block.group(0).strip() if block else "missing"))
        if not block or not re.search(rf"Capabilities:\s+.*{cap}", block.group(0)):
            raise Fail(f"{label}: libinput does not list {name} with the capability {cap}")
    return node


def positions(p, infile, size, label, taps_fn, ev, dev_name):
    W, H = size
    taps = ((0.1, 0.5), (0.9, 0.5), (0.5, 0.1), (0.5, 0.9), (0.5, 0.5))
    before = len(tc.probe_lines(p))
    lines = []
    for fx, fy in taps:
        lines += taps_fn(fx, fy) + ["msleep 200"]
    feed(infile, lines)
    time.sleep(0.25 * len(taps) + 3)
    got = [l for l in tc.probe_lines(p)[before:] if l.startswith("down ")]
    ev.append(f"{label} {dev_name}:\n" + "\n".join(got))
    downs = [tuple(map(float, l.split()[2:4])) for l in got]
    if len(downs) != len(taps):
        raise Fail(f"{label}: {len(downs)} wl_touch downs for {len(taps)} {dev_name} taps; the probe printed:\n"
                   + "\n".join(tc.probe_lines(p)[before:][-20:]))
    worst = 0.0
    for (fx, fy), (x, y) in zip(taps, downs):
        ex, ey = at(fx) * W / (MAXV + 1), at(fy) * H / (MAXV + 1)
        err = max(abs(x - ex), abs(y - ey))
        worst = max(worst, err)
        print(f"     {dev_name} tap {fx:.0%}, {fy:.0%}: wl_touch {x:.2f}, {y:.2f}; expected {ex:.2f}, {ey:.2f}")
        if err > 2:
            raise Fail(f"{label}: {dev_name} tap at {fx:.0%},{fy:.0%} landed at {x:.2f},{y:.2f}, expected {ex:.2f},{ey:.2f}")
    print(f"ok   {label}: {dev_name}, 5 taps on {W}x{H} logical, largest error {worst:.2f} px")


def mouse(p, infile, size, label, ev):
    W, H = size

    def click_at(dx, dy):
        before = len(tc.probe_lines(p))
        feed(infile, [f"rmouse {dx} {dy} 0 0 0", "msleep 200", "rmouse 0 0 1 0 0", "msleep 80", "rmouse 0 0 0 0 0"])
        time.sleep(1.5)
        new = tc.probe_lines(p)[before:]
        ev.append(f"{label} click after {dx},{dy}:\n" + "\n".join(new))
        b = [l for l in new if l.startswith("button ")]
        if len(b) != 2:
            raise Fail(f"{label}: {len(b)} pointer button events after a remote click; the probe printed:\n" + "\n".join(new[-15:]))
        return tuple(map(float, b[0].split()[1:3]))

    # Clamped moves make the corners exact whatever the pointer speed.
    x, y = click_at(-30000, -30000)
    print(f"     remote mouse click after a move to the top left: {x:.2f}, {y:.2f}")
    if x > 2 or y > 2:
        raise Fail(f"{label}: the top left click landed at {x:.2f},{y:.2f}")
    x, y = click_at(30000, 30000)
    print(f"     remote mouse click after a move to the bottom right: {x:.2f}, {y:.2f}")
    if x < W - 2 or y < H - 2:
        raise Fail(f"{label}: the bottom right click landed at {x:.2f},{y:.2f} on {W}x{H}")
    x0, _ = click_at(-30000, 0)
    x1, _ = click_at(200, 0)
    print(f"     remote mouse moved right by 200 counts: x {x0:.2f} to {x1:.2f}")
    if not x1 > x0 + 20:
        raise Fail(f"{label}: 200 counts to the right moved the pointer from {x0:.2f} to {x1:.2f}")
    before = len(tc.probe_lines(p))
    feed(infile, ["rmouse 0 0 0 120 0", "msleep 100", "rmouse 0 0 0 30 0", "msleep 100", "rmouse 0 0 0 -120 0"])
    time.sleep(1.5)
    new = tc.probe_lines(p)[before:]
    ev.append(f"{label} wheel:\n" + "\n".join(new))
    axes = [l for l in new if l.startswith("axis ")]
    print(f"     wl_pointer axis events for notch up, 30/120 step, notch down (labwc drops the sub-notch step): {axes}")
    vals = [float(l.split()[2]) for l in axes]
    if not (vals and min(vals) < 0 < max(vals)):
        raise Fail(f"{label}: the wheel gave no axis events in both directions; the probe printed:\n" + "\n".join(new[-15:]))
    print(f"ok   {label}: remote mouse moves, clicks and scrolls")


def wheel(p, infile, label, ev):
    """libinput's own view of the hi-res wheel: the 30/120 step must not be lost below the compositor."""
    node = wait_node(p, "Tuxedo Remote Mouse")
    cap, _ = tc.libinput_run(p, node, infile, ["rmouse 0 0 0 120 0", "msleep 100", "rmouse 0 0 0 30 0", "msleep 100",
                                               "rmouse 0 0 0 -120 0"], 2)
    ev.append(f"{label} libinput wheel:\n{cap}")
    lines = [l.strip() for l in cap.splitlines() if "POINTER_SCROLL" in l]
    print(f"--- libinput wheel ({label}) ---\n" + "\n".join(lines))
    got = [float(m.group(1)) for l in lines for m in [re.search(r"vert (-?[\d.]+)/", l)] if m]
    if len(got) != 3 or not (got[0] < 0 < got[2] and 0 < abs(got[1]) < abs(got[0])):
        raise Fail(f"{label}: libinput scroll values {got} are not notch, 30/120 step, notch")
    print(f"ok   {label}: libinput sees the hi-res wheel step")


def run_set(p, infile, label, ev, modes, early, replug):
    first = tc.output(p, "1920x1080", "1.000000")
    send_file(p, os.path.join(HERE, "touchprobe.py"), "/tmp/touchprobe.py")
    sh(p, f"({ENV} nohup python3 -u /tmp/touchprobe.py > /tmp/tp.log 2>&1 &)")
    tc.wait_configure(p, first)
    if not early:
        feed(infile, ["rplug 1"])
    devices(p, label, ev)
    wheel(p, infile, label, ev)
    size = first
    for i, (mode, scale) in enumerate(modes):
        if i:
            feed(infile, [f"mode {mode} {scale}"])
            size = tc.output(p, mode, f"{scale}.000000")
            tc.wait_configure(p, size)
            time.sleep(1)
            print(f"ok   {label}: desktop at {size[0]}x{size[1]} logical after mode {mode} {scale}")
        tag = f"{label}, {mode} scale {scale}"
        positions(p, infile, size, tag, rtap, ev, "remote touchscreen")
        if not i:
            drag(p, infile, tag, ev)
        positions(p, infile, size, tag, lambda fx, fy: tc.tap(0, fx, fy, 30), ev, "virtio touchscreen")
        mouse(p, infile, size, tag, ev)
    if replug:  # a plug after the mode change
        feed(infile, ["rplug 0", "msleep 500", "rplug 1"])
        time.sleep(3)
        devices(p, label + ", replug after the mode change", ev)
        tag = f"{label}, replugged at {modes[-1][0]} scale {modes[-1][1]}"
        positions(p, infile, size, tag, rtap, ev, "remote touchscreen")
        mouse(p, infile, size, tag, ev)


def boot(args, d, infile, err, share, clone, early):
    kernel, initrd = (os.path.join(d, f) for f in ("Image", "initrd.img"))
    pu = args.image[:-4] + ".partuuid"
    if not os.path.exists(pu):
        pu = os.path.join(d, "debian-desktop.partuuid")
    append = f"console=ttyAMA0 earlycon=pl011,0x9000000 root=PARTUUID={open(pu).read().strip()} rw"
    open(infile, "w").write("rplug 1\n" if early else "")
    argv = ["/bin/sh", "-c", 'exec "$@" 2>"$0"', err, args.tuxvm, "--kernel", kernel, "--initrd", initrd,
            "--append", append, "--disk", clone, "--ram", "2048", "--cpus", str(args.cpus),
            "--display", "1920x1080", "--share", share]
    return pexpect.spawn(argv[0], argv[1:], encoding="utf-8", codec_errors="replace", dimensions=(50, 200),
                         env=dict(os.environ, HV_INPUT_FILE=infile))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--tuxvm", default=os.path.join(smoke.ROOT, "build", "tuxvm"))
    ap.add_argument("--linux-dir")
    ap.add_argument("--image", help="desktop disk to clone (default debian-desktop.img in the linux dir)")
    ap.add_argument("--work-dir")
    ap.add_argument("--save", help="write the captures to this file")
    ap.add_argument("--cpus", type=int, default=2)
    ap.add_argument("--only", choices=("A", "B"), help="run one set-up only")
    args = ap.parse_args()
    d = args.linux_dir or smoke.linux_dir()
    args.image = args.image or os.path.join(d, "debian-desktop.img")
    smoke.gu.use(args.image)
    for f in (args.tuxvm, args.image):
        if not os.path.exists(f):
            raise Fail(f"missing {f}")
    ev = []
    sets = [("A: plug after the desktop is up", False, [("1920x1080", 1), ("2264x1488", 2)], True),
            ("B: plug before the desktop starts", True, [("1920x1080", 1), ("2264x1488", 1)], False)]
    with tempfile.TemporaryDirectory(prefix="rdesk-", dir=args.work_dir) as tmp:
        clone, infile, err, share = (os.path.join(tmp, n) for n in ("disk.img", "input", "stderr", "share"))
        os.mkdir(share)
        r = subprocess.run(["/bin/cp", "-c", args.image, clone], capture_output=True, text=True)
        if r.returncode:
            raise Fail(f"cannot clone {args.image}: {r.stderr.strip()}")
        for label, early, ms, replug in sets:
            if args.only and not label.startswith(args.only):
                continue
            p = boot(args, d, infile, err, share, clone, early)
            try:
                login(p, None, 200)
                _, rc1 = sh(p, "command -v libinput")
                if rc1:
                    _, rc = sh(p, "sudo apt-get update >/dev/null 2>&1; sudo DEBIAN_FRONTEND=noninteractive apt-get install -y "
                                  "--no-install-recommends libinput-tools evtest >/dev/null 2>&1", 900)
                    if rc:
                        raise Fail("apt-get install libinput-tools failed")
                run_set(p, infile, label, ev, ms, early, replug)
                bad = [l for l in open(err, errors="replace").read().splitlines() if re.search(r"out of memory|ERR_|fail", l, re.I)]
                if bad:
                    raise Fail("host errors on stderr:\n" + "\n".join(bad[:10]))
                p.sendline("sudo poweroff")
                p.expect(pexpect.EOF, timeout=60)
            except (pexpect.TIMEOUT, pexpect.EOF) as e:
                raise Fail(f"{type(e).__name__}; tail:\n" + (p.before or "")[-1500:])
            finally:
                if p.isalive():
                    p.terminate(force=True)
                if args.save:
                    open(args.save, "w").write("\n\n".join(ev))
    print("PASS")


if __name__ == "__main__":
    try:
        main()
    except Fail as e:
        print(f"FAIL {e}", file=sys.stderr)
        sys.exit(1)
