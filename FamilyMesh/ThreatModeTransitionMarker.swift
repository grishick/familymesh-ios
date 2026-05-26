import Foundation

/// Crash-resilience marker for Threat Mode transitions (plan §235).
///
/// Layout: `<rootDir>/threat-mode.transition.json`.
///
/// ```json
/// { "v": 1, "from": "housecat", "to": "indoorOutdoor", "startedAtMs": 1747200000000 }
/// ```
///
/// Lifecycle:
///  - ``write(from:to:)`` before the transition starts.
///  - ``clear()`` once every step (chat DB rebuild, sidecars, master key swap, mode flip)
///    has completed without throwing.
///  - ``recoverIfNeeded()`` at boot. If the marker is still present, we reconcile
///    ``TransitionBackup`` snapshots with ``ThreatModeSettings`` (see implementation), delete
///    leftover `*.transition.tmp` files, then clear the marker.
///
/// Resume policy: the **in-process** path rolls back on throw via ``TransitionBackup/restore()``.
/// If the process is **killed** mid-transition, ``recoverIfNeeded()`` either restores from
/// ``.pre-transition.bak`` when the persisted Threat Mode is still the transition **source**, or
/// deletes stale backups when the mode already matches the transition **target** (success path
/// interrupted after the mode flip but before ``TransitionBackup/commit()``). Never delete
/// backups blindly while still on the source mode — that left encrypted `chat.sqlite3` with a
/// housecat-configured opener and caused crashes after lock-screen interruptions.
struct ThreatModeTransitionMarker {
    let rootDir: URL

    private var markerURL: URL { rootDir.appendingPathComponent("threat-mode.transition.json") }

    func write(from: ThreatMode, to: ThreatMode) {
        let payload: [String: Any] = [
            "v": 1,
            "from": from.rawValue,
            "to": to.rawValue,
            "startedAtMs": Int(Date().timeIntervalSince1970 * 1000),
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: []) else { return }
        let tmp = rootDir.appendingPathComponent("threat-mode.transition.json.tmp")
        try? FileManager.default.createDirectory(at: rootDir, withIntermediateDirectories: true)
        do {
            try data.write(to: tmp, options: .atomic)
            if FileManager.default.fileExists(atPath: markerURL.path) {
                _ = try FileManager.default.replaceItemAt(markerURL, withItemAt: tmp)
            } else {
                try FileManager.default.moveItem(at: tmp, to: markerURL)
            }
        } catch {
            try? FileManager.default.removeItem(at: tmp)
        }
    }

    func clear() {
        try? FileManager.default.removeItem(at: markerURL)
    }

    func recoverIfNeeded() {
        guard FileManager.default.fileExists(atPath: markerURL.path) else { return }
        #if DEBUG
        print("[ThreatModeTransitionMarker] Found stale transition marker; reconciling backups if needed.")
        #endif

        let tracked = TransitionBackup.threatTransitionTrackedFiles(rootDir: rootDir)
        let backup = TransitionBackup(files: tracked)
        let hasBackups = TransitionBackup.anyPreTransitionBackups(in: rootDir)

        var markerFrom: ThreatMode?
        var markerTo: ThreatMode?
        if let data = try? Data(contentsOf: markerURL),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let fromRaw = obj["from"] as? String,
           let toRaw = obj["to"] as? String {
            markerFrom = ThreatMode(rawValue: fromRaw)
            markerTo = ThreatMode(rawValue: toRaw)
        }

        let current = ThreatModeSettings.shared.mode
        if hasBackups {
            if let mto = markerTo, current == mto {
                // Data + mode flip succeeded; only backup deletion was skipped.
                backup.commit()
            } else if let mfrom = markerFrom, current == mfrom {
                // Still on source mode: disk may be partially updated — roll back from snapshots.
                backup.restore()
            } else {
                // Diverged or unreadable marker; avoid destructive restore.
                backup.commit()
            }
        }

        let staleNames: [String] = [
            "chat.sqlite3.transition.tmp",
            "chat.sqlite3.transition.tmp-wal",
            "chat.sqlite3.transition.tmp-shm",
            "state.json.tmp",
            "group-names.json.tmp",
            "left-groups.json.tmp",
            "peer-display.json.tmp",
            "read-receipts.json.tmp",
            "read-receipt-outbound-ack.json.tmp",
            "last-seen-threads.json.tmp",
            "dm-chat-backgrounds.json.tmp",
            "call-log.json.tmp",
            "relay-history-cursor.json.tmp",
            "identity-secrets.fmenc.tmp",
            "local-account-secrets.fmenc.tmp",
        ]
        for name in staleNames {
            let url = rootDir.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: url.path) {
                try? FileManager.default.removeItem(at: url)
            }
        }
        clear()
    }
}
