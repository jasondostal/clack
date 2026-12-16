import ClackSFTP
import QuickLook
import SwiftUI
import UniformTypeIdentifiers

/// A host's files over SFTP (from its host card, or from its live session): a panel in the app's style (X closes, one action on
/// the right), the folder path as keycaps, folders first, and transfers in a tray at
/// the bottom. Tapping a file downloads it and opens Quick Look; its menu also has
/// Save to Files and Share. The panel has its own SSH connection, closed with it.
struct FileBrowserView: View {
    @StateObject private var controller: FileBrowserController
    @Environment(\.dismiss) private var dismiss

    init(target: FilesTarget, handoff: FilesHandoff? = nil, locate: FileBrowserModel.DirectoryLookup? = nil) {
        _controller = StateObject(wrappedValue: FileBrowserController(target: target, handoff: handoff, locate: locate))
    }

    var body: some View {
        FileBrowserContent(controller: controller, model: controller.model,
                           hostKeyPrompter: controller.hostKeyPrompter,
                           credentialPrompter: controller.credentialPrompter,
                           progress: controller.progress) {
            Task { await controller.close() }
            dismiss()
        }
        .onDisappear { Task { await controller.close() } }
    }
}

private struct FileBrowserContent: View {
    let controller: FileBrowserController
    @ObservedObject var model: FileBrowserModel
    @ObservedObject var hostKeyPrompter: HostKeyPrompter
    @ObservedObject var credentialPrompter: CredentialPrompter
    @ObservedObject var progress: ConnectProgress
    let close: () -> Void

    @Environment(\.palette) private var p
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var confirmation: ConfirmationRequest?
    @State private var naming: NamingRequest?
    @FocusState private var searching: Bool
    @State private var importing = false
    @State private var started = false

