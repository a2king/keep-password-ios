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
    @State private var unlockSession = 0
    @State private var export = false

    private var shielded: Bool { phase != .active || captured }

    var body: some View {
        Group {
            if vault.opened != nil {
                VaultTabs(vault: vault, lock: vault.lock)
            } else if vault.exists {
                UnlockView(vault: vault)
                    .id(unlockSession)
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
                if Date.now.timeIntervalSince(date) >= Double(lockDelay) { vault.lock() }
                backgroundAt = nil
                unlockSession += 1
                vault.refresh()
                vault.setForeground(true)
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
    @Environment(\.scenePhase) private var phase
    @Environment(\.isSceneCaptured) private var captured
    @State private var attemptedDeviceUnlock = false
    @State private var showsShortKey = false
    @State private var shortKey = ""
    @State private var usesLegacyKey = false
    @State private var resetsShortKey = false
    @ScaledMetric(relativeTo: .title) private var keypadButtonSize: CGFloat = 94

    private var canStartDeviceUnlock: Bool {
        phase == .active && vault.foreground && !captured && !vault.busy && !attemptedDeviceUnlock
    }

    var body: some View {
        Group {
            if showsShortKey {
                ViewThatFits(in: .vertical) {
                    shortKeyContent
                    ScrollView { shortKeyContent }
                }
                .safeAreaInset(edge: .bottom) {
                    Button("使用 .kpkey 重设短密钥") { resetsShortKey = true }
                        .frame(maxWidth: .infinity)
                        .padding()
                        .background(.background)
                }
            } else {
                ProgressView("正在解锁保险库")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .disabled(vault.busy)
        .sheet(isPresented: $resetsShortKey) { ResetShortKeyView(vault: vault) }
        .onChange(of: phase) { _, next in
            if next == .background { shortKey = "" }
        }
        .onChange(of: canStartDeviceUnlock, initial: true) { _, canStart in
            guard canStart else { return }
            attemptedDeviceUnlock = true
            Task {
                await vault.deviceUnlock()
                showsShortKey = vault.opened == nil
            }
        }
    }

    private var shortKeyContent: some View {
        VStack(spacing: 12) {
            Text(usesLegacyKey ? "输入旧版短密钥" : "输入六位短密钥").font(.title2.bold())
            if let issue = vault.deviceUnlockIssue {
                Text(issue).font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            if usesLegacyKey {
                SecureField("旧版短密钥", text: $shortKey)
                    .textFieldStyle(.roundedBorder)
                    .submitLabel(.go)
                    .onSubmit(submitShortKey)
                Button("解锁", action: submitShortKey)
                    .buttonStyle(.borderedProminent)
                    .disabled(!canSubmit)
            } else {
                HStack(spacing: 10) {
                    ForEach(0..<VaultDisk.numericShortKeyLength, id: \.self) { index in
                        Circle()
                            .strokeBorder(lineWidth: 1)
                            .background { Circle().fill(index < shortKey.count ? Color.primary : .clear) }
                            .frame(width: 10, height: 10)
                    }
                }
                .padding(.vertical, 8)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("已输入 \(shortKey.count) 位")
                numericKeypad
            }
            Button(usesLegacyKey ? "使用六位数字键盘" : "使用旧版短密钥") {
                shortKey = ""
                usesLegacyKey.toggle()
            }
            .font(.footnote)
        }
        .padding()
        .frame(maxWidth: 390)
        .frame(maxWidth: .infinity)
    }

    private var numericKeypad: some View {
        Grid(horizontalSpacing: 12, verticalSpacing: 9) {
            ForEach(0..<3) { row in
                GridRow {
                    ForEach(1...3, id: \.self) { column in
                        digitButton(row * 3 + column)
                    }
                }
            }
            GridRow {
                Color.clear.frame(width: keySize, height: keySize)
                    .accessibilityHidden(true)
                digitButton(0)
                Button {
                    if !shortKey.isEmpty { shortKey.removeLast() }
                } label: {
                    Image(systemName: "delete.left")
                        .font(.title2)
                        .frame(width: keySize, height: keySize)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("删除一位")
                .disabled(shortKey.isEmpty)
            }
        }
    }

    private var keySize: CGFloat { min(keypadButtonSize, 96) }

    private let dialLetters = ["+", "", "ABC", "DEF", "GHI", "JKL", "MNO", "PQRS", "TUV", "WXYZ"]

    private func digitButton(_ digit: Int) -> some View {
        Button {
            guard shortKey.count < VaultDisk.numericShortKeyLength else { return }
            shortKey.append(String(digit))
            if shortKey.count == VaultDisk.numericShortKeyLength { submitShortKey() }
        } label: {
            VStack(spacing: 0) {
                Text(String(digit))
                    .font(.system(size: 34, weight: .medium))
                    .monospacedDigit()
                Text(dialLetters[digit].isEmpty ? " " : dialLetters[digit])
                    .font(.system(size: 10, weight: .semibold))
                    .tracking(2)
                    .foregroundStyle(.secondary)
            }
            .frame(width: keySize, height: keySize)
            .background(.fill.secondary, in: Circle())
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(String(digit))
    }

    private var canSubmit: Bool {
        usesLegacyKey ? VaultDisk.validNewShortKey(shortKey) : VaultDisk.validNumericShortKey(shortKey)
    }

    private func submitShortKey() {
        guard canSubmit, !vault.busy else { return }
        let password = shortKey
        shortKey = ""
        Task { await vault.unlock(shortKey: password) }
    }
}

struct ChangeShortKeyView: View {
    let vault: VaultState
    @Environment(\.dismiss) private var dismiss
    @State private var current = ""
    @State private var new = ""
    @State private var confirmation = ""

    var body: some View {
        Form {
            SecureField("当前短密钥", text: $current)
            SecureField("新的六位数字短密钥", text: $new)
                .keyboardType(.numberPad)
            SecureField("再次输入六位数字短密钥", text: $confirmation)
                .keyboardType(.numberPad)
            Button("保存短密钥") {
                let currentKey = current
                let newKey = new
                current = ""
                new = ""
                confirmation = ""
                Task {
                    if await vault.changeShortKey(current: currentKey, new: newKey) { dismiss() }
                }
            }
            .disabled(current.isEmpty || !VaultDisk.validNumericShortKey(new) || new != confirmation)
        }
        .disabled(vault.busy)
        .navigationTitle("更改短密钥")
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
                SecureField("新的六位数字短密钥", text: $password)
                    .keyboardType(.numberPad)
                SecureField("再次输入六位数字短密钥", text: $confirmation)
                    .keyboardType(.numberPad)
                Button("验证并重设") {
                    guard let importedKey else { return }
                    let newKey = password
                    password = ""
                    confirmation = ""
                    Task { await vault.resetShortKey(file: importedKey, newShortKey: newKey) }
                }
                .disabled(!VaultDisk.validNumericShortKey(password) || password != confirmation || importedKey == nil || vault.busy)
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
