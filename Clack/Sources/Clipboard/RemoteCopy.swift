import Foundation
import SwiftTerm
import UIKit

// Remote copy: a program on the server putting text on this phone's clipboard with
// OSC 52 (tmux's set-clipboard, vim and neovim's osc52 copy, `printf '\e]52;c;...'`).
// Writes only, behind a setting (Ask by default); a request to READ the clipboard is
// always refused. SwiftTerm parses the sequence and would hand the decoded bytes to the
// view delegate's `clipboardCopy`; Clack reads the raw sequence instead, through the
// view's OSC observer (`observeOscEvents`, on a queue of its own), so it can turn down
// an oversized one before decoding it and accept base64 SwiftTerm's strict decoder
// drops (missing padding, the URL-safe alphabet). The delegate's `clipboardCopy` does
// nothing and its `clipboardRead` answers nil (SwiftTerm then sends no reply).
//
// Over mosh: mosh-server keeps the clipboard in its screen state (1.3 and later) and
// sends OSC 52 in the frame after it changes, so it reaches the terminal here like any
// other output; a frame that had to be rebuilt from an older state (ClackMosh's repair
// path) carries cells, not the clipboard, so a copy made in that frame can be missed.

/// What a program on the server may do with the clipboard.
enum RemoteCopyPolicy: String, CaseIterable, Identifiable {
    /// A toast offers it: "box copied 42 characters · Allow".
    case ask
    case always
    case never

    var id: String { rawValue }

    var title: String {
        switch self {
        case .ask: return "Ask"
        case .always: return "Always"
        case .never: return "Never"
        }
    }

    var detail: String {
        switch self {
        case .ask: return "A note at the top of the session offers each copy; tap Allow to put it on the clipboard."
        case .always: return "Copies go straight to the clipboard, with a brief note saying so."
        case .never: return "Copies from the server are ignored."
        }
    }
}

extension AppSettings {
    /// `RemoteCopyPolicy` raw value, default ask.
    static let remoteCopyKey = "remoteCopy"

    static func remoteCopy(in defaults: UserDefaults = .standard) -> RemoteCopyPolicy {
        defaults.string(forKey: remoteCopyKey).flatMap(RemoteCopyPolicy.init(rawValue:)) ?? .ask
    }
}

/// An OSC 52 sequence's payload (after "52;"): "<selection>;<base64>" or "<selection>;?".
enum OSC52 {
    enum Request: Equatable {
        /// Put this text on the clipboard.
        case write(String)
        /// Asked for the clipboard's contents: never answered.
        case read
        /// Over the size limit (bytes it would decode to, about).
        case tooLarge(bytes: Int)
        /// Nothing to copy (an empty payload, which xterm takes as "clear"; the phone's
        /// clipboard is not cleared for the server).
        case empty
        /// Not base64, or not UTF-8 text.
        case invalid
    }

    /// 100 KB of text.
    static let limit = 100_000

    static func parse(_ payload: [UInt8], limit: Int = limit) -> Request {
        guard let separator = payload.firstIndex(of: UInt8(ascii: ";")) else { return .invalid }
        let data = payload[(separator + 1)...]
        if data.count == 1, data.first == UInt8(ascii: "?") { return .read }
        // Base64 grows text by 4/3: anything longer than this can't fit the limit.
        let estimate = data.count / 4 * 3
        guard estimate <= limit + 3 else { return .tooLarge(bytes: estimate) }
        guard let decoded = decodeBase64(data) else { return .invalid }
        guard !decoded.isEmpty else { return .empty }
        guard decoded.count <= limit else { return .tooLarge(bytes: decoded.count) }
        guard let text = String(data: decoded, encoding: .utf8) else { return .invalid }
        return .write(text)
    }

