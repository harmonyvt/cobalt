import CobaltKit
import SwiftUI
import UIKit

// Capystore Apple TV entry point (`CobaltTV`):
// - `CobaltTVAppDelegate` starts `AppLifecycle.shared` before any window appears (`apple/ARCHITECTURE.md` rule 9).
// - `CobaltTVApp.body` reads zero live `@Observable` state (rule 10).
// - `TVRootShell` publishes `\.lifecycle`, disables tvOS screen sleep while displaying ambient wallpaper or watching
//   live multi-streams, and presents the three Apple TV experiences: Wallpaper, Watch, and Account.

final class CobaltTVAppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        AppLifecycle.shared.start()
        return true
    }
}

@main
struct CobaltTVApp: App {
    @UIApplicationDelegateAdaptor(CobaltTVAppDelegate.self) private var delegate
    @State private var model: AppModel

    init() {
        PerfHarness.shared.noteAppInit()
        TVFont.registerFonts()
        _model = State(initialValue: Self.makeModel())
    }

    private static func makeModel() -> AppModel {
        if let perf = PerfHarness.shared.config {
            if perf.mode == .preview {
                let scenario = PreviewScenario(rawValue: perf.previewScenarioRaw) ?? .happy
                return AppModel.preview(scenario)
            }
            return AppModel.live()
        }
        #if DEBUG
        if let raw = UserDefaults.standard.string(forKey: "previewScenario"),
           let scenario = PreviewScenario(rawValue: raw) {
            return AppModel.preview(scenario)
        }
        #endif
        return AppModel.live()
    }

    var body: some Scene {
        WindowGroup {
            TVRootShell(appModel: model)
                .preferredColorScheme(.dark)
        }
    }
}

enum TVTab: String, Hashable {
    case wallpaper
    case gallery
    case sevenTv
    case watch
    case account
}

/// What `TVAnalytics.sync(model:)` depends on so the shell re-syncs whenever capabilities, telemetry opt-in, or auth change.
private struct TVAnalyticsKey: Equatable {
    let project: PostHogProject?
    let send: Bool
    let hasKey: Bool
    let keyState: KeyState

    @MainActor init(_ model: AppModel) {
        project = model.capabilities.postHog
        send = model.settings.sendTelemetry
        hasKey = model.settings.hasAPIKey
        keyState = model.capabilities.key
    }
}

private struct TVRootShell: View {
    let appModel: AppModel

    @State private var selectedTab: TVTab = .wallpaper
    @State private var wallpaperModel = TVWallpaperModel()
    @State private var streamHost = TVStreamHost()
    @State private var handoffReceiver = TVHandoffReceiver()
    @State private var isPureWallpaper = false
    @State private var isWatchingFullscreen = false
    @State private var showChatEmotes = false
    @State private var tvStateRevision = 0
    @State private var lifecycleSnapshot = AppLifecycle.shared.snapshot
    @State private var didReportLaunch = false

    private var isSignedIn: Bool {
        appModel.isPreview || (appModel.settings.apiKey() != nil && appModel.capabilities.key != .invalid)
    }

    private var shouldKeepScreenAwake: Bool {
        (selectedTab == .wallpaper && wallpaperModel.phase == .running && !wallpaperModel.isUserPaused)
            || (isWatchingFullscreen && !streamHost.activeChannels.isEmpty && !streamHost.isPaused)
    }

    private var currentPresenceMode: TVPresenceMode {
        if isWatchingFullscreen && !streamHost.activeChannels.isEmpty {
            return .watching
        }
        if isPureWallpaper || selectedTab == .wallpaper {
            return .wallpaper
        }
        switch selectedTab {
        case .wallpaper: return .wallpaper
        case .gallery: return .gallery
        case .sevenTv: return .sevenTv
        case .watch: return .watchLobby
        case .account: return .account
        }
    }

