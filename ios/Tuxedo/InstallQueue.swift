// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

enum InstallNetwork: Equatable {
    case ok, needsWiFi, offline

    /// Expensive or constrained paths count as no Wi-Fi only with Wi-Fi only on.
    static func from(satisfied: Bool, expensive: Bool, constrained: Bool, wifiOnly: Bool) -> InstallNetwork {
        guard satisfied else { return .offline }
        return wifiOnly && (expensive || constrained) ? .needsWiFi : .ok
    }
}

enum InstallError: Error, Equatable {
    case unknownMachine(UUID)
    case alreadyQueued(UUID)
    case wrongOrder(String)
    case notOffered
    case fileInUse
}

enum InstallEvent {
    case enqueue(id: UUID, image: InstallImage, keepDownload: Bool, downloadOnly: Bool, filesPresent: Bool, received: Int64)
    case pause(UUID)
    case resume(UUID)
    case retry(UUID)
    case cancel(UUID, deleteFile: Bool)
    case forget(UUID)
    case network(InstallNetwork)
    /// The person lets this install use mobile data (or takes it back).
    case mobileData(UUID, Bool)
    case appActive(Bool)
    case storageShort(UUID, shortBy: Int64)
    case fail(UUID, InstallFailure)
    case transferProgress(image: String, received: Int64)
    case transferChecking(image: String, done: Int64, total: Int64)
    case transferReady(image: String)
    case transferFailed(image: String, InstallFailure)
    case transferStopped(image: String)
    case transferNeedsApp(image: String)
    case prepareProgress(UUID, PreparePart, done: Int64, total: Int64)
    case prepareDone(UUID)
    case prepareStopped(UUID)
    case finishDone(UUID)
    case cleanedUp(UUID)
}

/// What the outside has to do; the queue touches no files.
enum InstallCommand: Equatable {
    case startTransfer(image: String)
    /// Takes over a transfer the system kept through a relaunch.
    case reattachTransfer(image: String)
    case stopTransfer(image: String)
    case deleteDownload(image: String)
    case removeFolder(UUID)
    case startPrepare(UUID)
    case abortPrepare(UUID)
    case finish(UUID)
    case cleanup(UUID, Cleanup)

    struct Cleanup: Equatable {
        var removeFolder = true
        var removeKeychain = true
        var removeRecord = true
        var deleteDownload: String?
    }
}

struct InstallCancelInfo: Equatable {
    var offered: Bool
    var halfMadeDisk: Bool
    var canDeleteFile: Bool
}

enum InstallRow: Equatable {
    case waitingWiFi, waitingInternet
    case waitingStorage(shortBy: Int64)
    case waitingOther(UUID)
    case waitingDisk
    case downloading(percent: Int)
    case onHold(done: Int64, total: Int64)
    case openApp
    case preparing(percent: Int)
    case finishing
    case failed(InstallFailure)
    case ready
    case cancelling
}

enum InstallSpace {
    static let margin: Int64 = 1 << 30

    /// Download left, the decoded file and the disk (both exist together), and the margin.
    static func peak(unpacked: Int64, downloadLeft: Int64) -> Int64 {
        max(downloadLeft, 0) + 2 * unpacked + margin
    }

    /// Bytes still to write for the queue; what is on disk is already gone from the free figure.
    static func queueNeeded(downloadsLeft: [Int64], diskRemaining: [Int64], decodedRemaining: Int64) -> Int64 {
        let total = downloadsLeft.reduce(0) { $0 + max($1, 0) } + diskRemaining.reduce(0) { $0 + max($1, 0) } + max(decodedRemaining, 0)
        return total == 0 ? 0 : total + margin
    }

    static func queueNeeded(downloadsLeft: [Int64], unpackedForEachMachine: [Int64]) -> Int64 {
        queueNeeded(downloadsLeft: downloadsLeft, diskRemaining: unpackedForEachMachine, decodedRemaining: unpackedForEachMachine.max() ?? 0)
    }

    enum Verdict: Equatable {
        case fits
        case short(by: Int64)
        /// No figure: the install goes on; a write that fails for space ends it as lowStorage.
        case unknown
    }

    static func verdict(needed: Int64, free: Int64) -> Verdict {
        if free <= 0 { return .unknown }
        return free < needed ? .short(by: needed - free) : .fits
    }

