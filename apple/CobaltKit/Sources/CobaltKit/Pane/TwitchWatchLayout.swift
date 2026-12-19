import CoreGraphics

/// Pure layout decisions for `TwitchStreamPage` across every device posture and pane shape.
///
/// The watch surface always renders the same three parts — video/TV stage, unified stream bar, and
/// live chat — arranged into two predictable geometries (stacked or side-by-side) rather than
/// morphing into separate screens per posture.
public enum TwitchWatchLayout: Equatable, Sendable {
    /// Keep a floating player within the usable desktop, including displays with a
    /// negative origin. Resizing preserves the bottom-right corner when possible.
    public static func macFloatingFrame(
        _ proposed: CGRect, in screen: CGRect, aspect: CGSize, minimumWidth: CGFloat
    ) -> CGRect {
        guard !screen.isEmpty, aspect.width > 0, aspect.height > 0 else { return .zero }
        let ratio = aspect.width / aspect.height
        let width = min(max(minimumWidth, proposed.width), screen.width, screen.height * ratio)
        let height = width / ratio
        return CGRect(
            x: min(max(screen.minX, proposed.maxX - width), screen.maxX - width),
            y: min(max(screen.minY, proposed.minY), screen.maxY - height),
            width: width, height: height
        )
    }

    /// Video + stream bar stacked over live chat (iPhone portrait, folded Duo, Duo wide `screen`, iPad/Mac column).
    case stacked(videoMaxHeight: CGFloat?)
    /// Video + stream bar beside live chat (Duo tall `screen`, landscape iPhone sheet, iPad/Mac spanned).
    case sideBySide(chatWidth: CGFloat)

    /// Minimum container width to switch a single landscape container (`.tall` in a rotated iPhone sheet) to side-by-side.
    public static let sideBySideMinWidth: CGFloat = 560
    /// Aspect threshold (`width > height * ratio`) for switching a single container to side-by-side.
    public static let sideBySideAspect: CGFloat = 1.15
    /// Width at or above which the stream bar uses a single horizontal row (identity leading, controls trailing).
    public static let inlineBarMinWidth: CGFloat = 480
    /// Clamped chat column width range in side-by-side layouts.
    public static let chatMinWidth: CGFloat = 280
    public static let chatMaxWidth: CGFloat = 400
    /// Target chat share of width in side-by-side layouts before clamping.
    public static let chatFraction: CGFloat = 0.42
    /// Maximum share of height the stacked 16:9 player may take, keeping live chat and the composer visible.
    public static let stackedVideoMaxHeightFraction: CGFloat = 0.38
    /// Maximum share of height the stacked 16:9 player may take in wide-portrait unfolded containers
    /// (`width >= sideBySideMinWidth && height > width`, e.g. Duo unfolded `669x951` or iPad portrait),
    /// allowing full-width 16:9 video without pillarboxing while keeping >= 52% of height for chat.
    public static let widePortraitVideoMaxHeightFraction: CGFloat = 0.48
    /// Floor for the stacked video cap so playback stays watchable even with the software keyboard up.
    public static let stackedVideoMinCap: CGFloat = 140
    /// Target chat share of width in single-focus Unfolded Wide watch (~62% video / 38% chat).
    public static let singleFocusChatFraction: CGFloat = 0.38
    /// Video height range in stacked postures while the software keyboard is active (Keyboard-Open Guarantee).
    public static let keyboardVideoMinHeight: CGFloat = 132
    public static let keyboardVideoMaxHeight: CGFloat = 180
    public static let keyboardVideoHeightFraction: CGFloat = 0.34

