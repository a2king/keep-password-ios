import KeepPasswordCore
import SwiftUI
import UIKit
import UniformTypeIdentifiers

@main
struct KeepPasswordApp: App {
    var body: some Scene {
        WindowGroup {
            VaultRootView()
                .tint(.indigo)
        }
    }
}

private struct VaultRootView: View {
    @Environment(\.scenePhase) private var phase
    @Environment(\.isSceneCaptured) private var captured
    @AppStorage("lockDelay") private var lockDelay = 0
    @State private var vault = VaultState()
    @State private var backgroundAt: Date?
    @State private var export = false

    private var shielded: Bool { phase != .active || captured }

    var body: some View {
        Group {
            if vault.opened != nil {
                VaultTabs(vault: vault, lock: vault.lock)
            } else if vault.exists {
                UnlockView(vault: vault)
            } else {
                WelcomeView(vault: vault)
            }
        }
        .background(WindowPrivacyShield(active: shielded))
        .accessibilityHidden(shielded)
        .allowsHitTesting(!shielded)
        .overlay {
            if shielded {
                Rectangle().fill(Color(uiColor: .systemBackground))
                    .ignoresSafeArea()
                    .overlay { Label("Keep Password", systemImage: "lock.shield") }
            }
        }
        .onChange(of: phase) { _, next in
            if next == .background {
                vault.setForeground(false)
                backgroundAt = .now
                if lockDelay == 0 { vault.lock() }
            }
            if next == .active, let date = backgroundAt {
                vault.setForeground(true)
                if Date.now.timeIntervalSince(date) >= Double(lockDelay) { vault.lock() }
                backgroundAt = nil
                vault.refresh()
                vault.didUnlock()
            }
        }
        .onChange(of: vault.pendingKeyExport) { _, value in export = value != nil }
        .fileExporter(isPresented: $export, document: VaultFile(bytes: vault.pendingKeyExport ?? Data()),
                      contentType: .kpKey, defaultFilename: "KeepPassword-\(vault.keyID ?? "Key")") { result in
            vault.pendingKeyExport = nil
            if case .failure(let error) = result { vault.message = error.localizedDescription }
        }
        .alert("Keep Password", isPresented: Binding(
            get: { vault.message != nil }, set: { if !$0 { vault.message = nil } }
        )) { Button("确定", role: .cancel) {} }
          message: { Text(vault.message ?? "") }
    }
}

private struct WindowPrivacyShield: UIViewRepresentable {
    let active: Bool

    func makeUIView(context: Context) -> Anchor { Anchor() }

    func updateUIView(_ view: Anchor, context: Context) {
        view.active = active
        view.updateCover()
    }

    static func dismantleUIView(_ view: Anchor, coordinator: ()) { view.cover.removeFromSuperview() }

    final class Anchor: UIView {
        var active = false
        fileprivate let cover: UIView = {
            let view = UIView()
            view.backgroundColor = .systemBackground
            view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            view.accessibilityViewIsModal = true
            view.isAccessibilityElement = true
            view.accessibilityLabel = "Keep Password"
            return view
        }()

        override func didMoveToWindow() {
            super.didMoveToWindow()
            updateCover()
        }

        func updateCover() {
            guard active, let window else { cover.removeFromSuperview(); return }
            if cover.superview !== window {
                cover.frame = window.bounds
                window.addSubview(cover)
            }
            window.bringSubviewToFront(cover)
        }
    }
}

private struct UnlockView: View {
    let vault: VaultState
    @State private var shortKey = ""
    @State private var resetsShortKey = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    SecureField("短密钥", text: $shortKey)
                    Button("解锁") {
                        let password = shortKey
                        shortKey = ""
                        Task { await vault.unlock(shortKey: password) }
                    }
                    .disabled(shortKey.isEmpty)
                    Button("使用 Face ID、Touch ID 或设备密码", systemImage: "faceid") {
                        Task { await vault.deviceUnlock() }
                    }
                    if vault.busy { ProgressView() }
                } header: {
                    Text("解锁保险库")
                } footer: {
                    Text("首次使用时，先用短密钥解锁，再到「首页 → 设置」打开 Face ID / Touch ID 解锁开关。")
                }
                Section {
                    Button("使用 .kpkey 重设短密钥") { resetsShortKey = true }
                }
            }
            .disabled(vault.busy)
            .navigationTitle("Keep Password")
            .sheet(isPresented: $resetsShortKey) { ResetShortKeyView(vault: vault) }
        }
    }
}

private struct ResetShortKeyView: View {
    let vault: VaultState
    @Environment(\.dismiss) private var dismiss
    @State private var password = ""
    @State private var confirmation = ""
    @State private var importedKey: Data?
    @State private var importing = false

    var body: some View {
        NavigationStack {
            Form {
                Button(importedKey == nil ? "选择 .kpkey 文件" : "已选择 .kpkey 文件") { importing = true }
                SecureField("新短密钥", text: $password)
                SecureField("再次输入新短密钥", text: $confirmation)
                Button("验证并重设") {
                    guard let importedKey else { return }
                    let newKey = password
                    password = ""
                    confirmation = ""
                    Task { await vault.resetShortKey(file: importedKey, newShortKey: newKey) }
                }
                .disabled(!VaultDisk.validNewShortKey(password) || password != confirmation || importedKey == nil || vault.busy)
                if vault.busy { ProgressView() }
            }
            .navigationTitle("重设短密钥")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } } }
            .fileImporter(isPresented: $importing, allowedContentTypes: [.data]) { result in
                do { importedKey = try VaultFile.read(result.get(), limit: 4096) }
                catch { vault.message = error.localizedDescription }
            }
        }
    }
}

extension UTType {
    static let kpKey = UTType(exportedAs: "com.keeppassword.key", conformingTo: .data)
    static let kpBackup = UTType(exportedAs: "com.keeppassword.backup", conformingTo: .data)
}

struct VaultFile: FileDocument {
    static var readableContentTypes: [UTType] { [.data, .kpKey, .kpBackup, .commaSeparatedText] }
    let bytes: Data

    init(bytes: Data) { self.bytes = bytes }
    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw VaultError.invalidData }
        bytes = data
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { FileWrapper(regularFileWithContents: bytes) }

    static func read(_ url: URL, limit: Int = 24 * 1024 * 1024) throws -> Data {
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        return try VaultDisk.readBounded(url, limit: limit)
    }
}
