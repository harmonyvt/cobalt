import Foundation
import Testing
@testable import CobaltKit

@Suite("Phone & Shell Navigation")
@MainActor
struct PhoneNavTests {
    private func freshDefaults() -> UserDefaults {
        let suite = "PhoneNavTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    private func makeCapabilities(
        kind: ServerKind = .fork,
        library: Bool = true,
        chat: Bool = true,
        stage: Bool = true,
        shareSets: Bool = true,
        booru: Bool = true,
        names: Bool = true,
        editor: Bool = true
    ) -> Capabilities {
        var caps = Capabilities(
            kind: kind,
            cobaltVersion: "11.7.1",
            studio: true,
            upload: true,
            library: library,
            saveProgress: true,
            renderProgress: true,
            finishesUnpolled: true,
            limits: .fork,
            mediaBaseURL: URL(string: "https://media.example.com"),
            key: .valid,
            keyName: "test",
            livePush: false,
            notifyBridge: false,
            crop: true
        )
        caps.chat = chat
        caps.stage = stage
        caps.shareSets = shareSets
        caps.booru = booru
        caps.names = names
        caps.editor = editor
        return caps
    }

    // MARK: - Top-level 5-slot structure

    @Test func phoneSlotsPromoteChatToMainRow() {
        #expect(PhoneSlot.allCases == [.capture, .library, .chat, .live, .tools])
        #expect(ToolsDestination.allCases == [.links, .editor, .booru, .names, .terminal])
    }

    @Test func slotsVisibilityMatchesServerCapabilities() {
        let full = Harness(.happy)
        #expect(PhoneNavState.slots(for: full.app) == [.capture, .library, .chat, .live, .tools])

        // Plain cobalt: no library, no chat/swarms, no live (preview harness still advertises preview terminal in tools).
        let plain = Harness(.plainCobalt)
        let plainSlots = PhoneNavState.slots(for: plain.app)
        #expect(plainSlots.contains(.capture))
        #expect(!plainSlots.contains(.library))
        #expect(!plainSlots.contains(.chat))
        #expect(!plainSlots.contains(.live))

        // Server with library (hence swarms) but chat disabled still surfaces the chat slot for swarms,
        // and settles/resolves to `.swarms`.
        let swarmsOnlyCaps = makeCapabilities(library: true, chat: false, stage: false, shareSets: false, booru: false, names: false, editor: false)
        full.app.apply(swarmsOnlyCaps)
        let swarmsSlots = PhoneNavState.slots(for: full.app)
        #expect(swarmsSlots.contains(.capture))
        #expect(swarmsSlots.contains(.library))
        #expect(swarmsSlots.contains(.chat))
        #expect(!swarmsSlots.contains(.live))

        let nav = PhoneNavState(defaults: freshDefaults())
        nav.slot = .chat
        #expect(nav.resolvedAssistants(for: swarmsOnlyCaps) == .swarms)
        #expect(nav.active(for: swarmsOnlyCaps) == .swarms)
        nav.settle(with: full.app)
        #expect(nav.assistants == .swarms)
        #expect(nav.active == .swarms)
    }

    // MARK: - Routing, deep links & segment switching

    @Test func showChatAndSwarmsRoutesDirectlyToTopLevelChatSlot() {
        let nav = PhoneNavState(defaults: freshDefaults())

        nav.show(.chat)
        #expect(nav.slot == .chat)
        #expect(nav.assistants == .chat)
        #expect(nav.active == .chat)
        #expect(nav.path.isEmpty)

        nav.show(.swarms)
        #expect(nav.slot == .chat)
        #expect(nav.assistants == .swarms)
        #expect(nav.active == .swarms)
        #expect(nav.path.isEmpty)

        // Switching to a tools destination and back to chat leaves tools path clean on chat.
        nav.show(.links)
        #expect(nav.slot == .tools)
        #expect(nav.path == [.links])
        #expect(nav.active == .links)

        nav.show(.chat)
        #expect(nav.slot == .chat)
        #expect(nav.assistants == .chat)
        #expect(nav.active == .chat)
    }

    @Test func showCoversAllAppTabsAndSettingsSheet() {
        let nav = PhoneNavState(defaults: freshDefaults())

        nav.show(.save)
        #expect(nav.slot == .capture && nav.active == .save)

        nav.show(.library)
        #expect(nav.slot == .library && nav.active == .library)

        nav.show(.twitch)
        #expect(nav.slot == .live && nav.live == .twitch && nav.active == .twitch)

        nav.show(.sevenTv)
        #expect(nav.slot == .live && nav.live == .sevenTv && nav.active == .sevenTv)

        nav.show(.stage)
        #expect(nav.slot == .live && nav.live == .stage && nav.active == .stage)

        nav.show(.booru)
        #expect(nav.slot == .tools && nav.path == [.booru] && nav.active == .booru)

        nav.show(.names)
        #expect(nav.slot == .tools && nav.path == [.names] && nav.active == .names)

        nav.show(.terminal)
        #expect(nav.slot == .tools && nav.path == [.terminal] && nav.active == .terminal)

        nav.show(.tools)
        #expect(nav.slot == .tools && nav.path.isEmpty && nav.active == .tools)

        nav.show(.chat)
        nav.show(.settings)
        #expect(nav.settingsShown)
        #expect(nav.slot == .chat && nav.active == .chat)
    }

