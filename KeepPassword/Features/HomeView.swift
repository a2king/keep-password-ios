import KeepPasswordCore
import SwiftUI

struct HomeView: View {
    let vault: VaultState
    let lock: () -> Void
    let showItems: (Bool) -> Void
    let showCodes: () -> Void
    let showSearch: () -> Void
    @AppStorage("dismissedAutoFillGuide") private var dismissedAutoFillGuide = false
    @Environment(\.scenePhase) private var phase
    @Environment(\.isSceneCaptured) private var captured
    @State private var draft: VaultItem?
    @State private var showsSettings = false
    @State private var previewDestination: VaultState.HomeRoute?

    private func addLogin() {
        var item = VaultItem()
        item.space = vault.space ?? ""
        item.accounts = [VaultAccount()]
        draft = item
    }

    var body: some View {
        List {
            let summary = vault.home
            Section {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 125))], spacing: 10) {
                    Button { showItems(false) } label: { homeTile("全部条目", "key", summary.count) }
                    Button { showItems(true) } label: { homeTile("收藏", "star", summary.favoriteCount) }
                    Button(action: showCodes) { homeTile("验证码", "timer", summary.codeCount) }
                    NavigationLink { AuditView(vault: vault) } label: { homeTile("安全检查", "checkmark.shield") }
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
                if summary.favorites.isEmpty {
                    Text("此空间还没有收藏。").foregroundStyle(.secondary)
                } else {
                    itemLinks(summary.favorites)
                }
            }
            Section {
                NavigationLink { ToolsView(vault: vault) } label: { Label("工具", systemImage: "wrench.and.screwdriver") }
            }
            Section("最近查看") {
                if summary.recent.isEmpty {
                    Text("查看过的条目将显示在这里。").foregroundStyle(.secondary)
                } else {
                    itemLinks(Array(summary.recent.prefix(5)))
                }
            }
        }
        .listStyle(.insetGrouped)
        .onChange(of: vault.opened != nil && phase == .active && !captured, initial: true) { _, visible in
            if visible { vault.recordVisibleHome() }
        }
        .onChange(of: phase == .active && !captured && vault.foreground && vault.opened != nil ? vault.pendingHomeRoute : nil, initial: true) { _, route in
            guard let route else { return }
            vault.clearHomeRoute()
            switch route {
            case .home: break
            case .search: showSearch()
            case .items: showItems(false)
            case .favorites: showItems(true)
            case .codes: showCodes()
            case .add: addLogin()
            case .settings: showsSettings = true
            case .audit, .sync, .tools: previewDestination = route
            }
        }
        .navigationDestination(item: $previewDestination) { route in
            switch route {
            case .audit: AuditView(vault: vault)
            case .tools: ToolsView(vault: vault)
            case .sync: CloudSyncView(vault: vault)
            default: EmptyView()
            }
        }
        .navigationTitle(vault.profile.isEmpty ? "首页" : vault.profileName)
        .sheet(item: $draft) { ItemEditorView(original: $0, isNew: true, vault: vault) }
        .navigationDestination(isPresented: $showsSettings) { VaultSettingsView(vault: vault, lock: lock) }
        .toolbar {
            ToolbarItem(placement: .topBarLeading) { SpacePicker(vault: vault) }
            ToolbarItem(placement: .topBarTrailing) {
                Button("新建登录条目", systemImage: "plus") {
                    addLogin()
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

private func homeTile(_ title: String, _ symbol: String, _ count: Int? = nil) -> some View {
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

/// Only aggregate values may cross into the privacy cover.
struct AuthenticatedHomeCover: View {
    private let total, favorites, codes, recent: Int
    private let hasSync: Bool

    private let select: (VaultState.HomeRoute) -> Void
    @State private var selected: VaultState.HomeRoute?

    private func routeButton<Content: View>(_ route: VaultState.HomeRoute, @ViewBuilder content: () -> Content) -> some View {
        Button {
            selected = route
            select(route)
        } label: {
            content()
                .overlay {
                    if selected == route {
                        RoundedRectangle(cornerRadius: 16).stroke(Color.indigo, lineWidth: 2)
                    }
                }
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("preview-\(route)")
    }

    init(summary: HomeSummary, hasSync: Bool, select: @escaping (VaultState.HomeRoute) -> Void) {
        self.select = select
        total = summary.count
        favorites = summary.favoriteCount
        codes = summary.codeCount
        recent = min(5, summary.recent.count)
        self.hasSync = hasSync
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("首页").font(.largeTitle.bold())
                Spacer()
                routeButton(.add) { Image(systemName: "plus").frame(width: 44, height: 44).contentShape(Rectangle()) }
                routeButton(.settings) { Image(systemName: "gearshape").frame(width: 44, height: 44).contentShape(Rectangle()) }.padding(.leading, 16)
            }
            .padding(.horizontal, 20)
            .padding(.top, 48)
            List {
                Section {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 125))], spacing: 10) {
                        routeButton(.items) { homeTile("全部条目", "key", total) }
                        routeButton(.favorites) { homeTile("收藏", "star", favorites) }
                        routeButton(.codes) { homeTile("验证码", "timer", codes) }
                        routeButton(.audit) { homeTile("安全检查", "checkmark.shield") }
                    }
                    .listRowBackground(Color.clear)
                }
                routeButton(.sync) { Label(hasSync ? "云同步" : "设置云同步", systemImage: "arrow.trianglehead.clockwise.icloud") }
                Section("收藏") {
                    maskedRows(min(favorites, 5), empty: "此空间还没有收藏。")
                }
                Section {
                    routeButton(.tools) { Label("工具", systemImage: "wrench.and.screwdriver") }
                }
                Section("最近查看") {
                    maskedRows(recent, empty: "查看过的条目将显示在这里。")
                }
            }
            .listStyle(.insetGrouped)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                HStack(spacing: 12) {
                    HStack(spacing: 0) {
                        tab(.home, "首页", "house.fill")
                        tab(.items, "条目", "list.bullet")
                        tab(.codes, "验证码", "timer")
                    }
                    .padding(4)
                    .glassEffect(.regular, in: Capsule())
                    tab(.search, "搜索", "magnifyingglass")
                        .frame(width: 60, height: 60)
                        .glassEffect(.regular, in: Circle())
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 12)
            }
        }
        .background(Color(uiColor: .systemGroupedBackground).ignoresSafeArea())
        .tint(.indigo)

    }

    private func tab(_ route: VaultState.HomeRoute, _ title: String, _ icon: String) -> some View {
        let current = selected == .favorites ? .items : selected ?? .home
        return Button {
            selected = route
            select(route)
        } label: {
            VStack(spacing: 2) {
                Image(systemName: icon).font(.system(size: 20, weight: .medium))
                if route != .search {
                    Text(title).font(.caption2.weight(.medium)).lineLimit(1)
                }
            }
            .foregroundStyle(current == route ? Color.indigo : Color.primary)
            .frame(maxWidth: .infinity, minHeight: 52)
            .background(current == route ? Color.indigo.opacity(0.10) : .clear, in: Capsule())
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityIdentifier("preview-tab-\(route)")
    }

    @ViewBuilder private func maskedRows(_ count: Int, empty: String) -> some View {
        if count == 0 {
            Text(empty).foregroundStyle(.secondary)
        } else {
            ForEach(0..<count, id: \.self) { _ in
                Label {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("登录条目名称")
                        Text("账号信息").font(.subheadline)
                    }
                    .redacted(reason: .placeholder)
                } icon: {
                    RoundedRectangle(cornerRadius: 10).fill(.fill.tertiary)
                        .frame(width: 34, height: 34)
                }
            }
        }
    }
}
