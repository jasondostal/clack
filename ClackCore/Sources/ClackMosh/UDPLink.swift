// One UDP "connection" (local socket bound to an ephemeral port, peer fixed) on
// Network.framework. Roaming = open a fresh one to the same peer: a new local port, and
// on iOS whatever interface is current. The old one is kept for a while by the
// transport so replies already in flight to it still arrive.
//
// Everything runs on the caller's serial queue.
//
// Facts relied on: the peer is the address the SSH login reached when the bootstrap
// knows it (an IP literal), so roaming never re-resolves a name; a send that fails with
// EMSGSIZE means the datagram budget must shrink (see MoshSession).

import Foundation
import Network

/// Where the server's UDP port is.
struct MoshEndpoint: Equatable, Sendable {
    enum Family: Sendable { case ipv4, ipv6, unknown }

    /// An IP literal (preferred) or a hostname.
    var host: String
    var port: UInt16

    var family: Family {
        if IPv4Address(host) != nil { return .ipv4 }
        if IPv6Address(host) != nil { return .ipv6 }
        return .unknown
    }

    /// Whole-datagram budget for this peer (the IPv6 one when the family is unknown).
    var datagramBudget: Int {
        family == .ipv4 ? MoshSession.ipv4DatagramBudget : MoshSession.ipv6DatagramBudget
    }
}

/// What a link reports back. All on the transport's queue.
struct LinkEvents {
    var datagram: (Data) -> Void
    /// The socket is unusable (interface gone, no route).
    var failed: () -> Void
    /// The OS has a better path than the one this socket uses (e.g. wifi came back).
    var betterPath: () -> Void
    /// A send was refused as too large.
    var tooBig: () -> Void
}

protocol DatagramLink: AnyObject {
    func send(_ datagram: Data, completion: (() -> Void)?)
    func cancel()
    var localPort: UInt16? { get }
}

typealias LinkFactory = (_ endpoint: MoshEndpoint, _ queue: DispatchQueue, _ events: LinkEvents) -> DatagramLink

final class UDPLink: DatagramLink {
    private let connection: NWConnection
    private let events: LinkEvents
    private var cancelled = false

    static let factory: LinkFactory = { endpoint, queue, events in UDPLink(endpoint: endpoint, queue: queue, events: events) }

    init(endpoint: MoshEndpoint, queue: DispatchQueue, events: LinkEvents) {
        let parameters = NWParameters.udp
        parameters.allowLocalEndpointReuse = false
        connection = NWConnection(host: NWEndpoint.Host(endpoint.host), port: NWEndpoint.Port(rawValue: endpoint.port)!,
                                  using: parameters)
        self.events = events
        connection.stateUpdateHandler = { [weak self] state in
            guard let self, !self.cancelled else { return }
            if case .failed = state { self.events.failed() }
        }
        connection.betterPathUpdateHandler = { [weak self] better in
            guard let self, !self.cancelled, better else { return }
            self.events.betterPath()
        }
        connection.start(queue: queue)
        receiveNext()
    }

    private func receiveNext() {
        connection.receiveMessage { [weak self] content, _, _, error in
            guard let self, !self.cancelled else { return }
            if let content, !content.isEmpty { self.events.datagram(content) }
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
        connection.send(content: datagram, completion: .contentProcessed { [weak self] error in
            if case .posix(let code)? = error, code == .EMSGSIZE, let self, !self.cancelled { self.events.tooBig() }
            completion?()
        })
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

/// A UDPLink with a fixed added delay in each direction, on the transport's queue: a
/// slow link to a real server without touching any network configuration. For trying
/// predictions by hand (`MoshConnectOptions.simulatedOneWayDelay`), not for real use.
final class DelayedLink: DatagramLink {
    private let inner: UDPLink
    private let queue: DispatchQueue
    private let delay: DispatchTimeInterval

    static func factory(oneWayMilliseconds: Int) -> LinkFactory {
        { endpoint, queue, events in DelayedLink(endpoint: endpoint, queue: queue, events: events, oneWayMilliseconds: oneWayMilliseconds) }
    }

    init(endpoint: MoshEndpoint, queue: DispatchQueue, events: LinkEvents, oneWayMilliseconds: Int) {
        self.queue = queue
        let delay = DispatchTimeInterval.milliseconds(max(0, oneWayMilliseconds))
        self.delay = delay
        var delayed = events
        let deliver = events.datagram
        delayed.datagram = { data in queue.asyncAfter(deadline: .now() + delay) { deliver(data) } }
        inner = UDPLink(endpoint: endpoint, queue: queue, events: delayed)
    }

    func send(_ datagram: Data, completion: (() -> Void)?) {
        queue.asyncAfter(deadline: .now() + delay) { [inner] in inner.send(datagram, completion: completion) }
    }

    func cancel() {
        // After the sends already delayed, so a final datagram still leaves.
        queue.asyncAfter(deadline: .now() + delay) { [inner] in inner.cancel() }
    }

    var localPort: UInt16? { inner.localPort }
}
