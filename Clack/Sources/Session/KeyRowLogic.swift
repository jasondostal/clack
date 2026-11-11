import CoreGraphics
import Foundation

// The accessory row's behaviour as plain values, so it can be tested without views.

/// The sticky ctrl key. Tap: the next key only. Tap again quickly: locked until tapped
/// again (like shift and caps lock on the iOS keyboard). Tap while on: off.
struct ControlLatch: Equatable {
    enum State: Equatable {
        case off
        /// Applies to the next key, then turns off.
        case oneShot
        /// Applies to every key until ctrl is tapped again.
        case locked
    }

    static let doubleTapWindow: TimeInterval = 0.35

    private(set) var state: State = .off
    private var oneShotSince: TimeInterval?

    var isActive: Bool { state != .off }

    /// The ctrl key was pressed at `time` (seconds, any monotonic clock).
    mutating func tap(at time: TimeInterval) {
        switch state {
        case .off:
            state = .oneShot
            oneShotSince = time
        case .oneShot:
            if let since = oneShotSince, time - since <= Self.doubleTapWindow {
                state = .locked
            } else {
                state = .off
            }
            oneShotSince = nil
        case .locked:
            state = .off
        }
    }

    /// A key was sent with ctrl applied (or a key that cancels it, like esc).
    mutating func consumed() {
        if state == .oneShot {
            state = .off
            oneShotSince = nil
        }
    }

    mutating func reset() {
        state = .off
        oneShotSince = nil
    }
}

/// A held key's repeats: none for `delay`, then one every `interval`, as a hardware
/// key repeats. The press itself is sent by the caller; this counts the repeats.
struct KeyRepeat: Equatable {
    var delay: TimeInterval = Motion.repeatDelay
    var interval: TimeInterval = Motion.repeatInterval

    private(set) var pressedAt: TimeInterval?
    /// Repeats sent so far in this hold.
    private(set) var sent = 0

    var isHeld: Bool { pressedAt != nil }

    /// How many repeats a key held this long has produced in total.
    func repeatsDue(heldFor held: TimeInterval) -> Int {
        guard held >= delay else { return 0 }
        return Int(((held - delay) / interval).rounded(.down)) + 1
    }

    mutating func press(at time: TimeInterval) {
        pressedAt = time
        sent = 0
    }

    /// Repeats to send now, and whether the first repeat of this hold is among them
    /// (the one that gets a haptic).
    mutating func tick(at time: TimeInterval) -> (count: Int, includesFirst: Bool) {
        guard let pressedAt else { return (0, false) }
        let due = repeatsDue(heldFor: time - pressedAt)
        let count = max(0, due - sent)
        let includesFirst = sent == 0 && count > 0
        sent += count
        return (count, includesFirst)
    }

    mutating func release() {
        pressedAt = nil
        sent = 0
    }
}

/// Slot sizes for the row. Every key gets an equal slot (its touch target; the visible
/// cap is inset in it), and the slots tile the width exactly, so the scrolling symbol
/// strip shows a whole number of keys and never rests on a half-cut one.
struct KeyRowLayout: Equatable {
    /// Width of every key's slot (touch target).
    let slot: CGFloat
    /// Symbol keys visible at once in the strip.
    let visibleSymbols: Int
    /// Left over when the slots hit their maximum size (split either side of the row).
    let margin: CGFloat

    var stripWidth: CGFloat { slot * CGFloat(visibleSymbols) }

    /// Slot widths tried, widest first. 44 pt is the HIG minimum; the narrower ones are
    /// only used on phones too narrow to show three symbols otherwise (the system
    /// keyboard's own keys are about 37 pt wide at the same pitch).
    static let preferredSlots: [CGFloat] = [48, 46, 44, 42, 40, 38]
    static let maximumSlot: CGFloat = 56

    static func make(width: CGFloat, fixedKeys: Int, symbolCount: Int, minimumVisible: Int = 3) -> KeyRowLayout {
        guard width > 0, symbolCount > 0 else { return KeyRowLayout(slot: 44, visibleSymbols: 0, margin: 0) }
        func visible(at slot: CGFloat) -> Int { min(Int((width / slot).rounded(.down)) - fixedKeys, symbolCount) }
        let count: Int
        if let chosen = preferredSlots.first(where: { visible(at: $0) >= minimumVisible })
            ?? preferredSlots.first(where: { visible(at: $0) >= 2 }) {
            count = visible(at: chosen)
        } else {
            // Narrower than every preferred size allows (a 375 pt phone): two symbols
            // at whatever slot that leaves (37.5 pt there).
            count = min(2, symbolCount)
        }
        let exact = width / CGFloat(fixedKeys + count)
        let slot = min(exact, maximumSlot)
        let margin = (width - slot * CGFloat(fixedKeys + count)) / 2
        return KeyRowLayout(slot: slot, visibleSymbols: count, margin: max(0, margin))
    }

    /// Where a scroll of the strip comes to rest: the whole key nearest to where UIKit
    /// would have stopped, within the content.
    func restingOffset(proposed: CGFloat, symbolCount: Int) -> CGFloat {
        let maxOffset = max(0, CGFloat(symbolCount - visibleSymbols) * slot)
        let snapped = (proposed / slot).rounded() * slot
        return min(max(0, snapped), maxOffset)
    }
}
