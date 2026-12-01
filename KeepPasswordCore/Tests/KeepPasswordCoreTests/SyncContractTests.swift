import CryptoKit
import Foundation
import XCTest
@testable import KeepPasswordCore

final class SyncContractTests: XCTestCase {
    func testInitialCommitNeverUploadsKeyAndUsesEstablish() async throws {
        let key = try VaultKey.generate()
        var item = VaultItem()
        item.name = "synthetic-password"
        let vault = OpenVault(key: key, payload: VaultPayload(entries: [item]))
        let scenario = MockSyncScenario(responses: [
            ("GET", "/api/sync/status", 200, Data(#"{"vaultVersion":0,"vaultSizeBytes":0,"keyVersion":0}"#.utf8)),
            ("PUT", "/api/sync/commit", 200, Data(#"{"ok":true,"vaultVersion":1}"#.utf8))
        ])
        let synced = try await scenario.client.synchronize(vault, token: "fixture-token")
        XCTAssertEqual(synced.payload, vault.payload)
        let requests = scenario.requests()
        XCTAssertEqual(requests.count, 2)
        let body = try XCTUnwrap(requests.last?.body)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(Set(json.keys), ["purpose", "expectedKeyVersion", "expectedVaultVersion", "keyId", "dataBase64"])
        XCTAssertEqual(json["purpose"] as? String, "establish")
        XCTAssertEqual(json["keyId"] as? String, key.id)
        XCTAssertFalse(String(decoding: body, as: UTF8.self).contains(key.bytes.base64EncodedString()))
        let capsule = try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(json["dataBase64"] as? String)))
        XCTAssertEqual(try VaultArchive(file: capsule).open(key: key), vault.payload)
    }

    func testUploadVersionConflictRefetchesAndRetriesOnce() async throws {
        let key = try VaultKey.generate()
        let remote = VaultPayload()
        let archive = try VaultArchive.export(remote, key: key)
        let hash = SHA256.hash(data: archive).map { String(format: "%02x", $0) }.joined()
        func status(_ version: Int) -> Data {
            Data("""
                {"vaultVersion":\(version),"vaultSizeBytes":\(archive.count),"keyVersion":1,"vaultKeyId":"\(key.id)"}
                """.utf8)
        }
        func download(_ version: Int) -> Data {
            Data("""
                {"vaultVersion":\(version),"vaultSha256":"\(hash)","dataBase64":"\(archive.base64EncodedString())"}
                """.utf8)
        }
        let scenario = MockSyncScenario(responses: [
            ("GET", "/api/sync/status", 200, status(1)),
            ("GET", "/api/sync/vault", 200, download(1)),
            ("PUT", "/api/sync/vault", 409, Data(#"{"error":"版本冲突","conflict":true}"#.utf8)),
            ("GET", "/api/sync/status", 200, status(2)),
            ("GET", "/api/sync/vault", 200, download(2)),
            ("PUT", "/api/sync/vault", 200, Data(#"{"ok":true,"vaultVersion":3}"#.utf8))
        ])
        var item = VaultItem()
        item.name = "new item"
        let local = OpenVault(key: key, payload: VaultPayload(entries: [item]))
        let result = try await scenario.client.synchronize(local, token: "fixture-token")
        XCTAssertEqual(result.payload, local.payload)
        let versions = try scenario.requests().filter { $0.method == "PUT" }.map { request in
            let body = try XCTUnwrap(request.body)
            let values = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
            return try XCTUnwrap(values["baseVersion"] as? Int)
        }
        XCTAssertEqual(versions, [1, 2])
    }

    func testWrongCloudKeyStopsBeforeDownloadOrUpload() async throws {
        let key = try VaultKey.generate()
        let scenario = MockSyncScenario(responses: [
            ("GET", "/api/sync/status", 200,
             Data(#"{"vaultVersion":2,"vaultSizeBytes":100,"keyVersion":1,"vaultKeyId":"111111111111"}"#.utf8))
        ])
        do {
            _ = try await scenario.client.synchronize(OpenVault(key: key, payload: .init()), token: "fixture-token")
            XCTFail("Expected mismatched vault key")
        } catch VaultError.wrongKey {
            XCTAssertEqual(scenario.requests().count, 1)
        }
    }

    func testS3ReadsExplicitKeyWithoutListingOrUploadingIt() async throws {
        let key = try VaultKey.generate()
        let scenario = MockSyncScenario(responses: [
            ("GET", "/backups/private/restore.kpkey", 200, try key.export())
        ], authorizationPrefix: "AWS4-HMAC-SHA256 ")
        var config = ObjectBackupConfiguration()
        config.endpoint = "https://" + scenario.host
        config.bucket = "backups"
        config.region = "us-east-1"
        config.accessKey = "synthetic-access-key"
        config.secretKey = "synthetic-secret"
        let client = try ObjectBackup(configuration: config, session: scenario.session())
        do {
            _ = try await client.downloadKey(object: "../private/restore.kpkey")
            XCTFail("Expected invalid object path")
        } catch VaultError.invalidData {
            XCTAssertTrue(scenario.requests().isEmpty)
        }
        let recovered = try await client.downloadKey(object: "private/restore.kpkey")
        XCTAssertEqual(recovered.id, key.id)
        XCTAssertEqual(scenario.requests().map(\.method), ["GET"])
        XCTAssertNil(scenario.requests().first?.body)
    }

    func testS3AWSReferenceListSignature() throws {
        var config = ObjectBackupConfiguration()
        config.endpoint = "https://s3.amazonaws.com"
        config.bucket = "examplebucket"
        config.region = "us-east-1"
        config.accessKey = "AKIAIOSFODNN7EXAMPLE"
        config.secretKey = "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY"
        config.virtualHost = true
        let client = try ObjectBackup(configuration: config)
        let date = try Date("2013-05-24T00:00:00Z", strategy: .iso8601)
        let request = try client.signedRequest(method: "GET", object: nil, parameters: ["lifecycle": ""], body: nil, date: date)
        XCTAssertTrue(request.value(forHTTPHeaderField: "Authorization")?.hasSuffix(
            "fea454ca298b7da1c68078a5d1bdbfbbe0d65c699e0f91ac7a200a0136783543"
        ) == true)
    }
}

private final class MockSyncScenario: @unchecked Sendable {
    typealias Response = (method: String, path: String, status: Int, data: Data)
    typealias Request = (method: String, body: Data?)
    let host = UUID().uuidString.lowercased() + ".example.test"
    private let lock = NSLock()
    private var responses: [Response]
    private var received: [Request] = []
    private let authorizationPrefix: String

    init(responses: [Response], authorizationPrefix: String = "Bearer fixture-token") {
        self.responses = responses
        self.authorizationPrefix = authorizationPrefix
    }

    var client: VaultSync {
        VaultSync(baseURL: URL(string: "https://" + host)!, session: session())
    }

    func session() -> URLSession {
        MockSyncProtocol.registry.set(self, for: host)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockSyncProtocol.self]
        return URLSession(configuration: config)
    }

    func requests() -> [Request] { lock.withLock { received } }

    func respond(to request: URLRequest) -> (Int, Data) {
        lock.withLock {
            let method = request.httpMethod ?? ""
            received.append((method, request.httpBody ?? Self.read(request.httpBodyStream)))
            guard request.value(forHTTPHeaderField: "Authorization")?.hasPrefix(authorizationPrefix) == true,
                  let expected = responses.first, expected.method == method, expected.path == request.url?.path
            else { return (500, Data(#"{"error":"unexpected mock request"}"#.utf8)) }
            responses.removeFirst()
            return (expected.status, expected.data)
        }
    }

    private static func read(_ stream: InputStream?) -> Data? {
        guard let stream else { return nil }
        stream.open()
        defer { stream.close() }
        var bytes = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }
            bytes.append(contentsOf: buffer.prefix(count))
        }
        return bytes
    }
}

private final class MockSyncProtocol: URLProtocol, @unchecked Sendable {
    final class Registry: @unchecked Sendable {
        private let lock = NSLock()
        private var scenarios: [String: MockSyncScenario] = [:]
        func set(_ scenario: MockSyncScenario, for host: String) { lock.withLock { scenarios[host] = scenario } }
        func get(_ host: String) -> MockSyncScenario? { lock.withLock { scenarios[host] } }
    }

    static let registry = Registry()

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host?.hasSuffix(".example.test") == true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let host = url.host, let scenario = Self.registry.get(host) else {
            client?.urlProtocol(self, didFailWithError: VaultError.invalidData)
            return
        }
        let (status, body) = scenario.respond(to: request)
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
