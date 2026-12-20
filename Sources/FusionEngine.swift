import Foundation
import ARKit
import simd

/// Mesh produced by the fusion core, in Swift arrays.
struct FusedMesh {
    var positions: [SIMD3<Float>] = []
    var normals: [SIMD3<Float>] = []
    var colors: [SIMD3<UInt8>] = []
    var indices: [UInt32] = []
    var supportY: Float?
    var triangleCount: Int { indices.count / 3 }
}

/// Builds the scan's own surface from the raw LiDAR depth frames instead of using ARKit's built-in mesh.
/// ARKit's mesh is a coarse, heavily smoothed approximation meant for occlusion and physics: on parts and
/// machinery it rounds edges off and sags between features. Here every depth frame (about 10 per second)
/// is fused into a fine voxel grid (4 mm for objects, 2 cm for big equipment), skipping low-confidence
/// pixels and depth edges, and marching cubes turns that into a crisp mesh with real colour.
/// The heavy lifting is C (Sources/Fusion), tested off-device by pc/test_fusion.py.
final class FusionEngine {
    let mode: CaptureMode
    let voxel: Float
    private var handle: OpaquePointer?
    private let queue = DispatchQueue(label: "fusion.core", qos: .userInitiated)
    private var center = SIMD3<Float>(repeating: 0)
    private var radius: Float = 0
    private var busy = false            // main thread
    private var extracting = false      // main thread
    private(set) var frames = 0         // main thread mirrors of the core's counters
    private(set) var blocks = 0
    private(set) var skippedAspect = false

    init(mode: CaptureMode) {
        self.mode = mode
        voxel = mode == .object ? 0.004 : 0.02
    }

    deinit {
        let h = handle
        queue.async { if let h = h { lsf_destroy(h) } }
    }

    var isReady: Bool { radius > 0 }

    /// Space within `radius` of the subject centre is reconstructed. Call once the centre is known.
    func setBounds(center c: SIMD3<Float>) {
        let r: Float = mode == .object ? 0.6 : 7.0
        center = c
        radius = r
        let voxel = self.voxel
        let zref: Float = mode == .object ? 0.5 : 2.5
        let maxBlocks = Int32(Double(mode == .object ? 14_000 : 30_000) * DeviceProfile.memoryScale)
        queue.async {
            if self.handle == nil { self.handle = lsf_create(voxel, 3.5, zref, maxBlocks) }
            if let h = self.handle { lsf_set_bounds(h, c.x, c.y, c.z, r) }
        }
    }

    /// Fuses one frame's depth (+ colour). Call on the main thread; frames are dropped while one is in flight.
    func integrate(_ frame: ARFrame) {
        guard !busy, radius > 0, let sd = frame.sceneDepth else { return }
        let depth = sd.depthMap, conf = sd.confidenceMap, image = frame.capturedImage
        guard CVPixelBufferGetPixelFormatType(depth) == kCVPixelFormatType_DepthFloat32 else { return }
        let cam = frame.camera
        let res = cam.imageResolution
        let dw = CVPixelBufferGetWidth(depth), dh = CVPixelBufferGetHeight(depth)
        // The depth map and the camera image must cover the same field of view (both 4:3).
        guard res.width > 0, res.height > 0, dh > 0,
              abs(res.width / res.height - CGFloat(dw) / CGFloat(dh)) < 0.02 else { skippedAspect = true; return }
        let sx = Float(dw) / Float(res.width), sy = Float(dh) / Float(res.height)
        let K = cam.intrinsics
        let fx = K[0][0] * sx, fy = K[1][1] * sy, cx = K[2][0] * sx, cy = K[2][1] * sy
        let transform = cam.transform
        busy = true
        queue.async { [weak self] in
            guard let self = self else { return }
            guard let h = self.handle else { DispatchQueue.main.async { self.busy = false }; return }
            CVPixelBufferLockBaseAddress(depth, .readOnly)
            if let c = conf { CVPixelBufferLockBaseAddress(c, .readOnly) }
            CVPixelBufferLockBaseAddress(image, .readOnly)
            defer {
                CVPixelBufferUnlockBaseAddress(image, .readOnly)
                if let c = conf { CVPixelBufferUnlockBaseAddress(c, .readOnly) }
                CVPixelBufferUnlockBaseAddress(depth, .readOnly)
            }
            if let dBase = CVPixelBufferGetBaseAddress(depth) {
                let dPtr = UnsafePointer<Float>(dBase.assumingMemoryBound(to: Float.self))
                var cPtr: UnsafePointer<UInt8>?
                var cStride: Int32 = 0
                if let c = conf, let cb = CVPixelBufferGetBaseAddress(c),
                   CVPixelBufferGetWidth(c) == dw, CVPixelBufferGetHeight(c) == dh {
                    cPtr = UnsafePointer<UInt8>(cb.assumingMemoryBound(to: UInt8.self))
                    cStride = Int32(CVPixelBufferGetBytesPerRow(c))
                }
                var yPtr: UnsafePointer<UInt8>?, uvPtr: UnsafePointer<UInt8>?
                var lw: Int32 = 0, lh: Int32 = 0, yStride: Int32 = 0, uvStride: Int32 = 0
                if CVPixelBufferGetPlaneCount(image) >= 2,
                   let yb = CVPixelBufferGetBaseAddressOfPlane(image, 0),
                   let ub = CVPixelBufferGetBaseAddressOfPlane(image, 1) {
                    yPtr = UnsafePointer<UInt8>(yb.assumingMemoryBound(to: UInt8.self))
                    uvPtr = UnsafePointer<UInt8>(ub.assumingMemoryBound(to: UInt8.self))
                    lw = Int32(CVPixelBufferGetWidthOfPlane(image, 0)); lh = Int32(CVPixelBufferGetHeightOfPlane(image, 0))
                    yStride = Int32(CVPixelBufferGetBytesPerRowOfPlane(image, 0))
                    uvStride = Int32(CVPixelBufferGetBytesPerRowOfPlane(image, 1))
                }
                var m = transform
                withUnsafePointer(to: &m) { mp in
                    mp.withMemoryRebound(to: Float.self, capacity: 16) { fp in
                        _ = lsf_integrate(h, dPtr, Int32(dw), Int32(dh), Int32(CVPixelBufferGetBytesPerRow(depth)),
                                          cPtr, cStride, yPtr, lw, lh, yStride, uvPtr, uvStride,
                                          fx, fy, cx, cy, fp, 1, 4.8)
                    }
                }
            }
            let f = Int(lsf_frame_count(h)), b = Int(lsf_block_count(h))
            DispatchQueue.main.async { self.busy = false; self.frames = f; self.blocks = b }
        }
    }

