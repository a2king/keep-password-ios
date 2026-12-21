import Foundation

public enum VaultSearch {
    public static func results(in items: [VaultItem], query: String) -> [VaultItem] {
        let terms = query.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        guard !terms.isEmpty else { return [] }
        var exact = [VaultItem](), partial = [VaultItem](), fuzzy = [VaultItem]()
        for item in items where item.deletedAt == nil {
            if Task.isCancelled { return [] }
            let name = item.name.lowercased()
            if terms.count == 1 && (terms[0] == name || terms[0] == FillCandidate.host(item.url)) {
                exact.append(item)
                continue
            }
            let text = ([name, item.url, item.space, item.type.title, item.address, item.note] + item.tags
                        + item.accounts.map(\.username) + item.nodes.flatMap { [$0.host, $0.name, $0.service] })
                .joined(separator: "\n").lowercased()
            var approximate = false
            var latin: String?
            let matches = terms.allSatisfy { term in
                if text.contains(term) { return true }
                if !name.utf8.allSatisfy({ $0 < 128 }) {
                    if latin == nil {
                        let words = item.alphabeticalName.lowercased().split { !$0.isLetter && !$0.isNumber }
                        latin = words.joined() + "\n" + String(words.compactMap(\.first))
                    }
                    if latin?.contains(term) == true { return true }
                }
                guard (4...64).contains(term.utf8.count), term.utf8.allSatisfy({ $0 < 128 }),
                      name.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).contains(where: {
                          abs($0.utf8.count - term.utf8.count) <= 1 && near(Array($0.utf8), Array(term.utf8))
                      }) else { return false }
                approximate = true
                return true
            }
            if matches {
                if approximate { fuzzy.append(item) } else { partial.append(item) }
            }
        }
        return exact + partial + fuzzy
    }

    private static func near(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        let i = zip(a,b).prefix(while: { $0 == $1 }).count
        if i == min(a.count, b.count) { return true }
        if a.count != b.count {
            return a.dropFirst(i + (a.count > b.count ? 1 : 0))
                .elementsEqual(b.dropFirst(i + (b.count > a.count ? 1 : 0)))
        }
        if a.dropFirst(i + 1).elementsEqual(b.dropFirst(i + 1)) { return true }
        return i + 1 < a.count && a[i] == b[i + 1] && a[i + 1] == b[i]
            && a.dropFirst(i + 2).elementsEqual(b.dropFirst(i + 2))
    }
}
