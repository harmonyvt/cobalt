import Foundation
import Testing
@testable import CobaltKit

@Suite struct DioramaProjectionTests {
    private let size = CGSize(width: 669, height: 790)

    private func camera(zoom: Double, turn: Double = 0, fold: Double = 90,
                        head: SIMD3<Double> = .zero, crease: Double = 380) -> DioramaProjection {
        let device = TabletopProjection(size: size, crease: crease, degrees: fold, cabinet: .modern,
                                        turn: turn, displacement: head)
        return DioramaProjection(size: size, device: device, zoom: zoom, turn: turn, eyeTravel: head.z)
    }

    @Test func continuousPinchFromCutawayToScreen() {
        #expect(DioramaProjection.zoom(-1) == DioramaProjection.zoomRange.lowerBound)
        #expect(DioramaProjection.zoom(10) == DioramaProjection.zoomRange.upperBound)
        let y = DioramaProjection.screenHeight
        var previous = 0.0
        for step in 32...136 {
            let camera = camera(zoom: Double(step) / 100)
            let a = camera.upper.clip(SIMD3(-1.12, y, 0))
            let b = camera.upper.clip(SIMD3(1.12, y, 0))
            let width = b.x / b.w - a.x / a.w
            #expect(width > previous)
            previous = width
        }
    }

    @Test func nativePlayerCornersMatchMetalAcrossBothCabinets() {
        for cabinet in TabletopProjection.Cabinet.allCases {
            let r = DioramaProjection.aperture(cabinet)
            let player = CGSize(width: 600, height: cabinet == .modern ? 337.5 : 450)
            for zoom in [0.32, 0.64, 1, 1.36] {
                for turn in [-1.05, 0.0, 1.05] {
                    for crease in [200.0, 380, 610] {
                        for head in [SIMD3(0.12, 0.09, -0.15), SIMD3(-0.12, -0.09, 0.13)] {
                            let view = camera(zoom: zoom, turn: turn, head: head, crease: crease)
                            let plane = view.videoPlane(cabinet, player: player)
                            for x in [0.0, 1.0] {
                                for y in [0.0, 1.0] {
                                    let world = SIMD3(x == 0 ? Double(r.minX) : Double(r.maxX),
                                                      y == 0 ? Double(r.maxY) : Double(r.minY), 0)
                                    let clip = view.upper.clip(world)
                                    let p = plane.origin + plane.x * (x * Double(player.width)) + plane.y * (y * Double(player.height))
                                    #expect(clip.w > 0 && abs(clip.x) < clip.w && abs(clip.y) < clip.w)
                                    #expect(abs(p.x / p.z - (clip.x / clip.w + 1) * 334.5) < 1e-8)
                                    #expect(abs(p.y / p.z - (1 - clip.y / clip.w) * crease / 2) < 1e-8)
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    @Test func bothViewportsMeetAtThePhysicalCrease() {
        for angle in [72.0, 90, 120, 165, 180] {
            for zoom in [0.32, 1.0, 1.36] {
                let view = camera(zoom: zoom, turn: -0.6, fold: angle, head: SIMD3(-0.08, 0.05, -0.09))
                let seam = view.upper.y + view.upper.w
                let point = SIMD3(0.3, -(seam.w + 0.3 * seam.x + seam.z) / seam.y, 1.0)
                let a = view.upper.clip(point), b = view.lower.clip(point)
                #expect(abs(a.y / a.w + 1) < 1e-9)
                #expect(abs(b.y / b.w - 1) < 1e-9)
                #expect(abs(a.x / a.w - b.x / b.w) < 1e-9)
                #expect(abs(a.z / a.w - b.z / b.w) < 1e-9)
            }
        }
    }

    @Test func headMovementProducesMoreParallaxNearTheViewer() {
        let center = camera(zoom: 1)
        let right = camera(zoom: 1, head: SIMD3(0.08, 0, 0))
        func shift(_ z: Double) -> Double {
            let point = SIMD3(0.3, DioramaProjection.screenHeight, z)
            let a = center.upper.clip(point), b = right.upper.clip(point)
            return b.x / b.w - a.x / a.w
        }
        #expect(shift(2.1) < shift(1.2))
        #expect(shift(1.2) < 0)
        #expect(abs(shift(0)) < 1e-9)
        #expect(shift(-0.6) > 0)
    }

    @Test func leaningForwardApproachesTheTVWithoutRotatingIt() {
        let center = camera(zoom: 1)
        let closer = camera(zoom: 1, head: SIMD3(0, 0, -0.08))
        let a = SIMD3(1.12, DioramaProjection.screenHeight, 0)
        let p = closer.upper.clip(a)
        #expect(p.w < center.upper.clip(a).w)
        #expect(p.w == closer.upper.clip(SIMD3(-a.x, a.y, 0)).w)
    }

    @Test func wholeRoomKeepsTheFloorAndWallInView() {
        for fold in [72.0, 90, 125, 180] {
            for turn in [-1.05, 0.0, 1.05] {
                let view = camera(zoom: 0.32, turn: turn, fold: fold)
                for x in [-2.4, 2.4] {
                    for (y, z) in [(-0.2, 4.01), (-0.2, -0.69), (2.74, -0.68)] {
                        let point = SIMD3(x, y, z)
                        let upper = view.upper.clip(point)
                        let clip = upper.y >= -upper.w ? upper : view.lower.clip(point)
                        #expect(abs(clip.x) <= clip.w && abs(clip.y) <= clip.w)
                        #expect(clip.z > 0 && clip.z < clip.w)
                    }
                }
            }
        }
    }
}
