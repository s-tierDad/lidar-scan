import ARKit
import CoreImage
import ImageIO
import simd

/// One camera photo (on disk) plus everything needed to project into it later.
struct Keyframe {
    var index: Int
    var name: String            // "frame_00001"
    var imageURL: URL
    var camToWorld: simd_float4x4   // ARKit camera -> world (OpenGL-style camera: x right, y up, -z forward)
    var fx: Float
    var fy: Float
    var cx: Float
    var cy: Float
    var width: Int
    var height: Int
    var depth: [Float]          // LiDAR scene depth (metres, z-depth), may be empty
    var confidence: [UInt8]
    var depthW: Int
    var depthH: Int
}

/// Collects well-spaced, sharp, tracked photos while scanning and STREAMS them to disk as a dataset:
///   images/frame_00001.jpg   depth/frame_00001.bin (float32)   conf/frame_00001.bin (uint8)   transforms.json
/// Call `consider(_:)` from the AR session delegate (main thread).
final class KeyframeRecorder {
    private var frames: [Keyframe] = []
    private var dropped = 0
    var failedWrites: Int { lock.lock(); defer { lock.unlock() }; return dropped }
    private var pending = 0
    private var generation = 0
    private var nextIndex = 1
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "lidarscan.keyframes", qos: .userInitiated)
    private let ciContext = CIContext(options: nil)
    private var quality: ScanQuality = .high
    private var folder: URL?

    // main-thread-only motion state
    private var lastKeyPos: SIMD3<Float>?
    private var lastKeyFwd: SIMD3<Float>?
    private var lastKeyTime: TimeInterval = -100
    private var prevPos: SIMD3<Float>?
    private var prevFwd: SIMD3<Float>?
    private var prevTime: TimeInterval = 0

    var count: Int {
        lock.lock(); defer { lock.unlock() }
        return frames.count
    }

    func reset(quality: ScanQuality, folder: URL) {
        lock.lock()
        frames.removeAll()
        dropped = 0
        pending = 0
        nextIndex = 1
        generation += 1
        self.quality = quality
        self.folder = folder
        lock.unlock()
        for sub in ["images", "depth", "conf"] {
            try? FileManager.default.createDirectory(at: folder.appendingPathComponent(sub),
                                                     withIntermediateDirectories: true)
        }
        lastKeyPos = nil; lastKeyFwd = nil; lastKeyTime = -100
        prevPos = nil; prevFwd = nil; prevTime = 0
    }

    /// Returns all finished keyframes sorted by index (waits for in-flight encodes).
    func snapshot() -> [Keyframe] {
        queue.sync { }
        lock.lock(); defer { lock.unlock() }
        return frames.sorted { $0.index < $1.index }
    }

    /// Main thread. Cheap early-outs; JPEG + disk work happens on a background queue.
    func consider(_ frame: ARFrame) {
        guard let folder = folder else { return }
        if DeviceProfile.isHot { return }          // phone is throttling: stop adding photo work
        let cam = frame.camera
        let t = cam.transform
        let pos = SIMD3<Float>(t.columns.3.x, t.columns.3.y, t.columns.3.z)
        let fwd = simd_normalize(-SIMD3<Float>(t.columns.2.x, t.columns.2.y, t.columns.2.z))

        // Motion-blur guard: skip photos while the phone moves/turns fast.
        var tooFast = false
        if let pp = prevPos, let pf = prevFwd {
            let dt = Float(max(frame.timestamp - prevTime, 0.001))
            let lin = simd_distance(pos, pp) / dt
            let ang = acos(min(1, max(-1, simd_dot(fwd, pf)))) / dt
            tooFast = lin > 0.6 || ang > 1.2
        }
        prevPos = pos; prevFwd = fwd; prevTime = frame.timestamp
        if tooFast { return }

        guard case .normal = cam.trackingState else { return }
        guard frame.timestamp - lastKeyTime > 0.25 else { return }

        lock.lock()
        let q = quality
        lock.unlock()

        if let lp = lastKeyPos, let lf = lastKeyFwd {
            let moved = simd_distance(pos, lp)
            let turned = acos(min(1, max(-1, simd_dot(fwd, lf))))
            if moved < q.keyframeMinMove && turned < q.keyframeMinTurn { return }
        }

        lock.lock()
        let total = frames.count + pending
        let busy = pending >= 3
        let gen = generation
        let index = nextIndex
        let limit = q.maxKeyframes
        let jpegQ = q.jpegQuality
        if total < limit && !busy { nextIndex += 1; pending += 1 }
        lock.unlock()
        if total >= limit || busy { return }

        // Copy LiDAR depth + confidence now (the buffers belong to the frame).
        var depth: [Float] = []
        var conf: [UInt8] = []
        var dw = 0, dh = 0
        if let sd = frame.sceneDepth {
            let depthBuf = sd.depthMap
            CVPixelBufferLockBaseAddress(depthBuf, .readOnly)
            dw = CVPixelBufferGetWidth(depthBuf)
            dh = CVPixelBufferGetHeight(depthBuf)
            let bpr = CVPixelBufferGetBytesPerRow(depthBuf)
            if let base = CVPixelBufferGetBaseAddress(depthBuf) {
                depth = [Float](repeating: 0, count: dw * dh)
                for y in 0..<dh {
                    let row = base.advanced(by: y * bpr).assumingMemoryBound(to: Float32.self)
                    for x in 0..<dw { depth[y * dw + x] = row[x] }
                }
            }
            CVPixelBufferUnlockBaseAddress(depthBuf, .readOnly)

            if let confBuf = sd.confidenceMap {
                CVPixelBufferLockBaseAddress(confBuf, .readOnly)
                let cw = CVPixelBufferGetWidth(confBuf), ch = CVPixelBufferGetHeight(confBuf)
                let cbpr = CVPixelBufferGetBytesPerRow(confBuf)
                if cw == dw && ch == dh, let cbase = CVPixelBufferGetBaseAddress(confBuf) {
                    conf = [UInt8](repeating: 2, count: dw * dh)
                    for y in 0..<ch {
                        let row = cbase.advanced(by: y * cbpr).assumingMemoryBound(to: UInt8.self)
                        for x in 0..<cw { conf[y * dw + x] = row[x] }
                    }
                }
                CVPixelBufferUnlockBaseAddress(confBuf, .readOnly)
            }
        }

        let K = cam.intrinsics
        let name = String(format: "frame_%05d", index)
        let kf = Keyframe(index: index, name: name,
                          imageURL: folder.appendingPathComponent("images/\(name).jpg"),
                          camToWorld: t,
                          fx: K[0][0], fy: K[1][1], cx: K[2][0], cy: K[2][1],
                          width: Int(cam.imageResolution.width),
                          height: Int(cam.imageResolution.height),
                          depth: depth, confidence: conf, depthW: dw, depthH: dh)

        lastKeyPos = pos; lastKeyFwd = fwd; lastKeyTime = frame.timestamp

        let pixelBuffer = frame.capturedImage
        let depthURL = folder.appendingPathComponent("depth/\(name).bin")
        let confURL = folder.appendingPathComponent("conf/\(name).bin")
        queue.async { [weak self] in
            guard let self = self else { return }
            let ci = CIImage(cvPixelBuffer: pixelBuffer)
            let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
            let opts: [CIImageRepresentationOption: Any] = [
                CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): jpegQ
            ]
            var ok = false
            do {
                guard let data = self.ciContext.jpegRepresentation(of: ci, colorSpace: cs, options: opts) else {
                    throw CocoaError(.fileWriteUnknown)
                }
                if !kf.depth.isEmpty {
                    try kf.depth.withUnsafeBufferPointer { try Data(buffer: $0).write(to: depthURL, options: .atomic) }
                    if !kf.confidence.isEmpty { try Data(kf.confidence).write(to: confURL, options: .atomic) }
                }
                try data.write(to: kf.imageURL, options: .atomic)
                ok = true
            } catch {
                for url in [kf.imageURL, depthURL, confURL] { try? FileManager.default.removeItem(at: url) }
            }

            self.lock.lock()
            if gen == self.generation {
                self.pending -= 1
                if ok { self.frames.append(kf) } else { self.dropped += 1 }
            }
            self.lock.unlock()
        }
    }

    /// Writes transforms.json (nerfstudio-compatible, plus depth fields for the PC pipeline).
    static func writeManifest(_ frames: [Keyframe], to folder: URL) throws {
        guard let first = frames.first else { return }
        func rows(_ m: simd_float4x4) -> [[Double]] {
            (0..<4).map { r in (0..<4).map { c in Double(m[c][r]) } }
        }
        let firstDepth = frames.first { !$0.depth.isEmpty }
        var list: [[String: Any]] = []
        for f in frames {
            var d: [String: Any] = [
                "file_path": "images/\(f.name).jpg",
                "transform_matrix": rows(f.camToWorld),
                "fl_x": Double(f.fx), "fl_y": Double(f.fy),
                "cx": Double(f.cx), "cy": Double(f.cy),
                "w": f.width, "h": f.height
            ]
            if !f.depth.isEmpty {
                d["depth_file_path"] = "depth/\(f.name).bin"
                if !f.confidence.isEmpty { d["conf_file_path"] = "conf/\(f.name).bin" }
            }
            list.append(d)
        }
        var root: [String: Any] = [
            "camera_model": "OPENCV",
            "w": first.width, "h": first.height,
            "fl_x": Double(first.fx), "fl_y": Double(first.fy),
            "cx": Double(first.cx), "cy": Double(first.cy),
            "k1": 0.0, "k2": 0.0, "p1": 0.0, "p2": 0.0,
            "coordinate_system": "ARKit world (Y up, metres). transform_matrix = camera->world, OpenGL camera: x right, y up, -z forward",
            "frames": list
        ]
        if let firstDepth = firstDepth {
            root["depth_w"] = firstDepth.depthW
            root["depth_h"] = firstDepth.depthH
            root["depth_unit"] = "metres_z"
        }
        let data = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted])
        try data.write(to: folder.appendingPathComponent("transforms.json"), options: .atomic)
    }
}
