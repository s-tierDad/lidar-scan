import Foundation
import ARKit
import simd

/// Instant on-phone 3-D preview at the end of a scan: the LiDAR mesh around the subject,
/// painted by blending every photo (ColorBaker: in frame, facing the camera, not occluded per that
/// photo's LiDAR depth). Saved as preview.mesh (fast reload) and preview.glb (share / open anywhere).
enum ScanPreviewBuilder {

    static func meshURL(_ folder: URL) -> URL { folder.appendingPathComponent("preview.mesh") }
    static func glbURL(_ folder: URL) -> URL { folder.appendingPathComponent("preview.glb") }
    static func progressURL(_ folder: URL) -> URL { folder.appendingPathComponent("preview.progress") }

    static func begin(_ folder: URL) {
        try? "0.05|Building the model from the LiDAR data…".write(to: progressURL(folder), atomically: true, encoding: .utf8)
    }

    static func fail(_ folder: URL, _ why: String) {
        try? "1|\(why)".write(to: progressURL(folder), atomically: true, encoding: .utf8)
    }

    /// Saves the app's own fused mesh (true colour already in it) as the scan's model.
    static func saveFused(_ f: FusedMesh, folder: URL, depthFrames: Int, voxel: Float) {
        DispatchQueue.global(qos: .userInitiated).async {
            var mesh = ScanMesh()
            mesh.positions = f.positions
            mesh.normals = f.normals
            mesh.colors = f.colors
            mesh.classColors = f.colors
            mesh.indices = f.indices
            mesh.hasPhotoColor = true
            try? "0.6|Saving \(mesh.triangleCount) triangles…".write(to: progressURL(folder), atomically: true, encoding: .utf8)
            try? save(mesh, to: meshURL(folder))
            try? MeshExporter.writeGLB(mesh, to: glbURL(folder), includeColors: true)
            let note = "fused from \(depthFrames) LiDAR frames at \(Int((voxel * 1000).rounded())) mm"
            try? note.write(to: folder.appendingPathComponent("preview.note"), atomically: true, encoding: .utf8)
            try? "1|done".write(to: progressURL(folder), atomically: true, encoding: .utf8)
        }
    }

    /// Main thread: grab the mesh while the AR session still has it. Then bakes in the background.
    static func start(anchors: [ARMeshAnchor], center: SIMD3<Float>, mode: CaptureMode,
                      keyframes: [Keyframe], folder: URL) {
        let raw = MeshExtractor.extract(from: anchors)
        DispatchQueue.global(qos: .userInitiated).async {
            func step(_ p: Double, _ s: String) { try? "\(p)|\(s)".write(to: progressURL(folder), atomically: true, encoding: .utf8) }
            step(0.02, "Cutting out the subject…")
            var mesh = crop(raw, center: center, mode: mode)
            guard !mesh.isEmpty else { step(1, "No LiDAR surface near the subject"); return }
            // more vertices = finer photo colour on small parts (LiDAR mesh is ~1-2 cm per triangle)
            if mode == .object, mesh.triangleCount < 150_000 { mesh = mesh.subdivided(levels: mesh.triangleCount < 40_000 ? 2 : 1) }
            ColorBaker.bake(&mesh, keyframes: keyframes) { p, s in step(0.05 + 0.9 * p, s) }
            try? save(mesh, to: meshURL(folder))
            try? MeshExporter.writeGLB(mesh, to: glbURL(folder), includeColors: true)
            step(1, "done")
        }
    }

    static func progress(_ folder: URL) -> (Double, String)? {
        guard let s = try? String(contentsOf: progressURL(folder), encoding: .utf8) else { return nil }
        let parts = s.split(separator: "|", maxSplits: 1)
        return (Double(parts.first ?? "0") ?? 0, parts.count > 1 ? String(parts[1]) : "")
    }

