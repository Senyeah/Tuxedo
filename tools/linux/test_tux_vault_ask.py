#!/usr/bin/env -S uv run
# SPDX-License-Identifier: GPL-2.0-or-later
# /// script
# requires-python = ">=3.9"
# ///
"""Tests 1Password's unlock in the guest with no guest: the polkit rule's decision table (in macOS's JavaScriptCore, or
node), the asker and the answerer with a device in memory. onepassword-check.py does it with polkitd."""
import http.server
import importlib.machinery
import importlib.util
import json
import os
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
PKG = os.path.join(HERE, "tux-guest")
RULE = os.path.join(PKG, "usr/share/polkit-1/rules.d/50-tux-1password.rules")
JSC = "/System/Library/Frameworks/JavaScriptCore.framework/Versions/Current/Helpers/jsc"
UNLOCK = "com.1password.1Password.unlock"


def load(name, path):
    loader = importlib.machinery.SourceFileLoader(name, path)
    m = importlib.util.module_from_spec(importlib.util.spec_from_loader(name, loader))
    loader.exec_module(m)
    return m


ask = load("tux_vault_ask", os.path.join(PKG, "usr/lib/tux/tux-vault-ask"))
ans = load("tux_vault_answer", os.path.join(PKG, "usr/lib/tux/tux-vault-answer"))
caps = load("tux_additions_caps", os.path.join(HERE, "additions", "tux_additions_caps.py"))


class Rule(unittest.TestCase):
    CASES = [  # what, action, user, local, active, the helper says yes, the rule says yes, the helper ran
        ("the vault is open", UNLOCK, "sam", True, True, True, True, True),
        ("the helper says no, fails or is slow", UNLOCK, "sam", True, True, False, False, True),
        ("a session that is not active", UNLOCK, "sam", True, False, True, False, False),
        ("a session that is not local (ssh)", UNLOCK, "sam", False, True, True, False, False),
        ("1Password's command line tool", "com.1password.1Password.authorizeCLI", "sam", True, True, True, False, False),
        ("1Password's SSH agent", "com.1password.1Password.authorizeSshAgent", "sam", True, True, True, False, False),
        ("pkexec", "org.freedesktop.policykit.exec", "sam", True, True, True, False, False),
        ("a name that starts the same", UNLOCK + ".x", "sam", True, True, True, False, False),
        ("a name in other case", UNLOCK.lower(), "sam", True, True, True, False, False),
    ]

    def test_table(self):
        engine = [JSC] if os.path.exists(JSC) else [shutil.which("node")] if shutil.which("node") else None
        if not engine:
            self.skipTest("no JavaScript engine")
        with open(RULE) as f:
            rule = f.read()
        js = """
var rules = [], ran = [], yes = true, out = [];
var polkit = {Result: {YES: "yes", NOT_HANDLED: null}, addRule: function(f) { rules.push(f); },
              spawn: function(a) { ran.push(a); if (!yes) throw new Error("exit 1"); return ""; }};
%s
%s.forEach(function(c) {
    ran = []; yes = c[5];
    var r = rules[0]({id: c[1]}, {user: c[2], local: c[3], active: c[4]});
    out.push([r, ran]);
});
(typeof print === "function" ? print : console.log)(JSON.stringify([rules.length, out]));
""" % (rule, json.dumps(self.CASES))
        with tempfile.NamedTemporaryFile("w", suffix=".js") as f:
            f.write(js)
            f.flush()
            r = subprocess.run(engine + [f.name], capture_output=True, text=True, timeout=30)
        self.assertEqual(r.returncode, 0, r.stderr + r.stdout)
        count, got = json.loads(r.stdout)
        self.assertEqual(count, 1)
        for case, (result, ran) in zip(self.CASES, got):
            with self.subTest(case[0]):
                self.assertEqual(result, "yes" if case[6] else None)
                self.assertEqual(ran, [["/usr/lib/tux/tux-vault-ask", "sam"]] if case[7] else [])


