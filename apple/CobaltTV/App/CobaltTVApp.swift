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

private enum TVTab: Hashable {
    case wallpaper
    case gallery
    case watch
    case account
}

private struct TVRootShell: View {
    let appModel: AppModel

    @State private var selectedTab: TVTab = .wallpaper
    @State private var wallpaperModel = TVWallpaperModel()
    @State private var streamHost = TVStreamHost()
    @State private var isPureWallpaper = false
    @State private var isWatchingFullscreen = false
    @State private var lifecycleSnapshot = AppLifecycle.shared.snapshot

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

                    Tab("Gallery", systemImage: "square.grid.2x2.fill", value: TVTab.gallery) {
                        TVGalleryScreen(
                            appModel: appModel,
                            wallpaper: wallpaperModel,
                            isSignedIn: isSignedIn,
                            onOpenAccount: { selectedTab = .account },
                            onPlayWallpaper: { selectedTab = .wallpaper }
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
        .task {
            for await next in AppLifecycle.shared.snapshots() where next != lifecycleSnapshot {
                lifecycleSnapshot = next
            }
        }
        .task {
            await appModel.refreshServer()
            if isSignedIn {
                await appModel.twitch.load(force: false)
            }
        }
        .onChange(of: selectedTab) { _, next in
            // Release wallpaper video decoders while browsing or watching multi-streams.
            if next != .wallpaper {
                wallpaperModel.deactivate()
            }
        }
        .onChange(of: isWatchingFullscreen) { _, watching in
            if watching {
                wallpaperModel.deactivate()
            }
            updateIdleTimer()
        }
        .onChange(of: shouldKeepScreenAwake) { _, _ in
            updateIdleTimer()
        }
        .onAppear {
            updateIdleTimer()
        }
    }

    private func updateIdleTimer() {
        UIApplication.shared.isIdleTimerDisabled = shouldKeepScreenAwake
    }
}
