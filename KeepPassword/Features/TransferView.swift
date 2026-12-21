import KeepPasswordCore
import SwiftUI
import UniformTypeIdentifiers

struct TransferView: View {
    let vault: VaultState
    @State private var file: Data?
    @State private var keyFile: Data?
    @State private var importMode: Import?
    @State private var importing = false
    @State private var exportMode: Export = .backup
    @State private var exporting = false
    @State private var exportBytes = Data()
    @State private var showCSVExport = false
    @State private var restoreConfirmation = false
    @State private var restorePreview: RestorePreview?
    @State private var shortKey = ""
    @State private var csv: CSVPreview?
    @State private var undo = false

    private enum Import { case backup, key, csv }
    private enum Export {
        case backup, csv
        var type: UTType { self == .backup ? .kpBackup : .commaSeparatedText }
    }
    private struct CSVPreview: Identifiable {
        let id = UUID()
        let file: VaultCSV
    }

    var body: some View {
        Form {
            Section("加密备份") {
                Button("导出加密备份") {
                    do {
                        guard let session = vault.opened else { throw VaultError.noVault }
                        exportBytes = try VaultArchive.export(session.payload, key: session.key)
                        exportMode = .backup
                        exporting = true
                    } catch { vault.message = error.localizedDescription }
                }
                Button(file == nil ? "选择加密备份" : "已选择加密备份") { choose(.backup) }
                Button("选择本机回退备份") {
                    do { file = try vault.previousBackup(); keyFile = nil }
                    catch { vault.message = "无法读取本机回退备份。" }
                }
                if file != nil {
                    Button(keyFile == nil ? "选择其他 .kpkey（可选）" : "已选择恢复密钥") { choose(.key) }
                    SecureField("当前短密钥", text: $shortKey)
                    Button("预览还原") {
                        guard let file else { return }
                        do {
                            restorePreview = try vault.previewRestore(file: file, keyFile: keyFile)
                            restoreConfirmation = true
                        } catch { vault.message = error.localizedDescription }
                    }
                    .disabled(shortKey.isEmpty)
                }
            }
            Section("CSV") {
                Button("导入 CSV") { choose(.csv) }
                Button("明文导出 CSV") { showCSVExport = true }
                if !vault.importedIDs.isEmpty {
                    Button("撤销本次导入", role: .destructive) { undo = true }
                }
            }
            NavigationLink("对象存储备份") { ObjectBackupView(vault: vault) }
            if vault.busy { ProgressView() }
        }
        .navigationTitle("备份和迁移")
        .disabled(vault.busy)
        .fileImporter(isPresented: $importing, allowedContentTypes: [.data, .commaSeparatedText]) { result in
            do {
                let data = try VaultFile.read(result.get(), limit: importMode == .key ? 4096 : 24 * 1024 * 1024)
                switch importMode {
                case .backup: file = data; keyFile = nil
                case .key: keyFile = data
                case .csv: csv = CSVPreview(file: try VaultCSV(file: data))
                case nil: break
                }
            } catch { vault.message = error.localizedDescription }
        }
        .fileExporter(isPresented: $exporting, document: VaultFile(bytes: exportBytes),
                      contentType: exportMode.type, defaultFilename: "KeepPassword") { result in
            exportBytes = Data()
            if case .failure(let error) = result { vault.message = error.localizedDescription }
        }
        .sheet(item: $csv) { preview in
            CSVImportView(csv: preview.file, save: vault.importCSV)
        }
        .alert("验证短密钥后导出明文", isPresented: $showCSVExport) {
            SecureField("当前短密钥", text: $shortKey)
            Button("导出", role: .destructive) {
                let secret = shortKey
                shortKey = ""
                Task { await exportCSV(shortKey: secret) }
            }
            Button("取消", role: .cancel) { shortKey = "" }
        } message: { Text("CSV 含明文账号、密码和验证码密钥，不含历史、附件和通行密钥。完整迁移请使用加密备份。") }
        .confirmationDialog("用该备份替换当前保险库？", isPresented: $restoreConfirmation, titleVisibility: .visible) {
            Button("验证并还原", role: .destructive) {
                guard let file, let restorePreview else { return }
                let secret = shortKey
                shortKey = ""
                Task { await vault.restore(file: file, keyFile: keyFile, shortKey: secret, preview: restorePreview) }
            }
        } message: {
            if let restorePreview {
                Text("新增 \(restorePreview.added) 项，更改 \(restorePreview.changed) 项，移除 \(restorePreview.removed) 项。覆盖前会保留本机加密备份。")
            }
        }
        .confirmationDialog("撤销本次导入？", isPresented: $undo, titleVisibility: .visible) {
            Button("撤销导入", role: .destructive) {
                do { try vault.undoCSVImport() }
                catch { vault.message = error.localizedDescription }
            }
        }
    }

    private func choose(_ type: Import) { importMode = type; importing = true }

    private func exportCSV(shortKey: String) async {
        do {
            _ = try await vault.exportKey(shortKey: shortKey)
            guard vault.opened != nil else { return }
            exportBytes = VaultCSV.export(vault.items)
            exportMode = .csv
            exporting = true
        } catch { vault.message = error.localizedDescription }
    }
}

private struct CSVImportView: View {
    let csv: VaultCSV
    let save: ([VaultItem]) throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var mapping: [CSVField: Int]
    @State private var kind = VaultKind.login
    @State private var error: String?

    init(csv: VaultCSV, save: @escaping ([VaultItem]) throws -> Void) {
        self.csv = csv
        self.save = save
        _mapping = State(initialValue: csv.suggestedMapping)
    }

    var body: some View {
        let entries = csv.items(mapping: mapping, kind: kind)
        let valid = entries.compactMap { $0 }
        NavigationStack {
            Form {
                Picker("默认条目类型", selection: $kind) {
                    ForEach(VaultKind.allCases) { Text($0.title).tag($0) }
                }
                Section("列映射") {
                    ForEach(CSVField.allCases) { column in
                        Picker(column.rawValue, selection: Binding(get: { mapping[column] ?? -1 }, set: {
                            mapping[column] = $0 >= 0 ? $0 : nil
                        })) {
                            Text("忽略").tag(-1)
                            ForEach(csv.header.indices, id: \.self) { Text(csv.header[$0]).tag($0) }
                        }
                    }
                }
                Section("预览 · \(valid.count) 条有效，\(entries.count - valid.count) 条无效") {
                    ForEach(valid.prefix(20)) { Text($0.name) }
                }
                if let error { Text(error).foregroundStyle(.red) }
            }
            .navigationTitle("导入预览")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("导入") {
                        do { try save(valid); dismiss() }
                        catch { self.error = error.localizedDescription }
                    }.disabled(valid.isEmpty)
                }
            }
        }
    }
}
