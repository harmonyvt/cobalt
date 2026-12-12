import AVFoundation
import CobaltKit
import SwiftUI
import UIKit

// Full-bleed Apple TV Gallery Ambient Wallpaper.
// Draws the 1920 × 1080 logical canvas scaled edge-to-edge on the TV directly from the user's Capystore
// Gallery / Library (Whole Library, Search, Collection, or Set), with animated WebP/GIFs, hardware-capped
// looping videos (`KeyedStream`-enabled for private files too), zero-black-flash `cur`/`next` slot swaps,
// and the signature `#2f8af9`-framed spotlight video on top. Uses a zero-visual-chrome UIKit Siri Remote
// catcher so Pure Wallpaper never paints tvOS focus rings or white overlays.

struct TVWallpaperScreen: View {
    let appModel: AppModel
    let wallpaper: TVWallpaperModel
    let isSignedIn: Bool
    let onOpenAccount: () -> Void
    @Binding var isFullscreenActive: Bool

    @Environment(\.lifecycle) private var lifecycle
    @State private var sessionToken = UUID()
    @State private var showHUD = false
    @State private var showSourcePicker = false
    @State private var showLayoutPicker = false
    @State private var hudHideTask: Task<Void, Never>?
    @State private var lastPlayPauseAt: ContinuousClock.Instant?
    @FocusState private var focusedControl: HUDControl?

    private enum HUDControl: Hashable {
        case source, layout, fullscreen, shuffle, skip, pause, sound, density, speed, hide
    }

    private static let densityPresets: [(label: String, value: Int)] = [
        ("Calm", 12),
        ("Normal", 30),
        ("Dense", 60),
        ("Chaos", 100),
    ]

    private static let speedPresets: [(label: String, seconds: Int)] = [
        ("5s", 5),
        ("10s", 10),
        ("20s", 20),
    ]

    var body: some View {
        ZStack {
            TVColor.bg.ignoresSafeArea()

            if !isSignedIn {
                signedOutPrompt
            } else {
                switch wallpaper.phase {
                case .idle, .loadingLibrary:
                    loadingView
                case .empty(let message):
                    statusView(
                        symbol: "photo.on.rectangle.angled",
                        title: "Nothing to display",
                        detail: message,
                        showSourceAction: true,
                        showRetry: true
                    )
                case .failed(let message):
                    statusView(
                        symbol: "wifi.exclamationmark",
                        title: "Library unavailable",
                        detail: message,
                        showSourceAction: false,
                        showRetry: true
                    )
                case .running:
                    ambientCanvas
                }
            }
        }
        .onAppear {
            if isSignedIn {
                wallpaper.activate(token: sessionToken, with: appModel)
            }
        }
        .onDisappear {
            hudHideTask?.cancel()
            wallpaper.deactivate(token: sessionToken)
        }
        .onChange(of: isSignedIn) { _, signedIn in
            if signedIn {
                wallpaper.activate(token: sessionToken, with: appModel)
            } else {
                wallpaper.stopCompletely()
            }
        }
        .onPlayPauseCommand {
            handlePlayPause()
        }
        .sheet(isPresented: $showSourcePicker) {
            let activeSearch = appModel.library.query.trimmingCharacters(in: .whitespacesAndNewlines)
            TVGallerySourcePickerSheet(
                appModel: appModel,
                currentSource: wallpaper.source,
                currentKind: wallpaper.kindFilter,
                activeSearchQuery: activeSearch.isEmpty ? nil : activeSearch,
                onSelect: { source, kind in
                    wallpaper.selectSource(source, kindFilter: kind)
                },
                onClose: {
                    showSourcePicker = false
                    if showHUD { bumpHUDTimer() }
                }
            )
        }
        .sheet(isPresented: $showLayoutPicker) {
            TVWallpaperLayoutPickerSheet(
                currentStyle: wallpaper.layoutStyle,
                onSelect: { style in
                    wallpaper.setLayoutStyle(style)
                    showLayoutPicker = false
                    if showHUD { bumpHUDTimer() }
                },
                onClose: {
                    showLayoutPicker = false
                    if showHUD { bumpHUDTimer() }
                }
            )
        }
    }

    // MARK: - Ambient Canvas

    private var ambientCanvas: some View {
        let isModalOpen = showSourcePicker || showLayoutPicker
        return ZStack {
            if wallpaper.layoutStyle == .scatter {
                scatterCanvas
                    .transition(.opacity)
            } else {
                TVWallpaperLayoutStage(
                    wallpaper: wallpaper,
                    paused: wallpaper.isUserPaused || !lifecycle.isForeground
                )
                .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.4), value: wallpaper.layoutStyle)
        .ignoresSafeArea()
        .overlay {
            // Zero-visual-chrome UIKit focus surface so Siri Remote Select / PlayPause / Menu work cleanly
            // without tvOS drawing a giant white SwiftUI Button focus platter across the TV screen.
            TVWallpaperRemoteCatcher(
                isActive: !showHUD && !isModalOpen,
                handlesMenu: isFullscreenActive && !showHUD && !isModalOpen,
                onSelect: { revealHUD() },
                onPlayPause: { handlePlayPause() },
                onMenu: {
                    if showHUD {
                        hideHUD()
                    } else if isFullscreenActive {
                        isFullscreenActive = false
                    }
                }
            )
            .ignoresSafeArea()
            .allowsHitTesting(!showHUD && !isModalOpen)
        }
        .overlay(alignment: .bottom) {
            if showHUD {
                hudBar
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.25), value: showHUD)
    }

