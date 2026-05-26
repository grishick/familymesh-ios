import Foundation
import SQLCipher

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/**
 * JSON sidecar I/O helper. In housecat (`enc == nil`) reads/writes are plain JSON. In
 * non-housecat modes the bytes are wrapped through `EncryptedFileStore` (AES-256-GCM with
 * `familymesh:v1:<purpose>` AAD). Mirrors `apps/android/.../data/SidecarIo.kt`.
 */
@inline(__always)
internal func readSidecarData(_ url: URL, _ enc: EncryptedFileStore?) -> Data? {
    if !FileManager.default.fileExists(atPath: url.path) { return nil }
    if let enc { return enc.read(url) }
    return try? Data(contentsOf: url)
}

@inline(__always)
internal func writeSidecarData(_ url: URL, _ enc: EncryptedFileStore?, _ data: Data) {
    let parent = url.deletingLastPathComponent()
    try? FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
    if let enc {
        try? enc.write(url, plaintext: data)
        return
    }
    try? data.write(to: url, options: .atomic)
}

final class GroupNamesStore: @unchecked Sendable {
    private let fileURL: URL
    private var enc: EncryptedFileStore?
    init(rootDir: URL, enc: EncryptedFileStore? = nil) {
        fileURL = rootDir.appendingPathComponent("group-names.json")
        self.enc = enc
    }

    func load() -> [String: String] {
        guard let data = readSidecarData(fileURL, enc),
              let o = try? JSONSerialization.jsonObject(with: data) as? [String: String]
        else { return [:] }
        return o
    }

    func save(_ map: [String: String]) {
        guard let data = try? JSONSerialization.data(withJSONObject: map, options: [.prettyPrinted, .sortedKeys])
        else { return }
        writeSidecarData(fileURL, enc, data)
    }
}

final class GroupAvatarsStore: @unchecked Sendable {
    private let fileURL: URL
    private var enc: EncryptedFileStore?
    init(rootDir: URL, enc: EncryptedFileStore? = nil) {
        fileURL = rootDir.appendingPathComponent("group-avatars.json")
        self.enc = enc
    }

    func load() -> [String: String] {
        guard let data = readSidecarData(fileURL, enc),
              let o = try? JSONSerialization.jsonObject(with: data) as? [String: String]
        else { return [:] }
        return o
    }

    func save(_ map: [String: String]) {
        guard let data = try? JSONSerialization.data(withJSONObject: map, options: [.prettyPrinted, .sortedKeys])
        else { return }
        writeSidecarData(fileURL, enc, data)
    }
}

final class LeftGroupsStore: @unchecked Sendable {
    private let fileURL: URL
    private var enc: EncryptedFileStore?
    init(rootDir: URL, enc: EncryptedFileStore? = nil) {
        fileURL = rootDir.appendingPathComponent("left-groups.json")
        self.enc = enc
    }

    func load() -> Set<String> {
        guard let data = readSidecarData(fileURL, enc),
              let arr = try? JSONSerialization.jsonObject(with: data) as? [String]
        else { return [] }
        return Set(arr)
    }

    func save(_ set: Set<String>) {
        let arr = Array(set).sorted()
        guard let data = try? JSONSerialization.data(withJSONObject: arr, options: [.prettyPrinted])
        else { return }
        writeSidecarData(fileURL, enc, data)
    }
}

struct PeerDisplayCache: Sendable {
    var names: [String: String] = [:]
    var avatars: [String: String] = [:]
}

final class PeerDisplayStore: @unchecked Sendable {
    private let fileURL: URL
    private var enc: EncryptedFileStore?
    init(rootDir: URL, enc: EncryptedFileStore? = nil) {
        fileURL = rootDir.appendingPathComponent("peer-display.json")
        self.enc = enc
    }

    func load() -> PeerDisplayCache {
        guard let data = readSidecarData(fileURL, enc),
              let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return PeerDisplayCache() }
        var names: [String: String] = [:]
        var avatars: [String: String] = [:]
        if let no = o["names"] as? [String: Any] {
            for (k, v) in no { if let s = v as? String { names[k] = s } }
        }
        if let ao = o["avatars"] as? [String: Any] {
            for (k, v) in ao { if let s = v as? String { avatars[k] = s } }
        }
        return PeerDisplayCache(names: names, avatars: avatars)
    }

    func save(_ model: PeerDisplayCache) {
        let o: [String: Any] = ["names": model.names, "avatars": model.avatars]
        guard let data = try? JSONSerialization.data(withJSONObject: o, options: [.prettyPrinted, .sortedKeys])
        else { return }
        writeSidecarData(fileURL, enc, data)
    }
}

/// DM thread id → `data:image/...;base64,...` background URL (local-only).
final class DmChatBackgroundsStore: @unchecked Sendable {
    private let fileURL: URL
    private var enc: EncryptedFileStore?
    init(rootDir: URL, enc: EncryptedFileStore? = nil) {
        fileURL = rootDir.appendingPathComponent("dm-chat-backgrounds.json")
        self.enc = enc
    }

    func load() -> [String: String] {
        guard let data = readSidecarData(fileURL, enc),
              let o = try? JSONSerialization.jsonObject(with: data) as? [String: String]
        else { return [:] }
        return o
    }

    func save(_ map: [String: String]) {
        guard let data = try? JSONSerialization.data(withJSONObject: map, options: [.prettyPrinted, .sortedKeys])
        else { return }
        writeSidecarData(fileURL, enc, data)
    }
}

final class ChatMessageStore: Sendable {
    private let fileURL: URL
    init(rootDir: URL) {
        fileURL = rootDir.appendingPathComponent("chat-messages.json")
    }

    func load(identityFingerprint: String) -> [[String: Any]] {
        guard let data = try? Data(contentsOf: fileURL),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (root["v"] as? Int) == 1,
              (root["identityFingerprint"] as? String) == identityFingerprint,
              let arr = root["messages"] as? [[String: Any]]
        else { return [] }
        return arr
    }

