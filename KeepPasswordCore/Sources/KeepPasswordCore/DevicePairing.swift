import CryptoKit
import Foundation

public struct PairingInfo: Codable, Identifiable, Sendable {
    public var id: String { pairingId }
    public let pairingId: String
    public let status: String
    public let commitment: String?
    public let requesterDeviceName: String?
    public let requesterPlatform: String?
    public let approverDeviceName: String?
    public let requesterPublicKey: String?
    public let approverPublicKey: String?
    public let envelope: String?
    public let expiresAt: String?
    public var ended: Bool { ["rejected", "cancelled", "expired", "completed"].contains(status) }
}

public extension VaultSync {
    func pairings(token: String) async throws -> [PairingInfo] {
        let list: PairingList = try await call("GET", "pairing/pending", token: token)
        return list.requests ?? []
    }

    func pairing(id: String, token: String) async throws -> PairingInfo {
        try await call("GET", pairingPath(id), token: token)
    }

    func pairingAction(_ action: String, id: String, token: String, value: String? = nil) async throws -> PairingInfo {
        guard ["offer", "reveal", "approve", "reject"].contains(action) else { throw VaultError.invalidData }
        var data: [String: String] = [:]
        if let value { data[action == "approve" ? "envelope" : "publicKey"] = value }
        return try await call("POST", pairingPath(id) + "/" + action, token: token, body: data)
    }

    func createPairing(token: String, commitment: String) async throws -> PairingInfo {
        try await call("POST", "pairing", token: token, body: ["commitment": commitment])
    }

    func completePairing(id: String, token: String) async throws {
        let _: Empty = try await call("POST", pairingPath(id) + "/complete", token: token, body: [String: String]())
    }

    private func pairingPath(_ id: String) throws -> String {
        guard id.utf8.count <= 128, !id.isEmpty,
              id.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95 })
        else { throw VaultError.invalidData }
        return "pairing/" + id
    }
}

private struct PairingList: Codable { let requests: [PairingInfo]? }

public struct PairingKeys: Sendable {
    private let secretKey: Curve25519.KeyAgreement.PrivateKey
    private let qrSecret: Data

    public init() throws {
        secretKey = Curve25519.KeyAgreement.PrivateKey()
        qrSecret = try randomBytes(count: 32)
    }

    var publicKey: Data { secretKey.publicKey.rawRepresentation }
    public var publicKeyText: String { publicKey.base64EncodedString() }
    public var commitment: String { Self.commitment(publicKey) }

    public func code(requester: Data, approver: Data) -> String {
        let bytes = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: requester + approver),
            salt: Data("keep-password/pair-code/v1".utf8), info: Data(), outputByteCount: 4
        )
        let digits = bytes.withUnsafeBytes { buffer in buffer.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) } } % 1_000_000
        let string = String(format: "%06d", digits)
        return string.prefix(3) + " " + string.suffix(3)
    }

    public static func commitment(_ key: Data) -> String {
        SHA256.hash(data: Data("keep-password/pair-commit/v1".utf8) + key)
            .map { String(format: "%02x", $0) }.joined()
    }

    public static func parsePublicKey(_ value: String?) throws -> Data {
        guard let value, let key = Data(base64Encoded: value), key.count == 32 else {
            throw VaultError.invalidData
        }
        return key
    }

    public func makeQR(pairingID: String) throws -> String {
        "kppair1:" + Self.urlEncode(try JSONEncoder().encode(QRBody(
            i: pairingID, k: Self.urlEncode(publicKey), s: Self.urlEncode(qrSecret)
        )))
    }

    public static func parseQR(_ text: String) throws -> (id: String, publicKey: Data, secret: Data) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.hasPrefix("kppair1:"), text.utf8.count <= 4096,
              let data = urlDecode(String(text.dropFirst(8))) else { throw VaultError.invalidData }
        let body = try JSONDecoder().decode(QRBody.self, from: data)
        guard !body.i.isEmpty, let key = urlDecode(body.k), key.count == 32,
              let secret = urlDecode(body.s), (16...64).contains(secret.count) else { throw VaultError.invalidData }
        return (body.i, key, secret)
    }

    public func seal(key: VaultKey, requester: Data, pairingID: String, scanSecret: Data? = nil) throws -> String {
        let mode = scanSecret == nil ? "code" : "qr"
        let context = Self.context(pairingID, requester: requester, approver: publicKey)
        let encryptionKey = try deriveKey(peer: requester, secret: scanSecret, context: context)
        let cipher = try VaultCipher.seal(key.bytes, using: encryptionKey, aad: context + "|" + mode)
        let data = try JSONEncoder().encode(Envelope(v: 1, mode: mode, nonce: cipher.nonce,
                                                    tag: cipher.tag, data: cipher.ciphertext))
        return String(decoding: data, as: UTF8.self)
    }

    public func open(envelope text: String, approver: Data, pairingID: String,
                     confirmedCode: Bool) throws -> VaultKey? {
        guard text.utf8.count <= 4096 else { throw VaultError.invalidData }
        let envelope = try JSONDecoder().decode(Envelope.self, from: Data(text.utf8))
        guard envelope.v == 1, ["code", "qr"].contains(envelope.mode), envelope.data.count == 32 else {
            throw VaultError.invalidData
        }
        if envelope.mode == "code" && !confirmedCode { return nil }
        let context = Self.context(pairingID, requester: publicKey, approver: approver)
        let key = try deriveKey(peer: approver, secret: envelope.mode == "qr" ? qrSecret : nil, context: context)
        let cipher = VaultCipher(nonce: envelope.nonce, tag: envelope.tag, ciphertext: envelope.data)
        return try VaultKey(bytes: cipher.open(using: key, aad: context + "|" + envelope.mode))
    }

    private func deriveKey(peer: Data, secret: Data?, context: String) throws -> SymmetricKey {
        let agreement = try secretKey.sharedSecretFromKeyAgreement(with: .init(rawRepresentation: peer))
        return agreement.hkdfDerivedSymmetricKey(using: SHA256.self, salt: secret ?? Data(),
                                                  sharedInfo: Data(context.utf8), outputByteCount: 32)
    }

    private static func context(_ id: String, requester: Data, approver: Data) -> String {
        "keep-password/pair-envelope/v1|\(id)|\(requester.base64EncodedString())|\(approver.base64EncodedString())"
    }

    private static func urlEncode(_ bytes: Data) -> String {
        bytes.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    private static func urlDecode(_ text: String) -> Data? {
        let base = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        return Data(base64Encoded: base + String(repeating: "=", count: (4 - base.count % 4) % 4))
    }

    private struct QRBody: Codable { let i: String; let k: String; let s: String }
    private struct Envelope: Codable { let v: Int; let mode: String; let nonce: Data; let tag: Data; let data: Data }
}
