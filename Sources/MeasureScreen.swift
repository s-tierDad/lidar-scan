import SwiftUI
import ARKit
import RealityKit
import simd

/// Tape measure on the LiDAR. Each point is the median of ~12 frames of depth at the reticle
/// (outliers dropped), and every length shows its measured spread as ± so you know how far to trust it.
final class MeasureController: NSObject, ObservableObject, ARSessionDelegate {
    /// A measured point. Its position is pinned to an ARKit anchor (so it follows ARKit's map corrections)
    /// and keeps getting re-measured whenever it's in view: every new viewing angle is fused in with
    /// inverse-variance weighting, so walking around makes it more accurate instead of moving it.
    struct MPoint {
        var anchor: ARAnchor
        var offset: SIMD3<Float>             // fused correction relative to the anchor
        var variance: Float                  // m^2
        var views: Int
        var p: SIMD3<Float> { SIMD3(anchor.transform.columns.3.x, anchor.transform.columns.3.y, anchor.transform.columns.3.z) + offset }
        var sigma: Float { sqrt(variance) }
    }

    @Published var points: [MPoint] = []
    @Published var live: SIMD3<Float>?            // where the reticle hits right now
    @Published var liveRange: Float?
    @Published var placing = false
    @Published var metric = UserDefaults.standard.object(forKey: "measure.metric") as? Bool ?? true {
        didSet { UserDefaults.standard.set(metric, forKey: "measure.metric") }
    }
    @Published var screenLabels: [(CGPoint, String)] = []
    @Published var status = "Point the reticle at the first spot"

    weak var arView: ARView?
    private let root = AnchorEntity(world: .zero)
    private var samples: [SIMD3<Float>] = []
    private var placingFrames = 0
    private var lastUI: TimeInterval = 0
    private var liveLine: ModelEntity?
    private var smoothed: SIMD3<Float>?
    private var lastFuse: TimeInterval = 0
    private var movedSinceDraw: Float = 0
    private var lastDraw: TimeInterval = 0
    @Published var snapped = false

