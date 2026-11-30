# /// script
# requires-python = ">=3.9"
# ///
# SPDX-License-Identifier: GPL-2.0-or-later
"""Makes the replay fixtures: tests/replay/N (guest /proc and /sys) and tests/replay-host/N.json (host page).

Input: tests/raw/N, from capture.sh. The real files stay (stat, meminfo, diskstats, net, pressure, softirqs, schedstat
and the load processes). This adds what a container does not have: a 6 CPU big.LITTLE topology, /proc/interrupts of an
arm64 GIC machine, a desktop's worth of processes, graphics device links and the host page.
"""
import json
import math
import os
import random
import re
import shutil
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
RAW = os.path.join(HERE, "raw")
OUT = os.path.join(HERE, "replay")
HOST = os.path.join(HERE, "replay-host")
CPUS = 6
BIG = (0, 1)
rng = random.Random(7)


def write(path, text):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as f:
        f.write(text)


def read(path):
    with open(path) as f:
        return f.read()


# name, uid, rss kB, [(thread name, cpu fraction, vol/s, invol/s, state, wchan, policy, rtprio, nice, cpu list, uclamp min/max)]
def threads(prefix, n, frac, vol, invol, wchan="futex_wait_queue", state="S"):
    return [(f"{prefix}{i}" if i else prefix, frac, vol, invol, state, wchan, 0, 0, 0, "0-5", (0, 1024)) for i in range(n)]


