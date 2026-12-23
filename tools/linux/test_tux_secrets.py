#!/usr/bin/env -S uv run
# SPDX-License-Identifier: GPL-2.0-or-later
# /// script
# requires-python = ">=3.9"
# dependencies = ["jeepney"]
# ///
"""Tests tux-secrets with a host and a bus in memory: the vault's entries beside the machine's own items, and changes that
come while it runs. The host here follows host/secrets.c: a write makes the machine's own item, a delete never takes an entry."""
import contextlib
import importlib.machinery
import importlib.util
import io
import json
import os
import unittest

path = os.path.join(os.path.dirname(os.path.abspath(__file__)), "tux-guest", "usr", "lib", "tux", "tux-secrets")
spec = importlib.util.spec_from_loader("tux_secrets", importlib.machinery.SourceFileLoader("tux_secrets", path))
ts = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ts)

A, B, C = ("i.login." + c * 32 for c in "abc")


def meta(folder, key, kind="plaintext", shared=False, modified=1):
    m = {"label": key, "attributes": {"server": folder, "user": key, "type": kind}, "created": 1, "modified": modified}
    return dict(m, shared=True) if shared else m


class Host(ts.Host):
    def __init__(self):
        self.own, self.vault, self.fails = {}, {}, False

    def items(self):
        if self.fails:
            raise ts.HostError("no answer")
        listing = {k: m for k, (m, _) in self.own.items()}
        listing.update({k: m for k, (m, _) in self.vault.items() if k not in self.own})
        return json.loads(json.dumps(listing))

    def read(self, iid):
        for store in (self.own, self.vault):
            if iid in store:
                return store[iid][1]
        raise ts.Missing()

    def write(self, iid, m, secret):
        self.own[iid] = (m, secret)

    def delete(self, iid):
        if self.own.pop(iid, None) is None and iid in self.vault:
            raise ts.Shared()


class Bus:
    def __init__(self):
        self.sent = []

    def send(self, msg):
        f = msg.header.fields
        self.sent.append((f[ts.HeaderFields.member], tuple(msg.body)))


