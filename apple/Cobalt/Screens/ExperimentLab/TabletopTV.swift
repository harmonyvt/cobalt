#if os(iOS)
import CobaltKit
import SwiftUI

enum TVExperiment {
    static let enabled = "experiments.tabletopTV"
    static let cabinet = "experiments.tabletopTV.cabinet"
    static let tracking = "experiments.tabletopTV.tracking"
    static let diorama = "experiments.tabletopTV.diorama"
    static let lighting = "experiments.tabletopTV.lighting"
}

extension View {
    /// The hardware division decides placement. The live angle only affects
    /// projection, never the layout of the player or the rest of the app.
    func tabletopTV<Screen: View, Remote: View>(
        eligible: Bool,
        @ViewBuilder screen: @escaping () -> Screen,
        @ViewBuilder remote: @escaping () -> Remote
    ) -> some View {
        modifier(TVPresentation(eligible: eligible, screen: screen, remote: remote))
    }
}

private struct TVPresentation<Screen: View, Remote: View>: ViewModifier {
    let eligible: Bool
    let screen: () -> Screen
    let remote: () -> Remote
    @AppStorage(TVExperiment.enabled) private var enabled = false
    @State private var dismissed = false
    @State private var degrees = 90.0

    func body(content: Content) -> some View {
        if #available(iOS 27.1, *), enabled {
            GeometryReader { geometry in
                let division = DuoReservedRegions.readCompat(from: geometry).activeDivision
                let crease = TabletopProjection.crease(in: geometry.size, division: division)
                Group {
                    if eligible, !dismissed, let crease {
                        TVStage(crease: crease, degrees: degrees, screen: screen(), remote: remote()) {
                            dismissed = true
                        }
                    } else {
                        content
                    }
                }
                .onChange(of: crease == nil) { _, flat in
                    if flat { dismissed = false }
                }
            }
            .onHingeChange(isEnabled: eligible) { _, context in
                degrees = context.hinge?.angle.degrees ?? 90
            }
        } else {
            content
        }
    }
}

struct TVStage<Screen: View, Remote: View>: View {
    let crease: Double
    let degrees: Double
    let screen: Screen
    let remote: Remote
    let exit: () -> Void

    @AppStorage(TVExperiment.cabinet) private var cabinet = TabletopProjection.Cabinet.modern
    @AppStorage(TVExperiment.tracking) private var tracking = true
    @AppStorage(TVExperiment.diorama) private var diorama = true
    @Environment(\.lifecycle) private var lifecycle
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var tracker = TVFaceTracker()
    @State private var turn = 0.0
    @State private var zoom = DioramaProjection.seat
    @GestureState private var pinch = 1.0
    @GestureState private var drag = 0.0

    private var wantsCamera: Bool { tracking && lifecycle.phase == .active }
    private var renderer: RoomRenderer? { diorama ? RoomRenderer.shared : nil }

    var body: some View {
        GeometryReader { geo in
            let scale = 2.4 / max(1, Double(geo.size.width))
            let projection = TabletopProjection(size: geo.size, crease: crease, degrees: degrees, cabinet: cabinet,
                                                turn: turn + drag, displacement: tracker.displacement,
                                                referenceDistance: tracker.referenceDistance)
            ZStack(alignment: .bottom) {
                Group {
                    if let renderer {
                        MetalDiorama(renderer: renderer, size: geo.size, device: projection,
                                     eyeTravel: tracker.displacement.z,
                                     cabinet: cabinet, screen: screen, zoom: DioramaProjection.zoom(zoom * pinch),
                                     turn: turn + (pinch == 1 ? drag : 0))
                            .contentShape(Rectangle())
                            .simultaneousGesture(
                                MagnifyGesture()
                                    .updating($pinch) { value, factor, _ in factor = Double(value.magnification) }
                                    .onEnded { value in zoom = DioramaProjection.zoom(zoom * Double(value.magnification)) }
                            )
                            .accessibilityAction(named: "zoom in") { move(to: zoom * 1.25) }
                            .accessibilityAction(named: "zoom out") { move(to: zoom / 1.25) }
                    } else {
                        TVSet(projection: projection, cabinet: cabinet, screen: screen)
                    }
                }
                .contentShape(Rectangle())
                .simultaneousGesture(
                    DragGesture(minimumDistance: 6)
                        .updating($drag) { value, offset, _ in offset = Double(value.translation.width) * scale }
                        .onEnded { value in
                            guard pinch == 1 else { return }
                            turn = min(1.05, max(-1.05, turn + Double(value.translation.width) * scale))
                        }
                )
                .accessibilityAction(named: "turn left") { turn = max(-1.05, turn - 0.25) }
                .accessibilityAction(named: "turn right") { turn = min(1.05, turn + 0.25) }
                controls
                    .frame(maxWidth: max(0, min(geo.size.width - 24, 520)))
                    .padding(.bottom, 10)
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .background(Color.black.ignoresSafeArea())
        .environment(\.colorScheme, .dark)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("lab.tv.stage")
        .task(id: wantsCamera) {
            if wantsCamera { await tracker.start() } else { tracker.stop() }
        }
        .onDisappear { tracker.stop() }
    }

    private func move(to value: Double) {
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.55)) {
            zoom = DioramaProjection.zoom(value)
            turn = 0
        }
    }

    private var controls: some View {
        VStack(spacing: 8) {
            if let message {
                Text(message)
                    .font(CobaltType.captionSmall)
                    .foregroundStyle(.white.opacity(0.85))
                    .multilineTextAlignment(.center)
            }
            remote
            HStack(spacing: 4) {
                Picker("TV style", selection: $cabinet) {
                    Text("classic").tag(TabletopProjection.Cabinet.classic)
                    Text("modern").tag(TabletopProjection.Cabinet.modern)
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 196)
                .accessibilityIdentifier("lab.tv.style")
                if renderer != nil {
                    Menu {
                        Button("whole room") { move(to: DioramaProjection.zoomRange.lowerBound) }
                            .accessibilityIdentifier("lab.tv.zoom.room")
                        Button("on the couch") { move(to: DioramaProjection.seat) }
                            .accessibilityIdentifier("lab.tv.zoom.seat")
                        Button("close to TV") { move(to: DioramaProjection.zoomRange.upperBound) }
                            .accessibilityIdentifier("lab.tv.zoom.close")
                    } label: {
                        Image(systemName: "viewfinder")
                            .frame(width: Metrics.hit, height: Metrics.hit)
                    }
                    .accessibilityLabel("viewing distance")
                    .accessibilityIdentifier("lab.tv.zoom")
                }
                button("recenter", "scope") {
                    tracker.recenter()
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.25)) { turn = 0 }
                }
                button(tracking ? "stop face tracking" : "start face tracking", cameraSymbol) {
                    tracking.toggle()
                }
                button("exit TV", "xmark", exit)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .mediaGlassCapsule(interactive: false)
        }
        .foregroundStyle(.white)
    }

    private var cameraSymbol: String {
        switch tracker.status {
        case .denied, .unavailable: "exclamationmark.triangle"
        case .off: "video.slash"
        case .searching, .tracking: "video.fill"
        }
    }

    private var message: String? {
        switch tracker.status {
        case .denied: "camera access is off in Settings. drag to turn the view."
        case .unavailable: "face tracking unavailable. drag to turn the view."
        case .searching: "face the upper camera in soft light"
        case .tracking, .off: nil
        }
    }

    private func button(_ label: String, _ symbol: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .frame(width: Metrics.hit, height: Metrics.hit)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}
#endif
