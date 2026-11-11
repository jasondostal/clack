import SwiftUI

/// One "type your password / passphrase" question, or the server's own questions.
struct CredentialRequest: Identifiable, Equatable {
    enum Kind: Equatable {
        case password
        case passphrase(keyName: String)
        /// Keyboard-interactive (or a password the server wants after the key): answer
        /// each prompt; `CredentialAnswer.responses` holds the answers.
        case questions(ServerQuestions)
    }

    let id = UUID()
    let kind: Kind
    /// "user@host" or "user@host:port", as shown to the user.
    let account: String
    /// Why the previous attempt failed (nil on the first ask).
    let failure: String?
    /// Whether to offer "save to Keychain" (not for quick-connect hosts).
    let canSave: Bool
    /// Where this host sits on the way through jump hosts (see `HostKeyRequest.route`).
    var route: String? = nil
}

struct CredentialAnswer: Equatable {
    var secret: String
    /// Save to the Keychain once the login has worked.
    var save: Bool
    /// The answers to `.questions`, one per prompt (empty for a password / passphrase).
    var responses: [String] = []
}

/// Presents credential questions to the UI and waits for the answer (nil = cancel).
@MainActor
final class CredentialPrompter: ObservableObject {
    @Published private(set) var request: CredentialRequest?
    private var pending: CheckedContinuation<CredentialAnswer?, Never>?

    func ask(_ request: CredentialRequest) async -> CredentialAnswer? {
        answer(nil)
        guard case .questions = request.kind else {
            return await withCheckedContinuation { continuation in
                pending = continuation
                self.request = request
            }
        }
        // The server's questions come while the connection waits; if it goes away
        // (the sign-in task is cancelled), the card goes too.
        let id = request.id
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                pending = continuation
                self.request = request
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, self.request?.id == id else { return }
                self.answer(nil)
            }
        }
    }

    func answer(_ answer: CredentialAnswer?) {
        let continuation = pending
        pending = nil
        request = nil
        continuation?.resume(returning: answer)
    }
}

/// The password / passphrase card over the terminal. After a rejection it says so,
/// with the server's words, and the field starts in its problem state until you type.
struct CredentialPromptView: View {
    let request: CredentialRequest
    let answer: (CredentialAnswer?) -> Void

    @State private var secret = ""
    @State private var save = false
    @State private var edited = false
    @FocusState private var focus: Field?
    @Environment(\.palette) private var p
    @AccessibilityFocusState private var titleFocused: Bool

    enum Field: Hashable { case secret }

    private var isPassword: Bool { request.kind == .password }

    private var title: String {
        if request.failure != nil { return isPassword ? "Try the password again" : "Try the passphrase again" }
        return isPassword ? "Password" : "Key passphrase"
    }

    private var detail: String {
        switch request.kind {
        case .password, .questions: return "for \(request.account)"
        case .passphrase(let keyName): return "to unlock \u{201C}\(keyName)\u{201D} for \(request.account)"
        }
    }

    var body: some View {
        if case .questions(let questions) = request.kind {
            ServerQuestionsPromptView(request: request, questions: questions, answer: answer)
        } else {
            secretCard
        }
    }

    private var secretCard: some View {
        OverlayCard {
            VStack(alignment: .leading, spacing: Space.l) {
                HStack(alignment: .top, spacing: Space.m) {
                    PromptGlyph(symbol: isPassword ? "lock.fill" : "key.horizontal.fill",
                                tint: request.failure != nil ? p.error.color : p.accent.color)
                    VStack(alignment: .leading, spacing: Space.xxs) {
                        Text(title)
                            .font(.headline)
                            .foregroundStyle(p.text.color)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityAddTraits(.isHeader)
                            .accessibilityFocused($titleFocused)
                        Text(detail)
                            .font(Typeface.mono(13, relativeTo: .footnote))
                            .foregroundStyle(p.textSecondary.color)
                            .lineLimit(3)
                            .truncationMode(.middle)
                        if let route = request.route { RouteNote(text: route) }
                    }
                }
                if let failure = request.failure {
                    rejection(failure)
                }
                PanelField(label: isPassword ? "Password" : "Passphrase", text: $secret,
                           placeholder: isPassword ? "Password" : "Passphrase", secure: true,
                           field: Field.secret, focus: $focus,
                           problem: request.failure != nil && !edited ? "" : nil,
                           showsMessages: false, passwordAutofill: isPassword, submit: .go) { submit() }
                    .onChange(of: secret) { _, _ in edited = true }
                if request.canSave {
                    Toggle(isOn: $save) {
                        VStack(alignment: .leading, spacing: Space.xxs) {
                            Text("Save to Keychain").font(.subheadline.weight(.medium)).foregroundStyle(p.text.color)
                            Text(CredentialStore.shared.synchronizes ? "Once it works. Syncs through iCloud Keychain."
                                                                     : "Once it works. On this device only.").font(.footnote).foregroundStyle(p.textSecondary.color)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .tint(p.accent.color)
                }
                AdaptiveStack {
                    Button { answer(nil) } label: { Text("Cancel").frame(maxWidth: .infinity) }
                        .buttonStyle(KeycapButtonStyle(kind: .secondary))
                    Button(action: submit) { Text(request.failure != nil ? "Try again" : "Connect").frame(maxWidth: .infinity) }
                        .buttonStyle(KeycapButtonStyle(kind: .primary))
                        .disabled(secret.isEmpty)
                }
            }
            .padding(Space.xl)
        }
        .onAppear {
            focus = .secret
            titleFocused = true
        }
    }

    /// The server said no: a callout with the reason, not only a red field.
    private func rejection(_ failure: String) -> some View {
        HStack(alignment: .top, spacing: Space.s) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(p.error.color)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Space.xxs) {
                Text(isPassword ? "That password didn't work." : "That passphrase didn't work.")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(p.text.color)
                Text(failure)
                    .font(Typeface.mono(12, relativeTo: .caption))
                    .foregroundStyle(p.textSecondary.color)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(Space.m)
        .background(RoundedRectangle(cornerRadius: Radius.control, style: .continuous).fill(p.error.color.opacity(0.10)))
        .overlay(RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
            .strokeBorder(p.error.color.opacity(0.45), lineWidth: 1))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Rejected. " + failure)
    }

    private func submit() {
        guard !secret.isEmpty else { return }
        let typed = secret
        secret = ""
        answer(CredentialAnswer(secret: typed, save: save))
    }
}
