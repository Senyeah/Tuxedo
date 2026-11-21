#!/usr/bin/env -S uv run
# SPDX-License-Identifier: GPL-2.0-or-later
# /// script
# requires-python = ">=3.9"
# dependencies = ["pexpect"]
# ///
"""A long touch stream into the remote touchscreen, and what the guest and the host do after it.

Boots a clone of a Debian image on `tuxvm` (--stats on), plugs the remote screen devices, and feeds HV_INPUT_FILE
with a stream of at least --frames touch frames (single-finger drags at 60 Hz with a 150-200 ms host gap about every
524 ms, holds of 300 ms, taps, four-finger sequences ended by rtscancel, a second finger joining and leaving).
Before, during and after it the guest samples once a second: CPU busy, xhci interrupts, touchscreen events. After
the stream ends the host is silent for --quiet seconds. It must see no events, almost no xhci interrupts, an idle
guest, no xhci, usb or hid message in dmesg, and tuxvm must report an idle guest too (blocks/s from --stats, and the
CPU time tuxvm used). --churn opens and closes the evdev node about three times a second during the stream, so
usbhid kills and restarts the interrupt transfer (Stop Endpoint, Set TR Dequeue) under load; afterwards the touchscreen
must still work. --desktop does it under the labwc desktop image with a full-screen Wayland probe
(touchprobe.py) taking the touches: every touch down must end in an up, and labwc and the probe must be idle after it.
--no-reader runs the stream with nothing holding the touchscreen's evdev node open (usbhid
does not poll a closed device, so the report queue fills), then opens it: the old reports come, then silence.
Exit 1 when a check fails; every number is printed.
"""
import argparse
import importlib.util
import os
import random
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

_spec = importlib.util.spec_from_file_location("remote_input_check", os.path.join(HERE, "remote-input-check.py"))
ric = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(ric)
sh, feed, nodes, wait_count, NAMES = ric.sh, ric.feed, ric.nodes, ric.wait_count, ric.NAMES
_spec = importlib.util.spec_from_file_location("touch_check", os.path.join(HERE, "touch-check.py"))
tc = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(tc)

SENTINEL = "vgpustats"  # prints one line on stderr when the input thread reaches it


def clamp(v, lo=1000, hi=31000):
    return max(lo, min(hi, v))


