// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation
import Network

enum LinkTransportKind: String {
    case aware, network
}

enum LinkStreamState: Equatable {
    case ready
    case failed(String) // a connection that waits counts as failed: the owner reconnects
    case cancelled
}

/// An ordered, reliable byte stream under LinkConnection. All callbacks run on the queue given to `start`.
protocol LinkByteStream: AnyObject {
    var kind: LinkTransportKind { get }
    var onState: ((LinkStreamState) -> Void)? { get set }
    /// The path changed after the stream was ready.
    var onPath: ((LinkPathInfo) -> Void)? { get set }
    /// A line about the radio link, about every 2 seconds. Streams without metrics never call it.
    var onMetrics: ((String) -> Void)? { get set }
    /// The path now, or nil when unknown.
    var pathText: String? { get }
    func start(queue: DispatchQueue)
    /// `completion` runs when the stack took the bytes. At most one send is in flight.
    func send(_ data: Data, completion: @escaping (Error?) -> Void)
    /// One read. `complete` is true after the peer ended the stream.
    func receive(maximumLength: Int, completion: @escaping (Data?, _ complete: Bool, Error?) -> Void)
    func cancel()
}

/// The stream on an NWConnection: Bonjour and TLS with a pre-shared key, on the infrastructure network.
final class NWConnectionStream: LinkByteStream {
    let kind = LinkTransportKind.network
    var onState: ((LinkStreamState) -> Void)?
    var onPath: ((LinkPathInfo) -> Void)?
    var onMetrics: ((String) -> Void)?

    private let connection: NWConnection

    init(_ connection: NWConnection) { self.connection = connection }

    var pathText: String? { connection.currentPath.map { LinkPathInfo($0).text } }

    func start(queue: DispatchQueue) {
        connection.stateUpdateHandler = { [weak self] s in
            switch s {
            case .ready: self?.onState?(.ready)
            case let .failed(e), let .waiting(e): self?.onState?(.failed("\(e)"))
            case .cancelled: self?.onState?(.cancelled)
            default: break
            }
        }
        connection.pathUpdateHandler = { [weak self] path in self?.onPath?(LinkPathInfo(path)) }
        connection.start(queue: queue)
    }

    func send(_ data: Data, completion: @escaping (Error?) -> Void) {
        connection.send(content: data, completion: .contentProcessed { completion($0) })
    }

    func receive(maximumLength: Int, completion: @escaping (Data?, Bool, Error?) -> Void) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: maximumLength) { data, _, complete, error in
            completion(data, complete, error)
        }
    }

    func cancel() {
        connection.stateUpdateHandler = nil
        connection.pathUpdateHandler = nil
        connection.cancel()
    }
}
