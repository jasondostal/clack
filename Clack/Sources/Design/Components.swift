import ClackTransport
import SwiftUI

// Shared SwiftUI pieces built from the tokens. The keycap idea runs through them:
// primary buttons stand on a lip and travel down when pressed, like the accessory keys.

// MARK: Buttons

/// A button drawn as a wide keycap. `.primary` is the accent cap (one per screen);
/// `.secondary` a neutral cap; `.destructive` a neutral cap with an error legend.
struct KeycapButtonStyle: ButtonStyle {
    enum Kind { case primary, secondary, destructive }
    var kind: Kind = .primary
    var compact = false
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        let p = Palette.current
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
        }
        let pressed = configuration.isPressed
        let travel = reduceMotion ? 0 : Elevation.lip
        return configuration.label
            .font(compact ? .subheadline.weight(.semibold) : .body.weight(.semibold))
            .foregroundStyle(legend)
            .padding(.horizontal, compact ? Space.m : Space.l)
            .frame(minHeight: compact ? 36 : 48)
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

    func makeBody(configuration: Configuration) -> some View {
        let p = Palette.current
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

    var body: some View {
        ZStack {
            Text(title)
                .font(.headline)
                .foregroundStyle(Palette.current.text.color)
                .lineLimit(1)
                .padding(.horizontal, 96)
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
        // Like the system navigation bar, the header stops growing before it would clip.
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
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

/// A small label above a group of fields: "ADDRESS".
struct SectionLabel: View {
    let text: String

    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text.uppercased())
            .font(Typeface.mono(11, .semibold, relativeTo: .caption))
            .tracking(1.2)
            .foregroundStyle(Palette.current.textSecondary.color)
            .accessibilityAddTraits(.isHeader)
    }
}

extension View {
    /// Card: surface fill, a hairline, a faint lit top edge.
    func cardBackground(pressed: Bool = false) -> some View {
        let p = Palette.current
        return background {
            RoundedRectangle(cornerRadius: Radius.card, style: .continuous)
                .fill(pressed ? p.raised.color : p.surface.color)
                .overlay {
                    RoundedRectangle(cornerRadius: Radius.card, style: .continuous)
                        .strokeBorder(LinearGradient(colors: [Color.white.opacity(0.09), p.stroke.color.opacity(0.5)],
                                                     startPoint: .top, endPoint: .bottom), lineWidth: 1)
                }
        }
    }

    /// The screen background.
    func canvasBackground() -> some View {
        background(Palette.current.canvas.color.ignoresSafeArea())
    }
}

// MARK: Fields

/// A text input's well: raised fill, hairline; accent outline while focused, error
/// outline (with the message under it) when there is a problem.
struct FieldWell: ViewModifier {
    var focused: Bool
    var problem: Bool

    func body(content: Content) -> some View {
        let p = Palette.current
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

    var body: some View {
        Label {
            Text(text)
        } icon: {
            Image(systemName: "exclamationmark.circle.fill")
        }
        .font(.footnote)
        .foregroundStyle(Palette.current.error.color)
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
        let p = Palette.current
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

// MARK: Badges

/// ssh / mosh, as a small keycap legend.
struct CarrierBadge: View {
    let label: String

    init(_ carrier: Carrier) { label = carrier.rawValue }
    init(label: String) { self.label = label }

    var body: some View {
        let p = Palette.current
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
