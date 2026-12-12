import UIKit
import CoreMotion
import ARKit
import AVFoundation
import simd

final class Gyro {
    private let motion = CMMotionManager()
    private var reference: CMAttitude?
    var gain = 1.0
    var inverted = false
    var tilt = false
    var angles = SIMD3<Double>.zero
    var active: Bool { motion.isDeviceMotionActive }
    func start() {
        guard motion.isDeviceMotionAvailable else { return }
        motion.deviceMotionUpdateInterval = 1 / 120
        motion.startDeviceMotionUpdates(using: .xArbitraryZVertical)
        center()
    }
    func center() { reference = nil; angles = .zero }
    func stop() { motion.stopDeviceMotionUpdates(); center() }
    func mix(_ packet: inout Report) {
        guard let sample = motion.deviceMotion, ProcessInfo.processInfo.systemUptime - sample.timestamp < 0.2 else { return }
        if reference == nil { reference = sample.attitude.copy() as? CMAttitude }
        guard let base = reference, let attitude = sample.attitude.copy() as? CMAttitude else { return }
        attitude.multiply(byInverseOf: base)
        let v = sample.rotationRate
        // Landscape, camera end left. Screen right = -device Y, up = device X.
        let target: SIMD3<Double> = tilt ? SIMD3(-attitude.roll, -attitude.pitch, -attitude.yaw) * 2.1 :
                            SIMD3(-v.x, -v.y, -v.z) * 0.55
        angles += (target - angles) * 0.40
        func curve(_ x: Double) -> Double {
            let a = min(1, max(0, abs(x) - 0.018) * gain)
            return x < 0 ? -a : a
        }
        packet.right += SIMD2(curve(angles.x), curve(angles.y) * (inverted ? -1 : 1))
        packet.left.x += curve(angles.z)
    }
}

// Solve R_i * offset + t_i = stationary pivot for a user-selected point.
// Subtract mean pose to eliminate the unknown world position of that pivot.
struct PivotFit {
    var poses: [(simd_float3x3,SIMD3<Float>)] = []
    func estimate() -> SIMD3<Float>? {
        guard poses.count >= 45 else { return nil }
        let n = Float(poses.count)
        var r0 = simd_float3x3(diagonal: .zero), t0 = SIMD3<Float>.zero
        for (r,t) in poses { r0 = r0 + r * (1/n); t0 += t/n }
        var a = simd_float3x3(diagonal: .zero), b = SIMD3<Float>.zero
        for (r,t) in poses {
            let d = r - r0
            a = a + d.transpose * d
            b += d.transpose * (t0-t)
        }
        guard a.determinant > 0.01 else { return nil }
        let offset = a.inverse * b
        guard simd_length(offset) < 0.19 else { return nil }
        var error: Float = 0
        for (r,t) in poses { error += simd_length_squared((r-r0)*offset + (t-t0)) }
        return sqrt(error/n) < 0.009 ? offset : nil
    }
}

