import ClackRex
import ClackTransport
import SwiftUI

/// Reconnect or an explicit return only skips the picker for the same,
/// still unclaimed pane. A normal fresh login always shows the directory.
@MainActor
final class RexPrompter: ObservableObject {
    @Published private(set) var request: RexBrowser?
    @Published private(set) var listing: [RexSession]?
    var previous: RexPane?
    var returnTo: RexLocation?

    /// Local to this tab, only during an explicit retry. The draft can
    /// never be offered to a different shell, even if names match.
    private var retry: (location: RexLocation, text: String)?
    var retryingDraft: Bool { retry != nil }

    func keepForRetry(_ text: String) {
        guard !text.isEmpty, let location = previous.flatMap(RexLocation.init) else { return }
        retry = (location, text)
    }

    func recoverDraft(for pane: RexPane?) -> TerminalComposition? {
        guard let retry else { return nil }
        self.retry = nil
        guard pane.flatMap(RexLocation.init) == retry.location else { return nil }
        return TerminalComposition(text: retry.text, recovered: true)
    }
    private var pending: CheckedContinuation<RexSelection, Error>?
    private var generation = UUID()

    func choose(_ browser: RexBrowser) async throws -> RexSelection {
        try Task.checkCancellation()
        if let retry {
            guard let same = browser.panes.first(where: { RexLocation($0) == retry.location && $0.owner == nil }) else {
                throw TransportError.connectFailed("The Rex pane is missing or in use. Your draft is still on this device.")
            }
            return .attach(same)
        }
        if let expected = previous.flatMap(RexLocation.init) ?? returnTo,
           let same = browser.panes.first(where: { RexLocation($0) == expected && $0.owner == nil }) {
            return .attach(same)
        }
        cancel()
        let id = UUID()
        generation = id
        // Follow the request across changes of view or tab. The stream
        // includes manual refreshes in the same order as live reports.
        let reader = Task { [weak self] in
            guard let updates = browser.updates else { return }
            for await sessions in updates {
                guard !Task.isCancelled, let self, self.generation == id else { return }
                self.listing = sessions
            }
        }
        defer { reader.cancel() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                pending = continuation
                request = browser
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                if self?.generation == id { self?.cancel() }
            }
        }
    }

    func answer(_ selection: RexSelection) { finish(.success(selection)) }

    func cancel() { finish(.failure(CancellationError())) }

    private func finish(_ result: Result<RexSelection, Error>) {
        guard let pending else { return }
        generation = UUID()
        self.pending = nil
        request = nil
        listing = nil
        pending.resume(with: result)
    }
}
