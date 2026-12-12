import AVFoundation
import CobaltKit
import SwiftUI
import UIKit

// Full-screen Apple TV Gallery item viewer:
// - Native hardware-decoded AVPlayer with audio for videos (supports public & private KeyedStream items)
// - Full animated WebP/GIF off-main playback
// - Crisp high-res aspect-fit rendering for photos
// - Siri Remote Left/Right to step between adjacent items, Play/Pause to toggle playback, Select for controls, Menu to close.

struct TVGalleryDetailView: View {
    let items: [TVGalleryItem]
    let initialIndex: Int
    let onPlayAsWallpaper: () -> Void
    let onClose: () -> Void

    @Environment(\.lifecycle) private var lifecycle
    @State private var currentIndex: Int
    @State private var isPaused = false
    @State private var isMuted = false
    @State private var showHUD = true
    @State private var hudHideTask: Task<Void, Never>?
    @State private var lastPlayPauseAt: ContinuousClock.Instant?
    @FocusState private var focusedControl: DetailControl?

    private enum DetailControl: Hashable {
        case prev, playPause, next, mute, wallpaper, close
    }

    init(
        items: [TVGalleryItem],
        initialIndex: Int,
        onPlayAsWallpaper: @escaping () -> Void,
        onClose: @escaping () -> Void
    ) {
        self.items = items
        self.initialIndex = initialIndex
        self.onPlayAsWallpaper = onPlayAsWallpaper
        self.onClose = onClose
        let safe = items.isEmpty ? 0 : max(0, min(initialIndex, items.count - 1))
        _currentIndex = State(initialValue: safe)
    }

    private var currentItem: TVGalleryItem? {
        guard currentIndex >= 0, currentIndex < items.count else { return nil }
        return items[currentIndex]
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if let item = currentItem {
                mediaStage(for: item)
                    .id(item.id)
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: currentItem?.id)
        .overlay {
            TVDetailRemoteCatcher(
                isActive: !showHUD,
                onSelect: { revealHUD() },
                onPlayPause: { handlePlayPause() },
                onLeft: { step(by: -1) },
                onRight: { step(by: 1) },
                onMenu: { onClose() }
            )
            .ignoresSafeArea()
            .allowsHitTesting(!showHUD)
        }
        .overlay(alignment: .top) {
            if showHUD, let item = currentItem {
                topBar(for: item)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .overlay(alignment: .bottom) {
            if showHUD, let item = currentItem {
                bottomBar(for: item)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.22), value: showHUD)
        .onAppear {
            focusedControl = .playPause
            bumpHUDTimer()
        }
        .onDisappear {
            hudHideTask?.cancel()
        }
        .onPlayPauseCommand {
            handlePlayPause()
        }
        .onMoveCommand { direction in
            guard !showHUD else { return }
            switch direction {
            case .left: step(by: -1)
            case .right: step(by: 1)
            default: break
            }
        }
    }

    @ViewBuilder
    private func mediaStage(for item: TVGalleryItem) -> some View {
        if item.isVideo {
            ZStack {
                if let poster = item.posterURL {
                    TVRemoteImage(
                        url: poster,
                        maxPixel: 1920,
                        contentMode: .fit,
                        animateIfSupported: false,
                        paused: true,
                        showPlaceholder: false
                    )
                }
                TVDetailVideoPlayerView(
                    url: item.mediaURL,
                    muted: isMuted,
                    paused: isPaused || !lifecycle.isForeground
                )
            }
            .ignoresSafeArea()
        } else {
            TVRemoteImage(
                url: item.mediaURL,
                maxPixel: 1920,
                contentMode: .fit,
                animateIfSupported: true,
                paused: isPaused || !lifecycle.isForeground,
                showPlaceholder: false
            )
            .ignoresSafeArea()
        }
    }

    private func topBar(for item: TVGalleryItem) -> some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                Text(item.title)
                    .font(TVFont.mono(28, weight: .semibold))
                    .foregroundStyle(TVColor.text)
                    .lineLimit(1)

                HStack(spacing: 12) {
                    Text("\(currentIndex + 1) / \(items.count)")
                        .font(TVFont.mono(19, weight: .medium))
                        .foregroundStyle(TVColor.focus)
                    if let badge = item.badgeText {
                        Text("· \(badge)")
                            .font(TVFont.mono(19))
                            .foregroundStyle(TVColor.caption)
                    }
                    if let w = item.width, let h = item.height, w > 0, h > 0 {
                        Text("· \(w)×\(h)")
                            .font(TVFont.mono(19))
                            .foregroundStyle(TVColor.caption)
                    }
                    if item.isPrivate {
                        Label("Private", systemImage: "lock.fill")
                            .font(TVFont.mono(17))
                            .foregroundStyle(TVColor.warning)
                    }
                }
            }
            Spacer()
            Text("Left/Right to browse · Menu to close")
                .font(TVFont.mono(18))
                .foregroundStyle(TVColor.caption)
        }
        .padding(.horizontal, 44)
        .padding(.vertical, 24)
        .background(
            LinearGradient(
                colors: [.black.opacity(0.82), .black.opacity(0.45), .clear],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea(edges: .top)
        )
    }

