import Foundation
import ImageIO
import CoreGraphics
import simd

/// Projects every mesh vertex into every saved photo and blends the colours.
/// A vertex only takes colour from a photo if it is inside the frame, faces the camera,
/// and is not hidden behind something closer according to that photo's LiDAR depth map.
enum ColorBaker {

    /// Depth + confidence for a photo: from memory if complete, else from depth/<name>.bin and conf/<name>.bin.
    /// (A size mismatch returns empty arrays so occlusion is skipped instead of reading out of range.)
    static func loadDepth(_ kf: Keyframe, w: Int, h: Int) -> ([Float], [UInt8]) {
        let n = w * h
        guard n > 0 else { return ([], []) }
        if kf.depth.count == n { return (kf.depth, kf.confidence.count == n ? kf.confidence : []) }
        let scanDir = kf.imageURL.deletingLastPathComponent().deletingLastPathComponent()
        let base = kf.imageURL.deletingPathExtension().lastPathComponent
        var depth: [Float] = []
        if let d = try? Data(contentsOf: scanDir.appendingPathComponent("depth/\(base).bin")), d.count == n * 4 {
            depth = d.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        }
        var conf: [UInt8] = []
        if let c = try? Data(contentsOf: scanDir.appendingPathComponent("conf/\(base).bin")), c.count == n { conf = [UInt8](c) }
        return (depth, conf)
    }

    /// Weight exponent. Higher = the single best view dominates (sharper, but visible seams if tracking drifted).
    private static let weightPower: Float = 2.0

    static func bake(_ mesh: inout ScanMesh,
                     keyframes: [Keyframe],
                     progress: (Double, String) -> Void) {
        let n = mesh.vertexCount
        guard n > 0, !keyframes.isEmpty else { return }

        // r, g, b, weight per vertex
        let acc = UnsafeMutablePointer<Float>.allocate(capacity: n * 4)
        acc.initialize(repeating: 0, count: n * 4)
        defer { acc.deallocate() }

        let pos = mesh.positions
        let nrm = mesh.normals
        let chunk = 32_768
        let chunkCount = (n + chunk - 1) / chunk

        for (ki, kf) in keyframes.enumerated() {
            progress(Double(ki) / Double(keyframes.count), "Painting photos \(ki + 1)/\(keyframes.count)…")
            guard let jpeg = try? Data(contentsOf: kf.imageURL), let img = decodeRGBA(jpeg) else { continue }

            let imgW = img.w, imgH = img.h
            let sx = Float(imgW) / Float(max(kf.width, 1))
            let sy = Float(imgH) / Float(max(kf.height, 1))
            let W = Float(kf.width), H = Float(kf.height)
            let worldToCam = simd_inverse(kf.camToWorld)
            let camPos = SIMD3<Float>(kf.camToWorld.columns.3.x, kf.camToWorld.columns.3.y, kf.camToWorld.columns.3.z)
            let pixels = img.pixels
            let dW = kf.depthW, dH = kf.depthH
            let (depth, conf) = loadDepth(kf, w: dW, h: dH)
            let haveDepth = !depth.isEmpty && dW > 0 && dH > 0
            let fx = kf.fx, fy = kf.fy, cx = kf.cx, cy = kf.cy

            DispatchQueue.concurrentPerform(iterations: chunkCount) { ci in
                let lo = ci * chunk
                let hi = min(n, lo + chunk)
                for i in lo..<hi {
                    let p = pos[i]
                    let pc = worldToCam * SIMD4<Float>(p.x, p.y, p.z, 1)
                    let z = -pc.z                       // ARKit camera looks down -Z
                    if z < 0.15 || z > 6.0 { continue }

                    let u = fx * (pc.x / z) + cx        // image x right
                    let v = cy - fy * (pc.y / z)        // image y down
                    if u < 3 || v < 3 || u >= W - 4 || v >= H - 4 { continue }

                    let toCam = camPos - p
                    let dist = simd_length(toCam)
                    if dist < 1e-4 { continue }
                    let cosT = simd_dot(nrm[i], toCam / dist)
                    if cosT < 0.2 { continue }          // facing away / grazing angle

                    var reliability: Float = 0.5
                    if haveDepth {
                        let du = min(dW - 1, max(0, Int(u / W * Float(dW))))
                        let dv = min(dH - 1, max(0, Int(v / H * Float(dH))))
                        let index = dv * dW + du
                        let ds = depth[index]
                        if ds.isFinite && ds > 0.05 {
                            reliability = 1
                            if conf.count == depth.count {
                                switch conf[index] {
                                case 0: reliability = 0.25
                                case 1: reliability = 0.75
                                default: break
                                }
                            }
                        }
                        if ds.isFinite && ds > 0.05 {
                            let tolerance = 0.07 + 0.04 * z
                            if z - ds > tolerance { continue }
                            // A reliable depth return behind this vertex samples the background at silhouettes.
                            if reliability >= 0.75 && ds - z > tolerance { continue }
                        }
                    }

                    // weight: facing the camera, close, away from the image border
                    let edgeX = min(u, W - 1 - u) / (0.12 * W)
                    let edgeY = min(v, H - 1 - v) / (0.12 * H)
                    let edge = min(1, min(edgeX, edgeY))
                    var w = (cosT * cosT * cosT) / (dist * dist) * edge
                    w = powf(w, weightPower) * reliability
                    if !(w > 0) { continue }

                    // bilinear sample (pixel centres)
                    let px = u * sx - 0.5, py = v * sy - 0.5
                    let x0 = Int(px), y0 = Int(py)
                    if x0 < 0 || y0 < 0 || x0 + 1 >= imgW || y0 + 1 >= imgH { continue }
                    let fxr = px - Float(x0), fyr = py - Float(y0)
                    let i00 = (y0 * imgW + x0) * 4
                    let i10 = i00 + 4
                    let i01 = i00 + imgW * 4
                    let i11 = i01 + 4
                    var rgb = SIMD3<Float>(0, 0, 0)
                    for c in 0..<3 {
                        let a = Float(pixels[i00 + c]) * (1 - fxr) + Float(pixels[i10 + c]) * fxr
                        let b = Float(pixels[i01 + c]) * (1 - fxr) + Float(pixels[i11 + c]) * fxr
                        rgb[c] = a * (1 - fyr) + b * fyr
                    }

                    let o = i * 4
                    acc[o]     += rgb.x * w
                    acc[o + 1] += rgb.y * w
                    acc[o + 2] += rgb.z * w
                    acc[o + 3] += w
                }
            }
        }

        // resolve
        progress(0.97, "Finishing colors…")
        // vertices no photo sees keep the colour they came with (the fused LiDAR-video colour), else grey
        var colors = mesh.colors.count == n ? mesh.colors : [SIMD3<UInt8>](repeating: SIMD3<UInt8>(150, 150, 150), count: n)
        var has = [Bool](repeating: false, count: n)
        for i in 0..<n {
            let w = acc[i * 4 + 3]
            if w > 0 {
                colors[i] = SIMD3<UInt8>(UInt8(max(0, min(255, acc[i * 4] / w))),
                                         UInt8(max(0, min(255, acc[i * 4 + 1] / w))),
                                         UInt8(max(0, min(255, acc[i * 4 + 2] / w))))
                has[i] = true
            }
        }

        mesh.observedPhotoVertices = has.reduce(0) { $0 + ($1 ? 1 : 0) }
        guard mesh.observedPhotoVertices > 0 else { return }
        fillUncolored(colors: &colors, has: &has, indices: mesh.indices, passes: 4)

        mesh.colors = colors
        mesh.hasPhotoColor = true
    }

