// SPDX-License-Identifier: GPL-2.0-or-later
import Network
import SwiftUI
import UIKit

extension InstallImage {
    init(_ i: LinuxImage) {
        self.init(id: i.id, name: i.name, version: i.version, kind: i.kind, diskURL: i.diskURL, diskBytes: i.diskBytes, diskSHA256: i.diskSHA256,
                  unpackedBytes: i.unpackedBytes, logicalBytes: i.logicalBytes, firmwareURL: i.firmwareURL, firmwareBytes: i.firmwareBytes,
                  firmwareSHA256: i.firmwareSHA256, kernel: i.kernel, minBuild: i.minBuild, touch: i.touch, guestUser: i.guestUser)
    }

    var linux: LinuxImage {
        LinuxImage(id: id, name: name, version: version, kind: kind, diskURL: diskURL, diskBytes: diskBytes, diskSHA256: diskSHA256,
                   unpackedBytes: unpackedBytes, logicalBytes: logicalBytes, firmwareURL: firmwareURL, firmwareBytes: firmwareBytes,
                   firmwareSHA256: firmwareSHA256, kernel: kernel, minBuild: minBuild, touch: touch, guestUser: guestUser)
    }
}

/// The Linux side of the Install view: the catalogue, and the installs. The queue (InstallQueue) decides; this class
/// does what it says (transfers, the disk, the machine list) and tells it what happened.
/// `phase`, `received` and `expected` follow one install for the present Install screen.
@MainActor
final class LinuxInstaller: ObservableObject {
    static let shared = LinuxInstaller()

    enum Catalogue: Equatable {
        case none
        case loading
        case loaded([LinuxImage])
        case failed(String)
    }

    enum Phase: Equatable {
        case idle
        case downloading
        case checking
        case downloaded
        case decoding
        case unpacking
        case finishing
        case installed(UUID)
        case failed(String)
    }

    /// What the user chose for the new machine.
    struct Options {
        var name: String
        var ramMB: Int
        var diskBytes: Int64
        var keepDownload: Bool
    }

    @Published private(set) var catalogue: Catalogue = .none
    @Published private(set) var phase: Phase = .idle {
        didSet { if let n = Self.stage(phase) { reached = max(reached, n) } }
    }
    /// The furthest of the four Install steps so far: the download and its check alternate for firmware and disk.
    private(set) var reached = 0
    @Published private(set) var current: LinuxImage?
    @Published private(set) var received: Int64 = 0
    @Published private(set) var expected: Int64 = 0
    /// Every install, for the screens that show more than one.
    @Published private(set) var queue = InstallQueue()

    /// The install the Install screen shows.
    private(set) var followed: UUID?
    private var started = false
    private var restored = false
    private var afterRestore: [() -> Void] = []
    private var transfer: LinuxTransfer?
    private var images: [String: LinuxImage] = [:]
    private var persisted: [UUID: InstallState] = [:]
    private var prepareFlags: [UUID: CancelFlag] = [:]
    private var network = InstallNetwork.ok
    private var appActive = true
    private var grace = UIBackgroundTaskIdentifier.invalid
    private var monitor: NWPathMonitor?

    nonisolated static var folder: URL { LinuxDownload.folder(root: MachinePaths.root) }
    nonisolated static let wifiOnlyKey = "tux.install.wifiOnly"

    var busy: Bool { [.downloading, .checking, .decoding, .unpacking, .finishing].contains(phase) }

    func refresh() async {
        guard let url = LinuxCatalogue.configuredURL else { catalogue = .none; return }
        catalogue = .loading
        do {
            let images = try await LinuxCatalogue.fetch(url)
            catalogue = .loaded(images)
            TuxLog.log("linux", "catalogue: \(images.count) images from \(url.absoluteString)")
        } catch {
            catalogue = .failed(error.localizedDescription)
            TuxLog.log("linux", "catalogue failed: \(error.localizedDescription)")
        }
    }

