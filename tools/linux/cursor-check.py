#!/usr/bin/env -S uv run
# SPDX-License-Identifier: GPL-2.0-or-later
# /// script
# requires-python = ">=3.9"
# dependencies = ["pexpect"]
# ///
"""The desktop's pointer moves reach the presenter as cursor updates, not as new frames.

Boots a clone of debian-desktop.img on `tuxvm` (labwc) and sends mouse moves with `rel` (the virtio mouse) and
`rmouse` (the remote mouse). The `vgpustats` input line prints the guest's cursor updates, cursor images and
scanout flushes, and the presenter's presents. The check prints the change over each batch of moves.
"""
import argparse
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
from smoke import Fail, login  # noqa: E402

ENV = "env XDG_RUNTIME_DIR=/run/user/1000 WAYLAND_DISPLAY=wayland-0"


def feed(path, lines):
    with open(path, "a") as f:
        f.write("".join(l + "\n" for l in lines))


def stats(err, infile):
    mark = sum(1 for l in open(err, errors="replace") if "cursor_updates=" in l)
    feed(infile, ["vgpustats"])
    for _ in range(100):
        time.sleep(0.1)
        lines = [l for l in open(err, errors="replace").read().splitlines() if "cursor_updates=" in l]
        if len(lines) > mark:
            return {k: int(v) for k, v in re.findall(r"(\w+)=(\d+)", lines[-1])}
    raise Fail("no vgpustats line")


def batch(infile, err, label, lines, n):
    time.sleep(1)  # the desktop settles
    a = stats(err, infile)
    feed(infile, lines)
    time.sleep(0.02 * n + 2)
    b = stats(err, infile)
    d = {k: b[k] - a[k] for k in a}
    print(f"{label}: {n} input steps -> cursor updates {d['cursor_updates']}, cursor images {d['cursor_images']}, "
          f"scanout flushes {d['flushes']}, presenter presents {d['presents']}")
    return d


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--tuxvm", default=os.path.join(smoke.ROOT, "build", "tuxvm"))
    ap.add_argument("--image")
    ap.add_argument("--moves", type=int, default=200)
    args = ap.parse_args()
    d = smoke.linux_dir()
    args.image = args.image or os.path.join(d, "debian-desktop.img")
    smoke.gu.use(args.image)
    kernel, initrd = (os.path.join(d, f) for f in ("Image", "initrd.img"))
    pu = args.image[:-4] + ".partuuid"
    if not os.path.exists(pu):
        pu = os.path.join(d, "debian-desktop.partuuid")
    append = f"console=ttyAMA0 earlycon=pl011,0x9000000 root=PARTUUID={open(pu).read().strip()} rw"
    with tempfile.TemporaryDirectory(prefix="curs-") as tmp:
        clone, infile, err = (os.path.join(tmp, n) for n in ("disk.img", "input", "stderr"))
        r = subprocess.run(["/bin/cp", "-c", args.image, clone], capture_output=True, text=True)
        if r.returncode:
            raise Fail(f"cannot clone {args.image}: {r.stderr.strip()}")
        open(infile, "w").write("rplug 1\n")
        argv = ["/bin/sh", "-c", 'exec "$@" 2>"$0"', err, args.tuxvm, "--kernel", kernel, "--initrd", initrd,
                "--append", append, "--disk", clone, "--ram", "2048", "--cpus", "2", "--display", "1920x1080"]
        p = pexpect.spawn(argv[0], argv[1:], encoding="utf-8", codec_errors="replace", dimensions=(50, 200),
                          env=dict(os.environ, HV_INPUT_FILE=infile, HV_VGPU_STATS=""))
        try:
            login(p, None, 200)
            for _ in range(60):
                out, _rc = smoke.sh(p, "pgrep -x labwc", 20)
                if out.strip():
                    break
                time.sleep(1)
            else:
                raise Fail("labwc is not running")
            out, _ = smoke.sh(p, "tr '\\0' '\\n' < /proc/$(pgrep -x labwc | head -1)/environ | grep -E '^(WLR|XDG_SESSION|LABWC)' ; true", 20)
            print("labwc environment:\n" + out.strip())
            time.sleep(8)
            n = args.moves
            batch(infile, err, "no moves, 3 s idle", ["msleep 3000"], 100)
            batch(infile, err, "rel (virtio mouse), 4 px steps with 10 ms gaps",
                  sum([[f"rel {4 if (i // 40) % 2 == 0 else -4} 2", "msleep 10"] for i in range(n)], []), n)
            batch(infile, err, "rmouse (remote mouse), 4 count steps with 10 ms gaps",
                  sum([[f"rmouse {4 if (i // 40) % 2 == 0 else -4} 1 0 0 0", "msleep 10"] for i in range(n)], []), n)
            p.sendline("sudo poweroff")
            p.expect(pexpect.EOF, timeout=60)
            st = [l for l in open(err, errors="replace").read().splitlines() if "vgpu-stats" in l]
            print("presenter stats at exit:", st[-1] if st else "none (set HV_VGPU_STATS)")
        except (pexpect.TIMEOUT, pexpect.EOF) as e:
            raise Fail(f"{type(e).__name__}; tail:\n" + (p.before or "")[-1500:])
        finally:
            if p.isalive():
                p.terminate(force=True)


if __name__ == "__main__":
    try:
        main()
    except Fail as e:
        print(f"FAIL: {e}")
        sys.exit(1)
