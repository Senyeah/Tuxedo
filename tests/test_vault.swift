// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// The vault's rules: entries, the items Linux gets, the machine's own items, the lock and the generator. No Keychain.
@main
struct VaultTests {
    nonisolated(unsafe) static var failures = 0

    static func check(_ what: String, _ ok: @autoclosure () -> Bool, line: Int = #line) {
        if !ok() { failures += 1; fputs("FAIL line \(line): \(what)\n", stderr) }
    }

    static func uuid(_ n: Int) -> UUID { UUID(uuidString: String(format: "00000000-0000-4000-8000-%012x", n))! }
    static func day(_ n: Int) -> Date { Date(timeIntervalSince1970: Double(n) * 86_400) }
    static func entry(_ n: Int, _ title: String, _ user: String = "", _ site: String = "", linux: Bool = true) -> VaultEntry {
        VaultEntry(id: uuid(n), title: title, user: user, website: site, inLinux: linux, created: day(n))
    }

    static func main() {
        entries()
        sites()
        rules()
        ids()
        projection()
        conflicts()
        ownItems()
        drafts()
        lock()
        exposure()
        generator()
        names()
        if failures > 0 { fputs("test_vault: \(failures) checks failed\n", stderr); exit(1) }
        print("test_vault: ok")
    }

