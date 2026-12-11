import SwiftUI

struct ContentView: View {
    @StateObject private var vm = ScannerViewModel()

    @State private var objectMode = true
    private var canCaptureObjects: Bool {
        #if !targetEnvironment(simulator)
        if #available(iOS 17.0, *) { return GuidedObjectView.supported }
        #endif
        return false
    }
    @State private var showObject = false
    @State private var showLibrary = false

    var body: some View {
        ZStack {
            if !showObject && !showLibrary { ARScannerView(vm: vm).ignoresSafeArea() }

            if vm.phase == .review, let mesh = vm.mesh {
                ScanPreviewView(mesh: mesh, mode: vm.previewMode, wireframe: vm.wireframe)
                    .ignoresSafeArea()
            }

            VStack(spacing: 0) {
                topHUD
                Spacer()
                bottomPanel
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 12)
        }
        .background(Color.black)
        .fullScreenCover(isPresented: $showObject) {
            #if !targetEnvironment(simulator)
            if #available(iOS 17.0, *) { GuidedObjectView(label: vm.scanName) }
            #endif
        }
        .sheet(isPresented: $showLibrary) { SavedScansView() }
    }

    // MARK: top HUD
    private var topHUD: some View {
        VStack(spacing: 8) {
            HStack {
                Text("LiDAR Scan")
                    .font(.headline)
                Spacer()
                if vm.phase == .idle || (vm.phase == .review && !vm.isExporting && !vm.isZipping) {
                    Button { showLibrary = true } label: { Label("Saved scans", systemImage: "folder") }
                }
                if vm.phase == .scanning {
                    Toggle("Mesh", isOn: $vm.showOverlay)
                        .toggleStyle(.switch)
                        .labelsHidden()
                    Text("Mesh").font(.caption)
                }
            }
            if vm.phase == .scanning {
                HStack(spacing: 16) {
                    stat("Triangles", vm.triangles.formatted())
                    stat("Photos", "\(vm.photos) · \(vm.captureResolution)")
                    stat("Status", vm.trackingText)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let msg = vm.message {
                Text(msg)
                    .font(.footnote)
                    .foregroundStyle(.yellow)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(12)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
        .padding(.top, 4)
    }

    private func stat(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption2).foregroundStyle(.secondary)
            Text(value).font(.footnote.monospacedDigit()).lineLimit(1).minimumScaleFactor(0.6)
        }
    }

    // MARK: bottom panel
    @ViewBuilder
    private var bottomPanel: some View {
        switch vm.phase {
        case .idle:
            idlePanel
        case .scanning:
            VStack(spacing: 8) {
                Text(vm.photos < 25
                     ? "Cover every surface. Move slowly, orbit objects, keep 0.5–3 m away."
                     : "Revisit the far side and look behind objects. Overlap each pass.")
                    .font(.footnote)
                    .multilineTextAlignment(.center)
                    .padding(8)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10))
                bigButton("Stop & Build Model", systemImage: "stop.fill", tint: .red) { vm.stop() }
            }
        case .processing:
            VStack(spacing: 10) {
                ProgressView(value: vm.progress)
                Text(vm.progressText).font(.footnote)
                Text("Keep the app open.").font(.caption2).foregroundStyle(.secondary)
            }
            .padding(16)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
        case .review:
            reviewPanel
        }
    }

