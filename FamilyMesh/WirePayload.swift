import Foundation
import Security

/// Runtime caps from relay `GET /capabilities` (defaults mirror relay before first sync).
enum WirePayloadLimits {
    static let defaultMaxDecoded = 20 * 1024 * 1024
    static let defaultMaxRelayAttachmentBodyBytes = 256 * 1024 * 1024
    private static let lock = NSLock()
    /// Guarded by `lock` on every read/write; `nonisolated(unsafe)` documents manual synchronization for Swift 6.
    nonisolated(unsafe) private static var decodedCap = defaultMaxDecoded
    nonisolated(unsafe) private static var plaintextStored = plaintextCap(forDecoded: defaultMaxDecoded)
    nonisolated(unsafe) private static var remoteSupportedStored = false
    nonisolated(unsafe) private static var maxRelayAttachmentBodyStored = defaultMaxRelayAttachmentBodyBytes
    nonisolated(unsafe) private static var livekitUrlStored: String?

    static var livekitUrl: String? {
        lock.lock()
        defer { lock.unlock() }
        return livekitUrlStored
    }

    private static func plaintextCap(forDecoded att: Int) -> Int {
        Int(ceil(Double(att) * 4.0 / 3.0)) + 524_288
    }

    static var maxAttachmentDecodedBytes: Int {
        lock.lock()
        defer { lock.unlock() }
        return decodedCap
    }

    static var maxPlaintextPayloadBytes: Int {
        lock.lock()
        defer { lock.unlock() }
        return plaintextStored
    }

    static var remoteAttachmentsSupported: Bool {
        lock.lock()
        defer { lock.unlock() }
        return remoteSupportedStored
    }

    static var maxRelayAttachmentBodyBytes: Int {
        lock.lock()
        defer { lock.unlock() }
        return maxRelayAttachmentBodyStored
    }

    static func applyFromRelay(
        maxAttachmentDecodedBytes: Int,
        plaintextHint: Int?,
        remoteAttachmentsSupported: Bool = false,
        maxRelayAttachmentBodyBytesHint: Int? = nil,
        livekitUrlHint: String? = nil,
    ) {
        let att = max(512 * 1024, maxAttachmentDecodedBytes)
        lock.lock()
        decodedCap = att
        plaintextStored = plaintextHint ?? plaintextCap(forDecoded: att)
        remoteSupportedStored = remoteAttachmentsSupported
        maxRelayAttachmentBodyStored = max(1024, min(512 * 1024 * 1024, maxRelayAttachmentBodyBytesHint ?? defaultMaxRelayAttachmentBodyBytes))
        let lk = livekitUrlHint?.trimmingCharacters(in: .whitespacesAndNewlines)
        livekitUrlStored = (lk?.isEmpty == false) ? lk : nil
        lock.unlock()
    }
}

/// Decoded file bytes in a `t: file` payload (must match desktop + Android + PROTOCOL_SPEC).
var maxAttachmentDecodedBytes: Int { WirePayloadLimits.maxAttachmentDecodedBytes }
var maxPlaintextBytes: Int { WirePayloadLimits.maxPlaintextPayloadBytes }
var remoteAttachmentsSupportedCaps: Bool { WirePayloadLimits.remoteAttachmentsSupported }
var maxRelayAttachmentBodyBytesCaps: Int { WirePayloadLimits.maxRelayAttachmentBodyBytes }

struct WireCall: Sendable {
    var op: String
    var callId: String
    var channelId: String
    var media: String?
    var mediaKey: String? = nil
    var livekitCandidates: [WireLiveKitCandidate] = []
    var selectedLiveKit: WireLiveKitCandidate?
}

struct WireLiveKitCandidate: Sendable {
    var relayId: String
    var relayUrl: String
    var livekitUrl: String
    var latencyBucketMs: String?
}

/// Incoming `call` wire envelope surfaced from `/sync` (for CallKit + in-app accept).
struct CallInviteNotice: Sendable {
    var channelId: String
    var callId: String
    var media: String?
    var mediaKey: String
    var senderFingerprint: String
    var livekitCandidates: [WireLiveKitCandidate] = []
    /// Relay envelope `createdAt` (ms). Used to ignore historical replays after full sync / DB migration.
    var inviteCreatedAtMs: Int64
}

enum WireCallPayloadError: Error {
    case invalidInviteMediaKey
    case mediaKeyIsInviteOnly
    case randomMediaKeyGenerationFailed
}

private let callMediaKeyBase64URLLength = 43
private let callMediaKeyAllowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-")

