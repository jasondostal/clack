import SwiftUI
import UIKit

/// The card a tapped link shows before anything happens: the whole address, then Copy,
/// and Open for a web link. Other schemes (ssh, mailto, file, …) and OSC 8 links to
/// them are copy only. An OSC 8 link says that the program chose where it goes.
struct LinkCard: View {
    let link: TerminalLink
    let open: () -> Void
    let copy: () -> Void
    let dismiss: () -> Void
    @Environment(\.palette) private var p
    @AccessibilityFocusState private var titleFocused: Bool

    static func title(for link: TerminalLink) -> String {
        link.opens ? "Open this link?" : "Copy this link?"
    }

    static func message(for link: TerminalLink) -> String {
        var message: String
        if link.opens {
            message = "Opens in your browser. Check the address: anything printed in a terminal can be a link."
        } else if let scheme = link.scheme {
            message = "Clack doesn't open \(scheme) links from the terminal. Copy it to use it elsewhere."
        } else {
            message = "This isn't a web address. Copy it to use it elsewhere."
        }
        if link.fromProgram {
            message += " The program chose where this link goes; the text it showed can say otherwise."
        }
        return message
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.l) {
            VStack(alignment: .leading, spacing: Space.s) {
                Text(Self.title(for: link))
                    .font(.headline)
                    .foregroundStyle(p.text.color)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityFocused($titleFocused)
                Text(Self.message(for: link))
                    .font(.subheadline)
                    .foregroundStyle(p.textSecondary.color)
                    .fixedSize(horizontal: false, vertical: true)
            }
            MonoBlock(caption: link.caption, lines: [link.target])
            AdaptiveStack(spacing: Space.s) {
                Button(action: dismiss) { Text("Cancel").lineLimit(1).minimumScaleFactor(0.8).frame(maxWidth: .infinity) }
                    .buttonStyle(KeycapButtonStyle(kind: .secondary))
                Button {
                    dismiss()
                    copy()
                } label: {
                    Label("Copy", systemImage: "doc.on.doc").labelStyle(CardButtonLabelStyle()).frame(maxWidth: .infinity)
                }
                .buttonStyle(KeycapButtonStyle(kind: link.opens ? .secondary : .primary))
                if link.opens {
                    Button {
                        dismiss()
                        open()
                    } label: {
                        Label("Open", systemImage: "safari").labelStyle(CardButtonLabelStyle()).frame(maxWidth: .infinity)
                    }
                    .buttonStyle(KeycapButtonStyle(kind: .primary))
                }
            }
        }
        .padding(Space.xl)
        .frame(maxWidth: 440)
        .background(RoundedRectangle(cornerRadius: Radius.panel, style: .continuous).fill(p.surface.color))
        .overlay(RoundedRectangle(cornerRadius: Radius.panel, style: .continuous).strokeBorder(p.stroke.color, lineWidth: 1))
        .padding(.horizontal, Space.gutter)
        .padding(.bottom, Space.gutter)
        .accessibilityAddTraits(.isModal)
        .accessibilityAction(.escape, dismiss)
        .onAppear { titleFocused = true }
    }
}

/// Icon and word on one line, close together (three keycaps share the card's width).
private struct CardButtonLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 5) {
            configuration.icon.imageScale(.small)
            configuration.title.lineLimit(1).minimumScaleFactor(0.8)
        }
    }
}

private struct LinkCardOverlay: ViewModifier {
    @Binding var link: TerminalLink?
    let copied: (TerminalLink) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content.overlay {
            ZStack(alignment: .bottom) {
                if let pending = link {
                    Color.black.opacity(0.55)
                        .ignoresSafeArea()
                        .onTapGesture { link = nil }
                        .accessibilityHidden(true)
                        .transition(.opacity)
                    ScrollView {
                        LinkCard(link: pending,
                                 open: { if let url = pending.url, pending.opens { UIApplication.shared.open(url) } },
                                 copy: {
                                     UIPasteboard.general.string = pending.target
                                     Haptics.key()
                                     copied(pending)
                                 },
                                 dismiss: { link = nil })
                            .frame(maxWidth: .infinity)
                    }
                    .defaultScrollAnchor(.bottom)
                    .scrollBounceBehavior(.basedOnSize)
                    .fixedSize(horizontal: false, vertical: true)
                    .id(pending.id)
                    .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(Motion.animation(reduceMotion: reduceMotion), value: link?.id)
        }
    }
}

extension View {
    /// The link card over this view while `link` is set; `copied` after Copy.
    func linkCard(_ link: Binding<TerminalLink?>, copied: @escaping (TerminalLink) -> Void) -> some View {
        modifier(LinkCardOverlay(link: link, copied: copied))
    }
}
