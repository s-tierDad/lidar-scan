import Foundation
import RealityKit

/// Quick textured model built on the iPhone with Apple's photogrammetry.
/// Apple caps on-phone builds at the "reduced" level (under ~50k triangles), so this is a preview;
/// the PC build in RealityScan is the full-quality one.
@available(iOS 17.0, *)
enum PhotoModelBuilder {
    enum BuildError: LocalizedError {
        case unsupported, noImages, noOutput
        var errorDescription: String? {
            switch self {
            case .unsupported: return "This iPhone/iOS version can't build models on the phone. Use the PC build."
            case .noImages: return "This scan has no photos."
            case .noOutput: return "Apple's builder finished without making a model. The PC build will still work."
            }
        }
    }

    static func build(images: URL, output: URL, progress: @escaping (Double) -> Void) async throws {
        guard PhotogrammetrySession.isSupported else { throw BuildError.unsupported }
        let count = ((try? FileManager.default.contentsOfDirectory(atPath: images.path)) ?? []).count
        guard count > 0 else { throw BuildError.noImages }

        var config = PhotogrammetrySession.Configuration()
        config.sampleOrdering = .sequential          // photos were taken walking around in order
        config.featureSensitivity = .high            // helps on plain painted metal
        let session = try PhotogrammetrySession(input: images, configuration: config)
        try? FileManager.default.removeItem(at: output)
        try session.process(requests: [.modelFile(url: output, detail: .reduced)])

        var failure: Error?
        for try await out in session.outputs {
            switch out {
            case .requestProgress(_, let fraction):
                progress(fraction)
            case .requestError(_, let error):
                failure = error
            case .processingComplete, .processingCancelled:
                if let f = failure { throw f }
                guard FileManager.default.fileExists(atPath: output.path) else { throw BuildError.noOutput }
                return
            default:
                break
            }
        }
        if let f = failure { throw f }
        guard FileManager.default.fileExists(atPath: output.path) else { throw BuildError.noOutput }
    }
}