    func save(identityFingerprint: String, messages: [[String: Any]]) {
        let root: [String: Any] = [
            "v": 1,
            "identityFingerprint": identityFingerprint,
            "messages": messages,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted])
        else { return }
        let tmp = fileURL.deletingLastPathComponent().appendingPathComponent("chat-messages.json.tmp")
        try? data.write(to: tmp, options: .atomic)
        _ = try? FileManager.default.removeItem(at: fileURL)
        try? FileManager.default.moveItem(at: tmp, to: fileURL)
    }
}

final class ReadReceiptStore: @unchecked Sendable {
    private let fileURL: URL
    private var enc: EncryptedFileStore?
    init(rootDir: URL, enc: EncryptedFileStore? = nil) {
        fileURL = rootDir.appendingPathComponent("read-receipts.json")
        self.enc = enc
    }

    func load() -> [String: Int64] {
        guard let data = readSidecarData(fileURL, enc),
              let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return [:] }
        var out: [String: Int64] = [:]
        for (k, v) in o {
            if let i = v as? Int64 { out[k] = i; continue }
            if let n = v as? NSNumber { out[k] = n.int64Value; continue }
            if let i = v as? Int { out[k] = Int64(i); continue }
            if let d = v as? Double { out[k] = Int64(d); continue }
        }
        return out
    }

    func save(_ map: [String: Int64]) {
        let o: [String: Any] = map
        guard let data = try? JSONSerialization.data(withJSONObject: o, options: [.prettyPrinted, .sortedKeys])
        else { return }
        writeSidecarData(fileURL, enc, data)
    }
}

/// DM thread id → id of the latest **peer** message we already sent a read-receipt ingest for.
/// Prevents duplicate `/ingest` + relay APNs when SwiftUI re-runs `.task` (list/detail toggles, view recreation).
final class OutboundReadReceiptAckStore: @unchecked Sendable {
    private let fileURL: URL
    private var enc: EncryptedFileStore?
    init(rootDir: URL, enc: EncryptedFileStore? = nil) {
        fileURL = rootDir.appendingPathComponent("read-receipt-outbound-ack.json")
        self.enc = enc
    }

    func load() -> [String: String] {
        guard let data = readSidecarData(fileURL, enc),
              let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return [:] }
        var out: [String: String] = [:]
        for (k, v) in o {
            if let s = v as? String { out[k] = s }
        }
        return out
    }

    func save(_ map: [String: String]) {
        let o: [String: Any] = map
        guard let data = try? JSONSerialization.data(withJSONObject: o, options: [.prettyPrinted, .sortedKeys])
        else { return }
        writeSidecarData(fileURL, enc, data)
    }
}

/// `last-seen-threads.json` — thread id → last time user opened/read it (ms).
final class LastSeenThreadsStore: @unchecked Sendable {
    private let fileURL: URL
    private var enc: EncryptedFileStore?
    init(rootDir: URL, enc: EncryptedFileStore? = nil) {
        fileURL = rootDir.appendingPathComponent("last-seen-threads.json")
        self.enc = enc
    }

    func load() -> [String: Int64] {
        guard let data = readSidecarData(fileURL, enc),
              let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return [:] }
        var out: [String: Int64] = [:]
        for (k, v) in o {
            if let i = v as? Int64 { out[k] = i; continue }
            if let n = v as? NSNumber { out[k] = n.int64Value; continue }
            if let i = v as? Int { out[k] = Int64(i); continue }
            if let d = v as? Double { out[k] = Int64(d); continue }
        }
        return out
    }

    func save(_ map: [String: Int64]) {
        let o: [String: Any] = map
        guard let data = try? JSONSerialization.data(withJSONObject: o, options: [.prettyPrinted, .sortedKeys])
        else { return }
        writeSidecarData(fileURL, enc, data)
    }
}

struct ChatThreadSummary: Sendable, Equatable {
    var threadId: String
    var lastMessageAt: Int64
    var lastPreview: String
    /// Latest message time from someone other than self (unread dot; excludes own sends).
    var lastIncomingMessageAt: Int64
}

/// Scalable append-only chat store (SQLite) for paging + retention.
///
/// Stored values are plaintext `UiMessage` dicts (same shape as legacy chat-messages.json) so UI
/// codecs stay stable; storage is incremental and paged.
final class ChatSqliteStore: @unchecked Sendable {
    private let dbURL: URL
    private var db: OpaquePointer?
    private let lock = NSLock()
    /// SQLCipher passphrase in the form `x'<hex>'` (raw key blob), applied via
    /// `sqlite3_key_v2` immediately after `sqlite3_open` in non-housecat Threat Modes. `nil` →
    /// open as plaintext SQLite. See `docs/PLAN_THREAT_MODE_ENCRYPTED_STORAGE.md`.
    private var sqlcipherPassphrase: String?

    init(rootDir: URL, sqlcipherPassphrase: String? = nil) {
        dbURL = rootDir.appendingPathComponent("chat.sqlite3")
        self.sqlcipherPassphrase = sqlcipherPassphrase
        openIfNeeded()
        createSchemaIfNeeded()
        migrateLegacyJsonIfPresent(rootDir: rootDir)
    }

    /**
     * Run immediately before `transitionDatabase(oldPass: nil, …)` while still in housecat.
     * Ensures `chat.sqlite3` exists, `chat-messages.json` is imported, and WAL is truncated into
     * the main file so `sqlcipher_export` copies the full history.
     */
    func finalizePlaintextStateBeforeSqlcipherExport(rootDir: URL) {
        openIfNeeded()
        createSchemaIfNeeded()
        migrateLegacyJsonIfPresent(rootDir: rootDir)
        lock.lock()
        defer { lock.unlock() }
        if let db {
            /*
             * Threat Mode waits for `/sync` + `/history` work to quiesce before calling this.
             * With no app-owned readers active, TRUNCATE makes every committed page visible in
             * the main file before `sqlcipher_export()` and avoids replacing the DB while useful
             * data still lives only in a WAL sidecar.
             */
            sqlite3_exec(db, "PRAGMA wal_checkpoint(TRUNCATE);", nil, nil, nil)
        }
    }

