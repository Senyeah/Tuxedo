// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// Carries a system handler into a @Sendable closure.
final class UncheckedBox<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}

/// Fetches an entry's files in range parts on download tasks, so a background session goes on without the app.
/// Every step reads the files, so start after a relaunch, a stop or a crash is the same call; a stop loses the part in flight.
final class LinuxTransfer: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    enum Event: Equatable {
        /// Bytes of the whole entry; the firmware's check counts here.
        case progress(Int64)
        case checking(done: Int64, total: Int64)
        case needsApp
        case ready
        case failed(InstallFailure)
        case stopped
    }

    static let partSize: Int64 = 32 << 20

    private let events: @Sendable (String, Event) -> Void
    private let folder: URL
    private let segment: Int64
    private let maxRetries: Int
    private let retryDelay: @Sendable (Int) -> Double
    private let appInFront: @Sendable () -> Bool
    private let isOffline: @Sendable () -> Bool
    private let cellular: @Sendable () -> Bool
    /// The delegate queue; tests use it to order events.
    let queue = OperationQueue()
    private var session: URLSession!
    private var jobs: [String: Job] = [:]
    /// Images asked for and not stopped since (a start waits for the task list).
    private let wanted = NSLock()
    private var wantedImages: Set<String> = []
    private let sessionID: String
    private let handlerLock = NSLock()
    private var handler: (() -> Void)?
    private var eventsFinished = false

    private final class Job: @unchecked Sendable { // only the transfer queue touches it
        let image: LinuxImage
        var stopping = false
        var needsApp = false
        var task: URLSessionDownloadTask?
        var hash: CancelFlag?
        var retries = 0
        /// Bytes in before the running task.
        var base: Int64 = 0

        init(_ image: LinuxImage) { self.image = image }
    }

    private struct Step {
        var url: URL, dest: URL, bytes: Int64, sha: String, what: String
        var part: URL { dest.appendingPathExtension("part") }
        var validatorFile: URL { dest.appendingPathExtension("part.validator") }
    }

    /// A task's description: puts a part of a task that outlived the app in the right file.
    private struct Tag: Codable {
        var i: String // image key
        var p: String // part file name
        var s: Int64  // first byte asked for
        var e: Int64  // last byte asked for
        var t: Int64  // size of the whole file
    }

    init(folder: URL, configuration: URLSessionConfiguration, segment: Int64 = LinuxTransfer.partSize, maxRetries: Int = 6,
         retryDelay: @escaping @Sendable (Int) -> Double = { min(pow(2, Double($0)), 30) },
         appInFront: @escaping @Sendable () -> Bool = { true }, isOffline: @escaping @Sendable () -> Bool = { false },
         cellular: @escaping @Sendable () -> Bool = { true },
         events: @escaping @Sendable (String, Event) -> Void) {
        self.folder = folder
        self.segment = segment
        self.maxRetries = maxRetries
        self.retryDelay = retryDelay
        self.appInFront = appInFront
        self.isOffline = isOffline
        self.cellular = cellular
        self.events = events
        sessionID = configuration.identifier ?? ""
        super.init()
        queue.maxConcurrentOperationCount = 1
        queue.name = "tuxedo.linux-transfer"
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
    }

    /// The same identifier at every launch is how the system finds its tasks.
    static func backgroundConfiguration(wifiOnly: Bool) -> URLSessionConfiguration {
        let cfg = URLSessionConfiguration.background(withIdentifier: (Bundle.main.bundleIdentifier ?? "tuxedo") + ".linux-download")
        cfg.sessionSendsLaunchEvents = true
        cfg.isDiscretionary = false
        cfg.waitsForConnectivity = true
        cfg.allowsCellularAccess = true // each request carries the Wi-Fi only rule (LinuxTransfer.cellular)
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.urlCache = nil
        return cfg
    }

    // MARK: Calls

    /// Safe to call again for a running image, one waiting for the app, or one the system still transfers.
    func start(_ image: LinuxImage) {
        wanted.lock(); wantedImages.insert(image.key); wanted.unlock()
        session.getAllTasks { [self] tasks in
            queue.addOperation { [self] in
                wanted.lock(); let still = wantedImages.contains(image.key); wanted.unlock()
                guard still else { return }
                if let existing = jobs[image.key] {
                    if existing.needsApp { existing.needsApp = false; advance(existing) }
                    return
                }
                let job = Job(image)
                jobs[image.key] = job
                if let live = tasks.compactMap({ $0 as? URLSessionDownloadTask }).first(where: { tag(of: $0)?.i == image.key && $0.state == .running }) {
                    job.task = live
                    job.base = base(of: job)
                    return // its end calls advance
                }
                advance(job)
            }
        }
    }

    /// Stops the part in flight and the check; `.stopped` comes when nothing runs.
    func stop(_ imageKey: String) {
        wanted.lock(); wantedImages.remove(imageKey); wanted.unlock()
        queue.addOperation { [self] in
            guard let job = jobs[imageKey] else {
                // no job here, but the system may still run a task from before a relaunch
                session.getAllTasks { [self] tasks in
                    tasks.filter { tag(of: $0)?.i == imageKey }.forEach { $0.cancel() }
                    queue.addOperation { [self] in events(imageKey, .stopped) }
                }
                return
            }
            job.stopping = true
            job.hash?.cancel()
            job.task?.cancel()
            finishStop(job)
        }
    }

    /// Test hooks: a job that lost its context, and a stop set without its cancel.
    func dropJobsForTesting() { queue.addOperation { [self] in jobs = [:] } }

    func markStoppingForTesting(_ imageKey: String) { queue.addOperation { [self] in jobs[imageKey]?.stopping = true } }

    func liveImages() async -> Set<String> {
        await withCheckedContinuation { c in
            session.getAllTasks { tasks in
                c.resume(returning: Set(tasks.compactMap { t in (t as? URLSessionDownloadTask).flatMap { d in d.state == .running ? self.tag(of: d)?.i : nil } }))
            }
        }
    }

    /// Calls each handler once, on main: at once if the events already came.
    func backgroundEvents(identifier: String, done: @escaping () -> Void) {
        let box = UncheckedBox(done)
        guard identifier == sessionID else { DispatchQueue.main.async { box.value() }; return }
        handlerLock.lock()
        if eventsFinished {
            eventsFinished = false
            handlerLock.unlock()
            DispatchQueue.main.async { box.value() }
            return
        }
        let older = handler
        handler = { box.value() }
        handlerLock.unlock()
        if let older { DispatchQueue.main.async { older() } } // a second wake-up before the first ended: the first is done
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        handlerLock.lock()
        guard let done = handler else {
            eventsFinished = true
            handlerLock.unlock()
            return
        }
        handler = nil
        handlerLock.unlock()
        DispatchQueue.main.async { done() }
    }

    // MARK: Steps (on the queue)

    private func steps(_ image: LinuxImage) -> [Step] {
        let f = LinuxDownload.files(image, in: folder)
        return [Step(url: image.firmwareURL, dest: f.firmware, bytes: image.firmwareBytes, sha: image.firmwareSHA256, what: "firmware"),
                Step(url: image.diskURL, dest: f.disk, bytes: image.diskBytes, sha: image.diskSHA256, what: "disk")]
    }

    private func size(_ url: URL) -> Int64 { RangedDownload.size(of: url) }

    private func base(of job: Job) -> Int64 {
        var base: Int64 = 0
        for step in steps(job.image) {
            if step.bytes > 0 && size(step.dest) == step.bytes { base += step.bytes; continue }
            return base + min(size(step.part), step.bytes)
        }
        return base
    }

    private func finishStop(_ job: Job) {
        guard job.task == nil, job.hash == nil else { return }
        jobs[job.image.key] = nil
        events(job.image.key, .stopped)
    }

    private func fail(_ job: Job, _ failure: InstallFailure) {
        var failure = failure
        if failure.kind == .serverStopped { failure.bytes = base(of: job) }
        job.task = nil
        jobs[job.image.key] = nil
        events(job.image.key, .failed(failure))
    }

    /// The server file changed: what was fetched is of no use.
    private func failChanged(_ job: Job, _ step: Step?) {
        for s in step.map({ [$0] }) ?? steps(job.image) {
            try? FileManager.default.removeItem(at: s.part)
            try? FileManager.default.removeItem(at: s.validatorFile)
        }
        fail(job, InstallFailure(.damaged, detail: "The file on the server changed."))
    }

    /// Tries a part again after a wait, up to a cap; time offline is not counted.
    private func retryPart(_ job: Job, _ reason: String) {
        job.task = nil
        if !isOffline() { job.retries += 1 }
        guard job.retries <= maxRetries else {
            return fail(job, InstallFailure(.serverStopped, detail: reason))
        }
        let delay = retryDelay(max(job.retries, 1))
        DispatchQueue.global().asyncAfter(deadline: .now() + delay) { [self] in
            queue.addOperation { [self] in
                guard jobs[job.image.key] === job, !job.stopping, job.task == nil, job.hash == nil, !job.needsApp else { return }
                advance(job)
            }
        }
    }

    /// A part that came with no job waits beside its part file.
    private func parkedPrefix(_ step: Step) -> String { step.part.lastPathComponent + ".next." }

    private func adoptParked(_ step: Step) {
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.hasPrefix(parkedPrefix(step)) }
        for name in names {
            let url = folder.appendingPathComponent(name)
            if let at = Int64(name.dropFirst(parkedPrefix(step).count)), at == size(step.part) || at == 0 {
                _ = try? RangedDownload.append(url, to: step.part, at: at)
            }
            try? FileManager.default.removeItem(at: url)
        }
    }

    private func validator(of http: HTTPURLResponse?) -> String? {
        if let tag = http?.value(forHTTPHeaderField: "ETag"), !tag.hasPrefix("W/") { return tag }
        return http?.value(forHTTPHeaderField: "Last-Modified")
    }

    private func advance(_ job: Job) {
        guard !job.stopping else { finishStop(job); return }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var base: Int64 = 0
        for step in steps(job.image) {
            if step.bytes > 0 && size(step.dest) == step.bytes { base += step.bytes; continue }
            guard step.bytes > 0 else { return fail(job, InstallFailure(.other, detail: "The catalogue gives no size for the \(step.what).")) }
            try? FileManager.default.removeItem(at: step.dest) // a final name with the wrong size is not a good file
            adoptParked(step)
            var have = size(step.part)
            if have > step.bytes { try? FileManager.default.removeItem(at: step.part); have = 0 }
            if have == 0 { try? FileManager.default.removeItem(at: step.validatorFile) }
            if have == step.bytes {
                guard appInFront() else {
                    job.needsApp = true
                    events(job.image.key, .needsApp)
                    return
                }
                return check(job, step, base: base)
            }
            guard let request = RangedDownload.nextRequest(have: have, total: step.bytes, segment: segment) else { return }
            var urlRequest = URLRequest(url: step.url)
            urlRequest.setValue(request.header, forHTTPHeaderField: "Range")
            if have > 0, let known = try? String(contentsOf: step.validatorFile, encoding: .utf8), !known.isEmpty {
                urlRequest.setValue(known, forHTTPHeaderField: "If-Range")
            }
            urlRequest.cachePolicy = .reloadIgnoringLocalCacheData
            urlRequest.allowsCellularAccess = cellular() // read for each part, so the Installing switch acts at once
            let task = session.downloadTask(with: urlRequest)
            task.taskDescription = (try? JSONEncoder().encode(Tag(i: job.image.key, p: step.part.lastPathComponent, s: request.start, e: request.end, t: step.bytes)))
                .flatMap { String(data: $0, encoding: .utf8) }
            job.task = task
            job.base = base + have
            events(job.image.key, .progress(base + have))
            task.resume()
            return
        }
        jobs[job.image.key] = nil
        events(job.image.key, .ready)
    }

    private func check(_ job: Job, _ step: Step, base: Int64) {
        let flag = CancelFlag()
        job.hash = flag
        let id = job.image.key, isDisk = step.what == "disk"
        Task.detached(priority: .utility) { [self] in
            var outcome: Result<Void, Error>
            do {
                try FileHash.verify(step.part, expected: step.sha, what: step.what, progress: { done in
                    self.events(id, isDisk ? .checking(done: done, total: step.bytes) : .progress(base + done))
                }, cancelled: { flag.isSet })
                try FileManager.default.moveItem(at: step.part, to: step.dest)
                try? FileManager.default.removeItem(at: step.validatorFile)
                outcome = .success(())
            } catch { outcome = .failure(error) }
            queue.addOperation { [self] in
                job.hash = nil
                switch outcome {
                case .success: advance(job)
                case .failure(let error):
                    if error is CancellationError || job.stopping { finishStop(job) }
                    else { fail(job, InstallFailure(.damaged, detail: error.localizedDescription)) }
                }
            }
        }
    }

    // MARK: URLSession

    private func tag(of task: URLSessionTask) -> Tag? {
        task.taskDescription.flatMap { $0.data(using: .utf8) }.flatMap { try? JSONDecoder().decode(Tag.self, from: $0) }
    }

    private func step(for tag: Tag, of job: Job) -> Step? {
        steps(job.image).first { $0.part.lastPathComponent == tag.p }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard let tag = tag(of: downloadTask), let job = jobs[tag.i], job.task?.taskIdentifier == downloadTask.taskIdentifier, !job.stopping else { return }
        // A whole file in answer to a range after a validator was sent: the file changed. Do not fetch all of it.
        if tag.s > 0, let http = downloadTask.response as? HTTPURLResponse, http.statusCode == 200,
           let step = step(for: tag, of: job), FileManager.default.fileExists(atPath: step.validatorFile.path) {
            downloadTask.cancel()
            return failChanged(job, step)
        }
        events(tag.i, .progress(job.base + totalBytesWritten))
    }

    /// The temporary file is gone when this returns: append the part here.
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let tag = tag(of: downloadTask) else { return }
        let part = folder.appendingPathComponent(tag.p)
        let http = downloadTask.response as? HTTPURLResponse
        let validatorFile = part.deletingPathExtension().appendingPathExtension("part.validator")
        let known = (try? String(contentsOf: validatorFile, encoding: .utf8)).flatMap { $0.isEmpty ? nil : $0 }
        let verdict = RangedDownload.judge(status: http?.statusCode ?? 0, contentRange: http?.value(forHTTPHeaderField: "Content-Range"),
                                           bodyBytes: size(location), request: .init(start: tag.s, end: tag.e), total: tag.t, hadValidator: known != nil)
        guard let job = jobs[tag.i] else {
            // No job: park a part that fits the part file, so a later start can take it.
            guard verdict == .append || verdict == .replace, size(part) == tag.s || verdict == .replace else { return }
            let parked = folder.appendingPathComponent(tag.p + ".next.\(verdict == .replace ? 0 : tag.s)")
            try? FileManager.default.removeItem(at: parked)
            try? FileManager.default.moveItem(at: location, to: parked)
            return
        }
        // Only the running task of a running job adds to the part file.
        guard job.task?.taskIdentifier == downloadTask.taskIdentifier, !job.stopping else { return }
        job.task = nil
        let step = step(for: tag, of: job)
        if let new = validator(of: http), let known, new != known { return failChanged(job, step) }
        do {
            switch verdict {
            case .append:
                guard size(part) == tag.s else { return advance(job) } // the part file moved under the task: look again
                _ = try RangedDownload.append(location, to: part, at: tag.s)
            case .replace: _ = try RangedDownload.append(location, to: part, at: 0)
            case .retry(let reason): return retryPart(job, reason)
            case .refused(let failure):
                if failure.kind == .damaged { return failChanged(job, step) }
                return fail(job, failure)
            }
        } catch {
            return fail(job, error as? InstallFailure ?? InstallFailure(.other, detail: error.localizedDescription))
        }
        if known == nil, let new = validator(of: http) { try? new.write(to: validatorFile, atomically: true, encoding: .utf8) }
        job.retries = 0
        advance(job)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let tag = tag(of: task), let job = jobs[tag.i], job.task?.taskIdentifier == task.taskIdentifier else { return } // handled, or not ours
        // The part did not arrive: stopped, or the connection failed. What was appended before stays.
        job.task = nil
        if job.stopping { finishStop(job); return }
        let ns = error as NSError?
        let fatal: Set<Int> = [NSURLErrorBadURL, NSURLErrorUnsupportedURL, NSURLErrorAppTransportSecurityRequiresSecureConnection, NSURLErrorServerCertificateUntrusted]
        if let ns, ns.domain == NSURLErrorDomain, fatal.contains(ns.code) {
            return fail(job, InstallFailure(.serverStopped, detail: ns.localizedDescription))
        }
        retryPart(job, ns?.localizedDescription ?? "The download ended early.")
    }
}