    var body: some View {
        VStack(spacing: 0) {
            PanelHeader(title: controller.target.title, close: requestClose) {
                if model.phase == .ready {
                    HStack(spacing: 0) {
                        moreMenu
                        Button { importing = true } label: { Image(systemName: "arrow.up") }
                            .buttonStyle(IconButtonStyle(prominent: true))
                            .accessibilityLabel("Upload files")
                            .accessibilityHint("Pick files to copy into this folder")
                    }
                }
            }
            pathBar
            if model.phase == .ready && model.path != nil {
                HStack(spacing: Space.s) {
                    Image(systemName: "magnifyingglass").foregroundStyle(p.textSecondary.color)
                    TextField("Search this folder", text: $model.query,
                              prompt: Text("Search this folder").foregroundStyle(p.textTertiary.color))
                        .accessibilityLabel("Search this folder")
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .focused($searching)
                        .submitLabel(.search)
                    if !model.query.isEmpty {
                        Button { model.query = "" } label: {
                            Image(systemName: "xmark.circle.fill").frame(width: 44, height: 44)
                        }.accessibilityLabel("Clear search")
                    }
                }
                .foregroundStyle(p.text.color)
                .padding(.leading, Space.m)
                .frame(minHeight: 44)
                .background(p.raised.color, in: RoundedRectangle(cornerRadius: Radius.control))
                .padding(.horizontal, Space.gutter)
                .padding(.vertical, Space.xs)
                .onChange(of: model.path) { _, _ in searching = false }
            }
            ScrollView {
                VStack(alignment: .leading, spacing: Space.l) {
                    if let notice = model.notice { NoticeCard(notice: notice) { model.notice = nil } }
                    content
                }
                .padding(.horizontal, Space.gutter)
                .padding(.top, Space.s)
                .padding(.bottom, Space.xxl)
                .frame(maxWidth: 640)
                .frame(maxWidth: .infinity)
                .animation(Motion.animation(reduceMotion: reduceMotion), value: model.notice?.id)
            }
            .id(model.path)
            .scrollDismissesKeyboard(.interactively)
            .refreshable { await model.refresh() }
            .scrollBounceBehavior(.basedOnSize)
        }
        .canvasBackground()
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if !model.transfers.isEmpty {
                TransferTray(transfers: model.transfers, cancel: model.cancel, clear: model.clearFinishedTransfers)
            }
        }
        .overlay { prompts }
        .confirmationPanel($confirmation)
        .fileImporter(isPresented: $importing, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            if case .success(let urls) = result, !urls.isEmpty { upload(urls) }
        }
        .sheet(item: $model.handoff) { handoff in
            HandoffSheet(handoff: handoff) { model.handoff = nil }
                .ignoresSafeArea()
        }
        .interactiveDismissDisabled(!model.activeTransfers.isEmpty)
        .task {
            guard !started else { return }
            started = true
            await model.start(locate: controller.locate)
            #if DEBUG
            await applyDebugOptions()
            #endif
        }
    }

    // MARK: Header

    private var moreMenu: some View {
        Menu {
            Button { naming = NamingRequest(kind: .newFolder) } label: { Label("New folder", systemImage: "folder.badge.plus") }
            Button { importing = true } label: { Label("Upload files", systemImage: "arrow.up.doc") }
            Divider()
            Toggle(isOn: $model.showHidden) { Label("Show hidden files", systemImage: "eye") }
            Button { Task { await model.refresh() } } label: { Label("Refresh", systemImage: "arrow.clockwise") }
        } label: {
            Image(systemName: "ellipsis")
        }
        .buttonStyle(IconButtonStyle())
        .accessibilityLabel("More")
        .accessibilityHint("New folder, upload, hidden files and refresh")
    }

    /// Up, then the path as small keycaps; the current folder is lit.
    @ViewBuilder private var pathBar: some View {
        if model.path != nil {
            HStack(spacing: Space.xs) {
                Button { Task { await model.goUp() } } label: { Image(systemName: "arrow.up.left") }
                    .buttonStyle(IconButtonStyle())
                    .disabled(!model.canGoUp || model.phase != .ready)
                    .opacity(model.canGoUp ? 1 : 0.4)
                    .accessibilityLabel("Up one folder")
                Breadcrumbs(crumbs: model.breadcrumbs) { path in Task { await model.navigate(to: path) } }
                    .disabled(model.phase != .ready)
            }
            .padding(.leading, Space.s)
            .padding(.bottom, Space.xs)
            // Like the header: it stops growing before the path would be one huge word.
            .dynamicTypeSize(...DynamicTypeSize.xxLarge)
        }
    }

    // MARK: Content

    @ViewBuilder private var content: some View {
        switch model.phase {
        case .connecting:
            ConnectingFilesCard(endpoint: controller.target.endpoint, step: progress.step)
        case .failed(let message):
            ProblemCard(symbol: "bolt.horizontal.circle", title: "Couldn't open files", message: message,
                        actionTitle: "Try again") { Task { await model.reconnect() } }
        case .lost(let message):
            ProblemCard(symbol: "wifi.exclamationmark", title: "Connection lost", message: message,
                        actionTitle: "Reconnect") { Task { await model.reconnect() } }
            if !model.entries.isEmpty { listing.opacity(0.45).allowsHitTesting(false) }
        case .ready:
            listing
        }
    }

    @ViewBuilder private var listing: some View {
        let visible = model.visibleEntries
        if model.path == nil {
            EmptyView()
        } else if visible.isEmpty {
            if model.isLoading {
                ProgressView().tint(p.accent.color).frame(maxWidth: .infinity).padding(.vertical, Space.xxl)
            } else if !model.query.isEmpty {
                EmptyCard(symbol: "magnifyingglass", title: "No matches in this folder",
                          message: "Try part of a filename or clear the search.")
            } else {
                EmptyCard(symbol: "folder", title: "This folder is empty",
                          message: model.hiddenCount > 0
                              ? "\(model.hiddenCount) hidden item\(model.hiddenCount == 1 ? "" : "s"). Tap below to show them."
                              : "Upload files here with the arrow, or make a folder from the menu.")
            }
        } else {
            LazyVStack(spacing: 0) {
                ForEach(Array(visible.enumerated()), id: \.element.id) { index, entry in
                    if index > 0 { CardDivider() }
                    FileRow(entry: entry, isFolder: model.isFolder(entry),
                            open: { Task { await model.open(entry) } },
                            download: { purpose in model.download(entry, for: purpose) },
                            rename: { naming = NamingRequest(kind: .rename(entry)) },
                            delete: { confirmDelete(entry) })
                }
            }
            .cardBackground()
            .overlay(alignment: .top) {
                if model.isLoading {
                    ProgressView().tint(p.accent.color).padding(.top, -Space.xl)
                }
            }
        }
        if model.hiddenCount > 0, model.path != nil {
            Button { model.showHidden.toggle() } label: {
                Label(model.showHidden ? "Hide \(model.hiddenCount) hidden item\(model.hiddenCount == 1 ? "" : "s")"
                                       : "Show \(model.hiddenCount) hidden item\(model.hiddenCount == 1 ? "" : "s")",
                      systemImage: model.showHidden ? "eye.slash" : "eye")
                    .labelStyle(TightLabelStyle())
                    .font(.footnote)
                    .foregroundStyle(p.textSecondary.color)
                    .frame(minHeight: 44)
            }
            .buttonStyle(PressDimStyle())
        }
    }

    // MARK: Overlays

    @ViewBuilder private var prompts: some View {
        if let request = hostKeyPrompter.request {
            HostKeyPromptView(request: request) { hostKeyPrompter.answer($0) }
                .id(request.id)
        } else if let request = credentialPrompter.request {
            CredentialPromptView(request: request) { credentialPrompter.answer($0) }
                .id(request.id)
        } else if let request = naming {
            NameCard(request: request, problem: { name in
                model.nameProblem(name, excluding: request.currentName)
            }, cancel: { naming = nil }) { name in
                naming = nil
                Task {
                    switch request.kind {
                    case .newFolder: await model.makeFolder(named: name)
                    case .rename(let entry): await model.rename(entry, to: name)
                    }
                }
            }
            .id(request.id)
        }
    }

    // MARK: Actions

    private func requestClose() {
        let running = model.activeTransfers.count
        guard running > 0 else { return close() }
        confirmation = ConfirmationRequest(
            title: running == 1 ? "Stop the transfer?" : "Stop \(running) transfers?",
            message: "Closing ends the file connection. Unfinished uploads are removed from the server; unfinished downloads are discarded.",
            detail: model.activeTransfers.map(\.name), detailLineLimit: 1,
            confirmTitle: "Stop and close", confirmSymbol: "xmark", destructive: true,
            cancelTitle: "Keep going",
            confirm: { model.cancelAllTransfers(); close() })
    }

    private func confirmDelete(_ entry: RemoteFileEntry) {
        let folder = entry.kind == .directory
        confirmation = ConfirmationRequest(
            title: "Delete \u{201C}\(entry.name)\u{201D}?",
            message: folder ? "The folder and everything inside it are deleted from the server. This can't be undone."
                            : "It's deleted from the server. This can't be undone.",
            detail: [entry.path], detailLineLimit: 2,
            confirmTitle: "Delete", confirmSymbol: "trash", destructive: true,
            confirm: { Task { await model.delete(entry) } })
    }

    private func upload(_ urls: [URL]) {
        let conflicts = model.conflicts(for: urls)
        guard !conflicts.isEmpty else {
            model.upload(urls)
            return
        }
        confirmation = ConfirmationRequest(
            title: conflicts.count == 1 ? "Replace \u{201C}\(conflicts[0])\u{201D}?" : "Replace \(conflicts.count) files?",
            message: "Files with these names are already in this folder. Uploading replaces them.",
            detailCaption: conflicts.count == 1 ? "Replaced" : "Replaced files",
            detail: conflicts, detailLineLimit: 1,
            confirmTitle: "Replace", confirmSymbol: "arrow.up.doc",
            confirm: { model.upload(urls, replacing: Set(conflicts)) })
    }

    #if DEBUG
    /// -debugFilesPath, -debugFilesHidden, -debugFilesTransfer, -debugFilesNewFolder,
    /// -debugFilesDelete, -debugFilesNotice (see LaunchOptions).
    private func applyDebugOptions() async {
        if LaunchOptions.filesHidden { model.showHidden = true }
        if let path = LaunchOptions.filesPath { await model.navigate(to: path) }
        if LaunchOptions.filesTransfer {
            // Kept, not handed off: the big one is still running at screenshot time,
            // the small one is done.
            for name in ["home-2026-11-01.tar.gz", "db-dump.sql.gz"] {
                if let entry = model.entries.first(where: { $0.name == name }) { model.download(entry, for: nil) }
            }
        }
        if LaunchOptions.filesNewFolder { naming = NamingRequest(kind: .newFolder) }
        if let name = LaunchOptions.filesDelete, let entry = model.entries.first(where: { $0.name == name }) {
            try? await Task.sleep(nanoseconds: 400_000_000)
            confirmDelete(entry)
        }
        if LaunchOptions.filesNotice {
            await model.navigate(to: RemotePath.join(model.path ?? "/", "locked"))
        }
    }
    #endif
}

