import SwiftUI
import UniformTypeIdentifiers
import WebKit

#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

@main
struct UnkernelSpikeApp: App {
    @State private var model: SpikeModel?
    @State private var initError: String?

    init() {
        do {
            let engine = try SpikeEngine()
            _model = State(initialValue: SpikeModel(engine: engine))
        } catch {
            _initError = State(initialValue: error.localizedDescription)
        }
    }

    var body: some Scene {
        WindowGroup("Unkernel Gate 0") {
            if let model {
                SpikeRootView(model: model)
            } else {
                ContentUnavailableView(
                    "Initialization Failed",
                    systemImage: "exclamationmark.triangle",
                    description: Text(initError ?? "Unknown error")
                )
            }
        }
    }
}

// MARK: - Root Screen (reads its own model; child views take narrow values)

private struct SpikeRootView: View {
    let model: SpikeModel

    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var showImporter = false
    @State private var copiedNotice = false
    @State private var showConsole = false

    private var snap: SpikeSnapshot { model.snapshot }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    HeaderCard(
                        port: snap.serverPort,
                        serverReady: snap.serverReady,
                        harnessLoaded: snap.harnessLoaded,
                        webContentTerminated: snap.webContentTerminated,
                        terminations: snap.webContentTerminations,
                        statusLine: snap.statusLine,
                        overallPassed: snap.overallPassed,
                        errorMessage: snap.errorMessage
                    )

                    ImageBar(
                        activeImageName: snap.activeImageName,
                        images: snap.availableImages,
                        disabled: snap.isRunning,
                        onSelect: { model.selectImage($0) },
                        onImport: { showImporter = true }
                    )

                    ActionRow(
                        canRun: snap.harnessLoaded && !snap.isRunning,
                        isRunning: snap.isRunning,
                        hasReport: !snap.reportJSON.isEmpty,
                        copiedNotice: copiedNotice,
                        onRun: { model.runSmokeTest(iterations: 5) },
                        onRestart: { model.restartVM() },
                        onCopy: { copyReport(snap.reportJSON) }
                    )

                    // Even column grid on regular width / macOS (ARCHITECTURE.md Rule 17)
                    let columnCount = (sizeClass == .compact) ? 1 : 2
                    let columns = Array(repeating: GridItem(.flexible(), spacing: 12), count: columnCount)
                    LazyVGrid(columns: columns, spacing: 12) {
                        ForEach(snap.checks) { card in
                            GateCardView(card: card)
                        }
                    }

                    TelemetryStrip(
                        jit: snap.jit,
                        wisp: snap.wisp,
                        memoryMiB: snap.memoryMiB
                    )

                    DisclosureGroup(isExpanded: $showConsole) {
                        ConsoleTailView(lines: snap.consoleTail)
                    } label: {
                        Label("Live Harness & Guest Log (\(snap.consoleTail.count))", systemImage: "terminal")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.primary)
                    }
                    .padding(12)
                    .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 12))
                }
                .padding(16)
            }
            .overlay(alignment: .bottomTrailing) {
                // Keep WKWebView attached to the active window hierarchy so WebKit
                // never suspends JSPI/timers while running Gate 0 benchmarks.
                HostedSpikeWebView(webView: model.currentWebView())
                    .id(model.webViewGeneration)
                    .frame(width: 2, height: 2)
                    .opacity(0.01)
                    .allowsHitTesting(false)
            }
            .navigationTitle("Unkernel Gate 0")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        model.runSmokeTest(iterations: 5)
                    } label: {
                        Label("Run Gate 0", systemImage: "play.fill")
                    }
                    .disabled(!snap.harnessLoaded || snap.isRunning)
                }
                ToolbarItem(placement: .automatic) {
                    Button {
                        model.restartVM()
                    } label: {
                        Label("Restart VM", systemImage: "arrow.clockwise")
                    }
                }
            }
            .fileImporter(
                isPresented: $showImporter,
                allowedContentTypes: [.data, .item],
                allowsMultipleSelection: false
            ) { result in
                if case let .success(urls) = result, let first = urls.first {
                    model.importImage(url: first)
                }
            }
            .task {
                // Skip launching a duplicate VM/WKWebView when hosted inside XCTest.
                if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil {
                    await model.bootstrap()
                }
            }
        }
        .tint(.primary)
    }

    private func copyReport(_ json: String) {
        guard !json.isEmpty else { return }
        #if os(iOS)
        UIPasteboard.general.string = json
        #elseif os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(json, forType: .string)
        #endif
        copiedNotice = true
        Task {
            try? await Task.sleep(for: .seconds(2))
            copiedNotice = false
        }
    }
}

// MARK: - Narrow Value Subviews (Monochrome Aesthetic)

private struct HeaderCard: View {
    let port: UInt16
    let serverReady: Bool
    let harnessLoaded: Bool
    let webContentTerminated: Bool
    let terminations: Int
    let statusLine: String
    let overallPassed: Bool?
    let errorMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Image(systemName: statusSymbol)
                    .font(.title3.weight(.semibold))
                VStack(alignment: .leading, spacing: 2) {
                    Text(serverReady ? "127.0.0.1:\(port)" : "Loopback Offline")
                        .font(.system(.headline, design: .monospaced))
                    Text(statusLine)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Text(badgeText)
                    .font(.caption.monospaced().weight(.semibold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(.primary.opacity(0.1), in: Capsule())
            }

            if let errorMessage, !errorMessage.isEmpty {
                Text(errorMessage)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 12))
    }

