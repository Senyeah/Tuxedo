#!/usr/bin/env -S uv run
# SPDX-License-Identifier: GPL-2.0-or-later
# /// script
# requires-python = ">=3.9"
# dependencies = ["pexpect", "numpy"]
# ///
"""The guest's separate sound outputs (make test-linux-sound-devices): names, plug and unplug, routing, default sink.

Boots a clone of the desktop image (PipeWire and WirePlumber, no Plasma) on tuxvm with HV_SND_CAPTURE, which writes what the host takes
from each sound device to its own file, and drives the host with `sound ...` lines in HV_INPUT_FILE. The files of
tools/linux/tux-guest (tux-sound, its units, the WirePlumber names) are installed from a share, as the package would.
It checks that:
  1. at boot the guest lists one sink, "iPhone", and ALSA has one card; the helper reports to the host;
  2. `sound plug ipad 1` makes a second card appear (PCI rescan) and a sink "iPad"; plugging the two display
     outputs gives four sinks with the names iPhone, iPad, iPhone display, iPad display, and the host's list of the guest's sinks agrees;
  3. a tone played to each sink with pw-play reaches the host only on that device's stream (440 Hz on the right file, silence on the others);
  4. `sound default ipad` makes the guest's default sink the iPad and the host reads it back; a change in the guest
     (what Plasma does: wpctl set-default) is reported to the host; a wish for a card that is not plugged is dropped;
  5. `sound plug ipad 0` removes the sink and the card, the default falls back, the others keep working;
  6. 5 quick plug and unplug cycles leave the guest with the right sinks and no kernel error.
The image must have PipeWire and WirePlumber (the desktop image has). The files of tux-guest stand in for the package.
"""
import argparse
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time

import numpy as np
import pexpect

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import guest_user as gu  # noqa: E402

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
GUEST = os.path.join(os.path.dirname(os.path.abspath(__file__)), "tux-guest")
OUT = gu.linux_dir()
MARK = "TUX_RC_"
NAMES = {"iphone": "iPhone", "ipad": "iPad", "iphone-display": "iPhone display", "ipad-display": "iPad display"}
SLOTS = {"ipad": 24, "iphone-display": 25, "ipad-display": 26}
FILES = [("usr/lib/tux/tux-sound", "/usr/lib/tux/tux-sound", "755"),
         ("usr/share/wireplumber/wireplumber.conf.d/50-tux-sound.conf", "/usr/share/wireplumber/wireplumber.conf.d/50-tux-sound.conf", "644"),
         ("usr/lib/systemd/system/tux-sound-bus.service", "/usr/lib/systemd/system/tux-sound-bus.service", "644"),
         ("usr/lib/systemd/user/tux-sound.service", "/usr/lib/systemd/user/tux-sound.service", "644")]


class Fail(Exception):
    pass


