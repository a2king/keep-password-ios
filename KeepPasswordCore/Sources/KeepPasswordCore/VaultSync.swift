import CryptoKit
import Foundation

public struct SyncFailure: LocalizedError {
    public let status: Int
    public let code: String?
    public let message: String

    public var errorDescription: String? { message }
    var canRetry: Bool { status == 409 && code != "key_version_changed" && code != "vault_key_mismatch" }
}

public struct SyncBinding: Codable, Sendable {
    public let deviceToken: String
    public let deviceId: Int
    public let vaultVersion: Int64
    public let vaultKeyId: String?
    public let hasVault: Bool
    public let keyVersion: Int64
}

public struct SyncStatus: Codable, Sendable {
    public let vaultVersion: Int64
    public let vaultSizeBytes: Int
    public let vaultKeyId: String?
    public let vaultSha256: String?
    public let keyVersion: Int64
}

public struct VaultConflict: Identifiable, Sendable {
    public var id: UUID { local.id }
    public let local: VaultItem
    public let remote: VaultItem
    public let preferRemote: Bool
}

public enum VaultMerge {
    public static func conflicts(local: VaultPayload, remote: VaultPayload) -> [VaultConflict] {
        let byID = Dictionary(uniqueKeysWithValues: remote.entries.map { ($0.id, $0) })
        return local.entries.compactMap { item in
            guard let other = byID[item.id], other != item else { return nil }
            return VaultConflict(local: item, remote: other, preferRemote: newer(other, than: item))
        }
    }

    public static func combine(local: VaultPayload, remote: VaultPayload,
                               choices: [UUID: Bool] = [:], recordResolution: Bool = false) -> VaultPayload {
        var byID = Dictionary(uniqueKeysWithValues: remote.entries.map { ($0.id, $0) })
        var entries = local.entries.map { item in
            guard let cloud = byID.removeValue(forKey: item.id) else { return item }
            let useCloud = choices[item.id] ?? newer(cloud, than: item)
            var winner = useCloud ? cloud : item
            // Older peers can omit fields they do not understand. Empty arrays explicitly clear them.
            if choices[item.id] == nil, winner.deletedAt == nil {
                let other = useCloud ? item : cloud
                if other.deletedAt == nil {
                    if winner.attachments == nil { winner.attachments = other.attachments }
                    if winner.passkey == nil { winner.passkey = other.passkey }
                    for i in winner.accounts.indices where winner.accounts[i].history == nil {
                        let id = winner.accounts[i].id
                        winner.accounts[i].history = other.accounts.first { $0.id == id }?.history
                    }
                }
            }
            if recordResolution, item != cloud, !useCloud {
                let latest = max(Self.date(item.updatedAt ?? item.deletedAt), Self.date(cloud.updatedAt ?? cloud.deletedAt))
                winner.updatedAt = max(Date.now, latest.addingTimeInterval(1))
                    .ISO8601Format(.iso8601(timeZone: .gmt, includingFractionalSeconds: true))
            }
            return winner
        }
        entries.append(contentsOf: remote.entries.filter { byID[$0.id] != nil })
        return VaultPayload(spaces: unique(local.spaces + remote.spaces),
                            tags: unique(local.tags + remote.tags), entries: entries)
    }

    private static func unique(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return values.filter { seen.insert($0.lowercased()).inserted }
    }