    /// Resolves how a single-container watch pane (`.tall` or `.wide`) arranges video, stream bar, and chat.
    ///
    /// - Parameters:
    ///   - isWideShape: `true` when `PaneShape == .wide` (Duo landscape/wide, iPad/Mac spanned).
    ///   - size: The measured container size (`CGSize.zero` before the first layout pass).
    ///   - keyboardOpen: `true` when the software keyboard or inline emote picker is open.
    ///     Wide portrait unfolded containers (such as iPhone Duo `669x951`) default to `.stacked`
    ///     for full-width 16:9 video over chat, and smoothly transition to `.sideBySide` while typing
    ///     so video glides beside chat instead of getting crushed vertically.
    public static func resolve(
        isWideShape: Bool,
        size: CGSize,
        keyboardOpen: Bool = false
    ) -> TwitchWatchLayout {
        let measured = size.width > 0 && size.height > 0
        let landscapeCompact = measured && size.width >= sideBySideMinWidth && size.width > size.height * sideBySideAspect
        let widePortraitWithKeyboard = measured && keyboardOpen && size.width >= sideBySideMinWidth
        if isWideShape || landscapeCompact || widePortraitWithKeyboard {
            return .sideBySide(chatWidth: chatWidth(for: size.width))
        }
        return .stacked(videoMaxHeight: stackedVideoMaxHeight(for: size, keyboardOpen: keyboardOpen))
    }

    /// Adaptive chat column width for side-by-side layouts: compact on Duo tall (~281 pt), desktop-proportioned on Mac/iPad (400 pt).
    public static func chatWidth(for totalWidth: CGFloat) -> CGFloat {
        guard totalWidth > 0 else { return 320 }
        let proposed = (totalWidth * chatFraction).rounded()
        let upperBound = min(chatMaxWidth, max(chatMinWidth, (totalWidth * 0.48).rounded()))
        return min(max(proposed, chatMinWidth), upperBound)
    }

    /// Adaptive chat column width for single-focus full-canvas wide layouts (~62% video / 38% chat, clamped 280–400 pt).
    public static func singleFocusChatWidth(for totalWidth: CGFloat) -> CGFloat {
        guard totalWidth > 0 else { return 340 }
        let proposed = (totalWidth * singleFocusChatFraction).rounded()
        let upperBound = min(chatMaxWidth, max(chatMinWidth, (totalWidth * 0.44).rounded()))
        return min(max(proposed, chatMinWidth), upperBound)
    }

    /// The Mac reserves most of the window for video. Zero means automatic sizing. Clamp a saved
    /// width to the current window without losing the user's setting when the window shrinks.
    public static func macChatWidth(for totalWidth: CGFloat, preferred: CGFloat = 0) -> CGFloat {
        guard totalWidth > 0 else { return 360 }
        let automatic = min(420, (totalWidth * 0.30).rounded())
        let proposed = preferred > 0 ? preferred.rounded() : automatic
        let limit = min(560, (totalWidth * 0.46).rounded())
        return min(limit, max(320, proposed))
    }

    /// Maximum height for the 16:9 player in stacked mode: full 16:9 width on tall panes and wide-portrait
    /// unfolded panes, capped on shorter/keyboard panes.
    public static func stackedVideoMaxHeight(for size: CGSize) -> CGFloat? {
        guard size.width > 0, size.height > 0 else { return nil }
        let natural = size.width * 9 / 16
        let fraction = (size.width >= sideBySideMinWidth && size.height > size.width)
            ? widePortraitVideoMaxHeightFraction
            : stackedVideoMaxHeightFraction
        let cap = max(stackedVideoMinCap, (size.height * fraction).rounded())
        return min(natural, cap)
    }

    /// Keyboard-aware stacked video height cap guaranteeing live video + readable chat + composer + keyboard
    /// all remain comfortably visible simultaneously.
    public static func stackedVideoMaxHeight(for size: CGSize, keyboardOpen: Bool) -> CGFloat? {
        guard keyboardOpen else { return stackedVideoMaxHeight(for: size) }
        guard size.width > 0, size.height > 0 else { return nil }
        let natural = size.width * 9 / 16
        let proposed = (size.height * keyboardVideoHeightFraction).rounded()
        let cap = min(keyboardVideoMaxHeight, max(keyboardVideoMinHeight, proposed))
        return min(natural, cap)
    }

