import CobaltKit
import SwiftUI

/// Simulator evidence and design review: `-previewScenario happy` runs the app over
/// `AppModel.preview(<scenario>)`; `-previewScript idle|input|render` then drives the pipeline,
/// and `-previewTab save|library|settings` picks the tab. Without the argument the app is live.
/// Debug builds only.
@MainActor
private enum LaunchConfig {
    static func makeModel() -> AppModel {
        if let perf = PerfHarness.shared.config {
            if perf.mode == .preview {
                let scenario = PreviewScenario(rawValue: perf.previewScenarioRaw) ?? .happy
                let model = AppModel.preview(scenario)
                model.selectedTab = .library
                return model
            }
            return AppModel.live(localModelBackend: LocalModelRuntimeFactory.makeDefault())
        }
        #if DEBUG
        let defaults = UserDefaults.standard
        // `-previewQueue busy|quiet|localOnly`: the app over `AppModel.previewQueue(<state>)` (work in motion, so the
        // toolbar button carries its badge); `-previewTab queue` then opens the queue sheet. Wins over `-previewScenario`.
        if let raw = defaults.string(forKey: "previewQueue"),
           let state: QueuePreviewState = ["busy": .busy, "quiet": .quiet, "localOnly": .localOnly, "off": .off][raw] {
            let model = AppModel.previewQueue(state)
            if let tabRaw = defaults.string(forKey: "previewTab"), let tab = AppTab(rawValue: tabRaw) { model.selectedTab = tab }
            return model
        }
        if let raw = defaults.string(forKey: "previewScenario"), let scenario = PreviewScenario(rawValue: raw) {
            let model = AppModel.preview(scenario)
            Pasteboard.override = scenario.pasteText
            if let tabRaw = defaults.string(forKey: "previewTab"), let tab = AppTab(rawValue: tabRaw) {
                model.selectedTab = tab
                if tab == .library, model.library.posts.indices.contains(1) {
                    model.library.expandedPostID = model.library.posts[1].id
                }
            }
            // `-previewPhotos album:adding` (access: notAsked|album|limited|addOnly|denied; state: off|needsKeep|
            // enabled|paused|adding|outOfSpace|gaveUp) and `-previewPlacement album|library`: the photos album
            // in any state, and the "save to photos" button's two placed states
            PhotosPreviewState.applyLaunchArgument(to: model)
            switch defaults.string(forKey: "previewPlacement") {
            case "album": model.pipeline.previewPhotosPlacement(.inAlbum)
            case "library": model.pipeline.previewPhotosPlacement(.inLibrary)
            default: break
            }
            return model
        }
        #endif
        return AppModel.live(localModelBackend: LocalModelRuntimeFactory.makeDefault())
    }

    #if DEBUG
    private static var scriptStarted = false
    private static var liveStarted = false

    /// `-previewLive` (iOS), from the scene's `.task` (`Activity.request` needs a scene), once.
    static func runDebugLiveIfRequested() {
        #if os(iOS)
        guard !liveStarted else { return }
        liveStarted = true
        DebugLive.runIfRequested()
        #endif
    }

    /// `-previewScript`, from the scene's `.task`, once however many windows the scene opens.
    static func runPreviewScriptIfRequested(_ model: AppModel) async {
        let defaults = UserDefaults.standard
        guard !scriptStarted,
              let raw = defaults.string(forKey: "previewScenario"), let scenario = PreviewScenario(rawValue: raw),
              let scriptRaw = defaults.string(forKey: "previewScript"), let script = PreviewScript(rawValue: scriptRaw)
        else { return }
        scriptStarted = true
        await runPreviewScript(script, scenario: scenario, pipeline: model.pipeline)
        // `-previewRuns 2`: after the focused planet has been up a few seconds, drop it and run the whole flow
        // again in the same process (evidence of what is a first-use cost and what is not)
        for _ in 1..<max(1, defaults.integer(forKey: "previewRuns")) {
            try? await Task.sleep(for: .seconds(3.5))
            model.pipeline.reset()
            try? await Task.sleep(for: .seconds(1.5))
            await runPreviewScript(script, scenario: scenario, pipeline: model.pipeline)
        }
    }
    #endif
}

