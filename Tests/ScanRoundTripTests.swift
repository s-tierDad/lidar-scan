import XCTest
import SceneKit
import UIKit
import simd
@testable import LidarScan

final class ScanRoundTripTests: XCTestCase {
    func testRepeatedViewsDoNotFillAnOrbit() {
        var views = CaptureDirections()
        XCTAssertNil(views.guidance)
        for _ in 0..<88 { views.observe(x: 0, y: 0, z: 1) }
        XCTAssertEqual(views.level, [0])
        for i in 0..<8 {
            let theta = Double(i) * .pi / 4
            views.observe(x: sin(theta), y: 0, z: cos(theta))
            views.observe(x: sin(theta), y: 1, z: cos(theta))
        }
        XCTAssertEqual(views.level.count, 8)
        XCTAssertEqual(views.upper.count, 8)
    }

    func testTrimmedUSDZPreservesTriangleAndUVs() throws {
        let scene = SCNScene()
        let triangle = SCNGeometry(sources: [
            SCNGeometrySource(vertices: [SCNVector3(0,0,0), SCNVector3(1,0,0), SCNVector3(0,1,0)]),
            SCNGeometrySource(textureCoordinates: [.zero, CGPoint(x: 1,y: 0), CGPoint(x: 0,y: 1)])
        ], elements: [SCNGeometryElement(indices: [UInt32(0),1,2], primitiveType: .triangles)])
        triangle.firstMaterial = SCNMaterial()
        let texture = UIGraphicsImageRenderer(size: CGSize(width: 16, height: 16)).image { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 8, height: 16))
            UIColor.blue.setFill()
            context.fill(CGRect(x: 8, y: 0, width: 8, height: 16))
        }
        triangle.firstMaterial?.diffuse.contents = texture
        scene.rootNode.addChildNode(SCNNode(geometry: triangle))
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".usdz")
        defer { try? FileManager.default.removeItem(at: file) }
        try writeTrimmedModel(scene, to: file)
        let model = try SCNScene(url: file)
        var foundUV = false
        model.rootNode.enumerateChildNodes { node, _ in
            if let source = node.geometry?.sources(for: .texcoord).first { foundUV = source.vectorCount >= 3 }
        }
        XCTAssertTrue(foundUV)
    }

    func testPhotoDepthCaptureExportsAndArchiveReplacement() throws {
        let folder = try ScanStore.makeScanFolder(label: "Fixture / south bay")
        let zip = folder.deletingLastPathComponent().appendingPathComponent(folder.lastPathComponent + ".zip")
        defer {
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.removeItem(at: zip)
        }
        let images = folder.appendingPathComponent("images")
        try FileManager.default.createDirectory(at: images, withIntermediateDirectories: true)
        let image = images.appendingPathComponent("frame_00001.jpg")
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let size = CGSize(width: 32, height: 32)
        let jpeg = UIGraphicsImageRenderer(size: size, format: format).jpegData(withCompressionQuality: 1) { ctx in
            UIColor.red.setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
        }
        try jpeg.write(to: image)
        var view = Keyframe(index: 1, name: "frame_00001", imageURL: image, camToWorld: matrix_identity_float4x4,
                            fx: 16, fy: 16, cx: 16, cy: 16, width: 32, height: 32,
                            depth: [1, 1, 1, 1], confidence: [], depthW: 2, depthH: 2)
        var mesh = ScanMesh()
        mesh.positions = [[-0.1,0,-1],[0.1,0,-1],[0,0.1,-1]]
        mesh.normals = Array(repeating: [0,0,1], count: 3)
        mesh.indices = [0,1,2]
        mesh.classColors = Array(repeating: [10,20,30], count: 3)
        mesh.colors = mesh.classColors
        var hidden = mesh
        view.depth = Array(repeating: 0.3, count: 4)
        ColorBaker.bake(&hidden, keyframes: [view]) { _,_ in }
        XCTAssertFalse(hidden.hasPhotoColor)
        XCTAssertEqual(hidden.colors, mesh.classColors)
        var silhouette = mesh
        view.depth = Array(repeating: 2, count: 4)
        ColorBaker.bake(&silhouette, keyframes: [view]) { _,_ in }
        XCTAssertFalse(silhouette.hasPhotoColor)
        view.depth = Array(repeating: 1, count: 4)
        ColorBaker.bake(&mesh, keyframes: [view]) { _,_ in }
        XCTAssertEqual(mesh.observedPhotoVertices, 3)
        XCTAssertTrue(mesh.colors.allSatisfy { $0.x > 200 && $0.y < 50 && $0.z < 50 })

        var noDepth = view
        noDepth.name = "frame_00000"
        noDepth.imageURL = images.appendingPathComponent("frame_00000.jpg")
        try jpeg.write(to: noDepth.imageURL)
        noDepth.depth = []
        let depthDir = folder.appendingPathComponent("depth")
        try FileManager.default.createDirectory(at: depthDir, withIntermediateDirectories: true)
        try view.depth.withUnsafeBufferPointer { try Data(buffer: $0).write(to: depthDir.appendingPathComponent("frame_00001.bin")) }
        try KeyframeRecorder.writeManifest([noDepth,view], to: folder)
        let json = try Data(contentsOf: folder.appendingPathComponent("transforms.json"))
        let meta = try XCTUnwrap(JSONSerialization.jsonObject(with: json) as? [String:Any])
        XCTAssertEqual(meta["depth_w"] as? Int, 2)
        let frames = try XCTUnwrap(meta["frames"] as? [[String:Any]])
        XCTAssertNil(frames[0]["depth_file_path"])
        XCTAssertNil(frames[1]["conf_file_path"])

        let glb = folder.appendingPathComponent("scan.glb")
        try MeshExporter.writeGLB(mesh, to: glb, includeColors: true)
        XCTAssertEqual(try Data(contentsOf: glb).prefix(4), Data("glTF".utf8))
        try MeshExporter.writePLY(mesh, to: folder.appendingPathComponent("scan.ply"), includeColors: true)
        let obj = folder.appendingPathComponent("scan.obj")
        try MeshExporter.writeOBJ(mesh, to: obj, includeColors: true)
        XCTAssertTrue(try String(contentsOf: obj).contains("f 1//1 2//2 3//3"))
        let archive = try ScanStore.zipFolder(folder)
        XCTAssertEqual(try Data(contentsOf: archive).prefix(2), Data("PK".utf8))
        try Data("additional file".utf8).write(to: folder.appendingPathComponent("note.txt"))
        XCTAssertEqual(try ScanStore.zipFolder(folder), archive)
        let updatedArchive = try Data(contentsOf: archive)
        for name in ["note.txt", "transforms.json", "frame_00000.jpg", "frame_00001.bin", "scan.obj"] {
            XCTAssertNotNil(updatedArchive.range(of: Data(name.utf8)), "Missing archive entry " + name)
        }
        try MeshExporter.writeOBJ(mesh, to: obj, includeColors: false)
        XCTAssertTrue(try String(contentsOf: obj).contains("f 1//1 2//2 3//3"))
    }
}
