import Foundation
import SpliceTransport
import SwiftTerm
import XCTest
@testable import SpliceMosh

/// Does feeding mosh's host diffs straight into SwiftTerm leave SwiftTerm's screen equal to
/// what SwiftTerm shows when it is fed the program's own output?
///
/// Ground truth, independent of mosh: inside the mosh session each scenario runs under
/// `script -f`, which records the exact bytes the program wrote to its terminal. The
/// recording is fetched over plain SSH and replayed into a second headless SwiftTerm (with
/// resizes replayed at the same byte offsets). Deterministic scenarios are additionally run
/// over a plain SSH PTY into a third SwiftTerm.
///
/// Every difference is printed with the scenario's escape sequences. Scenarios assert that
/// the only differences are the documented `knownMismatches` (see the report).
final class ScreenFidelityTests: XCTestCase {
    enum Step {
        /// Wait for `marker` on the mosh screen, let output settle, then compare.
        case compare(marker: String, label: String)
        case send(String)
        case resize(cols: Int, rows: Int)
        case remote(String)
    }

    struct Outcome {
        var label: String
        var mismatches: [Mismatch]
        var mosh: ScreenSnapshot
    }

    private var tag: String = ""

    override func setUp() {
        tag = "splice-fid-" + UUID().uuidString.prefix(8).lowercased()
    }

    /// Runs one scenario. `script` is a POSIX sh script; `files` are extra /tmp files.
    private func run(
        _ script: String, steps: [Step], size: TerminalSize = TerminalSize(cols: 80, rows: 24),
        files: [String: String] = [:], alsoOverSSH: Bool = false
    ) async throws -> [Outcome] {
        let server = try MoshTestServer.fromEnvironment()
        do {
            let outcomes = try await runScenario(server, script, steps: steps, size: size, files: files, alsoOverSSH: alsoOverSSH)
            try await cleanup(server)
            return outcomes
        } catch {
            try? await cleanup(server)
            throw error
        }
    }

    private func cleanup(_ server: MoshTestServer) async throws {
        _ = try await server.run("rm -f /tmp/\(tag).sh /tmp/\(tag).rec /tmp/\(tag)-*; tmux -L \(tag) kill-server 2>/dev/null; true")
    }

    private func runScenario(
        _ server: MoshTestServer, _ script: String, steps: [Step], size: TerminalSize,
        files: [String: String], alsoOverSSH: Bool
    ) async throws -> [Outcome] {
        let scriptPath = "/tmp/\(tag).sh"
        let recordingPath = "/tmp/\(tag).rec"
        try await server.upload(script, to: scriptPath)
        for (name, contents) in files { try await server.upload(contents, to: "/tmp/\(tag)-\(name)") }

        let command = "export LC_ALL=C.UTF-8 TAG=\(tag); exec script -qfe -c 'sh \(scriptPath)' \(recordingPath)"
        let transport = try await server.connectMosh(command: command, size: size, options: MoshTestServer.options(networkTimeout: 120))
        let screen = HeadlessScreen.attach(transport.events, cols: size.cols, rows: size.rows)
        var resizes: [(offset: Int, cols: Int, rows: Int)] = []
        var outcomes: [Outcome] = []
        var firstMoshSnapshot: ScreenSnapshot?

        for step in steps {
            switch step {
            case .send(let keys):
                try await transport.send(Data(keys.utf8))
            case .remote(let command):
                _ = try await server.run(command)
            case .resize(let cols, let rows):
                let recorded = try await recording(server, recordingPath)
                resizes.append((recorded.count, cols, rows))
                await screen.resize(cols: cols, rows: rows)
                try await transport.resize(TerminalSize(cols: cols, rows: rows))
            case .compare(let marker, let label):
                try await screen.waitForScreen(containing: marker, timeout: 30)
                try await screen.settle()
                let mosh = await screen.snapshot()
                if firstMoshSnapshot == nil { firstMoshSnapshot = mosh }
                let recorded = try await recording(server, recordingPath)
                let truth = Self.replay(recorded, initial: size, resizes: resizes)
                report(label, mosh.differences(from: truth), mosh: mosh, truth: truth, into: &outcomes)
            }
        }
        let stats = await transport.sessionStats
        print("[\(name)] diffs applied \(stats.diffsApplied), skipped (old state) \(stats.diffsSkippedOldState), rejected \(stats.rejectedDatagrams)")
        await transport.close()

        if alsoOverSSH, let mosh = firstMoshSnapshot,
           case .compare(let marker, let label)? = steps.first(where: { if case .compare = $0 { return true } else { return false } }) {
            // Second, fully independent truth: the same script over a plain SSH PTY.
            let ssh = try await server.connectSSH(command: "export LC_ALL=C.UTF-8 TAG=\(tag); sh \(scriptPath)", size: size)
            let sshScreen = HeadlessScreen.attach(ssh.events, cols: size.cols, rows: size.rows)
            try await sshScreen.waitForScreen(containing: marker, timeout: 30)
            try await sshScreen.settle()
            let truth = await sshScreen.snapshot()
            await ssh.close()
            report(label + " (vs plain SSH)", mosh.differences(from: truth), mosh: mosh, truth: truth, into: &outcomes)
        }
        return outcomes
    }

