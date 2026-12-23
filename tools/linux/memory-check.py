#!/usr/bin/env -S uv run
# SPDX-License-Identifier: GPL-2.0-or-later
# /// script
# requires-python = ">=3.9"
# dependencies = ["pexpect"]
# ///
"""The guest's memory report (HV_MEM_REPORT=1): the host's figures are the guest's own, follow a change, move no
other PCI device, and nothing goes into the balloon.
"""
import importlib.util
import os
import re
import subprocess
import tempfile
import time
import types

spec = importlib.util.spec_from_file_location("balloon", os.path.join(os.path.dirname(os.path.abspath(__file__)), "balloon-check.py"))
balloon = importlib.util.module_from_spec(spec)
spec.loader.exec_module(balloon)
SAID = re.compile(r"guest memory: said (\d), total (\d+) MB, available (\d+) MB")


def ask(vm):
    """Twice: each ask gives the last report and starts the next."""
    for _ in range(2):
        seen = len(SAID.findall(open(vm.err).read()))
        with open(vm.input, "a") as f:
            f.write("memory\n")
        end = time.monotonic() + 10
        while len(found := SAID.findall(open(vm.err).read())) <= seen:
            if time.monotonic() > end:
                raise balloon.Fail("tuxvm did not answer")
            time.sleep(0.1)
        time.sleep(1)
    return tuple(map(int, found[-1]))


def boot(disk, tmp, report):
    args = types.SimpleNamespace(tuxvm=os.path.join(balloon.ROOT, "build", "tuxvm"), firmware=os.path.join(balloon.OUT, "u-boot.bin"),
                                 ram=2048, cpus=2, ram_file=False)
    vm = balloon.Vm(args, disk, tmp)
    vm.ENV = {"HV_MEM_REPORT": "1" if report else "0"}
    vm.boot()
    return vm


def close(what, a, b, slack=48):
    print(f"{what}: host {a} MB, guest {b} MB")
    if abs(a - b) > slack:
        raise balloon.Fail(f"{what} differs")


def slots(vm):
    return vm.need("for d in /sys/bus/pci/devices/*; do echo $(basename $d) $(cat $d/device); done", bool, "PCI devices").splitlines()


def main():
    with tempfile.TemporaryDirectory(dir=os.path.join(balloon.ROOT, "build")) as tmp:
        disk, image = os.path.join(tmp, "disk.img"), os.path.join(balloon.OUT, "debian-console.img")
        balloon.gu.use(image)
        subprocess.run(["/bin/cp", "-c", image, disk], check=True)
        vm = boot(disk, tmp, False)
        before = slots(vm)
        vm.poweroff()
        vm = boot(disk, tmp, True)
        try:
            after = slots(vm)
            if after[:-1] != before:
                raise balloon.Fail(f"a device moved: {before} became {after}")
            print(f"the report's device is the last: {after[-1]}")
            said, total, available = ask(vm)
            if not said:
                raise balloon.Fail("the guest said nothing")
            close("total", total, vm.meminfo("MemTotal"))
            close("available", available, vm.meminfo("MemAvailable"))
            vm.need("head -c 500M /dev/zero > /dev/shm/fill; echo ok", lambda o: o == "ok", "fill 500 MB")
            now = ask(vm)[2]
            close("available with 500 MB in use", now, vm.meminfo("MemAvailable"))
            if available - now < 400:
                raise balloon.Fail(f"available fell by {available - now} MB only")
            stat = vm.stat()
            if any(stat.values()):
                raise balloon.Fail(f"the balloon is not empty: {stat}")
        finally:
            vm.p.close(force=True)
    print("memory-check: ok")


main()
