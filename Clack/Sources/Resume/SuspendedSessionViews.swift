import SwiftUI

/// A mosh session kept from an earlier run of the app, on the hosts screen: resume it (its
/// last screen comes back, then the live session), or end it (resumed out of sight and
/// closed, which ends the remote shell). Only mosh sessions are ever listed: SSH sessions
/// end when iOS suspends the app.
struct SuspendedSessionCard: View {
    let record: SuspendedSession
    let isEnding: Bool
    let resume: () -> Void
    let end: () -> Void
    @Environment(\.palette) private var p

    private var whenText: String {
        let ago = LastConnectedText.describe(record.suspendedAt)
        let lowered = ago.prefix(1).lowercased() + ago.dropFirst()
        switch record.reason {
        case .background: return "Suspended " + lowered
        case .quit: return "Left when Clack quit, " + lowered
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            HStack(alignment: .firstTextBaseline, spacing: Space.s) {
                Image(systemName: "pause.circle.fill")
                    .font(.title3)
                    .foregroundStyle(p.stalled.color)
                    .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 5 }
                    .accessibilityHidden(true)
                Text(record.title)
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(p.text.color)
                    .lineLimit(2)
                CarrierBadge(record.host.carrier)
                    .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4 }
                Spacer(minLength: 0)
            }
            VStack(alignment: .leading, spacing: Space.xxs) {
                Text(record.endpoint)
                    .font(Typeface.mono(14, relativeTo: .subheadline))
                    .foregroundStyle(p.textSecondary.color)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(whenText + ". Its screen comes back; earlier scrollback doesn't.")
                    .font(.footnote)
                    .foregroundStyle(p.textTertiary.color)
                    .fixedSize(horizontal: false, vertical: true)
            }
            AdaptiveStack(spacing: Space.s) {
                Button(action: end) {
                    if isEnding {
                        HStack(spacing: Space.s) {
                            ProgressView().controlSize(.small).tint(p.textSecondary.color)
                            Text("Ending")
                        }
                        .frame(maxWidth: .infinity)
                    } else {
                        Label("End session", systemImage: "stop.circle").frame(maxWidth: .infinity)
                    }
                }
                .buttonStyle(KeycapButtonStyle(kind: .secondary, compact: true))
                Button(action: resume) {
                    Label("Resume", systemImage: "play.fill").frame(maxWidth: .infinity)
                }
                .buttonStyle(KeycapButtonStyle(kind: .primary, compact: true))
            }
            .disabled(isEnding)
        }
        .padding(Space.l)
        .cardBackground()
        .overlay(RoundedRectangle(cornerRadius: Radius.card, style: .continuous)
            .strokeBorder(p.stalled.color.opacity(0.35), lineWidth: 1))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Suspended session, \(record.title), \(record.endpoint), \(whenText)")
    }
}

/// A short message about stored sessions (e.g. one that could only be removed locally).
struct ResumeNoticeCard: View {
    let notice: ResumeNotice
    let dismiss: () -> Void
    @Environment(\.palette) private var p

    var body: some View {
        HStack(alignment: .top, spacing: Space.m) {
            Image(systemName: "info.circle.fill")
                .font(.title3)
                .foregroundStyle(p.stalled.color)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Space.xxs) {
                Text(notice.title)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(p.text.color)
                Text(notice.message)
                    .font(.footnote)
                    .foregroundStyle(p.textSecondary.color)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            Button(action: dismiss) { Image(systemName: "xmark") }
                .buttonStyle(IconButtonStyle())
                .padding(.top, -Space.s)
                .padding(.trailing, -Space.s)
                .accessibilityLabel("Dismiss")
        }
        .padding(Space.l)
        .cardBackground()
        .accessibilityElement(children: .contain)
    }
}
