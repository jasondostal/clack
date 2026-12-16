import Foundation

/// How far a connection attempt has got, from what the app can actually observe:
/// the connect call starting, the host key being checked (the TCP connection and key
/// exchange are done by then), and the key being accepted (sign-in, and for mosh
/// starting mosh-server, follow inside the carrier with no further signal).
enum ConnectStep: Int, CaseIterable, Comparable {
    case connecting
    case verifyingHostKey
    case authenticating

    static func < (a: ConnectStep, b: ConnectStep) -> Bool { a.rawValue < b.rawValue }

    /// The words for this step; `carrier` is "ssh", "mosh", "rex" or "demo".
    func title(carrier: String) -> String {
        switch self {
        case .connecting: return "Resolving and connecting"
        case .verifyingHostKey: return "Checking the host key"
        case .authenticating:
            if carrier == "rex" { return "Signing in, connecting to Rex" }
            return carrier == "mosh" ? "Signing in, starting mosh-server" : "Signing in, opening a shell"
        }
    }
}

@MainActor
final class ConnectProgress: ObservableObject {
    @Published private(set) var step: ConnectStep = .connecting

    func reached(_ step: ConnectStep) {
        self.step = step
    }
}
