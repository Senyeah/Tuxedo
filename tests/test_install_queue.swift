// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

@main
struct InstallQueueTests {
    nonisolated(unsafe) static var failures = 0
    nonisolated(unsafe) static var checks = 0

    static func check(_ ok: @autoclosure () -> Bool, _ what: String, line: Int = #line) {
        checks += 1
        if !ok() { failures += 1; print("FAIL line \(line): \(what)") }
    }

    static func img(_ id: String, down: Int64 = 900, fw: Int64 = 100, unpacked: Int64 = 2000) -> InstallImage {
        InstallImage(id: id, name: id, version: "1", kind: "console", diskURL: URL(string: "http://x/\(id)")!, diskBytes: down,
                     diskSHA256: "", unpackedBytes: unpacked, logicalBytes: 4000, firmwareURL: URL(string: "http://x/fw")!,
                     firmwareBytes: fw, firmwareSHA256: "")
    }

    static let a = UUID(), b = UUID(), c = UUID()
    static let x = img("x"), y = img("y")

    /// A queue and the commands each step gave.
    struct Sim {
        var q = InstallQueue()
        var log: [InstallCommand] = []

        @discardableResult
        mutating func go(_ e: InstallEvent) -> [InstallCommand] {
            do { let cmds = try q.apply(e); log += cmds; return cmds } catch { fatalError("unexpected refusal: \(error) for \(e)") }
        }

        func refuses(_ e: InstallEvent) -> InstallError? {
            var copy = q
            let before = (copy.states, copy.jobs, copy.preparer)
            do { _ = try copy.apply(e); return nil } catch let error as InstallError {
                let after = (copy.states, copy.jobs, copy.preparer)
                InstallQueueTests.check(before.0 == after.0 && before.1 == after.1 && before.2 == after.2, "a refused event changed the queue: \(e)")
                return error
            } catch { return nil }
        }

        mutating func add(_ id: UUID, _ image: InstallImage, keep: Bool = true, only: Bool = false, present: Bool = false, received: Int64 = 0) -> [InstallCommand] {
            go(.enqueue(id: id, image: image, keepDownload: keep, downloadOnly: only, filesPresent: present, received: received))
        }

        func phase(_ id: UUID) -> InstallPhase? { q.entries[id]?.state.phase }
        func wait(_ id: UUID) -> InstallWait? { q.entries[id]?.state.wait }

        /// Download and check done for an image.
        mutating func ready(_ image: String) -> [InstallCommand] {
            go(.transferProgress(image: image, received: 500))
            go(.transferChecking(image: image, done: 100, total: 900))
            return go(.transferReady(image: image))
        }
    }

    static func main() {
        happyPath(); sharedImage(); differentImages(); cancelStages(); cancelOneOfTwo(); relaunch()
        pauseResume(); failures_(); wrongOrder(); network(); progress(); space(); limits(); codable(); fuzz()
        print("install queue: \(checks) checks, \(failures) failed")
        if failures > 0 { exit(1) }
    }

    // MARK: one machine

    static func happyPath() {
        var s = Sim()
        check(s.add(a, x, keep: false) == [.startTransfer(image: "x")], "enqueue starts the transfer")
        check(s.phase(a) == .downloading, "downloading")
        s.go(.transferProgress(image: "x", received: 300))
        check(s.q.job(for: a)?.received == 300, "bytes")
        s.go(.transferChecking(image: "x", done: 10, total: 900))
        check(s.phase(a) == .checking, "checking")
        let cmds = s.go(.transferReady(image: "x"))
        check(cmds == [.startPrepare(a)] && s.phase(a) == .preparing && s.q.preparer == a, "ready starts the prepare")
        s.go(.prepareProgress(a, .decode, done: 5, total: 10))
        s.go(.prepareProgress(a, .unpack, done: 5, total: 10))
        check(s.q.entries[a]?.state.part == .unpack, "unpack part")
        check(s.go(.prepareDone(a)) == [.finish(a)] && s.phase(a) == .finishing && s.q.preparer == nil, "prepare done starts finish")
        let end = s.go(.finishDone(a))
        check(end == [.deleteDownload(image: "x")] && s.phase(a) == .done, "finish done deletes an unkept download")
        check(s.q.jobs["x"] == nil, "the job is gone")
        s.go(.forget(a))
        check(s.q.entries.isEmpty, "forget")

        var k = Sim()
        _ = k.add(a, x, keep: true)
        _ = k.ready("x")
        k.go(.prepareDone(a))
        check(k.go(.finishDone(a)).isEmpty, "a kept download stays")

        var p = Sim()
        check(p.add(a, x, present: true) == [.startPrepare(a)], "files present: straight to the prepare")
        var d = Sim()
        _ = d.add(a, x, only: true)
        check(d.ready("x").isEmpty && d.phase(a) == .done, "download only ends done, no prepare")
    }

    // MARK: sharing and order

    static func sharedImage() {
        var s = Sim()
        _ = s.add(a, x)
        check(s.add(b, x).isEmpty, "a second machine on the same image starts no second transfer")
        check(s.log.filter { $0 == .startTransfer(image: "x") }.count == 1, "one transfer")
        check(s.phase(a) == .downloading && s.phase(b) == .downloading, "both show downloading")
        s.go(.transferProgress(image: "x", received: 450))
        check(s.q.fraction(a) == s.q.fraction(b), "the same progress on both")
        let cmds = s.ready("x")
        check(cmds == [.startPrepare(a)], "one disk preparation at a time")
        check(s.phase(b) == .waiting && s.wait(b) == .diskPreparation, "the second waits for the disk")
        check(s.go(.prepareDone(a)) == [.finish(a), .startPrepare(b)], "the next machine prepares when the first is done")
        check(s.phase(b) == .preparing, "b prepares")

        var late = Sim()
        _ = late.add(a, x)
        _ = late.ready("x")
        check(late.add(b, x) == [], "a machine that joins when the files are there waits for the disk")
        check(late.wait(b) == .diskPreparation, "waits")
    }

