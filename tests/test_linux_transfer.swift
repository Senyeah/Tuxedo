// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// The download rules (pure) and LinuxTransfer against a local server that answers Range, as tools/linux/serve.sh does.
/// The session is an ordinary one: a background session needs an app. What only a device can show is in the report.
@main
struct LinuxTransferTests {
    nonisolated(unsafe) static var failures = 0
    nonisolated(unsafe) static var checks = 0

    static func check(_ ok: @autoclosure () -> Bool, _ what: String, line: Int = #line) {
        checks += 1
        if !ok() { failures += 1; fputs("FAIL line \(line): \(what)\n", stderr) }
    }

    static func acheck(_ ok: @autoclosure () async -> Bool, _ what: String, line: Int = #line) async {
        checks += 1
        if !(await ok()) { failures += 1; fputs("FAIL line \(line): \(what)\n", stderr) }
    }

    final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var all: [String: [LinuxTransfer.Event]] = [:]

        func add(_ image: String, _ e: LinuxTransfer.Event) {
            if ProcessInfo.processInfo.environment["TT_DEBUG"] != nil { fputs("\(image) \(e)\n", stderr) }
            lock.lock(); all[image, default: []].append(e); lock.unlock()
        }
        /// The tests name an image by its id; its key adds the version.
        private func key(_ id: String) -> String { id.contains("@") ? id : id + "@1" }
        func events(_ image: String) -> [LinuxTransfer.Event] { lock.lock(); defer { lock.unlock() }; return all[key(image)] ?? [] }
        func clear(_ image: String) { lock.lock(); all[key(image)] = []; lock.unlock() }

        func last(_ image: String) -> LinuxTransfer.Event? { events(image).last }

        /// The first terminal event, or nil after the timeout.
        func waitTerminal(_ image: String, from index: Int = 0, timeout: Double = 20) async -> LinuxTransfer.Event? {
            let end = Date().addingTimeInterval(timeout)
            while Date() < end {
                if let e = events(image).dropFirst(index).first(where: { Self.isTerminal($0) }) { return e }
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
            return nil
        }

        func waitProgress(_ image: String, atLeast bytes: Int64, timeout: Double = 20) async -> Bool {
            let end = Date().addingTimeInterval(timeout)
            while Date() < end {
                for case .progress(let n) in events(image) where n >= bytes { return true }
                try? await Task.sleep(nanoseconds: 5_000_000)
            }
            return false
        }

        static func isTerminal(_ e: LinuxTransfer.Event) -> Bool {
            switch e { case .ready, .failed, .stopped: return true; default: return false }
        }
    }

    static func main() async throws {
        judgeTests()
        try appendTests()
        try await transferTests()
        print("linux transfer: \(checks) checks, \(failures) failed")
        if failures > 0 { exit(1) }
    }

    // MARK: pure

