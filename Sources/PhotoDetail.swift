import Foundation
import ImageIO
import CoreGraphics
import simd

/// Fine surface detail from the photos.
///
/// The LiDAR measures a real point only every ~2 cm at arm's length; anything finer in its depth map is filled in.
/// The photos resolve a fraction of a millimetre, but only where the surface has visible texture, and their
/// absolute position drifts with small camera-tracking errors. So the LiDAR mesh gives position and scale,
/// neighbouring photos are matched patch by patch around it for the fine relief, and a vertex moves only where
/// several photo pairs agree. Plain paint, bare shiny metal or disagreeing photos leave the LiDAR surface as it is.
///
/// The matching is C (Sources/Fusion/detail.c), tested off-device by pc/test_detail.py.
enum PhotoDetail {
    struct Report {
        var photos = 0          // photos that produced corrections (last pass)
        var moved = 0           // vertices corrected (last pass)
        var vertices = 0
        var levels = 0          // times every triangle was split in four
    }

    /// One photo as 8-bit grey at reduced size, in sensor orientation (same layout the intrinsics describe).
    private final class Gray {
        let px: UnsafeMutablePointer<UInt8>
        let w: Int
        let h: Int
        init(px: UnsafeMutablePointer<UInt8>, w: Int, h: Int) { self.px = px; self.w = w; self.h = h }
        deinit { px.deallocate() }
    }

