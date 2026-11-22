// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// Fetches a catalogue entry's firmware and disk into one folder on a URLSession of download tasks, so that a
/// background session can carry it on while the app is away. Each task asks for one part of the file (a range
/// request); the part is checked and appended to the file's `.part` file when the task ends, and the next one
/// starts. Every step reads where it stands from the files, so a start after a relaunch, a stop or a crash is
/// the same call. A stop loses only the part in flight. Each file gets its final name after its SHA-256 matched.
final class LinuxTransfer: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    enum Event: Equatable {
        /// Bytes of the whole entry that are in (the firmware's check counts here: it is small).
        case progress(Int64)
        /// The disk's check.
        case checking(done: Int64, total: Int64)
        /// Both files are whole and checked.
        case ready
        case failed(InstallFailure)
        /// A stop landed: nothing runs for the image now.
        case stopped
    }

    static let partSize: Int64 = 32 << 20

    /// Called on the transfer's own queue.
    private let events: @Sendable (String, Event) -> Void
    private let folder: URL
    private let segment: Int64
    private let queue = OperationQueue()
    private var session: URLSession!
    private var jobs: [String: Job] = [:]
    /// Images asked for and not stopped since: a start that waits for the system's task list checks it.
    private let wanted = NSLock()
    private var wantedImages: Set<String> = []
    /// Set by the app delegate's background-events call; run when the system has delivered what it kept.
    var backgroundEventsDone: (@Sendable () -> Void)?

    private final class Job: @unchecked Sendable { // only the transfer queue touches it
        let image: LinuxImage
        var stopping = false
        var task: URLSessionDownloadTask?
        var hash: CancelFlag?
        /// Bytes of the entry in before the running task, so progress is real bytes.
        var base: Int64 = 0

        init(_ image: LinuxImage) { self.image = image }
    }

    private struct Step {
        var url: URL, dest: URL, bytes: Int64, sha: String, what: String
        var part: URL { dest.appendingPathExtension("part") }
    }

    /// What a task carries in its description, so a task that outlived the app can be put in the right file.
    private struct Tag: Codable {
        var i: String // image id
        var p: String // part file name
        var s: Int64  // first byte asked for
        var e: Int64  // last byte asked for
        var t: Int64  // size of the whole file
    }

    /// `configuration` is a background configuration in the app and an ordinary one in tests.
    init(folder: URL, configuration: URLSessionConfiguration, segment: Int64 = LinuxTransfer.partSize,
         events: @escaping @Sendable (String, Event) -> Void) {
        self.folder = folder
        self.segment = segment
        self.events = events
        super.init()
        queue.maxConcurrentOperationCount = 1
        queue.name = "tuxedo.linux-transfer"
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
    }

    /// The background session of the app. The identifier must stay the same across launches: it is how the system
    /// finds the app's tasks again.
    static func backgroundConfiguration(wifiOnly: Bool) -> URLSessionConfiguration {
        let cfg = URLSessionConfiguration.background(withIdentifier: (Bundle.main.bundleIdentifier ?? "tuxedo") + ".linux-download")
        cfg.sessionSendsLaunchEvents = true
        cfg.isDiscretionary = false
        cfg.waitsForConnectivity = true
        cfg.allowsCellularAccess = !wifiOnly
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.urlCache = nil
        return cfg
    }

    // MARK: Calls

    /// Fetches what is missing, checks it, and ends with `.ready`. Safe to call again for an image that runs
    /// or that the system still transfers: it takes the transfer over.
    func start(_ image: LinuxImage) {
        wanted.lock(); wantedImages.insert(image.id); wanted.unlock()
        session.getAllTasks { [self] tasks in
            queue.addOperation { [self] in
                wanted.lock(); let still = wantedImages.contains(image.id); wanted.unlock()
                if jobs[image.id] != nil || !still { return }
                let job = Job(image)
                jobs[image.id] = job
                if let live = tasks.compactMap({ $0 as? URLSessionDownloadTask }).first(where: { tag(of: $0)?.i == image.id && $0.state == .running }) {
                    job.task = live
                    job.base = base(of: job)
                    return // its end calls advance
                }
                advance(job)
            }
        }
    }

    /// Cancels the part in flight and the check; answers with `.stopped` once nothing runs. Fetched parts stay.
    func stop(_ imageID: String) {
        wanted.lock(); wantedImages.remove(imageID); wanted.unlock()
        queue.addOperation { [self] in
            guard let job = jobs[imageID] else {
                // no job here, but the system may still run a task from before a relaunch
                session.getAllTasks { [self] tasks in
                    tasks.filter { tag(of: $0)?.i == imageID }.forEach { $0.cancel() }
                    queue.addOperation { [self] in events(imageID, .stopped) }
                }
                return
            }
            job.stopping = true
            job.hash?.cancel()
            job.task?.cancel()
            finishStop(job)
        }
    }

    /// Images the system still transfers for the app.
    func liveImages() async -> Set<String> {
        await withCheckedContinuation { c in
            session.getAllTasks { tasks in
                c.resume(returning: Set(tasks.compactMap { t in (t as? URLSessionDownloadTask).flatMap { d in d.state == .running ? self.tag(of: d)?.i : nil } }))
            }
        }
    }

    // MARK: Steps (on the queue)

    private func steps(_ image: LinuxImage) -> [Step] {
        let f = LinuxDownload.files(image, in: folder)
        return [Step(url: image.firmwareURL, dest: f.firmware, bytes: image.firmwareBytes, sha: image.firmwareSHA256, what: "firmware"),
                Step(url: image.diskURL, dest: f.disk, bytes: image.diskBytes, sha: image.diskSHA256, what: "disk")]
    }

    private func size(_ url: URL) -> Int64 { RangedDownload.size(of: url) }

    /// Bytes of the entry that are in before the next part.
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
        jobs[job.image.id] = nil
        events(job.image.id, .stopped)
    }

    private func fail(_ job: Job, _ failure: InstallFailure) {
        var failure = failure
        if failure.kind == .serverStopped { failure.bytes = base(of: job) }
        job.task = nil
        jobs[job.image.id] = nil
        events(job.image.id, .failed(failure))
    }

    /// Looks at the files and does the next thing: a part, a check, or the end.
    private func advance(_ job: Job) {
        guard !job.stopping else { finishStop(job); return }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var base: Int64 = 0
        for step in steps(job.image) {
            if step.bytes > 0 && size(step.dest) == step.bytes { base += step.bytes; continue }
            guard step.bytes > 0 else { return fail(job, InstallFailure(.other, detail: "The catalogue does not give the size of the \(step.what).")) }
            try? FileManager.default.removeItem(at: step.dest) // a final name with the wrong size is not a good file
            var have = size(step.part)
            if have > step.bytes { try? FileManager.default.removeItem(at: step.part); have = 0 }
            if have == step.bytes { return check(job, step, base: base) }
            guard let request = RangedDownload.nextRequest(have: have, total: step.bytes, segment: segment) else { return }
            var urlRequest = URLRequest(url: step.url)
            urlRequest.setValue(request.header, forHTTPHeaderField: "Range")
            urlRequest.cachePolicy = .reloadIgnoringLocalCacheData
            let task = session.downloadTask(with: urlRequest)
            task.taskDescription = (try? JSONEncoder().encode(Tag(i: job.image.id, p: step.part.lastPathComponent, s: request.start, e: request.end, t: step.bytes)))
                .flatMap { String(data: $0, encoding: .utf8) }
            job.task = task
            job.base = base + have
            events(job.image.id, .progress(base + have))
            task.resume()
            return
        }
        jobs[job.image.id] = nil
        events(job.image.id, .ready)
    }

    private func check(_ job: Job, _ step: Step, base: Int64) {
        let flag = CancelFlag()
        job.hash = flag
        let id = job.image.id, isDisk = step.what == "disk"
        Task.detached(priority: .utility) { [self] in
            var outcome: Result<Void, Error>
            do {
                try FileHash.verify(step.part, expected: step.sha, what: step.what, progress: { done in
                    self.events(id, isDisk ? .checking(done: done, total: step.bytes) : .progress(base + done))
                }, cancelled: { flag.isSet })
                try FileManager.default.moveItem(at: step.part, to: step.dest)
                outcome = .success(())
            } catch { outcome = .failure(error) }
            queue.addOperation { [self] in
                job.hash = nil
                switch outcome {
                case .success: advance(job)
                case .failure(let error):
                    if error is CancellationError { finishStop(job) }
                    else if job.stopping { finishStop(job) }
                    else { fail(job, InstallFailure(.damaged, detail: error.localizedDescription)) }
                }
            }
        }
    }

    // MARK: URLSession

    private func tag(of task: URLSessionTask) -> Tag? {
        task.taskDescription.flatMap { $0.data(using: .utf8) }.flatMap { try? JSONDecoder().decode(Tag.self, from: $0) }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard let tag = tag(of: downloadTask), let job = jobs[tag.i], job.task?.taskIdentifier == downloadTask.taskIdentifier, !job.stopping else { return }
        events(tag.i, .progress(job.base + totalBytesWritten))
    }

    /// The part is in a temporary file that is gone when this returns: add it to the part file here.
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let tag = tag(of: downloadTask) else { return }
        let job = jobs[tag.i]
        if let job, job.stopping { return }
        let part = folder.appendingPathComponent(tag.p)
        let http = downloadTask.response as? HTTPURLResponse
        let verdict = RangedDownload.judge(status: http?.statusCode ?? 0, contentRange: http?.value(forHTTPHeaderField: "Content-Range"),
                                           bodyBytes: size(location), request: .init(start: tag.s, end: tag.e), total: tag.t)
        do {
            switch verdict {
            case .append: _ = try RangedDownload.append(location, to: part, at: tag.s)
            case .replace: _ = try RangedDownload.append(location, to: part, at: 0)
            case .refused(let failure):
                if let job, job.task?.taskIdentifier == downloadTask.taskIdentifier { fail(job, failure) }
                return
            }
        } catch {
            if let job, job.task?.taskIdentifier == downloadTask.taskIdentifier { fail(job, error as? InstallFailure ?? InstallFailure(.other, detail: error.localizedDescription)) }
            return
        }
        // With no job (the app was relaunched by the system): the next start reads the part file and goes on.
        guard let job, job.task?.taskIdentifier == downloadTask.taskIdentifier else { return }
        job.task = nil
        advance(job)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let tag = tag(of: task), let job = jobs[tag.i], job.task?.taskIdentifier == task.taskIdentifier else { return } // handled, or not ours
        // The part did not arrive: stopped, or the connection failed. What was appended before stays.
        job.task = nil
        if job.stopping { finishStop(job); return }
        let ns = error as NSError?
        fail(job, InstallFailure(.serverStopped, detail: ns?.localizedDescription ?? "The download ended early."))
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        let done = backgroundEventsDone
        backgroundEventsDone = nil
        DispatchQueue.main.async { done?() }
    }
}
