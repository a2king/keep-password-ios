import KeepPasswordCore
import SwiftUI

struct VaultTabs: View {
    let vault: VaultState
    let lock: () -> Void
    @State private var query = ""
    @State private var otpPath: [VaultItem.ID] = []

    var body: some View {
        TabView {
            Tab("首页", systemImage: "house") {
                NavigationStack {
                    HomeView(vault: vault, lock: lock)
                        .itemDestinations(in: vault)
                }
            }

            Tab("条目", systemImage: "list.bullet") {
                NavigationStack {
                    ItemsView(vault: vault)
                        .itemDestinations(in: vault)
                }
            }

            Tab("验证码", systemImage: "timer") {
                NavigationStack(path: $otpPath) {
                    OTPListView(vault: vault) { otpPath.append($0) }
                        .itemDestinations(in: vault)
                }
            }

            Tab(role: .search) {
                NavigationStack {
                    SearchView(vault: vault, query: query)
                        .itemDestinations(in: vault)
                }
            }
        }
        .searchable(text: $query, prompt: "名称、账号或标签")
    }
}

private extension View {
    func itemDestinations(in vault: VaultState) -> some View {
        navigationDestination(for: VaultItem.ID.self) { id in
            if let item = vault.items.first(where: { $0.id == id }) {
                ItemDetailView(item: item, vault: vault)
                    .onAppear { vault.visit(id) }
            }
        }
    }
}

struct SpacePicker: View {
    @Bindable var vault: VaultState

    var body: some View {
        Menu {
            Picker("空间", selection: $vault.space) {
                Text("全部空间").tag(nil as String?)
                ForEach(vault.spaces, id: \.self) { space in
                    Text(space.isEmpty ? "未分类" : space).tag(Optional(space))
                }
            }
        } label: {
            Label(vault.space ?? "全部空间", systemImage: "square.stack")
        }
        .accessibilityLabel("当前空间，\(vault.space ?? "全部空间")")
    }
}
