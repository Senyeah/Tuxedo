// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation
import Network

// The fallback link: Bonjour on the infrastructure network and TLS with a pre-shared key.

/// Phone side: advertises the service and accepts connections.
final class LinkListener {
    let queue = DispatchQueue(label: "tuxedo.link.listener")
    var onConnection: ((LinkConnection) -> Void)?
    /// Called with the port once the listener is ready.
    var onReady: ((NWEndpoint.Port) -> Void)?
    var onFailed: ((String) -> Void)?

    private let deviceID: String
    private let name: String
    private let psk: Data?
    private let identity: String?
    /// The screen this listener serves, advertised as TXT `for`.
    let forScreenID: String?
    private var listener: NWListener?

    init(deviceID: String, name: String, psk: Data?, identity: String?, forScreenID: String? = nil) {
        self.deviceID = deviceID
        self.name = name
        self.psk = psk
        self.identity = identity
        self.forScreenID = forScreenID
    }

    /// advertise false and a fixed port are for tests.
    func start(port: NWEndpoint.Port = .any, advertise: Bool = true) throws {
        let l = try NWListener(using: LinkParameters.make(psk: psk, identity: identity), on: port)
        if advertise {
            var txt = NWTXTRecord()
            txt["id"] = deviceID
            if let forScreenID { txt["for"] = forScreenID }
            l.service = NWListener.Service(name: name, type: LinkParameters.serviceType, txtRecord: txt)
        }
        l.newConnectionHandler = { [weak self] c in
            self?.onConnection?(LinkConnection(connection: c))
        }
        l.stateUpdateHandler = { [weak self] s in
            switch s {
            case .ready: if let p = l.port { self?.onReady?(p) }
            case let .failed(e): self?.onFailed?("\(e)")
            default: break
            }
        }
        listener = l
        l.start(queue: queue)
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }
}

/// Screen side: browses for phones and connects.
final class LinkBrowser {
    let queue = DispatchQueue(label: "tuxedo.link.browser")
    /// The phones now in range. Runs on `queue`.
    var onResults: (([LinkEndpoint]) -> Void)?
    var onFailed: ((String) -> Void)?

    private var browser: NWBrowser?

    var isRunning: Bool { browser != nil }

    func start() {
        guard browser == nil else { return }
        let b = NWBrowser(for: .bonjourWithTXTRecord(type: LinkParameters.serviceType, domain: nil),
                          using: LinkParameters.make(psk: nil, identity: nil))
        b.browseResultsChangedHandler = { [weak self] results, _ in
            self?.onResults?(results.compactMap(Self.endpoint))
        }
        b.stateUpdateHandler = { [weak self] s in
            if case let .failed(e) = s { self?.onFailed?("\(e)") }
        }
        browser = b
        b.start(queue: queue)
    }

    func stop() {
        browser?.cancel()
        browser = nil
    }

    static func connect(to peer: LinkEndpoint, psk: Data, identity: String) -> LinkConnection {
        LinkConnection(endpoint: peer.endpoint, parameters: LinkParameters.make(psk: psk, identity: identity))
    }

    private static func endpoint(_ r: NWBrowser.Result) -> LinkEndpoint? {
        guard case let .service(name, _, _, _) = r.endpoint, case let .bonjour(txt) = r.metadata,
              let id = txt["id"], let forScreen = txt["for"] else { return nil }
        return LinkEndpoint(deviceID: id, name: name, forScreenID: forScreen, endpoint: r.endpoint)
    }
}
