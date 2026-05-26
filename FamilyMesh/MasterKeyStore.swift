import Foundation
import CryptoKit
import Security
import CommonCrypto

/// Holds the 32-byte Master Key used by SQLCipher and `EncryptedFileStore` in non-housecat
/// Threat Modes. Two strategies behind the same in-memory accessor:
///
/// - **AutoUnlock (indoor/outdoor):** the Master Key is stored in the iOS Keychain
///   (`kSecClassGenericPassword`, `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`,
///   `kSecAttrSynchronizable=false`). `unlockAutomatic()` is non-interactive and runs at boot.
///
/// - **PinWrapped (feral):** the Master Key is wrapped under
///   `PBKDF2-HMAC-SHA256(unlockCode, saltUnlock)` (600,000 iterations) and stored as an
///   AES-256-GCM blob in a small JSON file under the app's Application Support directory.
///   A separate Red Code derives a verifier; matching it triggers `wipeRedCode` (silent).
///   The Keychain is **not** used to hold the Master Key in feral.
///
/// Per-purpose subkeys (`subKeyForPurpose`) are
/// `SHA-256(masterKey || "familymesh:v1:" || purpose)` — keep `EncryptedFileStore` AAD aligned
/// with that label.
actor MasterKeyStore {
    static let shared = MasterKeyStore()

    fileprivate static let keychainService = "com.familymesh.masterkey"
    fileprivate static let keychainAccount = "default"

    private let keychainService = MasterKeyStore.keychainService
    private let keychainAccount = MasterKeyStore.keychainAccount

    private var masterKey: Data?

    /**
     * Per-process count of consecutive failed `verifyPin` attempts. Reset on `unlockOk` /
     * `redTriggered` and on any `wipeRedCode`. Drives the rate-limited rejection delay
     * (plan §221 "rate-limited rejection on miss"): the per-PBKDF2 cost (~100 ms) plus
     * `applyPinRejectBackoff` makes online brute-forcing of a 4–10 digit PIN expensive
     * even from a process that keeps the app alive between guesses. The counter is
     * intentionally in-RAM only — surviving a process kill resets it, which is fine
     * because the attacker would still need to drive at least one PBKDF2 round per guess.
     */
    private var failedPinAttempts: Int = 0

    /**
     * Synchronous boot-path helper. Reads the auto-unlock Keychain entry directly without
     * routing through the actor so `init()` paths (e.g. `ChatSqliteStore` construction inside
     * `AppViewModel.init`) can apply the SQLCipher passphrase before the first statement runs.
     *
     * Caller is responsible for seeding the actor's in-RAM key state via [adoptMasterKey] in a
     * subsequent `Task` if it needs `subKeyForPurpose` to work.
     */
    nonisolated static func bootReadAutoUnlockKey() -> Data? {
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecReturnData as String: true,
        ]
        var item: AnyObject?
        let status = SecItemCopyMatching(q as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data, data.count == 32 else { return nil }
        return data
    }

    /// Convert raw 32-byte key to SQLCipher `x'<hex>'` passphrase form.
    nonisolated static func sqlcipherPassphraseFromKey(_ key: Data) -> String {
        let hex = key.map { String(format: "%02x", $0) }.joined()
        return "x'\(hex)'"
    }

    /**
     * Synchronous subkey derivation from a raw 32-byte Master Key snapshot. Used by the boot
     * path (where the actor isn't reachable yet) to construct `EncryptedFileStore` instances
     * for sidecars that need to be ready before any UI calls into the actor.
     */
    nonisolated static func subKeyFromMasterKey(_ key: Data, purpose: String) -> SymmetricKey {
        var h = SHA256()
        h.update(data: key)
        h.update(data: Data("familymesh:v1:".utf8))
        h.update(data: Data(purpose.utf8))
        return SymmetricKey(data: Data(h.finalize()))
    }

    /**
     * Seed the actor's in-RAM Master Key. Called from the boot path right after
     * [bootReadAutoUnlockKey] returns a non-nil result so subsequent
     * `await MasterKeyStore.shared.subKeyForPurpose(...)` calls work without re-reading the
     * Keychain.
     */
    func adoptMasterKey(_ key: Data) {
        masterKey = key
    }

    private var pinBlobURL: URL {
        let appSupport = (try? FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )) ?? FileManager.default.temporaryDirectory
        let dir = appSupport.appendingPathComponent("FamilyMesh", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("pin_master.json")
    }

    var isUnlocked: Bool { masterKey != nil }

    /// Snapshot of the in-RAM Master Key, or `nil` if locked. Caller must not mutate.
    func masterKeyOrNil() -> Data? { masterKey }

    /// Drop the Master Key from RAM (called on background-while-feral, lock-on-blur, sign-out).
    func lock() {
        masterKey = nil
    }

    // MARK: - AutoUnlock (indoor/outdoor)

    func setupAutoUnlock() throws -> Data {
        let key = try randomBytes(32)
        return try setupAutoUnlockWithKey(key)
    }

    /// Same as `setupAutoUnlock` but adopts a caller-provided 32-byte key instead of
    /// generating a fresh one. Used by the Threat Mode transition path so the new
    /// Master Key bytes can be derived in RAM (and used to re-key `chat.sqlite3` +
    /// sidecars) **before** the Keychain wrap is committed — that way a data-phase
    /// failure can roll back without leaving the Keychain entry in a half-state.
    func setupAutoUnlockWithKey(_ key: Data) throws -> Data {
        guard key.count == 32 else {
            throw NSError(domain: "MasterKeyStore", code: -7, userInfo: [NSLocalizedDescriptionKey: "MasterKeyStore: setupAutoUnlockWithKey expects 32-byte key"])
        }
        try saveKeychain(key: key)
        masterKey = key
        return key
    }

    /// CSPRNG-generate a 32-byte Master Key without touching any on-disk state. Used by
    /// the Threat Mode transition path to derive new keys before committing the wrap (so
    /// the data-phase rollback path doesn't have to undo a half-written wrap).
    func randomMasterKey() throws -> Data {
        try randomBytes(32)
    }

    /// True if the Keychain holds a Master Key (auto-unlock is configured).
    func hasAutoUnlock() -> Bool {
        loadKeychain() != nil
    }

    /// Non-interactive boot path. Throws if the Keychain entry is missing or corrupt.
    func unlockAutomatic() throws {
        guard let key = loadKeychain(), key.count == 32 else {
            throw NSError(domain: "MasterKeyStore", code: -2, userInfo: [NSLocalizedDescriptionKey: "MasterKeyStore: no auto-unlock entry"])
        }
        masterKey = key
    }

    /// Remove the Keychain entry (used on indoor/outdoor → feral and on red-wipe).
    func clearAutoUnlock() {
        deleteKeychain()
    }

    private func saveKeychain(key: Data) throws {
        deleteKeychain()
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecAttrSynchronizable as String: false,
            kSecValueData as String: key,
        ]
        let status = SecItemAdd(q as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw NSError(domain: "MasterKeyStore", code: Int(status), userInfo: [NSLocalizedDescriptionKey: "Keychain add failed (\(status))"])
        }
    }

    private func loadKeychain() -> Data? {
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecReturnData as String: true,
        ]
        var item: AnyObject?
        let status = SecItemCopyMatching(q as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else { return nil }
        return data
    }

    private func deleteKeychain() {
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount,
        ]
        SecItemDelete(q as CFDictionary)
    }

    // MARK: - PinWrapped (feral)

    func hasFeralBlob() -> Bool { FileManager.default.fileExists(atPath: pinBlobURL.path) }

    /// Drop the feral PIN-wrapped blob without touching the in-RAM Master Key. Used when the
    /// Settings → Threat Mode picker switches from feral to a different mode (the caller has
    /// already snapshotted any secrets that lived under the old key).
    func clearFeralBlob() {
        if FileManager.default.fileExists(atPath: pinBlobURL.path) {
            try? FileManager.default.removeItem(at: pinBlobURL)
        }
    }

    func setupFeral(unlockCode: String, redCode: String) throws -> Data {
        let key = try randomBytes(32)
        return try setupFeralWithKey(key, unlockCode: unlockCode, redCode: redCode)
    }

    /// Same as `setupFeral` but adopts a caller-provided 32-byte key instead of generating
    /// a fresh one. Used by the Threat Mode transition path so the new Master Key bytes
    /// can be derived in RAM (and used to re-key `chat.sqlite3` + sidecars) **before** the
    /// PBKDF2 wrap is committed — that way a data-phase failure can roll back without
    /// leaving `pin_master.json` in a half-state.
    func setupFeralWithKey(_ key: Data, unlockCode: String, redCode: String) throws -> Data {
        guard key.count == 32 else {
            throw NSError(domain: "MasterKeyStore", code: -7, userInfo: [NSLocalizedDescriptionKey: "MasterKeyStore: setupFeralWithKey expects 32-byte key"])
        }
        guard unlockCode != redCode else {
            throw NSError(domain: "MasterKeyStore", code: -3, userInfo: [NSLocalizedDescriptionKey: "Unlock and Red codes must differ"])
        }
        let saltUnlock = try randomBytes(32)
        let saltRed = try randomBytes(32)
        let derivedUnlock = pbkdf2(code: unlockCode, salt: saltUnlock)
        let derivedRed = pbkdf2(code: redCode, salt: saltRed)

        let iv = try randomBytes(12)
        let nonce = try AES.GCM.Nonce(data: iv)
        let sealed = try AES.GCM.seal(key, using: SymmetricKey(data: derivedUnlock), nonce: nonce)

        let verifierUnlock = verifierFor(derivedUnlock)
        let verifierRed = verifierFor(derivedRed)

        let payload: [String: Any] = [
            "v": 1,
            "wrap": [
                "iv": iv.base64EncodedString(),
                "ct": (sealed.ciphertext + sealed.tag).base64EncodedString(),
                "saltUnlock": saltUnlock.base64EncodedString(),
            ],
            "verifierUnlock": verifierUnlock.base64EncodedString(),
            "verifierRed": verifierRed.base64EncodedString(),
            "saltRed": saltRed.base64EncodedString(),
        ]
        let data = try JSONSerialization.data(withJSONObject: payload)
        try atomicWrite(pinBlobURL, data: data)

        masterKey = key
        return key
    }

    /// Lossless `indoorOutdoor → feral` transition: re-wrap the existing in-RAM Master Key
    /// under PBKDF2(unlockCode), persist the new wrap blob, and **delete** the Keychain
    /// auto-unlock entry (per plan §211–215). Master Key stays in RAM; caller drops it via
    /// `lock()` to force a PIN prompt.
    func rewrapAutoUnlockAsFeral(unlockCode: String, redCode: String) throws {
        guard unlockCode != redCode else {
            throw NSError(domain: "MasterKeyStore", code: -3, userInfo: [NSLocalizedDescriptionKey: "Unlock and Red codes must differ"])
        }
        guard let key = masterKey, key.count == 32 else {
            throw NSError(domain: "MasterKeyStore", code: -4, userInfo: [NSLocalizedDescriptionKey: "Master Key not in RAM"])
        }
        let saltUnlock = try randomBytes(32)
        let saltRed = try randomBytes(32)
        let derivedUnlock = pbkdf2(code: unlockCode, salt: saltUnlock)
        let derivedRed = pbkdf2(code: redCode, salt: saltRed)
        let iv = try randomBytes(12)
        let nonce = try AES.GCM.Nonce(data: iv)
        let sealed = try AES.GCM.seal(key, using: SymmetricKey(data: derivedUnlock), nonce: nonce)
        let payload: [String: Any] = [
            "v": 1,
            "wrap": [
                "iv": iv.base64EncodedString(),
                "ct": (sealed.ciphertext + sealed.tag).base64EncodedString(),
                "saltUnlock": saltUnlock.base64EncodedString(),
            ],
            "verifierUnlock": verifierFor(derivedUnlock).base64EncodedString(),
            "verifierRed": verifierFor(derivedRed).base64EncodedString(),
            "saltRed": saltRed.base64EncodedString(),
        ]
        let data = try JSONSerialization.data(withJSONObject: payload)
        try atomicWrite(pinBlobURL, data: data)
        deleteKeychain()
    }

    /// Lossless `feral → indoorOutdoor` transition: persist the in-RAM Master Key to the
    /// Keychain (auto-unlock) and delete the feral wrap blob (plan §212–219). Master Key
    /// stays in RAM; user does not need to re-unlock.
    func promoteFeralUnlockToAutoUnlock() throws {
        guard let key = masterKey, key.count == 32 else {
            throw NSError(domain: "MasterKeyStore", code: -4, userInfo: [NSLocalizedDescriptionKey: "Master Key not in RAM"])
        }
        try saveKeychain(key: key)
        if FileManager.default.fileExists(atPath: pinBlobURL.path) {
            try? FileManager.default.removeItem(at: pinBlobURL)
        }
    }

    enum PinResult {
        case unlockOk
        case redTriggered
        case reject
    }

    func verifyPin(_ code: String) -> PinResult {
        guard let raw = try? Data(contentsOf: pinBlobURL),
              let obj = try? JSONSerialization.jsonObject(with: raw) as? [String: Any],
              let wrap = obj["wrap"] as? [String: Any],
              let saltUnlockB64 = wrap["saltUnlock"] as? String,
              let saltUnlock = Data(base64Encoded: saltUnlockB64),
              let saltRedB64 = obj["saltRed"] as? String,
              let saltRed = Data(base64Encoded: saltRedB64),
              let verifierUnlockB64 = obj["verifierUnlock"] as? String,
              let verifierUnlock = Data(base64Encoded: verifierUnlockB64),
              let verifierRedB64 = obj["verifierRed"] as? String,
              let verifierRed = Data(base64Encoded: verifierRedB64),
              let ivB64 = wrap["iv"] as? String,
              let iv = Data(base64Encoded: ivB64),
              let ctTagB64 = wrap["ct"] as? String,
              let ctTag = Data(base64Encoded: ctTagB64),
              ctTag.count >= 16
        else { return .reject }

        // Always run both PBKDF2 derivations and both constant-time compares.
        let derivedUnlock = pbkdf2(code: code, salt: saltUnlock)
        let derivedRed = pbkdf2(code: code, salt: saltRed)
        let candUnlock = verifierFor(derivedUnlock)
        let candRed = verifierFor(derivedRed)

        let isUnlock = ctEquals(candUnlock, verifierUnlock)
        let isRed = ctEquals(candRed, verifierRed)

        if isUnlock {
            do {
                let nonce = try AES.GCM.Nonce(data: iv)
                let tag = ctTag.subdata(in: (ctTag.count - 16) ..< ctTag.count)
                let ciphertext = ctTag.subdata(in: 0 ..< (ctTag.count - 16))
                let box = try AES.GCM.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: tag)
                let key = try AES.GCM.open(box, using: SymmetricKey(data: derivedUnlock))
                if key.count == 32 {
                    masterKey = key
                    failedPinAttempts = 0
                    return .unlockOk
                }
                applyPinRejectBackoff()
                return .reject
            } catch {
                applyPinRejectBackoff()
                return .reject
            }
        }
        if isRed {
            failedPinAttempts = 0
            return .redTriggered
        }
        applyPinRejectBackoff()
        return .reject
    }

    /**
     * Blocks the actor by an exponentially increasing amount per consecutive miss
     * (plan §221 "rate-limited rejection on miss"):
     *
     * - misses 1–2: 0 ms (no extra delay; PBKDF2 itself already takes ~100 ms)
     * - miss 3: 1 s, miss 4: 2 s, miss 5: 4 s, … (doubling, capped at 30 s)
     *
     * Resets to 0 on the next `unlockOk` / `redTriggered` / `wipeRedCode`.
     * Uses `Thread.sleep` (not `Task.sleep`) so the actor is held across the wait — this
     * matches the Android `Dispatchers.Default + Thread.sleep` model and ensures concurrent
     * `verifyPin` calls queue up rather than racing past the backoff.
     */
    private func applyPinRejectBackoff() {
        failedPinAttempts += 1
        let n = failedPinAttempts
        if n < 3 { return }
        let cap: TimeInterval = 30
        let shift = min(20, n - 3)
        let delay = min(cap, Double(1 << shift))
        Thread.sleep(forTimeInterval: delay)
    }

    /// Silent wipe of all encrypted state plus the Keychain entry and the feral blob.
    func wipeRedCode(extraFiles: [URL] = []) {
        masterKey = nil
        failedPinAttempts = 0
        try? FileManager.default.removeItem(at: pinBlobURL)
        deleteKeychain()
        for f in extraFiles {
            if FileManager.default.fileExists(atPath: f.path) {
                try? FileManager.default.removeItem(at: f)
            }
        }
    }

    /// Re-key feral wrap: same Master Key, new Unlock + Red codes.
    func reKeyFeral(currentUnlockCode: String, newUnlockCode: String, newRedCode: String) -> Bool {
        guard verifyPin(currentUnlockCode) == .unlockOk, let key = masterKey else { return false }
        do {
            let saltUnlock = try randomBytes(32)
            let saltRed = try randomBytes(32)
            let derivedUnlock = pbkdf2(code: newUnlockCode, salt: saltUnlock)
            let derivedRed = pbkdf2(code: newRedCode, salt: saltRed)
            let iv = try randomBytes(12)
            let nonce = try AES.GCM.Nonce(data: iv)
            let sealed = try AES.GCM.seal(key, using: SymmetricKey(data: derivedUnlock), nonce: nonce)
            let payload: [String: Any] = [
                "v": 1,
                "wrap": [
                    "iv": iv.base64EncodedString(),
                    "ct": (sealed.ciphertext + sealed.tag).base64EncodedString(),
                    "saltUnlock": saltUnlock.base64EncodedString(),
                ],
                "verifierUnlock": verifierFor(derivedUnlock).base64EncodedString(),
                "verifierRed": verifierFor(derivedRed).base64EncodedString(),
                "saltRed": saltRed.base64EncodedString(),
            ]
            let data = try JSONSerialization.data(withJSONObject: payload)
            try atomicWrite(pinBlobURL, data: data)
            return true
        } catch {
            return false
        }
    }

    // MARK: - Subkey derivation

    /// `SHA-256(masterKey || "familymesh:v1:" || purpose)` — 32-byte AES key for AAD-tagged
    /// sidecars. Returns `nil` if locked.
    func subKeyForPurpose(_ purpose: String) -> SymmetricKey? {
        guard let mk = masterKey else { return nil }
        var h = SHA256()
        h.update(data: mk)
        h.update(data: Data("familymesh:v1:".utf8))
        h.update(data: Data(purpose.utf8))
        return SymmetricKey(data: Data(h.finalize()))
    }

    /// Hex form for SQLCipher's `sqlite3_key_v2` (raw key blob delimited as `x'<hex>'`).
    func sqlcipherPassphraseOrNil() -> String? {
        guard let mk = masterKey else { return nil }
        let hex = mk.map { String(format: "%02x", $0) }.joined()
        return "x'\(hex)'"
    }

    // MARK: - helpers

    private func randomBytes(_ count: Int) throws -> Data {
        var b = Data(count: count)
        let r = b.withUnsafeMutableBytes {
            SecRandomCopyBytes(kSecRandomDefault, count, $0.baseAddress!)
        }
        guard r == errSecSuccess else {
            throw NSError(domain: "MasterKeyStore", code: Int(r), userInfo: nil)
        }
        return b
    }

    private func pbkdf2(code: String, salt: Data) -> Data {
        var derived = Data(count: 32)
        let codeBytes = Array(code.utf8)
        derived.withUnsafeMutableBytes { (dPtr: UnsafeMutableRawBufferPointer) in
            salt.withUnsafeBytes { (sPtr: UnsafeRawBufferPointer) in
                _ = CCKeyDerivationPBKDF(
                    CCPBKDFAlgorithm(kCCPBKDF2),
                    codeBytes, codeBytes.count,
                    sPtr.bindMemory(to: UInt8.self).baseAddress, salt.count,
                    CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                    UInt32(MasterKeyStore.pbkdf2Iters),
                    dPtr.bindMemory(to: UInt8.self).baseAddress, 32
                )
            }
        }
        return derived
    }

    private func verifierFor(_ derivedKey: Data) -> Data {
        var h = SHA256()
        h.update(data: derivedKey)
        h.update(data: Data("familymesh:pin-verifier:v1".utf8))
        return Data(h.finalize())
    }

    private func ctEquals(_ a: Data, _ b: Data) -> Bool {
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for i in 0 ..< a.count { diff |= (a[i] ^ b[i]) }
        return diff == 0
    }

    private func atomicWrite(_ url: URL, data: Data) throws {
        let parent = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let tmp = parent.appendingPathComponent(url.lastPathComponent + ".tmp")
        try data.write(to: tmp, options: .atomic)
        if FileManager.default.fileExists(atPath: url.path) {
            _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp)
        } else {
            try FileManager.default.moveItem(at: tmp, to: url)
        }
    }

    /// PBKDF2 iteration count (matches plan). Tune lower for tests if needed.
    static let pbkdf2Iters: Int = 600_000
}
