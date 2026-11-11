import ClackTransport
import SwiftUI

/// Trust-on-first-use prompt. A new host gets a plain question; a CHANGED key gets
/// an unmistakable warning with both fingerprints, and the default is not to connect
/// (accepting takes two deliberate taps).
struct HostKeyPromptView: View {
    let request: HostKeyRequest
    let answer: (Bool) -> Void
    @State private var confirmingReplace = false

    var body: some View {
        ZStack {
            Color.black.opacity(0.7).ignoresSafeArea()
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if let previous = request.previous {
                        changed(previous: previous)
                    } else {
                        unknown
                    }
                }
                .background(RoundedRectangle(cornerRadius: 14).fill(Palette.current.surface.color))
                .clipShape(RoundedRectangle(cornerRadius: 14))
                .overlay(RoundedRectangle(cornerRadius: 14)
                    .stroke(request.isChange ? Color.red : Color.white.opacity(0.1), lineWidth: request.isChange ? 2 : 1))
                .frame(maxWidth: 480)
                .padding(20)
                .frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
    }

    // MARK: New host

    private var unknown: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("New host", systemImage: "questionmark.diamond")
                .font(.title3.weight(.semibold))
            Text("This is the first connection to **\(request.endpoint)**. Check that the fingerprint matches the server's before trusting it.")
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.8))
            KeyBlock(caption: "Server key", key: request.presented, tint: .white)
            Text("On the server: ssh-keygen -lf /etc/ssh/ssh_host_\(keyFileType)_key.pub")
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.white.opacity(0.5))
            HStack(spacing: 12) {
                Button { answer(false) } label: { Text("Cancel").padding(.horizontal, 6) }
                            .tint(Palette.current.textSecondary.color)
                    .buttonStyle(.bordered)
                Button { answer(true) } label: {
                    Text("Trust and connect").frame(maxWidth: .infinity).foregroundStyle(.black)
                }
                .buttonStyle(.borderedProminent)
            }
            .controlSize(.large)
        }
        .padding(18)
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
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.octagon.fill")
                    .font(.system(size: 26, weight: .bold))
                VStack(alignment: .leading, spacing: 2) {
                    Text("HOST KEY CHANGED")
                        .font(.system(size: 19, weight: .heavy))
                    Text(request.endpoint)
                        .font(.system(size: 13, weight: .medium, design: .monospaced))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            .foregroundStyle(.white)
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.red)

            VStack(alignment: .leading, spacing: 14) {
                Text("The server is presenting a different key from the one you trusted before. Someone may be intercepting this connection. It can also mean the server was reinstalled or its keys were rotated: confirm with whoever runs it before continuing.")
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.9))
                KeyBlock(caption: "Trusted before", key: previous, tint: .white.opacity(0.75))
                KeyBlock(caption: "Presented now", key: request.presented, tint: Palette.current.error.color)

                Button { answer(false) } label: {
                    Text("Don't connect").font(.headline).frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(.white)
                .foregroundStyle(.black)
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)

                if confirmingReplace {
                    Button(role: .destructive) { answer(true) } label: {
                        Text("Replace the trusted key and connect").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                } else {
                    Button { confirmingReplace = true } label: {
                        Text("I know why it changed…").font(.footnote).frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.white.opacity(0.6))
                    .padding(.top, 2)
                }
            }
            .padding(18)
        }
    }
}

private struct KeyBlock: View {
    let caption: String
    let key: HostKey
    let tint: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(caption.uppercased())
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white.opacity(0.5))
            Text(key.algorithm)
                .font(.system(size: 13, design: .monospaced))
                .foregroundStyle(tint)
            Text(key.fingerprint)
                .font(.system(size: 13, weight: .medium, design: .monospaced))
                .foregroundStyle(tint)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.black.opacity(0.45)))
    }
}