    static func judgeTests() {
        let r = RangedDownload.Request(start: 100, end: 199)
        check(r.header == "bytes=100-199" && r.length == 100, "header")
        check(RangedDownload.nextRequest(have: 0, total: 250, segment: 100) == .init(start: 0, end: 99), "first part")
        check(RangedDownload.nextRequest(have: 200, total: 250, segment: 100) == .init(start: 200, end: 249), "last part is shorter")
        check(RangedDownload.nextRequest(have: 250, total: 250, segment: 100) == nil, "whole")
        check(RangedDownload.nextRequest(have: 300, total: 250, segment: 100) == nil, "more than whole")
        check(RangedDownload.nextRequest(have: 0, total: 0, segment: 100) == nil, "no size")

        func judge(_ status: Int, _ range: String?, _ body: Int64) -> RangedDownload.Verdict {
            RangedDownload.judge(status: status, contentRange: range, bodyBytes: body, request: r, total: 1000)
        }
        check(judge(206, "bytes 100-199/1000", 100) == .append, "good part")
        check(judge(206, "bytes 100-149/1000", 50) == .append, "a shorter part from the start is fine")
        check(judge(206, "bytes 100-199/*", 100) == .append, "unknown total is fine")
        for (what, v) in [("wrong start", judge(206, "bytes 0-99/1000", 100)), ("past the request", judge(206, "bytes 100-299/1000", 200)),
                          ("no header", judge(206, nil, 100)), ("garbage header", judge(206, "bytes x-y/z", 100)),
                          ("end before start", judge(206, "bytes 100-99/1000", 0))] {
            if case .refused(let f) = v { check(f.kind == .serverStopped, "\(what) is a stopped server") } else { check(false, "\(what) was accepted") }
        }
        for (what, v) in [("body short", judge(206, "bytes 100-199/1000", 60)), ("body long", judge(206, "bytes 100-199/1000", 101))] {
            if case .retry = v { check(true, "") } else { check(false, "\(what) is a passing trouble: \(v)") }
        }
        if case .refused(let f) = judge(206, "bytes 100-199/999", 100) { check(f.kind == .damaged, "another total") } else { check(false, "another total accepted") }
        check(judge(200, nil, 1000) == .replace, "the whole file")
        if case .refused(let f) = judge(200, nil, 999) { check(f.kind == .damaged, "a whole file of the wrong size") } else { check(false, "wrong whole accepted") }
        check(judge(404, nil, 10) == .refused(InstallFailure(.notFound)), "404")
        for status in [408, 429, 500, 503, 599] {
            if case .retry(let why) = judge(status, nil, 10) { check(why.contains("\(status)"), "status \(status) names itself") } else { check(false, "\(status) is a passing trouble") }
        }
        if case .refused(let f) = judge(403, nil, 10) { check(f.kind == .serverStopped && f.detail?.contains("403") == true, "403 is a refusal") } else { check(false, "403 accepted") }
        let sameFile = RangedDownload.judge(status: 200, contentRange: nil, bodyBytes: 1000, request: r, total: 1000, hadValidator: true)
        if case .refused(let f) = sameFile { check(f.kind == .damaged, "a whole file after a validator was sent: the file changed") } else { check(false, "changed file accepted") }
        check(RangedDownload.judge(status: 200, contentRange: nil, bodyBytes: 1000, request: .init(start: 0, end: 99), total: 1000, hadValidator: true) == .replace, "a whole file for the first part is fine")
        if case .refused(let f) = judge(416, nil, 0) { check(f.kind == .serverStopped, "416") } else { check(false, "416 accepted") }
    }

