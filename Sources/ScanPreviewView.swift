import SwiftUI
import SceneKit

enum PreviewColorMode: String, CaseIterable, Identifiable {
    case photo = "Photo"
    case surface = "Shape"
    var id: String { rawValue }
}

/// Orbit / pinch / pan preview of the finished scan. Photo mode shows baked camera colour unlit (like the photos);
/// Shape mode shows the bare surface in plain grey with lighting, so relief and edges are easy to judge.
struct ScanPreviewView: UIViewRepresentable {
    let mesh: ScanMesh
    let mode: PreviewColorMode
    let wireframe: Bool

    final class Coordinator {
        var builtMode: PreviewColorMode?
        var builtVertices = -1
        var meshNode: SCNNode?
        var ambient: SCNNode?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> SCNView {
        let view = SCNView(frame: .zero)
        view.backgroundColor = UIColor(white: 0.07, alpha: 1)
        view.allowsCameraControl = true
        view.antialiasingMode = .multisampling4X

        let scene = SCNScene()
        view.scene = scene

        // Mesh node (geometry filled in below)
        let node = SCNNode()
        node.name = "scan"
        scene.rootNode.addChildNode(node)
        context.coordinator.meshNode = node

        // Flat ambient light so photo colours are not darkened by shading.
        let amb = SCNNode()
        amb.light = SCNLight()
        amb.light?.type = .ambient
        amb.light?.color = UIColor.white
        amb.light?.intensity = 1000
        scene.rootNode.addChildNode(amb)
        context.coordinator.ambient = amb

        // Camera framed on the scan
        let size = mesh.size
        let radius = max(0.5, max(size.x, max(size.y, size.z)) * 0.5)
        let cam = SCNNode()
        cam.camera = SCNCamera()
        cam.camera?.zNear = 0.02
        cam.camera?.zFar = Double(radius) * 30
        cam.position = SCNVector3(0, Float(radius) * 0.4, Float(radius) * 2.2)
        cam.look(at: SCNVector3Zero)
        scene.rootNode.addChildNode(cam)
        view.pointOfView = cam

        view.defaultCameraController.interactionMode = .orbitTurntable
        view.defaultCameraController.inertiaEnabled = true
        view.defaultCameraController.target = SCNVector3Zero

        apply(to: view, coordinator: context.coordinator)
        return view
    }

    func updateUIView(_ view: SCNView, context: Context) {
        apply(to: view, coordinator: context.coordinator)
    }

    private func apply(to view: SCNView, coordinator: Coordinator) {
        guard let node = coordinator.meshNode else { return }

        if coordinator.builtMode != mode || coordinator.builtVertices != mesh.vertexCount {
            let grey = [SIMD3<UInt8>](repeating: SIMD3<UInt8>(205, 205, 205), count: mesh.vertexCount)
            let colors = (mode == .photo && mesh.colors.count == mesh.vertexCount) ? mesh.colors : grey
            node.geometry = Self.makeGeometry(mesh: mesh, colors: colors)
            coordinator.builtMode = mode
            coordinator.builtVertices = mesh.vertexCount
        }

        let photo = (mode == .photo)
        view.autoenablesDefaultLighting = !photo
        coordinator.ambient?.light?.intensity = photo ? 1000 : 0

        if let mat = node.geometry?.firstMaterial {
            mat.fillMode = wireframe ? .lines : .fill
        }
    }

    static func makeGeometry(mesh: ScanMesh, colors: [SIMD3<UInt8>]) -> SCNGeometry {
        // Re-centre on the origin so orbiting pivots around the scan.
        let c = mesh.center
        let verts = mesh.positions.map { SCNVector3($0.x - c.x, $0.y - c.y, $0.z - c.z) }
        let norms = mesh.normals.map { SCNVector3($0.x, $0.y, $0.z) }

        var colorData = Data(capacity: mesh.vertexCount * 12)
        for col in colors {
            var r = Float(col.x) / 255, g = Float(col.y) / 255, b = Float(col.z) / 255
            withUnsafeBytes(of: &r) { colorData.append(contentsOf: $0) }
            withUnsafeBytes(of: &g) { colorData.append(contentsOf: $0) }
            withUnsafeBytes(of: &b) { colorData.append(contentsOf: $0) }
        }
        let colorSource = SCNGeometrySource(data: colorData,
                                            semantic: .color,
                                            vectorCount: mesh.vertexCount,
                                            usesFloatComponents: true,
                                            componentsPerVector: 3,
                                            bytesPerComponent: MemoryLayout<Float>.size,
                                            dataOffset: 0,
                                            dataStride: 12)

        let element = SCNGeometryElement(indices: mesh.indices, primitiveType: .triangles)
        let geometry = SCNGeometry(sources: [SCNGeometrySource(vertices: verts),
                                             SCNGeometrySource(normals: norms),
                                             colorSource],
                                   elements: [element])
        let mat = SCNMaterial()
        mat.diffuse.contents = UIColor.white
        mat.lightingModel = .lambert
        mat.isDoubleSided = true
        geometry.materials = [mat]
        return geometry
    }
}
