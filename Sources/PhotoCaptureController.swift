import Foundation
import ARKit
import UIKit
import AVFoundation
import RealityKit
import CoreImage
import ImageIO
import UniformTypeIdentifiers
import simd

/// Runs the AR session and turns walking around a subject into a photogrammetry-grade photo set:
///   images/IMG_0001.jpg   full-resolution stills (not video frames), sharp-checked, with EXIF focal length
///   depth/IMG_0001.bin    LiDAR depth at the same moment (metres, Float32)
///   conf/IMG_0001.bin     LiDAR confidence (UInt8)
///   transforms.json       ARKit camera pose + intrinsics per photo (also opens in nerfstudio / our PC pipeline)
///   info.json             mode, photo count, coverage
final class PhotoCaptureController: NSObject, ObservableObject, ARSessionDelegate {

    // UI state (updated a few times per second, not every frame)
    @Published var photoCount = 0
    @Published var rejectedBlurry = 0
    @Published var guidance = "Starting camera…"
    @Published var warning: String?
    @Published var coverage = CoverageMap(mode: .object)
    @Published var cameraSector: Int?
    @Published var cameraBand: CoverageMap.Band?
    @Published var centerSet = false
    @Published var autoShutter = true
    @Published var stillResolution = ""
    @Published var flash = false
    @Published var exposureLocked = false
    @Published var surfacePercent: Double?      // share of the subject's surface seen by 3+ photos
    @Published var paintOn = true { didSet { surface.setVisible(paintOn) } }
    @Published var liveToPC = false
    private lazy var debugLink = DebugLink(scanName: folder.lastPathComponent)
    private var lastDebug: TimeInterval = 0
    private var lastTracking = "starting"
    /// Our own fine mesh fused from raw LiDAR depth (replaces ARKit's coarse, sagging mesh).
    let fusion: FusionEngine
    @Published var fusedTriangles = 0
    private var fusedSnapshot: CoverageSurface.Snapshot?
    private let fusedID = UUID()
    private var lastIntegrate: TimeInterval = 0
    private var centerSetTime: TimeInterval = 0
    private var arkitFallback = false          // true only if our fusion produced nothing
    private var liveInterval: TimeInterval = 1.2
    let surface: CoverageSurface
    private var lastSurfaceRefresh: TimeInterval = 0
    private var photoViews: [CoverageSurface.PhotoView] = []   // every photo, so ones taken before Set Center count too
    @Published var attitude = Attitude()

    /// Live phone orientation for the on-screen level, aim ring and height gauge.
    struct Attitude: Equatable {
        var rollDeg: Double?          // 0 = phone held straight (portrait); nil when aiming straight up/down
        var aimPoint: CGPoint?        // subject center projected on screen
        var elevationDeg: Double?     // camera height angle above the subject center
        var pass: CoverageMap.Band?   // which lap to be on now
    }
    private var lastAttitudeUpdate: TimeInterval = 0

    let mode: CaptureMode
    let folder: URL
    private let created = Date()
    weak var arView: ARView?

    private var frames: [Keyframe] = []
    private var lastShotPos: SIMD3<Float>?
    private var lastShotFwd: SIMD3<Float>?
    private var lastShotTime: TimeInterval = 0
    private var prevPos: SIMD3<Float>?
    private var prevFwd: SIMD3<Float>?
    private var prevTime: TimeInterval = 0
    private var linSpeed: Float = 0
    private var angSpeed: Float = 0
    private var captureInFlight = false
    private var pendingWrites = 0
    private var lastUIUpdate: TimeInterval = 0
    private var sharpHistory: [Double] = []
    private var manualRequested = false
    private var centerAnchor: AnchorEntity?
    private let writeQueue = DispatchQueue(label: "capture.write", qos: .userInitiated)
    private let ciContext = CIContext(options: [.cacheIntermediates: false])
    private let lock = NSLock()

    init(mode: CaptureMode) throws {
        self.mode = mode
        self.folder = try ScanStore.makeScanFolder(label: mode == .object ? "Object" : "Equipment")
        self.surface = CoverageSurface(mode: mode)
        self.fusion = FusionEngine(mode: mode)
        super.init()
        coverage = CoverageMap(mode: mode)
        for sub in ["images", "depth", "conf"] {
            try FileManager.default.createDirectory(at: folder.appendingPathComponent(sub), withIntermediateDirectories: true)
        }
        writeInfo(finished: false)
    }

