#!/usr/bin/env -S uv run
# SPDX-License-Identifier: GPL-2.0-or-later
# /// script
# requires-python = ">=3.9"
# dependencies = ["pexpect"]
# ///
"""Check: the app's vault in a real guest's wallet (host/secrets.c, tux-secrets, docs/vault.md).

Boots a clone of the desktop image on tuxvm with --vault. The entries go through the app's own rules (tests/vault_files.swift),
so the guest sees what the app would give it. The device starts locked. HV_INPUT_FILE stands in for Face ID, the
machine's switch and an edit in the app.

1. Machine a with the image's own, older tux-guest: nothing of the vault while locked; after the unlock the entries
   through secret-tool and the KWallet API; a write over one makes the machine's own copy; a delete is refused.
2. The same boot with tux-guest from tools/linux/tux-guest and kwallet6: kwallet-query, a map as KIO reads it, git's
   attributes, live edits with their signals, a write of the same value, the copy and its delete, the lock, the switch.
3. Machine b on the same disk: the entries with the vault's values, and nothing that machine a saved.
No secret may be in the journal or tuxvm's log. The guest builds the package itself, so Docker is not needed; the packages
come from the network. --clients adds git's own credential helper, built from the git package's source, and the checks
that `secrets-check.py --container` makes with kwalletd6 and secrets-mock-host.py.
Exit 1 on a failed check.
"""
import argparse
import base64
import importlib.util
import json
import os
import secrets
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

TAG = secrets.token_hex(3)
HUB, NAS, NEW, PRIVATE = f"Hub {TAG}", f"Nas {TAG}", f"New {TAG}", f"Private {TAG}"
HOST = f"git-{TAG}.test"
BUS = "env XDG_RUNTIME_DIR=/run/user/1000 DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1000/bus"


def ok(msg):
    print(f"ok: {msg}", flush=True)


class Vault:
    """The entries, as the app has them, and the folder that tuxvm serves."""

    def __init__(self, tool, folder):
        self.tool, self.folder = tool, folder
        self.pw = {n: f"pw-{n.split()[0].lower()}-{secrets.token_hex(8)}" for n in (HUB, NAS, NEW, PRIVATE)}
        self.rows = [self.row(1, HUB, "sam", f"https://{HOST}/login"), self.row(2, NAS, "sam", f"sftp://nas-{TAG}.test"),
                     self.row(3, PRIVATE, "sam", "", linux=False)]
        self.write()

    def row(self, n, title, user, site, linux=True):
        return {"id": f"00000000-0000-4000-8000-{n:012d}", "title": title, "user": user, "website": site, "inLinux": linux,
                "modified": 1700000000 + n, "password": self.pw[title]}

    def write(self):
        for r in self.rows:
            r["password"] = self.pw[r["title"]]
        subprocess.run([self.tool, self.folder], input=json.dumps(self.rows).encode(), check=True)

    def files(self):
        return {n: open(os.path.join(self.folder, n), "rb").read() for n in sorted(os.listdir(self.folder))}


def installed(need, package):
    return need(f"dpkg-query -W -f='${{Version}}\\n' {package}").splitlines()[-1]


def own(store, machine):
    return sc.files(store, machine)


