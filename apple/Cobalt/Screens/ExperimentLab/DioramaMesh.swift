import CobaltKit
import Foundation

/// Static, indexed room geometry. Meshes are built once per TV style, never
/// per eye update. Positions and the TV aperture use the same metre scale.
struct DioramaMesh {
    typealias V = SIMD3<Float>
    struct Vertex {
        var position: V
        var normal: V
        var surface: SIMD4<Float>
    }

    private enum Material: Int { case matte, wood, textile, light }

    private(set) var vertices: [Vertex] = []
    private(set) var indices: [UInt32] = []

    init(cabinet: TabletopProjection.Cabinet) {
        room()
        television(cabinet)
        sofa()
        table()
    }

    private mutating func room() {
        // Open sides let the camera orbit the cutaway without hitting a wall.
        box([0, -0.10, 1.66], [4.80, 0.20, 4.70], 0x875239, .wood, radius: 0.05)
        box([0, 1.37, -0.62], [4.80, 2.74, 0.12], 0x41374C)
        box([0, 0.065, -0.53], [4.8, 0.13, 0.07], 0x99623F, .wood)
        for i in 0..<12 {
            box([1.36 + Float(i) * 0.09, 1.42, -0.525], [0.066, 2.62, 0.07], 0x814629, .wood)
        }
        box([0, 0.015, 1.47], [3.53, 0.03, 2.06], 0xC78957, .textile)
        box([0, 0.031, 1.47], [3.41, 0.006, 1.94], 0x673044, .textile)

        // Framed sunset and a potted rubber tree.
        box([-1.85, 1.89, -0.50], [0.83, 1.09, 0.07], 0xBD8752, .wood)
        box([-1.85, 1.89, -0.45], [0.70, 0.95, 0.04], 0x273459)
        oval([-1.85, 2.00, -0.415], [0.225, 0.225, 0.024], 0xFFB95D)
        for i in 0..<4 {
            box([-1.85, 1.61 + Float(i) * 0.085, -0.41], [0.70, 0.054, 0.05], 0xBB5B4B)
        }
        cylinder([-1.84, 0.25, 0.04], 0.28, 0.5, 0xAF6041)
        cylinder([-1.84, 0.49, 0.04], 0.30, 0.09, 0xCB7853)
        cylinder([-1.84, 0.94, 0.04], 0.02, 0.87, 0x736244)
        for i in 0..<8 {
            let sign: Float = i.isMultiple(of: 2) ? 1 : -1
            oval([-1.84 + sign * 0.14, 0.72 + Float(i) * 0.102, 0.055],
                 [0.117, 0.25, 0.061], i % 3 == 0 ? 0x578566 : 0x30604C, roll: -sign * 0.83)
        }

        // Brass reading lamp with an emissive dome.
        cylinder([1.80, 0.03, -0.07], 0.32, 0.06, 0xB67534)
        cylinder([1.80, 0.79, -0.07], 0.028, 1.55, 0xECC17A)
        oval([1.80, 1.55, -0.07], [0.41, 0.25, 0.41], 0xFF9134, .light)
        cylinder([1.80, 1.48, -0.07], 0.415, 0.048, 0xFFE397, .light)
    }

    private mutating func television(_ cabinet: TabletopProjection.Cabinet) {
        for x: Float in [-1.18, 1.18] {
            for z: Float in [-0.34, 0.18] {
                cylinder([x, 0.095, z], 0.048, 0.19, 0x80432B)
            }
        }
        box([0, 0.35, -0.085], [2.84, 0.40, 0.67], 0x9C5D34, .wood, radius: 0.031)
        box([0, 0.35, 0.25], [2.74, 0.29, 0.02], 0x281B20)
        for sign: Float in [-1, 1] {
            for i in 0..<13 {
                box([sign * (0.49 + Float(i) * 0.069), 0.35, 0.265], [0.045, 0.28, 0.042], 0xB97D4E, .wood)
            }
            box([sign * 0.75, 0.62, -0.053], [0.11, 0.16, 0.14], 0x231B22)
            box([sign * 0.75, 0.568, -0.053], [0.28, 0.036, 0.35], 0x221F26)
        }
        box([0, 0.31, 0.24], [0.82, 0.16, 0.095], 0x352D33)
        box([-0.20, 0.31, 0.29], [0.19, 0.029, 0.01], 0xFAA748, .light)

        let y = Float(DioramaProjection.screenHeight)
        let r = DioramaProjection.aperture(cabinet)
        let classic = cabinet == .classic
        let depth: Float = classic ? 0.43 : 0.082
        box([0, y, -depth / 2 - 0.016], [classic ? 2.08 : 2.32, 1.38, depth],
            classic ? 0xBD703D : 0x292936, classic ? .wood : .matte, radius: classic ? 0.085 : 0.025)
        box([Float(r.midX), y, -0.012], [Float(r.width) + 0.06, Float(r.height) + 0.06, 0.024],
            0x110F18, radius: 0.012)
        if classic {
            for h: Float in [1.55, 1.82] {
                oval([0.834, h, 0.018], [0.104, 0.104, 0.067], 0x35282A)
                box([0.834, h, 0.081], [0.028, 0.146, 0.022], 0xFBD594)
            }
            for i in 0..<10 {
                box([0.834, 0.86 + Float(i) * 0.046, 0], [0.22, 0.018, 0.018], 0x352326)
            }
        }
    }

