import Foundation
import Testing
@testable import CobaltKit

@Suite struct PaneMacPlaybackTests {
    private let stream = PaneItem.stream("a")

    @Test func macPlaybackFillsWindowAndDockFollowsChannelChanges() {
        var pane = PaneMachine(prefersFullWindowPlayback: true)
        pane.open(.post("detail"))
        #expect(pane.state == .screen)
        pane.open(stream)
        #expect(pane.fillsWindowForPlayback)
        #expect(pane.state == .span)
        pane.showPlayback(docked: true)
        for item in [PaneItem.stream("b"), .dualStream(primary: "b", secondary: "c"),
                     .multiStream(channels: ["b", "c", "d"]), .twitchVOD("123")] {
            pane.open(item)
            #expect(pane.state == .screen)
            #expect(!pane.fillsWindowForPlayback)
        }
        pane.showPlayback(docked: false)
        #expect(pane.fillsWindowForPlayback)
        pane.open(.post("other"))
        #expect(pane.state == .screen)
        #expect(!pane.fillsWindowForPlayback)
    }

    @Test func watchAndDockCanResumeFromBrowseWithoutLosingThePlayingItem() {
        var pane = PaneMachine(prefersFullWindowPlayback: true)
        pane.open(stream)
        pane.close(running: true)
        #expect(pane.barItem == stream)
        pane.showPlayback(docked: true)
        #expect(pane.state == .screen)
        #expect(pane.isRunning)
        pane.close()
        pane.tapBar()
        #expect(pane.fillsWindowForPlayback)
        #expect(pane.barItem == nil)
        pane.open(.job("upload"))
        #expect(pane.barItem == stream)
        pane.setRunning(true, for: .job("upload"))
        pane.showPlayback(docked: false)
        #expect(pane.item == stream)
        #expect(pane.barItem == .job("upload"))
        #expect(pane.fillsWindowForPlayback)
        #expect(pane.isRunning)
    }

    @Test func videoOnlyIsTransientAndRestoresDockOrWatch() {
        for docked in [true, false] {
            var pane = PaneMachine(prefersFullWindowPlayback: true)
            pane.open(stream)
            pane.showPlayback(docked: docked)
            let saved = pane.saved
            pane.setVideoOnly(true, for: stream)
            #expect(pane.videoOnly)
            #expect(pane.fillsWindowForPlayback)
            #expect(pane.saved == saved)
            pane.toggleSpan()
            #expect(!pane.videoOnly)
            #expect(pane.fillsWindowForPlayback == !docked)
            #expect(pane.route == saved)
            pane.setVideoOnly(true, for: stream)
            pane.open(.stream("b"))
            #expect(!pane.videoOnly)
            pane.setVideoOnly(true, for: stream)
            #expect(!pane.videoOnly)
            pane.setVideoOnly(true, for: .stream("b"))
            pane.close(running: true)
            #expect(!pane.videoOnly)
            #expect(!pane.fillsWindowForPlayback)
        }
    }

    @Test func switchingBetweenLiveAndRecordingsNeverMountsTwoPlayers() {
        var pane = PaneMachine(prefersFullWindowPlayback: true)
        pane.open(stream)
        pane.close(running: true)
        pane.open(.twitchVOD("71"))
        #expect(pane.barItem == nil)
        #expect(pane.fillsWindowForPlayback)
        pane.open(.twitchVOD("72"))
        #expect(pane.heldItems == [.twitchVOD("72")])
        pane.open(.post("detail"))
        #expect(pane.barItem == .twitchVOD("72"))
        pane.open(stream)
        #expect(pane.heldItems == [stream])
        #expect(pane.fillsWindowForPlayback)
    }

    @Test func onlyMacChangesInitialLayoutAndMobileStillUsesItsOwnFullscreen() {
        for item in [stream, PaneItem.twitchVOD("42"), .dualStream(primary: "a", secondary: "b"),
                     .multiStream(channels: ["a", "b", "c", "d"])] {
            var mobile = PaneMachine()
            mobile.open(item)
            mobile.setVideoOnly(true, for: item)
            #expect(mobile.state == .screen)
            #expect(!mobile.videoOnly)
            mobile.close(running: true)
            mobile.tapBar()
            #expect(mobile.state == .screen)
            var mac = PaneMachine(prefersFullWindowPlayback: true)
            mac.open(item)
            mac.close()
            mac.reveal()
            #expect(mac.fillsWindowForPlayback)
            mac.showPlayback(docked: true)
            let saved = mac.saved
            mac.setVideoOnly(true, for: item)
            mac.restore(saved)
            #expect(!mac.fillsWindowForPlayback)
            #expect(mac.state == .screen)
        }
    }

