import CryptoKit
import LocalAuthentication
import Foundation
import Security

public struct OpenVault: Sendable {
    public let key: VaultKey
    public var payload: VaultPayload

    public init(key: VaultKey, payload: VaultPayload) {
        self.key = key
        self.payload = payload
    }
}

public struct RestorePreview: Sendable {
    public let added: Int
    public let changed: Int
    public let removed: Int
    private let current: VaultPayload

    public init(current: VaultPayload, restored: VaultPayload) {
        self.current = current
        let before = Dictionary(uniqueKeysWithValues: current.entries.filter { $0.deletedAt == nil }.map { ($0.id, $0) })
        let after = Dictionary(uniqueKeysWithValues: restored.entries.filter { $0.deletedAt == nil }.map { ($0.id, $0) })
        added = after.keys.filter { before[$0] == nil }.count
        changed = after.keys.filter { before[$0] != nil && before[$0] != after[$0] }.count
        removed = before.keys.filter { after[$0] == nil }.count
    }

    public func matchesCurrent(_ payload: VaultPayload) -> Bool { current == payload }
}

public struct VaultDisk: Sendable {
    private let directory: URL
    private let file: URL
    private let catalog: VaultCatalog
    public static let minimumShortKeyLength = 4
    public static let numericShortKeyLength = 6

    public static func validNewShortKey(_ value: String) -> Bool {
        value.count >= minimumShortKeyLength && value.utf8.count <= 4096 &&
            !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public static func validNumericShortKey(_ value: String) -> Bool {
        value.utf8.count == numericShortKeyLength &&
            value.utf8.allSatisfy { (48...57).contains($0) }
    }

    private static let shortAAD = "keep-password/short-unlock/v1"

    public init() throws {
        guard let directory = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: AppGroupProbe.identifier
        ) else { throw VaultError.unavailable }
        Self.excludeFromBackup(directory)
        self.init(directory: directory)
    }