    static func differentImages() {
        var s = Sim()
        _ = s.add(a, x)
        check(s.add(b, y).isEmpty, "a second image does not start while the first downloads")
        check(s.phase(b) == .waiting && s.wait(b) == .otherMachine(a), "b waits for the machine of the running download")
        let cmds = s.ready("x")
        check(cmds == [.startTransfer(image: "y"), .startPrepare(a)], "the next download starts when the first is done; the disk prepares at the same time: \(cmds)")
        check(s.phase(b) == .downloading, "b downloads")
        // y is ready while a still prepares: the disk is taken, b waits
        let cmds2 = s.ready("y")
        check(cmds2.isEmpty && s.wait(b) == .diskPreparation, "b waits for the disk while a prepares")
        s.go(.prepareDone(a))
        check(s.phase(b) == .preparing, "b prepares after a")
    }

    // MARK: cancel

    /// A machine on image x in a stage, plus the queue.
    static func stage(_ name: String) -> Sim {
        var s = Sim()
        _ = s.add(a, x)
        switch name {
        case "downloading": s.go(.transferProgress(image: "x", received: 100))
        case "checking": s.go(.transferChecking(image: "x", done: 1, total: 900))
        case "decode": _ = s.ready("x"); s.go(.prepareProgress(a, .decode, done: 1, total: 10))
        case "unpack": _ = s.ready("x"); s.go(.prepareProgress(a, .unpack, done: 1, total: 10))
        case "finishing": _ = s.ready("x"); s.go(.prepareDone(a))
        case "paused": s.go(.pause(a))
        case "failed": s.go(.transferFailed(image: "x", InstallFailure(.notFound)))
        default: break
        }
        return s
    }

    static func cancelStages() {
        // downloading: the transfer stops, the cleanup waits for it
        var s = stage("downloading")
        check(s.q.cancelInfo(a) == InstallCancelInfo(offered: true, halfMadeDisk: false, canDeleteFile: true), "info downloading")
        check(s.go(.cancel(a, deleteFile: true)) == [.stopTransfer(image: "x")], "cancel stops the transfer first")
        check(s.phase(a) == .cancelled, "cancelled at once")
        check(s.go(.transferStopped(image: "x")) == [.cleanup(a, .init(deleteDownload: "x"))], "then it cleans up, with the file")
        s.go(.cleanedUp(a))
        check(s.q.entries.isEmpty && s.q.jobs.isEmpty, "nothing left")

        // keep the file
        s = stage("downloading")
        s.go(.cancel(a, deleteFile: false))
        check(s.go(.transferStopped(image: "x")) == [.cleanup(a, .init())], "keep the file")

        // checking
        s = stage("checking")
        check(s.go(.cancel(a, deleteFile: false)) == [.stopTransfer(image: "x")], "cancel in checking stops the hash")
        check(s.go(.transferStopped(image: "x")) == [.cleanup(a, .init())], "cleanup after the stop")

        // the last check finished before the stop landed: the files are good, the cleanup goes on
        s = stage("checking")
        s.go(.cancel(a, deleteFile: false))
        check(s.go(.transferReady(image: "x")) == [.cleanup(a, .init())], "a late ready still ends the wait")

        // waiting for another machine's download: nothing runs, cleanup at once
        s = Sim()
        _ = s.add(b, y)
        _ = s.add(a, x)
        check(s.wait(a) == .otherMachine(b), "waiting")
        check(s.go(.cancel(a, deleteFile: false)) == [.cleanup(a, .init())], "cancel while waiting is immediate")
        check(s.phase(b) == .downloading, "the other machine goes on")

        // preparing: decode and unpack stop with the abort, cleanup after its ack
        for part in ["decode", "unpack"] {
            s = stage(part)
            check(s.q.cancelInfo(a)?.halfMadeDisk == (part == "unpack"), "half-made disk only from the unpack: \(part)")
            check(s.go(.cancel(a, deleteFile: true)) == [.abortPrepare(a)], "abort \(part)")
            check(s.q.preparer == a, "the disk is still busy until the abort lands")
            check(s.go(.prepareStopped(a)) == [.cleanup(a, .init(deleteDownload: "x"))], "cleanup after the abort \(part)")
            check(s.q.preparer == nil, "disk free")
        }

        // a waiting machine takes the disk once the cancelled one has let go
        s = Sim()
        _ = s.add(a, x)
        _ = s.add(b, x)
        _ = s.ready("x")
        s.go(.cancel(a, deleteFile: false))
        check(s.phase(b) == .waiting, "b still waits while the abort runs")
        check(s.go(.prepareStopped(a)).contains(.startPrepare(b)) && s.phase(b) == .preparing, "b prepares after the abort")

        // the prepare ended on its own before the abort was seen
        s = stage("decode")
        s.go(.cancel(a, deleteFile: false))
        check(s.go(.prepareDone(a)) == [.cleanup(a, .init())], "a prepare that finished during the cancel still cleans up")

        // finishing: not offered
        s = stage("finishing")
        check(s.q.cancelInfo(a)?.offered == false, "no cancel in finishing")
        check(s.refuses(.cancel(a, deleteFile: false)) == .notOffered, "cancel refused in finishing")

        // paused and failed
        s = stage("paused") // the pause already asked for a stop
        check(s.go(.cancel(a, deleteFile: true)).isEmpty, "cancel when paused waits for the stop")
        check(s.go(.transferStopped(image: "x")) == [.cleanup(a, .init(deleteDownload: "x"))], "then it cleans up")
        s = stage("paused")
        s.go(.transferStopped(image: "x"))
        check(s.go(.cancel(a, deleteFile: true)) == [.cleanup(a, .init(deleteDownload: "x"))], "cancel when paused and stopped is immediate")
        s = stage("failed")
        check(s.go(.cancel(a, deleteFile: false)) == [.cleanup(a, .init())], "cancel when failed")

        // a cancel is final
        s = stage("downloading")
        s.go(.cancel(a, deleteFile: false))
        check(s.refuses(.cancel(a, deleteFile: false)) == .notOffered, "no second cancel")
        check(s.refuses(.resume(a)) != nil && s.refuses(.pause(a)) != nil, "a cancelled install takes no other action")

        // a download only is not a machine: no record, no Keychain
        s = Sim()
        _ = s.add(c, x, only: true)
        s.go(.cancel(c, deleteFile: false))
        let cmds = s.go(.transferStopped(image: "x"))
        check(cmds == [.cleanup(c, .init(removeFolder: false, removeKeychain: false, removeRecord: false))], "download only cleanup keeps the records")
    }

