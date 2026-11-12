import Foundation

/// Keeps a session's find index and runs its searches off the main thread, one at a
/// time, on a queue of its own. Each run is numbered; a newer request makes older runs
/// stop early and their outcome is dropped.
final class FindWorker: @unchecked Sendable {
    struct Outcome {
        var generation: Int
        /// nil: abandoned for a newer request, or nothing changed (`unchanged`).
        var result: Result<FindMatcher.Result, FindMatcher.Failure>?
        /// The refresh found the same text and the search was skipped: keep what is shown.
        var unchanged = false
        /// Rows copied out of the terminal for this run (0 without a refresh).
        var copiedRows: Int
        var lineCount: Int
        var refreshSeconds: Double
        var searchSeconds: Double
    }

    private let index: FindIndex
    private weak var source: FindSnapshotSource?
    /// Runs work in the background (tests: at once, on the calling thread).
    private let perform: (@escaping () -> Void) -> Void
    private let lock = NSLock()
    private var latest = 0

    init(source: FindSnapshotSource, chunk: Int = 256,
         perform: ((@escaping () -> Void) -> Void)? = nil) {
        self.source = source
        index = FindIndex(chunk: chunk)
        if let perform {
            self.perform = perform
        } else {
            let queue = DispatchQueue(label: "dev.ducktyping.clack.find", qos: .userInitiated)
            self.perform = { queue.async(execute: $0) }
        }
    }

    private func isStale(_ generation: Int) -> Bool {
        lock.withLock { latest != generation }
    }

    /// Searches for `query`, first bringing the index up to date with the terminal when
    /// `refresh` is set. `done` always gets an outcome, on the worker's queue.
    /// `skipIfUnchanged`: the last search was for the same query, so a refresh that finds
    /// the same text has nothing new to say.
    func run(generation: Int, refresh: Bool, query: FindQuery, skipIfUnchanged: Bool = false,
             done: @escaping (Outcome) -> Void) {
        lock.withLock { latest = max(latest, generation) }
        perform { [self] in
            func abandoned() -> Outcome {
                Outcome(generation: generation, result: nil, copiedRows: 0, lineCount: 0, refreshSeconds: 0, searchSeconds: 0)
            }
            guard !isStale(generation) else { return done(abandoned()) }
            let clock = ProcessInfo.processInfo
            let started = clock.systemUptime
            var copied = 0
            if refresh, let source {
                index.update(from: source)
                copied = index.lastCopied
                if skipIfUnchanged, !index.lastChanged {
                    var outcome = abandoned()
                    outcome.unchanged = true
                    outcome.copiedRows = copied
                    return done(outcome)
                }
            }
            let refreshed = clock.systemUptime
            guard !isStale(generation) else { return done(abandoned()) }
            let result: Result<FindMatcher.Result, FindMatcher.Failure>
            do {
                result = .success(try FindMatcher.search(index.lines, for: query) { [self] in self.isStale(generation) })
            } catch let failure as FindMatcher.Failure {
                result = .failure(failure)
            } catch {
                result = .failure(.invalidPattern)
            }
            guard !isStale(generation) else { return done(abandoned()) }
            done(Outcome(generation: generation, result: result, copiedRows: copied, lineCount: index.lines.count,
                         refreshSeconds: refreshed - started, searchSeconds: clock.systemUptime - refreshed))
        }
    }

    /// Stops any run and lets go of the copied text (the find bar closed).
    func discard(generation: Int) {
        lock.withLock { latest = max(latest, generation) }
        perform { [self] in index.reset() }
    }
}
