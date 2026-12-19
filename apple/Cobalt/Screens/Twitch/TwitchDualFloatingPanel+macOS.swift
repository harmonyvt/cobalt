#if os(macOS)
import AppKit
import CobaltKit
import SwiftUI
import WebKit

// The floating player adopts the same native views (or the single embedded player) that
// are already running in Watch. No second stream, decoder or audio session is started.

/// Aspect-ratio mode for the macOS dual-stream floating panel.
enum TwitchDualPanelAspect: String, Sendable, Equatable {
    /// 16:9 Focus + Inset (default).
    case focus16x9
    /// 32:9 True Side-by-Side (both 16:9 streams full height side by side).
    case sideBySide32x9

    var ratio: NSSize {
        switch self {
        case .focus16x9: NSSize(width: 16, height: 9)
        case .sideBySide32x9: NSSize(width: 32, height: 9)
        }
    }

    var defaultSize: NSSize {
        switch self {
        case .focus16x9: NSSize(width: 608, height: 342)
        case .sideBySide32x9: NSSize(width: 896, height: 252)
        }
    }

    var minSize: NSSize {
        switch self {
        case .focus16x9: NSSize(width: 384, height: 216)
        case .sideBySide32x9: NSSize(width: 576, height: 162)
        }
    }

    var toggled: TwitchDualPanelAspect {
        self == .focus16x9 ? .sideBySide32x9 : .focus16x9
    }
}

/// One non-activating panel follows the playing session across apps and Spaces.
@MainActor
final class TwitchFloatingPanel: NSObject, NSWindowDelegate {
    private(set) var isOpen = false
    private(set) var aspect: TwitchDualPanelAspect = .focus16x9

    var onDidOpen: (() -> Void)?
    var onDidClose: ((_ restoredUI: Bool) -> Void)?
    var onRestoreUI: (() -> Void)?

    private var panel: NSPanel?
    private var lastFrame: NSRect?
    private var streamCount = 0

    private var minimumSize: NSSize {
        streamCount == 1 ? NSSize(width: 272, height: 153) : aspect.minSize
    }

