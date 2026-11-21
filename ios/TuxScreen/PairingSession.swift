// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation
import Network

/// One pairing run with a phone over plain TCP. It uses NWConnection directly: LinkConnection only carries LinkMessage.
/// The phone sends the key exchange, then one verdict frame after its owner decides (see PairingVerdictFrame).
/// Right after the code, this side sends its device ID and name (PairingIdentityFrame). The phone waits for it.
/// Callbacks run on the main queue.
final class PairingSession {
    var onCode: ((_ code: String, _ key: Data) -> Void)?
    var onVerdict: ((PairingVerdict) -> Void)?
    var onFailed: ((String) -> Void)?

    private let queue = DispatchQueue(label: "tuxedo.screen.pairing")
    private let connection: NWConnection
    private var machine = PairingMachine(role: .screen)
    private var stream = PairingStream()
    private var haveCode = false
    private var verdictSeen = false
    private var ended = false

    private let identityFrame: Data

    private var registryID: Int?

    init(endpoint: NWEndpoint, deviceID: String, name: String, peerToPeer: Bool = false) {
        identityFrame = PairingIdentityFrame.frame(deviceID: deviceID, name: name)
        connection = NWConnection(to: endpoint, using: LinkParameters.make(psk: nil, identity: nil, peerToPeer: peerToPeer))
        registryID = LinkNetRegistry.shared.track(.connection, p2p: peerToPeer)
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] s in self?.queue.async { self?.handle(s) } }
        connection.start(queue: queue)
    }

    func cancel() {
        queue.async { [self] in
            guard !ended else { return }
            ended = true
            connection.stateUpdateHandler = nil
            connection.cancel()
            LinkNetRegistry.shared.release(registryID)
        }
    }

    private func handle(_ s: NWConnection.State) {
        guard !ended else { return }
        switch s {
        case .ready:
            send(machine.start().send)
            receive()
        case let .failed(e): fail("\(e)")
        case let .waiting(e): fail("\(e)")
        case .cancelled: fail("cancelled")
        default: break
        }
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, complete, error in
            guard let self, !self.ended else { return }
            if let data, !data.isEmpty { self.feed(data) }
            if self.ended { return }
            if let error { self.fail("\(error)"); return }
            if complete {
                if !self.verdictSeen { self.fail("The iPhone closed the connection.") }
                return
            }
            self.receive()
        }
    }

    private func feed(_ data: Data) {
        let out = stream.feed(data)
        if !out.machine.isEmpty {
            let step = machine.receive(out.machine)
            send(step.send)
            if let e = step.error { fail("pairing error: \(e)"); return }
            if let code = step.code, let key = step.key, !haveCode {
                haveCode = true
                send([identityFrame])
                DispatchQueue.main.async { self.onCode?(code, key) }
            }
        }
        if out.malformed { fail("bad answer from the iPhone"); return }
        if let v = out.verdict {
            // An answer before the code is a protocol error.
            guard haveCode else { fail("The iPhone answered before the code."); return }
            verdictSeen = true
            DispatchQueue.main.async { self.onVerdict?(v) }
            end()
        }
    }

    private func send(_ frames: [Data]) {
        for f in frames {
            connection.send(content: f, completion: .contentProcessed { [weak self] error in
                if let error { self?.queue.async { self?.fail("\(error)") } }
            })
        }
    }

    private func end() {
        ended = true
        connection.stateUpdateHandler = nil
        connection.cancel()
        LinkNetRegistry.shared.release(registryID)
    }

    private func fail(_ why: String) {
        guard !ended else { return }
        ended = true
        connection.stateUpdateHandler = nil
        connection.cancel()
        LinkNetRegistry.shared.release(registryID)
        DispatchQueue.main.async { self.onFailed?(why) }
    }
}
