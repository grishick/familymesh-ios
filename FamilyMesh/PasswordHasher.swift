import CryptoSwift
import Foundation
import Security

/// Scrypt parameters aligned with desktop (`electron.ts`) and Android (`PasswordHasher.kt`).
enum PasswordHasher {
    private static let N = 16384
    private static let R = 8
    private static let P = 1
    private static let dkLen = 64

    nonisolated static func hash(password: String, salt: Data) throws -> Data {
        let scrypt = try Scrypt(
            password: Array(password.utf8),
            salt: Array(salt),
            dkLen: dkLen,
            N: N,
            r: R,
            p: P
        )
        let out = try scrypt.calculate()
        return Data(out)
    }

    /// Verifies password against hex-encoded salt and expected hash (constant-time on the hash bytes).
    nonisolated static func verify(password: String, saltHex: String, expectedHashHex: String) throws -> Bool {
        let salt = try hexToData(saltHex)
        let expected = try hexToData(expectedHashHex)
        let got = try hash(password: password, salt: salt)
        return constantTimeEquals(expected, got)
    }

    nonisolated static func hexEncode(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    nonisolated static func randomSalt32() throws -> Data {
        var salt = [UInt8](repeating: 0, count: 32)
        let st = SecRandomCopyBytes(kSecRandomDefault, salt.count, &salt)
        guard st == errSecSuccess else { throw PasswordHasherError.randomBytesFailed }
        return Data(salt)
    }

    nonisolated private static func hexToData(_ hex: String) throws -> Data {
        let trimmed = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count % 2 == 0, !trimmed.isEmpty else {
            throw PasswordHasherError.invalidHex
        }
        var out = Data()
        out.reserveCapacity(trimmed.count / 2)
        var idx = trimmed.startIndex
        while idx < trimmed.endIndex {
            let next = trimmed.index(idx, offsetBy: 2)
            guard let b = UInt8(trimmed[idx..<next], radix: 16) else {
                throw PasswordHasherError.invalidHex
            }
            out.append(b)
            idx = next
        }
        return out
    }

    nonisolated private static func constantTimeEquals(_ a: Data, _ b: Data) -> Bool {
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for i in a.indices {
            diff |= a[i] ^ b[i]
        }
        return diff == 0
    }
}

enum PasswordHasherError: Error, LocalizedError {
    case invalidHex
    case randomBytesFailed

    var errorDescription: String? {
        switch self {
        case .invalidHex:
            return "Saved login data on this phone looks corrupted."
        case .randomBytesFailed:
            return "Could not generate secure random data."
        }
    }
}

enum LocalAccountValidation {
    private static let usernamePattern = try! NSRegularExpression(pattern: "^[a-z0-9_]{3,32}$")

    static func normalizeUsername(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    static func isValidUsername(_ u: String) -> Bool {
        let range = NSRange(location: 0, length: (u as NSString).length)
        return usernamePattern.firstMatch(in: u, options: [], range: range) != nil
    }
}
