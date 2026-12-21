import KeepPasswordCore
import SwiftUI
import UniformTypeIdentifiers

struct ObjectRestoreOnboarding: View {
    let vault: VaultState
    @State private var configuration = ObjectBackupConfiguration()
    @State private var versions: [ObjectBackupVersion] = []
    @State private var selected: ObjectBackupVersion?
    @State private var listed = false
    @State private var keySource = KeySource.remote
    @State private var keyObject = ""
    @State private var keyFile: Data?
    @State private var backupPassword = ""
    @State private var importing = false
    @State private var busy = false
    @State private var prepared: PreparedRestore?

    private enum KeySource: String, CaseIterable, Identifiable {
        case remote = "从存储桶下载"
        case local = "从文件选择"
        case password = "使用备份口令"

        var id: Self { self }
    }

    var body: some View {
        Form {
            ObjectStorageConnectionFields(configuration: $configuration)
            Section("备份文件") {
                Button("列出可恢复的备份") { Task { await list() } }
                if listed && versions.isEmpty { Text("此路径下没有找到加密备份。").foregroundStyle(.secondary) }
                if !versions.isEmpty {
                    Picker("备份版本", selection: $selected) {
                        Text("请选择").tag(nil as ObjectBackupVersion?)
                        ForEach(versions) { version in
                            Text(version.date.isEmpty ? version.key : "\(version.date) · \(version.key)")
                                .tag(Optional(version))
                        }
                    }
                }
            }
            Section {
                Picker("密钥来源", selection: $keySource) {
                    ForEach(KeySource.allCases) { Text($0.rawValue).tag($0) }
                }
                switch keySource {
                case .remote:
                    TextField("密钥对象路径，例如 keys/vault.kpkey", text: $keyObject)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                case .local:
                    Button(keyFile == nil ? "选择 .kpkey 文件" : "已选择 .kpkey 文件") { importing = true }
                case .password:
                    SecureField("独立备份口令", text: $backupPassword)
                }
                Button("下载并验证备份") { Task { await download() } }
                    .disabled(selected == nil || !hasCredential)
                if busy { ProgressView() }
            } header: {
                Text("解密备份")
            } footer: {
                if keySource == .remote {
                    Text("输入同一存储桶中已单独保存的 .kpkey 对象的完整路径。")
                }
            }
            Section {
                NavigationLink("使用已下载的备份文件") { LocalRestoreOnboarding(vault: vault) }
            }
        }
        .disabled(busy)
        .navigationTitle("S3 存储恢复")
        .onChange(of: configuration) { _, _ in
            listed = false
            versions = []
            selected = nil
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.data]) { result in
            do { keyFile = try VaultFile.read(result.get(), limit: 4096) }
            catch { vault.message = error.localizedDescription }
        }
        .navigationDestination(isPresented: Binding(get: { prepared != nil }, set: { if !$0 { prepared = nil } })) {
            if let prepared { SetupShortKeyView(vault: vault, prepared: prepared) }
        }
    }

    private var hasCredential: Bool {
        switch keySource {
        case .remote: !keyObject.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .local: keyFile != nil
        case .password: !backupPassword.isEmpty
        }
    }

    private func list() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            versions = try await ObjectBackup(configuration: configuration).versions()
            selected = versions.first
            listed = true
        } catch { vault.message = error.localizedDescription }
    }

    private func download() async {
        guard !busy, let selected else { return }
        busy = true
        defer { busy = false }
        do {
            let client = try ObjectBackup(configuration: configuration)
            let key: VaultKey?
            switch keySource {
            case .remote:
                key = try await client.downloadKey(object: keyObject.trimmingCharacters(in: .whitespacesAndNewlines))
            case .local:
                guard let keyFile else { throw VaultError.wrongKey }
                key = try VaultKey(file: keyFile)
            case .password:
                key = nil
            }
            let archive = try await client.download(selected)
            let password = keySource == .password ? backupPassword : ""
            let restored = try await Task.detached(priority: .userInitiated) {
                try ObjectBackupArchive.restore(archive, password: password, key: key,
                                                objectName: selected.key.split(separator: "/").last.map(String.init))
            }.value
            backupPassword = ""
            prepared = PreparedRestore(contents: restored)
        } catch { vault.message = error.localizedDescription }
    }
}

private struct LocalRestoreOnboarding: View {
    let vault: VaultState
    @State private var archive: Data?
    @State private var keyFile: Data?
    @State private var password = ""
    @State private var keyText = ""
    @State private var importsKey = false
    @State private var importing = false
    @State private var prepared: PreparedRestore?
    @State private var busy = false

    var body: some View {
        Form {
            Button(archive == nil ? "选择加密备份或旧版保险库" : "已选择备份文件") {
                importsKey = false
                importing = true
            }
            Button(keyFile == nil ? "选择 .kpkey 文件" : "已选择 .kpkey 文件") {
                importsKey = true
                importing = true
            }
            SecureField("或粘贴 KP2- 密钥", text: $keyText)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
            SecureField("或输入旧版保险库主密码／独立备份口令", text: $password)
            Button("验证并继续") { Task { await verify() } }
                .disabled(archive == nil || (keyFile == nil && keyText.isEmpty && password.isEmpty))
            if busy { ProgressView() }
        }
        .disabled(busy)
        .navigationTitle("从文件恢复")
        .fileImporter(isPresented: $importing, allowedContentTypes: [.data]) { result in
            do {
                let bytes = try VaultFile.read(result.get(), limit: importsKey ? 4096 : 32 * 1024 * 1024)
                if importsKey { keyFile = bytes } else { archive = bytes }
            } catch { vault.message = error.localizedDescription }
        }
        .navigationDestination(isPresented: Binding(get: { prepared != nil }, set: { if !$0 { prepared = nil } })) {
            if let prepared { SetupShortKeyView(vault: vault, prepared: prepared) }
        }
    }

    private func verify() async {
        guard !busy, let archive else { return }
        busy = true
        defer { busy = false }
        do {
            let data = keyText.isEmpty ? keyFile : Data(keyText.utf8)
            let password = password
            let restored = try await Task.detached(priority: .userInitiated) {
                let key = try data.map { try VaultKey(file: $0) }
                if key == nil, let legacy = try? VaultArchive(file: archive), legacy.isLegacyPasswordWrapped {
                    return try legacy.open(masterPassword: password)
                }
                return try ObjectBackupArchive.restore(archive, password: password, key: key)
            }.value
            keyText = ""
            self.password = ""
            prepared = PreparedRestore(contents: restored)
        } catch { vault.message = error.localizedDescription }
    }
}
