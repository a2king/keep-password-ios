import KeepPasswordCore
import SwiftUI
import UniformTypeIdentifiers

struct VaultSettingsView: View {
    let vault: VaultState
    let lock: () -> Void
    @AppStorage("lockDelay") private var lockDelay = 0
    @Environment(\.scenePhase) private var phase
    @State private var probeMessage = ""
    @State private var shortKey = ""
    @State private var exportingKey = false

    var body: some View {
        Form {
            Section("保险库") {
                if let id = vault.keyID { LabeledContent("密钥编号", value: id) }
                Button("立即锁定", action: lock)
                Picker("后台锁定时间", selection: $lockDelay) {
                    Text("立即").tag(0)
                    Text("30 秒").tag(30)
                    Text("1 分钟").tag(60)
                    Text("5 分钟").tag(300)
                }
                Toggle("Face ID / Touch ID 解锁", isOn: Binding(
                    get: { vault.deviceUnlockEnabled ?? false },
                    set: { enabled in Task { await vault.setDeviceUnlockEnabled(enabled) } }
                ))
                .disabled(vault.busy || vault.deviceUnlockEnabled == nil)
                NavigationLink("更改短密钥") { ChangeShortKeyView(vault: vault) }
                Button("导出恢复密钥") { exportingKey = true }
            }

            Section("数据与同步") {
                NavigationLink("账号数据同步") { CloudSyncView(vault: vault) }
                NavigationLink("加密备份和 CSV") { TransferView(vault: vault) }
                if let binding = vault.binding {
                    NavigationLink("设备配对") { PairingView(vault: vault, binding: binding) }
                }
            }

            if AppVariant.supportsSystemAutofill {
                Section {
                    Button("开始检测") { refreshProbe(start: true) }
                    Button("刷新结果") { refreshProbe() }
                    Text(probeMessage).foregroundStyle(.secondary)
                } header: {
                    Text("自动填充")
                } footer: {
                    Text("在系统「设置 → 通用 → 自动填充与密码」启用 Keep Password，并在上方开启设备解锁。")
                }
            }
        }
        .navigationTitle("设置")
        .onAppear { refreshSettings() }
        .onChange(of: phase) { _, next in if next == .active { refreshSettings() } }
        .onChange(of: vault.keyID) { vault.refreshDeviceUnlockStatus() }
        .sheet(isPresented: $exportingKey) {
            NavigationStack {
                Form {
                    SecureField("当前短密钥", text: $shortKey)
                    Button("导出恢复密钥") {
                        let password = shortKey
                        shortKey = ""
                        exportingKey = false
                        Task {
                            do { vault.pendingKeyExport = try await vault.exportKey(shortKey: password) }
                            catch { vault.message = error.localizedDescription }
                        }
                    }
                    .disabled(shortKey.isEmpty || vault.busy)
                }
                .navigationTitle("导出恢复密钥")
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("取消") { exportingKey = false } } }
                .onDisappear { shortKey = "" }
            }
        }
    }

    private func refreshSettings() {
        vault.refreshDeviceUnlockStatus()
        refreshProbe()
    }

    private func refreshProbe(start: Bool = false) {
        guard AppVariant.supportsSystemAutofill else { return }
        do {
            let probe = try AppGroupProbe()
            if start { try probe.start() }
            probeMessage = switch try probe.status() {
            case .notStarted: "尚未检测共享容器。"
            case .waitingForExtension: "已写入测试文件，等待扩展确认。"
            case .confirmed: "主 App 和扩展已成功读写共享容器。"
            }
        } catch { probeMessage = "共享容器不可用。请检查两个 Target 的签名和 App Group 配置。" }
    }
}

struct CloudSyncView: View {
    let vault: VaultState
    @State private var email = ""
    @State private var password = ""
    @State private var code = ""
    @State private var deviceName = "iPhone"
    @State private var importing = false
    @State private var confirmUnbind = false
    @State private var status: SyncStatus?

