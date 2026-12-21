import Foundation

public struct PasswordRevision: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let replacedAt: String
    public let password: String
}

public extension VaultItem {
    mutating func recordChanges(from previous: VaultItem) {
        guard previous.id == id else { return }
        for i in accounts.indices {
            guard let old = previous.accounts.first(where: { $0.id == accounts[i].id }),
                  !old.password.isEmpty, !old.password.utf8.elementsEqual(accounts[i].password.utf8) else { continue }
            let revision = PasswordRevision(id: UUID(), replacedAt: updatedAt ?? VaultPayload.timestamp(),
                                            password: old.password)
            accounts[i].history = [revision] + (old.history ?? []).prefix(9)
        }
    }
}

public struct VaultAttachment: Codable, Equatable, Identifiable, Sendable {
    public static let limit = 1024 * 1024
    public let id: UUID
    public let name: String
    public let bytes: Data
    var isValid: Bool {
        !name.isEmpty && name != "." && name != ".." && name.utf8.count <= 255 &&
        name.rangeOfCharacter(from: .controlCharacters.union(CharacterSet(charactersIn: "/\\:"))) == nil
    }
    public init(name: String, bytes: Data) throws {
        id = UUID()
        self.name = name
        self.bytes = bytes
        guard bytes.count <= Self.limit else { throw VaultError.tooLarge }
        guard isValid else { throw VaultError.invalidData }
    }
}
