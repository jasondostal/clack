import Foundation
import ClackTransport

// Predictive local echo, carrier-agnostic. A transport that can guess what typed keys
// will do before the server says so offers `PredictiveTransport`; the terminal screen
// draws its guesses over the terminal and never knows which carrier made them.

/// Predicted cells to draw over the live screen, and where the cursor should appear.
struct EchoPrediction: Equatable, Sendable {
    struct Cell: Equatable, Sendable {
        /// Zero-based on the live screen (row 0 = top visible row when not scrolled back).
        var row: Int
        var col: Int
        /// One character, or " " to paint the cell blank. May replace a character that
        /// is on screen (text shifted by an insertion or deletion mid-line).
        var text: String
        /// Underline it: not confirmed yet, on a slow link.
        var flagged: Bool
        /// The screen cell this character was moved from, whose colours and style it
        /// keeps; nil for a typed character (drawn with its left neighbour's).
        var styleFrom: Position? = nil
    }

    struct Position: Equatable, Sendable {
        var row: Int
        var col: Int
    }

    var cells: [Cell]
    /// Draw the cursor here instead of where the terminal has it. nil = the terminal's.
    var cursor: Position?
    /// Valid for the screen after this many `.output` events of the transport have been
    /// fed into the terminal (and drawn).
    var afterOutput: Int
    /// Valid only while the transport has taken exactly this many `resize` calls.
    var afterResizes: Int

    var isEmpty: Bool { cells.isEmpty && cursor == nil }

    static let none = EchoPrediction(cells: [], cursor: nil, afterOutput: 0, afterResizes: 0)
}

/// When predictions show.
enum PredictionMode: String, CaseIterable, Codable, Sendable, Identifiable {
    /// Only while the link is slow (the default).
    case adaptive
    /// Whenever the server has confirmed one in the current context.
    case always
    case never

    var id: String { rawValue }

    var title: String {
        switch self {
        case .adaptive: return "Adaptive"
        case .always: return "Always"
        case .never: return "Never"
        }
    }

    var detail: String {
        switch self {
        case .adaptive: return "Show typing instantly when the link is slow"
        case .always: return "Show typing instantly whenever the server agrees"
        case .never: return "Wait for the server's echo"
        }
    }
}

/// A transport that offers predicted local echo.
protocol PredictiveTransport: TerminalTransport {
    /// The newest predictions (latest value only). Single consumer.
    func predictionUpdates() -> AsyncStream<EchoPrediction>
    func setPredictionMode(_ mode: PredictionMode) async
}

/// A transport that can move to a fresh network path on demand (e.g. after the app was
/// suspended, when the old socket may be dead or the network changed).
protocol RoamingTransport: TerminalTransport {
    func roam() async
}

/// Which prediction to draw, given what has been fed into and drawn by the terminal.
///
/// Rules (from the predicting transport's contract):
/// - Count the `.output` events fed into the terminal; an overlay is for the screen
///   after exactly `afterOutput` of them, so it is drawn only while that many have been
///   fed *and drawn* (`afterOutput == rendered`): never over a later screen, even for
///   the moment before that screen's own overlay arrives. The newest received overlay
///   with `afterOutput <= rendered` is current. Overlays and outputs arrive on separate
///   streams, in either order; while an overlay is not empty, the transport publishes
///   a new one after every output.
/// - An overlay made before the transport took the app's latest resize is for another
///   screen size: draw nothing until one made after it arrives.
/// - Nothing while scrolled back, and nothing that falls outside the screen.
struct PredictionGate: Equatable {
    /// Outputs fed into the terminal, and how many of those the terminal has drawn.
    private(set) var fed = 0
    private(set) var rendered = 0
    /// Resizes sent to the transport.
    private(set) var resizes = 0
    /// Received, not yet valid, oldest first.
    private(set) var pending: [EchoPrediction] = []
    private(set) var current = EchoPrediction.none

    static let maxPending = 64

    /// A new transport: counts start over.
    mutating func reset() { self = PredictionGate() }

    mutating func outputFed() { fed += 1 }

    /// The terminal drew everything fed so far.
    mutating func frameRendered() {
        rendered = fed
        promote()
    }

    /// The app resized its terminal and is telling the transport.
    mutating func resizeSent() { resizes += 1 }

    mutating func received(_ prediction: EchoPrediction) {
        pending.append(prediction)
        if pending.count > Self.maxPending { pending.removeFirst(pending.count - Self.maxPending) }
        promote()
    }

    /// False when nothing received could be drawn (all empty): no need to look at the screen.
    var hasAnything: Bool { !current.isEmpty || pending.contains { !$0.isEmpty } }

    /// True when the terminal has drawn every output fed into it, so a prediction can be
    /// drawn now against what is on screen, without waiting for the terminal's next frame.
    var isSettled: Bool { fed == rendered }

    /// What to draw now, or nil for nothing.
    func visible(scrolledBack: Bool, cols: Int, rows: Int) -> EchoPrediction? {
        guard !scrolledBack, !current.isEmpty, current.afterOutput == rendered, current.afterResizes == resizes
        else { return nil }
        for cell in current.cells where !Self.inside(row: cell.row, col: cell.col, cols: cols, rows: rows) {
            return nil
        }
        if let cursor = current.cursor, !Self.inside(row: cursor.row, col: cursor.col, cols: cols, rows: rows) {
            return nil
        }
        return current
    }

    private static func inside(row: Int, col: Int, cols: Int, rows: Int) -> Bool {
        row >= 0 && row < rows && col >= 0 && col < cols
    }

    /// The newest received overlay that is valid for what is drawn becomes current;
    /// everything received before it is superseded.
    private mutating func promote() {
        guard let index = pending.lastIndex(where: { $0.afterOutput <= rendered }) else { return }
        current = pending[index]
        pending.removeFirst(index + 1)
    }
}