// MARK: - Path

private struct Breadcrumbs: View {
    let crumbs: [(name: String, path: String)]
    let go: (String) -> Void
    @Environment(\.palette) private var p

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: Space.xs) {
                    ForEach(Array(crumbs.enumerated()), id: \.element.path) { index, crumb in
                        if index > 0 {
                            Image(systemName: "chevron.compact.right")
                                .font(.caption.weight(.bold))
                                .foregroundStyle(p.textTertiary.color)
                                .accessibilityHidden(true)
                        }
                        let current = index == crumbs.count - 1
                        Button { if !current { go(crumb.path) } } label: {
                            Text(verbatim: crumb.name)
                                .font(Typeface.mono(13, current ? .semibold : .medium, relativeTo: .footnote))
                                .foregroundStyle(current ? p.text.color : p.textSecondary.color)
                                .lineLimit(1)
                                .padding(.horizontal, Space.s)
                                .frame(minHeight: 30)
                                .background(RoundedRectangle(cornerRadius: Radius.badge + 2, style: .continuous)
                                    .fill(current ? p.raised.color : p.surface.color))
                                .overlay(RoundedRectangle(cornerRadius: Radius.badge + 2, style: .continuous)
                                    .strokeBorder(current ? p.accent.color.opacity(0.8) : p.stroke.color, lineWidth: 1))
                                .padding(.vertical, 7)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(PressDimStyle())
                        .id(crumb.path)
                        .accessibilityLabel(crumb.path)
                        .accessibilityHint(current ? "Current folder" : "Opens this folder")
                        .accessibilityAddTraits(current ? .isSelected : [])
                    }
                }
                .padding(.trailing, Space.gutter)
            }
            .onAppear { proxy.scrollTo(crumbs.last?.path, anchor: .trailing) }
            .onChange(of: crumbs.last?.path) { _, last in proxy.scrollTo(last, anchor: .trailing) }
        }
    }
}

