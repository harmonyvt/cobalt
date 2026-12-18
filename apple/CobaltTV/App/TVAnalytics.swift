import CobaltKit
import Foundation
@preconcurrency import PostHog
import Synchronization
import UIKit

/// PostHog analytics wrapper for Apple TV (`CobaltTV`, APP-API-CONTRACT 58, `apple/ARCHITECTURE.md` rule 6).
///
/// The only file in `CobaltTV` that imports `PostHog`: the rest of the Apple TV target calls
/// `TVAnalytics.screen(_:)` / `TVAnalytics.event(_:values:)`.
///
/// - Remote off-switch: the project token and host come exclusively from `GET /capabilities` (`posthog`),
///   so the token is never embedded in the binary and disabling PostHog on the server turns it off without
///   an app update.
/// - One person: identifies as `owner` (matching the Cloudflare Worker and iOS/macOS apps) and sets
///   `AnalyticsContext.setSessionProvider` so server `op` events and `POST /telemetry` logs correlate with
///   Apple TV sessions via `x-capy-session` and `x-capy-install`.
/// - Off-main serialization: PostHog `capture`, `screen`, `register`, and `flush` run on a dedicated serial
///   `.utility` queue so the main thread stays display-only (rule 1).
/// - No session replay on tvOS.
@MainActor
enum TVAnalytics {
    private static var configured: PostHogProject?
    private static var running = false
    /// Deferred first start waiting until after the first frame is committed on screen.
    private static var starting: Task<Void, Never>?
    /// Lifecycle observer registered once with `AppLifecycle.shared` (held strongly here since `AppLifecycle`
    /// retains subscribers weakly).
    private static var lifecycle: TVAnalyticsLifecycle?

    /// Whether PostHog is currently active and capturing events.
    static var isRunning: Bool { running }

    /// Cross-thread flag so `event(_:values:)` can fast-path without hopping to `@MainActor`.
    nonisolated private static let live = Atomic<Bool>(false)

    /// Tracks whether the first `sync` decision has completed (either started or explicitly disabled).
    nonisolated private static let settled = Atomic<Bool>(false)

    /// Small bounded queue for early launch events fired before the deferred 100 ms PostHog startup completes.
    nonisolated private static let pendingEarly = Mutex<[(name: String, values: [String: TelemetryValue])]>([])
    nonisolated private static let maxPendingEarly = 32

    /// Serial off-main queue preserving event and super-property registration order.
    nonisolated private static let queue = DispatchQueue(label: "com.capybaraharmony.cobalt.tv.analytics", qos: .utility)

    /// Starts, stops, or leaves the PostHog SDK running according to `capabilities.postHog` and `settings.sendTelemetry`.
    /// Cheap; call whenever capabilities, auth state, or telemetry settings change.
    static func sync(model: AppModel) {
        ensureLifecycle()
        HangSampler.shared.start { report in
            Task { @MainActor in
                let screen = TVAnalytics.currentScreen
                PerfHarness.shared.recordHang(
                    stallMs: report.stallMs,
                    screen: screen,
                    samples: report.samples.map { PerfHangStack(atMs: $0.atMs, frames: $0.frames) }
                )
                if TVAnalytics.isRunning {
                    var values: [String: TelemetryValue] = [
                        "ms": .int(report.stallMs),
                        "screen": .string(screen),
                        "samples": .int(report.samples.count),
                    ]
                    if let top = report.samples.first?.frames.prefix(10) {
                        values["top"] = .string(top.joined(separator: " | "))
                    }
                    TVAnalytics.event("hang_stack", values: values)
                }
            }
        }
        let project = model.isPreview ? nil : model.capabilities.postHog
        let wanted = project != nil && model.settings.sendTelemetry

        if wanted {
            if configured == nil {
                if starting == nil {
                    starting = Task { @MainActor in
                        await afterFirstFrame()
                        starting = nil
                        guard configured == nil, !model.isPreview,
                              let now = model.capabilities.postHog,
                              model.settings.sendTelemetry
                        else {
                            if model.capabilities != .unknown || !model.settings.sendTelemetry {
                                settleDisabled()
                            }
                            return
                        }
                        timedSetup(now)
                        configured = now
                        sync(model: model)
                    }
                }
                return
            }

            if PostHogSDK.shared.isOptOut() {
                PostHogSDK.shared.optIn()
            }
            let wasRunning = running
            running = true
            settled.store(true, ordering: .relaxed)
            live.store(true, ordering: .relaxed)

            if !screenSent {
                screen(currentScreen)
            }
            EngineClock.flush = { values in TVAnalytics.event("engine_ops", values: values) }
            AnalyticsContext.setSessionProvider { PostHogSDK.shared.getSessionId() }

            let buffered = pendingEarly.withLock { items -> [(name: String, values: [String: TelemetryValue])] in
                let copy = items
                items.removeAll()
                return copy
            }
            queue.async {
                Telemetry.refreshForegroundSession()
                guard live.load(ordering: .relaxed) else { return }
                for item in buffered {
                    PostHogSDK.shared.capture(item.name, properties: properties(item.values))
                }
            }
            if !wasRunning {
                model.telemetry?.uploadSoon()
            }
        } else {
            if model.capabilities != .unknown || !model.settings.sendTelemetry {
                settleDisabled()
            }
            guard running else { return }
            EngineClock.flush = nil
            PostHogSDK.shared.optOut()
            running = false
            live.store(false, ordering: .relaxed)
            AnalyticsContext.setSessionProvider(nil)
        }
    }

    private static func settleDisabled() {
        settled.store(true, ordering: .relaxed)
        pendingEarly.withLock { $0.removeAll() }
    }

