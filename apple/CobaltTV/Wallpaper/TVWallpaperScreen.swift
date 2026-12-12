import AVFoundation
import CobaltKit
import SwiftUI
import UIKit

// Full-bleed Apple TV Stage Ambient Wallpaper (native equivalent of macOS `StageWallpaper` / `?ambient=1`).
// Draws the 1920 × 1080 logical canvas scaled edge-to-edge on the TV, with scattered images & hardware-capped
// looping videos, plus the signature `#2f8af9`-framed spotlight video on top. Siri Remote Play/Pause pauses
// motion and Select toggles the auto-hiding glass control bar.

struct TVWallpaperScreen: View {
    let appModel: AppModel
    let wallpaper: TVWallpaperModel
    let isSignedIn: Bool
    let onOpenAccount: () -> Void
    @Binding var isFullscreenActive: Bool

    @Environment(\.lifecycle) private var lifecycle
    @State private var showHUD = false
    @State private var hudHideTask: Task<Void, Never>?
    @FocusState private var focusedControl: HUDControl?

    private enum HUDControl: Hashable {
        case shuffle, skip, pause, sound, density, reload, hide, fullscreen
    }

    private static let densityPresets: [(label: String, value: Int?)] = [
        ("Studio", nil),
        ("Calm", 12),
        ("Normal", 30),
        ("Dense", 60),
        ("Chaos", 100),
    ]

    var body: some View {
        ZStack {
            TVColor.bg.ignoresSafeArea()

            if !isSignedIn {
                signedOutPrompt
            } else {
                switch wallpaper.phase {
                case .idle, .loadingStage:
                    loadingView
                case .stageUnavailable:
                    statusView(
                        symbol: "sparkles.tv",
                        title: "Studio is off on this server",
                        detail: "Enable Stage on your Capystore server to stream random library wallpapers on Apple TV.",
                        showRetry: true
                    )
                case .failed(let message):
                    statusView(
                        symbol: "wifi.exclamationmark",
                        title: "Wallpaper unavailable",
                        detail: message,
                        showRetry: true
                    )
                case .running:
                    ambientCanvas
                }
            }
        }
        .onAppear {
            if isSignedIn {
                wallpaper.activate(with: appModel)
            }
        }
        .onDisappear {
            hudHideTask?.cancel()
            wallpaper.deactivate()
        }
        .onChange(of: isSignedIn) { _, signedIn in
            if signedIn {
                wallpaper.activate(with: appModel)
            } else {
                wallpaper.stopCompletely()
            }
        }
        .onPlayPauseCommand {
            guard wallpaper.phase == .running else { return }
            wallpaper.togglePause()
            revealHUD()
        }
        .onExitCommand {
            if showHUD {
                hideHUD()
            } else if isFullscreenActive {
                isFullscreenActive = false
            }
        }
    }

    // MARK: - Ambient Canvas