@main
struct CobaltApp: App {
    #if os(iOS)
    @UIApplicationDelegateAdaptor(CobaltAppDelegate.self) private var delegate
    #else
    @NSApplicationDelegateAdaptor(CobaltAppDelegate.self) private var delegate
    #endif
    @State private var model: AppModel
    #if os(macOS)
    /// The menu bar icon's switch, read here for `MenuBarExtra(isInserted:)`. Not `model.settings.menuBarExtra`: that is an
    /// `@Observable` read in the scene body, and the scene body must read none (the #113 loops). `@AppStorage` is
    /// SwiftUI's own dependency on UserDefaults, which is where `Settings.menuBarExtra` stores it (same key, same default,
    /// on the Mac `AppGroup.defaults()` is `.standard`), and the settings row is the only writer. Only a debug sandbox run
    /// stores it in another suite; there the icon follows its default.
    @AppStorage("menuBarExtra") private var showMenuBarExtra = true
    #endif

    init() {
        PerfHarness.shared.noteAppInit()
        #if os(macOS)
        MonochromeAccent.apply()
        #if DEBUG
        MonochromeAccent.probeIfRequested()
        #endif
        #endif
        CobaltFont.register()
        let model = LaunchConfig.makeModel()
        #if os(macOS)
        MenuBarPresence.shared.staysRunning = model.settings.menuBarExtra
        #endif
        _model = State(initialValue: model)
        #if os(macOS)
        FinderDomain.install(model)
        MenuBarFinderWiring.connect(model)
        QuickSave.install(model)
        #endif
        // Shortcuts, Siri and Spotlight run in this process, before any scene (CONTRACT-PARALLEL 15.2)
        IntentDependencies.register(model)
        // The swarm buttons (Live Activity intents, notification actions) call the API with this model's session client;
        // the system may launch the app in the background just to run one, so this is set before any scene.
        model.installSwarmIntentHost()
        model.twitchClips.onRenderTelemetry = { job in
            let edit = job.draftSnapshot.edit
            switch job.state {
            case .done:
                var values: [String: TelemetryValue] = [
                    "ok": .bool(true),
                    "orientation": .string(edit.orientation.rawValue),
                    "layout": .string(edit.layout.rawValue),
                    "chat_enabled": .bool(edit.chat.enabled),
                    "chat_placement": .string(edit.chat.placement.rawValue),
                    "chat_look": .string(edit.chat.look.rawValue),
                    "show_emotes": .bool(edit.chat.showEmotes),
                    "show_badges": .bool(edit.chat.showBadges),
                    "show_paints": .bool(edit.chat.showPaints),
                ]
                if let stats = job.stats {
                    values["render_ms"] = .int(stats.renderMs)
                    values["chat_entries"] = .int(stats.chatEntries)
                    values["emotes_prefetched"] = .int(stats.emotesPrefetched)
                    values["animated_emotes"] = .int(stats.animatedEmotes)
                    values["badges_prefetched"] = .int(stats.badgesPrefetched)
                    values["overlay_rasterizations"] = .int(stats.overlayRasterizations)
                }
                Analytics.event("twitch_clip_render", values: values)
            case .failed:
                Analytics.event("twitch_clip_render", values: [
                    "ok": .bool(false),
                    "orientation": .string(edit.orientation.rawValue),
                    "layout": .string(edit.layout.rawValue),
                    "chat_enabled": .bool(edit.chat.enabled),
                    "show_emotes": .bool(edit.chat.showEmotes),
                ])
            case .queued, .rendering, .uploading:
                break
            }
        }
        SwarmNotifier.registerCategory()
        SwarmNotifier.shared.start(model)
        #if os(macOS)
        DockBadge.follow(model)
        #endif
        #if DEBUG
        // Before any scene exists, like a notification tap that launches the app.
        DebugHooks.runIfRequested(model)
        #endif
    }

    var body: some Scene {
        mainWindow
        #if os(macOS)
        // Settings are the system's: ⌘, opens this window, and the app menu names it.
        SwiftUI.Settings {
            SettingsScreen(model: model)
                .publishesLifecycle()
                .cobaltRoot(model: model)
                .frame(width: 560, height: 740)
        }
        EditorWindow(model: model)
        menuBar
        #endif
    }

