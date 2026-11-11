import Foundation
import SwiftTerm

/// What the find controller needs from the terminal view on screen: what is visible,
/// scrolling a match into view, and drawing the highlights (FindHighlightPresenter).
@MainActor
protocol FindViewport: AnyObject {
    /// The rows on screen now, as scroll-invariant row numbers.
    func visibleRows() -> ClosedRange<Int>?
    /// Scrolls so the match is on screen (nothing if it already is).
    func reveal(_ match: FindMatch)
    /// Highlights these matches, `current` distinct.
    func show(_ matches: [FindMatch], current: Int?)
    func clearHighlights()
    /// Back to the live screen (the keyboard returns to the terminal: the prompt shows).
    func scrollToLiveScreen()
}

/// The keyboard as the find bar borrows it: the terminal can't take it back while the
/// bar is open (typing goes to the find field), and gets it back on close if it had it.
@MainActor
protocol FindKeyboardHost: AnyObject {
    /// The terminal has the keyboard now.
    var terminalHasKeyboard: Bool { get }
    /// A panel (the session menu) put the keyboard away meaning to bring it back: true
    /// if so, and that promise is now the find bar's.
    func takeLentKeyboard() -> Bool
    /// While held, the terminal doesn't become first responder (taps, the session
    /// coming back on screen).
    func holdTerminalKeyboard(_ held: Bool)
    func giveTerminalKeyboard()
}

/// Delayed work on the main thread (tests run it by hand).
@MainActor
protocol FindScheduler {
    func after(_ delay: TimeInterval, _ work: @escaping @MainActor () -> Void) -> FindScheduledWork
}

@MainActor
protocol FindScheduledWork {
    func cancel()
}

/// One session's find: the bar's state (open, the query, its options), the matches and
/// which one is current, when to search again, and the keyboard while the bar is open.
/// Lives with the session's terminal (TerminalHost), so every session has its own.
///
/// Searches run off the main thread (FindWorker). Typing in the field searches 0.12 s
/// after the last key; new output searches again at most every `contentDelay` while
/// it keeps coming. A new search keeps the current match if it is still there (and
/// never scrolls); a changed query picks the match nearest the bottom of the screen,
/// looking up from there, like reading back through what scrolled by.
@MainActor
final class FindController: ObservableObject {
    enum Status: Equatable {
        /// No query.
        case idle
        case searching
        case done
        case invalidPattern
        case tooSlow
    }

    @Published private(set) var isOpen = false
    @Published var query = FindQuery() {
        didSet { if query != oldValue { queryChanged() } }
    }
    @Published private(set) var matches: [FindMatch] = []
    @Published private(set) var truncated = false
    /// Index of the current match in `matches`.
    @Published private(set) var current: Int?
    @Published private(set) var status: Status = .idle
    /// The find field has focus (bound to the bar's @FocusState).
    @Published var fieldFocused = false

    weak var viewport: FindViewport?
    weak var keyboard: FindKeyboardHost?
    /// The last outcome's numbers (the timing log, tests).
    private(set) var lastOutcome: FindWorker.Outcome?

    private let worker: FindWorker
    private let scheduler: FindScheduler
    /// Brings a worker's outcome to the main thread (tests: at once).
    private let deliver: (@escaping @MainActor () -> Void) -> Void
    let queryDelay: TimeInterval
    let contentDelay: TimeInterval
    private var generation = 0
    /// The terminal had (or was lent) the keyboard when the bar opened.
    private(set) var terminalHadKeyboard = false
    /// Output arrived since the index was last brought up to date.
    private var indexStale = true
    private var pendingSearch: FindScheduledWork?
    private var pendingRefresh: FindScheduledWork?
    private var running = false
    /// What the next search should do with the current match.
    private var nextPick: Pick = .nearScreen
    private var rerun: (refresh: Bool, pick: Pick)?
    /// The query the matches shown were found for.
    private var shownQuery: FindQuery?

    enum Pick {
        /// The changed query: nearest the bottom of the screen, looking up.
        case nearScreen
        /// More output: keep the current match (or the next one after where it was).
        case keep
    }

    init(worker: FindWorker, scheduler: FindScheduler? = nil,
         queryDelay: TimeInterval = 0.12, contentDelay: TimeInterval = 0.4,
         deliver: ((@escaping @MainActor () -> Void) -> Void)? = nil) {
        self.worker = worker
        self.scheduler = scheduler ?? MainQueueScheduler()
        self.deliver = deliver ?? { work in DispatchQueue.main.async { MainActor.assumeIsolated { work() } } }
        self.queryDelay = queryDelay
        self.contentDelay = contentDelay
    }