    /// Turns the volume into a cleaned mesh (support surface and loose fragments removed).
    /// `final` waits its turn behind any running work and uses a stricter weight threshold.
    func extract(final: Bool, completion: @escaping (FusedMesh?) -> Void) {
        guard radius > 0 else { completion(nil); return }
        if extracting && !final { return }
        extracting = true
        let c = center, r = radius, object = mode == .object
        queue.async { [weak self] in
            guard let self = self else { return }
            var out: FusedMesh?
            if let h = self.handle {
                var m = LSMesh()
                if lsf_extract(h, final ? 4.0 : 3.0, &m) > 0 {
                    lsf_mesh_clean(&m, c.x, c.y, c.z, r, 1,
                                   object ? 0.012 : 0.08,        // how thick a slab counts as the bench / ground
                                   object ? 0.03 : 1.5,          // it must be at least this big (m²) to be removed
                                   object ? 0.0004 : 0.02)       // fragments smaller than this (m²) are dropped
                    if m.nt > 0 { out = Self.convert(m) }
                }
                lsf_mesh_free(&m)
            }
            DispatchQueue.main.async { self.extracting = false; completion(out) }
        }
    }

    /// Final model for a finished scan. First the LiDAR mesh; then, if there are photos, the same mesh split finer
    /// with surface detail recovered from them (PhotoDetail). completion(lidarOnly, withPhotos, report), main thread.
    func extractFinal(keyframes: [Keyframe], progress: @escaping (Double, String) -> Void,
                      completion: @escaping (FusedMesh?, FusedMesh?, PhotoDetail.Report) -> Void) {
        guard radius > 0 else { completion(nil, nil, PhotoDetail.Report()); return }
        extracting = true
        let c = center, r = radius, object = mode == .object
        queue.async {                      // strong self on purpose: the model must be finished even after the scan screen is gone
            var lidarOnly: FusedMesh?
            var withPhotos: FusedMesh?
            var report = PhotoDetail.Report()
            if let h = self.handle {
                var m = LSMesh()
                if lsf_extract(h, 4.0, &m) > 0 {
                    lsf_mesh_clean(&m, c.x, c.y, c.z, r, 1,
                                   object ? 0.012 : 0.08,
                                   object ? 0.03 : 1.5,
                                   object ? 0.0004 : 0.02)
                    if m.nt > 0 {
                        lidarOnly = Self.convert(m)
                        if m.nt >= 1500, keyframes.count >= 3 {
                            report = PhotoDetail.refine(&m, keyframes: keyframes, object: object, progress: progress)
                            if report.levels > 0 || report.moved > 0 { withPhotos = Self.convert(m) }
                        }
                    }
                }
                lsf_mesh_free(&m)
            }
            DispatchQueue.main.async {
                self.extracting = false
                completion(lidarOnly, withPhotos, report)
            }
        }
    }

    private static func convert(_ m: LSMesh) -> FusedMesh {
        let nv = Int(m.nv), ni = Int(m.nt) * 3
        var f = FusedMesh()
        guard nv > 0, ni > 0, let pos = m.pos, let nrm = m.nrm, let rgb = m.rgb, let idx = m.idx else { return f }
        f.positions.reserveCapacity(nv); f.normals.reserveCapacity(nv); f.colors.reserveCapacity(nv)
        for i in 0..<nv {
            f.positions.append(SIMD3(pos[3 * i], pos[3 * i + 1], pos[3 * i + 2]))
            f.normals.append(SIMD3(nrm[3 * i], nrm[3 * i + 1], nrm[3 * i + 2]))
            f.colors.append(SIMD3(rgb[3 * i], rgb[3 * i + 1], rgb[3 * i + 2]))
        }
        f.indices = Array(UnsafeBufferPointer(start: idx, count: ni))
        f.supportY = m.has_support != 0 ? m.support_y : nil
        return f
    }
}