    var body: some View {
        Group {
            if isWatchingFullscreen && !streamHost.activeChannels.isEmpty {
                TVWatchStageView(
                    appModel: appModel,
                    host: streamHost,
                    onClose: {
                        isWatchingFullscreen = false
                    },
                    onOpenChatEmotes: {
                        showChatEmotes = true
                    }
                )
            } else if isPureWallpaper {
                TVWallpaperScreen(
                    appModel: appModel,
                    wallpaper: wallpaperModel,
                    isSignedIn: isSignedIn,
                    onOpenAccount: {
                        isPureWallpaper = false
                        selectedTab = .account
                    },
                    isFullscreenActive: $isPureWallpaper
                )
            } else {
                TabView(selection: $selectedTab) {
                    Tab("Wallpaper", systemImage: "photo.on.rectangle.angled", value: TVTab.wallpaper) {
                        TVWallpaperScreen(
                            appModel: appModel,
                            wallpaper: wallpaperModel,
                            isSignedIn: isSignedIn,
                            onOpenAccount: { selectedTab = .account },
                            isFullscreenActive: $isPureWallpaper
                        )
                    }

                    Tab("Gallery", systemImage: "square.grid.2x2.fill", value: TVTab.gallery) {
                        TVGalleryScreen(
                            appModel: appModel,
                            wallpaper: wallpaperModel,
                            isSignedIn: isSignedIn,
                            onOpenAccount: { selectedTab = .account },
                            onPlayWallpaper: { selectedTab = .wallpaper }
                        )
                    }

                    Tab("7TV", systemImage: "face.smiling.inverse", value: TVTab.sevenTv) {
                        TVSevenTvScreen(
                            appModel: appModel,
                            isSignedIn: isSignedIn,
                            onOpenAccount: { selectedTab = .account }
                        )
                    }

                    Tab("Watch", systemImage: "play.tv.fill", value: TVTab.watch) {
                        TVWatchScreen(
                            appModel: appModel,
                            streamHost: streamHost,
                            isSignedIn: isSignedIn,
                            onOpenAccount: { selectedTab = .account },
                            isWatchingFullscreen: $isWatchingFullscreen
                        )
                    }

                    Tab("Account", systemImage: "person.crop.circle", value: TVTab.account) {
                        TVAccountScreen(
                            appModel: appModel,
                            isSignedIn: isSignedIn,
                            onSignedIn: {
                                selectedTab = .wallpaper
                            },
                            onSignedOut: {
                                wallpaperModel.stopCompletely()
                                streamHost.stopAll()
                                isPureWallpaper = false
                                isWatchingFullscreen = false
                                showChatEmotes = false
                            }
                        )
                    }
                }
            }
        }
        .sheet(isPresented: $showChatEmotes) {
            TVChatEmotesSheet(
                appModel: appModel,
                emotes: TVChatSidebar.recentSevenTvEmotes(from: appModel.twitch),
                onDismiss: { showChatEmotes = false }
            )
        }
        .environment(\.lifecycle, lifecycleSnapshot)
        .overlay(alignment: .top) {
            if let message = handoffReceiver.lastBannerMessage {
                HStack(spacing: 12) {
                    Image(systemName: "play.tv.fill")
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(TVColor.focus)
                    Text(message)
                        .font(TVFont.mono(20, weight: .semibold))
                        .foregroundStyle(TVColor.text)
                }
                .padding(.horizontal, 26)
                .padding(.vertical, 14)
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(TVColor.focus.opacity(0.45), lineWidth: 1.5))
                .padding(.top, 36)
                .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.25), value: handoffReceiver.lastBannerMessage)
        // PostHog (APP-API-CONTRACT 58): starts once the server names its project, follows capabilities/auth/settings.
        .onChange(of: TVAnalyticsKey(appModel), initial: true) {
            TVAnalytics.sync(model: appModel)
        }
        .task {
            for await next in AppLifecycle.shared.snapshots() where next != lifecycleSnapshot {
                lifecycleSnapshot = next
            }
        }
        .task {
            handoffReceiver.onHandoff = { payload in
                applyIncomingHandoff(payload)
            }
            handoffReceiver.onControl = { command in
                applyRemoteControl(command)
            }
            streamHost.onStateChanged = {
                bumpAndSyncPresence()
            }
            wallpaperModel.onStateChanged = {
                bumpAndSyncPresence()
            }
            syncPresence()
            handoffReceiver.start(client: appModel.apiClient, isSignedIn: isSignedIn)
            await appModel.refreshServer()
            handoffReceiver.updateAuth(client: appModel.apiClient, isSignedIn: isSignedIn)
            TVAnalytics.sync(model: appModel)
            if isSignedIn {
                await appModel.twitch.load(force: false)
                await appModel.sevenTv.load()
                appModel.twitch.syncGlobalEmotes(force: false)
                handoffReceiver.checkCloudPending()
            }
        }
        .onChange(of: selectedTab) { previous, next in
            TVAnalytics.event("tv_tab_changed", values: [
                "from": .string(previous.rawValue),
                "to": .string(next.rawValue),
            ])
            TVAnalytics.screen("tv.\(next.rawValue)")
            // Release wallpaper video decoders while browsing or watching multi-streams.
            if next != .wallpaper {
                wallpaperModel.deactivate()
            }
            bumpAndSyncPresence()
        }
        .onChange(of: isPureWallpaper) { _, pure in
            TVAnalytics.screen(pure ? "tv.wallpaper.pure" : "tv.\(selectedTab.rawValue)")
            bumpAndSyncPresence()
        }
        .onChange(of: isWatchingFullscreen) { _, watching in
            if watching {
                wallpaperModel.deactivate()
                TVImageLoader.shared.purgeMemory()
                TVAnalytics.screen("tv.watch.stage")
            } else {
                showChatEmotes = false
                TVAnalytics.screen("tv.\(selectedTab.rawValue)")
            }
            updateIdleTimer()
            bumpAndSyncPresence()
        }
        .onChange(of: streamHost.activeChannels) { _, _ in
            bumpAndSyncPresence()
        }
        .onChange(of: isSignedIn) { _, signedIn in
            handoffReceiver.updateAuth(client: appModel.apiClient, isSignedIn: signedIn)
            if signedIn {
                Task {
                    await appModel.twitch.load(force: false)
                    await appModel.sevenTv.load()
                    appModel.twitch.syncGlobalEmotes(force: false)
                }
            }
        }
        .onChange(of: lifecycleSnapshot.phase) { previous, next in
            if next == .active, previous != .active, isSignedIn {
                Task {
                    await appModel.twitch.load(force: false)
                }
            }
        }
        .onChange(of: shouldKeepScreenAwake) { _, _ in
            updateIdleTimer()
        }
        .task {
            await TVPerfDriver.runIfRequested(
                selectTab: { selectedTab = $0 },
                currentScreen: { TVAnalytics.currentScreen }
            )
        }
        .onAppear {
            PerfHarness.shared.noteFirstFrame()
            TVLaunchMarker.firstWindowAppeared()
            updateIdleTimer()
            syncPresence()
            if !didReportLaunch {
                didReportLaunch = true
                TVAnalytics.screen("tv.\(selectedTab.rawValue)")
                TVAnalytics.event("tv_app_opened", values: [
                    "signed_in": .bool(isSignedIn),
                    "server_host": .string(appModel.settings.serverURL.host(percentEncoded: false) ?? "unknown"),
                ])
            }
        }
    }

    private func applyIncomingHandoff(_ payload: TVHandoffPayload) {
        isPureWallpaper = false
        wallpaperModel.deactivate()
        selectedTab = .watch
        streamHost.applyHandoff(payload, store: appModel.twitch)
        isWatchingFullscreen = !streamHost.activeChannels.isEmpty
        updateIdleTimer()
        bumpAndSyncPresence()
        TVAnalytics.event("tv_handoff_received", values: [
            "streamCount": .int(streamHost.activeChannels.count),
            "layoutMode": .string(streamHost.layoutMode.rawValue),
        ])
    }

    private func applyRemoteControl(_ command: TVRemoteControlCommand) -> TVPresenceStatus {
        switch command.action {
        case .wallpaper(let wpAction):
            if isWatchingFullscreen {
                streamHost.stopAll()
                isWatchingFullscreen = false
            }
            selectedTab = .wallpaper
            wallpaperModel.activate(with: appModel)
            wallpaperModel.applyRemoteAction(wpAction) { pure in
                isPureWallpaper = pure
            }
        case .switchMode(let targetMode):
            switch targetMode {
            case .wallpaper:
                if isWatchingFullscreen {
                    streamHost.stopAll()
                    isWatchingFullscreen = false
                }
                selectedTab = .wallpaper
                wallpaperModel.activate(with: appModel)
            case .gallery:
                isPureWallpaper = false
                if isWatchingFullscreen {
                    streamHost.stopAll()
                    isWatchingFullscreen = false
                }
                selectedTab = .gallery
            case .sevenTv:
                isPureWallpaper = false
                if isWatchingFullscreen {
                    streamHost.stopAll()
                    isWatchingFullscreen = false
                }
                selectedTab = .sevenTv
            case .watchLobby:
                isPureWallpaper = false
                isWatchingFullscreen = false
                selectedTab = .watch
            case .watching:
                if !streamHost.activeChannels.isEmpty {
                    isPureWallpaper = false
                    wallpaperModel.deactivate()
                    selectedTab = .watch
                    isWatchingFullscreen = true
                } else {
                    selectedTab = .watch
                }
            case .account:
                isPureWallpaper = false
                isWatchingFullscreen = false
                selectedTab = .account
            }
        default:
            let stillWatching = streamHost.applyRemoteControl(command, store: appModel.twitch)
            if !stillWatching {
                isWatchingFullscreen = false
                showChatEmotes = false
            } else if !isWatchingFullscreen {
                isPureWallpaper = false
                wallpaperModel.deactivate()
                selectedTab = .watch
                isWatchingFullscreen = true
            }
        }
        updateIdleTimer()
        tvStateRevision &+= 1
        let status = buildPresenceStatus()
        handoffReceiver.updatePresence(status)
        return status
    }

    private func bumpAndSyncPresence() {
        tvStateRevision &+= 1
        syncPresence()
    }

    private func buildPresenceStatus() -> TVPresenceStatus {
        streamHost.buildPresenceStatus(
            deviceId: handoffReceiver.deviceId,
            deviceName: handoffReceiver.deviceName,
            mode: currentPresenceMode,
            wallpaper: wallpaperModel.buildRemoteState(isPureFullscreen: isPureWallpaper),
            revisionOverride: tvStateRevision
        )
    }

    private func syncPresence() {
        handoffReceiver.updatePresence(buildPresenceStatus())
    }

    private func updateIdleTimer() {
        UIApplication.shared.isIdleTimerDisabled = shouldKeepScreenAwake
    }
}
