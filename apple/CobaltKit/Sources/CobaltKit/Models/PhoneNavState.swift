import Foundation
import Observation

// What the compact iPhone / iPhone Duo tabs show and where they are (apple 04-PHASE4 4.1).
//
// `AppModel.selectedTab` is the app's one answer to "which screen is in front", and screens read it (the studio stops its
// polling, the library locks the hidden album, the home screen takes pastes). On the Mac and wide iPad a tab is a screen, so
// the answer is the tab. On compact iPhone and iPhone Duo five top-level tabs (`capture`, `library`, `chat`, `live`, `tools`)
// hold twelve screens, so the answer is worked out here: `PhoneNavState.active` is the screen that is really showing, and
// `PhoneTabs` / `RegularFiveTabs` writes it into `selectedTab` whenever it changes (a segment, a pushed row, a pop, a tab).
// Anything that writes `selectedTab` (a deep link, a paste, a launch argument) is read the other way: `show(_:)` moves the
// tabs to that screen.

/// The five top-level tabs shared by compact iPhone (`PhoneTabs`) and iPhone Duo / narrow iPad (`RegularFiveTabs`).
public enum PhoneSlot: String, Hashable, CaseIterable, Sendable {
    case capture, library, chat, live, tools
}

/// The live tab's parts: the OBS stage (first), the twitch watch and the 7tv emotes.
public enum LiveSegment: String, Hashable, CaseIterable, Sendable {
    case stage, twitch, sevenTv

    public var tab: AppTab {
        switch self {
        case .stage: return .stage
        case .twitch: return .twitch
        case .sevenTv: return .sevenTv
        }
    }

    public init?(tab: AppTab) {
        switch tab {
        case .stage: self = .stage
        case .twitch: self = .twitch
        case .sevenTv: self = .sevenTv
        default: return nil
        }
    }
}

/// The two halves of the top-level chat tab: chat threads and swarms.
public enum AssistantSegment: String, Hashable, CaseIterable, Sendable {
    case chat, swarms

    public var tab: AppTab { self == .chat ? .chat : .swarms }

    public init?(tab: AppTab) {
        switch tab {
        case .chat: self = .chat
        case .swarms: self = .swarms
        default: return nil
        }
    }
}

/// What a row of the compact tools list pushes. The stack's path is these, so a pop is a change of `path` and `active` follows it.
public enum ToolsDestination: String, Hashable, CaseIterable, Sendable {
    case links, editor, booru, names, terminal

    /// Whether this server (and this device) has the screen.
    @MainActor
    public func isAvailable(_ model: AppModel) -> Bool {
        switch self {
        case .links: return AppTab.links.isAvailable(with: model.capabilities)
        case .editor: return model.editor.isAvailable
        case .booru: return AppTab.booru.isAvailable(with: model.capabilities)
        case .names: return AppTab.names.isAvailable(with: model.capabilities)
        case .terminal: return model.unkernel.snapshot.isSupported || model.isPreview
        }
    }
}

@MainActor
@Observable
public final class PhoneNavState {
    public var slot: PhoneSlot = .capture
    /// The part of the live tab that was last open; kept across launches.
    public var live: LiveSegment { didSet { defaults.set(live.rawValue, forKey: Self.liveKey) } }
    /// The half of the chat tab (chat or swarms) that was last open; kept across launches.
    public var assistants: AssistantSegment { didSet { defaults.set(assistants.rawValue, forKey: Self.assistantsKey) } }
    /// What the tools tab has pushed, in order (empty: the list).
    public var path: [ToolsDestination] = []
    /// The settings sheet (the gear in every root tab's bar).
    public var settingsShown = false