    /// Whether the separate stream bar should condense into compact Clear Liquid Glass controls overlaid on the video
    /// stage (Tabletop above the crease, or stacked portrait while the software keyboard is open).
    public static func compactOverlayStreamBar(isStacked: Bool, isTabletop: Bool, keyboardOpen: Bool) -> Bool {
        isTabletop || (isStacked && keyboardOpen)
    }

    /// Whether the stream bar sits on one horizontal row (identity leading, controls trailing) instead of two rows.
    public static func isInlineStreamBar(width: CGFloat, accessibilityText: Bool) -> Bool {
        !accessibilityText && width >= inlineBarMinWidth
    }

    /// Whether live video players/decoders (`TwitchPlayer`, `TwitchDualStage`, `TwitchDualBarThumb`) should run.
    /// Chat Only mode keeps video completely torn down so zero decoders, HLS streams, or PiP surfaces run.
    public static func shouldRunVideoPlayer(isChatOnly: Bool) -> Bool {
        !isChatOnly
    }

    /// Whether iPhone Duo Half-Closed Tabletop posture (horizontal crease, video above / chat below)
    /// should relocate watch controls off the top navigation bar into a dedicated bottom Liquid Glass pill
    /// below the chat composer so the angled upper display stays unobstructed.
    /// In Chat Only mode there is no upper video half, so controls stay in the top toolbar and chat gets full height.
    public static func usesTabletopBottomControlDeck(
        ownsGlassHUD: Bool,
        isVerticalFold: Bool,
        isChatOnly: Bool = false
    ) -> Bool {
        ownsGlassHUD && isVerticalFold && !isChatOnly
    }

    /// Whether the tabletop bottom Liquid Glass control pill should currently be rendered below the composer.
    /// Collapses while the software keyboard or emote picker is active so chat and typing keep full height.
    public static func showsTabletopBottomControlDeck(
        usesDeck: Bool,
        keyboardOpen: Bool,
        emotePickerOpen: Bool
    ) -> Bool {
        usesDeck && !keyboardOpen && !emotePickerOpen
    }

    /// Whether `PaneChrome` should suppress its header bar (single-focus Glass HUD or stream fullscreen).
    public static func shouldHideChromeHeader(ownsGlassHUD: Bool, isFullscreen: Bool) -> Bool {
        ownsGlassHUD || isFullscreen
    }

    /// Whether `PaneChrome` should show the native system navigation toolbar.
    /// Fullscreen hides the system toolbar so the video stage owns the entire viewport.
    public static func shouldShowSystemToolbar(ownsGlassHUD: Bool, isFullscreen: Bool) -> Bool {
        ownsGlassHUD && !isFullscreen
    }

    /// Whether live chat should stay subscribed/visible in the current watch state.
    /// Fullscreen hides chat so the stream fills the screen without background chat rendering churn;
    /// Chat Only always keeps chat visible whenever the pane is open.
    public static func shouldShowChat(
        isBar: Bool,
        isPaneHidden: Bool,
        isFullscreen: Bool,
        isChatOnly: Bool = false
    ) -> Bool {
        !isBar && !isPaneHidden && (isChatOnly || !isFullscreen)
    }

    /// Whether the optional floating Liquid Glass controls overlay should be shown in fullscreen.
    public static func shouldShowFullscreenButtons(isFullscreen: Bool, buttonsVisible: Bool) -> Bool {
        isFullscreen && buttonsVisible
    }

    /// Whether system chrome (status bar, home indicator) should be hidden for pure edge-to-edge fullscreen video.
    public static func shouldHideSystemOverlays(isFullscreen: Bool, buttonsVisible: Bool) -> Bool {
        isFullscreen && !buttonsVisible
    }
}
