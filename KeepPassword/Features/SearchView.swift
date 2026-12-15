import KeepPasswordCore
import SwiftUI

struct SearchView: View {
    let vault: VaultState
    let query: String
    @State private var searchesAllSpaces = false

    private var results: [VaultItem] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return [] }
        let candidates = searchesAllSpaces ? vault.items : vault.currentItems
        return candidates.filter { $0.matchesSearch(term) }
    }

    var body: some View {
        List(results) { item in
            NavigationLink(value: item.id) { ItemRow(item: item, showsSpace: true) }
        }
        .listStyle(.insetGrouped)
        .overlay {
            if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                ContentUnavailableView("搜索条目", systemImage: "magnifyingglass")
            } else if results.isEmpty {
                ContentUnavailableView.search
            }
        }
        .navigationTitle("搜索")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Picker("搜索范围", selection: $searchesAllSpaces) {
                        Text("当前空间（\(vault.space ?? "全部")）").tag(false)
                        Text("全部空间").tag(true)
                    }
                } label: {
                    Label("搜索范围", systemImage: "square.stack")
                }
            }
        }
    }
}
