#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
# Remote screen check, run in the guest as root:
#   remote-probe.py find           one JSON line for each "Tuxedo Remote ..." evdev node
#   remote-probe.py read NODE SEC  the node's events for SEC seconds, one "type code value" line each, "SYN" ends a frame
#   remote-probe.py read NODE SEC t  the same, and "SYN MS" gives the frame's time in ms (guest monotonic clock)
import fcntl, glob, json, os, select, struct, sys, time

def ioc(nr, size): return (2 << 30) | (size << 16) | (ord("E") << 8) | nr

def bits(fd, nr, n):
    b = bytearray((n + 7) // 8)
    try: fcntl.ioctl(fd, ioc(nr, len(b)), b)
    except OSError: return []
    return [i for i in range(n) if b[i // 8] >> (i % 8) & 1]

def find():
    for node in sorted(glob.glob("/dev/input/event*"), key=lambda p: int(p[16:])):
        try: fd = os.open(node, os.O_RDONLY | os.O_NONBLOCK)
        except OSError: continue  # unplugged while we looked
        name = bytearray(256); fcntl.ioctl(fd, ioc(0x06, 256), name)
        name = name.split(b"\0")[0].decode()
        if not name.startswith("Tuxedo Remote"):
            os.close(fd); continue
        ids = bytearray(8); fcntl.ioctl(fd, ioc(0x02, 8), ids)
        bus, vendor, product, version = struct.unpack("<4H", ids)
        absb = bits(fd, 0x23, 0x40)
        axes = {}
        for a in absb:
            info = bytearray(24); fcntl.ioctl(fd, ioc(0x40 + a, 24), info)
            v, lo, hi, fuzz, flat, res = struct.unpack("<6i", info)
            axes[a] = [lo, hi, res]
        print(json.dumps({"node": node, "name": name, "vendor": vendor, "product": product,
                          "props": bits(fd, 0x09, 32), "ev": bits(fd, 0x20, 32), "rel": bits(fd, 0x22, 16),
                          "key": bits(fd, 0x21, 0x300), "abs": axes}))
        os.close(fd)

def read(node, sec, stamp=False):
    fd = os.open(node, os.O_RDONLY | os.O_NONBLOCK)
    if stamp: fcntl.ioctl(fd, 0x400445a0, struct.pack("i", time.CLOCK_MONOTONIC))  # EVIOCSCLOCKID: the wall clock can step
    end, buf = time.monotonic() + sec, b""
    while time.monotonic() < end:
        if not select.select([fd], [], [], 0.1)[0]:
            continue
        try: buf += os.read(fd, 4096)
        except BlockingIOError: continue
        while len(buf) >= 24:
            sec_, usec, t, c, v = struct.unpack("<qqHHi", buf[:24]); buf = buf[24:]
            if (t, c) == (0, 0): print(f"SYN {sec_ * 1000 + usec // 1000}" if stamp else "SYN", flush=True)
            else: print(f"{t} {c} {v}")
    sys.stdout.flush()

if sys.argv[1] == "find": find()
else: read(sys.argv[2], float(sys.argv[3]), len(sys.argv) > 4)