    /// Download 0, Check 1, Unpack 2 (decode and unpack), Finish 3.
    static func stage(_ phase: Phase) -> Int? {
        switch phase {
        case .downloading: return 0
        case .checking: return 1
        case .decoding, .unpacking: return 2
        case .finishing: return 3
        default: return nil
        }
    }

    // MARK: Start and relaunch

    /// Opens the transfer session and rebuilds the queue from the machines that were still installing. The app
    /// delegate calls it at every launch, so a transfer that the system kept finds its session again.
    func start() {
        guard !started else { return }
        started = true
        let wifiOnly = UserDefaults.standard.bool(forKey: Self.wifiOnlyKey)
        let throttle = ProgressThrottle()
        transfer = LinuxTransfer(folder: Self.folder, configuration: LinuxTransfer.backgroundConfiguration(wifiOnly: wifiOnly)) { image, event in
            let quiet: Bool = { switch event { case .progress, .checking: return true; default: return false } }()
            if quiet && !throttle.allow(false) { return }
            DispatchQueue.main.async { MainActor.assumeIsolated { LinuxInstaller.shared.transferEvent(image, event) } }
        }
        watchNetwork()
        for name in [UIApplication.didEnterBackgroundNotification, UIApplication.willEnterForegroundNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { note in
                let active = note.name == UIApplication.willEnterForegroundNotification
                MainActor.assumeIsolated { LinuxInstaller.shared.appChanged(active: active) }
            }
        }
        Task { await restore() }
    }

    /// The app delegate's handleEventsForBackgroundURLSession: runs `done` once the system has delivered its events.
    func backgroundEvents(done: @escaping () -> Void) {
        start()
        let call = UncheckedBox(done)
        transfer?.backgroundEventsDone = { call.value() }
    }

    private func folderFact(_ id: UUID) -> InstallQueue.RestoreFacts.Folder {
        let fm = FileManager.default
        let dir = Machines.directory(for: id)
        guard fm.fileExists(atPath: dir.path) else { return .none }
        let done = fm.fileExists(atPath: dir.appendingPathComponent(MachinePaths.installedMarker).path)
            && !fm.fileExists(atPath: dir.appendingPathComponent(MachinePaths.installingMarker).path)
            && fm.fileExists(atPath: dir.appendingPathComponent("disk.img").path)
        return done ? .complete : .partial
    }

    private func restore() async {
        let live = await transfer?.liveImages() ?? []
        let saved = Machines.shared.installing.sorted { $0.added < $1.added }.compactMap { m in m.install.map { (id: m.id, state: $0) } }
        var facts = InstallQueue.RestoreFacts()
        for (id, state) in saved {
            let image = state.image.linux
            images[image.id] = image
            if LinuxDownload.haveAll(image, in: Self.folder) { facts.filesPresent.insert(image.id) }
            facts.received[image.id] = LinuxDownload.present(image, in: Self.folder)
            if live.contains(image.id) { facts.liveTransfers.insert(image.id) }
            facts.folder[id] = folderFact(id)
            persisted[id] = state
        }
        for image in live where !saved.contains(where: { $0.state.image.id == image }) { transfer?.stop(image) } // nobody wants it
        let result = InstallQueue.restore(saved, facts: facts, network: network, appActive: appActive)
        queue = result.queue
        restored = true
        TuxLog.log("linux", "restored \(saved.count) installs, \(live.count) system transfers")
        run(result.commands)
        persist()
        // a hold for space that has eased goes on by itself
        for e in queue.ordered where e.state.phase == .waiting {
            if case .storage = e.state.wait { resume(e.id) }
        }
        if followed == nil, let e = queue.ordered.first(where: { ![.cancelled, .done].contains($0.state.phase) }) {
            follow(e.id)
        }
        syncScreen()
        let pending = afterRestore
        afterRestore = []
        pending.forEach { $0() }
    }

    private func whenRestored(_ body: @escaping () -> Void) {
        start()
        if restored { body() } else { afterRestore.append(body) }
    }

    // MARK: What the screens call