PROCS = [
    ("systemd", 0, 14200, [("systemd", 0.002, 4, 0, "S", "ep_poll", 0, 0, 0, "0-5", (0, 1024))]),
    ("systemd-journal", 0, 31200, [("systemd-journal", 0.004, 12, 1, "S", "ep_poll", 0, 0, 0, "0-5", (0, 1024))]),
    ("NetworkManager", 0, 21800, [("NetworkManager", 0.001, 3, 0, "S", "do_sys_poll", 0, 0, 0, "0-5", (0, 1024)),
                                  ("gmain", 0.0, 1, 0, "S", "do_sys_poll", 0, 0, 0, "0-5", (0, 1024))]),
    ("tux-guest-agent", 0, 9800, [("tux-guest-agent", 0.003, 8, 0, "S", "do_sys_poll", 0, 0, 0, "0-5", (0, 1024))]),
    ("pipewire", 1000, 18400, [("pipewire", 0.012, 90, 2, "S", "ep_poll", 0, 0, 0, "0-5", (0, 1024)),
                               ("data-loop.0", 0.02, 210, 3, "S", "ep_poll", 2, 20, 0, "0-5", (0, 1024))]),
    ("wireplumber", 1000, 24400, [("wireplumber", 0.004, 14, 1, "S", "ep_poll", 0, 0, -11, "0-5", (0, 1024))]),
    ("dbus-daemon", 1000, 5200, [("dbus-daemon", 0.002, 20, 0, "S", "ep_poll", 0, 0, 0, "0-5", (0, 1024))]),
    ("kwin_wayland", 1000, 182000,
     [("kwin_wayland", 0.18, 640, 40, "S", "ep_poll", 0, 0, -3, "0-5", (512, 1024)),
      ("KWin::RenderThr", 0.12, 420, 22, "S", "futex_wait_queue", 0, 0, -3, "0-5", (512, 1024)),
      ("kwin_wayland:cs0", 0.03, 80, 4, "S", "futex_wait_queue", 0, 0, 0, "0-5", (0, 1024)),
      ("QDBusConnection", 0.004, 12, 1, "S", "do_sys_poll", 0, 0, 0, "0-5", (0, 1024)),
      ("libinput-device", 0.002, 30, 0, "S", "ep_poll", 0, 0, 0, "0-5", (0, 1024))]),
    ("plasmashell", 1000, 268000,
     [("plasmashell", 0.09, 300, 30, "S", "ep_poll", 0, 0, 0, "0-5", (0, 1024)),
      ("QSGRenderThread", 0.07, 260, 25, "S", "futex_wait_queue", 0, 0, 0, "0-5", (0, 1024)),
      ("QQmlThread", 0.005, 9, 1, "S", "futex_wait_queue", 0, 0, 0, "0-5", (0, 1024)),
      ("QDBusConnection", 0.003, 14, 0, "S", "do_sys_poll", 0, 0, 0, "0-5", (0, 1024)),
      ("KIO::WorkerThr", 0.0, 1, 0, "S", "futex_wait_queue", 0, 0, 0, "0-5", (0, 1024))] +
     threads("QThread", 5, 0.0, 1, 0)),
    ("kded6", 1000, 62000, threads("kded6", 1, 0.002, 6, 0, "ep_poll")),
    ("krunner", 1000, 76000, threads("krunner", 2, 0.001, 3, 0)),
    ("Xwayland", 1000, 54000, [("Xwayland", 0.015, 100, 6, "S", "do_sys_poll", 0, 0, 0, "0-5", (0, 1024)),
                               ("llvmpipe-0", 0.0, 2, 0, "S", "futex_wait_queue", 0, 0, 0, "0-5", (0, 1024))]),
    ("konsole", 1000, 112000, threads("konsole", 3, 0.004, 20, 1, "ep_poll")),
    ("tux-insights", 1000, 96000,
     [("tux-insights", 0.04, 70, 8, "S", "ep_poll", 0, 0, 0, "0-5", (0, 1024)),
      ("QSGRenderThread", 0.02, 30, 4, "S", "futex_wait_queue", 0, 0, 0, "0-5", (0, 1024)),
      ("QThread", 0.02, 28, 3, "S", "ep_poll", 0, 0, 0, "0-5", (0, 1024))]),
    ("firefox", 1000, 612000,
     [("firefox", 0.14, 520, 60, "S", "ep_poll", 0, 0, 0, "0-5", (0, 1024)),
      ("Socket Thread", 0.02, 90, 4, "S", "ep_poll", 0, 0, 0, "0-5", (0, 1024)),
      ("Compositor", 0.11, 380, 48, "S", "futex_wait_queue", 0, 0, 0, "0-5", (512, 1024)),
      ("Renderer", 0.04, 120, 9, "S", "futex_wait_queue", 0, 0, 0, "0-5", (0, 1024)),
      ("MediaPDecoder #1", 0.16, 60, 140, "R", "0", 0, 0, 0, "0-5", (0, 1024)),
      ("VideoFrameConver", 0.03, 150, 6, "S", "futex_wait_queue", 0, 0, 0, "0-5", (0, 1024)),
      ("ImageIO", 0.0, 2, 0, "S", "futex_wait_queue", 0, 0, 0, "0-5", (0, 1024))] +
     threads("DOM Worker", 6, 0.001, 5, 0) + threads("StyleThread#", 4, 0.002, 12, 1) + threads("Timer", 2, 0.0, 1, 0)),
    ("firefox-ctx", 1000, 301000,
     [("firefox-ctx", 0.22, 700, 90, "S", "futex_wait_queue", 0, 0, 0, "0-5", (0, 1024)),
      ("JS Helper", 0.12, 450, 70, "R", "0", 0, 0, 0, "0-5", (0, 1024)),
      ("Isolated Web Co", 0.05, 200, 15, "S", "ep_poll", 0, 0, 0, "0-5", (0, 1024))] + threads("JS Helper", 3, 0.04, 100, 20)),
    ("ffmpeg", 1000, 88000,
     [("ffmpeg", 0.35, 410, 190, "R", "0", 0, 0, 0, "0-5", (0, 1024)),
      ("dec0:0:hevc", 0.28, 130, 330, "R", "0", 0, 0, 0, "0-5", (0, 1024)),
      ("enc0:0:h264", 0.06, 90, 20, "S", "futex_wait_queue", 0, 0, 0, "0-5", (0, 1024))]),
    ("irqbalance", 0, 4100, threads("irqbalance", 1, 0.0005, 2, 0, "do_sys_poll")),
]
KTHREADS = [("kthreadd", 2), ("rcu_sched", 14), ("kswapd0", 54), ("kworker/u12:2-events_unbound", 91), ("jbd2/vda1-8", 143)] + \
    [(f"ksoftirqd/{i}", 20 + i) for i in range(CPUS)] + [(f"migration/{i}", 30 + i) for i in range(CPUS)]

