import CryptoKit
import Foundation
import XCTest
@testable import KeepPasswordCore

final class IterationTests: XCTestCase {
    func testSearchRankingAndPrivacy() {
        var a = VaultItem()
        a.name = "微信"
        a.tags = ["私人"]
        a.accounts = [VaultAccount()]
        a.accounts[0].password = "secret-only"
        var b = VaultItem()
        b.name = "Github"
        b.url = "https://github.com/path"
        var c = VaultItem()
        c.name = "Github Archive"
        let items = [a,c,b]
        XCTAssertEqual(VaultSearch.results(in: items, query: "wx 私人"), [a])
        XCTAssertEqual(VaultSearch.results(in: items, query: "githbu"), [c,b])
        XCTAssertEqual(VaultSearch.results(in: items, query: "github.com"), [b])
        XCTAssertEqual(VaultSearch.results(in: items, query: "Github"), [b,c])
        XCTAssertTrue(VaultSearch.results(in: items, query: "secret-only").isEmpty)
    }

    func testScale() {
        for count in [1000, 10000] {
            let items = (0..<count).map { i in
                var item = VaultItem()
                item.name = "Example \(i)"
                item.url = "https://site\(i).example.org"
                item.accounts = [VaultAccount()]
                item.accounts[0].password = "test"
                return item
            }
            let start = ContinuousClock.now
            XCTAssertEqual(FillCandidate.candidates(in: VaultPayload(entries: items)).count, count)
            let indexed = ContinuousClock.now
            XCTAssertEqual(VaultSearch.results(in: items, query: "site986.example.org").count, 1)
            print("Scale \(count): index \(start.duration(to: indexed)), search \(indexed.duration(to: .now))")
        }
    }

    func testAccountHistoryFollowsIDAndStaysOutOfCSV() {
        var item = VaultItem()
        item.accounts = [VaultAccount(), VaultAccount()]
        item.accounts[0].password = "old-secret"
        let before = item
        item.accounts.reverse()
        item.recordChanges(from: before)
        XCTAssertNil(item.accounts[1].history)
        for i in 1...12 {
            let old = item
            item.accounts[1].password = "revision-\(i)"
            item.recordChanges(from: old)
        }
        XCTAssertNil(item.accounts[0].history)
        XCTAssertEqual(item.accounts[1].history?.count, 10)
        XCTAssertEqual(item.accounts[1].history?.first?.password, "revision-11")
        XCTAssertFalse(String(decoding: VaultCSV.export([item]), as: UTF8.self).contains("revision-11"))
        let old = item
        item.accounts[1].password = "revision-11"
        item.recordChanges(from: old)
        XCTAssertEqual(item.accounts[1].history?.first?.password, "revision-12")
    }

    func testRiskByAccount() {
        var item = VaultItem()
        item.accounts = (0..<3).map { _ in var a = VaultAccount(); a.password = "weak"; return a }
        item.accounts[2].auth = "sshKey"
        let findings = PasswordTools.audit([item])
        XCTAssertEqual(Set(findings.map(\.id)).count, 4)
        XCTAssertEqual(findings.filter { $0.category == .repeated }.count, 2)
    }

    func testPasskeyAttestationAndSignature() throws {
        let key = try StoredPasskey(rp: "example.org", username: "user", handle: Data([1]))
        let hash = Data(repeating: 7, count: 32)
        let object = try key.attestation()
        let auth = Data(object.suffix(164))
        XCTAssertEqual(object.count, 194)
        XCTAssertEqual(auth.prefix(32), Data(SHA256.hash(data: Data(key.rp.utf8))))
        XCTAssertEqual(auth[32], 0x4d)
        XCTAssertEqual(auth[55..<87], key.credentialID)
        let publicKey = try P256.Signing.PublicKey(rawRepresentation: Data(auth[97..<129]) + auth.suffix(32))
        let result = try key.assertion(rp: key.rp, allowed: [key.credentialID], hash: hash)
        let signature = try P256.Signing.ECDSASignature(derRepresentation: result.signature)
        XCTAssertTrue(publicKey.isValidSignature(signature, for: result.auth + hash))
        XCTAssertEqual(result.auth.count, 37)
        XCTAssertThrowsError(try key.assertion(rp: "other.example.org", allowed: [], hash: hash))
        XCTAssertThrowsError(try key.assertion(rp: key.rp, allowed: [Data([2])], hash: hash))
        XCTAssertThrowsError(try key.assertion(rp: key.rp, allowed: [], hash: Data()))
        XCTAssertEqual(VaultCSV.export([key.item()]), VaultCSV.export([]))
    }

