import CryptoKit
import CryptoSwift
import Foundation
import Security

/// Matches `packages/core` `mnemonic.ts`: BIP39 → PBKDF2 → HKDF-SHA256 → `crypto_kx_seed_keypair`.
enum MnemonicDerivation {
    static let kxInfo = "family-mesh/kx-seed/v1"

    static func normalize(_ raw: String) -> String {
        // Strip invisible characters often pasted from Notes / web (ZWSP, BOM, word joiner).
        let invisibles = CharacterSet(charactersIn: "\u{200B}\u{200C}\u{200D}\u{FEFF}\u{2060}")
        var s = raw.components(separatedBy: invisibles).joined()
        s = s.trimmingCharacters(in: .whitespacesAndNewlines)
        s = s.lowercased()
        return s.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    /// NFKD per BIP39 before PBKDF2 (Unicode compatibility decomposition).
    private static func nfkd(_ s: String) -> String {
        s.decomposedStringWithCompatibilityMapping
    }

    /// First byte of SHA256 (CryptoKit `Digest` is not subscriptable in all toolchains).
    private static func sha256FirstByte(_ data: Data) -> UInt8 {
        let digest = SHA256.hash(data: data)
        return digest.withUnsafeBytes { raw in
            raw.load(as: UInt8.self)
        }
    }

    static func validateMnemonic(_ raw: String) throws {
        let n = normalize(raw)
        let words = n.split(separator: " ").map(String.init)
        switch words.count {
        case 6:
            try validateChecksum6(words: words)
        case 12:
            try validateChecksum12(words: words)
        default:
            throw MnemonicError.badWordCount
        }
    }

    static func bip39Seed(mnemonic normalizedPhrase: String) throws -> Data {
        let salt = ("mnemonic" + "").data(using: .utf8)!
        let password = nfkd(normalizedPhrase)
        let dk = try PKCS5.PBKDF2(
            password: Array(password.utf8),
            salt: Array(salt),
            iterations: 2048,
            keyLength: 64,
            variant: .sha2(.sha512),
        ).calculate()
        return Data(dk)
    }

    static func kxSeedFromBip39Seed(_ bip39Seed: Data) throws -> Data {
        let ikm = SymmetricKey(data: bip39Seed)
        let salt = Data()
        let info = Data(kxInfo.utf8)
        let key = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: ikm,
            salt: salt,
            info: info,
            outputByteCount: 32,
        )
        return key.withUnsafeBytes { Data($0) }
    }

    /// 64-bit entropy, 6 English words (checksum per BIP39).
    static func generateRandomPhrase() throws -> String {
        var entropy = [UInt8](repeating: 0, count: 8)
        let st = SecRandomCopyBytes(kSecRandomDefault, entropy.count, &entropy)
        guard st == errSecSuccess else { throw MnemonicError.randomFailed }
        let entData = Data(entropy)
        let checksumByte = sha256FirstByte(entData)
        var bits: [UInt8] = []
        for byte in entropy {
            for b in (0 ..< 8).reversed() {
                bits.append((byte >> UInt8(b)) & 1)
            }
        }
        for b in 0 ..< 2 {
            bits.append((checksumByte >> (7 - UInt8(b))) & 1)
        }
        precondition(bits.count == 66)
        var words: [String] = []
        for i in 0 ..< 6 {
            var idx = 0
            for j in 0 ..< 11 {
                idx = (idx << 1) | Int(bits[i * 11 + j])
            }
            guard idx < Bip39EnglishWordlist.words.count else { throw MnemonicError.internalFailure }
            words.append(Bip39EnglishWordlist.words[idx])
        }
        let phrase = words.joined(separator: " ")
        try validateMnemonic(phrase)
        return phrase
    }

    private static func validateChecksum12(words: [String]) throws {
        guard words.count == 12 else { throw MnemonicError.badWordCount }
        var indices: [Int] = []
        for w in words {
            guard let i = Bip39EnglishWordlist.words.firstIndex(of: w) else {
                throw MnemonicError.unknownWord(w)
            }
            indices.append(i)
        }
        var bits: [UInt8] = []
        for idx in indices {
            for b in (0 ..< 11).reversed() {
                bits.append(UInt8((idx >> b) & 1))
            }
        }
        var entropy = Data(count: 16)
        for i in 0 ..< 16 {
            var byte: UInt8 = 0
            for j in 0 ..< 8 {
                byte |= bits[i * 8 + j] << (7 - j)
            }
            entropy[i] = byte
        }
        var cs: UInt8 = 0
        for j in 0 ..< 4 {
            cs |= bits[128 + j] << (3 - j)
        }
        let expected = sha256FirstByte(entropy) >> 4
        guard cs == expected else { throw MnemonicError.badChecksum }
    }

    private static func validateChecksum6(words: [String]) throws {
        guard words.count == 6 else { throw MnemonicError.badWordCount }
        var indices: [Int] = []
        for w in words {
            guard let i = Bip39EnglishWordlist.words.firstIndex(of: w) else {
                throw MnemonicError.unknownWord(w)
            }
            indices.append(i)
        }
        var bits: [UInt8] = []
        for idx in indices {
            for b in (0 ..< 11).reversed() {
                bits.append(UInt8((idx >> b) & 1))
            }
        }
        var entropy = Data(count: 8)
        for i in 0 ..< 8 {
            var byte: UInt8 = 0
            for j in 0 ..< 8 {
                byte |= bits[i * 8 + j] << (7 - j)
            }
            entropy[i] = byte
        }
        var cs: UInt8 = 0
        for j in 0 ..< 2 {
            cs |= bits[64 + j] << (1 - j)
        }
        let expected = sha256FirstByte(entropy) >> 6
        guard cs == expected else { throw MnemonicError.badChecksum }
    }
}

enum MnemonicError: LocalizedError {
    case badWordCount
    case unknownWord(String)
    case badChecksum
    case randomFailed
    case internalFailure

    var errorDescription: String? {
        switch self {
        case .badWordCount:
            return "Enter exactly 6 words for a new secret passphrase, or 12 words from an older backup."
        case let .unknownWord(w): return "Unknown word: \(w)"
        case .badChecksum: return "That passphrase is not valid. Check for typos."
        case .randomFailed: return "Could not generate secure random words."
        case .internalFailure: return "Secret passphrase error."
        }
    }
}