class Asker(unittest.TestCase):
    def reply(self, data, wait=0, limit=0.5):
        with tempfile.TemporaryDirectory(dir="/tmp") as d:
            path, got = d + "/s", []
            s = socket.socket(socket.AF_UNIX)
            s.bind(path)
            s.listen(1)

            def serve():
                c, _ = s.accept()
                got.append(c.recv(64))
                time.sleep(wait)
                try:
                    c.sendall(data)
                except OSError:
                    pass
                c.close()
            t = threading.Thread(target=serve, daemon=True)
            t.start()
            r = ask.ask("sam", path, limit)
            t.join(3)
            s.close()
            self.assertEqual(got, [b"sam\n"])
            return r

    def test_answers(self):
        self.assertTrue(self.reply(b"yes\n"))
        for data in (b"no\n", b"", b"yes", b"yes\nno\n", b"YES\n"):
            self.assertFalse(self.reply(data), data)

    def test_silence_and_no_service(self):
        t = time.monotonic()
        self.assertFalse(self.reply(b"yes\n", wait=1.0, limit=0.2))
        self.assertLess(time.monotonic() - t, 2)
        self.assertFalse(ask.ask("sam", "/nonexistent/socket"))

    def test_arguments(self):
        path = os.path.join(PKG, "usr/lib/tux/tux-vault-ask")
        for args in ([], ["a", "b"], ["sam"]):
            self.assertEqual(subprocess.run([sys.executable, "-IS", path, *args]).returncode, 1, args)


class Device:
    """host/secrets.c's answer."""

    def __init__(self, status=200, body=b"yes\n", wait=0):
        outer = self
        self.paths = []

        class H(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                outer.paths.append(self.path)
                time.sleep(wait)
                self.send_response(status)
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def log_message(self, *a):
                pass

            def handle_error(self, *a):
                pass
        self.server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
        self.server.handle_error = lambda *a: None
        threading.Thread(target=self.server.serve_forever, daemon=True).start()

    def __enter__(self):
        ans.HOST, ans.PORT = self.server.server_address
        return self

    def __exit__(self, *a):
        self.server.shutdown()
        self.server.server_close()


class Answerer(unittest.TestCase):
    def test_who(self):
        yes, no = (lambda: True), (lambda: self.fail("the device was asked"))
        self.assertTrue(ans.answer(b"sam\n", lambda: "sam", yes))
        self.assertFalse(ans.answer(b"sam\n", lambda: "sam", lambda: False))
        for line in (b"eve\n", b"root\n", b"\n", b"sam", b"", b"sam\n\n", b" sam\n", b"sam\0\n", b"SAM\n", "sám\n".encode(), b"\xff\n"):
            self.assertFalse(ans.answer(line, lambda: "sam", no), line)
        self.assertFalse(ans.answer(b"None\n", lambda: None, no))

    def test_account(self):
        with tempfile.TemporaryDirectory() as d:
            m = os.path.join(d, "account.json")
            self.assertEqual(ans.account(m, {"tux"}.__contains__), "tux")
            self.assertIsNone(ans.account(m, set().__contains__))
            for text, users, want in (('{"configured": true, "name": "sam"}', {"sam", "tux"}, "sam"), ('{"name": "gone"}', {"tux"}, "tux"),
                                      ('{"name": "Sam;x"}', {"tux"}, "tux"), ("not json", {"tux"}, "tux"), ('{"name": "sam"}', {"sam"}, "sam")):
                with open(m, "w") as f:
                    f.write(text)
                self.assertEqual(ans.account(m, users.__contains__), want, text)
        self.assertFalse(ans.exists("root"))

    def test_device(self):
        with Device() as d:
            self.assertTrue(ans.device_says_yes())
            self.assertEqual(d.paths, ["/.tux/secrets/approve/1password"])
        for status, body in ((403, b""), (404, b""), (423, b""), (200, b""), (200, b"no\n"), (403, b"yes\n"), (500, b"yes\n")):
            with Device(status, body):
                self.assertFalse(ans.device_says_yes(), (status, body))
        self.assertFalse(ans.device_says_yes())  # the last one is gone
        t = time.monotonic()
        with Device(wait=2.5):
            self.assertFalse(ans.device_says_yes())
        self.assertLess(time.monotonic() - t, 4)


class Installed(unittest.TestCase):
    def test_how(self):
        def root(*paths):
            d = tempfile.mkdtemp()
            self.addCleanup(shutil.rmtree, d)
            for p in paths:
                os.makedirs(os.path.dirname(d + p), exist_ok=True)
                open(d + p, "w").close()
            return d
        policy, app = caps.ONEPASSWORD_POLICY, "/opt/1Password/1password"
        for paths, want in (((), None), ((policy, app), "system"), ((app,), "unregistered"), (("/var/lib/flatpak/app/com.onepassword.OnePassword/x",), "flatpak"),
                            (("/home/sam/.local/share/flatpak/app/com.onepassword.OnePassword/x",), "flatpak"),
                            (("/home/sam/.config/autostart/com.onepassword.OnePassword.desktop",), None),
                            ((policy, "/var/lib/flatpak/app/com.onepassword.OnePassword/x"), "system")):
            self.assertEqual(caps.onepassword_caps(root(*paths), "/home/sam"), want, paths)
        self.assertIsNone(caps.onepassword_caps(root(), None))


if __name__ == "__main__":
    unittest.main()