OFFLINE = 4
ONLINE = [i for i in range(CPUS) if i != OFFLINE]
CLK = 100


def fake_stat(pid, tid, comm, state, utime, stime, nice, prio, nthreads, cpu, rt, policy, rss_pages, ppid):
    f = [state, ppid, pid, pid, 0, -1, 4194560, 1200, 0, 3, 0, utime, stime, 0, 0, prio, nice, nthreads, 0, 100000 + tid,
         rss_pages * 4096 * 3, rss_pages, 18446744073709551615, 4194304, 4200000, 281474000000000, 0, 0, 0, 0, 0, 0, 0, 0,
         0, 17, cpu, rt, policy, 0, 0, 0, 4300000, 4310000, 1000000, 281474000000000, 281474000000000, 281474000000000,
         281474000000000, 0]
    return f"{tid} ({comm}) " + " ".join(str(x) for x in f) + "\n"


def fake_status(name, tgid, uid, vol, invol, cpus, rss):
    return (f"Name:\t{name}\nTgid:\t{tgid}\nUid:\t{uid}\t{uid}\t{uid}\t{uid}\nVmRSS:\t{rss} kB\nCpus_allowed_list:\t{cpus}\n"
            f"voluntary_ctxt_switches:\t{vol}\nnonvoluntary_ctxt_switches:\t{invol}\n")


def add_processes(d, n, ticks_base):
    proc = os.path.join(d, "proc")
    pid = 200
    layout = []
    for name, tid in KTHREADS:
        layout.append((name, tid, 0, 2, [(name, 0.001 if "ksoftirq" in name else 0.0003, 4, 0, "I", "0", 0, 0, 0,
                                           str(tid % CPUS), (0, 1024))], 0))
    for name, uid, rss, ths in PROCS:
        layout.append((name, pid, uid, 1, ths, rss))
        pid += 7 + len(ths)
    for name, pid_, uid, ppid, ths, rss in layout:
        for k, (tn, frac, vol, invol, state, wchan, policy, rt, nice, cpus, uc) in enumerate(ths):
            tid = pid_ + k
            r = random.Random(tid)
            ticks = int((ticks_base * CLK) * frac * (0.8 + 0.4 * r.random())) + tid * 31
            ut = int(ticks * 0.72)
            st = ticks - ut
            rate_jit = lambda base: int(base * (0.7 + 0.6 * random.Random(tid * 7 + n).random()))
            volc = 2000 + tid * 13 + n * rate_jit(vol)
            invc = 100 + tid + n * rate_jit(invol)
            td = os.path.join(proc, str(pid_), "task", str(tid))
            cpu = (tid + n) % CPUS if state == "R" else (tid * 5) % CPUS
            rt_prio = rt
            write(os.path.join(td, "stat"), fake_stat(pid_, tid, tn, state, ut, st, nice, 20 + nice if policy == 0 else 20 - 1 - rt,
                                                       len(ths), cpu, rt_prio, policy, rss // 4 + (n * 3 if name == "firefox" else 0),
                                                       ppid))
            write(os.path.join(td, "status"), fake_status(name if k == 0 else tn, pid_, uid, volc, invc, cpus, rss))
            write(os.path.join(td, "wchan"), wchan)
            write(os.path.join(td, "uclamp"), f"{uc[0]} {uc[1]}\n")
    # graphics devices
    fds = {"kwin_wayland": ["card0", "renderD128"], "plasmashell": ["renderD128"], "Xwayland": ["renderD128"],
           "firefox": ["renderD128"], "ffmpeg": ["renderD128"], "tux-insights": []}
    pid = 200 + 0
    for name, pid_, uid, ppid, ths, rss in layout:
        write(os.path.join(proc, str(pid_), "comm"), name + "\n")
        for i, node in enumerate(fds.get(name, [])):
            link = os.path.join(proc, str(pid_), "fd", str(8 + i))
            os.makedirs(os.path.dirname(link), exist_ok=True)
            if os.path.lexists(link):
                os.remove(link)
            os.symlink(f"/dev/dri/{node}", link)
        if name in ("firefox", "ffmpeg"):
            write(os.path.join(proc, str(pid_), "maps"),
                  "ffff8a000000-ffff8a040000 r-xp 00000000 fe:01 4097 /usr/lib/aarch64-linux-gnu/libva.so.2.2200.0\n")


