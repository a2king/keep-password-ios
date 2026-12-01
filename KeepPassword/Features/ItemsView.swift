import KeepPasswordCore
import SwiftUI

struct ItemsView: View {
    let vault: VaultState
    @State private var kind: VaultKind?
    @State private var favoritesOnly = false
    @State private var tag: String?
    @State private var draft: VaultItem?

    private var tags: [String] {
        Set(vault.currentItems.flatMap(\.tags)).sorted()
    }

    private var filteredItems: [VaultItem] {
        vault.currentItems.filter { item in
            (kind == nil || item.type == kind)
                && (!favoritesOnly || item.favorite)
                && (tag.map { item.tags.contains($0) } ?? true)
        }
    }

    var body: some View {
        List(filteredItems) { item in
            NavigationLink(value: item.id) { ItemRow(item: item) }
        }
        .listStyle(.insetGrouped)
        .overlay {
            if filteredItems.isEmpty {
                ContentUnavailableView {
                    Label("没有符合条件的条目", systemImage: "line.3.horizontal.decrease")
                } actions: {
                    Button("清除筛选") {
                        kind = nil
                        favoritesOnly = false
                        tag = nil
                    }
                }
            }
        }
        .navigationTitle("条目")
        .sheet(item: $draft) { ItemEditorView(original: $0, isNew: true, vault: vault) }
        .toolbar {
            ToolbarItem(placement: .topBarLeading) { SpacePicker(vault: vault) }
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
                    Toggle("仅收藏", isOn: $favoritesOnly)
                } label: {
                    Label("筛选", systemImage: "line.3.horizontal.decrease")
                }
            }
        }
        .onChange(of: vault.space) { tag = nil }
    }
}
