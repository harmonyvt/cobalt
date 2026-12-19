#if os(iOS)
import CobaltKit
import SwiftUI

extension ProjectionTransform {
    init(tvPlane: (origin: SIMD3<Double>, x: SIMD3<Double>, y: SIMD3<Double>)) {
        self.init()
        let (origin, x, y) = tvPlane
        m11 = x.x
        m12 = x.y
        m13 = x.z
        m21 = y.x
        m22 = y.y
        m23 = y.z
        m31 = origin.x
        m32 = origin.y
        m33 = origin.z
    }
}

/// The original playback view lives on the front plane. The housing, stand and
/// shadow are drawn behind it, with the stand projected onto both displays.
struct TVSet<Screen: View>: View {
    let projection: TabletopProjection
    let cabinet: TabletopProjection.Cabinet
    let screen: Screen

    private var classic: Bool { cabinet == .classic }
    private var w: Double { projection.width }
    private var h: Double { projection.height }
    private var picture: CGRect {
        classic
            ? CGRect(x: w * 0.052, y: w * 0.0625, width: w * 0.74, height: w * 0.555)
            : CGRect(x: w * 0.012, y: w * 0.012, width: w * 0.976, height: w * 0.549)
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            TVRoom(p: projection, classic: classic)
                .allowsHitTesting(false)
            ZStack(alignment: .topLeading) {
                faceplate
                screen
                    .frame(width: picture.width, height: picture.height)
                    .background(.black)
                    .clipped()
                    .overlay { glass.allowsHitTesting(false) }
                    .clipShape(RoundedRectangle(cornerRadius: classic ? w * 0.062 : w * 0.003, style: .continuous))
                    .offset(x: picture.minX, y: picture.minY)
            }
            .frame(width: w, height: h, alignment: .topLeading)
            .projectionEffect(ProjectionTransform(tvPlane: projection.videoPlane))
        }
        .environment(\.layoutDirection, .leftToRight)
        .mediaMask()
    }

    private var faceplate: some View {
        Canvas { context, size in
            let bounds = CGRect(origin: .zero, size: size)
            let shell = Path(roundedRect: bounds, cornerRadius: w * (classic ? 0.027 : 0.009))
            let colors: [UInt32] = classic ? [0xE3A770, 0x945538, 0xC58956, 0x57301F] : [0x949AA6, 0x222731, 0x101218, 0x545963]
            context.fill(shell, with: .linearGradient(Gradient(colors: colors.map { Color(hex: $0) }),
                                                      startPoint: .zero, endPoint: CGPoint(x: w * 0.23, y: h)))
            context.stroke(shell, with: .color(.white.opacity(0.3)), lineWidth: 0.8)
            if classic {
                let recess = Path(roundedRect: bounds.insetBy(dx: 0.024 * w, dy: 0.024 * w), cornerRadius: 0.012 * w)
                context.fill(recess, with: .color(Color(hex: 0x29241F)))
                context.stroke(recess, with: .color(Color(hex: 0xE2C69C)), lineWidth: 1.6)
                let trim = Path(roundedRect: picture.insetBy(dx: -0.014 * w, dy: -0.019 * w),
                                cornerRadius: w * 0.071)
                context.fill(trim, with: .linearGradient(Gradient(colors: [.black, Color(hex: 0x8F8170)]),
                                                       startPoint: .zero, endPoint: CGPoint(x: 0, y: h)))
                context.stroke(trim, with: .color(.black), lineWidth: 2)
                drawTuner(&context)
            }
            let logo = Text("CAPYSTORE").font(.system(size: w * (classic ? 0.019 : 0.012), weight: .bold))
                .tracking(w * 0.003).foregroundStyle(.white.opacity(0.76))
            context.draw(logo, at: CGPoint(x: w * (classic ? 0.89 : 0.5), y: w * (classic ? 0.085 : 0.57)))
            let r = w * (classic ? 0.007 : 0.0035)
            let lamp = CGPoint(x: w * (classic ? 0.89 : 0.955), y: w * (classic ? 0.626 : 0.57))
            context.fill(Path(ellipseIn: CGRect(x: lamp.x - r, y: lamp.y - r, width: 2*r, height: 2*r)),
                         with: .color(classic ? .orange : .mint))
        }
        .allowsHitTesting(false)
    }

    private func drawTuner(_ context: inout GraphicsContext) {
        for i in 0..<15 {
            let slot = CGRect(x: 0.835 * w, y: (0.388 + Double(i) * 0.0145) * w, width: 0.11 * w, height: 0.008 * w)
            let path = Path(roundedRect: slot, cornerRadius: 0.004 * w)
            context.stroke(path, with: .color(.white.opacity(0.13)), lineWidth: 1.1)
            context.fill(path, with: .color(.black))
        }
        for i in 0..<2 {
            var dial = context
            dial.translateBy(x: 0.89 * w, y: (i == 0 ? 0.175 : 0.303) * w)
            let r = 0.048 * w
            let knob = Path(ellipseIn: CGRect(x: -r, y: -r, width: 2*r, height: 2*r))
            dial.stroke(knob, with: .color(.black), lineWidth: r * 0.22)
            dial.fill(knob, with: .linearGradient(Gradient(colors: [.white, .gray, .black, .gray]),
                                                 startPoint: CGPoint(x: -r, y: -r), endPoint: CGPoint(x: r, y: r)))
            dial.rotate(by: .degrees(i == 0 ? 28 : -54))
            dial.fill(Path(roundedRect: CGRect(x: -r * 0.19, y: -r, width: r * 0.38, height: r * 2),
                           cornerRadius: r * 0.1), with: .color(Color(hex: 0xE4DACA)))
        }
    }

    private var glass: some View {
        Canvas { context, size in
            let bounds = CGRect(origin: .zero, size: size)
            if classic {
                var lines = Path()
                for y in stride(from: CGFloat.zero, to: size.height, by: 3) {
                    lines.move(to: CGPoint(x: 0, y: y))
                    lines.addLine(to: CGPoint(x: size.width, y: y))
                }
                context.stroke(lines, with: .color(.black.opacity(0.19)), lineWidth: 1)
                context.fill(Path(bounds), with: .radialGradient(Gradient(colors: [.clear, .black.opacity(0.48)]),
                    center: CGPoint(x: bounds.midX, y: bounds.midY), startRadius: w * 0.24, endRadius: w * 0.48))
            }
            let offset = w * (projection.eye.x / projection.eye.z - 0.19 * projection.yaw)
            context.fill(Path(bounds), with: .linearGradient(Gradient(colors: [.white.opacity(classic ? 0.19 : 0.07), .clear]),
                startPoint: CGPoint(x: offset, y: 0), endPoint: CGPoint(x: offset + w * 0.17, y: w * 0.24)))
        }
    }
}