    static func cancelOneOfTwo() {
        var s = Sim()
        _ = s.add(a, x)
        _ = s.add(b, x)
        s.go(.transferProgress(image: "x", received: 400))
        check(s.q.cancelInfo(a)?.canDeleteFile == false, "another machine needs the file")
        let cmds = s.go(.cancel(a, deleteFile: true))
        check(cmds == [.cleanup(a, .init())], "the download goes on, the file stays even if the person chose delete: \(cmds)")
        check(!s.log.contains(.stopTransfer(image: "x")), "no stop")
        check(s.phase(b) == .downloading && s.q.job(for: b)?.received == 400, "b keeps its bytes")
        s.go(.cleanedUp(a))
        _ = s.ready("x")
        check(s.phase(b) == .preparing, "b goes on to the disk")

        // cancel during the check, other machine stays
        s = Sim()
        _ = s.add(a, x)
        _ = s.add(b, x)
        s.go(.transferChecking(image: "x", done: 1, total: 900))
        check(s.go(.cancel(b, deleteFile: false)) == [.cleanup(b, .init())] && s.q.job(for: a)?.phase == .checking, "the check goes on for a")

        // cancel the one that prepares, the other one then prepares
        s = Sim()
        _ = s.add(a, x)
        _ = s.add(b, x)
        _ = s.ready("x")
        s.go(.cancel(b, deleteFile: false))
        check(s.log.last == .cleanup(b, .init()) || s.phase(a) == .preparing, "a keeps preparing")
        check(s.phase(a) == .preparing && s.q.preparer == a, "a is not disturbed")

        // when the last sharer cancels, the transfer stops
        s = Sim()
        _ = s.add(a, x)
        _ = s.add(b, x)
        s.go(.cancel(a, deleteFile: false))
        check(s.go(.cancel(b, deleteFile: true)) == [.stopTransfer(image: "x")], "the last sharer stops the transfer")
        check(s.go(.transferStopped(image: "x")) == [.cleanup(b, .init(deleteDownload: "x"))], "and may delete the file")
    }

    // MARK: kill and relaunch

    static func saved(_ phase: InstallPhase, image: InstallImage = x, wait: InstallWait? = nil, failure: InstallFailure? = nil,
                      part: PreparePart? = nil, delete: Bool? = nil) -> InstallState {
        var s = InstallState(image: image)
        s.phase = phase
        s.wait = wait
        s.failure = failure
        s.part = part
        s.deleteFile = delete
        return s
    }

