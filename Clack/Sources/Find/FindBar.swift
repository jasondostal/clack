import SwiftUI

// The find bar: under the terminal, where the key row was (same height, so the terminal
// keeps its size while the keyboard stays up). Opened from the session menu's Find; the
// X closes it. X, the field (with "3 of 17" in it), match case, regular expression, and
// the previous (older, up) and next (newer, down) keys.

/// Holds the bar's place under the terminal while it is open.
struct FindBarSlot: View {
    @ObservedObject var find: FindController
    /// Mosh sessions: the note about what their scrollback holds.
    var isMosh = false

    var body: some View {
        if find.isOpen {
            FindBar(find: find, isMosh: isMosh)
                .transition(.opacity)
        }
    }
}

private struct FindBar: View {
    @ObservedObject var find: FindController
    let isMosh: Bool
    @FocusState private var focused: Bool
    @Environment(\.palette) private var p
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        Group {
            if typeSize.isAccessibilitySize {
                VStack(spacing: Space.xs) {
                    HStack(spacing: Space.xs) {
                        close
                        field
                    }
                    // The count gets a row of its own with the keys: the query keeps the field.
                    HStack(spacing: Space.s) {
                        count
                            .padding(.leading, Space.s)
                        Spacer(minLength: 0)
                        options
                        steps
                    }
                }
                .padding(.vertical, Space.xs)
            } else {
                HStack(spacing: Space.xs) {
                    close
                    field
                    options
                    steps
                }
            }
        }
        .padding(.leading, Space.xxs)
        .padding(.trailing, Space.s)
        .frame(minHeight: KeyAccessoryView.height)
        .background(p.plate.color.ignoresSafeArea(edges: [.horizontal, .bottom]))
        .overlay(alignment: .top) { Rectangle().fill(p.stroke.color.opacity(0.7)).frame(height: 1) }
        .overlay(alignment: .top) { emptyNote }
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
        .onAppear { focused = find.fieldFocused }
        .onChange(of: find.fieldFocused) { _, wanted in if focused != wanted { focused = wanted } }
        .onChange(of: focused) { _, now in if find.fieldFocused != now { find.fieldFocused = now } }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Find")
    }

    private var close: some View {
        CloseButton(label: "Close find") { find.close() }
            .keyboardShortcut(.cancelAction)
    }

    private var field: some View {
        HStack(spacing: Space.s) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(p.textSecondary.color)
                .accessibilityHidden(true)
            TextField("Find", text: $find.query.text,
                      prompt: Text(find.query.regex ? "Regular expression" : "Find in scrollback")
                          .foregroundStyle(p.textTertiary.color))
                .font(Typeface.mono(15, relativeTo: .body))
                .foregroundStyle(p.text.color)
                .tint(p.accent.color)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .focused($focused)
                .onSubmit {
                    find.submit()
                    // Return goes on to the next match up; the keyboard stays.
                    focused = true
                }
                .accessibilityLabel("Find in scrollback")
                .accessibilityValue(find.query.text.isEmpty ? "" : find.query.text + ", " + find.spokenCount)
            if !typeSize.isAccessibilitySize { count }
        }
        .padding(.horizontal, Space.s)
        .frame(minHeight: 36)
        .background(RoundedRectangle(cornerRadius: Radius.key, style: .continuous).fill(p.well.color))
        .overlay(RoundedRectangle(cornerRadius: Radius.key, style: .continuous)
            .strokeBorder(focused ? p.accent.color : p.stroke.color, lineWidth: focused ? 1.5 : 1))
        .contentShape(Rectangle())
        .onTapGesture { focused = true }
    }

    /// "3 of 17" (VoiceOver hears it with the field's value).
    @ViewBuilder private var count: some View {
        if let text = find.countText {
            Text(text)
                .font(Typeface.mono(12, .medium, relativeTo: .caption))
                .monospacedDigit()
                .foregroundStyle(countColor)
                .lineLimit(1)
                .fixedSize()
                .accessibilityHidden(true)
        }
    }

    private var countColor: Color {
        switch find.status {
        case .invalidPattern, .tooSlow: return p.error.color
        default: return find.matches.isEmpty ? p.textTertiary.color : p.textSecondary.color
        }
    }

    /// Match case, regular expression: latching keycaps (lit while on), like ctrl.
    private var options: some View {
        HStack(spacing: Space.xs) {
            FindKey(label: "Aa", symbol: nil, latched: find.query.caseSensitive,
                    spoken: "Match case") { find.query.caseSensitive.toggle() }
            FindKey(label: ".*", symbol: nil, latched: find.query.regex,
                    spoken: "Regular expression") { find.query.regex.toggle() }
        }
    }

    private var steps: some View {
        HStack(spacing: Space.xs) {
            FindKey(label: nil, symbol: "chevron.up", latched: false, spoken: "Previous match") { find.previous() }
                .keyboardShortcut("g", modifiers: [.command, .shift])
                .disabled(find.matches.isEmpty)
            FindKey(label: nil, symbol: "chevron.down", latched: false, spoken: "Next match") { find.next() }
                .keyboardShortcut("g", modifiers: .command)
                .disabled(find.matches.isEmpty)
        }
    }

    /// Over mosh: what the scrollback can hold.
    @ViewBuilder private var emptyNote: some View {
        if FindNotes.showsMoshNote(isMosh: isMosh, queryIsEmpty: find.query.text.isEmpty,
                              hasMatches: !find.matches.isEmpty, isSearching: find.status == .searching) {
            Text(find.query.text.isEmpty
                 ? "Mosh sends screens, not history: this finds only what reached this screen."
                 : "Not on this screen. Mosh sends screens, not history, so lines that scrolled past never arrived.")
                .font(.caption)
                .foregroundStyle(p.textSecondary.color)
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .padding(.horizontal, Space.m)
                .padding(.vertical, Space.xs)
                .background(Capsule().fill(p.surface.color))
                .overlay(Capsule().strokeBorder(p.stroke.color, lineWidth: 1))
                .padding(.horizontal, Space.l)
                .padding(.bottom, Space.s)
                .fixedSize(horizontal: false, vertical: true)
                // Above the bar, over the terminal's last rows: no room taken, no resize.
                .frame(height: 0, alignment: .bottom)
                .allowsHitTesting(false)
                .transition(.opacity)
        }
    }
}

