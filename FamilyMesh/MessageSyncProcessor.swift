import Foundation

private func isGenericGroupTitle(_ s: String) -> Bool {
    let n = s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    return n == "group" || n == "group chat"
}

private func mergeGroupTitleFromEnvelope(_ current: String?, _ incoming: String) -> String {
    let next = String(incoming.trimmingCharacters(in: .whitespacesAndNewlines).prefix(60))
    if next.isEmpty { return String((current?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "").prefix(60)) }
    let prev = current?.trimmingCharacters(in: .whitespacesAndNewlines)
    if isGenericGroupTitle(next), let prev, !isGenericGroupTitle(prev) { return String(prev.prefix(60)) }
    return next
}

private func effectiveStoredGroupLabel(groupNames: [String: String], channel: ChannelRow?) -> String {
    let fromFile = groupNames[channel?.id ?? ""]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let engineName = channel?.name.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if !fromFile.isEmpty, !isGenericGroupTitle(fromFile) { return String(fromFile.prefix(60)) }
    if !engineName.isEmpty, !isGenericGroupTitle(engineName) { return String(engineName.prefix(60)) }
    let combined = fromFile.isEmpty ? engineName : fromFile
    return String((combined.isEmpty ? "Group" : combined).prefix(60))
}

private func isGroupMember(_ channel: ChannelRow, fingerprint: String) -> Bool {
    channel.memberFingerprints.contains(fingerprint) || channel.ownerFingerprint == fingerprint
}

private func ownerFingerprintForGroupSyncRow(existing: ChannelRow?, env: SessionEnvelope) -> String? {
    if let s = existing?.ownerFingerprint?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty { return s }
    let e = env.channelOwnerFingerprint?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    return e.isEmpty ? nil : e
}

private func pickGroupDisplayName(fromSync: String?, existingName: String?) -> String {
    let a = fromSync?.trimmingCharacters(in: .whitespacesAndNewlines)
    let b = existingName?.trimmingCharacters(in: .whitespacesAndNewlines)
    if let a, !a.isEmpty, !isGenericGroupTitle(a) { return String(a.prefix(60)) }
    if let b, !b.isEmpty, !isGenericGroupTitle(b) { return String(b.prefix(60)) }
    return String((a ?? b ?? "Group").prefix(60))
}

/// Outcome of processing a relay envelope batch. Non-chat payloads (call signaling, read receipts, some
/// group-control rows) decrypt successfully but often produce zero `UiMessage` rows — callers must not
/// treat that as “decrypt failed for this identity”.
struct MessageSyncProcessResult: Sendable {
    let messages: [UiMessage]
    /// Rows we tried after filtering (e.g. excluding left groups).
    let attemptedEnvelopeCount: Int
    /// Rows where `SessionEngine.decrypt` succeeded at least once (including non-chat payloads).
    let decryptedEnvelopeCount: Int
}

final class MessageSyncProcessor: Sendable {
    private let groupNamesStore: GroupNamesStore
    private let leftGroupsStore: LeftGroupsStore
    private let onLeftGroup: @Sendable (_ identityFingerprint: String, _ threadId: String) async -> Void
    private let onReadReceipt: @Sendable (_ threadId: String, _ atMs: Int64) -> Void
    private let refreshPeers: @Sendable () async -> Void
    private let onCallInvite: @Sendable (CallInviteNotice) async -> Void
    private let onCallAccepted: @Sendable (WireCall) async -> Void
    /// Peer hung up / cancelled / declined — tear down LiveKit + CallKit without treating as chat text.
    private let onRemotePeerCallEnded: @Sendable (String) async -> Void
    /// Legacy pre-media-E2EE call invites did not contain `mk`; keep them out of chat and log them.
    private let onLegacyCallInvite: @Sendable (WireCall, SessionEnvelope, String) async -> Void
    /// Called when an `av` gctl is processed — `nil` dataUrl means clear.
    private let groupAvatarsStoreCallback: @Sendable (_ channelId: String, _ dataUrl: String?) async -> Void