    /// Close the current handle and re-open `chat.sqlite3` with a different passphrase (or
    /// plaintext when `passphrase` is `nil`). Called from `AppViewModel.transitionThreatMode`
    /// after wiping the on-disk DB so the next access creates / opens with the new key.
    func reopen(passphrase: String?) {
        lock.lock()
        if let db { sqlite3_close(db) }
        db = nil
        sqlcipherPassphrase = passphrase
        lock.unlock()
        openIfNeeded()
        createSchemaIfNeeded()
    }

    /// Close the SQLite handle (used before destructive transitions / wipes). Subsequent
    /// reads will lazily re-open via `openIfNeeded`.
    func close() {
        lock.lock(); defer { lock.unlock() }
        if let db { sqlite3_close(db) }
        db = nil
    }

    /**
     * Lossless re-key (or encryption / decryption) of `chat.sqlite3`. Encrypt / re-key paths use
     * SQLCipher's `sqlcipher_export()` into `chat.sqlite3.transition.tmp`, then atomic-rename over
     * the original. Decrypting to housecat uses the same export path with an empty target key.
     *
     * - `oldPass == nil && newPass == nil`: no-op (housecat → housecat).
     * - `oldPass == nil`: source is plaintext, target is SQLCipher-encrypted with `newPass`.
     * - `newPass == nil`: source is SQLCipher-encrypted, target is plaintext.
     * - both non-nil: re-key SQLCipher DB to `newPass`.
     *
     * Both passphrases are expected in `x'<hex>'` blob-literal form. Caller must hold no
     * outstanding handles to the DB; we close internally before the export run.
     */
    func transitionDatabase(oldPass: String?, newPass: String?) throws {
        lock.lock(); defer { lock.unlock() }
        if oldPass == nil && newPass == nil { return }
        let fm = FileManager.default
        guard fm.fileExists(atPath: dbURL.path) else {
            if let db { sqlite3_close(db) }
            db = nil
            return
        }
        if let db { sqlite3_close(db) }
        db = nil

        let tmpURL = dbURL.deletingLastPathComponent().appendingPathComponent("chat.sqlite3.transition.tmp")
        let tmpWal = dbURL.deletingLastPathComponent().appendingPathComponent("chat.sqlite3.transition.tmp-wal")
        let tmpShm = dbURL.deletingLastPathComponent().appendingPathComponent("chat.sqlite3.transition.tmp-shm")
        try? fm.removeItem(at: tmpURL)
        try? fm.removeItem(at: tmpWal)
        try? fm.removeItem(at: tmpShm)

        var srcPtr: OpaquePointer?
        guard sqlite3_open(dbURL.path, &srcPtr) == SQLITE_OK, let src = srcPtr else {
            if let p = srcPtr { sqlite3_close(p) }
            throw NSError(domain: "ChatSqliteStore", code: -10, userInfo: [NSLocalizedDescriptionKey: "Failed to open chat.sqlite3 for transition"])
        }
        sqlite3_busy_timeout(src, 5000)
        var srcOpen = true
        defer { if srcOpen { sqlite3_close(src) } }
        if let oldPass {
            try Self.applySQLCipherKey(src, passphrase: oldPass)
        }
        // The app waits for its own SQLite work to quiesce before migration; force all WAL pages
        // into the main DB before export so history cannot disappear during the atomic replace.
        sqlite3_exec(src, "PRAGMA wal_checkpoint(TRUNCATE);", nil, nil, nil)
        // Touch the schema to make sure the key works before we run the export.
        if sqlite3_exec(src, "SELECT count(*) FROM sqlite_master;", nil, nil, nil) != SQLITE_OK {
            throw NSError(domain: "ChatSqliteStore", code: -11, userInfo: [NSLocalizedDescriptionKey: "Old SQLCipher key did not unlock chat.sqlite3"])
        }
        let sourceMessageCount = Self.countMessages(db: src)

        let attachKeyClause: String = newPass ?? "''"
        let attachPath = tmpURL.path.replacingOccurrences(of: "'", with: "''")
        let attachSQL = "ATTACH DATABASE '\(attachPath)' AS fmtransition KEY \(attachKeyClause);"
        if sqlite3_exec(src, attachSQL, nil, nil, nil) != SQLITE_OK {
            let msg = sqlite3_errmsg(src).map { String(cString: $0) } ?? "?"
            throw NSError(domain: "ChatSqliteStore", code: -12, userInfo: [NSLocalizedDescriptionKey: "ATTACH for transition failed: \(msg)"])
        }
        // Force the destination to NOT use WAL during the export to ensure a single-file result.
        sqlite3_exec(src, "PRAGMA fmtransition.journal_mode = DELETE;", nil, nil, nil)

        if sqlite3_exec(src, "SELECT sqlcipher_export('fmtransition');", nil, nil, nil) != SQLITE_OK {
            let msg = sqlite3_errmsg(src).map { String(cString: $0) } ?? "?"
            sqlite3_exec(src, "DETACH DATABASE fmtransition;", nil, nil, nil)
            throw NSError(domain: "ChatSqliteStore", code: -13, userInfo: [NSLocalizedDescriptionKey: "sqlcipher_export failed: \(msg)"])
        }
        sqlite3_exec(src, "DETACH DATABASE fmtransition;", nil, nil, nil)
        sqlite3_close(src)
        srcOpen = false

        let exportedMessageCount = try Self.countMessages(url: tmpURL, passphrase: newPass)
        if exportedMessageCount < sourceMessageCount {
            throw NSError(
                domain: "ChatSqliteStore",
                code: -16,
                userInfo: [NSLocalizedDescriptionKey: "SQLCipher export lost messages: source=\(sourceMessageCount) exported=\(exportedMessageCount)"]
            )
        }

        // Move the rebuilt DB over the old one. Best-effort cleanup of -wal / -shm.
        let origWal = dbURL.deletingLastPathComponent().appendingPathComponent(dbURL.lastPathComponent + "-wal")
        let origShm = dbURL.deletingLastPathComponent().appendingPathComponent(dbURL.lastPathComponent + "-shm")
        try? fm.removeItem(at: origWal)
        try? fm.removeItem(at: origShm)
        try? fm.removeItem(at: dbURL)
        try fm.moveItem(at: tmpURL, to: dbURL)
        try? fm.removeItem(at: tmpWal)
        try? fm.removeItem(at: tmpShm)

        sqlcipherPassphrase = newPass
    }

