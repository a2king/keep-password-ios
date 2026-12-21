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
    @AppStorage("idleLockDelay") private var idleLockDelay = 0
    #if DEBUG && targetEnvironment(simulator) && PERSONAL_TEAM_BUILD
    @State private var vault = VaultState(profile: ProcessInfo.processInfo.arguments.contains("-isolatedUITest") ? UUID().uuidString : "")
    #else
    @State private var vault = VaultState()
    #endif
    @State private var backgroundAt: Date?
    @State private var unlockSession = 0
    @State private var export = false
    @State private var lastInteraction = Date.now
    @State private var idleLocked = false

    private var simulatingPreview: Bool {
        #if DEBUG && targetEnvironment(simulator) && PERSONAL_TEAM_BUILD
        vault.awaitingActivation && ProcessInfo.processInfo.arguments.contains("-simulateUnlockPreview")
        #else
        false
        #endif
    }

    private var shielded: Bool { phase != .active || captured || simulatingPreview }

    var body: some View {
        let unlocked = vault.opened != nil
        let preview = (phase == .inactive || simulatingPreview) && !captured && vault.foreground && unlocked && vault.awaitingActivation
        ZStack {
            // Lay out an empty tab hierarchy during authentication. Discard it on lock or cancellation.
            if unlocked || vault.authenticatingDevice {
                VaultTabs(vault: vault, lock: vault.lock)
                    .opacity(unlocked && !shielded ? 1 : 0)
                    .accessibilityHidden(!unlocked || shielded)
                    .allowsHitTesting(unlocked)
                    .disabled(!unlocked)
            }
            if !unlocked {
                if vault.exists {
                    UnlockView(vault: vault, automaticallyAuthenticates: !idleLocked)
                        .id(unlockSession)
                } else {
                    WelcomeView(vault: vault)
                }
            }
        }
        .id(vault.profile)
        .safeAreaInset(edge: .top) {
            if vault.opened == nil && !VaultState.profiles.isEmpty {
                VaultSwitcher(vault: vault)
            }
        }
        .onChange(of: vault.switchTo) { _, next in
            guard let next, !vault.busy, next != vault.profile else { return }
            vault.setForeground(false)
            vault.lock()
            idleLocked = false
            unlockSession += 1
            vault = VaultState(profile: next)
        }
        .background(WindowPrivacyShield(vault: vault, active: shielded, preview: preview, presented: vault.didPresentAuthenticatedCover) {
            if idleLockDelay > 0 { lastInteraction = .now }
        })
        .accessibilityHidden(shielded)
        .allowsHitTesting(!shielded)
        .overlay {
            if shielded {
                VaultLockBackdrop()
            }
        }
        .onChange(of: phase) { _, next in
            if next == .active { lastInteraction = .now }
            if next != .inactive { vault.endActivationWait() }
            if next == .background {
                vault.clearHomeRoute()
                vault.setForeground(false)
                backgroundAt = .now
                if lockDelay == 0 { vault.lock() }
            }
            if next == .active, let date = backgroundAt {
                if Date.now.timeIntervalSince(date) >= Double(lockDelay) { vault.lock() }
                backgroundAt = nil
                idleLocked = false
                unlockSession += 1
                vault.refresh()
                vault.setForeground(true)
                vault.didUnlock()
            }
        }
        .onChange(of: vault.pendingHomeRoute) { _, route in
            if simulatingPreview && route != nil { vault.endActivationWait() }
        }
        .onChange(of: captured) { _, recording in
            if recording { vault.clearHomeRoute() }
        }
        .task(id: idleLockDelay) {
            guard idleLockDelay > 0 else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                if phase == .active, vault.opened != nil, !vault.busy,
                   Date.now.timeIntervalSince(lastInteraction) >= Double(idleLockDelay) {
                    idleLocked = true
                    vault.lock()
                    unlockSession += 1
                    lastInteraction = .now
                }
            }
        }
        .onChange(of: vault.opened != nil) { _, opened in
            if opened {
                if phase != .inactive && !simulatingPreview { vault.endActivationWait() }
                idleLocked = false
                lastInteraction = .now
            }
        }
        .onChange(of: vault.pendingKeyExport) { _, value in
            #if DEBUG && targetEnvironment(simulator) && PERSONAL_TEAM_BUILD
            if ProcessInfo.processInfo.arguments.contains("-isolatedUITest") {
                vault.pendingKeyExport = nil
                return
            }
            #endif
            export = value != nil
        }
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

private struct VaultLockBackdrop: View {
    var showsBrand = true
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        ZStack {
            (scheme == .dark ? Color(red: 0.07, green: 0.08, blue: 0.15) : Color(red: 0.93, green: 0.95, blue: 1))
            if !reduceTransparency {
                RadialGradient(colors: [.indigo.opacity(scheme == .dark ? 0.55 : 0.25), .clear],
                               center: .topLeading, startRadius: 15, endRadius: 460)
                RadialGradient(colors: [.blue.opacity(0.20), .clear],
                               center: .bottomTrailing, startRadius: 0, endRadius: 350)
            }
            if showsBrand {
                VStack(spacing: 15) {
                    Image(systemName: "lock.shield")
                        .font(.system(size: 44, weight: .medium))
                        .frame(width: 82, height: 82)
                        .background(.fill.tertiary, in: RoundedRectangle(cornerRadius: 25))
                        .accessibilityHidden(true)
                    Text("K Pwd").font(.largeTitle.weight(.semibold))
                }
                .offset(y: -45)
            }
        }
        .ignoresSafeArea()
    }
}

private struct WindowPrivacyShield: UIViewRepresentable {
    let vault: VaultState
    let active: Bool
    let preview: Bool
    let presented: () -> Void
    let interaction: () -> Void

