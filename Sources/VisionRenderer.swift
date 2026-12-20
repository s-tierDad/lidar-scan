import Foundation
import ARKit
import Metal
import MetalKit
import CoreHaptics
import simd
import UIKit

/// Live vision modes rendered on the GPU from the camera + LiDAR at display rate.
enum VisionMode: Int, CaseIterable, Identifiable {
    case heat = 0, hunter, night, sonar, lidarX
    var id: Int { rawValue }
    var label: String {
        switch self {
        case .heat: return "HEAT·MAP"
        case .hunter: return "HUNTER"
        case .night: return "NIGHT"
        case .sonar: return "SONAR"
        case .lidarX: return "LIDAR-X"
        }
    }
    var symbol: String {
        switch self {
        case .heat: return "flame"
        case .hunter: return "scope"
        case .night: return "moon.stars"
        case .sonar: return "dot.radiowaves.right"
        case .lidarX: return "cube.transparent"
        }
    }
    var note: String {
        switch self {
        case .heat: return "Colour = distance (near is hot). Not temperature."
        case .hunter: return "Distance + brightness heat-look with edge glow. Not temperature."
        case .night: return "Amplified camera. In total darkness the LiDAR fills in the shapes."
        case .sonar: return "Depth rings sweep out from the phone. Works with no light."
        case .lidarX: return "Pure laser geometry. Works in pitch black, up to ~5 m."
        }
    }
    /// Modes that read only the LiDAR, so they work with zero light.
    var worksInDark: Bool { self != .heat && self != .hunter }
}

/// Owns its own ARSession (no scanning, no mesh) and draws one full-screen shader pass per frame.
final class VisionRenderer: NSObject, ObservableObject, MTKViewDelegate {

