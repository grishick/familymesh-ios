import Foundation
import CryptoKit

enum IdentityStoreError: Error {
    case needsRecoveryPhrase
}

/// Persists device keys + bearer token. In non-housecat Threat Modes the long-term secret
/// (`secretKeyB64`) and the relay bearer token are routed through an `EncryptedFileStore`
/// sidecar (`identity-secrets.fmenc`) keyed off `MasterKeyStore` (parity with Android
/// `IdentityRepository`); `UserDefaults` keeps only the public fields.
actor IdentityStore {
    static let shared = IdentityStore()

    private let defaults = UserDefaults.standard
    private let secretsURL: URL = AppPaths.supportDirectory.appendingPathComponent("identity-secrets.fmenc")
    private let secretsPurpose = "identity-secrets"
    private enum Key: String {
        case fingerprintHex
        case publicKeyB64
        case secretKeyB64
        case authToken
        case relayURL
        /// JSON array of fallback relay base URLs (same device token may work on another entry).
        case relayFallbackURLs
        /// Encrypted relay directory blob, keyed by passphrase-derived identity secret key.
        case relayDirectoryEncryptedV1
        /// Connectivity probe timeout in seconds (health/version/relay ordering).
        case relayProbeTimeoutSeconds
        /// How many consecutive failed attempts before deeming a relay unavailable (per operation).
        case relayRetryCount
        case profileDisplayName
        case profileAvatarDataUrl
        /// Last APNs token hex successfully sent to the relay (for unregister on sign-out).
        case lastApnsTokenHex
        /// Default true when unset (legacy). False when keys were set up with the 6-word passphrase.
        case requiresLocalDevicePin
        /// Set after the welcome profile step (display name, etc.), including passphrase-only setup.
        case welcomeProfileCompleted
    }

    func loadRelayURL() -> String {
        let s = defaults.string(forKey: Key.relayURL.rawValue).map { RelayDirectory.normalize($0) } ?? ""
        return s.isEmpty ? RelayConfig.defaultRelayURL : s
    }

    func loadRelayFallbackURLs() -> [String] {
        guard let data = defaults.data(forKey: Key.relayFallbackURLs.rawValue),
              let decoded = try? JSONDecoder().decode([String].self, from: data)
        else { return [] }
        return RelayDirectory.dedupeURLs(decoded)
    }

    func loadRelayProbeTimeoutSeconds() -> Double {
        let v = defaults.double(forKey: Key.relayProbeTimeoutSeconds.rawValue)
        if v.isNaN || v <= 0 { return 10 }
        return min(60, max(1, v))
    }

    func saveRelayProbeTimeoutSeconds(_ seconds: Double) {
        let s = min(60, max(1, seconds.isFinite ? seconds : 10))
        defaults.set(s, forKey: Key.relayProbeTimeoutSeconds.rawValue)
    }

    func loadRelayRetryCount() -> Int {
        let raw = defaults.integer(forKey: Key.relayRetryCount.rawValue)
        // `integer(forKey:)` returns 0 when unset.
        if raw <= 0 { return 3 }
        return min(10, max(1, raw))
    }

    func saveRelayRetryCount(_ count: Int) {
        let c = min(10, max(1, count))
        defaults.set(c, forKey: Key.relayRetryCount.rawValue)
    }

    func saveRelayDirectory(primary: String, fallbacks: [String]) {
        var p = RelayDirectory.normalize(primary)
        if p.isEmpty { p = RelayConfig.defaultRelayURL }
        let fb = RelayDirectory.dedupeURLs(fallbacks).filter { $0.lowercased() != p.lowercased() }
        defaults.set(p, forKey: Key.relayURL.rawValue)
        if let data = try? JSONEncoder().encode(fb) {
            defaults.set(data, forKey: Key.relayFallbackURLs.rawValue)
        } else {
            defaults.removeObject(forKey: Key.relayFallbackURLs.rawValue)
        }
    }

    func clearRelayDirectoryPlaintext() {
        defaults.removeObject(forKey: Key.relayURL.rawValue)
        defaults.removeObject(forKey: Key.relayFallbackURLs.rawValue)
    }

    private func relayDirectoryKey(secretKeyBase64: String) -> SymmetricKey? {
        guard let sk = Data(base64Encoded: secretKeyBase64) else { return nil }
        var h = SHA256()
        h.update(data: sk)
        h.update(data: Data("familymesh:relay-directory:v1".utf8))
        let digest = h.finalize()
        return SymmetricKey(data: Data(digest))
    }

    func saveEncryptedRelayDirectoryV1(secretKeyBase64: String, primary: String, fallbacks: [String]) {
        guard let key = relayDirectoryKey(secretKeyBase64: secretKeyBase64) else {
            defaults.removeObject(forKey: Key.relayDirectoryEncryptedV1.rawValue)
            return
        }
        let payload: [String: Any] = [
            "primary": RelayDirectory.normalize(primary),
            "fallbacks": RelayDirectory.dedupeURLs(fallbacks),
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return }
        do {
            let sealed = try AES.GCM.seal(data, using: key)
            guard let combined = sealed.combined else { return }
            defaults.set(combined, forKey: Key.relayDirectoryEncryptedV1.rawValue)
        } catch {
            /* ignore */
        }
    }

    func loadEncryptedRelayDirectoryV1(secretKeyBase64: String) -> (primary: String, fallbacks: [String])? {
        guard let blob = defaults.data(forKey: Key.relayDirectoryEncryptedV1.rawValue),
              let key = relayDirectoryKey(secretKeyBase64: secretKeyBase64),
              let sealed = try? AES.GCM.SealedBox(combined: blob),
              let opened = try? AES.GCM.open(sealed, using: key),
              let obj = try? JSONSerialization.jsonObject(with: opened) as? [String: Any]
        else { return nil }
        let primary = (obj["primary"] as? String) ?? ""
        let fallbacks = (obj["fallbacks"] as? [String]) ?? []
        let p = RelayDirectory.normalize(primary)
        let fb = RelayDirectory.dedupeURLs(fallbacks).filter { !$0.isEmpty }
        if p.isEmpty { return nil }
        return (p, fb)
    }

    func clearEncryptedRelayDirectory() {
        defaults.removeObject(forKey: Key.relayDirectoryEncryptedV1.rawValue)
    }

    /// Updates primary URL and drops it from fallbacks if present.
    func saveRelayURL(_ url: String) {
        let p = RelayDirectory.normalize(url)
        let eff = p.isEmpty ? RelayConfig.defaultRelayURL : p
        let fb = loadRelayFallbackURLs().filter { $0.lowercased() != eff.lowercased() }
        saveRelayDirectory(primary: eff, fallbacks: fb)
    }

    func loadIdentity() async -> DeviceIdentity? {
        guard let fp = defaults.string(forKey: Key.fingerprintHex.rawValue),
              let pub = defaults.string(forKey: Key.publicKeyB64.rawValue)
        else { return nil }
        let plain = defaults.string(forKey: Key.secretKeyB64.rawValue)
        let sec: String? = await {
            if let enc = await secretsEFS(),
               let obj = await readSecretsJson(enc),
               let s = obj["secret_key_b64"] as? String,
               !s.isEmpty {
                return s
            }
            return plain
        }()
        guard let sec else { return nil }
        return DeviceIdentity(fingerprintHex: fp, publicKeyBase64: pub, secretKeyBase64: sec)
    }

    func saveIdentity(_ id: DeviceIdentity) async {
        defaults.set(id.fingerprintHex, forKey: Key.fingerprintHex.rawValue)
        defaults.set(id.publicKeyBase64, forKey: Key.publicKeyB64.rawValue)
        if let enc = await secretsEFS() {
            var obj = (await readSecretsJson(enc)) ?? [:]
            obj["secret_key_b64"] = id.secretKeyBase64
            // Carry forward any plaintext token written before encryption was enabled — we want
            // to migrate transparently into the encrypted sidecar on next save.
            if let pTok = defaults.string(forKey: Key.authToken.rawValue), !pTok.isEmpty {
                obj["auth_token"] = pTok
            }
            // Never drop plaintext secrets until the encrypted sidecar write succeeds; a failed
            // write used to leave the app with no token on disk and relay calls returned 401.
            if await writeSecretsJson(enc, obj) {
                defaults.removeObject(forKey: Key.secretKeyB64.rawValue)
                syncPlaintextAuthMirrorAfterEncryptedWrite(obj: obj)
            }
        } else {
            defaults.set(id.secretKeyBase64, forKey: Key.secretKeyB64.rawValue)
        }
    }

    func authToken() async -> String? {
        if let enc = await secretsEFS(),
           let obj = await readSecretsJson(enc),
           let t = obj["auth_token"] as? String {
            let trimmed = t.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        if let s = defaults.string(forKey: Key.authToken.rawValue)?
            .trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
            return s
        }
        return nil
    }

    func saveAuthToken(_ token: String) async {
        if let enc = await secretsEFS() {
            var obj = (await readSecretsJson(enc)) ?? [:]
            // Carry forward secret key from plaintext UserDefaults if migration hasn't run yet.
            if obj["secret_key_b64"] == nil,
               let pSec = defaults.string(forKey: Key.secretKeyB64.rawValue), !pSec.isEmpty {
                obj["secret_key_b64"] = pSec
            }
            obj["auth_token"] = token
            if await writeSecretsJson(enc, obj) {
                defaults.removeObject(forKey: Key.secretKeyB64.rawValue)
                syncPlaintextAuthMirrorAfterEncryptedWrite(obj: obj)
            }
        } else {
            defaults.set(token, forKey: Key.authToken.rawValue)
        }
    }

    func clearAuthToken() async {
        if let enc = await secretsEFS() {
            guard var obj = await readSecretsJson(enc) else {
                // Cannot decrypt — still drop local bearer + sidecar so sign-out does not leave a
                // stale JWT that might be picked up after a later keychain/key change.
                await deleteSecretsFile()
                defaults.removeObject(forKey: Key.authToken.rawValue)
                return
            }
            obj.removeValue(forKey: "auth_token")
            if obj.isEmpty {
                await deleteSecretsFile()
                defaults.removeObject(forKey: Key.authToken.rawValue)
            } else if await writeSecretsJson(enc, obj) {
                defaults.removeObject(forKey: Key.authToken.rawValue)
            }
        } else {
            defaults.removeObject(forKey: Key.authToken.rawValue)
        }
    }

    /// Removes token only (keeps device keys).
    func signOut() async {
        await clearAuthToken()
        defaults.removeObject(forKey: Key.lastApnsTokenHex.rawValue)
    }

    func lastApnsTokenHex() -> String? {
        defaults.string(forKey: Key.lastApnsTokenHex.rawValue)
    }

    func setLastApnsTokenHex(_ hex: String?) {
        if let hex, !hex.isEmpty {
            defaults.set(hex.lowercased(), forKey: Key.lastApnsTokenHex.rawValue)
        } else {
            defaults.removeObject(forKey: Key.lastApnsTokenHex.rawValue)
        }
    }

    /// Wipes identity + token (e.g. “Reset device”).
    func clearAll() async {
        await clearAuthToken()
        await deleteSecretsFile()
        defaults.removeObject(forKey: Key.lastApnsTokenHex.rawValue)
        defaults.removeObject(forKey: Key.fingerprintHex.rawValue)
        defaults.removeObject(forKey: Key.publicKeyB64.rawValue)
        defaults.removeObject(forKey: Key.secretKeyB64.rawValue)
        defaults.removeObject(forKey: Key.profileDisplayName.rawValue)
        defaults.removeObject(forKey: Key.profileAvatarDataUrl.rawValue)
        defaults.removeObject(forKey: Key.requiresLocalDevicePin.rawValue)
        defaults.removeObject(forKey: Key.welcomeProfileCompleted.rawValue)
    }

    /// When false, the user uses only the secret passphrase — skip local username/password and unlock.
    func requiresLocalDevicePin() -> Bool {
        guard defaults.object(forKey: Key.requiresLocalDevicePin.rawValue) != nil else { return true }
        return defaults.bool(forKey: Key.requiresLocalDevicePin.rawValue)
    }

    func setRequiresLocalDevicePin(_ value: Bool) {
        defaults.set(value, forKey: Key.requiresLocalDevicePin.rawValue)
    }

    func welcomeProfileCompleted() -> Bool {
        defaults.bool(forKey: Key.welcomeProfileCompleted.rawValue)
    }

    func setWelcomeProfileCompleted(_ value: Bool) {
        defaults.set(value, forKey: Key.welcomeProfileCompleted.rawValue)
    }

    /**
     * Profile fields (display name + avatar) live in the encrypted `identity-secrets.fmenc`
     * sidecar in non-housecat modes (parity with Android `profile.fmenc`). UserDefaults stays
     * the source of truth in housecat. Read paths fall through to UserDefaults when the
     * encrypted sidecar is empty so a housecat → indoor/outdoor / feral transition
     * transparently migrates on next [saveProfile].
     */
    func loadProfileDisplayName() async -> String {
        if let enc = await secretsEFS(),
           let obj = await readSecretsJson(enc),
           let s = obj["profile_display_name"] as? String, !s.isEmpty {
            return s
        }
        return defaults.string(forKey: Key.profileDisplayName.rawValue) ?? ""
    }

    func loadProfileAvatar() async -> String? {
        if let enc = await secretsEFS(),
           let obj = await readSecretsJson(enc),
           let s = obj["profile_avatar_data_url"] as? String, !s.isEmpty {
            return s
        }
        return defaults.string(forKey: Key.profileAvatarDataUrl.rawValue)
    }

    func saveProfile(displayName: String, avatarDataUrl: String?) async {
        let dn = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        if let enc = await secretsEFS() {
            var obj = (await readSecretsJson(enc)) ?? [:]
            // Carry forward existing encrypted fields on first profile-write after transition.
            if obj["secret_key_b64"] == nil,
               let pSec = defaults.string(forKey: Key.secretKeyB64.rawValue), !pSec.isEmpty {
                obj["secret_key_b64"] = pSec
            }
            if obj["auth_token"] == nil,
               let pTok = defaults.string(forKey: Key.authToken.rawValue), !pTok.isEmpty {
                obj["auth_token"] = pTok
            }
            obj["profile_display_name"] = dn
            if let av = avatarDataUrl, !av.isEmpty {
                obj["profile_avatar_data_url"] = av
            } else {
                obj.removeValue(forKey: "profile_avatar_data_url")
            }
            if await writeSecretsJson(enc, obj) {
                // Drop any plaintext residue from the housecat era.
                defaults.removeObject(forKey: Key.profileDisplayName.rawValue)
                defaults.removeObject(forKey: Key.profileAvatarDataUrl.rawValue)
                defaults.removeObject(forKey: Key.secretKeyB64.rawValue)
                syncPlaintextAuthMirrorAfterEncryptedWrite(obj: obj)
            }
        } else {
            defaults.set(dn, forKey: Key.profileDisplayName.rawValue)
            if let av = avatarDataUrl, !av.isEmpty {
                defaults.set(av, forKey: Key.profileAvatarDataUrl.rawValue)
            } else {
                defaults.removeObject(forKey: Key.profileAvatarDataUrl.rawValue)
            }
        }
    }

    /// Returns stored identity or throws until the user completes recovery phrase setup.
    func ensureIdentity() async throws -> DeviceIdentity {
        if let existing = await loadIdentity() { return existing }
        throw IdentityStoreError.needsRecoveryPhrase
    }

    // MARK: - Encrypted secrets sidecar

    /**
     * Build an `EncryptedFileStore` for the identity-secrets sidecar when the active Threat
     * Mode is non-housecat. Uses the in-RAM master key when available; for **indoorOutdoor**
     * also falls back to the Keychain auto-unlock key so reads/writes work during the cold-start
     * window before `MasterKeyStore.adoptMasterKey` runs (see `AppViewModel.init`).
     *
     * For **feral** while the PIN-wrapped master key is not in RAM, returns `nil` — callers fall
     * back to plaintext `UserDefaults` for the bearer (mirrored on save while feral is active).
     */
    private func secretsEFS() async -> EncryptedFileStore? {
        guard ThreatModeSettings.shared.mode != .housecat else { return nil }
        if let key = await MasterKeyStore.shared.subKeyForPurpose(secretsPurpose) {
            return EncryptedFileStore(key: key, aadPurpose: secretsPurpose)
        }
        if ThreatModeSettings.shared.mode == .indoorOutdoor,
           let mk = MasterKeyStore.bootReadAutoUnlockKey() {
            let sub = MasterKeyStore.subKeyFromMasterKey(mk, purpose: secretsPurpose)
            return EncryptedFileStore(key: sub, aadPurpose: secretsPurpose)
        }
        return nil
    }

    /// Feral keeps a plaintext bearer mirror (master key often not in RAM). Indoor/outdoor drops
    /// it after a successful encrypted write.
    private func syncPlaintextAuthMirrorAfterEncryptedWrite(obj: [String: Any]) {
        if ThreatModeSettings.shared.mode == .feral {
            if let t = (obj["auth_token"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty {
                defaults.set(t, forKey: Key.authToken.rawValue)
            }
        } else {
            defaults.removeObject(forKey: Key.authToken.rawValue)
        }
    }

    /// `nil` if the sidecar is missing, cannot be decrypted, or JSON is invalid.
    private func readSecretsJson(_ enc: EncryptedFileStore) async -> [String: Any]? {
        guard let data = enc.read(secretsURL) else { return nil }
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return obj
    }

    @discardableResult
    private func writeSecretsJson(_ enc: EncryptedFileStore, _ obj: [String: Any]) async -> Bool {
        guard let data = try? JSONSerialization.data(withJSONObject: obj) else { return false }
        do {
            try enc.write(secretsURL, plaintext: data)
            return true
        } catch {
            return false
        }
    }

    private func deleteSecretsFile() async {
        if FileManager.default.fileExists(atPath: secretsURL.path) {
            try? FileManager.default.removeItem(at: secretsURL)
        }
    }
}