final class Pointer: NSObject, ARSessionDelegate {
    private let session = ARSession()
    private var running = false
    private var previous: SIMD3<Float>?
    private var basis: simd_float3x3?
    private var residue = SIMD3<Float>.zero
    private var fit = PivotFit()
    private var began: TimeInterval?
    private var pendingFit = false
    private var note = ""
    private var noteUntil = 0.0
    private var lastFrame = 0.0
    private var lastUpdate = 0.0
    private var tip = SIMD3<Float>(-0.0817,0,0)
    var gain: Float = 1
    var scroll = false
    var count = SIMD3<Int32>.zero
    private(set) var status = "Hold to move"
    private(set) var ready = false
    var fitting: Bool { pendingFit || began != nil }
    var calibrated: Bool { UserDefaults.standard.object(forKey:"tip") != nil }
    override init() {
        super.init()
        if let a = UserDefaults.standard.array(forKey:"tip") as? [NSNumber], a.count == 3 {
            tip = SIMD3(a[0].floatValue,a[1].floatValue,a[2].floatValue)
        }
        session.delegate = self
    }
    func start() {
        guard ARWorldTrackingConfiguration.isSupported else { status = "AR unavailable"; return }
        running = true
        if AVCaptureDevice.authorizationStatus(for:.video) == .notDetermined {
            AVCaptureDevice.requestAccess(for:.video) { [weak self] _ in
                DispatchQueue.main.async { if self?.running == true { self?.start() } }
            }
            return
        }
        guard AVCaptureDevice.authorizationStatus(for:.video) == .authorized else {status = "Allow camera in Settings"; return}
        status = "Move gently to map room"
        let config = ARWorldTrackingConfiguration()
        config.worldAlignment = .gravity
        session.run(config, options: [.resetTracking, .removeExistingAnchors])
        center()
    }
    func stop() {
        running = false; pendingFit = false; session.pause(); center(); ready = false; began = nil; fit = PivotFit()
    }
    func center() { previous = nil; basis = nil; residue = .zero }
    func calibrate() {
        fit = PivotFit(); pendingFit = true; began = nil; center()
    }
    func resetTip() {
        UserDefaults.standard.removeObject(forKey:"tip"); tip = SIMD3(-0.0817,0,0); center()
    }
    func session(_ session: ARSession, didFailWithError error: Error) { status = "Restart 3D Mouse"; ready = false; center() }
    func sessionWasInterrupted(_ session: ARSession) { ready = false; center(); status = "Camera interrupted" }
    func sessionInterruptionEnded(_ session: ARSession) { if running { start() } }
    func update(held: Bool, fine: Bool) {
        guard running, let f = session.currentFrame else { return }
        let now = CACurrentMediaTime()
        if !held { previous = nil; residue = .zero }
        guard f.timestamp != lastFrame else {
            if now - lastUpdate > 0.25 { ready = false; previous = nil; status = "Tracking paused" }
            return
        }
        lastFrame = f.timestamp; lastUpdate = now
        guard case .normal = f.camera.trackingState else {
            ready = false; center(); status = "Move slowly in good light"
            if began != nil { pendingFit = true }
            began = nil; fit = PivotFit(); return
        }
        ready = true
        let m = f.camera.transform
        func xyz(_ v: SIMD4<Float>) -> SIMD3<Float> { SIMD3(v.x,v.y,v.z) }
        let r = simd_float3x3(columns:(xyz(m.columns.0),xyz(m.columns.1),xyz(m.columns.2)))
        let t = xyz(m.columns.3)
        if pendingFit { pendingFit = false; began = now }
        if let start = began {
            let elapsed = now - start
            status = elapsed < 3 ? "Set tip • \(Int(ceil(3-elapsed)))" : "Pivot in two directions • \(max(0,Int(ceil(8-elapsed))))"
            if elapsed >= 3 { fit.poses.append((r,t)) }
            if elapsed >= 8 {
                if let offset = fit.estimate() {
                    tip = offset
                    UserDefaults.standard.set([tip.x,tip.y,tip.z],forKey:"tip")
                    note = "Tip calibrated"
                } else { note = "Unsteady tip • try again" }
                noteUntil = now + 3; began = nil; fit = PivotFit(); center()
            }
            return
        }
        status = now < noteUntil ? note : (held ? "Tracking tip" : "Ready")
        // Portrait right = camera Y. Keep the vertical axis aligned with gravity.
        if basis == nil {
            var right = r.columns.1; right.y = 0
            guard simd_length(right) > 0.2 else { status = "Hold phone upright"; return }
            right = simd_normalize(right)
            let up = SIMD3<Float>(0,1,0)
            basis = simd_float3x3(columns:(right,up,simd_cross(right,up)))
        }
        guard held, let axes = basis else { return }
        let p = r * tip + t
        defer { previous = p }
        guard let old = previous else { return }
        let delta = axes.transpose * (p-old)
        guard simd_length(delta) < 0.09 else { residue = .zero; return }
        let scale: Float = gain * (fine ? 1650 : 5300)
        residue += delta * SIMD3(scale,-scale,scroll ? -28 : 0)
        for i in 0..<3 {
            let whole = Int32(residue[i])
            count[i] = count[i] &+ whole; residue[i] -= Float(whole)
        }
    }
}