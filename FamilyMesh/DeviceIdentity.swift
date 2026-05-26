import CryptoKit
import Foundation
@preconcurrency import Sodium

nonisolated(unsafe) private let sodiumSingleton = Sodium()

/// Bit-compatible with `packages/core` / Android: `crypto_kx_seed_keypair` + fingerprint =
/// `crypto_generichash(16, publicKey)` (unkeyed). Keys use libsodium URL-safe base64 (no padding).
enum DeviceIdentityError: Error {
    case hashingFailed
    case keypairFailed
}

struct DeviceIdentity: Codable, Equatable, Sendable {
    let fingerprintHex: String
    let publicKeyBase64: String
    let secretKeyBase64: String

    /// Same derivation as desktop `deviceIdentityFromMnemonic` (BIP39 → HKDF → `crypto_kx_seed_keypair`).
    static func fromRecoveryPhrase(_ raw: String) throws -> DeviceIdentity {
        let normalized = MnemonicDerivation.normalize(raw)
        try MnemonicDerivation.validateMnemonic(normalized)
        let bip39Seed = try MnemonicDerivation.bip39Seed(mnemonic: normalized)
        let kxSeed = try MnemonicDerivation.kxSeedFromBip39Seed(bip39Seed)
        guard let kp = sodiumSingleton.keyExchange.keyPair(seed: [UInt8](kxSeed)) else {
            throw DeviceIdentityError.keypairFailed
        }
        // swift-sodium exposes KX keys as `[UInt8]` (aka `Bytes`); there is no `.bytes` property.
        let pubRaw = Data(kp.publicKey)
        let secRaw = Data(kp.secretKey)
        guard let h = sodiumSingleton.genericHash.hash(message: Array(pubRaw), key: nil, outputLength: 16) else {
            throw DeviceIdentityError.hashingFailed
        }
        let fp = h.map { String(format: "%02x", $0) }.joined()
        return DeviceIdentity(
            fingerprintHex: fp,
            publicKeyBase64: Self.libsodiumBase64(pubRaw),
            secretKeyBase64: Self.libsodiumBase64(secRaw),
        )
    }

    private static func libsodiumBase64(_ data: Data) -> String {
        let s = data.base64EncodedString()
        return s
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