def stream(frames, seed):
    """HV_INPUT_FILE lines with at least this many rtsframe lines, and the number of frames and of rtscancel."""
    rnd = random.Random(seed)
    lines, count = [], {"frames": 0, "cancel": 0, "gaps": 0}

    def frame():
        lines.append("rtsframe")
        count["frames"] += 1

    def pt():
        return rnd.randint(3000, 29000), rnd.randint(3000, 29000)

    def drag(slot, steps):
        x, y = pt()
        dx, dy = rnd.randint(-220, 220), rnd.randint(-220, 220)
        lines.append(f"rts {slot} 0 {x} {y}")
        frame()
        lines.append("msleep 16")
        for i in range(1, steps):
            x, y = clamp(x + dx), clamp(y + dy)
            lines.append(f"rts {slot} 1 {x} {y}")
            frame()
            lines.append("msleep 16")
            if i % 32 == 0:  # about every 524 ms the link pauses
                lines.append(f"msleep {rnd.randint(150, 200)}")
                count["gaps"] += 1
        lines.append(f"rts {slot} 2 0 0")
        frame()

    def hold():
        x, y = pt()
        lines.append(f"rts 0 0 {x} {y}")
        frame()
        lines.append("msleep 300")
        lines.append("rts 0 2 0 0")
        frame()

    def tap():
        x, y = pt()
        lines.append(f"rts 0 0 {x} {y}")
        frame()
        lines.append("msleep 60")
        lines.append("rts 0 2 0 0")
        frame()

    def four():
        base = pt()
        for s in range(4):
            lines.append(f"rts {s} 0 {clamp(base[0] + 1500 * s)} {base[1]}")
        frame()
        for k in range(1, 8):
            lines.extend(f"rts {s} 1 {clamp(base[0] + 1500 * s + 120 * k)} {clamp(base[1] + 80 * k)}" for s in range(4))
            frame()
            lines.append("msleep 16")
        lines.append("msleep 150")
        lines.append("rtscancel")
        count["cancel"] += 1
        count["frames"] += 1

    def second():
        x, y = pt()
        lines.append(f"rts 0 0 {x} {y}")
        frame()
        for k in range(1, 11):
            lines.append(f"rts 0 1 {clamp(x + 100 * k)} {y}")
            frame()
            lines.append("msleep 16")
        lines.append(f"rts 1 0 {clamp(x + 4000)} {clamp(y + 3000)}")
        frame()
        for k in range(1, 11):
            lines.append(f"rts 0 1 {clamp(x + 1000 + 100 * k)} {y}")
            lines.append(f"rts 1 1 {clamp(x + 4000 - 100 * k)} {clamp(y + 3000)}")
            frame()
            lines.append("msleep 16")
        lines.append(f"rts 1 2 0 0")
        frame()
        for k in range(1, 11):
            lines.append(f"rts 0 1 {clamp(x + 2000 + 100 * k)} {y}")
            frame()
            lines.append("msleep 16")
        lines.append("rts 0 2 0 0")
        frame()

    kinds = [drag] * 10 + [hold] * 3 + [tap] * 2 + [four] * 2 + [second] * 3
    while count["frames"] < frames:
        k = rnd.choice(kinds)
        k(0, rnd.randint(30, 90)) if k is drag else k()
        lines.append(f"msleep {rnd.randint(100, 500)}")
    lines += ["rtscancel", SENTINEL]
    count["cancel"] += 1
    return lines, count


def total_sleep_s(lines):
    return sum(int(l.split()[1]) for l in lines if l.startswith("msleep ")) / 1000.0


def parse_samples(text):
    out = []
    for l in text.splitlines():
        m = re.match(r"S ([\d.]+) busy=(-?\d+) irq=(\d+) ev=(\d+) msc=(\d+) syn=(\d+)", l.strip())
        if m:
            out.append(dict(t=float(m.group(1)), busy=int(m.group(2)), irq=int(m.group(3)), ev=int(m.group(4)),
                            msc=int(m.group(5)), syn=int(m.group(6))))
    return out


def summary(label, s):
    if not s:
        return f"{label}: no samples"
    return (f"{label}: {len(s)} s, busy max {max(x['busy'] for x in s)}% mean {sum(x['busy'] for x in s) / len(s):.0f}%, "
            f"xhci irq/s max {max(x['irq'] for x in s)} mean {sum(x['irq'] for x in s) / len(s):.1f}, "
            f"events {sum(x['ev'] for x in s)} (MSC {sum(x['msc'] for x in s)}, frames {sum(x['syn'] for x in s)})")


def cpu_seconds(pid):
    out = subprocess.run(["ps", "-o", "cputime=", "-p", str(pid)], capture_output=True, text=True).stdout.strip()
    parts = out.replace("-", ":").split(":")
    try:
        return sum(float(v) * m for v, m in zip(reversed(parts), (1, 60, 3600, 86400)))
    except ValueError:
        return -1.0


def stats_blocks(path, since_pos):
    """blocks/s (M) from tuxvm's --stats lines written after since_pos in its stderr file."""
    with open(path, errors="replace") as f:
        f.seek(since_pos)
        return [float(m.group(1)) for m in re.finditer(r"stats\s+\d+s: blocks ([\d.]+)M/s", f.read())]


def start_sampler(p, secs, node=None):
    sh(p, f"sudo sh -c 'python3 /tmp/remote-soak-probe.py {secs} {node or ''} > /tmp/soak{'-r' if node else ''}.txt 2>&1 &'; true")


