import Foundation
import Observation
import WebKit

// MARK: - Immutable UI Snapshots (ARCHITECTURE.md Rules 1 & 2)

public enum CheckStatus: String, Codable, Sendable, Equatable {
    case idle
    case running
    case pass
    case fail
}

public struct GateCheckCard: Sendable, Equatable, Identifiable {
    public let id: String
    public let number: Int
    public let title: String
    public let status: CheckStatus
    public let headline: String
    public let detail: String

    public init(id: String, number: Int, title: String, status: CheckStatus, headline: String, detail: String) {
        self.id = id
        self.number = number
        self.title = title
        self.status = status
        self.headline = headline
        self.detail = detail
    }
}

public struct JitTelemetrySnapshot: Codable, Sendable, Equatable {
    public var enabled: Bool = false
    public var requested: Bool = false
    public var compiled: Int = 0
    public var live: Int = 0
    public var maxLive: Int = 0
    public var freed: Int = 0
    public var failed: Int = 0
    public var compileMs: Double = 0
    public var maxCompileMs: Double = 0
    public var bytes: Int = 0
    public var collected: Int = -1
    public var retained: Int = -1
    public var maxRetained: Int = -1
    public var gcNudges: Int = 0
    public var refused: Int = 0

    public init() {}
}

public struct SpikeSnapshot: Sendable, Equatable {
    public var serverPort: UInt16 = 0
    public var serverReady: Bool = false
    public var harnessLoaded: Bool = false
    public var isRunning: Bool = false
    public var webContentTerminated: Bool = false
    public var webContentTerminations: Int = 0
    public var activeImageName: String = "alpine.erofs"
    public var availableImages: [BlockImageInfo] = []
    public var memoryMiB: Int = 0
    public var checks: [GateCheckCard] = Self.defaultChecks
    public var jit: JitTelemetrySnapshot = JitTelemetrySnapshot()
    public var wisp: WispMetrics = WispMetrics()
    public var statusLine: String = "Starting loopback server…"
    public var consoleTail: [String] = []
    public var reportJSON: String = ""
    public var overallPassed: Bool? = nil
    public var errorMessage: String? = nil

    public init() {}

    public static let defaultChecks: [GateCheckCard] = [
        GateCheckCard(id: "context", number: 1, title: "Context & JSPI", status: .idle, headline: "Pending", detail: "isSecureContext, crossOriginIsolated, checkSupport()"),
        GateCheckCard(id: "boot", number: 2, title: "UP Linux 7.3 Boot", status: .idle, headline: "Pending", detail: "cpus: 1, memoryMiB: 512 (fallback 384/256)"),
        GateCheckCard(id: "jit", number: 3, title: "WebKit JIT Speed", status: .idle, headline: "Pending", detail: "ARM64 MIPS benchmark (>1,000 MIPS vs 248 fallback)"),
        GateCheckCard(id: "wisp", number: 4, title: "Wisp v1 TLS + Egress Filter", status: .idle, headline: "Pending", detail: "Guest HTTPS/TLS + RFC1918/loopback block"),
        GateCheckCard(id: "ninep", number: 5, title: "9P Streaming Disk (/mnt/io)", status: .idle, headline: "Pending", detail: "4 MiB guest write + host FileHandle SHA-256"),
        GateCheckCard(id: "gc", number: 6, title: "Repeated Workload & JIT GC", status: .idle, headline: "Pending", detail: "5x workload loop, retained < 1000, no termination"),
    ]
}

// MARK: - Wire Payloads Decoded Off Main Thread

private struct HarnessEnvelope: Decodable {
    let type: String
    let message: String?
    let checkId: String?
    let status: String?
    let headline: String?
    let detail: String?
    let jit: JitTelemetrySnapshot?
    let memoryMiB: Int?
    let report: HarnessReport?
}

public struct HarnessReport: Codable, Sendable, Equatable {
    public struct ContextCheck: Codable, Sendable, Equatable {
        public let ok: Bool
        public let isSecureContext: Bool
        public let crossOriginIsolated: Bool
        public let jspiOk: Bool
        public let wasm: Bool
        public let bigint: Bool
        public let sharedArrayBuffer: Bool
        public let problems: [String]
    }

    public struct BootCheck: Codable, Sendable, Equatable {
        public let ok: Bool
        public let bootMs: Double
        public let memoryMiB: Int
        public let uname: String
        public let imageName: String
        public let blockRequests: Int
        public let blockBytesFetched: Int
        public let blockCacheMaxBytes: Int
    }

