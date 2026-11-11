import SwiftTerm
import UIKit

/// The find index's source: the terminal view's own snapshot, which SwiftTerm makes
/// safe to call from any thread (it takes the terminal lock), so the worker queue
/// copies rows without the main thread.
final class TerminalSnapshotSource: FindSnapshotSource, @unchecked Sendable {
    private let lock = NSLock()
    private weak var storedView: TerminalView?

    /// Set once the session's terminal view is built.
    var view: TerminalView? {
        get { lock.withLock { storedView } }
        set { lock.withLock { storedView = newValue } }
    }

    func snapshot(_ region: TerminalContentRegion) -> TerminalContentSnapshot? {
        view?.terminalContentSnapshot(region: region)
    }
}

/// Draws find matches over one terminal view and scrolls them into view.
///
/// SwiftTerm facts relied on (iOSTerminalView.swift, Core Graphics renderer, the
/// default): the view is a UIScrollView whose content holds every buffer line, line i
/// at y = i * cellHeight (contentSize.height = lines * cellHeight); the buffer index
/// of a row is its scroll-invariant number minus `linesTop`; `scrollTo(row:)` puts that
/// buffer line at the top. Text is drawn by the view itself, so a subview lies over it.
///
/// The highlights are layers in a subview that spans the content, so they scroll with
/// the text for free; they are laid out again (only those near the screen) just before
/// Core Animation's commit when the frame, the scroll position or the matches changed,
/// with `linesTop` read in the frame tick that drew the rows (`frameDrawn`), so new
/// output and the highlights reach the screen in the same frame. When the content size
/// doesn't agree with the rows the terminal reports, nothing is drawn for that frame.
@MainActor
final class FindHighlightPresenter: FindViewport {
    private weak var view: SessionTerminalView?
    private let container = HighlightContainer()
    private var matches: [FindMatch] = []
    private var current: Int?
    private var observer: CFRunLoopObserver?
    private var needsLayout = false
    private var head: TerminalContentSnapshot?
    private var lastLayout: LayoutKey?
    private var pool: [CALayer] = []

    private struct LayoutKey: Equatable {
        var offset: CGPoint
        var bounds: CGSize
        var content: CGSize
        var linesTop: Int
        var cellHeight: CGFloat
    }

    init(view: SessionTerminalView) {
        self.view = view
    }

    private var active: Bool { observer != nil }

    // MARK: FindViewport

    func show(_ matches: [FindMatch], current: Int?) {
        self.matches = matches
        self.current = current
        guard !matches.isEmpty else { return clearHighlights() }
        attach()
        needsLayout = true
        lastLayout = nil
    }

    func clearHighlights() {
        matches = []
        current = nil
        for layer in pool { layer.isHidden = true }
        container.isHidden = true
        detach()
    }

    func visibleRows() -> ClosedRange<Int>? {
        guard let view, let geometry = geometry(of: view) else { return nil }
        return geometry.visibleRows
    }

    func reveal(_ match: FindMatch) {
        guard let view, let geometry = geometry(of: view) else { return }
        let rows = match.rows
        let visible = geometry.fullyVisibleRows
        if let visible, visible.contains(rows.lowerBound), visible.contains(rows.upperBound) { return }
        let screenRows = max(1, Int(view.bounds.height / geometry.cellHeight))
        let bufferRow = rows.lowerBound - geometry.linesTop
        view.scrollTo(row: max(0, bufferRow - screenRows / 2))
        needsLayout = true
    }

    // MARK: Frames

    /// Called from the terminal delegate's `rangeChanged`, inside SwiftTerm's frame tick.
    func frameDrawn() {
        guard active, let view else { return }
        head = view.terminalContentSnapshot(region: .rows(0..<0))
        needsLayout = true
    }

    /// The user (or we) scrolled.
    func scrolled() {
        guard active else { return }
        needsLayout = true
    }

    /// Back to the live screen (the find bar closed and the keyboard goes back to the
    /// terminal: the prompt should be in view).
    func scrollToLiveScreen() {
        view?.scroll(toPosition: 1)
    }