    private var statusSymbol: String {
        if webContentTerminated { return "xmark.octagon.fill" }
        if let overallPassed { return overallPassed ? "checkmark.seal.fill" : "exclamationmark.triangle.fill" }
        return harnessLoaded ? "cpu" : "network"
    }

    private var badgeText: String {
        if webContentTerminated { return "OOM x\(terminations)" }
        if let overallPassed { return overallPassed ? "GATE 0 PASS" : "GATE 0 FAIL" }
        return harnessLoaded ? "READY" : "LOADING"
    }
}

private struct ImageBar: View {
    let activeImageName: String
    let images: [BlockImageInfo]
    let disabled: Bool
    let onSelect: (String) -> Void
    let onImport: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Menu {
                ForEach(images) { img in
                    Button {
                        onSelect(img.name)
                    } label: {
                        let sizeText = ByteCountFormatter.string(fromByteCount: Int64(img.size), countStyle: .file)
                        Label("\(img.name) (\(sizeText))", systemImage: img.name == activeImageName ? "checkmark" : "internaldrive")
                    }
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "internaldrive")
                    Text(activeImageName)
                        .font(.subheadline.monospaced())
                        .lineLimit(1)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.caption2)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
            }
            .disabled(disabled || images.isEmpty)

            Spacer()

            Button {
                onImport()
            } label: {
                Label("Import .erofs", systemImage: "square.and.arrow.down")
                    .font(.subheadline)
            }
            .buttonStyle(.bordered)
            .disabled(disabled)
        }
    }
}

private struct ActionRow: View {
    let canRun: Bool
    let isRunning: Bool
    let hasReport: Bool
    let copiedNotice: Bool
    let onRun: () -> Void
    let onRestart: () -> Void
    let onCopy: () -> Void

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                buttons
            }
            VStack(alignment: .leading, spacing: 8) {
                buttons
            }
        }
    }

    @ViewBuilder
    private var buttons: some View {
        Button(action: onRun) {
            Label(isRunning ? "Running Smoke Test…" : "Run Gate 0 Smoke Test", systemImage: isRunning ? "hourglass" : "play.fill")
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
        .disabled(!canRun)

        Button(action: onRestart) {
            Label("Restart VM (Reclaim RAM)", systemImage: "arrow.clockwise")
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.bordered)

        Button(action: onCopy) {
            Label(copiedNotice ? "Copied JSON" : "Copy JSON Report", systemImage: copiedNotice ? "checkmark" : "doc.on.doc")
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.bordered)
        .disabled(!hasReport)
    }
}

private struct GateCardView: View {
    let card: GateCheckCard

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("\(card.number). \(card.title)")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Image(systemName: symbol)
                    .font(.subheadline.weight(.semibold))
            }
            Text(card.headline)
                .font(.system(.callout, design: .monospaced).weight(.medium))
            Text(card.detail)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(3)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(borderOpacity, lineWidth: 1)
        )
    }

    private var symbol: String {
        switch card.status {
        case .idle: return "circle.dashed"
        case .running: return "progress.indicator"
        case .pass: return "checkmark.circle.fill"
        case .fail: return "xmark.circle.fill"
        }
    }

    private var borderOpacity: Color {
        switch card.status {
        case .pass: return .primary.opacity(0.45)
        case .fail: return .primary.opacity(0.85)
        default: return .primary.opacity(0.15)
        }
    }
}

private struct TelemetryStrip: View {
    let jit: JitTelemetrySnapshot
    let wisp: WispMetrics
    let memoryMiB: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("JIT GC & Runtime Telemetry")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            Text(
                "mem=\(memoryMiB) MiB  compiled=\(jit.compiled)  live=\(jit.live)  freed=\(jit.freed)  collected=\(jit.collected)  retained=\(jit.retained) (max \(jit.maxRetained))  nudges=\(jit.gcNudges)  refused=\(jit.refused)"
            )
            .font(.caption2.monospaced())

            Text(
                "wisp: active=\(wisp.activeStreams)  total=\(wisp.totalConnections)  blocked=\(wisp.blockedConnections)  tx=\(wisp.bytesSentToRemote)B  rx=\(wisp.bytesReceivedFromRemote)B"
            )
            .font(.caption2.monospaced())
            .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10))
    }
}

private struct ConsoleTailView: View {
    let lines: [String]

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 2) {
                ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                    Text(line)
                        .font(.caption2.monospaced())
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.top, 8)
        }
        .frame(maxHeight: 220)
    }
}

// MARK: - Cross-Platform WKWebView Wrapper

#if os(iOS)
private struct HostedSpikeWebView: UIViewRepresentable {
    let webView: WKWebView

    func makeUIView(context: Context) -> WKWebView { webView }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}
#elseif os(macOS)
private struct HostedSpikeWebView: NSViewRepresentable {
    let webView: WKWebView

    func makeNSView(context: Context) -> WKWebView { webView }
    func updateNSView(_ nsView: WKWebView, context: Context) {}
}
#endif
