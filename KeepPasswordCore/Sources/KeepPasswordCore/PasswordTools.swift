import CryptoKit
import Foundation

public struct AuditFinding: Identifiable, Sendable {
    public var id: String { itemID.uuidString + accountID.uuidString + category.rawValue }
    public enum Category: String, Sendable, CaseIterable { case empty = "空密码", weak = "弱密码", repeated = "重复密码" }
    public let accountID: UUID
    public let itemID: UUID
    public let title: String
    public let category: Category
}

public enum PasswordTools {
    private static let uppercase = Array("ABCDEFGHJKLMNPQRSTUVWXYZ")
    private static let lowercase = Array("abcdefghijkmnopqrstuvwxyz")
    private static let numbers = Array("0123456789")
    private static let symbols = Array("!@#$%^&*()-_=+[]{}:,.?")
    private static let vocabulary = """
        acorn amber anchor apple apron arch arrow atlas autumn badge bamboo barley basil beach beacon bean
        beech birch bloom boat breeze brick brook brush buckle cabin cactus canoe cedar chalk cherry chime
        cloud clover coast cocoa comet coral crane creek crown crystal daisy dawn delta dew dock dove drift
        dune eagle echo elm ember fern ferry field finch flame flax flower forest frost fruit garden garnet
        ginger globe gold grain grape grass grove guava harbor hazel herb hill honey iris ivy jade jasmine
        juniper kite kiwi lagoon lake larch leaf lemon light lilac lime linen lotus maple marble marsh melon
        mint mist moon moss moth nectar north oak oat ocean olive onion orchid otter owl palm peach pearl
        pebble pine plum pond poppy quartz rain reed reef ridge river robin rose ruby rye sage salt sand
        seed shell shore sky slate snow soil sparrow spice spring star stem stone storm sugar sun swan teal
        thyme tide timber trail trout tulip valley vine violet walnut wave wheat willow wind wing wren yew
        """.split(whereSeparator: \.isWhitespace)

    public static func password(length: Int, includesNumbers: Bool = true, includesSymbols: Bool = true) -> String {
        let classes = [uppercase, lowercase] + (includesNumbers ? [numbers] : []) + (includesSymbols ? [symbols] : [])
        let alphabet = classes.flatMap { $0 }
        let length = min(128, max(8, length))
        let required = classes.compactMap { $0.randomElement() }
        return String((required + (required.count..<length).compactMap { _ in alphabet.randomElement() }).shuffled())
    }

    public static func pin(length: Int) -> String {
        String((0..<min(32, max(4, length))).compactMap { _ in numbers.randomElement() })
    }

    public static func words(count: Int) -> String {
        (0..<min(16, max(4, count))).compactMap { _ in vocabulary.randomElement() }.joined(separator: "-")
    }

    public static func audit(_ items: [VaultItem]) -> [AuditFinding] {
        let entries = items.filter { $0.deletedAt == nil && [.login, .database, .server, .cluster].contains($0.type) }
        let occurrences = Dictionary(grouping: entries.flatMap(\.accounts).filter { $0.auth != "sshKey" }.map(\.password).filter { !$0.isEmpty }, by: { $0 })
        return entries.flatMap { entry in
            var findings = [AuditFinding]()
            for account in entry.accounts where account.auth != "sshKey" {
                var categories = [AuditFinding.Category]()
                let password = account.password
                if password.isEmpty, account.totpSecret != nil, account.username.isEmpty { continue }
                if password.isEmpty { categories.append(.empty) }
                else if password.count < 10 || Set(password).count < 5 ||
                            ["password123", "1234567890", "qwerty1234"].contains(password.lowercased()) {
                    categories.append(.weak)
                }
                if (occurrences[password]?.count ?? 0) > 1 { categories.append(.repeated) }
                for category in categories {
                    let label = account.username.isEmpty ? entry.name : entry.name + " · " + account.username
                    findings.append(AuditFinding(accountID: account.id, itemID: entry.id, title: label, category: category))
                }
            }
            return findings
        }
    }

    public static func breachCount(_ password: String, session: URLSession = .shared) async throws -> Int {
        guard !password.isEmpty else { return 0 }
        let hash = Insecure.SHA1.hash(data: Data(password.utf8)).map { String(format: "%02X", $0) }.joined()
        let prefix = String(hash.prefix(5))
        let suffix = hash.dropFirst(5)
        var request = URLRequest(url: URL(string: "https://api.pwnedpasswords.com/range/\(prefix)")!)
        request.setValue("true", forHTTPHeaderField: "Add-Padding")
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let text = String(data: data, encoding: .utf8) else { throw VaultError.unavailable }
        for line in text.split(whereSeparator: \.isNewline) {
            let fields = line.split(separator: ":", maxSplits: 1)
            if fields.count == 2 && fields[0] == suffix { return Int(fields[1]) ?? 0 }
        }
        return 0
    }
}
