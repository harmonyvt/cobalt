import AVFoundation
import AVKit
import CobaltKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Media Kind & Native Player

/// Coarse media classification for `/mnt/io` and `/mnt/library` previews.
enum TerminalMediaKind: Equatable, Sendable {
    case video
    case audio
    case image
    case other

    static func of(filename: String) -> TerminalMediaKind {
        let ext = (filename as NSString).pathExtension.lowercased()
        switch ext {
        case "mp4", "mov", "m4v", "webm", "mkv":
            return .video
        case "mp3", "m4a", "wav", "flac", "opus", "aac":
            return .audio
        case "png", "jpg", "jpeg", "webp", "gif", "heic":
            return .image
        default:
            return .other
        }
    }

    var isMediaAsset: Bool {
        self != .other
    }

    var telemetryName: String {
        switch self {
        case .video: return "video"
        case .audio: return "audio"
        case .image: return "image"
        case .other: return "other"
        }
    }
}

/// Native `AVKit.VideoPlayer` preview managed by `PlayerPool` (Rule 12) and masked for replay privacy (`.mediaMask()`).
struct TerminalMediaPlayerView: View {
    let url: URL
    var isAudio: Bool = false

    @State private var player: AVPlayer?

    var body: some View {
        ZStack {
            Color.black
            if let player {
                VideoPlayer(player: player)
                    .mediaMask()
            } else {
                ProgressView()
                    .tint(CobaltColor.caption)
            }
        }
        .overlay(alignment: .topLeading) {
            if isAudio {
                Label("audio", systemImage: "waveform")
                    .font(CobaltType.badge)
                    .foregroundStyle(CobaltColor.text)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .mediaGlassCapsule(interactive: false)
                    .padding(10)
                    .allowsHitTesting(false)
            }
        }
        .mediaMask()
        .task(id: url) {
            if let existing = player {
                existing.pause()
                PlayerPool.shared.forget(existing)
                player = nil
            }
            let created = AVPlayer(url: url)
            PlayerPool.shared.track(created, as: .focus) { [weak created] in
                created?.pause()
            }
            player = created
        }
        .onDisappear {
            if let existing = player {
                existing.pause()
                PlayerPool.shared.forget(existing)
                player = nil
            }
        }
    }
}

// MARK: - Local LLM Status Formatting

/// Shared formatting for `UnkernelLLMServerStatus` across `TerminalFxChatView`, `TerminalScreen`, and `TerminalRuntimePopover`.
enum TerminalLLMStatusFormatter {
    /// Concise model name tailored for the unified toolbar HUD pill (no redundant `ternary` prefix or context suffix).
    static func toolbarBadge(preset: UnkernelLLMProviderPreset, status: UnkernelLLMServerStatus) -> String {
        switch preset {
        case .appleLocal:
            return status.appleStatus.available ? "apple local" : "apple · off"
        case .onDeviceMLX:
            if status.mlxStatus.ready, let name = status.mlxStatus.displayName {
                return compactDisplayName(name)
            }
            return "mlx · unset"
        case .macLan:
            let shortModel = shortModelName(status.lanModelName)
            return status.lanBaseURL != nil ? "lan · \(shortModel)" : "lan · unset"
        case .cloud:
            return "cloud"
        }
    }

    static func shortBadge(preset: UnkernelLLMProviderPreset, status: UnkernelLLMServerStatus) -> String {
        switch preset {
        case .appleLocal:
            if status.appleStatus.available {
                let ctxK = max(1, status.appleStatus.contextSize / 1024)
                return "apple on-device · \(ctxK)k"
            }
            return "apple on-device · off"
        case .onDeviceMLX:
            if status.mlxStatus.ready, let name = status.mlxStatus.displayName {
                let ctxK = max(1, status.mlxStatus.contextWindow / 1024)
                return "\(name.lowercased()) · \(ctxK)k"
            }
            return "local mlx · unset"
        case .macLan:
            let shortModel = shortModelName(status.lanModelName)
            return status.lanBaseURL != nil ? "mac lan · \(shortModel)" : "mac lan · unset"
        case .cloud:
            return "cloud"
        }
    }

    /// Compact live turn status badge (e.g., `"loading weights"`, `"24.8 tok/s"`, `"error"`), or `nil` when idle.
    static func livePhaseBadge(status: UnkernelLLMServerStatus) -> String? {
        switch status.turnTelemetry.phase {
        case .idle:
            return nil
        case let .loadingWeights(_, progress):
            if let progress {
                return "loading \(Int((progress * 100).rounded()))%"
            }
            return "loading weights"
        case .prefilling:
            return "thinking"
        case let .streaming(_, tps):
            if let tps, tps > 0 {
                return String(format: "%.1f tok/s", tps)
            }
            return "streaming"
        case .failed:
            return "llm error"
        }
    }

    static func hasError(status: UnkernelLLMServerStatus) -> Bool {
        if case .failed = status.turnTelemetry.phase { return true }
        if let err = status.lastError, !err.isEmpty { return true }
        return false
    }

