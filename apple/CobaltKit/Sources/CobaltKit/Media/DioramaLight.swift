/// Screen emission in display order, independent of the viewer and hinge angle.
/// Each room owns its light even when windows share the same Metal geometry.
public struct DioramaLight: Equatable, Sendable {
    public static let steady = DioramaLight(colors: .uniform(AmbientRGB(r: 0.32, g: 0.40, b: 0.55)))

    private let zones: [SIMD4<Float>]

    public init(colors: AmbientPalette) {
        // Approximate display emission with a gentle toe so dark scenes stay legible.
        func intensity(_ channel: Double) -> Float { Float(channel * (0.32 + 0.68 * channel)) }
        zones = colors.points.map { SIMD4(intensity($0.r), intensity($0.g), intensity($0.b), 0) }
    }

    private init(zones: [SIMD4<Float>]) { self.zones = zones }

    public func blended(with next: Self, fraction: Float) -> Self {
        let t = min(1, max(0, fraction))
        return Self(zones: zip(zones, next.zones).map { $0 + ($1 - $0) * t })
    }

    /// Matches ScreenLight in Diorama.metal. Use float4 alignment throughout.
    public func uniforms(for cabinet: TabletopProjection.Cabinet) -> [SIMD4<Float>] {
        let rect = DioramaProjection.aperture(cabinet)
        let screen = SIMD4(Float(rect.midX), Float(rect.midY), Float(rect.width / 2), Float(rect.height / 2))
        let mean = zones.reduce(.zero, +) / Float(zones.count)
        return zones + [mean, screen]
    }
}
