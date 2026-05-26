import Foundation

/// One row in the local call history (per identity, capped).
struct CallLogEntry: Sendable, Identifiable, Equatable {
    /// Composite for SwiftUI list keys; matches per-call uniqueness.
    var id: String { "\(callId):\(startedAtMs)" }
    var callId: String
    var channelId: String
    /// DM threads: the peer fingerprint. Group threads: invite sender (or any other member).
    var peerFingerprint: String
    /// "out" or "in".
    var direction: String
    /// "audio" | "video" | "av" — preserved across redials.
    var media: String
    var startedAtMs: Int64
    var endedAtMs: Int64?
    /// Incoming call that was never accepted (declined locally or canceled by peer).
    var missed: Bool
}

/// `call-log.json` — owner fingerprint → newest-first array of [CallLogEntry] (cap [maxEntries]).
final class CallLogStore: @unchecked Sendable {
    private let fileURL: URL
    private let lock = NSLock()
    private let maxEntries: Int
    private var enc: EncryptedFileStore?

    init(rootDir: URL, maxEntries: Int = 200, enc: EncryptedFileStore? = nil) {
        self.fileURL = rootDir.appendingPathComponent("call-log.json")
        self.maxEntries = maxEntries
        self.enc = enc
    }

    /// Re-point the store at a different `EncryptedFileStore` after a Threat Mode transition.
    func setEnc(_ enc: EncryptedFileStore?) {
        lock.lock(); defer { lock.unlock() }
        self.enc = enc
    }

    func load(identityFingerprint: String) -> [CallLogEntry] {
        lock.lock()
        defer { lock.unlock() }
        guard let data = readSidecarData(fileURL, enc),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (root["v"] as? Int) == 1,
              let entries = (root["entries"] as? [String: Any])?[identityFingerprint] as? [[String: Any]]
        else { return [] }
        var out: [CallLogEntry] = []
        out.reserveCapacity(entries.count)
        for o in entries {
            let callId = (o["callId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let channelId = (o["channelId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if callId.isEmpty || channelId.isEmpty { continue }
            let peerFp = (o["peerFingerprint"] as? String) ?? ""
            let direction = (o["direction"] as? String) ?? "out"
            let media = (o["media"] as? String) ?? "audio"
            let startedAtMs = readInt64(o["startedAtMs"])
            let endedAtMs: Int64?
            if let v = o["endedAtMs"] {
                endedAtMs = readInt64(v)
            } else {
                endedAtMs = nil
            }
            let missed = (o["missed"] as? Bool) ?? false
            out.append(
                CallLogEntry(
                    callId: callId,
                    channelId: channelId,
                    peerFingerprint: peerFp,
                    direction: direction,
                    media: media,
                    startedAtMs: startedAtMs,
                    endedAtMs: endedAtMs,
                    missed: missed
                )
            )
        }
        return out.sorted { $0.startedAtMs > $1.startedAtMs }
    }

    func save(identityFingerprint: String, entries: [CallLogEntry]) {
        lock.lock()
        defer { lock.unlock() }
        let capped = Array(entries.sorted { $0.startedAtMs > $1.startedAtMs }.prefix(maxEntries))
        var root: [String: Any] = [:]
        if let data = readSidecarData(fileURL, enc),
           let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        {
            root = parsed
        }
        root["v"] = 1
        var byOwner = (root["entries"] as? [String: Any]) ?? [:]
        var arr: [[String: Any]] = []
        arr.reserveCapacity(capped.count)
        for e in capped {
            var o: [String: Any] = [
                "callId": e.callId,
                "channelId": e.channelId,
                "peerFingerprint": e.peerFingerprint,
                "direction": e.direction,
                "media": e.media,
                "startedAtMs": e.startedAtMs,
                "missed": e.missed,
            ]
            if let ended = e.endedAtMs { o["endedAtMs"] = ended }
            arr.append(o)
        }
        byOwner[identityFingerprint] = arr
        root["entries"] = byOwner
        guard let data = try? JSONSerialization.data(withJSONObject: root) else { return }
        writeSidecarData(fileURL, enc, data)
    }

    private func readInt64(_ v: Any?) -> Int64 {
        if let i = v as? Int64 { return i }
        if let n = v as? NSNumber { return n.int64Value }
        if let i = v as? Int { return Int64(i) }
        if let d = v as? Double { return Int64(d) }
        return 0
    }
}