    private func bottomBar(for item: TVGalleryItem) -> some View {
        HStack(spacing: 18) {
            detailButton(
                id: .prev,
                title: "Previous",
                symbol: "chevron.left",
                disabled: items.count <= 1
            ) {
                step(by: -1)
                bumpHUDTimer()
            }

            if item.isVideo || item.isAnimatedHint {
                detailButton(
                    id: .playPause,
                    title: isPaused ? "Resume" : "Pause",
                    symbol: isPaused ? "play.fill" : "pause.fill",
                    active: isPaused
                ) {
                    isPaused.toggle()
                    bumpHUDTimer()
                }
            }

            if item.isVideo {
                detailButton(
                    id: .mute,
                    title: isMuted ? "Muted" : "Sound On",
                    symbol: isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill",
                    active: !isMuted
                ) {
                    isMuted.toggle()
                    bumpHUDTimer()
                }
            }

            detailButton(
                id: .next,
                title: "Next",
                symbol: "chevron.right",
                disabled: items.count <= 1
            ) {
                step(by: 1)
                bumpHUDTimer()
            }

            detailButton(
                id: .wallpaper,
                title: "Play as Wallpaper",
                symbol: "sparkles.tv"
            ) {
                onClose()
                onPlayAsWallpaper()
            }

            detailButton(
                id: .close,
                title: "Close",
                symbol: "xmark"
            ) {
                onClose()
            }
        }
        .padding(.horizontal, 36)
        .padding(.vertical, 22)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 28, style: .continuous)
                .strokeBorder(Color.white.opacity(0.14), lineWidth: 1)
        )
        .padding(.bottom, 44)
        .onChange(of: focusedControl) { _, _ in
            bumpHUDTimer()
        }
        .onExitCommand {
            hideHUD()
        }
    }

    private func detailButton(
        id: DetailControl,
        title: String,
        symbol: String,
        active: Bool = false,
        disabled: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        let isFocused = focusedControl == id
        return Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: symbol)
                    .font(.system(size: 20, weight: .semibold))
                Text(title)
                    .font(TVFont.mono(19, weight: isFocused ? .semibold : .medium))
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 14)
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
        .disabled(disabled)
        .opacity(disabled ? 0.45 : 1)
        .focused($focusedControl, equals: id)
    }

    private func step(by delta: Int) {
        guard items.count > 1 else { return }
        let next = (currentIndex + delta + items.count) % items.count
        currentIndex = next
        isPaused = false
    }

    private func handlePlayPause() {
        let now = ContinuousClock.now
        if let last = lastPlayPauseAt, last.duration(to: now) < .milliseconds(250) {
            return
        }
        lastPlayPauseAt = now
        isPaused.toggle()
        if showHUD {
            bumpHUDTimer()
        } else {
            revealHUD()
        }
    }

    private func revealHUD() {
        showHUD = true
        focusedControl = .playPause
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
            try? await Task.sleep(for: .seconds(6))
            guard !Task.isCancelled else { return }
            showHUD = false
            focusedControl = nil
        }
    }
}

// MARK: - Zero-Chrome Remote Catcher for Full-Screen Detail

