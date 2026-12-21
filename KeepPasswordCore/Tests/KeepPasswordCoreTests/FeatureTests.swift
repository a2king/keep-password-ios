import CryptoKit
import Foundation
import XCTest
@testable import KeepPasswordCore

final class FeatureTests: XCTestCase {
    func testDesktopObjectFixtureValidatesKeyNameAndIntegrity() throws {
        let fixture = try XCTUnwrap(Bundle.module.url(forResource: "desktop-object-backup", withExtension: "kpb",
                                                      subdirectory: "Fixtures"))
        let bytes = try Data(contentsOf: fixture)
        let name = "20261215T000000000Z-123456789012345678901234567890ab-key.kpb"
        let password = "synthetic desktop object password"
        let session = try ObjectBackupArchive.restore(bytes, password: password, key: nil, objectName: name)
        XCTAssertEqual(session.payload.entries.map(\.name), ["Desktop object fixture"])
        XCTAssertEqual(session.payload.spaces, ["Fixture"])
        XCTAssertThrowsError(try ObjectBackupArchive.restore(bytes, password: password, key: nil, objectName: "renamed.kpb"))
        var altered = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        altered["Integrity"] = Data(repeating: 0, count: 32).base64EncodedString()
        let tampered = try JSONSerialization.data(withJSONObject: altered)
        XCTAssertThrowsError(try ObjectBackupArchive.restore(tampered, password: "", key: session.key, objectName: name))
        let output = try ObjectBackupArchive.exportDesktop(session, password: "", name: name)
        XCTAssertEqual(try ObjectBackupArchive.restore(output, password: "", key: session.key, objectName: name).payload,
                       session.payload)
    }