    private var scatterCanvas: some View {
        GeometryReader { geo in
            let snap = wallpaper.snapshot
            let scaleX = geo.size.width / StageAmbientSnapshot.canvasSize.width
            let scaleY = geo.size.height / StageAmbientSnapshot.canvasSize.height
            let scale = max(scaleX, scaleY)
            let isPaused = snap.isPaused || !lifecycle.isForeground

            ZStack(alignment: .topLeading) {
                Color.black

                // Scattered tiles layer (includes visible `cur` tiles and hidden preloading `next` tiles).
                ForEach(snap.tiles) { tile in
                    TVAmbientTileView(
                        tile: tile,
                        paused: isPaused,
                        onReady: { wallpaper.reportTileReady(tile.id) },
                        onVideoEnded: { wallpaper.reportTileVideoEnded(tile.id) },
                        onVideoDegraded: { wallpaper.reportTileVideoDegraded(tile.id) },
                        onNaturalSize: { size in wallpaper.reportTileNaturalSize(tile.id, size: size) },
                        onFailed: { wallpaper.reportTileFailed(tile.id) },
                        onVideoError: { source, domain, code in
                            wallpaper.reportVideoError(role: "tile", source: source, domain: domain, code: code)
                        }
                    )
                    .equatable()
                    .frame(width: tile.rect.width, height: tile.rect.height)
                    .position(x: tile.rect.midX, y: tile.rect.midY)
                    .zIndex(Double(tile.zIndex))
                    .transition(.opacity)
                }

                // Spotlight layer (videos only, matching the `#2f8af9` hero frame)
                if let spot = snap.spotlight {
                    TVAmbientSpotlightView(
                        spotlight: spot,
                        muted: !wallpaper.spotlightSoundEnabled,
                        paused: isPaused,
                        onReady: { wallpaper.reportSpotlightReady(spot.id) },
                        onEnded: { wallpaper.reportSpotlightEnded(spot.id) },
                        onFailed: { wallpaper.reportSpotlightFailed(spot.id) },
                        onNaturalSize: { size in wallpaper.reportSpotlightNaturalSize(spot.id, size: size) },
                        onVideoError: { source, domain, code in
                            wallpaper.reportVideoError(role: "spotlight", source: source, domain: domain, code: code)
                        }
                    )
                    .equatable()
                    .frame(width: spot.rect.width, height: spot.rect.height)
                    .position(x: spot.rect.midX, y: spot.rect.midY)
                    .zIndex(100_000)
                    .id(spot.id)
                    .transition(.opacity)
                }
            }
            .frame(width: StageAmbientSnapshot.canvasSize.width, height: StageAmbientSnapshot.canvasSize.height)
            .scaleEffect(scale, anchor: .center)
            .frame(width: geo.size.width, height: geo.size.height)
            .clipped()
            .animation(.easeOut(duration: 0.45), value: snap.tiles.map(\.id))
            .animation(.easeOut(duration: 0.45), value: snap.spotlight?.id)
        }
    }

