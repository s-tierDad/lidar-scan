import ARKit
import simd

/// A merged, world-space triangle mesh built from every ARMeshAnchor.
struct ScanMesh {
    var positions: [SIMD3<Float>] = []
    var normals: [SIMD3<Float>] = []
    var classColors: [SIMD3<UInt8>] = []   // per-vertex colour from ARKit surface classification
    var colors: [SIMD3<UInt8>] = []        // colour used for export: photo colour once baked, else class colour
    var indices: [UInt32] = []             // 3 per triangle
    var hasPhotoColor = false
    var observedPhotoVertices = 0

    var vertexCount: Int { positions.count }
    var triangleCount: Int { indices.count / 3 }
    var isEmpty: Bool { positions.isEmpty || indices.isEmpty }

    var boundsMin: SIMD3<Float> {
        guard var m = positions.first else { return .zero }
        for p in positions { m = simd_min(m, p) }
        return m
    }
    var boundsMax: SIMD3<Float> {
        guard var m = positions.first else { return .zero }
        for p in positions { m = simd_max(m, p) }
        return m
    }
    var size: SIMD3<Float> { boundsMax - boundsMin }
    var center: SIMD3<Float> { (boundsMax + boundsMin) * 0.5 }

    /// Total surface area in square metres.
    var surfaceArea: Float {
        var total: Float = 0
        var i = 0
        while i + 2 < indices.count {
            let a = positions[Int(indices[i])]
            let b = positions[Int(indices[i + 1])]
            let c = positions[Int(indices[i + 2])]
            total += 0.5 * simd_length(simd_cross(b - a, c - a))
            i += 3
        }
        return total
    }

    // MARK: refinement

    /// Split every triangle 1→4 `levels` times (edge midpoints, shared via a cache so there are no cracks
    /// inside a mesh chunk). Gives photo colour more vertices to land on.
    func subdivided(levels: Int) -> ScanMesh {
        var m = self
        if levels <= 0 { return m }
        for _ in 0..<levels { m = m.subdividedOnce() }
        m.colors = m.classColors
        return m
    }

    private func subdividedOnce() -> ScanMesh {
        var out = ScanMesh()
        out.positions = positions
        out.normals = normals
        out.classColors = classColors
        out.indices.reserveCapacity(indices.count * 4)

        var cache = [UInt64: UInt32]()
        cache.reserveCapacity(indices.count / 2)

        func midpoint(_ a: UInt32, _ b: UInt32) -> UInt32 {
            let lo = min(a, b), hi = max(a, b)
            let key = (UInt64(lo) << 32) | UInt64(hi)
            if let existing = cache[key] { return existing }
            let newIndex = UInt32(out.positions.count)
            let pa = positions[Int(a)], pb = positions[Int(b)]
            let na = normals[Int(a)], nb = normals[Int(b)]
            let nSum = na + nb
            let nLen = simd_length(nSum)
            out.positions.append((pa + pb) * 0.5)
            out.normals.append(nLen > 1e-6 ? nSum / nLen : na)
            out.classColors.append(classColors[Int(a)])
            cache[key] = newIndex
            return newIndex
        }

        var i = 0
        while i + 2 < indices.count {
            let a = indices[i], b = indices[i + 1], c = indices[i + 2]
            let ab = midpoint(a, b)
            let bc = midpoint(b, c)
            let ca = midpoint(c, a)
            out.indices.append(contentsOf: [a, ab, ca,
                                            ab, b, bc,
                                            ca, bc, c,
                                            ab, bc, ca])
            i += 3
        }
        return out
    }
}

enum MeshExtractor {

    /// Colour used for each ARKit surface class.
    static func color(for cls: ARMeshClassification) -> SIMD3<UInt8> {
        switch cls {
        case .wall:    return SIMD3<UInt8>(200, 205, 215)
        case .floor:   return SIMD3<UInt8>(90, 170, 110)
        case .ceiling: return SIMD3<UInt8>(235, 225, 160)
        case .table:   return SIMD3<UInt8>(230, 150, 70)
        case .seat:    return SIMD3<UInt8>(210, 90, 90)
        case .window:  return SIMD3<UInt8>(90, 170, 235)
        case .door:    return SIMD3<UInt8>(160, 110, 200)
        default:       return SIMD3<UInt8>(165, 165, 165)   // .none
        }
    }

    /// Read ARKit's Metal-backed buffers into plain Swift arrays, in world space.
    /// Safe to call off the main thread.
    static func extract(from anchors: [ARMeshAnchor]) -> ScanMesh {
        var mesh = ScanMesh()

        var totalV = 0
        var totalF = 0
        for a in anchors {
            totalV += a.geometry.vertices.count
            totalF += a.geometry.faces.count
        }
        mesh.positions.reserveCapacity(totalV)
        mesh.normals.reserveCapacity(totalV)
        mesh.classColors.reserveCapacity(totalV)
        mesh.indices.reserveCapacity(totalF * 3)

        let defaultColor = color(for: ARMeshClassification.none)

        for anchor in anchors {
            let geo = anchor.geometry
            let xf = anchor.transform
            let base = UInt32(mesh.positions.count)

            // --- vertices & normals -> world space
            let vSrc = geo.vertices
            let nSrc = geo.normals
            let vBase = vSrc.buffer.contents().advanced(by: vSrc.offset)
            let nBase = nSrc.buffer.contents().advanced(by: nSrc.offset)

            for i in 0..<vSrc.count {
                let vp = vBase.advanced(by: i * vSrc.stride).assumingMemoryBound(to: Float.self)
                let w = xf * SIMD4<Float>(vp[0], vp[1], vp[2], 1)
                mesh.positions.append(SIMD3<Float>(w.x, w.y, w.z))

                let np = nBase.advanced(by: i * nSrc.stride).assumingMemoryBound(to: Float.self)
                let wn = xf * SIMD4<Float>(np[0], np[1], np[2], 0)
                let n3 = SIMD3<Float>(wn.x, wn.y, wn.z)
                let len = simd_length(n3)
                mesh.normals.append(len > 0 ? n3 / len : SIMD3<Float>(0, 1, 0))

                mesh.classColors.append(defaultColor)
            }

            // --- faces (+ per-face classification pushed onto the face's vertices)
            let faces = geo.faces
            let fBase = faces.buffer.contents()
            let perFace = faces.indexCountPerPrimitive   // 3 for triangles
            let bpi = faces.bytesPerIndex                // 4 on current devices

            let cls = geo.classification
            let clsBase = cls?.buffer.contents().advanced(by: cls?.offset ?? 0)

            for f in 0..<faces.count {
                var tri: [UInt32] = [0, 0, 0]
                for k in 0..<3 {
                    let off = (f * perFace + k) * bpi
                    let raw: UInt32
                    if bpi == 2 {
                        raw = UInt32(fBase.advanced(by: off).load(as: UInt16.self))
                    } else {
                        raw = fBase.advanced(by: off).load(as: UInt32.self)
                    }
                    tri[k] = raw + base
                }
                mesh.indices.append(contentsOf: tri)

                if let cls = cls, let clsBase = clsBase {
                    let rawClass = clsBase.advanced(by: f * cls.stride).load(as: UInt8.self)
                    let parsed: ARMeshClassification = ARMeshClassification(rawValue: Int(rawClass)) ?? ARMeshClassification.none
                    let c = color(for: parsed)
                    for t in tri { mesh.classColors[Int(t)] = c }
                }
            }
        }
        mesh.colors = mesh.classColors
        return mesh
    }
}