    private mutating func sofa() {
        box([0, 0.245, 2.89], [1.92, 0.33, 1.95], 0x8C3A26, .textile, radius: 0.085)
        for sign: Float in [-1, 1] {
            box([sign * 0.325, 0.476, 2.74], [0.64, 0.24, 1.64], 0xC06138, .textile, radius: 0.105)
            box([sign * 0.461, 0.73, 3.77], [0.91, 0.80, 0.37], 0xB75430, .textile, radius: 0.16)
            box([sign * 0.792, 0.605, 2.70], [0.34, 0.55, 1.78], 0xCA6839, .textile, radius: 0.14)
        }
        box([-0.79, 0.865, 2.14], [0.37, 0.127, 0.53], 0xF0C99A, .textile, radius: 0.063)
        box([-0.625, 0.728, 2.14], [0.09, 0.372, 0.505], 0xE9BD8E, .textile, radius: 0.04)
        for z: Float in [2.00, 2.05, 2.27, 2.32] {
            box([-0.79, 0.93, z], [0.30, 0.009, 0.024], 0x8F453B, .textile)
        }
        box([0.736, 0.903, 2.15], [0.147, 0.052, 0.425], 0x282730, radius: 0.025)
        cylinder([0.736, 0.934, 2.10], 0.047, 0.016, 0x595465)
        cylinder([0.704, 0.934, 2.00], 0.018, 0.016, 0xDD523B)
        for x: Float in [0.707, 0.765] {
            box([x, 0.934, 2.23], [0.035, 0.012, 0.087], 0x82767D)
        }
    }

    private mutating func table() {
        for x: Float in [-0.29, 0.29] {
            for z: Float in [0.93, 1.49] {
                cylinder([x, 0.238, z], 0.037, 0.42, 0x774025)
            }
        }
        cylinder([0, 0.46, 1.21], 0.619, 0.086, 0xBD7541, .wood)
        cylinder([0.259, 0.60, 1.20], 0.103, 0.19, 0xEAA95A)
        cylinder([0.259, 0.696, 1.20], 0.088, 0.005, 0x402322)
        oval([0.362, 0.60, 1.20], [0.064, 0.068, 0.026], 0xD49245)
        oval([-0.183, 0.66, 1.21], [0.244, 0.157, 0.244], 0xB73C28)
        cylinder([-0.183, 0.694, 1.21], 0.245, 0.033, 0xFFF0C4)
        for i in 0..<27 {
            let a = Float(i) * 2.4, r = sqrt(Float(i)) * 0.039
            oval([-0.183 + cos(a) * r, 0.819 - r * 0.39, 1.21 + sin(a) * r],
                 [0.053, 0.048, 0.055], i % 2 == 0 ? 0xFFDB8F : 0xFFF2C7)
        }
    }

    private mutating func grid(_ cols: Int, _ rows: Int, _ color: UInt32, _ material: Material,
                               sample: (Int, Int) -> (V, V)) {
        let rgb = V(Float(color >> 16), Float((color >> 8) & 255), Float(color & 255)) / 255
        let surface = SIMD4(rgb, Float(material.rawValue))
        let start = UInt32(vertices.count)
        for row in 0...rows {
            for col in 0...cols {
                let (p, n) = sample(col, row)
                vertices.append(Vertex(position: p, normal: n, surface: surface))
                guard row < rows, col < cols else { continue }
                let a = start + UInt32(row * (cols + 1) + col), b = a + UInt32(cols + 1)
                indices += [a, a + 1, b, b, a + 1, b + 1]
            }
        }
    }

    /// Project each bevel sample onto the rounded edges of an inner box.
    private mutating func box(_ center: V, _ size: V, _ color: UInt32, _ material: Material = .matte,
                              radius: Float = 0) {
        let half = size * 0.5
        let steps = radius > 0 ? 3 : 1
        for axis in 0..<3 {
            let u = (axis + 1) % 3, v = (axis + 2) % 3
            for side: Float in [-1, 1] {
                grid(steps, steps, color, material) { i, j in
                    var normal = V.zero, p = V.zero
                    normal[axis] = side
                    p[axis] = side * (half[axis] - radius)
                    for (a, index) in [(u, i), (v, j)] {
                        let sign: Float = 2 * index < steps ? -1 : 1
                        p[a] = sign * (half[a] - radius)
                        if radius > 0 && (index == 0 || index == steps) { normal[a] = sign }
                    }
                    normal /= sqrt((normal * normal).sum())
                    return (center + p + normal * radius, normal)
                }
            }
        }
    }

    private mutating func cylinder(_ center: V, _ radius: Float, _ height: Float, _ color: UInt32,
                                   _ material: Material = .matte) {
        let sides = radius > 0.15 ? 36 : 16
        grid(sides, 5, color, material) { i, j in
            let a = Float(i) * 2 * .pi / Float(sides)
            let normal = V(cos(a), 0, sin(a))
            let up = V(0, j < 3 ? -1 : 1, 0)
            let edge = j > 0 && j < 5
            let point = center + up * (height / 2) + (edge ? normal * radius : .zero)
            return (point, j == 2 || j == 3 ? normal : up)
        }
    }

    private mutating func oval(_ center: V, _ radius: V, _ color: UInt32, _ material: Material = .matte,
                               roll: Float = 0) {
        func rotate(_ p: V) -> V { V(p.x * cos(roll) - p.y * sin(roll), p.x * sin(roll) + p.y * cos(roll), p.z) }
        let steps = radius.max() > 0.075 ? 10 : 5
        grid(steps * 2, steps, color, material) { i, j in
            let a = Float(i) * .pi / Float(steps), b = Float(j) * .pi / Float(steps)
            let unit = V(cos(a) * sin(b), cos(b), sin(a) * sin(b))
            let normal = unit / radius
            return (center + rotate(unit * radius), rotate(normal / sqrt((normal * normal).sum())))
        }
    }
}
