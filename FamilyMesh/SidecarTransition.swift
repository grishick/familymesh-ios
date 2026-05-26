import Foundation
import CryptoKit

/// Lossless re-encryption / decryption of JSON sidecars during a Threat Mode transition.
///
/// Each entry pairs a relative file name (under the app support root) with its
/// `EncryptedFileStore` AAD purpose. The migration reads the file via the **old** scheme
/// (plaintext if `oldKey` is `nil`, AES-256-GCM otherwise) and writes the bytes back via
/// the **new** scheme (plaintext if `newKey` is `nil`, AES-256-GCM otherwise). All writes
/// go through atomic `replaceItemAt` so a crash in the middle leaves the on-disk copy in a
/// consistent state — either fully old or fully new.
///
/// Files that don't exist are skipped. Files that exist but fail to decrypt with the old
/// key (corrupt / wrong key) are left untouched so the user can recover manually.
enum SidecarTransition {
    /// `(file name, EncryptedFileStore.aadPurpose)` pairs for every sidecar the iOS client
    /// may persist. Keep in sync with `AppViewModel.rebindStoresForActiveMode`.
    static let sidecars: [(String, String)] = [
        ("group-names.json", "group-names"),
        ("left-groups.json", "left-groups"),
        ("peer-display.json", "peer-display"),
        ("call-log.json", "call-log"),
        ("read-receipts.json", "read-receipts"),
        ("read-receipt-outbound-ack.json", "read-receipt-outbound-ack"),
        ("last-seen-threads.json", "last-seen-threads"),
        ("dm-chat-backgrounds.json", "dm-chat-backgrounds"),
        ("relay-history-cursor.json", "relay-history-cursor"),
        ("state.json", "local-state"),
    ]

    static func migrate(rootDir: URL, oldKey: Data?, newKey: Data?, progress: ((String) -> Void)? = nil) throws {
        if oldKey == nil && newKey == nil { return }
        if let oldKey { precondition(oldKey.count == 32, "SidecarTransition: oldKey must be 32 bytes") }
        if let newKey { precondition(newKey.count == 32, "SidecarTransition: newKey must be 32 bytes") }

        let sidecarCount = sidecars.count
        for (index, pair) in sidecars.enumerated() {
            let (name, purpose) = pair
            progress?("Re-encrypting settings file \(index + 1) of \(sidecarCount)…")
            let url = rootDir.appendingPathComponent(name)
            try migrateFile(url: url, purpose: purpose, oldKey: oldKey, newKey: newKey)
        }
        
        // Migrate attachments directory
        let attachmentsDir = rootDir.appendingPathComponent("attachments")
        try migrateDirectory(dir: attachmentsDir, purpose: "attachments", oldKey: oldKey, newKey: newKey, progress: progress)
    }

    private static func migrateFile(url: URL, purpose: String, oldKey: Data?, newKey: Data?) throws {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              (attrs[.size] as? NSNumber)?.intValue ?? 0 > 0
        else { return }

        let plaintext: Data?
        if let oldKey {
            let sub = MasterKeyStore.subKeyFromMasterKey(oldKey, purpose: purpose)
            let efs = EncryptedFileStore(key: sub, aadPurpose: purpose)
            plaintext = efs.read(url)
        } else {
            plaintext = try? Data(contentsOf: url)
        }
        guard let plaintext else { return }

        if let newKey {
            let sub = MasterKeyStore.subKeyFromMasterKey(newKey, purpose: purpose)
            let efs = EncryptedFileStore(key: sub, aadPurpose: purpose)
            try efs.write(url, plaintext: plaintext)
        } else {
            writePlaintextAtomic(url, data: plaintext)
        }
    }

    private static func migrateDirectory(dir: URL, purpose: String, oldKey: Data?, newKey: Data?, progress: ((String) -> Void)?) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: dir.path),
              let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        else { return }

        let blobs = files.filter { $0.pathExtension == "blob" }
        for (index, fileUrl) in blobs.enumerated() {
            progress?("Re-encrypting attachment \(index + 1) of \(blobs.count)…")
            try migrateFile(url: fileUrl, purpose: purpose, oldKey: oldKey, newKey: newKey)
        }
    }

    private static func writePlaintextAtomic(_ url: URL, data: Data) {
        let parent = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let tmp = parent.appendingPathComponent(url.lastPathComponent + ".tmp")
        do {
            try data.write(to: tmp, options: .atomic)
            if FileManager.default.fileExists(atPath: url.path) {
                _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp)
            } else {
                try FileManager.default.moveItem(at: tmp, to: url)
            }
        } catch {
            try? FileManager.default.removeItem(at: tmp)
        }
    }
}
