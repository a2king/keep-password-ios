import KeepPasswordCore
import SwiftUI

struct ItemEditorView: View {
    let original: VaultItem
    let isNew: Bool
    let vault: VaultState
    @Environment(\.dismiss) private var dismiss
    @State private var item: VaultItem
    @State private var tagText: String
    @State private var cancelling = false
    @State private var scanning: UUID?
    @State private var error: String?

    init(original: VaultItem, isNew: Bool, vault: VaultState) {
        self.original = original
        self.isNew = isNew
        self.vault = vault
        _item = State(initialValue: original)
        _tagText = State(initialValue: original.tags.joined(separator: "、"))
    }

    private var dirty: Bool { item != original || tagText != original.tags.joined(separator: "、") }

    var body: some View {
        NavigationStack {
            Form {
                Section(item.type.title) {
                    TextField("名称", text: $item.name).accessibilityIdentifier("entry-name")
                    if item.type == .login { TextField("网址", text: $item.url).keyboardType(.URL).textInputAutocapitalization(.never) }
                    TextField("空间", text: $item.space)
                    TextField("标签，用顿号分隔", text: $tagText)
                    Toggle("收藏", isOn: $item.favorite)
                    TextField("备注", text: $item.note, axis: .vertical)
                }
                fields
                if [.login, .server, .database, .cluster].contains(item.type) { accounts }
                if item.type == .cluster { nodes }
                customFields
                if let error { Section { Text(error).foregroundStyle(.red) } }
            }
            .navigationTitle(isNew ? "新建条目" : "编辑条目")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { if dirty { cancelling = true } else { dismiss() } }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存", action: save)
                        .disabled(item.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .confirmationDialog("放弃未保存的修改？", isPresented: $cancelling, titleVisibility: .visible) {
                Button("放弃修改", role: .destructive) { dismiss() }
            }
            .sheet(isPresented: Binding(get: { scanning != nil }, set: { if !$0 { scanning = nil } })) {
                QRView { text in
                    guard let index = item.accounts.firstIndex(where: { $0.id == scanning }) else { return }
                    do {
                        let otp = try OTP(text)
                        item.accounts[index].totpSecret = text
                        if item.name.isEmpty { item.name = otp.issuer ?? otp.label }
                    } catch { self.error = "二维码未包含有效的 TOTP 密钥。" }
                    scanning = nil
                }
            }
        }
        .interactiveDismissDisabled(dirty)
    }

    @ViewBuilder private var fields: some View {
        let keys = VaultField.standard(item.type) + item.fields.keys.sorted().filter { !VaultField.standard(item.type).contains($0) }
        if !keys.isEmpty {
            Section("连接与凭据") {
                ForEach(keys, id: \.self) { key in
                    let value = Binding(get: { item.fields[key] ?? "" }, set: { item.fields[key] = $0 })
                    if VaultField.isSensitive(key) {
                        SecureField(VaultField.title(key), text: value)
                    } else {
                        TextField(VaultField.title(key), text: value, axis: key == "publicKey" ? .vertical : .horizontal)
                    }
                }
            }
        }
    }

    private var accounts: some View {
        Section("账号") {
            ForEach($item.accounts) { $account in
                VStack(alignment: .leading, spacing: 12) {
                    TextField("用户名", text: $account.username).textInputAutocapitalization(.never)
                    SecureField("密码", text: $account.password).accessibilityIdentifier("entry-password")
                    Button("生成随机密码", systemImage: "key") { account.password = PasswordTools.password(length: 20) }
                    TextField("账号备注", text: optional($account.note))
                    if item.type == .login {
                        SecureField("Base32 或 otpauth://", text: optional($account.totpSecret))
                        Button("扫描验证码二维码", systemImage: "qrcode.viewfinder") { scanning = account.id }
                    }
                    if item.type == .server || item.type == .cluster {
                        Picker("SSH 密钥", selection: $account.sshKeyId) {
                            Text("密码认证").tag(nil as UUID?)
                            ForEach(vault.items.filter { $0.type == .sshKey }) { key in
                                Text(key.name).tag(Optional(key.id))
                            }
                        }
                        .onChange(of: account.sshKeyId) { _, id in account.auth = id == nil ? nil : "sshKey" }
                    }
                }
            }
            .onDelete { item.accounts.remove(atOffsets: $0) }
            .onMove { item.accounts.move(fromOffsets: $0, toOffset: $1) }
            Button("添加账号", systemImage: "plus") { item.accounts.append(VaultAccount()) }
        }
    }

    private var nodes: some View {
        Section("集群节点") {
            ForEach(item.nodes.indices, id: \.self) { index in
                VStack {
                    TextField("节点名称", text: $item.nodes[index].name)
                    TextField("主机", text: $item.nodes[index].host)
                    TextField("端口", text: $item.nodes[index].port).keyboardType(.numberPad)
                    TextField("角色", text: $item.nodes[index].role)
                    TextField("服务", text: $item.nodes[index].service)
                }
            }
            .onDelete { item.nodes.remove(atOffsets: $0) }
            Button("添加节点", systemImage: "plus") { item.nodes.append(VaultNode()) }
        }
    }

    private var customFields: some View {
        Section("自定义字段") {
            ForEach(item.customFields.indices, id: \.self) { index in
                VStack {
                    TextField("字段名", text: $item.customFields[index].name)
                    if item.customFields[index].sensitive {
                        SecureField("字段值", text: $item.customFields[index].value)
                    } else {
                        TextField("字段值", text: $item.customFields[index].value)
                    }
                    Toggle("敏感字段", isOn: $item.customFields[index].sensitive)
                }
            }
            .onDelete { item.customFields.remove(atOffsets: $0) }
            Button("添加自定义字段", systemImage: "plus") { item.customFields.append(VaultCustomField()) }
            if item.accounts.count > 1 { EditButton() }
            if !isNew && dirty { Button("撤销修改") { item = original; tagText = original.tags.joined(separator: "、") } }
        }
    }

    private func optional(_ value: Binding<String?>) -> Binding<String> {
        Binding(get: { value.wrappedValue ?? "" }, set: { value.wrappedValue = $0.isEmpty ? nil : $0 })
    }

    private func save() {
        if !isNew, vault.items.first(where: { $0.id == original.id }) != original {
            error = "条目已被修改或删除，请重新打开后再编辑。"
            return
        }
        var saved = item
        saved.name = saved.name.trimmingCharacters(in: .whitespacesAndNewlines)
        saved.space = String(saved.space.trimmingCharacters(in: .whitespacesAndNewlines).prefix(40))
        saved.tags = Array(Set(tagText.split(whereSeparator: { "、,，;；\n".contains($0) })
            .map { String($0.trimmingCharacters(in: .whitespacesAndNewlines).prefix(40)) }
            .filter { !$0.isEmpty })).sorted()
        saved.fields = saved.fields.filter { !$0.value.isEmpty }
        saved.customFields.removeAll { $0.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        if let validation = saved.validationMessage() { error = validation; return }
        do {
            for account in saved.accounts {
                if let secret = account.totpSecret { _ = try OTP(secret) }
            }
            try vault.save(saved)
            dismiss()
        } catch { self.error = error.localizedDescription }
    }
}
