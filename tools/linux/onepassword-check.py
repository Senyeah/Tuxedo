#!/usr/bin/env -S uv run
# SPDX-License-Identifier: GPL-2.0-or-later
# /// script
# requires-python = ">=3.9"
# dependencies = ["pexpect"]
# ///
"""Check: 1Password's system unlock in a real guest (docs/vault.md), with Debian's own polkitd and no 1Password.

Boots a clone of the desktop image with --vault, installs polkitd from the network and tux-guest from this tree, and puts a
policy file with 1Password's three actions in place (a stand-in; --policy FILE takes the one from 1Password's package).
pkcheck then asks as 1Password does, for a process of the guest user: exit 0 is a yes with no prompt, 2 means that the
person must authenticate. HV_INPUT_FILE stands in for Face ID, the time limit and the machine's switches.
Exit 1 on a failed check."""
import argparse
import importlib.util
import os
import subprocess
import sys
import tempfile
import time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import guest_user as gu  # noqa: E402

spec = importlib.util.spec_from_file_location("secrets_check", os.path.join(HERE, "secrets-check.py"))
sc = importlib.util.module_from_spec(spec)
spec.loader.exec_module(sc)
Fail = sc.Fail

UNLOCK, CLI, SSH = ("com.1password.1Password." + n for n in ("unlock", "authorizeCLI", "authorizeSshAgent"))
ACTION = """<action id="%s"><description>stand-in</description><message>stand-in</message><defaults><allow_any>auth_self</allow_any>
<allow_inactive>auth_self</allow_inactive><allow_active>auth_self</allow_active></defaults></action>"""
POLICY = """<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE policyconfig PUBLIC "-//freedesktop//DTD PolicyKit Policy Configuration 1.0//EN" "http://www.freedesktop.org/standards/PolicyKit/1.0/policyconfig.dtd">
<policyconfig>%s</policyconfig>
""" % "".join(ACTION % a for a in (UNLOCK, CLI, SSH))
YES, PROMPT = 0, 2


def ok(msg):
    print(f"ok: {msg}", flush=True)