    private var hudBar: some View {
        let snap = wallpaper.snapshot
        let poolCount = max(wallpaper.poolItems.count, snap.poolCount)
        let isPaused = wallpaper.isUserPaused
        return VStack(spacing: 18) {
            HStack(spacing: 14) {
                Circle()
                    .fill(TVColor.success)
                    .frame(width: 10, height: 10)
                Text("GALLERY WALLPAPER")
                    .font(TVFont.mono(20, weight: .semibold))
                    .foregroundStyle(TVColor.text)
                Text("· \(wallpaper.layoutStyle.title)")
                    .font(TVFont.mono(19, weight: .semibold))
                    .foregroundStyle(TVColor.focus)
                    .lineLimit(1)
                Text("· \(wallpaper.source.displayName)")
                    .font(TVFont.mono(18))
                    .foregroundStyle(TVColor.text.opacity(0.86))
                    .lineLimit(1)
                if wallpaper.animatedOnly {
                    Text("· Animated")
                        .font(TVFont.mono(18))
                        .foregroundStyle(TVColor.caption)
                } else if wallpaper.kindFilter != .all {
                    Text("· \(wallpaper.kindFilter.label)")
                        .font(TVFont.mono(18))
                        .foregroundStyle(TVColor.caption)
                }
                Text(
                    wallpaper.layoutStyle.usesDensity
                        ? "· \(poolCount) items · \(snap.effectiveDensity) tiles · \(wallpaper.tileSeconds)s"
                        : "· \(poolCount) items · \(wallpaper.tileSeconds)s"
                )
                    .font(TVFont.mono(18))
                    .foregroundStyle(TVColor.caption)
                if isPaused {
                    Text("PAUSED")
                        .font(TVFont.mono(16, weight: .semibold))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 4)
                        .background(TVColor.warning, in: Capsule())
                }
                Spacer()
                Text("Play/Pause · Menu to hide")
                    .font(TVFont.mono(17))
                    .foregroundStyle(TVColor.caption)
            }

            HStack(spacing: 12) {
                hudButton(
                    id: .source,
                    title: wallpaper.source.shortLabel,
                    symbol: wallpaper.source.symbol
                ) {
                    hudHideTask?.cancel()
                    showSourcePicker = true
                }

                hudButton(
                    id: .layout,
                    title: wallpaper.layoutStyle.title,
                    symbol: wallpaper.layoutStyle.symbolName
                ) {
                    hudHideTask?.cancel()
                    showLayoutPicker = true
                }

                hudButton(
                    id: .fullscreen,
                    title: isFullscreenActive ? "Show Tabs" : "Pure",
                    symbol: isFullscreenActive ? "rectangle.topthird.inset.filled" : "arrow.up.left.and.arrow.down.right",
                    active: isFullscreenActive
                ) {
                    isFullscreenActive.toggle()
                    if isFullscreenActive { hideHUD() } else { bumpHUDTimer() }
                }

                hudButton(id: .shuffle, title: "Shuffle", symbol: "shuffle") {
                    wallpaper.shuffleNow()
                    bumpHUDTimer()
                }

                hudButton(
                    id: .skip,
                    title: wallpaper.layoutStyle == .scatter ? "Spotlight" : "Next",
                    symbol: "forward.end.fill"
                ) {
                    wallpaper.nextSlide()
                    bumpHUDTimer()
                }

                hudButton(
                    id: .pause,
                    title: isPaused ? "Resume" : "Pause",
                    symbol: isPaused ? "play.fill" : "pause.fill",
                    active: isPaused
                ) {
                    wallpaper.togglePause()
                    bumpHUDTimer()
                }

                hudButton(
                    id: .sound,
                    title: wallpaper.spotlightSoundEnabled ? "Sound" : "Muted",
                    symbol: wallpaper.spotlightSoundEnabled ? "speaker.wave.2.fill" : "speaker.slash.fill",
                    active: wallpaper.spotlightSoundEnabled
                ) {
                    wallpaper.spotlightSoundEnabled.toggle()
                    bumpHUDTimer()
                }

                if wallpaper.layoutStyle.usesDensity {
                    hudButton(id: .density, title: currentDensityLabel, symbol: "square.grid.3x3.fill") {
                        cycleDensityPreset()
                        bumpHUDTimer()
                    }
                }

                hudButton(id: .speed, title: "\(wallpaper.tileSeconds)s", symbol: "timer") {
                    cycleSpeedPreset()
                    bumpHUDTimer()
                }

                hudButton(id: .hide, title: "Hide", symbol: "eye.slash") {
                    hideHUD()
                }
            }
        }
        .padding(.horizontal, 32)
        .padding(.vertical, 24)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 28, style: .continuous)
                .strokeBorder(Color.white.opacity(0.14), lineWidth: 1)
        )
        .padding(.horizontal, 48)
        .padding(.bottom, 40)
        .onChange(of: focusedControl) { _, _ in
            bumpHUDTimer()
        }
        .onExitCommand {
            hideHUD()
        }
    }

    private func hudButton(
        id: HUDControl,
        title: String,
        symbol: String,
        active: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        let isFocused = focusedControl == id
        return Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: symbol)
                    .font(.system(size: 18, weight: .semibold))
                Text(title)
                    .font(TVFont.mono(18, weight: isFocused ? .semibold : .medium))
                    .lineLimit(1)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 13)
            .foregroundStyle(isFocused ? .black : (active ? .black : TVColor.text))
            .background(
                isFocused ? Color.white : (active ? TVColor.focus : Color.white.opacity(0.12)),
                in: Capsule()
            )
            .overlay(
                Capsule()
                    .strokeBorder(isFocused ? TVColor.focus : Color.clear, lineWidth: 3)
            )
            .scaleEffect(isFocused ? 1.06 : 1.0)
            .shadow(color: isFocused ? TVColor.focus.opacity(0.45) : .clear, radius: 14, x: 0, y: 6)
            .animation(.easeOut(duration: 0.16), value: isFocused)
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .focused($focusedControl, equals: id)
    }

    private var currentDensityLabel: String {
        if let match = Self.densityPresets.first(where: { $0.value == wallpaper.density }) {
            return match.label
        }
        return "\(wallpaper.density)"
    }

    private func cycleDensityPreset() {
        let idx = Self.densityPresets.firstIndex(where: { $0.value == wallpaper.density }) ?? 0
        let next = Self.densityPresets[(idx + 1) % Self.densityPresets.count]
        wallpaper.setDensity(next.value)
    }

    private func cycleSpeedPreset() {
        let idx = Self.speedPresets.firstIndex(where: { $0.seconds == wallpaper.tileSeconds }) ?? 1
        let next = Self.speedPresets[(idx + 1) % Self.speedPresets.count]
        wallpaper.setTileSeconds(next.seconds)
    }

    private func handlePlayPause() {
        guard wallpaper.phase == .running, !showSourcePicker, !showLayoutPicker else { return }
        let now = ContinuousClock.now
        if let last = lastPlayPauseAt, last.duration(to: now) < .milliseconds(250) {
            return
        }
        lastPlayPauseAt = now
        wallpaper.togglePause()
        if showHUD {
            bumpHUDTimer()
        } else {
            revealHUD()
        }
    }

    private func revealHUD() {
        showHUD = true
        focusedControl = .shuffle
        bumpHUDTimer()
    }

    private func hideHUD() {
        hudHideTask?.cancel()
        showHUD = false
        focusedControl = nil
    }

    private func bumpHUDTimer() {
        hudHideTask?.cancel()
        hudHideTask = Task {
            try? await Task.sleep(for: .seconds(8))
            guard !Task.isCancelled else { return }
            showHUD = false
            focusedControl = nil
        }
    }

    // MARK: - Empty / Loading States

    private var loadingView: some View {
        VStack(spacing: 24) {
            ProgressView()
                .scaleEffect(1.5)
            Text("Loading your Capystore library…")
                .font(TVFont.mono(28, weight: .medium))
                .foregroundStyle(TVColor.text)
            Text("Preparing \(wallpaper.source.displayName) for your Apple TV ambient wallpaper")
                .font(TVFont.mono(20))
                .foregroundStyle(TVColor.caption)
        }
    }

    private var signedOutPrompt: some View {
        VStack(spacing: 28) {
            Image(systemName: "photo.on.rectangle.angled")
                .font(.system(size: 76, weight: .light))
                .foregroundStyle(TVColor.focus)
            Text("Capystore Wallpaper")
                .font(TVFont.mono(40, weight: .semibold))
                .foregroundStyle(TVColor.text)
            Text("Sign in to showcase random videos, animated WebPs, and photos from your Capystore library and collections on Apple TV.")
                .font(TVFont.mono(22))
                .foregroundStyle(TVColor.caption)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 860)
            Button {
                onOpenAccount()
            } label: {
                Label("Sign In with QR Code", systemImage: "qrcode")
                    .font(TVFont.mono(24, weight: .semibold))
                    .padding(.horizontal, 36)
                    .padding(.vertical, 18)
            }
            .buttonStyle(.borderedProminent)
            .tint(TVColor.focus)
        }
        .padding(60)
    }

    private func statusView(
        symbol: String,
        title: String,
        detail: String,
        showSourceAction: Bool,
        showRetry: Bool
    ) -> some View {
        VStack(spacing: 24) {
            Image(systemName: symbol)
                .font(.system(size: 68, weight: .light))
                .foregroundStyle(TVColor.warning)
            Text(title)
                .font(TVFont.mono(34, weight: .semibold))
                .foregroundStyle(TVColor.text)
            Text(detail)
                .font(TVFont.mono(21))
                .foregroundStyle(TVColor.caption)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 820)
            HStack(spacing: 18) {
                if showSourceAction {
                    Button {
                        showSourcePicker = true
                    } label: {
                        Label("Choose Source", systemImage: "folder.fill")
                            .font(TVFont.mono(22, weight: .semibold))
                            .padding(.horizontal, 32)
                            .padding(.vertical, 14)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(TVColor.focus)
                }
                if showRetry {
                    Button {
                        wallpaper.reloadPool(with: appModel, replaceExisting: true)
                    } label: {
                        Label("Retry", systemImage: "arrow.clockwise")
                            .font(TVFont.mono(22, weight: .semibold))
                            .padding(.horizontal, 32)
                            .padding(.vertical, 14)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(showSourceAction ? TVColor.elevated : TVColor.focus)
                }
            }
        }
        .padding(60)
    }
}