    public struct JitCheck: Codable, Sendable, Equatable {
        public let ok: Bool
        public let mips: Double
        public let elfMs: Double
        public let gzipMs: Double
        public let jitCompiled: Int
        public let jitEnabled: Bool
        public let jitRequested: Bool
        public let note: String
    }

    public struct WispCheck: Codable, Sendable, Equatable {
        public let ok: Bool
        public let httpsOk: Bool
        public let url: String
        public let latencyMs: Double
        public let responseSnippet: String
        public let privateBlockOk: Bool
        public let privateBlockDetail: String
    }

    public struct NinePCheck: Codable, Sendable, Equatable {
        public let ok: Bool
        public let bytesWritten: Int
        public let writeMs: Double
        public let throughputMBps: Double
        public let guestSha256: String
        public let hostSha256: String
        public let readBackMatch: Bool
    }

    public struct GcCheck: Codable, Sendable, Equatable {
        public let ok: Bool
        public let iterations: Int
        public let workloadTools: [String]
        public let jit: JitTelemetrySnapshot
        public let perIterationRetained: [Int]
    }

    public let ok: Bool
    public let timestamp: String
    public let userAgent: String
    public let sdkTag: String
    public let context: ContextCheck?
    public let boot: BootCheck?
    public let jit: JitCheck?
    public let wisp: WispCheck?
    public let nineP: NinePCheck?
    public let gc: GcCheck?
    public let error: String?
}

// MARK: - Off-Main Actor Engine (Rule 1: Disk, Server, JSON Decode/Encode Live Here)