// MARK: - Rows

private struct FileRow: View {
    let entry: RemoteFileEntry
    let isFolder: Bool
    let open: () -> Void
    let download: (DownloadPurpose) -> Void
    let rename: () -> Void
    let delete: () -> Void
    @Environment(\.palette) private var p
    @Environment(\.dynamicTypeSize) private var typeSize

    private var symbol: String {
        switch entry.kind {
        case .directory: return "folder.fill"
        case .symlink: return "link"
        case .other: return "questionmark.square.dashed"
        case .file: return FileSymbols.symbol(for: entry.name)
        }
    }

    private var detail: String {
        var parts: [String] = []
        if entry.kind == .symlink { parts.append(isFolder ? "Link to folder" : "Link") }
        if !isFolder, entry.kind != .symlink, let size = entry.size { parts.append(FileSizeText.describe(size)) }
        if let modified = entry.modified { parts.append(ModifiedText.describe(modified)) }
        return parts.joined(separator: " \u{00B7} ")
    }

    var body: some View {
        Button(action: open) {
            HStack(alignment: .center, spacing: Space.m) {
                Image(systemName: symbol)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(isFolder ? p.accent.color : p.textSecondary.color)
                    .frame(width: 32, height: 32)
                    .background(RoundedRectangle(cornerRadius: Radius.badge + 2, style: .continuous).fill(p.raised.color))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: Space.xxs) {
                    Text(verbatim: entry.name)
                        .font(Typeface.mono(15, .medium, relativeTo: .body))
                        .foregroundStyle(entry.isHidden ? p.textSecondary.color : p.text.color)
                        .lineLimit(typeSize.isAccessibilitySize ? 3 : 1)
                        .truncationMode(.middle)
                    if !detail.isEmpty {
                        HStack(spacing: Space.s) {
                            Text(detail)
                            if entry.kind != .symlink, let mode = entry.permissionString, !typeSize.isAccessibilitySize {
                                Text(verbatim: mode).font(Typeface.mono(11, relativeTo: .caption))
                            }
                        }
                        .font(.footnote)
                        .foregroundStyle(p.textTertiary.color)
                        .lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.leading, Space.l)
            .padding(.trailing, 48)
            .padding(.vertical, Space.s)
            .frame(minHeight: 58)
            .contentShape(Rectangle())
        }
        .buttonStyle(RowPressStyle())
        .contextMenu { menuItems }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(entry.name + (isFolder ? ", folder" : "") + (detail.isEmpty ? "" : ", " + detail))
        .accessibilityHint(isFolder ? "Opens the folder" : "Downloads and previews the file")
        .accessibilityAddTraits(.isButton)
        .accessibilityActions {
            if !isFolder {
                Button("Save to Files") { download(.save) }
                Button("Share") { download(.share) }
            }
            Button("Rename", action: rename)
            Button("Delete", action: delete)
        }
        .overlay(alignment: .trailing) {
            Menu { menuItems } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(p.textSecondary.color)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.trailing, Space.xs)
            .accessibilityLabel("More for \(entry.name)")
        }
    }

