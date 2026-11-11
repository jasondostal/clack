import SwiftUI

/// One "type your password / passphrase" question.
struct CredentialRequest: Identifiable, Equatable {
    enum Kind: Equatable {
        case password
        case passphrase(keyName: String)
    }

    let id = UUID()
    let kind: Kind
    /// "user@host" or "user@host:port", as shown to the user.
    let account: String
    /// Why the previous attempt failed (nil on the first ask).
    let failure: String?
    /// Whether to offer "save to Keychain" (not for quick-connect hosts).
    let canSave: Bool
}

struct CredentialAnswer: Equatable {
    var secret: String
    /// Save to the Keychain once the login has worked.
    var save: Bool
}

/// Presents credential questions to the UI and waits for the answer (nil = cancel).
@MainActor
final class CredentialPrompter: ObservableObject {
    @Published private(set) var request: CredentialRequest?
    private var pending: CheckedContinuation<CredentialAnswer?, Never>?

    func ask(_ request: CredentialRequest) async -> CredentialAnswer? {
        answer(nil)
        return await withCheckedContinuation { continuation in
            pending = continuation
            self.request = request
        }
    }

    func answer(_ answer: CredentialAnswer?) {
        let continuation = pending
        pending = nil
        request = nil
        continuation?.resume(returning: answer)
    }
}

/// The password / passphrase card over the terminal.
struct CredentialPromptView: View {
    let request: CredentialRequest
    let answer: (CredentialAnswer?) -> Void

    @State private var secret = ""
    @State private var save = false
    @FocusState private var focused: Bool

    private var title: String {
        switch request.kind {
        case .password: return "Password"
        case .passphrase: return "Key passphrase"
        }
    }

    private var detail: String {
        switch request.kind {
        case .password: return "for \(request.account)"
        case .passphrase(let keyName): return "to unlock \u{201C}\(keyName)\u{201D} for \(request.account)"
        }
    }

    var body: some View {
        ZStack {
            Color.black.opacity(0.6).ignoresSafeArea()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    VStack(alignment: .leading, spacing: 4) {
                        Label(title, systemImage: request.kind == .password ? "lock" : "key.horizontal")
                            .font(.title3.weight(.semibold))
                        Text(detail)
                            .font(.system(size: 13, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.7))
                            .lineLimit(2)
                            .truncationMode(.middle)
                    }
                    if let failure = request.failure {
                        Label(failure, systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote)
                            .foregroundStyle(Palette.current.error.color)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    SecureField(title, text: $secret)
                        .textContentType(request.kind == .password ? .password : nil)
                        .font(.system(size: 16, design: .monospaced))
                        .padding(10)
                        .background(RoundedRectangle(cornerRadius: 8).fill(Color.black.opacity(0.5)))
                        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.white.opacity(0.12)))
                        .focused($focused)
                        .submitLabel(.go)
                        .onSubmit(submit)
                    if request.canSave {
                        Toggle("Save to Keychain", isOn: $save)
                            .font(.subheadline)
                    }
                    HStack(spacing: 12) {
                        Button { answer(nil) } label: { Text("Cancel").padding(.horizontal, 6) }
                            .tint(Palette.current.textSecondary.color)
                            .buttonStyle(.bordered)
                        Button(action: submit) {
                            Text("Connect").frame(maxWidth: .infinity).foregroundStyle(.black)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(secret.isEmpty)
                    }
                    .controlSize(.large)
                }
                .padding(18)
                .background(RoundedRectangle(cornerRadius: 14).fill(Palette.current.surface.color))
                .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.white.opacity(0.1)))
                .frame(maxWidth: 480)
                .padding(20)
                .frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .onAppear { focused = true }
    }

    private func submit() {
        guard !secret.isEmpty else { return }
        let typed = secret
        secret = ""
        answer(CredentialAnswer(secret: typed, save: save))
    }
}