    private var idlePanel: some View {
        VStack(spacing: 10) {
            if canCaptureObjects {
                Picker("Scan subject", selection: $objectMode) {
                    Text("Object").tag(true)
                    Text("Space").tag(false)
                }.pickerStyle(.segmented)
            }
            if canCaptureObjects && objectMode {
                Text("Aim at one item, then confirm its 3D box.").font(.footnote)
            } else if !vm.lidarSupported {
                Text("LiDAR not available on this device.")
                    .font(.footnote).foregroundStyle(.secondary)
            } else {
                Picker("Quality", selection: $vm.quality) {
                    ForEach(ScanQuality.allCases) { q in Text(q.rawValue).tag(q) }
                }
                .pickerStyle(.segmented)
                Text(vm.quality.blurb)
                    .font(.footnote).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                if vm.quality.wants4K {
                    Picker("Photo format", selection: $vm.photoFormat) {
                        ForEach(PhotoFormat.allCases) { f in Text(f.rawValue).tag(f) }
                    }
                    .pickerStyle(.segmented)
                }
                Text(DeviceProfile.summary)
                    .font(.caption2).foregroundStyle(.tertiary)
            }
            TextField("Scan name (optional)", text: $vm.scanName).textFieldStyle(.roundedBorder)
            if canCaptureObjects && objectMode {
                bigButton("Aim at object", systemImage: "scope", tint: .blue) { showObject = true }
            } else {
                bigButton("Scan entire space", systemImage: "viewfinder", tint: .green) { vm.start() }
                    .disabled(!vm.lidarSupported)
            }
        }
        .padding(12)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18))
    }

    private var reviewPanel: some View {
        VStack(spacing: 12) {
            if let m = vm.mesh {
                let s = m.size
                HStack(spacing: 16) {
                    stat("Size W×H×D", String(format: "%.2f × %.2f × %.2f m", s.x, s.y, s.z))
                    if m.hasPhotoColor { stat("Photo coverage", (Double(m.observedPhotoVertices) / Double(max(1, m.vertexCount))).formatted(.percent.precision(.fractionLength(0)))) }
                    stat("Surface", String(format: "%.1f m²", m.surfaceArea))
                    stat("Triangles", m.triangleCount.formatted())
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            HStack {
                Picker("View", selection: $vm.previewMode) {
                    ForEach(PreviewColorMode.allCases) { mode in Text(mode.rawValue).tag(mode) }
                }
                .pickerStyle(.segmented)
                chip("Wire", $vm.wireframe)
            }

            HStack {
                chip("GLB", $vm.exportGLB)
                chip("PLY", $vm.exportPLY)
                chip("OBJ", $vm.exportOBJ)
                chip("USDZ", $vm.exportUSDZ)
            }
            HStack {
                Spacer()
                Toggle("Colors", isOn: $vm.includeColors)
                    .toggleStyle(.switch)
                    .labelsHidden()
                Text("Color").font(.caption)
            }

            if vm.exportedFiles.isEmpty {
                bigButton(vm.isExporting ? "Saving…" : "Save 3D Model",
                          systemImage: "square.and.arrow.down", tint: .blue) { vm.export() }
                    .disabled(vm.isExporting || vm.isZipping)
            } else {
                VStack(spacing: 8) {
                    if let name = vm.savedFolderName {
                        Text("Saved in Files ▸ LiDAR Scan ▸ Scans ▸ \(name)")
                            .font(.caption).foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    ShareLink(items: vm.exportedFiles) {
                        Label("Share files", systemImage: "square.and.arrow.up")
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 14)
                            .background(Color.blue, in: RoundedRectangle(cornerRadius: 14))
                            .foregroundStyle(.white)
                    }
                }
            }

            if vm.datasetReady {
                if let zip = vm.datasetZip {
                    ShareLink(item: zip) {
                        Label("Share dataset for PC (\(vm.photoCountFinal) photos)", systemImage: "externaldrive.badge.icloud")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                            .background(Color.purple, in: RoundedRectangle(cornerRadius: 12))
                            .foregroundStyle(.white)
                    }
                } else {
                    Button {
                        vm.prepareDatasetZip()
                    } label: {
                        Label(vm.isZipping ? "Zipping dataset…" : "Prepare dataset for PC (\(vm.photoCountFinal) photos)",
                              systemImage: "shippingbox")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                            .background(Color.purple.opacity(vm.isZipping ? 0.5 : 1), in: RoundedRectangle(cornerRadius: 12))
                            .foregroundStyle(.white)
                    }
                    .disabled(vm.isZipping || vm.isExporting)
                }
            }

            Button("New scan") { vm.newScan() }
                .disabled(vm.isExporting || vm.isZipping)
                .font(.subheadline)
        }
        .padding(14)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18))
    }

    private func chip(_ title: String, _ binding: Binding<Bool>) -> some View {
        Button {
            binding.wrappedValue.toggle()
        } label: {
            Text(title)
                .font(.footnote.weight(.semibold))
                .padding(.horizontal, 12).padding(.vertical, 7)
                .background(binding.wrappedValue ? Color.blue : Color.gray.opacity(0.35), in: Capsule())
                .foregroundStyle(.white)
        }
    }

    private func bigButton(_ title: String, systemImage: String, tint: Color,
                           action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .font(.headline)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 16)
                .background(tint, in: RoundedRectangle(cornerRadius: 16))
                .foregroundStyle(.white)
        }
    }
}
