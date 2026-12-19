#if os(iOS)
import CobaltKit
import MetalKit
import SwiftUI
import simd

/// Only the room goes through Metal. The live SwiftUI player (including the
/// web embed) uses the same camera without requiring a readable video texture.
struct MetalDiorama<Screen: View>: View, @preconcurrency Animatable {
    let renderer: RoomRenderer
    let size: CGSize
    let device: TabletopProjection
    let eyeTravel: Double
    let cabinet: TabletopProjection.Cabinet
    let screen: Screen
    var zoom: Double
    var turn: Double

    var animatableData: AnimatablePair<Double, Double> {
        get { AnimatablePair(zoom, turn) }
        set { zoom = newValue.first; turn = newValue.second }
    }

    var body: some View {
        let camera = DioramaProjection(size: size, device: device, zoom: zoom, turn: turn, eyeTravel: eyeTravel)
        let width = max(size.width, 480)
        let player = CGSize(width: width, height: width * (cabinet == .modern ? 9.0 / 16 : 3.0 / 4))
        let plane = camera.videoPlane(cabinet, player: player)
        ZStack(alignment: .topLeading) {
            RoomLighting { colors in
                RoomSurface(renderer: renderer, camera: camera, cabinet: cabinet, colors: colors)
            }
            .frame(width: size.width, height: size.height)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            screen
                .frame(width: player.width, height: player.height)
                .background(.black)
                .clipShape(RoundedRectangle(cornerRadius: width * (cabinet == .classic ? 0.065 : 0.004)))
                .projectionEffect(ProjectionTransform(tvPlane: plane))
                .transaction { $0.animation = nil }
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .environment(\.layoutDirection, .leftToRight)
        .clipped()
        .mediaMask()
    }
}

@MainActor
final class RoomRenderer {
    static let shared = RoomRenderer()

    struct Geometry {
        let vertices, indices: any MTLBuffer
        let count: Int

        init?(_ cabinet: TabletopProjection.Cabinet, device: any MTLDevice) {
            let mesh = DioramaMesh(cabinet: cabinet)
            guard let vertices = mesh.vertices.withUnsafeBytes({ bytes in
                device.makeBuffer(bytes: bytes.baseAddress!, length: bytes.count, options: .storageModeShared)
            }), let indices = mesh.indices.withUnsafeBytes({ bytes in
                device.makeBuffer(bytes: bytes.baseAddress!, length: bytes.count, options: .storageModeShared)
            }) else { return nil }
            self.vertices = vertices
            self.indices = indices
            count = mesh.indices.count
        }
    }

    let device: any MTLDevice
    let queue: any MTLCommandQueue
    let pipeline: any MTLRenderPipelineState
    let depth: any MTLDepthStencilState
    let modern, classic: Geometry

    private init?() {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue(),
              let library = device.makeDefaultLibrary(),
              let vertex = library.makeFunction(name: "livingRoomVertex"),
              let fragment = library.makeFunction(name: "livingRoomFragment") else { return nil }
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = vertex
        descriptor.fragmentFunction = fragment
        descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
        descriptor.depthAttachmentPixelFormat = .depth32Float
        let test = MTLDepthStencilDescriptor()
        test.depthCompareFunction = .less
        test.isDepthWriteEnabled = true
        guard let pipeline = try? device.makeRenderPipelineState(descriptor: descriptor),
              let depth = device.makeDepthStencilState(descriptor: test),
              let modern = Geometry(.modern, device: device),
              let classic = Geometry(.classic, device: device) else { return nil }
        self.device = device
        self.queue = queue
        self.pipeline = pipeline
        self.depth = depth
        self.modern = modern
        self.classic = classic
    }
}

private struct RoomSurface: UIViewRepresentable {
    let renderer: RoomRenderer
    let camera: DioramaProjection
    let cabinet: TabletopProjection.Cabinet
    let colors: AmbientPalette?

    func makeUIView(context: Context) -> Surface {
        let view = Surface(frame: .zero, device: renderer.device)
        view.renderer = renderer
        view.depthStencilPixelFormat = .depth32Float
        view.clearColor = MTLClearColorMake(0.044, 0.04, 0.075, 1)
        view.isPaused = true
        view.enableSetNeedsDisplay = true
        return view
    }

    func updateUIView(_ view: Surface, context: Context) {
        view.illuminate(with: colors)
        guard view.camera != camera || view.cabinet != cabinet else { return }
        view.camera = camera
        view.cabinet = cabinet
        view.setNeedsDisplay()
    }

    static func dismantleUIView(_ view: Surface, coordinator: ()) {
        view.fade?.cancel()
    }

    final class Surface: MTKView {
        var renderer: RoomRenderer?
        var camera: DioramaProjection?
        var cabinet = TabletopProjection.Cabinet.modern
        private var target: AmbientPalette?
        private var light = DioramaLight.steady
        var fade: Task<Void, Never>?

        // Fade on demand, including when the camera is perfectly still. A paused
        // picture spends no GPU time once it has settled.
        func illuminate(with colors: AmbientPalette?) {
            guard colors != target else { return }
            target = colors
            fade?.cancel()
            guard let colors else {
                light = .steady
                setNeedsDisplay()
                return
            }
            let start = light, end = DioramaLight(colors: colors)
            fade = Task { [weak self] in
                for step in 1...8 {
                    try? await Task.sleep(for: .milliseconds(30))
                    guard let self, !Task.isCancelled else { return }
                    let t = Float(step) / 8
                    self.light = start.blended(with: end, fraction: t * t * (3 - 2 * t))
                    self.setNeedsDisplay()
                }
            }
        }

        override func draw(_ rect: CGRect) {
            guard let renderer, let camera, camera.size.height > 0,
                  let buffer = renderer.queue.makeCommandBuffer(),
                  let pass = currentRenderPassDescriptor, let drawable = currentDrawable,
                  let encoder = buffer.makeRenderCommandEncoder(descriptor: pass) else { return }
            let mesh = cabinet == .classic ? renderer.classic : renderer.modern
            encoder.setRenderPipelineState(renderer.pipeline)
            encoder.setDepthStencilState(renderer.depth)
            encoder.setVertexBuffer(mesh.vertices, offset: 0, index: 0)
            light.uniforms(for: cabinet).withUnsafeBytes { bytes in
                encoder.setFragmentBytes(bytes.baseAddress!, length: bytes.count, index: 0)
            }
            let height = Double(drawable.texture.height)
            let split = height * camera.crease / Double(camera.size.height)
            func drawPanel(_ panel: DioramaProjection.Panel, y: Double, h: Double) {
                guard h > 0 else { return }
                encoder.setViewport(MTLViewport(originX: 0, originY: y, width: Double(drawable.texture.width),
                                                height: h, znear: 0, zfar: 1))
                var matrix = simd_float4x4(rows: [panel.x, panel.y, panel.depth, panel.w].map { SIMD4<Float>($0) })
                encoder.setVertexBytes(&matrix, length: MemoryLayout<simd_float4x4>.stride, index: 1)
                encoder.drawIndexedPrimitives(type: .triangle, indexCount: mesh.count, indexType: .uint32,
                                              indexBuffer: mesh.indices, indexBufferOffset: 0)
            }
            drawPanel(camera.upper, y: 0, h: split)
            drawPanel(camera.lower, y: split, h: height - split)
            encoder.endEncoding()
            buffer.present(drawable)
            buffer.commit()
        }
    }
}
#endif