    private func report(_ label: String, _ mismatches: [Mismatch], mosh: ScreenSnapshot, truth: ScreenSnapshot, into outcomes: inout [Outcome]) {
        outcomes.append(Outcome(label: label, mismatches: mismatches, mosh: mosh))
        guard !mismatches.isEmpty else {
            print("[\(name)] \(label): identical")
            return
        }
        print("=== \(name) / \(label): \(mismatches.count) mismatches ===")
        print("--- mosh screen ---\n\(mosh.text)\n--- truth screen ---\n\(truth.text)")
        mismatches.prefix(60).forEach { print("  \($0)") }
    }

    private func recording(_ server: MoshTestServer, _ path: String) async throws -> Data {
        var data = try await server.fetch(path)
        // util-linux script writes a "Script started on ..." header line first.
        if data.starts(with: Data("Script started".utf8)), let newline = data.firstIndex(of: 0x0A) {
            data = data[(newline + 1)...]
        }
        return Data(data)
    }

    static func replay(_ bytes: Data, initial: TerminalSize, resizes: [(offset: Int, cols: Int, rows: Int)]) -> ScreenSnapshot {
        let delegate = NullTerminalDelegate()
        let terminal = Terminal(delegate: delegate, options: TerminalOptions(cols: initial.cols, rows: initial.rows, scrollback: 500))
        let all = [UInt8](bytes)
        var position = 0
        for resize in resizes {
            let end = min(resize.offset, all.count)
            if end > position { terminal.feed(byteArray: Array(all[position..<end])) }
            position = max(position, end)
            terminal.resize(cols: resize.cols, rows: resize.rows)
        }
        if position < all.count { terminal.feed(byteArray: Array(all[position...])) }
        return withExtendedLifetime(delegate) { ScreenSnapshot(terminal, title: delegate.title) }
    }

    /// Fails on any mismatch that `allowed` does not explain.
    private func assertOnly(_ outcomes: [Outcome], allowed: (String, Mismatch) -> Bool = { _, _ in false },
                            file: StaticString = #filePath, line: UInt = #line) {
        for outcome in outcomes {
            let unexpected = outcome.mismatches.filter { !allowed(outcome.label, $0) }
            XCTAssertTrue(unexpected.isEmpty, "\(outcome.label): \(unexpected.count) unexpected mismatches, first: \(unexpected.prefix(5))", file: file, line: line)
        }
    }

    // MARK: Scenarios

