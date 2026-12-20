import KeepPasswordCore
import SwiftUI

struct HomeView: View {
    let vault: VaultState
    let lock: () -> Void
    let showItems: (Bool) -> Void
    let showCodes: () -> Void
    @AppStorage("dismissedAutoFillGuide") private var dismissedAutoFillGuide = false
    @State private var draft: VaultItem?
    @State private var showsSettings = false

    var body: some View {
        List {
            let favorites = vault.currentItems.filter(\.favorite)
            let codeCount = vault.currentItems.flatMap(\.accounts).filter { $0.totpSecret != nil }.count
            Section {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 125))], spacing: 10) {
                    Button { showItems(false) } label: { tile("全部条目", "key", vault.currentItems.count) }
                    Button { showItems(true) } label: { tile("收藏", "star", favorites.count) }
                    Button(action: showCodes) { tile("验证码", "timer", codeCount) }
                    NavigationLink { AuditView(vault: vault) } label: { tile("安全检查", "checkmark.shield") }
                }
                .buttonStyle(.plain)
                .listRowBackground(Color.clear)
            }
            NavigationLink {
                CloudSyncView(vault: vault)
            } label: {
                Label(vault.syncSummary, systemImage: "arrow.trianglehead.clockwise.icloud")
            }
            if vault.binding != nil, vault.syncPending || vault.syncStatusText.hasPrefix("同步暂停") {
                if let last = vault.lastSync { LabeledContent("上次成功", value: last.formatted()) }
                if vault.recovery == nil {
                    Button("重试同步", systemImage: "arrow.clockwise") { Task { await vault.syncNow() } }
                        .disabled(vault.busy)
                }
            }
            if vault.systemFill && !dismissedAutoFillGuide {
                Section {
                    NavigationLink("设置系统密码填充") { VaultSettingsView(vault: vault, lock: lock) }
                    Button("稍后设置") { dismissedAutoFillGuide = true }
                }
            }
            Section("收藏") {
                if favorites.isEmpty {
                    Text("此空间还没有收藏。").foregroundStyle(.secondary)
                } else {
                    itemLinks(Array(favorites.prefix(5)))
                }
            }
            Section {
                NavigationLink { ToolsView(vault: vault) } label: { Label("工具", systemImage: "wrench.and.screwdriver") }
            }
            Section("最近查看") {
                if vault.recentItems.isEmpty {
                    Text("查看过的条目将显示在这里。").foregroundStyle(.secondary)
                } else {
                    itemLinks(Array(vault.recentItems.prefix(5)))
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(vault.profile.isEmpty ? "首页" : vault.profileName)
        .sheet(item: $draft) { ItemEditorView(original: $0, isNew: true, vault: vault) }
        .navigationDestination(isPresented: $showsSettings) { VaultSettingsView(vault: vault, lock: lock) }
        .toolbar {
            ToolbarItem(placement: .topBarLeading) { SpacePicker(vault: vault) }
            ToolbarItem(placement: .topBarTrailing) {
                Button("新建登录条目", systemImage: "plus") {
                    var item = VaultItem()
                    item.space = vault.space ?? ""
                    item.accounts = [VaultAccount()]
                    draft = item
                }
                .disabled(vault.busy)
            }
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button("设置", systemImage: "gearshape") { showsSettings = true }
                    Button("立即锁定", systemImage: "lock", action: lock)
                } label: {
                    Label("设置", systemImage: "gearshape")
                }
            }
        }
    }

    private func tile(_ title: String, _ symbol: String, _ count: Int? = nil) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Image(systemName: symbol).font(.title3).foregroundStyle(.tint).accessibilityHidden(true)
            Text(title).font(.subheadline.weight(.semibold))
            if let count { Text(count, format: .number).font(.title2.monospacedDigit()).foregroundStyle(.primary) }
        }
        .frame(maxWidth: .infinity, minHeight: 78, alignment: .leading)
        .padding(12)
        .background(.fill.tertiary, in: RoundedRectangle(cornerRadius: 18))
        .contentShape(RoundedRectangle(cornerRadius: 18))
    }

    private func itemLinks(_ items: [VaultItem]) -> some View {
        ForEach(items) { item in
            NavigationLink(value: item.id) { ItemRow(item: item) }
                .contextMenu {
                    ForEach(Array(item.accounts.enumerated()), id: \.element.id) { index, account in
                        Section("账号 \(index + 1) · \(account.username)") {
                            if !account.username.isEmpty {
                                Button("复制用户名") { copySecret(account.username); vault.visit(item.id) }
                            }
                            if !account.password.isEmpty {
                                Button("复制密码") { copySecret(account.password); vault.visit(item.id) }
                            }
                            if let secret = account.totpSecret, let otp = try? OTP(secret) {
                                Button("复制验证码") { copyOTP(otp); vault.visit(item.id) }
                            }
                        }
                    }
                }
        }
    }
}
