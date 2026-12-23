#!/usr/bin/env -S uv run
# SPDX-License-Identifier: GPL-2.0-or-later
# /// script
# requires-python = ">=3.9"
# ///
"""One engine cost per test, on Debian's kernel with engine-bench.c as PID 1 (not part of make test).

Pass --tuxvm LABEL=PATH[,ENV=VALUE...] more than once to compare builds or settings: the boots alternate, so host load hits
each alike. For each test the host reads tuxvm's own instruction and cycle counters (proc_pid_rusage) at its start and
end. Instructions are nearly free of noise; cycles and times are not, so compare the least of several runs.
--ref runs the same guest on QEMU with Hypervisor.framework: the native speed.
The guest program is built in the builder container (tools/linux/run.sh's image) and kept in the work folder.
"""
import argparse
import ctypes
import json
import os
import re
import subprocess
import sys
import tempfile
import threading
import time

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))
QEMU = os.environ.get("QEMU", "/opt/homebrew/bin/qemu-system-aarch64")
RUSAGE_INFO_V6 = 6
FIELDS = ("user_time system_time pkg_idle_wkups interrupt_wkups pageins wired_size resident_size phys_footprint "
          "proc_start_abstime proc_exit_abstime child_user_time child_system_time child_pkg_idle_wkups "
          "child_interrupt_wkups child_pageins child_elapsed_abstime diskio_bytesread diskio_byteswritten "
          "qos_default qos_maintenance qos_background qos_utility qos_legacy qos_user_initiated qos_user_interactive "
          "billed_system_time serviced_system_time logical_writes lifetime_max_phys_footprint instructions cycles "
          "billed_energy serviced_energy interval_max_phys_footprint runnable_time flags user_ptime system_ptime "
          "pinstructions pcycles energy_nj penergy_nj secure_time secure_ptime neural_footprint "
          "lifetime_max_neural_footprint interval_max_neural_footprint").split()


class Rusage(ctypes.Structure):
    _fields_ = [("uuid", ctypes.c_uint8 * 16)] + [(f, ctypes.c_uint64) for f in FIELDS] + [("reserved", ctypes.c_uint64 * 9)]


libc = ctypes.CDLL(None)


def usage(pid):
    r = Rusage()
    if libc.proc_pid_rusage(pid, RUSAGE_INFO_V6, ctypes.byref(r)):
        return None
    return {k: getattr(r, k) for k in ("instructions", "cycles", "pcycles", "user_time", "system_time", "interrupt_wkups", "energy_nj")}


def linux_dir():
    if os.environ.get("TUX_LINUX_OUT"):
        return os.environ["TUX_LINUX_OUT"]
    common = subprocess.run(["git", "-C", ROOT, "rev-parse", "--path-format=absolute", "--git-common-dir"],
                            capture_output=True, text=True, check=True).stdout.strip()
    return os.path.join(os.path.dirname(common), "build", "linux")


def cpio(path, init):
    """An uncompressed newc archive with /init, /dev/console and the folders the program mounts on."""
    out, ino = bytearray(), 1

    def add(name, mode, data=b"", rdev=(0, 0)):
        nonlocal ino
        n = name.encode() + b"\0"
        head = "070701" + "".join(f"{v:08x}" for v in (ino, mode, 0, 0, 1, 0, len(data), 0, 0, *rdev, len(n), 0))
        out.extend(head.encode() + n)
        out.extend(b"\0" * (-len(out) % 4))
        out.extend(data)
        out.extend(b"\0" * (-len(out) % 4))
        ino += 1

    add("dev", 0o40755)
    add("dev/console", 0o20600, rdev=(5, 1))
    add("init", 0o100755, init)
    add("TRAILER!!!", 0)
    with open(path, "wb") as f:
        f.write(out)


def build(work):
    src, exe, rd = os.path.join(HERE, "engine-bench.c"), os.path.join(work, "engine-bench"), os.path.join(work, "engine-bench.cpio")
    if not os.path.exists(exe) or os.path.getmtime(exe) < os.path.getmtime(src):
        image = os.environ.get("TUX_LINUX_IMAGE", "tux-linux-builder")
        cmd = ["docker", "run", "--rm", "-i", "--platform", "linux/arm64", image, "sh", "-c",
               "cat >/tmp/b.c && gcc -O2 -static -pthread -w /tmp/b.c -o /tmp/b && cat /tmp/b"]
        r = subprocess.run(cmd, stdin=open(src, "rb"), capture_output=True)
        if r.returncode:
            sys.exit(f"build failed: {r.stderr.decode()[-2000:]}")
        with open(exe, "wb") as f:
            f.write(r.stdout)
    with open(exe, "rb") as f:
        cpio(rd, f.read())
    return rd


