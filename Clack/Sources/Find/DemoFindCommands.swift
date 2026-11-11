import Foundation

/// The demo session's commands for find, links and remote copy (screenshots and tries
/// without a server): `scrollback`, `links`, `osc52`.
enum DemoFindCommands {
    static let help = [
        "  scrollback [n]  print n numbered build lines (default 2000) to search",
        "  links   print links: web, wrapped, in brackets, ssh/mailto/file, OSC 8",
        "  osc52   copy to the clipboard as a server would (osc52 <text>|big|read)",
    ]

    /// The output for `command`, or nil if it isn't one of these.
    static func run(_ command: String, cols: Int) -> String? {
        let words = command.split(separator: " ", maxSplits: 1).map(String.init)
        switch words.first {
        case "scrollback":
            let count = words.count > 1 ? Int(words[1].trimmingCharacters(in: .whitespaces)) : 2000
            guard let count, count > 0, count <= 50_000 else { return "usage: scrollback [1-50000]\r\n" }
            return scrollback(count)
        case "links":
            return links(cols: cols)
        case "osc52":
            return osc52(words.count > 1 ? words[1] : nil)
        default:
            return nil
        }
    }

    /// Numbered build output with something to find: warnings every 7th line, an error
    /// every 50th, a wide-character and an emoji line now and then.
    static func scrollback(_ count: Int) -> String {
        var out = ""
        out.reserveCapacity(count * 60)
        for n in 1...count {
            let number = String(n).leftPadded(to: 5)
            let line: String
            if n % 50 == 0 {
                line = "\u{1b}[31merror\u{1b}[0m: module-\(n).c:\(n % 97 + 1): undefined reference to `connect_timeout'"
            } else if n % 7 == 0 {
                line = "\u{1b}[33mwarning\u{1b}[0m: unused variable 'retry_\(n % 13)' in module-\(n).c"
            } else if n % 37 == 0 {
                line = "note: 日本語のログ \(n) — résumé café ✓ 🦆"
            } else {
                line = "compiled module-\(n).o (\(n % 9 + 1).\(n % 10)s)"
            }
            out += "\u{1b}[2m" + number + "\u{1b}[0m  " + line + "\r\n"
        }
        return out + "\u{1b}[32mbuild finished\u{1b}[0m: \(count / 7) warnings, \(count / 50) errors\r\n"
    }

    static func links(cols: Int) -> String {
        let long = "https://example.com/very/long/path/that/wraps/across/the/edge/of/the/terminal?query=" +
            String(repeating: "x", count: max(10, cols / 2)) + "&end=1"
        let osc8 = "\u{1b}]8;;https://login.example.net/account/verify\u{1b}\\https://bank.example.com\u{1b}]8;;\u{1b}\\"
        return [
            "Docs: https://github.com/migueldeicaza/SwiftTerm.",
            "(see https://en.wikipedia.org/wiki/Mosh_(software)) for mosh",
            "Long: " + long,
            "ssh://deploy@build.example.net:2222  mailto:ops@example.com",
            "file:///var/log/system.log",
            "OSC 8 link, its text says one thing: " + osc8,
        ].joined(separator: "\r\n") + "\r\n"
    }

    /// OSC 52 as a server program sends it: `osc52 hello`, `osc52 big` (150 KB, over the
    /// limit), `osc52 read` (asks for the clipboard; refused).
    static func osc52(_ argument: String?) -> String {
        let argument = argument?.trimmingCharacters(in: .whitespaces)
        switch argument {
        case "read":
            return "\u{1b}]52;c;?\u{07}" + "\u{1b}[2;36m(asked to read the clipboard)\u{1b}[0m\r\n"
        case "big":
            let text = String(repeating: "0123456789abcdef", count: 150_000 / 16)
            return "\u{1b}]52;c;" + Data(text.utf8).base64EncodedString() + "\u{07}"
                + "\u{1b}[2;36m(sent 150 KB)\u{1b}[0m\r\n"
        default:
            let text = (argument?.isEmpty ?? true) ? "git switch -c fix/scrollback-search" : argument!
            return "\u{1b}]52;c;" + Data(text.utf8).base64EncodedString() + "\u{07}"
                + "\u{1b}[2;36m(copied \(text.count) characters)\u{1b}[0m\r\n"
        }
    }
}

private extension String {
    func leftPadded(to width: Int) -> String {
        count >= width ? self : String(repeating: " ", count: width - count) + self
    }
}