    func reset() {
        guard !busy else { return }
        // a failed install the person leaves is cancelled: nothing of it stays listed (its download stays)
        if let id = followed, queue.phase(id) == .failed { apply(.cancel(id, deleteFile: false)) }
        if let id = followed, queue.phase(id) == .done { apply(.forget(id)) }
        followed = nil
        phase = .idle
        current = nil
    }

    /// For Autopilot's installed-demo: the Installed screen for a machine that is already listed.
    func showInstalled(_ id: UUID) {
        guard !busy else { return }
        followed = nil
        phase = .installed(id)
    }

    /// Fetches the image and stops: no machine.
    func download(_ image: LinuxImage) {
        guard !busy else { return }
        holdScreen(image)
        whenRestored { [self] in
            do {
                try LinuxCatalogue.checkBuild(image, appBuild: LinuxCatalogue.appBuild)
                try LinuxCatalogue.checkGuest(image)
                try LinuxCatalogue.checkSpace(image, free: freeBytes(), alreadyDownloaded: LinuxDownload.present(image, in: Self.folder))
            } catch {
                phase = .failed(error.localizedDescription)
                return
            }
            let id = UUID()
            images[image.id] = image
            apply(.enqueue(id: id, image: InstallImage(image), keepDownload: true, downloadOnly: true,
                           filesPresent: LinuxDownload.haveAll(image, in: Self.folder), received: LinuxDownload.present(image, in: Self.folder)))
            follow(id)
        }
    }

    /// Downloads what is missing, then unpacks it into a new machine in the list.
    func install(_ image: LinuxImage, options: Options) {
        guard !busy else { return }
        holdScreen(image)
        whenRestored { [self] in
            do { follow(try enqueue(image, options: options)) } catch { phase = .failed(error.localizedDescription) }
        }
    }

    /// Until the queue is rebuilt the screen already shows the install, so a caller that waits on `busy` waits.
    private func holdScreen(_ image: LinuxImage) {
        guard !restored else { return }
        followed = nil
        reached = 0
        current = image
        received = 0
        expected = image.downloadBytes
        phase = .downloading
    }

    /// Queues an install and returns the new machine's id. The machine is listed as installing from now on.
    /// Throws what stops it at the start: a newer app is needed, no room, a disk that is too small.
    @discardableResult
    func enqueue(_ image: LinuxImage, options: Options) throws -> UUID {
        start()
        try LinuxCatalogue.checkBuild(image, appBuild: LinuxCatalogue.appBuild)
        try LinuxCatalogue.checkGuest(image)
        try LinuxUnpack.checkDisk(options.diskBytes, for: image)
        try checkSpace(image)
        let name = options.name.trimmingCharacters(in: .whitespaces)
        var machine = VirtualMachine(name: name.isEmpty ? "Debian" : name, ramMB: options.ramMB, diskBytes: options.diskBytes)
        machine.osName = image.name
        if image.touch == true { machine.touchInput = true }
        machine.guestUser = image.guestUser
        machine.install = InstallState(image: InstallImage(image), keepDownload: options.keepDownload)
        images[image.id] = image
        persisted[machine.id] = machine.install
        Machines.shared.addInstalling(machine)
        Machines.excludeFromBackup(Machines.root)
        TuxLog.log("linux", "installing \(image.id) \(image.version) as \(machine.name): \(ByteText.string(UInt64(options.diskBytes))) disk, \(options.ramMB) MB")
        guard apply(.enqueue(id: machine.id, image: InstallImage(image), keepDownload: options.keepDownload, downloadOnly: false,
                             filesPresent: LinuxDownload.haveAll(image, in: Self.folder), received: LinuxDownload.present(image, in: Self.folder))) else {
            Machines.shared.delete(machine.id)
            throw LinuxError.text("Tuxedo could not queue the install.")
        }
        return machine.id
    }

    func pause(_ id: UUID) { apply(.pause(id)) }

    /// Resume checks the room first: with too little, the install waits for storage.
    func resume(_ id: UUID) {
        guard let short = shortage(id) else { apply(.resume(id)); return }
        apply(.storageShort(id, shortBy: short))
    }