    /// Unseen vertices borrow the average colour of already-coloured neighbours, a few rings deep.
    private static func fillUncolored(colors: inout [SIMD3<UInt8>], has: inout [Bool],
                                      indices: [UInt32], passes: Int) {
        let n = colors.count
        for _ in 0..<passes {
            var sum = [SIMD3<Float>](repeating: .zero, count: n)
            var cnt = [Int32](repeating: 0, count: n)
            var i = 0
            while i + 2 < indices.count {
                for r in 0..<3 {
                    let x = Int(indices[i + r])
                    if has[x] { continue }
                    let y = Int(indices[i + (r + 1) % 3])
                    let z = Int(indices[i + (r + 2) % 3])
                    if has[y] {
                        let c = colors[y]
                        sum[x] += SIMD3<Float>(Float(c.x), Float(c.y), Float(c.z))
                        cnt[x] += 1
                    }
                    if has[z] {
                        let c = colors[z]
                        sum[x] += SIMD3<Float>(Float(c.x), Float(c.y), Float(c.z))
                        cnt[x] += 1
                    }
                }
                i += 3
            }
            var changed = false
            var newHas = has
            for v in 0..<n where !has[v] && cnt[v] > 0 {
                let a = sum[v] / Float(cnt[v])
                colors[v] = SIMD3<UInt8>(UInt8(max(0, min(255, a.x))),
                                         UInt8(max(0, min(255, a.y))),
                                         UInt8(max(0, min(255, a.z))))
                newHas[v] = true
                changed = true
            }
            has = newHas
            if !changed { break }
        }
    }

    private static func decodeRGBA(_ data: Data) -> (pixels: [UInt8], w: Int, h: Int)? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
        let w = img.width, h = img.height
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        let space = CGColorSpaceCreateDeviceRGB()
        let ok = pixels.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(data: raw.baseAddress,
                                      width: w, height: h,
                                      bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        return ok ? (pixels, w, h) : nil
    }
}
