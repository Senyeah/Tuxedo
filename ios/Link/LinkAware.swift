// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation
@preconcurrency import Network
#if os(iOS) && canImport(WiFiAware)
import WiFiAware
#endif

// The Wi-Fi Aware link. Everything that touches WiFiAware is behind `#if` and `@available(iOS 26.0, *)`: the apps run on
// iOS 17, and the Mac test targets compile this file too. Callers use `LinkAware` and the plain types, which exist everywhere.

/// A device the system paired with this one.
struct AwareDevice: Equatable, Identifiable {
    let id: UInt64
    let name: String?
}

enum AwareRole: String {
    /// The phone: it publishes the service.
    case publish = "Publish"
    /// The iPad: it subscribes to the service.
    case subscribe = "Subscribe"
}

/// What this device can do with Wi-Fi Aware, for the log and the policy.
struct AwareStatus: Equatable {
    var supported: Bool
    var reason: String
}

enum LinkAware {
    /// The service in Info.plist `WiFiAwareServices`. The system crashes the app if the entry is missing or wrong.
    static let serviceName = LinkParameters.serviceType

    /// The entitlement `com.apple.developer.wifi-aware` as signed into this install (a free team cannot sign it).
    /// Checked first, so the framework is not touched without it.
    static func entitled(_ role: AwareRole) -> Bool {
        #if os(iOS)
        typealias CreateFromSelf = @convention(c) (CFAllocator?) -> CFTypeRef?
        typealias CopyValue = @convention(c) (CFTypeRef, CFString, UnsafeMutablePointer<Unmanaged<CFError>?>?) -> CFTypeRef?
        let handle = UnsafeMutableRawPointer(bitPattern: -2) // RTLD_DEFAULT
        guard let create = dlsym(handle, "SecTaskCreateFromSelf"), let copy = dlsym(handle, "SecTaskCopyValueForEntitlement"),
              let task = unsafeBitCast(create, to: CreateFromSelf.self)(nil) else { return false }
        let value = unsafeBitCast(copy, to: CopyValue.self)(task, "com.apple.developer.wifi-aware" as CFString, nil)
        return (value as? [String])?.contains(role.rawValue) ?? false
        #else
        return false
        #endif
    }

    static func status(_ role: AwareRole) -> AwareStatus {
        #if os(iOS) && canImport(WiFiAware)
        guard #available(iOS 26.0, *) else { return AwareStatus(supported: false, reason: "iOS older than 26") }
        guard entitled(role) else { return AwareStatus(supported: false, reason: "this install has no wifi-aware \(role.rawValue) entitlement") }
        guard WACapabilities.supportedFeatures.contains(.wifiAware) else {
            return AwareStatus(supported: false, reason: "this device does not support Wi-Fi Aware")
        }
        return AwareStatus(supported: true, reason: "ok maxConnectableDevices=\(WACapabilities.maximumConnectableDevices)")
        #else
        return AwareStatus(supported: false, reason: "no WiFiAware framework here")
        #endif
    }

    /// Calls `onChange` with the paired devices now and after each change, on the main queue. Nil when Wi-Fi Aware is not
    /// supported. The returned closure stops the watch.
    static func watchDevices(_ role: AwareRole, onChange: @escaping ([AwareDevice]) -> Void, onError: @escaping (String) -> Void) -> (() -> Void)? {
        #if os(iOS) && canImport(WiFiAware)
        guard #available(iOS 26.0, *), status(role).supported else { return nil }
        let task = Task {
            func publish(_ devices: WAPairedDevice.Devices) {
                let list = devices.values.map { AwareDevice(id: $0.id, name: $0.name ?? $0.pairingInfo?.pairingName) }.sorted { $0.id < $1.id }
                DispatchQueue.main.async { onChange(list) }
            }
            do {
                if let now = try await WAPairedDevice.allDevices.current() { publish(now) }
                for try await devices in WAPairedDevice.allDevices { publish(devices) }
            } catch {
                onError("\(error)")
            }
        }
        return { task.cancel() }
        #else
        return nil
        #endif
    }
}

#if os(iOS) && canImport(WiFiAware)

