#if DEBUG
import Foundation

/// Snippets' launch arguments (debug builds only; see `LaunchOptions` for the rest):
///
///     -debugSampleSnippets YES    add example snippets if there are none (also done
///                                 by -debugSampleHosts YES and -demo YES); NO: none at
///                                 all, deleting any saved (the empty states)
///     -debugSeedSnippet <name>=<body>
///                                 save (or replace) a snippet by that name ("\n" = new
///                                 line), e.g. for -debugSnippetSend against a real server
///     -debugSnippets YES          open the snippets list (Hosts > More > Snippets)
///     -debugSnippetEditor YES|<name>
///                                 from the list, open the editor: a new snippet, or
///                                 the one with that name
///     -debugSnippetBody <text>    editor: put this in the body ("\n" = new line;
///                                 "oversize" = 5000 characters, past the cap)
///     -debugSnippetSave YES       editor: press Save (shows its problems)
///     -debugSnippetDelete <name>  list: ask to delete that snippet
///     -debugSnippetReorder YES    list: in reorder mode
///     -debugSnippetPicker YES|new|manage
///                                 session: open the snippets panel once running (and
///                                 from it the new snippet editor, or the list)
///     -debugSnippetSearch <text>  session: open the panel with this search
///     -debugSnippetSend <name>    session: send that snippet once running (as a tap)
///     -debugSnippetInsert <name>  session: type that snippet without Return
extension LaunchOptions {
    private static var store: UserDefaults { .standard }

    static var noSnippets: Bool {
        store.object(forKey: "debugSampleSnippets") != nil && !store.bool(forKey: "debugSampleSnippets")
    }
    static var sampleSnippets: Bool {
        // NO turns it off for the other two (the panel's empty state).
        store.object(forKey: "debugSampleSnippets") != nil ? store.bool(forKey: "debugSampleSnippets") : sampleHosts || demo
    }
    static var seedSnippet: (name: String, body: String)? {
        guard let spec = store.string(forKey: "debugSeedSnippet"), let eq = spec.firstIndex(of: "=") else { return nil }
        return (String(spec[..<eq]), String(spec[spec.index(after: eq)...]).replacingOccurrences(of: "\\n", with: "\n"))
    }
    static var snippetsList: Bool { store.bool(forKey: "debugSnippets") }
    static var snippetEditor: String? { store.string(forKey: "debugSnippetEditor") }
    static var snippetBody: String? {
        guard let text = store.string(forKey: "debugSnippetBody") else { return nil }
        if text == "oversize" { return String(repeating: "echo 0123456789abcdef; ", count: 218) }
        return text.replacingOccurrences(of: "\\n", with: "\n")
    }
    static var snippetEditorSave: Bool { store.bool(forKey: "debugSnippetSave") }
    static var snippetDelete: String? { store.string(forKey: "debugSnippetDelete") }
    static var snippetReorder: Bool { store.bool(forKey: "debugSnippetReorder") }
    static var snippetPicker: Bool { store.string(forKey: "debugSnippetPicker") != nil }
    static var snippetPickerThen: String? { store.string(forKey: "debugSnippetPicker") }
    static var snippetSearch: String? { store.string(forKey: "debugSnippetSearch") }
    static var snippetSend: String? { store.string(forKey: "debugSnippetSend") }
    static var snippetInsert: String? { store.string(forKey: "debugSnippetInsert") }

    /// Something asks for the snippets list at launch.
    static var opensSnippets: Bool {
        snippetsList || snippetEditor != nil || snippetDelete != nil || snippetReorder
    }
}

extension DebugSeeding {
    /// Example snippets for screenshots, if there are none. A real install starts empty.
    static func seedSnippets(into store: SnippetStore) {
        if LaunchOptions.noSnippets {
            for snippet in store.snippets { try? store.delete(id: snippet.id) }
            return
        }
        if let seed = LaunchOptions.seedSnippet {
            var snippet = store.snippet(named: seed.name) ?? Snippet(name: seed.name, body: "")
            snippet.body = seed.body
            try? store.save(snippet)
        }
        guard LaunchOptions.sampleSnippets, store.snippets.isEmpty else { return }
        let samples = [
            Snippet(name: "attach tmux", body: "tmux attach || tmux new"),
            Snippet(name: "disk space", body: "df -h"),
            Snippet(name: "", body: "git status"),
            Snippet(name: "follow the log", body: "journalctl -f -n 50"),
            Snippet(name: "update packages", body: "sudo apt update\nsudo apt upgrade -y"),
            Snippet(name: "find in files", body: "grep -rn --include='*.swift' ", pressReturn: false),
        ]
        for snippet in samples { try? store.save(snippet) }
    }
}
#endif
