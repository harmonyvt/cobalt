import Foundation
import Testing
@testable import CobaltKit

@Suite struct TabletopProjectionTests {
    private let size = CGSize(width: 669, height: 790)

    @Test func requiresTwoVisibleHalvesInTabletopPosture() {
        #expect(TabletopProjection.crease(in: size, division: nil) == nil)
        #expect(TabletopProjection.crease(in: size, division: CGRect(x: 330, y: 0, width: 9, height: 790)) == nil)
        #expect(TabletopProjection.crease(in: size, division: CGRect(x: 0, y: 390, width: 42, height: 9)) == nil)
        #expect(TabletopProjection.crease(in: size, division: CGRect(x: 0, y: 760, width: 669, height: 8)) == nil)
        #expect(TabletopProjection.crease(in: size, division: CGRect(x: 0, y: 374, width: 669, height: 12)) == 380)
    }

    @Test func nativeVideoAndCabinetStayAlignedAtDifferentViewingDistances() {
        for distance in [0.2, 0.36, 0.62] {
            let p = TabletopProjection(size: size, crease: 380, degrees: 96, cabinet: .modern,
                                       turn: 0.72, displacement: SIMD3(0.08, 0, 0), referenceDistance: distance)
            let plane = p.videoPlane
            for x in [0.0, p.width / 2, p.width] {
                for y in [0.0, p.height / 2, p.height] {
                    let video = plane.origin + plane.x * x + plane.y * y
                    let cabinet = p.project(p.point(x, y))
                    #expect(abs(video.x / video.z - cabinet.x) < 1e-7)
                    #expect(abs(video.y / video.z - cabinet.y) < 1e-7)
                }
            }
        }
    }

    @Test func physicalSurfacesStayFixedAcrossAnglesAndEyePositions() {
        for degrees in [72.0, 90, 120, 155, 180] {
            let p = TabletopProjection(size: size, crease: 380, degrees: degrees, cabinet: .classic,
                                       turn: 0.45, displacement: SIMD3(-0.09, 0.02, -0.06))
            let top = p.project(SIMD3(10, 145, 0))
            let foot = p.project(p.tabletop(x: 10, distance: 145))
            #expect(top == CGPoint(x: 344.5, y: 235))
            #expect(abs(foot.x - 344.5) < 1e-8)
            #expect(abs(foot.y - 525) < 1e-8)
            let outline = p.outline([p.point(40, 0), p.point(60, 0),
                                     p.tabletop(x: -10, distance: 145), p.tabletop(x: -30, distance: 145)])
            #expect(outline.count == 6)
            #expect(outline.filter { abs($0.y - 380) < 1e-8 }.count == 2)
        }
    }

    @Test func leaningRightMovesNearAndFarEdgesInOppositeDirections() {
        let p = TabletopProjection(size: size, crease: 380, degrees: 90, cabinet: .classic,
                                   turn: 0, displacement: SIMD3(0.07, 0, 0))
        #expect(p.project(p.point(p.width / 2, 0)).x < p.center.x)
        #expect(p.project(p.point(p.width / 2, 0, behind: p.depth)).x > p.center.x)
        let edge = p.project(SIMD3(0, 45, 135))
        let open = TabletopProjection(size: size, crease: 380, degrees: 125, cabinet: .classic,
                                      turn: 0, displacement: SIMD3(0.07, 0, 0))
        #expect(edge.y > p.center.y)
        #expect(open.project(SIMD3(0, 45, 135)).y < edge.y)
    }

    @Test func foldingBringsTheSetForwardEvenWithTrackingOff() {
        for style in TabletopProjection.Cabinet.allCases {
            let stages = [175.0, 135, 90].map {
                TabletopProjection(size: size, crease: 380, degrees: $0, cabinet: style, turn: 0)
            }
            for (a, b) in zip(stages, stages.dropFirst()) {
                #expect(b.front > a.front)
                #expect(b.depth > a.depth)
                let aBase = a.project(a.point(0, a.height))
                let bBase = b.project(b.point(0, b.height))
                #expect(bBase.y < aBase.y)
            }
        }
    }

    @Test func videoCornersFitTheUpperDisplay() {
        for style in TabletopProjection.Cabinet.allCases {
            for turn in [-1.05, -0.6, 0, 0.6, 1.05] {
                for degrees in [72.0, 90, 125, 170] {
                    for displacement in [SIMD3(0.12, -0.09, -0.15), SIMD3(-0.12, 0.1, 0.0), .zero] {
                        let p = TabletopProjection(size: size, crease: 335, degrees: degrees,
                                                   cabinet: style, turn: turn, displacement: displacement)
                        let left = p.project(p.point(0, 0))
                        let right = p.project(p.point(p.width, 0))
                        #expect(right.x > left.x)
                        for x in [0.0, p.width] {
                            for y in [0.0, p.height] {
                                let vertex = p.project(p.point(x, y))
                                #expect((0...size.width).contains(vertex.x))
                                #expect((0...335).contains(vertex.y))
                            }
                        }
                    }
                }
            }
        }
    }

    @Test func eyeMidpointIsRelativeToCalibrationAndIndependentOfCameraRotation() {
        var eyes = TabletopEyes()
        let left = SIMD3(0.0, 0.032, -0.4), right = SIMD3(0.0, -0.032, -0.4)
        eyes.update(left: .zero, right: .zero)
        #expect(eyes.referenceDistance == nil)
        eyes.update(left: left, right: right)
        #expect(eyes.referenceDistance == 0.4)
        #expect(eyes.displacement == .zero)
        // Camera rotated by a quarter turn. Move right, up, and toward the camera.
        let delta = SIMD3(-0.02, -0.04, 0.03)
        eyes.update(left: left + delta, right: right + delta)
        #expect(eyes.displacement.x > 0 && eyes.displacement.x < 0.04)
        #expect(eyes.displacement.y > 0 && eyes.displacement.y < 0.02)
        #expect(eyes.displacement.z < 0 && eyes.displacement.z > -0.03)
        let previous = eyes.displacement
        eyes.update(left: .zero, right: .zero)
        #expect(eyes.displacement == previous)
        eyes = TabletopEyes()
        eyes.update(left: left + delta, right: right + delta)
        #expect(eyes.displacement == .zero)
    }
}
