import Foundation

/// Snapshot + restore the small set of files that a Threat Mode transition mutates so the
/// data phase can roll back to the previous mode if anything throws.
///
/// Lifecycle:
///
///  1. ``backup()``: copy each tracked file to `<original>.pre-transition.bak` (skipping files
///     that don't exist — restoring "missing" is `removeItem(at:)` of the new file).
///  2. The caller runs the data phase (`chat.sqlite3` re-key via `sqlcipher_export`, sidecar
///     migration via ``SidecarTransition/migrate(rootDir:oldKey:newKey:)``, deletion of
///     legacy `.fmenc` files).
///  3. On success: ``commit()`` deletes every `.pre-transition.bak`.
///  4. On failure: ``restore()`` atomically renames every `.pre-transition.bak` back over the
///     original (or removes the original when no backup existed).
///
/// The crash-resume path (``ThreatModeTransitionMarker/recoverIfNeeded()``) consults the
/// on-disk marker plus ``ThreatModeSettings`` so it either rolls back from
/// ``.pre-transition.bak`` (process died mid-transition while the persisted mode is still
/// the source) or deletes stale backups (target mode already committed but ``commit()`` did
/// not run).
struct TransitionBackup {
    let files: [URL]

    static let backupSuffix = ".pre-transition.bak"

    /// Same tracked set as ``AppViewModel/applyDestructiveThreatModeTransition(from:to:unlock:red:)``.
    static func threatTransitionTrackedFiles(rootDir: URL) -> [URL] {
        var tracked: [URL] = [
            rootDir.appendingPathComponent("chat.sqlite3"),
            rootDir.appendingPathComponent("chat.sqlite3-wal"),
            rootDir.appendingPathComponent("chat.sqlite3-shm"),
        ]
        for (name, _) in SidecarTransition.sidecars {
            tracked.append(rootDir.appendingPathComponent(name))
        }
        tracked.append(rootDir.appendingPathComponent("identity-secrets.fmenc"))
        tracked.append(rootDir.appendingPathComponent("local-account-secrets.fmenc"))
        
        let attachmentsDir = rootDir.appendingPathComponent("attachments")
        if let files = try? FileManager.default.contentsOfDirectory(at: attachmentsDir, includingPropertiesForKeys: nil) {
            for f in files {
                if f.pathExtension == "blob" {
                    tracked.append(f)
                }
            }
        }
        
        return tracked
    }

    static func anyPreTransitionBackups(in rootDir: URL) -> Bool {
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: rootDir.path) else {
            return false
        }
        return entries.contains { $0.hasSuffix(Self.backupSuffix) }
    }

    func backup() {
        for f in files {
            let bak = bakURL(for: f)
            try? FileManager.default.removeItem(at: bak)
            guard FileManager.default.fileExists(atPath: f.path) else { continue }
            let parent = bak.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            try? FileManager.default.copyItem(at: f, to: bak)
        }
    }

    func restore() {
        for f in files {
            let bak = bakURL(for: f)
            if FileManager.default.fileExists(atPath: bak.path) {
                if FileManager.default.fileExists(atPath: f.path) {
                    try? FileManager.default.removeItem(at: f)
                }
                do {
                    try FileManager.default.moveItem(at: bak, to: f)
                } catch {
                    try? FileManager.default.copyItem(at: bak, to: f)
                    try? FileManager.default.removeItem(at: bak)
                }
            } else if FileManager.default.fileExists(atPath: f.path) {
                try? FileManager.default.removeItem(at: f)
            }
        }
    }

    func commit() {
        for f in files {
            let bak = bakURL(for: f)
            try? FileManager.default.removeItem(at: bak)
        }
    }

    private func bakURL(for f: URL) -> URL {
        f.deletingLastPathComponent().appendingPathComponent(f.lastPathComponent + Self.backupSuffix)
    }
}
