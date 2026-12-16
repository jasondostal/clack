import ClackTransport
import SwiftUI

extension Carrier {
    static let choices: [ChoiceTiles<Carrier>.Option] = [
        .init(value: .ssh, title: "SSH", detail: "Standard SSH. Reconnect if your network changes.",
              symbol: "point.3.connected.trianglepath.dotted"),
        .init(value: .mosh, title: "Mosh", detail: "Roam between networks. Requires mosh-server.",
              symbol: "antenna.radiowaves.left.and.right"),
        .init(value: .rex, title: "Rex", detail: "Choose a persistent terminal over SSH. Requires a running Rex server. Experimental.",
              symbol: "rectangle.stack")
    ]
}

extension HostProfile {
    /// Use this saved login and jump route for a one-off connection. Never
    /// activate settings that were hidden or inactive on the saved protocol.
    func openingWith(_ protocolChoice: Carrier) -> HostProfile {
        guard protocolChoice != carrier else { return self }
        var login = self
        login.carrier = protocolChoice
        login.startupCommand = nil
        login.agentForwarding = .off
        login.forwards = []
        return login
    }
}