    @ViewBuilder private var menuItems: some View {
        if isFolder {
            Button(action: open) { Label("Open", systemImage: "folder") }
        } else {
            Button { download(.preview) } label: { Label("Preview", systemImage: "eye") }
            Button { download(.save) } label: { Label("Save to Files", systemImage: "square.and.arrow.down") }
            Button { download(.share) } label: { Label("Share", systemImage: "square.and.arrow.up") }
        }
        Divider()
        Button(action: rename) { Label("Rename", systemImage: "pencil") }
        Button(role: .destructive, action: delete) { Label("Delete", systemImage: "trash") }
    }
}

/// A row in a card: the pressed state fills it, like a key going down.
private struct RowPressStyle: ButtonStyle {
    @Environment(\.palette) private var p
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(configuration.isPressed ? p.raised.color : Color.clear)
            .animation(configuration.isPressed ? nil : .easeOut(duration: Motion.release), value: configuration.isPressed)
    }
}

enum FileSizeText {
    static func describe(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .file)
    }
}

enum ModifiedText {
    /// "4 min ago", "Yesterday", "3 days ago", "12 Nov", "12 Nov 2023".
    static func describe(_ date: Date, now: Date = Date()) -> String {
        if date > now.addingTimeInterval(60) { return date.formatted(.dateTime.day().month(.abbreviated).year()) }
        return LastConnectedText.describe(date, now: now)
    }
}

enum FileSymbols {
    static func symbol(for name: String) -> String {
        let ext = (name as NSString).pathExtension.lowercased()
        switch ext {
        case "jpg", "jpeg", "png", "gif", "heic", "webp", "tiff", "bmp": return "photo"
        case "mp4", "mov", "mkv", "avi", "webm": return "film"
        case "mp3", "wav", "flac", "m4a", "ogg", "aac": return "waveform"
        case "zip", "gz", "tgz", "xz", "bz2", "tar", "7z", "rar", "zst": return "archivebox"
        case "pdf": return "doc.richtext"
        case "sh", "bash", "zsh", "py", "rb", "js", "ts", "swift", "c", "h", "go", "rs", "pl", "lua": return "chevron.left.forwardslash.chevron.right"
        case "txt", "md", "log", "csv", "conf", "cfg", "ini", "yaml", "yml", "json", "toml", "xml", "html", "css": return "doc.text"
        default: return "doc"
        }
    }
}