func isValidCallMediaKey(_ raw: String?) -> Bool {
    guard let key = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
          key.count == callMediaKeyBase64URLLength,
          key.rangeOfCharacter(from: callMediaKeyAllowed.inverted) == nil
    else { return false }
    let padded = key.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        .padding(toLength: ((key.count + 3) / 4) * 4, withPad: "=", startingAt: 0)
    return Data(base64Encoded: padded)?.count == 32
}

func generateCallMediaKey() throws -> String {
    var bytes = [UInt8](repeating: 0, count: 32)
    let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
    guard status == errSecSuccess else { throw WireCallPayloadError.randomMediaKeyGenerationFailed }
    return Data(bytes)
        .base64EncodedString()
        .replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
}

func encodeCallPayload(
    op: String,
    callId: String,
    channelId: String,
    media: String?,
    mediaKey: String? = nil,
    livekitCandidates: [WireLiveKitCandidate] = [],
    selectedLiveKit: WireLiveKitCandidate? = nil
) throws -> Data {
    let normalizedOp = op.trimmingCharacters(in: .whitespacesAndNewlines)
    let trimmedMediaKey = mediaKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if normalizedOp == "invite" {
        guard isValidCallMediaKey(trimmedMediaKey) else { throw WireCallPayloadError.invalidInviteMediaKey }
    } else if !trimmedMediaKey.isEmpty {
        throw WireCallPayloadError.mediaKeyIsInviteOnly
    }
    var o: [String: Any] = [
        "v": 1,
        "t": "call",
        "op": normalizedOp,
        "cid": callId,
        "ch": channelId,
    ]
    if let m = media?.trimmingCharacters(in: .whitespacesAndNewlines), !m.isEmpty {
        o["media"] = String(m.prefix(16))
    }
    if normalizedOp == "invite" {
        o["mk"] = trimmedMediaKey
    }
    if !livekitCandidates.isEmpty {
        o["lkc"] = livekitCandidates.prefix(8).map { c in
            liveKitCandidateJSON(c)
        }
    }
    if let selectedLiveKit {
        o["lks"] = liveKitCandidateJSON(selectedLiveKit)
    }
    return try JSONSerialization.data(withJSONObject: o)
}

private func liveKitCandidateJSON(_ c: WireLiveKitCandidate) -> [String: Any] {
    var o: [String: Any] = [
        "relayId": String(c.relayId.trimmingCharacters(in: .whitespacesAndNewlines).prefix(64)),
        "relayUrl": c.relayUrl.trimmingCharacters(in: .whitespacesAndNewlines),
        "livekitUrl": c.livekitUrl.trimmingCharacters(in: .whitespacesAndNewlines),
    ]
    if let b = c.latencyBucketMs?.trimmingCharacters(in: .whitespacesAndNewlines), !b.isEmpty {
        o["latencyBucketMs"] = String(b.prefix(24))
    }
    return o
}

