import XCTest
@testable import KeepPasswordCore

final class UnlockTests: XCTestCase {
    func testSummaryFiltersAndBounds() {
        let items = (0..<9).map { i in
            var item = VaultItem()
            item.space = i == 7 ? "B" : "A"
            item.favorite = true
            item.accounts = [VaultAccount(), VaultAccount()]
            item.accounts[0].totpSecret = "demo"
            if i == 8 { item.deletedAt = "deleted"; item.space = "C" }
            return item
        }
        let payload = VaultPayload(spaces: ["Empty"], entries: items)
        let recent = items.reversed().map(\.id)
        let summary = HomeSummary(payload: payload, space: "A", recentIDs: recent)
        XCTAssertEqual(summary.count, 7)
        XCTAssertEqual(summary.favoriteCount, 7)
        XCTAssertEqual(summary.codeCount, 7)
        XCTAssertEqual(summary.favorites, Array(items.prefix(5)))
        XCTAssertEqual(summary.recent, Array(items.prefix(7).reversed()))
        XCTAssertEqual(summary.spaces, ["A", "B", "Empty"])
        XCTAssertEqual(HomeSummary(payload: payload, space: nil, recentIDs: []).count, 8)
    }

    func testDuplicateIDsRejected() throws {
        var item = VaultItem()
        let account = VaultAccount()
        item.accounts = [account, account]
        for entries in [[item], [VaultItem()]] {
            let invalid = entries[0].accounts.isEmpty ? entries + entries : entries
            let bytes = try JSONEncoder().encode(VaultPayload(entries: invalid))
            XCTAssertThrowsError(try JSONDecoder().decode(VaultPayload.self, from: bytes))
        }
    }

    func testPreparedUnlockThroughHome() throws {
        let dir = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let disk = VaultDisk(directory: dir)
        var vault = try disk.create(shortKey: "123456")
        for count in [1000, 10000] {
            vault.payload.entries = (0..<count).map { i in
                var item = VaultItem()
                item.name = "示例 \(i)"
                item.favorite = i % 2 == 0
                item.accounts = [VaultAccount()]
                item.accounts[0].password = "test-only"
                return item
            }
            try disk.save(vault)
            let start = ContinuousClock.now
            let open = try disk.prepareKeyUnlock()
            let ready = ContinuousClock.now
            let result = try open(vault.key)
            let decoded = ContinuousClock.now
            let home = HomeSummary(payload: result.payload, space: nil, recentIDs: [])
            print("Unlock \(count) preflight \(start.duration(to: ready)), open \(ready.duration(to: decoded)), summary \(decoded.duration(to: .now))")
            XCTAssertEqual(home.favoriteCount, count / 2)
            XCTAssertEqual(result.payload, vault.payload)
            XCTAssertThrowsError(try open(VaultKey.generate()))
        }
    }

    func testCatalogKeepsPasswordsAndTracksVaultWrites() throws {
        let dir = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let disk = VaultDisk(directory: dir)
        var item = VaultItem()
        item.name = "示例登录"
        item.url = "https://example.com"
        item.accounts = [VaultAccount()]
        item.accounts[0].username = "demo"
        item.accounts[0].password = "catalog-secret"
        item.accounts[0].totpSecret = "MFRGGZDFMZTWQ2LK"
        var vault = try disk.create(shortKey: "123456", payload: VaultPayload(entries: [item]))
        let loaded = try XCTUnwrap(disk.loadCatalog())
        XCTAssertEqual(loaded.entries.first?.accounts.first?.password, "catalog-secret")
        XCTAssertEqual(loaded.entries.first?.accounts.first?.totpSecret, "MFRGGZDFMZTWQ2LK")
        let vaultBytes = try Data(contentsOf: dir.appending(path: "vault.kp"))
        XCTAssertFalse(String(decoding: vaultBytes, as: UTF8.self).contains("catalog-secret"))

        vault.payload.entries[0].accounts[0].password = "updated-secret"
        try disk.save(vault)
        XCTAssertEqual(try disk.loadCatalog()?.entries.first?.accounts.first?.password, "updated-secret")

        let catalogStart = ContinuousClock.now
        let catalog = try XCTUnwrap(disk.loadCatalog())
        print("Catalog load \(catalogStart.duration(to: .now))")
        XCTAssertEqual(catalog.entries.count, 1)

        _ = try disk.recentlyDeleted(key: vault.key)
        XCTAssertEqual(try disk.loadCatalog()?.entries.first?.accounts.first?.password, "updated-secret")

        let other = dir.appending(path: "other")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        let otherDisk = VaultDisk(directory: other)
        _ = try otherDisk.create(shortKey: "123456")
        try Data(contentsOf: other.appending(path: "vault.kp")).write(to: dir.appending(path: "vault.kp"))
        XCTAssertNil(try disk.loadCatalog())
    }
}
