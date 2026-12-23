import KeepPasswordCore
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct ItemDetailView: View {
    let item: VaultItem
    let vault: VaultState
    @Environment(\.dismiss) private var dismiss
    @State private var editing = false
    @State private var deleting = false

    var body: some View {
        List {
            Section {
                ItemRow(item: item, showsSpace: true)
                LabeledContent("类型", value: item.passkey == nil ? item.type.title : "通行密钥")
                if let key = item.passkey {
                    LabeledContent("网站", value: key.rp)
                    LabeledContent("账号", value: key.username)
                    Text("删除前请确认网站还有其他登录方式。").font(.footnote)
                }
                LabeledContent("空间", value: item.space.isEmpty ? "未分类" : item.space)
                if !item.url.isEmpty { FieldRow("网址", item.url) }
                if !item.tags.isEmpty {
                    ScrollView(.horizontal) {
                        HStack {
                            ForEach(item.tags, id: \.self) { tag in
                                Text(tag)
                                    .font(.subheadline)
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 5)
                                    .foregroundStyle(tagColor(tag))
                                    .background(tagColor(tag).opacity(0.12), in: Capsule())
                            }
                        }
                    }
                    .accessibilityLabel("标签，\(item.tags.joined(separator: "、"))")
                }
                if let keyID = item.sshKeyId { LabeledContent("SSH 密钥", value: keyName(keyID)) }
                ForEach(item.fields.keys.sorted(), id: \.self) { name in
                    FieldRow(VaultField.title(name), item.fields[name] ?? "", secret: VaultField.isSensitive(name))
                }
            }

            ForEach(Array(item.accounts.enumerated()), id: \.element.id) { index, account in
                Section("账号 \(index + 1)") {
                    if item.accounts.count > 1, index != 0 {
                        Button("设为默认账号", systemImage: "star") {
                            var updated = item
                            let account = updated.accounts.remove(at: index)
                            updated.accounts.insert(account, at: 0)
                            do { try vault.save(updated) }
                            catch { vault.message = error.localizedDescription }
                        }
                        .disabled(vault.busy)
                    }
                    if !account.username.isEmpty { FieldRow("用户名", account.username) }
                    if !account.password.isEmpty { FieldRow("密码", account.password, secret: true) }
                    if let history = account.history, !history.isEmpty {
                        NavigationLink("密码历史（\(history.count)）") {
                            HistoryView(vault: vault, itemID: item.id, accountID: account.id)
                        }
                    }
                    if let keyID = account.sshKeyId { LabeledContent("SSH 密钥", value: keyName(keyID)) }
                    if let note = account.note, !note.isEmpty { FieldRow("账号备注", note) }
                    if let secret = account.totpSecret, let otp = try? OTP(secret) { OTPRow(otp: otp) }
                }
            }

            if !item.customFields.isEmpty {
                Section("自定义字段") {
                    ForEach(Array(item.customFields.enumerated()), id: \.offset) { _, field in
                        FieldRow(field.name, field.value, secret: field.sensitive)
                    }
                }
            }

            ForEach(Array(item.nodes.enumerated()), id: \.offset) { index, node in
                Section(node.name.isEmpty ? "节点 \(index + 1)" : node.name) {
                    FieldRow("主机", node.host)
                    if !node.role.isEmpty { FieldRow("角色", node.role) }
                    if !node.port.isEmpty { FieldRow("端口", node.port) }
                    if !node.service.isEmpty { FieldRow("服务", node.service) }
                }
            }

            AttachmentSection(vault: vault, item: item)
            if !item.note.isEmpty { Section("备注") { FieldRow("备注", item.note) } }
            Section { Button("删除条目", role: .destructive) { deleting = true }.disabled(vault.busy || !vault.vaultReady) }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(item.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button(item.favorite ? "取消收藏" : "收藏", systemImage: item.favorite ? "star.fill" : "star") {
                    vault.toggleFavorite(item.id)
                }
                .disabled(vault.busy)
            }
            if item.passkey == nil { ToolbarItem(placement: .topBarTrailing) { Button("编辑") { editing = true }.disabled(vault.busy || !vault.vaultReady) } }
        }
        .sheet(isPresented: $editing) { ItemEditorView(original: item, isNew: false, vault: vault) }
        .confirmationDialog("删除这条记录？", isPresented: $deleting, titleVisibility: .visible) {
            Button("删除", role: .destructive) {
                do { try vault.remove([item.id]); dismiss() }
                catch { vault.message = error.localizedDescription }
            }
        }
    }

    private func tagColor(_ tag: String) -> Color {
        let colors: [Color] = [.indigo, .teal, .blue, .purple, .brown]
        let hash = tag.utf8.reduce(0) { ($0 + Int($1)) % colors.count }
        return colors[hash]
    }

    private func keyName(_ id: UUID) -> String { vault.items.first { $0.id == id }?.name ?? "不可用" }
}