    /// Base64, leniently: whitespace skipped, padding optional, and the URL-safe
    /// alphabet's - and _ taken as + and /.
    static func decodeBase64<C: Collection>(_ bytes: C) -> Data? where C.Element == UInt8 {
        var clean: [UInt8] = []
        clean.reserveCapacity(bytes.count)
        for byte in bytes {
            switch byte {
            case UInt8(ascii: " "), 0x09, 0x0a, 0x0d: continue
            case UInt8(ascii: "-"): clean.append(UInt8(ascii: "+"))
            case UInt8(ascii: "_"): clean.append(UInt8(ascii: "/"))
            default: clean.append(byte)
            }
        }
        while clean.last == UInt8(ascii: "=") { clean.removeLast() }
        if clean.count % 4 == 1 { return nil }
        while clean.count % 4 != 0 { clean.append(UInt8(ascii: "=")) }
        return Data(base64Encoded: Data(clean))
    }
}

/// Where remote copies are written (the system pasteboard; a stand-in in tests).
@MainActor
protocol ClipboardWriting: AnyObject {
    func write(_ text: String)
}

@MainActor
final class SystemClipboard: ClipboardWriting {
    static let shared = SystemClipboard()
    func write(_ text: String) { UIPasteboard.general.string = text }
}

/// The note at the top of a session about a remote copy.
struct RemoteCopyToast: Identifiable, Equatable {
    enum Kind: Equatable {
        /// Ask: waiting for Allow.
        case offer(text: String)
        /// It is on the clipboard.
        case copied
        /// Turned down: over the limit.
        case tooLarge
        /// The link card's Copy (the session's own note, not the server's).
        case copiedLink
    }

    let id = UUID()
    var kind: Kind
    /// Characters (offer, copied) or bytes (too large).
    var count: Int
    /// The session that sent it.
    var source: String

    var message: String {
        switch kind {
        case .offer: return "\(source) copied \(Self.characters(count))"
        case .copied: return "Copied \(Self.characters(count)) from \(source)"
        case .tooLarge: return "\(source) tried to copy \(Self.size(count)): too large"
        case .copiedLink: return "Link copied"
        }
    }

    /// How long it stays up without an answer.
    var lifetime: TimeInterval {
        switch kind {
        case .offer: return 10
        case .copied, .copiedLink: return 2.5
        case .tooLarge: return 4
        }
    }

    static func characters(_ count: Int) -> String {
        count == 1 ? "1 character" : "\(count.formatted()) characters"
    }

    static func size(_ bytes: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }
}

/// One session's remote copies: what the setting says to do with each, and the toast
/// (which also confirms the link card's Copy).
@MainActor
final class RemoteCopyController: ObservableObject {
    @Published private(set) var toast: RemoteCopyToast?
    /// Read requests refused (tests; nothing is shown for them).
    private(set) var refusedReads = 0

    private let clipboard: ClipboardWriting
    private let policy: () -> RemoteCopyPolicy
    private let title: () -> String

    init(clipboard: ClipboardWriting? = nil, policy: @escaping () -> RemoteCopyPolicy = { AppSettings.remoteCopy() },
         title: @escaping () -> String) {
        self.clipboard = clipboard ?? SystemClipboard.shared
        self.policy = policy
        self.title = title
    }

    /// An OSC 52 request from the session's terminal.
    func received(_ request: OSC52.Request) {
        switch request {
        case .read:
            refusedReads += 1
        case .empty, .invalid:
            break
        case .tooLarge(let bytes):
            guard policy() != .never else { return }
            toast = RemoteCopyToast(kind: .tooLarge, count: bytes, source: title())
        case .write(let text):
            switch policy() {
            case .never:
                break
            case .always:
                clipboard.write(text)
                toast = RemoteCopyToast(kind: .copied, count: text.count, source: title())
            case .ask:
                // The newest offer replaces one still waiting.
                toast = RemoteCopyToast(kind: .offer(text: text), count: text.count, source: title())
            }
        }
    }

    /// The link card copied an address.
    func linkCopied() {
        toast = RemoteCopyToast(kind: .copiedLink, count: 0, source: title())
    }

    /// Allow on an offer.
    func allow() {
        guard let toast, case .offer(let text) = toast.kind else { return }
        clipboard.write(text)
        self.toast = RemoteCopyToast(kind: .copied, count: toast.count, source: toast.source)
    }

    /// The X, or its time ran out (only that toast: a newer one stays).
    func dismiss(_ id: UUID? = nil) {
        guard let toast, id == nil || toast.id == id else { return }
        self.toast = nil
    }
}