    static func shortBy(needed: Int64, free: Int64) -> Int64? {
        if case .short(let n) = verdict(needed: needed, free: free) { return n }
        return nil
    }
}

/// The install queue: pure; events in, commands out; `apply` changes nothing when it throws.
struct InstallQueue {
    enum JobPhase: Equatable { case idle, downloading, checking, needsApp, stopping, ready }

    struct Job: Equatable {
        var image: InstallImage
        var phase: JobPhase
        var received: Int64
        var checkDone: Int64 = 0
        var checkTotal: Int64 = 0
    }

    enum Pending: Equatable { case transfer(String), prepare }

    struct Entry: Equatable {
        var id: UUID
        var order: Int
        var downloadOnly: Bool
        var state: InstallState
        var prepareDone: Int64 = 0
        var prepareTotal: Int64 = 0
        /// A cancel waits for this stop before it cleans up.
        var pending: Pending?
        var cleanupSent = false
    }

    static let weights = (download: 0.60, check: 0.05, disk: 0.30, finish: 0.05)

    private(set) var entries: [UUID: Entry] = [:]
    private(set) var jobs: [String: Job] = [:]
    /// `.needsWiFi` here means a metered path: an install in `mobileOK` may still go on over it.
    private(set) var network = InstallNetwork.ok
    /// Installs that may use mobile data. Each leaves when its install ends; a new one is never in it.
    private(set) var mobileOK: Set<UUID> = []
    private(set) var appActive = true
    private(set) var preparer: UUID?
    var maxDownloads = 1
    private var nextOrder = 0

    init() {}

    // MARK: Reading

    var ordered: [Entry] { entries.values.sorted { $0.order < $1.order } }

    var states: [UUID: InstallState] { entries.mapValues(\.state) }

    func isActive(_ id: UUID) -> Bool {
        guard let p = entries[id]?.state.phase else { return false }
        return ![.done, .cancelled, .failed].contains(p)
    }

    func isImageNeeded(_ image: String) -> Bool {
        entries.values.contains { $0.state.image.key == image && needsFile($0) }
    }

    func phase(_ id: UUID) -> InstallPhase? { entries[id]?.state.phase }

    /// A metered path holds this image's download unless a machine that wants it may use mobile data.
    func blocked(_ image: String) -> Bool {
        network == .needsWiFi && !entries.values.contains { $0.state.image.key == image && wantsJob($0) && mobileOK.contains($0.id) }
    }

    /// Images whose next download part may use mobile data (the transfer asks for each part).
    var mobileImages: Set<String> {
        Set(entries.values.filter { wantsJob($0) && mobileOK.contains($0.id) }.map { $0.state.image.key })
    }

    func wait(_ id: UUID) -> InstallWait? { entries[id]?.state.wait }

    func job(for id: UUID) -> Job? { entries[id].flatMap { jobs[$0.state.image.key] } }

    func cancelInfo(_ id: UUID) -> InstallCancelInfo? {
        guard let e = entries[id] else { return nil }
        let p = e.state.phase
        let offered = ![.finishing, .done, .cancelled].contains(p)
        return InstallCancelInfo(offered: offered, halfMadeDisk: p == .preparing && e.state.part == .unpack,
                                 canDeleteFile: !othersNeedFile(of: e))
    }

    func needsApp(_ id: UUID) -> Bool {
        guard let p = entries[id]?.state.phase else { return false }
        return !appActive && [.checking, .preparing, .finishing].contains(p)
    }

    func received(_ id: UUID) -> Int64 { job(for: id)?.received ?? (entries[id]?.state.image.downloadBytes ?? 0) }

    /// 0 to 1, weights download 60, check 5, disk 30, finish 5.
    func fraction(_ id: UUID) -> Double {
        guard let e = entries[id] else { return 0 }
        let w = Self.weights
        let phase = e.state.phase
        if phase == .done { return 1 }
        let job = jobs[e.state.image.key]
        let reachedDisk = [.preparing, .finishing].contains(phase) || job == nil || job?.phase == .ready
        var f: Double
        if reachedDisk {
            f = w.download + w.check
        } else if let job {
            let dl = [.checking, .needsApp].contains(job.phase) ? 1 : Self.clamp(job.received, job.image.downloadBytes)
            f = w.download * dl + (job.phase == .checking ? w.check * Self.clamp(job.checkDone, job.checkTotal) : 0)
        } else {
            f = 0
        }
        if phase == .preparing || (phase == .failed && e.prepareTotal > 0) || (phase == .cancelled && e.prepareTotal > 0) {
            f += w.disk * Self.prepareFraction(e)
        } else if phase == .finishing {
            f += w.disk
        }
        return min(f, 1)
    }