    func start(_ v: ARView) {
        arView = v
        let c = ARWorldTrackingConfiguration()
        if ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) { c.frameSemantics.insert(.sceneDepth) }
        if ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh) { c.sceneReconstruction = .mesh }
        c.planeDetection = [.horizontal, .vertical]
        v.session.delegate = self
        v.session.run(c)
        v.scene.addAnchor(root)
    }

    // MARK: per frame

    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        let hit = stabilize(target(frame), frame: frame)
        if frame.timestamp - lastFuse > 1.0 / 15, !points.isEmpty {
            lastFuse = frame.timestamp
            reobserve(frame)
        }
        if placing {
            placingFrames += 1
            if let h = hit { samples.append(h) }
            if samples.count >= 12 { finishPlacing() }
            else if placingFrames > 45 {                       // ~0.75 s without enough good readings
                if samples.count >= 4 { finishPlacing() } else { placing = false; status = "Couldn't get a steady reading — try again closer" }
            }
        }
        let now = frame.timestamp
        guard now - lastUI > 1.0 / 20 else { return }
        lastUI = now
        live = hit
        let cam = frame.camera.transform.columns.3
        liveRange = hit.map { simd_distance($0, SIMD3(cam.x, cam.y, cam.z)) }
        if case .limited = frame.camera.trackingState { status = "Move the phone slowly so tracking can lock" }
        else if hit == nil { status = "Too far or no surface — get within ~5 m" }
        else if points.isEmpty { status = "Tap + to drop the first point" }
        else { status = "Tap + to drop the next point" }
        updateLiveLine()
        updateLabels()
    }

    /// Live reticle: light temporal smoothing (snaps through on a real jump to a new surface),
    /// and snaps onto an existing point when the reticle is over it, so shapes close exactly.
    private func stabilize(_ raw: SIMD3<Float>?, frame: ARFrame) -> SIMD3<Float>? {
        snapped = false
        if let v = arView {
            let mid = CGPoint(x: v.bounds.midX, y: v.bounds.midY)
            for pt in points {
                if let s = v.project(pt.p), hypot(s.x - mid.x, s.y - mid.y) < 22 { snapped = true; smoothed = pt.p; return pt.p }
            }
        }
        guard let r = raw else { smoothed = nil; return nil }
        if let s = smoothed, simd_distance(s, r) < 0.04 { smoothed = s + (r - s) * 0.35 } else { smoothed = r }
        return smoothed
    }

    /// Re-measures every placed point that is in view: project it into the depth map, read the LiDAR there,
    /// turn that pixel back into a 3-D point and fuse it if it agrees (same surface, not something in front).
    private func reobserve(_ frame: ARFrame) {
        guard let sd = frame.sceneDepth else { return }
        let dm = sd.depthMap
        CVPixelBufferLockBaseAddress(dm, .readOnly); defer { CVPixelBufferUnlockBaseAddress(dm, .readOnly) }
        let cm = sd.confidenceMap
        if let cm = cm { CVPixelBufferLockBaseAddress(cm, .readOnly) }
        defer { if let cm = cm { CVPixelBufferUnlockBaseAddress(cm, .readOnly) } }
        guard let db = CVPixelBufferGetBaseAddress(dm) else { return }
        let dw = CVPixelBufferGetWidth(dm), dh = CVPixelBufferGetHeight(dm), drow = CVPixelBufferGetBytesPerRow(dm)
        let cb = cm.flatMap { CVPixelBufferGetBaseAddress($0) }, crow = cm.map { CVPixelBufferGetBytesPerRow($0) } ?? 0
        let cam = frame.camera
        let img = cam.imageResolution
        let sx = Float(dw) / Float(img.width), sy = Float(dh) / Float(img.height)
        let K = cam.intrinsics
        let fx = K[0][0] * sx, fy = K[1][1] * sy, cx = K[2][0] * sx, cy = K[2][1] * sy
        let c2w = cam.transform, w2c = c2w.inverse
        for i in points.indices {
            let p = points[i].p
            let c = w2c * SIMD4<Float>(p.x, p.y, p.z, 1)
            let z = -c.z
            guard z > 0.1, z < 5.0 else { continue }
            let u = fx * c.x / z + cx, v = fy * -c.y / z + cy
            // only the central part of the view: depth is best there and lens edges are less reliable
            guard u > Float(dw) * 0.15, u < Float(dw) * 0.85, v > Float(dh) * 0.15, v < Float(dh) * 0.85 else { continue }
            var vals: [Float] = []
            let ui = Int(u), vi = Int(v)
            for yy in (vi - 1)...(vi + 1) {
                let dp = (db + yy * drow).assumingMemoryBound(to: Float32.self)
                for xx in (ui - 1)...(ui + 1) {
                    if let cb = cb, (cb + yy * crow).assumingMemoryBound(to: UInt8.self)[xx] < 2 { continue }
                    if dp[xx] > 0.1 { vals.append(dp[xx]) }
                }
            }
            guard vals.count >= 5 else { continue }
            vals.sort()
            let d = vals[vals.count / 2]
            // pixel -> camera ray -> world point at the measured depth
            let xc = (u - cx) / fx * d, yc = -(v - cy) / fy * d
            let q4 = c2w * SIMD4<Float>(xc, yc, -d, 1)
            let q = SIMD3(q4.x, q4.y, q4.z)
            let obsVar = pow(0.003 + 0.006 * d, 2)
            let gate = 0.03 + 3 * points[i].sigma
            guard simd_distance(q, p) < gate else { continue }      // occluded or a different surface
            let k = points[i].variance / (points[i].variance + obsVar)
            points[i].offset += (q - p) * k
            points[i].variance = max(points[i].variance * (1 - k), 0.0015 * 0.0015)
            points[i].views += 1
            movedSinceDraw = max(movedSinceDraw, simd_length((q - p) * k))
        }
        // Redraw the 3-D markers only when a point really moved (and at most ~4 times a second):
        // rebuilding every entity 15 times a second made the lines shimmer and wasted battery.
        if movedSinceDraw > 0.0003, frame.timestamp - lastDraw > 0.25 {
            movedSinceDraw = 0
            lastDraw = frame.timestamp
            rebuild()
        }
    }

    /// Reticle hit: LiDAR depth at screen centre (5×5 median, confident pixels only), then mesh/plane ray-cast.
    private func target(_ frame: ARFrame) -> SIMD3<Float>? {
        let m = frame.camera.transform
        let pos = SIMD3(m.columns.3.x, m.columns.3.y, m.columns.3.z)
        let fwd = -SIMD3(m.columns.2.x, m.columns.2.y, m.columns.2.z)
        if let sd = frame.sceneDepth {
            let d = sd.depthMap, cf = sd.confidenceMap
            CVPixelBufferLockBaseAddress(d, .readOnly); defer { CVPixelBufferUnlockBaseAddress(d, .readOnly) }
            if let cf = cf { CVPixelBufferLockBaseAddress(cf, .readOnly) }
            defer { if let cf = cf { CVPixelBufferUnlockBaseAddress(cf, .readOnly) } }
            let w = CVPixelBufferGetWidth(d), h = CVPixelBufferGetHeight(d)
            if let db = CVPixelBufferGetBaseAddress(d) {
                let row = CVPixelBufferGetBytesPerRow(d)
                let cb = cf.flatMap { CVPixelBufferGetBaseAddress($0) }
                let crow = cf.map { CVPixelBufferGetBytesPerRow($0) } ?? 0
                var vals: [Float] = []
                for y in (h / 2 - 2)...(h / 2 + 2) {
                    let p = (db + y * row).assumingMemoryBound(to: Float32.self)
                    for x in (w / 2 - 2)...(w / 2 + 2) {
                        if let cb = cb, (cb + y * crow).assumingMemoryBound(to: UInt8.self)[x] < 2 { continue }
                        if p[x] > 0.1 && p[x] < 5.5 { vals.append(p[x]) }
                    }
                }
                if vals.count >= 5 {
                    vals.sort()
                    return pos + fwd * vals[vals.count / 2]     // centre pixel lies on the optical axis
                }
            }
        }
        if let v = arView, let r = v.raycast(from: CGPoint(x: v.bounds.midX, y: v.bounds.midY),
                                             allowing: .estimatedPlane, alignment: .any).first {
            let t = r.worldTransform.columns.3
            return SIMD3(t.x, t.y, t.z)
        }
        return nil
    }

    // MARK: actions

    func addPoint() {
        guard !placing else { return }
        samples = []
        placingFrames = 0
        placing = true
        status = "Hold steady…"
    }

    private func finishPlacing() {
        placing = false
        // per-axis median, then spread of the samples that agree with it
        func med(_ a: [Float]) -> Float { let s = a.sorted(); return s[s.count / 2] }
        let m = SIMD3(med(samples.map(\.x)), med(samples.map(\.y)), med(samples.map(\.z)))
        let keep = samples.filter { simd_distance($0, m) < 0.03 }
        let use = keep.count >= 6 ? keep : samples
        let mean = use.reduce(SIMD3<Float>(repeating: 0), +) / Float(use.count)
        let spread = use.map { simd_distance_squared($0, mean) }.reduce(0, +) / Float(use.count)
        var t = matrix_identity_float4x4
        t.columns.3 = SIMD4(mean.x, mean.y, mean.z, 1)
        let anchor = ARAnchor(name: "measure", transform: t)
        arView?.session.add(anchor: anchor)
        // standard error of the mean, floored by the sensor's own noise at this range
        let range = arView.map { simd_distance(mean, $0.cameraTransform.translation) } ?? 1
        let variance = max(spread / Float(use.count), pow(0.003 + 0.006 * range, 2))
        points.append(MPoint(anchor: anchor, offset: .zero, variance: variance, views: 1))
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        rebuild()
    }

    func undo() {
        guard let last = points.popLast() else { return }
        arView?.session.remove(anchor: last.anchor)
        rebuild()
    }
    func clear() {
        points.forEach { arView?.session.remove(anchor: $0.anchor) }
        points.removeAll()
        rebuild()
    }

    /// ARKit refines anchors as its map improves: pick up the corrected transforms.
    func session(_ session: ARSession, didUpdate anchors: [ARAnchor]) {
        var changed = false
        for a in anchors where a.name == "measure" {
            if let i = points.firstIndex(where: { $0.anchor.identifier == a.identifier }) { points[i].anchor = a; changed = true }
        }
        if changed { rebuild() }
    }

    // MARK: text

    func format(_ m: Float) -> String {
        if metric { return m < 1 ? String(format: "%.1f cm", m * 100) : String(format: "%.3f m", m) }
        let inches = m / 0.0254
        let ft = Int(inches / 12), inch = inches - Float(ft * 12)
        return ft > 0 ? String(format: "%d' %.1f\"", ft, inch) : String(format: "%.2f\"", inches)
    }

    var total: Float {
        guard points.count > 1 else { return 0 }
        return (1..<points.count).reduce(0) { $0 + simd_distance(points[$1 - 1].p, points[$1].p) }
    }

    /// ± for a segment: both points' spread + a small range-dependent LiDAR term.
    func error(_ a: MPoint, _ b: MPoint, range: Float) -> Float {
        2 * sqrt(a.variance + b.variance)          // ~95% band
    }

    // MARK: AR drawing

    private func rebuild() {
        root.children.removeAll()
        liveLine = nil
        for (i, pt) in points.enumerated() {
            let dot = ModelEntity(mesh: .generateSphere(radius: 0.006), materials: [UnlitMaterial(color: .white)])
            dot.position = pt.p
            root.addChild(dot)
            if i > 0 { root.addChild(segment(points[i - 1].p, pt.p, color: .systemYellow)) }
        }
        updateLabels()
    }

    private func segment(_ a: SIMD3<Float>, _ b: SIMD3<Float>, color: UIColor) -> ModelEntity {
        let len = max(simd_distance(a, b), 0.0001)
        let e = ModelEntity(mesh: .generateBox(size: SIMD3(0.003, 0.003, len)), materials: [UnlitMaterial(color: color)])
        e.position = (a + b) / 2
        e.look(at: b, from: e.position, relativeTo: nil)
        return e
    }

    private func updateLiveLine() {
        liveLine?.removeFromParent()
        liveLine = nil
        guard let last = points.last?.p, let l = live, simd_distance(last, l) > 0.002 else { return }
        let e = segment(last, l, color: UIColor.white.withAlphaComponent(0.8))
        root.addChild(e)
        liveLine = e
    }

    private func updateLabels() {
        guard let v = arView else { return }
        var out: [(CGPoint, String)] = []
        let cam = v.cameraTransform.translation
        for i in stride(from: 1, to: points.count, by: 1) {
            let a = points[i - 1], b = points[i]
            let mid = (a.p + b.p) / 2
            if let s = v.project(mid) {
                let d = simd_distance(a.p, b.p)
                out.append((s, "\(format(d))  ±\(format(error(a, b, range: simd_distance(mid, cam))))"))
            }
        }
        if let last = points.last, let l = live, let s = v.project((last.p + l) / 2) {
            out.append((s, format(simd_distance(last.p, l))))
        }
        screenLabels = out
    }
}