    func makeUIView(context: Context) -> Anchor { Anchor() }

    func updateUIView(_ view: Anchor, context: Context) {
        view.vault = vault
        vault.authenticationWindow = view.window
        view.active = active
        view.preview = preview
        view.presented = presented
        view.interaction = interaction
        view.updateCover()
    }

    static func dismantleUIView(_ view: Anchor, coordinator: ()) {
        view.restoreAccessibility()
        view.cover.removeFromSuperview()
        view.activity.view?.removeGestureRecognizer(view.activity)
    }

    final class Anchor: UIView {
        weak var vault: VaultState?
        var active = false
        var preview = false
        var presented: (() -> Void)?
        private var homeCover: UIView?
        var interaction: (() -> Void)?
        fileprivate lazy var activity: ActivityRecognizer = {
            let recognizer = ActivityRecognizer { [weak self] in
                if self?.preview == true { self?.vault?.notePreviewTouch() }
                self?.interaction?()
            }
            recognizer.cancelsTouchesInView = false
            recognizer.delaysTouchesBegan = false
            recognizer.delaysTouchesEnded = false
            return recognizer
        }()
        fileprivate let cover: UIView = {
            let view = UIView()
            let backdrop = UIHostingConfiguration { VaultLockBackdrop() }
                .margins(.all, 0)
                .makeContentView()
            backdrop.frame = view.bounds
            backdrop.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            backdrop.accessibilityElementsHidden = true
            view.addSubview(backdrop)
            view.backgroundColor = .systemBackground
            view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            view.accessibilityViewIsModal = true
            view.isAccessibilityElement = true
            view.accessibilityLabel = "Keep Password"
            return view
        }()

        override func didMoveToWindow() {
            super.didMoveToWindow()
            vault?.authenticationWindow = window
            activity.view?.removeGestureRecognizer(activity)
            window?.addGestureRecognizer(activity)
            updateCover()
        }

        private weak var shieldedRoot: UIView?
        private var previouslyHidden = false

        func restoreAccessibility() {
            shieldedRoot?.accessibilityElementsHidden = previouslyHidden
            shieldedRoot = nil
        }

        func updateCover() {
            let root = active ? window?.rootViewController?.viewIfLoaded : nil
            if root !== shieldedRoot {
                restoreAccessibility()
                shieldedRoot = root
                previouslyHidden = root?.accessibilityElementsHidden ?? false
                root?.accessibilityElementsHidden = true
            }
            cover.isAccessibilityElement = !preview
            if !active || !preview {
                homeCover?.removeFromSuperview()
                homeCover = nil
            }
            guard active, let window else { cover.removeFromSuperview(); return }
            if cover.superview !== window {
                cover.frame = window.bounds
                window.addSubview(cover)
            }
            if preview, homeCover == nil, let vault, vault.opened != nil {
                let snapshot = AuthenticatedHomeCover(summary: vault.home, hasSync: vault.binding != nil) { [weak self, weak vault] route in
                    guard let self, self.preview, self.active, self.window != nil else { return }
                    vault?.selectHomeRoute(route)
                }
                let landing = UIHostingConfiguration { snapshot }
                    .margins(.all, 0)
                    .makeContentView()
                landing.frame = cover.bounds
                landing.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                landing.backgroundColor = .systemGroupedBackground
                cover.addSubview(landing)
                homeCover = landing
                presented?()
            }
            window.bringSubviewToFront(cover)
        }
    }

    fileprivate final class ActivityRecognizer: UIGestureRecognizer {
        let interaction: () -> Void

        init(interaction: @escaping () -> Void) {
            self.interaction = interaction
            super.init(target: nil, action: nil)
        }

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
            interaction()
            state = .failed
        }
    }
}

private struct UnlockView: View {
    let vault: VaultState
    let automaticallyAuthenticates: Bool
    @Environment(\.scenePhase) private var phase
    @Environment(\.isSceneCaptured) private var captured
    @State private var attemptedDeviceUnlock = false
    @State private var showsShortKey = false
    @State private var shortKey = ""
    @State private var usesLegacyKey = false
    @State private var resetsShortKey = false
    @ScaledMetric(relativeTo: .title) private var keypadButtonSize: CGFloat = 94

    init(vault: VaultState, automaticallyAuthenticates: Bool) {
        self.vault = vault
        self.automaticallyAuthenticates = automaticallyAuthenticates
        _attemptedDeviceUnlock = State(initialValue: !automaticallyAuthenticates)
        _showsShortKey = State(initialValue: !automaticallyAuthenticates)
    }

    private var canStartDeviceUnlock: Bool {
        phase == .active && vault.foreground && !captured && !vault.busy && !attemptedDeviceUnlock && !resetsShortKey
    }

    var body: some View {
        Group {
            if showsShortKey {
                ViewThatFits(in: .vertical) {
                    shortKeyContent
                    ScrollView { shortKeyContent }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .safeAreaInset(edge: .bottom) {
                    Button("使用 .kpkey 重设短密钥") { resetsShortKey = true }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 16)
                }
            } else {
                VStack {
                    Spacer()
                    ProgressView("正在解锁保险库")
                        .padding(.bottom, 72)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background { VaultLockBackdrop(showsBrand: !showsShortKey) }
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
            TimelineView(.periodic(from: .now, by: 1)) { context in
                if let until = vault.shortKeyRetryAfter, until > context.date {
                    Text("请在 \(Int(ceil(until.timeIntervalSince(context.date)))) 秒后重试")
                        .font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
                }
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
            if vault.canRetryDeviceUnlock || !automaticallyAuthenticates {
                Button("重试面容或指纹识别", systemImage: "faceid") {
                    shortKey = ""
                    showsShortKey = false
                    attemptedDeviceUnlock = false
                }
                .font(.footnote)
            }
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
