#if os(iOS)
import ARKit
import AVFoundation
import CobaltKit
import Foundation
import Observation
import simd

/// One session for the visible TV. ARKit does the tracking. Only a filtered
/// displacement is published to the renderer, never an image or a face mesh.
@MainActor @Observable
final class TVFaceTracker: NSObject, @preconcurrency ARSessionDelegate {
    enum Status {
        case off, searching, tracking, denied, unavailable
    }

    private(set) var status = Status.off
    private(set) var displacement = SIMD3<Double>.zero
    private(set) var referenceDistance = TabletopProjection.defaultDistance
    @ObservationIgnored private var eyes = TabletopEyes()
    @ObservationIgnored private var session: ARSession?
    @ObservationIgnored private var lastUpdate: TimeInterval = 0

    func start() async {
        guard session == nil else { return }
        guard ARFaceTrackingConfiguration.isSupported else {
            status = .unavailable
            return
        }
        let allowed = await AVCaptureDevice.requestAccess(for: .video)
        guard !Task.isCancelled, session == nil else { return }
        guard allowed else {
            status = .denied
            return
        }
        let session = ARSession()
        self.session = session
        session.delegateQueue = .main
        session.delegate = self
        let configuration = ARFaceTrackingConfiguration()
        configuration.isLightEstimationEnabled = false
        configuration.providesAudioData = false
        status = .searching
        session.run(configuration)
    }

    func stop() {
        session?.delegate = nil
        session?.pause()
        session = nil
        status = .off
        referenceDistance = TabletopProjection.defaultDistance
        recenter()
    }

    func recenter() {
        eyes = TabletopEyes()
        displacement = .zero
        lastUpdate = 0
    }

    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        guard self.session === session, frame.timestamp - lastUpdate >= 1.0 / 32 else { return }
        lastUpdate = frame.timestamp
        guard let face = frame.anchors.first(where: { $0 is ARFaceAnchor }) as? ARFaceAnchor, face.isTracked else {
            if status != .searching {
                status = .searching
                recenter()
            }
            return
        }
        let cameraFromFace = frame.camera.transform.inverse * face.transform
        func position(_ eye: simd_float4x4) -> SIMD3<Double> {
            let p = cameraFromFace * eye.columns.3
            return SIMD3(Double(p.x), Double(p.y), Double(p.z))
        }
        eyes.update(left: position(face.leftEyeTransform), right: position(face.rightEyeTransform))
        guard let distance = eyes.referenceDistance else { return }
        if referenceDistance != distance { referenceDistance = distance }
        if status != .tracking { status = .tracking }
        if simd_distance_squared(eyes.displacement, displacement) > 0.00000025 {
            displacement = eyes.displacement
        }
    }

    func sessionWasInterrupted(_ session: ARSession) {
        guard self.session === session else { return }
        status = .searching
        recenter()
    }

    func session(_ session: ARSession, didFailWithError error: any Error) {
        guard self.session === session else { return }
        stop()
        status = .unavailable
    }
}
#endif