    @Test func chatAndSwarmDeepLinksLandOnTopLevelChatSlot() {
        let h = Harness(.happy)
        let nav = PhoneNavState(defaults: freshDefaults())

        // Chat Live Activity deep link: cobalt-apple://chat/<thread>
        h.app.open(URL(string: "cobalt-apple://chat/thread-42")!)
        #expect(h.app.selectedTab == .chat)
        #expect(h.app.chat.openThreadID == "thread-42")
        nav.show(h.app.selectedTab)
        #expect(nav.slot == .chat)
        #expect(nav.assistants == .chat)
        #expect(nav.active == .chat)

        // Swarm deep link sets selectedTab = .swarms
        h.app.selectedTab = .swarms
        nav.show(h.app.selectedTab)
        #expect(nav.slot == .chat)
        #expect(nav.assistants == .swarms)
        #expect(nav.active == .swarms)
    }

    @Test func settleFallsBackWhenCapabilitiesDrop() {
        let h = Harness(.happy)
        let nav = PhoneNavState(defaults: freshDefaults())
        nav.show(.chat)
        #expect(nav.slot == .chat)

        // Drop both chat & library: .chat slot disappears -> falls back to .capture.
        h.app.apply(makeCapabilities(library: false, chat: false, stage: false, shareSets: false, booru: false, names: false, editor: false))
        nav.settle(with: h.app)
        #expect(nav.slot == .capture)
        #expect(nav.active == .save)

        // Pushed tools destination dropped -> returns to tools root list.
        let linksGone = makeCapabilities(library: true, chat: true, stage: true, shareSets: false, booru: true, names: true, editor: true)
        h.app.apply(linksGone)
        nav.show(.links)
        #expect(nav.slot == .tools && nav.path == [.links])
        nav.settle(with: h.app)
        #expect(nav.slot == .tools && nav.path.isEmpty)
    }

    // MARK: - Badges

    @Test func compactAndDuoRailBadgesSplitSwarmsAndUnkernelCleanly() {
        #expect(PhoneNavState.badgeCount(for: .capture, swarmsWaiting: 3, unkernelBadge: 2) == 0)
        #expect(PhoneNavState.badgeCount(for: .library, swarmsWaiting: 3, unkernelBadge: 2) == 0)
        #expect(PhoneNavState.badgeCount(for: .chat, swarmsWaiting: 3, unkernelBadge: 2) == 3)
        #expect(PhoneNavState.badgeCount(for: .live, swarmsWaiting: 3, unkernelBadge: 2) == 0)
        #expect(PhoneNavState.badgeCount(for: .tools, swarmsWaiting: 3, unkernelBadge: 2) == 2)
    }

    // MARK: - Fold/unfold continuity & Wide iPad / macOS partitioning

    @Test func duoFoldUnfoldContinuityKeepsExactFiveSlotsWithoutDuplicates() {
        let caps = makeCapabilities()
        let visible = AppTab.allCases.filter { $0.isAvailable(with: caps) }
        let railTools = ShellTabLayout.regularRailToolsTabs(visibleTabs: visible, includeTerminal: true)
        let railSlots = ShellTabLayout.regularRailSlots(capabilities: caps, hasTools: !railTools.isEmpty)

        // Exact same 5 slots as compact PhoneTabs.
        #expect(railSlots == [.capture, .library, .chat, .live, .tools])
        // Neither chat nor swarms appears in RegularToolsHub on Duo / narrow iPad (both live in top-level Chat).
        #expect(!railTools.contains(.chat))
        #expect(!railTools.contains(.swarms))
        #expect(!railTools.contains(.save))
        #expect(!railTools.contains(.library))
        #expect(!railTools.contains(.stage))
        #expect(!railTools.contains(.twitch))
        #expect(!railTools.contains(.sevenTv))
        #expect(railTools == [.links, .booru, .names, .terminal])

        // Folding from Duo (.chat / .swarms) to Compact PhoneTabs preserves both slot and segment.
        let compactNav = PhoneNavState(defaults: freshDefaults())
        compactNav.show(.chat)
        #expect(compactNav.slot == .chat && compactNav.active == .chat)
        compactNav.show(.swarms)
        #expect(compactNav.slot == .chat && compactNav.active == .swarms)
    }

    @Test func wideIPadPromotesChatAndNeverDuplicatesInTools() {
        let caps = makeCapabilities()
        let visible = AppTab.allCases.filter { $0.isAvailable(with: caps) }

        let primary = ShellTabLayout.regularPrimaryTabs(visibleTabs: visible)
        let secondary = ShellTabLayout.regularSecondaryTabs(visibleTabs: visible, includeTerminal: true)

        #expect(primary == [.save, .library, .chat, .twitch])
        #expect(!secondary.contains(.chat))
        #expect(secondary.contains(.swarms))
        #expect(secondary.contains(.terminal))
        #expect(Set(primary).isDisjoint(with: Set(secondary)))

        // Wide iPad Tools badge counts swarms + terminal when both are in secondary.
        #expect(ShellTabLayout.wideToolsBadgeCount(secondaryTabs: secondary, swarmsWaiting: 2, unkernelBadge: 1) == 3)
        // And omits swarms/terminal counts when they are absent from secondary.
        #expect(ShellTabLayout.wideToolsBadgeCount(secondaryTabs: [.links, .settings], swarmsWaiting: 2, unkernelBadge: 1) == 0)
    }

    @Test func macSidebarPromotesChatAfterLibraryWithoutDuplicates() {
        let caps = makeCapabilities()
        let visible = AppTab.allCases.filter { $0.isAvailable(with: caps) }
        let macTabs = ShellTabLayout.macSidebarTabs(visibleTabs: visible, includeTerminal: true)

        #expect(Array(macTabs.prefix(3)) == [.save, .library, .chat])
        #expect(!macTabs.contains(.settings))
        #expect(!macTabs.contains(.tools))
        #expect(macTabs.contains(.swarms))
        #expect(macTabs.last == .terminal)
        #expect(Set(macTabs).count == macTabs.count)
    }
}