    init(
        groupNamesStore: GroupNamesStore,
        leftGroupsStore: LeftGroupsStore,
        onLeftGroup: @escaping @Sendable (_ identityFingerprint: String, _ threadId: String) async -> Void = { _, _ in },
        onReadReceipt: @escaping @Sendable (_ threadId: String, _ atMs: Int64) -> Void = { _, _ in },
        refreshPeers: @escaping @Sendable () async -> Void = {},
        onCallInvite: @escaping @Sendable (CallInviteNotice) async -> Void = { _ in },
        onCallAccepted: @escaping @Sendable (WireCall) async -> Void = { _ in },
        onRemotePeerCallEnded: @escaping @Sendable (String) async -> Void = { _ in },
        onLegacyCallInvite: @escaping @Sendable (WireCall, SessionEnvelope, String) async -> Void = { _, _, _ in },
        groupAvatarsStoreCallback: @escaping @Sendable (_ channelId: String, _ dataUrl: String?) async -> Void = { _, _ in }
    ) {
        self.groupNamesStore = groupNamesStore
        self.leftGroupsStore = leftGroupsStore
        self.onLeftGroup = onLeftGroup
        self.onReadReceipt = onReadReceipt
        self.refreshPeers = refreshPeers
        self.onCallInvite = onCallInvite
        self.onCallAccepted = onCallAccepted
        self.onRemotePeerCallEnded = onRemotePeerCallEnded
        self.onLegacyCallInvite = onLegacyCallInvite
        self.groupAvatarsStoreCallback = groupAvatarsStoreCallback
    }

    func process(
        identity: DeviceIdentity,
        batch: [SessionEnvelope],
        engine: SessionEngine,
        remoteAttachmentFetcher: (@Sendable (String) async throws -> Data)? = nil
    ) async -> MessageSyncProcessResult {
        let selfFp = identity.fingerprintHex
        // These stores are synchronous file I/O; keep them off the caller's actor (often MainActor).
        var groupNames: [String: String] = await Task.detached { [groupNamesStore] in
            groupNamesStore.load()
        }.value
        var leftGroups: Set<String> = await Task.detached { [leftGroupsStore] in
            leftGroupsStore.load()
        }.value

        let filtered = batch.filter { env in
            guard let cid = env.channelId, !cid.isEmpty else { return true }
            if cid.hasPrefix("dm:") { return true }
            return !leftGroups.contains(cid)
        }

        var results: [UiMessage] = []
        var decryptedEnvelopeCount = 0

        for env in filtered {
            do {
                let plain = try await engine.decrypt(identity: identity, envelope: env)
                decryptedEnvelopeCount += 1
                let channelId = inboxThreadId(env: env, selfFingerprint: selfFp)
                let decoded = decodeWirePayload(plain)
                if let c = decoded.call {
                    await routeCallEnvelope(call: c, env: env, selfFp: selfFp)
                    continue
                }

                if let r = decoded.receipt {
                    let ch = r.channelId.trimmingCharacters(in: .whitespacesAndNewlines)
                    if readReceiptAppliesToLocalThread(
                        receiptChannelId: ch,
                        localThreadId: channelId,
                        selfFingerprint: selfFp
                    ) {
                        onReadReceipt(channelId, r.atMs)
                    }
                    continue
                }

                if decoded.gctl != nil {
                    await handleGctl(
                        env: env,
                        channelId: channelId,
                        decoded: decoded,
                        selfFp: selfFp,
                        groupNames: &groupNames,
                        leftGroups: &leftGroups,
                        results: &results,
                        engine: engine
                    )
                    continue
                }

                await handleNormalMessage(
                    env: env,
                    channelId: channelId,
                    decoded: decoded,
                    identity: identity,
                    selfFp: selfFp,
                    groupNames: &groupNames,
                    results: &results,
                    engine: engine,
                    remoteAttachmentFetcher: remoteAttachmentFetcher
                )
            } catch let e as SessionEngineError {
                // Most common cause of "no history after restore": missing peer public keys for historical senders.
                // Refresh /peers once and retry this envelope.
                if case .unknownPeer = e {
                    await refreshPeers()
                    do {
                        let plain = try await engine.decrypt(identity: identity, envelope: env)
                        decryptedEnvelopeCount += 1
                        let channelId = inboxThreadId(env: env, selfFingerprint: selfFp)
                        let decoded = decodeWirePayload(plain)
                        if let c = decoded.call {
                            await routeCallEnvelope(call: c, env: env, selfFp: selfFp)
                            continue
                        }
                        if let r = decoded.receipt {
                            let ch = r.channelId.trimmingCharacters(in: .whitespacesAndNewlines)
                            if readReceiptAppliesToLocalThread(
                                receiptChannelId: ch,
                                localThreadId: channelId,
                                selfFingerprint: selfFp
                            ) {
                                onReadReceipt(channelId, r.atMs)
                            }
                            continue
                        }
                        if decoded.gctl != nil {
                            await handleGctl(
                                env: env,
                                channelId: channelId,
                                decoded: decoded,
                                selfFp: selfFp,
                                groupNames: &groupNames,
                                leftGroups: &leftGroups,
                                results: &results,
                                engine: engine
                            )
                            continue
                        }
                        await handleNormalMessage(
                            env: env,
                            channelId: channelId,
                            decoded: decoded,
                            identity: identity,
                            selfFp: selfFp,
                            groupNames: &groupNames,
                            results: &results,
                            engine: engine,
                            remoteAttachmentFetcher: remoteAttachmentFetcher
                        )
                    } catch {
                        continue
                    }
                } else {
                    continue
                }
            } catch {
                continue
            }
        }

        _ = await Task.detached { [groupNamesStore, leftGroupsStore, groupNames, leftGroups] in
            groupNamesStore.save(groupNames)
            leftGroupsStore.save(leftGroups)
            return true
        }.value
        return MessageSyncProcessResult(
            messages: results,
            attemptedEnvelopeCount: filtered.count,
            decryptedEnvelopeCount: decryptedEnvelopeCount
        )
    }

