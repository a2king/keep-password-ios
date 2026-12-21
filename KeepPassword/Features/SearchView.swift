import KeepPasswordCore
import SwiftUI

struct SearchView: View {
    let vault: VaultState
    let query: String
    @State private var searchesAllSpaces = false

    @State private var results: [VaultItem] = []
    @State private var completed: Request?
    private struct Request: Equatable {
        let query: String
        let space: String?
        let revision: Int
    }
    private var request: Request {
        Request(query: query, space: searchesAllSpaces ? nil : vault.space, revision: vault.revision)
    }
    private func search() async {
        let target = request
        results = []
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return }
        do { try await Task.sleep(for: .milliseconds(130)) } catch { return }
        let candidates = searchesAllSpaces ? vault.items : vault.currentItems
        let work = Task.detached(priority: .userInitiated) { VaultSearch.results(in: candidates, query: term) }
        let matches = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
        guard !Task.isCancelled, request == target else { return }
        results = matches
        completed = target
    }

    var body: some View {
        List(completed == request ? results : []) { item in
            NavigationLink(value: item.id) { ItemRow(item: item, showsSpace: true) }
        }
        .task(id: request) { await search() }
        .listStyle(.insetGrouped)
        .overlay {
            if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                ContentUnavailableView("搜索条目", systemImage: "magnifyingglass")
            } else if completed != request { ProgressView() } else if results.isEmpty {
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
