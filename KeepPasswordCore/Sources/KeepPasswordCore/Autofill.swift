import Foundation

public struct FillCandidate: Identifiable, Sendable {
    public var id: String { "\(itemID.uuidString)/\(accountID.uuidString)" }
    public let itemID: UUID
    public let accountID: UUID
    public let title: String
    public let username: String
    public let password: String
    public let hosts: [String]
    public var oneTimeCode: OTP? = nil

    public static func candidates(in vault: VaultPayload) -> [Self] {
        vault.entries.filter { $0.deletedAt == nil && $0.type == .login }.flatMap { item in
            return item.accounts.filter { !$0.password.isEmpty && $0.auth != "sshKey" }.map { account in
                let prefix = "autofillDomain.\(account.id.uuidString)."
                let hosts = ([item.url] + item.fields.filter { $0.key.hasPrefix(prefix) }.map(\.value))
                    .compactMap(host)
                return Self(itemID: item.id, accountID: account.id, title: item.name, username: account.username,
                     password: account.password, hosts: Array(Set(hosts)).sorted())
            }
        }
    }

    public static func codeCandidates(in vault: VaultPayload) -> [Self] {
        vault.entries.filter { $0.deletedAt == nil }.flatMap { item in
            item.accounts.compactMap { account in
                guard let secret = account.totpSecret, let otp = try? OTP(secret) else { return nil }
                let prefix = "autofillDomain.\(account.id.uuidString)."
                let hosts = ([item.url] + item.fields.filter { $0.key.hasPrefix(prefix) }.map(\.value)).compactMap(host)
                return Self(itemID: item.id, accountID: account.id, title: item.name, username: account.username,
                            password: "", hosts: Array(Set(hosts)).sorted(), oneTimeCode: otp)
            }
        }
    }

    public func matches(service: String) -> Bool {
        guard let requested = Self.host(service) else { return false }
        if oneTimeCode != nil { return hosts.contains(requested) }
        guard let domain = Self.domain(requested) else { return false }
        return hosts.contains { Self.domain($0) == domain }
    }

    public static func host(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(where: \Character.isWhitespace),
              let components = URLComponents(string: trimmed.contains("://") ? trimmed : "https://" + trimmed),
              let host = components.url?.host?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")),
              !host.isEmpty else { return nil }
        return host
    }

    public static func domain(_ host: String) -> String? {
        let pieces = host.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...253).contains(host.utf8.count), pieces.count >= 2,
              pieces.allSatisfy({ piece in
                  (1...63).contains(piece.utf8.count) && piece.first != "-" && piece.last != "-" &&
                  piece.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
              }) else { return nil }
        if pieces.count == 4, pieces.allSatisfy({ UInt8($0) != nil }) { return host }
        let suffix = pieces.suffix(2).joined(separator: ".")
        let count = multiPartSuffixes.contains(suffix) ? 3 : 2
        return pieces.count >= count ? pieces.suffix(count).joined(separator: ".") : nil
    }

    private static let multiPartSuffixes: Set<String> = [
        "co.uk", "org.uk", "ac.uk", "gov.uk", "com.au", "net.au", "org.au", "edu.au",
        "co.jp", "or.jp", "ne.jp", "ac.jp", "com.cn", "net.cn", "org.cn", "gov.cn",
        "com.hk", "com.tw", "com.sg", "co.kr", "co.nz", "com.br", "com.mx", "com.ar",
        "co.za", "com.tr", "co.in", "com.co",
        "github.io", "pages.dev", "appspot.com", "vercel.app", "netlify.app"
    ]

}

public struct FillAssociation: Codable, Sendable {
    public let itemID: UUID
    public let accountID: UUID
    public let host: String
}

public enum FillAssociationQueue {
    static func directory() throws -> URL {
        guard let group = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: AppGroupProbe.identifier
        ) else { throw VaultError.unavailable }
        return group.appending(path: "FillAssociations", directoryHint: .isDirectory)
    }

    public static func add(candidate: FillCandidate, service: String) throws {
        guard let host = FillCandidate.host(service), FillCandidate.domain(host) != nil else {
            throw VaultError.invalidData
        }
        let folder = try directory()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let association = FillAssociation(itemID: candidate.itemID, accountID: candidate.accountID, host: host)
        let entry = folder.appending(path: UUID().uuidString)
        try JSONEncoder().encode(association).write(to: entry, options: .atomic)
    }

    public static func pending() throws -> [(URL, FillAssociation)] {
        let folder = try directory()
        guard FileManager.default.fileExists(atPath: folder.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).compactMap { url in
            guard let data = try? VaultDisk.readBounded(url, limit: 1024),
                  let association = try? JSONDecoder().decode(FillAssociation.self, from: data),
                  FillCandidate.domain(association.host) != nil else { return nil }
            return (url, association)
        }
    }

    public static func confirm(_ entries: [URL]) {
        for url in entries { try? FileManager.default.removeItem(at: url) }
    }
}
