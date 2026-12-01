import KeepPasswordCore
import SwiftUI

struct OTPListView: View {
    let vault: VaultState
    @State private var creating = false

    var body: some View {
        List {
            ForEach(vault.items) { item in
                let accounts = item.accounts.filter { $0.totpSecret != nil }
                if !accounts.isEmpty {
                    Section(item.name) {
                        ForEach(accounts) { account in
                            if !account.username.isEmpty { Text(account.username) }
                            if let secret = account.totpSecret, let otp = try? OTP(secret) { OTPRow(otp: otp) }
                        }
                        NavigationLink("查看条目", value: item.id)
                    }
                }
            }
        }
        .navigationTitle("验证码")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("添加验证码", systemImage: "plus") { creating = true }
            }
        }
        .sheet(isPresented: $creating) { OTPCreateView(vault: vault) }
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