    func stageFraction(_ id: UUID) -> Double {
        guard let e = entries[id] else { return 0 }
        if e.state.phase == .preparing { return Self.prepareFraction(e) }
        guard let job = jobs[e.state.image.key] else { return 1 }
        return job.phase == .checking ? Self.clamp(job.checkDone, job.checkTotal) : Self.clamp(job.received, job.image.downloadBytes)
    }

    func row(_ id: UUID) -> InstallRow? {
        guard let e = entries[id] else { return nil }
        if needsApp(id) { return .openApp }
        func percent(_ f: Double) -> Int { Int((f * 100).rounded(.down)) }
        switch e.state.phase {
        case .queued, .downloading, .checking:
            return .downloading(percent: percent(stageFraction(id)))
        case .paused:
            return .onHold(done: received(id), total: e.state.image.downloadBytes)
        case .waiting:
            switch e.state.wait ?? .internet {
            case .wifi: return .waitingWiFi
            case .internet: return .waitingInternet
            case .storage(let n): return .waitingStorage(shortBy: n)
            case .otherMachine(let other): return .waitingOther(other)
            case .diskPreparation: return .waitingDisk
            case .openApp: return .openApp
            }
        case .preparing: return .preparing(percent: percent(Self.prepareFraction(e)))
        case .finishing: return .finishing
        case .failed: return .failed(e.state.failure ?? InstallFailure(.other))
        case .done: return .ready
        case .cancelled: return .cancelling
        }
    }

    var spaceStillNeeded: Int64 { space(adding: nil) }

    /// With one more install; a shared image counts its download once.
    func spaceIfAdding(_ image: InstallImage, received: Int64, downloadOnly: Bool = false) -> Int64 {
        space(adding: (image, received, downloadOnly))
    }

    private func space(adding extra: (image: InstallImage, received: Int64, downloadOnly: Bool)?) -> Int64 {
        var left: [String: Int64] = [:]
        var disks: [Int64] = []
        var decoded: Int64 = 0
        for e in ordered where isActive(e.id) && e.state.phase != .finishing {
            let image = e.state.image
            left[image.key] = max(image.downloadBytes - (jobs[image.key]?.received ?? image.downloadBytes), 0)
            if e.downloadOnly { continue }
            let u = image.unpackedBytes
            if e.state.phase == .preparing {
                let rest = Int64(Double(u) * (1 - Self.clamp(e.prepareDone, e.prepareTotal)))
                if e.state.part == .unpack { disks.append(rest) } else { disks.append(u); decoded = max(decoded, rest) }
            } else {
                disks.append(u)
                decoded = max(decoded, u)
            }
        }
        if let extra {
            if left[extra.image.key] == nil { left[extra.image.key] = max(extra.image.downloadBytes - extra.received, 0) }
            if !extra.downloadOnly {
                disks.append(extra.image.unpackedBytes)
                decoded = max(decoded, extra.image.unpackedBytes)
            }
        }
        return InstallSpace.queueNeeded(downloadsLeft: Array(left.values), diskRemaining: disks, decodedRemaining: decoded)
    }

    private static func clamp(_ done: Int64, _ total: Int64) -> Double {
        total > 0 ? min(max(Double(done) / Double(total), 0), 1) : 0
    }

    /// Decode is the first half of the disk, unpack the second.
    private static func prepareFraction(_ e: Entry) -> Double {
        let inner = clamp(e.prepareDone, e.prepareTotal)
        return e.state.part == .unpack ? 0.5 + 0.5 * inner : 0.5 * inner
    }

    // MARK: Events

    @discardableResult
    mutating func apply(_ event: InstallEvent) throws -> [InstallCommand] {
        var copy = self
        var cmds: [InstallCommand] = []
        try copy.handle(event, &cmds)
        copy.reschedule(&cmds)
        self = copy
        return cmds
    }

