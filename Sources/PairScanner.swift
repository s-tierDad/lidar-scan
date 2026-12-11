import SwiftUI
import VisionKit

/// Scans the QR code the PC receiver shows: lidarscan://pair?u=<url>&p=<pin>&n=<name>
struct PairingCode: Equatable {
    let url: URL
    let pin: String
    let name: String

    init?(string: String) {
        guard let c = URLComponents(string: string), c.scheme == "lidarscan", c.host == "pair" else { return nil }
        let q = Dictionary(uniqueKeysWithValues: (c.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        guard let u = q["u"].flatMap(URL.init(string:)), u.scheme == "http" || u.scheme == "https",
              let p = q["p"], p.count == 6, p.allSatisfy(\.isNumber) else { return nil }
        url = u
        pin = p
        if let n = q["n"], !n.isEmpty { name = n } else { name = u.host ?? "PC" }
    }
}

struct PairScannerView: View {
    let onCode: (PairingCode) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Group {
                if DataScannerViewController.isSupported && DataScannerViewController.isAvailable {
                    ScannerRepresentable { code in onCode(code); dismiss() }
                        .ignoresSafeArea()
                        .overlay(alignment: .bottom) {
                            Text("Point at the QR code in the receiver window on your PC")
                                .font(.subheadline.bold()).padding(12)
                                .background(.ultraThinMaterial, in: Capsule()).padding(.bottom, 40)
                        }
                } else {
                    Text("QR scanning isn't available. Allow camera access in Settings, or pair with the PIN instead.")
                        .multilineTextAlignment(.center).padding()
                }
            }
            .navigationTitle("Pair with PC")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
    }
}

private struct ScannerRepresentable: UIViewControllerRepresentable {
    let onCode: (PairingCode) -> Void

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let vc = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])],
                                           qualityLevel: .balanced,
                                           isHighFrameRateTrackingEnabled: false,
                                           isHighlightingEnabled: true)
        vc.delegate = context.coordinator
        try? vc.startScanning()
        return vc
    }
    func updateUIViewController(_ vc: DataScannerViewController, context: Context) {}
    static func dismantleUIViewController(_ vc: DataScannerViewController, coordinator: Coordinator) { vc.stopScanning() }
    func makeCoordinator() -> Coordinator { Coordinator(onCode: onCode) }

    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        let onCode: (PairingCode) -> Void
        private var done = false
        init(onCode: @escaping (PairingCode) -> Void) { self.onCode = onCode }

        func dataScanner(_ scanner: DataScannerViewController, didAdd items: [RecognizedItem], allItems: [RecognizedItem]) {
            guard !done else { return }
            for item in items {
                if case .barcode(let b) = item, let s = b.payloadStringValue, let code = PairingCode(string: s) {
                    done = true
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                    onCode(code)
                    return
                }
            }
        }
    }
}