    private let defaults: UserDefaults
    private static let liveKey = "phone.live.segment"
    private static let assistantsKey = "phone.tools.assistants"

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        live = defaults.string(forKey: Self.liveKey).flatMap(LiveSegment.init(rawValue:)) ?? .stage
        assistants = defaults.string(forKey: Self.assistantsKey).flatMap(AssistantSegment.init(rawValue:)) ?? .chat
    }

    /// The screen that is showing, as `selectedTab` says it: the tab's own screen, the chat/swarms segment, the live segment,
    /// or what the tools tab has on top (the tools list itself is `.tools`).
    public var active: AppTab {
        switch slot {
        case .capture: return .save
        case .library: return .library
        case .chat: return assistants.tab
        case .live: return live.tab
        case .tools:
            switch path.last {
            case nil: return .tools
            case .links: return .links
            case .editor: return .tools
            case .booru: return .booru
            case .names: return .names
            case .terminal: return .terminal
            }
        }
    }

    /// The screen that is showing, clamped to the segments `capabilities` actually offers.
    public func active(for capabilities: Capabilities) -> AppTab {
        switch slot {
        case .chat: return resolvedAssistants(for: capabilities).tab
        case .live: return resolvedLive(for: capabilities).tab
        case .capture, .library, .tools: return active
        }
    }

    /// Moves the tabs to the screen `tab` names (something wrote `selectedTab`). Settings is a sheet here, not a tab: it opens
    /// over whatever shows. The queue is left to `QueueTabRedirect` (it opens the activity sheet and selects capture).
    public func show(_ tab: AppTab) {
        switch tab {
        case .save: slot = .capture
        case .library: slot = .library
        case .chat:
            slot = .chat
            assistants = .chat
        case .swarms:
            slot = .chat
            assistants = .swarms
        case .stage, .twitch, .sevenTv:
            slot = .live
            if let segment = LiveSegment(tab: tab) { live = segment }
        case .links: push(.links)
        case .booru: push(.booru)
        case .names: push(.names)
        case .terminal: push(.terminal)
        case .tools:
            slot = .tools
            if !path.isEmpty { path = [] }
        case .settings: settingsShown = true
        case .queue: break
        }
    }

    private func push(_ destination: ToolsDestination) {
        slot = .tools
        if path != [destination] { path = [destination] }
    }

    /// Whether the top-level chat slot (chat and/or swarms) is available for `capabilities`.
    public nonisolated static func hasChatSlot(for capabilities: Capabilities) -> Bool {
        AssistantSegment.allCases.contains { $0.tab.isAvailable(with: capabilities) }
    }

    /// Whether the top-level live slot (stage, twitch, or 7tv) is available for `capabilities`.
    public nonisolated static func hasLiveSlot(for capabilities: Capabilities) -> Bool {
        LiveSegment.allCases.contains { $0.tab.isAvailable(with: capabilities) }
    }

    /// The active chat/swarms segment clamped to what `capabilities` offers.
    public func resolvedAssistants(for capabilities: Capabilities) -> AssistantSegment {
        let available = AssistantSegment.allCases.filter { $0.tab.isAvailable(with: capabilities) }
        guard !available.isEmpty else { return assistants }
        return available.contains(assistants) ? assistants : available[0]
    }

    /// The active live segment clamped to what `capabilities` offers.
    public func resolvedLive(for capabilities: Capabilities) -> LiveSegment {
        let available = LiveSegment.allCases.filter { $0.tab.isAvailable(with: capabilities) }
        guard !available.isEmpty else { return live }
        return available.contains(live) ? live : available[0]
    }

    /// The tabs this server has. Capture is always there; library needs `features.library`, chat needs `features.chat` or
    /// swarms (`features.library`), live needs `features.stage`, tools needs at least one secondary screen.
    public static func slots(for model: AppModel) -> [PhoneSlot] {
        var slots: [PhoneSlot] = [.capture]
        if AppTab.library.isAvailable(with: model.capabilities) { slots.append(.library) }
        if hasChatSlot(for: model.capabilities) { slots.append(.chat) }
        if hasLiveSlot(for: model.capabilities) { slots.append(.live) }
        if ToolsDestination.allCases.contains(where: { $0.isAvailable(model) }) { slots.append(.tools) }
        return slots
    }

    /// Badge count for each compact / Duo rail slot: waiting swarms badge on `.chat`, Unkernel active items on `.tools`.
    public nonisolated static func badgeCount(for slot: PhoneSlot, swarmsWaiting: Int, unkernelBadge: Int) -> Int {
        switch slot {
        case .chat: return swarmsWaiting
        case .tools: return unkernelBadge
        case .capture, .library, .live: return 0
        }
    }

    /// A tab the server lost (the capabilities changed under it) falls back to capture; an unavailable segment falls back
    /// to an available peer; a pushed tools screen the server lost returns to the list.
    public func settle(with model: AppModel) {
        if !Self.slots(for: model).contains(slot) { slot = .capture }
        let clampedAssistants = resolvedAssistants(for: model.capabilities)
        if assistants != clampedAssistants { assistants = clampedAssistants }
        let clampedLive = resolvedLive(for: model.capabilities)
        if live != clampedLive { live = clampedLive }
        if slot == .tools, let top = path.last, !top.isAvailable(model) { path = [] }
    }
}