    private static func loadGray(_ url: URL, maxSide: Int) -> Gray? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxSide,
            kCGImageSourceCreateThumbnailWithTransform: false,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let img = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        let w = img.width, h = img.height
        guard w >= 128, h >= 96 else { return nil }
        let px = UnsafeMutablePointer<UInt8>.allocate(capacity: w * h)
        guard let ctx = CGContext(data: px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                  space: CGColorSpaceCreateDeviceGray(),
                                  bitmapInfo: CGImageAlphaInfo.none.rawValue) else {
            px.deallocate()
            return nil
        }
        ctx.interpolationQuality = .high
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        return Gray(px: px, w: w, h: h)
    }

    /// Intrinsics of a photo scaled to its reduced grey copy: fx, fy, cx, cy.
    private static func scaledK(_ kf: Keyframe, w: Int, h: Int) -> [Float] {
        let sx = Float(w) / Float(max(kf.width, 1))
        let sy = Float(h) / Float(max(kf.height, 1))
        return [kf.fx * sx, kf.fy * sy, kf.cx * sx, kf.cy * sy]
    }

    /// Splits the mesh finer and adds photo detail in place. Call off the main thread; uses all cores for a few seconds.
    static func refine(_ m: inout LSMesh, keyframes: [Keyframe], object: Bool,
                       progress: @escaping (Double, String) -> Void) -> Report {
        var report = Report()
        guard keyframes.count >= 3, m.nt > 0 else { return report }

        let budget = Int32(1_200_000)
        report.levels = Int(lsf_mesh_subdivide(&m, 2, budget))
        report.vertices = Int(m.nv)

        // At most ~64 photos, evenly spread: more adds time, not detail.
        let stride = max(1, (keyframes.count + 63) / 64)
        var kfs: [Keyframe] = []
        var pick = 0
        while pick < keyframes.count {
            kfs.append(keyframes[pick])
            pick += stride
        }
        let n = kfs.count
        guard n >= 3 else { return report }

        progress(0.12, "Reading \(n) photos for fine detail…")
        var images = [Gray?](repeating: nil, count: n)
        images.withUnsafeMutableBufferPointer { buf in
            guard let slots = buf.baseAddress else { return }
            DispatchQueue.concurrentPerform(iterations: n) { k in
                slots[k] = loadGray(kfs[k].imageURL, maxSide: 1008)
            }
        }
        let loaded = images.reduce(0) { $0 + ($1 == nil ? 0 : 1) }
        guard loaded >= 3 else { return report }

        // camera-to-world, 16 floats each, column by column
        var poses = [Float](repeating: 0, count: n * 16)
        for k in 0..<n {
            let t = kfs[k].camToWorld
            for c in 0..<4 {
                for r in 0..<4 { poses[k * 16 + c * 4 + r] = t[c][r] }
            }
        }

        let maxShift: Float = object ? 0.006 : 0.03       // biggest correction trusted
        // Stereo drift is removed over patches this size. Newer iPhones project few laser dots (about 5 cm apart at arm's
        // length), so anything smaller than this is better judged by the photos than by the LiDAR.
        let window: Float = object ? 0.10 : 0.50
        let spread: Float = object ? 0.0012 : 0.006       // photos must agree this closely
        let passes = 2
        let lock = NSLock()

        for pass in 0..<passes {
            guard let refineState = lsf_refine_create(m.nv) else { break }
            var used = 0
            var done = 0
            withUnsafePointer(to: &m) { mp in
                poses.withUnsafeBufferPointer { pb in
                    guard let P = pb.baseAddress else { return }
                    DispatchQueue.concurrentPerform(iterations: n) { r in
                        if let ref = images[r] {
                            let w = ref.w, h = ref.h
                            let ow = w / 2, oh = h / 2
                            let k0 = scaledK(kfs[r], w: w, h: h)
                            let gx = Float(ow) / Float(w), gy = Float(oh) / Float(h)
                            let d0 = UnsafeMutablePointer<Float>.allocate(capacity: ow * oh)
                            let det = UnsafeMutablePointer<Float>.allocate(capacity: ow * oh)
                            let cf = UnsafeMutablePointer<UInt8>.allocate(capacity: ow * oh)
                            let refPose = P + r * 16

                            // where the LiDAR mesh is, seen from this photo, and how far away it typically is
                            lsf_mesh_depth(mp, Int32(ow), Int32(oh), k0[0] * gx, k0[1] * gy, k0[2] * gx, k0[3] * gy, refPose, d0)
                            let zm = lsf_depth_median(d0, Int32(ow * oh))
                            if zm > 0.1 {
                                // the point this photo looks at; neighbours are chosen relative to it
                                let ax = refPose[12] - refPose[8] * zm
                                let ay = refPose[13] - refPose[9] * zm
                                let az = refPose[14] - refPose[10] * zm
                                var n1: Int32 = -1
                                var n2: Int32 = -1
                                lsf_pick_neighbours(P, Int32(n), Int32(r), ax, ay, az, &n1, &n2)
                                if n1 >= 0, let a = images[Int(n1)], a.w == w, a.h == h {
                                    let k1 = scaledK(kfs[Int(n1)], w: w, h: h)
                                    var count: Int32 = 0
                                    if n2 >= 0, let b = images[Int(n2)], b.w == w, b.h == h {
                                        let k2 = scaledK(kfs[Int(n2)], w: w, h: h)
                                        count = lsf_stereo_detail(ref.px, Int32(w), Int32(h), Int32(w),
                                                                  k0[0], k0[1], k0[2], k0[3], refPose,
                                                                  d0, Int32(ow), Int32(oh),
                                                                  a.px, Int32(w), k1, P + Int(n1) * 16,
                                                                  b.px, Int32(w), k2, P + Int(n2) * 16,
                                                                  maxShift, window, det, cf)
                                    } else {
                                        count = lsf_stereo_detail(ref.px, Int32(w), Int32(h), Int32(w),
                                                                  k0[0], k0[1], k0[2], k0[3], refPose,
                                                                  d0, Int32(ow), Int32(oh),
                                                                  a.px, Int32(w), k1, P + Int(n1) * 16,
                                                                  nil, 0, nil, nil,
                                                                  maxShift, window, det, cf)
                                    }
                                    if count > 0 {
                                        lock.lock()
                                        _ = lsf_refine_add(refineState, mp, d0, det, cf, Int32(ow), Int32(oh),
                                                           k0[0] * gx, k0[1] * gy, k0[2] * gx, k0[3] * gy, refPose)
                                        used += 1
                                        lock.unlock()
                                    }
                                }
                            }
                            d0.deallocate()
                            det.deallocate()
                            cf.deallocate()
                        }
                        lock.lock()
                        done += 1
                        let finished = done
                        lock.unlock()
                        if finished % 8 == 0 {
                            let p = (Double(pass) + Double(finished) / Double(n)) / Double(passes)
                            progress(0.15 + 0.42 * p, "Sharpening the surface with the photos… pass \(pass + 1) of \(passes)")
                        }
                    }
                }
            }
            let moved = lsf_refine_apply(refineState, &m, 2, spread, maxShift, 3)
            lsf_refine_destroy(refineState)
            report.photos = used
            report.moved = Int(moved)
            if moved == 0 { break }                       // nothing to match on: a second pass won't find anything either
        }
        return report
    }
}