    private static func timedSetup(_ project: PostHogProject) {
        EngineClock.measure("launch.posthog") { setup(project) }
    }

    private static func setup(_ project: PostHogProject) {
        let config = PostHogConfig(projectToken: project.token, host: project.host.absoluteString)
        config.captureApplicationLifecycleEvents = true
        // SwiftUI tvOS views are named explicitly via `TVAnalytics.screen(_:)`.
        config.captureScreenViews = false
        // Apple TV is AC-powered; ship diagnostic batches promptly while still flushing on background.
        config.flushAt = 20
        config.flushIntervalSeconds = 30

        PostHogSDK.shared.setup(config)

        let installID = TelemetryInstall.id()
        let appInfo = TelemetryAppInfo.current(process: .app)
        PostHogSDK.shared.identify(
            "owner",
            userProperties: [
                "platform": "tvos",
                "install": installID,
            ]
        )
        queue.async {
            PostHogSDK.shared.register([
                "platform": "tvos",
                "install": installID,
                "app_version": appInfo.version,
                "app_build": appInfo.build,
                "os_version": appInfo.os,
                "device": appInfo.device,
            ])
        }
    }

    private static func afterFirstFrame() async {
        await Task.yield()
        try? await Task.sleep(for: .milliseconds(100))
    }

    private static func ensureLifecycle() {
        guard lifecycle == nil else { return }
        let subscriber = TVAnalyticsLifecycle()
        lifecycle = subscriber
        AppLifecycle.shared.register(subscriber, order: .telemetry)
    }

    /// Drains engine timings and flushes queued PostHog events before tvOS suspends the process.
    fileprivate static func flushForBackground() {
        EngineClock.drain()
        guard running else { return }
        let app = UIApplication.shared
        let taskID = Mutex<UIBackgroundTaskIdentifier>(.invalid)
        let id = app.beginBackgroundTask(withName: "cobalt.tv.analytics.flush") {
            let expired = taskID.withLock { slot -> UIBackgroundTaskIdentifier in
                let prev = slot
                slot = .invalid
                return prev
            }
            if expired != .invalid {
                Task { @MainActor in UIApplication.shared.endBackgroundTask(expired) }
            }
        }
        taskID.withLock { $0 = id }
        queue.async {
            if live.load(ordering: .relaxed) {
                PostHogSDK.shared.flush()
            }
            let finished = taskID.withLock { slot -> UIBackgroundTaskIdentifier in
                let prev = slot
                slot = .invalid
                return prev
            }
            if finished != .invalid {
                Task { @MainActor in UIApplication.shared.endBackgroundTask(finished) }
            }
        }
    }

    // MARK: - Screens & Events

    private(set) static var currentScreen = "tv.wallpaper"
    private static var screenSent = false

    /// Records the active Apple TV screen (`$screen`) and registers it as the `screen` super property.
    static func screen(_ name: String) {
        guard name != currentScreen || !screenSent else { return }
        currentScreen = name
        guard running else { return }
        screenSent = true
        queue.async {
            guard live.load(ordering: .relaxed) else { return }
            PostHogSDK.shared.register(["screen": name])
            PostHogSDK.shared.screen(name)
        }
    }

    /// Captures a flat, privacy-safe event from any thread or actor. Never pass URLs, channel titles, tokens, or PII.
    nonisolated static func event(_ name: String, values: [String: TelemetryValue] = [:]) {
        if live.load(ordering: .relaxed) {
            queue.async {
                guard live.load(ordering: .relaxed) else { return }
                PostHogSDK.shared.capture(name, properties: properties(values))
            }
            return
        }
        guard !settled.load(ordering: .relaxed) else { return }
        pendingEarly.withLock { items in
            if items.count < maxPendingEarly {
                items.append((name: name, values: values))
            }
        }
    }

    /// Clamps and strips sensitive tokens/URLs from short diagnostic reason strings before sending.
    nonisolated static func sanitizedReason(_ raw: String, maxChars: Int = 140) -> String {
        let singleLine = raw
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !singleLine.isEmpty else { return "unknown" }
        // Redact embedded URLs or credentials if an upstream error message included one.
        let tokens = singleLine.split(separator: " ").map { token -> String in
            let lower = token.lowercased()
            if lower.contains("http://") || lower.contains("https://") || lower.contains("wss://") || lower.contains("ws://") {
                return "[url]"
            }
            if lower.contains("token=") || lower.contains("sig=") || lower.contains("api-key") || lower.contains("bearer") {
                return "[redacted]"
            }
            return String(token)
        }
        let cleaned = tokens.joined(separator: " ")
        return cleaned.count > maxChars ? String(cleaned.prefix(maxChars)) : cleaned
    }

    nonisolated private static func properties(_ values: [String: TelemetryValue]) -> [String: Any] {
        var props: [String: Any] = ["platform": "tvos"]
        props.reserveCapacity(values.count + 1)
        for (key, value) in values {
            switch value {
            case .string(let s): props[key] = s
            case .int(let i): props[key] = i
            case .double(let d): props[key] = d.isFinite ? d : 0
            case .bool(let b): props[key] = b
            }
        }
        return props
    }
}

@MainActor
private final class TVAnalyticsLifecycle: LifecycleAware {
    func lifecycle(_ event: LifecycleEvent, snapshot: LifecycleSnapshot) {
        HangSampler.shared.setMode(snapshot.isActive ? snapshot.power.hangSamplerMode : .paused)
        if event == .didEnterBackground || event == .willTerminate {
            TVAnalytics.flushForBackground()
        }
    }
}
