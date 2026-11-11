import ClackTransport
import SwiftUI

/// Trust-on-first-use prompt. A new host gets a plain question; a CHANGED key gets
/// an unmistakable warning with both fingerprints, and the default is not to connect
/// (accepting takes two deliberate taps: "I know why it changed…", then the
/// destructive "Replace the trusted key and connect").
struct HostKeyPromptView: View {
    let request: HostKeyRequest
    let answer: (Bool) -> Void
    @State private var confirmingReplace = false
    @Environment(\.palette) private var p
    @AccessibilityFocusState private var headerFocused: Bool

    var body: some View {
        Group {
            if let previous = request.previous {
                OverlayCard(outline: p.error.color, outlineWidth: 2, scrim: 0.75) { changed(previous: previous) }
            } else {
                OverlayCard { unknown }
            }
        }
        .onAppear {
            headerFocused = true
            #if DEBUG
            if LaunchOptions.hostKeyConfirm { confirmingReplace = true }
            #endif
        }
    }

    // MARK: New host

    private var unknown: some View {
        VStack(alignment: .leading, spacing: Space.l) {
            HStack(alignment: .top, spacing: Space.m) {
                PromptGlyph(symbol: "checkmark.shield", tint: p.accent.color)
                VStack(alignment: .leading, spacing: Space.xxs) {
                    Text("Check this server's key")
                        .font(.headline)
                        .foregroundStyle(p.text.color)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityFocused($headerFocused)
                    Text(request.endpoint)
                        .font(Typeface.mono(13, relativeTo: .footnote))
                        .foregroundStyle(p.textSecondary.color)
                        .lineLimit(2)
                        .truncationMode(.middle)
                    if let route = request.route { RouteNote(text: route) }
                }
            }
            Text("This is the first connection to this server. Compare its fingerprint with the server's own before trusting it; Clack remembers it and warns you if it ever changes.")
                .font(.subheadline)
                .foregroundStyle(p.textSecondary.color)
                .fixedSize(horizontal: false, vertical: true)
            MonoBlock(caption: "Server key", lines: [request.presented.algorithm, request.presented.fingerprint])
            VStack(alignment: .leading, spacing: Space.xs) {
                Text("On the server")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(p.textSecondary.color)
                Text(verbatim: "ssh-keygen -lf /etc/ssh/ssh_host_\(keyFileType)_key.pub")
                    .font(Typeface.mono(12, relativeTo: .caption))
                    .foregroundStyle(p.textSecondary.color)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
            AdaptiveStack {
                // The primary key takes the spare width; without a floor here the row hands
                // Cancel nothing and it draws as an empty sliver.
                Button { answer(false) } label: { Text("Cancel").frame(maxWidth: .infinity) }
                    .buttonStyle(KeycapButtonStyle(kind: .secondary))
                    .frame(minWidth: 108)
                Button { answer(true) } label: {
                    Text("Trust and connect").frame(maxWidth: .infinity)
                }
                .layoutPriority(1)
                .buttonStyle(KeycapButtonStyle(kind: .primary))
            }
        }
        .padding(Space.xl)
    }

    /// The host key file name part for the presented algorithm, for the hint.
    private var keyFileType: String {
        let algorithm = request.presented.algorithm
        if algorithm.contains("ed25519") { return "ed25519" }
        if algorithm.contains("ecdsa") { return "ecdsa" }
        if algorithm.contains("rsa") { return "rsa" }
        return "*"
    }

    // MARK: Changed key

    private func changed(previous: HostKey) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            // The banner: the error colour, full width, with a stop sign and words.
            HStack(alignment: .center, spacing: Space.m) {
                Image(systemName: "exclamationmark.octagon.fill")
                    .font(.system(size: 30, weight: .bold))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: Space.xxs) {
                    Text("HOST KEY CHANGED")
                        .font(.system(.title3, design: .default).weight(.heavy))
                        .tracking(0.5)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(request.endpoint)
                        .font(Typeface.mono(13, .semibold, relativeTo: .footnote))
                        .lineLimit(2)
                        .truncationMode(.middle)
                }
            }
            .foregroundStyle(p.canvas.color)
            .padding(Space.l)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(p.error.color)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Warning: host key changed for \(request.endpoint)")
            .accessibilityAddTraits(.isHeader)
            .accessibilityFocused($headerFocused)

            VStack(alignment: .leading, spacing: Space.l) {
                if let route = request.route { RouteNote(text: route) }
                Text("The server is presenting a different key from the one you trusted before. Someone may be intercepting this connection. It can also mean the server was reinstalled or its keys were rotated: confirm with whoever runs it before continuing.")
                    .font(.subheadline)
                    .foregroundStyle(p.text.color)
                    .fixedSize(horizontal: false, vertical: true)
                VStack(spacing: Space.s) {
                    MonoBlock(caption: "Trusted before", lines: [previous.algorithm, previous.fingerprint],
                              tint: p.textSecondary.color)
                    Label("does not match", systemImage: "arrow.down")
                        .font(Typeface.mono(11, .semibold, relativeTo: .caption2))
                        .foregroundStyle(p.error.color)
                        .accessibilityHidden(true)
                    MonoBlock(caption: "Presented now", lines: [request.presented.algorithm, request.presented.fingerprint],
                              tint: p.error.color)
                }

                Button { answer(false) } label: {
                    Label("Don't connect", systemImage: "hand.raised.fill").frame(maxWidth: .infinity)
                }
                .buttonStyle(KeycapButtonStyle(kind: .safe))
                .keyboardShortcut(.defaultAction)
                .accessibilityHint("Closes the connection. The trusted key stays as it is.")

                if confirmingReplace {
                    VStack(alignment: .leading, spacing: Space.m) {
                        Label("Only if whoever runs the server has told you its new fingerprint, and it matches the one presented now.",
                              systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote)
                            .foregroundStyle(p.error.color)
                            .fixedSize(horizontal: false, vertical: true)
                        Button(role: .destructive) { answer(true) } label: {
                            Text("Replace the trusted key and connect").frame(maxWidth: .infinity)
                        }
                        .buttonStyle(KeycapButtonStyle(kind: .destructive, compact: true))
                    }
                    .padding(Space.m)
                    .background(RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                        .fill(p.error.color.opacity(0.08)))
                    .overlay(RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                        .strokeBorder(p.error.color.opacity(0.4), lineWidth: 1))
                    .transition(.opacity)
                } else {
                    Button { confirmingReplace = true } label: {
                        Text("I know why it changed…")
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(p.textSecondary.color)
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(PressDimStyle())
                    .accessibilityHint("Shows the option to accept the new key")
                }
            }
            .padding(Space.xl)
        }
    }
}

/// The glyph at the top left of a prompt card: a small raised square.
struct PromptGlyph: View {
    let symbol: String
    var tint: Color? = nil
    @Environment(\.palette) private var p

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 17, weight: .semibold))
            .foregroundStyle(tint ?? p.text.color)
            .frame(width: 40, height: 40)
            .background(RoundedRectangle(cornerRadius: Radius.control, style: .continuous).fill(p.raised.color))
            .overlay(RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                .strokeBorder(Color.white.opacity(0.06), lineWidth: 1))
            .accessibilityHidden(true)
    }
}