public actor SpikeEngine {
    public let server: LoopbackServer
    public let nineP: NinePBridge

    private var state = SpikeSnapshot()
    private var onSnapshot: (@Sendable (SpikeSnapshot) -> Void)?
    private var reportWaiter: CheckedContinuation<HarnessReport, Error>?

    public init(resourcesRoot: URL? = nil, ioRoot: URL? = nil) throws {
        let resolvedResources = resourcesRoot ?? Self.discoverResourcesRoot()
        let bridge = try NinePBridge(rootURL: ioRoot)
        self.nineP = bridge
        self.server = LoopbackServer(resourcesRoot: resolvedResources, nineP: bridge)
    }

    public static func discoverResourcesRoot() -> URL {
        if let bundled = Bundle.main.url(forResource: "UnkernelWebAssets", withExtension: nil) {
            return bundled
        }
        if let bundled = Bundle.main.url(forResource: "Resources", withExtension: nil) {
            return bundled
        }
        if let resURL = Bundle.main.resourceURL {
            for candidate in ["UnkernelWebAssets", "Resources"] {
                let nested = resURL.appendingPathComponent(candidate, isDirectory: true)
                if FileManager.default.fileExists(atPath: nested.path) {
                    return nested
                }
            }
            return resURL
        }
        return URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
    }

    public func setSnapshotHandler(_ handler: @escaping @Sendable (SpikeSnapshot) -> Void) {
        onSnapshot = handler
        handler(state)
    }

    public func startServer() async throws -> URL {
        await server.setCallbacks(
            onControlMessage: { [weak self] text in
                Task { await self?.ingestHarnessMessage(text) }
            },
            onWispMetrics: { [weak self] metrics in
                Task { await self?.updateWispMetrics(metrics) }
            }
        )
        let port = try await server.start()
        let images = await server.listBlockImages()
        let preferred = images.first(where: { !$0.isBundled })?.name
            ?? images.first?.name
            ?? "alpine.erofs"

        state.serverPort = port
        state.serverReady = true
        state.availableImages = images
        state.activeImageName = preferred
        state.statusLine = "Loopback ready on 127.0.0.1:\(port)"
        state.errorMessage = nil
        publish()

        guard let url = await server.harnessURL(imageName: preferred) else {
            throw LoopbackServerError.missingPort
        }
        return url
    }

    public func stopServer() async {
        await server.stop()
        state.serverReady = false
        state.serverPort = 0
        publish()
    }

    public func currentHarnessURL() async -> URL? {
        await server.harnessURL(imageName: state.activeImageName)
    }

    public func selectImage(named name: String) {
        guard state.availableImages.contains(where: { $0.name == name }) else { return }
        state.activeImageName = name
        state.statusLine = "Selected image: \(name)"
        publish()
    }

    /// Imports an external `.erofs` image (e.g. `alpine-cobalt.erofs`) into Application Support
    /// off the main thread, registers it on `LoopbackServer`, and selects it.
    public func importBlockImage(from sourceURL: URL) async throws -> BlockImageInfo {
        let accessed = sourceURL.startAccessingSecurityScopedResource()
        defer {
            if accessed { sourceURL.stopAccessingSecurityScopedResource() }
        }

        let fm = FileManager.default
        let appSupport = try fm.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        let imagesDir = appSupport
            .appendingPathComponent("UnkernelSpike", isDirectory: true)
            .appendingPathComponent("images", isDirectory: true)
        try fm.createDirectory(at: imagesDir, withIntermediateDirectories: true)

        let fileName = sourceURL.lastPathComponent
        let destURL = imagesDir.appendingPathComponent(fileName)
        if fm.fileExists(atPath: destURL.path) {
            try fm.removeItem(at: destURL)
        }
        try fm.copyItem(at: sourceURL, to: destURL)

        let info = try await server.registerBlockImage(name: fileName, url: destURL, isBundled: false)
        state.availableImages = await server.listBlockImages()
        state.activeImageName = info.name
        state.statusLine = "Imported \(info.name) (\(ByteCountFormatter.string(fromByteCount: Int64(info.size), countStyle: .file)))"
        publish()
        return info
    }

    public func markHTMLNavigationFinished() {
        if !state.harnessLoaded {
            state.statusLine = "HTML loaded; awaiting ES module harness…"
            publish()
        }
    }

    public func markSmokeTestStarting() {
        state.isRunning = true
        state.overallPassed = nil
        state.errorMessage = nil
        state.checks = SpikeSnapshot.defaultChecks
        state.consoleTail = []
        state.reportJSON = ""
        state.statusLine = "Running Gate 0 smoke test (\(state.activeImageName))…"
        publish()
    }

    public func markWebContentTerminated() {
        state.webContentTerminated = true
        state.webContentTerminations += 1
        state.isRunning = false
        state.overallPassed = false
        state.errorMessage = "WKWebView WebContent process terminated (OOM / Jetsam)"
        state.statusLine = "WebContent terminated (#\(state.webContentTerminations))"
        appendConsole("[swift] webViewWebContentProcessDidTerminate!")
        publish()

        if let waiter = reportWaiter {
            reportWaiter = nil
            waiter.resume(throwing: NSError(domain: "UnkernelSpike", code: 500, userInfo: [
                NSLocalizedDescriptionKey: "WKWebView WebContent process terminated",
            ]))
        }
    }

    public func markRestarting() {
        state.isRunning = false
        state.harnessLoaded = false
        state.webContentTerminated = false
        state.jit = JitTelemetrySnapshot()
        state.memoryMiB = 0
        state.statusLine = "Recycling WKWebView to reclaim guest RAM…"
        publish()
    }

    /// Processes JSON messages emitted from `harness.js` (via `WKScriptMessageHandler` or `WS /ctrl`).
    public func ingestHarnessMessage(_ jsonString: String) {
        guard let data = jsonString.data(using: .utf8),
              let envelope = try? JSONDecoder().decode(HarnessEnvelope.self, from: data)
        else {
            return
        }

        switch envelope.type {
        case "ready":
            state.harnessLoaded = true
            state.statusLine = "JS harness ready on 127.0.0.1:\(state.serverPort)"

        case "log":
            if let msg = envelope.message {
                appendConsole(msg)
            }

        case "progress":
            if let checkId = envelope.checkId {
                updateCheck(
                    id: checkId,
                    status: CheckStatus(rawValue: envelope.status ?? "running") ?? .running,
                    headline: envelope.headline ?? "Running…",
                    detail: envelope.detail ?? ""
                )
            }
            if let jit = envelope.jit {
                state.jit = jit
            }
            if let mem = envelope.memoryMiB {
                state.memoryMiB = mem
            }
            if let msg = envelope.message {
                state.statusLine = msg
            }

        case "stats":
            if let jit = envelope.jit {
                state.jit = jit
            }
            if let mem = envelope.memoryMiB {
                state.memoryMiB = mem
            }

        case "report":
            state.isRunning = false
            if let report = envelope.report {
                applyReport(report)
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                if let encoded = try? encoder.encode(report),
                   let pretty = String(data: encoded, encoding: .utf8)
                {
                    state.reportJSON = pretty
                }
                if let waiter = reportWaiter {
                    reportWaiter = nil
                    waiter.resume(returning: report)
                }
            }

        case "error":
            state.isRunning = false
            state.overallPassed = false
            state.errorMessage = envelope.message ?? "Unknown harness error"
            state.statusLine = "Error: \(state.errorMessage ?? "")"
            if let msg = envelope.message {
                appendConsole("[error] \(msg)")
            }
            if let waiter = reportWaiter {
                reportWaiter = nil
                waiter.resume(throwing: NSError(domain: "UnkernelSpike", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: envelope.message ?? "Harness error",
                ]))
            }

        default:
            break
        }

        publish()
    }

    public func updateWispMetrics(_ metrics: WispMetrics) {
        if state.wisp != metrics {
            state.wisp = metrics
            publish()
        }
    }

    public func awaitNextReport(timeoutSeconds: Double = 120) async throws -> HarnessReport {
        let timeoutTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(timeoutSeconds))
            await self?.timeoutReportWaiter(seconds: timeoutSeconds)
        }
        defer { timeoutTask.cancel() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                self.reportWaiter = continuation
            }
        } onCancel: {
            Task { [weak self] in
                await self?.cancelReportWaiter()
            }
        }
    }

    private func timeoutReportWaiter(seconds: Double) {
        guard let waiter = reportWaiter else { return }
        reportWaiter = nil
        waiter.resume(throwing: NSError(domain: "UnkernelSpike", code: 408, userInfo: [
            NSLocalizedDescriptionKey: "Gate 0 smoke test timed out after \(Int(seconds))s. status=\(state.statusLine)",
        ]))
    }

    private func cancelReportWaiter() {
        guard let waiter = reportWaiter else { return }
        reportWaiter = nil
        waiter.resume(throwing: CancellationError())
    }

    public func currentSnapshot() -> SpikeSnapshot {
        state
    }

    private func applyReport(_ report: HarnessReport) {
        let passed = report.ok && !state.webContentTerminated
        state.overallPassed = passed
        state.statusLine = passed ? "Gate 0 PASSED (all 6 checks green)" : "Gate 0 FAILED — inspect cards"
        if let err = report.error {
            state.errorMessage = err
        }

        if let c = report.context {
            updateCheck(
                id: "context",
                status: c.ok ? .pass : .fail,
                headline: c.ok ? "Secure + Isolated + JSPI OK" : "Missing capability",
                detail: "secure=\(c.isSecureContext) isolated=\(c.crossOriginIsolated) jspi=\(c.jspiOk) sab=\(c.sharedArrayBuffer)"
            )
        }
        if let b = report.boot {
            state.memoryMiB = b.memoryMiB
            updateCheck(
                id: "boot",
                status: b.ok ? .pass : .fail,
                headline: String(format: "%.0f ms • %d MiB", b.bootMs, b.memoryMiB),
                detail: "\(b.uname) • rangeReqs=\(b.blockRequests) (\(b.blockBytesFetched / 1024) KiB)"
            )
        }
        if let j = report.jit {
            updateCheck(
                id: "jit",
                status: j.ok ? .pass : .fail,
                headline: String(format: "%.0f MIPS • gzip %.0f ms", j.mips, j.gzipMs),
                detail: "compiled=\(j.jitCompiled) enabled=\(j.jitEnabled) • \(j.note)"
            )
        }
        if let w = report.wisp {
            updateCheck(
                id: "wisp",
                status: w.ok ? .pass : .fail,
                headline: w.httpsOk ? String(format: "TLS OK (%.0f ms) • LAN blocked=%@", w.latencyMs, w.privateBlockOk ? "YES" : "NO") : "TLS failed",
                detail: "\(w.url) • \(w.privateBlockDetail)"
            )
        }
        if let p = report.nineP {
            updateCheck(
                id: "ninep",
                status: p.ok ? .pass : .fail,
                headline: String(format: "%.1f MB/s • SHA-256 %@", p.throughputMBps, p.guestSha256 == p.hostSha256 ? "MATCH" : "MISMATCH"),
                detail: "\(p.bytesWritten / 1024) KiB • host=\(p.hostSha256.prefix(12))…"
            )
        }
        if let g = report.gc {
            state.jit = g.jit
            let gcOK = g.ok && !state.webContentTerminated
            updateCheck(
                id: "gc",
                status: gcOK ? .pass : .fail,
                headline: "\(g.iterations)x • retained=\(g.jit.retained) (max \(g.jit.maxRetained))",
                detail: "compiled=\(g.jit.compiled) freed=\(g.jit.freed) collected=\(g.jit.collected) nudges=\(g.jit.gcNudges) refused=\(g.jit.refused)"
            )
        }
    }

    private func updateCheck(id: String, status: CheckStatus, headline: String, detail: String) {
        guard let idx = state.checks.firstIndex(where: { $0.id == id }) else { return }
        let old = state.checks[idx]
        state.checks[idx] = GateCheckCard(
            id: old.id,
            number: old.number,
            title: old.title,
            status: status,
            headline: headline,
            detail: detail
        )
    }

    private func appendConsole(_ line: String) {
        state.consoleTail.append(line)
        if state.consoleTail.count > 120 {
            state.consoleTail.removeFirst(state.consoleTail.count - 120)
        }
    }

    private func publish() {
        onSnapshot?(state)
    }
}

