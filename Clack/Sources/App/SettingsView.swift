import SwiftUI

/// App settings: theme, terminal text size, the accessory row's feel, predicted echo
/// and iCloud sync, plus the version and acknowledgements. Picking a theme recolours everything in place.
struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.palette) private var p
    @EnvironmentObject private var theme: ThemeStore
    @AppStorage(AppSettings.keySoundKey) private var keySound = false
    @AppStorage(AppSettings.keyHapticsKey) private var keyHaptics = true
    @AppStorage(AppSettings.predictionModeKey) private var predictionMode = PredictionMode.adaptive.rawValue
    @AppStorage(TerminalFontSize.key) private var fontSize = Double(TerminalFontSize.standard)
    @State private var confirmation: ConfirmationRequest?
    @State private var showsAcknowledgements = Self.debugOpensAcknowledgements

    var body: some View {
        ScrollViewReader { proxy in
            panel
            #if DEBUG
            .task {
                // An explicit section (including "top") wins over the
                // sync fixture's usual scroll to the iCloud settings.
                guard LaunchOptions.syncState != nil,
                      UserDefaults.standard.string(forKey: "debugSettingsSection") == nil else { return }
                try? await Task.sleep(nanoseconds: 300_000_000)
                proxy.scrollTo(SyncSettingsSection.id, anchor: .top)
            }
            .task {
                // -debugSettingsSection lock|bell: open at App lock or Bell.
                guard let id = SettingsView.debugSection else { return }
                try? await Task.sleep(nanoseconds: 300_000_000)
                proxy.scrollTo(id, anchor: .top)
            }
            #endif
        }
    }

    private var panel: some View {
        PanelScaffold(title: "Settings", close: { dismiss() }) {
            Color.clear.frame(width: 44, height: 44)
        } content: {
            PanelSection("Theme") {
                VStack(spacing: 0) {
                    ForEach(Array(Palette.all.enumerated()), id: \.element.name) { index, palette in
                        if index > 0 { CardDivider() }
                        themeRow(palette)
                    }
                }
                .cardBackground()
            }
            PanelSection("Terminal") {
                textSizeRow.cardBackground()
            }
            PanelSection("Key row") {
                VStack(spacing: 0) {
                    toggleRow("Key sound", detail: "Use Clack’s click instead of the system sound. Silent mode mutes both.",
                              isOn: $keySound)
                        .onChange(of: keySound) { _, on in if on { KeySound.preview() } }
                    CardDivider()
                    toggleRow("Haptics", detail: "Feel each tap and the start of arrow repeat.",
                              isOn: $keyHaptics)
                }
                .cardBackground()
            }
            PanelSection("Predictive echo (mosh)") {
                VStack(spacing: 0) {
                    ForEach(Array(PredictionMode.allCases.enumerated()), id: \.element) { index, mode in
                        if index > 0 { CardDivider() }
                        optionRow(mode)
                    }
                }
                .cardBackground()
                SectionNote("The bolt lights up while Clack predicts your typing. Tap it in a session to change modes.")
            }
            AppLockSettingsSection(lock: .shared).id(AppLockSettingsSection.id)
            BellSettingsSection().id(BellSettingsSection.id)
            RemoteCopySettingsSection().id(RemoteCopySettingsSection.id)
            SyncSettingsSection(confirmation: $confirmation).id(SyncSettingsSection.id)
            PanelSection("About") {
                VStack(spacing: 0) {
                    HStack(spacing: Space.m) {
                        Text("Version").font(.body.weight(.medium)).foregroundStyle(p.text.color)
                        Spacer(minLength: Space.s)
                        Text(verbatim: AppVersion.current.description)
                            .font(Typeface.mono(14, relativeTo: .subheadline))
                            .foregroundStyle(p.textSecondary.color)
                    }
                    .padding(.horizontal, Space.l)
                    .padding(.vertical, Space.m)
                    .accessibilityElement(children: .combine)
                    CardDivider()
                    Button { showsAcknowledgements = true } label: {
                        HStack(spacing: Space.m) {
                            VStack(alignment: .leading, spacing: Space.xxs) {
                                Text("Acknowledgements").font(.body.weight(.medium)).foregroundStyle(p.text.color)
                                Text("Open-source code and the font Clack is built with, and their licences.")
                                    .font(.footnote).foregroundStyle(p.textSecondary.color)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer(minLength: 0)
                            Image(systemName: "chevron.right")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(p.textTertiary.color)
                                .accessibilityHidden(true)
                        }
                        .padding(.horizontal, Space.l)
                        .padding(.vertical, Space.m)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(PressDimStyle())
                    .accessibilityElement(children: .combine)
                    .accessibilityAddTraits(.isButton)
                }
                .cardBackground()
            }
        }
        .confirmationPanel($confirmation)
        .sheet(isPresented: $showsAcknowledgements) {
            AcknowledgementsView()
                .environment(\.palette, p)
                .presentationBackground(p.canvas.color)
        }
        #if DEBUG
        .task {
            // -debugSelectTheme a|b: pick a theme a moment after opening (in-place switch shot).
            guard let name = LaunchOptions.selectTheme else { return }
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            theme.select(Palette.named(name))
        }
        #endif
    }

    /// -debugAcknowledgements YES (with -debugSettings): open the acknowledgements.
    private static var debugOpensAcknowledgements: Bool {
        #if DEBUG
        return LaunchOptions.acknowledgements
        #else
        return false
        #endif
    }

    private func toggleRow(_ title: String, detail: String, isOn: Binding<Bool>) -> some View {
        Toggle(isOn: isOn) {
            VStack(alignment: .leading, spacing: Space.xxs) {
                Text(title).font(.body.weight(.medium)).foregroundStyle(p.text.color)
                Text(detail).font(.footnote).foregroundStyle(p.textSecondary.color)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .tint(p.accent.color)
        .padding(.horizontal, Space.l)
        .padding(.vertical, Space.m)
    }

    /// Text size: − and + keycaps around the size, and a line of mono at that size.
    private var textSizeRow: some View {
        let size = TerminalFontSize.clamp(CGFloat(fontSize))
        return VStack(alignment: .leading, spacing: Space.m) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: Space.m) {
                    sizeTitle
                    Spacer(minLength: 0)
                    sizeStepper(size)
                }
                VStack(alignment: .leading, spacing: Space.m) {
                    sizeTitle
                    sizeStepper(size)
                }
            }
            Text(verbatim: "~$ ls -la | grep src")
                .font(.custom(Typeface.monoName(.regular), fixedSize: size))
                .foregroundStyle(p.terminal.foreground.color)
                .lineLimit(1)
                .minimumScaleFactor(0.5)
                .padding(.horizontal, Space.m)
                .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: Radius.control, style: .continuous).fill(p.terminal.background.color))
                .accessibilityHidden(true)
        }
        .padding(.horizontal, Space.l)
        .padding(.vertical, Space.m)
    }

    private var sizeTitle: some View {
        VStack(alignment: .leading, spacing: Space.xxs) {
            Text("Text size").font(.body.weight(.medium)).foregroundStyle(p.text.color)
            Text("Pinch the terminal to change it in a session.").font(.footnote).foregroundStyle(p.textSecondary.color)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func sizeStepper(_ size: CGFloat) -> some View {
        HStack(spacing: Space.s) {
            Button { setSize(size - 1) } label: { Image(systemName: "minus") }
                .buttonStyle(KeycapButtonStyle(kind: .secondary, compact: true))
                .disabled(size <= TerminalFontSize.minimum)
                .accessibilityLabel("Smaller")
            Text("\(Int(size)) pt")
                .font(Typeface.mono(15, .medium, relativeTo: .body))
                .foregroundStyle(p.text.color)
                .frame(minWidth: 52)
                .accessibilityHidden(true)
            Button { setSize(size + 1) } label: { Image(systemName: "plus") }
                .buttonStyle(KeycapButtonStyle(kind: .secondary, compact: true))
                .disabled(size >= TerminalFontSize.maximum)
                .accessibilityLabel("Larger")
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Terminal text size")
        .accessibilityValue("\(Int(size)) points")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: setSize(size + 1)
            case .decrement: setSize(size - 1)
            @unknown default: break
            }
        }
    }

    private func setSize(_ size: CGFloat) {
        let clamped = TerminalFontSize.clamp(size)
        guard clamped != CGFloat(fontSize) else { return }
        Haptics.key()
        fontSize = Double(clamped)
    }

    private func themeRow(_ palette: Palette) -> some View {
        let chosen = theme.palette.name == palette.name
        return Button {
            if !chosen { Haptics.key() }
            theme.select(palette)
        } label: {
            HStack(spacing: Space.m) {
                // A swatch in the theme's own colours: its terminal, a keycap, the accent.
                HStack(spacing: 3) {
                    ForEach([palette.terminal.background, palette.cap, palette.accent], id: \.hex) { colour in
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(colour.color)
                            .frame(width: 14, height: 26)
                    }
                }
                .padding(4)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(palette.surface.color))
                .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).stroke(palette.stroke.color, lineWidth: 1))
                .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: Space.xxs) {
                    Text(palette.title).font(.body.weight(.medium)).foregroundStyle(p.text.color)
                    Text(palette.detail).font(.footnote).foregroundStyle(p.textSecondary.color)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                Image(systemName: chosen ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(chosen ? p.accent.color : p.stroke.color)
            }
            .padding(.horizontal, Space.l)
            .padding(.vertical, Space.m)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressDimStyle())
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }

    private func optionRow(_ mode: PredictionMode) -> some View {
        let chosen = predictionMode == mode.rawValue
        return Button {
            predictionMode = mode.rawValue
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: Space.m) {
                VStack(alignment: .leading, spacing: Space.xxs) {
                    Text(mode.title).font(.body.weight(.medium)).foregroundStyle(p.text.color)
                    Text(mode.detail).font(.footnote).foregroundStyle(p.textSecondary.color)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                Image(systemName: chosen ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(chosen ? p.accent.color : p.stroke.color)
            }
            .padding(.horizontal, Space.l)
            .padding(.vertical, Space.m)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressDimStyle())
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }
}
