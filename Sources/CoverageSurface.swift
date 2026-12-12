import Foundation
import ARKit
import RealityKit
import simd

/// Paints the live LiDAR mesh of the subject by how many photos have actually seen each spot:
///   red    = no photo yet       yellow = 1–2 photos       green = 3+ photos (enough for photogrammetry)
/// "Seen" means: inside the photo, facing the camera (< ~72°), and not hidden behind something
/// (checked against the LiDAR depth captured with that photo).
/// Coverage is stored per small voxel, so it survives ARKit re-meshing the surface.
final class CoverageSurface {

    struct Key: Hashable { let x: Int32, y: Int32, z: Int32 }

    /// What one photo saw: everything needed to test visibility off the main thread.
    struct PhotoView {
        let camToWorld: simd_float4x4
        let fx: Float, fy: Float, cx: Float, cy: Float
        let width: Float, height: Float
        let depth: [Float]          // LiDAR depth for this photo (metres), may be empty
        let depthW: Int, depthH: Int
    }

    /// World-space copy of the mesh near the subject (taken on the main thread).
    struct Snapshot {
        var anchors: [(id: UUID, pos: [SIMD3<Float>], nrm: [SIMD3<Float>], faces: [UInt32])]
        var facesSeen = 0, facesKept = 0, facesSkippedClass = 0, facesFar = 0
    }

    let mode: CaptureMode
    let voxel: Float
    let radius: Float
    static let enough: UInt8 = 3

    /// Up to 3 distinct photo ids per voxel: recording the same photo twice changes nothing.
    struct Seen { var a: Int32 = -1, b: Int32 = -1, c: Int32 = -1
        var count: UInt8 { UInt8((a >= 0 ? 1 : 0) + (b >= 0 ? 1 : 0) + (c >= 0 ? 1 : 0)) }
        mutating func add(_ id: Int32) {
            if a == id || b == id || c == id { return }
            if a < 0 { a = id } else if b < 0 { b = id } else if c < 0 { c = id }
        }
    }
    private var seenBy: [Key: Seen] = [:]
    private var known = Set<Key>()                        // voxels already tested against every photo so far
    private var views: [PhotoView] = []                   // kept so newly meshed surfaces get credit too
    private(set) var lastStats = Snapshot(anchors: [])
    private let queue = DispatchQueue(label: "coverage.surface", qos: .userInitiated)
    private var busy = false
    private var root: AnchorEntity?
    private var entities: [UUID: [ModelEntity]] = [:]
    private let materials: [UnlitMaterial]

    init(mode: CaptureMode) {
        self.mode = mode
        voxel = mode == .object ? 0.015 : 0.06
        radius = mode == .object ? 0.55 : 7.0
        func mat(_ c: UIColor, _ a: Float) -> UnlitMaterial {
            var m = UnlitMaterial(color: c)
            m.blending = .transparent(opacity: .init(floatLiteral: a))
            return m
        }
        materials = [mat(.systemRed, 0.62), mat(.systemYellow, 0.5), mat(.systemGreen, 0.35)]
    }

    // MARK: pure math (unit-tested on the PC side with the same formulas)

    @inline(__always) func key(_ p: SIMD3<Float>) -> Key {
        Key(x: Int32(floor(p.x / voxel)), y: Int32(floor(p.y / voxel)), z: Int32(floor(p.z / voxel)))
    }

    /// Did this photo see point `p` with surface normal `n`?
    static func sees(_ v: PhotoView, worldToCam: simd_float4x4, camPos: SIMD3<Float>,
                     p: SIMD3<Float>, n: SIMD3<Float>) -> Bool {
        let c = worldToCam * SIMD4<Float>(p.x, p.y, p.z, 1)
        let z = -c.z                                         // ARKit camera looks down -Z
        guard z > 0.05 else { return false }
        let u = v.fx * c.x / z + v.cx                        // image x to the right
        let w = v.fy * -c.y / z + v.cy                       // image y down (camera y is up)
        let mx = v.width * 0.02, my = v.height * 0.02
        guard u > mx, u < v.width - mx, w > my, w < v.height - my else { return false }
        let toCam = simd_normalize(camPos - p)
        guard simd_dot(n, toCam) > 0.3 else { return false } // grazing views don't count
        if !v.depth.isEmpty {
            let du = Int(u / v.width * Float(v.depthW)), dv = Int(w / v.height * Float(v.depthH))
            if du >= 0, du < v.depthW, dv >= 0, dv < v.depthH {
                let d = v.depth[dv * v.depthW + du]
                if d > 0.05, z > d + max(0.03, 0.04 * d) { return false }   // something nearer blocks it
            }
        }
        return true
    }

    // MARK: main-thread entry points