    private func handleGctl(
        env: SessionEnvelope,
        channelId: String,
        decoded: DecodedWire,
        selfFp: String,
        groupNames: inout [String: String],
        leftGroups: inout Set<String>,
        results: inout [UiMessage],
        engine: SessionEngine
    ) async {
        guard let g = decoded.gctl else { return }
        switch g {
        case let .xfer(chId, newOwner):
            guard chId == channelId else { return }
            let existingOpt = await engine.getChannel(id: channelId)
            if existingOpt == nil {
                if newOwner.isEmpty || env.senderFingerprint == newOwner { return }
                let fullMembers: [String] =
                    if let mem = env.channelMemberFingerprints, !mem.isEmpty {
                        Array(Set(mem))
                    } else {
                        Array(Set([env.senderFingerprint, newOwner, selfFp]))
                    }
                guard fullMembers.contains(newOwner), fullMembers.contains(env.senderFingerprint) else { return }
                let others = fullMembers.filter { $0 != selfFp }
                let fromEnvelope = env.channelName?.trimmingCharacters(in: .whitespacesAndNewlines)
                if !channelId.hasPrefix("dm:"), let fe = fromEnvelope, !fe.isEmpty {
                    groupNames[channelId] = mergeGroupTitleFromEnvelope(groupNames[channelId], fe)
                }
                let labelForEvent = pickGroupDisplayName(fromSync: groupNames[channelId] ?? fromEnvelope, existingName: nil)
                groupNames[channelId] = mergeGroupTitleFromEnvelope(groupNames[channelId], labelForEvent)
                await engine.upsertChannel(
                    ChannelRow(
                        id: channelId,
                        name: labelForEvent,
                        memberFingerprints: others,
                        createdAt: env.createdAt,
                        ownerFingerprint: newOwner,
                        chatBackgroundRemote: nil,
                        chatBackgroundRemotePresent: false
                    )
                )
                results.append(
                    UiMessage(
                        id: env.id,
                        channelId: channelId,
                        sender: env.senderFingerprint,
                        text: "",
                        at: env.createdAt,
                        channelName: labelForEvent,
                        reactionEvent: nil,
                        systemEvent: .ownershipTransferred(newOwnerFingerprint: newOwner),
                        attachment: nil
                    )
                )
                return
            }
            guard let existingCh = existingOpt else { return }
            var senderOk = false
            if let ow = existingCh.ownerFingerprint {
                senderOk = env.senderFingerprint == ow
            } else {
                senderOk = isGroupMember(existingCh, fingerprint: env.senderFingerprint) && env.senderFingerprint != newOwner
            }
            guard senderOk else { return }
            let newOwnerOk = newOwner == selfFp || isGroupMember(existingCh, fingerprint: newOwner)
            guard newOwnerOk else { return }
            let labelForEvent = effectiveStoredGroupLabel(groupNames: groupNames, channel: existingCh)
            var copy = existingCh
            copy.ownerFingerprint = newOwner
            await engine.upsertChannel(copy)
            results.append(
                UiMessage(
                    id: env.id,
                    channelId: channelId,
                    sender: env.senderFingerprint,
                    text: "",
                    at: env.createdAt,
                    channelName: labelForEvent,
                    reactionEvent: nil,
                    systemEvent: .ownershipTransferred(newOwnerFingerprint: newOwner),
                    attachment: nil
                )
            )

        case let .del(chId):
            guard chId == channelId else { return }
            guard let existingCh = await engine.getChannel(id: channelId) else { return }
            let labelForEvent = effectiveStoredGroupLabel(groupNames: groupNames, channel: existingCh)
            guard env.senderFingerprint == existingCh.ownerFingerprint else { return }
            results.append(
                UiMessage(
                    id: env.id,
                    channelId: channelId,
                    sender: env.senderFingerprint,
                    text: "",
                    at: env.createdAt,
                    channelName: labelForEvent,
                    reactionEvent: nil,
                    systemEvent: .groupDeleted,
                    attachment: nil
                )
            )
            await engine.deleteChannel(id: channelId)
            leftGroups.insert(channelId)
            groupNames.removeValue(forKey: channelId)
            await onLeftGroup(selfFp, channelId)

        case let .ren(chId, newName):
            guard chId == channelId else { return }
            guard let existingCh = await engine.getChannel(id: channelId) else { return }
            guard env.senderFingerprint == existingCh.ownerFingerprint else { return }
            let name = String(newName.trimmingCharacters(in: .whitespacesAndNewlines).prefix(60))
            guard !name.isEmpty else { return }
            groupNames[channelId] = mergeGroupTitleFromEnvelope(groupNames[channelId], name)
            var copy = existingCh
            copy.name = name
            await engine.upsertChannel(copy)
            results.append(
                UiMessage(
                    id: env.id,
                    channelId: channelId,
                    sender: env.senderFingerprint,
                    text: "",
                    at: env.createdAt,
                    channelName: name,
                    reactionEvent: nil,
                    systemEvent: .groupRenamed(newName: name),
                    attachment: nil
                )
            )

        case let .avSet(chId, dataUrl):
            guard chId == channelId else { return }
            guard let existingCh = await engine.getChannel(id: channelId) else { return }
            guard let ow = existingCh.ownerFingerprint, !ow.isEmpty, env.senderFingerprint == ow else { return }
            guard dataUrl.hasPrefix("data:image/") else { return }
            await groupAvatarsStoreCallback(channelId, dataUrl)

        case let .avClear(chId):
            guard chId == channelId else { return }
            guard let existingCh = await engine.getChannel(id: channelId) else { return }
            guard let ow = existingCh.ownerFingerprint, !ow.isEmpty, env.senderFingerprint == ow else { return }
            await groupAvatarsStoreCallback(channelId, nil)

        case let .bgClear(chId):
            guard chId == channelId else { return }
            guard let existingCh = await engine.getChannel(id: channelId) else { return }
            guard let ow = existingCh.ownerFingerprint, !ow.isEmpty, env.senderFingerprint == ow else { return }
            var copy = existingCh
            copy.chatBackgroundRemote = nil
            copy.chatBackgroundRemotePresent = true
            await engine.upsertChannel(copy)

        case let .bgRemote(chId, remote):
            guard chId == channelId else { return }
            guard let existingCh = await engine.getChannel(id: channelId) else { return }
            guard let ow = existingCh.ownerFingerprint, !ow.isEmpty, env.senderFingerprint == ow else { return }
            let mime = remote.mime.trimmingCharacters(in: .whitespacesAndNewlines)
            let ref = remote.relayRef.trimmingCharacters(in: .whitespacesAndNewlines)
            let wk = remote.wrapKeyB64.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !mime.isEmpty, !ref.isEmpty, !wk.isEmpty else { return }
            var copy = existingCh
            copy.chatBackgroundRemote = ChatBackgroundRemote(mime: mime, relayRef: ref, wrapKeyB64: wk)
            copy.chatBackgroundRemotePresent = true
            await engine.upsertChannel(copy)

        case let .add(chId, newMember):
            guard chId == channelId else { return }
            let existingOpt = await engine.getChannel(id: channelId)
            if existingOpt == nil {
                guard let mem = env.channelMemberFingerprints, !mem.isEmpty,
                      let ownerFp = env.channelOwnerFingerprint?.trimmingCharacters(in: .whitespacesAndNewlines), !ownerFp.isEmpty
                else { return }
                let fullMembers = Array(Set(mem))
                guard env.senderFingerprint == ownerFp,
                      fullMembers.contains(newMember),
                      fullMembers.contains(selfFp)
                else { return }
                let others = fullMembers.filter { $0 != selfFp }
                let fromEnvelope = env.channelName?.trimmingCharacters(in: .whitespacesAndNewlines)
                if !channelId.hasPrefix("dm:"), let fe = fromEnvelope, !fe.isEmpty {
                    groupNames[channelId] = mergeGroupTitleFromEnvelope(groupNames[channelId], fe)
                }
                let labelForEvent = pickGroupDisplayName(fromSync: groupNames[channelId] ?? fromEnvelope, existingName: nil)
                groupNames[channelId] = mergeGroupTitleFromEnvelope(groupNames[channelId], labelForEvent)
                await engine.upsertChannel(
                    ChannelRow(
                        id: channelId,
                        name: labelForEvent,
                        memberFingerprints: others,
                        createdAt: env.createdAt,
                        ownerFingerprint: ownerFp,
                        chatBackgroundRemote: nil,
                        chatBackgroundRemotePresent: false
                    )
                )
                return
            }
            guard let existingCh = existingOpt else { return }
            guard let ow = existingCh.ownerFingerprint, env.senderFingerprint == ow else { return }
            guard !existingCh.memberFingerprints.contains(newMember) else { return }
            var copy = existingCh
            copy.memberFingerprints = Array(Set(existingCh.memberFingerprints + [newMember]))
            await engine.upsertChannel(copy)

        case let .rm(chId, member):
            guard chId == channelId else { return }
            guard let existingCh = await engine.getChannel(id: channelId) else { return }
            guard let ow = existingCh.ownerFingerprint, env.senderFingerprint == ow else { return }
            let fp = member.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !fp.isEmpty else { return }
            // Owner cannot remove themselves via rm (must xfer then leave).
            guard fp != ow else { return }

            // If I was removed, delete local channel state and mark as left so we ignore future history.
            if fp == selfFp {
                await engine.deleteChannel(id: channelId)
                leftGroups.insert(channelId)
                groupNames.removeValue(forKey: channelId)
                await onLeftGroup(selfFp, channelId)
                return
            }

            // Otherwise update membership.
            var copy = existingCh
            copy.memberFingerprints = existingCh.memberFingerprints.filter { $0 != fp }
            await engine.upsertChannel(copy)
        }
    }

