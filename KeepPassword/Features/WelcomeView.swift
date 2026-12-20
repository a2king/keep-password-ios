import KeepPasswordCore
import SwiftUI
import UniformTypeIdentifiers

struct WelcomeView: View {
    let vault: VaultState

    var body: some View {
        NavigationStack {
            List {
                Section("设置密码箱") {
                    NavigationLink {
                        CloudRestoreOnboarding(vault: vault)
                    } label: {
                        Label("从 Keep Password 云存储恢复", systemImage: "icloud.and.arrow.down")
                    }
                    NavigationLink {
                        ObjectRestoreOnboarding(vault: vault)
                    } label: {
                        Label("从 S3 存储恢复", systemImage: "externaldrive.badge.icloud")
                    }
                    NavigationLink {
                        LocalBackupMigration(vault: vault)
                    } label: {
                        Label("从本地加密备份迁入", systemImage: "folder.badge.plus")
                    }
                    NavigationLink {
                        SetupShortKeyView(vault: vault)
                    } label: {
                        Label("创建空密码箱", systemImage: "lock.shield")
                    }
                }
            }
            .navigationTitle("Keep Password")
        }
    }
}

struct PreparedRestore: Identifiable {
    let id = UUID()
    let contents: OpenVault
    var cloud: SyncBinding?
    var pairingID: String?
}

struct SetupShortKeyView: View {
    let vault: VaultState
    var prepared: PreparedRestore?
    @State private var shortKey = ""
    @State private var confirmation = ""

    var body: some View {
        Form {
            Section {
                SecureField("短密钥", text: $shortKey)
                    .keyboardType(.numberPad)
                    .accessibilityIdentifier("setup-short-key")
                SecureField("确认短密钥", text: $confirmation)
                    .keyboardType(.numberPad)
                    .accessibilityIdentifier("setup-confirm-short-key")
                Button(prepared == nil ? "创建密码箱" : "完成恢复") {
                    let key = shortKey
                    Task { await vault.initialize(shortKey: key, restored: prepared?.contents,
                                                  cloud: prepared?.cloud, pairingID: prepared?.pairingID) }
                }
                .disabled(!VaultDisk.validNumericShortKey(shortKey) || shortKey != confirmation)
                if vault.busy { ProgressView() }
            } header: {
                Text("设置短密钥")
            } footer: {
                Text("请输入 6 位数字，用于解锁这台 iPhone 上的密码箱。")
            }
        }
        .disabled(vault.busy)
        .navigationTitle(prepared == nil ? "创建空密码箱" : "恢复密码箱")
    }
}

private struct CloudRestoreOnboarding: View {
    let vault: VaultState
    @Environment(\.openURL) private var openURL
    @State private var openedWebsite = false
    @State private var email = ""
    @State private var password = ""
    @State private var code = ""
    @State private var binding: SyncBinding?
    @State private var keyText = ""
    @State private var importing = false
    @State private var pairing = false
    @State private var busy = false
    @State private var status = ""
    @State private var prepared: PreparedRestore?
    @State private var pairedRestore: PreparedRestore?

    private let website = URL(string: "https://www.keep-password.work/login")!