    /// Copies the subject's mesh (skips floor, walls, ceilings, doors, windows — and tables for objects).
    func snapshot(_ anchors: [ARMeshAnchor], center: SIMD3<Float>) -> Snapshot {
        var out = Snapshot(anchors: [])
        let r2 = radius * radius
        for a in anchors {
            let ap = SIMD3(a.transform.columns.3.x, a.transform.columns.3.y, a.transform.columns.3.z)
            // anchors are ~1 m chunks: skip ones clearly out of range before touching vertices
            if simd_length(ap - center) > radius + 3 { continue }
            let g = a.geometry
            let vs = g.vertices, ns = g.normals, fs = g.faces
            let vb = vs.buffer.contents().advanced(by: vs.offset)
            let nb = ns.buffer.contents().advanced(by: ns.offset)
            var pos = [SIMD3<Float>](), nrm = [SIMD3<Float>]()
            pos.reserveCapacity(vs.count); nrm.reserveCapacity(vs.count)
            var near = [Bool](repeating: false, count: vs.count)
            for i in 0..<vs.count {
                let p = vb.advanced(by: i * vs.stride).assumingMemoryBound(to: Float.self)
                let w = a.transform * SIMD4<Float>(p[0], p[1], p[2], 1)
                let q = SIMD3(w.x, w.y, w.z)
                pos.append(q)
                let np = nb.advanced(by: i * ns.stride).assumingMemoryBound(to: Float.self)
                let wn = a.transform * SIMD4<Float>(np[0], np[1], np[2], 0)
                let l = simd_length(SIMD3(wn.x, wn.y, wn.z))
                nrm.append(l > 0 ? SIMD3(wn.x, wn.y, wn.z) / l : SIMD3(0, 1, 0))
                near[i] = simd_length_squared(q - center) < r2
            }
            let ib = fs.buffer.contents()
            let perIndex = fs.bytesPerIndex
            let cls = g.classification
            var faces = [UInt32]()
            faces.reserveCapacity(fs.count * 3)
            for f in 0..<fs.count {
                var tri = [UInt32](repeating: 0, count: 3)
                for j in 0..<3 {
                    let off = (f * fs.indexCountPerPrimitive + j) * perIndex
                    tri[j] = perIndex == 4 ? ib.advanced(by: off).assumingMemoryBound(to: UInt32.self).pointee
                                           : UInt32(ib.advanced(by: off).assumingMemoryBound(to: UInt16.self).pointee)
                }
                out.facesSeen += 1
                guard near[Int(tri[0])] || near[Int(tri[1])] || near[Int(tri[2])] else { out.facesFar += 1; continue }
                if let c = cls {
                    let raw = c.buffer.contents().advanced(by: c.offset + f * c.stride).assumingMemoryBound(to: UInt8.self).pointee
                    let k = ARMeshClassification(rawValue: Int(raw)) ?? .none
                    if skip(k, tri: tri, pos: pos, nrm: nrm, center: center) { out.facesSkippedClass += 1; continue }
                }
                faces += tri
                out.facesKept += 1
            }
            if !faces.isEmpty { out.anchors.append((a.identifier, pos, nrm, faces)) }
        }
        return out
    }

    /// ARKit often labels a part sitting on a bench as "table" (or a machine on the ground as "floor"),
    /// so a class alone never hides a surface near the subject: only flat, upward-facing support
    /// surfaces below the subject's centre are skipped, plus walls/ceilings/doors/windows.
    private func skip(_ c: ARMeshClassification, tri: [UInt32], pos: [SIMD3<Float>], nrm: [SIMD3<Float>],
                      center: SIMD3<Float>) -> Bool {
        switch c {
        case .ceiling, .door, .window: return true
        case .wall: return mode == .object
        case .floor, .table:
            let n = simd_normalize(nrm[Int(tri[0])] + nrm[Int(tri[1])] + nrm[Int(tri[2])])
            let y = (pos[Int(tri[0])].y + pos[Int(tri[1])].y + pos[Int(tri[2])].y) / 3
            let below: Float = mode == .object ? 0.01 : 0.25
            return n.y > 0.85 && y < center.y - below
        default:
            return false
        }
    }

    /// Adds a photo (if any) and repaints. Repaints are dropped while one is still running; photos never are.
    func update(snapshot: Snapshot, newPhoto: PhotoView?, on view: ARView?, completion: @escaping (Double) -> Void) {
        if let p = newPhoto {
            queue.async { self.addPhoto(p, snapshot) }
        }
        lastStats = snapshot
        guard !busy else { return }
        busy = true
        queue.async {
            self.creditNewSurfaces(snapshot)
            let (descs, percent) = self.buildMeshes(snapshot)
            DispatchQueue.main.async {
                self.apply(descs, on: view)
                self.busy = false
                completion(percent)
            }
        }
    }