    static func detailedLabel(preset: UnkernelLLMProviderPreset, status: UnkernelLLMServerStatus) -> String {
        switch preset {
        case .appleLocal:
            if status.appleStatus.available {
                let ctxK = max(1, status.appleStatus.contextSize / 1024)
                return "\(status.appleStatus.variantName.lowercased()) · \(ctxK)k"
            }
            let reason = status.appleStatus.reason?.lowercased() ?? "unavailable"
            return "apple on-device · \(reason)"
        case .onDeviceMLX:
            if status.mlxStatus.ready, let name = status.mlxStatus.displayName {
                let ctxK = max(1, status.mlxStatus.contextWindow / 1024)
                return "\(name.lowercased()) · \(ctxK)k ctx · mlx"
            }
            let reason = status.mlxStatus.reason?.lowercased() ?? "no model selected"
            return "local mlx · \(reason)"
        case .macLan:
            if let url = status.lanBaseURL {
                let host = url.host ?? url.absoluteString
                return "mac lan · \(status.lanModelName.lowercased()) (\(host))"
            }
            return "mac lan · no server configured"
        case .cloud:
            return "cloud · api key in /mnt/io/.fx/settings.json"
        }
    }

    static func isReady(preset: UnkernelLLMProviderPreset, status: UnkernelLLMServerStatus) -> Bool {
        switch preset {
        case .appleLocal:
            return status.appleStatus.available && status.running
        case .onDeviceMLX:
            return status.mlxStatus.ready && status.running
        case .macLan:
            return status.lanBaseURL != nil && status.running
        case .cloud:
            return true
        }
    }

    private static func compactDisplayName(_ name: String) -> String {
        var lower = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.hasPrefix("ternary ") {
            lower = String(lower.dropFirst("ternary ".count))
        }
        lower = lower
            .replacingOccurrences(of: "(", with: "")
            .replacingOccurrences(of: ")", with: "")
            .replacingOccurrences(of: "  ", with: " ")
            .trimmingCharacters(in: .whitespaces)
        return lower.isEmpty ? "local mlx" : lower
    }

    private static func shortModelName(_ name: String) -> String {
        let lower = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return "model" }
        if let colon = lower.firstIndex(of: ":") {
            let prefix = String(lower[..<colon])
            if !prefix.isEmpty { return prefix }
        }
        return lower
    }
}

// MARK: - Reusable Amber Rootfs Setup & R2 Download Card

/// Reusable Amber setup card shown whenever no `.erofs` image is installed or `UnkernelVMState == .imageMissing`.
///
/// Offers 1-tap Cloudflare R2 download with live byte progress + SHA-256 verification + cancel,
/// and inline `.erofs` import from Files without leaving Terminal.
struct TerminalRootfsSetupCard: View {
    let model: AppModel
    var compact: Bool = false

    @Environment(\.shell) private var shell
    @State private var showImporter = false
    @State private var localError: String?
    @State private var importNote: String?

