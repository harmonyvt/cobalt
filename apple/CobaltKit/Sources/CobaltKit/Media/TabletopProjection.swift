import Foundation

/// Geometry of the two display planes. The crease is the x axis, +y runs up the
/// upper display and +z comes out of it toward the viewer. All distances are points.
public struct TabletopProjection: Sendable {
    public typealias Point = SIMD3<Double>

    public enum Cabinet: String, Sendable, CaseIterable {
        case classic, modern
    }

    /// Neutral viewing distance before a face is found or with tracking off.
    public static let defaultDistance = 0.36

    /// An active horizontal division must actually split this player. A window on
    /// one half, an outer display, or a book fold keeps its ordinary presentation.
    public static func crease(in size: CGSize, division: CGRect?) -> Double? {
        guard let division, !division.isNull, !division.isInfinite,
              division.width > division.height, division.width >= size.width * 0.8,
              division.minY >= 100, size.height - division.maxY >= 144 else { return nil }
        return Double(division.midY)
    }

    public let center: CGPoint
    public let eye: Point
    public let width: Double
    public let height: Double
    public let depth: Double
    public let front: Double
    public let base: Double
    public let yaw: Double
    public let fold: Double

    /// Eye displacement is measured in metres from the recentered camera pose.
    /// Model the inner display's short edge as roughly 11 cm. Limit the projection
    /// when a face comes too close or the two panels are almost shut.
    public init(size: CGSize, crease: Double, degrees: Double, cabinet: Cabinet,
                turn: Double, displacement: Point = .zero, referenceDistance: Double = Self.defaultDistance) {
        let w = max(1, Double(size.width))
        center = CGPoint(x: w / 2, y: crease)
        fold = min(180, max(72, degrees)) * .pi / 180
        let slope = 0.46 + max(0, cos(fold))
        let displayWidth = 0.11
        let offset = displacement / displayWidth
        let calibrated = min(6, max(1.9, referenceDistance / displayWidth))
        let distance = min(6, max(1.9, calibrated + offset.z))
        let minimumRise = 0.14 + max(0, cos(fold) / sin(fold))
        let rise = min(0.85, max(minimumRise, (calibrated * slope + offset.y) / distance))
        eye = Point(min(1.1, max(-1.1, offset.x)), distance * rise, distance) * w
        // At very close range a lean opposite the turn could expose the
        // back of the video plane. Keep the viewing angle below 80 degrees.
        let view = atan2(eye.x, eye.z - 0.25 * w)
        yaw = min(1.05, view + 1.39, max(-1.05, view - 1.39, turn))

        // The front sits in front of the upper glass. As the device opens it
        // settles back toward the display. Reserve clearance for the near corner
        // so the entire live video can stay on a single native playback surface.
        let unfolded = max(0, -cos(fold))
        let lift = 0.035 + 0.205 * (1 - unfolded)
        let aspect = cabinet == .classic ? 0.68 : 0.58
        let near = lift + 0.5 * abs(sin(yaw))
        let bottom = max(0.075 - 0.05 * unfolded + lift * slope, 0.025 + near * rise)
        let thickness = (cabinet == .classic ? 0.36 : 0.045) * (1 - 0.90 * unfolded)
        // Solve each projected corner's x/y bounds for the cabinet scale.
        // A plain aspect-fit rect clips the near side when turning or leaning in.
        let side = w * 0.48, top = max(1, crease * 0.96)
        var fit = w * 0.83
        for edge in [-0.5, 0.5] {
            for recess in [0.0, thickness] {
                let x = edge * cos(yaw) - recess * sin(yaw)
                let z = lift - edge * sin(yaw) - recess * cos(yaw)
                let horizontal = abs(x - eye.x * z / eye.z) + side * z / eye.z
                let vertical = bottom + aspect - rise * z + top * z / eye.z
                if horizontal > 0 { fit = min(fit, side / horizontal) }
                if vertical > 0 { fit = min(fit, top / vertical) }
            }
        }
        width = fit
        height = fit * aspect
        depth = fit * thickness
        front = fit * lift
        base = fit * bottom
    }