    deinit {
        lock.lock()
        defer { lock.unlock() }
        if let db { sqlite3_close(db) }
        db = nil
    }

    private func openIfNeeded() {
        lock.lock()
        defer { lock.unlock() }
        if db != nil { return }
        var ptr: OpaquePointer?
        _ = sqlite3_open(dbURL.path, &ptr)
        db = ptr
        if let db {
            sqlite3_busy_timeout(db, 5000)
            if let passphrase = sqlcipherPassphrase {
                /*
                 * `sqlite3_key_v2` must run before any other statement. The stored passphrase is
                 * the SQL literal form `x'<hex>'` because ATTACH DATABASE needs that syntax during
                 * `sqlcipher_export()`, but the C API does not parse SQL literals. Decode it and
                 * pass the underlying 32 raw key bytes so reopened DBs use the same key they were
                 * exported with.
                 */
                try? Self.applySQLCipherKey(db, passphrase: passphrase)
            }
            sqlite3_exec(db, "PRAGMA journal_mode=WAL;", nil, nil, nil)
            sqlite3_exec(db, "PRAGMA foreign_keys=ON;", nil, nil, nil)
        }
    }

    private func createSchemaIfNeeded() {
        lock.lock()
        defer { lock.unlock() }
        guard let db else { return }
        let sql = """
        CREATE TABLE IF NOT EXISTS chat_messages (
          row_id INTEGER PRIMARY KEY AUTOINCREMENT,
          identity_fingerprint TEXT NOT NULL,
          thread_id TEXT NOT NULL,
          message_id TEXT NOT NULL,
          at_ms INTEGER NOT NULL,
          entry_json TEXT NOT NULL,
          UNIQUE(identity_fingerprint, message_id)
        );
        CREATE INDEX IF NOT EXISTS idx_chat_messages_thread_at
          ON chat_messages (identity_fingerprint, thread_id, at_ms DESC, row_id DESC);
        CREATE TABLE IF NOT EXISTS chat_threads (
          identity_fingerprint TEXT NOT NULL,
          thread_id TEXT NOT NULL,
          last_message_at_ms INTEGER NOT NULL DEFAULT 0,
          last_message_id TEXT,
          last_preview TEXT NOT NULL DEFAULT '',
          updated_at_ms INTEGER NOT NULL DEFAULT 0,
          last_incoming_at_ms INTEGER NOT NULL DEFAULT 0,
          PRIMARY KEY(identity_fingerprint, thread_id)
        );
        CREATE INDEX IF NOT EXISTS idx_chat_threads_identity_updated
          ON chat_threads (identity_fingerprint, updated_at_ms DESC);
        CREATE TABLE IF NOT EXISTS chat_prune_state (
          identity_fingerprint TEXT PRIMARY KEY,
          last_pruned_at_ms INTEGER NOT NULL DEFAULT 0
        );
        """
        sqlite3_exec(db, sql, nil, nil, nil)
        ensureLastIncomingColumnIfNeeded(db: db)
    }