    private static func date(_ value: String?) -> Date {
        guard let value else { return .distantPast }
        return (try? Date(value, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
            ?? (try? Date(value, strategy: .iso8601)) ?? .distantPast
    }

    private static func newer(_ candidate: VaultItem, than item: VaultItem) -> Bool {
        let left = date(candidate.updatedAt ?? candidate.deletedAt)
        let right = date(item.updatedAt ?? item.deletedAt)
        if left != right { return left > right }
        if (candidate.deletedAt == nil) != (item.deletedAt == nil) { return candidate.deletedAt != nil }
        // Equal timestamps converge regardless of which peer runs the merge.
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let a = (try? encoder.encode(candidate)) ?? Data()
        let b = (try? encoder.encode(item)) ?? Data()
        return b.lexicographicallyPrecedes(a)
    }
}

public struct VaultSync: Sendable {
    private let baseURL: URL
    private let session: URLSession
    public static let productionURL = URL(string: "https://api.keep-password.work")!

    public init(baseURL: URL = productionURL, session: URLSession = .shared) {
        self.baseURL = baseURL
        self.session = session
    }

    public func requestCode(email: String) async throws {
        let _: Empty = try await call("POST", "device/request-code", body: ["email": email])
    }

    public func bind(email: String, password: String, code: String, name: String) async throws -> SyncBinding {
        try await call("POST", "device/bind", body: [
            "email": email, "password": password, "code": code,
            "deviceName": name, "platform": "ios", "clientVersion": "1.0.1"
        ])
    }

    public func status(token: String) async throws -> SyncStatus {
        try await call("GET", "status", token: token)
    }

    public func unbind(token: String) async throws {
        let _: Empty = try await call("POST", "device/unbind-self", token: token)
    }

    public func fetch(token: String, status: SyncStatus, key: VaultKey) async throws -> VaultPayload? {
        if let expected = status.vaultKeyId, expected.caseInsensitiveCompare(key.id) != .orderedSame {
            throw VaultError.wrongKey
        }
        if status.vaultVersion == 0 && status.vaultSizeBytes == 0 {
            guard status.keyVersion == 0 || status.vaultKeyId != nil else {
                throw SyncFailure(status: 409, code: "key_version_changed",
                                  message: "云端保险库为空且密钥代已变化，请先检查云端状态。")
            }
            return nil
        }
        guard status.vaultVersion > 0, status.vaultSizeBytes > 0 else { throw VaultError.invalidData }
        let response: Download = try await call("GET", "vault", token: token)
        guard response.vaultVersion == status.vaultVersion else {
            throw SyncFailure(status: 409, code: nil, message: "云端版本已变化，请重试。")
        }
        guard let data = response.dataBase64,
              let digest = response.vaultSha256 ?? status.vaultSha256,
              SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == digest.lowercased()
        else { throw VaultError.invalidData }
        return try VaultArchive(file: data).open(key: key)
    }

    public func synchronize(_ local: OpenVault, token: String) async throws -> OpenVault {
        for attempt in 0...1 {
            do {
                let cloud = try await status(token: token)
                let remote = try await fetch(token: token, status: cloud, key: local.key)
                var merged = local
                if let remote {
                    merged.payload = VaultMerge.combine(local: local.payload, remote: remote)
                    if equivalent(merged.payload, remote) { return merged }
                }
                let bytes = try VaultArchive.export(merged.payload, key: merged.key)
                if cloud.vaultVersion == 0 {
                    let _: Upload = try await call("PUT", "commit", token: token, body: Commit(
                        purpose: cloud.keyVersion == 0 ? "establish" : "vault", expectedKeyVersion: cloud.keyVersion,
                        expectedVaultVersion: cloud.vaultVersion, keyId: local.key.id, dataBase64: bytes
                    ))
                } else {
                    let _: Upload = try await call("PUT", "vault", token: token, body: Update(
                        baseVersion: cloud.vaultVersion, keyVersion: cloud.keyVersion,
                        keyId: local.key.id, dataBase64: bytes
                    ))
                }
                return merged
            } catch let error as SyncFailure where error.canRetry && attempt == 0 {
                continue
            }
        }
        throw VaultError.invalidData
    }

    private func equivalent(_ lhs: VaultPayload, _ rhs: VaultPayload) -> Bool {
        Dictionary(uniqueKeysWithValues: lhs.entries.map { ($0.id, $0) }) ==
            Dictionary(uniqueKeysWithValues: rhs.entries.map { ($0.id, $0) }) &&
            Set(lhs.tags.map { $0.lowercased() }) == Set(rhs.tags.map { $0.lowercased() }) &&
            Set(lhs.spaces.map { $0.lowercased() }) == Set(rhs.spaces.map { $0.lowercased() })
    }

    func call<Response: Decodable>(_ method: String, _ path: String, token: String? = nil,
                                    body: (any Encodable)? = nil) async throws -> Response {
        guard baseURL.scheme?.lowercased() == "https",
              baseURL.user == nil, baseURL.password == nil, baseURL.host != nil else {
            throw VaultError.invalidData
        }
        var request = URLRequest(url: baseURL.appending(path: "api/sync/" + path))
        request.httpMethod = method
        request.timeoutInterval = 45
        request.cachePolicy = .reloadIgnoringLocalCacheData
        if let token { request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
        if let body {
            request.httpBody = try JSONEncoder().encode(body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await session.data(for: request, delegate: NoRedirects())
        guard let response = response as? HTTPURLResponse else { throw VaultError.invalidData }
        guard (200..<300).contains(response.statusCode) else {
            let details = try? JSONDecoder().decode(ErrorBody.self, from: data)
            throw SyncFailure(status: response.statusCode, code: details?.keyChanged == true ? "key_version_changed" : details?.code,
                              message: details?.error ?? "同步请求失败（\(response.statusCode)）。")
        }
        guard data.count <= 34 * 1024 * 1024 else { throw VaultError.tooLarge }
        if data.isEmpty, let empty = Empty() as? Response { return empty }
        return try JSONDecoder().decode(Response.self, from: data)
    }

    struct Empty: Codable {}
    private struct ErrorBody: Codable { let error: String?; let code: String?; let keyChanged: Bool? }
    private struct Download: Codable { let vaultVersion: Int64; let vaultSha256: String?; let dataBase64: Data? }
    private struct Upload: Codable { let ok: Bool; let vaultVersion: Int64 }
    private struct Update: Codable { let baseVersion: Int64; let keyVersion: Int64; let keyId: String; let dataBase64: Data }
    private struct Commit: Codable {
        let purpose: String
        let expectedKeyVersion: Int64
        let expectedVaultVersion: Int64
        let keyId: String
        let dataBase64: Data
    }
}