// MARK: - Cards

private struct NoticeCard: View {
    let notice: BrowserNotice
    let dismiss: () -> Void
    @Environment(\.palette) private var p

    var body: some View {
        HStack(alignment: .top, spacing: Space.m) {
            Image(systemName: notice.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .font(.body)
                .foregroundStyle(notice.isError ? p.error.color : p.live.color)
                .accessibilityHidden(true)
            Text(notice.text)
                .font(.subheadline)
                .foregroundStyle(p.text.color)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button(action: dismiss) { Image(systemName: "xmark") }
                .buttonStyle(IconButtonStyle())
                .padding(.vertical, -Space.s)
                .padding(.trailing, -Space.s)
                .accessibilityLabel("Dismiss")
        }
        .padding(Space.m)
        .cardBackground()
        .overlay(RoundedRectangle(cornerRadius: Radius.card, style: .continuous)
            .strokeBorder((notice.isError ? p.error.color : p.live.color).opacity(0.45), lineWidth: 1))
        .accessibilityElement(children: .combine)
        .accessibilityLabel((notice.isError ? "Problem: " : "") + notice.text)
        .transition(.opacity)
    }
}

private struct ProblemCard: View {
    let symbol: String
    let title: String
    let message: String
    let actionTitle: String
    let action: () -> Void
    @Environment(\.palette) private var p

    var body: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            HStack(alignment: .top, spacing: Space.m) {
                Image(systemName: symbol)
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(p.error.color)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: Space.xs) {
                    Text(title)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(p.text.color)
                    Text(message)
                        .font(.footnote)
                        .foregroundStyle(p.textSecondary.color)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
            }
            Button(action: action) {
                Label(actionTitle, systemImage: "arrow.clockwise").frame(maxWidth: .infinity)
            }
            .buttonStyle(KeycapButtonStyle(kind: .primary, compact: true))
        }
        .padding(Space.l)
        .cardBackground()
        .overlay(RoundedRectangle(cornerRadius: Radius.card, style: .continuous)
            .strokeBorder(p.error.color.opacity(0.4), lineWidth: 1))
        .accessibilityElement(children: .contain)
    }
}

private struct ConnectingFilesCard: View {
    let endpoint: String
    let step: ConnectStep
    @Environment(\.palette) private var p

