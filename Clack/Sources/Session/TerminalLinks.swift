import Foundation
import SwiftTerm

/// A link tapped in the terminal, waiting on the link card: where it goes, and whether
/// Clack opens it or only copies it. Terminal output is untrusted, so nothing opens
/// without the card showing the whole address first.
struct TerminalLink: Identifiable, Equatable {
    let id = UUID()
    /// The whole address: as printed, or (OSC 8) the target the program chose.
    let target: String
    /// http and https with a host: Open and Copy. Anything else: Copy only.
    let url: URL?
    let opens: Bool
    /// An OSC 8 hyperlink: the program chose the target, and the text it showed can
    /// say something else.
    let fromProgram: Bool

    static let openedSchemes: Set<String> = ["http", "https"]

    init?(target: String, fromProgram: Bool) {
        let trimmed = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        self.target = trimmed
        self.fromProgram = fromProgram
        let url = URL(string: trimmed)
        self.url = url
        if let url, let scheme = url.scheme?.lowercased(), Self.openedSchemes.contains(scheme),
           !(url.host?.isEmpty ?? true) {
            opens = true
        } else {
            opens = false
        }
    }

    /// "https", "ssh", "mailto"; nil for a target without one (a path).
    var scheme: String? {
        guard let scheme = url?.scheme, !scheme.isEmpty else { return nil }
        return scheme.lowercased()
    }

    /// What the card's address plate is captioned with: the host, else the scheme.
    var caption: String {
        if opens, let host = url?.host { return host }
        if let scheme { return scheme + " link" }
        return "Link"
    }

    static func == (a: TerminalLink, b: TerminalLink) -> Bool {
        a.target == b.target && a.fromProgram == b.fromProgram
    }
}

/// Finds addresses in printed text: `scheme://…` for any scheme, and `mailto:`. A bare
/// domain ("example.com") is not a link: only what has a scheme printed.
enum LinkScanner {
    private static let pattern = try! NSRegularExpression(
        pattern: #"(?:\b[A-Za-z][A-Za-z0-9+.\-]{0,31}://|\bmailto:)[^\s<>"'`]+"#)

    /// Characters that end a sentence more often than an address.
    private static let trailing: Set<Character> = [".", ",", ":", ";", "!", "?", "'", "\"", "*"]
    private static let closers: [Character: Character] = [")": "(", "]": "[", "}": "{"]

    /// Each address in `text` with its UTF-16 range.
    static func links(in text: NSString) -> [(range: NSRange, target: String)] {
        pattern.matches(in: text as String, range: NSRange(location: 0, length: text.length)).compactMap { match in
            var target = text.substring(with: match.range)
            target = trimmed(target)
            // "https://" alone, or a scheme with nothing after it.
            guard let separator = target.range(of: ":") else { return nil }
            let rest = target[separator.upperBound...].trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard !rest.isEmpty else { return nil }
            return (NSRange(location: match.range.location, length: (target as NSString).length), target)
        }
    }

    /// Drops what follows an address in prose: a full stop, a comma, a closing bracket
    /// with no opening one inside the address ("(see https://example.com/a)").
    static func trimmed(_ target: String) -> String {
        var target = target
        while let last = target.last {
            if trailing.contains(last) {
                target.removeLast()
            } else if let opener = closers[last] {
                let opens = target.filter { $0 == opener }.count
                let closes = target.filter { $0 == last }.count
                guard closes > opens else { break }
                target.removeLast()
            } else {
                break
            }
        }
        return target
    }

    /// The address over `column` of `row`, looking along the whole line the row is part
    /// of (rows joined across soft wraps), so an address that wrapped is found whole.
    static func link(in line: FindLine, row: Int, column: Int) -> String? {
        guard let unit = line.unit(atRow: row, column: column) else { return nil }
        return links(in: line.text).first { NSLocationInRange(unit, $0.range) }?.target
    }
}

extension FindLine {
    /// The index in `text` of the cell at (row, column), or nil past the line's end.
    func unit(atRow row: Int, column: Int) -> Int? {
        var offset = 0
        for (index, rowText) in rows.enumerated() {
            let count = counts[index]
            if rowText.row == row {
                for unit in 0..<count {
                    let start = Int(rowText.columns[unit])
                    if column >= start, column < start + Int(rowText.widths[unit]) { return offset + unit }
                }
                return nil
            }
            offset += count
        }
        return nil
    }

    /// The line `row` is part of, from rows copied around it (`rows` in order; a line
    /// longer than what was copied is cut at the edges of the copy).
    static func containing(row: Int, in rows: [FindRowText]) -> FindLine? {
        guard let index = rows.firstIndex(where: { $0.row == row }) else { return nil }
        var start = index
        while start > 0, rows[start].isWrapped, rows[start - 1].row == rows[start].row - 1 { start -= 1 }
        var end = index
        while end + 1 < rows.count, rows[end + 1].isWrapped, rows[end + 1].row == rows[end].row + 1 { end += 1 }
        return FindLine(rows: Array(rows[start...end]))
    }
}