def vm(args):
    old = set()  # every value that was ever in the vault or a copy, for the log check
    with tempfile.TemporaryDirectory(prefix="vaultcheck-", dir=args.work_dir) as tmp:
        clone, store = os.path.join(tmp, "disk.img"), os.path.join(tmp, "store")
        r = subprocess.run(["/bin/cp", "-c", args.image, clone], capture_output=True, text=True)
        if r.returncode:
            raise Fail(f"cannot clone {args.image}: {r.stderr.strip()}")
        os.truncate(clone, 6 << 30)  # room for the packages: the guest grows its disk at boot
        deb = args.deb or os.path.join(tmp, "tools.tar")
        if not args.deb:
            subprocess.run(["tar", "-C", HERE, "-cf", deb, "tux-guest", "build-guest-pkg.sh", "secrets-check.py", "secrets-probe.py",
                            "secrets-mock-host.py", "guest_user.py"], check=True)
        vault = Vault(args.vault_files, os.path.join(tmp, "vault"))
        extra = ["--vault", vault.folder]
        hub = ["server", "Passwords", "user", f"'{HUB}'"]
        git = ["protocol", "https", "server", HOST, "user", "sam"]

        def tools(need):
            def lookup(attrs, want, what, wait=0):
                end = time.monotonic() + wait
                while True:
                    got = need(f"v=$({BUS} timeout 8 secret-tool lookup {' '.join(attrs)} 2>/dev/null); echo \"[$v] rc $?\"", what).splitlines()[-1]
                    if got in ((f"[{want}] rc 0",) if want is not None else ("[] rc 1", "[] rc 124")):  # 124: it waits for the unlock
                        return ok(what)
                    if time.monotonic() > end:
                        raise Fail(f"{what}: {'another value' if want else 'a value came'} ({len(got)} characters); the host lists {len(listing())} items\n" + need("journalctl --user -u tux-secrets --no-pager -o cat | tail -n 12"))
                    time.sleep(0.5)

            def listing():
                """The ids the host lists, straight from the guest's port."""
                out = need("python3 -c \"import http.client as h; c=h.HTTPConnection('10.0.2.4', 81, timeout=5); c.request('GET','/.tux/secrets/items'); "
                           "print(' '.join(l.split()[0] for l in c.getresponse().read().decode().splitlines()), 'end')\"")
                return out.splitlines()[-1].split()[:-1]

            def status(method, iid):
                out = need(f"python3 -c \"import http.client as h; c=h.HTTPConnection('10.0.2.4', 81, timeout=5); c.request('{method}','/.tux/secrets/items/{iid}'); print(c.getresponse().status)\"")
                return out.splitlines()[-1]
            return lookup, listing, status

        def until(what, test, wait=20):
            end = time.monotonic() + wait
            while not test():
                if time.monotonic() > end:
                    raise Fail(f"{what}: not in {wait} s")
                time.sleep(0.5)

        def leaks(need, err):
            old.update(vault.pw.values())
            words = sorted(old) + [HUB, NAS, NEW, PRIVATE, HOST]
            journal = base64.b64decode(need("sudo journalctl -b --no-pager -o cat | grep -v 'COMMAND=' | base64 -w0", limit=120).splitlines()[-1]).decode(errors="replace")
            found = [w for w in words if w in journal + open(err, errors="replace").read()]
            if found:
                raise Fail(f"in the journal or tuxvm's log: {len(found)} words of the vault")
            ok(f"none of the {len(words)} secrets and names of the vault is in the journal or tuxvm's log")

        def first(host, need, probe, err):
            lookup, listing, status = tools(need)
            ids = sorted(vault.files())
            version = installed(need, "tux-guest")
            if subprocess.run(["sh", "-c", f"[ \"$(printf '%s\\n' {version} 1.13.0 | sort -V | tail -1)\" != {version} ]"]).returncode:
                raise Fail(f"the image has tux-guest {version}: this part needs one from before 1.13.0")

            # Older additions
            if host.state() != "locked":
                raise Fail("the device did not start locked")
            lookup(hub, None, f"tux-guest {version}, locked: secret-tool finds no entry")
            probe("kw-locked")
            if listing() or status("GET", ids[0]) != "423":
                raise Fail("locked: the host lists or gives the vault")
            ok("locked: the host lists nothing of the vault and answers 423")
            host.line("secrets unlock")
            lookup(hub, vault.pw[HUB], f"tux-guest {version}: secret-tool finds the entry after the unlock", 20)
            lookup(git, vault.pw[HUB], f"tux-guest {version}: and by site and user")
            probe("kw-read", "Passwords", f"'{HUB}'", vault.pw[HUB])
            probe("kw-none", "Passwords", f"'{PRIVATE}'")
            before = vault.files()
            old.add("over-" + TAG)
            probe("kw-write", "Passwords", f"'{HUB}'", "over-" + TAG)
            lookup(hub, "over-" + TAG, f"tux-guest {version}: a write over an entry works in this machine")
            mine = own(store, "vault-a")
            if len(mine) != 1 or list(mine) != [i for i in ids if i in mine] or vault.files() != before:
                raise Fail(f"the write made {len(mine)} items, or changed the vault")
            ok(f"tux-guest {version}: the write made the machine's own copy, and the vault is unchanged")
            probe("kw-remove", "Passwords", f"'{HUB}'")
            probe("kw-keep", "Passwords", f"'{NAS}'")
            if own(store, "vault-a") or vault.files() != before:
                raise Fail("the deletes left a copy, or changed the vault")
            ok(f"tux-guest {version}: a delete takes the copy, never the entry")

            # The package from the tree, and KDE's own client
            name = os.path.basename(deb)
            need(f"python3 -c \"import urllib.request as u; open('/tmp/{name}','wb').write(u.urlopen('http://10.0.2.4/{name}').read())\"", "copy the package")
            if args.deb:
                need(f"mv /tmp/{name} /tmp/new.deb")
            else:
                need("mkdir -p /tmp/t && tar -C /tmp/t -xf /tmp/tools.tar && sudo ln -sfn /tmp/t /tools && sudo ln -sfn /tmp/t /t && "
                     "sh /tools/build-guest-pkg.sh --inner /tmp && mv /tmp/tux-guest_*_all.deb /tmp/new.deb", "build the package", 120)
            need("sudo DEBIAN_FRONTEND=noninteractive dpkg -i /tmp/new.deb >/tmp/dpkg.log 2>&1 || { tail -5 /tmp/dpkg.log; false; }", "install the package", 180)
            need("(sudo DEBIAN_FRONTEND=noninteractive apt-get update -qq && sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends kwallet6) >/tmp/apt.log 2>&1 || { tail -5 /tmp/apt.log; false; }",
                 "install kwallet6", 900)
            need("systemctl --user restart tux-secrets && sleep 2 && systemctl --user is-active tux-secrets", "restart tux-secrets")
            version = installed(need, "tux-guest")
            ok(f"tux-guest {version} and kwallet6 {installed(need, 'kwallet6')} are installed")

            def kwq(*a, stdin=None):
                feed = f"printf %s '{stdin}' | " if stdin else ""
                return need(f"{feed}{BUS} QT_QPA_PLATFORM=offscreen LANG=C.UTF-8 timeout 30 kwallet-query {' '.join(a)} kdewallet; echo \"rc $?\"")
            lookup(hub, vault.pw[HUB], "secret-tool finds the entry", 20)
            lookup(git, vault.pw[HUB], "secret-tool finds it by git's attributes")
            if vault.pw[HUB] not in kwq("-f", "Passwords", "-r", f"'{HUB}'") or HUB not in kwq("-l", "-f", "Passwords"):
                raise Fail("kwallet-query does not read or list the entry")
            if "sam" not in kwq("-l", "-f", HOST).split():
                raise Fail("kwallet-query: no folder for the site")
            ok("kwallet-query (KDE's own client) lists and reads the entry, in Passwords and under its site")
            probe("kw-login", "Passwords", f"sftp-nas-{TAG}.test:-1", "sam", vault.pw[NAS])
            probe("kw-login", "Passwords", f"sftp-sam@nas-{TAG}.test:-1", "sam", vault.pw[NAS])
            probe("kw-none", "Passwords", f"'{PRIVATE}'")

            # Live: an edit in the app while Linux runs
            need(f"rm -f /tmp/hears; ({BUS} python3 /tmp/probe.py kw-hears Passwords '{NEW}' > /tmp/hears 2>&1 &); for i in $(seq 60); do grep -q LISTEN /tmp/hears && break; sleep 0.5; done; grep -q LISTEN /tmp/hears", "a listener")
            old.add(vault.pw[HUB])
            vault.pw[HUB] = f"pw-edited-{secrets.token_hex(8)}"
            vault.rows[0]["modified"] += 100
            vault.rows.append(vault.row(4, NEW, "", ""))
            vault.write()
            t = time.monotonic()
            host.line("secrets changed")
            need("for i in $(seq 60); do grep -q '^OK' /tmp/hears && break; sleep 0.5; done; cat /tmp/hears; grep -q '^OK' /tmp/hears", "the signals of a new entry")
            ok(f"a new entry reaches a running KWallet client by signal ({time.monotonic() - t:.1f} s with the check's own waits)")
            lookup(hub, vault.pw[HUB], "a changed password is there")
            vault.rows.pop()
            vault.write()
            host.line("secrets changed")
            until("a deleted entry goes", lambda: "No such" in need(f"{BUS} secret-tool lookup server Passwords user '{NEW}' && echo there || echo No such").splitlines()[-1])
            ok("a deleted entry goes from a running guest")

            # Writes from Linux
            before = vault.files()
            probe("kw-write", "Passwords", f"'{HUB}'", vault.pw[HUB])
            need(f"printf %s '{vault.pw[HUB]}' | {BUS} secret-tool store --label=x {' '.join(git)} xdg:schema org.git.Password 2>&1", "secret-tool store")
            made = own(store, "vault-a")
            if any(v[0]["attributes"].get("server") == "Passwords" for v in made.values()):
                raise Fail("a write of the same value made a copy")
            ok("a write of the value that the vault has makes no copy")
            for iid in list(made):  # secret-tool gives its own schema name, so this one is a new item of the machine
                need(f"{BUS} secret-tool clear {' '.join(git)} >/dev/null 2>&1; true")
            old.add("mine-" + TAG)
            kwq("-f", "Passwords", "-w", f"'{HUB}'", stdin="mine-" + TAG)
            lookup(hub, "mine-" + TAG, "kwallet-query -w over an entry: this machine reads its own value")
            made = own(store, "vault-a")
            if vault.files() != before or sorted(v[1] for v in made.values()) != [("mine-" + TAG).encode()] or any("shared" in v[0] for v in made.values()):
                raise Fail(f"the copy: {len(made)} items, vault changed {vault.files() != before}")
            ok("the copy is the machine's own item, and the vault is unchanged")
            lookup(git, vault.pw[HUB], "the entry's other forms keep the vault's value")
            probe("kw-remove", "Passwords", f"'{HUB}'", "back")
            lookup(hub, vault.pw[HUB], "a delete of the copy brings the vault's value back", 20)
            probe("kw-keep", "Passwords", f"'{HUB}'")
            out = need(f"{BUS} secret-tool clear {' '.join(hub)} 2>&1; echo \"rc $?\"")
            if "rc 0" in out or "vault" not in out:
                raise Fail(f"secret-tool clear: {out[-200:]!r}")
            ok("secret-tool clear is refused with a reason: " + out.splitlines()[-2].split(": ", 1)[-1][:90])
            if status("DELETE", ids[0]) != "403" or vault.files() != before or own(store, "vault-a"):
                raise Fail("a delete at the host: not 403, or something changed")
            ok("the host answers 403 to a delete, and the vault is unchanged")

            # An item for machine b to miss, then the lock and the switch
            old.add("only-a-" + TAG)
            probe("store", f"attr-{TAG}", stdin="only-a-" + TAG)
            host.line("secrets lock")
            until("the lock reaches the guest", lambda: sc_probe(need, "kw-locked"))
            lookup(hub, None, "locked: secret-tool gets no value")
            if [i for i in listing() if i in ids] or status("GET", ids[0]) != "423":
                raise Fail("locked: the host lists or gives the vault")
            need("systemctl --user restart tux-secrets && sleep 3")
            r = need(f"{BUS} secret-tool search --all {' '.join(hub)} 2>&1; echo end")
            if HUB in r or "label" in r:
                raise Fail("locked: a fresh tux-secrets shows an entry's name")
            ok("locked: the host lists nothing of the vault, and a fresh tux-secrets has not even a name")
            host.line("secrets unlock")
            lookup(hub, vault.pw[HUB], "unlocked again: the entry is back", 20)
            host.line("secrets vault off")
            lookup(hub, None, "the machine's switch off: the entry goes from the running guest", 20)
            probe("lookup", f"attr-{TAG}", "only-a-" + TAG)
            host.line("secrets vault on")
            lookup(hub, vault.pw[HUB], "the switch on: it is back", 20)
            leaks(need, err)
            if args.clients:
                clients(need, lookup)

        def clients(need, lookup):
            """Real programs: git's helper with the vault, then kwalletd6 and kwallet-query with a wallet of their own."""
            need("sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends git gcc libc6-dev make pkgconf libsecret-1-dev dbus-bin "
                 ">/tmp/apt.log 2>&1 || { tail -5 /tmp/apt.log; false; }", "install git and a compiler", 900)
            need("cp -r /usr/share/doc/git/contrib/credential/libsecret /tmp/gitcred && make -s -C /tmp/gitcred >/tmp/make.log 2>&1 || { tail -5 /tmp/make.log; false; }", "build git's helper", 120)
            helper = f"{BUS} git -c credential.helper=/tmp/gitcred/git-credential-libsecret credential"
            ask = f"printf 'protocol=https\\nhost={HOST}\\n\\n'"
            out = need(f"{ask} | GIT_TERMINAL_PROMPT=0 {helper} fill")
            if f"password={vault.pw[HUB]}" not in out or "username=sam" not in out:
                raise Fail("git's helper does not find the entry")
            ok("git-credential-libsecret finds the entry: git asks nothing")
            count = len(own(store, "vault-a"))
            full = f"printf 'protocol=https\\nhost={HOST}\\nusername=sam\\npassword=%s\\n\\n'"
            need(f"{full} '{vault.pw[HUB]}' | {helper} approve")
            if len(own(store, "vault-a")) != count:
                raise Fail("git's store after a good password made a copy")
            ok("git's store after each use makes no copy")
            need(f"{full} '{vault.pw[HUB]}' | {helper} reject 2>&1; true")
            lookup(git, vault.pw[HUB], "git's erase does not delete the entry")
            old.add("git-" + TAG)
            need(f"{full} 'git-{TAG}' | {helper} approve")
            out = need(f"{ask} | GIT_TERMINAL_PROMPT=0 {helper} fill")
            if f"password=git-{TAG}" not in out:
                raise Fail("git does not get the new password that it saved")
            ok("git saves another password in this machine and uses it from then on")
            out = need("cd /tmp && env -u DBUS_SESSION_BUS_ADDRESS PYTHONPATH=/t dbus-run-session -- python3 -c \"import importlib.util as u; s=u.spec_from_file_location('c','/t/secrets-check.py'); "
                       "m=u.module_from_spec(s); s.loader.exec_module(m); m.inner()\" 2>&1 | grep -v '^qt\\|^kf' | tail -40; echo end", "the kwalletd6 checks", 400)
            for line in out.splitlines()[:-1]:
                print("   ", line.strip(), flush=True)
            if "D-Bus activation gets kwalletd6" not in out:
                raise Fail("the kwalletd6 checks did not finish")
            ok("the checks of secrets-check.py --container pass with this tux-secrets")

        def sc_probe(need, step):
            try:
                need(f"{BUS} python3 /tmp/probe.py {step}")
                return True
            except Fail:
                return False

        sc.boot(args, clone, store, "vault-a", first, extra, {"HV_SECRETS_LOCKED": "1"}, [deb])
        before = own(store, "vault-a")

        def second(host, need, probe, err):
            lookup, listing, _ = tools(need)
            lookup(hub, None, "machine b, locked: no entry")
            host.line("secrets unlock")
            lookup(hub, vault.pw[HUB], "machine b sees the entry with the vault's value", 20)
            probe("kw-read", "Passwords", f"'{HUB}'", vault.pw[HUB])
            probe("absent", f"attr-{TAG}")
            lookup(git, vault.pw[HUB], "machine b: git gets the vault's value, not the one that machine a saved")
            if [i for i in listing() if i in before and i not in vault.files()]:  # a copy has its entry's id
                raise Fail("machine b lists an item of machine a")
            old.add("b-" + TAG)
            probe("kw-write", "Passwords", f"'{HUB}'", "b-" + TAG)
            if own(store, "vault-a") != before or len(own(store, "vault-b")) != 1:
                raise Fail("machine b's write reached machine a")
            ok("machine b sees nothing of machine a, and its write stays in machine b")
            leaks(need, err)
            port(need)

        def port(need):
            """Who reaches the wallet's port, for the accounts that the first start can leave. Last: it changes the users."""
            get = "python3 -c \"import http.client as h; c=h.HTTPConnection('10.0.2.4', 81, timeout=5); c.request('GET','/.tux/secrets/state'); print(c.getresponse().status)\" 2>&1 | tail -n 1"

            def check(what, yes, no):
                need("sudo systemctl restart tux-secrets-firewall && systemctl is-active tux-secrets-firewall", what)
                for user, want in [(u, True) for u in yes] + [(u, False) for u in no]:
                    got = need(f"sudo setpriv --reuid=$(id -u {user}) --clear-groups {get}", what).splitlines()[-1].strip() == "200"
                    if got != want:
                        raise Fail(f"{what}: {user} {'reaches' if got else 'does not reach'} the wallet")
                ok(what)

            def marker(name):
                need(f"sudo mkdir -p /var/lib/tux && echo '{{\"configured\": true, \"name\": \"{name}\"}}' | sudo tee /var/lib/tux/account.json >/dev/null")
            check("port: tux and root only", [gu.user(), "root"], ["nobody"])
            need("sudo useradd -m sam")
            marker("sam")
            check("port: a second account takes the place of tux", ["sam", "root"], [gu.user(), "nobody"])
            need("sudo userdel -r sam 2>/dev/null; id sam 2>/dev/null || true")
            uid = need(f"id -u {gu.user()}").splitlines()[-1]
            need(f"sudo sed -i 's/^{gu.user()}:/pat:/' /etc/passwd /etc/shadow; sudo -n true; id -u pat")
            marker("pat")
            check("port: tux with another name keeps the wallet, and nobody else gets it", ["pat", "root"], ["nobody"])
            if need("id -u pat").splitlines()[-1] != uid:
                raise Fail("the renamed account has another id")

        sc.boot(args, clone, store, "vault-b", second, extra, {"HV_SECRETS_LOCKED": "1"})


def main():
    import smoke
    ap = argparse.ArgumentParser()
    ap.add_argument("--image", default=os.path.join(smoke.linux_dir(), "debian-desktop.img"))
    ap.add_argument("--tuxvm", default=os.path.join(smoke.ROOT, "build", "tuxvm"))
    ap.add_argument("--vault-files", default=os.path.join(smoke.ROOT, "build", "vault_files"))
    ap.add_argument("--deb", help="tux-guest package to install (default: the guest builds tools/linux/tux-guest)")
    ap.add_argument("--clients", action="store_true", help="also git's credential helper, and kwalletd6 as in secrets-check.py --container")
    ap.add_argument("--cpus", type=int, default=4)
    ap.add_argument("--work-dir", help="where the clone goes (the image's APFS volume)")
    args = ap.parse_args()
    gu.use(args.image)
    vm(args)
    print("vault-check: all checks passed")


if __name__ == "__main__":
    try:
        main()
    except Fail as e:
        print(f"FAIL {e}", file=sys.stderr)
        sys.exit(1)
