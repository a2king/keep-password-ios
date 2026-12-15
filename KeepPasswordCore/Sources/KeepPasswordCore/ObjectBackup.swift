import CryptoKit
import Foundation

public struct ObjectBackupConfiguration: Codable, Equatable, Sendable {
    public enum Provider: String, CaseIterable, Identifiable, Codable, Sendable {
        case s3 = "AWS S3", oss = "阿里云 OSS", cos = "腾讯云 COS", custom = "自定义 S3"
        public var id: Self { self }
    }

    public var provider: Provider = .s3
    public var endpoint = ""
    public var bucket = ""
    public var region = ""
    public var accessKey = ""
    public var secretKey = ""
    public var sessionToken = ""
    public var prefix = "keep-password"
    public var virtualHost = false
    public var automatic = false
    public var backupPassword = ""

    public init() {}

    public func validate() throws {
        guard let url = URLComponents(string: endpoint), url.scheme == "https",
              url.host != nil, url.user == nil, url.password == nil,
              url.query == nil, url.fragment == nil, url.path.isEmpty || url.path == "/",
              !bucket.isEmpty, bucket.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 46 }),
              !accessKey.isEmpty, !secretKey.isEmpty, !region.isEmpty,
              ![accessKey, region, sessionToken].contains(where: { $0.contains(where: \.isWhitespace) }),
              prefix.utf8.count <= 512, !prefix.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }),
              backupPassword.isEmpty || backupPassword.count >= 12 else { throw VaultError.invalidData }
    }

    var objectPrefix: String {
        prefix.split(separator: "/").joined(separator: "/") + (prefix.split(separator: "/").isEmpty ? "" : "/")
    }

    var desktopBackupPrefix: String { objectPrefix + "keeppassword/backups/v1/" }
}

public struct ObjectBackupVersion: Identifiable, Hashable, Sendable {
    public var id: String { key }
    public let key: String
    public let date: String
}

public struct ObjectBackup: Sendable {
    private let config: ObjectBackupConfiguration
    private let session: URLSession

    public init(configuration: ObjectBackupConfiguration,
                session: URLSession = .shared) throws {
        try configuration.validate()
        config = configuration
        self.session = session
    }

    public func testConnection() async throws {
        _ = try await perform(method: "GET", parameters: ["prefix": config.objectPrefix, "max-keys": "1"])
    }

    public func versions() async throws -> [ObjectBackupVersion] {
        var versions: [ObjectBackupVersion] = []
        var continuation: String?
        let modern = config.provider != .cos
        for _ in 0..<50 {
            var parameters = ["prefix": config.objectPrefix, "max-keys": "1000"]
            if modern { parameters["list-type"] = "2" }
            if let continuation { parameters[modern ? "continuation-token" : "marker"] = continuation }
            let bytes = try await perform(method: "GET", parameters: parameters)
            let parser = XMLParser(data: bytes)
            let page = ObjectPage()
            parser.delegate = page
            parser.shouldResolveExternalEntities = false
            guard parser.parse(), page.validRoot else { throw VaultError.invalidData }
            versions.append(contentsOf: page.objects.filter { supportedKey($0.key) })
            if !page.truncated { return versions.sorted { $0.date > $1.date } }
            let next = modern ? page.continuation : (page.continuation ?? page.objects.last?.key)
            guard let next, next != continuation else { throw VaultError.invalidData }
            continuation = next
        }
        throw VaultError.tooLarge
    }

    public func upload(_ vault: OpenVault) async throws {
        let name = ObjectBackupArchive.desktopName(hasPassword: !config.backupPassword.isEmpty)
        let archive = try await Task.detached {
            try ObjectBackupArchive.exportDesktop(vault, password: config.backupPassword, name: name)
        }.value
        _ = try await perform(method: "PUT", object: config.desktopBackupPrefix + name, body: archive)
    }