private struct TVRoom: View {
    let p: TabletopProjection
    let classic: Bool

    var body: some View {
        Canvas { context, size in
            let w = p.width, h = p.height
            let accent = Color(hex: classic ? 0xE7A366 : 0x86B9FF)
            let center = p.center
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .radialGradient(
                Gradient(colors: [accent.opacity(0.32), .black.opacity(0)]),
                center: CGPoint(x: center.x, y: center.y - 0.25 * h), startRadius: 0, endRadius: w * 0.83))
            let floor = CGRect(x: 0, y: center.y, width: size.width, height: max(0, size.height - center.y))
            context.fill(Path(floor), with: .linearGradient(Gradient(colors: [Color.black.opacity(0.56), .clear, .black.opacity(0.6)]),
                startPoint: center, endPoint: CGPoint(x: center.x, y: size.height)))
            let pedestal = p.front * 0.8
            let ground = p.project(p.tabletop(x: 0, distance: pedestal))
            var shadow = context
            shadow.addFilter(.blur(radius: 0.036 * w))
            shadow.fill(Path(ellipseIn: CGRect(x: ground.x - 0.44*w, y: ground.y - pedestal * 0.34,
                                                width: 0.88*w, height: pedestal * 0.68)),
                        with: .color(.black.opacity(0.84)))

            func panel(_ vertices: [TabletopProjection.Point], _ light: Color, _ dark: Color) {
                let points = p.outline(vertices)
                var path = Path()
                path.addLines(points)
                path.closeSubpath()
                let box = path.boundingRect
                context.fill(path, with: .linearGradient(Gradient(colors: [light, dark]),
                    startPoint: CGPoint(x: box.minX, y: box.minY), endPoint: CGPoint(x: box.maxX, y: box.maxY)))
                context.stroke(path, with: .color(.white.opacity(0.14)), lineWidth: 0.7)
            }

            let steel = Color(hex: 0x646978)
            let foot = classic ? Color(hex: 0x78442D) : steel
            for x in classic ? [-0.34, 0.34] : [0.0] {
                let half = (classic ? 0.036 : 0.068) * w
                let stem = (x + 0.5) * w
                let footX = x * w * cos(p.yaw)
                let reach = pedestal * (1 - x * sin(p.yaw) * 1.6)
                let a = p.tabletop(x: footX - half, distance: reach)
                let b = p.tabletop(x: footX + half, distance: reach)
                panel([p.point(stem-half, h * 0.88), p.point(stem+half, h * 0.88), b, a], foot, .black)
                let pad = (classic ? 0.065 : 0.26) * w
                panel([p.tabletop(x: footX-pad, distance: reach * 0.66), p.tabletop(x: footX+pad, distance: reach * 0.66),
                       p.tabletop(x: footX+pad, distance: reach * 1.28), p.tabletop(x: footX-pad, distance: reach * 1.28)], foot, .black)
            }

            // Extruded side panels and a top rim. The opaque front conceals
            // the far side as the viewer moves past the cabinet's centerline.
            let side = classic ? Color(hex: 0x9E5C36) : steel
            for x in [0.0, w] {
                panel([p.point(x, 0), p.point(x, 0, behind: p.depth),
                       p.point(x, h, behind: p.depth), p.point(x, h)], side, Color(hex: 0x100F14))
            }
            panel([p.point(0, 0), p.point(w, 0), p.point(w, 0, behind: p.depth), p.point(0, 0, behind: p.depth)],
                  classic ? Color(hex: 0xDFA676) : Color(hex: 0xA6AAB4), side)
        }
        .background(Color(hex: 0x08090C).ignoresSafeArea())
    }
}
#endif