    static func relaunch() {
        var facts = InstallQueue.RestoreFacts()
        // queued and downloading: the transfer starts again, or the system's one is taken over
        for phase in [InstallPhase.queued, .downloading, .checking] {
            facts.received = ["x": 300]
            let r = InstallQueue.restore([(a, saved(phase))], facts: facts)
            check(r.commands == [.startTransfer(image: "x")] && r.queue.phase(a) == .downloading, "restart \(phase)")
            check(r.queue.job(for: a)?.received == 300, "the bytes that are on disk count")
        }
        facts.liveTransfers = ["x"]
        var r = InstallQueue.restore([(a, saved(.downloading))], facts: facts)
        check(r.commands == [.reattachTransfer(image: "x")], "the system's transfer is taken over: \(r.commands)")
        r = InstallQueue.restore([(a, saved(.downloading)), (b, saved(.waiting, wait: .internet))], facts: facts)
        check(r.commands == [.reattachTransfer(image: "x")] && r.queue.phase(b) == .downloading, "two sharers, one reattach")
        facts.liveTransfers = []

        // files complete: checking, preparing and waiting go to the prepare
        facts.filesPresent = ["x"]
        for phase in [InstallPhase.checking, .downloading, .queued] {
            r = InstallQueue.restore([(a, saved(phase))], facts: facts)
            check(r.commands == [.startPrepare(a)], "files there, \(phase): the prepare starts")
        }
        r = InstallQueue.restore([(a, saved(.waiting, wait: .diskPreparation)), (b, saved(.waiting, wait: .diskPreparation))], facts: facts)
        check(r.commands == [.startPrepare(a)] && r.queue.wait(b) == .diskPreparation, "waiting for the disk: the order holds")

        // preparing: the half-made folder goes, the stage starts again
        facts.folder = [a: .partial]
        r = InstallQueue.restore([(a, saved(.preparing, part: .unpack))], facts: facts)
        check(r.commands == [.removeFolder(a), .startPrepare(a)], "a half-made folder is removed first: \(r.commands)")
        facts.folder = [a: .none]
        r = InstallQueue.restore([(a, saved(.preparing, part: .decode))], facts: facts)
        check(r.commands == [.startPrepare(a)], "no folder yet")
        // the disk was whole when the app died: only the finish is left
        facts.folder = [a: .complete]
        r = InstallQueue.restore([(a, saved(.preparing, part: .unpack))], facts: facts)
        check(r.commands == [.finish(a)] && r.queue.phase(a) == .finishing, "a whole folder goes to finishing")
        r = InstallQueue.restore([(a, saved(.finishing))], facts: facts)
        check(r.commands == [.finish(a)], "finishing again")
        facts.folder = [a: .partial]
        r = InstallQueue.restore([(a, saved(.finishing))], facts: facts)
        check(r.commands == [.removeFolder(a), .startPrepare(a)], "finishing with a broken folder prepares again")
        // preparing, but the download is gone: it downloads again
        facts.filesPresent = []
        facts.folder = [a: .partial]
        r = InstallQueue.restore([(a, saved(.preparing))], facts: facts)
        check(r.commands == [.removeFolder(a), .startTransfer(image: "x")], "the file is gone: download again")
        facts.folder = [:]

        // paused, failed and a storage hold stay as they were, with no work
        facts.liveTransfers = []
        for st in [saved(.paused), saved(.failed, failure: InstallFailure(.notFound)), saved(.waiting, wait: .storage(shortBy: 5))] {
            r = InstallQueue.restore([(a, st)], facts: facts)
            check(r.commands.isEmpty && r.queue.phase(a) == st.phase, "stays \(st.phase)")
        }
        // paused with the system still transferring: stop it, keep the bytes
        facts.liveTransfers = ["x"]
        r = InstallQueue.restore([(a, saved(.paused))], facts: facts)
        check(r.commands == [.stopTransfer(image: "x")], "a transfer nobody wants is stopped")
        facts.liveTransfers = []

        // cancelled: the cleanup runs again
        r = InstallQueue.restore([(a, saved(.cancelled, delete: true))], facts: facts)
        check(r.commands == [.cleanup(a, .init(deleteDownload: "x"))], "cancel is finished after a relaunch")
        facts.liveTransfers = ["x"]
        r = InstallQueue.restore([(a, saved(.cancelled, delete: true))], facts: facts)
        check(r.commands == [.stopTransfer(image: "x")], "stop the system's transfer first")
        var q = r.queue
        check((try? q.apply(.transferStopped(image: "x"))) == [.cleanup(a, .init(deleteDownload: "x"))], "then clean up")
        facts.liveTransfers = []

        // done is not rebuilt
        r = InstallQueue.restore([(a, saved(.done))], facts: facts)
        check(r.queue.entries.isEmpty, "a finished install leaves no entry")

        // order and sharing after a relaunch
        facts.received = [:]
        r = InstallQueue.restore([(a, saved(.queued, image: y)), (b, saved(.queued, image: x))], facts: facts)
        check(r.commands == [.startTransfer(image: "y")] && r.queue.wait(b) == .otherMachine(a), "the oldest machine goes first")

        // a relaunch in each phase, then the events go on from there
        facts.filesPresent = ["x"]
        facts.folder = [a: .partial]
        r = InstallQueue.restore([(a, saved(.preparing, part: .unpack))], facts: facts)
        q = r.queue
        _ = try? q.apply(.prepareDone(a))
        check((try? q.apply(.finishDone(a))) != nil && q.entries[a]?.state.phase == .done, "the install finishes after a relaunch")

        // offline at launch
        facts = InstallQueue.RestoreFacts()
        r = InstallQueue.restore([(a, saved(.downloading))], facts: facts, network: .offline)
        check(r.commands == [.startTransfer(image: "x")] && r.queue.wait(a) == .internet, "offline at launch waits")
        r = InstallQueue.restore([(a, saved(.downloading))], facts: facts, network: .needsWiFi)
        check(r.commands.isEmpty && r.queue.wait(a) == .wifi, "no Wi-Fi at launch waits")
        facts.liveTransfers = ["x"]
        r = InstallQueue.restore([(a, saved(.downloading))], facts: facts, network: .needsWiFi)
        check(r.commands == [.stopTransfer(image: "x")], "no Wi-Fi at launch stops the system's transfer")
    }

    // MARK: pause and resume

    static func pauseResume() {
        var s = Sim()
        _ = s.add(a, x)
        s.go(.transferProgress(image: "x", received: 250))
        check(s.go(.pause(a)) == [.stopTransfer(image: "x")] && s.phase(a) == .paused, "pause stops the transfer")
        check(s.q.row(a) == .onHold(done: 250, total: 1000), "on hold shows the bytes")
        // the stop lands, then Resume
        s.go(.transferStopped(image: "x"))
        check(s.q.job(for: a)?.received == 250, "the bytes are kept")
        check(s.go(.resume(a)) == [.startTransfer(image: "x")] && s.phase(a) == .downloading, "resume starts again")
        // Resume before the stop has landed: it waits for the ack, then starts
        s.go(.pause(a))
        s.go(.resume(a))
        check(s.phase(a) == .downloading, "downloading while the stop lands")
        check(s.go(.transferStopped(image: "x")) == [.startTransfer(image: "x")], "the start follows the stop")

        // one of two sharers pauses: the other goes on
        s = Sim()
        _ = s.add(a, x)
        _ = s.add(b, x)
        check(s.go(.pause(a)).isEmpty && s.phase(a) == .paused && s.phase(b) == .downloading, "the other machine's download goes on")
        s.go(.pause(b))
        check(s.log.last == .stopTransfer(image: "x"), "both paused: the transfer stops")

        // pause only while downloading
        s = stage("checking")
        check(s.refuses(.pause(a)) != nil, "no pause in checking")
        s = stage("decode")
        check(s.refuses(.pause(a)) != nil, "no pause while preparing")

        // storage hold and its resume
        s = Sim()
        _ = s.add(a, x)
        check(s.go(.storageShort(a, shortBy: 77)) == [.stopTransfer(image: "x")], "no room: the transfer stops")
        check(s.phase(a) == .waiting && s.wait(a) == .storage(shortBy: 77) && s.q.row(a) == .waitingStorage(shortBy: 77), "waiting for storage")
        s.go(.transferStopped(image: "x"))
        check(s.go(.resume(a)) == [.startTransfer(image: "x")], "resume checks again and starts")
    }