    private var ambientCanvas: some View {
        GeometryReader { geo in
            let snap = wallpaper.snapshot
            let scaleX = geo.size.width / StageAmbientSnapshot.canvasSize.width
            let scaleY = geo.size.height / StageAmbientSnapshot.canvasSize.height
            let scale = max(scaleX, scaleY)

            ZStack(alignment: .topLeading) {
                Color.black

                // Scattered tiles layer
                ForEach(snap.tiles) { tile in
                    TVAmbientTileView(
                        tile: tile,
                        paused: snap.isPaused || !lifecycle.isForeground,
                        onVideoEnded: { wallpaper.reportTileVideoEnded(tile.id) },
                        onFailed: { wallpaper.reportTileFailed(tile.id) },
                        onVideoError: { source, domain, code in
                            wallpaper.reportVideoError(role: "tile", source: source, domain: domain, code: code)
                        }
                    )
                    .frame(width: tile.rect.width, height: tile.rect.height)
                    .position(x: tile.rect.midX, y: tile.rect.midY)
                    .zIndex(Double(tile.zIndex))
                    .transition(.asymmetric(
                        insertion: .opacity.combined(with: .scale(scale: 0.84)),
                        removal: .opacity
                    ))
                }

                // Spotlight layer (videos only, matching stage-pages.ts `#spot`)
                if let spot = snap.spotlight {
                    TVAmbientSpotlightView(
                        spotlight: spot,
                        muted: !wallpaper.spotlightSoundEnabled,
                        paused: snap.isPaused || !lifecycle.isForeground,
                        onEnded: { wallpaper.reportSpotlightEnded(spot.id) },
                        onVideoError: { source, domain, code in
                            wallpaper.reportVideoError(role: "spotlight", source: source, domain: domain, code: code)
                        }
                    )
                    .frame(width: spot.rect.width, height: spot.rect.height)
                    .position(x: spot.rect.midX, y: spot.rect.midY)
                    .zIndex(100_000)
                    .id(spot.id)
                    .transition(.asymmetric(
                        insertion: .opacity.combined(with: .scale(scale: 0.78)),
                        removal: .opacity
                    ))
                }
            }
            .frame(width: StageAmbientSnapshot.canvasSize.width, height: StageAmbientSnapshot.canvasSize.height)
            .scaleEffect(scale, anchor: .center)
            .frame(width: geo.size.width, height: geo.size.height)
            .clipped()
            .animation(.spring(response: 0.55, dampingFraction: 0.82), value: snap.tiles.map(\.id))
            .animation(.spring(response: 0.65, dampingFraction: 0.84), value: snap.spotlight?.id)
        }
        .ignoresSafeArea()
        .overlay {
            if !showHUD {
                // Invisible focusable surface so pressing Select on the Siri Remote reveals controls.
                Button {
                    revealHUD()
                } label: {
                    Color.clear.frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Show wallpaper controls")
            }
        }
        .overlay(alignment: .bottom) {
            if showHUD {
                hudBar
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.25), value: showHUD)
    }

    private var hudBar: some View {
        let snap = wallpaper.snapshot
        return VStack(spacing: 18) {
            HStack(spacing: 14) {
                Circle()
                    .fill(snap.connectionState == .live ? TVColor.success : TVColor.warning)
                    .frame(width: 10, height: 10)
                Text("STAGE WALLPAPER")
                    .font(TVFont.mono(20, weight: .semibold))
                    .foregroundStyle(TVColor.text)
                if let poolName = appModel.stage.stage?.pool.name, !poolName.isEmpty {
                    Text("· \(poolName)")
                        .font(TVFont.mono(19))
                        .foregroundStyle(TVColor.caption)
                }
                Text("· \(snap.poolCount) items · \(snap.effectiveDensity) tiles")
                    .font(TVFont.mono(18))
                    .foregroundStyle(TVColor.caption)
                if snap.isPaused {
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

            HStack(spacing: 18) {
                hudButton(
                    id: .fullscreen,
                    title: isFullscreenActive ? "Show Tabs" : "Pure Wallpaper",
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

                hudButton(id: .skip, title: "Next Spotlight", symbol: "forward.end.fill") {
                    wallpaper.skipSpotlight()
                    bumpHUDTimer()
                }

                hudButton(
                    id: .pause,
                    title: snap.isPaused ? "Resume" : "Pause",
                    symbol: snap.isPaused ? "play.fill" : "pause.fill",
                    active: snap.isPaused
                ) {
                    wallpaper.togglePause()
                    bumpHUDTimer()
                }

                hudButton(
                    id: .sound,
                    title: wallpaper.spotlightSoundEnabled ? "Sound On" : "Muted",
                    symbol: wallpaper.spotlightSoundEnabled ? "speaker.wave.2.fill" : "speaker.slash.fill",
                    active: wallpaper.spotlightSoundEnabled
                ) {
                    wallpaper.spotlightSoundEnabled.toggle()
                    bumpHUDTimer()
                }

                hudButton(id: .density, title: "Density: \(currentDensityLabel)", symbol: "square.grid.3x3.fill") {
                    cycleDensityPreset()
                    bumpHUDTimer()
                }

                hudButton(id: .hide, title: "Hide HUD", symbol: "eye.slash") {
                    hideHUD()
                }
            }
        }
        .padding(.horizontal, 36)
        .padding(.vertical, 26)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 28, style: .continuous)
                .strokeBorder(Color.white.opacity(0.14), lineWidth: 1)
        )
        .padding(.horizontal, 60)
        .padding(.bottom, 44)
        .onChange(of: focusedControl) { _, _ in
            bumpHUDTimer()
        }
    }

    private func hudButton(
        id: HUDControl,
        title: String,
        symbol: String,
        active: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: symbol)
                    .font(.system(size: 20, weight: .semibold))
                Text(title)
                    .font(TVFont.mono(19, weight: .medium))
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 14)
            .foregroundStyle(active ? .black : TVColor.text)
            .background(active ? TVColor.focus : Color.white.opacity(0.12), in: Capsule())
        }
        .buttonStyle(.plain)
        .focused($focusedControl, equals: id)
    }

    private var currentDensityLabel: String {
        let override = wallpaper.snapshot.localDensityOverride
        if let match = Self.densityPresets.first(where: { $0.value == override }) {
            return match.label
        }
        return override.map { "\($0)" } ?? "Studio"
    }

    private func cycleDensityPreset() {
        let current = wallpaper.snapshot.localDensityOverride
        let idx = Self.densityPresets.firstIndex(where: { $0.value == current }) ?? 0
        let next = Self.densityPresets[(idx + 1) % Self.densityPresets.count]
        wallpaper.setDensityOverride(next.value)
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
            Text("Connecting to Capystore Studio…")
                .font(TVFont.mono(28, weight: .medium))
                .foregroundStyle(TVColor.text)
            Text("Loading your ambient wallpaper pool and live canvas settings")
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
            Text("Sign in to stream random videos and images from your Capystore Studio pool — just like the Mac desktop wallpaper.")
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

    private func statusView(symbol: String, title: String, detail: String, showRetry: Bool) -> some View {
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
            if showRetry {
                Button {
                    wallpaper.startOrReload(with: appModel)
                } label: {
                    Label("Retry", systemImage: "arrow.clockwise")
                        .font(TVFont.mono(22, weight: .semibold))
                        .padding(.horizontal, 32)
                        .padding(.vertical, 14)
                }
                .buttonStyle(.borderedProminent)
                .tint(TVColor.focus)
            }
        }
        .padding(60)
    }
}

