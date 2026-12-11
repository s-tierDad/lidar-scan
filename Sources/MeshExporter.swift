import Foundation
import ModelIO
import simd

enum ExportError: LocalizedError {
    case emptyMesh
    case usdzUnsupported

    var errorDescription: String? {
        switch self {
        case .emptyMesh: return "Nothing to export — the scan has no geometry."
        case .usdzUnsupported: return "This iOS version cannot export USDZ through ModelIO."
        }
    }
}

private extension Data {
    mutating func appendValue<T>(_ v: T) {
        Swift.withUnsafeBytes(of: v) { self.append(contentsOf: $0) }
    }
}

enum MeshExporter {

    // MARK: OBJ (text, streamed to disk). Vertex colours appended as `v x y z r g b` (Blender, MeshLab read these).
    static func writeOBJ(_ m: ScanMesh, to url: URL, includeColors: Bool) throws {
        guard !m.isEmpty else { throw ExportError.emptyMesh }
        let fm = FileManager.default
        let staging = url.deletingLastPathComponent().appendingPathComponent("." + UUID().uuidString + ".obj")
        guard fm.createFile(atPath: staging.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
        defer { try? fm.removeItem(at: staging) }
        let handle = try FileHandle(forWritingTo: staging)
        var closed = false
        defer { if !closed { try? handle.close() } }
        var chunk = ""
        chunk.reserveCapacity(1 << 20)
        func flush() throws {
            try handle.write(contentsOf: Data(chunk.utf8))
            chunk.removeAll(keepingCapacity: true)
        }

        chunk += "# LiDAR Scan — \(m.vertexCount) vertices, \(m.triangleCount) triangles (metres, Y-up)\n"
        for i in 0..<m.vertexCount {
            let p = m.positions[i]
            if includeColors {
                let c = m.colors[i]
                chunk += "v \(p.x) \(p.y) \(p.z) \(Float(c.x) / 255) \(Float(c.y) / 255) \(Float(c.z) / 255)\n"
            } else {
                chunk += "v \(p.x) \(p.y) \(p.z)\n"
            }
            if chunk.utf8.count > 900_000 { try flush() }
        }
        for n in m.normals {
            chunk += "vn \(n.x) \(n.y) \(n.z)\n"
            if chunk.utf8.count > 900_000 { try flush() }
        }
        var i = 0
        while i + 2 < m.indices.count {
            let a = m.indices[i] + 1, b = m.indices[i + 1] + 1, c = m.indices[i + 2] + 1
            chunk += "f \(a)//\(a) \(b)//\(b) \(c)//\(c)\n"
            if chunk.utf8.count > 900_000 { try flush() }
            i += 3
        }
        try flush()
        try handle.close()
        closed = true
        if fm.fileExists(atPath: url.path) { _ = try fm.replaceItemAt(url, withItemAt: staging) }
        else { try fm.moveItem(at: staging, to: url) }
    }

    // MARK: PLY (binary little-endian) — compact, keeps colours + normals.
    static func writePLY(_ m: ScanMesh, to url: URL, includeColors: Bool) throws {
        guard !m.isEmpty else { throw ExportError.emptyMesh }
        var header = "ply\nformat binary_little_endian 1.0\n"
        header += "comment LiDAR Scan, metres, Y-up\n"
        header += "element vertex \(m.vertexCount)\n"
        header += "property float x\nproperty float y\nproperty float z\n"
        header += "property float nx\nproperty float ny\nproperty float nz\n"
        if includeColors {
            header += "property uchar red\nproperty uchar green\nproperty uchar blue\n"
        }
        header += "element face \(m.triangleCount)\n"
        header += "property list uchar int vertex_indices\n"
        header += "end_header\n"

        var d = Data()
        d.reserveCapacity(header.utf8.count + m.vertexCount * 27 + m.triangleCount * 13)
        d.append(Data(header.utf8))
        for i in 0..<m.vertexCount {
            let p = m.positions[i], n = m.normals[i]
            d.appendValue(p.x); d.appendValue(p.y); d.appendValue(p.z)
            d.appendValue(n.x); d.appendValue(n.y); d.appendValue(n.z)
            if includeColors {
                let c = m.colors[i]
                d.appendValue(c.x); d.appendValue(c.y); d.appendValue(c.z)
            }
        }
        var i = 0
        while i + 2 < m.indices.count {
            d.appendValue(UInt8(3))
            d.appendValue(Int32(m.indices[i]))
            d.appendValue(Int32(m.indices[i + 1]))
            d.appendValue(Int32(m.indices[i + 2]))
            i += 3
        }
        try d.write(to: url, options: .atomic)
    }

    // MARK: GLB (binary glTF 2.0) — positions, normals, COLOR_0 vertex colours, triangles.
    // Opens directly in Blender, Windows 3D Viewer, three.js, Unity/Unreal glTF importers, Sketchfab.
    static func writeGLB(_ m: ScanMesh, to url: URL, includeColors: Bool) throws {
        guard !m.isEmpty else { throw ExportError.emptyMesh }
        let n = m.vertexCount
        let ic = m.indices.count
        let posBytes = n * 12
        let nrmBytes = n * 12
        let colBytes = n * 4
        let idxBytes = ic * 4

        var bin = Data()
        bin.reserveCapacity(posBytes + nrmBytes + colBytes + idxBytes)
        for p in m.positions { bin.appendValue(p.x); bin.appendValue(p.y); bin.appendValue(p.z) }
        for v in m.normals { bin.appendValue(v.x); bin.appendValue(v.y); bin.appendValue(v.z) }
        for i in 0..<n {
            let c = includeColors ? m.colors[i] : SIMD3<UInt8>(255, 255, 255)
            bin.appendValue(c.x); bin.appendValue(c.y); bin.appendValue(c.z); bin.appendValue(UInt8(255))
        }
        m.indices.withUnsafeBufferPointer { bin.append(Data(buffer: $0)) }
        while bin.count % 4 != 0 { bin.append(0) }

        let mn = m.boundsMin, mx = m.boundsMax
        var j = "{"
        j += "\"asset\":{\"version\":\"2.0\",\"generator\":\"LiDAR Scan\"},"
        j += "\"scene\":0,\"scenes\":[{\"nodes\":[0]}],"
        j += "\"nodes\":[{\"mesh\":0,\"name\":\"LiDARScan\"}],"
        j += "\"meshes\":[{\"primitives\":[{\"attributes\":{\"POSITION\":0,\"NORMAL\":1,\"COLOR_0\":2},\"indices\":3,\"material\":0,\"mode\":4}]}],"
        j += "\"materials\":[{\"name\":\"scan\",\"doubleSided\":true,\"pbrMetallicRoughness\":{\"baseColorFactor\":[1,1,1,1],\"metallicFactor\":0,\"roughnessFactor\":1}}],"
        j += "\"accessors\":["
        j += "{\"bufferView\":0,\"componentType\":5126,\"count\":\(n),\"type\":\"VEC3\",\"min\":[\(mn.x),\(mn.y),\(mn.z)],\"max\":[\(mx.x),\(mx.y),\(mx.z)]},"
        j += "{\"bufferView\":1,\"componentType\":5126,\"count\":\(n),\"type\":\"VEC3\"},"
        j += "{\"bufferView\":2,\"componentType\":5121,\"normalized\":true,\"count\":\(n),\"type\":\"VEC4\"},"
        j += "{\"bufferView\":3,\"componentType\":5125,\"count\":\(ic),\"type\":\"SCALAR\"}],"
        j += "\"bufferViews\":["
        j += "{\"buffer\":0,\"byteOffset\":0,\"byteLength\":\(posBytes),\"target\":34962},"
        j += "{\"buffer\":0,\"byteOffset\":\(posBytes),\"byteLength\":\(nrmBytes),\"target\":34962},"
        j += "{\"buffer\":0,\"byteOffset\":\(posBytes + nrmBytes),\"byteLength\":\(colBytes),\"target\":34962},"
        j += "{\"buffer\":0,\"byteOffset\":\(posBytes + nrmBytes + colBytes),\"byteLength\":\(idxBytes),\"target\":34963}],"
        j += "\"buffers\":[{\"byteLength\":\(bin.count)}]}"

        var jsonData = Data(j.utf8)
        while jsonData.count % 4 != 0 { jsonData.append(0x20) }

        let total = 12 + 8 + jsonData.count + 8 + bin.count
        var out = Data()
        out.reserveCapacity(total)
        out.appendValue(UInt32(0x46546C67))          // "glTF"
        out.appendValue(UInt32(2))
        out.appendValue(UInt32(total))
        out.appendValue(UInt32(jsonData.count))
        out.appendValue(UInt32(0x4E4F534A))          // "JSON"
        out.append(jsonData)
        out.appendValue(UInt32(bin.count))
        out.appendValue(UInt32(0x004E4942))          // "BIN\0"
        out.append(bin)
        try out.write(to: url, options: .atomic)
    }

    // MARK: USDZ via ModelIO (Quick Look / AR Quick Look / Reality Composer).
    // Best effort: vertex colour is written as a colour attribute; some viewers ignore it. Use GLB/PLY for colour.
    static func writeUSDZ(_ m: ScanMesh, to url: URL) throws {
        guard !m.isEmpty else { throw ExportError.emptyMesh }
        guard MDLAsset.canExportFileExtension("usdz") else { throw ExportError.usdzUnsupported }

        let stride = 36
        var vdata = Data()
        vdata.reserveCapacity(m.vertexCount * stride)
        for i in 0..<m.vertexCount {
            let p = m.positions[i], n = m.normals[i], c = m.colors[i]
            vdata.appendValue(p.x); vdata.appendValue(p.y); vdata.appendValue(p.z)
            vdata.appendValue(n.x); vdata.appendValue(n.y); vdata.appendValue(n.z)
            vdata.appendValue(Float(c.x) / 255); vdata.appendValue(Float(c.y) / 255); vdata.appendValue(Float(c.z) / 255)
        }
        let idata = m.indices.withUnsafeBufferPointer { Data(buffer: $0) }

        let allocator = MDLMeshBufferDataAllocator()
        let vBuf = allocator.newBuffer(with: vdata, type: .vertex)
        let iBuf = allocator.newBuffer(with: idata, type: .index)

        let material = MDLMaterial(name: "scan", scatteringFunction: MDLScatteringFunction())
        material.setProperty(MDLMaterialProperty(name: "baseColor", semantic: .baseColor,
                                                 float3: SIMD3<Float>(1, 1, 1)))

        let sub = MDLSubmesh(indexBuffer: iBuf,
                             indexCount: m.indices.count,
                             indexType: .uInt32,
                             geometryType: .triangles,
                             material: material)

        let vd = MDLVertexDescriptor()
        vd.attributes[0] = MDLVertexAttribute(name: MDLVertexAttributePosition,
                                              format: .float3, offset: 0, bufferIndex: 0)
        vd.attributes[1] = MDLVertexAttribute(name: MDLVertexAttributeNormal,
                                              format: .float3, offset: 12, bufferIndex: 0)
        vd.attributes[2] = MDLVertexAttribute(name: MDLVertexAttributeColor,
                                              format: .float3, offset: 24, bufferIndex: 0)
        vd.layouts[0] = MDLVertexBufferLayout(stride: stride)

        let mdlMesh = MDLMesh(vertexBuffer: vBuf, vertexCount: m.vertexCount,
                              descriptor: vd, submeshes: [sub])
        mdlMesh.name = "LiDARScan"

        let asset = MDLAsset()
        asset.add(mdlMesh)
        try asset.export(to: url)
    }
}
