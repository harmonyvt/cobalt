#if os(iOS)
import CobaltKit
import SwiftUI

struct ExperimentLab: View {
    @AppStorage(TVExperiment.enabled) private var enabled = false
    @AppStorage(TVExperiment.cabinet) private var cabinet = TabletopProjection.Cabinet.modern
    @AppStorage(TVExperiment.tracking) private var tracking = true
    @AppStorage(TVExperiment.diorama) private var diorama = true
    @AppStorage(TVExperiment.lighting) private var lighting = true
    @State private var preview = false

    var body: some View {
        Section {
            Toggle(isOn: $enabled) {
                Label("tabletop TV", systemImage: "tv")
            }
            .accessibilityIdentifier("lab.tv.enabled")
            if enabled {
                Toggle(isOn: $diorama) {
                    Label("living room diorama", systemImage: "sofa")
                }
                .accessibilityIdentifier("lab.tv.diorama")
                if diorama {
                    Toggle(isOn: $lighting) {
                        Label("light the room from the TV", systemImage: "lightbulb")
                    }
                    .accessibilityIdentifier("lab.tv.lighting")
                }
                Picker(selection: $cabinet) {
                    Text("classic · 4:3").tag(TabletopProjection.Cabinet.classic)
                    Text("modern · 16:9").tag(TabletopProjection.Cabinet.modern)
                } label: {
                    Label("TV style", systemImage: "rectangle.on.rectangle")
                }
                Toggle(isOn: $tracking) {
                    Label("face tracking", systemImage: "face.dashed")
                }
                .accessibilityIdentifier("lab.tv.tracking")
                Button { preview = true } label: {
                    Label("try the TV", systemImage: "play.rectangle")
                }
                .accessibilityIdentifier("lab.tv.preview")
                .fullScreenCover(isPresented: $preview) { TVTestSignal() }
            }
        } header: {
            SettingsRows.header("watch")
        } footer: {
            SettingsRows.footer("""
                play a library video or a single stream, then fold iPhone Duo like a laptop with the camera on top. open flat to return to the player.

                pinch in to see the room from above. spread two fingers to move from the couch toward the TV. drag to turn the view.

                room lighting follows the colors and brightness of the video. it stays steady when frames aren’t available.

                face tracking uses the front camera while the TV is open. camera images and eye positions stay on this device and aren’t saved.
                """)
        }
    }
}

/// A local test card for trying the cabinets and tracking without opening media.
/// On a flat screen, the slider simulates the angle of the second panel.
private struct TVTestSignal: View {
    @Environment(\.dismiss) private var dismiss
    @State private var simulation = 90.0
    @State private var degrees = 90.0
    @State private var signal = Signal.bars

    private enum Signal: String, CaseIterable {
        case bars, sunset, ocean, black

        // The card and the light share the same three strips, in display order.
        var strips: [AmbientRGB] {
            let values: [Int] = switch self {
            case .bars: [0xff3344, 0x25ee99, 0x2255ff]
            case .sunset: [0x92134f, 0xff6a28, 0xffc35c]
            case .ocean: [0x7cecff, 0x238bff, 0x150e76]
            case .black: [0, 0, 0]
            }
            return values.map {
                AmbientRGB(r: Double($0 >> 16) / 255, g: Double(($0 >> 8) & 255) / 255, b: Double($0 & 255) / 255)
            }
        }

        var palette: AmbientPalette {
            let row = strips
            return AmbientPalette(points: row + row + row)
        }
    }

    var body: some View {
        GeometryReader { geo in
            let division = DuoReservedRegions.readCompat(from: geo).activeDivision
            let crease = TabletopProjection.crease(in: geo.size, division: division)
            TVStage(
                crease: crease ?? geo.size.height * 0.53, degrees: crease == nil ? simulation : degrees,
                screen: testCard, remote: angleControl(simulated: crease == nil), exit: { dismiss() }
            )
            .environment(\.roomLightSource, .test(signal.palette))
        }
        .preferredColorScheme(.dark)
        .modifier(PreviewFold(degrees: $degrees))
    }

    private var testCard: some View {
        HStack(spacing: 0) {
            ForEach(Array(signal.strips.enumerated()), id: \.offset) { _, rgb in
                Color(red: rgb.r, green: rgb.g, blue: rgb.b)
            }
        }
        .overlay {
            if signal != .black {
                Text("capystore")
                    .font(CobaltType.body)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .foregroundStyle(.white)
                    .background(.black)
            }
        }
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private func angleControl(simulated: Bool) -> some View {
        Picker("test picture", selection: $signal) {
            ForEach(Signal.allCases, id: \.self) { signal in
                Text(signal.rawValue).tag(signal)
            }
        }
        .pickerStyle(.segmented)
        .accessibilityIdentifier("lab.tv.signal")
        .frame(maxWidth: 340)
        if simulated {
            HStack {
                Text("fold").font(CobaltType.caption)
                Slider(value: $simulation, in: 72...180).accessibilityLabel("simulated fold")
                Text("\(Int(simulation))°").font(CobaltType.caption).monospacedDigit()
            }
            .padding(.horizontal, 16)
            .mediaGlassCapsule(interactive: false)
        }
    }

    private struct PreviewFold: ViewModifier {
        @Binding var degrees: Double
        func body(content: Content) -> some View {
            if #available(iOS 27.1, *) {
                content.onHingeChange { _, context in degrees = context.hinge?.angle.degrees ?? 90 }
            } else {
                content
            }
        }
    }
}
#endif
