#if os(iOS)
import CobaltKit
import SwiftUI

enum RoomLightSource: Equatable, Sendable {
    case studio, live(String), vod(String), test(AmbientPalette), steady
}

extension EnvironmentValues {
    @Entry var roomLightSource: RoomLightSource = .studio
}

/// Keep frame observations in the room subtree so a color change never rebuilds the player.
/// Only the stream players need their own sampling while this room is on screen.
struct RoomLighting<Content: View>: View {
    @AppStorage(TVExperiment.lighting) private var enabled = true
    @Environment(\.roomLightSource) private var source
    @Environment(\.ambientVideoSampler) private var studio
    @Environment(\.lifecycle) private var lifecycle
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityDimFlashingLights) private var dimFlashes
    @State private var vod = AmbientVideoSampler()
    @State private var liveColors: AmbientPalette?
    let content: (AmbientPalette?) -> Content

    private var activeSource: RoomLightSource {
        guard enabled, lifecycle.isForeground, !lifecycle.shouldConservePower,
              !reduceMotion, !dimFlashes else { return .steady }
        return source
    }

    private var colors: AmbientPalette? {
        switch activeSource {
        case .studio: studio?.frameColors
        case .vod: vod.frameColors
        case .live: liveColors
        case .test(let colors): colors
        case .steady: nil
        }
    }

    var body: some View {
        let current = activeSource
        content(colors)
            .onChange(of: current, initial: true) { _, source in
                vod.tearDown()
                if case .vod = source {
                    vod.attach(player: TwitchVODPlayerHost.shared.player)
                    vod.setActive(true)
                }
            }
            .onDisappear { vod.tearDown() }
            .task(id: current) {
                liveColors = nil
                guard case .live(let login) = current else { return }
                let host = TwitchPlayerHost.shared
                var sampledPause = false
                while !Task.isCancelled {
                    let paused = host.userPaused
                    if !paused || !sampledPause {
                        if let frame = host.displayedFrame(for: login) {
                            let sample = await AmbientVideoSampler.colors(of: frame)
                            guard !Task.isCancelled, host.channel == login, host.activeMode == .lowLatency else { return }
                            liveColors = sample
                        } else {
                            liveColors = nil
                        }
                        sampledPause = paused && liveColors != nil
                    }
                    try? await Task.sleep(for: .milliseconds(paused ? 1_200 : 350))
                }
            }
    }
}
#endif
