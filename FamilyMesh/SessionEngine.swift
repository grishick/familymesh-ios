import CryptoKit
import Foundation
import Security
import Sodium

enum SessionEngineError: Error, LocalizedError {
    case unknownPeer(String)
    case encryptFailed
    case decryptFailed
    case scalarmultFailed
    case hashFailed
    case channelNeedsMember
    case unknownChannelRecipient

    var errorDescription: String? {
        switch self {
        case let .unknownPeer(fp):
            return "Missing keys for a group member (\(fp.prefix(12))…). Try syncing peers and retry."
        case .encryptFailed:
            return "Could not encrypt message for a recipient. Try syncing and retry."
        case .decryptFailed:
            return "Could not decrypt a received message."
        case .scalarmultFailed, .hashFailed:
            return "Crypto error (keys may be corrupted). Try clearing device keys and signing in again."
        case .channelNeedsMember:
            return "Group must have at least one other member."
        case .unknownChannelRecipient:
            return "Unknown group recipient."
        }
    }
}

/// Kotlin `SessionEngine` / `packages/core` sodium engine port.
actor SessionEngine {
    private let sodium = Sodium()
    private let store: LocalStateStore
    private var loaded = false
    private var peers: [String: PeerStateRow] = [:]
    private var channels: [String: ChannelRow] = [:]

    init(rootDir: URL, enc: EncryptedFileStore? = nil) {
        store = LocalStateStore(rootDir: rootDir, enc: enc)
    }

    /// Re-point the underlying `LocalStateStore` at a new `EncryptedFileStore` after a Threat
    /// Mode transition. Reload from disk so cached `peers` / `channels` reflect the new file.
    func setEnc(_ enc: EncryptedFileStore?) {
        store.setEnc(enc)
        loaded = false
        peers = [:]
        channels = [:]
    }

    private func ensureLoaded() {
        guard !loaded else { return }
        let snap = store.loadAll()
        peers = snap.peers
        channels = snap.channels
        loaded = true
    }

    /// Call after wiping `Application Support/FamilyMesh` on disk (e.g. clear device).
    func reloadFromDisk() {
        loaded = false
        peers = [:]
        channels = [:]
        ensureLoaded()
    }

    private func persist() {
        store.saveAll(LocalStateStore.StateSnapshot(peers: peers, channels: channels))
    }

    func registerPeer(fingerprint: String, publicKey: String) {
        ensureLoaded()
        let fp = fingerprint.trimmingCharacters(in: .whitespacesAndNewlines)
        if let existing = peers[fp] {
            peers[fp] = PeerStateRow(
                fingerprint: fp,
                publicKey: publicKey,
                nextSendCounter: existing.nextSendCounter,
                nextRecvCounter: existing.nextRecvCounter
            )
        } else {
            peers[fp] = PeerStateRow(fingerprint: fp, publicKey: publicKey, nextSendCounter: 0, nextRecvCounter: 0)
        }
        persist()
    }

    func registerSelf(identity: DeviceIdentity) {
        registerPeer(fingerprint: identity.fingerprintHex, publicKey: identity.publicKeyBase64)
    }

    /// Drops persisted peer state. No-op when `fingerprint` is the local device.
    func removePeer(fingerprint: String, selfFingerprint: String) {
        ensureLoaded()
        let fp = fingerprint.trimmingCharacters(in: .whitespacesAndNewlines)
        let selfFp = selfFingerprint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard fp != selfFp else { return }
        peers.removeValue(forKey: fp)
        persist()
    }

    func listPeers() -> [PeerStateRow] {
        ensureLoaded()
        return Array(peers.values)
    }

    func getChannel(id: String) -> ChannelRow? {
        ensureLoaded()
        return channels[id]
    }

    func listChannels() -> [ChannelRow] {
        ensureLoaded()
        return Array(channels.values)
    }

    func upsertChannel(_ channel: ChannelRow) {
        ensureLoaded()
        if let prev = channels[channel.id] {
            channels[channel.id] = ChannelRow(
                id: channel.id,
                name: channel.name,
                memberFingerprints: channel.memberFingerprints,
                createdAt: channel.createdAt,
                ownerFingerprint: channel.ownerFingerprint ?? prev.ownerFingerprint,
                chatBackgroundRemote: channel.chatBackgroundRemotePresent ? channel.chatBackgroundRemote : prev.chatBackgroundRemote,
                chatBackgroundRemotePresent: prev.chatBackgroundRemotePresent || channel.chatBackgroundRemotePresent
            )
        } else {
            channels[channel.id] = channel
        }
        persist()
    }

    func deleteChannel(id: String) {
        ensureLoaded()
        channels.removeValue(forKey: id)
        persist()
    }

    func createChannel(name: String, memberFingerprints: [String], ownerFingerprint: String) throws -> ChannelRow {
        ensureLoaded()
        let unique = Array(Set(memberFingerprints.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }))
        let others = unique.filter { $0 != ownerFingerprint }
        guard !others.isEmpty else { throw SessionEngineError.channelNeedsMember }
        for fp in others {
            guard peers[fp] != nil else { throw SessionEngineError.unknownPeer(fp) }
        }
        let ch = ChannelRow(
            id: UUID().uuidString,
            name: name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? "Group"
                : String(name.prefix(60)),
            memberFingerprints: others,
            createdAt: Int64(Date().timeIntervalSince1970 * 1000),
            ownerFingerprint: ownerFingerprint.trimmingCharacters(in: .whitespacesAndNewlines),
            chatBackgroundRemote: nil,
            chatBackgroundRemotePresent: false
        )
        channels[ch.id] = ch
        persist()
        return ch
    }

    func encryptDm(
        identity: DeviceIdentity,
        plain: Data,
        peerFingerprint: String,
        envelopeId: String,
        dmChannelId: String,
        relayPushCategory: String? = nil
    ) throws -> SessionEnvelope {
        try encryptWithId(
            identity: identity,
            plain: plain,
            recipientFingerprint: peerFingerprint,
            envelopeId: envelopeId,
            channelId: dmChannelId,
            channelName: nil,
            channelMemberFingerprints: nil,
            channelOwnerFingerprint: nil,
            relayPushCategory: relayPushCategory
        )
    }

    func encryptWithId(
        identity: DeviceIdentity,
        plain: Data,
        recipientFingerprint: String,
        envelopeId: String,
        channelId: String?,
        channelName: String?,
        channelMemberFingerprints: [String]?,
        channelOwnerFingerprint: String?,
        relayPushCategory: String? = nil
    ) throws -> SessionEnvelope {
        ensureLoaded()
        let recipient = recipientFingerprint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var peer = peers[recipient] else { throw SessionEngineError.unknownPeer(recipient) }
        let counter = peer.nextSendCounter
        let key = try sessionKeyBytes(identity: identity, peerPublicKeyB64: peer.publicKey, counter: counter)
        let nonce = sodium.secretBox.nonce()
        guard let cipher = sodium.secretBox.seal(message: Array(plain), secretKey: key, nonce: nonce) else {
            throw SessionEngineError.encryptFailed
        }
        peer.nextSendCounter = counter + 1
        peers[recipient] = peer
        persist()
        let trimmedName = channelName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let nameOut = (trimmedName?.isEmpty == false) ? String(trimmedName!.prefix(60)) : nil
        let memOut: [String]? = channelMemberFingerprints.map { arr in
            Array(arr.prefix(64).map { String($0.prefix(128)) })
        }
        let ownerOut: String? = {
            guard let s = channelOwnerFingerprint?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
            return String(s.prefix(128))
        }()
        return SessionEnvelope(
            id: envelopeId,
            senderFingerprint: identity.fingerprintHex,
            recipientFingerprint: recipient,
            ciphertext: Data(cipher),
            nonce: Data(nonce),
            counter: counter,
            createdAt: Int64(Date().timeIntervalSince1970 * 1000),
            channelId: channelId,
            channelName: nameOut,
            channelMemberFingerprints: memOut,
            channelOwnerFingerprint: ownerOut,
            relayPushCategory: relayPushCategory
        )
    }

    func decrypt(identity: DeviceIdentity, envelope: SessionEnvelope) throws -> Data {
        ensureLoaded()
        let selfFp = identity.fingerprintHex.trimmingCharacters(in: .whitespacesAndNewlines)
        let from = envelope.senderFingerprint.trimmingCharacters(in: .whitespacesAndNewlines)
        let isOutgoing = (from == selfFp)
        let peerFp: String
        if isOutgoing {
            peerFp = envelope.recipientFingerprint.trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            peerFp = from
        }
        guard var peer = peers[peerFp] else { throw SessionEngineError.unknownPeer(peerFp) }
        let key = try sessionKeyBytes(identity: identity, peerPublicKeyB64: peer.publicKey, counter: envelope.counter)
        guard let plain = sodium.secretBox.open(
            authenticatedCipherText: Array(envelope.ciphertext),
            secretKey: key,
            nonce: Array(envelope.nonce)
        ) else {
            throw SessionEngineError.decryptFailed
        }
        if !isOutgoing {
            peer.nextRecvCounter = max(peer.nextRecvCounter, envelope.counter + 1)
            peers[peerFp] = peer
            persist()
        }
        return Data(plain)
    }

    func attachmentRandomSymmetricKey() throws -> Data {
        ensureLoaded()
        var k = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, k.count, &k) == errSecSuccess else {
            throw SessionEngineError.encryptFailed
        }
        return Data(k)
    }

    func attachmentEncryptEnvelope(plain: Data, symmetricKey32: Data) throws -> Data {
        ensureLoaded()
        guard symmetricKey32.count == 32 else { throw SessionEngineError.encryptFailed }
        let nonce = sodium.secretBox.nonce()
        guard let cipher = sodium.secretBox.seal(message: Array(plain), secretKey: Array(symmetricKey32), nonce: nonce) else {
            throw SessionEngineError.encryptFailed
        }
        return Data(nonce) + Data(cipher)
    }

    func attachmentDecryptEnvelope(blob: Data, symmetricKey32: Data) throws -> Data {
        ensureLoaded()
        guard symmetricKey32.count == 32 else { throw SessionEngineError.decryptFailed }
        let nb = sodium.secretBox.NonceBytes
        guard blob.count > nb else { throw SessionEngineError.decryptFailed }
        let nonce = blob.prefix(nb)
        let ct = blob.suffix(from: nb)
        guard let plain = sodium.secretBox.open(
            authenticatedCipherText: Array(ct),
            secretKey: Array(symmetricKey32),
            nonce: Array(nonce)
        ) else {
            throw SessionEngineError.decryptFailed
        }
        return Data(plain)
    }

    func attachmentSealSymmetricKey(
        identity: DeviceIdentity,
        peerFingerprint: String,
        attachmentRef: String,
        symmetricKey32: Data
    ) throws -> String {
        ensureLoaded()
        guard symmetricKey32.count == 32 else { throw SessionEngineError.encryptFailed }
        let recipient = peerFingerprint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let peer = peers[recipient] else { throw SessionEngineError.unknownPeer(recipient) }
        let sharedData = try pairwiseSharedAgreementData(identity: identity, peerPublicKeyB64: peer.publicKey)
        let wrapKey = try deriveAttachmentWrapKey(
            sharedScalarData: sharedData,
            attachmentRef: attachmentRef.trimmingCharacters(in: .whitespacesAndNewlines),
            fpSelf: identity.fingerprintHex.trimmingCharacters(in: .whitespacesAndNewlines),
            fpPeer: recipient,
        )
        let nonce = sodium.secretBox.nonce()
        guard let cipher = sodium.secretBox.seal(
            message: Array(symmetricKey32),
            secretKey: wrapKey,
            nonce: nonce
        ) else {
            throw SessionEngineError.encryptFailed
        }
        let packed = Data(nonce) + Data(cipher)
        return packed.base64EncodedString()
    }

    func attachmentOpenSymmetricKey(
        identity: DeviceIdentity,
        senderFingerprint: String,
        attachmentRef: String,
        wrapKeyB64: String
    ) throws -> Data {
        ensureLoaded()
        let sender = senderFingerprint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let peer = peers[sender] else { throw SessionEngineError.unknownPeer(sender) }
        let trimB64 = wrapKeyB64.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let packed = Data(base64Encoded: trimB64) else { throw SessionEngineError.decryptFailed }
        let nb = sodium.secretBox.NonceBytes
        guard packed.count > nb else { throw SessionEngineError.decryptFailed }
        let nonce = packed.prefix(nb)
        let ct = packed.suffix(from: nb)
        let sharedData = try pairwiseSharedAgreementData(identity: identity, peerPublicKeyB64: peer.publicKey)
        let wrapKey = try deriveAttachmentWrapKey(
            sharedScalarData: sharedData,
            attachmentRef: attachmentRef.trimmingCharacters(in: .whitespacesAndNewlines),
            fpSelf: identity.fingerprintHex.trimmingCharacters(in: .whitespacesAndNewlines),
            fpPeer: sender,
        )
        guard let sym = sodium.secretBox.open(
            authenticatedCipherText: Array(ct),
            secretKey: wrapKey,
            nonce: Array(nonce)
        ) else {
            throw SessionEngineError.decryptFailed
        }
        guard sym.count == 32 else { throw SessionEngineError.decryptFailed }
        return Data(sym)
    }

    private func pairwiseSharedAgreementData(identity: DeviceIdentity, peerPublicKeyB64: String) throws -> Data {
        let secretKey = try Base64KeyMaterial.decode(identity.secretKeyBase64)
        let peerPk = try Base64KeyMaterial.decode(peerPublicKeyB64)
        let sk = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: secretKey)
        let pk = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: peerPk)
        let shared = try sk.sharedSecretFromKeyAgreement(with: pk)
        let sharedData = shared.withUnsafeBytes { Data($0) }
        guard sharedData.count == 32 else { throw SessionEngineError.scalarmultFailed }
        return sharedData
    }

    private func deriveAttachmentWrapKey(sharedScalarData: Data, attachmentRef: String, fpSelf: String, fpPeer: String) throws -> [UInt8] {
        let ordered = fpSelf < fpPeer ? "\(fpSelf):\(fpPeer)" : "\(fpPeer):\(fpSelf)"
        let suffix = Data("famemesh-attachment-wrap-key/v1:\(ordered):\(attachmentRef)".utf8)
        let msg = sharedScalarData + suffix
        guard let out = sodium.genericHash.hash(message: Array(msg), key: nil, outputLength: 32) else {
            throw SessionEngineError.hashFailed
        }
        return out
    }

    private func sessionKeyBytes(identity: DeviceIdentity, peerPublicKeyB64: String, counter: Int) throws -> [UInt8] {
        let sharedData = try pairwiseSharedAgreementData(identity: identity, peerPublicKeyB64: peerPublicKeyB64)
        let ctx = Array("send:\(counter)".utf8)
        guard let out = sodium.genericHash.hash(message: Array(sharedData), key: ctx, outputLength: 32) else {
            throw SessionEngineError.hashFailed
        }
        return out
    }
}