def interrupts(n):
    rows = [
        (10, "GICv3", "27 Level", "arch_timer", [310, 280, 240, 150, 160, 40]),
        (12, "GICv3", "33 Level", "uart-pl011", [0, 0, 0, 0, 0, 0]),
        (34, "ITS-PCI-MSIX", "0000:00:03.0 0 Edge", "virtio0-config", [0, 0, 0, 0, 0, 0]),
        (35, "ITS-PCI-MSIX", "0000:00:03.0 1 Edge", "virtio0-req.0", [90, 10, 20, 4, 3, 0]),
        (36, "ITS-PCI-MSIX", "0000:00:04.0 0 Edge", "virtio1-config", [0, 0, 0, 0, 0, 0]),
        (37, "ITS-PCI-MSIX", "0000:00:04.0 1 Edge", "virtio1-input.0", [180, 20, 5, 1, 0, 0]),
        (38, "ITS-PCI-MSIX", "0000:00:04.0 2 Edge", "virtio1-output.0", [60, 12, 3, 1, 0, 0]),
        (39, "ITS-PCI-MSIX", "0000:00:05.0 0 Edge", "virtio2-control", [40, 6, 0, 0, 0, 0]),
        (40, "ITS-PCI-MSIX", "0000:00:05.0 1 Edge", "virtio2-cursor", [8, 0, 0, 0, 0, 0]),
        (41, "ITS-PCI-MSIX", "0000:00:06.0 0 Edge", "virtio3-hvcodec", [25, 0, 0, 0, 0, 0]),
        (42, "ITS-PCI-MSIX", "0000:00:07.0 1 Edge", "virtio4-events", [3, 0, 0, 0, 0, 0]),
    ]
    ipis = [("IPI0", "Rescheduling interrupts", [120, 90, 70, 60, 55, 5]),
            ("IPI1", "Function call interrupts", [40, 35, 30, 25, 30, 2]),
            ("IPI2", "CPU stop interrupts", [0] * 6), ("IPI3", "CPU stop NMIs", [0] * 6),
            ("IPI4", "Timer broadcast interrupts", [0] * 6),
            ("IPI5", "IRQ work interrupts", [6, 4, 3, 2, 2, 0]), ("IPI6", "CPU backtrace interrupts", [0] * 6),
            ("IPI7", "KGDB roundup interrupts", [0] * 6)]
    base = 40000
    lines = ["           " + "".join(f"CPU{i:<11d}" for i in ONLINE)]
    for num, chip, hw, name, rate in rows:
        counts = [base // 20 + (rate[i] * (n + 1)) * 3 + (i + num) * 11 for i in ONLINE] if sum(rate) else [0] * len(ONLINE)
        lines.append(f"{num:>3d}: " + "".join(f"{c:>11d} " for c in counts) + f"{chip:>14} {hw:<20}{name}")
    for label, desc, rate in ipis:
        counts = [base // 30 + rate[i] * (n + 1) * 2 for i in ONLINE] if sum(rate) else [0] * len(ONLINE)
        lines.append(f"{label:>3}: " + "".join(f"{c:>11d} " for c in counts) + f"  {desc}")
    lines.append("Err:          0")
    return "\n".join(lines) + "\n"


def scale_meminfo(text, total_kb=6190156):
    m = re.search(r"MemTotal:\s+(\d+)", text)
    f = total_kb / int(m.group(1))

    def sub(mm):
        if mm.group(1) in ("Hugepagesize",):
            return mm.group(0)
        return f"{mm.group(1)}:{' ' * max(1, 15 - len(mm.group(1)))}{int(int(mm.group(2)) * f):>8d} kB"

    return re.sub(r"^(\w[\w()]*):\s+(\d+) kB$", sub, text, flags=re.M)


def drop_cpu(dst):
    stat = read(os.path.join(dst, "proc/stat"))
    write(os.path.join(dst, "proc/stat"), "".join(l for l in stat.splitlines(True) if not l.startswith(f"cpu{OFFLINE} ")))
    sched = read(os.path.join(dst, "proc/schedstat")).splitlines(True)
    out, skip = [], False
    for l in sched:
        if l.startswith("cpu"):
            skip = l.startswith(f"cpu{OFFLINE} ")
        if not skip:
            out.append(l)
    write(os.path.join(dst, "proc/schedstat"), "".join(out))
    soft = read(os.path.join(dst, "proc/softirqs")).splitlines()
    rows = []
    for k, l in enumerate(soft):
        parts = l.split()
        if k == 0:
            parts = [p for p in parts if p != f"CPU{OFFLINE}"]
            rows.append("           " + "".join(f"{p:<11s}" for p in parts))
        else:
            name, vals = parts[0], parts[1:]
            del vals[OFFLINE]
            rows.append(f"{name:>12s} " + "".join(f"{v:>10s} " for v in vals))
    write(os.path.join(dst, "proc/softirqs"), "\n".join(rows) + "\n")
    write(os.path.join(dst, "sys/devices/system/cpu/online"), "0-3,5\n")
    write(os.path.join(dst, f"sys/devices/system/cpu/cpu{OFFLINE}/online"), "0\n")


def guest_busy(names):
    """Per snapshot, per CPU: busy fraction from the captured /proc/stat."""
    def cpus(n):
        out = {}
        for l in read(os.path.join(RAW, str(n), "proc/stat")).splitlines():
            m = re.match(r"cpu(\d+) (.*)", l)
            if m:
                v = [int(x) for x in m.group(2).split()]
                out[int(m.group(1))] = (sum(v) - v[3] - v[4], sum(v))
        return out
    res = {}
    for n in names:
        a, b = cpus(n), cpus(n + 1 if n + 1 in names else n - 1)
        lo, hi = (a, b) if n + 1 in names else (b, a)
        res[n] = {i: (hi[i][0] - lo[i][0]) / max(1, hi[i][1] - lo[i][1]) for i in a}
    return res


def cum(rate, n, amp=0.22, phase=0.0):
    """Counter after n seconds at a rate that wobbles around its mean."""
    return int(sum(rate * (1 + amp * math.sin(k * 1.37 + phase)) for k in range(n)))


def busy_io(dst, n):
    """The container's disk and network are idle: add steady traffic so the pages have something to show."""
    p = os.path.join(dst, "proc/diskstats")
    out = []
    for l in read(p).splitlines():
        t = l.split()
        if len(t) > 14 and t[2] == "vda":
            v = [int(x) for x in t[3:]]
            v[0] += cum(140, n, 0.4)            # reads
            v[2] += cum(140 * 48, n, 0.4)       # sectors read
            v[3] += cum(126, n, 0.4)            # ms reading
            v[4] += cum(70, n, 0.3, 1.0)        # writes
            v[6] += cum(70 * 64, n, 0.3, 1.0)   # sectors written
            v[7] += cum(112, n, 0.3, 1.0)       # ms writing
            v[9] += cum(220, n, 0.5)            # ms with I/O in flight
            v[10] += cum(420, n, 0.5)           # weighted ms
            t = t[:3] + [str(x) for x in v]
        out.append(" ".join(t))
    write(p, "\n".join(out) + "\n")
    p = os.path.join(dst, "proc/net/dev")
    out = []
    for l in read(p).splitlines():
        if l.strip().startswith("eth0:"):
            name, rest = l.split(":", 1)
            v = [int(x) for x in rest.split()]
            v[0] += cum(21000, n, 0.5)
            v[1] += cum(16, n, 0.5)
            v[8] += cum(3200, n, 0.6, 2.0)
            v[9] += cum(11, n, 0.6, 2.0)
            l = name + ": " + " ".join(str(x) for x in v)
        out.append(l)
    write(p, "\n".join(out) + "\n")


def build_guest():
    if os.path.isdir(OUT):
        shutil.rmtree(OUT)
    names = sorted(int(x) for x in os.listdir(RAW))
    for n in names:
        src, dst = os.path.join(RAW, str(n)), os.path.join(OUT, str(n))
        shutil.copytree(src, dst, symlinks=True)
        for i in range(CPUS):
            c = os.path.join(dst, "sys/devices/system/cpu", f"cpu{i}")
            write(os.path.join(c, "cpu_capacity"), "1024\n" if i in BIG else "384\n")
            write(os.path.join(c, "topology/cluster_id"), "0\n" if i in BIG else "1\n")
            write(os.path.join(c, "topology/cluster_cpus_list"), "0-1\n" if i in BIG else "2-5\n")
            write(os.path.join(c, "topology/core_id"), f"{i}\n")
            write(os.path.join(c, "topology/physical_package_id"), "0\n")
        drop_cpu(dst)
        busy_io(dst, n)
        write(os.path.join(dst, "proc/interrupts"), interrupts(n))
        write(os.path.join(dst, "proc/meminfo"), scale_meminfo(read(os.path.join(dst, "proc/meminfo"))))
        write(os.path.join(dst, "sys/bus/pci/devices/0000:00:05.0/vendor"), "0x1af4\n")
        write(os.path.join(dst, "sys/bus/pci/devices/0000:00:05.0/device"), "0x1050\n")
        write(os.path.join(dst, "sys/bus/pci/devices/0000:00:06.0/vendor"), "0x1af4\n")
        write(os.path.join(dst, "sys/bus/pci/devices/0000:00:06.0/device"), "0x107f\n")
        write(os.path.join(dst, "proc/sys/kernel/osrelease"), "6.12.48+deb13-tux-arm64\n")
        up = float(read(os.path.join(dst, "proc/uptime")).split()[0])
        add_processes(dst, n, up)
    return names




def pick_state(i, n, busy):
    if i == OFFLINE:
        return "off"
    if busy > 0.6:
        return ["guest", "guest", "translate", "guest", "helper"][n % 5]
    if busy > 0.15:
        return ["guest", "sync", "guest", "flush", "guest"][(n + i) % 5]
    return "idle" if (n + i) % 7 else "parked"


def host_json(n, busy):
    t = 734512 + n * 1000
    s = n  # seconds since the first snapshot
    qos = ["ui", "ui", "utility", "utility", "background", "background"]
    vcpus = []
    for i in range(CPUS):
        bz = busy.get(i, 0.0)
        state = pick_state(i, n, bz)
        busy_i = bz
        wfi_rate = 0 if state == "off" else int(900 + i * 70)
        vcpus.append({"i": i, "kind": "big" if i in BIG else "small", "capacity": 1024 if i in BIG else 384, "qos": qos[i],
                      "state": state, "el": 1 if state in ("idle", "sync") else 0,
                      "host_ms": 401233 + i * 9000 + int((s * 1000) * busy_i * 1.0),
                      "wfi": 120334 + s * wfi_rate + i * 100, "wfi_ms": 280011 + int(s * 1000 * (1 - busy_i) * 0.9)})
    thr_names = [("tux-cpu0", "ui", 47, 0.62), ("tux-cpu1", "ui", 47, 0.12), ("tux-cpu2", "utility", 31, 0.4),
                 ("tux-cpu3", "utility", 31, 0.2), ("tux-cpu4", "background", 20, 0.05),
                 ("tux-kicker", "default", 31, 0.01), ("tux-blk", "utility", 31, 0.04), ("tux-net", "utility", 31, 0.03),
                 ("tux-gpu", "ui", 47, 0.25), ("tux-video", "utility", 37, 0.12), ("tux-display", "ui", 47, 0.06),
                 ("tux-watch", "default", 31, 0.003), ("com.apple.main-thread", "ui", 47, 0.02)]
    threads_ = []
    for k, (nm, q, pri, busy) in enumerate(thr_names):
        threads_.append({"tid": 4611 + k, "name": nm, "cpu_ms": 8123 + k * 30000 + int(s * 1000 * busy), "qos": q,
                         "state": "running" if busy > 0.3 else ("uninterruptible" if nm == "tux-blk" and n % 3 == 0 else "waiting"),
                         "pri": pri})
    r = lambda per_s, base: base + cum(per_s, n, 0.18, per_s % 7)
    return {
        "v": 1, "uptime_ms": t, "detail": True,
        "host": {"model": "iPhone19,2", "os": "27.3", "pcores": 2, "ecores": 4, "thermal": 1 if n < 4 else 2, "low_power": 0,
                 "mem_warnings": 0, "cpu_ms": 2912345 + s * 1450, "pcore_ms": 1203344 + s * 780, "stalls": 12 + (n // 2),
                 "stall_ms": 1840 + (n // 2) * 70, "stall_max_ms": 412, "footprint_mb": 4905 + n * 3,
                 "avail_mb": 1238 - n * 3, "threads": threads_},
        "vcpus": vcpus,
        "engine": {"jit_used_kb": 412004 + s * 900, "jit_cap_kb": 1572864, "blocks_live": 801234 + s * 1100, "blocks_max": 3145728,
                   "blocks_run": r(9100000, 9123412345), "translations": r(4100, 4012345), "flush_smc": r(35, 40123),
                   "flush_ic": r(2, 120), "flush_full": 5 + (n // 5), "ijc_resets": r(310, 30123), "chained": r(3300, 3012345),
                   "exceptions": r(41000, 41234567), "interrupts": r(2300, 2012345), "tlb_flushes": r(3100, 3012345),
                   "wfi": r(5200, 1201234), "translate_ms": r(120, 81234), "translated_insns": r(90000, 90123456),
                   "host_words": r(310000, 301234567), "tr_waits": r(14, 1234), "tr_wait_ms": r(2, 120),
                   "dev_waits": r(48, 4012), "dev_wait_ms": r(5, 310), "syncs": r(900, 90123), "sync_ms": r(25, 2201),
                   "dispatch": {"chain": r(3300, 3012345), "kick": r(900, 90000), "exception": r(41000, 4123456),
                                "irq": r(2300, 200000), "cached": r(150000, 15000000), "miss": r(7400, 740000)}},
        "video": {"contexts": 1, "dec_sessions": 1, "enc_sessions": 1 if n % 2 else 0, "dec_frames": r(30, 12034),
                  "enc_frames": r(15, 0) if n % 2 else 0, "dec_ms": r(190, 40123), "enc_ms": r(60, 0) if n % 2 else 0,
                  "dec_bytes": r(380000, 301234567), "enc_bytes": r(120000, 0) if n % 2 else 0, "messages": r(210, 901234),
                  "errors": 0},
        "gpu": {"accel": True, "renderer": "Apple A20 GPU", "frames": r(58, 41234), "requests": r(11000, 9012345),
                "busy_ms": r(340, 201234), "longest_ms": 812, "errors": 0, "fences": r(520, 401234),
                "shader_hits": r(2, 3012), "shader_misses": 201 + (n // 3)},
        "disk": {"reads": r(130, 401234), "writes": r(70, 90123), "read_bytes": r(2100000, 4012345678),
                 "write_bytes": r(900000, 901234567), "read_ms": r(90, 40123), "write_ms": r(40, 9012), "flushes": r(3, 1201)},
        "net": {"tx_frames": r(420, 401234), "rx_frames": r(910, 901234), "dns_answered": 4012 + n, "dns_unanswered": 12},
    }


def build_host(names):
    if os.path.isdir(HOST):
        shutil.rmtree(HOST)
    busy = guest_busy(names)
    for n in names:
        write(os.path.join(HOST, f"{n}.json"), json.dumps(host_json(n, busy[n]), indent=1) + "\n")


if __name__ == "__main__":
    if not os.path.isdir(RAW):
        sys.exit("run capture.sh first")
    build_host(build_guest())
