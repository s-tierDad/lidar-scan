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

struct AirMotion {
    static let names=["Balanced","Steady","Fast"]
    var style=0
    static func interval(_ stamp:Double,after previous:inout Double)->Double {
        guard stamp.isFinite && stamp>0 else { previous=0;return -1 }
        let elapsed=stamp-previous
        let first=previous==0
        previous=stamp
        if first || elapsed<0 || elapsed>0.075 {return -1}
        return elapsed
    }
    private var velocity=SIMD3<Float>.zero
    mutating func reset(){ velocity = .zero }
    mutating func filter(_ delta:SIMD3<Float>,_ dt:Double)->SIMD3<Float> {
        guard dt>0,dt<=0.075 else { reset();return .zero }
        let seconds=Float(dt)
        for i in 0..<3 {
            let speed=delta[i]/seconds
            guard speed.isFinite,speed != 0 else {velocity[i]=0;continue}
            if velocity[i]*speed<0 {velocity[i]=0}
            let tau:Float = style==1 ? 0.045 : style==2 ? 0.009 : 0.022
            let weight=1-exp(-seconds*(1+min(5,abs(speed)/750))/tau)
            velocity[i]+=(speed-velocity[i])*weight
        }
        return velocity*seconds
    }
    static func checks()->[(String,Bool)] {
        var tests=[(String,Bool)]()
        let g=SIMD3<Double>(0,0,-1)
        let dt=1.0/60
        let dx=step(SIMD3(0,0,-1),g,dt)
        tests.append(("Flat wrist turn",dx.x>15 && dx.y==0))
        tests.append(("Upright turn",step(SIMD3(0,-1,0),SIMD3(0,-1,0),dt)==dx))
        tests.append(("Pitch",step(SIMD3(1,0,0),g,dt).y < -15))
        tests.append(("Rest noise",step(SIMD3(0.009,0,0.008),g,dt) == .zero))
        tests.append(("Thumb guard",!intentional(7,8) && intentional(0,13)))
        tests.append(("Sensor gap",step(SIMD3(1,0,0),g,0.35) == .zero))
        for style in 0...2 {
            var f=AirMotion()
            f.style=style
            let start=f.filter(dx,dt).x
            let turn=f.filter(-dx,dt).x
            let stop=f.filter(.zero,dt)
            tests.append((names[style]+" reversal",start>0 && turn<0 && stop == .zero))
        }
        let pos=SIMD3<Int32>(65000,-60000,10)
        let idle=Report.resting(3,pos)
        tests.append(("Menu hold",idle.mouse==pos && idle.buttons==0 && idle.bytes(1).count==12))
        var previous=0.0
        let samples=[100.0,100.016,100.016,102.0,102.016].map{interval($0,after:&previous)}
        tests.append(("Gap recovery",samples[0]<0 && samples[1]>0 && samples[2]==0 && samples[3]<0 && samples[4]>0))
        return tests
    }
    static func intentional(_ x: Double,_ y: Double)->Bool { x*x+y*y >= 144 }

    static func step(_ rate: SIMD3<Double>,_ gravity: SIMD3<Double>,_ dt: Double)->SIMD3<Float> {
        guard dt>0,dt<=0.075 else{return .zero}
        func clean(_ x:Double)->Float {
            guard x.isFinite,abs(x)>0.013 else{return 0}
            return Float((x < 0 ? -1.0 : 1.0)*min(abs(x)-0.013,6)*dt*1220)
        }
        let yaw = rate.y*gravity.y + rate.z*gravity.z
        return SIMD3(clean(yaw),clean(-rate.x),0)
    }
}

