import Foundation

/// A saved piece of text (usually a command) to send into a session with a tap.
///
/// Global and user-ordered in this version. Not secret storage: snippets sync through
/// iCloud key-value storage with the hosts, in the clear as far as Clack is concerned.
///
/// Room to grow: a later version may scope a snippet to some hosts. Records written by
/// this version decode in a later one (missing fields take defaults), and a later
/// record's extra fields are ignored here; a format this build can't handle is marked
/// with a newer `v` in its sync record and left alone (see SyncModel.swift).
struct Snippet: Codable, Equatable, Hashable, Identifiable, Sendable {
    var id: UUID
    var name: String
    /// What is sent, as typed. May be several lines.
    var body: String
    /// Press Return after sending the body.
    var pressReturn: Bool

    init(id: UUID = UUID(), name: String, body: String, pressReturn: Bool = true) {
        self.id = id
        self.name = name
        self.body = body
        self.pressReturn = pressReturn
    }

    private enum CodingKeys: String, CodingKey { case id, name, body, pressReturn }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        body = try c.decodeIfPresent(String.self, forKey: .body) ?? ""
        pressReturn = try c.decodeIfPresent(Bool.self, forKey: .pressReturn) ?? true
    }

    /// The name, or the body's first line when the name is empty.
    var title: String {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? (SnippetText.lines(body).first ?? "") : trimmed
    }

    /// The body on one line, its line breaks shown as ↵: the dimmed preview in lists.
    var preview: String { SnippetText.lines(body).joined(separator: "  ↵ ") }

    var lineCount: Int { SnippetText.lines(body).count }
}

/// Size limits. A snippet is a command or a few lines, not a file: the body cap keeps
/// one snippet's iCloud record far below the per-record limit and many snippets from
/// crowding out the hosts (which also have their own share, see `CloudLimits`).
enum SnippetLimits {
    /// Body, in UTF-8 bytes.
    static let maxBodyBytes = 4096
    /// Name, in characters.
    static let maxNameLength = 80

    /// "812 B", "3.9 KB".
    static func describe(bytes: Int) -> String {
        bytes < 1000 ? "\(bytes) B" : String(format: "%.1f KB", Double(bytes) / 1024)
    }
}

/// What's wrong with a snippet being edited, field by field (nil = fine).
enum SnippetValidation {
    static func bodyProblem(_ body: String) -> String? {
        let bytes = body.utf8.count
        if body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "Type what the snippet sends."
        }
        if bytes > SnippetLimits.maxBodyBytes {
            return "Too long to sync: \(SnippetLimits.describe(bytes: bytes)) of the 4 KB a snippet can hold. Keep long scripts on the server and make the snippet run them."
        }
        return nil
    }

    static func nameProblem(_ name: String) -> String? {
        name.trimmingCharacters(in: .whitespaces).count > SnippetLimits.maxNameLength
            ? "Keep the name under \(SnippetLimits.maxNameLength) characters."
            : nil
    }
}

/// Splitting a body into lines the way a shell sees a paste.
enum SnippetText {
    /// Lines of `text`; CR LF, CR and LF all break lines, and line breaks at the very
    /// end don't start empty lines. Empty text is no lines.
    static func lines(_ text: String) -> [String] {
        var normalized = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        while normalized.hasSuffix("\n") { normalized.removeLast() }
        guard !normalized.isEmpty else { return [] }
        return normalized.components(separatedBy: "\n")
    }
}

/// The bytes a snippet sends, exactly as the accessory row and keyboard would.
///
/// - One line: typed as is, then Return (CR) when asked for.
/// - Several lines: sent the way a terminal sends a paste: the lines joined with CR.
///   When the program turned on bracketed paste, the lines go between the paste
///   markers (ESC [200~ … ESC [201~), so a shell holds them as one edit; the final
///   Return, if any, goes after the closing marker so it runs the whole paste.
///   A closing marker inside the body is dropped so it can't end the paste early.
/// - Line breaks at the end of the body are not sent: the Return switch decides.
enum SnippetInput {
    static let pasteStart: [UInt8] = Array("\u{1b}[200~".utf8)
    static let pasteEnd: [UInt8] = Array("\u{1b}[201~".utf8)
    static let carriageReturn: UInt8 = 0x0d

    static func bytes(body: String, pressReturn: Bool, bracketedPaste: Bool) -> [UInt8] {
        let lines = SnippetText.lines(body)
        var out: [UInt8] = []
        if lines.count > 1 {
            var text = lines.joined(separator: "\r")
            if bracketedPaste {
                text = text.replacingOccurrences(of: "\u{1b}[201~", with: "")
                out += pasteStart
                out += Array(text.utf8)
                out += pasteEnd
            } else {
                out += Array(text.utf8)
            }
        } else if let line = lines.first {
            out += Array(line.utf8)
        }
        if pressReturn { out.append(carriageReturn) }
        return out
    }

    static func bytes(for snippet: Snippet, insertOnly: Bool, bracketedPaste: Bool) -> [UInt8] {
        bytes(body: snippet.body, pressReturn: snippet.pressReturn && !insertOnly, bracketedPaste: bracketedPaste)
    }
}

/// The in-session picker's search.
enum SnippetFilter {
    /// The picker shows a search field once there are more snippets than this.
    static let searchThreshold = 6

    /// Snippets matching `query` (case and accent insensitive, every word somewhere in
    /// the name or body), name matches first, each group in list order. An empty query
    /// is the whole list.
    static func filter(_ snippets: [Snippet], query: String) -> [Snippet] {
        let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return snippets }
        func contains(_ text: String, _ word: String) -> Bool {
            text.range(of: word, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        }
        var byName: [Snippet] = []
        var byBody: [Snippet] = []
        for snippet in snippets {
            let all = words.allSatisfy { contains(snippet.title, $0) || contains(snippet.body, $0) }
            guard all else { continue }
            if words.allSatisfy({ contains(snippet.title, $0) }) { byName.append(snippet) } else { byBody.append(snippet) }
        }
        return byName + byBody
    }
}