private func parseLiveKitCandidate(_ raw: Any?) -> WireLiveKitCandidate? {
    guard let o = raw as? [String: Any] else { return nil }
    let relayId = (o["relayId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let relayUrl = (o["relayUrl"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let livekitUrl = (o["livekitUrl"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    guard !relayId.isEmpty, !relayUrl.isEmpty, !livekitUrl.isEmpty else { return nil }
    let latencyBucket = (o["latencyBucketMs"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
    return WireLiveKitCandidate(
        relayId: relayId,
        relayUrl: relayUrl,
        livekitUrl: livekitUrl,
        latencyBucketMs: latencyBucket?.isEmpty == true ? nil : latencyBucket
    )
}

struct DecodedWire: Sendable {
    var text: String
    var attachment: WireAttachment? = nil
    /// `r`/`wk` small reference payload — ciphertext lives on relay object storage.
    var attachmentRelay: WireAttachmentRelay? = nil
    var reaction: WireReaction? = nil
    var gctl: WireGctl? = nil
    var receipt: WireReadReceipt? = nil
    var call: WireCall? = nil
}

struct WireAttachmentRelay: Sendable {
    var mime: String
    var relayRef: String
    var wrapKeyB64: String
    var name: String?
}

struct WireAttachment: Sendable {
    var mime: String
    var dataUrl: String
    var name: String?
}

struct WireReaction: Sendable {
    var targetMessageId: String
    var emoji: String
    var remove: Bool
}

struct WireReadReceipt: Sendable {
    var channelId: String
    var messageId: String
    var atMs: Int64
}

enum WireGctl: Sendable {
    case xfer(channelId: String, newOwner: String)
    case del(channelId: String)
    case ren(channelId: String, newName: String)
    case add(channelId: String, member: String)
    case rm(channelId: String, member: String)
    case bgClear(channelId: String)
    case bgRemote(channelId: String, remote: WireAttachmentRelay)
    case avSet(channelId: String, dataUrl: String)
    case avClear(channelId: String)
}

private func jsonString(_ obj: [String: Any]) -> Data {
    (try? JSONSerialization.data(withJSONObject: obj)) ?? Data()
}

/// JSON `v` may be Int, Double, or NSNumber depending on platform / serialization.
private func wireVersionIsOne(_ o: [String: Any]) -> Bool {
    switch o["v"] {
    case let i as Int: return i == 1
    case let d as Double: return d == 1
    case let n as NSNumber: return n.intValue == 1
    default: return false
    }
}

func encodeTextPayload(_ text: String) -> Data {
    let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
    let o: [String: Any] = ["v": 1, "t": "text", "b": t]
    return jsonString(o)
}

func encodeFilePayload(mime: String, base64: String, caption: String?, name: String?) -> Data {
    var o: [String: Any] = ["v": 1, "t": "file", "m": String(mime.prefix(120)), "d": base64]
    if let c = caption?.trimmingCharacters(in: .whitespacesAndNewlines), !c.isEmpty { o["c"] = c }
    if let n = name?.trimmingCharacters(in: .whitespacesAndNewlines), !n.isEmpty { o["n"] = String(n.prefix(200)) }
    return jsonString(o)
}

func encodeRemoteAttachmentPayload(mime: String, relayRef: String, wrapKeyB64: String, caption: String?, name: String?) -> Data {
    let r = relayRef.trimmingCharacters(in: .whitespacesAndNewlines)
    let wk = wrapKeyB64.trimmingCharacters(in: .whitespacesAndNewlines)
    precondition(!r.isEmpty && !wk.isEmpty, "remote attachment requires ref + wrapped key")
    var o: [String: Any] = ["v": 1, "t": "file", "m": String(mime.prefix(120)), "r": r, "wk": wk]
    if let c = caption?.trimmingCharacters(in: .whitespacesAndNewlines), !c.isEmpty { o["c"] = c }
    if let n = name?.trimmingCharacters(in: .whitespacesAndNewlines), !n.isEmpty { o["n"] = String(n.prefix(200)) }
    return jsonString(o)
}

func encodeReactionPayload(targetMessageId: String, emoji: String, remove: Bool) -> Data {
    var o: [String: Any] = [
        "v": 1, "t": "react",
        "mid": targetMessageId.trimmingCharacters(in: .whitespacesAndNewlines),
        "e": String(emoji.trimmingCharacters(in: .whitespacesAndNewlines).prefix(16)),
    ]
    if remove { o["rm"] = true }
    return jsonString(o)
}

func encodeGctlTransfer(channelId: String, newOwner: String) -> Data {
    let o: [String: Any] = [
        "v": 1, "t": "gctl", "op": "xfer",
        "ch": channelId.trimmingCharacters(in: .whitespacesAndNewlines),
        "to": newOwner.trimmingCharacters(in: .whitespacesAndNewlines),
    ]
    return jsonString(o)
}

func encodeGctlDelete(channelId: String) -> Data {
    let o: [String: Any] = [
        "v": 1, "t": "gctl", "op": "del",
        "ch": channelId.trimmingCharacters(in: .whitespacesAndNewlines),
    ]
    return jsonString(o)
}

func encodeGctlRename(channelId: String, newName: String) -> Data {
    let o: [String: Any] = [
        "v": 1, "t": "gctl", "op": "ren",
        "ch": channelId.trimmingCharacters(in: .whitespacesAndNewlines),
        "nm": String(newName.trimmingCharacters(in: .whitespacesAndNewlines).prefix(60)),
    ]
    return jsonString(o)
}

func encodeGctlAddMember(channelId: String, memberFingerprint: String) -> Data {
    let o: [String: Any] = [
        "v": 1, "t": "gctl", "op": "add",
        "ch": channelId.trimmingCharacters(in: .whitespacesAndNewlines),
        "fp": memberFingerprint.trimmingCharacters(in: .whitespacesAndNewlines),
    ]
    return jsonString(o)
}

func encodeGctlRemoveMember(channelId: String, memberFingerprint: String) -> Data {
    let o: [String: Any] = [
        "v": 1, "t": "gctl", "op": "rm",
        "ch": channelId.trimmingCharacters(in: .whitespacesAndNewlines),
        "fp": memberFingerprint.trimmingCharacters(in: .whitespacesAndNewlines),
    ]
    return jsonString(o)
}

func encodeGctlSetAvatar(channelId: String, dataUrl: String) -> Data {
    return jsonString(["v": 1, "t": "gctl", "op": "av", "ch": channelId.trimmingCharacters(in: .whitespaces), "d": dataUrl])
}

func encodeGctlClearAvatar(channelId: String) -> Data {
    return jsonString(["v": 1, "t": "gctl", "op": "av", "ch": channelId.trimmingCharacters(in: .whitespaces), "clr": true])
}

func encodeGctlChatBackgroundClear(channelId: String) -> Data {
    let o: [String: Any] = [
        "v": 1, "t": "gctl", "op": "bg",
        "ch": channelId.trimmingCharacters(in: .whitespacesAndNewlines),
        "clr": true,
    ]
    return jsonString(o)
}

func encodeGctlChatBackgroundRemote(channelId: String, mime: String, relayRef: String, wrapKeyB64: String) -> Data {
    let ch = channelId.trimmingCharacters(in: .whitespacesAndNewlines)
    let m = String(mime.trimmingCharacters(in: .whitespacesAndNewlines).prefix(120))
    let r = relayRef.trimmingCharacters(in: .whitespacesAndNewlines)
    let wk = wrapKeyB64.trimmingCharacters(in: .whitespacesAndNewlines)
    precondition(!ch.isEmpty && !m.isEmpty && !r.isEmpty && !wk.isEmpty, "Invalid chat background control")
    let o: [String: Any] = [
        "v": 1, "t": "gctl", "op": "bg",
        "ch": ch,
        "m": m,
        "r": r,
        "wk": wk,
    ]
    return jsonString(o)
}

func encodeReadReceiptPayload(channelId: String, messageId: String, atMs: Int64) -> Data {
    let o: [String: Any] = [
        "v": 1, "t": "rcpt", "op": "read",
        "ch": channelId.trimmingCharacters(in: .whitespacesAndNewlines),
        "mid": messageId.trimmingCharacters(in: .whitespacesAndNewlines),
        "at": atMs,
    ]
    return jsonString(o)
}

func readReceiptAppliesToLocalThread(
    receiptChannelId: String,
    localThreadId: String,
    selfFingerprint: String
) -> Bool {
    let ch = receiptChannelId.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !ch.isEmpty, localThreadId.hasPrefix("dm:") else { return false }
    return ch == localThreadId || ch == "dm:\(selfFingerprint)"
}

func decodeWirePayload(_ bytes: Data) -> DecodedWire {
    guard let s = String(data: bytes, encoding: .utf8) else {
        return DecodedWire(text: "")
    }
    let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
    // Key order in JSON is not guaranteed (e.g. JSONSerialization may emit b before v).
    guard trimmed.first == "{",
          let o = try? JSONSerialization.jsonObject(with: Data(trimmed.utf8)) as? [String: Any],
          wireVersionIsOne(o)
    else {
        return DecodedWire(text: s)
    }
    switch o["t"] as? String {
    case "text":
        return DecodedWire(text: o["b"] as? String ?? "")
    case "file":
        guard let mime = o["m"] as? String else {
            return DecodedWire(text: s)
        }
        let cap = o["c"] as? String ?? ""
        let name = (o["n"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let rRaw = (o["r"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let wkRaw = (o["wk"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !rRaw.isEmpty, !wkRaw.isEmpty {
            return DecodedWire(text: cap, attachmentRelay: WireAttachmentRelay(mime: mime, relayRef: rRaw, wrapKeyB64: wkRaw, name: name))
        }
        guard let d = o["d"] as? String else {
            return DecodedWire(text: s)
        }
        let dataUrl = "data:\(mime);base64,\(d)"
        return DecodedWire(text: cap, attachment: WireAttachment(mime: mime, dataUrl: dataUrl, name: name))
    case "react":
        guard let mid = o["mid"] as? String, let e = o["e"] as? String else {
            return DecodedWire(text: s)
        }
        return DecodedWire(text: "", reaction: WireReaction(targetMessageId: mid, emoji: e, remove: o["rm"] as? Bool ?? false))
    case "gctl":
        guard let ch = o["ch"] as? String else { return DecodedWire(text: s) }
        switch o["op"] as? String {
        case "xfer":
            guard let to = o["to"] as? String else { return DecodedWire(text: s) }
            return DecodedWire(text: "", gctl: .xfer(channelId: ch.trimmingCharacters(in: .whitespacesAndNewlines), newOwner: to.trimmingCharacters(in: .whitespacesAndNewlines)))
        case "del":
            return DecodedWire(text: "", gctl: .del(channelId: ch.trimmingCharacters(in: .whitespacesAndNewlines)))
        case "ren":
            guard let nm = o["nm"] as? String else { return DecodedWire(text: s) }
            return DecodedWire(text: "", gctl: .ren(channelId: ch.trimmingCharacters(in: .whitespacesAndNewlines), newName: String(nm.prefix(60))))
        case "add":
            guard let fp = o["fp"] as? String, !fp.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return DecodedWire(text: s)
            }
            return DecodedWire(text: "", gctl: .add(channelId: ch.trimmingCharacters(in: .whitespacesAndNewlines), member: fp.trimmingCharacters(in: .whitespacesAndNewlines)))
        case "rm":
            guard let fp = o["fp"] as? String, !fp.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return DecodedWire(text: s)
            }
            return DecodedWire(text: "", gctl: .rm(channelId: ch.trimmingCharacters(in: .whitespacesAndNewlines), member: fp.trimmingCharacters(in: .whitespacesAndNewlines)))
        case "bg":
            let chTrim = ch.trimmingCharacters(in: .whitespacesAndNewlines)
            if (o["clr"] as? Bool) == true {
                return DecodedWire(text: "", gctl: .bgClear(channelId: chTrim))
            }
            let m = (o["m"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let r = (o["r"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let wk = (o["wk"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !m.isEmpty, !r.isEmpty, !wk.isEmpty {
                return DecodedWire(text: "", gctl: .bgRemote(channelId: chTrim, remote: WireAttachmentRelay(mime: String(m.prefix(120)), relayRef: r, wrapKeyB64: wk, name: nil)))
            }
            return DecodedWire(text: s)
        case "av":
            let chTrim = ch.trimmingCharacters(in: .whitespacesAndNewlines)
            if (o["clr"] as? Bool) == true {
                return DecodedWire(text: "", gctl: .avClear(channelId: chTrim))
            }
            if let d = (o["d"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), d.hasPrefix("data:image/") {
                return DecodedWire(text: "", gctl: .avSet(channelId: chTrim, dataUrl: d))
            }
            return DecodedWire(text: s)
        default:
            return DecodedWire(text: s)
        }
    case "call":
        guard let op = (o["op"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !op.isEmpty,
              let cid = (o["cid"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !cid.isEmpty,
              let ch = (o["ch"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !ch.isEmpty
        else { return DecodedWire(text: s) }
        let media = (o["media"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let mediaKey = (o["mk"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        if op == "invite" {
            if let mediaKey, !mediaKey.isEmpty, !isValidCallMediaKey(mediaKey) {
                return DecodedWire(text: s)
            }
        } else if let mediaKey, !mediaKey.isEmpty {
            return DecodedWire(text: s)
        }
        let livekitCandidates = ((o["lkc"] as? [Any]) ?? [])
            .compactMap { parseLiveKitCandidate($0) }
            .prefix(8)
            .map { $0 }
        let selectedLiveKit = parseLiveKitCandidate(o["lks"])
        let preview: String
        switch op {
        case "invite":
            switch media {
            case "video": preview = "Video call"
            case "av": preview = "Voice + video call"
            default: preview = "Voice call"
            }
        case "end": preview = "Call ended"
        case "accept": preview = "Call accepted"
        case "decline": preview = "Call declined"
        default: preview = "Call (\(op))"
        }
        return DecodedWire(
            text: preview,
            call: WireCall(
                op: op,
                callId: cid,
                channelId: ch,
                media: media?.isEmpty == true ? nil : media,
                mediaKey: mediaKey?.isEmpty == true ? nil : mediaKey,
                livekitCandidates: livekitCandidates,
                selectedLiveKit: selectedLiveKit
            )
        )
    case "rcpt":
        guard (o["op"] as? String) == "read",
              let chRaw = o["ch"] as? String,
              let midRaw = o["mid"] as? String
        else { return DecodedWire(text: s) }
        let ch = chRaw.trimmingCharacters(in: .whitespacesAndNewlines)
        let mid = midRaw.trimmingCharacters(in: .whitespacesAndNewlines)
        let at: Int64 =
            if let x = o["at"] as? Int64 { x }
            else if let i = o["at"] as? Int { Int64(i) }
            else if let d = o["at"] as? Double { Int64(d) }
            else if let n = o["at"] as? NSNumber { n.int64Value }
            else { 0 }
        guard !ch.isEmpty, !mid.isEmpty, at > 0 else { return DecodedWire(text: s) }
        return DecodedWire(text: "", receipt: WireReadReceipt(channelId: ch, messageId: mid, atMs: at))
    default:
        return DecodedWire(text: s)
    }
}
