import Foundation

/// Three Threat Modes (parity with Android + Desktop).
///
/// - `housecat` — current behavior. No on-disk encryption.
/// - `indoorOutdoor` — auto-unlock. Master Key stored in Keychain
///   (`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`,
///   `kSecAttrSynchronizable=false`). SQLCipher protects `chat.sqlite3`.
///   JSON sidecars wrapped in AES-256-GCM with the same Master Key
///   (per-purpose subkey).
/// - `feral` — duress-resistant. Master Key is **not** in the Keychain;
///   it is wrapped under PBKDF2-HMAC-SHA256 of a user Unlock Code (600,000
///   iterations). A separate Red Code triggers a silent wipe. Cold launch
///   and every foreground after backgrounding require PIN entry. Biometrics
///   never used.
enum ThreatMode: String, CaseIterable {
    case housecat
    case indoorOutdoor
    case feral

    /// `housecat (0) < indoorOutdoor (1) < feral (2)` per the plan.
    var rank: Int {
        switch self {
        case .housecat: return 0
        case .indoorOutdoor: return 1
        case .feral: return 2
        }
    }

    /// Wire form used in relay JSON (`POST /auth/redeem`, `/capabilities`).
    var wire: String { rawValue }

    static func fromWire(_ s: String?) -> ThreatMode? {
        guard let s = s?.trimmingCharacters(in: .whitespaces) else { return nil }
        return ThreatMode(rawValue: s)
    }

    static func max(_ a: ThreatMode, _ b: ThreatMode) -> ThreatMode {
        a.rank >= b.rank ? a : b
    }
}

/// User-facing settings for the active mode and the cached `lastKnownRelayMin`. Kept in
/// `UserDefaults` because the boot path needs to read it before any unlock — we need to
/// know whether to show PIN entry (`feral`) or auto-unlock (`indoorOutdoor`) before we
/// have access to the Master Key. UserDefaults is thread-safe so the shared singleton is
/// marked `@unchecked Sendable`.
final class ThreatModeSettings: @unchecked Sendable {
    static let shared = ThreatModeSettings()

    private let defaults = UserDefaults.standard
    private enum Key: String {
        case mode = "fm.threatMode.mode"
        case lastKnownRelayMin = "fm.threatMode.lastKnownRelayMin"
        /// When the relay raises `minThreatMode` above the user's local mode, we show a one-time
        /// home-screen banner (plan §338–341). This stores the `lastKnownRelayMin` wire the user
        /// dismissed for; a new relay minimum shows the banner again.
        case relayMinBannerDismissedFor = "fm.threatMode.relayMinBannerDismissedFor"
    }

    var mode: ThreatMode {
        get {
            guard let raw = defaults.string(forKey: Key.mode.rawValue) else { return .housecat }
            return ThreatMode(rawValue: raw) ?? .housecat
        }
        set { defaults.set(newValue.rawValue, forKey: Key.mode.rawValue) }
    }

    var lastKnownRelayMin: ThreatMode {
        get {
            guard let raw = defaults.string(forKey: Key.lastKnownRelayMin.rawValue) else { return .housecat }
            return ThreatMode(rawValue: raw) ?? .housecat
        }
        set { defaults.set(newValue.rawValue, forKey: Key.lastKnownRelayMin.rawValue) }
    }

    /// Wire value of `lastKnownRelayMin` for which the user tapped "Dismiss" on the upgrade banner.
    var relayMinBannerDismissedForWire: String? {
        get { defaults.string(forKey: Key.relayMinBannerDismissedFor.rawValue) }
        set {
            if let newValue, !newValue.isEmpty {
                defaults.set(newValue, forKey: Key.relayMinBannerDismissedFor.rawValue)
            } else {
                defaults.removeObject(forKey: Key.relayMinBannerDismissedFor.rawValue)
            }
        }
    }

    /// True when the relay's cached minimum is strictly above local mode and the user has not
    /// dismissed the banner for this minimum value yet.
    func shouldShowRelayMinUpgradeBanner() -> Bool {
        let local = mode
        let relayMin = lastKnownRelayMin
        if local.rank >= relayMin.rank { return false }
        if relayMin == .housecat { return false }
        let dismissed = relayMinBannerDismissedForWire
        return dismissed != relayMin.rawValue
    }

    func clear() {
        defaults.removeObject(forKey: Key.mode.rawValue)
        defaults.removeObject(forKey: Key.lastKnownRelayMin.rawValue)
        defaults.removeObject(forKey: Key.relayMinBannerDismissedFor.rawValue)
    }
}
