// One UDP "connection" (local socket bound to an ephemeral port, peer fixed) on
// Network.framework. Roaming = cancel this one and start a fresh one to the same peer:
// a new local port, and on iOS whatever interface is current.
//
// Everything runs on the caller's serial queue.

import Foundation
import Network

final class UDPLink {
    private let connection: NWConnection
    private let onDatagram: (Data) -> Void
    private let onFailure: (NWError) -> Void
    private var cancelled = false

    init(host: String, port: UInt16, queue: DispatchQueue,
         onDatagram: @escaping (Data) -> Void, onFailure: @escaping (NWError) -> Void) {
        let parameters = NWParameters.udp
        parameters.allowLocalEndpointReuse = false
        connection = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!, using: parameters)
        self.onDatagram = onDatagram
        self.onFailure = onFailure
        connection.stateUpdateHandler = { [weak self] state in
            guard let self, !self.cancelled else { return }
            if case .failed(let error) = state { self.onFailure(error) }
        }
        connection.start(queue: queue)
        receiveNext()
    }

    private func receiveNext() {
        connection.receiveMessage { [weak self] content, _, _, error in
            guard let self, !self.cancelled else { return }
            if let content, !content.isEmpty { self.onDatagram(content) }
            if let error {
                // e.g. ICMP port unreachable surfaces here; keep listening unless the
                // connection itself has failed (stateUpdateHandler reports that).
                if case .posix(let code) = error, code == .ECANCELED { return }
            }
            self.receiveNext()
        }
    }

    func send(_ datagram: Data, completion: (() -> Void)? = nil) {
        guard !cancelled else { completion?(); return }
        connection.send(content: datagram, completion: .contentProcessed { _ in completion?() })
    }

    func cancel() {
        guard !cancelled else { return }
        cancelled = true
        connection.cancel()
    }

    /// The local UDP port, once the path is established.
    var localPort: UInt16? {
        if case .hostPort(_, let port)? = connection.currentPath?.localEndpoint { return port.rawValue }
        return nil
    }
}
