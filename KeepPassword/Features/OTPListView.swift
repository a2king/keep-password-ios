import KeepPasswordCore
import SwiftUI

struct OTPListView: View {
    let vault: VaultState
    let openItem: (VaultItem.ID) -> Void
    @State private var pinnedOnly = false
    @State private var creating = false
    @State private var query = ""

    var body: some View {
        List {
            let items = vault.currentItems.filter { !pinnedOnly || $0.favorite }.sorted { $0.favorite && !$1.favorite }
            ForEach(items) { item in
                ForEach(item.accounts) { account in
                    if let secret = account.totpSecret, let otp = try? OTP(secret) {
                        let subtitle = account.username.isEmpty ? otp.label : account.username
                        if query.isEmpty || item.matchesSearch(query) || subtitle.localizedStandardContains(query) {
                            OTPListRow(title: item.name, subtitle: subtitle, otp: otp)
                                .contextMenu {
                                    Button("查看条目", systemImage: "list.bullet.rectangle") { openItem(item.id) }
                                    Button(item.favorite ? "取消置顶" : "置顶", systemImage: "pin") {
                                        vault.toggleFavorite(item.id)
                                    }
                                    .disabled(vault.busy)
                                }
                        }
                    }
                }
            }
        }
        .listStyle(.plain)
        .searchable(text: $query, prompt: "搜索验证码")
        .navigationTitle("验证码")
        .toolbar {
            ToolbarItem(placement: .topBarLeading) { SpacePicker(vault: vault) }
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button(pinnedOnly ? "显示全部" : "仅看置顶", systemImage: pinnedOnly ? "pin.fill" : "pin") {
                    pinnedOnly.toggle()
                }
                Button("添加验证码", systemImage: "plus") { creating = true }
            }
        }
        .sheet(isPresented: $creating) { OTPCreateView(vault: vault) }
    }
}

private struct OTPListRow: View {
    let title: String
    let subtitle: String
    let otp: OTP
    @State private var copied = false
    @State private var copyCount = 0

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let value = otp.value(at: context.date)
            Button {
                copyOTP(otp)
                copied = true
                copyCount += 1
            } label: {
                HStack(alignment: .top, spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(title).font(.headline).foregroundStyle(.primary)
                        if !subtitle.isEmpty && subtitle != title {
                            Text(subtitle).font(.subheadline).foregroundStyle(.secondary)
                        }
                        Text(grouped(value.code))
                            .font(.system(.title2, design: .monospaced, weight: .semibold))
                            .foregroundStyle(value.remaining <= min(5, otp.period / 4) ? Color.orange : Color.accentColor)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    countdown(remaining: value.remaining)
                }
                .padding(.vertical, 7)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("轻点以复制当前验证码")
            .overlay(alignment: .trailing) {
                if copied {
                    Text("已复制").font(.caption.weight(.semibold))
                        .padding(6).background(.regularMaterial, in: Capsule())
                        .padding(.trailing, 24)
                        .allowsHitTesting(false)
                }
            }
            .sensoryFeedback(.success, trigger: copyCount)
        }
        .task(id: copyCount) {
            guard copied else { return }
            do { try await Task.sleep(for: .seconds(1.25)) } catch { return }
            copied = false
        }
    }

    private func countdown(remaining: Int) -> some View {
        ZStack {
            Circle().strokeBorder(.quaternary, lineWidth: 2)
            Circle()
                .trim(from: 0, to: CGFloat(remaining) / CGFloat(otp.period))
                .stroke(style: StrokeStyle(lineWidth: 2, lineCap: .round))
                .foregroundStyle(remaining <= min(5, otp.period / 4) ? Color.orange : Color.accentColor)
                .rotationEffect(.degrees(-90))
                .padding(1)
        }
        .frame(width: 19, height: 19)
        .accessibilityLabel("剩余 \(remaining) 秒")
    }

    private func grouped(_ code: String) -> String {
        let split = code.index(code.startIndex, offsetBy: code.count / 2)
        return "\(code[..<split]) \(code[split...])"
    }
}

private struct OTPCreateView: View {
    let vault: VaultState
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var secret = ""
    @State private var scanning = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                TextField("名称", text: $name)
                SecureField("Base32 或 otpauth://", text: $secret)
                Button("扫描二维码", systemImage: "qrcode.viewfinder") { scanning = true }
                if let error { Text(error).foregroundStyle(.red) }
            }
            .navigationTitle("添加独立验证码")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存", action: save).disabled(secret.isEmpty)
                }
            }
            .sheet(isPresented: $scanning) {
                QRView { text in
                    do {
                        let parsed = try OTP(text)
                        secret = text
                        if name.isEmpty { name = parsed.issuer ?? parsed.label }
                    } catch { self.error = "二维码未包含有效的 TOTP 密钥。" }
                    scanning = false
                }
            }
        }
    }

    private func save() {
        do {
            let otp = try OTP(secret)
            let duplicate = vault.items.lazy.flatMap(\.accounts).contains { account in
                guard let secret = account.totpSecret, let existing = try? OTP(secret) else { return false }
                return otp.generatesSameCodes(as: existing)
            }
            guard !duplicate else { error = "保险库已包含此验证码。"; return }
            let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
            var item = VaultItem()
            item.name = title.isEmpty ? (otp.issuer ?? (otp.label.isEmpty ? "验证码" : otp.label)) : title
            item.space = vault.space ?? ""
            var account = VaultAccount()
            account.totpSecret = secret
            item.accounts = [account]
            try vault.save(item)
            dismiss()
        } catch { self.error = error.localizedDescription }
    }
}
