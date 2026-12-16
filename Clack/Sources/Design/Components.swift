import ClackTransport
import SwiftUI

// Shared SwiftUI pieces built from the tokens. The keycap idea runs through them:
// primary buttons stand on a lip and travel down when pressed, like the accessory keys.

// MARK: Buttons

/// A button drawn as a wide keycap. `.primary` is the accent cap (one per screen);
/// `.secondary` a neutral cap; `.destructive` a neutral cap with an error legend;
/// `.safe` a light cap with a dark legend, for the way out of a warning (the
/// changed-host-key card's "Don't connect"), so it outranks the accent.
struct KeycapButtonStyle: ButtonStyle {
    enum Kind { case primary, secondary, destructive, safe }
    var kind: Kind = .primary
    var compact = false
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.palette) private var p

    func makeBody(configuration: Configuration) -> some View {
        let face: Color, lip: Color, legend: Color
        switch kind {
        case .primary:
            face = p.accent.color
            lip = Color(p.accent.mixed(with: .black, 0.45))
            legend = p.onAccent.color
        case .secondary, .destructive:
            face = p.raised.color
            lip = Color(p.raised.mixed(with: .black, 0.5))
            legend = kind == .destructive ? p.error.color : p.text.color
        case .safe:
            face = p.text.color
            lip = Color(p.text.mixed(with: .black, 0.45))
            legend = p.canvas.color
        }
        let pressed = configuration.isPressed
        let travel = reduceMotion ? 0 : Elevation.lip
        return configuration.label
            .font(compact ? .subheadline.weight(.semibold) : .body.weight(.semibold))
            .foregroundStyle(legend)
            .padding(.horizontal, compact ? Space.m : Space.l)
            .frame(minHeight: compact ? 42 : 48)
            .background {
                RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                    .fill(face)
                    .overlay {
                        // Lit top edge, gone while pressed.
                        RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                            .strokeBorder(LinearGradient(colors: [.white.opacity(pressed ? 0 : 0.16), .clear],
                                                         startPoint: .top, endPoint: .center), lineWidth: 1)
                    }
                    .brightness(pressed ? -0.08 : 0)
            }
            .offset(y: pressed ? travel : 0)
            .background {
                RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                    .fill(lip)
                    .offset(y: travel)
                    .opacity(pressed && !reduceMotion ? 0 : 1)
            }
            .padding(.bottom, travel)
            .opacity(isEnabled ? 1 : 0.45)
            .contentShape(Rectangle())
            .animation(pressed ? nil : .easeOut(duration: Motion.release), value: pressed)
    }
}

/// A round icon button for headers: 36 pt visible, 44 pt to touch.
struct IconButtonStyle: ButtonStyle {
    var prominent = false
    @Environment(\.palette) private var p

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(prominent ? p.onAccent.color : p.text.color)
            .frame(width: 36, height: 36)
            .background(Circle().fill(prominent ? p.accent.color : p.raised.color))
            .overlay(Circle().strokeBorder(Color.white.opacity(prominent ? 0 : 0.06), lineWidth: 1))
            .brightness(configuration.isPressed ? -0.1 : 0)
            .scaleEffect(configuration.isPressed ? 0.94 : 1)
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
            .animation(configuration.isPressed ? nil : .easeOut(duration: Motion.release), value: configuration.isPressed)
    }
}

/// The X that closes a panel.
struct CloseButton: View {
    var label = "Close"
    let action: () -> Void

    var body: some View {
        Button(action: action) { Image(systemName: "xmark") }
            .buttonStyle(IconButtonStyle())
            .accessibilityLabel(label)
    }
}

// MARK: Panels

/// Header of a panel: X on the left, title, one action on the right.
struct PanelHeader<Trailing: View>: View {
    let title: String
    var closeLabel = "Close"
    let close: () -> Void
    @ViewBuilder var trailing: Trailing
    @Environment(\.palette) private var p

    var body: some View {
        ZStack {
            Text(title)
                .font(.headline)
                .foregroundStyle(p.text.color)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .padding(.horizontal, 108)
                .accessibilityAddTraits(.isHeader)
            HStack {
                CloseButton(label: closeLabel, action: close)
                Spacer()
                trailing
            }
        }
        .padding(.horizontal, Space.s)
        .padding(.top, Space.s)
        .padding(.bottom, Space.xs)
        // Like the system navigation bar, the header stops growing before it would
        // clip (its one action, e.g. Connect, has to fit beside the title).
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
    }
}

/// Side by side, or stacked at accessibility text sizes.
struct AdaptiveStack<Content: View>: View {
    var spacing: CGFloat = Space.m
    @ViewBuilder var content: Content
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: spacing))
                                                  : AnyLayout(HStackLayout(spacing: spacing))
        layout { content }
    }
}