    struct RestoreFacts {
        var filesPresent: Set<String> = []
        var received: [String: Int64] = [:]
        var liveTransfers: Set<String> = []
        enum Folder { case none, partial, complete }
        var folder: [UUID: Folder] = [:]

        init() {}
    }

    /// Rebuilds from saved states; each stage starts again, a half-made folder goes first.
    static func restore(_ saved: [(id: UUID, state: InstallState)], downloadOnly: Set<UUID> = [], facts: RestoreFacts, network: InstallNetwork = .ok,
                        appActive: Bool = true, mobileData: Set<UUID> = []) -> (queue: InstallQueue, commands: [InstallCommand]) {
        var q = InstallQueue()
        q.network = network
        q.appActive = appActive
        q.mobileOK = mobileData
        var cmds: [InstallCommand] = []
        for (id, saved) in saved where saved.phase != .done {
            var state = saved
            switch saved.phase {
            case .preparing, .finishing:
                if facts.folder[id] == .complete {
                    state.phase = .finishing
                    state.part = nil
                    cmds.append(.finish(id))
                } else {
                    state.phase = .queued
                    state.part = nil
                    if facts.folder[id, default: .none] != .none { cmds.append(.removeFolder(id)) }
                }
            case .queued, .downloading, .checking:
                state.phase = .queued
                state.wait = nil
            case .waiting:
                if case .storage = saved.wait {} else { state.phase = .queued; state.wait = nil }
            case .paused, .failed, .cancelled, .done: break
            }
            q.entries[id] = Entry(id: id, order: q.nextOrder, downloadOnly: downloadOnly.contains(id), state: state)
            q.nextOrder += 1
            let image = state.image
            if q.jobs[image.key] == nil {
                let present = facts.filesPresent.contains(image.key)
                q.jobs[image.key] = Job(image: image, phase: present ? .ready : .idle,
                                       received: present ? image.downloadBytes : min(facts.received[image.key] ?? 0, image.downloadBytes))
            }
        }
        for image in q.jobs.keys.sorted() where facts.liveTransfers.contains(image) && q.jobs[image]!.phase == .idle {
            let wanted = q.entries.values.contains { $0.state.image.key == image && q.wantsJob($0) }
            if wanted && network != .offline && !q.blocked(image) {
                q.jobs[image]!.phase = .downloading
                cmds.append(.reattachTransfer(image: image))
            } else {
                q.jobs[image]!.phase = .stopping // the system's transfer is not wanted (now): stop it, keep the bytes
                cmds.append(.stopTransfer(image: image))
            }
        }
        q.reschedule(&cmds)
        return (q, cmds)
    }

    private func entry(_ id: UUID) throws -> Entry {
        guard let e = entries[id] else { throw InstallError.unknownMachine(id) }
        return e
    }

    private func wrong(_ what: String, _ e: Entry) -> InstallError {
        .wrongOrder("\(what) while \(e.state.phase.rawValue)")
    }

