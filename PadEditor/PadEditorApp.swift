import SwiftUI
import UniformTypeIdentifiers

@main struct PadEditorApp: App {
    var body: some Scene { WindowGroup { ProjectShelf() } }
}

private struct Project: Identifiable { let id: URL }

private struct ProjectShelf: View {
    @State private var projects: [Project] = []
    @State private var editing: Project?
    @State private var importing = false
    @State private var error: String?
    private var root: URL { FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0] }

    var body: some View {
        NavigationStack {
            List {
                if let error { Text(error).foregroundStyle(.red) }
                if projects.isEmpty { Text("Import the textured USDZ shared by LiDAR Scan on your iPhone.") }
                ForEach(projects) { project in
                    HStack {
                        Button(project.id.lastPathComponent) { editing = project }
                        Spacer()
                        ShareLink(item: project.id)
                    }
                }
            }
            .navigationTitle("LiDAR Editor")
            .toolbar { Button("Import USDZ") { importing = true } }
        }
        .onAppear { refresh() }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.usdz]) { result in
            do {
                let source = try result.get()
                let scoped = source.startAccessingSecurityScopedResource()
                defer { if scoped { source.stopAccessingSecurityScopedResource() } }
                let target = root.appendingPathComponent(source.deletingPathExtension().lastPathComponent + "-" + UUID().uuidString.prefix(8) + ".usdz")
                try FileManager.default.copyItem(at: source, to: target)
                refresh()
                editing = Project(id: target)
            } catch { self.error = error.localizedDescription }
        }
        .fullScreenCover(item: $editing, onDismiss: refresh) { project in ModelTrimView(file: project.id) }
    }

    private func refresh() {
        do {
            projects = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension.lowercased() == "usdz" }
                .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
                .map { Project(id: $0) }
            error = nil
        } catch { self.error = error.localizedDescription }
    }
}
