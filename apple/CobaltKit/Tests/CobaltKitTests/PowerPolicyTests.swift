import CoreGraphics
import Foundation
import ImageIO
import Synchronization
import Testing
@testable import CobaltKit

@Suite("power policy", .serialized)
struct PowerPolicyTests {
    // MARK: - Complete resolution matrix (5 preferences × 4 thermal states × 2 LPM × 2 memoryPressure = 80 cells)

    @Test func resolveCoversEntirePreferenceThermalLpmMemoryMatrix() {
        let thermals: [ProcessInfo.ThermalState] = [.nominal, .fair, .serious, .critical]
        var checked = 0

        for pref in PowerPreference.allCases {
            for thermal in thermals {
                for lpm in [false, true] {
                    for mem in [false, true] {
                        let policy = PowerPolicy.resolve(
                            preference: pref,
                            thermal: thermal,
                            isLowPowerMode: lpm,
                            memoryPressure: mem
                        )
                        let expected: PowerTier
                        let expectedReason: PowerReason
                        switch pref {
                        case .fullPower:
                            expected = .standard
                            expectedReason = .normal
                        case .auto:
                            if lpm {
                                expected = .extreme
                                expectedReason = .lowPowerMode
                            } else if thermal == .critical {
                                expected = .extreme
                                expectedReason = .thermalCritical
                            } else if thermal == .serious {
                                expected = .lowPower
                                expectedReason = .thermalSerious
                            } else if mem {
                                expected = .lowPower
                                expectedReason = .memoryPressure
                            } else if thermal == .fair {
                                expected = .balanced
                                expectedReason = .thermalFair
                            } else {
                                expected = .standard
                                expectedReason = .normal
                            }
                        case .standard:
                            if thermal == .critical {
                                expected = .extreme
                                expectedReason = .thermalCritical
                            } else if mem {
                                expected = .lowPower
                                expectedReason = .memoryPressure
                            } else if thermal == .serious {
                                expected = .balanced
                                expectedReason = .thermalSerious
                            } else {
                                expected = .standard
                                expectedReason = .normal
                            }
                        case .lowPower:
                            if lpm {
                                expected = .extreme
                                expectedReason = .lowPowerMode
                            } else if thermal == .critical {
                                expected = .extreme
                                expectedReason = .thermalCritical
                            } else {
                                expected = .lowPower
                                expectedReason = .userPreference
                            }
                        case .extreme:
                            expected = .extreme
                            expectedReason = .userPreference
                        }

                        #expect(
                            policy.tier == expected,
                            "Expected \(expected) for pref=\(pref), thermal=\(thermal.rawValue), lpm=\(lpm), mem=\(mem); got \(policy.tier)"
                        )
                        #expect(
                            policy.reason == expectedReason,
                            "Expected reason \(expectedReason) for pref=\(pref), thermal=\(thermal.rawValue), lpm=\(lpm), mem=\(mem); got \(policy.reason)"
                        )
                        #expect(policy.preference == pref)
                        #expect(policy == PowerPolicy.forTier(expected, preference: pref, reason: expectedReason))
                        checked += 1
                    }
                }
            }
        }
        #expect(checked == 80)
    }

    @Test func fullPowerOverrideIgnoresBatteryThermalAndMemoryPressure() {
        #expect(PowerPreference.fullPower.isOverride)
        #expect(!PowerPreference.auto.isOverride)
        #expect(!PowerPreference.standard.isOverride)
        #expect(!PowerPreference.lowPower.isOverride)
        #expect(!PowerPreference.extreme.isOverride)

        let policy = PowerPolicy.resolve(
            preference: .fullPower,
            thermal: .critical,
            isLowPowerMode: true,
            memoryPressure: true
        )
        #expect(policy.tier == .standard)
        #expect(policy.preference == .fullPower)
        #expect(policy.reason == .normal)
        #expect(policy.allowAnimatedEmotes)
        #expect(policy.allowHLSOverlapPrefetch)
        #expect(!policy.isConserving)
    }

    @Test func powerReasonShortLabelsMatchContract() {
        #expect(PowerReason.normal.shortLabel == "normal")
        #expect(PowerReason.userPreference.shortLabel == "power mode")
        #expect(PowerReason.lowPowerMode.shortLabel == "iOS low power")
        #expect(PowerReason.thermalFair.shortLabel == "warm")
        #expect(PowerReason.thermalSerious.shortLabel == "warm")
        #expect(PowerReason.thermalCritical.shortLabel == "hot")
        #expect(PowerReason.memoryPressure.shortLabel == "low memory")
    }

    @Test func iOSLowPowerModeMapsDirectlyToExtremeUnderAuto() {
        let policy = PowerPolicy.resolve(
            preference: .auto,
            thermal: .nominal,
            isLowPowerMode: true,
            memoryPressure: false
        )
        #expect(policy.tier == .extreme)
        #expect(policy.isExtreme)
        #expect(policy.isConserving)
        #expect(policy.useBurstHLSFetching)
        #expect(policy.singleVideoDecoderOnly)
        #expect(policy.clipBufferSeconds == 0)
        #expect(!policy.allowPaintShaders)
    }

    // MARK: - Budget monotonicity & tier values

    @Test func budgetsAreMonotonicAcrossTiers() {
        let tiers = PowerTier.allCases.map { PowerPolicy.forTier($0) }
        #expect(tiers.map(\.tier) == [.standard, .balanced, .lowPower, .extreme])

        // Telemetry names and labels
        #expect(PowerTier.standard.telemetryName == "standard")
        #expect(PowerTier.balanced.telemetryName == "balanced")
        #expect(PowerTier.lowPower.telemetryName == "low_power")
        #expect(PowerTier.extreme.telemetryName == "extreme")
        #expect(PowerTier.standard.label == "Standard")
        #expect(PowerTier.balanced.label == "Balanced")
        #expect(PowerTier.lowPower.label == "Low Power")
        #expect(PowerTier.extreme.label == "Extreme Low Power")
        #expect(PowerPreference.auto.label == "Auto (Follow iOS)")
        #expect(PowerPreference.standard.label == "Standard")
        #expect(PowerPreference.fullPower.label == "Full Power (Ignore Battery)")
        #expect(PowerPreference.lowPower.label == "Low Power")
        #expect(PowerPreference.extreme.label == "Extreme Low Power")

        // Verify strict/weak monotonicity across every numeric and boolean budget as tier increases
        for i in 0..<(tiers.count - 1) {
            let a = tiers[i]
            let b = tiers[i + 1]
            #expect(a.tier < b.tier)

            // Video / HLS / Radio budgets (intervals grow, capabilities shrink)
            #expect(a.hlsPlaylistPollMs <= b.hlsPlaylistPollMs)
            #expect(a.hlsStatsIntervalMs <= b.hlsStatsIntervalMs)
            #expect(a.hlsDelayQuantumSeconds <= b.hlsDelayQuantumSeconds)
            #expect(a.clipBufferSeconds >= b.clipBufferSeconds)
            if !a.allowHLSOverlapPrefetch { #expect(!b.allowHLSOverlapPrefetch) }
            if a.preferStandardHLSSegments { #expect(b.preferStandardHLSSegments) }
            if a.useBurstHLSFetching { #expect(b.useBurstHLSFetching) }
            if !a.allowLiveEdgeCatchUp { #expect(!b.allowLiveEdgeCatchUp) }
            if a.singleVideoDecoderOnly { #expect(b.singleVideoDecoderOnly) }

            // Chat / Emotes / Shaders / UI budgets
            #expect(a.chatPublishGapMs <= b.chatPublishGapMs)
            #expect(a.chatLineLimit >= b.chatLineLimit)
            #expect(a.combinedChatLineLimit >= b.combinedChatLineLimit)
            #expect(a.youtubeChatPollMultiplier <= b.youtubeChatPollMultiplier)
            #expect(a.cosmeticCoalesceMs <= b.cosmeticCoalesceMs)
            #expect(a.emoteMotionScale >= b.emoteMotionScale)
            #expect(a.emoteMaxFPS >= b.emoteMaxFPS)
            if !a.allowChatCosmeticGQL { #expect(!b.allowChatCosmeticGQL) }
            if !a.allowSevenTvEventSocket { #expect(!b.allowSevenTvEventSocket) }
            if !a.allowBackgroundEmoteSync { #expect(!b.allowBackgroundEmoteSync) }
            if !a.allowAnimatedEmotes { #expect(!b.allowAnimatedEmotes) }
            if !a.allowAnimatedPaints { #expect(!b.allowAnimatedPaints) }
            if !a.allowPaintShaders { #expect(!b.allowPaintShaders) }
            if !a.allowPaintShadows { #expect(!b.allowPaintShadows) }
            if !a.allowLiveMediaGlass { #expect(!b.allowLiveMediaGlass) }

            // Telemetry / System budgets
            if !a.allowSessionReplay { #expect(!b.allowSessionReplay) }
            if !a.allowVerboseUITelemetry { #expect(!b.allowVerboseUITelemetry) }
            if a.deferBackgroundTelemetryUpload { #expect(b.deferBackgroundTelemetryUpload) }
            if !a.allowDecorativeMotion { #expect(!b.allowDecorativeMotion) }
            if a.isConserving { #expect(b.isConserving) }
            if a.isExtreme { #expect(b.isExtreme) }
        }

        // Exact tier table verification
        let std = tiers[0], bal = tiers[1], low = tiers[2], ext = tiers[3]
        #expect(std.allowHLSOverlapPrefetch && bal.allowHLSOverlapPrefetch && !low.allowHLSOverlapPrefetch && !ext.allowHLSOverlapPrefetch)
        #expect(std.hlsPlaylistPollMs == 650 && bal.hlsPlaylistPollMs == 950 && low.hlsPlaylistPollMs == 1500 && ext.hlsPlaylistPollMs == 2500)
        #expect(std.hlsStatsIntervalMs == 1000 && bal.hlsStatsIntervalMs == 1500 && low.hlsStatsIntervalMs == 2000 && ext.hlsStatsIntervalMs == 3000)
        #expect(std.hlsDelayQuantumSeconds == 0.5 && bal.hlsDelayQuantumSeconds == 0.5 && low.hlsDelayQuantumSeconds == 1.0 && ext.hlsDelayQuantumSeconds == 1.0)
        #expect(std.clipBufferSeconds == 60 && bal.clipBufferSeconds == 30 && low.clipBufferSeconds == 20 && ext.clipBufferSeconds == 0)
        #expect(std.chatPublishGapMs == 150 && bal.chatPublishGapMs == 250 && low.chatPublishGapMs == 400 && ext.chatPublishGapMs == 800)
        #expect(std.chatLineLimit == 300 && bal.chatLineLimit == 180 && low.chatLineLimit == 120 && ext.chatLineLimit == 80)
        #expect(std.combinedChatLineLimit == 400 && bal.combinedChatLineLimit == 240 && low.combinedChatLineLimit == 160 && ext.combinedChatLineLimit == 100)
        #expect(std.youtubeChatPollMultiplier == 1.0 && bal.youtubeChatPollMultiplier == 1.5 && low.youtubeChatPollMultiplier == 2.0 && ext.youtubeChatPollMultiplier == 4.0)
        #expect(std.cosmeticCoalesceMs == 80 && bal.cosmeticCoalesceMs == 500 && low.cosmeticCoalesceMs == 1000 && ext.cosmeticCoalesceMs == 1000)
        #expect(std.emoteMotionScale == 1.0 && bal.emoteMotionScale == 0.5 && low.emoteMotionScale == 0.0 && ext.emoteMotionScale == 0.0)
        #expect(std.emoteMaxFPS == 20 && bal.emoteMaxFPS == 12 && low.emoteMaxFPS == 0 && ext.emoteMaxFPS == 0)
        #expect(std.frameMonitorMode == .full && bal.frameMonitorMode == .capped60 && low.frameMonitorMode == .disabled && ext.frameMonitorMode == .disabled)
        #expect(std.hangSamplerMode == .active && bal.hangSamplerMode == .relaxed && low.hangSamplerMode == .paused && ext.hangSamplerMode == .paused)
        #expect(std.allowPaintShaders && bal.allowPaintShaders && low.allowPaintShaders && !ext.allowPaintShaders)
        #expect(std.allowAnimatedPaints && !bal.allowAnimatedPaints && !low.allowAnimatedPaints && !ext.allowAnimatedPaints)
        #expect(!std.isConserving && !bal.isConserving && low.isConserving && ext.isConserving)
        #expect(!std.isExtreme && !bal.isExtreme && !low.isExtreme && ext.isExtreme)
    }

    // MARK: - AppLifecycle propagation & off-main currentPowerPolicy() mirror

    @MainActor
    @Test func appLifecyclePropagatesPowerPreferenceAndMirrorsCurrentPowerPolicy() async {
        final class Watcher: LifecycleAware {
            var events: [(LifecycleEvent, PowerTier)] = []
            func lifecycle(_ event: LifecycleEvent, snapshot: LifecycleSnapshot) {
                events.append((event, snapshot.power.tier))
            }
        }

        // Isolated AppLifecycle instance verifies rule delivery and repeat suppression.
        let isolated = AppLifecycle()
        let watcher = Watcher()
        isolated.register(watcher, order: .telemetry)
        isolated.feed(.powerPreferenceChanged(.lowPower))
        isolated.feed(.powerPreferenceChanged(.lowPower)) // repeat suppressed
        isolated.feed(.lowPowerModeChanged(true))
        #expect(watcher.events.count == 2)
        #expect(watcher.events[0].1 == .lowPower)
        #expect(watcher.events[1].1 == .extreme)
        #expect(isolated.snapshot.shouldConservePower)
        #expect(isolated.snapshot.power.isExtreme)

        // Shared AppLifecycle updates the nonisolated `currentPowerPolicy()` mirror readable off main.
        let prevPref = AppLifecycle.shared.snapshot.powerPreference
        defer { AppLifecycle.shared.feed(.powerPreferenceChanged(prevPref)) }

        AppLifecycle.shared.feed(.powerPreferenceChanged(.extreme))
        let offMainExtreme = await Task.detached { AppLifecycle.currentPowerPolicy() }.value
        #expect(offMainExtreme.tier == .extreme)
        #expect(offMainExtreme.preference == .extreme)

        AppLifecycle.shared.feed(.powerPreferenceChanged(.lowPower))
        let offMainLow = await Task.detached { AppLifecycle.currentPowerPolicy() }.value
        #expect(offMainLow.preference == .lowPower)
        #expect(offMainLow.isConserving)
    }

    // MARK: - EnergySampler powerTier slice splitting & telemetry fields

    @Test func energySamplerSplitsSliceOnPowerTierChangeAndTagsEvents() throws {
        let sec: UInt64 = 1_000_000_000
        let snap0 = MachEnergySnapshot(userNs: 0, interruptWakeups: 0, physFootprintBytes: 100 * 1_048_576)
        let snap1 = MachEnergySnapshot(userNs: 2 * sec, interruptWakeups: 40, physFootprintBytes: 120 * 1_048_576)
        let snap2 = MachEnergySnapshot(userNs: 3 * sec, interruptWakeups: 55, physFootprintBytes: 115 * 1_048_576)

        var tracker = EnergyTracker()
        let initial = EnergyWorkload(
            streams: 1,
            playerMode: .native,
            thermal: .nominal,
            lpm: false,
            powerTier: "standard",
            powerPref: "auto"
        )
        tracker.start(at: 0, counters: snap0, workload: initial)

        // Switching powerTier from standard -> low_power closes the standard slice.
        var low = initial
        low.powerTier = "low_power"
        low.powerPref = "lowPower"
        let splitEvents = tracker.update(low, at: 20 * sec, counters: snap1)
        #expect(splitEvents.count == 1)
        let slice = try #require(splitEvents.first)
        #expect(slice.name == "energy_slice")
        #expect(slice.values["reason"] == .string("transition"))
        #expect(slice.values["power_tier"] == .string("standard"))
        #expect(slice.values["power_pref"] == .string("auto"))

        // Subsequent thermal transition carries the new power_tier and power_pref tags.
        var extreme = low
        extreme.lpm = true
        extreme.powerTier = "extreme"
        let lpmEvents = tracker.update(extreme, at: 35 * sec, counters: snap2)
        let thermalEvent = try #require(lpmEvents.first { $0.name == "thermal_state" })
        #expect(thermalEvent.values["kind"] == .string("lpm"))
        #expect(thermalEvent.values["power_tier"] == .string("extreme"))
        #expect(thermalEvent.values["power_pref"] == .string("lowPower"))
        let lowSlice = try #require(lpmEvents.first { $0.name == "energy_slice" })
        #expect(lowSlice.values["power_tier"] == .string("low_power"))
        #expect(lowSlice.values["power_pref"] == .string("lowPower"))
    }

    // MARK: - Memory pressure auto-clear & SharedEmoteAnimationHub recent-frame cache

    @Test func lifecycleMemoryPressureClearedRestoresStandardTier() {
        let initial = LifecycleSnapshot(phase: .active, memoryPressure: false, thermal: .nominal, isLowPowerMode: false, powerPreference: .auto)
        #expect(initial.power.tier == .standard)

        let warned = LifecycleRules.apply(.memoryWarning, to: initial)
        #expect(warned.deliver)
        #expect(warned.purge == .memoryWarning)
        #expect(warned.snapshot.memoryPressure)
        #expect(warned.snapshot.power.tier == .lowPower)
        #expect(warned.snapshot.power.reason == .memoryPressure)

        let cleared = LifecycleRules.apply(.memoryPressureCleared, to: warned.snapshot)
        #expect(cleared.deliver)
        #expect(cleared.purge == nil)
        #expect(!cleared.snapshot.memoryPressure)
        #expect(cleared.snapshot.power.tier == .standard)
        #expect(cleared.snapshot.power.reason == .normal)

        // Repeat clear is suppressed when memoryPressure is already false.
        let repeatClear = LifecycleRules.apply(.memoryPressureCleared, to: cleared.snapshot)
        #expect(!repeatClear.deliver)
    }

    @MainActor
    @Test func sharedEmoteAnimationHubCachesRecentFramesAcrossReleaseAndClearsOnPurge() async throws {
        let prevPref = AppLifecycle.shared.snapshot.powerPreference
        AppLifecycle.shared.feed(.powerPreferenceChanged(.fullPower))
        defer { AppLifecycle.shared.feed(.powerPreferenceChanged(prevPref)) }

        // Build a minimal 2-frame animated GIF off-main.
        let gifData: Data = try await Task.detached {
            let out = NSMutableData()
            let dest = try #require(CGImageDestinationCreateWithData(out, "com.compuserve.gif" as CFString, 2, nil))
            let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
            let ctx = try #require(CGContext(
                data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            ctx.setFillColor(CGColor(red: 0.2, green: 0.6, blue: 0.9, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
            let img1 = try #require(ctx.makeImage())
            ctx.setFillColor(CGColor(red: 0.9, green: 0.3, blue: 0.2, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
            let img2 = try #require(ctx.makeImage())
            let props: [CFString: Any] = [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 0.05]]
            CGImageDestinationAddImage(dest, img1, props as CFDictionary)
            CGImageDestinationAddImage(dest, img2, props as CFDictionary)
            #expect(CGImageDestinationFinalize(dest))
            return out as Data
        }.value

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hub-cache-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = EmoteCache(directory: dir, fetch: { _ in gifData })
        let budget = MotionBudget(limit: 4, watchPower: false)
        let hub = SharedEmoteAnimationHub(budget: budget, emotes: cache)
        let url = URL(string: "https://cdn.7tv.app/emote/hub-cache-\(UUID().uuidString)/2x.gif")!
        let quantized = EmoteAnimationKey.quantizedPixel(84)
        defer { MediaPipeline.memory.remove(forKey: MediaPipeline.key("e", url, maxPixel: quantized)) }

        #expect(hub.cachedFrame(url: url, maxPixel: 84) == nil)

        let lease = EmoteAnimationLease(hub: hub)
        lease.update(url: url, maxPixel: 84, want: true)

        // Wait up to 2 s for the off-main scheduler to emit frame 0.
        for _ in 0..<80 {
            if hub.cachedFrame(url: url, maxPixel: 84) != nil { break }
            try? await Task.sleep(for: .milliseconds(25))
        }

        let liveFrame = try #require(hub.cachedFrame(url: url, maxPixel: 84))
        #expect(MediaPipeline.cachedEmoteStill(url, maxPixel: quantized) != nil)

        // Releasing the lease removes the active entry, but recentFrames still serves the last frame immediately.
        lease.release()
        #expect(hub.activeEntryCount == 0)
        let cachedAfterRelease = try #require(hub.cachedFrame(url: url, maxPixel: 84))
        #expect(cachedAfterRelease.image === liveFrame.image)

        // Memory warning purges recentFrames.
        hub.purge(.memoryWarning)
        #expect(hub.cachedFrame(url: url, maxPixel: 84) == nil)
    }

    @Test func chatOnlyModeKeepsAnimatedEmotesAliveDuringSeriousThermalWithoutIgnoringCriticalOrLPM() {
        // Under `.auto` with video running, `.serious` thermal drops to `.lowPower` (animated emotes off).
        let videoSerious = PowerPolicy.resolve(
            preference: .auto,
            thermal: .serious,
            isLowPowerMode: false,
            memoryPressure: false,
            chatOnlyActive: false
        )
        #expect(videoSerious.tier == .lowPower)
        #expect(!videoSerious.allowAnimatedEmotes)

        // Under `.auto` in Chat Only mode (zero video decoding), `.serious` thermal steps down only to `.balanced`
        // so cached 7TV/Twitch emotes stay animated at 12 fps and 7TV sync stays enabled.
        let chatOnlySerious = PowerPolicy.resolve(
            preference: .auto,
            thermal: .serious,
            isLowPowerMode: false,
            memoryPressure: false,
            chatOnlyActive: true
        )
        #expect(chatOnlySerious.tier == .balanced)
        #expect(chatOnlySerious.reason == .thermalSerious)
        #expect(chatOnlySerious.allowAnimatedEmotes)
        #expect(chatOnlySerious.emoteMaxFPS == 12)
        #expect(chatOnlySerious.allowSevenTvEventSocket)
        #expect(chatOnlySerious.allowBackgroundEmoteSync)

        // Memory pressure, explicit Low Power Mode, and `.critical` thermal still throttle in Chat Only mode.
        let chatOnlyMem = PowerPolicy.resolve(
            preference: .auto, thermal: .serious, isLowPowerMode: false, memoryPressure: true, chatOnlyActive: true)
        #expect(chatOnlyMem.tier == .lowPower)
        #expect(!chatOnlyMem.allowAnimatedEmotes)

        let chatOnlyLPM = PowerPolicy.resolve(
            preference: .auto, thermal: .nominal, isLowPowerMode: true, memoryPressure: false, chatOnlyActive: true)
        #expect(chatOnlyLPM.tier == .extreme)
        #expect(!chatOnlyLPM.allowAnimatedEmotes)

        let chatOnlyCrit = PowerPolicy.resolve(
            preference: .auto, thermal: .critical, isLowPowerMode: false, memoryPressure: false, chatOnlyActive: true)
        #expect(chatOnlyCrit.tier == .extreme)
        #expect(!chatOnlyCrit.allowAnimatedEmotes)

        // LifecycleRules applies `.chatOnlyChanged` cleanly and recomputes `power`.
        let hotVideo = LifecycleSnapshot(phase: .active, memoryPressure: false, thermal: .serious, isLowPowerMode: false, powerPreference: .auto)
        #expect(!hotVideo.power.allowAnimatedEmotes)
        let enteredChatOnly = LifecycleRules.apply(.chatOnlyChanged(true), to: hotVideo)
        #expect(enteredChatOnly.deliver)
        #expect(enteredChatOnly.snapshot.isChatOnly)
        #expect(enteredChatOnly.snapshot.power.allowAnimatedEmotes)
        let exitedChatOnly = LifecycleRules.apply(.chatOnlyChanged(false), to: enteredChatOnly.snapshot)
        #expect(exitedChatOnly.deliver)
        #expect(!exitedChatOnly.snapshot.isChatOnly)
        #expect(!exitedChatOnly.snapshot.power.allowAnimatedEmotes)
    }
}
