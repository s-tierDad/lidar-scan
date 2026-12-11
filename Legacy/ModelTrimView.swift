import SwiftUI
import SceneKit
import ModelIO
import SceneKit.ModelIO

struct ModelTrimView: View {
    let file: URL
    @Environment(\.dismiss) private var dismiss
    @State private var view = SCNView()
    @State private var cutting = false
    @State private var points: [CGPoint] = []
    @State private var undoStack: [[(SCNNode, SCNGeometry)]] = []
    @State private var message = ""
    @State private var saved: URL?
    @State private var confirmExit = false

    var body: some View {
        VStack {
            HStack {
                Button("Close") { if undoStack.isEmpty || saved != nil { dismiss() } else { confirmExit = true } }
                Spacer()
                Button("Undo") {
                    if let previous = undoStack.popLast() { for (node, geo) in previous { node.geometry = geo }; saved = nil; message = "" }
                }.disabled(undoStack.isEmpty)
                Button("Save copy") { save() }.disabled(undoStack.isEmpty || saved != nil)
            }.padding(.horizontal)
            Picker("Tool", selection: $cutting) { Text("Orbit").tag(false); Text("Lasso cut").tag(true) }.pickerStyle(.segmented)
            ZStack {
                TrimViewport(view: view)
                if cutting {
                    Canvas { context, _ in
                        var path = Path()
                        path.addLines(points)
                        path.closeSubpath()
                        context.fill(path, with: .color(.red.opacity(0.25)))
                        context.stroke(path, with: .color(.white), lineWidth: 2)
                    }.contentShape(Rectangle()).gesture(DragGesture(minimumDistance: 0)
                        .onChanged { points.append($0.location) }
                        .onEnded { _ in cut(); points.removeAll() })
                }
            }
            Text(cutting ? "Outline unwanted pieces with Pencil or finger. The cut goes through all layers inside the outline." : "Rotate and zoom to separate the unwanted piece from your subject.").font(.footnote)
            if !message.isEmpty { Text(message).font(.footnote) }
            if let saved { ShareLink("Share trimmed USDZ", item: saved) }
        }.padding()
        .onAppear {
            do {
                view.scene = try SCNScene(url: file)
                view.autoenablesDefaultLighting = true
                view.allowsCameraControl = true
                view.backgroundColor = .secondarySystemBackground
            } catch { message = error.localizedDescription }
        }
        .confirmationDialog("Discard unsaved cuts?", isPresented: $confirmExit) {
            Button("Discard cuts", role: .destructive) { dismiss() }
        }
    }

    private func cut() {
        guard points.count >= 3, let scene = view.scene else { return }
        var path = Path()
        path.addLines(points)
        path.closeSubpath()
        var changed: [(SCNNode, SCNGeometry)] = []
        scene.rootNode.enumerateChildNodes { node, _ in
            guard let geo = node.geometry, let src = geo.sources(for: .vertex).first,
                  src.usesFloatComponents, src.bytesPerComponent == 4, src.componentsPerVector >= 3 else { return }
            let vertices = src.data
            func point(_ index: UInt32) -> SCNVector3? {
                let n = Int(index)
                let i = src.dataOffset + n * src.dataStride
                guard n < src.vectorCount, i >= 0, i + 12 <= vertices.count else { return nil }
                return vertices.withUnsafeBytes { b in
                    func f(_ k: Int) -> Float { b.loadUnaligned(fromByteOffset: i + k, as: Float.self) }
                    return SCNVector3(f(0), f(4), f(8))
                }
            }
            var removed = false
            var elements = [SCNGeometryElement]()
            for el in geo.elements {
                let width = el.bytesPerIndex
                guard el.primitiveType == .triangles, [1,2,4].contains(width),
                      el.primitiveCount * 3 * width <= el.data.count else { elements.append(el); continue }
                var kept = [UInt32]()
                el.data.withUnsafeBytes { bytes in
                    func index(_ n: Int) -> UInt32 {
                        let off = n * width
                        if width == 1 { return UInt32(bytes[off]) }
                        if width == 2 { return UInt32(bytes.loadUnaligned(fromByteOffset: off, as: UInt16.self)) }
                        return bytes.loadUnaligned(fromByteOffset: off, as: UInt32.self)
                    }
                    for face in 0..<el.primitiveCount {
                        let ids = (0..<3).map { index(face * 3 + $0) }
                        let pos = ids.compactMap(point)
                        if pos.count == 3 {
                            let c = SCNVector3(pos.map(\.x).reduce(0,+)/3, pos.map(\.y).reduce(0,+)/3, pos.map(\.z).reduce(0,+)/3)
                            let pixel = view.projectPoint(node.convertPosition(c, to: nil))
                            if (0...1).contains(pixel.z), path.contains(CGPoint(x: CGFloat(pixel.x), y: CGFloat(pixel.y))) { removed = true; continue }
                        }
                        kept.append(contentsOf: ids)
                    }
                }
                elements.append(SCNGeometryElement(indices: kept, primitiveType: .triangles))
            }
            if removed {
                changed.append((node,geo))
                let trimmed = SCNGeometry(sources: geo.sources, elements: elements)
                trimmed.materials = geo.materials
                node.geometry = trimmed
            }
        }
        if changed.isEmpty { message = "No triangle centres fell inside the outline." }
        else { undoStack.append(changed); saved = nil; message = "Cut applied. Rotate to check both sides before saving." }
    }

    private func save() {
        guard let scene = view.scene else { return }
        let url = file.deletingLastPathComponent().appendingPathComponent("Trim-" + UUID().uuidString.prefix(8) + ".usdz")
        do {
            try writeTrimmedModel(scene, to: url)
            saved = url
            message = "Edited copy saved. Original model and photos retained."
        } catch { try? FileManager.default.removeItem(at: url); message = error.localizedDescription }
    }
}

private struct TrimViewport: UIViewRepresentable {
    let view: SCNView
    func makeUIView(context: Context) -> SCNView { view }
    func updateUIView(_ uiView: SCNView, context: Context) {}
}

func writeTrimmedModel(_ scene: SCNScene, to url: URL) throws {
    func faces(_ root: SCNNode) -> Int {
        var sum = 0
        root.enumerateChildNodes { node, _ in
            for element in node.geometry?.elements ?? [] where element.primitiveType == .triangles {
                sum += element.primitiveCount
            }
        }
        return sum
    }
    func hasDiffuseMap(_ root: SCNNode) -> Bool {
        var found = false
        root.enumerateChildNodes { node, _ in
            guard let geometry = node.geometry, !geometry.sources(for: .texcoord).isEmpty else { return }
            for material in geometry.materials {
                if let content = material.diffuse.contents, !(content is UIColor), !(content is NSNumber) {
                    found = true
                }
            }
        }
        return found
    }
    let expectsTexture = hasDiffuseMap(scene.rootNode)
    let inputFaces = faces(scene.rootNode)
    guard inputFaces > 0 else { throw CocoaError(.fileWriteInvalidFileName) }
    try MDLAsset(scnScene: scene).export(to: url)
    let reopened = try SCNScene(url: url)
    guard faces(reopened.rootNode) == inputFaces, !expectsTexture || hasDiffuseMap(reopened.rootNode) else { throw CocoaError(.fileReadCorruptFile) }
}
