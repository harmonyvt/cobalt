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
        TVFont.registerFonts()
        _model = State(initialValue: AppModel.live())
    }

    var body: some Scene {
        WindowGroup {
            TVRootShell(appModel: model)
                .preferredColorScheme(.dark)
        }
    }
}

private enum TVTab: String, Hashable {
    case wallpaper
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
    @State private var isPureWallpaper = false
    @State private var isWatchingFullscreen = false
    @State private var lifecycleSnapshot = AppLifecycle.shared.snapshot
    @State private var didReportLaunch = false

    private var isSignedIn: Bool {
        appModel.settings.apiKey() != nil && appModel.capabilities.key != .invalid
    }

    private var shouldKeepScreenAwake: Bool {
        (selectedTab == .wallpaper && wallpaperModel.phase == .running && !wallpaperModel.snapshot.isPaused)
            || (isWatchingFullscreen && !streamHost.activeChannels.isEmpty && !streamHost.isPaused)
    }

    var body: some View {
        Group {
            if isWatchingFullscreen && !streamHost.activeChannels.isEmpty {
                TVWatchStageView(
                    appModel: appModel,
                    host: streamHost,
                    onClose: {
                        isWatchingFullscreen = false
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
                            }
                        )
                    }
                }
            }
        }
        .environment(\.lifecycle, lifecycleSnapshot)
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
            await appModel.refreshServer()
            TVAnalytics.sync(model: appModel)
            if isSignedIn {
                await appModel.twitch.load(force: false)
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
        }
        .onChange(of: isPureWallpaper) { _, pure in
            TVAnalytics.screen(pure ? "tv.wallpaper.pure" : "tv.\(selectedTab.rawValue)")
        }
        .onChange(of: isWatchingFullscreen) { _, watching in
            if watching {
                wallpaperModel.deactivate()
                TVAnalytics.screen("tv.watch.stage")
            } else {
                TVAnalytics.screen("tv.\(selectedTab.rawValue)")
            }
            updateIdleTimer()
        }
        .onChange(of: shouldKeepScreenAwake) { _, _ in
            updateIdleTimer()
        }
        .onAppear {
            updateIdleTimer()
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

    private func updateIdleTimer() {
        UIApplication.shared.isIdleTimerDisabled = shouldKeepScreenAwake
    }
}
