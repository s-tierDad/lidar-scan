#if !targetEnvironment(simulator)
import SwiftUI
import RealityKit
import QuickLook

@available(iOS 17.0, *)
struct GuidedObjectView: View {
    static var supported: Bool { ObjectCaptureSession.isSupported && PhotogrammetrySession.isSupported }
    let label: String
    @Environment(\.dismiss) private var dismiss
    @State private var session = ObjectCaptureSession()
    @State private var folder: URL?
    @State private var error: String?
    @State private var aimHint: String?
    private var feedback: String? {
        let cues = session.feedback
        if cues.contains(.environmentTooDark) { return "Too dark to capture. Add a light before continuing." }
        if cues.contains(.objectTooClose) { return "Step back until the whole object fits in the box." }
        if cues.contains(.objectTooFar) { return "Move closer to the selected object." }
        if cues.contains(.movingTooFast) { return "Slow down so the camera can capture sharp photos." }
        if cues.contains(.environmentLowLight) { return "Low light. Add soft light from the side to reduce glare." }
        if #available(iOS 17.4, *), cues.contains(.objectNotDetected) { return "Automatic detection missed. Adjust the box by hand or aim again." }
        return nil
    }
    @State private var inspectCoverage = false
    @State private var directions = CaptureDirections()
    @State private var confirmStop = false

    var body: some View {
        if case .completed = session.state, let folder {
            ObjectBuildView(folder: folder)
        } else {
            VStack {
                if inspectCoverage, case .capturing = session.state {
                    ObjectCapturePointCloudView(session: session).showShotLocations()
                } else {
                ObjectCaptureView(session: session)
                    .overlay {
                        if case .ready = session.state {
                            Image(systemName: "scope").font(.system(size: 48, weight: .medium))
                                .foregroundStyle(.white).shadow(color: .black, radius: 2)
                                .allowsHitTesting(false).accessibilityHidden(true)
                        }
                    }
                }
                if let feedback {
                    Label(feedback, systemImage: "exclamationmark.triangle").font(.callout)
                        .accessibilityElement(children: .combine)
                }
                if let error { Text(error).foregroundStyle(.red) }
                switch session.state {
                case .ready:
                    Text(aimHint ?? "Point the crosshair at the middle of the object. Include some of the surface underneath.")
                    Button("Find object at crosshair") {
                        aimHint = session.startDetecting() ? nil : "Surface not found. Aim slightly downward so the camera can see the object and its base, then try again."
                    }
                case .detecting:
                    Text("Adjust the box around the whole object. Keep the tabletop outside as far as possible.")
                    HStack {
                        Button("Aim again") { session.resetDetection(); aimHint = nil }
                        Button("Lock box and scan") { session.startCapturing() }
                    }
                case .capturing:
                    Text("\(session.numberOfShotsTaken) photos · Subject box locked. Walk around the object and keep it still.")
                    Button(inspectCoverage ? "Return to camera" : "Inspect 3D coverage") { inspectCoverage.toggle() }
                    if let guidance = directions.guidance { Text(guidance).font(.footnote) }
                    if session.userCompletedScanPass {
                        Button("Add a pass from another height") { session.beginNewScanPass() }
                    }
                    Button("Finish and build model") { session.finish() }
                        .disabled(session.numberOfShotsTaken == 0)
                case .finishing: ProgressView("Saving photos")
                case .failed(let reason): Text(reason.localizedDescription)
                default: if error == nil { ProgressView("Preparing camera") }
                }
                Button("Close") {
                    if case .capturing = session.state { confirmStop = true }
                    else { session.cancel(); dismiss() }
                }
                .disabled(session.state == .finishing)
            }
            .padding().buttonStyle(.bordered).multilineTextAlignment(.center)
            .task(id: session.state == .capturing) {
                guard case .capturing = session.state, let folder else { return }
                if #available(iOS 18.0, *) { await trackDirections(in: folder.appendingPathComponent("images")) }
            }
            .confirmationDialog("End this capture?", isPresented: $confirmStop) {
                Button("Save photos and build") { session.finish() }
                Button("Cancel capture", role: .destructive) { session.cancel(); dismiss() }
            }
            .task {
                guard folder == nil else { return }
                do {
                    let root = try ScanStore.makeScanFolder(label: label.isEmpty ? "Object" : label)
                    let images = root.appendingPathComponent("images", isDirectory: true)
                    try FileManager.default.createDirectory(at: images, withIntermediateDirectories: true)
                    try Data().write(to: root.appendingPathComponent("object-capture"))
                    folder = root
                    session.start(imagesDirectory: images, configuration: ObjectCaptureSession.Configuration())
                } catch { self.error = error.localizedDescription }
            }
        }
    }
    @available(iOS 18.0, *)
    @MainActor private func trackDirections(in images: URL) async {
        var processed = Set<URL>()
        while !Task.isCancelled {
            let files = (try? FileManager.default.contentsOfDirectory(at: images, includingPropertiesForKeys: nil)) ?? []
            let photos = files.filter { !processed.contains($0) && ["heic","jpg","jpeg"].contains($0.pathExtension.lowercased()) }.sorted { $0.lastPathComponent < $1.lastPathComponent }
            for file in photos.prefix(3) {
                guard !Task.isCancelled else { return }
                guard let sample = try? await PhotogrammetrySample(contentsOf: file) else { continue }
                processed.insert(file)
                guard let box = sample.boundingBox, let camera = sample.camera else { continue }
                let delta = camera.transform.columns.3 - box.columns.3
                directions.observe(x: Double(delta.x), y: Double(delta.y), z: Double(delta.z))
            }
            try? await Task.sleep(nanoseconds: 1_500_000_000)
        }
    }

}

