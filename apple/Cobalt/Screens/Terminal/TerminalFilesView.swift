import CobaltKit
import SwiftUI
import UniformTypeIdentifiers

/// Pure SwiftUI file browser over the guest 9P mounts (`/mnt/io` RW and `/mnt/library` RO).
///
/// All directory listing, reading, importing, and deletion run off the main thread inside `UnkernelNinePBridge`
/// via `UnkernelStore` (ARCHITECTURE.md Rule 1). Any media preview wears `.mediaMask()` for replay privacy.
struct TerminalFilesView: View {
    let store: UnkernelStore
    let onSaveToLibrary: (URL) -> Bool

    private struct PreviewItem: Identifiable {
        let id = UUID()
        let entry: UnkernelFileEntry
        let hostURL: URL?
        let textPreview: String?
        let mediaKind: TerminalMediaKind
    }

    @Environment(\.shell) private var shell
    @State private var mount: UnkernelMount = .io
    @State private var currentPath: String = "/"
    @State private var entries: [UnkernelFileEntry] = []
    @State private var loading = false
    @State private var importing = false
    @State private var showImporter = false
    @State private var errorMessage: String?
    @State private var copiedPath: String?
    @State private var pendingDelete: UnkernelFileEntry?
    @State private var previewItem: PreviewItem?
    @State private var hostURLCache: [String: URL] = [:]

