import KeepPasswordCore
import SwiftUI
import UIKit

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
                LabeledContent("类型", value: item.type.title)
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

            if !item.note.isEmpty { Section("备注") { FieldRow("备注", item.note) } }
            Section { Button("删除条目", role: .destructive) { deleting = true }.disabled(vault.busy) }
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
            ToolbarItem(placement: .topBarTrailing) { Button("编辑") { editing = true }.disabled(vault.busy) }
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