    static func appendTests() throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("test_linux_transfer_append-\(UUID().uuidString)")
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmp) }
        let part = tmp.appendingPathComponent("p.part")
        let body = tmp.appendingPathComponent("body")
        try Data(repeating: 7, count: 100).write(to: body)
        let first = try RangedDownload.append(body, to: part, at: 0)
        let second = try RangedDownload.append(body, to: part, at: 100)
        let again = try RangedDownload.append(body, to: part, at: 100)
        let cut = try RangedDownload.append(body, to: part, at: 50)
        check(first == 100, "new part file")
        check(second == 200, "second part")
        check(again == 200, "the same part again is not added twice")
        check(cut == 150, "a part file longer than expected is cut first")
        let missing = tmp.appendingPathComponent("nope")
        do { _ = try RangedDownload.append(missing, to: part, at: 0); check(false, "a missing body is an error") } catch { check(error is InstallFailure, "a failure value") }
    }

    // MARK: against a server

    static func server(_ www: URL, log: URL) throws -> (Process, Int) {
        let py = """
        import http.server, re, os, sys, time
        www, logf = sys.argv[1], sys.argv[2]
        seen = {}
        class H(http.server.BaseHTTPRequestHandler):
            def log_message(self, *a): pass
            def do_GET(self):
                mode, _, name = self.path.lstrip('/').partition('/')
                rng = self.headers.get('Range', '')
                open(logf, 'a').write('%s %s %s\\n' % (mode, name, rng))
                key = (mode, name); n = seen.get(key, 0) + 1; seen[key] = n
                rkey = (mode, name, rng); rn = seen.get(rkey, 0) + 1; seen[rkey] = rn
                p = os.path.join(www, name)
                if mode == 'missing' or not os.path.exists(p):
                    self.send_response(404); self.send_header('Content-Length', '0'); self.end_headers(); return
                if mode == 'busy' and n <= 2:
                    self.send_response(503); self.send_header('Content-Length', '0'); self.end_headers(); return
                d = open(p, 'rb').read()
                etag = '"v1"'
                if mode == 'flip' and n >= 2:
                    etag = '"v2"'; d = bytes(x ^ 1 for x in d)
                ir = self.headers.get('If-Range')
                if ir and ir != etag: rng = ''
                m = re.fullmatch(r'bytes=(\\d+)-(\\d+)?', rng)
                if m and mode != 'norange':
                    s = int(m.group(1)); e = min(int(m.group(2)) if m.group(2) else len(d) - 1, len(d) - 1)
                    if mode == 'badrange': s = max(s - 1, 0)
                    self.send_response(206)
                    self.send_header('Content-Range', 'bytes %d-%d/%d' % (s, e, len(d))); d = d[s:e + 1]
                else:
                    self.send_response(200)
                self.send_header('ETag', etag)
                self.send_header('Content-Length', str(len(d))); self.end_headers()
                try:
                    if mode == 'alwaysdrop' or (mode == 'drop' and rn == 1):
                        self.wfile.write(d[:len(d) // 2]); self.wfile.flush(); self.close_connection = True; return
                    if mode == 'slow':
                        for i in range(0, len(d), 16384):
                            self.wfile.write(d[i:i + 16384]); self.wfile.flush(); time.sleep(0.02)
                    else:
                        self.wfile.write(d)
                except Exception:
                    pass
        s = http.server.ThreadingHTTPServer(('127.0.0.1', 0), H)
        print(s.server_address[1], flush=True)
        s.serve_forever()
        """
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        proc.arguments = ["python3", "-c", py, www.path, log.path]
        let pipe = Pipe()
        proc.standardOutput = pipe
        try proc.run()
        let line = String(decoding: pipe.fileHandleForReading.availableData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let port = Int(line) else { fatalError("no test server") }
        return (proc, port)
    }

    static func transferTests() async throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("test_linux_transfer-\(UUID().uuidString)")
        let www = tmp.appendingPathComponent("www")
        try fm.createDirectory(at: www, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmp) }
        let disk = Data((0..<300_000).map { UInt8($0 % 251) })
        let fw = Data((0..<4_000).map { UInt8($0 % 97) })
        try disk.write(to: www.appendingPathComponent("d.bin"))
        try fw.write(to: www.appendingPathComponent("f.bin"))
        let log = tmp.appendingPathComponent("requests.log")
        let (proc, port) = try server(www, log: log)
        defer { proc.terminate() }

        func sha(_ d: Data) -> String {
            let u = tmp.appendingPathComponent("h-\(UUID().uuidString)")
            try! d.write(to: u); defer { try? fm.removeItem(at: u) }
            return try! FileHash.sha256(of: u)
        }
        let diskSHA = sha(disk), fwSHA = sha(fw)

        func image(_ id: String, mode: String = "ok", diskSHA: String = diskSHA, diskName: String = "d.bin") -> LinuxImage {
            try! LinuxCatalogue.decode(Data("""
            {"images":[{"id":"\(id)","name":"T","version":"1","kind":"console","diskURL":"/\(mode)/\(diskName)","diskBytes":\(disk.count),
             "diskSHA256":"\(diskSHA)","unpackedBytes":1,"logicalBytes":1,"firmwareURL":"/\(mode)/f.bin","firmwareBytes":\(fw.count),
             "firmwareSHA256":"\(fwSHA)","minBuild":1}]}
            """.utf8), base: URL(string: "http://127.0.0.1:\(port)/c.json")!)[0]
        }
        func requests() -> [String] { ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init) }

        let rec = Recorder()
        func engine(_ dir: URL, segment: Int64 = 100_000, retries: Int = 6, front: @escaping @Sendable () -> Bool = { true }) -> LinuxTransfer {
            LinuxTransfer(folder: dir, configuration: .ephemeral, segment: segment, maxRetries: retries, retryDelay: { _ in 0.02 }, appInFront: front) { rec.add($0, $1) }
        }

        // 1. A fresh fetch: firmware in one part, the disk in three; real bytes only; the check shows.
        var dir = tmp.appendingPathComponent("t1")
        var t = engine(dir)
        var img = image("a")
        t.start(img)
        await acheck(await rec.waitTerminal("a") == .ready, "fetch ends ready: \(String(describing: rec.last("a")))")
        check(LinuxDownload.haveAll(img, in: dir), "both files whole")
        check((try? Data(contentsOf: LinuxDownload.files(img, in: dir).disk)) == disk, "the disk is the same bytes")
        check((try? Data(contentsOf: LinuxDownload.files(img, in: dir).firmware)) == fw, "the firmware is the same bytes")
        check(!fm.fileExists(atPath: LinuxDownload.files(img, in: dir).disk.appendingPathExtension("part").path), "no part file is left")
        var seen: Int64 = 0, monotonic = true, checkedAll = false, top: Int64 = 0
        for e in rec.events("a") {
            switch e {
            case .progress(let n): if n < seen { monotonic = false }; seen = n; top = max(top, n)
            case .checking(let d, let total): if d == total && total == Int64(disk.count) { checkedAll = true }
            default: break
            }
        }
        check(monotonic && top <= img.downloadBytes && top >= img.downloadBytes - Int64(disk.count) + 200_000, "progress counts real bytes and never goes back (top \(top))")
        check(checkedAll, "the disk check reports its end")
        var reqs = requests().filter { $0.hasPrefix("ok d.bin") }
        check(reqs.count == 3 && reqs[0].hasSuffix("bytes=0-99999") && reqs[1].hasSuffix("bytes=100000-199999") && reqs[2].hasSuffix("bytes=200000-299999"), "three ranged requests: \(reqs)")
        let after = requests().count
        // a second start for a finished image: ready again with no request
        rec.clear("a")
        t.start(img)
        await acheck(await rec.waitTerminal("a") == .ready && requests().count == after, "files there: ready at once, nothing asked")

        // 2. Resume: a part of 100000 bytes goes on from there.
        dir = tmp.appendingPathComponent("t2")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        img = image("b")
        try disk.prefix(100_000).write(to: LinuxDownload.files(img, in: dir).disk.appendingPathExtension("part"))
        t = engine(dir)
        let before = requests().count
        t.start(img)
        await acheck(await rec.waitTerminal("b") == .ready, "resume ends ready")
        let resumed = requests().dropFirst(before).filter { $0.contains("d.bin") }
        check(resumed.count == 2 && resumed[0].hasSuffix("bytes=100000-199999"), "resume asks from the saved byte: \(resumed)")
        check((try? Data(contentsOf: LinuxDownload.files(img, in: dir).disk)) == disk, "resumed disk is whole and right")
        // once past the firmware, the first count already holds the bytes that were there
        let counts = rec.events("b").compactMap { e -> Int64? in if case .progress(let n) = e { return n }; return nil }
        check(counts.first { $0 > 4_000 }.map { $0 >= 104_000 } == true, "the saved bytes count at once")

        // 3. A wrong checksum: damaged, the part is gone, no final file.
        dir = tmp.appendingPathComponent("t3")
        t = engine(dir)
        img = image("c", diskSHA: String(repeating: "0", count: 64))
        t.start(img)
        if case .failed(let f)? = await rec.waitTerminal("c") { check(f.kind == .damaged, "damaged") } else { check(false, "a wrong checksum did not fail") }
        check(!fm.fileExists(atPath: LinuxDownload.files(img, in: dir).disk.path) && !fm.fileExists(atPath: LinuxDownload.files(img, in: dir).disk.appendingPathExtension("part").path),
              "nothing of the bad file is left")
        check(LinuxDownload.present(img, in: dir) == img.firmwareBytes, "the good firmware stays")

        // 4. Not found.
        dir = tmp.appendingPathComponent("t4")
        t = engine(dir)
        img = image("d", mode: "missing")
        t.start(img)
        if case .failed(let f)? = await rec.waitTerminal("d") { check(f.kind == .notFound, "404 is notFound: \(f)") } else { check(false, "404 did not fail") }
        check(LinuxDownload.present(img, in: dir) == 0, "nothing was written")
        // and a failed job can start again
        rec.clear("d")
        t.start(img)
        if case .failed? = await rec.waitTerminal("d") { check(true, "") } else { check(false, "a second start after a failure did not run") }

        // 5. A server that ignores the range: the whole file replaces the part.
        dir = tmp.appendingPathComponent("t5")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        t = engine(dir)
        img = image("e", mode: "norange")
        try Data(repeating: 9, count: 50_000).write(to: LinuxDownload.files(img, in: dir).disk.appendingPathExtension("part"))
        t.start(img)
        await acheck(await rec.waitTerminal("e") == .ready && (try? Data(contentsOf: LinuxDownload.files(img, in: dir).disk)) == disk, "a server with no ranges still works")

        // 6. A wrong part (the server starts one byte early): refused, the part file is not changed.
        dir = tmp.appendingPathComponent("t6")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        t = engine(dir)
        img = image("f", mode: "badrange")
        try disk.prefix(100_000).write(to: LinuxDownload.files(img, in: dir).disk.appendingPathExtension("part"))
        t.start(img)
        if case .failed(let f)? = await rec.waitTerminal("f") { check(f.kind == .serverStopped && f.bytes != nil, "a wrong part stops the install, with the bytes it has: \(f)") } else { check(false, "a wrong part was accepted") }
        check(RangedDownload.size(of: LinuxDownload.files(img, in: dir).disk.appendingPathExtension("part")) == 100_000, "the part file is unchanged")

        // 7. A part file that is too long goes; a whole part file is only checked.
        dir = tmp.appendingPathComponent("t7")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        t = engine(dir)
        img = image("g")
        try Data(repeating: 1, count: disk.count + 10).write(to: LinuxDownload.files(img, in: dir).disk.appendingPathExtension("part"))
        t.start(img)
        await acheck(await rec.waitTerminal("g") == .ready && (try? Data(contentsOf: LinuxDownload.files(img, in: dir).disk)) == disk, "a part file longer than the file starts again")
        dir = tmp.appendingPathComponent("t7b")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        t = engine(dir)
        img = image("h")
        try disk.write(to: LinuxDownload.files(img, in: dir).disk.appendingPathExtension("part"))
        let beforeWhole = requests().filter { $0.contains("d.bin") }.count
        t.start(img)
        await acheck(await rec.waitTerminal("h") == .ready && requests().filter { $0.contains("d.bin") }.count == beforeWhole, "a whole part file is checked without a request")
        dir = tmp.appendingPathComponent("t7c")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        t = engine(dir)
        img = image("i")
        var bent = disk
        bent[1000] ^= 0xff
        try bent.write(to: LinuxDownload.files(img, in: dir).disk.appendingPathExtension("part"))
        t.start(img)
        if case .failed(let f)? = await rec.waitTerminal("i") { check(f.kind == .damaged, "a whole but changed part file is damaged") } else { check(false, "a bent file passed the check") }

        // 8. Stop in flight: the part in flight is lost, whole parts stay, and a new start goes on from them.
        dir = tmp.appendingPathComponent("t8")
        t = engine(dir)
        img = image("j", mode: "slow")
        t.start(img)
        await acheck(await rec.waitProgress("j", atLeast: 4_000 + 150_000), "the slow fetch gets past one part")
        t.stop("j@1")
        await acheck(await rec.waitTerminal("j") == .stopped, "stop is answered: \(String(describing: rec.last("j")))")
        let partSize = RangedDownload.size(of: LinuxDownload.files(img, in: dir).disk.appendingPathExtension("part"))
        check(partSize % 100_000 == 0 && partSize >= 100_000 && partSize < 300_000, "only whole parts are kept (\(partSize))")
        check(!rec.events("j").contains { if case .ready = $0 { return true }; return false }, "no ready after the stop")
        let n = rec.events("j").count
        try await Task.sleep(nanoseconds: 300_000_000)
        check(rec.events("j").count == n, "nothing moves after the stop")
        let before8 = requests().count
        rec.clear("j")
        t.start(image("j", mode: "ok"))
        await acheck(await rec.waitTerminal("j") == .ready, "start after a stop ends ready")
        let resumed8 = requests().dropFirst(before8).filter { $0.contains("d.bin") }
        check(resumed8.first?.hasSuffix("bytes=\(partSize)-\(partSize + 99_999)") == true, "it goes on from the whole parts: \(resumed8)")
        check((try? Data(contentsOf: LinuxDownload.files(img, in: dir).disk)) == disk, "the disk is right after a stop and a start")

        // 9. Stop with nothing running, a start asked twice, a start that was stopped before the system's list came.
        rec.clear("k")
        t.stop("k@1")
        await acheck(await rec.waitTerminal("k") == .stopped, "stop of an unknown image is answered")
        dir = tmp.appendingPathComponent("t9")
        t = engine(dir)
        img = image("l", mode: "slow")
        let before9 = requests().count
        t.start(img)
        t.start(img)
        await acheck(await rec.waitProgress("l", atLeast: 10), "runs")
        t.stop("l@1")
        await acheck(await rec.waitTerminal("l") == .stopped, "stopped")
        check(requests().dropFirst(before9).filter { $0.contains("f.bin") }.count == 1, "two starts are one transfer")
        t.start(img)
        t.stop("l@1")
        let idx = rec.events("l").count
        let last = await rec.waitTerminal("l", from: idx - 1)
        check(last == .stopped, "a start followed at once by a stop ends stopped")
        try await Task.sleep(nanoseconds: 300_000_000)
        check(!rec.events("l").contains { if case .ready = $0 { return true }; return false }, "and does not go on")

        // 10. The system's task list for this session is empty when nothing runs.
        let live = await t.liveImages()
        check(live.isEmpty, "no live task: \(live)")

        try await robustTests(tmp: tmp, disk: disk, fw: fw, rec: rec,
                              image: { id, mode, sha, name in image(id, mode: mode, diskSHA: sha.isEmpty ? diskSHA : sha, diskName: name) },
                              engine: { d, seg, r, f in engine(d, segment: seg, retries: r, front: f) }, requests: requests)

        // 11. Two images at the same time do not mix their parts.
        dir = tmp.appendingPathComponent("t11")
        t = engine(dir)
        let i1 = image("m1"), i2 = image("m2")
        t.start(i1)
        t.start(i2)
        let r1 = await rec.waitTerminal("m1"), r2 = await rec.waitTerminal("m2")
        check(r1 == .ready && r2 == .ready, "two at once")
        check((try? Data(contentsOf: LinuxDownload.files(i1, in: dir).disk)) == disk && (try? Data(contentsOf: LinuxDownload.files(i2, in: dir).disk)) == disk, "each is whole")
        reqs = requests()
    }

    final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String] = []
        func add(_ s: String) { lock.lock(); items.append(s); lock.unlock() }
        var all: [String] { lock.lock(); defer { lock.unlock() }; return items }
    }

    final class Holder<T>: @unchecked Sendable {
        var value: T?
    }

    static func robustTests(tmp: URL, disk: Data, fw: Data, rec: Recorder, image: @escaping (String, String, String, String) -> LinuxImage,
                            engine: (URL, Int64, Int, @escaping @Sendable () -> Bool) -> LinuxTransfer, requests: () -> [String]) async throws {
        let fm = FileManager.default
        func img(_ id: String, _ mode: String = "ok", sha: String? = nil) -> LinuxImage { image(id, mode, sha ?? "", "d.bin") }
        func front(_ yes: Bool = true) -> @Sendable () -> Bool { { yes } }
        func partOf(_ i: LinuxImage, _ dir: URL) -> URL { LinuxDownload.files(i, in: dir).disk.appendingPathExtension("part") }

        // a dropped connection mid-part: asked again, and the file comes out whole
        var dir = tmp.appendingPathComponent("r1")
        var t = engine(dir, 100_000, 6, front())
        var i = img("r1", "drop")
        var n0 = requests().count
        t.start(i)
        await acheck(await rec.waitTerminal("r1") == .ready, "a dropped connection is retried: \(String(describing: rec.last("r1")))")
        check((try? Data(contentsOf: LinuxDownload.files(i, in: dir).disk)) == disk, "the disk is whole after the retries")
        let asked = requests().dropFirst(n0).filter { $0.contains("d.bin") }
        check(asked.count >= 6, "each part was asked for twice: \(asked.count)")

        // a server that keeps dropping: the cap ends it with serverStopped
        dir = tmp.appendingPathComponent("r2")
        t = engine(dir, 100_000, 2, front())
        i = img("r2", "alwaysdrop")
        t.start(i)
        if case .failed(let f)? = await rec.waitTerminal("r2") { check(f.kind == .serverStopped && f.bytes != nil, "a cap of retries: \(f)") } else { check(false, "no end for a server that drops") }

        // a busy server (503): tries again
        dir = tmp.appendingPathComponent("r3")
        t = engine(dir, 100_000, 6, front())
        i = img("r3", "busy")
        t.start(i)
        await acheck(await rec.waitTerminal("r3") == .ready, "503 is retried")

        // a time offline does not use up the tries
        dir = tmp.appendingPathComponent("r3b")
        t = LinuxTransfer(folder: dir, configuration: .ephemeral, segment: 100_000, maxRetries: 1, retryDelay: { _ in 0.02 }, isOffline: { true }) { rec.add($0, $1) }
        i = img("r3b", "busy")
        t.start(i)
        await acheck(await rec.waitTerminal("r3b") == .ready, "while offline the cap is not counted")

        // the file on the server changes between parts: fails early, nothing of it is kept
        dir = tmp.appendingPathComponent("r4")
        t = engine(dir, 100_000, 6, front())
        i = img("r4", "flip")
        t.start(i)
        if case .failed(let f)? = await rec.waitTerminal("r4") { check(f.kind == .damaged, "a changed file is damaged: \(f)") } else { check(false, "a changed file went through") }
        check(RangedDownload.size(of: partOf(i, dir)) == 0 && !fm.fileExists(atPath: partOf(i, dir).appendingPathExtension("validator").path), "the parts of the old file are gone")
        check(!rec.events("r4").contains { if case .ready = $0 { return true }; return false }, "no ready")

        // the check waits for the app in front
        dir = tmp.appendingPathComponent("r5")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        i = img("r5")
        try fw.write(to: LinuxDownload.files(i, in: dir).firmware.appendingPathExtension("part"))
        try disk.write(to: partOf(i, dir))
        let visible = Holder<Bool>()
        visible.value = false
        t = engine(dir, 100_000, 6, { visible.value == true })
        t.start(i)
        let sawNeed = await { () -> Bool in
            for _ in 0..<100 { if rec.events("r5").contains(.needsApp) { return true }; try? await Task.sleep(nanoseconds: 20_000_000) }
            return false
        }()
        check(sawNeed && !fm.fileExists(atPath: LinuxDownload.files(i, in: dir).firmware.path), "no check in the background")
        visible.value = true
        t.start(i)
        await acheck(await rec.waitTerminal("r5") == .ready, "the check runs once the app is in front")

        // a handler of the system: once each, on the main thread, whenever the events come
        let h = engine(tmp.appendingPathComponent("h"), 100_000, 6, front())
        let calls = Counter()
        h.urlSessionDidFinishEvents(forBackgroundURLSession: URLSession.shared)
        h.backgroundEvents(identifier: "") { calls.add(Thread.isMainThread ? "first main" : "first off-main") }
        try await Task.sleep(nanoseconds: 150_000_000)
        check(calls.all == ["first main"], "events that came before the handler: it is called at once: \(calls.all)")
        h.backgroundEvents(identifier: "") { calls.add("second") }
        h.backgroundEvents(identifier: "") { calls.add("third") }
        try await Task.sleep(nanoseconds: 150_000_000)
        check(calls.all == ["first main", "second"], "a second handler ends the first: \(calls.all)")
        h.urlSessionDidFinishEvents(forBackgroundURLSession: URLSession.shared)
        try await Task.sleep(nanoseconds: 150_000_000)
        check(calls.all == ["first main", "second", "third"], "the last waits for the events: \(calls.all)")
        h.urlSessionDidFinishEvents(forBackgroundURLSession: URLSession.shared)
        try await Task.sleep(nanoseconds: 100_000_000)
        check(calls.all.count == 3, "events with no handler call nothing")
        h.backgroundEvents(identifier: "another.session") { calls.add("other") }
        try await Task.sleep(nanoseconds: 100_000_000)
        check(calls.all.last == "other", "a handler of another session is called at once")
        h.backgroundEvents(identifier: "") { calls.add("fourth") }
        try await Task.sleep(nanoseconds: 100_000_000)
        check(calls.all.last == "fourth", "the events seen with no handler wake the next one")

        // a part that comes with no job waits beside the part file, and a later start takes it
        dir = tmp.appendingPathComponent("o1")
        t = engine(dir, 100_000, 6, front())
        i = img("o1", "slow")
        n0 = requests().count
        t.start(i)
        await acheck(await rec.waitProgress("o1", atLeast: 4_010), "the slow fetch is under way")
        t.dropJobsForTesting()
        try await Task.sleep(nanoseconds: 900_000_000)
        check(RangedDownload.size(of: partOf(i, dir)) == 0, "a part with no job is not added to the part file")
        check(((try? fm.contentsOfDirectory(atPath: dir.path)) ?? []).contains { $0.contains(".part.next.") }, "it waits beside it")
        rec.clear("o1")
        t.start(i)
        await acheck(await rec.waitTerminal("o1") == .ready, "the next start takes it and goes on")
        let firstParts = requests().dropFirst(n0).filter { $0.hasSuffix("bytes=0-99999") && $0.contains("d.bin") }
        check(firstParts.count == 1, "the first part was fetched once: \(firstParts)")
        check((try? Data(contentsOf: LinuxDownload.files(i, in: dir).disk)) == disk, "the disk is whole")
        check(!((try? fm.contentsOfDirectory(atPath: dir.path)) ?? []).contains { $0.contains(".next.") }, "nothing waits any more")

        // a part that arrives after a stop is not added (the stop is set, the task still ends)
        dir = tmp.appendingPathComponent("s1")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        i = img("s1", "slow")
        try fw.write(to: LinuxDownload.files(i, in: dir).firmware)
        t = engine(dir, 100_000, 6, front())
        t.start(i)
        await acheck(await rec.waitProgress("s1", atLeast: 4_010), "under way")
        t.markStoppingForTesting("s1@1")
        try await Task.sleep(nanoseconds: 700_000_000)
        check(RangedDownload.size(of: partOf(i, dir)) == 0, "a finished part is not added once a stop is set")
        t.stop("s1@1")
        await acheck(await rec.waitTerminal("s1") == .stopped, "stopped")

        // a check that ends after a stop is a stop, with a good file and with a bad one
        for good in [true, false] {
            let id = good ? "s2" : "s3"
            dir = tmp.appendingPathComponent(id)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let target = img(id, "ok", sha: good ? nil : String(repeating: "0", count: 64))
            // a bad firmware hash makes the check of the first file fail: use the firmware part
            var shaFixed = target
            if !good { shaFixed.firmwareSHA256 = String(repeating: "0", count: 64) }
            try fw.write(to: LinuxDownload.files(shaFixed, in: dir).firmware.appendingPathExtension("part"))
            let holder = Holder<LinuxTransfer>()
            let once = Counter()
            let marked = LinuxTransfer(folder: dir, configuration: .ephemeral, segment: 100_000, retryDelay: { _ in 0.02 }) { key, event in
                rec.add(key, event)
                if case .progress = event, once.all.isEmpty { once.add("x"); holder.value?.markStoppingForTesting(key) }
            }
            holder.value = marked
            let before = requests().count
            marked.start(shaFixed)
            await acheck(await rec.waitTerminal(id) == .stopped, "a check that ends after the stop is a stop (good file: \(good)): \(String(describing: rec.last(id)))")
            check(requests().dropFirst(before).filter { $0.contains("d.bin") }.isEmpty, "nothing more is fetched after the stop (good file: \(good))")
        }
    }
}
