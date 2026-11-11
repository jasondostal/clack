import SwiftUI
import ClackTransport

/// The questions of one keyboard-interactive round, as the prompt card shows them.
struct ServerQuestions: Equatable {
    /// A title from the server; often empty.
    var name: String
    /// Text from the server to show above the fields; often empty.
    var instruction: String
    var prompts: [KeyboardInteractivePrompt]
    /// The server wants a password as its second step (after the key), not a
    /// keyboard-interactive answer.
    var isPasswordMethod = false

    init(name: String = "", instruction: String = "", prompts: [KeyboardInteractivePrompt], isPasswordMethod: Bool = false) {
        self.name = name
        self.instruction = instruction
        self.prompts = prompts
        self.isPasswordMethod = isPasswordMethod
    }

    init(_ challenge: KeyboardInteractiveChallenge) {
        self.init(name: challenge.name, instruction: challenge.instruction, prompts: challenge.prompts,
                  isPasswordMethod: challenge.isPasswordMethod)
    }

    /// One question, typed blind: a password (PAM's "Password:").
    var isSinglePassword: Bool { prompts.count == 1 && !prompts[0].echo }
}

/// Answers the server's questions during one sign-in (keyboard-interactive, or a
/// password the server wants after the key), through the credential prompt card.
///
/// - A round without questions is answered without asking.
/// - The host's password (saved, or typed into the password card just now) answers the
///   first lone no-echo prompt by itself: PAM's "Password:". Once; if the server turns
///   it down, the next try asks, saying so.
/// - Anything else is asked: several prompts in one card, echo off = a secure field.
/// - Cancel throws `CredentialError.promptCancelled`, which ends the sign-in.
///
/// A password typed into such a lone prompt for a password host is kept like one typed
/// into the password card (and saved if asked) once the sign-in works (`typedPassword`).
@MainActor
final class SignInQuestions {
    typealias Ask = @MainActor (CredentialRequest) async -> CredentialAnswer?

    private let password: String?
    private let account: String
    /// The host signs in with a password: a lone no-echo prompt is asking for it.
    private let isPasswordHost: Bool
    private let canSave: Bool
    private let route: String?
    private let ask: Ask

    private var attempt = 0
    private var lastRound = 0
    private var autoAnswered: (attempt: Int, round: Int)?

    /// The password went to a prompt by itself.
    var answeredWithPassword: Bool { autoAnswered != nil }
    /// ... and the try it was the last answer of was turned down.
    private(set) var passwordRejected = false
    /// A password the user typed into a lone no-echo prompt of a password host, with
    /// their save choice (false when saving isn't offered).
    private(set) var typedPassword: CredentialAnswer?
    /// How many times the user was asked.
    private(set) var askedCount = 0

    init(password: String?, account: String, isPasswordHost: Bool, canSave: Bool, route: String? = nil, ask: @escaping Ask) {
        self.password = password
        self.account = account
        self.isPasswordHost = isPasswordHost
        self.canSave = canSave
        self.route = route
        self.ask = ask
    }

    func respond(_ challenge: KeyboardInteractiveChallenge) async throws -> [String] {
        if challenge.attempt != attempt {
            // A new try: the server turned the last one down.
            if let auto = autoAnswered, auto.attempt == attempt, auto.round == lastRound { passwordRejected = true }
            attempt = challenge.attempt
        }
        lastRound = challenge.round
        guard !challenge.prompts.isEmpty else { return [] }
        let questions = ServerQuestions(challenge)
        if autoAnswered == nil, challenge.attempt == 1, !challenge.isPasswordMethod, questions.isSinglePassword,
           let password {
            autoAnswered = (challenge.attempt, challenge.round)
            return [password]
        }
        let failure: String?
        if challenge.attempt > 1, challenge.round == 1 {
            failure = passwordRejected ? "The server didn't accept the saved password." : "The server didn't accept the answers."
        } else {
            failure = nil
        }
        let isPassword = isPasswordHost && questions.isSinglePassword
        let offerSave = canSave && isPassword
        askedCount += 1
        let request = CredentialRequest(kind: .questions(questions), account: account, failure: failure, canSave: offerSave,
                                        route: route)
        guard let answer = await ask(request), answer.responses.count == challenge.prompts.count else {
            throw CredentialError.promptCancelled
        }
        if isPassword {
            typedPassword = CredentialAnswer(secret: answer.responses[0], save: answer.save && offerSave)
        }
        return answer.responses
    }
}

