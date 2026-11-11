import SwiftUI

/// The lock screen: the app mark on the canvas, one line of state, one Unlock key.
/// Also what the app switcher's snapshot shows while the lock is on.
struct LockScreen: View {
    @ObservedObject var lock: AppLock
    /// False for the stand-in drawn under the lock window on the very first frame.
    var interactive = true
    @Environment(\.palette) private var p
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            p.canvas.color.ignoresSafeArea()
            VStack(spacing: 0) {
                Spacer(minLength: Space.xxl)
                ClackMark(size: 92)
                    .padding(.bottom, Space.xl)
                Text("Clack is locked")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(p.text.color)
                    .padding(.bottom, Space.xs)
                Group {
                    if let problem = lock.problem {
                        Label(problem, systemImage: "exclamationmark.triangle")
                            .labelStyle(TightLabelStyle())
                            .foregroundStyle(p.stalled.color)
                    } else {
                        Text("Your sessions keep running.")
                            .foregroundStyle(p.textSecondary.color)
                    }
                }
                .font(.footnote)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 320)
                Spacer(minLength: Space.xxl)
                if interactive {
                    unlockKey
                }
            }
            .padding(.horizontal, Space.gutter)
            .padding(.bottom, Space.xxl)
        }
        .accessibilityElement(children: .contain)
        .animation(Motion.animation(reduceMotion: reduceMotion), value: lock.problem)
    }

    private var unlockKey: some View {
        Button {
            Task { await lock.unlock() }
        } label: {
            Label(lock.isAuthenticating ? "Unlocking…" : "Unlock", systemImage: lock.method.symbol)
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(KeycapButtonStyle(kind: .primary))
        .frame(maxWidth: 320)
        .disabled(lock.isAuthenticating)
        .keyboardShortcut(.defaultAction)
        .accessibilityHint("Asks for \(lock.method == .passcode ? "your passcode" : lock.method.name)")
    }
}

/// Clack's mark, after the app icon: a dark keycap with a prompt legend (a chevron in the
/// cap legend colour and a block cursor in the accent), in the current theme.
struct ClackMark: View {
    var size: CGFloat = 92
    @Environment(\.palette) private var p

    var body: some View {
        let radius = size * 0.24
        let lip = max(3, size * 0.06)
        ZStack {
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .fill(p.capLip.color)
                .offset(y: lip)
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .fill(LinearGradient(colors: [p.capHighlight.color, p.cap.color],
                                     startPoint: .top, endPoint: UnitPoint(x: 0.5, y: 0.35)))
                .overlay {
                    RoundedRectangle(cornerRadius: radius, style: .continuous)
                        .strokeBorder(LinearGradient(colors: [.white.opacity(0.18), .clear],
                                                     startPoint: .top, endPoint: .center), lineWidth: 1)
                }
            HStack(spacing: size * 0.09) {
                Image(systemName: "chevron.right")
                    .font(.system(size: size * 0.34, weight: .heavy))
                    .foregroundStyle(p.capLegend.color)
                RoundedRectangle(cornerRadius: size * 0.02, style: .continuous)
                    .fill(p.accent.color)
                    .frame(width: size * 0.13, height: size * 0.36)
            }
            .offset(x: size * 0.01)
        }
        .frame(width: size, height: size)
        .padding(.bottom, lip)
        .accessibilityHidden(true)
    }
}
