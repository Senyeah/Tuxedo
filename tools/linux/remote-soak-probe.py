#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
# Remote touch soak probe, run in the guest as root:
#   remote-soak-probe.py SEC [NODE]  one line a second for SEC seconds:
#       "S <monotonic s> busy=<% of all CPUs> irq=<xhci interrupts> ev=<events but SYN and MSC> msc=<MSC events> syn=<SYN frames>"
# With NODE (the touchscreen's evdev node) the probe holds it open, as a compositor does, and counts what comes.
import os, select, struct, sys, time

def cpu():
    f = open("/proc/stat").readline().split()[1:]
    v = list(map(int, f))
    idle = v[3] + (v[4] if len(v) > 4 else 0)
    return sum(v), idle

def irqs():
    n = 0
    for l in open("/proc/interrupts"):
        if "xhci" in l.lower():
            n += sum(int(w) for w in l.split()[1:] if w.isdigit())
    return n

def main():
    sec = float(sys.argv[1])
    fd = os.open(sys.argv[2], os.O_RDONLY | os.O_NONBLOCK) if len(sys.argv) > 2 else None
    c0, i0 = cpu()
    q0, buf, ev, msc, syn = irqs(), b"", 0, 0, 0
    t_end = time.monotonic() + sec
    while time.monotonic() < t_end:
        t_tick = min(time.monotonic() + 1.0, t_end)
        while time.monotonic() < t_tick:
            if fd is None:
                time.sleep(max(0.0, t_tick - time.monotonic()))
                break
            if not select.select([fd], [], [], max(0.0, t_tick - time.monotonic()))[0]:
                continue
            try: buf += os.read(fd, 4096)
            except BlockingIOError: continue
            while len(buf) >= 24:
                _, _, t, c, _v = struct.unpack("<qqHHi", buf[:24]); buf = buf[24:]
                if t == 0: syn += 1
                elif t == 4: msc += 1
                else: ev += 1
        c1, i1 = cpu()
        q1 = irqs()
        busy = 100.0 * (1 - (i1 - i0) / max(1, c1 - c0))
        print(f"S {time.monotonic():.1f} busy={busy:.0f} irq={q1 - q0} ev={ev} msc={msc} syn={syn}", flush=True)
        c0, i0, q0, ev, msc, syn = c1, i1, q1, 0, 0, 0

main()
