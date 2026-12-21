import KeepPasswordCore
import SwiftUI
import UniformTypeIdentifiers

struct VaultSettingsView: View {
    let vault: VaultState
    let lock: () -> Void
    @AppStorage("lockDelay") private var lockDelay = 0
    @AppStorage("idleLockDelay") private var idleLockDelay = 0
    @Environment(\.scenePhase) private var phase
    @State private var naming = false
    @State private var newName = ""
    @State private var probeMessage = ""
    @State private var shortKey = ""
    @State private var exportingKey = false

    var body: some View {
        Form {
            Section {
                VaultSwitcher(vault: vault)
                Button("添加保险库", systemImage: "plus") { naming = true }.disabled(vault.busy)
            } header: { Text("保险库") } footer: {
                Text("名称会在锁屏显示。切换时锁定当前库，系统自动填充仅使用主库。完整迁移请在新库导入加密备份。")
            }
            .alert("新保险库", isPresented: $naming) {
                TextField("名称", text: $newName)
                Button("继续") { vault.addVault(newName); newName = "" }
                Button("取消", role: .cancel) { newName = "" }
            }
            Section("安全") {
                if let id = vault.keyID { LabeledContent("密钥编号", value: id) }
                Button("立即锁定", action: lock)
                Picker("后台锁定时间", selection: $lockDelay) {
                    Text("立即").tag(0)
                    Text("30 秒").tag(30)
                    Text("1 分钟").tag(60)
                    Text("5 分钟").tag(300)
                }
                Picker("前台闲置锁定", selection: $idleLockDelay) {
                    Text("关闭").tag(0)
                    Text("1 分钟").tag(60)
                    Text("3 分钟").tag(180)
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

            Section("账号与设备") {
                NavigationLink("账号数据同步") { CloudSyncView(vault: vault) }
                if let binding = vault.binding {
                    NavigationLink("设备配对") { PairingView(vault: vault, binding: binding) }
                }
            }

            Section("备份与数据") {
                NavigationLink("本地备份、恢复与 CSV") { TransferView(vault: vault) }
                NavigationLink("对象存储备份") { ObjectBackupView(vault: vault) }
                NavigationLink("最近删除") { RecentlyDeletedView(vault: vault) }
                NavigationLink("空间与标签") { GroupingSettingsView(vault: vault) }
            }

            if vault.systemFill {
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
            Section("关于") {
                LabeledContent("版本", value: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "—")
                NavigationLink("隐私与数据") { VaultPrivacyView() }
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
        guard vault.systemFill else { return }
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

private struct GroupingSettingsView: View {
    let vault: VaultState
    @State private var previous: String?
    @State private var name = ""
    @State private var isSpace = false

    var body: some View {
        List {
            Section("空间") {
                ForEach(vault.spaces.filter { !$0.isEmpty }, id: \.self) { space in
                    Button(space) { select(space, isSpace: true) }
                }
            }
            Section("标签") {
                let tags = Set(vault.items.flatMap(\.tags) + (vault.opened?.payload.tags ?? []))
                ForEach(tags.sorted(), id: \.self) { tag in
                    Button(tag) { select(tag, isSpace: false) }
                }
            }
        }
        .navigationTitle("空间与标签")
        .disabled(vault.busy)
        .alert("修改名称", isPresented: Binding(get: { previous != nil }, set: { if !$0 { previous = nil } })) {
            TextField("名称", text: $name)
            Button("保存") {
                guard let previous else { return }
                let next = name.trimmingCharacters(in: .whitespacesAndNewlines)
                do { try vault.renameGrouping(previous, to: next, isSpace: isSpace) }
                catch { vault.message = error.localizedDescription }
            }
            .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("取消", role: .cancel) {}
        }
    }

    private func select(_ value: String, isSpace: Bool) {
        self.isSpace = isSpace
        name = value
        previous = value
    }
}

private struct VaultPrivacyView: View {
    var body: some View {
        List {
            Text("保险库在此设备上加密保存。开启云同步或备份后，App 会向你选择的服务发送加密保险库。")
            Text("密码与验证码保留在本机剪贴板中，过期后由系统清除。明文 CSV 需要单独确认。")
            Text("Face ID 或 Touch ID 由系统处理。恢复密钥可以解密你的保险库，请与备份分开存放。")
        }
        .navigationTitle("隐私与数据")
    }
}

private struct RecentlyDeletedView: View {
    let vault: VaultState
    @State private var items: [VaultItem] = []

    var body: some View {
        List {
            Section {
                ForEach(items) { item in
                    HStack {
                        ItemRow(item: item)
                        Spacer()
                        Button("恢复") {
                            do { try vault.recoverDeleted(item.id); reload() }
                            catch { vault.message = error.localizedDescription }
                        }
                        .disabled(vault.busy)
                    }
                }
            } footer: {
                Text("此 iPhone 删除的条目可在 30 天内恢复。恢复后，条目会随下次同步回到其他设备。")
            }
        }
        .overlay {
            if items.isEmpty { ContentUnavailableView("没有最近删除的条目", systemImage: "trash") }
        }
        .navigationTitle("最近删除")
        .onAppear(perform: reload)
        .onChange(of: vault.busy) { _, busy in if !busy { reload() } }
    }

    private func reload() {
        do { items = try vault.loadRecentlyDeleted() }
        catch { vault.message = error.localizedDescription }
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

struct VaultSwitcher: View {
    let vault: VaultState
    var body: some View {
        Menu {
            Button("主保险库") { vault.switchTo = "" }.disabled(vault.profile.isEmpty)
            ForEach(VaultState.profiles.keys.sorted(), id: \.self) { id in
                Button(VaultState.profiles[id] ?? "") { vault.switchTo = id }.disabled(vault.profile == id)
            }
        } label: {
            Label(vault.profileName, systemImage: "lock.rectangle.stack")
        }
        .disabled(vault.busy)
    }
}