    // MARK: failures

    static func failures_() {
        // image-level: both sharers fail; the other image goes on
        var s = Sim()
        _ = s.add(a, x)
        _ = s.add(b, x)
        _ = s.add(c, y)
        check(s.wait(c) == .otherMachine(a), "c waits")
        let f = InstallFailure(.serverStopped, bytes: 212)
        let cmds = s.go(.transferFailed(image: "x", f))
        check(s.phase(a) == .failed && s.phase(b) == .failed && s.q.entries[a]?.state.failure == f, "the sharers fail")
        check(cmds == [.startTransfer(image: "y")] && s.phase(c) == .downloading, "a failure does not stop the others: \(cmds)")
        // retry: back in line
        check(s.go(.retry(a)) == [] && s.wait(a) == .otherMachine(c), "retry queues again behind the running one")
        _ = s.ready("y")
        check(s.log.last == .startTransfer(image: "x") || s.phase(a) == .downloading, "a retry downloads after the other")

        // each kind
        for kind in [InstallFailure.Kind.notFound, .damaged, .lowStorage, .prepareFailed, .wrongSize, .other] {
            var t = Sim()
            _ = t.add(a, x)
            t.go(.fail(a, InstallFailure(kind)))
            check(t.q.row(a) == .failed(InstallFailure(kind)), "row for \(kind)")
            check(InstallFailure(kind).retryable, "\(kind) can be retried")
            check(t.refuses(.retry(a)) == nil, "retry of \(kind) is allowed")
        }
        var t = Sim()
        _ = t.add(a, x)
        t.go(.fail(a, InstallFailure(.needsNewerApp)))
        check(t.refuses(.retry(a)) != nil, "no retry for a newer app")
        t.go(.transferStopped(image: "x"))
        check(t.go(.cancel(a, deleteFile: false)) == [.cleanup(a, .init())], "but cancel works")
        check(InstallFailure(.damaged).redownloads && InstallFailure(.prepareFailed).redownloads && InstallFailure(.wrongSize).redownloads
              && !InstallFailure(.serverStopped).redownloads && !InstallFailure(.lowStorage).redownloads, "which kinds fetch again")

        // damaged: the retry deletes the file and downloads it again
        t = Sim()
        _ = t.add(a, x)
        t.go(.transferFailed(image: "x", InstallFailure(.damaged)))
        check(t.go(.retry(a)) == [.deleteDownload(image: "x"), .startTransfer(image: "x")], "Download Again")

        // prepare failed for one machine: the next one takes the disk, the failed one cannot refetch while the other uses the file
        t = Sim()
        _ = t.add(a, x)
        _ = t.add(b, x)
        _ = t.ready("x")
        check(t.go(.fail(a, InstallFailure(.prepareFailed))) == [.startPrepare(b)], "b takes the disk after a failed")
        check(t.refuses(.retry(a)) == .fileInUse, "a cannot fetch the file again while b prepares from it")
        t.go(.prepareDone(b))
        t.go(.finishDone(b))
        check(t.go(.retry(a)).first == .deleteDownload(image: "x"), "after b is done the file can go")

        // low storage while preparing: a fails alone, the disk is free
        t = Sim()
        _ = t.add(a, x)
        _ = t.add(b, x)
        _ = t.ready("x")
        t.go(.fail(a, InstallFailure(.lowStorage, bytes: 1_400_000_000)))
        check(t.phase(a) == .failed && t.phase(b) == .preparing, "low storage hits one machine only")
        // retry after freeing space: it waits for the disk, then prepares
        t.go(.retry(a))
        check(t.wait(a) == .diskPreparation, "retry waits for the disk")

        // a failed machine keeps its bytes for Resume
        t = Sim()
        _ = t.add(a, x)
        t.go(.transferProgress(image: "x", received: 600))
        t.go(.transferFailed(image: "x", InstallFailure(.serverStopped, bytes: 600)))
        check(t.q.received(a) == 600, "the bytes stay")
        check(t.go(.retry(a)) == [.startTransfer(image: "x")], "resume")
    }

    // MARK: events in the wrong order

