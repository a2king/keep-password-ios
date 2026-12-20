import CArgon2
import CryptoKit
import Foundation
import Security

public enum VaultError: LocalizedError {
    case invalidData, wrongKey, alreadyExists, noVault, invalidShortKey, unavailable, tooLarge

    public var errorDescription: String? {
        switch self {
        case .invalidData: "保险库或密钥文件格式无效。"
        case .wrongKey: "密钥不正确，或保险库完整性验证失败。"
        case .alreadyExists: "本机已有保险库。"
        case .noVault: "本机尚未创建保险库。"
        case .invalidShortKey: "请输入至少 4 位的短密钥。"
        case .unavailable: "无法访问本机安全存储。"
        case .tooLarge: "保险库超出支持的大小。"
        }
    }
}

public struct VaultKey: Sendable {
    let bytes: Data

    init(bytes: Data) throws {
        guard bytes.count == 32 else { throw VaultError.invalidData }
        self.bytes = bytes
    }

    public init(file: Data) throws {
        guard file.count <= 4096, let text = String(data: file, encoding: .utf8) else {
            throw VaultError.invalidData
        }
        var value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.first == "\u{FEFF}" { value.removeFirst() }
        if value.hasPrefix("{") {
            let document = try JSONDecoder().decode(KeyDocument.self, from: Data(value.utf8))
            guard document.format == "keep-password-key", document.version == 1 else {
                throw VaultError.invalidData
            }
            value = document.key
        }
        guard value.hasPrefix("KP2-"),
              let bytes = Data(base64Encoded: String(value.dropFirst(4))) else {
            throw VaultError.invalidData
        }
        try self.init(bytes: bytes)
    }

    public static func generate() throws -> Self { try .init(bytes: randomBytes(count: 32)) }

    public var id: String {
        SHA256.hash(data: bytes).prefix(6).map { String(format: "%02X", $0) }.joined()
    }

    public func export() throws -> Data {
        try JSONEncoder().encode(KeyDocument(
            format: "keep-password-key", version: 1, key: "KP2-" + bytes.base64EncodedString()
        ))
    }

    private struct KeyDocument: Codable {
        let format: String
        let version: Int
        let key: String
    }
}

struct VaultKDF: Codable, Sendable {
    var algorithm = "argon2id"
    let salt: Data
    let memoryKb: UInt32
    let iterations: UInt32
    let parallelism: UInt32

    static func create() throws -> Self {
        try Self(salt: randomBytes(count: 16), memoryKb: 65_536, iterations: 3, parallelism: 1)
    }

    func derive(_ password: String) throws -> SymmetricKey {
        guard algorithm == "argon2id", (1...8).contains(parallelism),
              (parallelism * 8...262_144).contains(memoryKb),
              (1...32).contains(iterations), (8...64).contains(salt.count),
              password.utf8.count <= 4096 else { throw VaultError.invalidData }
        var secret = Data(password.utf8)
        var output = Data(count: 32)
        defer {
            secret.resetBytes(in: 0..<secret.count)
            output.resetBytes(in: 0..<output.count)
        }
        let status = output.withUnsafeMutableBytes { hash in
            salt.withUnsafeBytes { saltBuffer in
                secret.withUnsafeBytes { input in
                    argon2id_hash_raw(iterations, memoryKb, parallelism, input.baseAddress, input.count,
                                     saltBuffer.baseAddress, saltBuffer.count, hash.baseAddress, hash.count)
                }
            }
        }
        guard status == 0 else { throw VaultError.unavailable }
        return SymmetricKey(data: output)
    }
}

struct VaultCipher: Codable, Sendable {
    static let limit = 16 * 1024 * 1024
    var algorithm = "aes-256-gcm"
    let nonce: Data
    let tag: Data
    let ciphertext: Data

    static func seal(_ bytes: Data, using key: SymmetricKey, aad: String) throws -> Self {
        guard bytes.count <= limit else { throw VaultError.tooLarge }
        let box = try AES.GCM.seal(bytes, using: key, authenticating: Data(aad.utf8))
        return Self(nonce: Data(box.nonce), tag: box.tag, ciphertext: box.ciphertext)
    }

    func preparedBox() throws -> AES.GCM.SealedBox {
        guard algorithm == "aes-256-gcm", nonce.count == 12, tag.count == 16,
              (1...Self.limit).contains(ciphertext.count) else { throw VaultError.invalidData }
        return try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: nonce), ciphertext: ciphertext, tag: tag)
    }

    func open(using key: SymmetricKey, aad: String) throws -> Data {
        try Self.open(preparedBox(), using: key, aad: aad)
    }

    static func open(_ box: AES.GCM.SealedBox, using key: SymmetricKey, aad: String) throws -> Data {
        do {
            return try AES.GCM.open(box, using: key, authenticating: Data(aad.utf8))
        } catch {
            throw VaultError.wrongKey
        }
    }
}

func randomBytes(count: Int) throws -> Data {
    var data = Data(count: count)
    let status = data.withUnsafeMutableBytes { buffer in
        guard let address = buffer.baseAddress else { return errSecParam }
        return SecRandomCopyBytes(kSecRandomDefault, buffer.count, address)
    }
    guard status == errSecSuccess else { throw VaultError.unavailable }
    return data
}