final class Pointer: NSObject, ARSessionDelegate {
    private var camera:ARSession?
    var precision=false {
        didSet { if !precision { releaseCamera() } }
    }
    private func releaseCamera(){
        camera?.delegate=nil
        camera?.pause()
        camera=nil
        ready=false;pendingFit=false;began=nil;fit=PivotFit();center()
    }
    private let air = CMMotionManager()
    private var sampleTime=0.0
    private var carry=SIMD3<Float>.zero
    private var airReady=false
    private var lastGood=0.0
    private var resumeAfter=0.0
    var response=AirMotion()
    var pauseOnly=false
    private(set) var speed=SIMD3<Float>.zero
    private(set) var restarts=0
    func settleClick(_ down:Bool){
        center()
        resumeAfter=max(resumeAfter,CACurrentMediaTime()+(down ? 0.065 : 0.045))
    }
    func clutch(_ down:Bool){
        previous=nil;carry = .zero;residue = .zero;response.reset();speed = .zero;sampleTime=0
        resumeAfter=CACurrentMediaTime()+(down ? 0 : 0.095)
    }
    func swipe(_ dx:CGFloat,_ dy:CGFloat,fine:Bool) {
        let factor:Float = gain * (fine ? 1.1 : 3.2)
        accumulate(SIMD3(Float(dx)*factor,Float(dy)*factor,0))
    }
    private func accumulate(_ delta:SIMD3<Float>){
        for i in 0..<3 where delta[i].isFinite {
            carry[i]+=max(-480,min(480,delta[i]))
            let whole=Int32(carry[i])
            count[i]=count[i] &+ whole
            carry[i]-=Float(whole)
        }
    }
    private func rotate(_ active:Bool,_ fine:Bool){
        guard let m=air.deviceMotion,CACurrentMediaTime()-m.timestamp<0.2 else{airReady=false;sampleTime=0;response.reset();speed = .zero
            if running && air.isDeviceMotionAvailable && CACurrentMediaTime()-lastGood>1.2 {
                lastGood=CACurrentMediaTime();restarts+=1
                air.stopDeviceMotionUpdates()
                air.startDeviceMotionUpdates(using:.xArbitraryZVertical)
            }
            return}
        airReady=true;lastGood=CACurrentMediaTime()
        let dt=AirMotion.interval(m.timestamp,after:&sampleTime)
        guard active,!fitting else{response.reset();speed = .zero;return}
        if dt==0 {return}
        guard dt>0 && dt<=0.075 else{response.reset();speed = .zero;carry = .zero;return}
        let v=m.rotationRate,g=m.gravity
        let movement=AirMotion.step(SIMD3(v.x,v.y,v.z),SIMD3(g.x,g.y,g.z),dt)
        speed=response.filter(movement,dt)
        accumulate(speed * (gain * (fine ? 0.3 : 1)))
    }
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

    }
    func start() {
        running=true;lastGood=CACurrentMediaTime();ready=false;sampleTime=0;lastFrame=0;lastUpdate=CACurrentMediaTime()
        if air.isDeviceMotionAvailable && !air.isDeviceMotionActive {
            air.deviceMotionUpdateInterval=1.0/60.0
            air.startDeviceMotionUpdates(using:.xArbitraryZVertical)
        }
        guard precision else { status="Gyro only";return }
        guard ARWorldTrackingConfiguration.isSupported else { status="Gyro";return }
        if AVCaptureDevice.authorizationStatus(for:.video) == .notDetermined {
            AVCaptureDevice.requestAccess(for:.video) { [weak self] _ in
                DispatchQueue.main.async { if self?.running == true && self?.precision == true && self?.camera == nil { self?.start() } }
            }
            return
        }
        guard AVCaptureDevice.authorizationStatus(for:.video) == .authorized else {status = "Allow camera in Settings"; return}
        status = "Move gently to map room"
        let config = ARWorldTrackingConfiguration()
        config.worldAlignment = .gravity
        let session=camera ?? ARSession()
        camera=session;session.delegate=self
        session.run(config, options: [.resetTracking, .removeExistingAnchors])
        center()
    }
    func stop() {
        air.stopDeviceMotionUpdates();sampleTime=0;running = false; releaseCamera()
    }
    func center() { response.reset();speed = .zero;carry = .zero;sampleTime=0; previous = nil; basis = nil; residue = .zero }
    func calibrate() {
        guard precision,camera != nil else {return}
        fit = PivotFit(); pendingFit = true; began = nil; center()
    }
    func resetTip() {
        UserDefaults.standard.removeObject(forKey:"tip"); tip = SIMD3(-0.0817,0,0); center()
    }
    func session(_ session: ARSession, didFailWithError error: Error) { guard camera===session else{return};releaseCamera();status="Gyro active" }
    func sessionWasInterrupted(_ session: ARSession) { ready = false; center(); status = "Camera interrupted" }
    func sessionInterruptionEnded(_ session: ARSession) { if running && precision && camera===session { start() } }
    func update(held: Bool, fine: Bool) {
        guard running else{return}
        let moving = held && CACurrentMediaTime()>=resumeAfter
        rotate(moving,fine)
        let fallback = airReady ? "Gyro active" : "Swipe to move"
        guard precision,let f=camera?.currentFrame else {
            status = !held ? "Motion paused" : !airReady ? (pauseOnly ? "Waiting for gyro" : "Swipe to move") : precision ? "Gyro active · Camera idle" : "Gyro only · Camera off"
            previous=nil;return
        }
        let now = CACurrentMediaTime()
        if !moving { previous = nil; residue = .zero }
        guard f.timestamp != lastFrame else {
            if now - lastUpdate > 0.15 { ready = false; previous = nil; status=fallback;pendingFit=false;began=nil }
            return
        }
        if now-lastUpdate>0.15 {previous=nil}
        lastFrame = f.timestamp; lastUpdate = now
        guard case .normal = f.camera.trackingState else {
            ready=false;previous=nil;basis=nil;residue = .zero;status=fallback
            if began != nil || pendingFit { pendingFit = false }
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
        status = now < noteUntil ? note : (held ? "3D tip + gyro" : "Motion paused")
        // Portrait right = camera Y. Keep the vertical axis aligned with gravity.
        if basis == nil || !held {
            var right = r.columns.1; right.y = 0
            guard simd_length(right) > 0.2 else { status=fallback; return }
            right = simd_normalize(right)
            let up = SIMD3<Float>(0,1,0)
            basis = simd_float3x3(columns:(right,up,simd_cross(right,up)))
        }
        guard moving, let axes = basis else { return }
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