@available(iOS 17.0, *)
struct ObjectBuildView: View {
    static var supported: Bool { PhotogrammetrySession.isSupported }
    let folder: URL
    @Environment(\.dismiss) private var dismiss
    @State private var session: PhotogrammetrySession?
    @State private var progress = 0.0
    @State private var model: URL?
    @State private var preview: URL?
    @State private var error: String?
    @State private var attempt = 0

    var body: some View {
        VStack(spacing: 18) {
            if let model {
                Text("Object model saved").font(.headline)
                Button("View in 3D") { preview = model }
                ShareLink("Share textured USDZ", item: model)
            } else if let error {
                Text(error)
                Text("Your source photos are still in Saved scans.")
                Button("Try again") { self.error = nil; attempt += 1 }
            } else {
                Text("Photos saved · Building object model").font(.headline)
                ProgressView(value: progress)
                Text("Keep the app open.").font(.footnote)
            }
            Button(model == nil && error == nil ? "Stop build and keep photos" : "Done") {
                session?.cancel()
                dismiss()
            }
        }
        .padding().buttonStyle(.bordered).quickLookPreview($preview)
        .interactiveDismissDisabled(model == nil && error == nil)
        .task(id: attempt) { await build() }
    }

    @MainActor private func build() async {
        progress = 0
        let fm = FileManager.default
        let staging = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".usdz")
        defer { session = nil; try? fm.removeItem(at: staging) }
        do {
            var options = PhotogrammetrySession.Configuration()
            options.isObjectMaskingEnabled = true
            let worker = try PhotogrammetrySession(input: folder.appendingPathComponent("images"), configuration: options)
            session = worker
            try worker.process(requests: [.modelFile(url: staging, detail: .reduced)])
            for try await output in worker.outputs {
                if Task.isCancelled { worker.cancel(); return }
                switch output {
                case .requestProgress(_, let fraction): progress = fraction
                case .requestError(_, let reason): throw reason
                case .requestComplete(_, .modelFile(let file)):
                    let original = folder.appendingPathComponent("object.usdz")
                    let target = fm.fileExists(atPath: original.path) ? folder.appendingPathComponent("Object-" + UUID().uuidString.prefix(8) + ".usdz") : original
                    if fm.fileExists(atPath: target.path) {
                        _ = try fm.replaceItemAt(target, withItemAt: file)
                    } else { try fm.moveItem(at: file, to: target) }
                    model = target
                    return
                case .processingCancelled: return
                default: break
                }
            }
            if !Task.isCancelled { error = "No object model was produced from these photos." }
        } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
    }
}
#endif