    // MARK: Open and close

    /// Opens the bar with the field focused (the keyboard types into it). The query from
    /// the last time is kept and searched again.
    func open() {
        guard !isOpen else {
            fieldFocused = true
            return
        }
        let lent = keyboard?.takeLentKeyboard() ?? false
        terminalHadKeyboard = lent || (keyboard?.terminalHasKeyboard ?? false)
        isOpen = true
        keyboard?.holdTerminalKeyboard(true)
        fieldFocused = true
        indexStale = true
        if !query.isEmpty {
            status = .searching
            searchSoon(delay: 0, refresh: true, pick: .nearScreen)
        }
    }

    /// Closes the bar. The terminal gets the keyboard back if it had it when the bar
    /// opened (`restoreKeyboard` false: something else takes over; the caller deals
    /// with it). Returns whether the terminal had it.
    @discardableResult
    func close(restoreKeyboard: Bool = true) -> Bool {
        guard isOpen else { return false }
        let had = terminalHadKeyboard
        isOpen = false
        terminalHadKeyboard = false
        keyboard?.holdTerminalKeyboard(false)
        // The terminal first (it takes the keyboard from the field, so it stays up), at
        // its prompt: typing where you can't see it is no use. A keyboard that was down
        // leaves the screen where the find left it, for reading on.
        if restoreKeyboard && had {
            keyboard?.giveTerminalKeyboard()
            viewport?.scrollToLiveScreen()
        }
        fieldFocused = false
        stopWork()
        worker.discard(generation: generation)
        matches = []
        truncated = false
        current = nil
        status = .idle
        viewport?.clearHighlights()
        return had
    }

    /// The session's keyboard key while the bar is open: the field's keyboard.
    func toggleFieldFocus() {
        fieldFocused.toggle()
    }

    // MARK: Matches

    func next() { step(by: 1) }
    func previous() { step(by: -1) }

    /// Return in the field: one match up (older), as reading back.
    func submit() { step(by: -1) }

    private func step(by delta: Int) {
        guard !matches.isEmpty else { return }
        if let current {
            self.current = (current + delta + matches.count) % matches.count
        } else {
            self.current = pickNearScreen()
        }
        showHighlights()
        if let current { viewport?.reveal(matches[current]) }
    }

    /// "3 of 17", "No matches", or why there are none.
    var countText: String? {
        guard !query.isEmpty else { return nil }
        switch status {
        case .idle: return nil
        case .invalidPattern: return "Bad pattern"
        case .tooSlow: return "Too slow"
        case .searching where matches.isEmpty: return "…"
        case .searching, .done:
            guard !matches.isEmpty else { return "No matches" }
            let total = "\(matches.count)" + (truncated ? "+" : "")
            return "\((current ?? 0) + 1) of \(total)"
        }
    }

    /// For VoiceOver.
    var spokenCount: String {
        guard let text = countText else { return "" }
        return matches.isEmpty ? text : text + (matches.count == 1 && !truncated ? " match" : " matches")
    }

    // MARK: Output

    /// The terminal drew new output (or was resized). While the bar is open with a
    /// query, search again soon; otherwise just remember the copy is out of date.
    func contentChanged() {
        indexStale = true
        guard isOpen, !query.isEmpty else { return }
        guard pendingRefresh == nil else { return }
        pendingRefresh = scheduler.after(contentDelay) { [weak self] in
            guard let self else { return }
            self.pendingRefresh = nil
            self.start(refresh: true, pick: .keep)
        }
    }

    // MARK: Searching

    private func queryChanged() {
        guard isOpen else { return }
        if query.isEmpty {
            stopWork()
            matches = []
            truncated = false
            current = nil
            status = .idle
            viewport?.clearHighlights()
            return
        }
        searchSoon(delay: queryDelay, refresh: indexStale, pick: .nearScreen)
    }

    private func searchSoon(delay: TimeInterval, refresh: Bool, pick: Pick) {
        pendingSearch?.cancel()
        if status == .idle || status == .invalidPattern || status == .tooSlow { status = .searching }
        let refresh = refresh || indexStale
        pendingSearch = scheduler.after(delay) { [weak self] in
            guard let self else { return }
            self.pendingSearch = nil
            self.start(refresh: refresh, pick: pick)
        }
    }