def vm(args):
    with tempfile.TemporaryDirectory(prefix="onepw-", dir=args.work_dir) as tmp:
        clone, vault, tools, policy = (os.path.join(tmp, n) for n in ("disk.img", "vault", "tools.tar", "com.1password.1Password.policy"))
        r = subprocess.run(["/bin/cp", "-c", args.image, clone], capture_output=True, text=True)
        if r.returncode:
            raise Fail(f"cannot clone {args.image}: {r.stderr.strip()}")
        os.truncate(clone, 6 << 30)
        os.mkdir(vault)
        subprocess.run(["tar", "-C", HERE, "-cf", tools, "tux-guest", "build-guest-pkg.sh"], check=True)
        with open(policy, "w") as f:
            f.write(open(args.policy).read().replace("${POLICY_OWNERS}", f"unix-user:{gu.user()}") if args.policy else POLICY)

        def steps(host, need, probe, err):
            user = gu.user()
            fetch = "python3 -c \"import urllib.request as u; open('/tmp/{0}','wb').write(u.urlopen('http://10.0.2.4/{0}').read())\""
            need("export SYSTEMD_PAGER=cat PAGER=cat")
            need("(sudo DEBIAN_FRONTEND=noninteractive apt-get update -qq && sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends polkitd) >/tmp/apt.log 2>&1 "
                 "|| { tail -5 /tmp/apt.log; false; }", "install polkitd", 600)
            for f in (tools, policy):
                need(fetch.format(os.path.basename(f)), "copy " + os.path.basename(f))
            need("mkdir -p /tmp/t && tar -C /tmp/t -xf /tmp/tools.tar && sudo ln -sfn /tmp/t /tools && sh /tools/build-guest-pkg.sh --inner /tmp && "
                 "sudo DEBIAN_FRONTEND=noninteractive dpkg -i /tmp/tux-guest_*_all.deb >/tmp/dpkg.log 2>&1 || { tail -5 /tmp/dpkg.log; false; }", "install the package", 180)
            ok("polkitd " + need("dpkg-query -W -f='${Version}\\n' polkitd").splitlines()[-1] + " and tux-guest " + need("dpkg-query -W -f='${Version}\\n' tux-guest").splitlines()[-1])
            if need("systemctl is-active tux-vault-ask.socket").splitlines()[-1] != "active":
                raise Fail("the socket is not active after the upgrade")
            ok("an upgrade starts the socket")

            def capability():
                return need("sudo python3 /usr/lib/tux/tux-additions-report --print | tr -d ' \\n' | grep -o '\"onepassword\":[a-z\"]*'").splitlines()[-1]
            if capability() != '"onepassword":null':
                raise Fail("the report has a 1Password before the policy: " + capability())
            need("sudo install -m 0644 /tmp/com.1password.1Password.policy /usr/share/polkit-1/actions/")
            if capability() != '"onepassword":"system"':
                raise Fail("the report does not see the policy")
            ok("the report to the app says how 1Password is installed")

            # Two subjects: in the graphical session's own scope, and under the user manager as Plasma starts programs
            pids = {"the session": need(f"pgrep -u {user} -x labwc | head -1").splitlines()[-1]}
            need("systemd-run --user --unit=stand-in sleep 9999")
            pids["the user manager"] = need("systemctl --user show -p MainPID --value stand-in").splitlines()[-1]

            def ask(pid, action=UNLOCK):
                t = time.monotonic()
                out = need(f"timeout 30 pkcheck --action-id {action} --process {pid} >/tmp/pk 2>&1; echo \"rc $?\"")
                return int(out.splitlines()[-1].split()[1]), time.monotonic() - t

            def expect(want, what, action=UNLOCK, limit=8):
                slow = 0
                for name, pid in pids.items():
                    got, took = ask(pid, action)
                    slow = max(slow, took)
                    if got != want:
                        raise Fail(f"{what} ({name}): pkcheck gave {got}, not {want}\n" + need("cat /tmp/pk; sudo journalctl --no-pager -o cat -u polkit -u 'tux-vault-ask*' | tail -n 15"))
                if slow > limit:
                    raise Fail(f"{what}: {slow:.1f} s")
                ok(f"{what}: {'yes, no prompt' if want == YES else 'the normal prompt'} ({slow:.2f} s)")

            expect(PROMPT, "locked from the start")
            host.line("secrets unlock")
            time.sleep(1)
            expect(YES, "the vault is open")
            expect(PROMPT, "1Password's command line tool, vault open", CLI)
            expect(PROMPT, "1Password's SSH agent, vault open", SSH)
            for line, back, what in (("secrets lock", "secrets unlock", "locked"), ("secrets vault off", "secrets vault on", "Share the Vault off"),
                                     ("secrets approve off", "secrets approve on", "Unlock 1Password off")):
                host.line(line)
                time.sleep(1)
                expect(PROMPT, what)
                host.line(back)
                time.sleep(1)
                expect(YES, what + ", and back")
            host.line("secrets unlock 4")
            time.sleep(0.5)
            expect(YES, "an approval with 4 s left")
            time.sleep(4)
            expect(PROMPT, "the approval's time is over")
            host.line("secrets unlock")
            time.sleep(1)

            # The device does not answer
            need("sudo ip route add blackhole 10.0.2.4/32")
            expect(PROMPT, "no way to the device")
            need("sudo ip route del blackhole 10.0.2.4/32")
            need("sudo nft 'add table ip t; add chain ip t o { type filter hook output priority -10; }; add rule ip t o ip daddr 10.0.2.4 drop'")
            expect(PROMPT, "the device is silent")
            need("sudo nft delete table ip t")
            expect(YES, "the device is back")
            need("sudo systemctl stop tux-vault-ask.socket")
            expect(PROMPT, "no answering service")
            need("sudo systemctl start tux-vault-ask.socket")
            need("sudo chmod -x /usr/lib/tux/tux-vault-ask")
            expect(PROMPT, "a helper that does not start")
            need("sudo chmod +x /usr/lib/tux/tux-vault-ask")
            expect(YES, "all in order again")

            # Who
            front = "sudo busctl call org.freedesktop.login1 /org/freedesktop/login1/seat/seat0 org.freedesktop.login1.Seat SwitchTo u {} && sleep 1"
            need(front.format(3))
            expect(PROMPT, "another console is in front: the session is not active")
            need(front.format(1))
            expect(YES, "the session is in front again")
            need("sudo useradd -m eve && (sudo -u eve sleep 9999 & sleep 1)")
            pid = need("pgrep -u eve -x sleep").splitlines()[-1]
            got = need(f"sudo -u eve timeout 30 pkcheck --action-id {UNLOCK} --process {pid} >/dev/null 2>&1; echo \"rc $?\"").splitlines()[-1]
            if got == "rc 0":
                raise Fail("another user got a yes")
            ok(f"another user's program: no yes ({got})")
            for who, name, want in (("polkitd", user, 0), ("polkitd", "eve", 1), ("polkitd", "root", 1), (user, user, 1), ("eve", user, 1), ("nobody", user, 1)):
                got = need(f"sudo -u {who} /usr/lib/tux/tux-vault-ask {name}; echo \"rc $?\"").splitlines()[-1]
                if got != f"rc {want}":
                    raise Fail(f"the socket: {who} asks for {name}: {got}")
            ok("the socket answers polkitd only, and only for the machine's account")
            need("sudo mkdir -p /var/lib/tux && echo '{\"configured\": true, \"name\": \"eve\"}' | sudo tee /var/lib/tux/account.json >/dev/null")
            expect(PROMPT, f"the machine's account is another one: {user}")
            need("sudo rm /var/lib/tux/account.json")
            expect(YES, "the account again")

            leftover = need("systemctl list-units --no-legend --all 'tux-vault-ask@*' | wc -l").splitlines()[-1]
            if leftover.strip() != "0":
                raise Fail(f"{leftover} old answering units stay")
            ok("no answering process stays")
            need("sudo DEBIAN_FRONTEND=noninteractive dpkg -r tux-guest >/tmp/dpkg.log 2>&1 || { tail -5 /tmp/dpkg.log; false; }", "remove the package", 120)
            expect(PROMPT, "with the package removed")

        store = os.path.join(tmp, "store")
        sc.boot(args, clone, store, "onepw", steps, ["--vault", vault], {"HV_SECRETS_LOCKED": "1"}, [tools, policy])


def main():
    import smoke
    ap = argparse.ArgumentParser()
    ap.add_argument("--image", default=os.path.join(smoke.linux_dir(), "debian-desktop.img"))
    ap.add_argument("--tuxvm", default=os.path.join(smoke.ROOT, "build", "tuxvm"))
    ap.add_argument("--policy", help="com.1password.1Password.policy.tpl of 1Password's package (default: a stand-in)")
    ap.add_argument("--cpus", type=int, default=4)
    ap.add_argument("--work-dir", help="where the clone goes (the image's APFS volume)")
    args = ap.parse_args()
    gu.use(args.image)
    vm(args)
    print("onepassword-check: all checks passed")


if __name__ == "__main__":
    try:
        main()
    except Fail as e:
        print(f"FAIL {e}", file=sys.stderr)
        sys.exit(1)