// MARK: - Zero-Chrome Siri Remote Input Surface

private struct TVWallpaperRemoteCatcher: UIViewRepresentable {
    let isActive: Bool
    let handlesMenu: Bool
    let onSelect: () -> Void
    let onPlayPause: () -> Void
    let onMenu: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onSelect: onSelect, onPlayPause: onPlayPause, onMenu: onMenu)
    }

    func makeUIView(context: Context) -> RemoteCatcherView {
        let view = RemoteCatcherView()
        context.coordinator.attach(to: view)
        context.coordinator.update(view: view, isActive: isActive, handlesMenu: handlesMenu)
        return view
    }

    func updateUIView(_ uiView: RemoteCatcherView, context: Context) {
        context.coordinator.onSelect = onSelect
        context.coordinator.onPlayPause = onPlayPause
        context.coordinator.onMenu = onMenu
        context.coordinator.update(view: uiView, isActive: isActive, handlesMenu: handlesMenu)
    }

    final class RemoteCatcherView: UIView {
        var focusEnabled: Bool = true

        override var canBecomeFocused: Bool { focusEnabled }

        override init(frame: CGRect) {
            super.init(frame: frame)
            backgroundColor = .clear
            isOpaque = false
            accessibilityLabel = "Wallpaper controls"
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        override func didUpdateFocus(in context: UIFocusUpdateContext, with coordinator: UIFocusAnimationCoordinator) {
            // Intentionally draw zero focus chrome so Pure Wallpaper stays 100% full-bleed media.
        }
    }

    @MainActor
    final class Coordinator: NSObject {
        var onSelect: () -> Void
        var onPlayPause: () -> Void
        var onMenu: () -> Void

        private var wasActive = false
        private weak var selectTap: UITapGestureRecognizer?
        private weak var playPauseTap: UITapGestureRecognizer?
        private weak var menuTap: UITapGestureRecognizer?

        init(
            onSelect: @escaping () -> Void,
            onPlayPause: @escaping () -> Void,
            onMenu: @escaping () -> Void
        ) {
            self.onSelect = onSelect
            self.onPlayPause = onPlayPause
            self.onMenu = onMenu
        }

        func attach(to view: RemoteCatcherView) {
            let select = UITapGestureRecognizer(target: self, action: #selector(handleSelect))
            select.allowedPressTypes = [NSNumber(value: UIPress.PressType.select.rawValue)]
            view.addGestureRecognizer(select)
            selectTap = select

            let playPause = UITapGestureRecognizer(target: self, action: #selector(handlePlayPause))
            playPause.allowedPressTypes = [NSNumber(value: UIPress.PressType.playPause.rawValue)]
            view.addGestureRecognizer(playPause)
            playPauseTap = playPause

            let menu = UITapGestureRecognizer(target: self, action: #selector(handleMenu))
            menu.allowedPressTypes = [NSNumber(value: UIPress.PressType.menu.rawValue)]
            view.addGestureRecognizer(menu)
            menuTap = menu
        }

        func update(view: RemoteCatcherView, isActive: Bool, handlesMenu: Bool) {
            view.focusEnabled = isActive
            selectTap?.isEnabled = isActive
            playPauseTap?.isEnabled = isActive
            menuTap?.isEnabled = handlesMenu
            if isActive && !wasActive {
                view.setNeedsFocusUpdate()
                view.updateFocusIfNeeded()
            }
            wasActive = isActive
        }

        @objc private func handleSelect() { onSelect() }
        @objc private func handlePlayPause() { onPlayPause() }
        @objc private func handleMenu() { onMenu() }
    }
}

// MARK: - Ambient Tile Views

private struct TVAmbientTileView: View, Equatable {
    let tile: StageAmbientTile
    let paused: Bool
    var onReady: () -> Void
    var onVideoEnded: () -> Void
    var onVideoDegraded: () -> Void
    var onNaturalSize: (CGSize) -> Void
    var onFailed: () -> Void
    var onVideoError: (String, String, Int) -> Void

    @State private var videoFailed = false
    @State private var videoReady = false
    @State private var posterReady = false
    @State private var reportedReady = false

    nonisolated static func == (lhs: TVAmbientTileView, rhs: TVAmbientTileView) -> Bool {
        lhs.tile == rhs.tile && lhs.paused == rhs.paused
    }

    private var posterURL: URL? {
        tile.item.posterURL ?? tile.item.thumbURL
    }

    var body: some View {
        ZStack {
            if tile.playsVideo && !videoFailed, let url = tile.item.url {
                if let poster = posterURL {
                    TVRemoteImage(
                        url: poster,
                        maxPixel: maxPixel,
                        contentMode: .fill,
                        animateIfSupported: false,
                        paused: paused,
                        showPlaceholder: false,
                        onLoaded: {
                            posterReady = true
                            if videoFailed {
                                notifyReadyOnce()
                            }
                        },
                        onNaturalSize: onNaturalSize
                    )
                }
                TVAmbientVideoLayerView(
                    url: url,
                    muted: true,
                    paused: paused,
                    onReady: {
                        videoReady = true
                        notifyReadyOnce()
                    },
                    onNaturalSize: onNaturalSize,
                    onEnded: onVideoEnded,
                    onFailed: {
                        handleVideoFailure()
                    },
                    onVideoError: onVideoError
                )
            } else if tile.item.kind == .video {
                if let poster = posterURL {
                    TVRemoteImage(
                        url: poster,
                        maxPixel: maxPixel,
                        contentMode: .fill,
                        animateIfSupported: false,
                        paused: paused,
                        showPlaceholder: false,
                        onLoaded: {
                            posterReady = true
                            notifyReadyOnce()
                        },
                        onNaturalSize: onNaturalSize,
                        onFailed: onFailed
                    )
                } else if let videoURL = tile.item.url {
                    TVRemoteVideoStill(
                        url: videoURL,
                        maxPixel: maxPixel,
                        contentMode: .fill,
                        onLoaded: { notifyReadyOnce() },
                        onNaturalSize: onNaturalSize,
                        onFailed: onFailed
                    )
                } else {
                    Color.clear
                        .task(id: tile.id) { onFailed() }
                }
            } else if let imageURL = tile.item.url {
                TVRemoteImage(
                    url: imageURL,
                    maxPixel: maxPixel,
                    contentMode: .fill,
                    animateIfSupported: true,
                    paused: paused,
                    showPlaceholder: false,
                    onLoaded: { notifyReadyOnce() },
                    onNaturalSize: onNaturalSize,
                    onFailed: onFailed
                )
            } else {
                Color.clear
                    .task(id: tile.id) { onFailed() }
            }
        }
        .background(tile.isReady ? Color(tvHex: 0x0B0B0B) : Color.clear)
        .clipped()
        .shadow(color: tile.isReady ? .black.opacity(0.55) : .clear, radius: 18, x: 0, y: 8)
        .scaleEffect(tile.isReady ? 1.0 : 0.82)
        .opacity(tile.isReady ? 1.0 : 0.0)
        .animation(
            .spring(response: 0.55, dampingFraction: 0.82)
                .delay(tile.isReady ? Double(tile.staggerMs) / 1000.0 : 0),
            value: tile.isReady
        )
        .task(id: posterReady) {
            // If a video tile already has a crisp poster loaded while the MP4 is slow to buffer its first frame,
            // reveal the poster after 2.5s and let the live video fade in seamlessly over it when ready.
            guard tile.playsVideo, !videoFailed, posterReady, !videoReady, !reportedReady else { return }
            try? await Task.sleep(for: .milliseconds(2500))
            guard !Task.isCancelled, !reportedReady, posterReady else { return }
            notifyReadyOnce()
        }
    }

    private func notifyReadyOnce() {
        guard !reportedReady else { return }
        reportedReady = true
        onReady()
    }

    private func handleVideoFailure() {
        guard !videoFailed else { return }
        videoFailed = true
        if posterURL != nil {
            onVideoDegraded()
            if posterReady {
                notifyReadyOnce()
            }
        } else {
            onFailed()
        }
    }

    private var maxPixel: Int {
        Int(max(tile.rect.width, tile.rect.height).clamped(to: 240...960))
    }
}

private struct TVAmbientSpotlightView: View, Equatable {
    let spotlight: StageAmbientSpotlight
    let muted: Bool
    let paused: Bool
    var onReady: () -> Void
    var onEnded: () -> Void
    var onFailed: () -> Void
    var onNaturalSize: (CGSize) -> Void
    var onVideoError: (String, String, Int) -> Void

    @State private var videoReady = false
    @State private var posterReady = false
    @State private var fallbackReveal = false

    nonisolated static func == (lhs: TVAmbientSpotlightView, rhs: TVAmbientSpotlightView) -> Bool {
        lhs.spotlight == rhs.spotlight && lhs.muted == rhs.muted && lhs.paused == rhs.paused
    }

    private var isVisible: Bool {
        videoReady || posterReady || fallbackReveal
    }

    var body: some View {
        ZStack {
            Color.black
            if let poster = spotlight.item.posterURL ?? spotlight.item.thumbURL {
                TVRemoteImage(
                    url: poster,
                    maxPixel: 960,
                    contentMode: .fill,
                    animateIfSupported: false,
                    paused: paused,
                    showPlaceholder: false,
                    onLoaded: { posterReady = true },
                    onNaturalSize: onNaturalSize
                )
            }
            if let url = spotlight.item.url {
                TVAmbientVideoLayerView(
                    url: url,
                    muted: muted,
                    paused: paused,
                    onReady: {
                        videoReady = true
                        onReady()
                    },
                    onNaturalSize: onNaturalSize,
                    onEnded: onEnded,
                    onFailed: onFailed,
                    onVideoError: onVideoError
                )
            }
        }
        .clipped()
        .overlay(
            Rectangle()
                .strokeBorder(TVColor.focus, lineWidth: 5)
        )
        .shadow(color: .black.opacity(0.8), radius: 45, x: 0, y: 24)
        .scaleEffect(isVisible ? 1.0 : 0.78)
        .rotationEffect(.degrees(isVisible ? 0 : -2))
        .opacity(isVisible ? 1.0 : 0.0)
        .animation(.spring(response: 0.65, dampingFraction: 0.82), value: isVisible)
        .task(id: spotlight.id) {
            try? await Task.sleep(for: .milliseconds(1500))
            guard !Task.isCancelled else { return }
            fallbackReveal = true
        }
    }
}

// MARK: - Lightweight AVPlayerLayer Wrapper (public + private KeyedStream, hardware decoded, clean teardown)

struct TVAmbientVideoLayerView: UIViewRepresentable {
    let url: URL
    let muted: Bool
    let paused: Bool
    let onReady: () -> Void
    let onNaturalSize: (CGSize) -> Void
    let onEnded: () -> Void
    let onFailed: () -> Void
    let onVideoError: (String, String, Int) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(
            onReady: onReady,
            onNaturalSize: onNaturalSize,
            onEnded: onEnded,
            onFailed: onFailed,
            onVideoError: onVideoError
        )
    }

    func makeUIView(context: Context) -> PlayerLayerView {
        let view = PlayerLayerView()
        context.coordinator.configure(
            view: view,
            url: url,
            muted: muted,
            paused: paused
        )
        return view
    }

    func updateUIView(_ uiView: PlayerLayerView, context: Context) {
        context.coordinator.onReady = onReady
        context.coordinator.onNaturalSize = onNaturalSize
        context.coordinator.onEnded = onEnded
        context.coordinator.onFailed = onFailed
        context.coordinator.onVideoError = onVideoError
        context.coordinator.configure(
            view: uiView,
            url: url,
            muted: muted,
            paused: paused
        )
    }

    static func dismantleUIView(_ uiView: PlayerLayerView, coordinator: Coordinator) {
        coordinator.teardown(view: uiView)
    }

    final class PlayerLayerView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }

        override init(frame: CGRect) {
            super.init(frame: frame)
            backgroundColor = .clear
            isOpaque = false
            playerLayer.videoGravity = .resizeAspectFill
            playerLayer.backgroundColor = UIColor.clear.cgColor
            playerLayer.opacity = 0
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }
    }

    @MainActor
    final class Coordinator {
        var onReady: () -> Void
        var onNaturalSize: (CGSize) -> Void
        var onEnded: () -> Void
        var onFailed: () -> Void
        var onVideoError: (String, String, Int) -> Void

        private nonisolated(unsafe) var player: AVPlayer?
        private weak var attachedView: PlayerLayerView?
        private var currentURL: URL?
        private var isPaused = false
        private var didReportReady = false
        private var didReportFailed = false
        private var didReportSize = false
        private nonisolated(unsafe) var endObserver: NSObjectProtocol?
        private nonisolated(unsafe) var failObserver: NSObjectProtocol?
        private nonisolated(unsafe) var stallObserver: NSObjectProtocol?
        private nonisolated(unsafe) var itemStatusObservation: NSKeyValueObservation?
        private nonisolated(unsafe) var playerStatusObservation: NSKeyValueObservation?
        private nonisolated(unsafe) var readyDisplayObservation: NSKeyValueObservation?
        private nonisolated(unsafe) var presentationSizeObservation: NSKeyValueObservation?
        private nonisolated(unsafe) var startupWatchdogTask: Task<Void, Never>?
        private nonisolated(unsafe) var stallWatchdogTask: Task<Void, Never>?

        init(
            onReady: @escaping () -> Void,
            onNaturalSize: @escaping (CGSize) -> Void,
            onEnded: @escaping () -> Void,
            onFailed: @escaping () -> Void,
            onVideoError: @escaping (String, String, Int) -> Void
        ) {
            self.onReady = onReady
            self.onNaturalSize = onNaturalSize
            self.onEnded = onEnded
            self.onFailed = onFailed
            self.onVideoError = onVideoError
        }

        func configure(view: PlayerLayerView, url: URL, muted: Bool, paused: Bool) {
            attachedView = view
            isPaused = paused

            if currentURL != url || (player == nil && !didReportFailed) {
                teardown(view: view)
                currentURL = url
                didReportReady = false
                didReportFailed = false
                didReportSize = false

                let item = KeyedStream.item(url)
                item.preferredForwardBufferDuration = 3
                item.canUseNetworkResourcesForLiveStreamingWhilePaused = false
                let p = AVPlayer(playerItem: item)
                p.isMuted = muted
                p.actionAtItemEnd = .none
                p.automaticallyWaitsToMinimizeStalling = true
                p.preventsDisplaySleepDuringVideoPlayback = false
                p.audiovisualBackgroundPlaybackPolicy = .pauses
                player = p
                view.playerLayer.opacity = 0
                view.playerLayer.player = p

                readyDisplayObservation = view.playerLayer.observe(\.isReadyForDisplay, options: [.initial, .new]) { [weak self, weak view] layer, _ in
                    guard layer.isReadyForDisplay else { return }
                    Task { @MainActor [weak self, weak view] in
                        guard let self, let view, self.player === view.playerLayer.player else { return }
                        self.markReady(view: view)
                    }
                }

                itemStatusObservation = item.observe(\.status, options: [.new]) { [weak self] item, _ in
                    let status = item.status
                    let size = item.presentationSize
                    let nsErr = item.error as NSError?
                    let domain = nsErr?.domain ?? "AVPlayerItem"
                    let code = nsErr?.code ?? -1
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        if status == .readyToPlay {
                            self.reportSizeIfValid(size)
                        } else if status == .failed {
                            self.failOnce(source: "status_failed", domain: domain, code: code)
                        }
                    }
                }

                playerStatusObservation = p.observe(\.status, options: [.new]) { [weak self] player, _ in
                    guard player.status == .failed else { return }
                    let nsErr = player.error as NSError?
                    let domain = nsErr?.domain ?? "AVPlayer"
                    let code = nsErr?.code ?? -1
                    Task { @MainActor [weak self] in
                        self?.failOnce(source: "player_failed", domain: domain, code: code)
                    }
                }

                presentationSizeObservation = item.observe(\.presentationSize, options: [.new]) { [weak self] item, _ in
                    let size = item.presentationSize
                    guard size.width > 0, size.height > 0 else { return }
                    Task { @MainActor [weak self] in
                        self?.reportSizeIfValid(size)
                    }
                }

                endObserver = NotificationCenter.default.addObserver(
                    forName: .AVPlayerItemDidPlayToEndTime,
                    object: item,
                    queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self, let player = self.player else { return }
                        self.onEnded()
                        player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
                            Task { @MainActor [weak self] in
                                guard let self, finished, !self.isPaused, let p = self.player else { return }
                                p.play()
                            }
                        }
                    }
                }

                failObserver = NotificationCenter.default.addObserver(
                    forName: .AVPlayerItemFailedToPlayToEndTime,
                    object: item,
                    queue: .main
                ) { [weak self] note in
                    let nsErr = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? NSError
                    let domain = nsErr?.domain ?? "AVPlayerItem"
                    let code = nsErr?.code ?? -1
                    MainActor.assumeIsolated {
                        self?.failOnce(source: "play_to_end_failed", domain: domain, code: code)
                    }
                }

                stallObserver = NotificationCenter.default.addObserver(
                    forName: .AVPlayerItemPlaybackStalled,
                    object: item,
                    queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated { self?.handleStall() }
                }

                armStartupWatchdog()
            }

            if let player {
                if player.isMuted != muted { player.isMuted = muted }
                if paused {
                    startupWatchdogTask?.cancel()
                    startupWatchdogTask = nil
                    stallWatchdogTask?.cancel()
                    stallWatchdogTask = nil
                    if player.rate != 0 { player.pause() }
                } else {
                    if !didReportReady && startupWatchdogTask == nil {
                        armStartupWatchdog()
                    }
                    if player.rate == 0 { player.play() }
                }
            }
        }

        private func markReady(view: PlayerLayerView) {
            startupWatchdogTask?.cancel()
            startupWatchdogTask = nil
            if view.playerLayer.opacity < 1 {
                CATransaction.begin()
                CATransaction.setAnimationDuration(0.22)
                view.playerLayer.opacity = 1
                CATransaction.commit()
            }
            if let size = player?.currentItem?.presentationSize {
                reportSizeIfValid(size)
            }
            guard !didReportReady else { return }
            didReportReady = true
            onReady()
        }

        private func reportSizeIfValid(_ size: CGSize) {
            guard !didReportSize, size.width > 0, size.height > 0 else { return }
            didReportSize = true
            onNaturalSize(size)
        }

        private func armStartupWatchdog() {
            startupWatchdogTask?.cancel()
            guard !isPaused, !didReportReady else { return }
            startupWatchdogTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(12))
                guard !Task.isCancelled, let self, !self.isPaused, !self.didReportReady else { return }
                self.failOnce(source: "startup_timeout", domain: "TVAmbientVideo", code: -1001)
            }
        }

        private func handleStall() {
            guard !isPaused, let player else { return }
            player.play()
            let stalledAt = player.currentTime()
            stallWatchdogTask?.cancel()
            stallWatchdogTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(8))
                guard !Task.isCancelled, let self, !self.isPaused, let p = self.player else { return }
                let progressed = CMTimeCompare(p.currentTime(), stalledAt) != 0
                if !progressed && p.timeControlStatus != .playing {
                    self.failOnce(source: "stall_timeout", domain: "TVAmbientVideo", code: -1002)
                }
            }
        }

        private func failOnce(source: String = "unknown", domain: String = "AVPlayer", code: Int = -1) {
            guard !didReportFailed else { return }
            didReportFailed = true
            onVideoError(source, domain, code)
            if let view = attachedView {
                teardown(view: view, clearCurrentURL: false)
            } else {
                releaseResources()
            }
            onFailed()
        }

        func teardown(view: PlayerLayerView, clearCurrentURL: Bool = true) {
            releaseResources()
            if clearCurrentURL {
                currentURL = nil
            }
            view.playerLayer.opacity = 0
            view.playerLayer.player = nil
        }

        private func releaseResources() {
            startupWatchdogTask?.cancel()
            startupWatchdogTask = nil
            stallWatchdogTask?.cancel()
            stallWatchdogTask = nil
            readyDisplayObservation?.invalidate()
            readyDisplayObservation = nil
            itemStatusObservation?.invalidate()
            itemStatusObservation = nil
            playerStatusObservation?.invalidate()
            playerStatusObservation = nil
            presentationSizeObservation?.invalidate()
            presentationSizeObservation = nil
            if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
            endObserver = nil
            if let failObserver { NotificationCenter.default.removeObserver(failObserver) }
            failObserver = nil
            if let stallObserver { NotificationCenter.default.removeObserver(stallObserver) }
            stallObserver = nil
            player?.pause()
            player?.replaceCurrentItem(with: nil)
            player = nil
        }

        deinit {
            startupWatchdogTask?.cancel()
            stallWatchdogTask?.cancel()
            readyDisplayObservation?.invalidate()
            itemStatusObservation?.invalidate()
            playerStatusObservation?.invalidate()
            presentationSizeObservation?.invalidate()
            if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
            if let failObserver { NotificationCenter.default.removeObserver(failObserver) }
            if let stallObserver { NotificationCenter.default.removeObserver(stallObserver) }
            player?.pause()
            player?.replaceCurrentItem(with: nil)
        }
    }
}