    static func wrongOrder() {
        var s = Sim()
        _ = s.add(a, x)
        check(s.refuses(.prepareDone(a)) != nil, "prepare done while downloading")
        check(s.refuses(.prepareStopped(a)) != nil, "prepare stopped without a cancel")
        check(s.refuses(.finishDone(a)) != nil, "finish before the prepare")
        check(s.refuses(.cleanedUp(a)) != nil, "cleaned up without a cancel")
        check(s.refuses(.forget(a)) != nil, "forget before done")
        check(s.refuses(.resume(a)) != nil, "resume while downloading")
        check(s.refuses(.retry(a)) != nil, "retry while downloading")
        check(s.refuses(.transferStopped(image: "x")) != nil, "stop that nobody asked for")
        check(s.refuses(.prepareProgress(a, .decode, done: 1, total: 2)) != nil, "prepare progress while downloading")
        check(s.refuses(.enqueue(id: a, image: x, keepDownload: true, downloadOnly: false, filesPresent: false, received: 0)) == .alreadyQueued(a), "the same machine twice")
        check(s.refuses(.pause(UUID())) != nil, "unknown machine")
        check(s.refuses(.transferReady(image: "nope")) != nil, "unknown image")
        check(s.refuses(.fail(UUID(), InstallFailure(.other))) != nil, "failure of an unknown machine")
        // a late progress event after the end is not an error: nothing changes
        _ = s.ready("x")
        let before = s.q.states
        check(s.refuses(.transferProgress(image: "x", received: 5)) == nil && s.q.states == before, "late progress is ignored")
        check(s.refuses(.transferReady(image: "x")) != nil, "ready twice")
        check(s.refuses(.transferFailed(image: "x", InstallFailure(.notFound))) != nil, "a failure after the files are ready")
        check(s.refuses(.finishDone(a)) != nil, "finish while preparing")
        check(s.refuses(.storageShort(a, shortBy: 1)) != nil, "a storage hold while preparing")
        check(s.refuses(.pause(a)) != nil, "pause while preparing")
        s.go(.prepareDone(a))
        check(s.refuses(.prepareDone(a)) != nil, "prepare done twice")
        check(s.refuses(.fail(a, InstallFailure(.other))) == nil, "a failure in finishing is allowed")
        s.go(.finishDone(a))
        check(s.refuses(.finishDone(a)) != nil, "finish done twice")
        check(s.refuses(.cancel(a, deleteFile: false)) == .notOffered, "no cancel when done")
        check(s.refuses(.fail(a, InstallFailure(.other))) != nil, "no failure after done")
    }

    // MARK: network and the app in the background

    static func network() {
        var s = Sim()
        _ = s.add(a, x)
        check(s.go(.network(.offline)).isEmpty, "offline does not stop the transfer: it waits for the network by itself")
        check(s.wait(a) == .internet && s.q.row(a) == .waitingInternet, "waiting for the internet")
        s.go(.transferProgress(image: "x", received: 10))
        check(s.go(.network(.ok)).isEmpty && s.phase(a) == .downloading && s.q.job(for: a)?.received == 10, "online again: no restart, no lost bytes")

        // Wi-Fi only: the download stops, and starts by itself when Wi-Fi is back
        check(s.go(.network(.needsWiFi)) == [.stopTransfer(image: "x")], "no Wi-Fi: stop")
        check(s.wait(a) == .wifi && s.q.row(a) == .waitingWiFi, "waiting for Wi-Fi")
        s.go(.transferStopped(image: "x"))
        check(s.go(.network(.ok)) == [.startTransfer(image: "x")] && s.phase(a) == .downloading, "Wi-Fi again: it starts by itself")

        // a stop that has not landed when Wi-Fi is back: the start waits for it
        s.go(.network(.needsWiFi))
        s.go(.network(.ok))
        check(s.phase(a) == .downloading, "no gap on a short drop")
        check(s.go(.transferStopped(image: "x")) == [.startTransfer(image: "x")], "starts after the stop")

        // the check and the disk do not need the network
        s = Sim()
        _ = s.add(a, x)
        s.go(.transferChecking(image: "x", done: 1, total: 9))
        check(s.go(.network(.offline)).isEmpty && s.phase(a) == .checking, "checking goes on offline")
        check(s.go(.network(.needsWiFi)).isEmpty && s.phase(a) == .checking, "and without Wi-Fi")
        s.go(.network(.ok))
        _ = s.go(.transferReady(image: "x"))
        check(s.phase(a) == .preparing, "and so does the disk")

        // enqueue offline: the transfer is started, it waits for the network
        s = Sim()
        s.go(.network(.offline))
        check(s.add(a, x) == [.startTransfer(image: "x")] && s.wait(a) == .internet, "enqueue offline waits")
        s = Sim()
        s.go(.network(.needsWiFi))
        check(s.add(a, x).isEmpty && s.wait(a) == .wifi, "enqueue without Wi-Fi does not start")
        check(s.add(b, img("z", down: 10, fw: 10), present: true) == [.startPrepare(b)], "files present need no network")

        // the app in the background
        s = stage("decode")
        s.go(.appActive(false))
        check(s.q.needsApp(a) && s.q.row(a) == .openApp, "preparing needs the app")
        s = Sim()
        _ = s.add(a, x)
        s.go(.appActive(false))
        check(!s.q.needsApp(a), "the download does not")

        let k = InstallNetwork.from
        check(k(false, false, false, false) == .offline && k(true, true, false, true) == .needsWiFi && k(true, false, true, true) == .needsWiFi
              && k(true, true, true, false) == .ok && k(true, false, false, true) == .ok, "network mapping")
    }

    // MARK: numbers

    static func close(_ x: Double, _ y: Double) -> Bool { abs(x - y) < 1e-9 }