    /// Local front-face coordinates, with an optional recess into the cabinet.
    public func point(_ x: Double, _ y: Double, behind: Double = 0) -> Point {
        let across = x - width / 2
        return Point(across * cos(yaw) - behind * sin(yaw), base + height - y,
                     front - across * sin(yaw) - behind * cos(yaw))
    }

    /// Homogeneous upper-panel projection. Keeping the denominator lets the
    /// video layer use the same projective transform as the cabinet mesh.
    private func upper(_ p: Point) -> Point {
        let q = 1 - p.z / eye.z
        return Point(center.x * q + p.x - eye.x * p.z / eye.z,
                     center.y * q - p.y + eye.y * p.z / eye.z, q)
    }

    /// Homography basis for a flat video surface at the front of the TV.
    public var videoPlane: (origin: Point, x: Point, y: Point) {
        let origin = upper(point(0, 0))
        return (origin, upper(point(1, 0)) - origin, upper(point(0, 1)) - origin)
    }

    /// Intersect the ray from the eye through a vertex with whichever display it
    /// hits. The lower plane runs along (0, cos(fold), sin(fold)) from the crease.
    public func project(_ p: Point) -> CGPoint {
        let h = upper(p)
        if h.y <= center.y * h.z {
            return CGPoint(x: h.x / h.z, y: h.y / h.z)
        }
        let s = sin(fold), c = cos(fold)
        let distance = eye.y * s - eye.z * c
        let q = max(0.001, distance - (p.y * s - p.z * c))
        return CGPoint(x: center.x + eye.x + (p.x - eye.x) * distance / q,
                       y: center.y + (p.z * eye.y - p.y * eye.z) / q)
    }

    /// Project straight edges through the crease without connecting endpoints
    /// on different panels with a straight line in unfolded screen coordinates.
    public func outline(_ vertices: [Point]) -> [CGPoint] {
        guard var previous = vertices.last else { return [] }
        var result: [CGPoint] = []
        for p in vertices {
            let a = previous.y - previous.z * eye.y / eye.z
            let b = p.y - p.z * eye.y / eye.z
            if a * b < 0 {
                result.append(project(previous + (p - previous) * (a / (a - b))))
            }
            result.append(project(p))
            previous = p
        }
        return result
    }

    public func tabletop(x: Double, distance: Double, elevation: Double = 0) -> Point {
        Point(x, distance * cos(fold) + elevation * sin(fold),
              distance * sin(fold) - elevation * cos(fold))
    }
}

/// The initial eye line gives screen right even on a rotated front camera.
/// Only the relative midpoint survives calibration, never a camera image.
public struct TabletopEyes: Sendable {
    private var origin: SIMD3<Double>?
    private var right = SIMD2<Double>(1, 0)
    public private(set) var displacement = SIMD3<Double>.zero
    /// Measured perpendicular viewing distance at calibration, in metres.
    public var referenceDistance: Double? { origin.map { -$0.z } }

    public init() {}

    public mutating func update(left: SIMD3<Double>, right: SIMD3<Double>) {
        let midpoint = (left + right) * 0.5
        let line = SIMD2(right.x - left.x, right.y - left.y)
        let length = hypot(line.x, line.y)
        guard length > 0.02, length < 0.1, midpoint.z < -0.1, midpoint.z > -3,
              midpoint.x.isFinite, midpoint.y.isFinite else { return }
        guard let origin else {
            self.origin = midpoint
            self.right = line / length
            return
        }
        let delta = midpoint - origin
        // In camera space +z points back into the device. The viewer's right
        // is the camera's left, so screen up is a clockwise quarter turn.
        let target = SIMD3(delta.x * self.right.x + delta.y * self.right.y,
                           delta.x * self.right.y - delta.y * self.right.x, -delta.z)
        displacement += (target - displacement) * 0.28
    }
}