@available(iOS 26.0, *)
enum AwareText {
    static func describe(_ error: Error) -> String {
        if let w = error as? WAError { return "WAError \(w)" }
        if let n = error as? NWError, let w = n.wifiAware { return "WAError \(w)" }
        return "\(error)"
    }

    private static func ms(_ d: Duration?) -> String {
        guard let d else { return "-" }
        let c = d.components
        return String(format: "%.1fms", Double(c.seconds) * 1000 + Double(c.attoseconds) / 1e15)
    }

    private static func num(_ v: Double?) -> String { v.map { String(format: "%.1f", $0) } ?? "-" }

    static func metrics(_ p: WAPath) -> String {
        let r = p.performance
        let video = r.transmitLatency[.interactiveVideo]?.average
        let active = p.durationActive.components.seconds
        return "aware signal=\(num(r.signalStrength)) throughputCeiling=\(num(r.throughputCeiling)) throughputCapacity=\(num(r.throughputCapacity))"
            + " capacityRatio=\(num(r.throughputCapacityRatio)) txLatency[interactiveVideo]=\(ms(video)) active=\(active)s device=\(p.endpoint.device.name ?? "-")"
    }
}

/// The byte stream on a Wi-Fi Aware connection: plain TCP, because the system encrypts the link after pairing.
/// The connection is attached by the code that owns its scope: a listener's handler, or `withNetworkConnection` for a screen.
/// The scope ends when `cancel` runs, so the connection closes then.
@available(iOS 26.0, *)
final class AwareByteStream: LinkByteStream, @unchecked Sendable {
    static let metricsInterval: Duration = .seconds(2)

    let kind = LinkTransportKind.aware
    var onState: ((LinkStreamState) -> Void)?
    var onPath: ((LinkPathInfo) -> Void)?
    var onMetrics: ((String) -> Void)?

    private let lock = NSLock()
    private var connection: NetworkConnection<TCP>?
    private var queue: DispatchQueue?
    private var hooked = false
    private var cancelled = false
    private var pendingFailure: String?
    private var holder: CheckedContinuation<Void, Never>?
    private var metricsTask: Task<Void, Never>?
    private var receiveTask: Task<Void, Never>?
    private typealias Primed = (Data?, Bool, Error?)
    private static let readyLimit: TimeInterval = 10
    private var wasReady = false
    private var priming = false
    private var primed: Primed?
    private var primeWaiter: ((Data?, Bool, Error?) -> Void)?

    static func parameters() -> NWParametersBuilder<TCP> {
        .parameters { TCP().noDelay(true) }
            .wifiAware { $0.performanceMode = .realtime }
            .serviceClass(.interactiveVideo)
    }

    var pathText: String? {
        lock.lock(); let c = connection; lock.unlock()
        guard let c else { return nil }
        let path = c.currentPath.map { LinkPathInfo($0).text } ?? "no path"
        return "transport=aware \(path) remote=\(c.remoteEndpoint.map { "\($0)" } ?? "-")"
    }

    /// The code that owns the connection's scope calls this once.
    func attach(_ c: NetworkConnection<TCP>) {
        lock.lock(); connection = c; lock.unlock()
        hookIfReady()
    }