/// Pure tab-partitioning helpers shared across wide iPad (`.sidebarAdaptable`), iPhone Duo / narrow iPad (`RegularFiveTabs`),
/// and the macOS sidebar. Kept in CobaltKit so tab order, de-duplication, and badge ownership are directly unit-testable.
public enum ShellTabLayout {
    /// Mac sidebar order is independent of the compact tab strip. The existing availability
    /// and badge rules still apply to each row.
    public enum MacSection: CaseIterable, Sendable {
        case media, live, tools, activity

        public func tabs(available: [AppTab]) -> [AppTab] {
            let order: [AppTab] = switch self {
            case .media: [.save, .library, .links]
            case .live: [.twitch, .stage, .chat, .sevenTv]
            case .tools: [.booru, .swarms, .names]
            case .activity: [.queue, .terminal]
            }
            return order.filter(available.contains)
        }
    }

    /// Wide iPad primary top-level tabs shown directly in the floating tab bar (up to 4 + Tools = 5):
    /// Save, Library, Chat, Live (first available of Twitch / Stage / 7TV).
    public static func regularPrimaryTabs(visibleTabs: [AppTab]) -> [AppTab] {
        let visible = visibleTabs.filter { $0 != .queue && $0 != .tools }
        var primary: [AppTab] = []
        for candidate in [AppTab.save, .library, .chat] where visible.contains(candidate) {
            primary.append(candidate)
        }
        if let live = [AppTab.twitch, .stage, .sevenTv].first(where: { visible.contains($0) }) {
            primary.append(live)
        }
        return primary
    }

    /// Wide iPad secondary workspaces tucked into the `Tools` sidebar section and reachable in one tap from `RegularToolsHub`.
    /// Never duplicates any tab already in `regularPrimaryTabs`.
    public static func regularSecondaryTabs(visibleTabs: [AppTab], includeTerminal: Bool) -> [AppTab] {
        let primary = Set(regularPrimaryTabs(visibleTabs: visibleTabs))
        var list = visibleTabs.filter { $0 != .queue && $0 != .tools && !primary.contains($0) }
        if includeTerminal {
            list.append(.terminal)
        }
        return list
    }

    /// Wide iPad `Tools` tab badge: only counts badges for workspaces actually present in `secondaryTabs`.
    public static func wideToolsBadgeCount(secondaryTabs: [AppTab], swarmsWaiting: Int, unkernelBadge: Int) -> Int {
        (secondaryTabs.contains(.swarms) ? swarmsWaiting : 0)
            + (secondaryTabs.contains(.terminal) ? unkernelBadge : 0)
    }

    /// Secondary workspaces tucked into `RegularToolsHub` on iPhone Duo unfolded / narrow iPad (`RegularFiveTabs`).
    /// Excludes Save, Library, Chat, Swarms (inside top-level Chat), Live segments, Queue, Tools, and Settings sheet.
    public static func regularRailToolsTabs(visibleTabs: [AppTab], includeTerminal: Bool) -> [AppTab] {
        let excluded: Set<AppTab> = [.save, .library, .chat, .swarms, .stage, .twitch, .sevenTv, .queue, .tools, .settings]
        var list = visibleTabs.filter { !excluded.contains($0) }
        if includeTerminal {
            list.append(.terminal)
        }
        return list
    }

    /// Top-level Vertical Controls rail slots on iPhone Duo unfolded / narrow iPad (`RegularFiveTabs`), mirroring `PhoneTabs`.
    public static func regularRailSlots(capabilities: Capabilities, hasTools: Bool) -> [PhoneSlot] {
        var list: [PhoneSlot] = [.capture]
        if AppTab.library.isAvailable(with: capabilities) { list.append(.library) }
        if PhoneNavState.hasChatSlot(for: capabilities) { list.append(.chat) }
        if PhoneNavState.hasLiveSlot(for: capabilities) { list.append(.live) }
        if hasTools { list.append(.tools) }
        return list
    }

    /// macOS sidebar tabs: promotes Save, Library, Chat to the top, followed by remaining workspaces (excluding Settings),
    /// plus Terminal when supported.
    public static func macSidebarTabs(visibleTabs: [AppTab], includeTerminal: Bool) -> [AppTab] {
        let available = visibleTabs.filter { $0 != .settings && $0 != .tools }
        var ordered: [AppTab] = []
        for promoted in [AppTab.save, .library, .chat] where available.contains(promoted) {
            ordered.append(promoted)
        }
        let placed = Set(ordered)
        for tab in available where !placed.contains(tab) {
            ordered.append(tab)
        }
        if includeTerminal {
            ordered.append(.terminal)
        }
        return ordered
    }
}