def one(argv, env, limit, log):
    """Runs one boot. Returns {test: [dict per round]} and the information lines."""
    res, info, at, last = {}, [], None, "boot"
    p = subprocess.Popen(argv, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=open(log, "ab"), env={**os.environ, **env})
    timer = threading.Timer(limit, p.kill)
    timer.start()
    done = False
    try:
        for raw in p.stdout:
            line = raw.decode(errors="replace").strip()
            m = re.search(r"@(B|E|I|X|DONE)\b ?(.*)", line)
            if not m:
                if "Kernel panic" in line or "Oops" in line or "BUG:" in line:
                    info.append(f"KERNEL in {last}: {line}")
                continue
            now = usage(p.pid)
            if m[1] == "B":
                at, last = now, m[2]
            elif m[1] == "E":
                name, ns = m[2].split()
                row = {k: now[k] - at[k] for k in now} if now and at else {}
                row["ms"] = int(ns) / 1e6
                res.setdefault(name, []).append(row)
            elif m[1] == "DONE":
                done = True
            else:
                info.append(m[1] + " " + m[2])
    finally:
        timer.cancel()
        if p.poll() is None:
            try:
                p.wait(20)
            except subprocess.TimeoutExpired:
                p.kill()
    if not done:
        info.append("FAILED: the guest did not finish")
    return res, info


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--tuxvm", action="append", default=[], help="[LABEL=]PATH[,ENV=VALUE...], repeatable")
    ap.add_argument("--ref", action="store_true", help="also the native reference (QEMU, hvf)")
    ap.add_argument("--only", help="comma list of tests")
    ap.add_argument("--rounds", type=int, default=3, help="rounds in one boot")
    ap.add_argument("--boots", type=int, default=2)
    ap.add_argument("--cpus", type=int, default=4)
    ap.add_argument("--ram", type=int, default=2048)
    ap.add_argument("--limit", type=int, default=900)
    ap.add_argument("--work-dir", default=os.path.join(ROOT, "build", "engine-bench"))
    ap.add_argument("--json")
    a = ap.parse_args()
    os.makedirs(a.work_dir, exist_ok=True)
    rd, kernel = build(a.work_dir), os.path.join(linux_dir(), "Image")
    append = f"console=ttyAMA0 quiet panic=1 bench.rounds={a.rounds}" + (f" bench.only={a.only}" if a.only else "")
    sides = []
    for spec in a.tuxvm or [os.path.join(ROOT, "build", "tuxvm")]:
        head, *env = spec.split(",")
        label, _, path = head.rpartition("=")
        sides.append((label or os.path.basename(path), [path, "--kernel", kernel, "--initrd", rd, "--append", append, "--ram", str(a.ram),
                      "--cpus", str(a.cpus)], {"HV_NO_SOUND": "1", **dict(e.split("=", 1) for e in env)}))
    if a.ref:
        sides.append(("native", [QEMU, "-M", "virt,gic-version=3,highmem=off", "-accel", "hvf", "-cpu", "host", "-smp", str(a.cpus),
                      "-m", str(a.ram), "-nographic", "-no-reboot", "-kernel", kernel, "-initrd", rd, "-append", append], {}))
    allr = {s[0]: {} for s in sides}
    for b in range(a.boots):
        for label, argv, env in sides:
            t = time.monotonic()
            res, info = one(argv, env, a.limit, os.path.join(a.work_dir, "stderr.log"))
            for k, v in res.items():
                allr[label].setdefault(k, []).extend(v)
            print(f"boot {b + 1} {label}: {time.monotonic() - t:.0f} s, load {os.getloadavg()[0]:.0f}; " + "; ".join(info), flush=True)
    if a.json:
        with open(a.json, "w") as f:
            json.dump(allr, f)
    base = sides[0][0]
    print(f"\nleast of {a.rounds * a.boots} rounds, {a.cpus} CPUs: ms, host G instructions, host G cycles (against {base})")
    print(f"{'test':12}" + "".join(f"{s[0]:>34}" for s in sides))
    for name in allr[base]:
        row = f"{name:12}"
        for label, *_ in sides:
            v = allr[label].get(name)
            if not v:
                row += f"{'-':>34}"
                continue
            ms, cyc = min(r["ms"] for r in v), min(r.get("cycles", 0) for r in v) / 1e9
            ins = min(r.get("instructions", 0) for r in v) / 1e9
            b0 = allr[base][name]
            row += f"{ms:9.1f} {ins:7.2f}{ins * 1e9 / (min(r.get('instructions', 0) for r in b0) or 1):5.2f} {cyc:6.2f}{cyc * 1e9 / (min(r.get('cycles', 0) for r in b0) or 1):5.2f}"
        print(row)


if __name__ == "__main__":
    main()
