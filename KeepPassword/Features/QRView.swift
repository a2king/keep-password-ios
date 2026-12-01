import SwiftUI
import VisionKit
import AVFoundation

struct QRView: View {
    let scanned: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var permission = false
    @State private var ready = false
    @State private var fallback = ""

    var body: some View {
        NavigationStack {
            Group {
                if permission && DataScannerViewController.isSupported && DataScannerViewController.isAvailable {
                    QRScanner { value in scanned(value); dismiss() }
                } else if ready {
                    Form {
                        Text("相机不可用。可粘贴二维码文字。")
                        SecureField("二维码文字", text: $fallback)
                        Button("使用此内容") { scanned(fallback); dismiss() }.disabled(fallback.isEmpty)
                    }
                } else {
                    ProgressView()
                }
            }
            .navigationTitle("扫描二维码")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } } }
        }
        .task {
            if DataScannerViewController.isSupported {
                permission = await AVCaptureDevice.requestAccess(for: .video)
            }
            ready = true
        }
    }
}

private struct QRScanner: UIViewControllerRepresentable {
    let scanned: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(scanned: scanned) }

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let controller = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])],
                                                   recognizesMultipleItems: false, isHighlightingEnabled: true)
        controller.delegate = context.coordinator
        try? controller.startScanning()
        return controller
    }

    func updateUIViewController(_ controller: DataScannerViewController, context: Context) {}
    static func dismantleUIViewController(_ controller: DataScannerViewController, coordinator: Coordinator) {
        controller.stopScanning()
    }

    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        let scanned: (String) -> Void
        private var delivered = false
        init(scanned: @escaping (String) -> Void) { self.scanned = scanned }

        func dataScanner(_ scanner: DataScannerViewController, didAdd addedItems: [RecognizedItem],
                         allItems: [RecognizedItem]) {
            guard !delivered else { return }
            for item in addedItems {
                guard case .barcode(let code) = item, let payload = code.payloadStringValue else { continue }
                delivered = true
                scanner.stopScanning()
                scanned(payload)
                return
            }
        }
    }
}
