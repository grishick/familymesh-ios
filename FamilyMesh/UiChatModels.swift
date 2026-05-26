import Foundation

struct AttachmentUi: Equatable, Sendable {
    var mime: String
    var dataUrl: String
    var name: String?
}

struct ReactionEventUi: Equatable, Sendable {
    var targetId: String
    var emoji: String
    var remove: Bool?
}

enum SystemEventUi: Equatable, Sendable {
    case ownershipTransferred(newOwnerFingerprint: String)
    case groupDeleted
    case groupRenamed(newName: String)
}

struct UiMessage: Equatable, Identifiable, Sendable {
    var id: String
    var channelId: String
    var sender: String
    var text: String
    var at: Int64
    var channelName: String?
    var reactionEvent: ReactionEventUi?
    var systemEvent: SystemEventUi?
    var attachment: AttachmentUi?
    var reactions: [String: [String]] = [:]
    /// True until this device’s `POST /ingest` succeeds for this client-generated `id`.
    var pendingRelayDelivery: Bool = false
}

enum UiMessageCodec {
    static func toDict(_ m: UiMessage) -> [String: Any] {
        var o: [String: Any] = [
            "id": m.id,
            "channelId": m.channelId,
            "sender": m.sender,
            "text": m.text,
            "at": m.at,
        ]
        if let cn = m.channelName, !cn.isEmpty { o["channelName"] = cn }
        if let a = m.attachment {
            var ao: [String: Any] = ["mime": a.mime, "dataUrl": a.dataUrl]
            ao["name"] = a.name ?? NSNull()
            o["attachment"] = ao
        }
        if !m.reactions.isEmpty {
            var ro: [String: Any] = [:]
            for (emoji, fps) in m.reactions { ro[emoji] = fps }
            o["reactions"] = ro
        }
        if m.pendingRelayDelivery { o["pendingRelay"] = true }
        return o
    }

    static func fromDict(_ o: [String: Any]) -> UiMessage? {
        guard let id = o["id"] as? String,
              let channelId = o["channelId"] as? String,
              let sender = o["sender"] as? String,
              let text = o["text"] as? String
        else { return nil }
        let at: Int64 =
            if let x = o["at"] as? Int64 { x }
            else if let i = o["at"] as? Int { Int64(i) }
            else { 0 }
        let channelName = (o["channelName"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        var reactions: [String: [String]] = [:]
        if let ro = o["reactions"] as? [String: Any] {
            for (emoji, v) in ro {
                if let arr = v as? [String] { reactions[emoji] = arr }
            }
        }
        var attachment: AttachmentUi?
        if let a = o["attachment"] as? [String: Any],
           let mime = a["mime"] as? String,
           let du = a["dataUrl"] as? String
        {
            let name = a["name"] as? String
            attachment = AttachmentUi(mime: mime, dataUrl: du, name: name)
        }
        let pendingRelay = (o["pendingRelay"] as? Bool) == true
        return UiMessage(
            id: id,
            channelId: channelId,
            sender: sender,
            text: text,
            at: at,
            channelName: channelName,
            reactionEvent: nil,
            systemEvent: nil,
            attachment: attachment,
            reactions: reactions,
            pendingRelayDelivery: pendingRelay
        )
    }
}

func applyReactionToMessages(
    _ prev: [UiMessage],
    targetId: String,
    senderFp: String,
    emoji: String,
    remove: Bool
) -> [UiMessage] {
    guard let idx = prev.firstIndex(where: { $0.id == targetId }) else { return prev }
    var copy = prev
    var old = copy[idx]
    var nextReact = old.reactions
    var set = Set(nextReact[emoji] ?? [])
    if remove { set.remove(senderFp) } else { set.insert(senderFp) }
    let list = Array(set)
    if list.isEmpty { nextReact.removeValue(forKey: emoji) } else { nextReact[emoji] = list }
    old.reactions = nextReact
    copy[idx] = old
    return copy
}

func mergeChatMessages(prev: [UiMessage], incoming: [UiMessage]) -> [UiMessage] {
    var out = prev
    for inc in incoming {
        if let rev = inc.reactionEvent {
            let target = rev.targetId
            if let idx = out.firstIndex(where: { $0.id == target }) {
                var old = out[idx]
                var nextReact = old.reactions
                let emoji = rev.emoji
                let rm = rev.remove == true
                var set = Set(nextReact[emoji] ?? [])
                if rm { set.remove(inc.sender) } else { set.insert(inc.sender) }
                let list = Array(set)
                if list.isEmpty { nextReact.removeValue(forKey: emoji) } else { nextReact[emoji] = list }
                old.reactions = nextReact
                out[idx] = old
            }
            continue
        }
        if let idx = out.firstIndex(where: { $0.id == inc.id }) {
            var old = out[idx]
            if old.pendingRelayDelivery {
                old.pendingRelayDelivery = false
                old.at = inc.at
                if let cn = inc.channelName, !cn.isEmpty { old.channelName = cn }
                if old.text.isEmpty, !inc.text.isEmpty { old.text = inc.text }
                if old.attachment == nil, inc.attachment != nil { old.attachment = inc.attachment }
                out[idx] = old
            }
            continue
        }
        out.append(inc)
    }
    return out.sorted { $0.at < $1.at }
}