    var body: some View {
        Form {
            if let binding = vault.binding {
                Section("当前设备") {
                    LabeledContent("设备编号", value: String(binding.deviceId))
                    if let status {
                        LabeledContent("云端版本", value: String(status.vaultVersion))
                        LabeledContent("云端密钥编号", value: status.vaultKeyId ?? "未记录")
                    }
                    Button("立即同步") { Task { await vault.syncNow(); await refresh() } }
                    Button("使用云端 .kpkey 恢复") { importing = true }
                    Button("解绑此设备", role: .destructive) { confirmUnbind = true }
                }
                NavigationLink("设备配对") { PairingView(vault: vault, binding: binding) }
            } else {
                Section("绑定网站账号") {
                    TextField("网站邮箱", text: $email).keyboardType(.emailAddress).textInputAutocapitalization(.never)
                    SecureField("网站密码", text: $password)
                    TextField("邮件验证码", text: $code).keyboardType(.numberPad)
                    TextField("设备名称", text: $deviceName)
                    Button("发送验证码") { Task { await vault.requestCode(email: email) } }.disabled(email.isEmpty)
                    Button("绑定并同步") {
                        let secret = password
                        password = ""
                        Task { await vault.bind(email: email, password: secret, code: code, name: deviceName); await refresh() }
                    }
                    .disabled(email.isEmpty || password.isEmpty || code.isEmpty || deviceName.isEmpty)
                }
            }
            if vault.busy { ProgressView() }
            if !vault.syncStatusText.isEmpty { Section { Text(vault.syncStatusText) } }
        }
        .navigationTitle("账号数据同步")
        .disabled(vault.busy)
        .task { await refresh() }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.data]) { result in
            do {
                let file = try VaultFile.read(result.get(), limit: 4096)
                Task { await vault.prepareRecovery(file: file) }
            } catch { vault.message = error.localizedDescription }
        }
        .confirmationDialog("解绑此设备？", isPresented: $confirmUnbind) {
            Button("解绑", role: .destructive) { Task { await vault.unbind() } }
        }
        .sheet(isPresented: Binding(get: { vault.recovery != nil }, set: { if !$0 { vault.cancelRecovery() } })) {
            if let recovery = vault.recovery { RecoveryView(vault: vault, recovery: recovery) }
        }
    }

    private func refresh() async {
        if let binding = vault.binding { status = try? await VaultState.sync.status(token: binding.deviceToken) }
    }
}

struct RecoveryView: View {
    let vault: VaultState
    let recovery: VaultState.Recovery
    @Environment(\.dismiss) private var dismiss
    @State private var choices: [UUID: Bool] = [:]
    @State private var shortKey = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("换用云端密钥") {
                    SecureField("当前短密钥", text: $shortKey)
                    if recovery.conflicts.isEmpty { Text("没有内容冲突。") }
                }
                ForEach(recovery.conflicts) { conflict in
                    Picker(conflict.local.name.isEmpty ? conflict.remote.name : conflict.local.name, selection: Binding(
                        get: { choices[conflict.id] ?? conflict.preferRemote },
                        set: { choices[conflict.id] = $0 }
                    )) {
                        Text(conflict.local.deletedAt == nil ? "保留本机：\(conflict.local.name)" : "保留本机删除结果").tag(false)
                        Text(conflict.remote.deletedAt == nil ? "保留云端：\(conflict.remote.name)" : "保留云端删除结果").tag(true)
                    }
                    if let localTime = conflict.local.updatedAt, let remoteTime = conflict.remote.updatedAt {
                        VStack(alignment: .leading) {
                            Text("本机修改：\(localTime)")
                            Text("云端修改：\(remoteTime)")
                        }
                        .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Button("合并并同步") { Task { await vault.recover(shortKey: shortKey, choices: choices) } }
                    .disabled(shortKey.isEmpty || vault.busy)
                if vault.busy { ProgressView() }
            }
            .navigationTitle("恢复同步")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } } }
        }
    }
}
