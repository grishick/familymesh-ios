import Foundation
import CryptoKit

/// Local unlock credentials (username + scrypt salt/hash). Separate from device keys / bearer
/// token. In non-housecat Threat Modes the salt and hash are persisted in an
/// `EncryptedFileStore` sidecar (`local-account-secrets.fmenc`) keyed off `MasterKeyStore`
/// (parity with Android `AccountRepository`); only the username stays in `UserDefaults`.
actor LocalAccountStore {
    static let shared = LocalAccountStore()

    private let defaults = UserDefaults.standard
    private let secretsURL: URL = AppPaths.supportDirectory.appendingPathComponent("local-account-secrets.fmenc")
    private let secretsPurpose = "local-account-secrets"

    private enum Key: String {
        case localUsername
        case localSaltHex
        case localHashHex
    }

    func hasLocalAccount() async -> Bool {
        guard let u = defaults.string(forKey: Key.localUsername.rawValue), !u.isEmpty else { return false }
        if let creds = await loadEncryptedCredentials(), !creds.saltHex.isEmpty, !creds.hashHex.isEmpty {
            return true
        }
        let s = defaults.string(forKey: Key.localSaltHex.rawValue) ?? ""
        let h = defaults.string(forKey: Key.localHashHex.rawValue) ?? ""
        return !s.isEmpty && !h.isEmpty
    }

    func saveCredentials(username: String, saltHex: String, hashHex: String) async {
        defaults.set(username, forKey: Key.localUsername.rawValue)
        if let enc = await secretsEFS() {
            let obj: [String: Any] = [
                "local_salt_hex": saltHex,
                "local_hash_hex": hashHex,
            ]
            guard let data = try? JSONSerialization.data(withJSONObject: obj) else { return }
            do {
                try enc.write(secretsURL, plaintext: data)
                defaults.removeObject(forKey: Key.localSaltHex.rawValue)
                defaults.removeObject(forKey: Key.localHashHex.rawValue)
            } catch {
                /* keep plaintext creds in UserDefaults until a successful encrypted write */
            }
        } else {
            defaults.set(saltHex, forKey: Key.localSaltHex.rawValue)
            defaults.set(hashHex, forKey: Key.localHashHex.rawValue)
        }
    }

    func loadCredentials() async -> (username: String, saltHex: String, hashHex: String)? {
        guard let u = defaults.string(forKey: Key.localUsername.rawValue), !u.isEmpty else { return nil }
        if let creds = await loadEncryptedCredentials() {
            return (u, creds.saltHex, creds.hashHex)
        }
        guard let s = defaults.string(forKey: Key.localSaltHex.rawValue), !s.isEmpty,
              let h = defaults.string(forKey: Key.localHashHex.rawValue), !h.isEmpty
        else { return nil }
        return (u, s, h)
    }

    func clear() async {
        defaults.removeObject(forKey: Key.localUsername.rawValue)
        defaults.removeObject(forKey: Key.localSaltHex.rawValue)
        defaults.removeObject(forKey: Key.localHashHex.rawValue)
        if FileManager.default.fileExists(atPath: secretsURL.path) {
            try? FileManager.default.removeItem(at: secretsURL)
        }
    }

    // MARK: - Encrypted secrets sidecar

    /// `nil` for housecat, or feral while locked (no Keychain auto-unlock key).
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

    private func loadEncryptedCredentials() async -> (saltHex: String, hashHex: String)? {
        guard let enc = await secretsEFS(),
              let data = enc.read(secretsURL),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        let s = (obj["local_salt_hex"] as? String) ?? ""
        let h = (obj["local_hash_hex"] as? String) ?? ""
        guard !s.isEmpty, !h.isEmpty else { return nil }
        return (s, h)
    }
}