    private func attach() {
        guard observer == nil, let view else { return }
        if container.superview !== view {
            container.removeFromSuperview()
            if let caret = view.subviews.first(where: { String(describing: type(of: $0)) == "CaretView" }) {
                view.insertSubview(container, belowSubview: caret)
            } else {
                view.addSubview(container)
            }
        }
        head = view.terminalContentSnapshot(region: .rows(0..<0))
        let observer = CFRunLoopObserverCreateWithHandler(
            kCFAllocatorDefault, CFRunLoopActivity.beforeWaiting.rawValue | CFRunLoopActivity.exit.rawValue,
            true, PredictionPresenter.beforeCoreAnimationCommit
        ) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.layoutIfNeeded() }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        self.observer = observer
    }

    private func detach() {
        if let observer {
            CFRunLoopObserverInvalidate(observer)
            self.observer = nil
        }
        lastLayout = nil
    }

    /// Permanent teardown (the terminal is closing).
    func close() {
        clearHighlights()
        container.removeFromSuperview()
    }

    // MARK: Geometry

    private struct Geometry {
        var cellWidth: CGFloat
        var cellHeight: CGFloat
        var linesTop: Int
        var lineCount: Int
        var offsetY: CGFloat
        var height: CGFloat

        func y(ofRow row: Int) -> CGFloat { CGFloat(row - linesTop) * cellHeight }

        var visibleRows: ClosedRange<Int>? {
            guard lineCount > 0 else { return nil }
            let first = max(0, Int(floor(offsetY / cellHeight)))
            let last = min(lineCount - 1, Int(floor((offsetY + height - 0.5) / cellHeight)))
            guard first <= last else { return nil }
            return (linesTop + first)...(linesTop + last)
        }

        var fullyVisibleRows: ClosedRange<Int>? {
            guard lineCount > 0 else { return nil }
            let first = max(0, Int(ceil(offsetY / cellHeight - 0.01)))
            let last = min(lineCount - 1, Int(floor((offsetY + height) / cellHeight + 0.01)) - 1)
            guard first <= last else { return nil }
            return (linesTop + first)...(linesTop + last)
        }
    }

    /// The grid as the view draws it now, or nil if the copied numbers and the content
    /// size don't agree (a frame in between: try again on the next one).
    private func geometry(of view: SessionTerminalView) -> Geometry? {
        let scale = view.window?.screen.scale ?? UIScreen.main.scale
        let metrics = TerminalCellMetrics.measure(font: view.font, lineSpacing: view.lineSpacing, scale: scale)
        func make(_ head: TerminalContentSnapshot) -> Geometry? {
            let linesTop = head.capturedRange.lowerBound
            let count = head.liveTopRow - linesTop + head.dimensions.rows
            guard abs(CGFloat(count) * metrics.cellHeight - view.contentSize.height) < 0.5 else { return nil }
            return Geometry(cellWidth: metrics.cellWidth, cellHeight: metrics.cellHeight, linesTop: linesTop,
                            lineCount: count, offsetY: view.contentOffset.y, height: view.bounds.height)
        }
        if let head, let geometry = make(head) { return geometry }
        guard let fresh = view.terminalContentSnapshot(region: .rows(0..<0)) else { return nil }
        head = fresh
        return make(fresh)
    }

    // MARK: Layout

    private func layoutIfNeeded() {
        guard active, let view else { return }
        guard let geometry = geometry(of: view) else {
            container.isHidden = true
            return
        }
        let key = LayoutKey(offset: view.contentOffset, bounds: view.bounds.size, content: view.contentSize,
                            linesTop: geometry.linesTop, cellHeight: geometry.cellHeight)
        guard needsLayout || key != lastLayout else { return }
        needsLayout = false
        lastLayout = key
        layout(geometry, in: view)
    }

    private func layout(_ geometry: Geometry, in view: SessionTerminalView) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        container.frame = CGRect(x: 0, y: 0, width: max(view.contentSize.width, view.bounds.width),
                                 height: max(view.contentSize.height, view.bounds.height))
        container.isHidden = false
        // The rows on screen and a screen's worth either side (a fling shows them before
        // the next layout).
        let screen = Int(ceil(geometry.height / geometry.cellHeight))
        let firstRow = geometry.linesTop + max(0, Int(geometry.offsetY / geometry.cellHeight) - screen)
        let lastRow = firstRow + screen * 3 + 1
        let palette = Palette.current
        let fill = palette.accent.uiColor.withAlphaComponent(0.32).cgColor
        let currentFill = palette.accent.uiColor.withAlphaComponent(0.6).cgColor
        let outline = palette.accent.uiColor.cgColor
        var used = 0
        // Matches are in row order: start at the first that can reach `firstRow`.
        var index = Self.firstIndex(in: matches, endingAtOrAfter: firstRow)
        while index < matches.count, matches[index].start.row <= lastRow {
            let isCurrent = index == current
            for segment in matches[index].segments where segment.row >= firstRow && segment.row <= lastRow {
                let layer = reusableLayer(used)
                used += 1
                layer.frame = CGRect(x: CGFloat(segment.columns.lowerBound) * geometry.cellWidth,
                                     y: geometry.y(ofRow: segment.row),
                                     width: CGFloat(segment.columns.count) * geometry.cellWidth,
                                     height: geometry.cellHeight)
                layer.backgroundColor = isCurrent ? currentFill : fill
                layer.borderColor = outline
                layer.borderWidth = isCurrent ? 1.5 : 0
                layer.isHidden = false
            }
            index += 1
        }
        for layer in pool[used...] { layer.isHidden = true }
    }

    /// The first match whose last row is at or after `row` (binary search on starts,
    /// then back over matches that start above and run down into it).
    static func firstIndex(in matches: [FindMatch], endingAtOrAfter row: Int) -> Int {
        var low = 0, high = matches.count
        while low < high {
            let mid = (low + high) / 2
            if matches[mid].start.row < row { low = mid + 1 } else { high = mid }
        }
        while low > 0, matches[low - 1].rows.upperBound >= row { low -= 1 }
        return low
    }

    private func reusableLayer(_ index: Int) -> CALayer {
        if index < pool.count { return pool[index] }
        let layer = CALayer()
        layer.cornerRadius = 2.5
        layer.actions = ["position": NSNull(), "bounds": NSNull(), "hidden": NSNull(),
                         "backgroundColor": NSNull(), "borderWidth": NSNull()]
        container.layer.addSublayer(layer)
        pool.append(layer)
        return layer
    }

    /// Layers only: no drawing, no touches.
    private final class HighlightContainer: UIView {
        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
            isOpaque = false
            backgroundColor = .clear
            isAccessibilityElement = false
            layer.actions = ["position": NSNull(), "bounds": NSNull(), "hidden": NSNull()]
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    }
}
