import Foundation

public enum VaultKind: String, CaseIterable, Identifiable, Sendable {
    case login, server, database, sshKey, api, cluster

    public var id: Self { self }
    public var title: String {
        switch self {
        case .login: "登录"
        case .server: "服务器"
        case .database: "数据库"
        case .sshKey: "SSH 密钥"
        case .api: "API 凭据"
        case .cluster: "集群服务"
        }
    }

    public var symbol: String {
        switch self {
        case .login: "person.crop.rectangle"
        case .server: "server.rack"
        case .database: "cylinder"
        case .sshKey: "key"
        case .api: "lock"
        case .cluster: "point.3.connected.trianglepath.dotted"
        }
    }
}

public struct VaultAccount: Codable, Equatable, Identifiable, Sendable {
    public var id = UUID()
    public var username = ""
    public var password = ""
    public var history: [PasswordRevision]?
    public var note: String?
    public var totpSecret: String?
    public var auth: String?
    public var sshKeyId: UUID?

    public init() {}
}

public struct VaultCustomField: Codable, Equatable, Sendable {
    public var name = ""
    public var value = ""
    public var sensitive = false

    public init() {}
}

public struct VaultNode: Codable, Equatable, Sendable {
    public var name = ""
    public var role = ""
    public var host = ""
    public var port = ""
    public var service = ""

    public init() {}
}

public struct VaultItem: Codable, Equatable, Identifiable, Sendable {
    public var id = UUID()
    public var kind: String?
    public var name = ""
    public var url = ""
    public var note = ""
    public var accounts: [VaultAccount] = []
    public var space = ""
    public var tags: [String] = []
    public var favorite = false
    public var fields: [String: String] = [:]
    public var customFields: [VaultCustomField] = []
    public var sshKeyId: UUID?
    public var nodes: [VaultNode] = []
    public var attachments: [VaultAttachment]?
    public var passkey: StoredPasskey?
    public var updatedAt: String?
    public var deletedAt: String?

    public var type: VaultKind { VaultKind(rawValue: kind ?? "") ?? .login }
    public var address: String { type == .login ? url : fields["host"] ?? nodes.first?.host ?? "" }
    public var summary: String { accounts.first?.username.nonempty ?? address }

    public init(kind: VaultKind = .login) { self.kind = kind.rawValue }

    enum CodingKeys: String, CodingKey {
        case id, kind, name, url, note, accounts, space, tags, favorite
        case fields, customFields, sshKeyId, nodes, updatedAt, deletedAt, attachments, passkey
    }

    private enum LegacyKeys: String, CodingKey { case username, password, totpSecret }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        kind = try values.decodeIfPresent(String.self, forKey: .kind)
        name = try values.decodeIfPresent(String.self, forKey: .name) ?? ""
        url = try values.decodeIfPresent(String.self, forKey: .url) ?? ""
        note = try values.decodeIfPresent(String.self, forKey: .note) ?? ""
        space = try values.decodeIfPresent(String.self, forKey: .space) ?? ""
        tags = try values.decodeIfPresent([String].self, forKey: .tags) ?? []
        favorite = try values.decodeIfPresent(Bool.self, forKey: .favorite) ?? false
        fields = try values.decodeIfPresent([String: String].self, forKey: .fields) ?? [:]
        customFields = try values.decodeIfPresent([VaultCustomField].self, forKey: .customFields) ?? []
        sshKeyId = try values.decodeIfPresent(UUID.self, forKey: .sshKeyId)
        nodes = try values.decodeIfPresent([VaultNode].self, forKey: .nodes) ?? []
        attachments = try values.decodeIfPresent([VaultAttachment].self, forKey: .attachments)
        passkey = try values.decodeIfPresent(StoredPasskey.self, forKey: .passkey)
        if let attachments {
            guard Set(attachments.map(\.id)).count == attachments.count,
                  attachments.allSatisfy({ $0.bytes.count <= VaultAttachment.limit && $0.isValid }) else {
                throw VaultError.invalidData
            }
        }
        updatedAt = try values.decodeIfPresent(String.self, forKey: .updatedAt)
        deletedAt = try values.decodeIfPresent(String.self, forKey: .deletedAt)
        if let accounts = try values.decodeIfPresent([VaultAccount].self, forKey: .accounts) {
            self.accounts = accounts
        } else if deletedAt == nil {
            let legacy = try decoder.container(keyedBy: LegacyKeys.self)
            var account = VaultAccount()
            account.id = id
            account.username = try legacy.decodeIfPresent(String.self, forKey: .username) ?? ""
            account.password = try legacy.decodeIfPresent(String.self, forKey: .password) ?? ""
            account.totpSecret = try legacy.decodeIfPresent(String.self, forKey: .totpSecret)
            if type == .api {
                if fields["clientId"] == nil { fields["clientId"] = account.username.nonempty }
            } else if account.username.nonempty != nil || account.password.nonempty != nil || account.totpSecret?.nonempty != nil {
                accounts = [account]
            }
        }
    }

    public func matches(_ query: String) -> Bool {
        let values = [name, type.title, space, url, note, address] + tags
            + accounts.map(\.username) + nodes.map(\.host) + nodes.map(\.name) + nodes.map(\.service)
        return values.contains { $0.localizedStandardContains(query) }
    }

    public var alphabeticalName: String {
        if name.utf8.allSatisfy({ $0 < 128 }) { return name.lowercased().trimmingCharacters(in: .whitespacesAndNewlines) }
        return name.applyingTransform(.toLatin, reverse: false)?
            .folding(options: [.diacriticInsensitive, .caseInsensitive, .widthInsensitive], locale: nil)
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? name
    }

    public func matchesSearch(_ query: String) -> Bool {
        if matches(query) { return true }
        let latin = alphabeticalName
        let words = latin.split { !$0.isLetter && !$0.isNumber }
        let condensed = words.joined()
        let initials = String(words.compactMap(\.first))
        let term = query.split(whereSeparator: \.isWhitespace).joined()
        return !term.isEmpty && (condensed.localizedStandardContains(term) || initials.localizedStandardContains(term))
    }

    public mutating func remove(at timestamp: String) {
        let identifier = id
        let originalKind = kind
        self = VaultItem()
        id = identifier
        kind = originalKind
        updatedAt = timestamp
        deletedAt = timestamp
    }
}