    #if os(iOS)
    private var mainWindow: some Scene {
        // Keep `WindowGroup`'s direct generic content an internal concrete view (`CobaltWindowRoot`), not a stack of
        // `.modifier(...)` wrappers containing `private` structs (`PublishesLifecycle`, `AnalyticsKey`, SwiftUI's
        // `SceneBridgeReader`). SwiftUI keys `@SceneStorage` restoration on `String(reflecting: Content.self)` when a
        // `WindowGroup` has no explicit ID; `private` types reflect with `(unknown context at $<ASLR>)`, which changes
        // on every process launch and causes iOS to discard the saved scene state (`@SceneStorage("pane")`).
        WindowGroup { CobaltWindowRoot(model: model) }
            // A background download the share sheet started (the original, CONTRACT-SYNC.md decision 6)
            // finished while cobalt was not running: iOS launches the app and hands over the session.
            // The foreground catch-up (photos refresh, reconcile) is `pickUpSharedJobs` in AppShell.
            .backgroundTask(.urlSession(matching: AppModel.ownsBackgroundSession)) { [model] identifier in
                await model.handleBackgroundDownloads(identifier: identifier)
            }
    }
    #else
    /// One window, not a `WindowGroup`: a group opens another window for every `cobalt-apple://` link
    /// (each with its own copy of the shell over the same model), and the Mac app has one model.
    private var mainWindow: some Scene {
        // Nothing observable is read here or in `.commands`. `Scene.commands` runs the builder from the app body's
        // update. An `@Observable` read in that builder (this used to read the wallpaper object and
        // `model.capabilities` from the menu item) marks the graph dirty before the update finishes.
        // Launch collides with a window being miniaturized or closed — the menu bar extra's window,
        // or a restored minimized window — and `updateRootHost` flushes that graph, which builds the
        // commands again, until the stack overflows. `StageWallpaperCommand` is a view: it reads the
        // wallpaper and the capabilities in its own body, which is an ordinary view graph.
        let model = model
        return Window("capystore", id: "main") { CobaltWindowRoot(model: model) }
            // Fill the usable desktop on first open. SwiftUI still restores a user-resized window.
            .defaultWindowPlacement { _, context in
                let desktop = context.defaultDisplay.visibleRect
                return WindowPlacement(desktop.origin, size: desktop.size)
            }
            .defaultLaunchBehavior(.presented)
            // ⌘V is not a menu command here: the system's Paste reaches the window's paste destination, and a text field
            // that has the focus (the `name it` sheet's) takes it first (`AppShell.PasteAnywhere`, CONTRACT-PARALLEL 4.1)
            .commands {
                CommandGroup(after: .newItem) {
                    Button(Copy.trimNewWebp, systemImage: Symbol.trim) { trimSelected(model) }
                        .keyboardShortcut("t", modifiers: .command)
                }
                // the studio canvas behind the desktop icons; off works without opening the tab
                CommandGroup(after: .toolbar) {
                    StageWallpaperCommand(model: model)
                }
            }
    }

    /// The menu bar icon. `isInserted` is the settings switch (on unless the owner turns it off).
    /// `.window` is the popover, not a pull-down menu.
    private var menuBar: some Scene {
        // `showMenuBarExtra` is `@AppStorage` (see its comment), so this scene still updates when the settings row
        // changes, and no `@Observable` is read here.
        //
        // The binding is constant. `MenuBarExtra` writes `isInserted` while it creates its window
        // and again when that window is closed or miniaturized (launch does both). Writing that
        // through `settings.menuBarExtra` used to publish an observation the body had just read,
        // so the scene list and `.commands` rebuilt from inside `updateRootHost` and never settled.
        // The settings row is the only control; the extra does not get to change the switch.
        // `MenuBarPresence.staysRunning` is not set here (a scene body writes nothing): `init` and the window's
        // `onChange` of the setting do.
        return MenuBarExtra(isInserted: .constant(showMenuBarExtra)) {
            MenuBarPopover(model: model)
                .publishesLifecycle()
        } label: {
            MenuBarLabel(model: model)
        }
        .menuBarExtraStyle(.window)
    }
    #endif
}

