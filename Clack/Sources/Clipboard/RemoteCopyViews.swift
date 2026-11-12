import SwiftUI

/// The note at the top of the terminal about a copy: "box copied 42 characters · Allow",
/// "Copied 42 characters from box". It takes no room and blocks nothing: the terminal
/// stays usable around it. Gone by itself after a while, or with its X.
struct RemoteCopyToastView: View {
    @ObservedObject var controller: RemoteCopyController
    @Environment(\.palette) private var p
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            if let toast = controller.toast {
                note(toast)
                    .id(toast.id)
                    .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
                    .task(id: toast.id) {
                        try? await Task.sleep(nanoseconds: UInt64(toast.lifetime * 1_000_000_000))
                        controller.dismiss(toast.id)
                    }
                    .onAppear {
                        UIAccessibility.post(notification: .announcement, argument: toast.message)
                    }
            }
        }
        .animation(Motion.animation(reduceMotion: reduceMotion), value: controller.toast?.id)
    }

    private func note(_ toast: RemoteCopyToast) -> some View {
        HStack(spacing: Space.s) {
            Image(systemName: symbol(toast))
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(toast.kind == .tooLarge ? p.stalled.color : p.accent.color)
                .accessibilityHidden(true)
            Text(toast.message)
                .font(.footnote.weight(.medium))
                .foregroundStyle(p.text.color)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            if case .offer = toast.kind {
                Button("Allow") { controller.allow() }
                    .buttonStyle(KeycapButtonStyle(kind: .primary, compact: true))
                    .accessibilityHint("Puts the text on the clipboard")
                Button { controller.dismiss() } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(p.textSecondary.color)
                        .frame(width: 32, height: 36)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Don't copy")
            }
        }
        .padding(.leading, Space.m)
        .padding(.trailing, isOffer(toast) ? Space.xs : Space.m)
        .padding(.vertical, isOffer(toast) ? Space.xs : Space.s)
        .background(Capsule().fill(p.surface.color))
        .overlay(Capsule().strokeBorder(p.stroke.color, lineWidth: 1))
        .padding(.horizontal, Space.gutter)
        .padding(.top, Space.s)
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
        .accessibilityElement(children: .contain)
    }

    private func isOffer(_ toast: RemoteCopyToast) -> Bool {
        if case .offer = toast.kind { return true }
        return false
    }

    private func symbol(_ toast: RemoteCopyToast) -> String {
        switch toast.kind {
        case .offer: return "doc.on.clipboard"
        case .copied, .copiedLink: return "checkmark.circle.fill"
        case .tooLarge: return "exclamationmark.triangle.fill"
        }
    }
}

/// Settings > Remote copy: what a program on the server may do with the clipboard.
struct RemoteCopySettingsSection: View {
    @Environment(\.palette) private var p
    @AppStorage(AppSettings.remoteCopyKey) private var policy = RemoteCopyPolicy.ask.rawValue

    static let id = "settings.remoteCopy"

    var body: some View {
        PanelSection("Remote copy") {
            VStack(spacing: 0) {
                ForEach(Array(RemoteCopyPolicy.allCases.enumerated()), id: \.element) { index, option in
                    if index > 0 { CardDivider() }
                    row(option)
                }
            }
            .cardBackground()
            SectionNote("Programs on the server, such as tmux, vim or a shell script, can put text on this phone's clipboard (OSC 52), up to 100 KB at a time. They can never read it.")
        }
    }

    private func row(_ option: RemoteCopyPolicy) -> some View {
        let chosen = policy == option.rawValue
        return Button {
            if !chosen { Haptics.key() }
            policy = option.rawValue
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: Space.m) {
                VStack(alignment: .leading, spacing: Space.xxs) {
                    Text(option.title).font(.body.weight(.medium)).foregroundStyle(p.text.color)
                    Text(option.detail).font(.footnote).foregroundStyle(p.textSecondary.color)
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
