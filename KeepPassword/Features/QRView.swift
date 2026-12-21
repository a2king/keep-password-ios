import SwiftUI
import VisionKit
import AVFoundation
import PhotosUI
import Vision

struct QRView: View {
    let scanned: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var permission = false
    @State private var ready = false
    @State private var fallback = ""
    @State private var photo: PhotosPickerItem?
    @State private var photoError = false
    @State private var delivered = false

    var body: some View {
        NavigationStack {
            Group {
                if permission && DataScannerViewController.isSupported && DataScannerViewController.isAvailable {
                    QRScanner(scanned: deliver)
                } else if ready {
                    Form {
                        Text("相机不可用。可粘贴二维码文字。")
                        SecureField("二维码文字", text: $fallback)
                        Button("使用此内容") { deliver(fallback) }.disabled(fallback.isEmpty)
                    }
                } else {
                    ProgressView()
                }
            }
            .navigationTitle("扫描二维码")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .primaryAction) {
                    PhotosPicker(selection: $photo, matching: .images) { Label("从相册识别", systemImage: "photo") }
                }
            }
            .alert("未在图片中找到唯一的二维码", isPresented: $photoError) {
                Button("确定", role: .cancel) {}
            }
        }
        .task {
            if DataScannerViewController.isSupported {
                permission = await AVCaptureDevice.requestAccess(for: .video)
            }
            ready = true
        }
        .task(id: photo) {
            guard let photo else { return }
            defer { if self.photo == photo { self.photo = nil } }
            do {
                guard let data = try await photo.loadTransferable(type: Data.self),
                      data.count <= 20 * 1024 * 1024 else { photoError = true; return }
                let codes = try await Task.detached(priority: .userInitiated) {
                    let request = VNDetectBarcodesRequest()
                    request.symbologies = [.qr]
                    try VNImageRequestHandler(data: data).perform([request])
                    return Set(request.results?.compactMap(\.payloadStringValue) ?? [])
                }.value
                guard !Task.isCancelled else { return }
                guard codes.count == 1, let code = codes.first else { photoError = true; return }
                deliver(code)
            } catch {
                if !Task.isCancelled { photoError = true }
            }
        }
    }

    private func deliver(_ value: String) {
        guard !delivered else { return }
        delivered = true
        scanned(value)
        dismiss()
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
