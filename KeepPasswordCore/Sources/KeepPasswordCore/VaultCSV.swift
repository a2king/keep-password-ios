import Foundation

public enum CSVField: String, CaseIterable, Identifiable, Sendable {
    case name, type, url, username, password, note, space, tags, totp, host, port
    case favorite, protocolName, driver, database, product, clientId, apiKey, secret, token
    case environment, privateKey, publicKey, passphrase, accountNote, authentication
    case nodes, customFields, sshKeyId, accountSSHKeyId
    public var id: Self { self }

    static let fieldKeys: [Self: String] = [
        .host: "host", .port: "port", .protocolName: "protocol", .driver: "driver",
        .database: "database", .product: "product", .clientId: "clientId", .apiKey: "apiKey",
        .secret: "secret", .token: "token", .environment: "environment", .privateKey: "privateKey",
        .publicKey: "publicKey", .passphrase: "passphrase"
    ]

    static let aliases: [String: Self] = [
        "名称": .name, "条目名称": .name, "title": .name, "类型": .type, "网址": .url, "login_uri": .url,
        "用户名": .username, "账号": .username, "login_username": .username, "密码": .password,
        "login_password": .password, "备注": .note, "notes": .note, "空间分类": .space, "vault": .space,
        "账号标签": .tags, "标签": .tags, "验证码密钥": .totp, "login_totp": .totp, "otpauth": .totp,
        "主机": .host, "端口": .port, "收藏": .favorite, "协议": .protocolName, "数据库类型": .driver,
        "数据库名": .database, "服务类型": .product, "client id": .clientId, "api key": .apiKey,
        "环境": .environment, "私钥": .privateKey, "公钥": .publicKey, "密码短语": .passphrase,
        "账号说明": .accountNote, "认证方式": .authentication, "节点": .nodes, "自定义字段": .customFields
    ]

}

public struct VaultCSV: Sendable {
    public let header: [String]
    public let rows: [[String]]

    public init(file: Data) throws {
        guard file.count <= 8 * 1024 * 1024,
              var text = String(data: file, encoding: .utf8) else { throw VaultError.invalidData }
        if text.first == "\u{FEFF}" { text.removeFirst() }
        let first = text.prefix(while: { !$0.isNewline })
        let separator: Character = first.contains("\t") && !first.contains(",") ? "\t" : ","
        var parsed: [[String]] = []
        var row: [String] = []
        var field = ""
        var quoted = false
        var endedQuote = false
        var index = text.startIndex
        while index < text.endIndex {
            let value = text[index]
            index = text.index(after: index)
            if quoted {
                if value == "\"" {
                    if index < text.endIndex && text[index] == "\"" {
                        field.append("\"")
                        index = text.index(after: index)
                    } else {
                        quoted = false
                        endedQuote = true
                    }
                } else { field.append(value) }
            } else if value == separator || value.isNewline {
                row.append(field)
                field = ""
                endedQuote = false
                if value.isNewline {
                    parsed.append(row)
                    row = []
                }
            } else if value == "\"" && field.isEmpty && !endedQuote {
                quoted = true
            } else {
                guard !endedQuote && value != "\"" else { throw VaultError.invalidData }
                field.append(value)
            }
        }
        guard !quoted else { throw VaultError.invalidData }
        if !field.isEmpty || !row.isEmpty || endedQuote { parsed.append(row + [field]) }
        let nonempty = parsed.filter { $0.contains { !$0.isEmpty } }
        guard let header = nonempty.first, header.count <= 128, nonempty.count <= 10001 else {
            throw VaultError.invalidData
        }
        self.header = header
        rows = Array(nonempty.dropFirst())
    }

    public var suggestedMapping: [CSVField: Int] {
        var mapping: [CSVField: Int] = [:]
        for (index, name) in header.enumerated() {
            let normalized = name.lowercased().trimmingCharacters(in: .whitespaces)
            let inferred = CSVField.allCases.first { $0.rawValue.lowercased() == normalized } ?? CSVField.aliases[normalized]
            if let inferred, mapping[inferred] == nil { mapping[inferred] = index }
        }
        return mapping
    }

