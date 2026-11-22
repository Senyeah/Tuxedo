// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// The built-in catalogue address, the override rule, the saved list and the failure kinds. Pure, no network.
@main
struct CatalogueSourceTests {
    nonisolated(unsafe) static var failures = 0
    nonisolated(unsafe) static var checks = 0

    static func check(_ ok: @autoclosure () -> Bool, _ what: String, line: Int = #line) {
        checks += 1
        if !ok() { failures += 1; fputs("FAIL line \(line): \(what)\n", stderr) }
    }

    static let builtIn = CatalogueSource.builtIn
    static let now = Date(timeIntervalSince1970: 1_800_000_000)

    /// tests/fixtures/linux-images.live-23112026.json: what the built-in address answered on 23/11/2026.
    static var live: Data {
        let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("fixtures")
        return try! Data(contentsOf: dir.appendingPathComponent("linux-images.live-23112026.json"))
    }

    static func json(format: String? = nil, images: String) -> Data {
        Data("{\(format.map { "\"format\":\($0)," } ?? "")\"images\":[\(images)]}".utf8)
    }

    static func entry(id: String = "x", extra: String = "") -> String {
        """
        {"id":"\(id)","name":"N","version":"1","kind":"console","diskURL":"d.lzfse","diskBytes":10,"diskSHA256":"00","unpackedBytes":20,
         "logicalBytes":30,"firmwareURL":"f.bin","firmwareBytes":5,"firmwareSHA256":"00","guestUser":"tux"\(extra)}
        """
    }

    static func main() {
        // The address is the one the owner named.
        check(builtIn.absoluteString == "https://walkies.site/tux-linux-catalogue/linux-images.json", "built-in address")

        // Override rule: empty or missing, junk, and the built-in address (any spelling) all mean the built-in one.
        for text in [nil, "", "   ", "\n", "not a url", "walkies.site", "ftp://example.com/x.json", "file:///tmp/x.json", "https://", "http:///x"] as [String?] {
            check(CatalogueSource.override(from: text) == nil, "no override for \(text ?? "nil")")
        }
        for same in [builtIn.absoluteString, "  \(builtIn.absoluteString)\n", "HTTPS://WALKIES.SITE/tux-linux-catalogue/linux-images.json",
                     "https://walkies.site:443/tux-linux-catalogue/linux-images.json", "https://walkies.site/tux-linux-catalogue/linux-images.json#x"] {
            check(CatalogueSource.override(from: same) == nil, "built-in spelled \(same) is not an override")
        }
        check(CatalogueSource.override(from: "https://walkies.site/tux-linux-catalogue/linux-images.json?x=1") != nil, "a different query is another address")
        check(CatalogueSource.override(from: "https://walkies.site/other/linux-images.json") != nil, "another path is an override")
        let lan = CatalogueSource.override(from: " http://192.168.1.5:8000/linux-images.json ")
        check(lan?.absoluteString == "http://192.168.1.5:8000/linux-images.json", "an old typed LAN address stays an override, trimmed")
        check(CatalogueSource.same(URL(string: "https://a.example/x/")!, URL(string: "https://A.example/x")!), "trailing slash and host case")
        check(!CatalogueSource.same(URL(string: "https://a.example/x")!, URL(string: "http://a.example/x")!), "scheme matters")

        // The live file: both entries, relative URLs resolved against the built-in address.
        let images = try! LinuxCatalogue.decode(live, base: builtIn)
        check(images.map(\.id) == ["debian-console", "debian-desktop"], "live ids")
        check(images.allSatisfy { $0.guestUser == "tux" && $0.minBuild == 103 }, "live guestUser and minBuild")
        check(images[0].diskURL.absoluteString == "https://walkies.site/tux-linux-catalogue/debian-console-20261115.hvsparse.lzfse", "live relative disk URL")
        check(images[1].firmwareURL.absoluteString == "https://walkies.site/tux-linux-catalogue/u-boot-7b9486aed668.bin", "live relative firmware URL")
        check(images.allSatisfy { $0.touch == nil && $0.reservedUsers == nil }, "live file has neither optional field yet")
        check(LinuxCatalogue.offered(images).count == 2, "both live entries are offered")
        check(!LinuxCatalogue.allNeedNewerApp(images, appBuild: 103) && LinuxCatalogue.allNeedNewerApp(images, appBuild: 102), "minBuild 103 against builds")

        // Fresh fetch: the list, and a cache for it.
        let fresh = CatalogueResolve.resolve(.success(live), source: builtIn, saved: nil, now: now)
        if case .success(let o) = fresh.result { check(o.images.count == 2 && o.saved == nil && o.note == nil && o.source == builtIn, "fresh outcome") } else { check(false, "fresh fetch") }
        check(fresh.newCache?.source == builtIn.absoluteString && fresh.newCache?.savedAt == now && fresh.newCache?.json == live, "cache of a fresh list")
        let cache = fresh.newCache!

        // Cache file round trip, with its date.
        let again = CatalogueCache.decoded(cache.encoded()!)
        check(again == cache, "cache survives encode and decode")
        check(CatalogueCache.decoded(Data("junk".utf8)) == nil, "a corrupt cache file reads as none")

        // Each failure that may use the saved list does, with its date; the offline one carries the note.
        let cases: [(CatalogueFailure, CatalogueFailure.Kind)] = [
            (CatalogueFailure.transport(URLError(.notConnectedToInternet)), .offline),
            (CatalogueFailure.transport(URLError(.timedOut)), .offline),
            (CatalogueFailure.transport(URLError(.cannotFindHost)), .offline),
            (CatalogueFailure.transport(URLError(.networkConnectionLost)), .offline),
            (CatalogueFailure.status(503), .serverError),
            (CatalogueFailure.status(404), .serverError),
            (CatalogueFailure.transport(URLError(.secureConnectionFailed)), .serverError),
            (CatalogueFailure.transport(URLError(.cannotParseResponse)), .badData)]
        for (f, kind) in cases {
            check(f.kind == kind, "classified \(f.detail) as \(f.kind)")
            let r = CatalogueResolve.resolve(.failure(f), source: builtIn, saved: cache, now: now.addingTimeInterval(86400))
            if case .success(let o) = r.result {
                check(o.images.count == 2 && o.saved == .init(at: now, because: kind), "saved list stands in for \(kind)")
                check((o.note != nil) == (kind == .offline), "the offline note only for offline")
            } else { check(false, "no saved list for \(kind)") }
            check(r.newCache == nil, "a failure never rewrites the cache")
            let none = CatalogueResolve.resolve(.failure(f), source: builtIn, saved: nil, now: now)
            if case .failure(let e) = none.result { check(e.kind == kind, "failure without cache keeps its kind") } else { check(false, "failure without cache") }
        }

        // Only a 200 answer carries a list.
        for code in [0, 204, 301, 304, 400, 404, 429, 500, 503] {
            if case .failure(let e) = LinuxCatalogue.answer(live, status: code) { check(e.kind == .serverError, "status \(code)") } else { check(false, "status \(code) must fail") }
        }
        check((try? LinuxCatalogue.answer(live, status: 200).get()) == live, "status 200 passes the body")

        // Bad data in a 200 answer (a captive portal page) uses the saved list too; the cache keeps the old good bytes.
        let portal = CatalogueResolve.resolve(.success(Data("<html>Log in to Wi-Fi</html>".utf8)), source: builtIn, saved: cache, now: now)
        if case .success(let o) = portal.result { check(o.saved?.because == .badData, "portal page") } else { check(false, "portal page") }
        check(portal.newCache == nil, "bad data does not replace the cache")

        // An empty list and a newer format are not hidden by the saved list.
        let empty = CatalogueResolve.resolve(.success(json(images: "")), source: builtIn, saved: cache, now: now)
        if case .failure(let e) = empty.result { check(e.kind == .empty, "empty list") } else { check(false, "empty list must show") }
        check(empty.newCache == nil, "an empty list is not cached")
        let newer = CatalogueResolve.resolve(.success(json(format: "2", images: entry())), source: builtIn, saved: cache, now: now)
        if case .failure(let e) = newer.result { check(e.kind == .needsNewerApp, "newer format") } else { check(false, "newer format must show") }
        check(newer.newCache == nil, "a newer format is not cached")

        // Format: missing and 1 read; above reads as newer; not a number is bad data.
        check((try? LinuxCatalogue.decode(json(images: entry()), base: builtIn))?.count == 1, "no format")
        check((try? LinuxCatalogue.decode(json(format: "1", images: entry()), base: builtIn))?.count == 1, "format 1")
        for bad in ["\"two\"", "0", "-1", "1.5", "null"] {
            if case .failure(let e) = LinuxCatalogue.parse(json(format: bad, images: entry()), base: builtIn) { check(e.kind == .badData, "format \(bad)") } else { check(false, "format \(bad) must fail") }
        }

        // Bad data kinds.
        for (name, data) in [("not json", Data("nope".utf8)), ("no images", Data("{\"a\":1}".utf8)), ("array", Data("[]".utf8)),
                             ("half entry", json(images: "{\"id\":\"x\"}")), ("empty body", Data())] {
            if case .failure(let e) = LinuxCatalogue.parse(data, base: builtIn) { check(e.kind == .badData, "\(name) is bad data") } else { check(false, "\(name) must fail") }
        }
        let huge = Data(count: LinuxCatalogue.maxCatalogueBytes + 1)
        if case .failure(let e) = LinuxCatalogue.parse(huge, base: builtIn) { check(e.kind == .badData, "oversize body") } else { check(false, "oversize") }

        // The cache is for one address: an override does not use the built-in list, and a changed override does not use another's.
        let override = URL(string: "http://192.168.1.5:8000/linux-images.json")!
        let other = CatalogueResolve.resolve(.failure(CatalogueFailure.transport(URLError(.notConnectedToInternet))), source: override, saved: cache, now: now)
        if case .failure(let e) = other.result { check(e.kind == .offline, "no saved list across addresses") } else { check(false, "cache must not cross addresses") }
        check(CatalogueResolve.savedList(cache, source: builtIn, because: .offline) != nil, "saved list for its own address")
        check(CatalogueResolve.savedList(cache, source: override, because: .offline) == nil, "saved list is not for the override")
        // a value equal to the built-in one is the built-in one: it uses the built-in cache
        let typedSame = CatalogueSource.override(from: builtIn.absoluteString) ?? builtIn
        check(CatalogueResolve.savedList(cache, source: typedSame, because: .offline) != nil, "a typed built-in address uses the built-in cache")

        // A saved list that no longer reads (rules got stricter, file damaged) is not used.
        var damaged = cache
        damaged.json = Data("{\"images\":[{\"id\":\"../x\"}]}".utf8)
        let r = CatalogueResolve.resolve(.failure(CatalogueFailure.status(500)), source: builtIn, saved: damaged, now: now)
        if case .failure(let e) = r.result { check(e.kind == .serverError, "a damaged cache is ignored") } else { check(false, "damaged cache used") }

        // A good fetch replaces an old cache, with the new date.
        let later = now.addingTimeInterval(3600)
        let refreshed = CatalogueResolve.resolve(.success(live), source: builtIn, saved: cache, now: later)
        check(refreshed.newCache?.savedAt == later, "new date on a good fetch")

        // Optional fields: read when well formed, ignored when not; the rest of the list survives.
        let both = try! LinuxCatalogue.decode(json(images: entry(extra: ",\"reservedUsers\":[\"tux\",\"admin\"],\"touch\":true")), base: builtIn)
        check(both[0].reservedUsers == ["tux", "admin"] && both[0].touch == true, "reservedUsers and touch read")
        let junk = try! LinuxCatalogue.decode(json(images: entry(extra: ",\"reservedUsers\":\"tux\",\"touch\":\"yes\"")), base: builtIn)
        check(junk.count == 1 && junk[0].reservedUsers == nil && junk[0].touch == nil, "malformed optional fields are dropped")
        let mixed = try! LinuxCatalogue.decode(json(images: entry(extra: ",\"reservedUsers\":[\"tux\",3]")), base: builtIn)
        check(mixed[0].reservedUsers == nil, "a list with a non-text member is dropped")
        let plain = try! LinuxCatalogue.decode(json(images: entry()), base: builtIn)
        check(plain[0].reservedUsers == nil && plain[0].touch == nil, "absent optional fields stay nil")

        // Henge entries are not offered; an all-newer list is told apart.
        let mix = try! LinuxCatalogue.decode(json(images: entry(id: "a") + "," + entry(id: "b").replacingOccurrences(of: ",\"guestUser\":\"tux\"", with: "")), base: builtIn)
        check(mix.count == 2 && LinuxCatalogue.offered(mix).map(\.id) == ["a"], "an entry with no guestUser is not offered")

        // One text for each kind, none empty, the pair that the design gives.
        check(Set(CatalogueFailure.Kind.allCases.map(\.message)).count == 4, "four texts for five kinds: bad data and server error read the same")
        check(CatalogueFailure.Kind.allCases.allSatisfy { !$0.title.isEmpty && !$0.hint.isEmpty }, "texts are not empty")
        check(CatalogueFailure.Kind.needsNewerApp.message == "These systems need a newer Tuxedo. Update Tuxedo in the App Store.", "newer text")
        check(CatalogueFailure.Kind.offline.message == "Tuxedo cannot load the list of systems. Check your internet connection.", "offline text")
        check(CatalogueFailure.Kind.empty.message == "No system is available now. Try again later.", "empty text")
        check(CatalogueFailure.Kind.serverError.message == CatalogueFailure.Kind.badData.message, "same text for server error and bad data")
        check(CatalogueFailure(.offline, detail: "x").localizedDescription == CatalogueFailure.Kind.offline.message, "localizedDescription is the text")

        // The disk store: write, read back, a missing file is none, no leftover temp file.
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("cat-\(UUID().uuidString)/Linux catalogue cache.json")
        check(CatalogueStore.read(tmp) == nil, "no file is none")
        CatalogueStore.write(cache, to: tmp)
        check(CatalogueStore.read(tmp) == cache, "store round trip")
        try? FileManager.default.removeItem(at: tmp.deletingLastPathComponent())

        if failures > 0 { fputs("test_catalogue_source: \(failures) of \(checks) checks failed\n", stderr); exit(1) }
        print("test_catalogue_source: ok (\(checks) checks)")
    }
}
