import SwiftUI
import ARKit
import RealityKit

struct ARScannerView: UIViewRepresentable {
    @ObservedObject var vm: ScannerViewModel

    func makeUIView(context: Context) -> ARView {
        let view = ARView(frame: .zero, cameraMode: .ar, automaticallyConfigureSession: false)
        view.session.delegate = context.coordinator
        vm.arView = view

        // Show a live camera feed immediately (plain tracking, no meshing until Start).
        if vm.lidarSupported {
            view.session.run(ARWorldTrackingConfiguration())
        }
        return view
    }

    func updateUIView(_ view: ARView, context: Context) {
        if vm.showOverlay {
            view.debugOptions.insert(.showSceneUnderstanding)
        } else {
            view.debugOptions.remove(.showSceneUnderstanding)
        }
    }

    static func dismantleUIView(_ view: ARView, coordinator: Coordinator) {
        view.session.delegate = nil
        view.session.pause()
    }

    func makeCoordinator() -> Coordinator { Coordinator(vm: vm) }

    final class Coordinator: NSObject, ARSessionDelegate {
        let vm: ScannerViewModel
        private var lastStat: TimeInterval = 0

        init(vm: ScannerViewModel) { self.vm = vm }

        func session(_ session: ARSession, didUpdate frame: ARFrame) {
            if vm.phase == .scanning { vm.recorder.consider(frame) }
            guard frame.timestamp - lastStat > 0.5 else { return }
            lastStat = frame.timestamp
            var v = 0, t = 0
            for anchor in frame.anchors {
                if let m = anchor as? ARMeshAnchor {
                    v += m.geometry.vertices.count
                    t += m.geometry.faces.count
                }
            }
            vm.updateStats(vertices: v, triangles: t, tracking: frame.camera.trackingState, imageSize: frame.camera.imageResolution)
        }

        func session(_ session: ARSession, didFailWithError error: Error) {
            DispatchQueue.main.async { self.vm.sessionFailed(error) }
        }
    }
}