// MARK: - Ambient Tile Views

private struct TVAmbientTileView: View, Equatable {
    let tile: StageAmbientTile
    let paused: Bool
    var onVideoEnded: () -> Void
    var onFailed: () -> Void
    var onVideoError: (String, String, Int) -> Void

    nonisolated static func == (lhs: TVAmbientTileView, rhs: TVAmbientTileView) -> Bool {
        lhs.tile == rhs.tile && lhs.paused == rhs.paused
    }

    var body: some View {
        ZStack {
            Color(tvHex: 0x0B0B0B)

            if tile.playsVideo, let url = tile.item.url {
                if let poster = tile.item.posterURL ?? tile.item.thumbURL {
                    TVRemoteImage(url: poster, maxPixel: maxPixel, contentMode: .fill)
                }
                TVAmbientVideoLayerView(
                    url: url,
                    muted: true,
                    paused: paused,
                    loops: !tile.playThrough,
                    onEnded: onVideoEnded,
                    onFailed: onFailed,
                    onVideoError: onVideoError
                )
            } else if let stillURL = tile.item.kind == .video ? (tile.item.posterURL ?? tile.item.thumbURL) : tile.item.url {
                TVRemoteImage(
                    url: stillURL,
                    maxPixel: maxPixel,
                    contentMode: .fill,
                    onFailed: onFailed
                )
            }
        }
        .clipped()
        .shadow(color: .black.opacity(0.55), radius: 18, x: 0, y: 8)
    }

    private var maxPixel: Int {
        Int(max(tile.rect.width, tile.rect.height).clamped(to: 240...960))
    }
}

private struct TVAmbientSpotlightView: View, Equatable {
    let spotlight: StageAmbientSpotlight
    let muted: Bool
    let paused: Bool
    var onEnded: () -> Void
    var onVideoError: (String, String, Int) -> Void

    nonisolated static func == (lhs: TVAmbientSpotlightView, rhs: TVAmbientSpotlightView) -> Bool {
        lhs.spotlight == rhs.spotlight && lhs.muted == rhs.muted && lhs.paused == rhs.paused
    }