// MARK: - @MainActor @Observable Model + WKWebView Bridge

@MainActor
@Observable
public final class SpikeModel: NSObject {
    public private(set) var snapshot = SpikeSnapshot()
    public private(set) var webViewGeneration: Int = 0

    public let engine: SpikeEngine
    private var webView: WKWebView?
    private var isBootstrapped = false

    public init(engine: SpikeEngine) {
        self.engine = engine
        super.init()
    }

    public func bootstrap() async {
        guard !isBootstrapped else { return }
        isBootstrapped = true

        await engine.setSnapshotHandler { [weak self] next in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.snapshot != next {
                    self.snapshot = next
                }
            }
        }

        do {
            let url = try await engine.startServer()
            let wv = makeWebView()
            self.webView = wv
            self.webViewGeneration += 1
            wv.load(URLRequest(url: url))
        } catch {
            var failed = snapshot
            failed.errorMessage = error.localizedDescription
            failed.statusLine = "Failed to start server"
            snapshot = failed
        }
    }

    public func currentWebView() -> WKWebView {
        if let webView { return webView }
        let wv = makeWebView()
        self.webView = wv
        return wv
    }

    public func selectImage(_ name: String) {
        Task {
            await engine.selectImage(named: name)
        }
    }

    public func importImage(url: URL) {
        Task {
            do {
                _ = try await engine.importBlockImage(from: url)
            } catch {
                await engine.ingestHarnessMessage("{\"type\":\"error\",\"message\":\"Import failed: \(error.localizedDescription)\"}")
            }
        }
    }

    public func runSmokeTest(iterations: Int = 5) {
        guard let webView, snapshot.harnessLoaded, !snapshot.isRunning else { return }
        let imageName = snapshot.activeImageName
        Task {
            await engine.markSmokeTestStarting()
            let escapedImage = imageName.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
            let js = "window.UnkernelHarness && window.UnkernelHarness.runSmokeTest({ imageName: \"\(escapedImage)\", iterations: \(iterations) });"
            _ = try? await webView.evaluateJavaScript(js)
        }
    }

    /// Stops any active VM and destroys/recreates the WKWebView (and its WebContent process)
    /// so iOS/macOS immediately reclaims all guest WebAssembly memory.
    public func restartVM() {
        Task {
            if let old = webView {
                _ = try? await old.evaluateJavaScript("window.UnkernelHarness && window.UnkernelHarness.stopVM();")
                old.configuration.userContentController.removeScriptMessageHandler(forName: "spike")
                old.navigationDelegate = nil
            }
            await engine.markRestarting()
            let fresh = makeWebView()
            self.webView = fresh
            self.webViewGeneration += 1
            if let url = await engine.currentHarnessURL() {
                fresh.load(URLRequest(url: url))
            }
        }
    }

    private func makeWebView() -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        let contentController = WKUserContentController()
        contentController.add(WeakScriptMessageHandler(delegate: self), name: "spike")
        config.userContentController = contentController

        let wv = WKWebView(frame: CGRect(x: 0, y: 0, width: 320, height: 240), configuration: config)
        wv.navigationDelegate = self
        #if DEBUG
        if #available(iOS 16.4, macOS 13.3, *) {
            wv.isInspectable = true
        }
        #endif
        return wv
    }
}

extension SpikeModel: WKScriptMessageHandler {
    public func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == "spike", let body = message.body as? String else { return }
        Task {
            await engine.ingestHarnessMessage(body)
        }
    }
}

extension SpikeModel: WKNavigationDelegate {
    public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Task {
            await engine.markHTMLNavigationFinished()
        }
    }

    public func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        let desc = error.localizedDescription
        Task {
            await engine.ingestHarnessMessage("{\"type\":\"error\",\"message\":\"WKWebView load error: \(desc)\"}")
        }
    }

    public func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        Task {
            await engine.markWebContentTerminated()
        }
    }
}

private final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    private weak var delegate: (any WKScriptMessageHandler)?

    init(delegate: any WKScriptMessageHandler) {
        self.delegate = delegate
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        delegate?.userContentController(userContentController, didReceive: message)
    }
}