    public func download(_ version: ObjectBackupVersion) async throws -> Data {
        guard supportedKey(version.key),
              !version.key.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else {
            throw VaultError.invalidData
        }
        return try await perform(method: "GET", object: version.key, limit: 32 * 1024 * 1024)
    }

    private func supportedKey(_ key: String) -> Bool {
        (key.hasPrefix(config.objectPrefix) && key.hasSuffix(".kpbackup")) ||
            (key.hasPrefix(config.desktopBackupPrefix) && key.hasSuffix(".kpb"))
    }

    /// Reads a user-selected key object in the configured bucket.
    public func downloadKey(object: String) async throws -> VaultKey {
        guard object.utf8.count <= 1024, !object.hasPrefix("/"),
              object.lowercased().hasSuffix(".kpkey"),
              !object.split(separator: "/", omittingEmptySubsequences: false).contains(where: {
                  $0.isEmpty || $0 == "." || $0 == ".."
              }) else { throw VaultError.invalidData }
        let bytes = try await perform(method: "GET", object: object, limit: 4096)
        return try VaultKey(file: bytes)
    }

    func signedRequest(method: String, object: String?, parameters: [String: String], body: Data?,
                       date: Date = .now) throws -> URLRequest {
        guard var endpoint = URLComponents(string: config.endpoint), let baseHost = endpoint.host else {
            throw VaultError.invalidData
        }
        let virtual = config.virtualHost || config.provider == .oss || config.provider == .cos
        if virtual { endpoint.host = config.bucket + "." + baseHost }
        let keyPath = "/" + (object ?? "")
        let bucketPath = "/" + config.bucket + keyPath
        endpoint.percentEncodedPath = Self.encode(virtual ? keyPath : bucketPath, slashes: true)
        let query = parameters.keys.sorted().map { Self.encode($0) + "=" + Self.encode(parameters[$0] ?? "") }.joined(separator: "&")
        endpoint.percentEncodedQuery = query.isEmpty ? nil : query
        guard let url = endpoint.url, let hostname = endpoint.host else { throw VaultError.invalidData }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.httpBody = body
        request.timeoutInterval = 60
        request.cachePolicy = .reloadIgnoringLocalCacheData

        let host = hostname + (endpoint.port.map { ":\($0)" } ?? "")
        if config.provider == .cos {
            let seconds = Int(date.timeIntervalSince1970)
            let range = "\(seconds - 60);\(seconds + 600)"
            var headers = ["host": host]
            if let body {
                headers["content-md5"] = Data(Insecure.MD5.hash(data: body)).base64EncodedString()
                headers["content-type"] = "application/octet-stream"
            }
            if !config.sessionToken.isEmpty { headers["x-cos-security-token"] = config.sessionToken }
            let names = headers.keys.sorted()
            let canonicalHeaders = names.map { Self.encode($0) + "=" + Self.encode(headers[$0] ?? "") }.joined(separator: "&")
            let http = [method.lowercased(), keyPath, query, canonicalHeaders, ""].joined(separator: "\n")
            let hash = Self.hex(Insecure.SHA1.hash(data: Data(http.utf8)))
            let secret = Self.hex(HMAC<Insecure.SHA1>.authenticationCode(for: Data(range.utf8), using: SymmetricKey(data: Data(config.secretKey.utf8))))
            let sign = Self.hex(HMAC<Insecure.SHA1>.authenticationCode(
                for: Data("sha1\n\(range)\n\(hash)\n".utf8), using: SymmetricKey(data: Data(secret.utf8))
            ))
            request.setValue(
                "q-sign-algorithm=sha1&q-ak=\(config.accessKey)&q-sign-time=\(range)&q-key-time=\(range)&q-header-list=\(names.joined(separator: ";"))&q-url-param-list=\(parameters.keys.sorted().joined(separator: ";"))&q-signature=\(sign)",
                forHTTPHeaderField: "Authorization"
            )
            for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
            return request
        }

        let oss = config.provider == .oss
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        let timestamp = formatter.string(from: date)
        let day = String(timestamp.prefix(8))
        let prefix = oss ? "x-oss" : "x-amz"
        let digest = oss ? "UNSIGNED-PAYLOAD" : Self.hex(SHA256.hash(data: body ?? Data()))
        var headers = ["\(prefix)-date": timestamp, "\(prefix)-content-sha256": digest]
        if !config.sessionToken.isEmpty { headers["\(prefix)-security-token"] = config.sessionToken }
        if !oss { headers["host"] = host }
        if let body {
            headers["content-type"] = "application/octet-stream"
            if oss { headers["content-md5"] = Data(Insecure.MD5.hash(data: body)).base64EncodedString() }
        }
        let names = headers.keys.sorted()
        let canonicalHeaders = names.map { "\($0):\(headers[$0] ?? "")\n" }.joined()
        let signedHeaders = oss ? "" : names.joined(separator: ";")
        let path = oss ? Self.encode(bucketPath, slashes: true) : endpoint.percentEncodedPath
        let canonical = [method, path, query, canonicalHeaders, signedHeaders, digest].joined(separator: "\n")
        let algorithm = oss ? "OSS4-HMAC-SHA256" : "AWS4-HMAC-SHA256"
        let scope = [day, config.region, oss ? "oss" : "s3", oss ? "aliyun_v4_request" : "aws4_request"]
        let toSign = [algorithm, timestamp, scope.joined(separator: "/"), Self.hex(SHA256.hash(data: Data(canonical.utf8)))].joined(separator: "\n")
        let signingKey = scope.reduce(Data(((oss ? "aliyun_v4" : "AWS4") + config.secretKey).utf8)) { key, part in
            Data(HMAC<SHA256>.authenticationCode(for: Data(part.utf8), using: SymmetricKey(data: key)))
        }
        let signature = Self.hex(HMAC<SHA256>.authenticationCode(for: Data(toSign.utf8), using: SymmetricKey(data: signingKey)))
        let credential = "\(algorithm) Credential=\(config.accessKey)/\(scope.joined(separator: "/"))"
        request.setValue(credential + (oss ? "" : ",SignedHeaders=\(signedHeaders)") + ",Signature=\(signature)",
                         forHTTPHeaderField: "Authorization")
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        return request
    }

