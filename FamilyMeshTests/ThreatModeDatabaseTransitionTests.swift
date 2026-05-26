import Foundation
import SQLCipher
import XCTest

final class ThreatModeDatabaseTransitionTests: XCTestCase {
    private let keyHex = "00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff"

    func testHousecatIndoorOutdoorHousecatPreservesChatRows() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("FamilyMeshThreatModeTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let plainURL = dir.appendingPathComponent("chat.sqlite3")
        try createPlaintextChatDatabase(at: plainURL)
        XCTAssertEqual(try countMessages(at: plainURL, key: nil), 2)

        let encryptedURL = dir.appendingPathComponent("chat.encrypted.sqlite3")
        let passphrase = "x'\(keyHex)'"
        try exportDatabase(sourceURL: plainURL, sourceKey: nil, targetURL: encryptedURL, targetKey: passphrase)
        XCTAssertEqual(try countMessages(at: encryptedURL, key: passphrase), 2)

        let decryptedURL = dir.appendingPathComponent("chat.decrypted.sqlite3")
        try exportDatabase(sourceURL: encryptedURL, sourceKey: passphrase, targetURL: decryptedURL, targetKey: nil)
        XCTAssertEqual(try countMessages(at: decryptedURL, key: nil), 2)
    }

    private func createPlaintextChatDatabase(at url: URL) throws {
        let db = try openDatabase(at: url, key: nil)
        defer { sqlite3_close(db) }
        try exec(db, """
        PRAGMA journal_mode=WAL;
        CREATE TABLE chat_messages (
          row_id INTEGER PRIMARY KEY AUTOINCREMENT,
          identity_fingerprint TEXT NOT NULL,
          thread_id TEXT NOT NULL,
          message_id TEXT NOT NULL,
          at_ms INTEGER NOT NULL,
          entry_json TEXT NOT NULL,
          UNIQUE(identity_fingerprint, message_id)
        );
        INSERT INTO chat_messages (identity_fingerprint, thread_id, message_id, at_ms, entry_json)
        VALUES
          ('me', 'dm:one', 'm1', 1000, '{"id":"m1","text":"one"}'),
          ('me', 'dm:one', 'm2', 2000, '{"id":"m2","text":"two"}');
        PRAGMA wal_checkpoint(TRUNCATE);
        """)
    }

    private func exportDatabase(sourceURL: URL, sourceKey: String?, targetURL: URL, targetKey: String?) throws {
        try? FileManager.default.removeItem(at: targetURL)
        try? FileManager.default.removeItem(at: targetURL.deletingLastPathComponent().appendingPathComponent(targetURL.lastPathComponent + "-wal"))
        try? FileManager.default.removeItem(at: targetURL.deletingLastPathComponent().appendingPathComponent(targetURL.lastPathComponent + "-shm"))

        let db = try openDatabase(at: sourceURL, key: sourceKey)
        defer { sqlite3_close(db) }
        try exec(db, "PRAGMA wal_checkpoint(TRUNCATE);")
        let escapedTarget = targetURL.path.replacingOccurrences(of: "'", with: "''")
        let keyClause = targetKey ?? "''"
        try exec(db, "ATTACH DATABASE '\(escapedTarget)' AS fmtransition KEY \(keyClause);")
        do {
            try exec(db, "SELECT sqlcipher_export('fmtransition');")
            try exec(db, "DETACH DATABASE fmtransition;")
        } catch {
            _ = try? exec(db, "DETACH DATABASE fmtransition;")
            throw error
        }
    }

    private func countMessages(at url: URL, key: String?) throws -> Int {
        let db = try openDatabase(at: url, key: key)
        defer { sqlite3_close(db) }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM chat_messages;", -1, &stmt, nil) == SQLITE_OK else {
            throw sqliteError(db, "prepare count")
        }
        guard sqlite3_step(stmt) == SQLITE_ROW else {
            throw sqliteError(db, "step count")
        }
        return Int(sqlite3_column_int(stmt, 0))
    }

    private func openDatabase(at url: URL, key: String?) throws -> OpaquePointer {
        var db: OpaquePointer?
        guard sqlite3_open(url.path, &db) == SQLITE_OK, let opened = db else {
            if let db { sqlite3_close(db) }
            throw NSError(domain: "ThreatModeDatabaseTransitionTests", code: 1)
        }
        if let key {
            let raw = try rawSQLCipherKey(from: key)
            try raw.withUnsafeBytes { bytes in
                guard let base = bytes.baseAddress else {
                    throw NSError(domain: "ThreatModeDatabaseTransitionTests", code: 3)
                }
                sqlite3_key_v2(opened, nil, base, Int32(raw.count))
            }
        }
        guard sqlite3_exec(opened, "SELECT count(*) FROM sqlite_master;", nil, nil, nil) == SQLITE_OK else {
            let error = sqliteError(opened, "unlock")
            sqlite3_close(opened)
            throw error
        }
        return opened
    }

    private func exec(_ db: OpaquePointer, _ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
            throw sqliteError(db, sql)
        }
    }

    private func sqliteError(_ db: OpaquePointer, _ context: String) -> NSError {
        let message = sqlite3_errmsg(db).map { String(cString: $0) } ?? "unknown"
        return NSError(
            domain: "ThreatModeDatabaseTransitionTests",
            code: Int(sqlite3_errcode(db)),
            userInfo: [NSLocalizedDescriptionKey: "\(context): \(message)"]
        )
    }

    private func rawSQLCipherKey(from passphrase: String) throws -> Data {
        let trimmed = passphrase.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("x'"), trimmed.hasSuffix("'") else {
            throw NSError(domain: "ThreatModeDatabaseTransitionTests", code: 4)
        }
        let hex = String(trimmed.dropFirst(2).dropLast())
        guard hex.count == 64, hex.count % 2 == 0 else {
            throw NSError(domain: "ThreatModeDatabaseTransitionTests", code: 5)
        }
        var out = Data()
        out.reserveCapacity(hex.count / 2)
        var i = hex.startIndex
        while i < hex.endIndex {
            let j = hex.index(i, offsetBy: 2)
            guard let byte = UInt8(hex[i..<j], radix: 16) else {
                throw NSError(domain: "ThreatModeDatabaseTransitionTests", code: 6)
            }
            out.append(byte)
            i = j
        }
        return out
    }
}