/// Section headings stay readable above the controls.
struct SectionLabel: View {
    let text: String

    init(_ text: String) { self.text = text }
    @Environment(\.palette) private var p

    var body: some View {
        Text(text)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(p.textSecondary.color)
            .accessibilityAddTraits(.isHeader)
    }
}

extension View {
    /// Card: surface fill, a hairline, a faint lit top edge.
    func cardBackground(pressed: Bool = false) -> some View {
        modifier(CardBackground(pressed: pressed))
    }

    /// The screen background.
    func canvasBackground() -> some View {
        modifier(CanvasBackground())
    }
}

struct CardBackground: ViewModifier {
    var pressed = false
    @Environment(\.palette) private var p

    func body(content: Content) -> some View {
        content.background {
            RoundedRectangle(cornerRadius: Radius.card, style: .continuous)
                .fill(pressed ? p.raised.color : p.surface.color)
                .overlay {
                    RoundedRectangle(cornerRadius: Radius.card, style: .continuous)
                        .strokeBorder(LinearGradient(colors: [Color.white.opacity(0.09), p.stroke.color.opacity(0.5)],
                                                     startPoint: .top, endPoint: .bottom), lineWidth: 1)
                }
        }
    }
}

struct CanvasBackground: ViewModifier {
    @Environment(\.palette) private var p

    func body(content: Content) -> some View {
        content.background(p.canvas.color.ignoresSafeArea())
    }
}

// MARK: Fields

/// A text input's well: raised fill, hairline; accent outline while focused, error
/// outline (with the message under it) when there is a problem.
struct FieldWell: ViewModifier {
    var focused: Bool
    var problem: Bool
    @Environment(\.palette) private var p

    func body(content: Content) -> some View {
        let outline: Color = problem ? p.error.color : focused ? p.accent.color : p.stroke.color
        return content
            .padding(.horizontal, Space.m)
            .frame(minHeight: 48)
            .background(RoundedRectangle(cornerRadius: Radius.control, style: .continuous).fill(p.raised.color))
            .overlay(RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                .strokeBorder(outline, lineWidth: focused || problem ? 1.5 : 1))
    }
}

/// An inline problem under a field: icon plus words, so it doesn't rely on colour.
struct FieldProblem: View {
    let text: String
    @Environment(\.palette) private var p

    var body: some View {
        Label {
            Text(text)
        } icon: {
            Image(systemName: "exclamationmark.circle.fill")
        }
        .font(.footnote)
        .foregroundStyle(p.error.color)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityLabel("Problem: " + text)
    }
}

/// A two-way choice as tiles with a title and one line each. The chosen tile has an
/// accent outline and a filled check (not colour alone).
struct ChoiceTiles<Value: Hashable>: View {
    struct Option {
        var value: Value
        var title: String
        var detail: String
        var symbol: String
    }

