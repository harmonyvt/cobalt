import Testing
@testable import CobaltKit

@Suite struct DioramaLightTests {
    private func signal(_ rgb: (UInt8, UInt8, UInt8)) throws -> DioramaLight {
        let bytes: [UInt8] = [rgb.0, rgb.1, rgb.2, 255]
        let colors = try #require(AmbientColorSampler.frameColors(rgbaBytes: bytes, width: 1, height: 1))
        return DioramaLight(colors: colors)
    }

    @Test func blackIsDarkWhileMissingVideoUsesSteadyLight() throws {
        let black = try signal((0, 0, 0)).uniforms(for: .modern)
        #expect(black.prefix(10).allSatisfy { $0 == .zero })
        #expect(AmbientColorSampler.frameColors(rgbaBytes: [], width: 0, height: 0) == nil)
        #expect(DioramaLight.steady.uniforms(for: .modern)[9].z > 0)
    }

    @Test func emissionUsesFrameBrightnessBeforeBackdropToneMapping() throws {
        let white = try signal((255, 255, 255)).uniforms(for: .classic)
        let gray = try signal((128, 128, 128)).uniforms(for: .classic)
        #expect(white[9] == SIMD4<Float>(1, 1, 1, 0))
        #expect(gray[9].x == gray[9].y && gray[9].y == gray[9].z)
        #expect(gray[9].x > 0.25 && gray[9].x < 0.5)
    }

    @Test func directionAndRotationSurviveSampling() throws {
        var pixels = [UInt8]()
        for _ in 0..<3 {
            pixels += [255, 0, 0, 255, 0, 0, 0, 255, 0, 0, 255, 255]
        }
        let zones = try #require(AmbientColorSampler.frameColors(rgbaBytes: pixels, width: 3, height: 3))
        let upright = DioramaLight(colors: zones).uniforms(for: .modern)
        let portrait = DioramaLight(colors: zones.rotated(by: .right)).uniforms(for: .modern)
        #expect(upright[3].x == 1 && upright[5].z == 1)
        #expect(portrait[1].x == 1 && portrait[7].z == 1)
        #expect(upright[9] == SIMD4<Float>(1, 0, 1, 0) / 3)
        #expect(upright[9] == portrait[9])
        #expect(AmbientColorSampler.cinemaGlow(from: zones) ==
                AmbientColorSampler.sample(rgbaBytes: pixels, width: 3, height: 3))
    }

    @Test func lightMatchesCabinetAndMetalBufferLayout() {
        for cabinet in TabletopProjection.Cabinet.allCases {
            let rect = DioramaProjection.aperture(cabinet)
            let values = DioramaLight.steady.uniforms(for: cabinet)
            #expect(values.withUnsafeBytes { $0.count } == 11 * 16)
            #expect(values[10] == SIMD4(Float(rect.midX), Float(rect.midY), Float(rect.width / 2), Float(rect.height / 2)))
        }
    }

    @Test func fadesAreBoundedAndDoNotMoveTheEmitter() throws {
        let red = try signal((255, 0, 0))
        let blue = try signal((0, 0, 255))
        #expect(red.blended(with: blue, fraction: -1) == red)
        #expect(red.blended(with: blue, fraction: 2) == blue)
        let mid = red.blended(with: blue, fraction: 0.5).uniforms(for: .classic)
        #expect(mid[9] == SIMD4<Float>(0.5, 0, 0.5, 0))
        #expect(mid[10] == red.uniforms(for: .classic)[10])
    }
}