def read_samples(p, node=None):
    out, _ = sh(p, f"cat /tmp/soak{'-r' if node else ''}.txt", 30)
    return parse_samples(out)


def probe_report(p):
    """What the Wayland probe saw: counts of touch downs, ups, motions and cancels."""
    lines = tc.probe_lines(p)
    c = {k: sum(1 for l in lines if l.startswith(k + " ") or l == k) for k in ("down", "up", "motion", "cancel")}
    return c, lines


def results(checks):
    for what, ok in checks:
        print(("ok   " if ok else "FAIL ") + what)
    bad = [w for w, ok in checks if not ok]
    if bad:
        raise Fail("failed: " + "; ".join(bad))


def run(p, args, infile, err, pid):
    send_file(p, os.path.join(HERE, "remote-probe.py"), "/tmp/remote-probe.py")
    send_file(p, os.path.join(HERE, "remote-soak-probe.py"), "/tmp/remote-soak-probe.py")
    feed(infile, ["rplug 1"])
    wait_count(p, 2)
    devs = nodes(p)
    node = devs[NAMES[0]]["node"]
    if args.desktop:
        size = tc.output(p, "1920x1080", "1.000000")
        send_file(p, os.path.join(HERE, "touchprobe.py"), "/tmp/touchprobe.py")
        sh(p, f"({tc.ENV} nohup python3 -u /tmp/touchprobe.py > /tmp/tp.log 2>&1 &)")
        tc.wait_configure(p, size)
        time.sleep(3)
        args.no_reader = False
    out, _ = sh(p, "grep -i xhci /proc/interrupts")
    print("--- xhci in /proc/interrupts ---\n" + out.strip())

    reader = None if args.desktop else node  # labwc holds the node in the desktop
    start_sampler(p, 8, reader)
    time.sleep(9)
    idle = read_samples(p, reader)
    print(summary("idle before the stream (reader open)", idle))

    lines, count = stream(args.frames, args.seed)
    est = total_sleep_s(lines)
    print(f"stream: {len(lines)} lines, {count['frames']} touch frames, {count['cancel']} rtscancel, "
          f"{count['gaps']} host gaps of 150-200 ms, about {est:.0f} s of host sleeps")
    t_stream = int(est * 1.25 + 30)
    if args.churn:
        args.no_reader = True  # the churn is the reader; the sampler only counts CPU and interrupts
        sh(p, "rm -f /tmp/stop-churn; sudo sh -c 'while [ ! -e /tmp/stop-churn ]; do python3 /tmp/remote-probe.py read %s 0.3 "
              ">/dev/null 2>&1; done >/dev/null 2>&1 &'; true" % node)
    start_sampler(p, t_stream, None if args.no_reader or args.desktop else node)
    time.sleep(1.5)
    mark = os.path.getsize(err)
    t0 = time.monotonic()
    feed(infile, lines)
    while time.monotonic() - t0 < est * 3 + 120:
        time.sleep(1)
        if SENTINEL + " " in open(err, errors="replace").read()[mark:]:
            break
    else:
        raise Fail("the input thread did not reach the end of the stream")
    t_end = time.monotonic()
    print(f"the host fed the stream in {t_end - t0:.0f} s")
    if args.churn:
        sh(p, "touch /tmp/stop-churn; sleep 1; true")

    cpu0, q_mark = cpu_seconds(pid), os.path.getsize(err)
    time.sleep(args.quiet)
    cpu1 = cpu_seconds(pid)
    host_cpu = 100.0 * (cpu1 - cpu0) / args.quiet
    time.sleep(max(0, t_stream - (time.monotonic() - t0) + 3))
    during = read_samples(p, None if args.no_reader or args.desktop else node)
    n_during = int(t_end - t0 - 1.5)
    quiet = [s for s in during][-max(1, args.quiet - 4):]
    print(summary("during the stream", during[1:max(2, n_during)]))
    print(summary(f"silent after it (last {len(quiet)} s)", quiet))

    replay = []
    if args.no_reader and not args.churn:
        start_sampler(p, 20, node)
        time.sleep(21)
        replay = read_samples(p, node)
        print(summary("a reader opens after the stream", replay))
        quiet_ev = sum(s["ev"] for s in replay[6:])
        print(f"events after the first 5 s of that reader: {quiet_ev}")

    blocks = stats_blocks(err, q_mark)
    print(f"tuxvm blocks/s during the silence (--stats lines): {blocks}")
    print(f"tuxvm CPU during the silence: {host_cpu:.0f}% of one core")
    out, _ = sh(p, "top -bn1 -w 200 | head -16")
    print("--- guest top after the silence ---\n" + out.strip())
    out, _ = sh(p, "cat /proc/interrupts; uptime")
    print("--- guest interrupts and load ---\n" + out.strip())
    out, _ = sh(p, "sudo dmesg | grep -iE 'xhci|usb 1-|hid|nobody cared|disabling irq|Unable to handle|WARN|BUG|rcu' | tail -40")
    print("--- dmesg (xhci, usb, hid, irq, warnings) ---\n" + out.strip())
    bad = [l for l in out.splitlines() if re.search(r"xhci_hcd.*(error|died|dead|halt|timeout|WARN)|nobody cared|[Dd]isabling IRQ|"
                                                    r"Unable to handle|WARNING|\bBUG\b|rcu.*stall|unable to enumerate|reset|"
                                                    r"event TRB|no TDs queued|Transfer error|Stalled endpoint", l)
           and "Tuxedo Remote" not in l]
    extra = []
    if args.desktop:
        pc, plines = probe_report(p)
        print(f"probe: {pc}")
        extra = [(f"probe: every touch down ended with an up ({pc['down']} downs, {pc['up']} ups, {pc['cancel']} cancels)",
                  pc["down"] == pc["up"] + pc["cancel"] and pc["down"] > 0)]
    cyc = []
    if args.churn:
        ric.touch_check(p, infile, nodes(p)[NAMES[0]], "after the churn")
        out, _ = sh(p, "sudo dmesg | grep -ciE 'xhci_hcd.*(WARN|ERROR|error|Stop Endpoint|Set TR)'; true")
        print(f"xhci warnings and errors in dmesg after the churn: {out.strip().splitlines()[-1]}")
    if not args.desktop:  # the link's plug off and on, with a contact down each time
        for i in range(5):
            feed(infile, ["rts 0 0 9000 9000", "rtsframe", "msleep 400"])
            time.sleep(1.5)
            feed(infile, ["rplug 0"])
            wait_count(p, 0)
            feed(infile, ["rplug 1"])
            wait_count(p, 2)
            time.sleep(2)
        node = nodes(p)[NAMES[0]]["node"]
        start_sampler(p, 12, node)
        time.sleep(13)
        after = read_samples(p, node)[2:]
        print(summary("after 5 plug cycles with a contact down (silent)", after))
        cyc = [(f"plug cycles: no event after them ({sum(s['ev'] for s in after)}), at most 5 xhci interrupts a second "
                f"(max {max([s['irq'] for s in after] or [-1])})", bool(after) and sum(s["ev"] for s in after) == 0 and max(s["irq"] for s in after) <= 5)]
    host_bad = [l for l in open(err, errors="replace").read().splitlines()
                if not l.startswith(" ") and re.search(r"out of memory|ERR_|fail|unhandled", l, re.I)]  # --stats continuation lines start with a space
    base = [stats for stats in stats_blocks(err, 0)][:2]
    idle_blocks = base[0] if base else 0.5
    results([
        (f"silent: no touchscreen event after the stream ({sum(s['ev'] for s in quiet)})", sum(s['ev'] for s in quiet) == 0 or args.no_reader),
        (f"silent: xhci at most 5 interrupts a second (max {max(s['irq'] for s in quiet) if quiet else -1})", bool(quiet) and max(s['irq'] for s in quiet) <= 5),
        (f"silent: the guest is idle, busy max {max(s['busy'] for s in quiet) if quiet else -1}% (limit 25)", bool(quiet) and max(s['busy'] for s in quiet) <= 25),
        (f"silent: tuxvm used {host_cpu:.0f}% of a core (limit 60)", 0 <= host_cpu <= 60),
        (f"silent: tuxvm ran {max(blocks) if blocks else 0:.2f}M blocks/s at most (limit {max(1.0, idle_blocks * 3):.2f})", not blocks or max(blocks) <= max(1.0, idle_blocks * 3)),
        (f"dmesg: no xhci, usb, hid or irq fault ({len(bad)} lines)", not bad),
        (f"no host error on stderr ({len(host_bad)} lines: {host_bad[:3]})", not host_bad),
    ] + extra + cyc + ([(f"no-reader: nothing after the first 5 s of the late reader ({sum(s['ev'] for s in replay[6:])})",
           sum(s['ev'] for s in replay[6:]) == 0)] if args.no_reader else []))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--tuxvm", default=os.path.join(smoke.ROOT, "build", "tuxvm"))
    ap.add_argument("--linux-dir")
    ap.add_argument("--image", help="disk to clone (default debian-console.img in the linux dir)")
    ap.add_argument("--work-dir")
    ap.add_argument("--save", help="write the console log and the host stderr to this file")
    ap.add_argument("--cpus", type=int, default=2)
    ap.add_argument("--frames", type=int, default=3000)
    ap.add_argument("--seed", type=int, default=1)
    ap.add_argument("--quiet", type=int, default=25, help="seconds of host silence after the stream")
    ap.add_argument("--no-reader", action="store_true")
    ap.add_argument("--churn", action="store_true", help="open and close the evdev node during the stream")
    ap.add_argument("--desktop", action="store_true", help="the labwc desktop image, a Wayland probe takes the touches")
    args = ap.parse_args()
    d = args.linux_dir or smoke.linux_dir()
    image = args.image or os.path.join(d, "debian-desktop.img" if args.desktop else "debian-console.img")
    smoke.gu.use(image)
    kernel, initrd = (os.path.join(d, f) for f in ("Image", "initrd.img"))
    pu = image[:-4] + ".partuuid"
    for f in (args.tuxvm, kernel, initrd, image, pu):
        if not os.path.exists(f):
            raise Fail(f"missing {f}")
    partuuid = open(pu).read().strip()
    append = f"console=ttyAMA0 earlycon=pl011,0x9000000 root=PARTUUID={partuuid} rw"
    with tempfile.TemporaryDirectory(prefix="remote-soak-", dir=args.work_dir) as tmp:
        clone, infile, err, share = (os.path.join(tmp, n) for n in ("disk.img", "input", "stderr", "share"))
        os.mkdir(share)
        open(infile, "w").close()
        r = subprocess.run(["/bin/cp", "-c", image, clone], capture_output=True, text=True)
        if r.returncode:
            raise Fail(f"cannot clone {image}: {r.stderr.strip()}")
        argv = ["/bin/sh", "-c", 'exec "$@" 2>"$0"', err, args.tuxvm, "--kernel", kernel, "--initrd", initrd,
                "--append", append, "--disk", clone, "--ram", "2048" if args.desktop else "1024", "--cpus", str(args.cpus),
                "--stats", "5"] + (["--display", "1920x1080", "--share", share] if args.desktop else [])
        log = open(os.path.join(tmp, "console.log"), "w")
        p = pexpect.spawn(argv[0], argv[1:], encoding="utf-8", codec_errors="replace", dimensions=(50, 200),
                          env=dict(os.environ, HV_INPUT_FILE=infile), logfile=log)
        try:
            login(p, None, 200)
            run(p, args, infile, err, p.pid)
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


if __name__ == "__main__":
    try:
        main()
    except Fail as e:
        print(f"FAIL {e}", file=sys.stderr)
        sys.exit(1)
