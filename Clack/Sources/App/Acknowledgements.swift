import Foundation
import SwiftUI

/// What Clack ships that it didn't write, with each licence's full text (bundled under
/// Clack/Resources/Licenses and Fonts). NOTICE at the repo root says the same for the
/// source tree; the tests check that every bundled text is there and that every package
/// in ClackCore/Package.resolved is either listed here or known not to be in the app.
struct Acknowledgement: Identifiable, Equatable {
    enum Licence: String, Equatable {
        case mit = "MIT"
        case apache2 = "Apache 2.0"
        case apache2RuntimeException = "Apache 2.0 with Runtime Library Exception"
        case ofl = "SIL Open Font License 1.1"
        case cc0 = "CC0 1.0"
    }

    /// The package identity in Package.resolved (nil: not a Swift package).
    let package: String?
    let name: String
    /// What it does in Clack, in a few words.
    let role: String
    let copyright: String
    let licence: Licence
    /// Bundled licence text, "name.ext" (nil for CC0: nothing to reproduce).
    let licenceFile: String?
    /// Bundled NOTICE text the Apache licence asks to pass on, if the project has one.
    let noticeFile: String?
    let url: String

    var id: String { name }

    /// The text shown for this entry: notice (if any) first, then the licence.
    func text(in bundle: Bundle = .main) -> String? {
        let parts = [noticeFile, licenceFile].compactMap { $0 }.compactMap { Self.read($0, in: bundle) }
        return parts.isEmpty ? nil : parts.joined(separator: "\n\n" + String(repeating: "-", count: 40) + "\n\n")
    }

    static func read(_ file: String, in bundle: Bundle = .main) -> String? {
        let url = URL(fileURLWithPath: file)
        guard let resource = bundle.url(forResource: url.deletingPathExtension().lastPathComponent,
                                        withExtension: url.pathExtension) else { return nil }
        return try? String(contentsOf: resource, encoding: .utf8)
    }
}

enum Acknowledgements {
    /// Open-source code linked into the app, and the bundled font.
    static let thirdParty: [Acknowledgement] = [
        Acknowledgement(package: "swiftterm", name: "SwiftTerm", role: "Terminal emulation",
                        copyright: "© 2019-2026 Miguel de Icaza; © 2017-2019 The xterm.js authors; © 2014-2016 SourceLair Private Company; © 2012-2013 Christopher Jeffrey; © 2016 Ryan L McIntyre",
                        licence: .mit, licenceFile: "SwiftTerm-MIT.txt", noticeFile: nil,
                        url: "https://github.com/migueldeicaza/SwiftTerm"),
        Acknowledgement(package: nil, name: "libghostty-vt", role: "Rex terminal snapshot restoration",
                        copyright: "© 2024 Mitchell Hashimoto, Ghostty contributors",
                        licence: .mit, licenceFile: "Ghostty-MIT.txt", noticeFile: nil,
                        url: "https://github.com/ghostty-org/ghostty"),
        // Vendored in ClackCore/Vendor/swift-nio-ssh (0.15.1 with Clack's changes, listed in
        // its PATCHES.md), so it is not a pin in Package.resolved.
        Acknowledgement(package: nil, name: "SwiftNIO SSH", role: "The SSH protocol (0.15.1, modified by Clack)",
                        copyright: "© Apple Inc. and the SwiftNIO project authors",
                        licence: .apache2, licenceFile: "Apache-2.0.txt", noticeFile: nil,
                        url: "https://github.com/apple/swift-nio-ssh"),
        Acknowledgement(package: "swift-nio", name: "SwiftNIO", role: "Networking under SSH",
                        copyright: "© Apple Inc. and the SwiftNIO project authors",
                        licence: .apache2, licenceFile: "Apache-2.0.txt", noticeFile: "SwiftNIO-NOTICE.txt",
                        url: "https://github.com/apple/swift-nio"),
        Acknowledgement(package: "swift-crypto", name: "Swift Crypto", role: "Cryptography API (Apple CryptoKit on iOS) and RSA",
                        copyright: "© Apple Inc. and the SwiftCrypto project authors",
                        licence: .apache2, licenceFile: "Apache-2.0.txt", noticeFile: "SwiftCrypto-NOTICE.txt",
                        url: "https://github.com/apple/swift-crypto"),
        Acknowledgement(package: nil, name: "BoringSSL", role: "Bundled inside Swift Crypto",
                        copyright: "© The BoringSSL Authors; © The OpenSSL Project Authors; and other contributors named in its sources",
                        licence: .apache2, licenceFile: "Apache-2.0.txt", noticeFile: nil,
                        url: "https://boringssl.googlesource.com/boringssl"),
        Acknowledgement(package: "swift-asn1", name: "Swift ASN.1", role: "Reading RSA key files",
                        copyright: "© Apple Inc. and the SwiftASN1 project authors",
                        licence: .apache2, licenceFile: "Apache-2.0.txt", noticeFile: "SwiftASN1-NOTICE.txt",
                        url: "https://github.com/apple/swift-asn1"),
        Acknowledgement(package: "swift-atomics", name: "Swift Atomics", role: "Used by SwiftNIO",
                        copyright: "© Apple Inc. and the Swift project authors",
                        licence: .apache2RuntimeException, licenceFile: "Apache-2.0-Swift-Runtime-Exception.txt", noticeFile: nil,
                        url: "https://github.com/apple/swift-atomics"),
        Acknowledgement(package: "swift-collections", name: "Swift Collections", role: "Used by SwiftNIO",
                        copyright: "© Apple Inc. and the Swift project authors",
                        licence: .apache2RuntimeException, licenceFile: "Apache-2.0-Swift-Runtime-Exception.txt", noticeFile: nil,
                        url: "https://github.com/apple/swift-collections"),
        Acknowledgement(package: nil, name: "JetBrains Mono", role: "The terminal font",
                        copyright: "© 2020 The JetBrains Mono Project Authors",
                        licence: .ofl, licenceFile: "JetBrainsMono-OFL.txt", noticeFile: nil,
                        url: "https://github.com/JetBrains/JetBrainsMono"),
    ]