    static func progress() {
        var s = Sim()
        _ = s.add(a, x)
        check(close(s.q.fraction(a), 0), "start")
        s.go(.transferProgress(image: "x", received: 500))
        check(close(s.q.fraction(a), 0.30), "half of the download is 30 percent: \(s.q.fraction(a))")
        s.go(.transferProgress(image: "x", received: 1000))
        check(close(s.q.fraction(a), 0.60), "download done")
        s.go(.transferChecking(image: "x", done: 450, total: 900))
        check(close(s.q.fraction(a), 0.625), "half the check: \(s.q.fraction(a))")
        _ = s.go(.transferReady(image: "x"))
        check(close(s.q.fraction(a), 0.65), "disk starts at 65 percent")
        s.go(.prepareProgress(a, .decode, done: 5, total: 10))
        check(close(s.q.fraction(a), 0.65 + 0.30 * 0.25) && close(s.q.stageFraction(a), 0.25), "decode half")
        s.go(.prepareProgress(a, .decode, done: 10, total: 10))
        check(close(s.q.fraction(a), 0.80), "decode done: half the disk")
        s.go(.prepareProgress(a, .unpack, done: 5, total: 10))
        check(close(s.q.fraction(a), 0.65 + 0.30 * 0.75), "unpack half")
        check(s.q.row(a) == .preparing(percent: 75), "row percent")
        s.go(.prepareProgress(a, .unpack, done: 10, total: 10))
        check(close(s.q.fraction(a), 0.95), "disk done")
        s.go(.prepareDone(a))
        check(close(s.q.fraction(a), 0.95) && s.q.row(a) == .finishing, "finishing")
        s.go(.finishDone(a))
        check(close(s.q.fraction(a), 1) && s.q.row(a) == .ready, "done")

        // an empty total gives 0, not NaN; more bytes than the total stay at the cap
        var t = Sim()
        _ = t.add(a, x)
        t.go(.transferChecking(image: "x", done: 5, total: 0))
        check(close(t.q.fraction(a), 0.60), "no total")
        t.go(.transferProgress(image: "x", received: 5))
        var u = Sim()
        _ = u.add(a, x)
        u.go(.transferProgress(image: "x", received: 99_999))
        check(close(u.q.fraction(a), 0.60), "capped")

        // the bar never goes past the weights in sum
        check(close(InstallQueue.weights.download + InstallQueue.weights.check + InstallQueue.weights.disk + InstallQueue.weights.finish, 1), "weights add to 1")

        // a row percent is rounded down: 60 percent only at 60
        var v = Sim()
        _ = v.add(a, x)
        v.go(.transferProgress(image: "x", received: 599))
        check(v.q.row(a) == .downloading(percent: 59), "rounds down")

        // a machine whose files were there starts the disk at 65 percent
        var w = Sim()
        _ = w.add(a, x, present: true)
        check(close(w.q.fraction(a), 0.65), "files there")
    }

    static func space() {
        check(InstallSpace.peak(unpacked: 2000, downloadLeft: 300) == 300 + 4000 + (1 << 30), "download left + 2 x unpacked + 1 GiB")
        check(InstallSpace.peak(unpacked: 2000, downloadLeft: -5) == 4000 + (1 << 30), "no negative left")
        check(InstallSpace.shortBy(needed: 100, free: 60) == 40 && InstallSpace.shortBy(needed: 100, free: 100) == nil
              && InstallSpace.shortBy(needed: 100, free: 0) == nil, "short by (an unknown free is no hold)")
        check(InstallSpace.queueNeeded(downloadsLeft: [], unpackedForEachMachine: []) == 0, "empty queue")
        check(InstallSpace.queueNeeded(downloadsLeft: [10], unpackedForEachMachine: [2000]) == InstallSpace.peak(unpacked: 2000, downloadLeft: 10),
              "one machine is the peak")
        check(InstallSpace.queueNeeded(downloadsLeft: [10], unpackedForEachMachine: [2000, 2000]) == 10 + 6000 + (1 << 30), "two machines on one image: one download")
        var s = Sim()
        _ = s.add(a, x)
        _ = s.add(b, x)
        s.go(.transferProgress(image: "x", received: 400))
        check(s.q.spaceStillNeeded == 600 + 2 * 2000 + 2000 + (1 << 30), "the queue's space is the download left once and a disk each: \(s.q.spaceStillNeeded)")
        s.go(.cancel(b, deleteFile: false))
        check(s.q.spaceStillNeeded == InstallSpace.peak(unpacked: 2000, downloadLeft: 600), "a cancelled machine no longer counts")
        // the check before an install equals the queue after it
        var e = Sim()
        _ = e.add(a, x)
        e.go(.transferProgress(image: "x", received: 400))
        let predicted = e.q.spaceIfAdding(y, received: 50)
        _ = e.add(b, y, received: 50)
        check(predicted == e.q.spaceStillNeeded, "space if adding is the space after adding: \(predicted) vs \(e.q.spaceStillNeeded)")
        check(e.q.spaceIfAdding(x, received: 0) == InstallSpace.queueNeeded(downloadsLeft: [600, 950], unpackedForEachMachine: [2000, 2000, 2000]), "a shared image counts its download once")
        check(InstallQueue().spaceIfAdding(x, received: 0) == InstallSpace.peak(unpacked: 2000, downloadLeft: 1000), "an empty queue gives the install's own peak")
    }

    static func limits() {
        var s = Sim()
        s.q.maxDownloads = 2
        _ = s.add(a, x)
        check(s.add(b, y) == [.startTransfer(image: "y")], "two at a time when allowed")
        check(s.add(c, img("z")) .isEmpty && s.wait(c) == .otherMachine(a), "a third waits")
    }

