import SwiftUI
import ARKit
import RealityKit

enum ScanPhase { case idle, scanning, processing, review }

/// Not @MainActor on purpose: ARKit delegate callbacks arrive on the main queue already,
/// and background work hops back with DispatchQueue.main.
final class ScannerViewModel: ObservableObject {

    // MARK: published UI state
    @Published var scanName = ""
    @Published var phase: ScanPhase = .idle
    @Published var quality: ScanQuality = .high
    @Published var photoFormat: PhotoFormat = .maxRes
    @Published var captureResolution = ""
    @Published var triangles = 0
    @Published var vertices = 0
    @Published var photos = 0
    @Published var trackingText = "Ready"
    @Published var message: String?
    @Published var showOverlay = true

    @Published var progress: Double = 0
    @Published var progressText = ""

    @Published var mesh: ScanMesh?
    @Published var previewMode: PreviewColorMode = .photo
    @Published var wireframe = false

    @Published var exportGLB = true
    @Published var exportPLY = true
    @Published var exportOBJ = false
    @Published var exportUSDZ = false
    @Published var includeColors = true
    @Published var isExporting = false
    @Published var exportedFiles: [URL] = []
    @Published var savedFolderName: String?
    @Published var datasetZip: URL?
    @Published var datasetReady = false
    @Published var isZipping = false
    @Published var photoCountFinal = 0

    let lidarSupported: Bool =
        ARWorldTrackingConfiguration.isSupported &&
        ARWorldTrackingConfiguration.supportsSceneReconstruction(.meshWithClassification)

    weak var arView: ARView?
    let recorder = KeyframeRecorder()
    private var sessionFolder: URL?

