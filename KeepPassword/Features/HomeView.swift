import KeepPasswordCore
import SwiftUI

struct HomeView: View {
    let vault: VaultState
    let lock: () -> Void
    @AppStorage("dismissedAutoFillGuide") private var dismissedAutoFillGuide = false

    var body: some View {
        List {
            if AppVariant.supportsSystemAutofill && !dismissedAutoFillGuide {
                Section {
                    NavigationLink("设置系统密码填充") { VaultSettingsView(vault: vault, lock: lock) }
                    Button("稍后设置") { dismissedAutoFillGuide = true }
                }
            }
            Section("收藏") {
                let favorites = vault.currentItems.filter(\.favorite)
                if favorites.isEmpty {
                    Text("此空间还没有收藏。").foregroundStyle(.secondary)
                } else {
                    itemLinks(favorites)
                }
            }
            Section {
                NavigationLink { ToolsView(vault: vault) } label: { Label("工具", systemImage: "wrench.and.screwdriver") }
            }
            Section("最近查看") {
                if vault.recentItems.isEmpty {
                    Text("查看过的条目将显示在这里。").foregroundStyle(.secondary)
                } else {
                    itemLinks(vault.recentItems)
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("首页")
        .toolbar {
            ToolbarItem(placement: .topBarLeading) { SpacePicker(vault: vault) }
            ToolbarItem(placement: .topBarTrailing) {
                NavigationLink {
                    VaultSettingsView(vault: vault, lock: lock)
                } label: {
                    Label("设置", systemImage: "gearshape")
                }
            }
        }
    }

    private func itemLinks(_ items: [VaultItem]) -> some View {
        ForEach(items) { item in
            NavigationLink(value: item.id) { ItemRow(item: item) }
        }
    }
}