    private func handleNormalMessage(
        env: SessionEnvelope,
        channelId: String,
        decoded: DecodedWire,
        identity: DeviceIdentity,
        selfFp: String,
        groupNames: inout [String: String],
        results: inout [UiMessage],
        engine: SessionEngine,
        remoteAttachmentFetcher: (@Sendable (String) async throws -> Data)?
    ) async {
        // For group messages, drop messages from senders who are not members of our current view
        // of the group (prevents removed members with stale state from continuing to post).
        if !channelId.hasPrefix("dm:") {
            if let existing = await engine.getChannel(id: channelId) {
                if !isGroupMember(existing, fingerprint: env.senderFingerprint) {
                    return
                }
            }
        }
        let fromEnvelope = env.channelName?.trimmingCharacters(in: .whitespacesAndNewlines)
        if !channelId.hasPrefix("dm:"), let fe = fromEnvelope, !fe.isEmpty {
            groupNames[channelId] = mergeGroupTitleFromEnvelope(groupNames[channelId], fe)
        }
        var channelNameForUi: String? =
            if !channelId.hasPrefix("dm:") {
                groupNames[channelId] ?? fromEnvelope
            } else {
                fromEnvelope
            }
        if !channelId.hasPrefix("dm:") {
            let g = groupNames[channelId]?.trimmingCharacters(in: .whitespacesAndNewlines)
            let ev = fromEnvelope?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let ev, !ev.isEmpty, !isGenericGroupTitle(ev), let g, !g.isEmpty, isGenericGroupTitle(g) {
                channelNameForUi = ev
                groupNames[channelId] = mergeGroupTitleFromEnvelope(groupNames[channelId], ev)
            }
        }

        if !channelId.hasPrefix("dm:") {
            let existing = await engine.getChannel(id: channelId)
            let others: [String] =
                if let mem = env.channelMemberFingerprints, !mem.isEmpty {
                    mem.filter { $0 != selfFp }
                } else if let em = existing?.memberFingerprints, !em.isEmpty {
                    em
                } else if env.senderFingerprint != selfFp {
                    [env.senderFingerprint]
                } else {
                    existing?.memberFingerprints ?? []
                }
            let name = pickGroupDisplayName(fromSync: channelNameForUi, existingName: existing?.name)
            groupNames[channelId] = mergeGroupTitleFromEnvelope(groupNames[channelId], name)
            let ownerFp = ownerFingerprintForGroupSyncRow(existing: existing, env: env)
            await engine.upsertChannel(
                ChannelRow(
                    id: channelId,
                    name: name,
                    memberFingerprints: others,
                    createdAt: existing?.createdAt ?? Int64(Date().timeIntervalSince1970 * 1000),
                    ownerFingerprint: ownerFp,
                    chatBackgroundRemote: nil,
                    chatBackgroundRemotePresent: false
                )
            )
        }

        if let r = decoded.reaction {
            results.append(
                UiMessage(
                    id: env.id,
                    channelId: channelId,
                    sender: env.senderFingerprint,
                    text: "",
                    at: env.createdAt,
                    channelName: channelNameForUi.flatMap { $0.isEmpty ? nil : $0 },
                    reactionEvent: ReactionEventUi(targetId: r.targetMessageId, emoji: r.emoji, remove: r.remove),
                    systemEvent: nil,
                    attachment: nil
                )
            )
        } else {
            var att: WireAttachment? = decoded.attachment
            if let relay = decoded.attachmentRelay,
               WirePayloadLimits.remoteAttachmentsSupported,
               let fetch = remoteAttachmentFetcher
            {
                do {
                    let blob = try await fetch(relay.relayRef)
                    let sym = try await engine.attachmentOpenSymmetricKey(
                        identity: identity,
                        senderFingerprint: env.senderFingerprint,
                        attachmentRef: relay.relayRef,
                        wrapKeyB64: relay.wrapKeyB64
                    )
                    let plain = try await engine.attachmentDecryptEnvelope(blob: blob, symmetricKey32: sym)
                    let b64 = plain.base64EncodedString()
                    att = WireAttachment(mime: relay.mime, dataUrl: "data:\(relay.mime);base64,\(b64)", name: relay.name)
                } catch {
                    att = nil
                }
            }
            results.append(
                UiMessage(
                    id: env.id,
                    channelId: channelId,
                    sender: env.senderFingerprint,
                    text: decoded.text,
                    at: env.createdAt,
                    channelName: channelNameForUi.flatMap { $0.isEmpty ? nil : $0 },
                    reactionEvent: nil,
                    systemEvent: nil,
                    attachment: att.map { AttachmentUi(mime: $0.mime, dataUrl: $0.dataUrl, name: $0.name) }
                )
            )
        }
    }

    private func routeCallEnvelope(call: WireCall, env: SessionEnvelope, selfFp: String) async {
        let localChannelId = inboxThreadId(env: env, selfFingerprint: selfFp)
        if call.op == "invite", call.mediaKey == nil {
            await onLegacyCallInvite(call, env, localChannelId)
        }
        if call.op == "invite", env.senderFingerprint != selfFp {
            guard let mediaKey = call.mediaKey else { return }
            await onCallInvite(
                CallInviteNotice(
                    channelId: localChannelId,
                    callId: call.callId,
                    media: call.media,
                    mediaKey: mediaKey,
                    senderFingerprint: env.senderFingerprint,
                    livekitCandidates: call.livekitCandidates,
                    inviteCreatedAtMs: env.createdAt
                )
            )
        }
        guard env.senderFingerprint != selfFp else { return }
        switch call.op {
        case "accept":
            await onCallAccepted(call)
        case "cancel":
            await onRemotePeerCallEnded(call.callId)
        case "end", "decline":
            if call.channelId.hasPrefix("dm:") {
                await onRemotePeerCallEnded(call.callId)
            }
        default:
            break
        }
    }
}
