import KeepPasswordCore
import SwiftUI
import UniformTypeIdentifiers

struct ObjectBackupView: View {
    let vault: VaultState
    @State private var configuration = ObjectBackupConfiguration()
    @State private var versions: [ObjectBackupVersion] = []
    @State private var selected: ObjectBackupVersion?
    @State private var status = ""
    @State private var keyFile: Data?
    @State private var restorePassword = ""
    @State private var shortKey = ""
    @State private var importing = false
    @State private var namingProfile = false
    @State private var profileName = ""
    @State private var pendingRestore: PendingRestore?
    @State private var confirmsRestore = false

    private struct PendingRestore {
        let file: Data
        let key: VaultKey
        let shortKey: String
        let preview: RestorePreview
    }

    var body: some View {
        Form {
            Section("存储配置") {
                Picker("当前配置", selection: Binding(get: { vault.activeObjectProfile }, set: selectProfile)) {
                    Text("默认配置").tag("")
                    ForEach(vault.objectProfiles, id: \.self) { Text($0).tag($0) }
                }
                Button("添加配置", systemImage: "plus") { namingProfile = true }
            }
            ObjectStorageConnectionFields(configuration: $configuration)

            Section("备份设置") {
                SecureField("独立备份口令（可选，至少 12 个字符）", text: $configuration.backupPassword)
                Toggle("在前台保存后自动备份", isOn: $configuration.automatic)
                Button("保存配置") {
                    do { try vault.saveObjectConfig(configuration); status = "已保存到钥匙串。" }
                    catch { vault.message = error.localizedDescription }
                }
                Button("测试连接") { Task { await run { try await $0.testConnection(); status = "连接成功。" } } }
                Button("立即备份") {
                    Task {
                        await run { client in
                            guard let opened = vault.opened else { throw VaultError.noVault }
                            try await client.upload(opened)
                            status = "已上传加密备份。"
                        }
                    }
                }
                Button("查看历史版本") { Task { await run { versions = try await $0.versions() } } }
                if !status.isEmpty { Text(status).foregroundStyle(.secondary) }
                if !vault.objectStatus.isEmpty { Text(vault.objectStatus).foregroundStyle(.secondary) }
            }

            if !versions.isEmpty {
                Section("历史版本") {
                    ForEach(versions) { version in
                        Button {
                            selected = version
                            keyFile = nil
                        } label: {
                            VStack(alignment: .leading) {
                                Text(version.date)
                                Text(version.key).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            if vault.busy { ProgressView() }
        }
        .disabled(vault.busy)
        .navigationTitle("对象存储备份")
        .onAppear {
            if let stored = vault.objectConfig() { configuration = stored }
        }
        .alert("添加存储配置", isPresented: $namingProfile) {
            TextField("配置名称", text: $profileName)
            Button("添加") {
                vault.addObjectProfile(profileName)
                profileName = ""
                loadProfile()
            }
            Button("取消", role: .cancel) { profileName = "" }
        }
        .confirmationDialog("替换当前保险库？", isPresented: $confirmsRestore, titleVisibility: .visible) {
            Button("确认还原", role: .destructive) {
                guard let pendingRestore else { return }
                self.pendingRestore = nil
                Task { await vault.restore(file: pendingRestore.file, keyFile: nil,
                                           shortKey: pendingRestore.shortKey, restoredKey: pendingRestore.key,
                                           preview: pendingRestore.preview) }
            }
            Button("取消", role: .cancel) { pendingRestore = nil }
        } message: {
            if let preview = pendingRestore?.preview {
                Text("新增 \(preview.added) 项，更改 \(preview.changed) 项，移除 \(preview.removed) 项。覆盖前会保留本机加密备份。")
            }
        }
        .sheet(item: $selected) { version in
            NavigationStack {
                Form {
                    SecureField("当前短密钥", text: $shortKey)
                    SecureField("备份口令（如已设置）", text: $restorePassword)
                    Button(keyFile == nil ? "选择其他 .kpkey（可选）" : "已选择 .kpkey") { importing = true }
                    Button("验证并预览还原") { restore(version) }
                        .disabled(shortKey.isEmpty)
                }
                .navigationTitle("还原历史版本")
                .toolbar { ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { selected = nil }
                } }
                .fileImporter(isPresented: $importing, allowedContentTypes: [.data]) { result in
                    do { keyFile = try VaultFile.read(result.get(), limit: 4096) }
                    catch { vault.message = error.localizedDescription }
                }
                .onDisappear { shortKey = ""; restorePassword = "" }
            }
        }
    }

    private func restore(_ version: ObjectBackupVersion) {
        let secret = shortKey
        let password = restorePassword
        let keyFile = keyFile
        selected = nil
        Task {
            do {
                guard let existing = vault.opened else { throw VaultError.noVault }
                let config = configuration
                let data = try await ObjectBackup(configuration: config).download(version)
                let restore = try await Task.detached {
                    let fallback = try keyFile.map { try VaultKey(file: $0) } ?? existing.key
                    return try ObjectBackupArchive.unwrap(data, password: password, fallback: fallback,
                                                         objectName: version.key.split(separator: "/").last.map(String.init))
                }.value
                let preview = try vault.previewRestore(file: restore.archive, keyFile: nil, restoredKey: restore.key)
                pendingRestore = PendingRestore(file: restore.archive, key: restore.key, shortKey: secret, preview: preview)
                confirmsRestore = true
            } catch { vault.message = error.localizedDescription }
        }
    }

    private func selectProfile(_ name: String) {
        vault.selectObjectProfile(name)
        loadProfile()
    }

    private func loadProfile() {
        configuration = vault.objectConfig() ?? ObjectBackupConfiguration()
        versions = []
        status = ""
    }

    private func run(_ operation: (ObjectBackup) async throws -> Void) async {
        await vault.perform { _ in try await operation(ObjectBackup(configuration: configuration)) }
    }
}


struct ObjectStorageConnectionFields: View {
    @Binding var configuration: ObjectBackupConfiguration

    var body: some View {
        Section("存储提供商") {
            Picker("提供商", selection: $configuration.provider) {
                ForEach(ObjectBackupConfiguration.Provider.allCases) { Text($0.rawValue).tag($0) }
            }
            TextField("HTTPS Endpoint", text: $configuration.endpoint).keyboardType(.URL)
            TextField("存储桶", text: $configuration.bucket)
            TextField("区域", text: $configuration.region)
            TextField("对象前缀", text: $configuration.prefix)
            if configuration.provider == .s3 || configuration.provider == .custom {
                Toggle("虚拟主机寻址", isOn: $configuration.virtualHost)
            }
            TextField("Access Key ID", text: $configuration.accessKey)
            SecureField("Secret Access Key", text: $configuration.secretKey)
            SecureField("会话令牌（可选）", text: $configuration.sessionToken)
        }
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
    }
}
