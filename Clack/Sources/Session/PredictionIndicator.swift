import Foundation

/// What the session bar's bolt shows about predicted echo:
/// - off: the setting is Never;
/// - armed: on, but nothing is predicted right now (the link is fast enough, or
///   nothing has been typed that could be);
/// - covering: predicted typing is on screen, or was within the last `hold` seconds
///   (so a fast typist sees a steady "working" bolt instead of a flicker per key).
///
/// Fed with the overlay's show/hide transitions (not every frame).
struct PredictionIndicator: Equatable {
    enum State: Equatable {
        case off, armed, covering

        var spoken: String {
            switch self {
            case .off: return "off"
            case .armed: return "on, nothing to predict right now"
            case .covering: return "showing predicted typing"
            }
        }
    }

    static let hold: TimeInterval = 1.0

    private(set) var shown = false
    /// When predictions were last on screen (the moment they were hidden, or shown).
    private(set) var lastShown: TimeInterval?

    mutating func overlayShown(at time: TimeInterval) {
        shown = true
        lastShown = time
    }

    mutating func overlayHidden(at time: TimeInterval) {
        if shown { lastShown = time }
        shown = false
    }

    mutating func reset() { self = PredictionIndicator() }

    func state(mode: PredictionMode, at now: TimeInterval) -> State {
        guard mode != .never else { return .off }
        if shown { return .covering }
        if let lastShown, now - lastShown < Self.hold { return .covering }
        return .armed
    }

    /// When `state` will change by itself (the hold running out), if it will.
    func nextChange(after now: TimeInterval) -> TimeInterval? {
        guard !shown, let lastShown, now - lastShown < Self.hold else { return nil }
        return lastShown + Self.hold
    }
}
