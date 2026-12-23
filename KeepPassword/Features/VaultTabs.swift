import AppIntents
import KeepPasswordCore
import SwiftUI

struct VaultTabs: View {
    enum Destination: Hashable { case home, items, codes, search }
    let vault: VaultState
    let lock: () -> Void
    @State private var query = ""
    @State private var otpPath: [VaultItem.ID] = []
    @State private var destination = Destination.home
    @State private var activated: Set<Destination> = [.home]
    @State private var favoritesOnly = false
    @AppStorage("requestedShortcut") private var requestedShortcut = ""

    var body: some View {
        TabView(selection: $destination) {
            Tab("首页", systemImage: "house", value: Destination.home) {
                NavigationStack {
                    HomeView(vault: vault, lock: lock, showItems: { favorites in
                        favoritesOnly = favorites
                        destination = .items
                    }, showCodes: { destination = .codes }, showSearch: { destination = .search })
                        .itemDestinations(in: vault)
                }
            }

            Tab("条目", systemImage: "list.bullet", value: Destination.items) {
                if activated.contains(.items) || destination == .items {
                    NavigationStack {
                        ItemsView(vault: vault, favoritesOnly: $favoritesOnly)
                            .itemDestinations(in: vault)
                    }
                }
            }

            Tab("验证码", systemImage: "timer", value: Destination.codes) {
                if activated.contains(.codes) || destination == .codes {
                    NavigationStack(path: $otpPath) {
                        OTPListView(vault: vault) { otpPath.append($0) }
                            .itemDestinations(in: vault)
                    }
                }
            }

            Tab("搜索", systemImage: "magnifyingglass", value: Destination.search) {
                if activated.contains(.search) || destination == .search {
                    NavigationStack {
                        SearchView(vault: vault, query: query)
                            .itemDestinations(in: vault)
                    }
                }
            }
        }
        .searchable(text: $query, prompt: "名称、账号或标签")
        .onChange(of: destination) { _, next in activated.insert(next) }
        .onChange(of: vault.isUnlocked ? requestedShortcut : "", initial: true) { _, next in
            guard !next.isEmpty else { return }
            switch next {
            case "codes": destination = .codes
            case "search": destination = .search
            default: break
            }
            requestedShortcut = ""
        }
    }
}

struct OpenCodesIntent: AppIntent {
    static let title: LocalizedStringResource = "打开验证码"
    static let openAppWhenRun = true

    @MainActor func perform() async throws -> some IntentResult {
        UserDefaults.standard.set("codes", forKey: "requestedShortcut")
        return .result()
    }
}

struct SearchVaultIntent: AppIntent {
    static let title: LocalizedStringResource = "搜索保险库"
    static let openAppWhenRun = true

    @MainActor func perform() async throws -> some IntentResult {
        UserDefaults.standard.set("search", forKey: "requestedShortcut")
        return .result()
    }
}

struct VaultShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: OpenCodesIntent(), phrases: ["打开 \(.applicationName) 的验证码"],
                    shortTitle: "验证码", systemImageName: "timer")
        AppShortcut(intent: SearchVaultIntent(), phrases: ["搜索 \(.applicationName)"],
                    shortTitle: "搜索保险库", systemImageName: "magnifyingglass")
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