struct MeasureScreen: View {
    let onClose: () -> Void
    @StateObject private var m = MeasureController()

    var body: some View {
        ZStack {
            MeasureARView(m: m).ignoresSafeArea()
            // distance labels pinned to the segments
            GeometryReader { _ in
                ForEach(Array(m.screenLabels.enumerated()), id: \.offset) { _, l in
                    Text(l.1).font(.system(size: 14, weight: .heavy, design: .monospaced))
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(.black.opacity(0.7), in: Capsule())
                        .foregroundStyle(.yellow)
                        .position(l.0)
                }
            }
            .ignoresSafeArea()
            .allowsHitTesting(false)

            // reticle
            ZStack {
                Circle().stroke(m.placing ? Color.orange : (m.snapped ? Color.green : Color.white), lineWidth: m.snapped ? 3 : 2)
                    .frame(width: m.snapped ? 44 : 34, height: m.snapped ? 44 : 34)
                Circle().fill(m.live == nil ? Color.red : Color.white).frame(width: 5, height: 5)
            }
            .allowsHitTesting(false)

            VStack {
                HStack {
                    Button(action: onClose) {
                        Image(systemName: "chevron.left").font(.headline).frame(width: 40, height: 40)
                            .background(.black.opacity(0.5), in: Circle())
                    }
                    Spacer()
                    VStack(spacing: 2) {
                        Text(m.points.count > 1 ? "TOTAL \(m.format(m.total))" : "MEASURE")
                            .font(.system(.headline, design: .monospaced).weight(.heavy))
                        Text(m.liveRange.map { "range \(m.format($0))" } ?? "no surface")
                            .font(.system(size: 11, weight: .semibold, design: .monospaced)).opacity(0.8)
                    }
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .background(.black.opacity(0.5), in: Capsule())
                    Spacer()
                    Button { m.metric.toggle() } label: {
                        Text(m.metric ? "m" : "ft").font(.headline.monospaced()).frame(width: 40, height: 40)
                            .background(.black.opacity(0.5), in: Circle())
                    }
                }
                .padding(.horizontal).padding(.top, 8)

                Text(m.status).font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .background(.ultraThinMaterial, in: Capsule())
                    .padding(.top, 8)
                Spacer()
                HStack(spacing: 28) {
                    Button { m.undo() } label: { Image(systemName: "arrow.uturn.backward").font(.title2).frame(width: 56, height: 56).background(.black.opacity(0.5), in: Circle()) }
                        .disabled(m.points.isEmpty)
                    Button { m.addPoint() } label: {
                        Image(systemName: "plus").font(.system(size: 34, weight: .bold))
                            .frame(width: 80, height: 80)
                            .background(m.live == nil ? Color.gray : Color.yellow, in: Circle())
                            .foregroundStyle(.black)
                    }
                    .disabled(m.live == nil || m.placing)
                    Button { m.clear() } label: { Image(systemName: "trash").font(.title2).frame(width: 56, height: 56).background(.black.opacity(0.5), in: Circle()) }
                        .disabled(m.points.isEmpty)
                }
                .padding(.bottom, 30)
            }
            .foregroundStyle(.white)
        }
        .statusBarHidden()
        .onDisappear { m.arView?.session.pause() }
    }
}

private struct MeasureARView: UIViewRepresentable {
    let m: MeasureController
    func makeUIView(context: Context) -> ARView {
        let v = ARView(frame: .zero, cameraMode: .ar, automaticallyConfigureSession: false)
        m.start(v)
        return v
    }
    func updateUIView(_ uiView: ARView, context: Context) {}
}