/// Concrete `internal` root view for `WindowGroup` / `Window` so SwiftUI's automatic `com.apple.SwiftUI.sceneID`
/// reflects as `SwiftUI.WindowGroup<Cobalt.CobaltWindowRoot>-1` with zero `private`-type ASLR addresses.
struct CobaltWindowRoot: View {
    let model: AppModel

    /// What the scene does once its content is up (its `.task`): takes the notification taps, and
    /// runs the debug launch flags that need a live scene.
    private func sceneStarted() async {
        #if DEBUG
        DebugHooks.log("CobaltApp scene .task")
        #endif
        LinkInbox.shared.install { [model] url in handleAppLink(url, model: model) }
        #if os(macOS)
        // the studio wallpaper, when it was on (once, however often the window opens again)
        StageWallpaper.shared.restoreAtLaunch(model)
        #endif
        #if DEBUG
        LaunchConfig.runDebugLiveIfRequested()
        await LaunchConfig.runPreviewScriptIfRequested(model)
        #endif
        await PerfDriver.runIfRequested(model)
    }

    /// The shell; with `-previewPhotosOnly 1` (debug) just the photos section, for one-state screenshots.
    @ViewBuilder
    private var rootContent: some View {
        #if DEBUG && os(iOS)
        if UserDefaults.standard.bool(forKey: "previewPhotosOnly") {
            PhotosSectionEvidence(model: model).cobaltRoot(model: model)
        } else {
            AppShell(model: model)
        }
        #else
        AppShell(model: model)
        #endif
    }

    var body: some View {
        rootContent
            .onOpenURL { url in
                #if DEBUG
                DebugHooks.log("onOpenURL \(SevenTvLink.redacted(url))")
                #endif
                handleAppLink(url, model: model)
            }
            .task { await sceneStarted() }
            // every window's views read `\.lifecycle` (AppLifecycle), and the launch marker is written
            .publishesLifecycle()
            // PostHog (APP-API-CONTRACT 58): starts once the server names its project, follows the two switches
            .onChange(of: AnalyticsKey(model), initial: true) { Analytics.sync(model: model) }
            #if os(macOS)
            .frame(minWidth: 900, minHeight: 600)
            // the window is found by identifier and opened again by the Dock (`MacWindows`)
            .registersMainWindow()
            // closing the last window must not quit while the icon is up: set from the view, where reading is allowed
            .onChange(of: model.settings.menuBarExtra, initial: true) { _, on in
                MenuBarPresence.shared.staysRunning = on
            }
            #endif
    }
}

#if os(macOS)
/// View ▸ "studio wallpaper": a checkmark item. On reads the stage first when the tab has not; it can be turned on only
/// while the server has the studio, and off always.
///
/// This is a view, so it reads the wallpaper object and `model.capabilities` in its own body (a menu's content is an
/// ordinary view graph, unlike the `.commands` builder that only names this view). The checkmark is the snapshot the
/// body took; the menu writes that same value back while the menus are built, and applying it would turn the wallpaper
/// on or off by itself, so `changes(to:)` lets only a different value through.
private struct StageWallpaperCommand: View {
    let model: AppModel

    var body: some View {
        let menu = StudioWallpaperMenu(
            isOn: StageWallpaper.shared.isOn, stageAvailable: model.capabilities.stage)
        Toggle(Copy.Stage.wallpaperMenu, isOn: Binding(
            get: { menu.isOn },
            set: { on in
                guard menu.changes(to: on) else { return }
                if on { StageWallpaper.shared.turnOn(model) } else { StageWallpaper.shared.hide() }
            }))
            .disabled(!menu.canToggle)
    }
}
#endif

/// What `Analytics.sync` depends on, so the scene calls it again exactly when one of them changes.
private struct AnalyticsKey: Equatable {
    let project: PostHogProject?
    let send: Bool
    let record: Bool
    @MainActor init(_ model: AppModel) {
        project = model.capabilities.postHog
        send = model.settings.sendTelemetry
        record = model.settings.recordSessions
    }
}
