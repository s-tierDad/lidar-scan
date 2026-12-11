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
    @State private var confirmStop = false

    var body: some View {
        if case .completed = session.state, let folder {
            ObjectBuildView(folder: folder)
        } else {
            VStack {
                ObjectCaptureView(session: session)
                if let error { Text(error).foregroundStyle(.red) }
                switch session.state {
                case .ready:
                    Button("Aim at the object and find its outline") { _ = session.startDetecting() }
                case .detecting:
                    Text("Adjust the box around the whole object. Keep the tabletop outside as far as possible.")
                    Button("Capture this object") { session.startCapturing() }
                case .capturing:
                    Text("\(session.numberOfShotsTaken) photos · Move around the object and keep it still.")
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
                    session.start(imagesDirectory: images)
                } catch { self.error = error.localizedDescription }
            }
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
                Text("Building object from photos").font(.headline)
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
                    let target = folder.appendingPathComponent("object.usdz")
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