    // MARK: session

    func start(on view: ARView) {
        arView = view
        guard ARWorldTrackingConfiguration.isSupported else { warning = "This device can't run AR tracking."; return }
        let config = ARWorldTrackingConfiguration()
        // The video format whose high-resolution stills are the sharpest this phone offers.
        // (Only if it is 4:3 like the LiDAR depth map, so depth and picture line up exactly.)
        if let fmt = ARWorldTrackingConfiguration.recommendedVideoFormatForHighResolutionFrameCapturing,
           abs(fmt.imageResolution.width / fmt.imageResolution.height - 4.0 / 3.0) < 0.02 {
            config.videoFormat = fmt
        }
        if ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) {
            config.frameSemantics.insert(.sceneDepth)
        } else {
            warning = "No LiDAR on this phone — photos still work, but scale will be estimated."
        }
        if ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh) {
            config.sceneReconstruction = .mesh            // safety net only: used if our own fusion has no surface
        }
        config.planeDetection = [.horizontal, .vertical]
        config.isAutoFocusEnabled = true
        config.environmentTexturing = .none
        view.session.delegate = self
        view.session.run(config, options: [.resetTracking, .removeExistingAnchors])
        guidance = coverage.guidance(camera: nil)
    }

    func pause() {
        if exposureLocked { setExposureLock(false) }
        arView?.session.pause()
    }

    // MARK: center

    /// Ray-casts from the screen center to the subject; falls back to LiDAR depth, then a fixed distance.
    func setCenter(at screenPoint: CGPoint? = nil) {
        guard let view = arView, let frame = view.session.currentFrame else { return }
        let screenMid = screenPoint ?? CGPoint(x: view.bounds.midX, y: view.bounds.midY)
        // First choice: what the LiDAR measures right under the finger (the object itself, not a plane behind it).
        var point: SIMD3<Float>? = lidarPoint(atScreen: screenMid, in: view, frame: frame)
        if point == nil, let hit = view.raycast(from: screenMid, allowing: .estimatedPlane, alignment: .any).first {
            let t = hit.worldTransform.columns.3
            point = SIMD3(t.x, t.y, t.z)
        }
        let cam = frame.camera.transform
        let pos = SIMD3(cam.columns.3.x, cam.columns.3.y, cam.columns.3.z)
        let fwd = -SIMD3(cam.columns.2.x, cam.columns.2.y, cam.columns.2.z)
        if point == nil, let d = centerDepth(frame) { point = pos + fwd * d }
        var c = point ?? pos + fwd * mode.fallbackDistance
        // The visible hit is the near surface; the subject's middle is a bit further in.
        let push: Float = mode == .object ? 0.05 : 0.8
        // (Pointing almost straight down, e.g. at a part lying on a bench, there is no level direction: push along the view.)
        let level = SIMD3<Float>(fwd.x, 0, fwd.z)
        c += (simd_length(level) > 0.3 ? simd_normalize(level) : simd_normalize(fwd)) * push
        coverage.setCenter(c)
        centerSet = true
        // Objects: lock exposure + white balance so colour doesn't shift photo to photo (cleaner texture).
        // Big equipment outdoors walks from sun to shade, so it stays automatic unless toggled.
        if mode == .object { setExposureLock(true) }
        placeMarker(at: c)
        // Photos already taken still count once the center exists.
        for f in frames {
            let m = f.camToWorld
            coverage.record(camera: SIMD3(m.columns.3.x, m.columns.3.y, m.columns.3.z),
                            forward: -SIMD3(m.columns.2.x, m.columns.2.y, m.columns.2.z))
        }
        fusion.setBounds(center: c)
        centerSetTime = CACurrentMediaTime()
        // Photos taken before the centre was set get their credit as soon as the surface exists.
        for v in photoViews {
            surface.update(snapshot: CoverageSurface.Snapshot(anchors: []), newPhoto: v, on: arView) { _ in }
        }
        refreshUI(pos: pos, force: true)
    }

    /// Locks or releases exposure and white balance on the camera ARKit is using.
    func setExposureLock(_ lock: Bool) {
        guard let dev = ARWorldTrackingConfiguration.configurableCaptureDeviceForPrimaryCamera else { return }
        do {
            try dev.lockForConfiguration()
            if lock {
                if dev.isExposureModeSupported(.locked) { dev.exposureMode = .locked }
                if dev.isWhiteBalanceModeSupported(.locked) { dev.whiteBalanceMode = .locked }
            } else {
                if dev.isExposureModeSupported(.continuousAutoExposure) { dev.exposureMode = .continuousAutoExposure }
                if dev.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) { dev.whiteBalanceMode = .continuousAutoWhiteBalance }
            }
            dev.unlockForConfiguration()
            exposureLocked = lock
        } catch {
            warning = "Couldn't change exposure lock."
        }
    }

    /// The world point the LiDAR sees at a screen position; nil if there is no solid reading there.
    private func lidarPoint(atScreen p: CGPoint, in view: ARView, frame: ARFrame) -> SIMD3<Float>? {
        guard let sd = frame.sceneDepth, view.bounds.width > 1, view.bounds.height > 1 else { return nil }
        let depth = sd.depthMap
        guard CVPixelBufferGetPixelFormatType(depth) == kCVPixelFormatType_DepthFloat32 else { return nil }
        // Screen position -> position in the camera picture (0...1): the inverse of how ARKit lays the picture on screen.
        let orientation = view.window?.windowScene?.interfaceOrientation ?? .portrait
        let toView = frame.displayTransform(for: orientation, viewportSize: view.bounds.size)
        let n = CGPoint(x: p.x / view.bounds.width, y: p.y / view.bounds.height).applying(toView.inverted())
        guard n.x > 0.03, n.x < 0.97, n.y > 0.03, n.y < 0.97 else { return nil }
        CVPixelBufferLockBaseAddress(depth, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(depth, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(depth) else { return nil }
        let w = CVPixelBufferGetWidth(depth), h = CVPixelBufferGetHeight(depth)
        let row = CVPixelBufferGetBytesPerRow(depth)
        guard w > 16, h > 16 else { return nil }
        let px = min(w - 4, max(3, Int(n.x * CGFloat(w)))), py = min(h - 4, max(3, Int(n.y * CGFloat(h))))
        var vals: [Float] = []
        for y in (py - 3)...(py + 3) {
            let line = (base + y * row).assumingMemoryBound(to: Float32.self)
            for x in (px - 3)...(px + 3) where line[x].isFinite && line[x] > 0.1 { vals.append(line[x]) }
        }
        guard vals.count >= 12 else { return nil }
        vals.sort()
        let d = vals[vals.count / 4]                 // towards the near side: the object, not what is behind it
        // Picture position -> ray in the camera -> world.
        let cam = frame.camera
        let res = cam.imageResolution
        let K = cam.intrinsics
        let u = Float(n.x) * Float(res.width), v = Float(n.y) * Float(res.height)
        let local = SIMD4<Float>((u - K[2][0]) / K[0][0] * d, -(v - K[2][1]) / K[1][1] * d, -d, 1)
        let world = cam.transform * local
        let point = SIMD3<Float>(world.x, world.y, world.z)
        // Use it only if it really lies under the finger when drawn back on screen.
        guard let back = view.project(point), hypot(back.x - p.x, back.y - p.y) < 44 else { return nil }
        return point
    }

    private func centerDepth(_ frame: ARFrame) -> Float? {
        guard let depth = frame.sceneDepth?.depthMap else { return nil }
        CVPixelBufferLockBaseAddress(depth, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(depth, .readOnly) }
        let w = CVPixelBufferGetWidth(depth), h = CVPixelBufferGetHeight(depth)
        guard let base = CVPixelBufferGetBaseAddress(depth) else { return nil }
        let row = CVPixelBufferGetBytesPerRow(depth)
        var vals: [Float] = []
        for y in (h / 2 - 4)...(h / 2 + 4) {
            let p = (base + y * row).assumingMemoryBound(to: Float32.self)
            for x in (w / 2 - 4)...(w / 2 + 4) where p[x].isFinite && p[x] > 0.1 { vals.append(p[x]) }
        }
        guard !vals.isEmpty else { return nil }
        vals.sort()
        return vals[vals.count / 2]
    }

    private func placeMarker(at c: SIMD3<Float>) {
        guard let view = arView else { return }
        if let old = centerAnchor { view.scene.removeAnchor(old) }
        let anchor = AnchorEntity(world: c)
        let r: Float = mode == .object ? 0.012 : 0.06
        let dot = ModelEntity(mesh: .generateSphere(radius: r),
                              materials: [UnlitMaterial(color: .systemPink)])
        anchor.addChild(dot)
        view.scene.addAnchor(anchor)
        centerAnchor = anchor
    }

    // MARK: per-frame

    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        let t = frame.timestamp
        let m = frame.camera.transform
        let pos = SIMD3(m.columns.3.x, m.columns.3.y, m.columns.3.z)
        let fwd = -SIMD3(m.columns.2.x, m.columns.2.y, m.columns.2.z)

        if let pp = prevPos, let pf = prevFwd, t > prevTime {
            let dt = Float(t - prevTime)
            let lin = simd_length(pos - pp) / dt
            let ang = acos(min(1, max(-1, simd_dot(simd_normalize(fwd), simd_normalize(pf))))) / dt
            linSpeed = 0.8 * linSpeed + 0.2 * lin                 // smoothed: one jittery frame doesn't block
            angSpeed = 0.8 * angSpeed + 0.2 * ang
        }
        prevPos = pos; prevFwd = fwd; prevTime = t

        if shouldShoot(frame: frame, pos: pos, fwd: fwd, time: t) {
            shoot(session: session, trigger: frame)
        }
        refreshUI(pos: pos, force: false, frame: frame)
        updateAttitude(frame: frame, pos: pos, fwd: fwd)
        switch frame.camera.trackingState {
        case .normal: lastTracking = "normal"
        case .limited(let r): lastTracking = "limited:\(r)"
        case .notAvailable: lastTracking = "none"
        }
        if liveToPC, t - lastDebug > 1.5 {
            lastDebug = t
            sendDebug(frame: frame, pos: pos)
        }
        // Fuse this frame's LiDAR depth into our own fine mesh (~10 per second, only while tracking is solid
        // and the phone isn't swinging fast, so smeared frames never get baked in).
        if centerSet, t - lastIntegrate > 0.09, linSpeed < 1.0, angSpeed < 1.2,
           case .normal = frame.camera.trackingState {
            lastIntegrate = t
            fusion.integrate(frame)
        }
        if centerSet, t - lastSurfaceRefresh > liveInterval {
            lastSurfaceRefresh = t
            refreshLiveMesh(frame: frame)
        }
    }

    /// Pulls the current fused mesh and repaints coverage on it. Falls back to ARKit's mesh only if
    /// the fusion has produced nothing after a couple of seconds.
    private func refreshLiveMesh(frame: ARFrame) {
        fusion.extract(final: false) { [weak self] mesh in
            guard let self = self else { return }
            if let m = mesh, m.triangleCount >= 100 {
                self.fusedTriangles = m.triangleCount
                self.arkitFallback = false
                self.liveInterval = 1.2 + Double(m.triangleCount) / 150_000      // big scenes refresh less often
                let snap = CoverageSurface.Snapshot(anchors: [(id: self.fusedID, pos: m.positions, nrm: m.normals, faces: m.indices)])
                self.fusedSnapshot = snap
                guard self.paintOn else { return }
                self.surface.update(snapshot: snap, newPhoto: nil, on: self.arView) { [weak self] pct in
                    self?.surfacePercent = pct
                }
            } else if self.fusedSnapshot == nil, CACurrentMediaTime() - self.centerSetTime > 4 {
                self.arkitFallback = true
                if self.paintOn { self.repaintSurface(frame: self.arView?.session.currentFrame, photo: nil) }
            }
        }
    }

    private func sendDebug(frame: ARFrame, pos: SIMD3<Float>) {
        let st = surface.lastStats
        var s: [String: Any] = [
            "mode": mode.rawValue, "photos": photoCount, "blurry": rejectedBlurry,
            "ring": coverage.score, "surface": surfacePercent ?? -1, "centerSet": centerSet,
            "tracking": lastTracking, "guidance": guidance,
            "meshAnchors": frame.anchors.filter { $0 is ARMeshAnchor }.count,
            "facesSeen": st.facesSeen, "facesKept": st.facesKept, "facesSkippedClass": st.facesSkippedClass,
            "facesFar": st.facesFar, "exposureLocked": exposureLocked, "still": stillResolution,
            "fusionFrames": fusion.frames, "fusionBlocks": fusion.blocks, "fusionTris": fusedTriangles,
            "fusionAspectSkip": fusion.skippedAspect, "usingFusion": fusedSnapshot != nil,
            "linSpeed": linSpeed, "angSpeed": angSpeed, "hot": DeviceProfile.isHot,
            "light": frame.lightEstimate?.ambientIntensity ?? -1,
            "rollDeg": attitude.rollDeg ?? 999, "elevationDeg": attitude.elevationDeg ?? 999
        ]
        if let c = coverage.center { s["distance"] = simd_distance(c, pos) }
        debugLink.send(view: arView, stats: s)
    }

    /// Re-colours the subject's mesh; with a photo, first credits what that photo saw.
    private func repaintSurface(frame: ARFrame?, photo: CoverageSurface.PhotoView?) {
        if let snap = fusedSnapshot {
            surface.update(snapshot: snap, newPhoto: photo, on: arView) { [weak self] pct in self?.surfacePercent = pct }
            return
        }
        guard arkitFallback else {
            // Fused surface not ready yet: just remember the photo; it is credited once the surface exists.
            if let p = photo { surface.update(snapshot: CoverageSurface.Snapshot(anchors: []), newPhoto: p, on: arView) { _ in } }
            return
        }
        guard let c = coverage.center, let f = frame ?? arView?.session.currentFrame else { return }
        let meshes = f.anchors.compactMap { $0 as? ARMeshAnchor }
        guard !meshes.isEmpty else { return }
        let snap = surface.snapshot(meshes, center: c)
        surface.update(snapshot: snap, newPhoto: photo, on: arView) { [weak self] pct in
            self?.surfacePercent = pct
        }
    }

    /// ~20 Hz: phone roll, where the subject center sits on screen, and camera elevation.
    private func updateAttitude(frame: ARFrame, pos: SIMD3<Float>, fwd: SIMD3<Float>) {
        let now = CACurrentMediaTime()
        guard now - lastAttitudeUpdate > 0.05 else { return }
        lastAttitudeUpdate = now
        let m = frame.camera.transform
        // ARKit's camera axes follow the landscape sensor. Held in portrait, screen-up = camera -x and screen-right = camera +y.
        let camX = SIMD3(m.columns.0.x, m.columns.0.y, m.columns.0.z)
        let camY = SIMD3(m.columns.1.x, m.columns.1.y, m.columns.1.z)
        let worldUp = SIMD3<Float>(0, 1, 0)
        var a = Attitude()
        if abs(simd_dot(simd_normalize(fwd), worldUp)) < 0.9 {
            let right = simd_dot(worldUp, camY)        // world-up as seen on screen
            let up = simd_dot(worldUp, -camX)
            a.rollDeg = Double(atan2(right, up) * 180 / .pi)
        }
        if let c = coverage.center, let view = arView, simd_dot(c - pos, fwd) > 0 {
            a.aimPoint = view.project(c)
        }
        a.elevationDeg = coverage.elevation(camera: pos).map(Double.init)
        a.pass = coverage.currentPass
        if a != attitude { attitude = a }
    }

    func requestManualShot() { manualRequested = true }

    private func shouldShoot(frame: ARFrame, pos: SIMD3<Float>, fwd: SIMD3<Float>, time: TimeInterval) -> Bool {
        guard !captureInFlight, pendingCount() < 3 else { return false }
        guard case .normal = frame.camera.trackingState else { return false }
        if DeviceProfile.isHot { return false }
        if manualRequested { manualRequested = false; return true }
        guard autoShutter, time - lastShotTime > 0.35 else { return false }
        guard linSpeed < mode.maxLinearSpeed, angSpeed < mode.maxAngularSpeed else { return false }
        if let light = frame.lightEstimate, light.ambientIntensity < 120 { return false }
        guard let lp = lastShotPos, let lf = lastShotFwd else { return true }
        let moved = simd_length(pos - lp)
        let turned = acos(min(1, max(-1, simd_dot(simd_normalize(fwd), simd_normalize(lf)))))
        return moved >= mode.minMove || turned >= mode.minTurn
    }

    private func pendingCount() -> Int { lock.lock(); defer { lock.unlock() }; return pendingWrites }

    private func shoot(session: ARSession, trigger: ARFrame) {
        captureInFlight = true
        // LiDAR depth from the triggering frame (the still is taken within a few ms of it).
        let depth = copyDepth(trigger)
        session.captureHighResolutionFrame { [weak self] hiFrame, error in
            guard let self = self else { return }
            let frame = hiFrame ?? (error != nil ? session.currentFrame : nil)
            DispatchQueue.main.async { self.captureInFlight = false }
            guard let f = frame else { return }
            self.store(frame: f, depth: depth)
        }
    }

    private func copyDepth(_ frame: ARFrame) -> (d: [Float], c: [UInt8], w: Int, h: Int)? {
        guard let sd = frame.sceneDepth else { return nil }
        let dm = sd.depthMap
        CVPixelBufferLockBaseAddress(dm, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(dm, .readOnly) }
        let w = CVPixelBufferGetWidth(dm), h = CVPixelBufferGetHeight(dm)
        guard let base = CVPixelBufferGetBaseAddress(dm) else { return nil }
        let row = CVPixelBufferGetBytesPerRow(dm)
        var d = [Float](repeating: 0, count: w * h)
        for y in 0..<h {
            let p = (base + y * row).assumingMemoryBound(to: Float32.self)
            for x in 0..<w { d[y * w + x] = p[x] }
        }
        var c: [UInt8] = []
        if let cm = sd.confidenceMap {
            CVPixelBufferLockBaseAddress(cm, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(cm, .readOnly) }
            if let cb = CVPixelBufferGetBaseAddress(cm) {
                let cr = CVPixelBufferGetBytesPerRow(cm)
                c = [UInt8](repeating: 0, count: w * h)
                for y in 0..<h {
                    let p = (cb + y * cr).assumingMemoryBound(to: UInt8.self)
                    for x in 0..<w { c[y * w + x] = p[x] }
                }
            }
        }
        return (d, c, w, h)
    }

    private func store(frame: ARFrame, depth: (d: [Float], c: [UInt8], w: Int, h: Int)?) {
        let pixels = frame.capturedImage
        let cam = frame.camera
        let size = cam.imageResolution
        let K = cam.intrinsics
        let transform = cam.transform
        lock.lock(); pendingWrites += 1; lock.unlock()

        writeQueue.async { [weak self] in
            guard let self = self else { return }
            defer { self.lock.lock(); self.pendingWrites -= 1; self.lock.unlock() }

            // Reject blurry stills: compare sharpness against this scan's own recent photos.
            let sharp = Self.sharpness(pixels)
            let history = DispatchQueue.main.sync { self.sharpHistory }
            if history.count >= 5 {
                let median = history.sorted()[history.count / 2]
                if sharp < 0.5 * median {
                    DispatchQueue.main.async { self.rejectedBlurry += 1 }
                    return
                }
            }

            let index = DispatchQueue.main.sync { self.frames.count + 1 }
            let name = String(format: "IMG_%04d", index)
            let imageURL = self.folder.appendingPathComponent("images/\(name).jpg")
            let fx = K[0][0], fy = K[1][1], cx = K[2][0], cy = K[2][1]
            guard self.writeJPEG(pixels, to: imageURL, fx: Double(fx), width: Double(size.width), height: Double(size.height)) else {
                DispatchQueue.main.async { self.warning = "Couldn't save a photo — is the phone storage full?" }
                return
            }
            var kf = Keyframe(index: index, name: name, imageURL: imageURL, camToWorld: transform,
                              fx: fx, fy: fy, cx: cx, cy: cy,
                              width: Int(size.width), height: Int(size.height),
                              depth: [], confidence: [], depthW: 0, depthH: 0)
            if let dep = depth {
                let dData = dep.d.withUnsafeBufferPointer { Data(buffer: $0) }
                try? dData.write(to: self.folder.appendingPathComponent("depth/\(name).bin"))
                if !dep.c.isEmpty {
                    try? Data(dep.c).write(to: self.folder.appendingPathComponent("conf/\(name).bin"))
                }
                kf.depthW = dep.w; kf.depthH = dep.h
                kf.depth = [0]                    // marker only: the manifest just needs to know depth exists
                kf.confidence = dep.c.isEmpty ? [] : [0]
            }
            DispatchQueue.main.async {
                self.frames.append(kf)
                self.sharpHistory.append(sharp)
                if self.sharpHistory.count > 20 { self.sharpHistory.removeFirst() }
                self.photoCount = self.frames.count
                self.stillResolution = "\(Int(size.width))×\(Int(size.height))"
                self.lastShotPos = SIMD3(transform.columns.3.x, transform.columns.3.y, transform.columns.3.z)
                self.lastShotFwd = -SIMD3(transform.columns.2.x, transform.columns.2.y, transform.columns.2.z)
                self.lastShotTime = frame.timestamp
                self.coverage.record(camera: self.lastShotPos!, forward: self.lastShotFwd!)
                let view = CoverageSurface.PhotoView(
                    camToWorld: transform, fx: fx, fy: fy, cx: cx, cy: cy,
                    width: Float(size.width), height: Float(size.height),
                    depth: depth?.d ?? [], depthW: depth?.w ?? 0, depthH: depth?.h ?? 0)
                self.photoViews.append(view)
                if self.centerSet { self.repaintSurface(frame: nil, photo: view) }
                self.flash = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { self.flash = false }
                if self.frames.count % 10 == 0 { self.saveManifest() }
            }
        }
    }

    /// Variance of a Laplacian over the central part of the luma plane. Higher = sharper.
    static func sharpness(_ pb: CVPixelBuffer) -> Double {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard CVPixelBufferGetPlaneCount(pb) >= 1, let base = CVPixelBufferGetBaseAddressOfPlane(pb, 0) else { return 0 }
        let w = CVPixelBufferGetWidthOfPlane(pb, 0), h = CVPixelBufferGetHeightOfPlane(pb, 0)
        let row = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
        let p = base.assumingMemoryBound(to: UInt8.self)
        let win = min(900, min(w, h) - 4)
        let x0 = (w - win) / 2, y0 = (h - win) / 2
        var sum = 0.0, sumSq = 0.0, n = 0.0
        var y = y0 + 1
        while y < y0 + win - 1 {
            var x = x0 + 1
            while x < x0 + win - 1 {
                let c = Int(p[y * row + x])
                let lap = Int(p[(y - 1) * row + x]) + Int(p[(y + 1) * row + x]) + Int(p[y * row + x - 1]) + Int(p[y * row + x + 1]) - 4 * c
                let v = Double(lap)
                sum += v; sumSq += v * v; n += 1
                x += 2
            }
            y += 2
        }
        guard n > 0 else { return 0 }
        let mean = sum / n
        return sumSq / n - mean * mean
    }

    private func writeJPEG(_ pb: CVPixelBuffer, to url: URL, fx: Double, width: Double, height: Double) -> Bool {
        let image = CIImage(cvPixelBuffer: pb)
        guard let cg = ciContext.createCGImage(image, from: image.extent),
              let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)
        else { return false }
        // 35 mm-equivalent focal length (diagonal rule) lets RealityScan start from the right lens.
        let diag = (width * width + height * height).squareRoot()
        let f35 = Int((fx * 43.2666 / diag).rounded())
        let props: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: 0.93,
            kCGImagePropertyOrientation: 1,
            kCGImagePropertyExifDictionary: [
                kCGImagePropertyExifFocalLenIn35mmFilm: f35,
                kCGImagePropertyExifPixelXDimension: Int(width),
                kCGImagePropertyExifPixelYDimension: Int(height)
            ] as [CFString: Any],
            kCGImagePropertyTIFFDictionary: [
                kCGImagePropertyTIFFMake: "Apple",
                kCGImagePropertyTIFFModel: "\(DeviceProfile.modelIdentifier) LiDAR Scan"
            ] as [CFString: Any]
        ]
        CGImageDestinationAddImage(dest, cg, props as CFDictionary)
        return CGImageDestinationFinalize(dest)
    }

    // MARK: UI refresh

    private func refreshUI(pos: SIMD3<Float>, force: Bool, frame: ARFrame? = nil) {
        let now = CACurrentMediaTime()
        guard force || now - lastUIUpdate > 0.2 else { return }
        lastUIUpdate = now
        let loc = coverage.locate(camera: pos)
        cameraSector = loc?.sector
        cameraBand = loc?.band
        var g = coverage.guidance(camera: pos)
        if let f = frame {
            switch f.camera.trackingState {
            case .limited(.excessiveMotion): g = "Slow down — moving too fast for sharp photos."
            case .limited(.insufficientFeatures): g = "Not enough detail in view — include more of the scene."
            case .limited(.initializing), .limited(.relocalizing): g = "Hold steady, tracking is starting…"
            case .notAvailable: g = "Tracking lost — point back at where you were."
            default: break
            }
            if let l = f.lightEstimate, l.ambientIntensity < 120 { g = "Too dark — add light or step out of shadow." }
        }
        if let sp = surfacePercent, centerSet, coverage.filled(.level) >= CoverageMap.sectors - 2, sp < 0.85,
           g.hasPrefix("Next pass") || g.hasPrefix("Coverage done") {
            g = "Aim at the RED patches — those spots have no photos yet (\(Int(sp * 100))% done)."
        }
        if DeviceProfile.isHot { g = "Phone is hot — photos paused until it cools." }
        if centerSet, let d = loc?.distance, mode == .object {
            if d > 1.6 { g = "Move closer — about one arm's length away." }
            else if d < 0.18 { g = "Too close — back up a little." }
        }
        if linSpeed > mode.maxLinearSpeed * 1.3 { g = "Slow down — walk slower for sharp photos." }
        if guidance != g { guidance = g }
    }

    // MARK: finish

    func saveManifest() {
        let snapshot = frames
        let folder = self.folder
        writeQueue.async {
            try? KeyframeRecorder.writeManifest(snapshot, to: folder)
        }
        writeInfo(finished: false)
    }

    /// Waits for in-flight photos, writes the manifest, stops the camera, then builds the model in the background.
    func finish(completion: @escaping (URL) -> Void) {
        // Final model: our fused mesh; ARKit's mesh only if the fusion has nothing usable.
        let anchors = arView?.session.currentFrame?.anchors.compactMap { $0 as? ARMeshAnchor } ?? []
        let folder = self.folder, mode = self.mode, center = coverage.center
        let fusion = self.fusion
        if center != nil { ScanPreviewBuilder.begin(folder) }
        let hold = BackgroundHold("Finish scan")
        pause()
        // Give a still that is mid-capture time to arrive, then flush the write queue behind it.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [self] in
          writeQueue.async {
            // Let pending writes land (they were queued before this block).
            DispatchQueue.main.async {
                let keyframes = self.frames
                try? KeyframeRecorder.writeManifest(keyframes, to: self.folder)
                self.writeInfo(finished: true)
                if center != nil {
                    // LiDAR mesh, then fine surface detail and colour from the photos (PhotoDetail).
                    fusion.extractFinal(keyframes: keyframes,
                                        progress: { p, s in ScanPreviewBuilder.step(folder, p, s) }) { lidar, fine, report in
                        if let m = lidar, m.triangleCount >= 1500 {
                            ScanPreviewBuilder.saveFused(lidar: m, fine: fine, report: report, keyframes: keyframes,
                                                         folder: folder, depthFrames: fusion.frames, voxel: fusion.voxel,
                                                         done: { hold.end() })
                        } else if let c = center, !anchors.isEmpty, !keyframes.isEmpty {
                            ScanPreviewBuilder.start(anchors: anchors, center: c, mode: mode, keyframes: keyframes, folder: folder)
                            DispatchQueue.main.asyncAfter(deadline: .now() + 25) { hold.end() }
                        } else {
                            ScanPreviewBuilder.fail(folder, "no LiDAR surface was captured near the subject. Tap the object itself when starting, and stay within about 1 m for parts")
                            hold.end()
                        }
                    }
                } else {
                    hold.end()
                }
                completion(self.folder)
            }
          }
        }
    }

    private func writeInfo(finished: Bool) {
        let info = ScanInfo(mode: mode, created: created, photos: frames.count,
                            coverage: coverage.score, finished: finished,
                            rejectedBlurry: rejectedBlurry, appVersion: ScanInfo.currentVersion,
                            surfaceCoverage: surfacePercent)
        try? info.write(to: folder)
    }
}