class Vm:
    def __init__(self, args, disk, tmp):
        self.args, self.disk, self.tmp = args, disk, tmp
        self.err = os.path.join(tmp, "tuxvm.stderr")
        self.cap = os.path.join(tmp, "capture.raw")
        self.inp = os.path.join(tmp, "input")
        open(self.inp, "w").close()
        self.share = os.path.join(tmp, "s")
        shutil.copytree(GUEST, self.share, symlinks=False)

    def boot(self):
        a = self.args
        env = dict(os.environ, HV_SND_CAPTURE=self.cap, HV_INPUT_FILE=self.inp)
        cmd = ["/bin/sh", "-c", 'exec "$@" 2>"$0"', self.err, a.tuxvm, "--firmware", a.firmware, "--ram", str(a.ram), "--cpus", str(a.cpus),
               "--disk", self.disk, "--share", self.share]
        self.p = p = pexpect.spawn(cmd[0], cmd[1:], encoding="utf-8", timeout=60, env=env)
        gu.login(p, 240, 60, wide=False)
        p.sendline(f"set +m; stty -echo; bind 'set enable-bracketed-paste off'; sudo dmesg -n 1; echo {MARK}$((6 * 7))")
        p.expect(MARK + r"42\r*\n", timeout=30)
        self.need("systemctl is-system-running --wait", lambda o: o in ("running", "degraded"), "system state", 180)

    def sh(self, cmd, limit=60):
        p = self.p
        p.sendline(f"{cmd}; echo {MARK}$?")
        p.expect(MARK + r"(\d+)\r*\n", timeout=limit)
        out = re.sub(r"\x1b\[[0-9;?]*[a-zA-Z]", "", p.before).replace("\r", "")
        out = re.sub(gu.prompt_prefix(), "", out)
        return out.strip(), int(p.match.group(1))

    def need(self, cmd, ok, what, limit=60):
        out, rc = self.sh(cmd, limit)
        if rc != 0 or not ok(out):
            raise Fail(f"{what}: {cmd!r} gave status {rc} and {out[-1500:]!r}")
        return out

    def feed(self, *lines):
        with open(self.inp, "a") as f:
            f.write("".join(line + "\n" for line in lines))

    def host_status(self):
        """The device's view: ({id: {slot, present, guest_has, mode, frames}}, guest default, wanted default)."""
        before = len(open(self.err, errors="replace").read())
        self.feed("sound status")
        end = time.monotonic() + 10
        while time.monotonic() < end:
            time.sleep(0.2)
            text = open(self.err, errors="replace").read()[before:]
            if "wanted-default" in text:
                break
        cards = {m.group(1): dict(slot=int(m.group(2)), present=int(m.group(3)), guest_has=int(m.group(4)), mode=int(m.group(5)), frames=int(m.group(6)))
                 for m in re.finditer(r"sound: card (\S+) slot (\d+) present (\d+) guest-has (\d+) mode (\d+) frames (\d+)", text)}
        d = re.search(r"sound: helper (\d) guest-default (\S+) wanted-default (\S+)", text)
        if len(cards) != 4 or not d:
            raise Fail(f"no sound status from the host: {text[-600:]!r}")
        return cards, d.group(2), d.group(3)

    def wait_host(self, ok, what, limit=40):
        end = time.monotonic() + limit
        last = None
        while time.monotonic() < end:
            last = self.host_status()
            if ok(*last):
                return last
            time.sleep(1)
        raise Fail(f"{what}: the device's view after {limit} s: {last}")

    def wait_guest(self, cmd, ok, what, limit=40):
        end = time.monotonic() + limit
        out = ""
        while time.monotonic() < end:
            out, rc = self.sh(cmd, 30)
            if ok(out):
                return out
            time.sleep(1.5)
        raise Fail(f"{what}: {cmd!r} gave {out[-800:]!r} after {limit} s")

    def captured(self, dev):
        path = self.cap if dev == 0 else f"{self.cap}.{dev}"
        try:
            return os.path.getsize(path)
        except OSError:
            return 0

    def poweroff(self):
        self.p.sendline("sudo poweroff")
        self.p.expect(pexpect.EOF, timeout=90)


SINKS = ("export XDG_RUNTIME_DIR=/run/user/$(id -u); pw-dump | python3 -c \"import json,sys; "
         "[print(o['info']['props']['node.name'], '|', o['info']['props'].get('node.description')) for o in json.load(sys.stdin) "
         "if o['type']=='PipeWire:Interface:Node' and o['info']['props'].get('media.class')=='Audio/Sink']\"")


def sinks(vm):
    """{description: node name} of the guest's audio sinks."""
    out, _ = vm.sh(SINKS, 30)
    got = {}
    for line in out.splitlines():
        if " | " in line and line.startswith("alsa_output"):
            name, desc = line.split(" | ", 1)
            got[desc.strip()] = name.strip()
    return got