    /// Try Again and Download Again. False when there is no room yet or the queue refused.
    @discardableResult
    func retry(_ id: UUID) -> Bool {
        if shortage(id) != nil { return false }
        return apply(.retry(id))
    }

    func cancelInfo(_ id: UUID) -> InstallCancelInfo? { queue.cancelInfo(id) }

    func cancel(_ id: UUID, deleteFile: Bool) { apply(.cancel(id, deleteFile: deleteFile)) }

    /// The name of the install the Install screen shows, for the cancel alert.
    var followedName: String? {
        followed.flatMap { id in Machines.shared.installing.first { $0.id == id }?.name }
    }

    var followedCancelInfo: InstallCancelInfo? { followed.flatMap { queue.cancelInfo($0) } }

    func cancelFollowed(deleteFile: Bool) {
        if let id = followed { cancel(id, deleteFile: deleteFile) }
    }

    func deleteDownload(_ image: LinuxImage) {
        guard !busy, !queue.isImageNeeded(image.id) else { return } // another machine's install still needs the file
        LinuxDownload.delete(image, in: Self.folder, others: catalogueImages)
        objectWillChange.send()
    }

    // MARK: Space

    private var catalogueImages: [LinuxImage] {
        if case .loaded(let all) = catalogue { return all }
        return []
    }

    private func freeBytes() -> Int64 {
        (try? URL(fileURLWithPath: NSHomeDirectory()).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage ?? 0
    }

    /// The queue's own need, with this install added: download left once for each image, a disk for each machine.
    private func checkSpace(_ image: LinuxImage) throws {
        let needed = queue.spaceIfAdding(InstallImage(image), received: LinuxDownload.present(image, in: Self.folder))
        let free = freeBytes()
        if InstallSpace.shortBy(needed: needed, free: free) != nil {
            throw LinuxError.text("This install needs about \(LinuxCatalogue.sizeText(needed)) free; this device has \(LinuxCatalogue.sizeText(free)).")
        }
    }

    private func shortage(_ id: UUID) -> Int64? {
        guard let e = queue.entries[id] else { return nil }
        let image = e.state.image
        let left = max(image.downloadBytes - queue.received(id), 0)
        return InstallSpace.shortBy(needed: InstallSpace.peak(unpacked: image.unpackedBytes, downloadLeft: left), free: freeBytes())
    }

    // MARK: Events in, commands out

    @discardableResult
    private func apply(_ event: InstallEvent) -> Bool {
        do {
            let commands = try queue.apply(event)
            persist()
            run(commands)
            syncScreen()
            return true
        } catch {
            TuxLog.log("linux", "install event refused (\(error)): \(event)")
            return false
        }
    }

    /// The states that must survive a kill go on the machine records.
    private func persist() {
        for (id, entry) in queue.entries where !entry.downloadOnly && entry.state.phase != .done && persisted[id] != entry.state {
            persisted[id] = entry.state
            Machines.shared.setInstall(id, entry.state)
        }
    }

    private func run(_ commands: [InstallCommand]) {
        for command in commands {
            switch command {
            case .startTransfer(let image), .reattachTransfer(let image):
                if let linux = linuxImage(image) { transfer?.start(linux) }
            case .stopTransfer(let image):
                transfer?.stop(image)
            case .deleteDownload(let image):
                if let linux = linuxImage(image) { LinuxDownload.delete(linux, in: Self.folder, others: catalogueImages) }
            case .removeFolder(let id):
                try? FileManager.default.removeItem(at: Machines.directory(for: id))
            case .startPrepare(let id):
                prepare(id)
            case .abortPrepare(let id):
                prepareFlags[id]?.cancel()
            case .finish(let id):
                finishInstall(id)
            case .cleanup(let id, let c):
                cleanup(id, c)
            }
        }
    }

    private func linuxImage(_ id: String) -> LinuxImage? {
        images[id] ?? queue.jobs[id]?.image.linux
    }

    private func transferEvent(_ image: String, _ event: LinuxTransfer.Event) {
        guard restored else { return }
        switch event {
        case .progress(let n): apply(.transferProgress(image: image, received: n))
        case .checking(let done, let total): apply(.transferChecking(image: image, done: done, total: total))
        case .ready:
            Machines.excludeFromBackup(Self.folder)
            TuxLog.log("linux", "\(image) downloaded and checked")
            apply(.transferReady(image: image))
        case .failed(let failure):
            TuxLog.log("linux", "\(image) failed: \(failure.errorDescription ?? "")")
            apply(.transferFailed(image: image, failure))
        case .stopped: apply(.transferStopped(image: image))
        }
    }

    // MARK: The disk

    private func prepare(_ id: UUID) {
        guard let machine = Machines.shared.installing.first(where: { $0.id == id }), let state = machine.install else {
            apply(.fail(id, InstallFailure(.other, detail: "The machine is not in the list.")))
            return
        }
        let image = state.image.linux
        do {
            try LinuxCatalogue.checkUnpackSpace(image, free: freeBytes())
        } catch {
            let short = InstallSpace.shortBy(needed: image.unpackSpaceNeeded, free: freeBytes())
            apply(.fail(id, InstallFailure(.lowStorage, bytes: short, detail: error.localizedDescription)))
            return
        }
        let flag = CancelFlag()
        prepareFlags[id] = flag
        let throttle = ProgressThrottle()
        var planned = machine
        planned.install = nil
        let dir = machine.directory, bytes = machine.diskBytes
        let files = LinuxDownload.files(image, in: Self.folder)
        TuxLog.log("linux", "making \(machine.name) (\(id))")
        Task.detached {
            var result: Result<Void, Error>
            do {
                try LinuxUnpack.make(image, files: files, into: dir, machine: planned, diskBytes: bytes, cancelled: { flag.isSet }) { stage, done, total in
                    guard throttle.allow(done >= total) else { return }
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated { LinuxInstaller.shared.prepareProgress(id, stage == .decode ? .decode : .unpack, done, total) }
                    }
                }
                result = .success(())
            } catch { result = .failure(error) }
            let outcome = result
            await MainActor.run { LinuxInstaller.shared.prepareEnded(id, outcome, cancelled: flag.isSet) }
        }
    }