    func open(host: TwitchPlayerHost) {
        guard !host.activeChannels.isEmpty else { return }
        if let panel {
            panel.orderFrontRegardless()
            return
        }

        streamCount = host.activeChannels.count
        if streamCount != 2 { aspect = .focus16x9 }
        let screen = MacWindows.window(id: MacWindowID.main)?.screen ?? NSScreen.main
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let initialSize = switch host.activeChannels.count {
        case 1: NSSize(width: 480, height: 270)
        case 2: aspect.defaultSize
        default: NSSize(width: 688, height: 387)
        }
        let proposed = NSRect(
            x: visible.maxX - initialSize.width - 24, y: visible.minY + 24,
            width: initialSize.width, height: initialSize.height
        )
        let frame = fitting(lastFrame ?? proposed, in: visible)

        let p = NSPanel(
            contentRect: frame,
            styleMask: [.nonactivatingPanel, .borderless, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        p.level = .floating
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.isFloatingPanel = true
        p.title = Copy.Twitch.pipEnter
        p.hidesOnDeactivate = false
        p.canHide = false
        p.acceptsMouseMovedEvents = true
        p.isReleasedWhenClosed = false
        p.isMovableByWindowBackground = true
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.aspectRatio = aspect.ratio
        p.minSize = minimumSize
        p.delegate = self

        panel = p
        // Claim the surfaces before AppKit mounts them to keep the inline slot from reclaiming one.
        isOpen = true
        onDidOpen?()
        let root = TwitchFloatingPanelContent(
            host: host,
            aspect: aspect,
            onToggleAspect: { [weak self] in self?.toggleAspect(host: host) },
            onRestore: { [weak self] in self?.restoreToMainWindow() },
            onClose: { [weak self] in self?.close(restoredUI: false) }
        )
        let hosting = NSHostingView(rootView: root)
        hosting.sizingOptions = []
        hosting.wantsLayer = true
        hosting.layer?.cornerRadius = 16
        hosting.layer?.cornerCurve = .continuous
        hosting.layer?.masksToBounds = true
        p.contentView = hosting

        p.orderFrontRegardless()
    }

    func close(restoredUI: Bool = false) {
        guard let p = panel else { return }
        lastFrame = p.frame
        panel = nil
        p.delegate = nil
        p.orderOut(nil)
        p.contentView = nil
        if isOpen {
            isOpen = false
            onDidClose?(restoredUI)
        }
    }

    func restoreToMainWindow() {
        MacWindows.reveal()
        onRestoreUI?()
        close(restoredUI: true)
    }

    func toggleAspect(host: TwitchPlayerHost) {
        if host.activeChannels.count >= 3 {
            host.setMultiStageMode(host.multiStageMode.next)
            return
        }
        guard host.activeChannels.count == 2 else { return }
        updateAspect(aspect.toggled, host: host)
    }

    /// The same panel follows the user's session when streams are added or removed.
    /// A 32:9 pair becomes a 16:9 canvas again as soon as the pair changes size.
    func syncStreamCount(host: TwitchPlayerHost) {
        guard let panel, !host.activeChannels.isEmpty, host.activeChannels.count != streamCount else { return }
        streamCount = host.activeChannels.count
        if streamCount != 2 && aspect != .focus16x9 {
            updateAspect(.focus16x9, host: host)
        } else {
            panel.minSize = minimumSize
            if let screen = panel.screen {
                panel.setFrame(fitting(panel.frame, in: screen.visibleFrame), display: true)
            }
        }
    }

    private func updateAspect(_ nextAspect: TwitchDualPanelAspect, host: TwitchPlayerHost) {
        guard let p = panel else { return }
        aspect = nextAspect
        let current = p.frame
        p.aspectRatio = aspect.ratio
        p.minSize = minimumSize

        // Keep top-right anchor stable while switching between 16:9 Focus+Inset and 32:9 Side-by-Side.
        let nextSize = aspect.defaultSize
        let visible = p.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? current
        let next = fitting(NSRect(
            x: current.maxX - nextSize.width, y: current.maxY - nextSize.height,
            width: nextSize.width, height: nextSize.height
        ), in: visible)

        if let hosting = p.contentView as? NSHostingView<TwitchFloatingPanelContent> {
            hosting.rootView = TwitchFloatingPanelContent(
                host: host,
                aspect: aspect,
                onToggleAspect: { [weak self] in self?.toggleAspect(host: host) },
                onRestore: { [weak self] in self?.restoreToMainWindow() },
                onClose: { [weak self] in self?.close(restoredUI: false) }
            )
        }
        p.setFrame(next, display: true, animate: true)
    }

    /// Retain a user-resized panel while keeping it reachable after a display change.
    private func fitting(_ frame: NSRect, in screen: NSRect) -> NSRect {
        TwitchWatchLayout.macFloatingFrame(frame, in: screen, aspect: aspect.ratio, minimumWidth: minimumSize.width)
    }

    func windowWillClose(_ notification: Notification) {
        close()
    }
}

/// SwiftUI body hosted inside `TwitchFloatingPanel`.
private struct TwitchFloatingPanelContent: View {
    let host: TwitchPlayerHost
    let aspect: TwitchDualPanelAspect
    let onToggleAspect: () -> Void
    let onRestore: () -> Void
    let onClose: () -> Void

    @State private var hovering = false

    private var streamCount: Int { host.activeChannels.count }
    private var isMulti: Bool { streamCount >= 3 }
    private var focusedSlot: TwitchDualSlot { host.dualMixer.focusedSlot }
    private var louderSlot: TwitchDualSlot? {
        host.isMuted || host.multiMixer.audibleSlots.isEmpty ? nil : host.dualMixer.louderSlot
    }

    var body: some View {
        ZStack {
            Color.black
            if isMulti {
                multiVideoBody
            } else if streamCount == 2 {
                dualVideoBody
            } else if streamCount == 1 {
                TwitchPanelSurface(slot: .a, embedded: host.activeMode == .embed)
            }
            // Keep the popover anchor mounted when the pointer leaves this panel for Mixer.
            hoverOverlay
                .opacity(hovering || host.userPaused ? 1 : 0)
                .allowsHitTesting(hovering || host.userPaused)
        }
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(.white.opacity(0.16), lineWidth: 1)
                .allowsHitTesting(false)
        }
        .onHover { isHovering in
            hovering = isHovering
        }
        .animation(.easeOut(duration: 0.16), value: hovering)
    }

    @ViewBuilder
    private var multiVideoBody: some View {
        let activeSlots = TwitchStreamSlot.slots(forCount: streamCount)
        let spotlight = host.multiMixer.spotlightSlot
        let dockSlots = activeSlots.filter { $0 != spotlight }

        switch host.multiStageMode {
        case .grid:
            if streamCount == 3 {
                HStack(spacing: 2) {
                    multiTile(slot: spotlight)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    VStack(spacing: 2) {
                        ForEach(dockSlots) { slot in
                            multiTile(slot: slot)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else {
                VStack(spacing: 2) {
                    HStack(spacing: 2) {
                        multiTile(slot: .a)
                        multiTile(slot: .b)
                    }
                    HStack(spacing: 2) {
                        multiTile(slot: .c)
                        multiTile(slot: .d)
                    }
                }
            }
        case .spotlight, .split7030:
            // Spotlight / 70-30 + right dock strip
            GeometryReader { geo in
                let fraction: CGFloat = host.multiStageMode == .split7030 ? 0.68 : 0.72
                let heroWidth = geo.size.width * fraction
                HStack(spacing: 2) {
                    multiTile(slot: spotlight)
                        .frame(width: heroWidth, height: geo.size.height)
                    VStack(spacing: 2) {
                        ForEach(dockSlots) { slot in
                            multiTile(slot: slot)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        case .stacked, .theaterStrip:
            GeometryReader { geo in
                let fraction: CGFloat = host.multiStageMode == .stacked ? 0.58 : 0.74
                let heroHeight = geo.size.height * fraction
                VStack(spacing: 2) {
                    multiTile(slot: spotlight)
                        .frame(width: geo.size.width, height: heroHeight)
                    HStack(spacing: 2) {
                        ForEach(dockSlots) { slot in
                            multiTile(slot: slot)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
    }

    @ViewBuilder
    private func multiTile(slot: TwitchStreamSlot) -> some View {
        let isAudible = !host.isMuted && host.multiMixer.gains.gain(for: slot) > 0.05
        let isSpotlight = host.multiMixer.spotlightSlot == slot
        let accent = Color(dualRGB: slot.darkRGB)
        ZStack(alignment: .topLeading) {
            TwitchPanelSurface(slot: slot)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .mediaMask()
            HStack(spacing: 4) {
                Circle()
                    .fill(accent)
                    .frame(width: 6, height: 6)
                Text(slot.label)
                    .font(Font.cobalt(10, .semibold))
                    .foregroundStyle(.white)
                if isAudible {
                    Image(systemName: Symbol.Twitch.unmuted)
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.white)
                }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .mediaGlassCapsule(interactive: false)
            .padding(6)
        }
        .overlay {
            if isSpotlight {
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .strokeBorder(accent.opacity(0.85), lineWidth: 1.5)
                    .allowsHitTesting(false)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            host.setSpotlight(slot)
        }
    }

    @ViewBuilder
    private var dualVideoBody: some View {
        switch aspect {
        case .focus16x9:
            GeometryReader { geo in
                let roles = TwitchDualLayout.heroAndInset(focused: focusedSlot)
                let insetSize = TwitchDualLayout.insetSize(for: geo.size, widthFraction: 0.32, minWidth: 120, maxWidth: 210)
                ZStack(alignment: .bottomTrailing) {
                    TwitchPanelSurface(slot: roles.hero.streamSlot)
                        .frame(width: geo.size.width, height: geo.size.height)
                        .mediaMask()

                    ZStack(alignment: .topLeading) {
                        TwitchPanelSurface(slot: roles.inset.streamSlot)
                            .frame(width: insetSize.width, height: insetSize.height)
                            .mediaMask()
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .overlay {
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .strokeBorder(.white.opacity(0.32), lineWidth: 1.5)
                            }
                        if louderSlot == roles.inset {
                            speakerBadge
                                .padding(6)
                        }
                    }
                    .contentShape(Rectangle())
                    .onTapGesture {
                        host.swapDualFocus()
                    }
                    .padding(12)
                }
            }
        case .sideBySide32x9:
            HStack(spacing: 2) {
                tile(slot: .primary)
                tile(slot: .secondary)
            }
        }
    }

    @ViewBuilder
    private func tile(slot: TwitchDualSlot) -> some View {
        ZStack(alignment: .topLeading) {
            TwitchPanelSurface(slot: slot.streamSlot)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .mediaMask()
            if louderSlot == slot {
                speakerBadge
                    .padding(8)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            host.setDualFocus(slot)
        }
    }

    private var speakerBadge: some View {
        Image(systemName: Symbol.Twitch.unmuted)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.white)
            .padding(6)
            .mediaGlassCircle(interactive: false)
    }

    private var hoverOverlay: some View {
        VStack(spacing: 0) {
            // Top bar: return to window + close
            HStack(spacing: 8) {
                Button(action: onRestore) {
                    Label(Copy.Twitch.closeFloatingWindow, systemImage: Symbol.Twitch.pipExit)
                        .labelStyle(.iconOnly)
                        .font(.system(size: 14, weight: .semibold))
                        .frame(width: Metrics.hit, height: Metrics.hit)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.white)
                .mediaGlassCircle()
                .help(Copy.Twitch.closeFloatingWindow)

                Text(host.focusedChannel.map { StreamAddress.displayLabel(for: $0) } ?? "")
                    .font(.headline)
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, minHeight: Metrics.hit, alignment: .leading)
                    .contentShape(Rectangle())
                    .gesture(WindowDragGesture())

                Button(action: onClose) {
                    Label(Copy.Twitch.close, systemImage: Symbol.Twitch.close)
                        .labelStyle(.iconOnly)
                        .font(.system(size: 13, weight: .semibold))
                        .frame(width: Metrics.hit, height: Metrics.hit)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.white)
                .mediaGlassCircle()
                .help(Copy.Twitch.close)
            }
            .padding(10)
            .background(alignment: .top) {
                MediaEdgeVignette(edge: .top, height: 64, intensity: 0.48)
            }

            Spacer(minLength: 0)

            // Bottom transport + audio + layout toggle
            MediaGlassGroup(spacing: 8) {
                HStack(spacing: 8) {
                    Button {
                        host.setPaused(!host.userPaused)
                    } label: {
                        Image(systemName: host.userPaused ? "play.fill" : "pause.fill")
                            .font(.system(size: 14, weight: .semibold))
                            .frame(width: Metrics.hit, height: Metrics.hit)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.white)
                    .mediaGlassCircle()
                    .help(host.userPaused ? Copy.Twitch.play : Copy.Twitch.pause)
                    .accessibilityLabel(host.userPaused ? Copy.Twitch.play : Copy.Twitch.pause)

                    Button(host.isMuted ? Copy.Twitch.unmute : Copy.Twitch.mute,
                           systemImage: host.isMuted ? Symbol.Twitch.muted : Symbol.Twitch.unmuted) {
                        host.toggleMute()
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.plain)
                    .foregroundStyle(.white)
                    .frame(width: Metrics.hit, height: Metrics.hit)
                    .mediaGlassCircle()
                    .help(host.isMuted ? Copy.Twitch.unmute : Copy.Twitch.mute)

                    if streamCount >= 2 {
                        TwitchAudioMixerButton(compact: true)
                            .background(.black.opacity(0.45), in: Capsule())
                            .environment(\.colorScheme, .dark)

                        Button(Copy.Twitch.swapFocus, systemImage: isMulti ? Symbol.Twitch.cycleFocus : Symbol.Twitch.swapFocus) {
                            if isMulti { host.cycleSpotlight(forward: true) }
                            else { host.swapDualFocus() }
                        }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.plain)
                        .foregroundStyle(.white)
                        .frame(width: Metrics.hit, height: Metrics.hit)
                        .mediaGlassCircle()
                        .help(Copy.Twitch.swapFocus)

                        let layoutIcon = isMulti
                            ? host.multiStageMode.symbolName(forStreamCount: streamCount)
                            : (aspect == .focus16x9 ? Symbol.Twitch.splitLayoutHorizontal : Symbol.Twitch.focusLayout)
                        let layoutLabel = isMulti
                            ? host.multiStageMode.next.label(forStreamCount: streamCount)
                            : (aspect == .focus16x9 ? Copy.Twitch.dualSideBySide32x9 : Copy.Twitch.dualFocus16x9)
                        Button(layoutLabel, systemImage: layoutIcon, action: onToggleAspect)
                            .labelStyle(.iconOnly)
                            .buttonStyle(.plain)
                            .foregroundStyle(.white)
                            .frame(width: Metrics.hit, height: Metrics.hit)
                            .mediaGlassCircle()
                            .help(layoutLabel)
                    }
                }
            }
            .padding(10)
            .background(alignment: .bottom) {
                MediaEdgeVignette(edge: .bottom, height: 76, intensity: 0.52)
            }
        }
    }
}

/// Adopt only the live view. The main window mounts it again when the panel relinquishes it.
private struct TwitchPanelSurface: NSViewRepresentable {
    let slot: TwitchStreamSlot
    var embedded = false

    func makeNSView(context: Context) -> PanelSlotContainerView {
        let v = PanelSlotContainerView()
        v.wantsLayer = true
        v.layer?.backgroundColor = NSColor.black.cgColor
        return v
    }

    func updateNSView(_ container: PanelSlotContainerView, context: Context) {
        let host = TwitchPlayerHost.shared
        guard host.isPiPOwningViews, host.channel(for: slot) != nil else { return }
        let target: NSView = embedded ? host.webView : host.nativeView(for: slot)
        for sub in container.subviews where sub !== target {
            sub.removeFromSuperview()
        }
        if target.superview !== container {
            target.removeFromSuperview()
            target.autoresizingMask = [.width, .height]
            target.isHidden = false
            target.alphaValue = 1
            container.addSubview(target)
            if !embedded { host.notifyNativeViewReparented(for: slot) }
        }
        if target.frame != container.bounds {
            target.frame = container.bounds
        }
    }
}

private final class PanelSlotContainerView: NSView {
    override func layout() {
        super.layout()
        for sub in subviews where sub.frame != bounds {
            sub.frame = bounds
        }
    }
}
#endif