    // MARK: capture
    func start() {
        guard let arView = arView else { return }
        guard lidarSupported else {
            message = "This iPhone has no LiDAR scanner. You need an iPhone 12 Pro or newer Pro model (or a LiDAR iPad)."
            return
        }
        message = nil
        exportedFiles = []
        savedFolderName = nil
        mesh = nil
        triangles = 0
        vertices = 0
        photos = 0
        previewMode = .photo
        wireframe = false
        datasetZip = nil
        datasetReady = false
        do {
            let folder = try ScanStore.makeScanFolder(label: scanName)
            sessionFolder = folder
            savedFolderName = nil
            recorder.reset(quality: quality, folder: folder)
        } catch {
            message = "Cannot create scan folder: \(error.localizedDescription)"
            return
        }

        let config = ARWorldTrackingConfiguration()
        config.sceneReconstruction = .meshWithClassification
        config.environmentTexturing = .none
        if ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) {
            config.frameSemantics.insert(.sceneDepth)      // depth maps let us reject occluded colour
        }
        if quality.wants4K && photoFormat == .maxRes,
           let fmt = DeviceProfile.highestResolutionVideoFormat() ?? ARWorldTrackingConfiguration.recommendedVideoFormatFor4KResolution {
            config.videoFormat = fmt                       // highest-res camera mode this phone offers (4K on current Pro models)
        }
        arView.session.run(config, options: [.resetTracking, .removeExistingAnchors])
        UIApplication.shared.isIdleTimerDisabled = true
        phase = .scanning
    }

    func stop(interruption: String? = nil) {
        guard phase == .scanning, let arView = arView else { return }
        // Grab the anchors BEFORE pausing so the last mesh state is kept.
        let anchors = (arView.session.currentFrame?.anchors ?? []).compactMap { $0 as? ARMeshAnchor }
        arView.session.pause()
        UIApplication.shared.isIdleTimerDisabled = false
        phase = .processing
        progress = 0.02
        progressText = "Reading mesh…"
        let q = quality

        DispatchQueue.global(qos: .userInitiated).async {
            var result = MeshExtractor.extract(from: anchors)
            let frames = self.recorder.snapshot()
            let folder = self.sessionFolder
            var saveNotice = interruption
            func note(_ text: String) {
                saveNotice = [saveNotice, text].compactMap { $0 }.joined(separator: "\n")
            }
            var manifestSaved = false
            if let folder {
                do {
                    try KeyframeRecorder.writeManifest(frames, to: folder)
                    manifestSaved = !frames.isEmpty
                } catch {
                    note("Camera poses could not be saved: \(error.localizedDescription)")
                }
                if !result.isEmpty {
                    do { try MeshExporter.writePLY(result, to: folder.appendingPathComponent("lidar_mesh.ply"), includeColors: true) }
                    catch { note("Raw mesh could not be saved: \(error.localizedDescription)") }
                }
            }
            if self.recorder.failedWrites > 0 {
                note("\(self.recorder.failedWrites) camera frames could not be saved. Check free storage before your next scan.")
            }
            if result.isEmpty {
                if manifestSaved {
                    note("No mesh was captured. \(frames.count) photos and their camera poses are available in Saved scans.")
                } else {
                    note("No mesh was captured. Move slowly and keep the subject in view.")
                }
                let message = saveNotice
                DispatchQueue.main.async {
                    self.message = message
                    self.phase = .idle
                }
                return
            }
            let notice = saveNotice
            let ready = manifestSaved
            DispatchQueue.main.async {
                self.photoCountFinal = frames.count
                self.datasetReady = ready
                self.message = notice
            }

            if !q.buildsOnPhone {
                self.report(1.0, notice ?? (ready ? "Dataset saved" : "Mesh saved"))
                DispatchQueue.main.async {
                    self.mesh = result
                    self.triangles = result.triangleCount
                    self.vertices = result.vertexCount
                    self.previewMode = .surface
                    if let notice = notice { self.message = notice }
                    else if frames.isEmpty { self.message = "No camera photos captured. Export the LiDAR mesh or scan again." }
                    else { self.message = "Pro capture saved (\(frames.count) photos). Tap “Share dataset for PC”, then build the textured model on your PC." }
                    self.phase = .review
                }
                return
            }

            let level = q.refinementLevel(forTriangles: result.triangleCount)
            if level > 0 {
                self.report(0.08, "Refining mesh ×\(Int(pow(4.0, Double(level))))…")
                result = result.subdivided(levels: level)
            }

            if frames.isEmpty {
                self.report(0.9, "No photos captured — using surface colors")
            } else {
                ColorBaker.bake(&result, keyframes: frames) { p, text in
                    self.report(0.12 + 0.85 * p, text)
                }
            }
            self.report(1.0, "Done")

            DispatchQueue.main.async {
                self.mesh = result
                self.triangles = result.triangleCount
                self.vertices = result.vertexCount
                self.previewMode = result.hasPhotoColor ? .photo : .surface
                if !result.hasPhotoColor && notice == nil {
                    self.message = "No usable photos were captured, so the model has surface colors only. Scan a bit slower next time."
                }
                self.phase = .review
            }
        }
    }

    private func report(_ p: Double, _ text: String) {
        DispatchQueue.main.async {
            self.progress = p
            self.progressText = text
        }
    }

    func newScan() {
        scanName = ""
        mesh = nil
        exportedFiles = []
        savedFolderName = nil
        datasetZip = nil
        message = nil
        phase = .idle
        // Re-run a plain tracking session so the camera feed is live again.
        if let arView = arView, lidarSupported {
            let config = ARWorldTrackingConfiguration()
            arView.session.run(config, options: [.resetTracking, .removeExistingAnchors])
        }
    }

    /// Called by the AR coordinator at ~2 Hz.
    func updateStats(vertices: Int, triangles: Int, tracking: ARCamera.TrackingState, imageSize: CGSize) {
        guard phase == .scanning else { return }
        self.vertices = vertices
        self.triangles = triangles
        self.photos = recorder.count
        self.captureResolution = "\(Int(imageSize.width))×\(Int(imageSize.height))"
        if DeviceProfile.isHot {
            trackingText = "Phone hot — photos paused"
            return
        }
        switch tracking {
        case .normal:
            trackingText = "Tracking good"
        case .notAvailable:
            trackingText = "Tracking unavailable"
        case .limited(let reason):
            switch reason {
            case .excessiveMotion:      trackingText = "Slow down"
            case .insufficientFeatures: trackingText = "Low detail — more light/texture"
            case .initializing:         trackingText = "Initializing…"
            case .relocalizing:         trackingText = "Relocalizing…"
            @unknown default:           trackingText = "Tracking limited"
            }
        }
    }

    func sessionFailed(_ error: Error) {
        let reason = "AR session error: \(error.localizedDescription)"
        if phase == .scanning { stop(interruption: reason) }
        else { message = reason }
        UIApplication.shared.isIdleTimerDisabled = false
    }

    // MARK: dataset for PC
    func prepareDatasetZip() {
        guard let folder = sessionFolder, !isZipping, !isExporting else { return }
        isZipping = true
        DispatchQueue.global(qos: .userInitiated).async {
            var url: URL?
            var err: String?
            do { url = try ScanStore.zipFolder(folder) } catch { err = error.localizedDescription }
            DispatchQueue.main.async {
                self.isZipping = false
                self.datasetZip = url
                if let err = err { self.message = "Zip failed: \(err)" }
            }
        }
    }

    // MARK: export
    func export() {
        guard let mesh = mesh, !isExporting, !isZipping else { return }
        guard exportGLB || exportPLY || exportOBJ || exportUSDZ else {
            message = "Pick at least one export format."
            return
        }
        isExporting = true
        datasetZip = nil
        message = nil
        let wantGLB = exportGLB, wantPLY = exportPLY, wantOBJ = exportOBJ, wantUSDZ = exportUSDZ
        let colors = includeColors

        DispatchQueue.global(qos: .userInitiated).async {
            var urls: [URL] = []
            var errors: [String] = []
            var folderName: String?
            do {
                let folder = try self.sessionFolder ?? ScanStore.makeScanFolder()
                folderName = folder.lastPathComponent
                if wantGLB {
                    let u = folder.appendingPathComponent("scan.glb")
                    do { try MeshExporter.writeGLB(mesh, to: u, includeColors: colors); urls.append(u) }
                    catch { errors.append("GLB: \(error.localizedDescription)") }
                }
                if wantPLY {
                    let u = folder.appendingPathComponent("scan.ply")
                    do { try MeshExporter.writePLY(mesh, to: u, includeColors: colors); urls.append(u) }
                    catch { errors.append("PLY: \(error.localizedDescription)") }
                }
                if wantOBJ {
                    let u = folder.appendingPathComponent("scan.obj")
                    do { try MeshExporter.writeOBJ(mesh, to: u, includeColors: colors); urls.append(u) }
                    catch { errors.append("OBJ: \(error.localizedDescription)") }
                }
                if wantUSDZ {
                    let u = folder.appendingPathComponent("scan.usdz")
                    do { try MeshExporter.writeUSDZ(mesh, to: u); urls.append(u) }
                    catch { errors.append("USDZ: \(error.localizedDescription)") }
                }
            } catch {
                errors.append(error.localizedDescription)
            }
            DispatchQueue.main.async {
                self.exportedFiles = urls
                self.savedFolderName = folderName
                self.isExporting = false
                self.message = errors.isEmpty ? nil : errors.joined(separator: "\n")
            }
        }
    }
}
