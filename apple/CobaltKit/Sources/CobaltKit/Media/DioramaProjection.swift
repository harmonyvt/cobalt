import Foundation

/// One room in metres, viewed through two display planes. The TV faces +Z,
/// Y is up and the centre of the TV cabinet is the orbit pivot.
public struct DioramaProjection: Sendable, Equatable {
    public static let seat = 1.0
    public static let zoomRange = 0.32...1.36
    public static let screenHeight = 1.35

    public static func zoom(_ value: Double) -> Double {
        min(zoomRange.upperBound, max(zoomRange.lowerBound, value))
    }

    /// X/Y are room coordinates of the aperture's lower left. The picture
    /// stays on one native playback layer at Z = 0, inside the Metal bezel.
    public static func aperture(_ cabinet: TabletopProjection.Cabinet) -> CGRect {
        let width = cabinet == .modern ? 2.24 : 1.60
        let height = width * (cabinet == .modern ? 9.0 / 16 : 3.0 / 4)
        let x = cabinet == .modern ? 0.0 : -0.15
        return CGRect(x: x - width / 2, y: screenHeight - height / 2, width: width, height: height)
    }

    public typealias Row = SIMD4<Double>

    /// Rows of a Metal clip-space matrix. Each panel uses its own viewport.
    public struct Panel: Sendable, Equatable {
        public let x, y, depth, w: Row

        public func clip(_ point: SIMD3<Double>) -> Row {
            let p = Row(point, 1)
            return Row((x * p).sum(), (y * p).sum(), (depth * p).sum(), (w * p).sum())
        }
    }

    public let upper, lower: Panel
    public let size: CGSize
    public let crease: Double

    public init(size: CGSize, device: TabletopProjection, zoom: Double, turn: Double,
                eyeTravel: Double = 0) {
        self.size = size
        let width = max(1, Double(size.width))
        crease = device.center.y
        let top = max(1, crease), bottom = max(1, Double(size.height) - crease)
        // The pinch is persistent. Leaning toward the camera temporarily
        // moves the virtual eye closer, without changing the saved zoom.
        let lean = min(0.12, max(-0.12, eyeTravel))
        let magnification = Self.zoom(Self.zoom(zoom) / (1 + lean))
        let away = max(0, (1 - Self.zoom(zoom)) / (1 - Self.zoomRange.lowerBound))
        // Rise over the back of the couch as we retreat. At seated height
        // constrain the orbit so the camera can't enter a cushion.
        let pitch = away * 0.64
        let orbit = 0.10 + 0.67 * away
        let rotation = min(1, max(-1, turn / 1.05))
        let yaw = rotation * orbit + 0.32 * away * (1 - abs(rotation))
        let right = Row(cos(yaw), 0, sin(yaw), -1.65 * sin(yaw) * away)
        let forward = Row(-sin(yaw), 0, cos(yaw), 0)
        let vertical = Row(0, 1, 0, -Self.screenHeight)
        let up = cos(pitch) * vertical - sin(pitch) * forward
        let near = sin(pitch) * vertical + cos(pitch) * forward

        let eye = device.eye
        let s = sin(device.fold), c = cos(device.fold)
        let rise = 0.46 + max(0, c)
        let offsetX = 0.34 * eye.x / eye.z
        let offsetY = 0.28 * (eye.y / eye.z - rise)
        let distance = 3.27 / magnification + 0.8 * (Self.zoomRange.upperBound - magnification)
        let focal = min(0.91 * width, 1.46 * top)
        let anchor = min(top * 0.5, width * 0.35) * (1 - 0.16 * away)
        let q = Row(0, 0, 0, distance) - near
        let x = focal * (right - offsetX * near)
        let y = focal * (up - offsetY * near) + anchor * q
        // A shared positive near plane clips objects behind the camera, even
        // when the lower panel's different denominator would put them in view.
        let depth = q - Row(0, 0, 0, 0.04)
        upper = Panel(x: x * (2 / width), y: y * (2 / top) - q, depth: depth, w: q)

        // Intersect the same ray with the base. The crease (y == 0) has
        // identical X and W on both sides, including for off-axis viewers.
        let normalDistance = eye.y * s - eye.z * c
        let baseQ = q - y * (s / normalDistance)
        let baseX = x - y * (eye.x * s / normalDistance)
        let baseY = y * (eye.z / normalDistance)
        lower = Panel(x: baseX * (2 / width), y: baseQ + baseY * (2 / bottom), depth: depth, w: baseQ)
    }

    /// Homogeneous SwiftUI transform from a fixed-size player to the upper
    /// viewport. Keeping the input size stable avoids relayout during a pinch.
    public func videoPlane(_ cabinet: TabletopProjection.Cabinet, player: CGSize)
        -> (origin: SIMD3<Double>, x: SIMD3<Double>, y: SIMD3<Double>) {
        let r = Self.aperture(cabinet)
        func point(_ x: Double, _ y: Double) -> SIMD3<Double> {
            let p = upper.clip(SIMD3(x, y, 0))
            return SIMD3((p.x + p.w) * Double(size.width) / 2, (p.w - p.y) * crease / 2, p.w)
        }
        let origin = point(r.minX, r.maxY)
        return (origin, (point(r.maxX, r.maxY) - origin) / max(1, Double(player.width)),
                (point(r.minX, r.minY) - origin) / max(1, Double(player.height)))
    }
}