    /// Clack's own assets, given away.
    static let own: [Acknowledgement] = [
        Acknowledgement(package: nil, name: "Key click and app icon", role: "Made for Clack",
                        copyright: "Public domain dedication",
                        licence: .cc0, licenceFile: nil, noticeFile: nil,
                        url: "https://creativecommons.org/publicdomain/zero/1.0/"),
    ]

    /// Packages in ClackCore/Package.resolved that are not in the app binary, and why.
    /// (Checked against the linked products of a build; revisit when a dependency changes.)
    static let notInApp: [String: String] = [
        "swift-argument-parser": "SwiftTerm's command-line tools only",
        "swift-png": "SwiftTerm on Linux, Windows and WASI only",
        "h": "swift-png's dependency",
        "swift-system": "SwiftNIO's file system module, which Clack doesn't link",
    ]
}

// MARK: - Views

/// Settings > Acknowledgements: each component, its licence, and the full text.
struct AcknowledgementsView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.palette) private var p
    @State private var shown: Acknowledgement?

    var body: some View {
        PanelScaffold(title: "Acknowledgements", close: { dismiss() }) {
            Color.clear.frame(width: 44, height: 44)
        } content: {
            PanelSection("Open source") {
                VStack(spacing: 0) {
                    ForEach(Array(Acknowledgements.thirdParty.enumerated()), id: \.element.id) { index, item in
                        if index > 0 { CardDivider() }
                        row(item)
                    }
                }
                .cardBackground()
                SectionNote("Thank you to everyone who made these. Tap one for its licence.")
            }
            PanelSection("Made for Clack") {
                VStack(spacing: 0) {
                    ForEach(Acknowledgements.own) { item in row(item) }
                }
                .cardBackground()
            }
        }
        .sheet(item: $shown) { item in
            LicenceTextView(item: item)
                .environment(\.palette, p)
                .presentationBackground(p.canvas.color)
        }
    }

    private func row(_ item: Acknowledgement) -> some View {
        let opens = item.licenceFile != nil
        return Button { if opens { shown = item } } label: {
            HStack(alignment: .center, spacing: Space.m) {
                VStack(alignment: .leading, spacing: Space.xxs) {
                    Text(item.name).font(.body.weight(.medium)).foregroundStyle(p.text.color)
                    Text(item.role).font(.footnote).foregroundStyle(p.textSecondary.color)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(item.licence.rawValue)
                        .font(Typeface.mono(12, .medium, relativeTo: .caption))
                        .foregroundStyle(p.textTertiary.color)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                if opens {
                    Image(systemName: "chevron.right")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(p.textTertiary.color)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, Space.l)
            .padding(.vertical, Space.m)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressDimStyle())
        .disabled(!opens)
        .accessibilityElement(children: .combine)
        .accessibilityHint(opens ? "Shows the licence" : "")
    }
}

/// One component's copyright, link and licence text.
struct LicenceTextView: View {
    let item: Acknowledgement
    @Environment(\.dismiss) private var dismiss
    @Environment(\.palette) private var p

    var body: some View {
        PanelScaffold(title: item.name, close: { dismiss() }) {
            Color.clear.frame(width: 44, height: 44)
        } content: {
            PanelSection(item.licence.rawValue) {
                MonoBlock(lines: [item.copyright, item.url])
            }
            if let text = item.text() {
                Text(verbatim: text)
                    .font(Typeface.mono(12, relativeTo: .footnote))
                    .foregroundStyle(p.textSecondary.color)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(Space.l)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .cardBackground()
            }
        }
    }
}