enum VaultField {
    static func standard(_ type: VaultKind) -> [String] {
        switch type {
        case .login: []
        case .server: ["protocol", "host", "port"]
        case .database: ["driver", "host", "port", "database", "connection"]
        case .sshKey: ["keyType", "privateKey", "publicKey", "passphrase", "fingerprint"]
        case .api: ["product", "environment", "clientId", "apiKey", "secret", "token"]
        case .cluster: ["protocol", "service"]
        }
    }

    static func title(_ field: String) -> String {
        if field.hasPrefix("autofillDomain.") { return "自动填充关联" }
        return [
            "protocol": "协议", "host": "主机", "port": "端口", "driver": "数据库类型",
            "database": "数据库", "connection": "连接字符串", "keyType": "密钥类型",
            "privateKey": "私钥", "publicKey": "公钥", "passphrase": "口令", "fingerprint": "指纹",
            "product": "产品", "environment": "环境", "clientId": "客户端 ID", "apiKey": "API 密钥",
            "secret": "密钥", "token": "令牌", "service": "服务"
        ][field] ?? field
    }

    static func isSensitive(_ name: String) -> Bool {
        let known = ["protocol", "host", "port", "driver", "database", "keyType", "publicKey",
                     "fingerprint", "product", "environment", "clientId", "service"]
        return !known.contains(name) && !name.hasPrefix("autofillDomain.")
    }
}

struct FieldRow: View {
    let name: String
    let value: String
    var secret: Bool
    @Environment(\.scenePhase) private var phase
    @Environment(\.isSceneCaptured) private var captured
    @State private var visible = false
    @State private var copied = false

    init(_ name: String, _ value: String, secret: Bool = false) {
        self.name = name
        self.value = value
        self.secret = secret
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(name).font(.subheadline).foregroundStyle(.secondary)
            HStack {
                Text(!secret || (visible && phase == .active && !captured) ? value : "••••••••")
                    .frame(maxWidth: .infinity, alignment: .leading)
                if secret {
                    Button(visible ? "隐藏\(name)" : "显示\(name)", systemImage: visible ? "eye.slash" : "eye") {
                        visible.toggle()
                    }
                    .labelStyle(.iconOnly)
                }
                Button(copied ? "已复制" : "复制\(name)", systemImage: copied ? "checkmark" : "document.on.document") {
                    copySecret(value)
                    copied = true
                }
                .labelStyle(.iconOnly)
                .disabled(value.isEmpty)
            }
            .buttonStyle(.borderless)
        }
        .onDisappear { visible = false; copied = false }
        .onChange(of: phase) { _, next in if next != .active { visible = false; copied = false } }
        .onChange(of: captured) { _, next in if next { visible = false } }
        .task(id: visible) {
            guard visible else { return }
            do { try await Task.sleep(for: .seconds(15)) } catch { return }
            visible = false
        }
        .task(id: copied) {
            guard copied else { return }
            do { try await Task.sleep(for: .seconds(1.5)) } catch { return }
            copied = false
        }
    }
}

@MainActor func copySecret(_ value: String, duration: TimeInterval = 30) {
    UIPasteboard.general.setItems([["public.utf8-plain-text": value]], options: [
        .localOnly: true, .expirationDate: Date.now.addingTimeInterval(duration)
    ])
}

@MainActor func copyOTP(_ otp: OTP) {
    let current = otp.value()
    copySecret(current.code, duration: Double(min(30, current.remaining)))
}