    @Test func desktopWidthsLeaveRoomForThePlayerAndBrowse() {
        #expect(PanePlacement.macPlayback(in: 900) == .column(width: 400))
        #expect(PanePlacement.macPlayback(in: 1100) == .column(width: 484))
        #expect(PanePlacement.macPlayback(in: 1800) == .column(width: 540))
        #expect(PanePlacement.macPlayback(in: 300) == .column(width: 300))
        #expect(TwitchWatchLayout.macChatWidth(for: 900) == 320)
        #expect(TwitchWatchLayout.macChatWidth(for: 1315) == 395)
        #expect(TwitchWatchLayout.macChatWidth(for: 2000) == 420)
        #expect(TwitchWatchLayout.macChatWidth(for: 900, preferred: 700) == 414)
        #expect(TwitchWatchLayout.macChatWidth(for: 2000, preferred: 700) == 560)
        #expect(TwitchWatchLayout.macChatWidth(for: 1400, preferred: 240) == 320)
        #expect(TwitchWatchLayout.macChatWidth(for: 1400, preferred: 448) == 448)
    }

    @Test func existingMacSessionsMoveToWatchOnlyOnUpgrade() {
        var mac = PaneMachine(prefersFullWindowPlayback: true)
        for item in [stream, .twitchVOD("42"), .multiStream(channels: ["a", "b", "c"])] {
            let old = PaneRoute(item: item, state: .screen)
            mac.restore(old, legacyMacLayout: true)
            #expect(mac.fillsWindowForPlayback)
            mac.showPlayback(docked: true)
            mac.restore(mac.saved)
            #expect(mac.route == old)
            mac.restore(PaneRoute(item: item, state: .bar), legacyMacLayout: true)
            #expect(mac.barItem == item)
            #expect(!mac.fillsWindowForPlayback)
            var phone = PaneMachine()
            phone.restore(old, legacyMacLayout: true)
            #expect(phone.route == old)
        }
        let library = PaneRoute(item: .post("1"), state: .screen, shelf: 1)
        mac.restore(library, legacyMacLayout: true)
        #expect(mac.route == library)
    }

    @Test func floatingPlayerFitsMovedDisplaysAndKeepsItsAspectRatio() {
        let desktop = CGRect(x: -1440, y: -160, width: 1440, height: 900)
        let aspect = CGSize(width: 16, height: 9)
        let original = CGRect(x: -930, y: 24, width: 480, height: 270)
        #expect(TwitchWatchLayout.macFloatingFrame(original, in: desktop, aspect: aspect, minimumWidth: 272) == original)
        let moved = CGRect(x: 1280, y: -450, width: 192, height: 108)
        let restored = TwitchWatchLayout.macFloatingFrame(moved, in: desktop, aspect: aspect, minimumWidth: 272)
        #expect(restored == CGRect(x: -272, y: -160, width: 272, height: 153))
        let wide = TwitchWatchLayout.macFloatingFrame(
            original, in: desktop, aspect: CGSize(width: 32, height: 9), minimumWidth: 576)
        #expect(wide.maxX == original.maxX && wide.minY == original.minY)
        #expect(wide.size == CGSize(width: 576, height: 162))
        let short = CGRect(x: 80, y: 42, width: 1000, height: 360)
        let large = CGRect(x: 0, y: 900, width: 1920, height: 1080)
        let resized = TwitchWatchLayout.macFloatingFrame(large, in: short, aspect: aspect, minimumWidth: 272)
        #expect(short.contains(resized))
        #expect(resized.size == CGSize(width: 640, height: 360))
    }

    @Test func sidebarGroupsRespectAvailabilityAndHaveNoDuplicateDestinations() {
        let all: [AppTab] = [.save, .chat, .twitch, .library, .links, .stage, .sevenTv, .booru,
                             .swarms, .names, .queue, .terminal, .tools, .settings]
        let available = ShellTabLayout.macSidebarTabs(visibleTabs: all, includeTerminal: false)
        let rows = ShellTabLayout.MacSection.allCases.flatMap { $0.tabs(available: available) }
        #expect(Set(rows) == Set(available))
        #expect(Set(rows).count == rows.count)
        #expect(ShellTabLayout.MacSection.live.tabs(available: [.sevenTv, .twitch]) == [.twitch, .sevenTv])
        #expect(ShellTabLayout.MacSection.activity.tabs(available: [.queue]) == [.queue])
    }
}
