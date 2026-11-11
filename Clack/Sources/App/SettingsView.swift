import SwiftUI

/// App settings: the accessory row's feel and predicted echo, plus acknowledgements.
struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @AppStorage(AppSettings.keySoundKey) private var keySound = false
    @AppStorage(AppSettings.keyHapticsKey) private var keyHaptics = true
    @AppStorage(AppSettings.predictionModeKey) private var predictionMode = PredictionMode.adaptive.rawValue
    @AppStorage(AppSettings.paletteKey) private var paletteName = Palette.graphite.name

    var body: some View {
        let p = Palette.current
        VStack(spacing: 0) {
            PanelHeader(title: "Settings", close: { dismiss() }) { Color.clear.frame(width: 44, height: 44) }
            ScrollView {
                VStack(alignment: .leading, spacing: Space.xxl) {
                    VStack(alignment: .leading, spacing: Space.m) {
                        SectionLabel("Theme")
                        VStack(spacing: 0) {
                            ForEach(Array(Palette.all.enumerated()), id: \.element.name) { index, palette in
                                if index > 0 { divider }
                                themeRow(palette)
                            }
                        }
                        .cardBackground()
                    }
                    VStack(alignment: .leading, spacing: Space.m) {
                        SectionLabel("Key row")
                        VStack(spacing: 0) {
                            toggleRow("Key sound", detail: "A soft click per key. Off: the system keyboard click, if it's on in iOS Settings. Muted by the silent switch either way.",
                                      isOn: $keySound)
                                .onChange(of: keySound) { _, on in if on { KeySound.preview() } }
                            divider
                            toggleRow("Haptics", detail: "A light tap per key, and once more when a held arrow starts repeating.",
                                      isOn: $keyHaptics)
                        }
                        .cardBackground()
                    }
                    VStack(alignment: .leading, spacing: Space.m) {
                        SectionLabel("Predictive echo (mosh)")
                        VStack(spacing: 0) {
                            ForEach(Array(PredictionMode.allCases.enumerated()), id: \.element) { index, mode in
                                if index > 0 { divider }
                                optionRow(mode)
                            }
                        }
                        .cardBackground()
                    }
                    VStack(alignment: .leading, spacing: Space.m) {
                        SectionLabel("Acknowledgements")
                        VStack(alignment: .leading, spacing: Space.s) {
                            Text("JetBrains Mono, © 2020 The JetBrains Mono Project Authors, under the SIL Open Font License 1.1 (included with the app).")
                            Text("Key click: synthesised for Clack, public domain (CC0).")
                        }
                        .font(.footnote)
                        .foregroundStyle(p.textSecondary.color)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(Space.l)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .cardBackground()
                    }
                }
                .padding(.horizontal, Space.gutter)
                .padding(.top, Space.m)
                .padding(.bottom, Space.xxl)
            }
        }
        .canvasBackground()
    }

    private var divider: some View {
        Rectangle().fill(Palette.current.stroke.color.opacity(0.7)).frame(height: 1).padding(.leading, Space.l)
    }

    private func toggleRow(_ title: String, detail: String, isOn: Binding<Bool>) -> some View {
        let p = Palette.current
        return Toggle(isOn: isOn) {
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

    private func themeRow(_ palette: Palette) -> some View {
        let p = Palette.current
        let chosen = Palette.named(paletteName).name == palette.name
        return Button {
            paletteName = palette.name
        } label: {
            HStack(spacing: Space.m) {
                // A swatch in the theme's own colours: canvas, a keycap, the accent.
                HStack(spacing: 3) {
                    ForEach([palette.canvas, palette.cap, palette.accent], id: \.hex) { colour in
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
        let p = Palette.current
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