    public func items(mapping: [CSVField: Int], kind: VaultKind) -> [VaultItem?] {
        rows.map { row in
            func value(_ key: CSVField) -> String {
                guard let index = mapping[key], row.indices.contains(index) else { return "" }
                return row[index]
            }
            let name = value(.name).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { return nil }
            let rawType = value(.type)
            let type = VaultKind(rawValue: rawType) ?? VaultKind.allCases.first { $0.title == rawType } ?? kind
            var item = VaultItem(kind: type)
            item.name = name
            item.url = value(.url)
            item.note = value(.note)
            item.space = value(.space)
            item.tags = value(.tags).split(whereSeparator: { ";；".contains($0) }).map(String.init)
            for (column, field) in CSVField.fieldKeys { item.fields[field] = value(column).nonempty }
            item.favorite = ["1", "true", "yes", "是"].contains(value(.favorite).lowercased())
            item.sshKeyId = UUID(uuidString: value(.sshKeyId))
            let nodes = value(.nodes)
            item.nodes = (try? JSONDecoder().decode([VaultNode].self, from: Data(nodes.utf8))) ??
                nodes.split(separator: ",").map { raw in
                    var node = VaultNode()
                    let text = raw.trimmingCharacters(in: .whitespaces)
                    let parts = text.split(separator: ":", omittingEmptySubsequences: false)
                    if parts.count == 2, UInt16(parts[1]) != nil {
                        node.host = String(parts[0]); node.port = String(parts[1])
                    } else { node.host = text }
                    return node
                }
            item.customFields = (try? JSONDecoder().decode([VaultCustomField].self, from: Data(value(.customFields).utf8))) ?? []
            var account = VaultAccount()
            account.username = value(.username)
            account.password = value(.password)
            account.totpSecret = value(.totp).nonempty
            account.note = value(.accountNote).nonempty
            account.sshKeyId = UUID(uuidString: value(.accountSSHKeyId))
            account.auth = account.sshKeyId != nil ? "sshKey" : nil
            if let otp = account.totpSecret, (try? OTP(otp)) == nil { return nil }
            if !account.username.isEmpty || !account.password.isEmpty || account.totpSecret != nil || account.note != nil || account.sshKeyId != nil {
                item.accounts = [account]
            }
            item.updatedAt = VaultPayload.timestamp()
            return item
        }
    }

    private static func encoded(_ value: some Encodable) -> String {
        guard let bytes = try? JSONEncoder().encode(value) else { return "" }
        return String(decoding: bytes, as: UTF8.self)
    }

    public static func export(_ items: [VaultItem]) -> Data {
        var rows = [CSVField.allCases.map(\.rawValue)]
        for item in items where item.deletedAt == nil && item.passkey == nil {
            let accounts = item.accounts.isEmpty ? [VaultAccount()] : item.accounts
            for account in accounts {
                let values: [CSVField: String] = [
                    .name: item.name, .type: item.type.rawValue, .url: item.url, .username: account.username,
                    .password: account.password, .note: item.note, .space: item.space, .tags: item.tags.joined(separator: ";"),
                    .totp: account.totpSecret ?? "", .favorite: item.favorite ? "true" : "false",
                    .accountNote: account.note ?? "", .authentication: account.auth ?? "",
                    .nodes: encoded(item.nodes), .customFields: encoded(item.customFields),
                    .sshKeyId: item.sshKeyId?.uuidString ?? "", .accountSSHKeyId: account.sshKeyId?.uuidString ?? ""
                ]
                rows.append(CSVField.allCases.map { column in
                    if let key = CSVField.fieldKeys[column] { return item.fields[key] ?? "" }
                    return values[column] ?? ""
                })
            }
        }
        let csv = rows.map { row in
            row.map { "\"" + $0.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }.joined(separator: ",")
        }.joined(separator: "\r\n") + "\r\n"
        return Data(csv.utf8)
    }
}