def install(vm):
    vm.need("until python3 -c \"import urllib.request as u; u.urlopen('http://10.0.2.4/usr/lib/tux/tux-sound').read()\" 2>/dev/null; do sleep 2; done; echo up",
            lambda o: o.endswith("up"), "the device's share is reachable", 120)
    for src, dest, mode in FILES:
        vm.need(f"python3 -c \"import urllib.request as u; open('/tmp/f','wb').write(u.urlopen('http://10.0.2.4/{src}').read())\" && "
                f"sudo install -D -m {mode} /tmp/f {dest}", lambda o: True, "install " + dest)
    vm.need("sudo systemctl daemon-reload && sudo systemctl enable --now tux-sound-bus.service && sudo systemctl --global enable tux-sound.service && "
            "systemctl is-active tux-sound-bus", lambda o: o.endswith("active"), "tux-sound-bus runs")
    # the serial login has no user session: linger starts one
    vm.need(f"sudo loginctl enable-linger {gu.user()}; sudo systemctl start user@$(id -u).service; "
            "for i in $(seq 60); do [ -S /run/user/$(id -u)/bus ] && break; sleep 1; done; "
            "export XDG_RUNTIME_DIR=/run/user/$(id -u); systemctl --user daemon-reload; "
            "systemctl --user restart pipewire wireplumber tux-sound; sleep 3; systemctl --user is-active pipewire wireplumber tux-sound | sort -u",
            lambda o: o == "active", "pipewire, wireplumber and tux-sound run in the user session", 150)
    vm.need("python3 -c \"import wave,math,struct; w=wave.open('/var/tmp/tone.wav','wb'); w.setnchannels(2); w.setsampwidth(2); w.setframerate(48000); "
            "w.writeframes(b''.join(struct.pack('<hh', int(12000*math.sin(2*math.pi*440*i/48000)), int(12000*math.sin(2*math.pi*440*i/48000))) for i in range(48000*2))); w.close()\"",
            lambda o: True, "make the tone file", 120)


def play(vm, name):
    vm.need(f"export XDG_RUNTIME_DIR=/run/user/$(id -u); pw-play --target {name} /var/tmp/tone.wav", lambda o: True, "pw-play to " + name, 60)


