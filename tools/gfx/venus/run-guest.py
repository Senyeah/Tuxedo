#!/usr/bin/env -S uv run
# SPDX-License-Identifier: GPL-2.0-or-later
# /// script
# requires-python = ">=3.9"
# dependencies = ["pexpect"]
# ///
"""The Vulkan prototype in a real guest: boots a disk with a VENUS=1 tuxvm, builds guest/*.c there, runs them and prints what they say.

DISK is your own clone of debian-desktop.img (it changes: the first run installs packages from Debian). --driver names the
host's Vulkan driver, default MoltenVK from build-venus.sh. Exit 0 only when both programs pass and the guest powers off.
"""
import argparse
import base64
import os
import re
import sys

import pexpect

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(os.path.dirname(HERE)))
sys.path.insert(0, os.path.join(ROOT, "tools", "linux"))
import guest_user as gu  # noqa: E402

PACKAGES = "mesa-vulkan-drivers vulkan-tools gcc libc6-dev libvulkan-dev glslang-tools libegl-dev libgl-dev"
ZINK = "MESA_LOADER_DRIVER_OVERRIDE=zink GALLIUM_DRIVER=zink"
ICD = "VK_DRIVER_FILES=/usr/share/vulkan/icd.d/virtio_icd.json"


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("disk")
    ap.add_argument("--tuxvm", default=os.path.join(ROOT, "build", "venus", "tuxvm"))
    ap.add_argument("--driver", default=os.path.join(ROOT, "build", "gfx-vk", "macos", "lib", "libMoltenVK.dylib"))
    ap.add_argument("--run", action="append", default=[], help="another command to run in the guest, after the two programs")
    args = ap.parse_args()
    d = gu.linux_dir()
    gu.use(os.path.join(d, "debian-desktop.img"))
    if os.path.realpath(args.disk).startswith(os.path.realpath(d)):
        sys.exit("give a clone: this disk changes")
    partuuid = open(os.path.join(d, "debian-desktop.partuuid")).read().strip()
    env = dict(os.environ, HV_GPU_VENUS="1", VKR_VULKAN_LIBRARY=args.driver)
    env.setdefault("MVK_CONFIG_LOG_LEVEL", "1")
    p = pexpect.spawn(args.tuxvm, ["--kernel", os.path.join(d, "Image"), "--initrd", os.path.join(d, "initrd.img"),
                                   "--append", f"console=ttyAMA0 root=PARTUUID={partuuid} rw", "--disk", args.disk,
                                   "--ram", "3072", "--cpus", "4", "--gpu-accel"],
                      encoding="utf-8", codec_errors="replace", dimensions=(50, 220), env=env)

    def sh(cmd, limit=60):
        p.sendline(cmd + "; echo RC_$?")
        p.expect(r"RC_(\d+)\r*\n", timeout=limit)
        out = re.sub(r"\x1b\[[0-9;?]*[a-zA-Z]", "", p.before).replace("\r", "")
        return "\n".join(line for line in out.splitlines() if not line.startswith("[virgl")).strip(), int(p.match.group(1))

    bad = 0
    try:
        gu.login(p, 300, 60)
        sh("stty -echo; bind 'set enable-bracketed-paste off'; sudo dmesg -n 1; mkdir -p ~/venus; cd ~/venus")
        out, rc = sh(f"dpkg -s {PACKAGES} >/dev/null 2>&1 || {{ sudo apt-get update && sudo DEBIAN_FRONTEND=noninteractive "
                     f"apt-get install -y --no-install-recommends {PACKAGES}; }} >/tmp/apt.log 2>&1 || tail -5 /tmp/apt.log", 600)
        for name in sorted(os.listdir(os.path.join(HERE, "guest"))):
            data = base64.b64encode(open(os.path.join(HERE, "guest", name), "rb").read()).decode()
            sh(f": > {name}.b64")
            for i in range(0, len(data), 900):
                sh(f"printf %s '{data[i:i + 900]}' >> {name}.b64")
            sh(f"base64 -d {name}.b64 > {name}; rm {name}.b64")
        out, rc = sh("gcc -O2 -Wall vktri.c -o vktri -lvulkan && gcc -O2 -Wall gltest.c -o gltest -lEGL -lGL && "
                     "glslangValidator -V tri.vert -o v.spv && glslangValidator -V tri.frag -o f.spv")
        if rc:
            raise SystemExit("FAIL the programs do not build:\n" + out)
        for cmd in [f"{ICD} vulkaninfo --summary 2>/dev/null | grep -A8 ^GPU0", f"{ICD} ./vktri v.spv f.spv vk.ppm",
                    f"{ICD} {ZINK} ./gltest gl.ppm"] + args.run:
            out, rc = sh(cmd, 300)
            print(f"$ {cmd}\n{out}\n[exit {rc}]", flush=True)
            bad += rc != 0
    except (pexpect.TIMEOUT, pexpect.EOF) as e:
        print(f"FAIL {type(e).__name__}; tail:\n{(p.before or '')[-1500:]}")
        bad += 1
    finally:
        if p.isalive():
            p.sendline("sudo poweroff")
            try:
                p.expect(pexpect.EOF, timeout=60)
            except pexpect.TIMEOUT:
                bad += 1
                p.terminate(force=True)
        p.close()
    if p.exitstatus != 0:
        bad += 1
    print("FAIL" if bad else "PASS")
    return bad != 0


if __name__ == "__main__":
    sys.exit(main())