    private func start(refresh: Bool, pick: Pick) {
        guard isOpen, !query.isEmpty else { return }
        let refresh = refresh || indexStale
        if running {
            // One at a time: the newest request runs when this one is done. A changed
            // query outranks more output.
            let merged: Pick = (rerun?.pick == .nearScreen || pick == .nearScreen) ? .nearScreen : .keep
            rerun = (refresh || (rerun?.refresh ?? false), merged)
            return
        }
        generation += 1
        let generation = generation
        running = true
        if refresh {
            indexStale = false
            pendingRefresh?.cancel()
            pendingRefresh = nil
        }
        if status != .done || pick == .nearScreen { status = .searching }
        let query = query
        let deliver = deliver
        // More output that turns out to be the same text (a redraw) needs no new search.
        let skip = pick == .keep && refresh && shownQuery == query
        worker.run(generation: generation, refresh: refresh, query: query, skipIfUnchanged: skip) { [weak self] outcome in
            deliver { self?.finished(outcome, query: query, pick: pick) }
        }
    }

    private func finished(_ outcome: FindWorker.Outcome, query: FindQuery, pick: Pick) {
        running = false
        // Abandoned runs may not have brought the copy up to date.
        if outcome.result == nil, !outcome.unchanged { indexStale = true }
        if outcome.unchanged { lastOutcome = outcome }
        if let result = outcome.result, outcome.generation == generation, isOpen, query == self.query {
            lastOutcome = outcome
            shownQuery = query
            apply(result, pick: pick)
            #if DEBUG
            if FindTiming.logs {
                NSLog("Clack find: %d rows copied in %.1f ms; %d lines searched in %.1f ms; %d matches",
                      outcome.copiedRows, outcome.refreshSeconds * 1000, outcome.lineCount,
                      outcome.searchSeconds * 1000, matches.count)
            }
            #endif
        }
        if let rerun {
            self.rerun = nil
            start(refresh: rerun.refresh, pick: rerun.pick)
        }
    }

    private func apply(_ result: Result<FindMatcher.Result, FindMatcher.Failure>, pick: Pick) {
        switch result {
        case .failure(let failure):
            matches = []
            truncated = false
            current = nil
            status = failure == .invalidPattern ? .invalidPattern : .tooSlow
            viewport?.clearHighlights()
        case .success(let result):
            let previous = current.map { matches[$0] }
            matches = result.matches
            truncated = result.truncated
            status = .done
            switch pick {
            case .keep:
                current = Self.keep(previous, in: result.matches) ?? (result.matches.isEmpty ? nil : pickNearScreen())
                showHighlights()
            case .nearScreen:
                current = pickNearScreen()
                showHighlights()
                if let current { viewport?.reveal(matches[current]) }
            }
        }
    }

    /// The match that was current, if still there; else the first one after where it
    /// was; else the last one.
    static func keep(_ previous: FindMatch?, in matches: [FindMatch]) -> Int? {
        guard let previous, !matches.isEmpty else { return nil }
        if let same = matches.firstIndex(of: previous) { return same }
        if let same = matches.firstIndex(where: { $0.start == previous.start }) { return same }
        return matches.firstIndex { $0.start > previous.start } ?? matches.count - 1
    }

    /// The bottom-most match on screen; else the nearest above the screen; else the
    /// first below it.
    private func pickNearScreen() -> Int? {
        Self.pick(in: matches, visible: viewport?.visibleRows())
    }

    static func pick(in matches: [FindMatch], visible: ClosedRange<Int>?) -> Int? {
        guard !matches.isEmpty else { return nil }
        guard let visible else { return matches.count - 1 }
        if let onScreen = matches.lastIndex(where: { visible.contains($0.start.row) }) { return onScreen }
        if let above = matches.lastIndex(where: { $0.start.row < visible.lowerBound }) { return above }
        return matches.firstIndex { $0.start.row > visible.upperBound } ?? matches.count - 1
    }

    private func showHighlights() {
        viewport?.show(matches, current: current)
    }

    private func stopWork() {
        shownQuery = nil
        generation += 1
        pendingSearch?.cancel()
        pendingSearch = nil
        pendingRefresh?.cancel()
        pendingRefresh = nil
        rerun = nil
    }
}

/// `FindScheduler` on the main queue.
struct MainQueueScheduler: FindScheduler {
    final class Work: FindScheduledWork {
        let item: DispatchWorkItem
        init(_ item: DispatchWorkItem) { self.item = item }
        func cancel() { item.cancel() }
    }

    func after(_ delay: TimeInterval, _ work: @escaping @MainActor () -> Void) -> FindScheduledWork {
        let item = DispatchWorkItem { MainActor.assumeIsolated { work() } }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
        return Work(item)
    }
}

#if DEBUG
enum FindTiming {
    /// -debugFindTiming YES: log how long each refresh and search took.
    static var logs: Bool { UserDefaults.standard.bool(forKey: "debugFindTiming") }
}
#endif