    /// Returns when `cancel` runs. The owner of the scope waits here, so the connection stays open until then.
    func finished() async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            lock.lock()
            if cancelled { lock.unlock(); cont.resume(); return }
            holder = cont
            lock.unlock()
        }
    }

    /// The connection could not be made. Reported on `start`, or at once when started.
    func fail(_ why: String) {
        lock.lock()
        let q = queue
        if q == nil { pendingFailure = why }
        lock.unlock()
        q?.async { [weak self] in self?.onState?(.failed(why)) }
    }

    func start(queue: DispatchQueue) {
        lock.lock(); self.queue = queue; lock.unlock()
        hookIfReady()
    }

    private func hookIfReady() {
        lock.lock()
        guard !hooked, let c = connection, let q = queue else {
            let failure = queue != nil ? pendingFailure : nil
            let q = queue
            lock.unlock()
            if let failure, let q { q.async { [weak self] in self?.onState?(.failed(failure)) } }
            return
        }
        hooked = true
        lock.unlock()
        c.onStateUpdate { [weak self] _, state in
            q.async { self?.handle(state) }
        }
        c.onPathUpdate { [weak self] _, path in
            q.async { self?.onPath?(LinkPathInfo(path)) }
        }
        q.async { [weak self] in self?.handle(c.state) }
        prime(c, q)
        q.asyncAfter(deadline: .now() + Self.readyLimit) { [weak self] in
            guard let self else { return }
            self.lock.lock(); let late = !self.wasReady && !self.cancelled; self.lock.unlock()
            if late { self.onState?(.failed("not ready in \(Int(Self.readyLimit)) s, state \(c.state)")) }
        }
    }

    /// A one-to-one connection starts only at its first send or receive, so read at once and keep the result for `receive`.
    private func prime(_ c: NetworkConnection<TCP>, _ q: DispatchQueue) {
        lock.lock(); priming = true; lock.unlock()
        let t = Task(priority: .userInitiated) { [weak self] in
            let result: Primed
            do {
                let m = try await c.receive(atLeast: 1, atMost: 64 * 1024)
                result = (m.content, m.metadata.endOfStream, nil)
            } catch {
                result = (nil, false, error)
            }
            self?.primeDone(result, q)
        }
        lock.lock(); receiveTask = t; lock.unlock()
    }

    private func primeDone(_ result: Primed, _ q: DispatchQueue) {
        lock.lock()
        let waiter = primeWaiter
        primeWaiter = nil
        if waiter == nil { primed = result }
        priming = false
        lock.unlock()
        if let waiter { q.async { waiter(result.0, result.1, result.2) } }
    }

    private func handle(_ s: NetworkConnection<TCP>.State) {
        lock.lock(); let done = cancelled; lock.unlock()
        guard !done else { return }
        switch s {
        case .ready:
            lock.lock(); wasReady = true; lock.unlock()
            onState?(.ready)
            startMetrics()
        case let .failed(e): onState?(.failed(AwareText.describe(e)))
        case let .waiting(e): onState?(.failed("waiting: \(AwareText.describe(e))"))
        case .cancelled: onState?(.cancelled)
        case .setup, .preparing: break
        @unknown default: break
        }
    }

    private func startMetrics() {
        lock.lock()
        guard metricsTask == nil, let c = connection, let q = queue else { lock.unlock(); return }
        metricsTask = Task { [weak self] in
            var lastError = ""
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.metricsInterval)
                guard !Task.isCancelled, let self else { return }
                let text: String
                do {
                    if let p = try await c.currentPath?.wifiAware { text = AwareText.metrics(p) } else { text = "aware metrics: no path" }
                    lastError = ""
                } catch {
                    let t = "aware metrics unavailable: \(AwareText.describe(error))"
                    if t == lastError { continue }
                    lastError = t
                    text = t
                }
                q.async { self.onMetrics?(text) }
            }
        }
        lock.unlock()
    }

    func send(_ data: Data, completion: @escaping (Error?) -> Void) {
        lock.lock(); let c = connection, q = queue; lock.unlock()
        guard let c, let q else { completion(NWError.posix(.ENOTCONN)); return }
        Task(priority: .userInitiated) {
            do {
                try await c.send(data)
                q.async { completion(nil) }
            } catch {
                q.async { completion(error) }
            }
        }
    }

    func receive(maximumLength: Int, completion: @escaping (Data?, Bool, Error?) -> Void) {
        lock.lock(); let c = connection, q = queue; lock.unlock()
        guard let c, let q else { completion(nil, false, NWError.posix(.ENOTCONN)); return }
        lock.lock()
        if let r = primed {
            primed = nil
            lock.unlock()
            q.async { completion(r.0, r.1, r.2) }
            return
        }
        if priming {
            primeWaiter = completion
            lock.unlock()
            return
        }
        lock.unlock()
        let t = Task(priority: .userInitiated) {
            do {
                let m = try await c.receive(atLeast: 1, atMost: maximumLength)
                let data = m.content, ended = m.metadata.endOfStream
                q.async { completion(data, ended, nil) }
            } catch {
                q.async { completion(nil, false, error) }
            }
        }
        lock.lock(); receiveTask = t; lock.unlock()
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let h = holder, m = metricsTask, r = receiveTask
        holder = nil
        metricsTask = nil
        receiveTask = nil
        lock.unlock()
        m?.cancel()
        r?.cancel() // a read that waits would keep the connection open
        h?.resume()
    }
}