    func testExtendedFieldsSurviveMergeBackupAndDelete() throws {
        let key = try VaultKey.generate()
        var item = try StoredPasskey(rp: "test.example", username: "synthetic", handle: Data([1])).item()
        item.attachments = [try VaultAttachment(name: "file.bin", bytes: Data([0, 255, 0]))]
        var account = VaultAccount()
        account.password = "synthetic"
        item.accounts = [account]
        let previous = item
        item.accounts[0].password = "new"
        item.recordChanges(from: previous)
        let payload = VaultPayload(entries: [item])
        let backup = try VaultArchive.export(payload, key: key)
        XCTAssertFalse(String(decoding: backup, as: UTF8.self).contains("synthetic"))
        let restored = try VaultArchive(file: backup).open(key: key)
        XCTAssertEqual(VaultMerge.combine(local: .init(), remote: restored), payload)
        XCTAssertThrowsError(try VaultArchive(file: backup).open(key: .generate()))
        XCTAssertThrowsError(try VaultAttachment(name: "../file", bytes: Data()))
        XCTAssertThrowsError(try VaultAttachment(name: "large", bytes: Data(count: VaultAttachment.limit + 1)))
        item.remove(at: VaultPayload.timestamp())
        XCTAssertNil(item.passkey)
        XCTAssertNil(item.attachments)
        XCTAssertTrue(item.accounts.isEmpty)
    }

    func testOlderPeerOmissionsAndExplicitDeletion() throws {
        var original = try StoredPasskey(rp: "example.org", username: "alice", handle: Data([1])).item()
        original.attachments = [try VaultAttachment(name: "info.txt", bytes: Data([7]))]
        original.updatedAt = "2026-01-01T00:00:00Z"
        var edited = original
        edited.updatedAt = "2026-01-02T00:00:00Z"
        edited.passkey = nil
        edited.attachments = nil
        edited.name = "Renamed"
        let local = VaultPayload(entries: [original])
        func merged(_ remote: VaultItem) -> VaultItem {
            VaultMerge.combine(local: local, remote: VaultPayload(entries: [remote])).entries[0]
        }
        XCTAssertEqual(merged(edited).name, "Renamed")
        XCTAssertEqual(merged(edited).passkey, original.passkey)
        XCTAssertEqual(merged(edited).attachments, original.attachments)
        edited.attachments = []
        XCTAssertEqual(merged(edited).attachments, [])
        edited.remove(at: "2026-01-03T00:00:00Z")
        XCTAssertNil(merged(edited).passkey)
        XCTAssertNil(merged(edited).attachments)
    }

    func testOversizeWriteLeavesReadableVault() throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let disk = VaultDisk(directory: root)
        var session = try disk.create(shortKey: "001234")
        var item = VaultItem()
        item.attachments = try (0..<8).map { try VaultAttachment(name: "\($0)", bytes: Data(count: VaultAttachment.limit)) }
        session.payload.entries = [item]
        XCTAssertThrowsError(try disk.save(session, recentlyDeleted: [item]))
        XCTAssertTrue(try disk.unlock(key: session.key).payload.entries.isEmpty)
    }

    func testIndependentVaultFiles() throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let disks = try ["a", "b"].map { name in
            let url = root.appending(path: name)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            return VaultDisk(directory: url)
        }
        let a = try disks[0].create(shortKey: "001234")
        let b = try disks[1].create(shortKey: "005678")
        XCTAssertThrowsError(try disks[0].unlock(key: b.key))
        XCTAssertThrowsError(try disks[1].unlock(key: a.key))
        XCTAssertEqual(try disks[0].unlock(key: a.key).payload, a.payload)
    }
}