    public static func appPrivate(profile: UUID? = nil) throws -> Self {
        let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                  appropriateFor: nil, create: true)
        var directory = support.appending(path: "KeepPassword", directoryHint: .isDirectory)
        if let profile { directory.append(path: profile.uuidString, directoryHint: .isDirectory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try directory.setResourceValues(values)
        return Self(directory: directory)
    }

    init(directory: URL) {
        self.directory = directory
        file = directory.appending(path: "vault.kp", directoryHint: .notDirectory)
        catalog = VaultCatalog(directory: directory)
        Self.excludeFromBackup(directory)
    }

    public func vaultFingerprint() throws -> String { try catalog.fingerprint(of: file) }

    public func keyID() throws -> String { try read().keyId }

    public func loadCatalog() throws -> VaultPayload? {
        guard exists else { return nil }
        return try catalog.load(matching: vaultFingerprint(), keyID: keyID())
    }

    public func storeCatalog(_ payload: VaultPayload, keyID: String) throws {
        try catalog.replace(payload: payload, keyID: keyID, fingerprint: vaultFingerprint())
    }

    private static func excludeFromBackup(_ directory: URL) {
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var url = directory
        try? url.setResourceValues(values)
    }

    public var exists: Bool { FileManager.default.fileExists(atPath: file.path) }

    public func create(shortKey: String, key: VaultKey? = nil, payload: VaultPayload = .init()) throws -> OpenVault {
        guard !exists else { throw VaultError.alreadyExists }
        let session = try OpenVault(key: key ?? .generate(), payload: payload)
        let document = try makeDocument(session, shortKey: shortKey)
        try write(document, exclusive: true)
        try storeCatalog(session.payload, keyID: session.key.id)
        return session
    }

    public func unlock(shortKey: String) throws -> OpenVault {
        let document = try read()
        let key = try document.wrap.open(using: document.kdf.derive(shortKey), aad: Self.shortAAD)
        return try open(document, key: VaultKey(bytes: key))
    }

    public func unlock(key: VaultKey) throws -> OpenVault { try open(read(), key: key) }

    public func prepareKeyUnlock() throws -> @Sendable (VaultKey) throws -> OpenVault {
        let document = try read()
        let expectedID = document.keyId
        let openPayload = try document.backup.prepareOpen()
        return { key in
            guard key.id == expectedID else { throw VaultError.wrongKey }
            return try OpenVault(key: key, payload: openPayload(key))
        }
    }

    public func save(_ session: OpenVault, recentlyDeleted: [VaultItem]? = nil) throws {
        var document = try read()
        guard document.keyId == session.key.id else { throw VaultError.wrongKey }
        document.backup = try VaultArchive.seal(session.payload, key: session.key)
        if let recentlyDeleted {
            document.recentlyDeleted = recentlyDeleted.isEmpty ? nil :
                try VaultArchive.seal(VaultPayload(entries: recentlyDeleted), key: session.key)
        }
        try write(document)
        try storeCatalog(session.payload, keyID: session.key.id)
    }

    public func recentlyDeleted(key: VaultKey, now: Date = .now) throws -> [VaultItem] {
        var document = try read()
        guard document.keyId == key.id else { throw VaultError.wrongKey }
        guard let archive = document.recentlyDeleted else { return [] }
        let items = try archive.open(key: key).entries
        let cutoff = now.addingTimeInterval(-30 * 24 * 60 * 60).ISO8601Format(
            .iso8601(timeZone: .gmt, includingFractionalSeconds: true)
        )
        let retained = items.filter { ($0.deletedAt ?? "") > cutoff }
        if retained.count != items.count {
            document.recentlyDeleted = retained.isEmpty ? nil :
                try VaultArchive.seal(VaultPayload(entries: retained), key: key)
            try write(document)
            try catalog.updateFingerprint(vaultFingerprint(), keyID: key.id)
        }
        return retained
    }

    public func previousBackup() throws -> Data {
        try Self.readBounded(file.deletingLastPathComponent().appending(path: "previous.kpbackup"))
    }

    public func replace(_ session: OpenVault, shortKey: String) throws {
        guard exists else { throw VaultError.noVault }
        var document = try makeDocument(session, shortKey: shortKey)
        let previous = try read()
        if previous.keyId == session.key.id { document.recentlyDeleted = previous.recentlyDeleted }
        try JSONEncoder().encode(previous.backup).write(
            to: file.deletingLastPathComponent().appending(path: "previous.kpbackup"),
            options: Self.protectedWrite
        )
        try write(document)
        try storeCatalog(session.payload, keyID: session.key.id)
    }

    public func changeShortKey(current: String, new: String) throws {
        let session = try unlock(shortKey: current)
        try replace(session, shortKey: new)
    }

    private func open(_ document: LocalVaultDocument, key: VaultKey) throws -> OpenVault {
        guard document.keyId == key.id else { throw VaultError.wrongKey }
        return try OpenVault(key: key, payload: document.backup.open(key: key))
    }

    private func makeDocument(_ session: OpenVault, shortKey: String) throws -> LocalVaultDocument {
        guard Self.validNewShortKey(shortKey) else { throw VaultError.invalidShortKey }
        let kdf = try VaultKDF.create()
        let wrap = try VaultCipher.seal(session.key.bytes, using: kdf.derive(shortKey), aad: Self.shortAAD)
        return try LocalVaultDocument(
            keyId: session.key.id, kdf: kdf, wrap: wrap,
            backup: VaultArchive.seal(session.payload, key: session.key)
        )
    }

    private func read() throws -> LocalVaultDocument {
        guard exists else { throw VaultError.noVault }
        let bytes = try Self.readBounded(file)
        let document = try JSONDecoder().decode(LocalVaultDocument.self, from: bytes)
        guard document.version == 3 else { throw VaultError.invalidData }
        return document
    }

    private func write(_ document: LocalVaultDocument, exclusive: Bool = false) throws {
        let bytes = try JSONEncoder().encode(document)
        guard bytes.count <= 24 * 1024 * 1024 else { throw VaultError.tooLarge }
        if exclusive {
            // Link a complete temporary file into place without overwriting an existing vault.
            let temporary = file.deletingLastPathComponent().appending(path: UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: temporary) }
            try bytes.write(to: temporary, options: Self.protectedWrite)
            try FileManager.default.linkItem(at: temporary, to: file)
        } else {
            try bytes.write(to: file, options: Self.protectedWrite)
        }
    }

    public static func readBounded(_ file: URL, limit: Int = 24 * 1024 * 1024) throws -> Data {
        let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size <= limit else { throw VaultError.tooLarge }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let bytes = try handle.read(upToCount: limit + 1) ?? Data()
        guard bytes.count <= limit else { throw VaultError.tooLarge }
        return bytes
    }

    private static var protectedWrite: Data.WritingOptions {
        #if os(iOS)
        [.atomic, .completeFileProtection]
        #else
        [.atomic]
        #endif
    }
}

private struct LocalVaultDocument: Codable, Sendable {
    var version = 3
    let keyId: String
    let kdf: VaultKDF
    let wrap: VaultCipher
    var backup: VaultArchive
    var recentlyDeleted: VaultArchive?
}