    var body: some View {
        ZStack {
            Color.black
            if let poster = spotlight.item.posterURL ?? spotlight.item.thumbURL {
                TVRemoteImage(url: poster, maxPixel: 960, contentMode: .fill)
            }
            if let url = spotlight.item.url {
                TVAmbientVideoLayerView(
                    url: url,
                    muted: muted,
                    paused: paused,
                    loops: true,
                    onEnded: onEnded,
                    onFailed: onEnded,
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
    }
}

// MARK: - Lightweight AVPlayerLayer Wrapper (no UIKit controls chrome, hardware decoded, clean teardown)

private struct TVAmbientVideoLayerView: UIViewRepresentable {
    let url: URL
    let muted: Bool
    let paused: Bool
    let loops: Bool
    let onEnded: () -> Void
    let onFailed: () -> Void
    let onVideoError: (String, String, Int) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onEnded: onEnded, onFailed: onFailed, onVideoError: onVideoError)
    }

    func makeUIView(context: Context) -> PlayerLayerView {
        let view = PlayerLayerView()
        context.coordinator.configure(
            view: view,
            url: url,
            muted: muted,
            paused: paused,
            loops: loops
        )
        return view
    }

    func updateUIView(_ uiView: PlayerLayerView, context: Context) {
        context.coordinator.onEnded = onEnded
        context.coordinator.onFailed = onFailed
        context.coordinator.onVideoError = onVideoError
        context.coordinator.configure(
            view: uiView,
            url: url,
            muted: muted,
            paused: paused,
            loops: loops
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
            playerLayer.videoGravity = .resizeAspectFill
            playerLayer.backgroundColor = UIColor.clear.cgColor
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }
    }

    @MainActor
    final class Coordinator {
        var onEnded: () -> Void
        var onFailed: () -> Void
        var onVideoError: (String, String, Int) -> Void

        private var player: AVPlayer?
        private var currentURL: URL?
        private var loops = true
        private var reportedFailureForItem = false
        private nonisolated(unsafe) var endObserver: NSObjectProtocol?
        private nonisolated(unsafe) var failObserver: NSObjectProtocol?
        private nonisolated(unsafe) var statusObservation: NSKeyValueObservation?

        init(onEnded: @escaping () -> Void, onFailed: @escaping () -> Void, onVideoError: @escaping (String, String, Int) -> Void) {
            self.onEnded = onEnded
            self.onFailed = onFailed
            self.onVideoError = onVideoError
        }

        func configure(view: PlayerLayerView, url: URL, muted: Bool, paused: Bool, loops: Bool) {
            self.loops = loops
            if currentURL != url || player == nil {
                teardown(view: view)
                currentURL = url
                reportedFailureForItem = false
                let item = AVPlayerItem(url: url)
                item.preferredForwardBufferDuration = 4
                let p = AVPlayer(playerItem: item)
                p.isMuted = muted
                p.actionAtItemEnd = .none
                p.automaticallyWaitsToMinimizeStalling = true
                player = p
                view.playerLayer.player = p

                endObserver = NotificationCenter.default.addObserver(
                    forName: .AVPlayerItemDidPlayToEndTime,
                    object: item,
                    queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        self.onEnded()
                        if self.loops, let player = self.player {
                            player.seek(to: .zero)
                            player.play()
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
                        guard let self, !self.reportedFailureForItem else { return }
                        self.reportedFailureForItem = true
                        self.onVideoError("play_to_end_failed", domain, code)
                        self.onFailed()
                    }
                }

                statusObservation = item.observe(\.status, options: [.new]) { [weak self] item, _ in
                    guard item.status == .failed else { return }
                    let nsErr = item.error as NSError?
                    let domain = nsErr?.domain ?? "AVPlayerItem"
                    let code = nsErr?.code ?? -1
                    Task { @MainActor [weak self] in
                        guard let self, !self.reportedFailureForItem else { return }
                        self.reportedFailureForItem = true
                        self.onVideoError("status_failed", domain, code)
                        self.onFailed()
                    }
                }
            }

            if let player {
                if player.isMuted != muted { player.isMuted = muted }
                if paused {
                    if player.rate != 0 { player.pause() }
                } else {
                    if player.rate == 0 { player.play() }
                }
            }
        }

        func teardown(view: PlayerLayerView) {
            statusObservation?.invalidate()
            statusObservation = nil
            if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
            endObserver = nil
            if let failObserver { NotificationCenter.default.removeObserver(failObserver) }
            failObserver = nil
            player?.pause()
            player?.replaceCurrentItem(with: nil)
            player = nil
            currentURL = nil
            view.playerLayer.player = nil
        }

        deinit {
            statusObservation?.invalidate()
            if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
            if let failObserver { NotificationCenter.default.removeObserver(failObserver) }
        }
    }
}

private extension CGFloat {
    func clamped(to range: ClosedRange<CGFloat>) -> CGFloat {
        Swift.min(Swift.max(self, range.lowerBound), range.upperBound)
    }
}