    static func codable() {
        var st = saved(.waiting, wait: .otherMachine(b), failure: InstallFailure(.lowStorage, bytes: 9, detail: "d"), part: .unpack, delete: true)
        st.keepDownload = false
        let data = try! JSONEncoder().encode(st)
        check((try? JSONDecoder().decode(InstallState.self, from: data)) == st, "install state round trip")
        var vm = VirtualMachine(name: "M", ramMB: 1024, diskBytes: 5)
        vm.install = st
        let list = try! JSONEncoder().encode([vm])
        check(MachineList.decode(list, diskExists: { _ in false })?.first?.install == st, "a machine that installs survives with no disk")
        let whole = VirtualMachine(name: "W", ramMB: 1024, diskBytes: 5)
        check(MachineList.decode(try! JSONEncoder().encode([whole]), diskExists: { _ in false })?.isEmpty == true, "a whole machine with no disk is still dropped")
        let old = #"[{"id":"7B3E5C9A-1111-4222-8333-444455556666","name":"Old","ramMB":2048,"diskBytes":1,"added":0}]"#
        let loaded = MachineList.decode(Data(old.utf8), diskExists: { _ in true })
        check(loaded?.count == 1 && loaded?[0].install == nil, "an old machines.json has no install state")
        check(!String(decoding: try! JSONEncoder().encode(whole), as: UTF8.self).contains("install"), "a whole machine writes no install key")
    }

    // MARK: random sequences keep the rules

    static func fuzz() {
        struct Rng: RandomNumberGenerator {
            var s: UInt64
            mutating func next() -> UInt64 { s = s &* 6364136223846793005 &+ 1442695040888963407; return s ^ (s >> 29) }
        }
        let images = [img("x"), img("y"), img("z")]
        let ids = (0..<4).map { _ in UUID() }
        var rng = Rng(s: 42)
        var applied = 0, refused = 0
        for round in 0..<300 {
            var q = InstallQueue()
            q.maxDownloads = round % 3 == 0 ? 2 : 1
            for _ in 0..<120 {
                let id = ids.randomElement(using: &rng)!
                let im = images.randomElement(using: &rng)!
                let events: [InstallEvent] = [
                    .enqueue(id: id, image: im, keepDownload: Bool.random(using: &rng), downloadOnly: false, filesPresent: Bool.random(using: &rng), received: 0),
                    .pause(id), .resume(id), .retry(id), .cancel(id, deleteFile: Bool.random(using: &rng)), .forget(id),
                    .network([InstallNetwork.ok, .ok, .ok, .offline, .needsWiFi].randomElement(using: &rng)!),
                    .storageShort(id, shortBy: 5), .fail(id, InstallFailure([.prepareFailed, .serverStopped, .needsNewerApp].randomElement(using: &rng)!)),
                    .transferProgress(image: im.id, received: Int64.random(in: 0...1000, using: &rng)),
                    .transferChecking(image: im.id, done: 5, total: 900), .transferReady(image: im.id),
                    .transferFailed(image: im.id, InstallFailure(.notFound)), .transferStopped(image: im.id),
                    .prepareProgress(id, .unpack, done: 1, total: 2), .prepareDone(id), .prepareStopped(id), .finishDone(id), .cleanedUp(id),
                ]
                // acks that the outside would send are likelier than the rest, so the sequences get deep
                var event = events.randomElement(using: &rng)!
                if Int.random(in: 0..<3, using: &rng) == 0, let job = q.jobs.values.first(where: { $0.phase == .stopping }) {
                    event = .transferStopped(image: job.image.id)
                }
                if Int.random(in: 0..<3, using: &rng) == 0, let e = q.entries.values.first(where: { $0.pending == .prepare }) {
                    event = .prepareStopped(e.id)
                }
                let before = (q.states, q.jobs, q.preparer)
                do { _ = try q.apply(event); applied += 1 } catch {
                    refused += 1
                    check(before.0 == q.states && before.1 == q.jobs && before.2 == q.preparer, "refusal changed state: \(event)")
                }
                invariants(q, "round \(round) after \(event)")
            }
        }
        check(applied > 5000 && refused > 1000, "the fuzz exercised both paths (\(applied) applied, \(refused) refused)")
    }

    static func invariants(_ q: InstallQueue, _ at: String) {
        let preparing = q.entries.values.filter { $0.state.phase == .preparing }
        check(preparing.count <= 1, "two disks at once \(at)")
        if let p = q.preparer { check(q.entries[p] != nil, "the preparer has no entry \(at)") }
        if let p = preparing.first { check(q.preparer == p.id, "preparing machine is not the preparer \(at)") }
        let running = q.jobs.values.filter { [.downloading, .checking, .stopping].contains($0.phase) }.count
        check(running <= q.maxDownloads, "too many transfers (\(running)) \(at)")
        for e in q.entries.values {
            let p = e.state.phase
            if p == .downloading || p == .checking {
                check(q.jobs[e.state.image.id] != nil, "downloading with no job \(at)")
            }
            if case .otherMachine(let o) = e.state.wait {
                check(q.entries[o] != nil && o != e.id, "waits for a machine that is not there \(at)")
            }
            if p == .waiting { check(e.state.wait != nil, "waiting with no reason \(at)") }
            if p == .failed { check(e.state.failure != nil, "failed with no kind \(at)") }
            if p != .waiting { check(e.state.wait == nil || p == .cancelled, "a reason outside waiting \(at)") }
            let f = q.fraction(e.id)
            check(f >= 0 && f <= 1 && !f.isNaN, "fraction out of range \(at)")
        }
        // a job nobody holds is gone
        for (image, job) in q.jobs where job.phase == .idle || job.phase == .ready {
            check(q.entries.values.contains { $0.state.image.id == image }, "orphan job \(at)")
        }
        // a transfer that runs has a machine that wants it, unless it is stopping
        for (image, job) in q.jobs where job.phase == .downloading || job.phase == .checking {
            check(q.entries.values.contains { $0.state.image.id == image && [.queued, .downloading, .checking, .waiting].contains($0.state.phase) },
                  "a transfer nobody waits for keeps running \(at)")
        }
    }
}
