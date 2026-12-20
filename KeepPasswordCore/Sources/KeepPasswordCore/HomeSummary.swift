import Foundation

/// A bounded preview of the current space. Keep only while the vault is open.
public struct HomeSummary: Sendable {
    public private(set) var count = 0
    public private(set) var codeCount = 0
    public private(set) var favoriteCount = 0
    public private(set) var favorites: [VaultItem] = []
    public private(set) var recent: [VaultItem] = []
    public private(set) var spaces: [String] = []

    public init(payload: VaultPayload, space: String?, recentIDs: [UUID]) {
        var names = Set(payload.spaces)
        let wanted = Set(recentIDs)
        var visited = [UUID: VaultItem]()
        for item in payload.entries where item.deletedAt == nil {
            names.insert(item.space)
            guard space == nil || item.space == space else { continue }
            count += 1
            if item.favorite {
                favoriteCount += 1
                if favorites.count < 5 { favorites.append(item) }
            }
            for account in item.accounts where account.totpSecret != nil { codeCount += 1 }
            if wanted.contains(item.id) { visited[item.id] = item }
        }
        spaces = names.sorted()
        recent = recentIDs.compactMap { visited[$0] }
    }
}
