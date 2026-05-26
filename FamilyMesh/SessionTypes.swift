import Foundation

struct SessionEnvelope: Equatable, Sendable {
    var id: String
    var senderFingerprint: String
    var recipientFingerprint: String
    var ciphertext: Data
    var nonce: Data
    var counter: Int
    var createdAt: Int64
    var channelId: String?
    var channelName: String?
    var channelMemberFingerprints: [String]?
    var channelOwnerFingerprint: String?
    var relayPushCategory: String?
}

struct ChannelRow: Equatable, Sendable {
    var id: String
    var name: String
    var memberFingerprints: [String]
    var createdAt: Int64
    var ownerFingerprint: String?
    var chatBackgroundRemote: ChatBackgroundRemote?
    /// Merge helper: when false, `chatBackgroundRemote` is ignored during upsert.
    var chatBackgroundRemotePresent: Bool
}

struct ChatBackgroundRemote: Equatable, Sendable {
    var mime: String
    var relayRef: String
    var wrapKeyB64: String
}

struct PeerStateRow: Equatable, Sendable {
    var fingerprint: String
    var publicKey: String
    var nextSendCounter: Int
    var nextRecvCounter: Int
}

func directMessageChannelId(peerFingerprint: String) -> String {
    "dm:\(peerFingerprint)"
}

func inboxThreadId(env: SessionEnvelope, selfFingerprint: String) -> String {
    if let cid = env.channelId, cid.hasPrefix("dm:") {
        let other =
            env.recipientFingerprint == selfFingerprint
                ? env.senderFingerprint
                : env.recipientFingerprint
        return directMessageChannelId(peerFingerprint: other)
    }
    if let cid = env.channelId { return cid }
    let peer =
        env.recipientFingerprint == selfFingerprint
            ? env.senderFingerprint
            : env.recipientFingerprint
    return directMessageChannelId(peerFingerprint: peer)
}
