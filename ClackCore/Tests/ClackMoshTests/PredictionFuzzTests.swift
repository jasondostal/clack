import Foundation
import XCTest
@testable import ClackMosh

/// Random typing against the fake shell over random links (latency, loss, reordering, screen
/// sizes), thousands of keys per seed, checked after every simulation step.
///
/// - Strict: a line-editing shell only (with commands, history, completion, a password
///   prompt, paste, resizes). Besides the overlay rules, the oracle must never see a drawn
///   prediction that differs from what the server's screen becomes after those keys.
/// - Chaos: adds programs that are not line editors (vi, a cursor-jumping program, late
///   echo, spontaneous redraws). The overlay rules hold, nothing is drawn between a wrong
///   prediction and the next confirmation, and everything converges.
///
/// Seeds are fixed (reproducible); a failure names its seed. CLACK_FUZZ_SEED=<n> runs one
/// seed, CLACK_FUZZ_KEYS=<n> changes the number of keys per seed.
final class PredictionFuzzTests: XCTestCase {
    struct Outcome {
        var keys = 0
        var instant = 0
        var wrong = 0
        var confirmed = 0
        var violations: [String] = []
        var summary = ""
    }

    static var keysPerSeed: Int { ProcessInfo.processInfo.environment["CLACK_FUZZ_KEYS"].flatMap(Int.init) ?? 1500 }

    static func seeds(_ defaults: [UInt64]) -> [UInt64] {
        if let one = ProcessInfo.processInfo.environment["CLACK_FUZZ_SEED"].flatMap(UInt64.init) { return [one] }
        return defaults
    }

    static let printable = Array("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789 ._-/=$#%>,'\"!?").map(String.init)
    static let narrow = ["é", "ß", "ñ", "ø", "ü", "Ж", "λ", "—", "’"]