// MARK: - 10-Foot Wallpaper Layouts Picker Sheet

private struct TVWallpaperLayoutPickerSheet: View {
    let currentStyle: TVWallpaperLayoutStyle
    let onSelect: (TVWallpaperLayoutStyle) -> Void
    let onClose: () -> Void

    @FocusState private var focusedStyle: TVWallpaperLayoutStyle?

    private static let columns: [GridItem] = [
        GridItem(.flexible(), spacing: 26),
        GridItem(.flexible(), spacing: 26),
        GridItem(.flexible(), spacing: 26),
    ]

    var body: some View {
        NavigationStack {
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 28) {
                    Text("Choose how your Capystore library is arranged and animated on Apple TV.")
                        .font(TVFont.mono(21))
                        .foregroundStyle(TVColor.caption)

                    LazyVGrid(columns: Self.columns, spacing: 26) {
                        ForEach(TVWallpaperLayoutStyle.allCases) { style in
                            layoutCard(style)
                        }
                    }
                }
                .padding(.horizontal, 80)
                .padding(.vertical, 44)
            }
            .background(TVColor.bg.ignoresSafeArea())
            .navigationTitle("Wallpaper Layouts")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done", action: onClose)
                }
            }
            .onAppear {
                focusedStyle = currentStyle
            }
            .onExitCommand {
                onClose()
            }
        }
    }

    private func layoutCard(_ style: TVWallpaperLayoutStyle) -> some View {
        let isSelected = style == currentStyle
        let isFocused = focusedStyle == style

        return Button {
            onSelect(style)
        } label: {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Image(systemName: style.symbolName)
                        .font(.system(size: 30, weight: .semibold))
                        .foregroundStyle(isFocused ? .black : (isSelected ? TVColor.focus : TVColor.text))
                        .frame(width: 52, height: 52)
                        .background(
                            isFocused
                                ? Color.black.opacity(0.10)
                                : (isSelected ? TVColor.focus.opacity(0.18) : Color.white.opacity(0.08)),
                            in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                        )
                    Spacer()
                    if isSelected {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 28))
                            .foregroundStyle(isFocused ? .black : TVColor.focus)
                    }
                }

                Text(style.title)
                    .font(TVFont.mono(23, weight: .semibold))
                    .foregroundStyle(isFocused ? .black : TVColor.text)
                    .lineLimit(1)

                Text(style.subtitle)
                    .font(TVFont.mono(17))
                    .foregroundStyle(isFocused ? Color.black.opacity(0.75) : TVColor.caption)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(26)
            .frame(maxWidth: .infinity, minHeight: 196, alignment: .topLeading)
            .background(
                isFocused
                    ? Color.white
                    : (isSelected ? TVColor.focus.opacity(0.14) : TVColor.surface),
                in: RoundedRectangle(cornerRadius: 22, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .strokeBorder(
                        isFocused ? TVColor.focus : (isSelected ? TVColor.focus.opacity(0.65) : TVColor.border),
                        lineWidth: isFocused ? 4 : (isSelected ? 2 : 1)
                    )
            )
            .scaleEffect(isFocused ? 1.04 : 1.0)
            .shadow(color: isFocused ? TVColor.focus.opacity(0.45) : .clear, radius: 22, x: 0, y: 12)
            .animation(.easeOut(duration: 0.16), value: isFocused)
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .focused($focusedStyle, equals: style)
    }
}

private extension CGFloat {
    func clamped(to range: ClosedRange<CGFloat>) -> CGFloat {
        Swift.min(Swift.max(self, range.lowerBound), range.upperBound)
    }
}
