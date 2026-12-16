import ClackSSH
import ClackTransport
import Foundation

/// One reader demultiplexes control replies and events. Calls can overlap,
/// and a dropped connection also dismisses a pending pane picker.
actor RexControl {
    private typealias Object = [String: Any]
    private static let malformed = TransportError.connectFailed("Unexpected reply from Rex. This build supports API revision 31.")
    private let connection: SSHExecConnection
    private let socket: RexSocket
    private var replies = [String: AsyncThrowingStream<Data, Error>.Continuation]()
    private var failure: Error?
    private var exited = false

    private let picker = AsyncStream<[RexSession]>.makeStream(bufferingPolicy: .bufferingNewest(1))
    private nonisolated let reports = AsyncStream<RexProgramStatus?>.makeStream(bufferingPolicy: .bufferingNewest(1))
    nonisolated var statusUpdates: AsyncStream<RexProgramStatus?> { reports.stream }
    private var watched = [String: RexPane]()
    private var pending = Set<String>()
    private var statusTask: Task<Void, Never>?
    private enum PickerState { case ready, loading, closed }
    private var pickerState = PickerState.ready

    /// The data and control sockets can finish in either order. If data
    /// finished first, check that the shell really exited before surfacing a
    /// link failure. The view also gives earlier control events time to arrive.
    func endReason(_ fallback: Error?) async -> Error? {
        if !exited, failure == nil, let owned,
           let view = try? await call("session.view", ["session_id": owned.session]),
           let panes = try? Self.panes(in: view), !panes.contains(where: { $0.id == owned.block }) {
            exited = true
        }
        if exited { return nil }
        return failure ?? fallback ?? TransportError.connectionLost("The Rex terminal stream ended.")
    }

    private var choice: Task<RexSelection, Error>?
    private var directory = [RexSession]()
    private var owned: (session: String, block: String, client: String)?

    init(connection: SSHExecConnection, socket: RexSocket) {
        self.connection = connection
        self.socket = socket
    }

    func start() async throws {
        Task { [weak self, socket] in
            do {
                for try await message in socket.messages {
                    guard let self else { return }
                    try await self.receive(message)
                }
                throw TransportError.connectionLost("The Rex server disconnected.")
            } catch {
                await self?.stop(error)
            }
        }
        let welcome = try await exchange(id: "", message: [
            "type": "hello", "api_revision": 31, "api_min_revision": 31,
            "client": ["kind": "app", "platform": "ios", "name": "Clack",
                       "version": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1"]
        ])
        guard welcome["type"] as? String == "welcome", welcome["api_revision"] as? Int == 31 else {
            throw Self.malformed
        }
    }

    private func receive(_ data: Data) throws {
        guard let message = try JSONSerialization.jsonObject(with: data) as? Object else { throw Self.malformed }
        switch message["type"] as? String {
        case "event":
            guard let envelope = message["payload"] as? Object,
                  envelope["type"] as? String == "session_event",
                  let session = envelope["payload"] as? Object,
                  let event = session["event"] as? Object, let payload = event["payload"] as? Object,
                  let sessionID = session["session_id"] as? String, let block = payload["block_id"] as? String else { return }
            if event["type"] as? String == "block_event" {
                if payload["creator_name"] as? String == "com.superlogical.terminal",
                   let name = payload["name"] as? String,
                   name == "program_status_changed" || name == "program_status_removed",
                   watched[block]?.sessionID == sessionID {
                    pending.insert(block)
                    scheduleStatus()
                }
                return
            }
            guard let owned, owned.session == sessionID, owned.block == block else { return }
            switch event["type"] as? String {
            case "block_owner_changed" where payload["owner"] as? String != owned.client:
                throw TransportError.connectionLost("Another client took control of this Rex pane.")
            case "block_closed":
                exited = true
                finishReports()
                // Allow the last bytes on the data channel to drain. A server
                // that leaves it open must not strand the terminal on screen.
                Task { [weak self] in
                    try? await Task.sleep(for: .seconds(2))
                    self?.connection.close()
                }
            default: break
            }
        case "welcome", "response", "error":
            let id = message["id"] as? String ?? ""
            // A preview or refresh can be cancelled while its reply is in
            // flight. Never tear down the next pane for a late response.
            guard let response = replies.removeValue(forKey: id) else {
                if !id.isEmpty { return }
                throw Self.malformed
            }
            response.yield(data)
            response.finish()
        default: throw Self.malformed
        }
    }

    private func stop(_ error: Error) {
        guard failure == nil else { return }
        failure = error
        finishReports()
        choice?.cancel()
        for response in replies.values { response.finish(throwing: error) }
        replies.removeAll()
        connection.close()
    }

    private func exchange(id: String, message: Object) async throws -> Object {
        if let failure { throw failure }
        try Task.checkCancellation()
        let data = try JSONSerialization.data(withJSONObject: message)
        let (stream, response) = AsyncThrowingStream<Data, Error>.makeStream()
        replies[id] = response
        let optionalReport = message["method"] as? String == "com.superlogical.terminal.program_status"
        let timeout = Task {
            try await Task.sleep(for: .seconds(15))
            guard replies[id] != nil else { return }
            let error = TransportError.connectionLost("Rex didn’t respond within 15 seconds.")
            // Optional program metadata must not cost the user a live shell.
            if optionalReport {
                replies.removeValue(forKey: id)?.finish(throwing: error)
            } else { stop(error) }
        }
        defer { timeout.cancel(); replies[id] = nil }
        try await socket.send(data)
        var iterator = stream.makeAsyncIterator()
        guard let reply = try await iterator.next(),
              let object = try JSONSerialization.jsonObject(with: reply) as? Object else { throw Self.malformed }
        if let error = object["error"] as? Object {
            let reason = (error["message"] as? String ?? "The server rejected the request.").rexLabel
            throw TransportError.connectFailed("Rex returned an error. \(reason)")
        }
        return object
    }

    private func call(_ method: String, _ payload: Object) async throws -> Object {
        let id = UUID().uuidString
        let reply = try await exchange(id: id, message: [
            "type": "request", "id": id, "method": method, "payload": payload
        ])
        guard let result = reply["payload"] as? Object else { throw Self.malformed }
        return result
    }

    /// Only enumerate the terminal creator's blocks. A Rex window can also
    /// contain other types that have no terminal stream.
    static func panes(in view: [String: Any]) throws -> [RexPane] {
        guard let sessionID = view["session_id"] as? String, let session = view["label"] as? String else {
            throw malformed
        }
        var result = [RexPane]()
        var seen = Set<String>()
        for window in view["windows"] as? [Object] ?? [] {
            for layer in window["layers"] as? [Object] ?? [] {
                for block in layer["blocks"] as? [Object] ?? [] {
                    guard block["creator_name"] as? String == "com.superlogical.terminal",
                          let id = block["block_id"] as? String, seen.insert(id).inserted else { continue }
                    result.append(RexPane(sessionID: sessionID, session: session.rexLabel,
                                          window: (window["label"] as? String ?? "Window").rexLabel, id: id,
                                          label: (block["label"] as? String ?? "Terminal").rexLabel,
                                          owner: block["owner"] as? String))
                }
            }
        }
        return result
    }

    private func sessionIDs() async throws -> [String] {
        // A passive subscription includes status changes while browsing.
        // Never widen the scope again for a late reply from a closed picker.
        guard pickerState == .loading else { throw TransportError.closed }
        let reply = try await call("session.attach_all", ["event_scope": "all"])
        if reply["sessions"] is NSNull { return [] }
        guard let list = reply["sessions"] as? [Object] else { throw Self.malformed }
        var seen = Set<String>()
        return try list.compactMap { item in
            guard let id = item["session_id"] as? String, !id.isEmpty else { throw Self.malformed }
            return seen.insert(id).inserted ? id : nil
        }
    }

    private func view(_ id: String) async throws -> RexSession? {
        let view: Object
        do {
            view = try await call("session.view", ["session_id": id])
        } catch {
            // The session may have been deleted between list and view.
            if let current = try? await sessionIDs(), !current.contains(id) { return nil }
            throw error
        }
        guard view["session_id"] as? String == id, let name = view["label"] as? String else { throw Self.malformed }
        return RexSession(id: id, name: name.rexLabel, panes: try Self.panes(in: view))
    }

    /// Pipeline independent calls on a high-latency link. Preserve Rex's own
    /// session and window order, including sessions with no terminals left.
    private func list() async throws -> [RexSession] {
        guard pickerState == .ready else { throw TransportError.closed }
        pickerState = .loading
        var updatingReports = false
        defer {
            if pickerState == .loading {
                pickerState = .ready
                if updatingReports {
                    // A cancelled pull-to-refresh leaves the previous list visible.
                    watch(directory.flatMap(\.panes))
                    pending.formUnion(watched.keys)
                }
                scheduleStatus()
            }
        }
        let ids = try await sessionIDs()
        var sessions = [RexSession]()
        for batch in stride(from: 0, to: ids.count, by: 8) {
            try Task.checkCancellation()
            let range = batch..<min(batch + 8, ids.count)
            try await withThrowingTaskGroup(of: (Int, RexSession?).self) { group in
                for i in range {
                    let id = ids[i]
                    group.addTask { (i, try await self.view(id)) }
                }
                var views = [Int: RexSession]()
                for try await (i, view) in group { views[i] = view }
                sessions += range.compactMap { views[$0] }
            }
        }
        // Observe before the first read. Even a report that changes while its
        // reply is in flight will then get a fresh read after the list loads.
        try Task.checkCancellation()
        if let failure { throw failure }
        guard pickerState == .loading else { throw TransportError.closed }
        updatingReports = true
        watch(sessions.flatMap(\.panes))
        let positions = sessions.indices.flatMap { i in sessions[i].panes.indices.map { (i, $0) } }
        for batch in stride(from: 0, to: positions.count, by: 4) {
            try Task.checkCancellation()
            await withTaskGroup(of: (Int, Int, RexPane).self) { group in
                for (i, j) in positions.dropFirst(batch).prefix(4) {
                    let pane = sessions[i].panes[j]
                    group.addTask { (i, j, await self.details(pane)) }
                }
                for await (i, j, pane) in group { sessions[i].panes[j] = pane }
            }
        }
        try Task.checkCancellation()
        if let failure { throw failure }
        guard pickerState == .loading else { throw TransportError.closed }
        updatingReports = false
        directory = sessions
        if choice != nil { picker.continuation.yield(sessions) }
        return sessions
    }

    private func terminal(_ method: String, _ pane: RexPane, args: Object = [:]) async throws -> Object {
        var payload: Object = pane.target
        payload["args"] = args
        return try await call("com.superlogical.terminal." + method, payload)
    }

    private func details(_ pane: RexPane) async -> RexPane {
        async let status = status(pane)
        var enriched = pane
        if let process = try? await terminal("process", pane) {
            let info = Self.processInfo(process)
            enriched.process = info.name
            enriched.folder = info.folder
        }
        enriched.status = await status
        return enriched
    }

    /// Never keep arguments, the full path or a process ID in the directory.
    static func processInfo(_ reply: [String: Any]) -> (name: String?, folder: String?) {
        let program = reply["foreground"] as? Object ?? reply["child"] as? Object
        let name = (program?["name"] as? String)?.rexLabel
        guard let cwd = directoryPath(reply) else { return (name, nil) }
        if cwd == reply["home"] as? String { return (name, "~") }
        return (name, (cwd as NSString).lastPathComponent.rexLabel)
    }

    /// Rex reports a filesystem path, not an OSC 7 URL. A percent sign is
    /// literal. Only the live Files request needs the full path.
    static func directoryPath(_ reply: [String: Any]) -> String? {
        let active = reply["foreground"] as? Object ?? reply["child"] as? Object
        guard let path = active?["cwd"] as? String, path.hasPrefix("/"), path.utf8.count <= 4096,
              path.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        return path
    }

    func workingDirectory(_ pane: RexPane) async -> String? {
        guard let owned, owned.block == pane.id, !exited,
              let info = try? await terminal("process", pane) else { return nil }
        return Self.directoryPath(info)
    }

    // Each block ID is unique on the server. Only accept reports for a
    // listed block in its own session, then for the attached pane alone.
    private func watch(_ panes: [RexPane]) {
        statusTask?.cancel()
        statusTask = nil
        pending.removeAll()
        watched.removeAll()
        for pane in panes { watched[pane.id] = pane }
    }

    private func closePicker() {
        pickerState = .closed
        watch([])
        picker.continuation.finish()
    }

    private func finishReports() {
        closePicker()
        reports.continuation.finish()
    }

    /// A block event changes one record. Ask Rex for the current set to
    /// resolve multiple workers, inherited app names and cascading clears.
    /// Coalesce bursts and bound queued work to one entry per watched pane.
    private func scheduleStatus() {
        guard pickerState != .loading, !pending.isEmpty, statusTask == nil else { return }
        statusTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
            await self?.refreshStatus()
        }
    }

    private func refreshStatus() async {
        let panes = pending.compactMap { watched[$0] }
        pending.removeAll()
        // Interactive connections watch one pane. In a busy directory,
        // pipeline a few independent reads, as on initial load.
        if let owned, let pane = panes.first, pane.id == owned.block {
            let latest = await status(pane)
            guard !Task.isCancelled else { return }
            reports.continuation.yield(latest)
        } else {
            for start in stride(from: 0, to: panes.count, by: 4) {
                let batch = panes.dropFirst(start).prefix(4)
                var changed = false
                await withTaskGroup(of: (RexPane, RexProgramStatus?).self) { group in
                    for pane in batch { group.addTask { (pane, await self.status(pane)) } }
                    for await (pane, latest) in group {
                        guard !Task.isCancelled else { return }
                        guard let i = directory.firstIndex(where: { $0.id == pane.sessionID }),
                              let j = directory[i].panes.firstIndex(where: { $0.id == pane.id }),
                              directory[i].panes[j].status != latest else { continue }
                        directory[i].panes[j].status = latest
                        changed = true
                    }
                }
                guard !Task.isCancelled else { return }
                if changed { picker.continuation.yield(directory) }
            }
        }
        statusTask = nil
        scheduleStatus()
    }

    private func status(_ pane: RexPane) async -> RexProgramStatus? {
        guard let reply = try? await terminal("program_status", pane),
              let records = reply["records"] as? [Object] else { return nil }
        return Self.programStatus(records)
    }

    static func programStatus(_ records: [[String: Any]]) -> RexProgramStatus? {
        for state in RexProgramStatus.State.allCases {
            for report in records where report["state"] as? String == state.rawValue {
                // Keep free text out of native prompts and discard malformed
                // reports. The terminal is where the user reads and answers.
                let title = report["title"] as? String ?? ""
                let message = report["msg"] as? String ?? ""
                guard title.utf8.count <= 192, message.utf8.count <= 2048,
                      [title, message].allSatisfy({ $0.rangeOfCharacter(from: .controlCharacters) == nil }) else { continue }
                let name = [title, report["effective_app"] as? String, report["app"] as? String]
                    .compactMap { $0?.rexLabel }.first { !$0.isEmpty }
                let progress = (report["progress"] as? Int).flatMap {
                    (state == .working || state == .blocked) && (0...100).contains($0) ? $0 : nil
                }
                let kind = state == .blocked ? (report["kind"] as? String).flatMap(RexProgramStatus.Kind.init) : nil
                return RexProgramStatus(state: state, title: name, progress: progress, kind: kind)
            }
        }
        return nil
    }

    /// An update under the user's finger must not invalidate their preview
    /// or tap. Still require the same pane and the same confirmed owner.
    private func contains(_ pane: RexPane) -> Bool {
        directory.contains { session in
            session.id == pane.sessionID && session.panes.contains { $0.id == pane.id && $0.owner == pane.owner }
        }
    }

    /// Plain text only. Fetch the tail directly when the screen and scrollback
    /// exceed the first reply. At worst one byte expands to six in JSON.
    private func preview(_ pane: RexPane) async throws -> String {
        guard choice != nil, contains(pane) else { throw TransportError.closed }
        let budget = 8192
        let result = try await terminal("format", pane, args: [
            "format": "text", "trim": true, "unwrap": true, "max_bytes": budget
        ])
        guard let first = result["content"] as? String else { throw Self.malformed }
        guard let id = result["id"] as? Int else { return Self.tail(first) }
        guard id > 0, let total = result["total"] as? Int, total > 0 else { throw Self.malformed }
        let start = max(0, total - budget)
        let last = try await terminal("blob_read", pane, args: [
            "id": id, "offset": start, "max_bytes": budget * 6 + 24
        ])
        guard last["id"] as? Int == id, last["eof"] as? Bool == true,
              let text = last["data"] as? String else { throw Self.malformed }
        return Self.tail(text, partial: start != 0)
    }

    static func tail(_ text: String, partial: Bool = false) -> String {
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        while lines.last?.isEmpty == true { lines.removeLast() }
        // A byte offset can start inside a Unicode scalar or a wrapped line.
        if partial && lines.count > 1 { lines.removeFirst() }
        return lines.suffix(60).joined(separator: "\n")
    }

    func select(_ selector: @escaping RexSelector) async throws -> RexPane {
        let browser = RexBrowser(sessions: try await list(), reload: { [weak self] in
            guard let self else { throw TransportError.closed }
            return try await self.list()
        }, preview: { [weak self] pane in
            guard let self else { throw TransportError.closed }
            return try await self.preview(pane)
        }, updates: picker.stream)
        let task = Task { try await selector(browser) }
        choice = task
        defer { directory = [] }
        let result = await withTaskCancellationHandler {
            await task.result
        } onCancel: { task.cancel() }
        choice = nil
        closePicker()
        try Task.checkCancellation()
        if let failure { throw failure }
        switch try result.get() {
        case .attach(let pane):
            guard contains(pane) else { throw Self.malformed }
            return try await attach(sessionID: pane.sessionID, blockID: pane.id, confirmedOwner: pane.owner)
        case .create(let name):
            let shell: Object = ["window_label": "Shell", "layout": Self.shell]
            var args: Object = ["idempotency_key": UUID().uuidString, "initial_windows": [shell]]
            if !name.isEmpty { args["label"] = name }
            let created = try await call("session.create", args)
            guard let id = created["session_id"] as? String,
                  let windows = created["initial_windows"] as? [Object],
                  let block = (windows.first?["block_ids"] as? [String])?.first else { throw Self.malformed }
            return try await attach(sessionID: id, blockID: block, confirmedOwner: nil)
        case .newWindow(let id, let name):
            guard directory.contains(where: { $0.id == id }) else { throw Self.malformed }
            var args: Object = ["session_id": id, "idempotency_key": UUID().uuidString,
                                "layout": Self.shell, "focus": false]
            if !name.isEmpty { args["window_label"] = name }
            let created = try await call("session.new_window", args)
            guard let block = (created["block_ids"] as? [String])?.first else { throw Self.malformed }
            return try await attach(sessionID: id, blockID: block, confirmedOwner: nil)
        }
    }

    private static let shell = ["block": ["flavor": "com.superlogical.terminal.shell"]]

    private func attach(sessionID: String, blockID: String, confirmedOwner: String?) async throws -> RexPane {
        // Once the picker closes, stop receiving block events from unrelated
        // sessions. An interactive attachment always includes its own events.
        _ = try await call("session.attach_all", ["event_scope": "session"])
        let response = try await call("session.attach", ["session_id": sessionID])
        guard let client = response["client_id"] as? String,
              let view = response["view"] as? Object,
              view["session_id"] as? String == sessionID,
              var current = try Self.panes(in: view).first(where: { $0.id == blockID }),
              current.owner == nil || current.owner == confirmedOwner else {
            throw TransportError.connectFailed("The Rex pane changed. Reconnect and choose it again.")
        }
        // 'request' is atomic: never take an unconfirmed pane on a race.
        owned = (sessionID, blockID, client)
        let result = try await call("session.own_block", [
            "session_id": sessionID, "block_ids": [blockID], "mode": current.owner == nil ? "request" : "take"
        ])
        guard let blocks = result["blocks"] as? [Object],
              blocks.first?["block_id"] as? String == blockID, blocks.first?["owner"] as? String == client else {
            throw TransportError.connectFailed("Someone else started using this pane. Reconnect to choose again.")
        }
        // The server supplies the actual session/window names, including any
        // generated when the user left the name blank.
        current.owner = client
        watch([current])
        pending.insert(blockID)
        scheduleStatus()
        return current
    }

    func ticket(_ pane: RexPane) async throws -> Data {
        var target = pane.target
        target["data_ref_id"] = "terminal"
        target["subprotocol"] = RexSocket.Endpoint.terminal.name
        let result = try await call("data.connect", target)
        guard var text = result["ticket"] as? String else { throw Self.malformed }
        text = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while text.count % 4 != 0 { text.append("=") }
        guard let ticket = Data(base64Encoded: text), ticket.count == 16 else { throw Self.malformed }
        return ticket
    }

    func rename(_ pane: RexPane, to name: String) async throws -> RexPane {
        guard let owned, owned.block == pane.id, owned.session == pane.sessionID, !exited else {
            throw TransportError.closed
        }
        let label = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !label.isEmpty, label.unicodeScalars.count <= 128, label.rexLabel == label else {
            throw TransportError.connectFailed("Use a single line of up to 128 characters for the pane name.")
        }
        var args = pane.target
        args["label"] = label
        _ = try await call("session.set_block_label", args)
        var updated = pane
        updated.label = label
        return updated
    }

    func resize(_ pane: RexPane, to size: TerminalSize) async throws {
        var args: Object = pane.target
        args["args"] = ["columns": size.cols, "rows": size.rows]
        _ = try await call("com.superlogical.terminal.resize", args)
    }

    func write(_ pane: RexPane, text: String) async throws {
        var args: Object = pane.target
        args["args"] = ["data": text]
        let result = try await call("com.superlogical.terminal.write", args)
        guard result["bytes_written"] as? Int == text.utf8.count else {
            throw TransportError.connectionLost("Rex didn’t accept all of the input.")
        }
    }

    func detach(_ pane: RexPane) async {
        owned = nil
        finishReports()
        _ = try? await call("session.detach", ["session_id": pane.sessionID])
        connection.close()
    }
}