    private func prepareProgress(_ id: UUID, _ part: PreparePart, _ done: Int64, _ total: Int64) {
        guard queue.phase(id) == .preparing else { return } // a late update after the end
        apply(.prepareProgress(id, part, done: done, total: total))
    }

    private func prepareEnded(_ id: UUID, _ result: Result<Void, Error>, cancelled: Bool) {
        prepareFlags[id] = nil
        switch result {
        case .success:
            apply(.prepareDone(id))
        case .failure(let error):
            if cancelled || error is CancellationError {
                apply(.prepareStopped(id))
            } else {
                TuxLog.log("linux", "making \(id) failed: \(error.localizedDescription)")
                let wrongSize = (error as? LinuxError)?.message == LinuxUnpack.wrongSizeText
                apply(.fail(id, InstallFailure(wrongSize ? .wrongSize : .prepareFailed, detail: error.localizedDescription)))
            }
        }
    }

    /// The disk is whole: the machine joins the list. The queue then deletes the download if it was not kept.
    private func finishInstall(_ id: UUID) {
        guard Machines.shared.installing.contains(where: { $0.id == id }) else {
            apply(.fail(id, InstallFailure(.other, detail: "The machine is not in the list.")))
            return
        }
        Machines.shared.finishInstall(id)
        if let m = Machines.shared.all.first(where: { $0.id == id }) {
            TuxLog.log("linux", "made \(m.name) (\(id)), \(ByteText.string(UInt64(m.diskBytes))) disk")
        }
        apply(.finishDone(id))
    }