public struct VaultArchive: Codable, Sendable {
    let format: String
    let version: Int
    let account: String
    let cipher: VaultCipher
    let kdf: VaultKDF?
    let passwordWrap: VaultCipher?

    static func seal(_ payload: VaultPayload, key: VaultKey) throws -> Self {
        let cipher = try VaultCipher.seal(
            JSONEncoder().encode(payload), using: SymmetricKey(data: key.bytes),
            aad: "keep-password/payload/v3|"
        )
        return Self(format: "keep-password-backup", version: 3, account: "", cipher: cipher,
                    kdf: nil, passwordWrap: nil)
    }

    public static func export(_ payload: VaultPayload, key: VaultKey) throws -> Data {
        try JSONEncoder().encode(seal(payload, key: key))
    }

    public init(file: Data) throws {
        guard file.count <= 24 * 1024 * 1024 else { throw VaultError.tooLarge }
        self = try JSONDecoder().decode(Self.self, from: file)
        guard ["keep-password-vault", "keep-password-backup"].contains(format),
              [2, 3].contains(version), account.utf16.count <= 256 else { throw VaultError.invalidData }
    }

    private init(format: String, version: Int, account: String, cipher: VaultCipher,
                 kdf: VaultKDF?, passwordWrap: VaultCipher?) {
        self.format = format
        self.version = version
        self.account = account
        self.cipher = cipher
        self.kdf = kdf
        self.passwordWrap = passwordWrap
    }

    fileprivate func prepareOpen() throws -> @Sendable (VaultKey) throws -> VaultPayload {
        let box = try cipher.preparedBox()
        let aad = "keep-password/payload/v\(version)|\(account)"
        return { key in
            let data = try VaultCipher.open(box, using: SymmetricKey(data: key.bytes), aad: aad)
            return try JSONDecoder().decode(VaultPayload.self, from: data)
        }
    }

    public func open(key: VaultKey) throws -> VaultPayload {
        try prepareOpen()(key)
    }

    public var isLegacyPasswordWrapped: Bool { version == 2 && kdf != nil && passwordWrap != nil }

    public func open(masterPassword: String) throws -> OpenVault {
        guard version == 2, let kdf, let passwordWrap,
              passwordWrap.ciphertext.count == 32 else { throw VaultError.invalidData }
        let bytes = try passwordWrap.open(using: kdf.derive(masterPassword),
                                          aad: "keep-password/password-wrap/v2|\(account)")
        let key = try VaultKey(bytes: bytes)
        return try OpenVault(key: key, payload: open(key: key))
    }
}

public enum DeviceUnlockError: LocalizedError {
    case notEnabled
    case passcodeRequired
    case cancelled
    case authenticationFailed
    case keychain(OSStatus)

    public var errorDescription: String? {
        switch self {
        case .notEnabled: "这台设备尚未启用设备解锁。请先用短密钥进入 App，再到「首页 → 设置」打开 Face ID / Touch ID 解锁开关。"
        case .passcodeRequired: "请先在 iPhone 设置中启用设备密码，再回到 Keep Password 启用设备解锁。"
        case .cancelled: "已取消设备认证。"
        case .authenticationFailed: "设备认证未通过，请重试或使用短密钥。"
        case .keychain(let status): "设备解锁无法访问钥匙串（错误 \(status)）。请使用短密钥进入 App。"
        }
    }

    static func fromKeychainStatus(_ status: OSStatus) -> Self {
        switch status {
        case errSecUserCanceled: .cancelled
        case errSecAuthFailed: .authenticationFailed
        default: .keychain(status)
        }
    }
}

public enum VaultKeychain {
    private static let service = "com.keeppassword.app"

    public static func write(_ data: Data, account: String, protected: Bool = false, shared: Bool = false) throws {
        var item = try query(account: account, shared: shared)
        let access = protected ? kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly : kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        var attributes: [String: Any] = [kSecValueData as String: data]
        if protected {
            guard let control = SecAccessControlCreateWithFlags(nil, access, .userPresence, nil) else {
                throw VaultError.unavailable
            }
            attributes[kSecAttrAccessControl as String] = control
        } else {
            attributes[kSecAttrAccessible as String] = access
        }
        item.merge(attributes) { _, value in value }
        let status = SecItemAdd(item as CFDictionary, nil)
        if status == errSecDuplicateItem {
            let selector = try query(account: account, shared: shared)
            // A device credential already has its access control. Replace its data atomically.
            let update = protected ? [kSecValueData as String: data] : attributes
            let updateStatus = SecItemUpdate(selector as CFDictionary, update as CFDictionary)
            if updateStatus != errSecSuccess { try throwKeychainError(updateStatus, forDeviceUnlock: protected) }
        } else if status != errSecSuccess {
            try throwKeychainError(status, forDeviceUnlock: protected)
        }
    }