    /// Keeps triangles near the subject; drops the bench/floor it stands on (flat, facing up, below centre).
    static func crop(_ m: ScanMesh, center: SIMD3<Float>, mode: CaptureMode) -> ScanMesh {
        let r: Float = mode == .object ? 0.45 : 6.0
        let below: Float = mode == .object ? 0.01 : 0.25
        var keepTri: [UInt32] = []
        var i = 0
        while i + 2 < m.indices.count {
            let a = m.positions[Int(m.indices[i])], b = m.positions[Int(m.indices[i + 1])], c = m.positions[Int(m.indices[i + 2])]
            let cen = (a + b + c) / 3
            defer { i += 3 }
            if simd_distance(cen, center) > r { continue }
            let n = simd_cross(b - a, c - a)
            let len = simd_length(n)
            if len > 0, n.y / len > 0.85, cen.y < center.y - below { continue }
            keepTri += [m.indices[i], m.indices[i + 1], m.indices[i + 2]]
        }
        // compact: only the vertices still used
        var remap = [Int32](repeating: -1, count: m.positions.count)
        var out = ScanMesh()
        for idx in keepTri {
            let o = Int(idx)
            if remap[o] < 0 {
                remap[o] = Int32(out.positions.count)
                out.positions.append(m.positions[o])
                out.normals.append(o < m.normals.count ? m.normals[o] : SIMD3(0, 1, 0))
                let cc = o < m.classColors.count ? m.classColors[o] : SIMD3<UInt8>(180, 180, 180)
                out.classColors.append(cc)
                out.colors.append(cc)
            }
            out.indices.append(UInt32(remap[o]))
        }
        return out
    }

    // MARK: tiny binary cache: magic, counts, positions, normals, colours, indices

    static func save(_ m: ScanMesh, to url: URL) throws {
        var d = Data()
        func put<T>(_ v: T) { var x = v; withUnsafeBytes(of: &x) { d.append(contentsOf: $0) } }
        put(UInt32(0x4C534D31)); put(UInt32(m.positions.count)); put(UInt32(m.indices.count))
        for p in m.positions { put(p.x); put(p.y); put(p.z) }
        for n in m.normals { put(n.x); put(n.y); put(n.z) }
        for c in m.colors { put(c.x); put(c.y); put(c.z) }
        for i in m.indices { put(i) }
        try d.write(to: url, options: .atomic)
    }

    static func load(_ url: URL) -> ScanMesh? {
        guard let d = try? Data(contentsOf: url), d.count >= 12 else { return nil }
        return d.withUnsafeBytes { raw -> ScanMesh? in
            var off = 0
            func get<T>(_ t: T.Type) -> T? {
                guard off + MemoryLayout<T>.size <= raw.count else { return nil }
                let v = raw.loadUnaligned(fromByteOffset: off, as: T.self); off += MemoryLayout<T>.size; return v
            }
            guard get(UInt32.self) == 0x4C534D31, let nv = get(UInt32.self), let ni = get(UInt32.self) else { return nil }
            var m = ScanMesh()
            m.positions.reserveCapacity(Int(nv)); m.normals.reserveCapacity(Int(nv)); m.colors.reserveCapacity(Int(nv))
            for _ in 0..<nv { guard let x = get(Float.self), let y = get(Float.self), let z = get(Float.self) else { return nil }; m.positions.append(SIMD3(x, y, z)) }
            for _ in 0..<nv { guard let x = get(Float.self), let y = get(Float.self), let z = get(Float.self) else { return nil }; m.normals.append(SIMD3(x, y, z)) }
            for _ in 0..<nv { guard let r = get(UInt8.self), let g = get(UInt8.self), let b = get(UInt8.self) else { return nil }; m.colors.append(SIMD3(r, g, b)) }
            for _ in 0..<ni { guard let i = get(UInt32.self) else { return nil }; m.indices.append(i) }
            m.classColors = m.colors
            m.hasPhotoColor = true
            return m
        }
    }
}