/// A small keycap in the find bar: the key row's look (a raised cap on a darker lip),
/// lit in the accent while latched.
private struct FindKey: View {
    let label: String?
    let symbol: String?
    let latched: Bool
    let spoken: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Group {
                if let symbol {
                    Image(systemName: symbol).font(.system(.subheadline, weight: .bold))
                } else if let label {
                    Text(label).font(Typeface.mono(14, .bold, relativeTo: .body)).lineLimit(1).fixedSize()
                }
            }
            .frame(minWidth: 18)
        }
        .buttonStyle(FindKeyStyle(latched: latched))
        .accessibilityLabel(spoken)
        .accessibilityAddTraits(latched ? [.isSelected] : [])
    }
}

private struct FindKeyStyle: ButtonStyle {
    let latched: Bool
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.palette) private var p

    func makeBody(configuration: Configuration) -> some View {
        let pressed = configuration.isPressed
        let travel = reduceMotion ? 0 : Elevation.lip
        let face = latched ? p.accent.color : p.cap.color
        let lip = latched ? Color(p.accent.mixed(with: .black, 0.45)) : p.capLip.color
        return configuration.label
            .foregroundStyle(latched ? p.onAccent.color : p.capLegend.color)
            .padding(.horizontal, Space.s)
            .frame(minWidth: 36, minHeight: 34)
            .background {
                RoundedRectangle(cornerRadius: Radius.key, style: .continuous)
                    .fill(face)
                    .overlay {
                        RoundedRectangle(cornerRadius: Radius.key, style: .continuous)
                            .strokeBorder(LinearGradient(colors: [.white.opacity(pressed ? 0 : 0.14), .clear],
                                                         startPoint: .top, endPoint: .center), lineWidth: 1)
                    }
                    .brightness(pressed ? -0.08 : 0)
            }
            .offset(y: pressed ? travel : 0)
            .background {
                RoundedRectangle(cornerRadius: Radius.key, style: .continuous)
                    .fill(lip)
                    .offset(y: travel)
                    .opacity(pressed && !reduceMotion ? 0 : 1)
            }
            .padding(.bottom, travel)
            .opacity(isEnabled ? 1 : 0.4)
            .contentShape(Rectangle())
            .animation(pressed ? nil : .easeOut(duration: Motion.release), value: pressed)
    }
}

enum FindNotes {
    /// Whether the mosh note shows: before anything is typed, and when a finished search
    /// found nothing (the moment the missing history is the likely reason).
    static func showsMoshNote(isMosh: Bool, queryIsEmpty: Bool, hasMatches: Bool, isSearching: Bool) -> Bool {
        isMosh && (queryIsEmpty || (!hasMatches && !isSearching))
    }
}