    public static func read(account: String, shared: Bool = false, prompt: String? = nil) throws -> Data? {
        let context = prompt.map { reason in
            let context = LAContext()
            context.localizedReason = reason
            return context
        }
        return try read(account: account, shared: shared, context: context)
    }

    private static func read(account: String, shared: Bool, context: LAContext?) throws -> Data? {
        var item = try query(account: account, shared: shared)
        item[kSecReturnData as String] = true
        item[kSecMatchLimit as String] = kSecMatchLimitOne
        if let context {
            item[kSecUseAuthenticationContext as String] = context
        }
        var result: CFTypeRef?
        let status = SecItemCopyMatching(item as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        if status != errSecSuccess { try throwKeychainError(status, forDeviceUnlock: context != nil) }
        guard let data = result as? Data else { throw VaultError.unavailable }
        return data
    }

    public static func delete(account: String, shared: Bool = false) throws {
        let item = try query(account: account, shared: shared)
        let status = SecItemDelete(item as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw VaultError.unavailable }
    }

    public static let biometricAccount = "vault-device-unlock"

    public static func isDeviceUnlockEnabled(shared: Bool = true, account: String = biometricAccount) throws -> Bool {
        var item = try query(account: account, shared: shared)
        item[kSecReturnAttributes as String] = true
        item[kSecMatchLimit as String] = kSecMatchLimitOne
        let context = LAContext()
        context.interactionNotAllowed = true
        item[kSecUseAuthenticationContext as String] = context
        var attributes: CFTypeRef?
        let status = SecItemCopyMatching(item as CFDictionary, &attributes)
        switch status {
        case errSecSuccess, errSecInteractionNotAllowed:
            return true
        case errSecItemNotFound:
            return false
        default:
            throw DeviceUnlockError.fromKeychainStatus(status)
        }
    }

    public static func deviceKey(shared: Bool = true) throws -> VaultKey {
        guard let bytes = try read(account: biometricAccount, shared: shared, prompt: "解锁 Keep Password 保险库") else {
            throw DeviceUnlockError.notEnabled
        }
        return try VaultKey(bytes: bytes)
    }

    public static func biometricDeviceKey(shared: Bool, account: String = biometricAccount) async throws -> VaultKey {
        // Avoid prompting for a vault whose device key was never enrolled.
        guard try isDeviceUnlockEnabled(shared: shared, account: account) else {
            throw DeviceUnlockError.notEnabled
        }
        let context = LAContext()
        defer { context.invalidate() }
        context.localizedFallbackTitle = ""
        context.localizedCancelTitle = "使用短密钥"
        do {
            guard try await context.evaluatePolicy(.deviceOwnerAuthenticationWithBiometrics,
                                                   localizedReason: "解锁密码箱") else {
                throw DeviceUnlockError.authenticationFailed
            }
        } catch let error as LAError {
            switch error.code {
            case .userCancel, .userFallback, .appCancel, .systemCancel:
                throw DeviceUnlockError.cancelled
            default:
                throw DeviceUnlockError.authenticationFailed
            }
        }
        // Use this one successful evaluation for the protected read. Never present a second sheet.
        try Task.checkCancellation()
        context.interactionNotAllowed = true
        guard let bytes = try read(account: account, shared: shared, context: context) else {
            throw DeviceUnlockError.notEnabled
        }
        return try VaultKey(bytes: bytes)
    }

    public static func enableDeviceKey(_ key: VaultKey, shared: Bool = true, account: String = biometricAccount) throws {
        #if os(iOS)
        let context = LAContext()
        var error: NSError?
        if !context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) {
            if error?.code == LAError.passcodeNotSet.rawValue {
                throw DeviceUnlockError.passcodeRequired
            }
            throw DeviceUnlockError.authenticationFailed
        }
        #endif
        try write(key.bytes, account: account, protected: true, shared: shared)
    }

    private static func throwKeychainError(_ status: OSStatus, forDeviceUnlock: Bool) throws -> Never {
        if forDeviceUnlock { throw DeviceUnlockError.fromKeychainStatus(status) }
        throw VaultError.unavailable
    }

    private static func query(account: String, shared: Bool) throws -> [String: Any] {
        var item: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        if shared {
            guard let group = Bundle.main.object(forInfoDictionaryKey: "VaultKeychainGroup") as? String,
                  !group.isEmpty else { throw VaultError.unavailable }
            item[kSecAttrAccessGroup as String] = group
        }
        return item
    }
}