    let options: [Option]
    @Binding var selection: Value
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.palette) private var p

    var body: some View {
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: Space.s))
                                                  : AnyLayout(HStackLayout(alignment: .top, spacing: Space.s))
        layout {
            ForEach(options, id: \.value) { option in
                tile(option)
            }
        }
    }

    private func tile(_ option: Option) -> some View {
        let chosen = option.value == selection
        return Button {
            if !chosen { Haptics.key() }
            selection = option.value
        } label: {
            VStack(alignment: .leading, spacing: Space.xs) {
                HStack(spacing: Space.s) {
                    Image(systemName: option.symbol)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(chosen ? p.accent.color : p.textSecondary.color)
                    Text(option.title)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(p.text.color)
                    Spacer(minLength: 0)
                    Image(systemName: chosen ? "checkmark.circle.fill" : "circle")
                        .font(.body)
                        .foregroundStyle(chosen ? p.accent.color : p.stroke.color)
                }
                Text(option.detail)
                    .font(.footnote)
                    .foregroundStyle(p.textSecondary.color)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(Space.m)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                .fill(chosen ? p.raised.color : p.surface.color))
            .overlay(RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                .strokeBorder(chosen ? p.accent.color : p.stroke.color, lineWidth: chosen ? 1.5 : 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(option.title + ". " + option.detail)
        .accessibilityAddTraits(chosen ? [.isButton, .isSelected] : .isButton)
    }
}

/// Compact protocol and sign-in choices share one explanation below the selection.
struct ConnectionChoice<Value: Hashable>: View {
    let options: [ChoiceTiles<Value>.Option]
    @Binding var selection: Value
    @Environment(\.palette) private var p
    @Environment(\.dynamicTypeSize) private var size

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            AdaptiveStack(spacing: Space.xs) {
                ForEach(options, id: \.value) { option in
                    let selected = option.value == selection
                    Button {
                        if !selected { Haptics.key() }
                        selection = option.value
                    } label: {
                        Label(option.title, systemImage: option.symbol)
                            .labelStyle(TightLabelStyle())
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(selected ? p.text.color : p.textSecondary.color)
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .background(RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                                .fill(selected ? p.raised.color : .clear))
                            .overlay(alignment: size.isAccessibilitySize ? .leading : .bottom) {
                                if selected {
                                    Capsule().fill(p.accent.color)
                                        .frame(width: size.isAccessibilitySize ? 3 : 28,
                                               height: size.isAccessibilitySize ? 24 : 3)
                                }
                            }
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .accessibilityHint(option.detail)
                }
            }
            .padding(Space.xs)
            .background(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).fill(p.surface.color))
            if let option = options.first(where: { $0.value == selection }), !option.detail.isEmpty {
                Text(option.detail)
                    .font(.footnote)
                    .foregroundStyle(p.textSecondary.color)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

// MARK: Badges

/// Carrier name as a small keycap legend.
struct CarrierBadge: View {
    let label: String

    init(_ carrier: Carrier) { label = carrier.rawValue }
    init(label: String) { self.label = label }
    @Environment(\.palette) private var p

    var body: some View {
        Text(label.uppercased())
            .font(Typeface.mono(10, .bold, relativeTo: .caption2))
            .tracking(0.8)
            .foregroundStyle(p.textSecondary.color)
            .padding(.horizontal, 6)
            .padding(.vertical, 2.5)
            .background(RoundedRectangle(cornerRadius: Radius.badge, style: .continuous).fill(p.raised.color))
            .overlay(RoundedRectangle(cornerRadius: Radius.badge, style: .continuous)
                .strokeBorder(p.stroke.color, lineWidth: 1))
            .fixedSize()
            .accessibilityLabel("over " + label)
    }
}

// MARK: Panel layout

/// A full-screen panel: header (X, title, one action), then scrolling sections on the
/// canvas. Settings, keys, known hosts, quick connect and key import share it.
struct PanelScaffold<Trailing: View, Content: View>: View {
    let title: String
    var closeLabel = "Close"
    let close: () -> Void
    @ViewBuilder var trailing: Trailing
    @ViewBuilder var content: Content

    var body: some View {
        VStack(spacing: 0) {
            PanelHeader(title: title, closeLabel: closeLabel, close: close) { trailing }
            ScrollView {
                VStack(alignment: .leading, spacing: Space.xl) { content }
                    .padding(.horizontal, Space.gutter)
                    .padding(.top, Space.m)
                    .padding(.bottom, Space.xxl)
                    .frame(maxWidth: 640)
                    .frame(maxWidth: .infinity)
            }
            .scrollDismissesKeyboard(.interactively)
        }
        .canvasBackground()
    }
}

/// A section: label, then its content.
struct PanelSection<Content: View>: View {
    let label: String
    @ViewBuilder var content: Content

    init(_ label: String, @ViewBuilder content: () -> Content) {
        self.label = label
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            SectionLabel(label)
            content
        }
    }
}

/// The hairline between rows of a card.
struct CardDivider: View {
    @Environment(\.palette) private var p

    var body: some View {
        Rectangle().fill(p.stroke.color.opacity(0.7)).frame(height: 1).padding(.leading, Space.l)
            .accessibilityHidden(true)
    }
}

/// Footnote under a section.
struct SectionNote: View {
    let text: String
    var symbol: String? = nil
    @Environment(\.palette) private var p

    init(_ text: String, symbol: String? = nil) {
        self.text = text
        self.symbol = symbol
    }

    var body: some View {
        Group {
            if let symbol {
                Label(text, systemImage: symbol).labelStyle(TightLabelStyle())
            } else {
                Text(text)
            }
        }
        .font(.footnote)
        .foregroundStyle(p.textSecondary.color)
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// An empty list, as a card: a glyph, one line of what goes here, how it gets here.
struct EmptyCard: View {
    let symbol: String
    let title: String
    let message: String
    @Environment(\.palette) private var p

    var body: some View {
        VStack(spacing: Space.s) {
            Image(systemName: symbol)
                .font(.title2.weight(.semibold))
                .foregroundStyle(p.textTertiary.color)
                .padding(.bottom, Space.xs)
                .accessibilityHidden(true)
            Text(title)
                .font(.body.weight(.semibold))
                .foregroundStyle(p.text.color)
            Text(message)
                .font(.footnote)
                .foregroundStyle(p.textSecondary.color)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, Space.xxl)
        .padding(.horizontal, Space.xl)
        .frame(maxWidth: .infinity)
        .cardBackground()
        .accessibilityElement(children: .combine)
    }
}

// MARK: Labelled fields

/// A labelled input in a well, with its problem, note or hint underneath. Shared by
/// the host editor, quick connect, key import and the password prompt.
struct PanelField<Field: Hashable>: View {
    let label: String
    @Binding var text: String
    var placeholder: String
    var mono = false
    var secure = false
    var keyboard: UIKeyboardType = .default
    var contentType: UITextContentType? = nil
    let field: Field
    var focus: FocusState<Field?>.Binding
    var problem: String? = nil
    var hint: String? = nil
    var note: String? = nil
    /// False: the caller shows the problem (a field sharing a row).
    var showsMessages = true
    /// Secure fields offer password AutoFill (and saving) unless this is false (a key
    /// passphrase is not a website password).
    var passwordAutofill = true
    var submit: SubmitLabel = .next
    let onSubmit: () -> Void
    @Environment(\.palette) private var p

    var body: some View {
        let focused = focus.wrappedValue == field
        VStack(alignment: .leading, spacing: Space.s) {
            Text(label)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(problem != nil ? p.error.color : p.textSecondary.color)
                .accessibilityHidden(true)
            input
                .font(mono ? Typeface.mono(16, relativeTo: .body) : .body)
                .foregroundStyle(p.text.color)
                .tint(p.accent.color)
                .keyboardType(keyboard)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(submit)
                .onSubmit(onSubmit)
                .focused(focus, equals: field)
                .modifier(FieldWell(focused: focused, problem: problem != nil))
                .accessibilityLabel(label)
                .accessibilityHint(problem ?? hint ?? "")
            if !showsMessages {
                EmptyView()
            } else if let problem {
                FieldProblem(text: problem)
                    .transition(.opacity)
            } else if let note {
                Label(note, systemImage: "arrow.triangle.branch")
                    .font(.footnote)
                    .foregroundStyle(p.accent.color)
                    .fixedSize(horizontal: false, vertical: true)
                    .transition(.opacity)
            } else if let hint {
                Text(hint)
                    .font(.footnote)
                    .foregroundStyle(p.textSecondary.color)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .id(field)
    }

    @ViewBuilder private var input: some View {
        let prompt = Text(placeholder).foregroundStyle(p.textTertiary.color)
        if secure {
            SecureField(label, text: $text, prompt: prompt)
                .textContentType(passwordAutofill ? (contentType ?? .password) : nil)
        } else {
            TextField(label, text: $text, prompt: prompt)
                .textContentType(contentType)
        }
    }
}

/// A value in mono on a recessed plate: fingerprints, URLs, pasted text.
struct MonoBlock: View {
    var caption: String? = nil
    let lines: [String]
    var tint: Color? = nil
    var lineLimit: Int? = nil
    var selectable = true
    @Environment(\.palette) private var p

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            if let caption {
                Text(caption.uppercased())
                    .font(Typeface.mono(10, .semibold, relativeTo: .caption2))
                    .tracking(1.1)
                    .foregroundStyle(p.textSecondary.color)
            }
            ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
                Text(verbatim: line)
                    .font(Typeface.mono(13, index == lines.count - 1 ? .medium : .regular, relativeTo: .footnote))
                    .foregroundStyle(tint ?? p.text.color)
                    .lineLimit(lineLimit)
                    .fixedSize(horizontal: false, vertical: lineLimit == nil)
                    .modifier(SelectableText(enabled: selectable))
            }
        }
        .padding(Space.m)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: Radius.control, style: .continuous).fill(p.canvas.color))
        .overlay(RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
            .strokeBorder(p.stroke.color.opacity(0.6), lineWidth: 1))
        .accessibilityElement(children: .combine)
    }
}

private struct SelectableText: ViewModifier {
    let enabled: Bool
    func body(content: Content) -> some View {
        if enabled { content.textSelection(.enabled) } else { content }
    }
}

// MARK: Cards over the terminal

/// A card over a dimmed terminal (password, host key, paste, links). Scrolls when it
/// doesn't fit (big text, keyboard up) and stays clear of the keyboard.
struct OverlayCard<Content: View>: View {
    var outline: Color? = nil
    var outlineWidth: CGFloat = 1
    var scrim: Double = 0.6
    @ViewBuilder var content: Content
    @Environment(\.palette) private var p

    var body: some View {
        ZStack {
            Color.black.opacity(scrim).ignoresSafeArea()
                .accessibilityHidden(true)
            GeometryReader { geometry in
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) { content }
                        .background(RoundedRectangle(cornerRadius: Radius.panel, style: .continuous).fill(p.surface.color))
                        .clipShape(RoundedRectangle(cornerRadius: Radius.panel, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: Radius.panel, style: .continuous)
                            .strokeBorder(outline ?? p.stroke.color, lineWidth: outlineWidth))
                        .frame(maxWidth: 440)
                        .padding(.horizontal, Space.gutter)
                        .padding(.vertical, Space.l)
                        .frame(maxWidth: .infinity, minHeight: geometry.size.height)
                }
                .scrollBounceBehavior(.basedOnSize)
            }
        }
        .accessibilityAddTraits(.isModal)
    }
}

