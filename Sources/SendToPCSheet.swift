import SwiftUI

/// One-tap "Send to PC": finds the PC, asks for its PIN the first time, uploads with progress.
struct SendToPCSheet: View {
    let scan: ScanEntry
    @StateObject private var link = PCLink()
    @Environment(\.dismiss) private var dismiss
    @State private var pinText = ""
    @State private var manual = ""
    @State private var showManual = false
    @State private var showScanner = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 18) {
                content
                Spacer()
            }
            .padding()
            .navigationTitle("Send to PC")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { link.cancel(); link.stopSearching(); dismiss() }
                }
            }
        }
        .sheet(isPresented: $showScanner) {
            PairScannerView { code in
                let pc = link.pair(code)
                link.send(scan: scan, to: pc, pin: code.pin)
            }
        }
        .onAppear { link.startSearching() }
        .onDisappear { link.stopSearching() }
        .interactiveDismissDisabled(isBusy)
    }

    private var isBusy: Bool {
        switch link.phase { case .packing, .uploading: return true; default: return false }
    }

    @ViewBuilder
    private var content: some View {
        switch link.phase {
        case .packing:
            ProgressView("Packing \(scan.photoCount) photos…").padding(.top, 40)
        case .uploading(let f):
            VStack(spacing: 12) {
                ProgressView(value: f) { Text("Sending to \(link.selected?.name ?? "PC")… \(Int(f * 100))%") }
                Text("Keep the app open until it finishes.").font(.footnote).foregroundStyle(.secondary)
                Button("Cancel", role: .destructive) { link.cancel() }
            }.padding(.top, 40)
        case .done(let msg):
            VStack(spacing: 14) {
                Image(systemName: "checkmark.circle.fill").font(.system(size: 64)).foregroundStyle(.green)
                Text(msg).multilineTextAlignment(.center)
                Button("Done") { dismiss() }.buttonStyle(.borderedProminent)
            }.padding(.top, 40)
        case .needPIN:
            VStack(alignment: .leading, spacing: 12) {
                Text("Enter the 6-digit PIN shown in the receiver window on \(link.selected?.name ?? "the PC").")
                TextField("PIN", text: $pinText)
                    .keyboardType(.numberPad)
                    .font(.title.monospacedDigit())
                    .textFieldStyle(.roundedBorder)
                Button {
                    if let pc = link.selected { link.send(scan: scan, to: pc, pin: pinText) }
                } label: { Text("Send").frame(maxWidth: .infinity).padding(.vertical, 8) }
                .buttonStyle(.borderedProminent)
                .disabled(pinText.count != 6)
                Button { showScanner = true } label: {
                    Label("Scan the QR code instead", systemImage: "qrcode.viewfinder")
                }
                Text("Only needed once per PC.").font(.footnote).foregroundStyle(.secondary)
            }
        default:
            pickPC
        }
    }

    private var pickPC: some View {
        VStack(alignment: .leading, spacing: 14) {
            if case .failed(let msg) = link.phase {
                Text(msg).font(.footnote).padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.orange.opacity(0.2), in: RoundedRectangle(cornerRadius: 10))
            }
            if link.found.isEmpty {
                if link.phase == .searching {
                    HStack(spacing: 10) { ProgressView(); Text("Looking for your PC…") }
                }
            } else {
                Text("PCs on this network").font(.headline)
                ForEach(link.found) { pc in
                    Button { link.selected = pc } label: {
                        HStack {
                            Image(systemName: "desktopcomputer")
                            Text(pc.name).bold()
                            Spacer()
                            if link.selected == pc { Image(systemName: "checkmark.circle.fill").foregroundStyle(.green) }
                        }
                        .padding()
                        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
                    }.buttonStyle(.plain)
                }
            }

            Toggle("Build the model on the PC automatically", isOn: $link.autoBuild)

            Button {
                if let pc = link.selected { link.send(scan: scan, to: pc, pin: nil) }
            } label: {
                Label("Send \(scan.photoCount) photos", systemImage: "paperplane.fill")
                    .frame(maxWidth: .infinity).padding(.vertical, 12)
            }
            .buttonStyle(.borderedProminent)
            .disabled(link.selected == nil)

            Button { showScanner = true } label: {
                Label("Scan pairing code on PC", systemImage: "qrcode.viewfinder")
                    .frame(maxWidth: .infinity).padding(.vertical, 10)
            }
            .buttonStyle(.bordered)

            DisclosureGroup("Type the PC's address instead", isExpanded: $showManual) {
                HStack {
                    TextField("192.168.1.20", text: $manual)
                        .keyboardType(.numbersAndPunctuation)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .textFieldStyle(.roundedBorder)
                    Button("Add") { link.addManual(manual) }.disabled(manual.isEmpty)
                }
                Text("It's the Address line in the receiver window.").font(.caption).foregroundStyle(.secondary)
            }
            .font(.subheadline)

            Text("First time? On the PC open **LiDAR Scan Receiver** (from the PC installer) and leave it open. Phone and PC on the same Wi-Fi — on site, connect the PC to the phone's hotspot.")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }
}