/// Phone side: publishes the service to the paired iPads and hands over each accepted connection.
@available(iOS 26.0, *)
final class AwarePublisher: @unchecked Sendable {
    /// Runs on an arbitrary thread.
    var onConnection: ((LinkConnection) -> Void)?
    /// Listener state changes and errors, for the log.
    var onEvent: ((String) -> Void)?
    var onFailed: ((String) -> Void)?

    private let lock = NSLock()
    private var task: Task<Void, Never>?

    var isRunning: Bool { lock.lock(); defer { lock.unlock() }; return task != nil }

    func start() {
        lock.lock(); defer { lock.unlock() }
        guard task == nil else { return }
        guard let service = WAPublishableService.allServices[LinkAware.serviceName] else {
            onFailed?("service \(LinkAware.serviceName) is not declared in Info.plist WiFiAwareServices")
            return
        }
        let listener: NetworkListener<TCP>
        do {
            listener = try NetworkListener(for: .wifiAware(.connecting(to: service, from: .allPairedDevices, datapath: .realtime)),
                                           using: AwareByteStream.parameters())
        } catch {
            onFailed?("listener not made: \(AwareText.describe(error))")
            return
        }
        listener.onStateUpdate { [weak self] _, state in
            switch state {
            case let .failed(e): self?.onFailed?("listener failed: \(AwareText.describe(e))")
            case let .waiting(e): self?.onEvent?("listener waiting: \(AwareText.describe(e))")
            default: self?.onEvent?("listener \(state)")
            }
        }
        let handoff: @Sendable (LinkConnection) -> Void = { [weak self] c in self?.onConnection?(c) }
        task = Task { [weak self] in
            do {
                try await listener.run { connection in
                    let stream = AwareByteStream()
                    stream.attach(connection)
                    handoff(LinkConnection(stream: stream))
                    await stream.finished() // the connection lives as long as this handler
                }
                self?.onEvent?("listener run returned")
            } catch {
                if !Task.isCancelled { self?.onFailed?("listener run ended: \(AwareText.describe(error))") }
            }
        }
    }

    func stop() {
        lock.lock()
        let t = task
        task = nil
        lock.unlock()
        t?.cancel()
    }
}

/// iPad side: browses for the paired phones and connects.
@available(iOS 26.0, *)
final class AwareSubscriber: @unchecked Sendable {
    /// A paired phone is publishing. Runs on an arbitrary thread. The browser stops after the first one.
    var onEndpoint: ((WAEndpoint) -> Void)?
    var onEvent: ((String) -> Void)?
    var onFailed: ((String) -> Void)?

    private let lock = NSLock()
    private var task: Task<Void, Never>?

    var isRunning: Bool { lock.lock(); defer { lock.unlock() }; return task != nil }

    func start() {
        lock.lock(); defer { lock.unlock() }
        guard task == nil else { return }
        guard let service = WASubscribableService.allServices[LinkAware.serviceName] else {
            onFailed?("service \(LinkAware.serviceName) is not declared in Info.plist WiFiAwareServices")
            return
        }
        let browser = NetworkBrowser(for: .wifiAware(.connecting(to: .allPairedDevices, from: service)))
        browser.onStateUpdate { [weak self] _, state in
            switch state {
            case let .failed(e): self?.onFailed?("browser failed: \(AwareText.describe(e))")
            case let .waiting(e): self?.onEvent?("browser waiting: \(AwareText.describe(e))")
            default: self?.onEvent?("browser \(state)")
            }
        }
        task = Task { [weak self] in
            do {
                let endpoint = try await browser.run { (endpoints: [WAEndpoint]) -> NetworkBrowser<WASubscriberBrowser>.RunResult<WAEndpoint> in
                    if let first = endpoints.first { return .finish(first) }
                    return .continue
                }
                guard !Task.isCancelled else { return }
                self?.onEvent?("browser found \(endpoint.device.name ?? "a paired phone") id=\(endpoint.device.id)")
                self?.onEndpoint?(endpoint)
            } catch {
                if !Task.isCancelled { self?.onFailed?("browser run ended: \(AwareText.describe(error))") }
            }
        }
    }