    var body: some View {
        VStack(spacing: 0) {
            headerBar

            Divider().overlay(CobaltColor.hairline)

            if let errorMessage {
                HStack(spacing: 8) {
                    Text(errorMessage)
                        .font(CobaltType.captionSmall)
                        .foregroundStyle(CobaltColor.errorText)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button {
                        Task { await refresh() }
                    } label: {
                        Label("retry", systemImage: Symbol.retry)
                            .font(CobaltType.captionSmall)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
            }

            if loading && entries.isEmpty {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if entries.isEmpty {
                emptyState
            } else {
                fileList
            }
        }
        .background(CobaltColor.bg)
        .task(id: "\(mount.rawValue):\(currentPath)") {
            await refresh()
        }
        .fileImporter(
            isPresented: $showImporter,
            allowedContentTypes: [.item]
        ) { result in
            switch result {
            case let .success(url):
                Task { await importFileIntoWorkspace(from: url) }
            case let .failure(error):
                errorMessage = error.localizedDescription.lowercased()
            }
        }
        .confirmationDialog(
            "delete \(pendingDelete?.name ?? "")?",
            isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
            titleVisibility: .visible
        ) {
            Button("delete", role: .destructive) {
                if let entry = pendingDelete {
                    pendingDelete = nil
                    Task { await deleteEntry(entry) }
                }
            }
            Button("cancel", role: .cancel) { pendingDelete = nil }
        }
        .sheet(item: $previewItem) { item in
            NavigationStack {
                TerminalFilePreviewSheet(
                    item: TerminalFilesViewPreviewData(
                        name: item.entry.name,
                        size: item.entry.size,
                        hostURL: item.hostURL,
                        textPreview: item.textPreview,
                        mediaKind: item.mediaKind,
                        canSaveToLibrary: mount == .io && item.mediaKind.isMediaAsset
                    ),
                    onSaveToLibrary: { url in
                        performSaveToLibrary(url: url, entry: item.entry)
                        previewItem = nil
                    },
                    onClose: { previewItem = nil }
                )
            }
        }
    }

    private var headerBar: some View {
        VStack(spacing: 6) {
            HStack(spacing: 8) {
                Picker("mount", selection: Binding(
                    get: { mount },
                    set: { next in
                        mount = next
                        currentPath = "/"
                    }
                )) {
                    Text("/mnt/io").tag(UnkernelMount.io)
                    Text("/mnt/library (ro)").tag(UnkernelMount.library)
                }
                .pickerStyle(.segmented)
                .controlSize(.small)

                if mount == .io {
                    Button {
                        showImporter = true
                    } label: {
                        Label(importing ? "importing…" : "import", systemImage: "plus")
                            .font(CobaltType.pill)
                            .foregroundStyle(CobaltColor.text)
                            .padding(.horizontal, 10)
                            .frame(minHeight: 34)
                            .mediaGlassCapsule(interactive: true)
                    }
                    .buttonStyle(.plain)
                    .disabled(importing)
                    .accessibilityIdentifier("terminal.files.import")
                }

                Button {
                    Task { await refresh() }
                } label: {
                    Label("refresh", systemImage: Symbol.retry)
                        .labelStyle(.iconOnly)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(CobaltColor.text)
                        .frame(width: 34, height: 34)
                        .mediaGlassCircle(interactive: true)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("terminal.files.refresh")
            }

            HStack(spacing: 6) {
                if currentPath != "/" {
                    Button {
                        navigateUp()
                    } label: {
                        Label("up", systemImage: "chevron.backward")
                            .font(CobaltType.captionSmall)
                            .foregroundStyle(CobaltColor.text)
                            .frame(minHeight: 30)
                    }
                    .buttonStyle(.plain)
                }

                Text(guestDirectoryPath)
                    .font(CobaltType.captionSmall)
                    .foregroundStyle(CobaltColor.caption)
                    .lineLimit(1)
                    .truncationMode(.head)

                Spacer()

                if let copiedPath {
                    Text("copied \(copiedPath)")
                        .font(CobaltType.badge)
                        .foregroundStyle(CobaltColor.success)
                        .lineLimit(1)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private var fileList: some View {
        List {
            ForEach(entries) { entry in
                let guestFull = guestPath(for: entry)
                let hostURL = hostURLCache[entry.path]
                let mediaKind = TerminalMediaKind.of(filename: entry.name)
                let canSaveToLibrary = mount == .io && !entry.isDirectory && mediaKind.isMediaAsset && hostURL != nil

                TerminalFileRow(
                    entry: entry,
                    guestFullPath: guestFull,
                    shareURL: hostURL,
                    canSaveToLibrary: canSaveToLibrary,
                    canDelete: !mount.isReadOnly,
                    onOpen: {
                        if entry.isDirectory {
                            currentPath = entry.path
                        } else {
                            Task { await openPreview(entry) }
                        }
                    },
                    onSaveToLibrary: {
                        if let hostURL {
                            performSaveToLibrary(url: hostURL, entry: entry)
                        }
                    },
                    onCopyPath: {
                        Pasteboard.copy(guestFull)
                        copiedPath = entry.name
                    },
                    onDelete: {
                        pendingDelete = entry
                    }
                )
                .listRowBackground(CobaltColor.row)
                .listRowInsets(EdgeInsets(top: 2, leading: 12, bottom: 2, trailing: 6))
                #if os(iOS)
                .swipeActions(edge: .leading, allowsFullSwipe: canSaveToLibrary) {
                    if canSaveToLibrary, let hostURL {
                        Button("save to library", systemImage: Symbol.saveAs) {
                            performSaveToLibrary(url: hostURL, entry: entry)
                        }
                        .tint(CobaltColor.success)
                    }
                    Button("copy path", systemImage: Symbol.copy) {
                        Pasteboard.copy(guestFull)
                        copiedPath = entry.name
                    }
                    .tint(CobaltColor.focus)
                }
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    if !mount.isReadOnly {
                        Button("delete", systemImage: Symbol.delete, role: .destructive) {
                            pendingDelete = entry
                        }
                    }
                }
                #endif
                .contextMenu {
                    if canSaveToLibrary, let hostURL {
                        Button("save to library", systemImage: Symbol.saveAs) {
                            performSaveToLibrary(url: hostURL, entry: entry)
                        }
                    }
                    Button("copy path", systemImage: Symbol.copy) {
                        Pasteboard.copy(guestFull)
                        copiedPath = entry.name
                    }
                    if let hostURL, !entry.isDirectory {
                        ShareLink(item: hostURL) {
                            Label("share", systemImage: Symbol.share)
                        }
                    }
                    if !mount.isReadOnly {
                        Divider()
                        Button("delete", systemImage: Symbol.delete, role: .destructive) {
                            pendingDelete = entry
                        }
                    }
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "folder")
                .font(.system(size: 24))
                .foregroundStyle(CobaltColor.caption)
                .accessibilityHidden(true)
            Text("empty folder")
                .font(CobaltType.body)
                .foregroundStyle(CobaltColor.text)
            Text(mount == .io ? "files written to /mnt/io appear here. import a file or run commands in shell or chat." : "offline library files appear read-only here.")
                .font(CobaltType.captionSmall)
                .foregroundStyle(CobaltColor.caption)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 280)
            if mount == .io {
                Button {
                    showImporter = true
                } label: {
                    Label("import file into /mnt/io", systemImage: "plus")
                }
                .buttonStyle(.cobaltSecondary(fullWidth: false, compact: true))
                .disabled(importing)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var guestDirectoryPath: String {
        if currentPath == "/" {
            return mount.guestPath
        }
        return mount.guestPath + currentPath
    }

    private func guestPath(for entry: UnkernelFileEntry) -> String {
        if entry.path.hasPrefix("/") {
            return mount.guestPath + entry.path
        }
        return mount.guestPath + "/" + entry.path
    }

    private func navigateUp() {
        guard currentPath != "/" else { return }
        let parts = currentPath.split(separator: "/").dropLast()
        currentPath = parts.isEmpty ? "/" : "/" + parts.joined(separator: "/")
    }

    private func refresh() async {
        loading = true
        errorMessage = nil
        defer { loading = false }
        do {
            let result = try await store.listFilesWithHostURLs(mount: mount, path: currentPath)
            entries = result.entries
            hostURLCache = result.hostURLs
        } catch {
            errorMessage = error.localizedDescription.lowercased()
            entries = []
            hostURLCache = [:]
        }
    }

    private func importFileIntoWorkspace(from url: URL) async {
        importing = true
        errorMessage = nil
        defer { importing = false }
        let startedAt = ContinuousClock.now
        let rawName = url.lastPathComponent
        let sanitized = rawName.replacingOccurrences(of: "/", with: "_")
        let targetPath = currentPath == "/" ? "/\(sanitized)" : "\(currentPath)/\(sanitized)"
        let kind = TerminalMediaKind.of(filename: rawName)
        do {
            let bytes = try await store.importFile(from: url, to: targetPath)
            Analytics.event("unkernel_file_action", values: [
                "action": .string("import_to_io"),
                "mount": .string(UnkernelMount.io.rawValue),
                "media_kind": .string(kind.telemetryName),
                "bytes": .bytes(bytes),
                "ms": .int(Self.elapsedMs(since: startedAt)),
                "ok": .bool(true),
                "source": .string("files"),
            ])
            shell.showStatus("imported \(sanitized)")
            await refresh()
        } catch {
            Analytics.event("unkernel_file_action", values: [
                "action": .string("import_to_io"),
                "mount": .string(UnkernelMount.io.rawValue),
                "media_kind": .string(kind.telemetryName),
                "bytes": .int(0),
                "ms": .int(Self.elapsedMs(since: startedAt)),
                "ok": .bool(false),
                "error_code": .string(UnkernelTelemetry.errorCode(error)),
                "source": .string("files"),
            ])
            errorMessage = error.localizedDescription.lowercased()
        }
    }

    private func performSaveToLibrary(url: URL, entry: UnkernelFileEntry) {
        let startedAt = ContinuousClock.now
        let queued = onSaveToLibrary(url)
        let kind = TerminalMediaKind.of(filename: entry.name)
        Analytics.event("unkernel_file_action", values: [
            "action": .string("save_to_library"),
            "mount": .string(mount.rawValue),
            "media_kind": .string(kind.telemetryName),
            "bytes": .bytes(entry.size),
            "ms": .int(Self.elapsedMs(since: startedAt)),
            "ok": .bool(queued),
            "source": .string("files"),
        ])
    }

    private func deleteEntry(_ entry: UnkernelFileEntry) async {
        let startedAt = ContinuousClock.now
        let kind = entry.isDirectory ? "folder" : TerminalMediaKind.of(filename: entry.name).telemetryName
        do {
            try await store.deleteFile(mount: mount, path: entry.path, isDirectory: entry.isDirectory)
            Analytics.event("unkernel_file_action", values: [
                "action": .string("delete"),
                "mount": .string(mount.rawValue),
                "media_kind": .string(kind),
                "bytes": .bytes(entry.size),
                "ms": .int(Self.elapsedMs(since: startedAt)),
                "ok": .bool(true),
                "source": .string("files"),
            ])
            await refresh()
        } catch {
            Analytics.event("unkernel_file_action", values: [
                "action": .string("delete"),
                "mount": .string(mount.rawValue),
                "media_kind": .string(kind),
                "bytes": .bytes(entry.size),
                "ms": .int(Self.elapsedMs(since: startedAt)),
                "ok": .bool(false),
                "error_code": .string(UnkernelTelemetry.errorCode(error)),
                "source": .string("files"),
            ])
            errorMessage = error.localizedDescription.lowercased()
        }
    }

    private func openPreview(_ entry: UnkernelFileEntry) async {
        let startedAt = ContinuousClock.now
        let hostURL: URL?
        if let cached = hostURLCache[entry.path] {
            hostURL = cached
        } else {
            hostURL = try? await store.hostFileURL(mount: mount, path: entry.path)
        }
        let kind = TerminalMediaKind.of(filename: entry.name)

        var text: String?
        var readSucceeded = false
        if kind == .other {
            do {
                let result = try await store.readFile(mount: mount, path: entry.path, offset: 0, maxBytes: 64 * 1024)
                readSucceeded = true
                text = UnkernelTextPreview.decodeUTF8(result.data, eof: result.eof)
            } catch {
                readSucceeded = false
            }
        }
        var values: [String: TelemetryValue] = [
            "action": .string("preview"),
            "mount": .string(mount.rawValue),
            "media_kind": .string(kind.telemetryName),
            "bytes": .bytes(entry.size),
            "ms": .int(Self.elapsedMs(since: startedAt)),
            "ok": .bool(kind == .other ? (hostURL != nil && readSucceeded) : hostURL != nil),
            "source": .string("files"),
        ]
        if kind == .other {
            values["is_text"] = .bool(text != nil)
        }
        Analytics.event("unkernel_file_action", values: values)
        previewItem = PreviewItem(entry: entry, hostURL: hostURL, textPreview: text, mediaKind: kind)
    }

    private static func elapsedMs(since start: ContinuousClock.Instant) -> Int {
        let d = start.duration(to: .now)
        return max(0, Int(d.components.seconds * 1000 + d.components.attoseconds / 1_000_000_000_000_000))
    }
}

/// Narrow Equatable row for a single file/directory entry (ARCHITECTURE.md Rule 3) with >= 44 pt targets.
private struct TerminalFileRow: View, Equatable {
    let entry: UnkernelFileEntry
    let guestFullPath: String
    let shareURL: URL?
    let canSaveToLibrary: Bool
    let canDelete: Bool
    let onOpen: () -> Void
    let onSaveToLibrary: () -> Void
    let onCopyPath: () -> Void
    let onDelete: () -> Void

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.entry == rhs.entry
            && lhs.guestFullPath == rhs.guestFullPath
            && lhs.shareURL == rhs.shareURL
            && lhs.canSaveToLibrary == rhs.canSaveToLibrary
            && lhs.canDelete == rhs.canDelete
    }

    var body: some View {
        HStack(spacing: 8) {
            Button(action: onOpen) {
                HStack(spacing: 10) {
                    Image(systemName: iconName)
                        .font(.system(size: 15))
                        .foregroundStyle(entry.isDirectory ? CobaltColor.linkBlue : CobaltColor.caption)
                        .frame(width: 24)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(entry.name)
                            .font(CobaltType.body)
                            .foregroundStyle(CobaltColor.text)
                            .lineLimit(1)
                            .truncationMode(.middle)

                        Text(entry.isDirectory ? "folder" : Copy.storage(entry.size))
                            .font(CobaltType.badge)
                            .foregroundStyle(CobaltColor.caption)
                            .monospacedDigit()
                    }
                    Spacer(minLength: 4)
                }
                .frame(minHeight: Metrics.hit)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Menu {
                if canSaveToLibrary {
                    Button("save to library", systemImage: Symbol.saveAs, action: onSaveToLibrary)
                }
                Button("copy path", systemImage: Symbol.copy, action: onCopyPath)
                if let shareURL, !entry.isDirectory {
                    ShareLink(item: shareURL) {
                        Label("share", systemImage: Symbol.share)
                    }
                }
                if canDelete {
                    Divider()
                    Button("delete", systemImage: Symbol.delete, role: .destructive, action: onDelete)
                }
            } label: {
                Label("actions", systemImage: "ellipsis")
                    .labelStyle(.iconOnly)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(CobaltColor.caption)
                    .frame(minWidth: Metrics.hit, minHeight: Metrics.hit)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("actions for \(entry.name)")
        }
    }

    private var iconName: String {
        if entry.isDirectory { return "folder.fill" }
        let ext = (entry.name as NSString).pathExtension.lowercased()
        switch ext {
        case "mp4", "mov", "m4v", "mkv", "webm": return Symbol.typeVideo
        case "png", "jpg", "jpeg", "webp", "gif", "heic": return Symbol.typeImage
        case "mp3", "m4a", "wav", "flac", "opus", "aac": return "waveform"
        case "erofs": return "internaldrive"
        default: return "doc.text"
        }
    }
}

private struct TerminalFilePreviewSheet: View {
    let item: TerminalFilesViewPreviewData
    let onSaveToLibrary: (URL) -> Void
    let onClose: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            Group {
                switch item.mediaKind {
                case .video, .audio:
                    if let url = item.hostURL {
                        TerminalMediaPlayerView(url: url, isAudio: item.mediaKind == .audio)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .mediaMask()
                    } else {
                        binaryFallback
                    }
                case .image:
                    if let url = item.hostURL {
                        StillImage(url: url)
                            .scaledToFit()
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(Color.black)
                            .mediaMask()
                    } else {
                        binaryFallback
                    }
                case .other:
                    if let text = item.textPreview {
                        ScrollView {
                            Text(text)
                                .font(Font.cobalt(12))
                                .foregroundStyle(CobaltColor.text)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(16)
                        }
                        .background(CobaltColor.bg)
                    } else {
                        binaryFallback
                    }
                }
            }

            if let url = item.hostURL, item.mediaKind.isMediaAsset {
                Divider().overlay(CobaltColor.hairline)
                HStack(spacing: 10) {
                    if item.canSaveToLibrary {
                        Button {
                            onSaveToLibrary(url)
                        } label: {
                            Label("save to library", systemImage: Symbol.saveAs)
                        }
                        .buttonStyle(.cobaltPrimary(fullWidth: true))
                        .accessibilityIdentifier("terminal.files.preview.saveToLibrary")
                    }

                    ShareLink(item: url) {
                        Label("share", systemImage: Symbol.share)
                    }
                    .buttonStyle(.cobaltSecondary(fullWidth: !item.canSaveToLibrary))
                }
                .padding(14)
                .background(CobaltColor.bg)
            }
        }
        .navigationTitle(item.name)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                DuoToolbarButton(title: Copy.close, systemImage: "xmark", action: onClose)
            }
            .duoVisibilityPriority(.high)
        }
    }

    private var binaryFallback: some View {
        VStack(spacing: 10) {
            Image(systemName: "doc")
                .font(.system(size: 28))
                .foregroundStyle(CobaltColor.caption)
            Text(item.name)
                .font(CobaltType.bodySemibold)
                .foregroundStyle(CobaltColor.text)
            Text("\(Copy.storage(item.size)) · binary file")
                .font(CobaltType.captionSmall)
                .foregroundStyle(CobaltColor.caption)
                .monospacedDigit()
            if let url = item.hostURL {
                ShareLink(item: url) {
                    Label("export file", systemImage: Symbol.share)
                }
                .buttonStyle(.cobaltSecondary(fullWidth: false))
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(CobaltColor.bg)
    }
}

private struct TerminalFilesViewPreviewData {
    let name: String
    let size: Int64
    let hostURL: URL?
    let textPreview: String?
    let mediaKind: TerminalMediaKind
    let canSaveToLibrary: Bool
}