// MARK: Confirmation

/// "Are you sure?", as a card from the bottom of the screen instead of the system
/// action sheet: what will happen, what it affects (in a mono block), and two keycaps.
struct ConfirmationRequest: Identifiable {
    let id = UUID()
    var title: String
    var message: String
    var detailCaption: String? = nil
    var detail: [String] = []
    var detailLineLimit: Int? = nil
    var confirmTitle: String
    var confirmSymbol: String? = nil
    var destructive = false
    var cancelTitle = "Cancel"
    var edit: (() -> Void)? = nil
    var confirm: () -> Void
}

struct ConfirmationCard: View {
    let request: ConfirmationRequest
    let dismiss: () -> Void
    @Environment(\.palette) private var p
    @AccessibilityFocusState private var titleFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: Space.l) {
            VStack(alignment: .leading, spacing: Space.s) {
                Text(request.title)
                    .font(.headline)
                    .foregroundStyle(p.text.color)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityFocused($titleFocused)
                Text(request.message)
                    .font(.subheadline)
                    .foregroundStyle(p.textSecondary.color)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !request.detail.isEmpty {
                MonoBlock(caption: request.detailCaption, lines: request.detail, lineLimit: request.detailLineLimit)
            }
            if let edit = request.edit {
                Button {
                    dismiss()
                    edit()
                } label: {
                    Label("Edit paste", systemImage: "square.and.pencil").frame(maxWidth: .infinity)
                }
                .buttonStyle(KeycapButtonStyle(kind: .secondary))
            }
            AdaptiveStack {
                Button(action: dismiss) { Text(request.cancelTitle).frame(maxWidth: .infinity) }
                    .buttonStyle(KeycapButtonStyle(kind: .secondary))
                Button {
                    dismiss()
                    request.confirm()
                } label: {
                    Group {
                        if let symbol = request.confirmSymbol {
                            Label(request.confirmTitle, systemImage: symbol)
                        } else {
                            Text(request.confirmTitle)
                        }
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(KeycapButtonStyle(kind: request.destructive ? .destructive : .primary))
                .accessibilityIdentifier("confirm-" + request.confirmTitle)
            }
        }
        .padding(Space.xl)
        .frame(maxWidth: 440)
        .background(RoundedRectangle(cornerRadius: Radius.panel, style: .continuous).fill(p.surface.color))
        .overlay(RoundedRectangle(cornerRadius: Radius.panel, style: .continuous)
            .strokeBorder(request.destructive ? p.error.color.opacity(0.55) : p.stroke.color, lineWidth: 1))
        .padding(.horizontal, Space.gutter)
        .padding(.bottom, Space.gutter)
        .accessibilityAddTraits(.isModal)
        .accessibilityAction(.escape, dismiss)
        .onAppear { titleFocused = true }
    }
}

private struct ConfirmationOverlay: ViewModifier {
    @Binding var request: ConfirmationRequest?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content.accessibilityHidden(request != nil).overlay {
            ZStack(alignment: .bottom) {
                if let pending = request {
                    Color.black.opacity(0.55)
                        .ignoresSafeArea()
                        .onTapGesture { request = nil }
                        .accessibilityHidden(true)
                        .transition(.opacity)
                    ScrollView {
                        ConfirmationCard(request: pending) { request = nil }
                            .frame(maxWidth: .infinity)
                    }
                    .defaultScrollAnchor(.bottom)
                    .scrollBounceBehavior(.basedOnSize)
                    .fixedSize(horizontal: false, vertical: true)
                    .id(pending.id)
                    .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(Motion.animation(reduceMotion: reduceMotion), value: request?.id)
        }
    }
}

extension View {
    /// Shows `request` as a confirmation card over this view until answered.
    func confirmationPanel(_ request: Binding<ConfirmationRequest?>) -> some View {
        modifier(ConfirmationOverlay(request: request))
    }
}