struct OTPRow: View {
    let otp: OTP

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let value = otp.value(at: context.date)
            HStack {
                VStack(alignment: .leading) {
                    Text(value.code).font(.title3.monospacedDigit())
                    Text("剩余 \(value.remaining) 秒").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("复制验证码", systemImage: "document.on.document") {
                    copyOTP(otp)
                }
                .buttonStyle(.borderless)
                .labelStyle(.iconOnly)
            }
        }
    }
}

private struct HistoryView: View {
    let vault: VaultState
    let itemID: UUID
    let accountID: UUID
    @State private var restore: PasswordRevision?
    @State private var clearing = false

    var body: some View {
        List {
            let history = vault.items.first { $0.id == itemID }?.accounts.first { $0.id == accountID }?.history ?? []
            if history.isEmpty { Text("暂无历史密码") }
            ForEach(history) { revision in
                Section {
                    FieldRow(revision.replacedAt, revision.password, secret: true)
                    Button("恢复此密码") { restore = revision }
                }
            }
            if !history.isEmpty { Button("清空历史", role: .destructive) { clearing = true } }
        }
        .disabled(vault.busy)
        .navigationTitle("密码历史")
        .confirmationDialog("清空这个账号的密码历史？", isPresented: $clearing, titleVisibility: .visible) {
            Button("清空", role: .destructive) { update(nil) }
        }
        .alert("将此密码设为当前密码？", isPresented: Binding(
            get: { restore != nil }, set: { if !$0 { restore = nil } }
        ), presenting: restore) { revision in
            Button("恢复") { update(revision) }
            Button("取消", role: .cancel) {}
        } message: { _ in Text("只修改保险库，网站密码不会改变。") }
    }

    private func update(_ revision: PasswordRevision?) {
        guard var item = vault.items.first(where: { $0.id == itemID }),
              let i = item.accounts.firstIndex(where: { $0.id == accountID }) else { return }
        if let revision {
            guard item.accounts[i].history?.contains(revision) == true else { return }
            item.accounts[i].password = revision.password
        } else { item.accounts[i].history = [] }
        do { try vault.save(item) } catch { vault.message = error.localizedDescription }
    }
}

private struct AttachmentSection: View {
    let vault: VaultState
    let item: VaultItem
    @State private var importing = false
    @State private var exporting = false
    @State private var selected: VaultAttachment?
    @State private var confirming = false

    var body: some View {
        Section("加密附件") {
            if !vault.vaultReady {
                Text("附件将在保险库完整载入后显示。").foregroundStyle(.secondary)
            }
            ForEach(item.attachments ?? []) { file in
                Button {
                    selected = file
                    confirming = true
                } label: {
                    LabeledContent(file.name, value: ByteCountFormatter.string(fromByteCount: Int64(file.bytes.count), countStyle: .file))
                }
            }
            Button("添加附件（每个最多 1 MiB）", systemImage: "paperclip") { importing = true }
        }
        .disabled(vault.busy || !vault.vaultReady)
        .fileImporter(isPresented: $importing, allowedContentTypes: [.data]) { result in
            do {
                let url = try result.get()
                let file = try VaultAttachment(name: url.lastPathComponent,
                                               bytes: VaultFile.read(url, limit: VaultAttachment.limit))
                try change { $0.append(file) }
            } catch { vault.message = error.localizedDescription }
        }
        .confirmationDialog("导出的文件将不再受保险库加密保护。", isPresented: $confirming,
                            titleVisibility: .visible, presenting: selected) { file in
            Button("导出明文副本") { exporting = true }
            Button("从条目删除附件", role: .destructive) {
                do { try change { $0.removeAll { $0.id == file.id } }; selected = nil }
                catch { vault.message = error.localizedDescription }
            }
        }
        .fileExporter(isPresented: $exporting, document: VaultFile(bytes: selected?.bytes ?? Data()),
                      contentType: .data, defaultFilename: selected?.name) { result in
            selected = nil
            if case .failure(let error) = result { vault.message = error.localizedDescription }
        }
    }

    private func change(_ operation: (inout [VaultAttachment]) -> Void) throws {
        guard var current = vault.items.first(where: { $0.id == item.id }) else { throw VaultError.noVault }
        var files = current.attachments ?? []
        operation(&files)
        current.attachments = files
        try vault.save(current)
    }
}