def tone_check(vm, dev, node):
    before = [vm.captured(d) for d in range(4)]
    play(vm, node)
    time.sleep(1.0)
    ch, fmt, rate = map(int, open((vm.cap if dev == 0 else f"{vm.cap}.{dev}") + ".fmt").read().split())
    got = {}
    for d in range(4):
        path = vm.cap if d == 0 else f"{vm.cap}.{d}"
        n = vm.captured(d) - before[d]
        if n <= 0:
            got[d] = (0, 0.0, 0.0)
            continue
        c, f, r = map(int, open(path + ".fmt").read().split())
        dt = {5: np.dtype("<i2"), 17: np.dtype("<i4"), 19: np.dtype("<f4")}[f]
        scale = {5: 32768.0, 17: 2147483648.0, 19: 1.0}[f]
        raw = np.fromfile(path, dtype=np.uint8)[before[d]:before[d] + n]
        raw = raw[: len(raw) // (c * dt.itemsize) * (c * dt.itemsize)]
        x = raw.view(dt).astype(np.float64).reshape(-1, c) / scale
        rms = float(np.sqrt(np.mean(x ** 2)))
        spec = np.abs(np.fft.rfft(x[:, 0] * np.hanning(len(x))))
        freq = float(np.fft.rfftfreq(len(x), 1 / r)[int(np.argmax(spec))]) if rms > 1e-4 else 0.0
        got[d] = (n // (c * dt.itemsize), rms, freq)
    for d in range(4):
        n, rms, freq = got[d]
        print(f"    tone to {NAMES[list(NAMES)[dev]]}: device {list(NAMES)[d]} took {n} frames, rms {rms:.3f}, {freq:.0f} Hz")
    for d in range(4):
        n, rms, freq = got[d]
        if d == dev:
            if rms < 0.1 or abs(freq - 440) > 5 or n < 48000:
                raise Fail(f"the tone to {list(NAMES)[dev]} did not reach its device whole: {n} frames, rms {rms:.3f}, {freq:.0f} Hz")
        elif rms > 0.001:
            raise Fail(f"the tone to {list(NAMES)[dev]} also reached the device {list(NAMES)[d]} (rms {rms:.3f})")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--image", default=os.path.join(OUT, "debian-desktop.img"))
    ap.add_argument("--firmware", default=os.path.join(OUT, "u-boot.bin"))
    ap.add_argument("--tuxvm", default=os.path.join(ROOT, "build", "tuxvm"))
    ap.add_argument("--size-gb", type=int, default=6)
    ap.add_argument("--ram", type=int, default=2048)
    ap.add_argument("--cpus", type=int, default=2)
    ap.add_argument("--work-dir", help="where the clone goes (the image's APFS volume; default TMPDIR)")
    args = ap.parse_args()
    gu.use(args.image)

    tmp = tempfile.mkdtemp(prefix="snd-", dir=args.work_dir)
    disk = os.path.join(tmp, "disk.img")
    vm = None
    try:
        subprocess.run(["/bin/cp", "-c", args.image, disk], check=True)
        os.truncate(disk, args.size_gb << 30)
        vm = Vm(args, disk, tmp)
        vm.boot()
        install(vm)

        # 1. one sink at boot
        s = sinks(vm)
        if list(s) != ["iPhone"]:
            raise Fail(f"at boot the guest lists the sinks {sorted(s)}, not just iPhone")
        out = vm.need("cat /proc/asound/cards", lambda o: o.count("virtio-snd") == 1, "one ALSA card at boot")
        print("  boot: sinks " + ", ".join(sorted(s)) + "; " + " ".join(out.split()))
        cards, default, want = vm.wait_host(lambda c, d, w: c["iphone"]["guest_has"] == 1 and d == "iphone",
                                            "the helper reports the iPhone sink and default at boot")
        if any(cards[i]["present"] for i in NAMES if i != "iphone"):
            raise Fail("a card other than the iPhone is plugged at boot")
        print(f"  host: slots {', '.join(f'{i} {cards[i]['slot']}' for i in cards)}; the guest has the iphone sink, default {default}")

        # 2. plugging
        t0 = time.monotonic()
        vm.feed("sound plug ipad 1")
        vm.wait_guest("grep -c virtio-snd /proc/asound/cards", lambda o: o.strip() == "2", "a second ALSA card appears after the plug", 40)
        s = vm.wait_guest(SINKS, lambda o: "| iPad" in o, "a sink named iPad appears", 40)
        print(f"  plug ipad: the card and the sink appeared {time.monotonic() - t0:.1f} s after the host's plug")
        vm.wait_host(lambda c, d, w: c["ipad"]["guest_has"] == 1, "the host sees the iPad sink")
        vm.feed("sound plug iphone-display 1", "sound plug ipad-display 1")
        end = time.monotonic() + 60
        while time.monotonic() < end:
            s = sinks(vm)
            if len(s) == 4:
                break
            time.sleep(2)
        if sorted(s) != sorted(NAMES.values()):
            raise Fail(f"the guest's sink names are {sorted(s)}, expected {sorted(NAMES.values())}")
        print("  four sinks: " + ", ".join(f"{d} = {n}" for d, n in sorted(s.items())))
        for dev, slot in SLOTS.items():
            if f"pci-0000_00_{slot:02x}.0" not in s[NAMES[dev]]:
                raise Fail(f"the sink {NAMES[dev]} is {s[NAMES[dev]]}, not on slot {slot:#x}")
        vm.wait_host(lambda c, d, w: all(c[i]["guest_has"] == 1 for i in NAMES), "the host sees all four sinks")

        # 3. tones
        for dev, name in enumerate(NAMES):
            tone_check(vm, dev, s[NAMES[name]])
        cards, default, want = vm.host_status()
        print("  host frames: " + ", ".join(f"{i} {cards[i]['frames']}" for i in cards))
        if not all(cards[i]["frames"] > 40000 for i in cards):
            raise Fail("a device took no frames from its stream")

        # 4. the default sink
        vm.feed("sound default ipad")
        vm.wait_host(lambda c, d, w: d == "ipad" and w == "none", "the guest's default becomes the iPad and the wish ends")
        out = vm.need("export XDG_RUNTIME_DIR=/run/user/$(id -u); wpctl status 2>/dev/null | grep -E '^ [│ ]+\\*' ", lambda o: "iPad" in o, "wpctl marks the iPad as the default")
        print("  default: " + " ".join(out.split()))
        vm.need("export XDG_RUNTIME_DIR=/run/user/$(id -u); id=$(pw-dump | python3 -c \"import json,sys; print([o['id'] for o in json.load(sys.stdin) if o['type']=='PipeWire:Interface:Node' "
                "and o['info']['props'].get('node.description')=='iPhone display'][0])\"); wpctl set-default $id 2>/dev/null",
                lambda o: True, "set the default in the guest (what Plasma does)")
        vm.wait_host(lambda c, d, w: d == "iphone-display", "a change in the guest reaches the host")
        print("  default: a change in the guest (wpctl set-default) reached the host as iphone-display")
        vm.feed("sound plug iphone-display 0")
        vm.wait_guest(SINKS, lambda o: "| iPhone display" not in o, "the iPhone display sink goes", 40)
        vm.feed("sound default iphone-display")
        time.sleep(3)
        cards, default, want = vm.host_status()
        if want != "none":
            raise Fail("the host kept a wish for a card that is not plugged")
        print("  default: a wish for an unplugged card is dropped")

        # 5. unplugging
        vm.feed("sound default ipad")
        vm.wait_host(lambda c, d, w: d == "ipad", "the iPad is the default again")
        vm.feed("sound plug ipad 0")
        vm.wait_guest(SINKS, lambda o: "| iPad\n" not in o + "\n" and "| iPad display" in o, "the iPad sink goes", 40)
        vm.wait_guest("grep -c virtio-snd /proc/asound/cards", lambda o: o.strip() == "2", "the iPad card goes (the iPhone and the iPad display stay)", 40)
        cards, default, want = vm.wait_host(lambda c, d, w: c["ipad"]["guest_has"] == 0 and d == "iphone", "the host sees the iPad sink gone, and the default fall back")
        print(f"  unplug ipad: the sink and the card are gone, the default fell back to {default}")
        tone_check(vm, 0, sinks(vm)["iPhone"])

        # 6. quick cycles
        for i in range(5):
            vm.feed("sound plug ipad 1")
            time.sleep(2.5)
            vm.feed("sound plug ipad 0")
            time.sleep(2.5)
        vm.feed("sound plug ipad 1")
        vm.wait_guest(SINKS, lambda o: "| iPad\n" in o + "\n", "the iPad sink after the cycles", 60)
        vm.feed("sound plug ipad 0")
        vm.wait_guest(SINKS, lambda o: "| iPad\n" not in o + "\n", "the iPad sink gone after the cycles", 60)
        vm.need("sudo dmesg --level=err,crit,alert,emerg | grep -vE 'usb 1-2|usb1-port2' | wc -l", lambda o: o == "0", "no kernel errors")
        print("  5 plug and unplug cycles: the guest ends with the right sinks and no kernel error")
        vm.poweroff()
        print("sound-devices-check: PASS")
    except (Fail, pexpect.ExceptionPexpect) as e:
        print(f"sound-devices-check: FAIL: {e}", file=sys.stderr)
        if vm:
            print("console tail:\n" + (vm.p.before or "")[-3000:], file=sys.stderr)
            try:
                print("tuxvm stderr tail:\n" + open(vm.err, errors="replace").read()[-2500:], file=sys.stderr)
            except OSError:
                pass
        return 1
    finally:
        if vm and vm.p.isalive():
            vm.p.terminate(force=True)
        shutil.rmtree(tmp, ignore_errors=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