    @Published var mode: VisionMode = .heat
    @Published var nearM: Float = 0.3
    @Published var farM: Float = 4.0
    @Published var gain: Float = 4.0
    /// Proximity buzz (stronger and faster as something gets closer than 2 m). The choice is remembered.
    @Published var hapticsOn = (UserDefaults.standard.object(forKey: "visionBuzz") as? Bool) ?? true {
        didSet { UserDefaults.standard.set(hapticsOn, forKey: "visionBuzz") }
    }
    /// The picture last saved with the camera button (shown in a share sheet).
    @Published var snapshot: VisionSnapshot?
    private var wantSnapshot = false
    private weak var mtkView: MTKView?
    private var renderScale: CGFloat = 0.67           // share of the screen's native pixels being drawn
    private var slowTicks = 0
    private var fpsFrames = 0
    private var fpsSince: CFTimeInterval = 0
    private var fpsValue = 0
    @Published var centerDistance: Float?      // metres at the reticle
    @Published var nearestAhead: Float?        // closest return in the central window
    @Published var status = "Starting LiDAR…"
    @Published var fps = 0
    @Published var rangePlus = false            // AI depth beyond the LiDAR
    @Published var rangePlusAvailable = false
    @Published var aiInfo = ""
    @Published var aiCentre: Float?
    private lazy var booster = RangeBooster(device: device)
    private lazy var dummy: MTLTexture = {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r32Float, width: 1, height: 1, mipmapped: false)
        d.usage = .shaderRead
        let t = device.makeTexture(descriptor: d)!
        var z: Float = 0
        t.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: &z, bytesPerRow: 4)
        return t
    }()

    let session = ARSession()
    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private var pipeline: MTLRenderPipelineState?
    private var cache: CVMetalTextureCache?
    private let start = CACurrentMediaTime()
    private var lastStats: CFTimeInterval = 0
    private var frameCount = 0
    private var haptics: CHHapticEngine?
    private var lastPulse: TimeInterval = 0
    private let inflight = DispatchSemaphore(value: 3)

    override init() {
        device = MTLCreateSystemDefaultDevice()!
        queue = device.makeCommandQueue()!
        super.init()
        CVMetalTextureCacheCreate(nil, nil, device, nil, &cache)
        buildPipeline()
        if CHHapticEngine.capabilitiesForHardware().supportsHaptics {
            haptics = try? CHHapticEngine()
            haptics?.isAutoShutdownEnabled = true
            try? haptics?.start()
        }
    }

    private func buildPipeline() {
        guard let lib = device.makeDefaultLibrary(),
              let v = lib.makeFunction(name: "visionVertex"),
              let f = lib.makeFunction(name: "visionFragment") else { status = "Shader library missing"; return }
        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = v
        d.fragmentFunction = f
        d.colorAttachments[0].pixelFormat = .bgra8Unorm
        pipeline = try? device.makeRenderPipelineState(descriptor: d)
    }

    func makeView() -> MTKView {
        let v = MTKView(frame: .zero, device: device)
        v.colorPixelFormat = .bgra8Unorm
        v.framebufferOnly = false                      // so a snapshot can read the finished picture back
        v.preferredFramesPerSecond = 60
        // edge-aware depth costs ~16 taps per sample: render at 2/3 of native pixels, still sharp on a 6.9\" screen
        v.contentScaleFactor = max(1, UIScreen.main.scale * 0.67)
        v.delegate = self
        v.isOpaque = true
        mtkView = v
        return v
    }

    func run() {
        let c = ARWorldTrackingConfiguration()
        if ARWorldTrackingConfiguration.supportsFrameSemantics(.smoothedSceneDepth) {
            c.frameSemantics.insert(.smoothedSceneDepth)        // steadier picture for viewing
        } else if ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) {
            c.frameSemantics.insert(.sceneDepth)
        } else {
            status = "This phone has no LiDAR"
        }
        c.planeDetection = []
        c.environmentTexturing = .none
        session.run(c, options: [.resetTracking])
    }

    func pause() { session.pause() }

    // MARK: draw

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        guard let frame = session.currentFrame,
              let pipeline = pipeline,
              let cache = cache else { return }
        let depthData = frame.smoothedSceneDepth ?? frame.sceneDepth
        guard let depth = depthData?.depthMap,
              let conf = depthData?.confidenceMap,
              CVPixelBufferGetPlaneCount(frame.capturedImage) >= 2 else { return }
        guard let yTex = texture(frame.capturedImage, plane: 0, format: .r8Unorm, cache: cache),
              let cTex = texture(frame.capturedImage, plane: 1, format: .rg8Unorm, cache: cache),
              let dTex = texture(depth, plane: 0, format: .r32Float, cache: cache),
              let fTex = texture(conf, plane: 0, format: .r8Unorm, cache: cache) else { return }

        _ = inflight.wait(timeout: .distantFuture)
        guard let pass = view.currentRenderPassDescriptor,
              let drawable = view.currentDrawable,
              let cmd = queue.makeCommandBuffer(),
              let enc = cmd.makeRenderCommandEncoder(descriptor: pass) else { inflight.signal(); return }

        let viewSize = view.bounds.size
        let toView = frame.displayTransform(for: .portrait, viewportSize: viewSize)
        let inv = toView.inverted()
        var u = VisionUniforms(
            viewToImage: simd_float3x3(columns: (
                SIMD3(Float(inv.a), Float(inv.b), 0),
                SIMD3(Float(inv.c), Float(inv.d), 0),
                SIMD3(Float(inv.tx), Float(inv.ty), 1))),
            viewSize: SIMD2(Float(view.drawableSize.width), Float(view.drawableSize.height)),
            depthSize: SIMD2(Float(CVPixelBufferGetWidth(depth)), Float(CVPixelBufferGetHeight(depth))),
            nearM: nearM, farM: max(farM, nearM + 0.1),
            time: Float(CACurrentMediaTime() - start),
            gain: gain,
            mode: Int32(mode.rawValue),
            mlSize: booster.size,
            boost: (rangePlus && booster.texture != nil) ? 1 : 0)

        enc.setRenderPipelineState(pipeline)
        enc.setFragmentBytes(&u, length: MemoryLayout<VisionUniforms>.stride, index: 0)
        enc.setFragmentTexture(CVMetalTextureGetTexture(yTex), index: 0)
        enc.setFragmentTexture(CVMetalTextureGetTexture(cTex), index: 1)
        enc.setFragmentTexture(CVMetalTextureGetTexture(dTex), index: 2)
        enc.setFragmentTexture(CVMetalTextureGetTexture(fTex), index: 3)
        enc.setFragmentTexture(booster.texture ?? dummy, index: 4)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
        if wantSnapshot {
            wantSnapshot = false
            let picture = drawable.texture
            let label = mode.label
            cmd.addCompletedHandler { [weak self] _ in self?.saveSnapshot(picture, label: label) }
        }
        let keep = [yTex, cTex, dTex, fTex]               // CVMetalTextures must outlive the GPU work
        cmd.addCompletedHandler { [weak self] _ in _ = keep; self?.inflight.signal() }
        cmd.present(drawable)
        cmd.commit()

        frameCount += 1
        fpsFrames += 1
        if rangePlus { booster.submit(frame) }
        updateReadouts(depth: depth, conf: conf, frame: frame)
    }

    private func texture(_ pb: CVPixelBuffer, plane: Int, format: MTLPixelFormat, cache: CVMetalTextureCache) -> CVMetalTexture? {
        let planar = CVPixelBufferIsPlanar(pb)
        let w = planar ? CVPixelBufferGetWidthOfPlane(pb, plane) : CVPixelBufferGetWidth(pb)
        let h = planar ? CVPixelBufferGetHeightOfPlane(pb, plane) : CVPixelBufferGetHeight(pb)
        var out: CVMetalTexture?
        let r = CVMetalTextureCacheCreateTextureFromImage(nil, cache, pb, nil, format, w, h, planar ? plane : 0, &out)
        return r == kCVReturnSuccess ? out : nil
    }

    // MARK: readouts + haptics (CPU, ~10 Hz)

    private func updateReadouts(depth: CVPixelBuffer, conf: CVPixelBuffer, frame: ARFrame) {
        let now = CACurrentMediaTime()
        guard now - lastStats > 0.1 else { return }
        let elapsed = now - lastStats
        lastStats = now
        _ = elapsed
        frameCount = 0
        // Frame rate over half a second, so the number is steady enough to read.
        var slow = false
        if fpsSince == 0 { fpsSince = now; fpsFrames = 0 }
        if now - fpsSince >= 0.5 {
            fpsValue = Int((Double(fpsFrames) / (now - fpsSince)).rounded())
            fpsFrames = 0
            fpsSince = now
            slowTicks = fpsValue < 42 ? slowTicks + 1 : 0
            if slowTicks >= 4 { slow = true; slowTicks = 0 }           // two seconds below 42 fps
        }
        let f = fpsValue
        let slowNow = slow

        CVPixelBufferLockBaseAddress(depth, .readOnly)
        CVPixelBufferLockBaseAddress(conf, .readOnly)
        defer {
            CVPixelBufferUnlockBaseAddress(depth, .readOnly)
            CVPixelBufferUnlockBaseAddress(conf, .readOnly)
        }
        guard let db = CVPixelBufferGetBaseAddress(depth), let cb = CVPixelBufferGetBaseAddress(conf) else { return }
        let w = CVPixelBufferGetWidth(depth), h = CVPixelBufferGetHeight(depth)
        let dRow = CVPixelBufferGetBytesPerRow(depth), cRow = CVPixelBufferGetBytesPerRow(conf)

        // The depth image is landscape; screen centre is its centre either way.
        var centre: [Float] = []
        var nearest: Float = .infinity
        for y in stride(from: h / 4, to: 3 * h / 4, by: 2) {
            let dp = (db + y * dRow).assumingMemoryBound(to: Float32.self)
            let cp = (cb + y * cRow).assumingMemoryBound(to: UInt8.self)
            for x in stride(from: w / 4, to: 3 * w / 4, by: 2) where cp[x] >= 1 {
                let d = dp[x]
                guard d > 0.05 else { continue }
                nearest = min(nearest, d)
                if abs(x - w / 2) <= 6 && abs(y - h / 2) <= 6 { centre.append(d) }
            }
        }
        centre.sort()
        let c = centre.isEmpty ? nil : centre[centre.count / 2]
        let n: Float? = nearest.isFinite ? nearest : nil
        let tracking: String
        switch frame.camera.trackingState {
        case .normal: tracking = "LIDAR LOCK"
        case .limited: tracking = mode.worksInDark ? "LIDAR ONLY · LOW LIGHT" : "LOW LIGHT"
        case .notAvailable: tracking = "NO TRACK"
        }
        let avail = booster.available, info = booster.fitInfo, aic = booster.centreMetres
        DispatchQueue.main.async {
            self.rangePlusAvailable = avail
            self.aiInfo = info
            self.aiCentre = aic
            self.centerDistance = c
            self.nearestAhead = n
            self.fps = f
            if slowNow, self.renderScale > 0.42, let v = self.mtkView {
                // The phone can't keep up (heat, low battery mode): draw fewer pixels rather than stutter.
                self.renderScale -= 0.12
                v.contentScaleFactor = max(1, UIScreen.main.scale * self.renderScale)
            }
            self.status = tracking
        }
        if hapticsOn, let n = n { pulse(distance: n, now: frame.timestamp) }
    }

    /// Saves what is on screen right now; the HUD then offers to share it.
    func requestSnapshot() { wantSnapshot = true }

    private func saveSnapshot(_ tex: MTLTexture, label: String) {
        let w = tex.width, h = tex.height, rowBytes = w * 4
        guard w > 0, h > 0 else { return }
        var bytes = [UInt8](repeating: 0, count: rowBytes * h)
        tex.getBytes(&bytes, bytesPerRow: rowBytes, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
        let info = CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue)   // BGRA
        guard let provider = CGDataProvider(data: Data(bytes) as CFData),
              let image = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: rowBytes,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: info, provider: provider,
                                  decode: nil, shouldInterpolate: false, intent: .defaultIntent),
              let jpeg = UIImage(cgImage: image).jpegData(compressionQuality: 0.92) else { return }
        let stamp = DateFormatter()
        stamp.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("Vision \(label) \(stamp.string(from: Date())).jpg")
        guard (try? jpeg.write(to: url)) != nil else { return }
        DispatchQueue.main.async { self.snapshot = VisionSnapshot(url: url) }
    }

    /// Faster, stronger taps as something gets closer than 2 m (blueprint idea, kept).
    private func pulse(distance: Float, now: TimeInterval) {
        guard distance < 2.0, let engine = haptics else { return }
        let interval = 0.08 + 0.45 * Double(max(0, (distance - 0.3) / 1.7))
        guard now - lastPulse >= interval else { return }
        lastPulse = now
        let intensity = CHHapticEventParameter(parameterID: .hapticIntensity, value: max(0.25, 1 - distance / 2))
        let sharp = CHHapticEventParameter(parameterID: .hapticSharpness, value: 0.6)
        let ev = CHHapticEvent(eventType: .hapticTransient, parameters: [intensity, sharp], relativeTime: 0)
        if let p = try? CHHapticPattern(events: [ev], parameters: []), let pl = try? engine.makePlayer(with: p) {
            try? pl.start(atTime: 0)
        }
    }
}

/// A saved Vision picture, ready to share.
struct VisionSnapshot: Identifiable {
    let id = UUID()
    let url: URL
}

/// Must match `VisionUniforms` in VisionShaders.metal field for field.
struct VisionUniforms {
    var viewToImage: simd_float3x3
    var viewSize: SIMD2<Float>
    var depthSize: SIMD2<Float>
    var nearM: Float
    var farM: Float
    var time: Float
    var gain: Float
    var mode: Int32
    var mlSize: SIMD2<Float>
    var boost: Int32
}
