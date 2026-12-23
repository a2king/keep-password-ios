import CryptoKit
import Foundation
import SQLite3

/// Device-local working copy of vault entries. The encrypted vault file remains the source of truth.
public struct VaultCatalog: Sendable {
    public static let schemaVersion = 1
    private static let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private let file: URL

    public init(directory: URL) {
        file = directory.appending(path: "vault-index.sqlite", directoryHint: .notDirectory)
    }

    public var exists: Bool { FileManager.default.fileExists(atPath: file.path) }

    public func fingerprint(of vault: URL) throws -> String {
        let bytes = try VaultDisk.readBounded(vault)
        return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    public func load(matching fingerprint: String, keyID: String) throws -> VaultPayload? {
        guard exists else { return nil }
        return try withDatabase(create: false) { db in
            let storedFingerprint = try meta(db, "fingerprint")
            let storedKey = try meta(db, "keyId")
            let storedSchema = try meta(db, "schema")
            guard storedFingerprint == fingerprint, storedKey == keyID,
                  storedSchema == String(Self.schemaVersion) else { return nil }
            let spaces = try decode([String].self, from: meta(db, "spaces") ?? "[]")
            let tags = try decode([String].self, from: meta(db, "tags") ?? "[]")
            var entries = [VaultItem]()
            try query(db, "SELECT body FROM items") { statement in
                guard let blob = sqlite3_column_blob(statement, 0) else { throw VaultError.invalidData }
                let count = Int(sqlite3_column_bytes(statement, 0))
                let data = Data(bytes: blob, count: count)
                entries.append(try JSONDecoder().decode(VaultItem.self, from: data))
            }
            return VaultPayload(spaces: spaces, tags: tags, entries: entries)
        }
    }

    public func replace(payload: VaultPayload, keyID: String, fingerprint: String) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try withDatabase(create: true) { db in
            try exec(db, "BEGIN IMMEDIATE")
            do {
                try exec(db, "DELETE FROM items")
                try exec(db, "DELETE FROM meta")
                try setMeta(db, "schema", String(Self.schemaVersion))
                try setMeta(db, "keyId", keyID)
                try setMeta(db, "fingerprint", fingerprint)
                try setMeta(db, "spaces", try encode(payload.spaces))
                try setMeta(db, "tags", try encode(payload.tags))
                let sql = "INSERT INTO items(id, body) VALUES(?, ?)"
                var statement: OpaquePointer?
                guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
                    throw VaultError.unavailable
                }
                defer { sqlite3_finalize(statement) }
                for item in payload.entries {
                    sqlite3_reset(statement)
                    sqlite3_clear_bindings(statement)
                    let id = item.id.uuidString
                    let body = try JSONEncoder().encode(catalogItem(item))
                    guard sqlite3_bind_text(statement, 1, id, -1, Self.sqliteTransient) == SQLITE_OK else {
                        throw VaultError.unavailable
                    }
                    let bound = body.withUnsafeBytes { buffer in
                        sqlite3_bind_blob(statement, 2, buffer.baseAddress, Int32(buffer.count), Self.sqliteTransient)
                    }
                    guard bound == SQLITE_OK, sqlite3_step(statement) == SQLITE_DONE else {
                        throw VaultError.unavailable
                    }
                }
                try exec(db, "COMMIT")
            } catch {
                try? exec(db, "ROLLBACK")
                throw error
            }
        }
        try protectFiles()
    }

    public func updateFingerprint(_ fingerprint: String, keyID: String) throws {
        guard exists else { return }
        try withDatabase(create: false) { db in
            guard try meta(db, "keyId") == keyID else { return }
            try exec(db, "BEGIN IMMEDIATE")
            do {
                try exec(db, "DELETE FROM meta WHERE key = 'fingerprint'")
                try setMeta(db, "fingerprint", fingerprint)
                try exec(db, "COMMIT")
            } catch {
                try? exec(db, "ROLLBACK")
                throw error
            }
        }
        try protectFiles()
    }

    public func remove() {
        for suffix in ["", "-wal", "-shm"] {
            try? FileManager.default.removeItem(at: URL(fileURLWithPath: file.path + suffix))
        }
    }

    private func catalogItem(_ item: VaultItem) -> VaultItem {
        var copy = item
        copy.attachments = nil
        return copy
    }

    private func withDatabase<T>(create: Bool, _ body: (OpaquePointer) throws -> T) throws -> T {
        var db: OpaquePointer?
        let flags = create ? SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
            : SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
        let path = file.path
        guard sqlite3_open_v2(path, &db, flags, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            throw VaultError.unavailable
        }
        defer { sqlite3_close(db) }
        try exec(db, "PRAGMA journal_mode=WAL")
        try exec(db, "PRAGMA synchronous=NORMAL")
        try exec(db, "PRAGMA foreign_keys=ON")
        if create {
            try exec(db, """
                CREATE TABLE IF NOT EXISTS meta (
                    key TEXT PRIMARY KEY NOT NULL,
                    value TEXT NOT NULL
                )
                """)
            try exec(db, """
                CREATE TABLE IF NOT EXISTS items (
                    id TEXT PRIMARY KEY NOT NULL,
                    body BLOB NOT NULL
                )
                """)
        }
        return try body(db)
    }

    private func meta(_ db: OpaquePointer, _ key: String) throws -> String? {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT value FROM meta WHERE key = ?", -1, &statement, nil) == SQLITE_OK,
              let statement else { throw VaultError.unavailable }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_bind_text(statement, 1, key, -1, Self.sqliteTransient) == SQLITE_OK else {
            throw VaultError.unavailable
        }
        let step = sqlite3_step(statement)
        if step == SQLITE_DONE { return nil }
        guard step == SQLITE_ROW, let value = sqlite3_column_text(statement, 0) else { throw VaultError.invalidData }
        return String(cString: value)
    }

    private func setMeta(_ db: OpaquePointer, _ key: String, _ value: String) throws {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "INSERT INTO meta(key, value) VALUES(?, ?)", -1, &statement, nil) == SQLITE_OK,
              let statement else { throw VaultError.unavailable }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_bind_text(statement, 1, key, -1, Self.sqliteTransient) == SQLITE_OK,
              sqlite3_bind_text(statement, 2, value, -1, Self.sqliteTransient) == SQLITE_OK,
              sqlite3_step(statement) == SQLITE_DONE else { throw VaultError.unavailable }
    }

    private func query(_ db: OpaquePointer, _ sql: String, row: (OpaquePointer) throws -> Void) throws {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw VaultError.unavailable
        }
        defer { sqlite3_finalize(statement) }
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { return }
            guard step == SQLITE_ROW else { throw VaultError.unavailable }
            try row(statement)
        }
    }

    private func exec(_ db: OpaquePointer, _ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw VaultError.unavailable }
    }

    private func encode(_ value: [String]) throws -> String {
        String(decoding: try JSONEncoder().encode(value), as: UTF8.self)
    }

    private func decode<T: Decodable>(_ type: T.Type, from text: String) throws -> T {
        try JSONDecoder().decode(type, from: Data(text.utf8))
    }

    private func protectFiles() throws {
        var directory = file.deletingLastPathComponent()
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try directory.setResourceValues(values)
        for suffix in ["", "-wal", "-shm"] {
            let url = URL(fileURLWithPath: file.path + suffix)
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            var item = url
            var excluded = URLResourceValues()
            excluded.isExcludedFromBackup = true
            try item.setResourceValues(excluded)
            #if os(iOS)
            try FileManager.default.setAttributes(
                [.protectionKey: FileProtectionType.complete], ofItemAtPath: url.path
            )
            #endif
        }
    }
}