    private static func applySQLCipherKey(_ db: OpaquePointer, passphrase: String) throws {
        let raw = try rawSQLCipherKey(from: passphrase)
        try raw.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else {
                throw NSError(domain: "ChatSqliteStore", code: -17, userInfo: [NSLocalizedDescriptionKey: "Empty SQLCipher key"])
            }
            sqlite3_key_v2(db, nil, base, Int32(raw.count))
        }
    }

    private static func countMessages(url: URL, passphrase: String?) throws -> Int {
        var ptr: OpaquePointer?
        guard sqlite3_open(url.path, &ptr) == SQLITE_OK, let db = ptr else {
            if let ptr { sqlite3_close(ptr) }
            throw NSError(domain: "ChatSqliteStore", code: -21, userInfo: [NSLocalizedDescriptionKey: "Failed to open exported chat database"])
        }
        defer { sqlite3_close(db) }
        if let passphrase {
            try applySQLCipherKey(db, passphrase: passphrase)
        }
        if sqlite3_exec(db, "SELECT count(*) FROM sqlite_master;", nil, nil, nil) != SQLITE_OK {
            let msg = sqlite3_errmsg(db).map { String(cString: $0) } ?? "?"
            throw NSError(domain: "ChatSqliteStore", code: -22, userInfo: [NSLocalizedDescriptionKey: "Exported chat database did not unlock: \(msg)"])
        }
        return countMessages(db: db)
    }

    private static func countMessages(db: OpaquePointer) -> Int {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM chat_messages;", -1, &stmt, nil) == SQLITE_OK else {
            return 0
        }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return 0 }
        return Int(sqlite3_column_int(stmt, 0))
    }

    private static func rawSQLCipherKey(from passphrase: String) throws -> Data {
        let trimmed = passphrase.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("x'"), trimmed.hasSuffix("'") else {
            throw NSError(domain: "ChatSqliteStore", code: -18, userInfo: [NSLocalizedDescriptionKey: "SQLCipher key must be x'<hex>'"])
        }
        let hex = String(trimmed.dropFirst(2).dropLast())
        guard hex.count == 64, hex.count % 2 == 0 else {
            throw NSError(domain: "ChatSqliteStore", code: -19, userInfo: [NSLocalizedDescriptionKey: "SQLCipher raw key must be 32 bytes"])
        }
        var out = Data()
        out.reserveCapacity(hex.count / 2)
        var i = hex.startIndex
        while i < hex.endIndex {
            let j = hex.index(i, offsetBy: 2)
            guard let b = UInt8(hex[i..<j], radix: 16) else {
                throw NSError(domain: "ChatSqliteStore", code: -20, userInfo: [NSLocalizedDescriptionKey: "SQLCipher key contains non-hex bytes"])
            }
            out.append(b)
            i = j
        }
        return out
    }

    /// Migrates older DBs that lack `last_incoming_at_ms` (for unread dots without counting own sends).
    private func ensureLastIncomingColumnIfNeeded(db: OpaquePointer?) {
        guard let db else { return }
        var need = true
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        if sqlite3_prepare_v2(db, "PRAGMA table_info(chat_threads);", -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let c = sqlite3_column_text(stmt, 1), String(cString: c) == "last_incoming_at_ms" {
                    need = false
                    break
                }
            }
        }
        guard need else { return }
        sqlite3_exec(db, "ALTER TABLE chat_threads ADD COLUMN last_incoming_at_ms INTEGER NOT NULL DEFAULT 0;", nil, nil, nil)
        /* Backfill from stored messages (one-time). Caller holds [lock]. */
        var idStmt: OpaquePointer?
        defer { sqlite3_finalize(idStmt) }
        if sqlite3_prepare_v2(
            db,
            "SELECT DISTINCT identity_fingerprint FROM chat_messages;",
            -1,
            &idStmt,
            nil
        ) != SQLITE_OK { return }
        while sqlite3_step(idStmt) == SQLITE_ROW {
            guard let c = sqlite3_column_text(idStmt, 0) else { continue }
            let ident = String(cString: c)
            recomputeLastIncomingForIdentity(identityFingerprint: ident)
        }
    }

    /// Recompute `last_incoming_at_ms` for all threads for one identity from `chat_messages`.
    private func recomputeLastIncomingForIdentity(identityFingerprint: String) {
        guard let db else { return }
        var rowStmt: OpaquePointer?
        defer { sqlite3_finalize(rowStmt) }
        let q = """
        SELECT thread_id, at_ms, entry_json
        FROM chat_messages
        WHERE identity_fingerprint = ?
        """
        if sqlite3_prepare_v2(db, q, -1, &rowStmt, nil) != SQLITE_OK { return }
        sqlite3_bind_text(rowStmt, 1, identityFingerprint, -1, SQLITE_TRANSIENT)

        var byThread: [String: Int64] = [:]
        while sqlite3_step(rowStmt) == SQLITE_ROW {
            guard let t = sqlite3_column_text(rowStmt, 0) else { continue }
            let tid = String(cString: t)
            let at = sqlite3_column_int64(rowStmt, 1)
            guard let jc = sqlite3_column_text(rowStmt, 2),
                  let obj = try? JSONSerialization.jsonObject(with: Data(String(cString: jc).utf8)) as? [String: Any],
                  obj["reactionEvent"] == nil,
                  obj["systemEvent"] == nil
            else { continue }
            let sender = ((obj["sender"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !sender.isEmpty && sender != identityFingerprint && at > (byThread[tid] ?? 0) {
                byThread[tid] = at
            }
        }
        for (tid, inc) in byThread {
            var up: OpaquePointer?
            defer { sqlite3_finalize(up) }
            let u = """
            UPDATE chat_threads
            SET last_incoming_at_ms = ?
            WHERE identity_fingerprint = ? AND thread_id = ?;
            """
            if sqlite3_prepare_v2(db, u, -1, &up, nil) != SQLITE_OK { continue }
            sqlite3_bind_int64(up, 1, inc)
            sqlite3_bind_text(up, 2, identityFingerprint, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(up, 3, tid, -1, SQLITE_TRANSIENT)
            _ = sqlite3_step(up)
        }
    }

    private func migrateLegacyJsonIfPresent(rootDir: URL) {
        let legacyURL = rootDir.appendingPathComponent("chat-messages.json")
        guard let data = try? Data(contentsOf: legacyURL),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (root["v"] as? Int) == 1,
              let identity = root["identityFingerprint"] as? String,
              let arr = root["messages"] as? [[String: Any]]
        else { return }

        let fp = identity.trimmingCharacters(in: .whitespacesAndNewlines)
        if fp.isEmpty { return }

        // If DB already has rows for this identity, treat as migrated and delete legacy file.
        if messageCount(identityFingerprint: fp) > 0 {
            try? FileManager.default.removeItem(at: legacyURL)
            return
        }
        upsert(identityFingerprint: fp, messages: arr)
        try? FileManager.default.removeItem(at: legacyURL)
    }

    private func messageCount(identityFingerprint: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        guard let db else { return 0 }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        if sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM chat_messages WHERE identity_fingerprint = ?;", -1, &stmt, nil) != SQLITE_OK {
            return 0
        }
        sqlite3_bind_text(stmt, 1, identityFingerprint, -1, SQLITE_TRANSIENT)
        if sqlite3_step(stmt) == SQLITE_ROW {
            return Int(sqlite3_column_int(stmt, 0))
        }
        return 0
    }

    func hasAnyMessages(identityFingerprint: String) -> Bool {
        messageCount(identityFingerprint: identityFingerprint) > 0
    }

    func listThreads(identityFingerprint: String, limit: Int = 1000) -> [ChatThreadSummary] {
        lock.lock()
        defer { lock.unlock() }
        guard let db else { return [] }
        let lim = max(1, min(5000, limit))
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        let sql = """
        SELECT thread_id, last_message_at_ms, last_preview, last_incoming_at_ms
        FROM chat_threads
        WHERE identity_fingerprint = ?
        ORDER BY updated_at_ms DESC
        LIMIT ?;
        """
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) != SQLITE_OK { return [] }
        sqlite3_bind_text(stmt, 1, identityFingerprint, -1, SQLITE_TRANSIENT)
        sqlite3_bind_int(stmt, 2, Int32(lim))
        var out: [ChatThreadSummary] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let tid = String(cString: sqlite3_column_text(stmt, 0))
            let at = Int64(sqlite3_column_int64(stmt, 1))
            let prev = sqlite3_column_text(stmt, 2).map { String(cString: $0) } ?? ""
            let inc = Int64(sqlite3_column_int64(stmt, 3))
            out.append(ChatThreadSummary(threadId: tid, lastMessageAt: at, lastPreview: prev, lastIncomingMessageAt: inc))
        }
        return out
    }

    func loadPage(
        identityFingerprint: String,
        threadId: String,
        beforeAtMs: Int64? = nil,
        limit: Int = 50
    ) -> [[String: Any]] {
        lock.lock()
        defer { lock.unlock() }
        guard let db else { return [] }
        let lim = max(1, min(200, limit))
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        let sql: String
        if let _ = beforeAtMs {
            sql = """
            SELECT entry_json
            FROM chat_messages
            WHERE identity_fingerprint = ?
              AND thread_id = ?
              AND at_ms < ?
            ORDER BY at_ms DESC, row_id DESC
            LIMIT ?;
            """
        } else {
            sql = """
            SELECT entry_json
            FROM chat_messages
            WHERE identity_fingerprint = ?
              AND thread_id = ?
            ORDER BY at_ms DESC, row_id DESC
            LIMIT ?;
            """
        }
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) != SQLITE_OK { return [] }
        sqlite3_bind_text(stmt, 1, identityFingerprint, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, threadId, -1, SQLITE_TRANSIENT)
        if let beforeAtMs {
            sqlite3_bind_int64(stmt, 3, beforeAtMs)
            sqlite3_bind_int(stmt, 4, Int32(lim))
        } else {
            sqlite3_bind_int(stmt, 3, Int32(lim))
        }
        var out: [[String: Any]] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let c = sqlite3_column_text(stmt, 0) else { continue }
            let s = String(cString: c)
            guard let data = s.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { continue }
            // Reactions are folded onto their target message rows; any reaction-carrier rows should never render.
            if obj["reactionEvent"] != nil { continue }
            out.append(obj)
        }
        return out
    }

    func getMessageById(identityFingerprint: String, messageId: String) -> [String: Any]? {
        lock.lock()
        defer { lock.unlock() }
        guard let db else { return nil }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        let sql = """
        SELECT entry_json
        FROM chat_messages
        WHERE identity_fingerprint = ?
          AND message_id = ?
        LIMIT 1;
        """
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) != SQLITE_OK { return nil }
        sqlite3_bind_text(stmt, 1, identityFingerprint, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, messageId, -1, SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        guard let c = sqlite3_column_text(stmt, 0) else { return nil }
        let s = String(cString: c)
        guard let data = s.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        return obj
    }

    /// All rows in a thread, oldest-first, for merge-before-write. Skips `reactionEvent` carrier rows.
    func loadEntireThread(identityFingerprint: String, threadId: String) -> [[String: Any]] {
        lock.lock()
        defer { lock.unlock() }
        guard let db else { return [] }
        let sql = """
        SELECT entry_json
        FROM chat_messages
        WHERE identity_fingerprint = ?
          AND thread_id = ?
        ORDER BY at_ms ASC, row_id ASC
        LIMIT 20000;
        """
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) != SQLITE_OK { return [] }
        sqlite3_bind_text(stmt, 1, identityFingerprint, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, threadId, -1, SQLITE_TRANSIENT)
        var out: [[String: Any]] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let c = sqlite3_column_text(stmt, 0) else { continue }
            let s = String(cString: c)
            guard let data = s.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { continue }
            if obj["reactionEvent"] != nil { continue }
            out.append(obj)
        }
        return out
    }

    /// Replaces a thread: deletes prior rows, then writes merged messages (reactions live on targets).
    func replaceThread(identityFingerprint: String, threadId: String, messages: [[String: Any]]) {
        if messages.isEmpty { return }
        lock.lock()
        defer { lock.unlock() }
        guard let db else { return }
        sqlite3_exec(db, "BEGIN;", nil, nil, nil)
        defer { sqlite3_exec(db, "COMMIT;", nil, nil, nil) }

        var del: OpaquePointer?
        if sqlite3_prepare_v2(
            db,
            "DELETE FROM chat_messages WHERE identity_fingerprint = ? AND thread_id = ?;",
            -1,
            &del,
            nil
        ) == SQLITE_OK {
            sqlite3_bind_text(del, 1, identityFingerprint, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(del, 2, threadId, -1, SQLITE_TRANSIENT)
            _ = sqlite3_step(del)
        }
        sqlite3_finalize(del)
        var delT: OpaquePointer?
        if sqlite3_prepare_v2(
            db,
            "DELETE FROM chat_threads WHERE identity_fingerprint = ? AND thread_id = ?;",
            -1,
            &delT,
            nil
        ) == SQLITE_OK {
            sqlite3_bind_text(delT, 1, identityFingerprint, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(delT, 2, threadId, -1, SQLITE_TRANSIENT)
            _ = sqlite3_step(delT)
        }
        sqlite3_finalize(delT)
        upsert(identityFingerprint: identityFingerprint, messages: messages)
    }

    /// Deletes all local history for a thread (used when a group is deleted or the user is removed).
    func deleteThread(identityFingerprint: String, threadId: String) {
        lock.lock()
        defer { lock.unlock() }
        guard let db else { return }
        sqlite3_exec(db, "BEGIN;", nil, nil, nil)
        defer { sqlite3_exec(db, "COMMIT;", nil, nil, nil) }

        var del: OpaquePointer?
        if sqlite3_prepare_v2(
            db,
            "DELETE FROM chat_messages WHERE identity_fingerprint = ? AND thread_id = ?;",
            -1,
            &del,
            nil
        ) == SQLITE_OK {
            sqlite3_bind_text(del, 1, identityFingerprint, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(del, 2, threadId, -1, SQLITE_TRANSIENT)
            _ = sqlite3_step(del)
        }
        sqlite3_finalize(del)

        var delT: OpaquePointer?
        if sqlite3_prepare_v2(
            db,
            "DELETE FROM chat_threads WHERE identity_fingerprint = ? AND thread_id = ?;",
            -1,
            &delT,
            nil
        ) == SQLITE_OK {
            sqlite3_bind_text(delT, 1, identityFingerprint, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(delT, 2, threadId, -1, SQLITE_TRANSIENT)
            _ = sqlite3_step(delT)
        }
        sqlite3_finalize(delT)
    }

    func upsert(identityFingerprint: String, messages: [[String: Any]]) {
        guard !messages.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        guard let db else { return }
        sqlite3_exec(db, "BEGIN;", nil, nil, nil)
        defer { sqlite3_exec(db, "COMMIT;", nil, nil, nil) }

        let insSql = """
        INSERT INTO chat_messages
          (identity_fingerprint, thread_id, message_id, at_ms, entry_json)
        VALUES (?, ?, ?, ?, ?)
        ON CONFLICT(identity_fingerprint, message_id) DO UPDATE SET
          thread_id = excluded.thread_id,
          at_ms = excluded.at_ms,
          entry_json = excluded.entry_json;
        """
        let threadSql = """
        INSERT INTO chat_threads
          (identity_fingerprint, thread_id, last_message_at_ms, last_message_id, last_preview, updated_at_ms, last_incoming_at_ms)
        VALUES (?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(identity_fingerprint, thread_id) DO UPDATE SET
          last_message_at_ms = CASE
            WHEN excluded.last_message_at_ms >= chat_threads.last_message_at_ms THEN excluded.last_message_at_ms
            ELSE chat_threads.last_message_at_ms
          END,
          last_message_id = CASE
            WHEN excluded.last_message_at_ms >= chat_threads.last_message_at_ms THEN excluded.last_message_id
            ELSE chat_threads.last_message_id
          END,
          last_preview = CASE
            WHEN excluded.last_message_at_ms >= chat_threads.last_message_at_ms THEN excluded.last_preview
            ELSE chat_threads.last_preview
          END,
          updated_at_ms = MAX(chat_threads.updated_at_ms, excluded.updated_at_ms),
          last_incoming_at_ms = MAX(COALESCE(chat_threads.last_incoming_at_ms, 0), COALESCE(excluded.last_incoming_at_ms, 0));
        """
        var insStmt: OpaquePointer?
        var threadStmt: OpaquePointer?
        defer {
            sqlite3_finalize(insStmt)
            sqlite3_finalize(threadStmt)
        }
        if sqlite3_prepare_v2(db, insSql, -1, &insStmt, nil) != SQLITE_OK { return }
        if sqlite3_prepare_v2(db, threadSql, -1, &threadStmt, nil) != SQLITE_OK { return }

        let now = Int64(Date().timeIntervalSince1970 * 1000)
        for m in messages {
            guard let id = m["id"] as? String,
                  let channelId = m["channelId"] as? String
            else { continue }
            let at: Int64 =
                if let x = m["at"] as? Int64 { x }
                else if let i = m["at"] as? Int { Int64(i) }
                else { 0 }
            if id.isEmpty || channelId.isEmpty || at <= 0 { continue }

            guard let data = try? JSONSerialization.data(withJSONObject: m, options: []),
                  let json = String(data: data, encoding: .utf8)
            else { continue }

            sqlite3_reset(insStmt)
            sqlite3_clear_bindings(insStmt)
            sqlite3_bind_text(insStmt, 1, identityFingerprint, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(insStmt, 2, channelId, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(insStmt, 3, id, -1, SQLITE_TRANSIENT)
            sqlite3_bind_int64(insStmt, 4, at)
            sqlite3_bind_text(insStmt, 5, json, -1, SQLITE_TRANSIENT)
            _ = sqlite3_step(insStmt)

            let isReaction = m["reactionEvent"] != nil
            let isSystem = m["systemEvent"] != nil
            let text = (m["text"] as? String) ?? ""
            let preview = (isReaction || isSystem) ? "" : String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(220))
            let senderFp = (m["sender"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let incomingCand: Int64 =
                (!isReaction && !isSystem && !senderFp.isEmpty && senderFp != identityFingerprint) ? at : 0

            sqlite3_reset(threadStmt)
            sqlite3_clear_bindings(threadStmt)
            sqlite3_bind_text(threadStmt, 1, identityFingerprint, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(threadStmt, 2, channelId, -1, SQLITE_TRANSIENT)
            sqlite3_bind_int64(threadStmt, 3, at)
            sqlite3_bind_text(threadStmt, 4, id, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(threadStmt, 5, preview, -1, SQLITE_TRANSIENT)
            sqlite3_bind_int64(threadStmt, 6, now)
            sqlite3_bind_int64(threadStmt, 7, incomingCand)
            _ = sqlite3_step(threadStmt)
        }
    }

    func pruneIfDue(identityFingerprint: String, retentionDays: Int) {
        let days = max(0, min(3650, retentionDays))
        guard days > 0 else { return }
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let dayMs: Int64 = 24 * 60 * 60 * 1000
        lock.lock()
        defer { lock.unlock() }
        guard let db else { return }

        var sel: OpaquePointer?
        defer { sqlite3_finalize(sel) }
        if sqlite3_prepare_v2(db, "SELECT last_pruned_at_ms FROM chat_prune_state WHERE identity_fingerprint = ?;", -1, &sel, nil) != SQLITE_OK {
            return
        }
        sqlite3_bind_text(sel, 1, identityFingerprint, -1, SQLITE_TRANSIENT)
        var last: Int64 = 0
        if sqlite3_step(sel) == SQLITE_ROW {
            last = sqlite3_column_int64(sel, 0)
        }
        if now - last < dayMs { return }

        let cutoff = now - Int64(days) * dayMs
        sqlite3_exec(db, "BEGIN;", nil, nil, nil)
        defer { sqlite3_exec(db, "COMMIT;", nil, nil, nil) }

        var del: OpaquePointer?
        defer { sqlite3_finalize(del) }
        if sqlite3_prepare_v2(db, "DELETE FROM chat_messages WHERE identity_fingerprint = ? AND at_ms < ?;", -1, &del, nil) == SQLITE_OK {
            sqlite3_bind_text(del, 1, identityFingerprint, -1, SQLITE_TRANSIENT)
            sqlite3_bind_int64(del, 2, cutoff)
            _ = sqlite3_step(del)
        }
        var up: OpaquePointer?
        defer { sqlite3_finalize(up) }
        let upSql = """
        INSERT INTO chat_prune_state (identity_fingerprint, last_pruned_at_ms)
        VALUES (?, ?)
        ON CONFLICT(identity_fingerprint) DO UPDATE SET last_pruned_at_ms = excluded.last_pruned_at_ms;
        """
        if sqlite3_prepare_v2(db, upSql, -1, &up, nil) == SQLITE_OK {
            sqlite3_bind_text(up, 1, identityFingerprint, -1, SQLITE_TRANSIENT)
            sqlite3_bind_int64(up, 2, now)
            _ = sqlite3_step(up)
        }
    }
}

/// Cursor for relay `GET /history` paging (sqlite row id), per identity fingerprint.
final class RelayHistoryCursorStore: @unchecked Sendable {
    private let fileURL: URL
    private var enc: EncryptedFileStore?

    init(rootDir: URL, enc: EncryptedFileStore? = nil) {
        fileURL = rootDir.appendingPathComponent("relay-history-cursor.json")
        self.enc = enc
    }

    func load(identityFingerprint: String) -> Int64 {
        guard let data = readSidecarData(fileURL, enc),
              let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let v = o["v"] as? Int, v == 1,
              let fp = o["identityFingerprint"] as? String, fp == identityFingerprint
        else { return 0 }
        let a = o["afterRowId"]
        if let x = a as? Int64 { return x }
        if let i = a as? Int { return Int64(i) }
        if let d = a as? Double { return Int64(d) }
        if let n = a as? NSNumber { return n.int64Value }
        return 0
    }

    func save(identityFingerprint: String, afterRowId: Int64) {
        let o: [String: Any] = ["v": 1, "identityFingerprint": identityFingerprint, "afterRowId": afterRowId]
        guard let data = try? JSONSerialization.data(withJSONObject: o) else { return }
        writeSidecarData(fileURL, enc, data)
    }
}

// MARK: - Re-pointing sidecar EFS after Threat Mode transitions
//
// Each sidecar caches its `EncryptedFileStore` at construction (built from the boot Master
// Key when one was available, otherwise `nil` for housecat / locked-feral). After a Settings
// → Threat Mode transition the active subkey may change (or become `nil`), and `AppViewModel`
// calls `setEnc(_:)` on every store so the next read/write picks up the new key without
// needing to recreate the AppViewModel.

extension GroupNamesStore {
    func setEnc(_ enc: EncryptedFileStore?) { self.enc = enc }
}

extension LeftGroupsStore {
    func setEnc(_ enc: EncryptedFileStore?) { self.enc = enc }
}

extension PeerDisplayStore {
    func setEnc(_ enc: EncryptedFileStore?) { self.enc = enc }
}

extension DmChatBackgroundsStore {
    func setEnc(_ enc: EncryptedFileStore?) { self.enc = enc }
}

extension ReadReceiptStore {
    func setEnc(_ enc: EncryptedFileStore?) { self.enc = enc }
}

extension OutboundReadReceiptAckStore {
    func setEnc(_ enc: EncryptedFileStore?) { self.enc = enc }
}

extension LastSeenThreadsStore {
    func setEnc(_ enc: EncryptedFileStore?) { self.enc = enc }
}

extension RelayHistoryCursorStore {
    func setEnc(_ enc: EncryptedFileStore?) { self.enc = enc }
}

/// Manages attachment blobs on the file system to keep them out of the SQLite database.
///
/// Layout: `<rootDir>/attachments/<messageId>.blob`
///
/// In non-Housecat modes, files are encrypted using `EncryptedFileStore` with the
/// `attachments` AAD purpose.
final class AttachmentFileSystemStore: Sendable {
    private let rootDir: URL
    private let attachmentsDir: URL
    private let purpose = "attachments"
    private let lock = NSLock()
    
    /// Guarded by `lock`. `nonisolated(unsafe)` for Swift 6 manual synchronization.
    nonisolated(unsafe) private var currentEnc: EncryptedFileStore?

    init(rootDir: URL) {
        self.rootDir = rootDir
        self.attachmentsDir = rootDir.appendingPathComponent("attachments")
        try? FileManager.default.createDirectory(at: attachmentsDir, withIntermediateDirectories: true)
    }

    func setEnc(_ enc: EncryptedFileStore?) {
        lock.lock()
        defer { lock.unlock() }
        currentEnc = enc
    }

    func save(messageId: String, data: Data) throws {
        let url = fileURL(messageId: messageId)
        
        lock.lock()
        let enc = currentEnc
        lock.unlock()

        if let enc {
            try enc.write(url, plaintext: data)
        } else {
            try data.write(to: url, options: .atomic)
        }
    }

    func load(messageId: String) -> Data? {
        let url = fileURL(messageId: messageId)
        
        lock.lock()
        let enc = currentEnc
        lock.unlock()

        if let enc {
            return enc.read(url)
        } else {
            return try? Data(contentsOf: url)
        }
    }

    func delete(messageId: String) {
        let url = fileURL(messageId: messageId)
        try? FileManager.default.removeItem(at: url)
    }
    
    func deleteAll() {
        try? FileManager.default.removeItem(at: attachmentsDir)
        try? FileManager.default.createDirectory(at: attachmentsDir, withIntermediateDirectories: true)
    }

    private func fileURL(messageId: String) -> URL {
        attachmentsDir.appendingPathComponent("\(messageId).blob")
    }
    
    /// Used by `SidecarTransition` to migrate all attachments.
    func listAllFiles() -> [URL] {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: attachmentsDir, includingPropertiesForKeys: nil) else {
            return []
        }
        return files.filter { $0.pathExtension == "blob" }
    }
}
