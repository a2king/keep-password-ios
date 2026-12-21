import CryptoKit
import Foundation

public struct StoredPasskey: Codable, Equatable, Sendable {
    public let rp: String
    public let username: String
    public let handle: Data
    public let credentialID: Data
    private let secret: Data

    public init(rp: String, username: String, handle: Data) throws {
        guard !rp.isEmpty, FillCandidate.host(rp) == rp, (1...64).contains(handle.count) else {
            throw VaultError.invalidData
        }
        self.rp = rp
        self.username = username
        self.handle = handle
        credentialID = try randomBytes(count: 32)
        secret = P256.Signing.PrivateKey().rawRepresentation
    }

    public func accepts(rp: String, allowed: [Data]) -> Bool {
        self.rp.utf8.elementsEqual(rp.utf8) && (allowed.isEmpty || allowed.contains(credentialID))
    }

    // UP, UV and backup eligibility. The authenticator does not maintain a signature counter.
    private func authData(registration: Bool) -> Data {
        Data(SHA256.hash(data: Data(rp.utf8))) + Data([registration ? 0x4D : 0x0D, 0, 0, 0, 0])
    }

    public func assertion(rp: String, allowed: [Data], hash: Data) throws -> (auth: Data, signature: Data) {
        guard hash.count == 32, accepts(rp: rp, allowed: allowed) else { throw VaultError.invalidData }
        let auth = authData(registration: false)
        let key = try P256.Signing.PrivateKey(rawRepresentation: secret)
        return (auth, try key.signature(for: auth + hash).derRepresentation)
    }

    public func attestation() throws -> Data {
        let point = try P256.Signing.PrivateKey(rawRepresentation: secret).publicKey.rawRepresentation
        guard point.count == 64, credentialID.count == 32 else { throw VaultError.invalidData }
        var auth = authData(registration: true)
        auth += Data(repeating: 0, count: 16) // anonymous AAGUID
        auth += Data([0, 32]) + credentialID
        // CBOR COSE_Key: EC2, ES256, P-256, x, y.
        auth += Data([0xa5, 1, 2, 3, 0x26, 0x20, 1, 0x21, 0x58, 32])
        auth += point.prefix(32)
        auth += Data([0x22, 0x58, 32])
        auth += point.suffix(32)
        var object = Data([0xa3, 0x63]) + Data("fmt".utf8) + Data([0x64]) + Data("none".utf8)
        object += Data([0x67]) + Data("attStmt".utf8) + Data([0xa0])
        object += Data([0x68]) + Data("authData".utf8) + Data([0x58, UInt8(auth.count)])
        return object + auth
    }

    public func item() -> VaultItem {
        var item = VaultItem()
        item.name = rp + " · " + username
        item.url = "https://" + rp
        item.passkey = self
        item.updatedAt = VaultPayload.timestamp()
        return item
    }
}

// Separate, authenticated envelopes avoid competing writes to the main vault.
public enum PasskeyInbox {
    private static func folder(_ key: VaultKey) throws -> URL {
        guard let root = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: AppGroupProbe.identifier)
        else { throw VaultError.unavailable }
        return root.appending(path: "PendingPasskeys", directoryHint: .isDirectory).appending(path: key.id)
    }

    public static func enqueue(_ item: VaultItem, key: VaultKey) throws {
        let directory = try folder(key)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = try VaultArchive.export(VaultPayload(entries: [item]), key: key)
        try data.write(to: directory.appending(path: item.id.uuidString), options: [.atomic, .completeFileProtection])
    }

    public static func pending(key: VaultKey) throws -> [(URL, VaultItem)] {
        let dir = try folder(key)
        guard FileManager.default.fileExists(atPath: dir.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil,
                                                            options: .skipsHiddenFiles).compactMap { url in
            guard let id = UUID(uuidString: url.lastPathComponent) else { return nil }
            let payload = try VaultArchive(file: VaultDisk.readBounded(url)).open(key: key)
            guard let item = payload.entries.first, item.id == id, item.passkey != nil else { throw VaultError.invalidData }
            return (url, item)
        }
    }
}