    func stop() {
        lock.lock()
        let t = task
        task = nil
        lock.unlock()
        t?.cancel()
    }

    /// The returned connection starts when the caller calls `start()` on it.
    static func connect(to endpoint: WAEndpoint) -> LinkConnection {
        let stream = AwareByteStream()
        Task {
            // No cancel call exists: the connection closes when the last reference goes, after `finished` returns.
            let connection = NetworkConnection(to: endpoint, using: AwareByteStream.parameters())
            stream.attach(connection)
            await stream.finished()
        }
        return LinkConnection(stream: stream)
    }
}

#endif

// MARK: facades without availability, for the apps

/// Phone: the Wi-Fi Aware listener. Does nothing where Wi-Fi Aware does not exist.
final class AwareListening {
    var onConnection: ((LinkConnection) -> Void)?
    var onEvent: ((String) -> Void)?
    var onFailed: ((String) -> Void)?
    private var raw: AnyObject?

    var isRunning: Bool {
        #if os(iOS) && canImport(WiFiAware)
        if #available(iOS 26.0, *), let p = raw as? AwarePublisher { return p.isRunning }
        #endif
        return false
    }

    func start() {
        #if os(iOS) && canImport(WiFiAware)
        guard #available(iOS 26.0, *) else { return }
        let p = (raw as? AwarePublisher) ?? AwarePublisher()
        raw = p
        p.onConnection = { [weak self] c in self?.onConnection?(c) }
        p.onEvent = { [weak self] t in self?.onEvent?(t) }
        p.onFailed = { [weak self] t in self?.onFailed?(t) }
        p.start()
        #endif
    }

    func stop() {
        #if os(iOS) && canImport(WiFiAware)
        if #available(iOS 26.0, *), let p = raw as? AwarePublisher { p.stop() }
        #endif
    }
}

/// A paired phone that publishes the service.
struct AwareEndpoint {
    let deviceID: UInt64
    let name: String?
    let raw: Any

    /// The connection starts when the caller calls `start()` on it.
    func connect() -> LinkConnection? {
        #if os(iOS) && canImport(WiFiAware)
        if #available(iOS 26.0, *), let e = raw as? WAEndpoint { return AwareSubscriber.connect(to: e) }
        #endif
        return nil
    }
}

/// iPad: the Wi-Fi Aware browser. Does nothing where Wi-Fi Aware does not exist.
final class AwareBrowsing {
    /// The first paired phone found. The browser stops itself after it.
    var onEndpoint: ((AwareEndpoint) -> Void)?
    var onEvent: ((String) -> Void)?
    var onFailed: ((String) -> Void)?
    private var raw: AnyObject?

    var isRunning: Bool {
        #if os(iOS) && canImport(WiFiAware)
        if #available(iOS 26.0, *), let s = raw as? AwareSubscriber { return s.isRunning }
        #endif
        return false
    }

    func start() {
        #if os(iOS) && canImport(WiFiAware)
        guard #available(iOS 26.0, *) else { return }
        let s = (raw as? AwareSubscriber) ?? AwareSubscriber()
        raw = s
        s.onEndpoint = { [weak self] e in
            self?.onEndpoint?(AwareEndpoint(deviceID: e.device.id, name: e.device.name ?? e.device.pairingInfo?.pairingName, raw: e))
        }
        s.onEvent = { [weak self] t in self?.onEvent?(t) }
        s.onFailed = { [weak self] t in self?.onFailed?(t) }
        s.start()
        #endif
    }

    func stop() {
        #if os(iOS) && canImport(WiFiAware)
        if #available(iOS 26.0, *), let s = raw as? AwareSubscriber { s.stop() }
        #endif
    }
}