    // MARK: background work (serial queue)

    private func addPhoto(_ v: PhotoView, _ s: Snapshot) {
        let id = Int32(views.count)
        views.append(v)
        let w2c = v.camToWorld.inverse
        let camPos = SIMD3(v.camToWorld.columns.3.x, v.camToWorld.columns.3.y, v.camToWorld.columns.3.z)
        forEachVertex(s) { k, p, n in
            known.insert(k)
            if Self.sees(v, worldToCam: w2c, camPos: camPos, p: p, n: n) { seenBy[k, default: Seen()].add(id) }
        }
    }

    /// Surfaces ARKit meshed after some photos were taken get tested against those earlier photos, once.
    private func creditNewSurfaces(_ s: Snapshot) {
        var fresh: [(Key, SIMD3<Float>, SIMD3<Float>)] = []
        forEachVertex(s) { k, p, n in if !known.contains(k) { fresh.append((k, p, n)); known.insert(k) } }
        guard !fresh.isEmpty, !views.isEmpty else { return }
        for (id, v) in views.enumerated() {
            let w2c = v.camToWorld.inverse
            let camPos = SIMD3(v.camToWorld.columns.3.x, v.camToWorld.columns.3.y, v.camToWorld.columns.3.z)
            for (k, p, n) in fresh where (seenBy[k]?.count ?? 0) < Self.enough {
                if Self.sees(v, worldToCam: w2c, camPos: camPos, p: p, n: n) { seenBy[k, default: Seen()].add(Int32(id)) }
            }
        }
    }

    /// Each used vertex once per voxel.
    private func forEachVertex(_ s: Snapshot, _ body: (Key, SIMD3<Float>, SIMD3<Float>) -> Void) {
        var done = Set<Key>()
        for a in s.anchors {
            var used = [Bool](repeating: false, count: a.pos.count)
            for f in a.faces { used[Int(f)] = true }
            for i in 0..<a.pos.count where used[i] {
                let k = key(a.pos[i])
                if done.insert(k).inserted { body(k, a.pos[i], a.nrm[i]) }
            }
        }
    }

    private func buildMeshes(_ s: Snapshot) -> ([(UUID, [MeshDescriptor?])], Double) {
        var out: [(UUID, [MeshDescriptor?])] = []
        var total = 0, good = 0
        for a in s.anchors {
            var buckets: [[UInt32]] = [[], [], []]
            var i = 0
            while i + 2 < a.faces.count {
                let t = (a.faces[i], a.faces[i + 1], a.faces[i + 2])
                let none: UInt8 = 0
                var c: [UInt8] = [seenBy[key(a.pos[Int(t.0)])]?.count ?? none,
                                  seenBy[key(a.pos[Int(t.1)])]?.count ?? none,
                                  seenBy[key(a.pos[Int(t.2)])]?.count ?? none]
                c.sort()
                let m = c[1]                                   // median: fewer speckles than min/max
                let b: Int = m == 0 ? 0 : (m < Self.enough ? 1 : 2)
                buckets[b] += [t.0, t.1, t.2]
                total += 1
                if b == 2 { good += 1 }
                i += 3
            }
            let descs: [MeshDescriptor?] = buckets.map { idx in
                guard !idx.isEmpty else { return nil }
                var d = MeshDescriptor(name: "cov")
                d.positions = MeshBuffers.Positions(a.pos)
                d.primitives = .triangles(idx)
                return d
            }
            out.append((a.id, descs))
        }
        return (out, total > 0 ? Double(good) / Double(total) : 0)
    }

    // MARK: rendering (main thread)

    private func apply(_ descs: [(UUID, [MeshDescriptor?])], on view: ARView?) {
        guard let view = view else { return }
        if root == nil {
            let r = AnchorEntity(world: .zero)
            view.scene.addAnchor(r)
            root = r
        }
        guard let root = root else { return }
        var live = Set<UUID>()
        for (id, list) in descs {
            live.insert(id)
            var ents = entities[id] ?? []
            while ents.count < 3 {
                let e = ModelEntity()
                root.addChild(e)
                ents.append(e)
            }
            for b in 0..<3 {
                if let d = list[b], let mesh = try? MeshResource.generate(from: [d]) {
                    ents[b].model = ModelComponent(mesh: mesh, materials: [materials[b]])
                    ents[b].isEnabled = true
                } else {
                    ents[b].isEnabled = false
                }
            }
            entities[id] = ents
        }
        for (id, ents) in entities where !live.contains(id) { ents.forEach { $0.isEnabled = false } }
    }

    func setVisible(_ on: Bool) { root?.isEnabled = on }

    func remove(from view: ARView?) {
        if let r = root { view?.scene.removeAnchor(r) }
        root = nil
        entities = [:]
    }
}