    static func run(seed: UInt64, keys: Int, chaos: Bool) throws -> Outcome {
        var rng = SeededRandom(seed: seed &* 0x9E37_79B9 &+ 17)
        let rtt = [40, 120, 250, 500, 900][Int(rng.below(5))]
        let loss = [0.0, 0.0, 0.05, 0.15][Int(rng.below(4))]
        let reorder = rng.chance(0.3) ? 0.2 : 0.0
        let sizes = [(20, 6), (30, 8), (40, 12), (80, 24)]
        var size = sizes[Int(rng.below(4))]
        var profile = LinkProfile.rtt(UInt64(rtt), loss: loss)
        profile.reorder = reorder
        profile.reorderExtra = 40
        let display: PredictionDisplay = rng.chance(0.2) ? .always : .adaptive
        let h = try SimHarness(link: profile, seed: seed, cols: size.0, rows: size.1, prediction: display)
        if !chaos { h.oracle = ScreenOracle(cols: size.0, rows: size.1) }
        let log = h.watchPredictions()
        var outcome = Outcome()

        // Nothing drawn between a wrong prediction and the next confirmation.
        var lastWrong = 0, lastConfirmed = 0, confirmedSinceWrong = true
        let explainWrong = ProcessInfo.processInfo.environment["CLACK_FUZZ_WRONG"] != nil
        var before = ""
        let watch = h.onStep
        h.onStep = { h in
            watch?(h)
            let stats = h.client.predictor.stats
            if explainWrong {
                if stats.wrong > lastWrong {
                    print("WRONG at \(h.now)\nrecent: \(h.recentInput.suffix(8).joined(separator: " "))\nbefore: \(before)\nnow truth:\n\(h.appScreen)\n")
                }
                before = h.client.predictor.debugDump
            }
            if stats.wrong > lastWrong { confirmedSinceWrong = false }
            if stats.confirmed > lastConfirmed && stats.wrong == lastWrong { confirmedSinceWrong = true }
            if !confirmedSinceWrong && !h.overlay.isEmpty && stats.confirmed == lastConfirmed {
                log.items.append("t=\(h.now) drawn after a wrong prediction, before any confirmation")
            }
            lastWrong = stats.wrong
            lastConfirmed = stats.confirmed
        }
        h.advance(4000)

        func pick(_ options: [(Double, () -> [String])]) -> [String] {
            let total = options.reduce(0) { $0 + $1.0 }
            var x = Double(rng.below(1_000_000)) / 1_000_000 * total
            for (weight, make) in options {
                if x < weight { return make() }
                x -= weight
            }
            return options[0].1()
        }
        let commands = ["echo hi there", "seq 3", "clear", "pw", "echo " + String(repeating: "w", count: 30)]
        let chaosCommands = ["vi", "jumpy", "slow", "bg 300", "rewrite 250", "jump 200"]
        var options: [(Double, () -> [String])] = [
            (55, { [printable[Int(rng.below(UInt64(printable.count)))]] }),
            (3, { [narrow[Int(rng.below(UInt64(narrow.count)))]] }),
            (12, { ["\u{7f}"] }),
            (10, { ["\u{1b}OD"] }),
            (6, { ["\u{1b}OC"] }),
            (2, { ["\u{1b}OA"] }),
            (1, { ["\u{1b}OB"] }),
            (1.5, { ["\t"] }),
            (1, { ["\u{01}"] }), (1, { ["\u{05}"] }), (0.5, { ["\u{17}"] }), (0.5, { ["\u{0b}"] }),
            (1, { ["\u{1b}[3~"] }), (0.5, { ["\u{1b}[1;5D"] }), (0.4, { ["\u{15}"] }), (0.2, { ["\u{03}"] }),
            (0.2, { ["\u{0c}"] }),
            (3, { ["\r"] }),
            (1.5, { commands[Int(rng.below(UInt64(commands.count)))].map(String.init) + ["\r"] }),
            (0.5, { ["\u{1b}[200~paste " + String(rng.below(1000)) + "\u{1b}[201~"] }),
        ]
        if chaos {
            // (The fake shell counts a wide character as one column, so after one it draws
            // unlike bash; the oracle would follow it, the engine follows the terminal.)
            options.append((0.5, { ["日"] }))
            options.append((1.2, { chaosCommands[Int(rng.below(UInt64(chaosCommands.count)))].map(String.init) + ["\r"] }))
            options.append((1, { ["\u{1b}"] }))
            options.append((0.8, { ["i"] }))
            options.append((0.4, { [":", "q", "\r"] }))
        }

        var typed = 0
        while typed < keys {
            if rng.chance(0.003) {
                size = sizes[Int(rng.below(4))]
                h.resize(cols: size.0, rows: size.1)
                h.advance(100 + rng.below(400))
                continue
            }
            for key in pick(options) {
                h.type(key)
                typed += 1
                if h.showsEverythingTyped { outcome.instant += 1 }
                let r = rng.below(100)
                h.advance(r < 70 ? 30 + rng.below(170) : r < 95 ? 200 + rng.below(600) : 1000 + rng.below(2000))
            }
        }
        // Wind down: leave whatever program is running, kill the line, and wait.
        h.advance(3000)
        for key in ["\u{1b}", ":", "q", "\r", "\r", "\u{15}"] { h.type(key); h.advance(400) }
        h.settle(limit: 60_000)
        outcome.keys = typed
        outcome.wrong = h.client.predictor.stats.wrong
        outcome.confirmed = h.client.predictor.stats.confirmed
        outcome.violations = log.items
        if !h.overlay.isEmpty { outcome.violations.append("overlay not empty after quiescence: \(h.overlay)") }
        if h.appScreen != h.serverScreen { outcome.violations.append("screen differs from the server's:\n\(h.appScreen)\n--- server ---\n\(h.serverScreen)") }
        if h.mirrorScreen != h.appScreen { outcome.violations.append("mirror differs from the app's screen") }
        outcome.summary = String(format: "seed %3d: %dx%d RTT %4d loss %2.0f%% reorder %@ %@: %d keys, %d shown complete at once, %d confirmations, %d wrong",
                                 seed, size.0, size.1, rtt, loss * 100, reorder > 0 ? "y" : "n", display.rawValue,
                                 typed, outcome.instant, outcome.confirmed, outcome.wrong)
        return outcome
    }

    private func check(chaos: Bool, seeds: [UInt64]) throws {
        var lines: [String] = []
        var total = 0
        for seed in Self.seeds(seeds) {
            let outcome = try Self.run(seed: seed, keys: Self.keysPerSeed, chaos: chaos)
            total += outcome.keys
            lines.append(outcome.summary)
            XCTAssertEqual(Array(outcome.violations.prefix(5)), [],
                           "\(chaos ? "chaos" : "strict") fuzz seed \(seed) (rerun: CLACK_FUZZ_SEED=\(seed)): \(outcome.violations.count) violations")
        }
        print("[prediction fuzz \(chaos ? "chaos" : "strict")] \(total) keys:\n" + lines.joined(separator: "\n"))
    }

    func testStrictFuzzAgainstALineEditor() throws {
        try check(chaos: false, seeds: [1, 2, 3, 4, 5, 6, 7, 8])
    }

    func testChaosFuzzWithProgramsThatAreNotLineEditors() throws {
        try check(chaos: true, seeds: [101, 102, 103, 104])
    }
}