private struct TVDetailRemoteCatcher: UIViewRepresentable {
    let isActive: Bool
    let onSelect: () -> Void
    let onPlayPause: () -> Void
    let onLeft: () -> Void
    let onRight: () -> Void
    let onMenu: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(
            onSelect: onSelect,
            onPlayPause: onPlayPause,
            onLeft: onLeft,
            onRight: onRight,
            onMenu: onMenu
        )
    }

    func makeUIView(context: Context) -> CatcherView {
        let view = CatcherView()
        context.coordinator.attach(to: view)
        context.coordinator.update(view: view, isActive: isActive)
        return view
    }

    func updateUIView(_ uiView: CatcherView, context: Context) {
        context.coordinator.onSelect = onSelect
        context.coordinator.onPlayPause = onPlayPause
        context.coordinator.onLeft = onLeft
        context.coordinator.onRight = onRight
        context.coordinator.onMenu = onMenu
        context.coordinator.update(view: uiView, isActive: isActive)
    }

    final class CatcherView: UIView {
        var focusEnabled = true
        override var canBecomeFocused: Bool { focusEnabled }

        override init(frame: CGRect) {
            super.init(frame: frame)
            backgroundColor = .clear
            isOpaque = false
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        override func didUpdateFocus(in context: UIFocusUpdateContext, with coordinator: UIFocusAnimationCoordinator) {}
    }

    @MainActor
    final class Coordinator: NSObject {
        var onSelect: () -> Void
        var onPlayPause: () -> Void
        var onLeft: () -> Void
        var onRight: () -> Void
        var onMenu: () -> Void

        private var wasActive = false
        private var recognizers: [UIGestureRecognizer] = []

        init(
            onSelect: @escaping () -> Void,
            onPlayPause: @escaping () -> Void,
            onLeft: @escaping () -> Void,
            onRight: @escaping () -> Void,
            onMenu: @escaping () -> Void
        ) {
            self.onSelect = onSelect
            self.onPlayPause = onPlayPause
            self.onLeft = onLeft
            self.onRight = onRight
            self.onMenu = onMenu
        }

        func attach(to view: CatcherView) {
            func addTap(_ press: UIPress.PressType, action: Selector) {
                let tap = UITapGestureRecognizer(target: self, action: action)
                tap.allowedPressTypes = [NSNumber(value: press.rawValue)]
                view.addGestureRecognizer(tap)
                recognizers.append(tap)
            }
            addTap(.select, action: #selector(handleSelect))
            addTap(.playPause, action: #selector(handlePlayPause))
            addTap(.leftArrow, action: #selector(handleLeft))
            addTap(.rightArrow, action: #selector(handleRight))
            addTap(.menu, action: #selector(handleMenu))

            let swipeLeft = UISwipeGestureRecognizer(target: self, action: #selector(handleRight))
            swipeLeft.direction = .left
            view.addGestureRecognizer(swipeLeft)
            recognizers.append(swipeLeft)

            let swipeRight = UISwipeGestureRecognizer(target: self, action: #selector(handleLeft))
            swipeRight.direction = .right
            view.addGestureRecognizer(swipeRight)
            recognizers.append(swipeRight)
        }

        func update(view: CatcherView, isActive: Bool) {
            view.focusEnabled = isActive
            for r in recognizers { r.isEnabled = isActive }
            if isActive && !wasActive {
                view.setNeedsFocusUpdate()
                view.updateFocusIfNeeded()
            }
            wasActive = isActive
        }

        @objc private func handleSelect() { onSelect() }
        @objc private func handlePlayPause() { onPlayPause() }
        @objc private func handleLeft() { onLeft() }
        @objc private func handleRight() { onRight() }
        @objc private func handleMenu() { onMenu() }
    }
}

// MARK: - Aspect-Fit AVPlayerLayer for Full-Screen Video Viewer

private struct TVDetailVideoPlayerView: UIViewRepresentable {
    let url: URL
    let muted: Bool
    let paused: Bool

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> VideoView {
        let view = VideoView()
        context.coordinator.configure(view: view, url: url, muted: muted, paused: paused)
        return view
    }

    func updateUIView(_ uiView: VideoView, context: Context) {
        context.coordinator.configure(view: uiView, url: url, muted: muted, paused: paused)
    }

    static func dismantleUIView(_ uiView: VideoView, coordinator: Coordinator) {
        coordinator.teardown(view: uiView)
    }

    final class VideoView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }

        override init(frame: CGRect) {
            super.init(frame: frame)
            backgroundColor = .clear
            isOpaque = false
            playerLayer.videoGravity = .resizeAspect
            playerLayer.backgroundColor = UIColor.clear.cgColor
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }
    }

    @MainActor
    final class Coordinator {
        private nonisolated(unsafe) var player: AVPlayer?
        private var currentURL: URL?
        private var isPaused = false
        private nonisolated(unsafe) var endObserver: NSObjectProtocol?

        func configure(view: VideoView, url: URL, muted: Bool, paused: Bool) {
            isPaused = paused
            if currentURL != url || player == nil {
                teardown(view: view)
                currentURL = url
                let item = KeyedStream.item(url)
                item.preferredForwardBufferDuration = 5
                let p = AVPlayer(playerItem: item)
                p.isMuted = muted
                p.actionAtItemEnd = .none
                p.automaticallyWaitsToMinimizeStalling = true
                p.audiovisualBackgroundPlaybackPolicy = .pauses
                player = p
                view.playerLayer.player = p

                endObserver = NotificationCenter.default.addObserver(
                    forName: .AVPlayerItemDidPlayToEndTime,
                    object: item,
                    queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self, let player = self.player else { return }
                        player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
                            Task { @MainActor [weak self] in
                                guard let self, finished, !self.isPaused, let p = self.player else { return }
                                p.play()
                            }
                        }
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

        func teardown(view: VideoView) {
            if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
            endObserver = nil
            player?.pause()
            player?.replaceCurrentItem(with: nil)
            player = nil
            currentURL = nil
            view.playerLayer.player = nil
        }

        deinit {
            if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
            player?.pause()
            player?.replaceCurrentItem(with: nil)
        }
    }
}