    private func title(_ step: ConnectStep) -> String {
        switch step {
        case .connecting: return "Resolving and connecting"
        case .verifyingHostKey: return "Checking the host key"
        case .authenticating: return "Signing in, starting SFTP"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            HStack(spacing: Space.s) {
                CarrierBadge(label: "sftp")
                Text(verbatim: endpoint)
                    .font(Typeface.mono(14, relativeTo: .subheadline))
                    .foregroundStyle(p.textSecondary.color)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            VStack(alignment: .leading, spacing: Space.s) {
                ForEach(ConnectStep.allCases, id: \.self) { item in
                    HStack(spacing: Space.s) {
                        Group {
                            if item < step {
                                Image(systemName: "checkmark.circle.fill").foregroundStyle(p.live.color)
                            } else if item == step {
                                ProgressView().controlSize(.small).tint(p.accent.color)
                            } else {
                                Image(systemName: "circle").foregroundStyle(p.stroke.color)
                            }
                        }
                        .frame(width: 20)
                        Text(title(item))
                            .font(.subheadline)
                            .foregroundStyle(item <= step ? p.text.color : p.textTertiary.color)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        }
        .padding(Space.l)
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardBackground()
    }
}

// MARK: - Naming

struct NamingRequest: Identifiable {
    enum Kind {
        case newFolder
        case rename(RemoteFileEntry)
    }
    let id = UUID()
    let kind: Kind

    var currentName: String? {
        if case .rename(let entry) = kind { return entry.name }
        return nil
    }
}

private struct NameCard: View {
    let request: NamingRequest
    let problem: (String) -> String?
    let cancel: () -> Void
    let commit: (String) -> Void
    @State private var name = ""
    @State private var attempted = false
    @FocusState private var focus: Field?
    @Environment(\.palette) private var p

    enum Field: Hashable { case name }

    private var isRename: Bool { request.currentName != nil }
    private var shownProblem: String? {
        guard attempted || !name.isEmpty else { return nil }
        if isRename, name.trimmingCharacters(in: .whitespaces) == request.currentName { return nil }
        return problem(name)
    }

    var body: some View {
        OverlayCard {
            VStack(alignment: .leading, spacing: Space.l) {
                VStack(alignment: .leading, spacing: Space.xs) {
                    Text(isRename ? "Rename" : "New folder")
                        .font(.headline)
                        .foregroundStyle(p.text.color)
                        .accessibilityAddTraits(.isHeader)
                    if let current = request.currentName {
                        Text(verbatim: current)
                            .font(Typeface.mono(13, relativeTo: .footnote))
                            .foregroundStyle(p.textSecondary.color)
                            .lineLimit(2)
                    }
                }
                PanelField(label: "Name", text: $name, placeholder: isRename ? "New name" : "e.g. backups",
                           mono: true, field: Field.name, focus: $focus, problem: shownProblem,
                           submit: .done) { submit() }
                AdaptiveStack {
                    Button(action: cancel) { Text("Cancel").frame(maxWidth: .infinity) }
                        .buttonStyle(KeycapButtonStyle(kind: .secondary))
                    Button(action: submit) {
                        Label(isRename ? "Rename" : "Create", systemImage: isRename ? "pencil" : "folder.badge.plus")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(KeycapButtonStyle(kind: .primary))
                }
            }
            .padding(Space.xl)
        }
        .onAppear {
            name = request.currentName ?? ""
            focus = .name
        }
    }

    private func submit() {
        attempted = true
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if isRename, trimmed == request.currentName { return cancel() }
        guard problem(trimmed) == nil else {
            Haptics.warning()
            return
        }
        commit(trimmed)
    }
}

// MARK: - Transfers

private struct TransferTray: View {
    let transfers: [FileTransfer]
    let cancel: (UUID) -> Void
    let clear: () -> Void
    @Environment(\.palette) private var p

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            HStack {
                SectionLabel(running == 0 ? "Transfers" : "Transfers \u{00B7} \(running) running")
                Spacer()
                if transfers.contains(where: { !$0.isRunning }) {
                    Button("Clear", action: clear)
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(p.accent.color)
                        .frame(minHeight: 32)
                        .accessibilityLabel("Clear finished transfers")
                }
            }
            ScrollView {
                VStack(spacing: Space.s) {
                    ForEach(transfers.reversed()) { transfer in
                        TransferRow(transfer: transfer) { cancel(transfer.id) }
                    }
                }
            }
            .frame(maxHeight: 190)
            .fixedSize(horizontal: false, vertical: true)
            .scrollBounceBehavior(.basedOnSize)
        }
        .padding(.horizontal, Space.gutter)
        .padding(.top, Space.m)
        .padding(.bottom, Space.s)
        .frame(maxWidth: .infinity)
        .background {
            p.surface.color
                .overlay(alignment: .top) { Rectangle().fill(p.stroke.color).frame(height: 1) }
                .ignoresSafeArea()
        }
    }

    private var running: Int { transfers.filter(\.isRunning).count }
}

private struct TransferRow: View {
    let transfer: FileTransfer
    let cancel: () -> Void
    @Environment(\.palette) private var p

    private var status: String {
        let done = FileSizeText.describe(transfer.completed)
        switch transfer.state {
        case .running:
            return transfer.total.map { "\(done) of \(FileSizeText.describe($0))" } ?? done
        case .done:
            return (transfer.direction == .download ? "Downloaded" : "Uploaded") + " \u{00B7} " + done
        case .cancelled: return "Cancelled"
        case .failed(let message): return message
        }
    }

    private var tint: Color {
        switch transfer.state {
        case .running: return p.accent.color
        case .done: return p.live.color
        case .cancelled: return p.textTertiary.color
        case .failed: return p.error.color
        }
    }

    var body: some View {
        HStack(alignment: .center, spacing: Space.m) {
            Image(systemName: stateSymbol)
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(tint)
                .frame(width: 28, height: 28)
                .background(RoundedRectangle(cornerRadius: Radius.badge + 1, style: .continuous).fill(p.raised.color))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Space.xs) {
                Text(verbatim: transfer.name)
                    .font(Typeface.mono(13, .medium, relativeTo: .footnote))
                    .foregroundStyle(p.text.color)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if transfer.isRunning {
                    ProgressBar(fraction: transfer.fraction, tint: p.accent.color)
                }
                Text(status)
                    .font(.caption)
                    .foregroundStyle(transfer.state.isFailure ? p.error.color : p.textSecondary.color)
                    .lineLimit(2)
                    .monospacedDigit()
            }
            Spacer(minLength: 0)
            if transfer.isRunning {
                Button(action: cancel) { Image(systemName: "xmark") }
                    .buttonStyle(IconButtonStyle())
                    .accessibilityLabel("Cancel \(transfer.name)")
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(transfer.direction == .download ? "Download" : "Upload") \(transfer.name), \(status)")
    }

    private var stateSymbol: String {
        switch transfer.state {
        case .running: return transfer.direction == .download ? "arrow.down" : "arrow.up"
        case .done: return "checkmark"
        case .cancelled: return "minus"
        case .failed: return "exclamationmark"
        }
    }
}

private extension FileTransfer.State {
    var isFailure: Bool { if case .failed = self { return true } else { return false } }
}

/// A thin bar in a recessed channel (like the key row's well).
private struct ProgressBar: View {
    let fraction: Double?
    let tint: Color
    @Environment(\.palette) private var p

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(p.well.color)
                Capsule().fill(tint)
                    .frame(width: max(4, geometry.size.width * CGFloat(fraction ?? 0.15)))
            }
        }
        .frame(height: 4)
        .accessibilityHidden(true)
    }
}

// MARK: - System hand-off

/// Quick Look, the share sheet or the Files exporter for a downloaded file.
private struct HandoffSheet: UIViewControllerRepresentable {
    let handoff: FileHandoff
    let done: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(url: handoff.url, done: done) }