    private func cleanup(_ id: UUID, _ c: InstallCommand.Cleanup) {
        if c.removeRecord {
            Machines.shared.delete(id) // folder, Keychain item and record
        } else {
            if c.removeFolder { try? FileManager.default.removeItem(at: Machines.directory(for: id)) }
            if c.removeKeychain { KeychainStore.removeAll(machine: id) }
        }
        if let image = c.deleteDownload, let linux = linuxImage(image) {
            LinuxDownload.delete(linux, in: Self.folder, others: catalogueImages)
        }
        persisted[id] = nil
        apply(.cleanedUp(id))
    }

    // MARK: The Install screen

    private func follow(_ id: UUID) {
        followed = id
        reached = 0
        syncScreen()
    }

    /// The present screen has one phase: this maps the followed install onto it.
    private func syncScreen() {
        updateIdle()
        guard let id = followed else { return }
        guard let e = queue.entries[id], e.state.phase != .cancelled else {
            followed = nil
            current = nil
            phase = .idle
            return
        }
        let image = e.state.image
        current = images[image.id] ?? image.linux
        var next: Phase
        var have: Int64 = 0, total: Int64 = 0
        switch e.state.phase {
        case .queued, .waiting, .paused, .downloading:
            next = .downloading
            have = queue.received(id)
            total = image.downloadBytes
        case .checking:
            next = .checking
            have = queue.job(for: id)?.checkDone ?? 0
            total = queue.job(for: id)?.checkTotal ?? image.diskBytes
        case .preparing:
            next = e.state.part == .unpack ? .unpacking : .decoding
            have = e.prepareDone
            total = e.prepareTotal > 0 ? e.prepareTotal : image.diskBytes
        case .finishing:
            next = .finishing
        case .done:
            next = e.downloadOnly ? .downloaded : .installed(id)
        case .failed:
            next = .failed(e.state.failure?.errorDescription ?? "The install stopped.")
        case .cancelled:
            next = .idle
        }
        if phase != next { phase = next }
        if received != have { received = have }
        if expected != total { expected = total }
    }

    // MARK: The device

    private func watchNetwork() {
        let m = NWPathMonitor()
        m.pathUpdateHandler = { path in
            let state = InstallNetwork.from(satisfied: path.status == .satisfied, expensive: path.isExpensive, constrained: path.isConstrained,
                                            wifiOnly: UserDefaults.standard.bool(forKey: LinuxInstaller.wifiOnlyKey))
            DispatchQueue.main.async { MainActor.assumeIsolated { LinuxInstaller.shared.networkChanged(state) } }
        }
        m.start(queue: DispatchQueue.global(qos: .utility))
        monitor = m
    }

    private func networkChanged(_ state: InstallNetwork) {
        guard state != network else { return }
        network = state
        if restored { apply(.network(state)) }
    }

    private func appChanged(active: Bool) {
        appActive = active
        if restored { apply(.appActive(active)) }
    }

    /// The screen stays awake while an install runs, and iOS gives a little time when the app leaves.
    private func updateIdle() {
        let active = queue.ordered.contains { e in
            switch e.state.phase {
            case .queued, .downloading, .checking, .preparing, .finishing: return true
            case .waiting: if case .storage = e.state.wait { return false } else { return true }
            default: return false
            }
        }
        UIApplication.shared.isIdleTimerDisabled = active
        if active {
            if grace == .invalid {
                grace = UIApplication.shared.beginBackgroundTask(withName: "Tuxedo Linux install") {
                    MainActor.assumeIsolated { LinuxInstaller.shared.endGrace() }
                }
            }
        } else {
            endGrace()
        }
    }

    private func endGrace() {
        guard grace != .invalid else { return }
        UIApplication.shared.endBackgroundTask(grace)
        grace = .invalid
    }
}

/// Lets a system completion handler cross into a @Sendable closure; it is called once, on the main thread.
final class UncheckedBox<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}

/// Lets about 5 progress updates per second through, so the main actor does not queue one per chunk.
final class ProgressThrottle: @unchecked Sendable {
    private let lock = NSLock()
    private var last = Date.distantPast

    func allow(_ force: Bool) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let now = Date()
        guard force || now.timeIntervalSince(last) >= 0.2 else { return false }
        last = now
        return true
    }
}