    func testRecentlyDeletedIsEncryptedAndExpiresIndependentlyOfTombstone() throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let disk = VaultDisk(directory: directory)
        var item = VaultItem()
        item.name = "synthetic deleted entry"
        var session = try disk.create(shortKey: "123456", payload: VaultPayload(entries: [item]))
        let deletion = Date(timeIntervalSince1970: 1_800_000_000)
        let timestamp = deletion.ISO8601Format(.iso8601(timeZone: .gmt, includingFractionalSeconds: true))
        item.deletedAt = timestamp
        session.payload.entries[0].remove(at: timestamp)
        try disk.save(session, recentlyDeleted: [item])
        XCTAssertEqual(try disk.recentlyDeleted(key: session.key, now: deletion), [item])
        let local = try Data(contentsOf: directory.appending(path: "vault.kp"))
        XCTAssertFalse(String(decoding: local, as: UTF8.self).contains(item.name))
        XCTAssertTrue(try disk.recentlyDeleted(key: session.key, now: deletion.addingTimeInterval(31 * 86400)).isEmpty)
        XCTAssertTrue(try disk.recentlyDeleted(key: session.key, now: deletion).isEmpty)
        XCTAssertEqual(try disk.unlock(key: session.key).payload.entries.first?.deletedAt, timestamp)
    }

    func testPinyinSearchAndCodeCandidateScope() throws {
        var item = VaultItem()
        item.name = "微信"
        item.url = "https://wechat.com"
        var account = VaultAccount()
        account.username = "synthetic"
        account.totpSecret = "JBSWY3DPEHPK3PXP"
        item.accounts = [account]
        XCTAssertTrue(item.matchesSearch("wx"))
        XCTAssertTrue(item.matchesSearch("weixin"))
        XCTAssertTrue(item.matchesSearch("微信"))
        XCTAssertTrue(item.matchesSearch("wechat"))
        let vault = VaultPayload(entries: [item])
        XCTAssertTrue(FillCandidate.candidates(in: vault).isEmpty)
        let code = try XCTUnwrap(FillCandidate.codeCandidates(in: vault).first)
        XCTAssertTrue(code.matches(service: "https://wechat.com/login"))
        XCTAssertFalse(code.matches(service: "https://another.wechat.com"))
        XCTAssertFalse(code.matches(service: "https://wechat.com.example.org"))
        XCTAssertTrue(code.password.isEmpty)
        XCTAssertNotNil(code.oneTimeCode)
    }

    func testArgon2ReferenceVectorWithTwoLanes() throws {
        let kdf = VaultKDF(salt: Data("somesalt".utf8), memoryKb: 256, iterations: 2, parallelism: 2)
        let result = try kdf.derive("password")
            .withUnsafeBytes { $0.map { String(format: "%02x", $0) }.joined() }
        XCTAssertEqual(result, "6d093c501fd5999645e0ea3bf620d7b8be7fd2db59c20d9fff9539da2bf57037")
    }

    func testKeyFormatAndAesGCMReferenceVector() throws {
        let key = try VaultKey(bytes: Data(repeating: 0, count: 32))
        XCTAssertEqual(key.id, "66687AADF862")
        XCTAssertEqual(try VaultKey(file: key.export()).bytes, key.bytes)
        XCTAssertEqual(try VaultKey(file: Data(("KP2-" + key.bytes.base64EncodedString()).utf8)).id, key.id)
        let cipher = VaultCipher(nonce: Data(repeating: 0, count: 12),
                                tag: hex("D0D1C8A799996BF0265B98B5D48AB919"),
                                ciphertext: hex("CEA7403D4D606B6E074EC5D3BAF39D18"))
        XCTAssertEqual(try cipher.open(using: SymmetricKey(data: key.bytes), aad: ""), Data(repeating: 0, count: 16))
        XCTAssertThrowsError(try cipher.open(using: SymmetricKey(data: key.bytes), aad: "changed"))
    }

    func testDiskCreationSaveAndRestoreKeepSecretsEncrypted() throws {
        XCTAssertTrue(VaultDisk.validNumericShortKey("012345"))
        XCTAssertFalse(VaultDisk.validNumericShortKey("1234"))
        XCTAssertFalse(VaultDisk.validNumericShortKey("1234567"))
        XCTAssertFalse(VaultDisk.validNumericShortKey("12345a"))
        XCTAssertFalse(VaultDisk.validNumericShortKey("１２３４５６"))
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let disk = VaultDisk(directory: directory)
        var entry = VaultItem()
        entry.name = "synthetic account secret"
        XCTAssertThrowsError(try disk.create(shortKey: "123"))
        XCTAssertFalse(disk.exists)
        var saved = try disk.create(shortKey: "1234", payload: VaultPayload(entries: [entry]))
        XCTAssertThrowsError(try disk.create(shortKey: "another passphrase"))
        XCTAssertThrowsError(try disk.unlock(shortKey: "wrong password"))
        let old = saved
        saved.payload.entries[0].name = "newer locally"
        try disk.save(saved)
        XCTAssertEqual(try disk.unlock(shortKey: "1234").payload, saved.payload)
        let localBytes = try Data(contentsOf: directory.appending(path: "vault.kp"))
        XCTAssertFalse(String(decoding: localBytes, as: UTF8.self).contains("newer locally"))
        try disk.replace(old, shortKey: "new passphrase")
        XCTAssertEqual(try disk.unlock(shortKey: "new passphrase").payload, old.payload)
        let rollback = try Data(contentsOf: directory.appending(path: "previous.kpbackup"))
        XCTAssertEqual(try VaultArchive(file: rollback).open(key: saved.key), saved.payload)
        XCTAssertThrowsError(try disk.changeShortKey(current: "bad current key", new: "012345"))
        try disk.changeShortKey(current: "new passphrase", new: "012345")
        XCTAssertThrowsError(try disk.unlock(shortKey: "new passphrase"))
        XCTAssertEqual(try disk.unlock(shortKey: "012345").payload, old.payload)
        XCTAssertEqual(try disk.unlock(key: old.key).payload, old.payload)
        let prepared = try disk.prepareKeyUnlock()
        XCTAssertEqual(try prepared(old.key).payload, old.payload)
        XCTAssertThrowsError(try prepared(VaultKey.generate()))
        let rotated = OpenVault(key: try VaultKey.generate(), payload: old.payload)
        try disk.replace(rotated, shortKey: "012345")
        XCTAssertThrowsError(try disk.unlock(key: old.key)) { error in
            guard case VaultError.wrongKey = error else { return XCTFail("Expected the previous key to be rejected") }
        }
        let verified = try disk.unlock(shortKey: "012345")
        XCTAssertEqual(try disk.unlock(key: verified.key).payload, rotated.payload)
    }

    func testLegacyFieldsAndDesktopModelsPreserveOrdering() throws {
        let bytes = Data(#"{"entries":[{"id":"D8682E75-ED5F-4E35-B44A-28AF731024BF","username":"old","password":"example","url":"https://example.com"},{"id":"A2D2E16E-5963-4D73-B6D4-4C0EA4873846","kind":"cluster","fields":{"service":"test"},"nodes":[{"name":"n1","role":"r","host":"example.com","port":"443","service":"test"}],"accounts":[{"id":"FE0D1490-8917-4703-9402-27C4FF019644","username":"a","password":""},{"id":"BB68A08D-FE37-4865-9A39-FC601C2F50FD","username":"b","password":""}]}]}"#.utf8)
        let payload = try JSONDecoder().decode(VaultPayload.self, from: bytes)
        XCTAssertEqual(payload.entries[0].accounts.first?.username, "old")
        XCTAssertEqual(payload.entries[1].accounts.map(\.username), ["a", "b"])
        XCTAssertEqual(payload.entries[1].nodes.first?.port, "443")
        let key = try VaultKey.generate()
        let exported = try VaultArchive.export(payload, key: key)
        XCTAssertEqual(try VaultArchive(file: exported).open(key: key), payload)
        XCTAssertThrowsError(try VaultArchive(file: exported).open(key: VaultKey.generate()))
    }

    func testV2PasswordWrappedVaultRoundTrip() throws {
        struct Envelope: Encodable {
            let version = 2
            let format = "keep-password-vault"
            let account: String
            let cipher: VaultCipher
            let kdf: VaultKDF
            let passwordWrap: VaultCipher
        }
        let account = "fixture@example.com"
        let key = try VaultKey.generate()
        let kdf = VaultKDF(salt: Data("somesalt".utf8), memoryKb: 256, iterations: 2, parallelism: 2)
        let passwordWrap = try VaultCipher.seal(key.bytes, using: kdf.derive("fixture password"),
                                               aad: "keep-password/password-wrap/v2|" + account)
        let plaintext = Data(#"{"entries":[]}"#.utf8)
        let cipher = try VaultCipher.seal(plaintext, using: SymmetricKey(data: key.bytes),
                                         aad: "keep-password/payload/v2|" + account)
        let bytes = try JSONEncoder().encode(Envelope(account: account, cipher: cipher, kdf: kdf, passwordWrap: passwordWrap))
        let archive = try VaultArchive(file: bytes)
        XCTAssertEqual(try archive.open(masterPassword: "fixture password").key.id, key.id)
        XCTAssertThrowsError(try archive.open(masterPassword: "wrong"))
    }

    func testMergeRespectsDeletionAndExplicitConflictChoice() {
        var local = VaultItem()
        local.name = "local"
        local.updatedAt = "2026-11-30T12:00:00.1000000+00:00"
        var remote = local
        remote.remove(at: "2026-11-30T12:00:00.2000000+00:00")
        let left = VaultPayload(entries: [local])
        let right = VaultPayload(entries: [remote])
        XCTAssertEqual(VaultMerge.combine(local: left, remote: right).entries, [remote])
        XCTAssertEqual(VaultMerge.combine(local: right, remote: left).entries, [remote])
        XCTAssertEqual(VaultMerge.combine(local: left, remote: right, choices: [local.id: false]).entries, [local])
    }

    func testTOTPReferenceAt59Seconds() throws {
        let otp = try OTP("otpauth://totp/Example?secret=GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ&digits=8")
        let value = otp.value(at: Date(timeIntervalSince1970: 59))
        XCTAssertEqual(value.code, "94287082")
        XCTAssertEqual(value.remaining, 1)
        XCTAssertThrowsError(try OTP("otpauth://hotp/test?secret=GEZDGNBV"))
        XCTAssertThrowsError(try OTP("MZ======"))
    }

    func testPairingRequiresCodeOrMatchingQRSecret() throws {
        let requester = try PairingKeys()
        let approver = try PairingKeys()
        let key = try VaultKey.generate()
        let id = "test-123"
        let qr = try PairingKeys.parseQR(requester.makeQR(pairingID: id))
        XCTAssertEqual(qr.id, id)
        XCTAssertEqual(PairingKeys.commitment(qr.publicKey), requester.commitment)
        let codeEnvelope = try approver.seal(key: key, requester: requester.publicKey, pairingID: id)
        XCTAssertNil(try requester.open(envelope: codeEnvelope, approver: approver.publicKey,
                                        pairingID: id, confirmedCode: false))
        XCTAssertEqual(try requester.open(envelope: codeEnvelope, approver: approver.publicKey,
                                          pairingID: id, confirmedCode: true)?.id, key.id)
        let qrEnvelope = try approver.seal(key: key, requester: qr.publicKey, pairingID: id, scanSecret: qr.secret)
        XCTAssertEqual(try requester.open(envelope: qrEnvelope, approver: approver.publicKey,
                                          pairingID: id, confirmedCode: false)?.id, key.id)
        XCTAssertThrowsError(try requester.open(envelope: qrEnvelope, approver: approver.publicKey,
                                                pairingID: "other", confirmedCode: false))
    }

    func testCSVQuotingAndMalformedRows() throws {
        var entry = VaultItem()
        entry.name = "Hello,\"World\""
        entry.note = "first\nsecond"
        var account = VaultAccount()
        account.username = "test"
        entry.accounts = [account]
        let parsed = try VaultCSV(file: VaultCSV.export([entry]))
        let item = parsed.items(mapping: parsed.suggestedMapping, kind: .login)[0]
        XCTAssertEqual(item?.name, entry.name)
        XCTAssertEqual(item?.note, entry.note)
        XCTAssertEqual(item?.accounts[0].username, account.username)
        XCTAssertThrowsError(try VaultCSV(file: Data("name\n\"unterminated".utf8)))
    }

    func testAutofillUsesLabelBoundariesAndAccountIDs() throws {
        var entry = VaultItem()
        entry.url = "https://login.example.co.uk"
        var account = VaultAccount()
        account.password = "synthetic"
        entry.accounts = [account, VaultAccount()]
        let candidates = FillCandidate.candidates(in: VaultPayload(entries: [entry]))
        XCTAssertEqual(candidates.count, 1)
        let hit = try XCTUnwrap(candidates.first)
        XCTAssertEqual(hit.accountID, account.id)
        XCTAssertTrue(hit.matches(service: "https://mail.example.co.uk"))
        XCTAssertFalse(hit.matches(service: "https://example.co.uk.invalid"))
        XCTAssertFalse(hit.matches(service: "https://other.co.uk"))
    }

    func testObjectRecoveryNeedsTheMatchingKeyBeforeInitializing() throws {
        let key = try VaultKey.generate()
        var item = VaultItem()
        item.name = "Recovered login"
        let payload = VaultPayload(entries: [item])
        let bytes = try VaultArchive.export(payload, key: key)
        XCTAssertThrowsError(try ObjectBackupArchive.restore(bytes, password: "", key: nil))
        XCTAssertThrowsError(try ObjectBackupArchive.restore(bytes, password: "", key: VaultKey.generate()))
        let restored = try ObjectBackupArchive.restore(bytes, password: "", key: key)
        XCTAssertEqual(restored.key.id, key.id)
        XCTAssertEqual(restored.payload, payload)
    }

    func testPasswordWrappedObjectBackupAuthentication() throws {
        let vault = OpenVault(key: try VaultKey.generate(), payload: .init())
        let backup = try ObjectBackupArchive.export(vault, password: "backup passphrase")
        let unrelated = try VaultKey.generate()
        XCTAssertThrowsError(try ObjectBackupArchive.unwrap(backup, password: "wrong", fallback: unrelated))
        let decoded = try ObjectBackupArchive.unwrap(backup, password: "backup passphrase", fallback: unrelated)
        XCTAssertEqual(decoded.key.id, vault.key.id)
        XCTAssertEqual(try VaultArchive(file: decoded.archive).open(key: decoded.key), vault.payload)
        XCTAssertEqual(try ObjectBackupArchive.restore(backup, password: "backup passphrase", key: nil).key.id, vault.key.id)
        XCTAssertEqual(try ObjectBackupArchive.restore(backup, password: "", key: vault.key).payload, vault.payload)
        XCTAssertThrowsError(try ObjectBackupArchive.restore(backup, password: "", key: unrelated))
    }

    private func hex(_ value: String) -> Data {
        let bytes = Array(value.utf8)
        return Data(stride(from: 0, to: bytes.count, by: 2).compactMap { index in
            UInt8(String(decoding: bytes[index..<(index + 2)], as: UTF8.self), radix: 16)
        })
    }
}