    private func perform(method: String, object: String? = nil, parameters: [String: String] = [:],
                         body: Data? = nil, limit: Int = 24 * 1024 * 1024) async throws -> Data {
        let request = try signedRequest(method: method, object: object, parameters: parameters, body: body)
        let (data, response) = try await session.data(for: request, delegate: NoRedirects())
        guard let response = response as? HTTPURLResponse else { throw VaultError.invalidData }
        guard (200..<300).contains(response.statusCode) else {
            throw SyncFailure(status: response.statusCode, code: nil, message: "对象存储请求失败（\(response.statusCode)）。")
        }
        guard data.count <= limit else { throw VaultError.tooLarge }
        return data
    }

    private static func encode(_ value: String, slashes: Bool = false) -> String {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.~" + (slashes ? "/" : ""))
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
    }

    private static func hex(_ bytes: some Sequence<UInt8>) -> String {
        bytes.map { String(format: "%02x", $0) }.joined()
    }
}

final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

private final class ObjectPage: NSObject, XMLParserDelegate {
    var objects: [ObjectBackupVersion] = []
    var continuation: String?
    var truncated = false
    var validRoot = false
    private var key = ""
    private var date = ""
    private var text = ""

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String: String] = [:]) {
        text = ""
        if name == "ListBucketResult" { validRoot = true }
        if name == "Contents" { key = ""; date = "" }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        switch name {
        case "Key": key = text
        case "LastModified": date = text
        case "IsTruncated": truncated = text.trimmingCharacters(in: .whitespacesAndNewlines) == "true"
        case "NextContinuationToken", "NextMarker": continuation = text
        case "Contents": if !key.isEmpty { objects.append(ObjectBackupVersion(key: key, date: date)) }
        default: break
        }
    }
}

