import SwiftUI
import VisionKit

struct ISBNScannerScreen: View {
    @Binding var isPresented: Bool
    let onScan: (String) -> Void

    var body: some View {
        ZStack(alignment: .topLeading) {
            if DataScannerViewController.isSupported {
                _ISBNScannerView { isbn in
                    isPresented = false
                    onScan(isbn)
                }
                .ignoresSafeArea()
            } else {
                Color.black.ignoresSafeArea()
                Text("Barcode scanning isn't available on this device.")
                    .foregroundStyle(.white)
                    .padding()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            Button {
                isPresented = false
            } label: {
                Image(systemName: "xmark")
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(16)
                    .background(.black.opacity(0.5), in: Circle())
            }
            .padding(.top, 60)
            .padding(.leading, 20)
        }
        .background(Color.black)
    }
}

private struct _ISBNScannerView: UIViewControllerRepresentable {
    let onScan: (String) -> Void

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(
            recognizedDataTypes: [.barcode(symbologies: [.ean13, .ean8, .upce])],
            qualityLevel: .balanced,
            recognizesMultipleItems: false,
            isHighFrameRateTrackingEnabled: false,
            isGuidanceEnabled: true,
            isHighlightingEnabled: true
        )
        scanner.delegate = context.coordinator
        try? scanner.startScanning()
        return scanner
    }

    func updateUIViewController(_ uiViewController: DataScannerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(onScan: onScan) }

    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        let onScan: (String) -> Void
        private var scanned = false

        init(onScan: @escaping (String) -> Void) { self.onScan = onScan }

        func dataScanner(_ dataScanner: DataScannerViewController, didAdd addedItems: [RecognizedItem], allItems: [RecognizedItem]) {
            guard !scanned else { return }
            guard let item = addedItems.first, case .barcode(let barcode) = item,
                  let payload = barcode.payloadStringValue else { return }
            scanned = true
            dataScanner.stopScanning()
            onScan(payload)
        }
    }
}