    private mutating func handle(_ event: InstallEvent, _ cmds: inout [InstallCommand]) throws {
        switch event {
        case .enqueue(let id, let image, let keep, let downloadOnly, let present, let received):
            guard entries[id] == nil else { throw InstallError.alreadyQueued(id) }
            entries[id] = Entry(id: id, order: nextOrder, downloadOnly: downloadOnly, state: InstallState(image: image, keepDownload: keep))
            nextOrder += 1
            if jobs[image.key] == nil {
                jobs[image.key] = Job(image: image, phase: present ? .ready : .idle, received: present ? image.downloadBytes : received)
            }

        case .pause(let id):
            var e = try entry(id)
            guard e.state.phase == .downloading, jobs[e.state.image.key]?.phase != .checking else { throw wrong("pause", e) }
            e.state.phase = .paused
            e.state.wait = nil
            entries[id] = e

        case .resume(let id):
            var e = try entry(id)
            let isStorageHold: Bool = { if case .storage = e.state.wait { return e.state.phase == .waiting }; return false }()
            guard e.state.phase == .paused || isStorageHold else { throw wrong("resume", e) }
            e.state.phase = .queued
            e.state.wait = nil
            entries[id] = e

        case .retry(let id):
            var e = try entry(id)
            guard e.state.phase == .failed, let failure = e.state.failure, failure.retryable else { throw wrong("retry", e) }
            let image = e.state.image.key
            if failure.redownloads {
                let busy = entries.values.contains { $0.id != id && $0.state.image.key == image && [.preparing, .finishing].contains($0.state.phase) }
                if busy { throw InstallError.fileInUse }
                if var job = jobs[image], ![.downloading, .checking, .stopping].contains(job.phase) {
                    job.phase = .idle
                    job.received = 0
                    job.checkDone = 0
                    jobs[image] = job
                    cmds.append(.deleteDownload(image: image))
                }
            }
            e.state.phase = .queued
            e.state.failure = nil
            e.state.wait = nil
            e.state.part = nil
            e.prepareDone = 0
            e.prepareTotal = 0
            entries[id] = e

        case .cancel(let id, let deleteFile):
            var e = try entry(id)
            guard let info = cancelInfo(id), info.offered else { throw InstallError.notOffered }
            let wasPreparing = e.state.phase == .preparing
            e.state.phase = .cancelled
            e.state.wait = nil
            e.state.deleteFile = deleteFile && info.canDeleteFile
            if wasPreparing {
                e.pending = .prepare
                cmds.append(.abortPrepare(id))
            }
            entries[id] = e

        case .forget(let id):
            let e = try entry(id)
            guard e.state.phase == .done else { throw wrong("forget", e) }
            entries[id] = nil

        case .network(let n):
            network = n

        case .mobileData(let id, let on):
            let e = try entry(id)
            guard e.state.phase != .done, e.state.phase != .cancelled else { throw wrong("mobileData", e) }
            if on { mobileOK.insert(id) } else { mobileOK.remove(id) }

        case .appActive(let a):
            appActive = a

        case .storageShort(let id, let shortBy):
            var e = try entry(id)
            guard [.queued, .waiting, .downloading, .paused].contains(e.state.phase) else { throw wrong("storageShort", e) }
            e.state.phase = .waiting
            e.state.wait = .storage(shortBy: shortBy)
            entries[id] = e

        case .fail(let id, let failure):
            var e = try entry(id)
            if e.state.phase == .cancelled {
                guard e.pending == .prepare else { return } // a late failure after the cancel: nothing to do
                e.pending = nil
                if preparer == id { preparer = nil }
                entries[id] = e
                return
            }
            guard [.queued, .waiting, .downloading, .paused, .checking, .preparing, .finishing].contains(e.state.phase) else { throw wrong("fail", e) }
            let wasPreparing = e.state.phase == .preparing
            if preparer == id { preparer = nil }
            e.state.phase = .failed
            e.state.failure = failure
            e.state.wait = nil
            entries[id] = e
            let key = e.state.image.key
            if failure.redownloads, wasPreparing, var job = jobs[key], job.phase == .ready {
                job.phase = .idle // the file failed its use: the next install fetches it again
                job.received = 0
                job.checkDone = 0
                jobs[key] = job
                cmds.append(.deleteDownload(image: key))
            }

        case .transferProgress(let image, let received):
            guard var job = jobs[image] else { throw InstallError.wrongOrder("progress for an image no machine holds") }
            guard job.phase == .downloading else { return } // late update after a stop
            job.received = received
            jobs[image] = job

        case .transferChecking(let image, let done, let total):
            guard var job = jobs[image] else { throw InstallError.wrongOrder("check progress for an image no machine holds") }
            guard job.phase == .downloading || job.phase == .checking else { return }
            job.phase = .checking
            job.received = job.image.downloadBytes
            job.checkDone = done
            job.checkTotal = total
            jobs[image] = job

        case .transferReady(let image):
            guard var job = jobs[image] else { throw InstallError.wrongOrder("transfer ready for an image no machine holds") }
            switch job.phase {
            case .downloading, .checking, .needsApp, .stopping: // a stop that came too late still leaves good files
                job.phase = .ready
                job.received = job.image.downloadBytes
                jobs[image] = job
                resolveTransferWaits(image, &cmds)
            case .idle, .ready: throw InstallError.wrongOrder("transfer ready while the job is \(job.phase)")
            }

        case .transferFailed(let image, let failure):
            guard var job = jobs[image] else { throw InstallError.wrongOrder("transfer failed for an image no machine holds") }
            switch job.phase {
            case .downloading, .checking, .needsApp:
                job.phase = .idle
                jobs[image] = job
                for (id, var e) in entries where e.state.image.key == image && wantsJob(e) {
                    e.state.phase = .failed
                    e.state.failure = failure
                    e.state.wait = nil
                    entries[id] = e
                }
            case .stopping: return // the stop wins; a failure of a transfer that was stopped is noise
            case .idle, .ready: throw InstallError.wrongOrder("transfer failed while the job is \(job.phase)")
            }

        case .transferStopped(let image):
            guard var job = jobs[image], job.phase == .stopping else { return } // a late answer
            job.phase = .idle
            jobs[image] = job
            resolveTransferWaits(image, &cmds)

        case .transferNeedsApp(let image):
            guard var job = jobs[image], job.phase == .downloading || job.phase == .checking else { return }
            job.phase = .needsApp
            jobs[image] = job

        case .prepareProgress(let id, let part, let done, let total):
            var e = try entry(id)
            guard e.state.phase == .preparing else {
                if e.state.phase == .cancelled { return }
                throw wrong("prepare progress", e)
            }
            e.state.part = part
            e.prepareDone = done
            e.prepareTotal = total
            entries[id] = e

        case .prepareDone(let id):
            var e = try entry(id)
            if e.state.phase == .cancelled, e.pending == .prepare {
                e.pending = nil
                if preparer == id { preparer = nil }
                entries[id] = e
                return
            }
            guard e.state.phase == .preparing else { throw wrong("prepare done", e) }
            preparer = nil
            e.state.phase = .finishing
            e.state.part = nil
            entries[id] = e
            cmds.append(.finish(id))

        case .prepareStopped(let id):
            var e = try entry(id)
            guard e.state.phase == .cancelled, e.pending == .prepare else { throw wrong("prepare stopped", e) }
            e.pending = nil
            if preparer == id { preparer = nil }
            entries[id] = e

        case .finishDone(let id):
            var e = try entry(id)
            guard e.state.phase == .finishing else { throw wrong("finish done", e) }
            e.state.phase = .done
            entries[id] = e
            let image = e.state.image.key
            if !e.state.keepDownload, !entries.values.contains(where: { $0.id != id && $0.state.image.key == image && needsFile($0) }) {
                cmds.append(.deleteDownload(image: image))
                jobs[image] = nil
            }

        case .cleanedUp(let id):
            let e = try entry(id)
            guard e.state.phase == .cancelled, e.cleanupSent else { throw wrong("cleaned up", e) }
            entries[id] = nil
        }
    }