    func testCursorAddressingAndEditing() async throws {
        let script = #"""
        tput clear
        tput cup 5 10; printf 'at-5-10'
        tput cup 0 70; printf 'wraps-past-the-right-edge'
        tput cup 8 0; printf 'overwrite-me'; tput cup 8 0; printf 'OVER'
        tput cup 9 0; printf 'erase-to-end-of-line'; tput cup 9 5; printf '\033[K'
        tput cup 10 0; printf 'erase-to-start'; tput cup 10 5; printf '\033[1K'
        tput cup 11 0; printf 'abcdefghij'; tput cup 11 2; printf '\033[3@'
        tput cup 12 0; printf 'abcdefghij'; tput cup 12 2; printf '\033[3P'
        tput cup 13 0; printf 'abcdefghij'; tput cup 13 2; printf '\033[4X'
        tput cup 15 0; printf 'line15'; tput cup 16 0; printf 'line16'; tput cup 15 0; printf '\033[L'
        tput cup 19 0; printf 'del-line19'; tput cup 20 0; printf 'line20'; tput cup 19 0; printf '\033[M'
        printf '\033[21;1Htabs:\tx\ty\tz'
        printf '\033[22;1Hsave'; printf '\0337'; printf '\033[3;3Hmoved'; printf '\0338'; printf '-restored'
        printf '\033]0;splice-window-title\007'
        printf '\033[24;70HREADY-ONE'
        read x
        """#
        let outcomes = try await run(script, steps: [.compare(marker: "READY-ONE", label: "final")], alsoOverSSH: true)
        assertOnly(outcomes)
        XCTAssertEqual(outcomes[0].mosh.title, "splice-window-title", "OSC 0 title survives mosh")
    }

    func testColoursAndAttributes() async throws {
        let script = #"""
        tput clear
        i=0; while [ $i -lt 8 ]; do printf '\033[3%dmF%d\033[0m \033[4%dmB%d\033[0m \033[9%dmH%d\033[0m ' $i $i $i $i $i $i; i=$((i+1)); done; printf '\n'
        i=16; while [ $i -lt 256 ]; do printf '\033[38;5;%dm#\033[48;5;%dm \033[0m' $i $((255-i)); i=$((i+12)); done; printf '\n'
        printf '\033[38;2;255;128;0mtruecolor-fg\033[0m \033[48;2;10;20;200mtruecolor-bg\033[0m\n'
        printf '\033[1mbold\033[0m \033[2mdim\033[0m \033[3mitalic\033[0m \033[4munderline\033[0m \033[5mblink\033[0m \033[7mreverse\033[0m \033[8mhidden\033[0m\n'
        printf '\033[1;4;31mbold-ul-red\033[0m \033[7;32mrev-green\033[0m\n'
        printf '\033[9mstrike\033[0m \033[21mdouble-ul\033[0m \033[4:3mcurly-ul\033[0m \033[53moverline\033[0m\n'
        printf '\033[44m\033[Kblue-bg-to-eol\033[0m\n'
        printf '\033[41mred bg then erase 5 chars\033[5X\033[0m\n'
        printf '\033[42m   \033[0m three green spaces\n'
        printf '\033]8;;https://example.invalid/\033\\hyperlink\033]8;;\033\\ after-link\n'
        printf '\033[2;37;44mdim-white-on-blue\033[0m\n'
        printf 'READY-TWO'
        read x
        """#
        let outcomes = try await run(script, steps: [.compare(marker: "READY-TWO", label: "final")], alsoOverSSH: true)
        assertOnly(outcomes, allowed: { _, m in Self.isDroppedRendition(m) })
        // The drop is real and specific: dim, strike, double and curly underline lines.
        let dropped = outcomes[0].mismatches.compactMap { m -> Int? in
            if case .cell(let row, _, _, _) = m.kind { return row } else { return nil }
        }
        XCTAssertEqual(Set(dropped), [3, 5, 10], "dim (row 3, 10) and strike/double/curly underline (row 5)")
    }

    func testBackgroundColourErase() async throws {
        let script = #"""
        printf '\033[45m'; tput clear; printf '\033[0m'
        printf '\033[5;5Hon-magenta-screen'
        printf '\033[46m\033[8;1H\033[J\033[0m'
        printf '\033[10;10H\033[43mx\033[0m'
        printf '\033[24;1HREADY-BCE'
        read x
        """#
        let outcomes = try await run(script, steps: [.compare(marker: "READY-BCE", label: "final")])
        assertOnly(outcomes)
    }

    func testScrollingLongOutputAndWrapping() async throws {
        let script = #"""
        seq 1 200
        i=0; while [ $i -lt 3 ]; do printf 'long-line-%d-' $i; j=0; while [ $j -lt 25 ]; do printf 'abcdefgh'; j=$((j+1)); done; printf '\n'; i=$((i+1)); done
        printf '%079d|\n' 7
        printf '%080d\n' 8
        printf 'READY-THREE'
        read x
        """#
        let outcomes = try await run(script, steps: [.compare(marker: "READY-THREE", label: "final")], alsoOverSSH: true)
        assertOnly(outcomes)
    }

    func testUnicodeWidths() async throws {
        let script = #"""
        tput clear
        printf 'ascii then CJK: 日本語テキスト end\n'
        printf 'emoji: 🙂 👍 🚀 end\n'
        printf 'combining: e\314\201 a\314\210 n\314\203 end\n'
        printf 'box: ┌──┬──┐ │é│ü│ └──┴──┘\n'
        printf 'greek λμν cyrillic жзи\n'
        printf '\033[6;79H漢'
        printf '\033[7;1Hzwj family: 👨‍👩‍👧 flag: 🇺🇸 vs16: ❤️ end\n'
        printf '\033[24;1HREADY-FOUR'
        read x
        """#
        let outcomes = try await run(script, steps: [.compare(marker: "READY-FOUR", label: "final")], alsoOverSSH: true)
        assertOnly(outcomes)
    }

    func testScrollRegionsAndReverseIndex() async throws {
        let script = #"""
        tput clear
        i=0; while [ $i -lt 24 ]; do printf '\033[%d;1Hrow-%02d' $((i+1)) $i; i=$((i+1)); done
        printf '\033[5;15r'
        printf '\033[15;1H'
        i=0; while [ $i -lt 7 ]; do printf '\nscrolled-%d' $i; i=$((i+1)); done
        printf '\033[5;1H\033Mreverse-index-at-top'
        printf '\033[2S'
        printf '\033[1T'
        printf '\033[r'
        printf '\033[24;1HREADY-FIVE'
        read x
        """#
        let outcomes = try await run(script, steps: [.compare(marker: "READY-FIVE", label: "final")], alsoOverSSH: true)
        assertOnly(outcomes)
    }

    func testRapidOverwritesConverge() async throws {
        let script = #"""
        tput clear
        i=0; while [ $i -le 400 ]; do printf '\rprogress %3d%% [' $((i/4)); j=0; while [ $j -lt $((i/10)) ]; do printf '#'; j=$((j+1)); done; i=$((i+1)); done
        printf '\n'
        seq 1 50 | while read n; do printf '\033[%d;40Hcounter-%d ' $(( (n % 10) + 5 )) $n; done
        printf '\a'
        printf '\033[24;1HREADY-SIX'
        read x
        """#
        let outcomes = try await run(script, steps: [.compare(marker: "READY-SIX", label: "final")])
        assertOnly(outcomes)
    }

    func testAlternateScreen() async throws {
        let script = #"""
        printf 'main-screen-line-1\nmain-screen-line-2\n'
        tput smcup
        tput clear
        printf '\033[3;3H\033[1;33malt-screen-content\033[0m\033[24;1HREADY-ALT'
        read x
        tput rmcup
        printf 'back-on-main READY-MAIN'
        read y
        """#
        let outcomes = try await run(script, steps: [
            .compare(marker: "READY-ALT", label: "in alternate screen"),
            .send("\r"),
            .compare(marker: "READY-MAIN", label: "after leaving alternate screen"),
        ])
        assertOnly(outcomes, allowed: { label, _ in label == "after leaving alternate screen" })
        // Known mosh behaviour, asserted so a change is noticed: its emulator has no
        // alternate screen, so leaving it does not restore the main screen.
        let after = outcomes[1].mosh
        XCTAssertTrue(after.text.contains("alt-screen-content"), "mosh keeps the alternate-screen contents")
        XCTAssertFalse(after.text.contains("main-screen-line-1"), "and the main screen is not restored")
    }

    func testResize() async throws {
        let script = #"""
        tput clear
        i=1; while [ $i -le 22 ]; do printf 'before-resize-row-%02d-%s\n' $i 'xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx'; i=$((i+1)); done
        printf 'READY-80x24'
        read x
        stty size | sed 's/^/stty-says-/'
        printf 'READY-RESIZED'
        read y
        tput clear
        printf '\033[1;1Htop-left\033[30;91Hbottom-right\033[15;45Hcentre READY-REDRAWN'
        read z
        """#
        let outcomes = try await run(script, steps: [
            .compare(marker: "READY-80x24", label: "before resize"),
            .resize(cols: 100, rows: 30),
            .send("\r"),
            .compare(marker: "READY-RESIZED", label: "after resize, old content kept"),
            .send("\r"),
            .compare(marker: "READY-REDRAWN", label: "after resize and full redraw"),
        ])
        assertOnly(outcomes)
    }

    func testVi() async throws {
        let server = try MoshTestServer.fromEnvironment()
        let vi = try await server.run("command -v vim vi | head -1")
        guard vi.contains("/") else { throw XCTSkip("no vi on the server") }
        var text = ""
        for i in 1...40 { text += "line \(i): the quick brown fox jumps over the lazy dog\n" }
        let script = #"""
        vi -u NONE -N -i NONE -n /tmp/${TAG}-file.txt
        printf 'READY-VI-EXITED'
        read x
        """#
        let outcomes = try await run(script, steps: [
            .compare(marker: "line 23:", label: "vi initial screen"),
            .send("10Gdd"),
            .compare(marker: "line 24:", label: "vi after deleting a line"),
            .send("Gkk"),
            .compare(marker: "line 40:", label: "vi scrolled to end"),
            .send(":q!\r"),
            .compare(marker: "READY-VI-EXITED", label: "after vi exits"),
        ], files: ["file.txt": text])
        // Same alternate-screen limitation as testAlternateScreen: vi's last frame stays.
        assertOnly(outcomes, allowed: { label, _ in label == "after vi exits" })
        XCTAssertTrue(outcomes[3].mosh.text.contains("line 40:"), "mosh keeps vi's last screen after it exits")
    }

    func testTop() async throws {
        let script = #"""
        top -d 600
        printf 'READY-TOP-EXITED'
        read x
        """#
        let outcomes = try await run(script, steps: [
            .compare(marker: "load average", label: "top first frame"),
            .send("q"),
            .compare(marker: "READY-TOP-EXITED", label: "after top exits"),
        ])
        assertOnly(outcomes, allowed: { _, m in Self.isPendingWrapDifference(m) })
    }

    func testTmux() async throws {
        let server = try MoshTestServer.fromEnvironment()
        guard try await server.run("command -v tmux").contains("/") else { throw XCTSkip("no tmux on the server") }
        let script = #"""
        tmux -L "$TAG" -f /dev/null new-session "printf 'left-pane\n'; seq 1 30; printf READY-L; read x" \; set -g status-interval 0 \; set -g status-right 'splice' \; split-window -h "printf 'right-pane\n'; printf '\033[1;35mmagenta\033[0m\n'; ls -1 /; printf READY-R; read y"
        printf 'READY-TMUX-EXITED'
        read z
        """#
        let outcomes = try await run(script, steps: [
            .compare(marker: "READY-R", label: "tmux two panes"),
            .remote("tmux -L \(tag) kill-server"),
            .compare(marker: "READY-TMUX-EXITED", label: "after tmux exits"),
        ])
        assertOnly(outcomes)
    }

    // MARK: Known mismatches (each explained in the report)

    /// mosh's emulator only models bold, italic, underline, blink, inverse and invisible:
    /// SGR 2 (dim), 9 (strikethrough), 21 (double underline) and 4:3 (curly underline)
    /// are dropped by the server, so the cell arrives plain. Text and colours still match.
    static func isDroppedRendition(_ m: Mismatch) -> Bool {
        guard case .cell(_, _, let mosh, let truth) = m.kind else { return false }
        let droppable: CharacterStyle = [.dim, .crossedOut, .underline]
        let missing = CharacterStyle(rawValue: truth.style.rawValue & ~mosh.style.rawValue)
        return mosh.text == truth.text && mosh.fg == truth.fg && mosh.bg == truth.bg && mosh.width == truth.width
            && mosh.style.isSubset(of: truth.style) && droppable.isSuperset(of: missing)
            && (!missing.contains(.underline) || [.double, .curly].contains(truth.underline))
            && (mosh.underline == truth.underline || (mosh.underline == .none && [.double, .curly].contains(truth.underline)))
    }

    /// SwiftTerm keeps a pending-wrap cursor at x == cols, so an EL (ESC [ K) right after
    /// writing the last column erases nothing there; xterm (and mosh's emulator) erase
    /// the last column. Shows up as one last-column blank keeping its attributes in the
    /// raw-fed truth, and as the cursor at x == cols vs cols-1.
    static func isPendingWrapDifference(_ m: Mismatch) -> Bool {
        switch m.kind {
        case .cell(_, let col, let mosh, let truth):
            return col == 79 && mosh.isBlank && truth.isBlank && mosh.style.isEmpty && !truth.style.isEmpty
        case .cursor(let mosh, let truth, let cols):
            return truth.x == cols && mosh.x == cols - 1 && mosh.y == truth.y
        case .size:
            return false
        }
    }
}
