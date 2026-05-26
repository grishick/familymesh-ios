import Foundation
import CryptoKit

/// AES-256-GCM atomic file writer used by JSON sidecars in non-housecat Threat Modes.
///
/// Wire format (single file):
/// ```
/// magic(4)="FMV1" | aadLen(uint16 BE) | aad(...) | iv(12) | ciphertext+tag(...)
/// ```
///
/// AAD is `"familymesh:v1:<purpose>"` — we run the same construction on Android and Desktop.
/// The 32-byte `key` is derived from the [`MasterKeyStore`] master key per purpose so a leak
/// of one sidecar's keystream is scoped.
///
/// Atomicity: writes go to `<file>.tmp` then `replaceItemAt(...)` (matches existing plaintext
/// sidecar pattern under `apps/ios/FamilyMesh/JsonStores.swift`).
struct EncryptedFileStore {
    let key: SymmetricKey
    let aadPurpose: String

    init(key: SymmetricKey, aadPurpose: String) {
        precondition(key.bitCount == 256, "EncryptedFileStore requires a 32-byte AES-256 key")
        self.key = key
        self.aadPurpose = aadPurpose
    }

    /// Returns plaintext bytes, or `nil` if the file does not exist / is corrupt / wrong key.
    func read(_ url: URL) -> Data? {
        guard let raw = try? Data(contentsOf: url) else { return nil }
        guard raw.count >= Self.magic.count + 2 + 12 + 16 else { return nil }
        for (i, b) in Self.magic.enumerated() where raw[i] != b { return nil }

        let aadLenStart = Self.magic.count
        let aadLen = (Int(raw[aadLenStart]) << 8) | Int(raw[aadLenStart + 1])
        let aadStart = aadLenStart + 2
        guard aadLen >= 0, aadStart + aadLen + 12 + 16 <= raw.count else { return nil }
        let aad = raw.subdata(in: aadStart ..< (aadStart + aadLen))
        guard String(data: aad, encoding: .utf8) == fullAad() else { return nil }

        let ivStart = aadStart + aadLen
        let iv = raw.subdata(in: ivStart ..< (ivStart + 12))
        let ct = raw.subdata(in: (ivStart + 12) ..< raw.count)

        // GCM combined form expected by AES.GCM is iv(12) || ciphertext || tag(16); split the
        // last 16 bytes off as the tag.
        guard ct.count >= 16 else { return nil }
        let tag = ct.subdata(in: (ct.count - 16) ..< ct.count)
        let ciphertext = ct.subdata(in: 0 ..< (ct.count - 16))

        do {
            let nonce = try AES.GCM.Nonce(data: iv)
            let box = try AES.GCM.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: tag)
            return try AES.GCM.open(box, using: key, authenticating: aad)
        } catch {
            return nil
        }
    }

    func readText(_ url: URL) -> String? {
        guard let bytes = read(url) else { return nil }
        return String(data: bytes, encoding: .utf8)
    }

    /// Atomic-rename write; `nil` plaintext deletes the target.
    func write(_ url: URL, plaintext: Data?) throws {
        guard let plaintext = plaintext else {
            if FileManager.default.fileExists(atPath: url.path) {
                try? FileManager.default.removeItem(at: url)
            }
            return
        }

        let aadBytes = Data(fullAad().utf8)
        var iv = Data(count: 12)
        let r = iv.withUnsafeMutableBytes {
            SecRandomCopyBytes(kSecRandomDefault, 12, $0.baseAddress!)
        }
        guard r == errSecSuccess else {
            throw NSError(domain: "EncryptedFileStore", code: -1, userInfo: nil)
        }
        let nonce = try AES.GCM.Nonce(data: iv)
        let sealed = try AES.GCM.seal(plaintext, using: key, nonce: nonce, authenticating: aadBytes)

        var out = Data()
        out.append(Self.magic)
        out.append(UInt8((aadBytes.count >> 8) & 0xff))
        out.append(UInt8(aadBytes.count & 0xff))
        out.append(aadBytes)
        out.append(iv)
        out.append(sealed.ciphertext)
        out.append(sealed.tag)

        let parent = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let tmp = parent.appendingPathComponent(url.lastPathComponent + ".tmp")
        try out.write(to: tmp, options: .atomic)
        if FileManager.default.fileExists(atPath: url.path) {
            _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp)
        } else {
            try FileManager.default.moveItem(at: tmp, to: url)
        }
    }

    func writeText(_ url: URL, text: String?) throws {
        try write(url, plaintext: text.map { Data($0.utf8) })
    }

    private func fullAad() -> String { "familymesh:v1:\(aadPurpose)" }

    private static let magic: Data = Data("FMV1".utf8)
}