    static func entries() {
        let e = VaultEntry(id: uuid(1), title: "Mail", user: "sam", website: "mail.test", inLinux: false, created: day(1), modified: day(2))
        let data = try! JSONEncoder().encode(e)
        check("an entry comes back", VaultEntry.read(data, id: uuid(1)) == e)
        check("the account is the id, not the JSON", VaultEntry.read(data, id: uuid(9)).id == uuid(9) && !String(decoding: data, as: UTF8.self).lowercased().contains("0000-4000"))
        let odd = VaultEntry.read(Data(#"{"title":"Old","user":7,"future":[1]}"#.utf8), id: uuid(3))
        check("a wrong or missing field does not hide the entry", odd.title == "Old" && odd.user.isEmpty)
        check("no word on Linux: it stays in the app", !odd.inLinux)
        let broken = VaultEntry.read(Data("not json".utf8), id: uuid(4))
        check("broken metadata still lists, and stays in the app", broken.shownTitle == "No Name" && !broken.inLinux && VaultItems.project([broken]).isEmpty)
        check("the second line", entry(1, "A", "sam", "https://a.test/x").subtitle == "sam, a.test" && entry(1, "A").subtitle.isEmpty)

        let s = VaultSecret(password: "made-up-9", notes: "made-up-note")
        check("a secret comes back", (try? JSONDecoder().decode(VaultSecret.self, from: JSONEncoder().encode(s))) == s)
        var dumped = ""
        dump(s, to: &dumped)
        dump(WalletItem.Value.text("made-up-9"), to: &dumped)
        check("a secret never prints", !["\(s)", String(reflecting: s), String(describing: Optional(s)), dumped, "\(WalletItem.Value.text("made-up-9"))"].contains { $0.contains("made-up") })
    }

    static func sites() {
        check("a host alone is https", VaultSite("GitHub.com").map { [$0.scheme, $0.host] } == ["https", "github.com"] && VaultSite("github.com")?.port == nil)
        check("a path and a user are not the host", VaultSite("https://sam@github.com/login?a=b") == VaultSite("github.com"))
        check("scheme and port", VaultSite("sftp://nas.local:2222").map { "\($0.scheme) \($0.host) \($0.port ?? 0)" } == "sftp nas.local 2222")
        check("an IPv6 host has no brackets", VaultSite("http://[fe80::1]:8080")?.host == "fe80::1")
        check("no host", VaultSite("") == nil && VaultSite("  ") == nil && VaultSite("https://") == nil && VaultSite("my bank") == nil)
    }

    static func rules() {
        let good = VaultSecret(password: "p")
        check("a good entry", VaultRules.problem(entry(1, "A"), good) == nil)
        check("a title is needed", VaultRules.problem(entry(1, " \n"), good) == .noTitle)
        check("a password is needed", VaultRules.problem(entry(1, "A"), VaultSecret()) == .noPassword)
        check("a line break in the password", VaultRules.problem(entry(1, "A"), VaultSecret(password: "a\nb")) == .badCharacter)
        check("NUL in the password", VaultRules.problem(entry(1, "A"), VaultSecret(password: "a\0b")) == .badCharacter)
        check("spaces in a password stay", VaultRules.problem(entry(1, "A"), VaultSecret(password: " a b ")) == nil)
        check("too long", VaultRules.problem(entry(1, String(repeating: "x", count: 257)), good) == .tooLong
              && VaultRules.problem(entry(1, "A"), VaultSecret(password: String(repeating: "x", count: 4097))) == .tooLong)
        check("one line", VaultRules.cleaned(entry(1, " A\nB\0 ", "s\tam")).title == "A B" && VaultRules.cleaned(entry(1, "A", "s\tam")).user == "s am")

        let list = [entry(1, "GitHub", "sam", "github.com"), entry(2, "Bank"), entry(3, "Café Wi-Fi"), entry(4, "github", "alex")]
        check("sorted by title, then user", VaultRules.sorted(list).map(\.id) == [uuid(2), uuid(3), uuid(4), uuid(1)])
        check("search: title, user, website", VaultRules.search(list, "GITHUB sam").map(\.id) == [uuid(1)] && VaultRules.search(list, "github.com").map(\.id) == [uuid(1)])
        check("search: accents", VaultRules.search(list, "cafe").map(\.id) == [uuid(3)])
        check("search: nothing typed", VaultRules.search(list, " ").count == 4 && VaultRules.search(list, "zzz").isEmpty)
    }

    static func ids() {
        for form in VaultItem.Form.allCases {
            for id in [UUID(), UUID(), uuid(7)] {
                let text = VaultItems.id(id, form)
                let back = VaultItems.parse(text)
                check("an id says its entry and form", back?.entry == id && back?.form == form)
                // tux-secrets takes only these ids, and host/secrets.c at most 64 characters
                check("an id is one the guest reads", text.wholeMatch(of: #/i\.[a-z0-9_]{1,20}\.[0-9a-f]{32}/#) != nil && text.count <= 64)
            }
        }
        check("four ids for one entry", Set(VaultItem.Form.allCases.map { VaultItems.id(uuid(1), $0) }).count == 4)
        for bad in ["", "c.login", "i.other.00000000000040008000000000000001", "i.login.0000", "i.login.00000000000010008000000000000001", "i.login.zz000000000040008000000000000001"] {
            check("not a vault id: \(bad)", VaultItems.parse(bad) == nil)
        }
    }

    static func meta(_ i: VaultItem) -> [String: Any] { try! JSONSerialization.jsonObject(with: i.meta) as! [String: Any] }

    static func projection() {
        let list = [entry(1, "GitHub", "sam", "https://github.com/login"), entry(2, "Wi-Fi"), entry(3, "Private", "sam", "bank.test", linux: false),
                    entry(4, "NAS", "sam", "sftp://nas.local"), entry(5, "Admin", "root", "http://router.test:8080")]
        let items = VaultItems.project(list)
        func find(_ folder: String, _ key: String) -> VaultItem? { items.first { $0.folder == folder && $0.key == key } }

        // KWallet, as KF 6.14 keeps a password (secretserviceclient.cpp)
        check("Passwords has each entry under its title", ["GitHub", "Wi-Fi", "NAS", "Admin"].allSatisfy { find("Passwords", $0)?.attributes["type"] == "plaintext" })
        check("an entry that is not for Linux is not there", !items.contains { $0.entry == uuid(3) })
        // git-credential-libsecret.c, make_attr_list
        check("git's attributes", find("github.com", "sam")?.attributes == ["server": "github.com", "user": "sam", "protocol": "https", "xdg:schema": "org.git.Password"])
        check("a typed port is an attribute", find("router.test", "root")?.attributes["port"] == "8080" && find("router.test", "root")?.attributes["protocol"] == "http")
        // kpasswdserver.cpp, createCacheKey: port() is -1 with none
        check("KIO's key", find("Passwords", "sftp-nas.local:-1")?.attributes["type"] == "map" && find("Passwords", "sftp-sam@nas.local:-1")?.attributes["type"] == "map")
        check("KIO's key with a port", VaultItems.project([entry(1, "N", "", "smb://nas:445")]).contains { $0.key == "smb-nas:445" })
        check("no key for http, whose realm nobody typed", !items.contains { $0.key.hasPrefix("https-") || $0.key.hasPrefix("http-") })
        check("no user name: no item for the site", VaultItems.project([entry(1, "X", "", "x.test")]).count == 1)

        let m = meta(find("Passwords", "GitHub")!)
        check("the metadata is the guest's own form", m["label"] as? String == "GitHub (sam)" && m["content_type"] as? String == "text/plain"
              && (m["attributes"] as? [String: String])?["user"] == "GitHub" && m["created"] as? Int == 86_400)
        check("the guest is told it is shared", m["shared"] as? Bool == true)
        check("the metadata names no secret field", Set(m.keys) == ["label", "attributes", "content_type", "created", "modified", "shared"])

        let s = VaultSecret(password: "p\"ä/1", notes: "made-up-note")
        check("a password as it is", VaultItems.value(.password, list[0], s) == Data("p\"ä/1".utf8) && VaultItems.value(.network, list[0], s) == Data("p\"ä/1".utf8))
        let map = try? JSONSerialization.jsonObject(with: VaultItems.value(.kio, list[3], s)) as? [String: String]
        check("KIO's map", map == ["login": "sam", "password": "p\"ä/1"])
        for f in VaultItem.Form.allCases { check("notes stay in the app", !String(decoding: VaultItems.value(f, list[0], s), as: UTF8.self).contains("made-up-note")) }

        var changed = list[0]
        changed.modified = day(50)
        check("a new password changes the metadata, so a running guest hears of it", VaultItems.project([changed])[0].meta != VaultItems.project([list[0]])[0].meta)
    }

    static func names() {
        let two = [entry(2, "GitHub", "work"), entry(1, "GitHub", "sam"), entry(3, "GitHub", "work"), entry(4, "GitHub"), entry(5, "GitHub (work)")]
        let n = VaultItems.names(two)
        check("the oldest keeps the plain title", n[uuid(1)] == "GitHub")
        check("then the user name, then a number", n[uuid(2)] == "GitHub (work)" && n[uuid(3)] == "GitHub (work) 2" && n[uuid(4)] == "GitHub 2" && n[uuid(5)] == "GitHub (work) 3")
        check("every key once", Set(n.values).count == two.count)
        let keys = VaultItems.project(two).map { VaultItems.Key(folder: $0.folder, key: $0.key) }
        check("no two items have one key", Set(keys).count == keys.count)
        let same = VaultItems.project([entry(1, "A", "sam", "x.test"), entry(2, "B", "sam", "x.test")])
        check("one site and user twice: the oldest", same.filter { $0.folder == "x.test" }.map(\.entry) == [uuid(1)] && same.count == 3)
        check("the order of the list does not matter", VaultItems.project(two).map(\.id) == VaultItems.project(two.reversed()).map(\.id))
    }

    static func item(_ id: String, _ label: String, _ attributes: [String: String]) -> WalletItem {
        WalletItem(id: id, meta: try! JSONSerialization.data(withJSONObject: ["label": label, "attributes": attributes]))!
    }

    static func conflicts() {
        let list = [entry(1, "GitHub", "sam", "github.com"), entry(2, "Mail")]
        let own: Set<VaultItems.Key> = [.init(folder: "Passwords", key: "GitHub"), .init(folder: "Passwords", key: "Other")]
        let items = VaultItems.project(list, own: own)
        check("the machine's own item keeps its place", !items.contains { $0.key == "GitHub" })
        check("the rest shows", items.contains { $0.key == "Mail" } && items.contains { $0.folder == "github.com" })
        check("no own items: all show", VaultItems.project(list).count == 3)

        let copy = item(VaultItems.id(uuid(1), .password), "GitHub", ["server": "Passwords", "user": "GitHub", "type": "plaintext"])
        check("a copy that Linux made is of its entry", copy.hides(list) == uuid(1))
        check("a renamed copy too", item(VaultItems.id(uuid(1), .password), "x", ["server": "Passwords", "user": "Renamed", "type": "plaintext"]).hides(list) == uuid(1))
        check("an older item with the same key", item("i.login.0123456789abcdef0123456789abcdef", "", ["server": "Passwords", "user": "Mail", "type": "plaintext"]).hides(list) == uuid(2))
        check("another item is not", item("i.login.0123456789abcdef0123456789abcdef", "", ["server": "Passwords", "user": "Else", "type": "plaintext"]).hides(list) == nil)
        check("another wallet's item is not", item("i.other.0123456789abcdef0123456789abcdef", "", ["server": "Passwords", "user": "Mail", "type": "plaintext"]).hides(list) == nil)
        check("a deleted entry leaves an item of the machine's own", copy.hides([list[1]]) == nil)
    }

    static func ownItems() {
        check("a collection's record is not an item", WalletItem(id: "c.login", meta: Data("{}".utf8)) == nil)
        let kw = item("i.login.1", "Passwords/router", ["server": "Passwords", "user": "router", "type": "plaintext"])
        check("a KWallet item: key and folder", kw.title == "router" && kw.subtitle == "Passwords")
        let ss = item("i.login.2", "Chrome Safe Storage", ["application": "chrome"])
        check("a Secret Service item: label and program", ss.title == "Chrome Safe Storage" && ss.subtitle == "chrome")
        check("unreadable metadata still lists", WalletItem(id: "i.login.3", meta: Data("x".utf8))?.title == "No Name")
        check("text", kw.value(Data("pw".utf8)) == .text("pw"))
        let map = item("i.login.4", "", ["server": "Maps", "user": "m", "type": "map"])
        check("a map", map.value(Data(#"{"password":"p","login":"sam"}"#.utf8)) == .fields([.init(name: "login", value: "sam"), .init(name: "password", value: "p")]))
        check("binary", item("i.login.5", "", ["type": "base64"]).value(Data("AAEC".utf8)) == .binary(3) && ss.value(Data([0xff, 0xfe])) == .binary(2))
    }

    static func drafts() {
        func draft(_ i: WalletItem, _ v: String) -> [String]? { i.draft(i.value(Data(v.utf8))).map { [$0.0.title, $0.0.user, $0.0.website, $0.1.password] } }
        check("a KWallet password", draft(item("i.login.1", "Passwords/router", ["server": "Passwords", "user": "router", "type": "plaintext"]), "pw") == ["router", "", "", "pw"])
        check("KIO's entry", draft(item("i.login.1", "", ["server": "Passwords", "user": "sftp-sam@nas.local:2222", "type": "map"]), #"{"login":"sam","password":"p"}"#) == ["nas.local", "sam", "sftp://nas.local:2222", "p"])
        check("KIO's http entry", draft(item("i.login.1", "", ["server": "Passwords", "user": "https-x.test:-1-My Realm", "type": "map"]), #"{"login":"sam","password":"p"}"#) == ["x.test", "sam", "https://x.test", "p"])
        check("git's item", draft(item("i.login.1", "Git: https://github.com/", ["server": "github.com", "user": "sam", "protocol": "https", "xdg:schema": "org.git.Password"]), "tok") == ["github.com", "sam", "https://github.com", "tok"])
        check("another program's item", draft(item("i.login.1", "Mail", ["username": "sam"]), "pw") == ["Mail", "sam", "", "pw"])
        let binary = item("i.login.1", "", ["type": "base64"])
        check("no draft of binary data", binary.draft(binary.value(Data("AAEC".utf8))) == nil)
        let map = item("i.login.1", "", ["server": "M", "user": "m", "type": "map"])
        check("no draft of a map with no password", map.draft(map.value(Data(#"{"a":"b"}"#.utf8))) == nil)
        // What the vault gives, copied back, is the same credential.
        let e = entry(1, "NAS", "sam", "sftp://nas.local:2222")
        let kio = VaultItems.project([e]).first { $0.form == .kio }!
        let back = WalletItem(id: kio.id, meta: kio.meta)!
        check("there and back", draft(back, String(decoding: VaultItems.value(.kio, e, VaultSecret(password: "p")), as: UTF8.self)) == ["nas.local", "sam", "sftp://nas.local:2222", "p"])
    }

    static func lock() {
        var l = VaultLock()
        check("it starts locked", l.phase == .locked && l.covers(active: true) && l.asksByItself)
        let first = l.ask()!
        check("one check at a time", l.phase == .checking && l.ask() == nil && l.covers(active: true))
        l.checked(first, passed: true)
        check("open after a pass", l.isOpen && !l.covers(active: true) && l.ask() == nil)
        check("the app switcher sees the cover", l.covers(active: false))
        l.leave()
        check("the background locks it, and the return asks", l.phase == .locked && l.covers(active: true) && l.asksByItself)
        let second = l.ask()!
        l.checked(first, passed: true)
        check("an old answer does not open it", l.phase == .checking)
        l.leave() // away while the check is up
        l.checked(second, passed: true)
        check("an answer after the app left does not open it", l.phase == .locked)
        let third = l.ask()!
        l.checked(third, passed: false)
        check("a refusal stays closed and does not ask by itself", l.phase == .refused && l.covers(active: true) && !l.asksByItself)
        l.leave()
        check("also after a trip to the background", l.phase == .refused)
        let fourth = l.ask()!
        l.checked(fourth, passed: true)
        check("the button asks again", l.isOpen)
        l.leave(closed: true)
        check("closing the vault locks it", l.phase == .locked)
        l.checked(l.ask()!, passed: false)
        l.leave(closed: true)
        check("a new opening asks, also after a refusal", l.asksByItself)
        check("while the app's approval holds, it opens with no check", l.ask(approved: true) == nil && l.isOpen)
        l.leave()
        check("the background still takes the entries away", l.phase == .locked)
        l.checked(l.ask()!, passed: false)
        check("the button opens it after a pass elsewhere", l.ask(approved: true) == nil && l.isOpen)
        l.leave()
        let checking = l.ask()!
        check("an approval does not answer a check that is up", l.ask(approved: true) == nil && l.phase == .checking)
        l.checked(checking, passed: true)
    }

    static func exposure() {
        check("open session, protected device: on when the switch is missing", VaultExposure.allowed(checked: true, deviceProtected: true, shares: nil))
        check("the switch on", VaultExposure.allowed(checked: true, deviceProtected: true, shares: true))
        check("the switch off", !VaultExposure.allowed(checked: true, deviceProtected: true, shares: false))
        check("no check has passed", !VaultExposure.allowed(checked: false, deviceProtected: true, shares: nil))
        check("no Face ID and no passcode", !VaultExposure.allowed(checked: true, deviceProtected: false, shares: true))

        // What `checked` means at each point of a session.
        var g = SessionGate()
        check("closed", !g.checked)
        guard case .check(let t) = g.ask() else { return check("a check is shown", false) }
        check("while the check is up", !g.checked)
        g.checked(t, passed: false)
        check("refused", !g.checked)
        guard case .check(let u) = g.ask() else { return check("a second check is shown", false) }
        g.checked(u, passed: true)
        check("passed", g.checked)
        g.leave(deviceLocking: true)
        check("the device locks", !g.checked)
        _ = g.ask(approved: true)
        check("the app's approval counts, as for the session", g.checked)
        g.leave(approved: false)
        check("the approval ends", !g.checked)
        _ = g.ask(approved: true)
        g.end()
        check("the machine stopped", !g.checked)
        var test = SessionGate(check: .skippedForTest)
        _ = test.ask()
        test.unlockForTest()
        check("a test that skips Face ID opens the wallet, not the vault", test.secretsUnlocked && !test.checked)

        check("1Password: on when the switch is missing", VaultExposure.approves1Password(exposed: true, unlocks: nil))
        check("1Password: the switch off", !VaultExposure.approves1Password(exposed: true, unlocks: false))
        check("1Password: never without the vault", !VaultExposure.approves1Password(exposed: false, unlocks: true))
        let lines = [true, false].flatMap { s in [nil, .system, .unregistered, .flatpak].map { OnePasswordText.subtitle(shares: s, install: $0) } }
        check("1Password: one short line for each state", Set(lines).count == 4 && lines.allSatisfy { $0.count < 75 })
    }

    struct Fixed: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 { // splitmix64
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    static func generator() {
        for recipe in [PasswordRecipe(), PasswordRecipe(length: 8), PasswordRecipe(length: 64), PasswordRecipe(length: 12, digits: false, symbols: false), PasswordRecipe(length: 8, digits: true, symbols: false)] {
            for _ in 0..<200 {
                let p = recipe.make()
                check("length", p.count == recipe.length)
                check("letters", p.contains { PasswordRecipe.small.contains($0) } && p.contains { PasswordRecipe.big.contains($0) })
                check("digits as asked", p.contains { PasswordRecipe.digit.contains($0) } == recipe.digits)
                check("symbols as asked", p.contains { PasswordRecipe.symbol.contains($0) } == recipe.symbols)
                check("no letters that look alike", !p.contains { "lIO01".contains($0) })
                check("Linux can use it", VaultRules.problem(entry(1, "A"), VaultSecret(password: p)) == nil)
            }
        }
        check("the length has limits", PasswordRecipe(length: 1).make().count == 8 && PasswordRecipe(length: 999).make().count == 64)
        var a = Fixed(state: 1), b = Fixed(state: 1), c = Fixed(state: 2)
        let r = PasswordRecipe()
        let x = r.make(using: &a)
        check("the generator is the only source", x == r.make(using: &b) && x != r.make(using: &c) && x != r.make(using: &a))
        check("no two alike", Set((0..<500).map { _ in r.make() }).count == 500)
    }
}