/// The card for the server's own questions: its name and instruction, one field per
/// prompt (secure when the server says not to echo), Cancel / Continue.
struct ServerQuestionsPromptView: View {
    let request: CredentialRequest
    let questions: ServerQuestions
    let answer: (CredentialAnswer?) -> Void

    @State private var answers: [String]
    @State private var save = false
    @State private var edited = false
    @FocusState private var focus: Int?
    @Environment(\.palette) private var p
    @AccessibilityFocusState private var titleFocused: Bool

    init(request: CredentialRequest, questions: ServerQuestions, answer: @escaping (CredentialAnswer?) -> Void) {
        self.request = request
        self.questions = questions
        self.answer = answer
        _answers = State(initialValue: Array(repeating: "", count: questions.prompts.count))
    }

    private var title: String {
        if request.failure != nil { return "Try again" }
        let name = questions.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty { return name }
        if questions.isSinglePassword { return "Password" }
        return questions.prompts.count == 1 ? "The server asks" : "The server asks \(questions.prompts.count) things"
    }

    private var detail: String {
        questions.isPasswordMethod ? "the second step for \(request.account), after the key" : "for \(request.account)"
    }

    /// "Password: " -> "Password"; the server's words otherwise untouched.
    static func label(_ prompt: String) -> String {
        var text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasSuffix(":") { text.removeLast() }
        text = text.trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? "Answer" : text
    }

    private var complete: Bool { !answers.contains { $0.isEmpty } }

    var body: some View {
        OverlayCard {
            VStack(alignment: .leading, spacing: Space.l) {
                HStack(alignment: .top, spacing: Space.m) {
                    PromptGlyph(symbol: questions.isSinglePassword ? "lock.fill" : "text.bubble.fill",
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
                let instruction = questions.instruction.trimmingCharacters(in: .whitespacesAndNewlines)
                if !instruction.isEmpty {
                    Text(instruction)
                        .font(.subheadline)
                        .foregroundStyle(p.text.color)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityLabel("The server says: " + instruction)
                }
                ForEach(Array(questions.prompts.enumerated()), id: \.offset) { index, prompt in
                    let last = index == questions.prompts.count - 1
                    PanelField(label: Self.label(prompt.text), text: $answers[index], placeholder: "",
                               mono: prompt.echo, secure: !prompt.echo,
                               contentType: questions.isSinglePassword ? .password : (prompt.echo ? nil : .oneTimeCode),
                               field: index, focus: $focus,
                               problem: request.failure != nil && !edited && index == 0 ? "" : nil,
                               showsMessages: false, passwordAutofill: questions.isSinglePassword,
                               submit: last ? .go : .next) {
                        if last { submit() } else { focus = index + 1 }
                    }
                    .onChange(of: answers[index]) { _, _ in edited = true }
                }
                if request.canSave {
                    Toggle(isOn: $save) {
                        VStack(alignment: .leading, spacing: Space.xxs) {
                            Text("Save to Keychain").font(.subheadline.weight(.medium)).foregroundStyle(p.text.color)
                            Text("As this host's password, once it works.").font(.footnote).foregroundStyle(p.textSecondary.color)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .tint(p.accent.color)
                }
                AdaptiveStack {
                    Button { answer(nil) } label: { Text("Cancel").frame(maxWidth: .infinity) }
                        .buttonStyle(KeycapButtonStyle(kind: .secondary))
                    Button(action: submit) { Text(request.failure != nil ? "Try again" : "Continue").frame(maxWidth: .infinity) }
                        .buttonStyle(KeycapButtonStyle(kind: .primary))
                        .disabled(!complete)
                }
            }
            .padding(Space.xl)
        }
        .onAppear {
            focus = 0
            titleFocused = true
        }
    }

    private func rejection(_ failure: String) -> some View {
        HStack(alignment: .top, spacing: Space.s) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(p.error.color)
                .accessibilityHidden(true)
            Text(failure)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(p.text.color)
                .fixedSize(horizontal: false, vertical: true)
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
        guard complete else { return }
        let typed = answers
        answers = Array(repeating: "", count: answers.count)
        answer(CredentialAnswer(secret: typed.first ?? "", save: save, responses: typed))
    }
}