    func makeUIViewController(context: Context) -> UIViewController {
        let palette = Palette.current
        switch handoff.purpose {
        case .preview:
            let preview = QLPreviewController()
            preview.dataSource = context.coordinator
            preview.navigationItem.leftBarButtonItem = UIBarButtonItem(
                systemItem: .close, primaryAction: UIAction { _ in context.coordinator.done() })
            let navigation = UINavigationController(rootViewController: preview)
            navigation.view.tintColor = palette.accent.uiColor
            return navigation
        case .share:
            let share = UIActivityViewController(activityItems: [handoff.url], applicationActivities: nil)
            share.completionWithItemsHandler = { _, _, _, _ in context.coordinator.done() }
            return share
        case .save:
            let picker = UIDocumentPickerViewController(forExporting: [handoff.url], asCopy: true)
            picker.delegate = context.coordinator
            picker.view.tintColor = palette.accent.uiColor
            return picker
        }
    }

    func updateUIViewController(_ controller: UIViewController, context: Context) {}

    final class Coordinator: NSObject, QLPreviewControllerDataSource, UIDocumentPickerDelegate {
        let url: URL
        let done: () -> Void

        init(url: URL, done: @escaping () -> Void) {
            self.url = url
            self.done = done
        }

        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem { url as NSURL }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) { done() }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { done() }
    }
}