    // MARK: Rules

    private func wantsJob(_ e: Entry) -> Bool {
        switch e.state.phase {
        case .queued, .downloading, .checking: return true
        case .waiting:
            if case .storage = e.state.wait { return false }
            return true
        default: return false
        }
    }

    /// Needs the image files now or after a Resume or Try Again.
    private func needsFile(_ e: Entry) -> Bool {
        switch e.state.phase {
        case .queued, .downloading, .paused, .waiting, .checking, .preparing: return true
        case .failed: return e.state.failure?.retryable ?? false
        case .finishing, .done, .cancelled: return false
        }
    }

    private func othersNeedFile(of e: Entry) -> Bool {
        entries.values.contains { $0.id != e.id && $0.state.image.key == e.state.image.key && needsFile($0) }
    }

    /// A transfer stopped: the cancels that waited for it clean up.
    private mutating func resolveTransferWaits(_ image: String, _ cmds: inout [InstallCommand]) {
        for (id, var e) in entries where e.pending == .transfer(image) {
            e.pending = nil
            e.cleanupSent = true
            entries[id] = e
            cmds.append(.cleanup(id, cleanup(for: e)))
        }
    }

    private func cleanup(for e: Entry) -> InstallCommand.Cleanup {
        var c = InstallCommand.Cleanup()
        if e.downloadOnly {
            c.removeFolder = false
            c.removeKeychain = false
            c.removeRecord = false
        }
        if e.state.deleteFile == true, !othersNeedFile(of: e) { c.deleteDownload = e.state.image.key } // not while another machine needs it
        return c
    }

