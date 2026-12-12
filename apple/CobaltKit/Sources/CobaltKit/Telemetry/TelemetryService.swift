import Foundation
import Observation
import Synchronization

/// The app's side of telemetry: the app lifecycle in the log, the unclean-exit marker, and the uploads
/// (at launch and server refresh, on becoming active, on going to the background). Owned by `AppModel`;
/// nil there in previews and tests.
@MainActor @Observable
public final class TelemetryService {
    @ObservationIgnored let runtime: TelemetryRuntime
    @ObservationIgnored let uploader: TelemetryUploader
    @ObservationIgnored private let settings: Settings
    @ObservationIgnored private let capabilities: @MainActor () -> Capabilities
    @ObservationIgnored private let makeTransport: @MainActor (URL, String) -> any TelemetryTransport

    init(
        runtime: TelemetryRuntime, settings: Settings,
        capabilities: @escaping @MainActor () -> Capabilities,
        makeTransport: @escaping @MainActor (URL, String) -> any TelemetryTransport = { HTTPTelemetryTransport(baseURL: $0, apiKey: $1) },
        app: TelemetryAppInfo = .current(process: .app),
        install: @escaping @Sendable () -> String = { TelemetryInstall.id() }
    ) {
        self.runtime = runtime
        self.settings = settings
        self.capabilities = capabilities
        self.makeTransport = makeTransport
        // the uploader asks the service (on the main actor) whether it may send, at the moment it does
        let box = GateBox()
        self.uploader = TelemetryUploader(
            log: runtime.log, crashes: runtime.crashes, stateURL: runtime.uploadStateURL,
            app: { app }, install: install, gate: { await box.ask() })
        box.set { [weak self] in await self?.currentGate() ?? .disabled }
    }

    /// Lets the uploader be built before `self` is whole.
    private final class GateBox: Sendable {
        private let ask_ = Mutex<(@Sendable () async -> TelemetryGate)?>(nil)
        func set(_ f: @escaping @Sendable () async -> TelemetryGate) { ask_.withLock { $0 = f } }
        func ask() async -> TelemetryGate {
            let f = ask_.withLock { $0 }
            return await f?() ?? .disabled
        }
    }

    /// The real app's service, once `Telemetry.start(process: .app)` has run.
    static func live(settings: Settings, capabilities: @escaping @MainActor () -> Capabilities) -> TelemetryService? {
        guard let runtime = Telemetry.runtime else { return nil }
        let service = TelemetryService(runtime: runtime, settings: settings, capabilities: capabilities)
        Telemetry.crashIngested = { @Sendable [weak service] in Task { @MainActor in service?.uploadSoon() } }
        service.observeLifecycle(AppLifecycle.shared)
        return service
    }

    // MARK: - Uploading

    /// Whether, and where, an upload may go right now.
    func currentGate() -> TelemetryGate {
        guard settings.sendTelemetry else { return .disabled }
        guard capabilities().telemetry else { return .unsupported }
        guard let key = settings.apiKey() else { return .noKey }
        return .allowed(transport: makeTransport(settings.serverURL, key), secrets: [key])
    }

    /// Best effort and quiet: a pass over what is pending, if the owner allows it and the server takes it.
    public func uploadSoon() {
        Task { _ = await uploader.upload() }
    }

    /// Settings' "send logs now": ignores the backoff, never the toggle or the server's capability.
    public func sendNow() async -> TelemetrySendResult {
        Telemetry.log(.info, .app, "send logs now")
        return await uploader.upload(force: true)
    }

    /// Events and crash records waiting to go.
    public func pendingCounts() async -> (events: Int, crashes: Int) { await uploader.pendingCounts() }

    // MARK: - Lifecycle

    /// The app's lifecycle, through the one listener (`AppLifecycle`, called first: `.telemetry`, so the log shows
    /// the event before what it caused): active → mark running and upload; background → mark clean, flush, upload
    /// under a grace period; terminate → mark clean; memory warning → note how much is left. Only the app builds a
    /// service (`live` needs `Telemetry.start(process: .app)`); extensions never get here, and there the listener is
    /// never started anyway.
    func observeLifecycle(_ lifecycle: AppLifecycle) {
        lifecycle.register(self, order: .telemetry)
    }

    func becameActive() {
        runtime.markRunning()
        Telemetry.log(.info, .app, "app active", data: Telemetry.memoryData())
        uploadSoon()
    }

    func enteredBackground(deferUpload: Bool = false) {
        Telemetry.log(.info, .app, "app background", data: Telemetry.memoryData())
        #if os(iOS) || os(tvOS)
        // iOS & tvOS: this is where "running" ends. The Mac keeps running behind other apps, so only a
        // terminate clears it there.
        runtime.markClean()
        #endif
        Telemetry.flush()
        guard !deferUpload else { return }
        uploadWithGrace()
    }

    func terminating() {
        Telemetry.log(.info, .app, "app terminate")
        Telemetry.flush()
        runtime.markClean()
    }

    func memoryWarning() {
        Telemetry.log(.warn, .app, "memory warning", data: Telemetry.memoryData())
    }

    /// Keeps the process alive until `done` is signalled or the system's deadline. Nonisolated on purpose:
    /// the system runs the block on a thread of its own, and a block written inside a main-actor type
    /// would be inferred main-actor and trap there.
    nonisolated private static func holdProcess(until done: DispatchSemaphore) {
        #if os(iOS) || os(tvOS)
        ProcessInfo.processInfo.performExpiringActivity(withReason: "cobalt telemetry") { @Sendable expired in
            // the first call holds the process up until the upload ends or the system's deadline (the second call)
            if expired { done.signal() } else { done.wait() }
        }
        #endif
    }

    /// One upload pass that the system lets finish after the app has left the screen.
    private func uploadWithGrace() {
        #if os(iOS) || os(tvOS)
        let done = DispatchSemaphore(value: 0)
        Self.holdProcess(until: done)
        Task {
            _ = await uploader.upload()
            done.signal()
        }
        #else
        uploadSoon()
        #endif
    }
}

extension TelemetryService: LifecycleAware {
    public func lifecycle(_ event: LifecycleEvent, snapshot: LifecycleSnapshot) {
        switch event {
        case .becameActive: becameActive()
        #if os(iOS) || os(tvOS)
        case .didEnterBackground: enteredBackground(deferUpload: snapshot.power.deferBackgroundTelemetryUpload)
        #else
        // the Mac's "background" has always been "another app is in front" (it used NSApplicationDidResignActive);
        // the listener hears the Will form, a moment earlier
        case .willResignActive: enteredBackground(deferUpload: snapshot.power.deferBackgroundTelemetryUpload)
        #endif
        case .willTerminate: terminating()
        case .memoryWarning: memoryWarning()
        default: break
        }
    }
}