    var body: some View {
        Form {
            Section("官网登录") {
                Link("打开 Keep Password 官网登录页", destination: website)
                Text("在官网登录后返回此页，验证这台 iPhone。")
                    .font(.footnote).foregroundStyle(.secondary)
            }

            if let binding {
                Section("获取密码箱密钥") {
                    Button("在已同步的 PC 上批准", systemImage: "desktopcomputer") { pairing = true }
                    Button("选择 .kpkey 文件") { importing = true }
                    SecureField("或粘贴 KP2- 密钥", text: $keyText)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    Button("验证密钥并下载云端密码箱") {
                        let bytes = Data(keyText.utf8)
                        run {
                            prepared = try await prepare(key: VaultKey(file: bytes), binding: binding)
                            keyText = ""
                        }
                    }
                    .disabled(keyText.isEmpty)
                    if let id = binding.vaultKeyId { LabeledContent("云端密钥编号", value: id) }
                }
                Section {
                    Button("取消设备验证", role: .destructive) {
                        run {
                            defer {
                                self.binding = nil
                                code = ""
                                status = ""
                            }
                            try await VaultState.sync.unbind(token: binding.deviceToken)
                        }
                    }
                }
            } else {
                Section("验证这台 iPhone") {
                    TextField("网站邮箱", text: $email)
                        .keyboardType(.emailAddress).textContentType(.username)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    SecureField("网站密码", text: $password).textContentType(.password)
                    TextField("邮件验证码", text: $code)
                        .keyboardType(.numberPad).textContentType(.oneTimeCode)
                    Button("发送邮件验证码") {
                        run {
                            try await VaultState.sync.requestCode(email: normalizedEmail)
                            status = "已提交验证码请求。"
                        }
                    }
                    .disabled(normalizedEmail.isEmpty)
                    Button("验证并继续") {
                        let secret = password
                        password = ""
                        run {
                            let result = try await VaultState.sync.bind(email: normalizedEmail, password: secret,
                                                                        code: code.trimmingCharacters(in: .whitespacesAndNewlines),
                                                                        name: "iPhone")
                            binding = result
                            status = "设备验证成功。请选择获取密码箱密钥的方式。"
                        }
                    }
                    .disabled(normalizedEmail.isEmpty || password.isEmpty || code.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            if busy { ProgressView() }
            if !status.isEmpty { Text(status).foregroundStyle(.secondary) }
        }
        .disabled(busy)
        .navigationTitle("云存储恢复")
        .navigationBarBackButtonHidden(binding != nil || busy)
        .onAppear {
            guard !openedWebsite else { return }
            openedWebsite = true
            openURL(website)
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.data]) { result in
            guard let binding else { return }
            run {
                let key = try VaultKey(file: VaultFile.read(result.get(), limit: 4096))
                prepared = try await prepare(key: key, binding: binding)
            }
        }
        .sheet(isPresented: $pairing, onDismiss: {
            prepared = pairedRestore
            pairedRestore = nil
        }) {
            if let binding {
                NavigationStack {
                    PairingView(vault: vault, binding: binding) { key, id in
                        pairedRestore = try await prepare(key: key, binding: binding, pairingID: id)
                        pairing = false
                    }
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("关闭") { pairing = false }
                        }
                    }
                }
            }
        }
        .navigationDestination(isPresented: Binding(get: { prepared != nil }, set: { if !$0 { prepared = nil } })) {
            if let prepared { SetupShortKeyView(vault: vault, prepared: prepared) }
        }
    }

    private var normalizedEmail: String { email.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func prepare(key: VaultKey, binding: SyncBinding, pairingID: String? = nil) async throws -> PreparedRestore {
        let status = try await VaultState.sync.status(token: binding.deviceToken)
        guard let payload = try await VaultState.sync.fetch(token: binding.deviceToken, status: status, key: key) else {
            throw OnboardingError.emptyCloud
        }
        try Task.checkCancellation()
        return PreparedRestore(contents: OpenVault(key: key, payload: payload), cloud: binding, pairingID: pairingID)
    }

    private func run(_ action: @escaping () async throws -> Void) {
        guard !busy else { return }
        busy = true
        Task {
            defer { busy = false }
            do { try await action() }
            catch { vault.message = error.localizedDescription }
        }
    }
}

private enum OnboardingError: LocalizedError {
    case emptyCloud

    var errorDescription: String? {
        "这个账号的云存储没有可恢复的密码箱。"
    }
}

private struct LocalBackupMigration: View {
    let vault: VaultState
    @State private var archive: Data?
    @State private var keyFile: Data?
    @State private var selectingKey = false
    @State private var importing = false
    @State private var prepared: PreparedRestore?
    @State private var error = ""

    var body: some View {
        Form {
            Section {
                Button(archive == nil ? "选择 .kpbackup" : "重新选择备份") {
                    selectingKey = false
                    importing = true
                }
                Button(keyFile == nil ? "选择 .kpkey" : "重新选择密钥") {
                    selectingKey = true
                    importing = true
                }
                Button("验证备份") {
                    guard let archive, let keyFile else { return }
                    do {
                        let key = try VaultKey(file: keyFile)
                        let payload = try VaultArchive(file: archive).open(key: key)
                        prepared = PreparedRestore(contents: OpenVault(key: key, payload: payload))
                        error = ""
                    } catch { self.error = error.localizedDescription }
                }.disabled(archive == nil || keyFile == nil)
            } footer: { Text("迁入时保留原数据密钥，不会修改源库或自动绑定同步账号。请另设本机短密钥。") }
            if !error.isEmpty { Text(error).foregroundStyle(.red) }
            if let prepared {
                LabeledContent("有效条目", value: String(prepared.contents.payload.entries.filter { $0.deletedAt == nil }.count))
                NavigationLink("设置本机短密钥") { SetupShortKeyView(vault: vault, prepared: prepared) }
            }
        }
        .navigationTitle("迁入加密备份")
        .fileImporter(isPresented: $importing, allowedContentTypes: [.data]) { result in
            prepared = nil
            error = ""
            if selectingKey { keyFile = nil } else { archive = nil }
            do {
                let bytes = try VaultFile.read(result.get(), limit: selectingKey ? 4096 : 24 * 1024 * 1024)
                if selectingKey { keyFile = bytes } else { archive = bytes }
            } catch { self.error = error.localizedDescription }
        }
    }
}