    private var store: UnkernelStore { model.unkernel }
    private var profile: UnkernelProfile { model.settings.unkernelProfile }
    private var download: UnkernelDownloadState { store.downloadState }

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 10 : 12) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "externaldrive.badge.exclamationmark")
                    .font(.system(size: compact ? 14 : 16, weight: .semibold))
                    .foregroundStyle(CobaltColor.collection)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text("linux image needed")
                        .font(compact ? CobaltType.bodySemibold : CobaltType.sheetTitle)
                        .foregroundStyle(CobaltColor.text)
                    Text("\(profile.defaultImageName) · \(profile.rawValue) profile")
                        .font(CobaltType.badge)
                        .foregroundStyle(CobaltColor.caption)
                        .monospacedDigit()
                }

                Spacer(minLength: 0)
            }

            if !compact {
                Text("download the verified alpine rootfs from capystore or import a local .erofs file to run bash, fx, ffmpeg, and yt-dlp on-device.")
                    .font(CobaltType.caption)
                    .foregroundStyle(CobaltColor.caption)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if download.isActive {
                activeDownloadView
            } else {
                actionButtons
            }

            if let err = localError ?? download.error, !err.isEmpty {
                Text(err.lowercased())
                    .font(CobaltType.captionSmall)
                    .foregroundStyle(CobaltColor.errorText)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let importNote {
                Text(importNote)
                    .font(CobaltType.captionSmall)
                    .foregroundStyle(CobaltColor.success)
            }
        }
        .padding(compact ? 12 : 16)
        .frame(maxWidth: compact ? .infinity : 400, alignment: .leading)
        .background(CobaltColor.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(CobaltColor.collection.opacity(0.45), lineWidth: 1)
        }
        .fileImporter(
            isPresented: $showImporter,
            allowedContentTypes: [.data, .item]
        ) { result in
            switch result {
            case let .success(url):
                Task { await importErofs(from: url) }
            case let .failure(error):
                localError = error.localizedDescription.lowercased()
            }
        }
        .task {
            await store.refreshInstalledImages()
        }
    }

    private var activeDownloadView: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text(phaseLabel)
                    .font(CobaltType.caption)
                    .foregroundStyle(CobaltColor.text)
                Spacer(minLength: 4)
                if download.totalBytes > 0 {
                    Text("\(Copy.storage(download.bytesReceived)) / \(Copy.storage(download.totalBytes))")
                        .font(CobaltType.badge)
                        .foregroundStyle(CobaltColor.caption)
                        .monospacedDigit()
                }
            }

            if download.phase == .downloading, download.totalBytes > 0 {
                ProgressView(value: download.progress)
                    .tint(CobaltColor.collection)
            } else {
                ProgressView()
                    .progressViewStyle(.linear)
                    .tint(CobaltColor.collection)
            }

            HStack {
                if download.phase == .downloading, download.totalBytes > 0 {
                    Text("\(Int((download.progress * 100).rounded()))%")
                        .font(CobaltType.badge)
                        .foregroundStyle(CobaltColor.caption)
                        .monospacedDigit()
                }
                Spacer(minLength: 4)
                Button(role: .cancel) {
                    store.cancelRootfsDownload()
                } label: {
                    Label("cancel", systemImage: Symbol.close)
                }
                .buttonStyle(.cobaltSecondary(fullWidth: false, compact: true))
                .accessibilityIdentifier("terminal.rootfs.cancelDownload")
            }
        }
    }

    private var actionButtons: some View {
        VStack(spacing: 8) {
            Button {
                Task { await startR2Download() }
            } label: {
                Label("download from capystore (\(expectedSizeLabel))", systemImage: "arrow.down.circle.fill")
            }
            .buttonStyle(.cobaltPrimary(fullWidth: true, compact: compact))
            .accessibilityIdentifier("terminal.rootfs.download")

            Button {
                localError = nil
                importNote = nil
                showImporter = true
            } label: {
                Label("import .erofs from files", systemImage: "square.and.arrow.down")
            }
            .buttonStyle(.cobaltSecondary(fullWidth: true, compact: compact))
            .accessibilityIdentifier("terminal.rootfs.import")
        }
    }

    private var phaseLabel: String {
        switch download.phase {
        case .checking: "checking manifest…"
        case .downloading: "downloading \(download.imageName ?? profile.defaultImageName)…"
        case .verifying: "verifying sha256…"
        case .installing: "installing image…"
        case .idle, .completed, .failed: "working…"
        }
    }

    private var expectedSizeLabel: String {
        if let manifest = download.remoteManifest,
           let match = manifest.images.first(where: { $0.profile == profile || $0.name == profile.defaultImageName }),
           match.bytes > 0
        {
            return Copy.storage(match.bytes).lowercased()
        }
        return profile == .full ? "167 mb" : "110 mb"
    }

    private func startR2Download() async {
        localError = nil
        importNote = nil
        guard let key = model.settings.apiKey()?.trimmingCharacters(in: .whitespacesAndNewlines),
              !key.isEmpty
        else {
            localError = "api key required for capystore download — configure in settings or import a local .erofs."
            return
        }
        do {
            _ = try await store.downloadRootfs(
                profile: profile,
                apiBaseURL: model.settings.serverURL,
                apiKey: key
            )
            shell.showStatus("linux image installed")
        } catch is CancellationError {
            // Cancelled cleanly; partial file preserved for resume.
        } catch UnkernelDownloadError.cancelled {
            // Cancelled cleanly.
        } catch {
            localError = error.localizedDescription.lowercased()
        }
    }

    private func importErofs(from url: URL) async {
        localError = nil
        importNote = nil
        let startedAt = ContinuousClock.now
        do {
            let name = try await store.importRootfsImage(from: url)
            let elapsed = startedAt.duration(to: .now)
            let elapsedMs = max(0, Int(elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000))
            let bytes = store.installedImageList.first(where: { $0.name == name })?.bytes ?? 0
            Analytics.event("unkernel_rootfs_download", values: [
                "outcome": .string("imported"),
                "profile": .string(profile.rawValue),
                "bytes": .bytes(bytes),
                "bytes_transferred": .int(0),
                "ms": .int(elapsedMs),
                "ok": .bool(true),
            ])
            importNote = "imported \(name)"
            shell.showStatus("imported \(name)")
        } catch {
            let elapsed = startedAt.duration(to: .now)
            let elapsedMs = max(0, Int(elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000))
            Analytics.event("unkernel_rootfs_download", values: [
                "outcome": .string("imported"),
                "profile": .string(profile.rawValue),
                "bytes": .int(0),
                "bytes_transferred": .int(0),
                "ms": .int(elapsedMs),
                "ok": .bool(false),
                "error_code": .string(UnkernelTelemetry.errorCode(error)),
            ])
            localError = error.localizedDescription.lowercased()
        }
    }
}