public enum ObjectBackupArchive {
    static func desktopName(hasPassword: Bool) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd'T'HHmmssSSS'Z'"
        let id = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        return "\(formatter.string(from: .now))-\(id)-\(hasPassword ? "key" : "data").kpb"
    }

    static func exportDesktop(_ vault: OpenVault, password: String, name: String) throws -> Data {
        let archive = try VaultArchive.export(vault.payload, key: vault.key)
        var envelope: DesktopKeyEnvelope?
        if !password.isEmpty {
            guard (12...1024).contains(password.utf16.count),
                  !password.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw VaultError.invalidData }
            let kdf = try VaultKDF.create()
            let cipher = try VaultCipher.seal(vault.key.bytes, using: kdf.derive(password),
                                            aad: Self.desktopKeyAAD(vault.key.id))
            envelope = DesktopKeyEnvelope(keyId: vault.key.id, salt: kdf.salt, nonce: cipher.nonce,
                                          ciphertext: cipher.ciphertext, tag: cipher.tag)
        }
        let integrity = Data(HMAC<SHA256>.authenticationCode(
            for: desktopAuthenticatedBytes(name: name, archive: archive, envelope: envelope),
            using: desktopMACKey(vault.key)
        ))
        let bytes = try JSONEncoder().encode(DesktopSnapshot(version: 1, name: name, archive: archive,
                                                              key: envelope, integrity: integrity))
        guard bytes.count <= 32 * 1024 * 1024 else { throw VaultError.tooLarge }
        return bytes
    }

    public static func export(_ vault: OpenVault, password: String) throws -> Data {
        let archive = try VaultArchive.export(vault.payload, key: vault.key)
        if password.isEmpty { return archive }
        guard password.count >= 12 else { throw VaultError.invalidData }
        let kdf = try VaultKDF.create()
        let cipher = try VaultCipher.seal(vault.key.bytes, using: kdf.derive(password), aad: "keep-password/object-key/v1")
        return try JSONEncoder().encode(WrappedBackup(
            format: "keep-password-ios-object-backup", version: 1, archive: VaultArchive(file: archive), kdf: kdf, wrap: cipher
        ))
    }

    public static func unwrap(_ bytes: Data, password: String, fallback: VaultKey? = nil,
                              objectName: String? = nil) throws -> (archive: Data, key: VaultKey) {
        guard bytes.count <= 32 * 1024 * 1024 else { throw VaultError.tooLarge }
        if let snapshot = try? JSONDecoder().decode(DesktopSnapshot.self, from: bytes) {
            return try unwrapDesktop(snapshot, password: password, fallback: fallback, objectName: objectName)
        }
        if let wrapper = try? JSONDecoder().decode(WrappedBackup.self, from: bytes),
           wrapper.format == "keep-password-ios-object-backup", wrapper.version == 1 {
            let archive = try JSONEncoder().encode(wrapper.archive)
            if password.isEmpty, let fallback {
                return (archive, fallback)
            }
            let data = try wrapper.wrap.open(using: wrapper.kdf.derive(password), aad: "keep-password/object-key/v1")
            return (archive, try VaultKey(bytes: data))
        }
        _ = try VaultArchive(file: bytes)
        guard let fallback else { throw VaultError.wrongKey }
        return (bytes, fallback)
    }

    public static func restore(_ bytes: Data, password: String, key: VaultKey?, objectName: String? = nil) throws -> OpenVault {
        let decoded = try unwrap(bytes, password: password, fallback: key, objectName: objectName)
        let payload = try VaultArchive(file: decoded.archive).open(key: decoded.key)
        return OpenVault(key: decoded.key, payload: payload)
    }

    private static func unwrapDesktop(_ snapshot: DesktopSnapshot, password: String, fallback: VaultKey?,
                                      objectName: String?) throws -> (archive: Data, key: VaultKey) {
        guard snapshot.version == 1, !snapshot.archive.isEmpty, snapshot.integrity.count == 32,
              !snapshot.name.isEmpty, snapshot.name.utf8.count <= 255,
              objectName == nil || snapshot.name == objectName else { throw VaultError.invalidData }
        let key: VaultKey
        if let envelope = snapshot.key {
            guard envelope.keyId.utf8.count == 12,
                  envelope.keyId.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) }),
                  envelope.salt.count == 16, envelope.nonce.count == 12,
                  envelope.ciphertext.count == 32, envelope.tag.count == 16 else { throw VaultError.invalidData }
            if !password.isEmpty {
                guard password.utf16.count <= 1024 else { throw VaultError.invalidData }
                let kdf = VaultKDF(salt: envelope.salt, memoryKb: 65_536, iterations: 3, parallelism: 1)
                let cipher = VaultCipher(nonce: envelope.nonce, tag: envelope.tag, ciphertext: envelope.ciphertext)
                key = try VaultKey(bytes: cipher.open(using: kdf.derive(password), aad: desktopKeyAAD(envelope.keyId)))
            } else if let fallback { key = fallback }
            else { throw VaultError.wrongKey }
            guard key.id == envelope.keyId else { throw VaultError.wrongKey }
        } else if let fallback { key = fallback }
        else { throw VaultError.wrongKey }
        guard HMAC<SHA256>.isValidAuthenticationCode(snapshot.integrity,
            authenticating: desktopAuthenticatedBytes(name: snapshot.name, archive: snapshot.archive, envelope: snapshot.key),
            using: desktopMACKey(key)) else { throw VaultError.wrongKey }
        return (snapshot.archive, key)
    }

    private static func desktopKeyAAD(_ id: String) -> String { "keep-password/object-backup/key/v1/" + id }

    private static func desktopMACKey(_ key: VaultKey) -> SymmetricKey {
        let mac = HMAC<SHA256>.authenticationCode(for: Data("keep-password/object-backup/auth/v1".utf8),
                                                  using: SymmetricKey(data: key.bytes))
        return SymmetricKey(data: Data(mac))
    }

    private static func desktopAuthenticatedBytes(name: String, archive: Data, envelope: DesktopKeyEnvelope?) -> Data {
        var bytes = Data((name + "\n").utf8)
        bytes.append(contentsOf: SHA256.hash(data: archive))
        // The desktop authenticates System.Text.Json's fixed key field order and base64 byte values.
        if let envelope {
            let salt = envelope.salt.base64EncodedString()
            let nonce = envelope.nonce.base64EncodedString()
            let cipher = envelope.ciphertext.base64EncodedString()
            let tag = envelope.tag.base64EncodedString()
            let json = #"{"KeyId":""# + envelope.keyId + #"","Salt":""# + salt + #"","Nonce":""# + nonce +
                #"","Ciphertext":""# + cipher + #"","Tag":""# + tag + #""}"#
            bytes.append(contentsOf: json.utf8)
        } else { bytes.append(contentsOf: "null".utf8) }
        return bytes
    }

    private struct DesktopSnapshot: Codable {
        let version: Int
        let name: String
        let archive: Data
        let key: DesktopKeyEnvelope?
        let integrity: Data
        enum CodingKeys: String, CodingKey {
            case version = "Version", name = "Name", archive = "Data", key = "Key", integrity = "Integrity"
        }
    }

    private struct DesktopKeyEnvelope: Codable {
        let keyId: String
        let salt: Data
        let nonce: Data
        let ciphertext: Data
        let tag: Data
        enum CodingKeys: String, CodingKey {
            case keyId = "KeyId", salt = "Salt", nonce = "Nonce", ciphertext = "Ciphertext", tag = "Tag"
        }
    }

    private struct WrappedBackup: Codable {
        let format: String
        let version: Int
        let archive: VaultArchive
        let kdf: VaultKDF
        let wrap: VaultCipher
    }
}
