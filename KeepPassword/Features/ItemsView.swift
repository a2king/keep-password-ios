import KeepPasswordCore
import SwiftUI

struct ItemsView: View {
    let vault: VaultState
    @State private var kind: VaultKind?
    @Binding var favoritesOnly: Bool
    @State private var passkeysOnly = false
    @State private var tag: String?
    @State private var draft: VaultItem?
    @State private var editMode = EditMode.inactive
    @State private var selection: Set<VaultItem.ID> = []
    @State private var confirmsDelete = false
    @AppStorage("itemSort") private var sort = ItemSort.name

    private enum ItemSort: String, CaseIterable, Identifiable {
        case name = "名称 A–Z", recent = "最近查看", modified = "最近修改"
        var id: Self { self }
    }

    private struct SortRequest: Equatable {
        let revision: Int
        let space: String?
        let kind: VaultKind?
        let tag: String?
        let favorites: Bool
        let passkeys: Bool
        let alphabetical: Bool
    }
    @State private var sections: [(letter: String, items: [VaultItem])] = []
    @State private var sortedRequest: SortRequest?

    private var sortRequest: SortRequest {
        SortRequest(revision: vault.revision, space: vault.space, kind: kind, tag: tag,
                    favorites: favoritesOnly, passkeys: passkeysOnly, alphabetical: sort == .name)
    }

    private func refreshSections() async {
        let request = sortRequest
        guard request.alphabetical, request != sortedRequest else { return }
        let items = filteredItems
        let work = Task.detached(priority: .userInitiated) { Self.group(items) }
        let result = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
        guard !Task.isCancelled, request == sortRequest else { return }
        sections = result
        sortedRequest = request
    }

    private nonisolated static func group(_ items: [VaultItem]) -> [(letter: String, items: [VaultItem])] {
        var names: [(VaultItem, String)] = []
        for item in items {
            if Task.isCancelled { return [] }
            names.append((item, item.alphabeticalName))
        }
        let sorted = names.sorted { lhs, rhs in
            let order = lhs.1.localizedStandardCompare(rhs.1)
            return order == .orderedSame ? lhs.0.id.uuidString < rhs.0.id.uuidString : order == .orderedAscending
        }
        let groups = Dictionary(grouping: sorted) { entry in
            let initial = String(entry.1.prefix(1)).uppercased()
            return initial.utf8.count == 1 && ("A"..."Z").contains(initial) ? initial : "#"
        }
        return (Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ") + ["#"]).compactMap { letter in
            let key = String(letter)
            return groups[key].map { (key, $0.map(\.0)) }
        }
    }

    private var timeSortedItems: [VaultItem] {
        if sort == .recent {
            let recent = vault.recentItems
            let ids = Set(filteredItems.map(\.id))
            let recentIDs = Set(recent.map(\.id))
            return recent.filter { ids.contains($0.id) }
                + filteredItems.filter { !recentIDs.contains($0.id) }
        }
        return filteredItems.sorted { ($0.updatedAt ?? "") > ($1.updatedAt ?? "") }
    }

    private var tags: [String] {
        Set(vault.currentItems.flatMap(\.tags)).sorted()
    }

    private var filteredItems: [VaultItem] {
        vault.currentItems.filter { item in
            (kind == nil || item.type == kind)
                && (!passkeysOnly || item.passkey != nil)
                && (!favoritesOnly || item.favorite)
                && (tag.map { item.tags.contains($0) } ?? true)
        }
    }