public struct VaultPayload: Codable, Equatable, Sendable {
    public var spaces: [String]
    public var tags: [String]
    public var entries: [VaultItem]

    public init(spaces: [String] = [], tags: [String] = [], entries: [VaultItem] = []) {
        self.spaces = spaces
        self.tags = tags
        self.entries = entries
    }

    enum CodingKeys: String, CodingKey { case spaces, tags, entries }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        spaces = try values.decodeIfPresent([String].self, forKey: .spaces) ?? []
        tags = try values.decodeIfPresent([String].self, forKey: .tags) ?? []
        entries = try values.decode([VaultItem].self, forKey: .entries)
        var ids = Set<UUID>(minimumCapacity: entries.count)
        for item in entries {
            guard ids.insert(item.id).inserted else { throw VaultError.invalidData }
            if item.accounts.count > 1 {
                var accounts = Set<UUID>(minimumCapacity: item.accounts.count)
                for account in item.accounts where !accounts.insert(account.id).inserted {
                    throw VaultError.invalidData
                }
            }
        }
    }

    public static func timestamp() -> String {
        Date.now.ISO8601Format(.iso8601(timeZone: .gmt, includingFractionalSeconds: true))
    }
}

extension String {
    var nonempty: String? { isEmpty ? nil : self }
}

public extension VaultItem {
    func validationMessage() -> String? {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return "请填写条目名称。" }
        let baseFields = [name, url, note] + fields.values
        let credentials = accounts.flatMap { [$0.username, $0.password, $0.note ?? "", $0.totpSecret ?? ""] }
        let customValues = customFields.map(\.value)
        guard (baseFields + credentials + customValues).allSatisfy({ $0.utf16.count <= 65_536 }) else {
            return "字段内容过长。"
        }
        guard accounts.count <= 100, customFields.count <= 100, nodes.count <= 200 else {
            return "账号、自定义字段或节点数量超出上限。"
        }
        let names = customFields.map { $0.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        guard names.allSatisfy({ (1...40).contains($0.utf16.count) }), Set(names).count == names.count else {
            return "自定义字段名称须唯一，且长度为 1 到 40 个字符。"
        }
        func portIsValid(_ value: String) -> Bool {
            let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return value.isEmpty || UInt16(value).map { $0 > 0 } == true
        }
        if !portIsValid(fields["port"] ?? "") || nodes.contains(where: { !portIsValid($0.port) }) {
            return "端口必须是 1 到 65535 之间的数字。"
        }
        switch type {
        case .login: break
        case .server:
            if fields["host"]?.nonempty == nil { return "请填写主机或 IP。" }
        case .database:
            if fields["driver"] == "sqlite" {
                if fields["database"]?.nonempty == nil { return "请填写数据库文件路径。" }
            } else if fields["host"]?.nonempty == nil { return "请填写主机或 Endpoint。" }
        case .sshKey:
            if fields["privateKey"]?.nonempty == nil { return "请填写 SSH 私钥。" }
        case .api:
            if ["apiKey", "secret", "token"].allSatisfy({ fields[$0]?.nonempty == nil }) {
                return "请至少填写 API Key、Secret 或 Token 中的一项。"
            }
        case .cluster:
            if nodes.isEmpty || nodes.contains(where: { $0.host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
                return "请添加至少一个节点，并填写每个节点的主机。"
            }
        }
        return nil
    }
}
