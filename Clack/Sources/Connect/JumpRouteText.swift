import ClackTransport
import SwiftUI

/// The words prompts use to say where a host sits on a route through jump hosts, so a
/// password, passphrase or host key question is never ambiguous about which host it
/// is for.
enum JumpRouteText {
    /// For a jump host's own prompts: "Jump host for db" (one hop), "Jump host 1 of 2,
    /// on the way to db".
    static func hop(index: Int, of count: Int, target: HostProfile) -> String {
        count == 1 ? "Jump host for \(target.displayName)"
                   : "Jump host \(index + 1) of \(count), on the way to \(target.displayName)"
    }

    /// For the target's own prompts once the jump hosts are up: "Reached through bastion"
    /// (or "through edge, then bastion").
    static func target(through chain: [HostProfile]) -> String? {
        guard !chain.isEmpty else { return nil }
        let names = chain.map(\.displayName)
        if names.count == 1 { return "Reached through \(names[0])" }
        return "Reached through " + names.dropLast().joined(separator: ", ") + ", then " + names.last!
    }

    /// The host card's note: "via bastion", or that the jump host is missing.
    static func cardNote(for host: HostProfile, lookup: (UUID) -> HostProfile?) -> String? {
        guard let id = host.jumpHostID else { return nil }
        guard let jump = lookup(id) else { return "via a missing jump host" }
        return "via " + jump.displayName
    }
}

/// A small line under a prompt's account: the host's place on a jump route.
struct RouteNote: View {
    let text: String
    @Environment(\.palette) private var p

    var body: some View {
        Label {
            Text(text)
        } icon: {
            Image(systemName: "arrow.triangle.turn.up.right.diamond")
        }
        .labelStyle(TightLabelStyle())
        .font(.footnote.weight(.medium))
        .foregroundStyle(p.accent.color)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.top, Space.xxs)
        .accessibilityLabel(text)
    }
}