    var body: some View {
        List(selection: editMode.isEditing ? $selection : nil) {
            if sort == .name {
                ForEach(sortedRequest == sortRequest ? sections : [], id: \.letter) { section in
                    Section(section.letter) {
                        ForEach(section.items, content: row)
                    }
                    .sectionIndexLabel(section.letter)
                }
            } else {
                ForEach(timeSortedItems, content: row)
            }
        }
        .task(id: sortRequest) { await refreshSections() }
        .listStyle(.plain)
        .overlay {
            if sort == .name && sortedRequest != sortRequest { ProgressView() }
            else if filteredItems.isEmpty {
                ContentUnavailableView {
                    Label("没有符合条件的条目", systemImage: "line.3.horizontal.decrease")
                } actions: {
                    Button("清除筛选") {
                        kind = nil
                        passkeysOnly = false
                        favoritesOnly = false
                        tag = nil
                    }
                }
            }
        }
        .navigationTitle("条目")
        .sheet(item: $draft) { ItemEditorView(original: $0, isNew: true, vault: vault) }
        .confirmationDialog("删除选中的 \(selection.count) 个条目？", isPresented: $confirmsDelete, titleVisibility: .visible) {
            Button("删除选中条目", role: .destructive) { applySelection(vault.remove) }
        }
        .toolbar {
            ToolbarItem(placement: .topBarLeading) { SpacePicker(vault: vault) }
            ToolbarItem(placement: .topBarTrailing) {
                EditButton()
                    .disabled(!vault.vaultReady)
            }
            ToolbarItem(placement: .bottomBar) {
                if !selection.isEmpty {
                    Menu {
                        Menu("移动到空间") {
                            Button("未分类") { applySelection { try vault.moveItems($0, to: "") } }
                            ForEach(vault.spaces.filter { !$0.isEmpty }, id: \.self) { space in
                                Button(space) { applySelection { try vault.moveItems($0, to: space) } }
                            }
                        }
                        Button("删除选中条目", role: .destructive) { confirmsDelete = true }
                    } label: { Label("管理选中条目", systemImage: "ellipsis.circle") }
                    .disabled(vault.busy)
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    ForEach(VaultKind.allCases) { type in
                        Button(type.title, systemImage: type.symbol) {
                            var item = VaultItem(kind: type)
                            item.space = vault.space ?? ""
                            if [.login, .server, .database, .cluster].contains(type) { item.accounts = [VaultAccount()] }
                            draft = item
                        }
                    }
                } label: { Label("新建条目", systemImage: "plus") }
                .disabled(vault.busy)
            }
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Picker("类型", selection: $kind) {
                        Text("全部类型").tag(nil as VaultKind?)
                        ForEach(VaultKind.allCases) { kind in
                            Text(kind.title).tag(Optional(kind))
                        }
                    }
                    Picker("标签", selection: $tag) {
                        Text("全部标签").tag(nil as String?)
                        ForEach(tags, id: \.self) { tag in
                            Text(tag).tag(Optional(tag))
                        }
                    }
                    Toggle("仅通行密钥", isOn: $passkeysOnly)
                    Toggle("仅收藏", isOn: $favoritesOnly)
                    Picker("排序", selection: $sort) {
                        ForEach(ItemSort.allCases) { Text($0.rawValue).tag($0) }
                    }
                } label: {
                    Label("筛选", systemImage: "line.3.horizontal.decrease")
                }
            }
        }
        .onChange(of: vault.space) { tag = nil; selection = [] }
        .onChange(of: filteredItems.map(\.id)) { _, ids in selection.formIntersection(ids) }
        .onChange(of: editMode) { _, mode in if !mode.isEditing { selection = [] } }
        .environment(\.editMode, $editMode)
    }

    private func applySelection(_ action: (Set<VaultItem.ID>) throws -> Void) {
        do { try action(selection); selection = [] }
        catch { vault.message = error.localizedDescription }
    }

    @ViewBuilder private func row(_ item: VaultItem) -> some View {
        if editMode.isEditing {
            ItemRow(item: item).tag(item.id)
        } else {
            NavigationLink(value: item.id) { ItemRow(item: item) }
                .swipeActions(edge: .leading, allowsFullSwipe: false) {
                    Button(item.favorite ? "取消收藏" : "收藏", systemImage: item.favorite ? "star.slash" : "star") {
                        vault.toggleFavorite(item.id)
                    }
                    .tint(.orange)
                    .disabled(vault.busy)
                }
                .swipeActions(allowsFullSwipe: false) {
                    if let username = item.accounts.first?.username, !username.isEmpty {
                        Button("复制账号", systemImage: "person.crop.rectangle") { copySecret(username) }
                            .tint(.indigo)
                    }
                }
        }
    }
}