    /// The one pass: stops, starts, wait reasons, who prepares.
    private mutating func reschedule(_ cmds: inout [InstallCommand]) {
        // 0. an install that ended takes its mobile data permission with it
        mobileOK = mobileOK.filter { id in entries[id].map { $0.state.phase != .done && $0.state.phase != .cancelled } ?? false }

        // 1. stop what nobody wants or the network does not allow; drop jobs nobody holds
        for image in jobs.keys.sorted() {
            guard var job = jobs[image] else { continue }
            let wanted = entries.values.contains { $0.state.image.key == image && wantsJob($0) }
            if job.phase == .downloading || job.phase == .checking || job.phase == .needsApp,
               !wanted || (job.phase == .downloading && blocked(image)) {
                job.phase = .stopping
                jobs[image] = job
                cmds.append(.stopTransfer(image: image))
            }
            let held = entries.values.contains { $0.state.image.key == image && needsFile($0) }
            if !held && (job.phase == .idle || job.phase == .ready) { jobs[image] = nil }
        }

        // cancelled machines: clean up now, or once their transfer has stopped
        for e in ordered where e.state.phase == .cancelled && e.pending == nil && !e.cleanupSent {
            if jobs[e.state.image.key]?.phase == .stopping {
                entries[e.id]?.pending = .transfer(e.state.image.key)
            } else {
                entries[e.id]?.cleanupSent = true
                cmds.append(.cleanup(e.id, cleanup(for: e)))
            }
        }

        // 2. start jobs, earliest machine first, up to the limit
        var running = jobs.values.filter { [.downloading, .checking, .needsApp, .stopping].contains($0.phase) }.count
        do { // offline still starts: the transfer waits for the network by itself
            let starts = jobs.keys.filter { image in
                jobs[image]!.phase == .idle && !blocked(image) && entries.values.contains { $0.state.image.key == image && wantsJob($0) }
            }.sorted { firstOrder($0) < firstOrder($1) }
            for image in starts where running < maxDownloads {
                jobs[image]!.phase = .downloading
                cmds.append(.startTransfer(image: image))
                running += 1
            }
        }

        if appActive {
            for image in jobs.keys.sorted() where jobs[image]!.phase == .needsApp {
                jobs[image]!.phase = .downloading
                cmds.append(.startTransfer(image: image))
            }
        }

        // 3. what each waiting machine shows
        for e in ordered where wantsJob(e) {
            guard let job = jobs[e.state.image.key] else { continue }
            switch job.phase {
            case .downloading:
                if network == .offline { set(e.id, .waiting, wait: .internet) } else { set(e.id, .downloading) }
            case .checking: set(e.id, .checking) // the check needs no network
            case .needsApp: set(e.id, .waiting, wait: .openApp)
            case .ready: break
            case .idle, .stopping:
                if blocked(e.state.image.key) {
                    set(e.id, .waiting, wait: .wifi)
                } else if let other = owner(otherThan: e.state.image.key) {
                    set(e.id, .waiting, wait: .otherMachine(other))
                } else if network == .offline {
                    set(e.id, .waiting, wait: .internet)
                } else if job.phase == .stopping, e.state.phase == .queued || e.state.phase == .waiting {
                    set(e.id, .downloading)
                } else if job.phase == .idle {
                    set(e.id, .queued)
                }
            }
        }

        // 4. one disk preparation at a time
        for e in ordered where wantsJob(e) && jobs[e.state.image.key]?.phase == .ready {
            if e.downloadOnly {
                set(e.id, .done)
            } else if !appActive {
                set(e.id, .waiting, wait: .openApp) // the disk is made in the front app
            } else if preparer == nil {
                preparer = e.id
                entries[e.id]?.state.phase = .preparing
                entries[e.id]?.state.wait = nil
                entries[e.id]?.state.part = .decode
                entries[e.id]?.prepareDone = 0
                entries[e.id]?.prepareTotal = 0
                cmds.append(.startPrepare(e.id))
            } else {
                set(e.id, .waiting, wait: .diskPreparation)
            }
        }
    }

    private func firstOrder(_ image: String) -> Int {
        entries.values.filter { $0.state.image.key == image && wantsJob($0) }.map(\.order).min() ?? Int.max
    }

    private func owner(otherThan image: String) -> UUID? {
        entries.values
            .filter { $0.state.image.key != image && jobs[$0.state.image.key].map { [.downloading, .checking, .needsApp].contains($0.phase) } == true && wantsJob($0) }
            .min { $0.order < $1.order }?.id
    }

    private mutating func set(_ id: UUID, _ phase: InstallPhase, wait: InstallWait? = nil) {
        entries[id]?.state.phase = phase
        entries[id]?.state.wait = wait
    }
}
