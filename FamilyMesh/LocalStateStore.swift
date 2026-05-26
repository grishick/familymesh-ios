import Foundation

/// Persists peer + channel rows (`state.json`), same role as desktop / Android.
///
/// In non-`housecat` Threat Modes the on-disk bytes are wrapped through the optional
/// [EncryptedFileStore] (AES-256-GCM with the per-purpose subkey from `MasterKeyStore`).
/// In `housecat`, or whenever the master key is locked at construction time, `enc` is
/// `nil` and we read/write the file as plaintext (legacy behavior).
final class LocalStateStore: @unchecked Sendable {
    struct StateSnapshot: Sendable {
        var peers: [String: PeerStateRow]
        var channels: [String: ChannelRow]
    }

    private let fileURL: URL
    private var enc: EncryptedFileStore?

    init(rootDir: URL, enc: EncryptedFileStore? = nil) {
        fileURL = rootDir.appendingPathComponent("state.json", isDirectory: false)
        self.enc = enc
    }

    /// Re-point the store at a different `EncryptedFileStore` (or `nil` for plaintext) after a
    /// Threat Mode transition. The next read/write picks up the new key automatically.
    func setEnc(_ enc: EncryptedFileStore?) {
        self.enc = enc
    }

    func loadAll() -> StateSnapshot {
        guard let data = readSidecarData(fileURL, enc),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return StateSnapshot(peers: [:], channels: [:])
        }
        var peers: [String: PeerStateRow] = [:]
        if let po = root["peers"] as? [String: Any] {
            for (k, v) in po {
                guard let o = v as? [String: Any] else { continue }
                peers[k] = PeerStateRow(
                    fingerprint: o["fingerprint"] as? String ?? k,
                    publicKey: o["publicKey"] as? String ?? "",
                    nextSendCounter: o["nextSendCounter"] as? Int ?? 0,
                    nextRecvCounter: o["nextRecvCounter"] as? Int ?? 0
                )
            }
        }
        var channels: [String: ChannelRow] = [:]
        if let co = root["channels"] as? [String: Any] {
            for (k, v) in co {
                guard let o = v as? [String: Any] else { continue }
                let mem = o["memberFingerprints"] as? [String] ?? []
                let owner = o["ownerFingerprint"] as? String
                let bgObj = o["chatBackgroundRemote"] as? [String: Any]
                let bg: ChatBackgroundRemote? = {
                    guard let bgObj else { return nil }
                    let mime = (bgObj["mime"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    let ref = (bgObj["relayRef"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    let wk = (bgObj["wrapKeyB64"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    if !mime.isEmpty, !ref.isEmpty, !wk.isEmpty {
                        return ChatBackgroundRemote(mime: mime, relayRef: ref, wrapKeyB64: wk)
                    }
                    return nil
                }()
                channels[k] = ChannelRow(
                    id: o["id"] as? String ?? k,
                    name: o["name"] as? String ?? "Group",
                    memberFingerprints: mem,
                    createdAt: (o["createdAt"] as? Int64) ?? Int64(o["createdAt"] as? Int ?? 0),
                    ownerFingerprint: (owner?.isEmpty == false) ? owner : nil,
                    chatBackgroundRemote: bg,
                    chatBackgroundRemotePresent: true
                )
            }
        }
        return StateSnapshot(peers: peers, channels: channels)
    }

    func saveAll(_ snapshot: StateSnapshot) {
        var peersObj: [String: Any] = [:]
        for (k, p) in snapshot.peers {
            peersObj[k] = [
                "fingerprint": p.fingerprint,
                "publicKey": p.publicKey,
                "nextSendCounter": p.nextSendCounter,
                "nextRecvCounter": p.nextRecvCounter,
            ]
        }
        var chObj: [String: Any] = [:]
        for (k, c) in snapshot.channels {
            var o: [String: Any] = [
                "id": c.id,
                "name": c.name,
                "memberFingerprints": c.memberFingerprints,
                "createdAt": c.createdAt,
            ]
            if let ow = c.ownerFingerprint { o["ownerFingerprint"] = ow }
            if let bg = c.chatBackgroundRemote {
                o["chatBackgroundRemote"] = [
                    "mime": bg.mime,
                    "relayRef": bg.relayRef,
                    "wrapKeyB64": bg.wrapKeyB64,
                ]
            }
            chObj[k] = o
        }
        let root: [String: Any] = ["peers": peersObj, "channels": chObj]
        guard let data = try? JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys])
        else { return }
        writeSidecarData(fileURL, enc, data)
    }
}