class Shared(unittest.TestCase):
    def setUp(self):
        quiet = contextlib.redirect_stderr(io.StringIO())
        quiet.__enter__()
        self.addCleanup(quiet.__exit__, None, None, None)
        self.host, self.bus = Host(), Bus()
        self.host.vault = {A: (meta("Passwords", "Hub", shared=True), b"vault-1"),
                           B: (meta("Passwords", "sftp-nas:-1", "map", shared=True), b'{"password":"p\\u00e4","login":"sam"}')}
        self.s = ts.Server(self.bus, self.host)
        self.assertTrue(self.s.follow(False, 1))
        self.h = self.s.kw_open("kdewallet", "app", ":1.1")

    def read(self, key):
        return self.s.kw_value(self.h, "Passwords", key, "app", 1)[0]

    def write(self, key, value, kind=1):
        return self.s.kw_write(self.s.kw_wallet(self.h, "app"), "Passwords", key, value, kind)

    def test_write_over_makes_an_own_item(self):
        self.assertEqual(self.write("Hub", b"mine"), 0)
        self.assertEqual(self.host.own[A][1], b"mine")
        self.assertNotIn("shared", self.host.own[A][0])
        self.assertEqual(self.host.vault[A][1], b"vault-1")
        self.assertEqual(self.read("Hub"), "mine")

    def test_the_same_value_makes_no_copy(self):
        self.assertEqual(self.write("Hub", b"vault-1"), 0)
        self.assertEqual(self.write("sftp-nas:-1", ts.qmap_encode({"login": "sam", "password": "pä"}), 3), 0)
        self.assertEqual(self.host.own, {})
        self.assertEqual(self.write("sftp-nas:-1", ts.qmap_encode({"login": "sam", "password": "other"}), 3), 0)
        self.assertEqual(list(self.host.own), [B])

    def test_the_same_value_of_another_type_is_a_change(self):
        self.write("Hub", b"vault-1", 2)
        self.assertEqual(self.host.own[A][0]["attributes"]["type"], "base64")

    def test_an_entry_that_went_meanwhile_is_no_error(self):
        del self.host.vault[A]
        self.assertEqual(self.write("Hub", b"vault-1"), 0)
        self.assertEqual(self.host.own[A][1], b"vault-1")

    def test_delete_is_refused_with_a_reason(self):
        for call in (lambda: self.s.kw_remove_entry(self.h, "Passwords", "Hub", "app"), lambda: self.s.item_delete(self.s.wallet.collections["login"].items["a" * 32].path),
                     lambda: self.s.collection_delete(ts.BASE + "/collection/login")):
            with self.assertRaises(ts.Reply) as e:
                call()
            self.assertIn("AccessDenied", e.exception.name)
            self.assertIn("vault", e.exception.text)
        self.assertEqual(self.read("Hub"), "vault-1")

    def test_remove_folder_takes_only_own_items(self):
        self.write("Own", b"x")
        self.assertEqual(self.s.kw_remove_folder(self.h, "Passwords", "app"), (False,))
        self.assertEqual(self.host.own, {})
        self.assertEqual(self.read("Hub"), "vault-1")
        self.write("Own", b"x")
        self.s.kw_write(self.s.kw_wallet(self.h, "app"), "Mine", "k", b"x", 1)
        self.assertEqual(self.s.kw_remove_folder(self.h, "Mine", "app"), (True,))

    def test_own_items_come_first(self):
        self.host.own[C] = (meta("Passwords", "Hub"), b"older")
        self.s.follow(False, 2)
        self.assertEqual(self.read("Hub"), "older")
        self.assertEqual([i.hid[0] for i in self.s.wallet.search({"user": "Hub"})], ["c", "a"])

    def test_a_change_reaches_clients(self):
        self.bus.sent.clear()
        self.assertTrue(self.s.follow(False, 1))
        self.assertEqual(self.bus.sent, [])
        self.host.vault[C] = (meta("Site", "sam", shared=True), b"new")
        self.host.vault[A] = (meta("Passwords", "Hub", shared=True, modified=9), b"vault-2")
        del self.host.vault[B]
        self.assertTrue(self.s.follow(False, 2))
        names = {n for n, _ in self.bus.sent}
        self.assertLessEqual({"ItemCreated", "ItemChanged", "ItemDeleted", "CollectionChanged"}, names)
        self.assertIn(("folderUpdated", ("kdewallet", "Site")), self.bus.sent)
        self.assertIn(("folderUpdated", ("kdewallet", "Passwords")), self.bus.sent)
        self.assertIn(("folderListUpdated", ("kdewallet",)), self.bus.sent)
        self.assertEqual(self.read("Hub"), "vault-2")

    def test_a_failed_read_is_tried_again(self):
        self.host.vault[C] = (meta("Site", "sam", shared=True), b"new")
        self.host.fails = True
        self.assertFalse(self.s.follow(False, 2))
        self.assertEqual(self.read("Hub"), "vault-1")
        self.host.fails = False
        self.assertTrue(self.s.follow(False, 2))
        self.assertEqual(len(self.s.wallet.collections["login"].items), 3)
        self.s.follow(True, 3)
        self.host.fails = True
        self.assertFalse(self.s.follow(False, 4))
        self.host.fails = False
        self.assertTrue(self.s.follow(False, 4))

    def test_locked_gives_nothing(self):
        self.s.follow(True, 2)
        self.assertEqual(self.s.kw_open("kdewallet", "app", ":1.1"), -1)
        with self.assertRaises(ts.Reply) as e:
            self.read("Hub")
        self.assertIn("IsLocked", e.exception.name)
        self.assertEqual(self.host.own, {})

    def test_older_host(self):
        """No vault, and a number that rises only with the lock: nothing changes."""
        self.host.vault = {}
        self.s.follow(False, 2)
        self.write("k", b"v")
        self.assertEqual(self.s.kw_remove_entry(self.h, "Passwords", "k", "app"), (0,))
        self.assertEqual(self.host.own, {})


if __name__ == "__main__":
    unittest.main()
