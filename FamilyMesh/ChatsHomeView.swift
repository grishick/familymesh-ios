import Photos
import PhotosUI
import SwiftUI
import UIKit

private struct ChatListRow: Identifiable {
    let id: String
    let title: String
    let subtitle: String?
    let avatarFp: String?
    let lastMessageAt: Int64
    let lastIncomingMessageAt: Int64
}

private struct TransferOwnershipConfirmation: Identifiable {
    let id = UUID()
    let channelId: String
    let fingerprint: String
    let displayName: String
}

private struct RelayLogoToolbarImage: View {
    let data: Data?

    var body: some View {
        Group {
            if let data, let uiImage = UIImage(data: data) {
                Image(uiImage: uiImage)
                    .resizable()
            } else {
                Image("KatzenLogo")
                    .resizable()
            }
        }
        .aspectRatio(contentMode: .fit)
        .frame(width: 28, height: 28)
        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        .accessibilityLabel("Relay logo")
    }
}

private func buildSidebarRows(
    channels: [ChannelRow],
    threads: [ChatThreadSummary],
    peerNames: [String: String],
    peerAvatars: [String: String],
    selfFingerprint: String?,
    locale: Locale
) -> [ChatListRow] {
    let groupLbl = "group".localized(for: locale)
    let contactLbl = "contact_fallback".localized(for: locale)
    guard let selfFp = selfFingerprint else { return [] }
    let previewByThread: [String: String] = Dictionary(
        uniqueKeysWithValues: threads.map { ($0.threadId, $0.lastPreview) }
    )
    let lastAtByThread: [String: Int64] = Dictionary(
        uniqueKeysWithValues: threads.map { ($0.threadId, $0.lastMessageAt) }
    )
    let lastIncomingByThread: [String: Int64] = Dictionary(
        uniqueKeysWithValues: threads.map { ($0.threadId, $0.lastIncomingMessageAt) }
    )
    func preview(_ cid: String) -> String? {
        let t = previewByThread[cid]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let p = String(t.prefix(48))
        return p.isEmpty ? nil : p
    }
    var out: [String: ChatListRow] = [:]
    for c in channels {
        out[c.id] = ChatListRow(
            id: c.id,
            title: c.name.isEmpty ? groupLbl : c.name,
            subtitle: preview(c.id),
            avatarFp: nil,
            lastMessageAt: lastAtByThread[c.id] ?? 0,
            lastIncomingMessageAt: lastIncomingByThread[c.id] ?? 0
        )
    }
    for t in threads {
        let cid = t.threadId
        if cid.hasPrefix("dm:") {
            let fp = String(cid.dropFirst(3))
            if fp == selfFp { continue }
            let name = peerNames[fp]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let title = name.isEmpty ? contactLbl : name
            out[cid] = ChatListRow(
                id: cid,
                title: title,
                subtitle: preview(cid),
                avatarFp: fp,
                lastMessageAt: t.lastMessageAt,
                lastIncomingMessageAt: t.lastIncomingMessageAt
            )
        } else if out[cid] == nil {
            out[cid] = ChatListRow(
                id: cid,
                title: groupLbl,
                subtitle: preview(cid),
                avatarFp: nil,
                lastMessageAt: t.lastMessageAt,
                lastIncomingMessageAt: t.lastIncomingMessageAt
            )
        }
    }
    let peerIds = Set(peerNames.keys).union(peerAvatars.keys).filter { $0 != selfFp }
    for fp in peerIds {
        let dmId = directMessageChannelId(peerFingerprint: fp)
        if out[dmId] == nil {
            let name = peerNames[fp]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let title = name.isEmpty ? contactLbl : name
            out[dmId] = ChatListRow(
                id: dmId,
                title: title,
                subtitle: preview(dmId),
                avatarFp: fp,
                lastMessageAt: lastAtByThread[dmId] ?? 0,
                lastIncomingMessageAt: lastIncomingByThread[dmId] ?? 0
            )
        }
    }
    return out.values.sorted { a, b in
        if a.lastMessageAt != b.lastMessageAt { return a.lastMessageAt > b.lastMessageAt }
        return a.title.localizedCaseInsensitiveCompare(b.title) == .orderedAscending
    }
}

/// Preset reactions (long-press message to pick). Keep in sync with desktop `REACTION_PRESETS` and Android `reactionPresets`.
private let reactionPresets = ["❤️", "😍", "😂", "👍", "🎉", "🙏", "😠", "😮", "😢", "👎", "🔥", "🐱", "😻", "😽"]

private func formatMessageTime(_ atMs: Int64, locale: Locale) -> String {
    let secs = TimeInterval(atMs) / 1000.0
    let f = DateFormatter()
    f.locale = locale
    f.timeZone = .current
    f.timeStyle = .short
    f.dateStyle = .none
    return f.string(from: Date(timeIntervalSince1970: secs))
}

private func formatMessageDaySeparator(_ atMs: Int64, locale: Locale) -> String {
    var cal = Calendar.current
    cal.timeZone = .current
    cal.locale = locale
    let d = Date(timeIntervalSince1970: TimeInterval(atMs) / 1000.0)
    let now = Date()
    if cal.isDateInToday(d) { return "today".localized(for: locale) }
    if cal.isDateInYesterday(d) { return "yesterday".localized(for: locale) }
    let yd = cal.component(.year, from: d)
    let yn = cal.component(.year, from: now)
    let f = DateFormatter()
    f.locale = locale
    f.timeZone = .current
    if yd == yn {
        f.setLocalizedDateFormatFromTemplate("EEEEMMMMd")
    } else {
        f.setLocalizedDateFormatFromTemplate("EEEEMMMMdyyyy")
    }
    return f.string(from: d)
}

private enum ChatThreadRow: Identifiable {
    case daySeparator(label: String, dayKey: Int64)
    case message(UiMessage)

    var id: String {
        switch self {
        case let .daySeparator(_, dayKey):
            "day-\(dayKey)"
        case let .message(m):
            m.id
        }
    }
}

private func buildChatThreadRows(_ messages: [UiMessage], locale: Locale) -> [ChatThreadRow] {
    guard !messages.isEmpty else { return [] }
    var out: [ChatThreadRow] = []
    out.reserveCapacity(messages.count * 2)
    var cal = Calendar.current
    cal.timeZone = .current
    cal.locale = locale
    var lastDayStart: Int64?
    for m in messages {
        let d = Date(timeIntervalSince1970: TimeInterval(m.at) / 1000.0)
        let start = cal.startOfDay(for: d)
        let key = Int64(start.timeIntervalSince1970 * 1000.0)
        if lastDayStart != key {
            lastDayStart = key
            out.append(.daySeparator(label: formatMessageDaySeparator(m.at, locale: locale), dayKey: key))
        }
        out.append(.message(m))
    }
    return out
}

private let jazzAgeGroupNames = [
    "The Cat's Meow",
    "The Bee's Knees",
    "The Cat's Pajamas",
    "Cab Calloway",
    "The Night Owls",
    "Flapper Club"
]

private func jazzAgeDefaultGroupName() -> String {
    let idx = Int(Date().timeIntervalSince1970) % jazzAgeGroupNames.count
    return jazzAgeGroupNames[idx]
}

/**
 * Deterministic fallback glyph when no avatar/photo is uploaded.
 *
 * iOS previously used the first letter for groups; this makes groups and DMs easier to
 * visually differentiate by showing a jazz-age icon (cat/instruments/etc.) keyed off the
 * channel/thread id (fingerprint-like stable string).
 */
private let meshAvatarFallbackGlyphs: [String] = [
    "🐈‍⬛", // black cat
    "🎷", // saxophone
    "🎸", // guitar
    "🎺", // trumpet
    "🎹", // piano
    "🎻", // violin
    "🥁", // drum
    "🎤", // microphone
    "🎙️", // studio microphone
    "🎺",
    "🎶", "🎵",
    "✨", "🌙", "⭐", "💎",
    "🎭", "🎬", "🎞️",
    "📜", "🕯️", "🪶",
    "🍸", "🍷", "🥂", "🍾",
    "♟️", "🔮",
    "🧳", "🎩",
    "🫗",
]

/// FNV-1a 32-bit over UTF-16 code units (matches Android/core hashing expectations).
private func fnv1a32Utf16(_ s: String) -> UInt32 {
    var h: UInt32 = 0x811c9dc5
    for u in s.utf16 {
        h ^= UInt32(u)
        h = h &* 0x01000193
    }
    return h
}

private func meshGlyphForKey(_ key: String) -> String {
    let k = key.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !k.isEmpty, !meshAvatarFallbackGlyphs.isEmpty else { return "🐈‍⬛" }
    let idx = Int(fnv1a32Utf16(k) % UInt32(meshAvatarFallbackGlyphs.count))
    return meshAvatarFallbackGlyphs[idx]
}

private func meshTintForKey(_ key: String) -> Color {
    let k = key.trimmingCharacters(in: .whitespacesAndNewlines)
    let h = fnv1a32Utf16(k)
    let r = 36 + Int(h & 0xff) % 64
    let g = 28 + Int((h >> 8) & 0xff) % 56
    let b = 38 + Int((h >> 16) & 0xff) % 72
    return Color(red: Double(r) / 255.0, green: Double(g) / 255.0, blue: Double(b) / 255.0)
}

private func meshFallbackAvatarCircle(fingerprintKey: String, size: CGFloat = 52) -> some View {
    let glyph = meshGlyphForKey(fingerprintKey)
    let tint = meshTintForKey(fingerprintKey)
    let fontSize = min(max(size * 0.45, 16), 30)

    return ZStack {
        Circle()
            .fill(tint.opacity(0.55))
            .frame(width: size, height: size)
        Text(glyph)
            .font(.system(size: fontSize))
            .foregroundStyle(MessengerTheme.secondaryText)
    }
}

private struct PresentedChatFullscreenImage: Identifiable {
    let id = UUID()
    let dataUrl: String
}

private extension CGFloat {
    func messengerClampedZoom(to range: ClosedRange<Self>) -> Self {
        Swift.min(range.upperBound, Swift.max(range.lowerBound, self))
    }
}

/// Pinch zoom + drag when zoomed; double-tap to reset (minimal in-app photo viewer).
private struct MessengerFullscreenZoomPhoto: View {
    let dataUrl: String

    @Environment(\.locale) private var locale

    @State private var magnification: CGFloat = 1
    @State private var magnificationBase: CGFloat = 1
    @State private var pan = CGSize.zero
    @State private var panBase = CGSize.zero

    private let maxMag: CGFloat = 6

    private var magnificationGesture: some Gesture {
        MagnificationGesture()
            .onChanged { value in
                let next = (magnificationBase * value).messengerClampedZoom(to: 1 ... maxMag)
                magnification = next
                if magnification <= 1.02 {
                    pan = .zero
                    panBase = .zero
                }
            }
            .onEnded { _ in
                magnificationBase = magnification
                if magnification <= 1.02 {
                    magnification = 1
                    magnificationBase = 1
                    pan = .zero
                    panBase = .zero
                }
            }
    }

    private var dragGesture: some Gesture {
        DragGesture()
            .onChanged { gesture in
                guard magnification > 1.03 else { return }
                pan = CGSize(
                    width: panBase.width + gesture.translation.width,
                    height: panBase.height + gesture.translation.height,
                )
            }
            .onEnded { _ in
                panBase = pan
            }
    }

    var body: some View {
        ZStack {
            DataUrlImageView(dataUrl: dataUrl, useFill: false)
                .scaledToFit()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(8)
                .scaleEffect(magnification)
                .offset(pan)
                .accessibilityHint("pinch_zoom_hint".localized(for: locale))
                .simultaneousGesture(SimultaneousGesture(magnificationGesture, dragGesture))
                .onTapGesture(count: 2) {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        magnification = 1
                        magnificationBase = 1
                        pan = .zero
                        panBase = .zero
                    }
                }
        }
    }
}

struct ChatsHomeView: View {
    @EnvironmentObject private var app: AppViewModel
    @Environment(\.locale) private var locale
    @Environment(\.displayScale) private var displayScale
    @Environment(\.scenePhase) private var scenePhase

    private var liveKitConfigured: Bool {
        let s = (WirePayloadLimits.livekitUrl ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return !s.isEmpty
    }

    private func tr(_ key: String) -> String {
        key.localized(for: locale)
    }

    private func groupMemberPickerRow(fingerprint fp: String, displayName: String, showsDisclosure: Bool = false) -> some View {
        HStack(spacing: 12) {
            ZStack {
                Circle()
                    .fill(MessengerTheme.cardFill)
                    .frame(width: 36, height: 36)
                if let url = app.peerAvatars[fp], !url.isEmpty {
                    DataUrlImageView(dataUrl: url)
                        .frame(width: 36, height: 36)
                        .clipShape(Circle())
                } else {
                    Text(String(displayName.prefix(1)).uppercased())
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(MessengerTheme.secondaryText)
                }
            }
            Text(displayName)
            if showsDisclosure {
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
        }
    }

    /// Rasterize emoji for SwiftUI `Image` — avoids “?” placeholders from `Text` in materials / overlays.
    private func renderEmojiBitmap(_ string: String, pointSize: CGFloat) -> UIImage {
        let font =
            UIFont(name: "AppleColorEmoji", size: pointSize)
            ?? UIFont(name: "Apple Color Emoji", size: pointSize)
            ?? UIFont.systemFont(ofSize: pointSize)
        let attributes: [NSAttributedString.Key: Any] = [.font: font]
        let attributed = NSAttributedString(string: string, attributes: attributes)
        let r = attributed.boundingRect(
            with: CGSize(width: 400, height: 400),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            context: nil
        )
        let w = max(4, ceil(r.width) + 4)
        let h = max(4, ceil(r.height) + 4)
        let format = UIGraphicsImageRendererFormat()
        format.opaque = false
        format.scale = displayScale
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: w, height: h), format: format)
        return renderer.image { _ in
            let origin = CGPoint(x: (w - r.width) / 2, y: (h - r.height) / 2)
            attributed.draw(
                with: CGRect(origin: origin, size: r.size),
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                context: nil
            )
        }
    }
    @State private var showProfileSheet = false
    @State private var draft = ""
    @State private var showNewChatMenu = false
    @State private var showNewDm = false
    @State private var showNewGroup = false
    @State private var showGroupInfo = false
    @State private var showAddMembersSheet = false
    @State private var showRemoveMembersSheet = false
    @State private var groupRenameDraft = ""
    @State private var showTransferOwnershipSheet = false
    @State private var transferOwnershipConfirmation: TransferOwnershipConfirmation?
    @State private var addMembersSelection = Set<String>()
    @State private var removeMembersSelection = Set<String>()
    @State private var newGroupName = ""
    @State private var newGroupSelection = Set<String>()
    @State private var photosItem: PhotosPickerItem?
    @State private var bgPhotosItem: PhotosPickerItem?
    @State private var showBgPicker = false
    @State private var groupAvatarPhotosItem: PhotosPickerItem?
    @State private var pendingImageData: (mime: String, name: String, data: Data)?
    /// Set synchronously on Send so a second tap before the async work runs cannot double-send.
    @State private var composerSendInFlight = false
    /// Long-press target for custom reaction bar (SwiftUI `contextMenu` / UIMenu often shows emoji as “?”).
    @State private var reactionPickerMessageId: String?
    /// Newest `at` we have auto-scrolled to; avoids jumping to bottom when older pages prepend on scroll-up.
    @State private var threadAutoScrollNewestAt: Int64 = 0
    @State private var presentedChatFullscreenImage: PresentedChatFullscreenImage?
    @State private var photoSaveMessage: String?
    @State private var reactionPickerMessageText: String = ""

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [MessengerTheme.backgroundTop, MessengerTheme.backgroundBottom],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            .ignoresSafeArea()

            if app.showChatList {
                chatList
            } else {
                chatThread
            }

            if app.activeLiveKitCall != nil, !app.isLiveKitCallScreenPresented {
                minimizedCallPill
                    .padding(.horizontal, 20)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .padding(.top, 56)
                    .zIndex(1)
            }

            if let outgoing = app.outgoingLiveKitCall {
                VStack(spacing: 14) {
                    Text(tr("call_connecting"))
                        .font(.headline)
                        .foregroundStyle(.primary)
                    Text(callTargetDisplayName(outgoing.channelId))
                        .font(.subheadline)
                        .foregroundStyle(MessengerTheme.secondaryText)
                    ProgressView()
                        .tint(MessengerTheme.accent)
                    Button(role: .destructive) {
                        Task { await app.endOutgoingLiveKitCall() }
                    } label: {
                        Text(tr("call_end"))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                }
                .padding(20)
                .frame(maxWidth: 360)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.14), lineWidth: 1)
                )
                .padding(.horizontal, 20)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .padding(.top, 56)
                .zIndex(2)
            }

            if let inv = app.incomingCallInviteBanner {
                VStack(spacing: 12) {
                    Text(tr("incoming_call_title"))
                        .font(.headline)
                        .foregroundStyle(.primary)
                    Text(callerDisplayName(inv.senderFingerprint))
                        .font(.subheadline)
                        .foregroundStyle(MessengerTheme.secondaryText)
                    HStack(spacing: 12) {
                        Button(role: .cancel) {
                            Task { await app.declineIncomingCallInvite() }
                        } label: {
                            Text(tr("call_decline"))
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .disabled(app.acceptingIncomingCallId != nil)
                        Button {
                            Task { await app.acceptIncomingCallInvite() }
                        } label: {
                            if app.acceptingIncomingCallId != nil {
                                ProgressView()
                                    .tint(.white)
                                    .frame(maxWidth: .infinity)
                            } else {
                                Text(tr("call_accept"))
                                    .frame(maxWidth: .infinity)
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(app.acceptingIncomingCallId != nil)
                    }
                }
                .padding(20)
                .frame(maxWidth: 360)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.14), lineWidth: 1)
                )
                .padding(.horizontal, 20)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .padding(.top, 56)
            }
        }
        .messengerArtDecoTopHairline()
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                app.refreshRelayMinUpgradeBanner()
            }
        }
        .navigationTitle(app.showChatList ? "" : threadTitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(MessengerTheme.backgroundTop, for: .navigationBar)
        .toolbarBackground(.visible, for: .navigationBar)
        .toolbarColorScheme(.dark, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                if app.showChatList {
                    Button {
                        showProfileSheet = true
                    } label: {
                        selfProfileToolbarTitle
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(tr("open_profile_ax"))
                } else {
                    Button {
                        app.showChatList = true
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.body.weight(.semibold))
                            // Minimum 44pt tap target (HIG); avoids missed taps on the chevron glyph.
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(tr("back_to_chats_ax"))
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                if app.showChatList {
                    HStack {
                        RelayLogoToolbarImage(data: app.relayLogoData)
                        Button {
                            showNewChatMenu = true
                        } label: {
                            Image(systemName: "plus")
                        }
                        .accessibilityLabel(tr("new_chat_ax"))
                    }
                }
            }
        }
        .sheet(isPresented: $showProfileSheet) {
            SettingsSheet(profileOnly: true)
                .environmentObject(app)
        }
        .confirmationDialog(tr("new_chat_menu_title"), isPresented: $showNewChatMenu) {
            Button(tr("private_chat")) { showNewDm = true }
            Button(tr("new_group")) {
                newGroupName = jazzAgeDefaultGroupName()
                showNewGroup = true
            }
            Button(tr("cancel"), role: .cancel) {}
        }
        .sheet(isPresented: $showNewDm) {
            NavigationStack {
                List(peerPickerRows, id: \.self) { fp in
                    Button {
                        app.openDm(peerFingerprint: fp)
                        showNewDm = false
                    } label: {
                        Text(peerDisplayName(for: fp))
                    }
                }
                .navigationTitle(tr("message_peer_title"))
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(tr("cancel")) { showNewDm = false }
                    }
                }
            }
        }
        .sheet(isPresented: $showNewGroup) {
            NavigationStack {
                Form {
                    TextField(tr("group_name_placeholder"), text: $newGroupName)
                    Section(tr("members_section")) {
                        ForEach(peerPickerRows, id: \.self) { fp in
                            Toggle(isOn: Binding(
                                get: { newGroupSelection.contains(fp) },
                                set: { on in
                                    if on { newGroupSelection.insert(fp) } else { newGroupSelection.remove(fp) }
                                }
                            )) {
                                Text(peerDisplayName(for: fp))
                            }
                        }
                    }
                }
                .navigationTitle(tr("new_group"))
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(tr("cancel")) {
                            showNewGroup = false
                            newGroupName = ""
                            newGroupSelection = []
                        }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button(tr("create")) {
                            let name = newGroupName.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !name.isEmpty, !newGroupSelection.isEmpty else { return }
                            Task {
                                await app.createGroup(name: name, memberFingerprints: Array(newGroupSelection))
                                showNewGroup = false
                                newGroupName = ""
                                newGroupSelection = []
                            }
                        }
                    }
                }
            }
        }
        .sheet(isPresented: $showGroupInfo) {
            groupInfoSheet
                .onAppear {
                    if let tid = app.selectedThreadId,
                       let ch = app.channels.first(where: { $0.id == tid })
                    {
                        groupRenameDraft = ch.name
                        showTransferOwnershipSheet = false
                        transferOwnershipConfirmation = nil
                    }
                }
        }
        .tint(MessengerTheme.accent)
    }

    private var peerPickerRows: [String] {
        let selfFp = app.myFingerprintHex
        return app.relayPeerFingerprints.filter { $0 != selfFp }
    }

    private func peerDisplayName(for fp: String) -> String {
        let n = app.peerNames[fp]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return n.isEmpty ? tr("contact_fallback") : n
    }

    private func callerDisplayName(_ fp: String) -> String {
        peerDisplayName(for: fp)
    }

    private func callTargetDisplayName(_ channelId: String) -> String {
        if channelId.hasPrefix("dm:") {
            return peerDisplayName(for: String(channelId.dropFirst(3)))
        }
        if let channel = app.channels.first(where: { $0.id == channelId }) {
            let name = channel.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty { return name }
        }
        return channelId
    }

    private var sidebarRows: [ChatListRow] {
        buildSidebarRows(
            channels: app.channels,
            threads: app.chatThreads,
            peerNames: app.peerNames,
            peerAvatars: app.peerAvatars,
            selfFingerprint: app.myFingerprintHex.isEmpty ? nil : app.myFingerprintHex,
            locale: locale
        )
    }

    private var threadTitle: String {
        guard let tid = app.selectedThreadId else { return tr("chat") }
        if tid.hasPrefix("dm:") {
            let fp = String(tid.dropFirst(3))
            return app.peerNames[fp].flatMap { $0.isEmpty ? nil : $0 } ?? tr("contact_fallback")
        }
        let raw = app.channels.first { $0.id == tid }?.name ?? ""
        let named = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return named.isEmpty ? tr("group") : named
    }

    private var chatList: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let err = app.syncError, !err.isEmpty {
                Text(err)
                    .font(.caption)
                    .foregroundStyle(.red.opacity(0.9))
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
            }
            if app.showRelayMinUpgradeBanner {
                VStack(alignment: .leading, spacing: 10) {
                    Text(tr("relay_min_upgrade_banner_body"))
                        .font(.caption)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 10) {
                        Button(tr("relay_min_upgrade_dismiss")) {
                            app.dismissRelayMinUpgradeBanner()
                        }
                        .buttonStyle(.bordered)
                        Spacer(minLength: 0)
                        Button(tr("relay_min_upgrade_open_settings")) {
                            app.openSettingsWithThreatExpanded = true
                            app.requestedTab = 2
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
                .padding(12)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.14), lineWidth: 1)
                )
                .padding(.horizontal, 16)
                .padding(.vertical, 6)
            }
            if sidebarRows.isEmpty {
                emptyChatListPlaceholder
            } else {
                List(sidebarRows) { row in
                    Button {
                        app.selectThread(row.id)
                        app.showChatList = false
                    } label: {
                        let seenAt = app.lastSeenAtByThread[row.id] ?? 0
                        HStack(spacing: 14) {
                            avatarCircle(fp: row.avatarFp, fallbackKey: row.id, title: row.title)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(row.title)
                                    .font(.system(.headline, design: .serif))
                                    .foregroundStyle(.white)
                                if let sub = row.subtitle {
                                    Text(sub)
                                        .font(.system(.subheadline, design: .serif))
                                        .foregroundStyle(MessengerTheme.secondaryText)
                                        .lineLimit(1)
                                }
                            }
                            Spacer(minLength: 0)
                            if row.lastIncomingMessageAt > 0,
                               row.lastIncomingMessageAt > seenAt,
                               app.selectedThreadId != row.id {
                                Image(systemName: "pawprint.fill")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(MessengerTheme.accent)
                                    .accessibilityLabel(tr("unread_ax"))
                            }
                        }
                        .padding(.vertical, 6)
                    }
                    .listRowBackground(MessengerTheme.listRowHighlight)
                }
                .refreshable { await app.refreshRelayMessengerState() }
                .scrollContentBackground(.hidden)
            }
        }
    }

    /// Upper bound for how wide the toolbar name may grow (~12 Latin characters at body text size).
    private var toolbarProfileNameMaxWidth: CGFloat {
        let twelveWide = "MMMMMMMMMMMM"
        let font = UIFont.preferredFont(forTextStyle: .subheadline)
        let w = (twelveWide as NSString).size(withAttributes: [.font: font]).width
        return ceil(w) + 10
    }

    /// Full name up to 12 characters; longer names replace the last three characters with `...`.
    private func savePhotoToLibrary(dataUrl: String) {
        guard dataUrl.hasPrefix("data:"),
              let idx = dataUrl.firstIndex(of: ",") else { return }
        let payload = String(dataUrl[dataUrl.index(after: idx)...]).filter { !$0.isWhitespace }
        guard let data = Data(base64Encoded: payload, options: [.ignoreUnknownCharacters]),
              let image = UIImage(data: data) else {
            photoSaveMessage = tr("photo_save_failed")
            schedulePhotoSaveMessageDismiss()
            return
        }
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            DispatchQueue.main.async {
                guard status == .authorized || status == .limited else {
                    photoSaveMessage = tr("photo_save_failed")
                    schedulePhotoSaveMessageDismiss()
                    return
                }
                PHPhotoLibrary.shared().performChanges({
                    PHAssetChangeRequest.creationRequestForAsset(from: image)
                }) { success, _ in
                    DispatchQueue.main.async {
                        photoSaveMessage = success ? tr("photo_saved") : tr("photo_save_failed")
                        schedulePhotoSaveMessageDismiss()
                    }
                }
            }
        }
    }

    private func schedulePhotoSaveMessageDismiss() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
            withAnimation { photoSaveMessage = nil }
        }
    }

    private func toolbarProfileDisplayLabel(for rawName: String) -> String {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = name.isEmpty ? tr("you") : name
        guard base.count > 12 else { return base }
        let prefixLen = base.count - 3
        guard prefixLen > 0 else { return "..." }
        return String(base.prefix(prefixLen)) + "..."
    }

    private var selfProfileToolbarTitle: some View {
        let rawName = app.profileDisplayName
        let displayLabel = toolbarProfileDisplayLabel(for: rawName)
        let initialSource = rawName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? tr("you") : rawName
        return HStack(alignment: .center, spacing: 10) {
            ZStack {
                Circle()
                    .fill(MessengerTheme.cardFill)
                    .frame(width: 34, height: 34)
                if let u = app.profileAvatar, !u.isEmpty {
                    DataUrlImageView(dataUrl: u)
                        .frame(width: 34, height: 34)
                        .clipShape(Circle())
                } else {
                    Text(String(initialSource.prefix(1)).uppercased())
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(MessengerTheme.secondaryText)
                }
            }
            Text(displayLabel)
                .font(.system(.subheadline, design: .serif).weight(.semibold))
                .foregroundStyle(.white)
                .lineLimit(1)
        }
        .layoutPriority(1)
    }

    private var selfProfileBanner: some View {
        let name = app.profileDisplayName.trimmingCharacters(in: .whitespacesAndNewlines)
        let label = name.isEmpty ? tr("you") : name
        return HStack(alignment: .center, spacing: 14) {
            ZStack {
                Circle()
                    .fill(MessengerTheme.cardFill)
                    .frame(width: 52, height: 52)
                if let u = app.profileAvatar, !u.isEmpty {
                    DataUrlImageView(dataUrl: u)
                        .frame(width: 52, height: 52)
                        .clipShape(Circle())
                } else {
                    Text(String(label.prefix(1)).uppercased())
                        .font(.headline)
                        .foregroundStyle(MessengerTheme.secondaryText)
                }
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(label)
                    .font(.system(.headline, design: .serif))
                    .foregroundStyle(.white)
                if name.isEmpty {
                    Text(tr("set_name_in_settings"))
                        .font(.caption)
                        .foregroundStyle(MessengerTheme.secondaryText)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(MessengerTheme.backgroundTop.opacity(0.55))
    }

    private var emptyChatListPlaceholder: some View {
        VStack(spacing: 16) {
            if peerPickerRows.isEmpty {
                Text(tr("waiting_party_title"))
                    .font(.system(.title3, design: .serif).weight(.semibold))
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                Text(tr("waiting_party_subtitle"))
                    .font(.system(.subheadline, design: .serif))
                    .multilineTextAlignment(.center)
                    .foregroundStyle(MessengerTheme.secondaryText)
                    .padding(.horizontal, 36)
            } else {
                Image(systemName: "bubble.left.and.bubble.right.fill")
                    .font(.system(size: 56))
                    .foregroundStyle(MessengerTheme.accent.opacity(0.85))
                Text(tr("no_chats_title"))
                    .font(.system(.title2, design: .serif).weight(.semibold))
                    .foregroundStyle(.white)
                Text(tr("no_chats_subtitle"))
                    .font(.system(.subheadline, design: .serif))
                    .multilineTextAlignment(.center)
                    .foregroundStyle(MessengerTheme.secondaryText)
                    .padding(.horizontal, 36)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 28)
    }

    @ViewBuilder
    private func avatarCircle(fp: String?, fallbackKey: String, title: String) -> some View {
        // Priority: group avatar (keyed by channelId) → peer avatar → fallback icon.
        if let groupAvatarUrl = app.groupAvatars[fallbackKey], !groupAvatarUrl.isEmpty {
            DataUrlImageView(dataUrl: groupAvatarUrl)
                .frame(width: 52, height: 52)
                .clipShape(Circle())
        } else if let fp, let url = app.peerAvatars[fp], !url.isEmpty {
            DataUrlImageView(dataUrl: url)
                .frame(width: 52, height: 52)
                .clipShape(Circle())
        } else {
            let key = (fp == nil || fp!.isEmpty) ? fallbackKey : fp!
            let finalKey = key.isEmpty ? title : key
            meshFallbackAvatarCircle(fingerprintKey: finalKey, size: 52)
        }
    }

    @ViewBuilder
    private var chatThread: some View {
        VStack(spacing: 0) {
            if let err = app.syncError {
                Text(err)
                    .font(.caption)
                    .foregroundStyle(.red.opacity(0.9))
                    .padding(8)
            }
            ScrollViewReader { proxy in
                ZStack {
                    if let bg = app.selectedThreadBackgroundDataUrl, !bg.isEmpty {
                        DataUrlImageView(dataUrl: bg, useFill: false)
                            .opacity(0.20)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .clipped()
                            .allowsHitTesting(false)
                    }
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 12) {
                            if app.threadHasMoreHistory {
                                HStack {
                                    Spacer()
                                    if app.threadLoadingOlder {
                                        ProgressView()
                                            .tint(MessengerTheme.secondaryText)
                                    }
                                    Spacer()
                                }
                                .padding(.vertical, 10)
                                .frame(maxWidth: .infinity)
                                .onAppear {
                                    Task { await app.loadMoreThreadHistory() }
                                }
                            }
                            ForEach(buildChatThreadRows(app.threadMessages, locale: locale)) { row in
                                switch row {
                                case let .daySeparator(label, _):
                                    chatDateSeparator(label)
                                case let .message(m):
                                    messageBubble(m)
                                        .id(m.id)
                                }
                            }
                        }
                        .padding()
                    }
                }
                .refreshable { await app.refreshRelayMessengerState() }
                .onChange(of: app.threadMessages) { _, messages in
                    guard let last = messages.last else { return }
                    if threadAutoScrollNewestAt == 0 || last.at > threadAutoScrollNewestAt {
                        threadAutoScrollNewestAt = last.at
                        withAnimation { proxy.scrollTo(last.id, anchor: .bottom) }
                    }
                }
            }
            composer
        }
        .onChange(of: bgPhotosItem) { _, item in
            guard let item else { return }
            let tid = app.selectedThreadId ?? ""
            guard !tid.isEmpty else { return }
            let isDm = tid.hasPrefix("dm:")
            Task { @MainActor in
                if let data = try? await item.loadTransferable(type: Data.self) {
                    if isDm {
                        if let url = ChatBackgroundCodec.jpegDataUrlFromPickerData(data) {
                            app.setDmChatBackground(threadId: tid, dataUrl: url)
                        }
                    } else {
                        if let jpeg = ChatBackgroundCodec.jpegBytesFromPickerData(data, maxBytes: 650_000) {
                            await app.setGroupChatBackground(channelId: tid, jpegBytes: jpeg)
                        }
                    }
                }
                bgPhotosItem = nil
            }
        }
        .onChange(of: groupAvatarPhotosItem) { _, item in
            guard let item else { return }
            let tid = app.selectedThreadId ?? ""
            guard !tid.isEmpty, !tid.hasPrefix("dm:") else { return }
            Task { @MainActor in
                if let data = try? await item.loadTransferable(type: Data.self),
                   let url = ChatBackgroundCodec.jpegDataUrlFromPickerData(data) {
                    await app.setGroupAvatar(channelId: tid, dataUrl: url)
                }
                groupAvatarPhotosItem = nil
            }
        }
        .task(id: app.selectedThreadId) {
            reactionPickerMessageId = nil
            threadAutoScrollNewestAt = 0
            await app.loadInitialThreadPage()
            await app.sendReadReceiptForOpenThread()
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                let tid = app.selectedThreadId ?? ""
                let isGroup = !tid.hasPrefix("dm:") && !tid.isEmpty
                let selfFp = app.myFingerprintHex
                let isDm = tid.hasPrefix("dm:")
                let ch = isGroup ? app.channels.first { $0.id == tid } : nil
                let canEditBg = (isDm && !tid.isEmpty) || (ch?.ownerFingerprint == selfFp && !selfFp.isEmpty)
                let hasBg = !(app.selectedThreadBackgroundDataUrl ?? "").isEmpty
                if !tid.isEmpty {
                    Menu {
                        if liveKitConfigured {
                            Button {
                                Task { await app.startOutgoingVoiceCall(media: "audio") }
                            } label: {
                                Label(tr("phone_ax"), systemImage: "phone.fill")
                            }
                            Button {
                                Task { await app.startOutgoingVoiceCall(media: "video") }
                            } label: {
                                Label(tr("video_call_ax"), systemImage: "video.fill")
                            }
                        }
                        if isGroup {
                            Button {
                                showGroupInfo = true
                            } label: {
                                Label("group_button".localized(for: locale), systemImage: "person.3.fill")
                            }
                        }
                        if canEditBg {
                            Divider()
                            Button {
                                showBgPicker = true
                            } label: {
                                Label("chat_background_set".localized(for: locale), systemImage: "photo")
                            }
                            Button(role: .destructive) {
                                if isDm {
                                    app.setDmChatBackground(threadId: tid, dataUrl: nil)
                                } else {
                                    Task { await app.clearGroupChatBackground(channelId: tid) }
                                }
                            } label: {
                                Label("chat_background_remove".localized(for: locale), systemImage: "xmark.circle")
                            }
                            .disabled(!hasBg)
                        }
                    } label: {
                        Image(systemName: "plus")
                    }
                }
            }
        }
        .photosPicker(isPresented: $showBgPicker, selection: $bgPhotosItem, matching: .images)
        .fullScreenCover(item: $presentedChatFullscreenImage) { item in
            NavigationStack {
                ZStack {
                    Color.black.ignoresSafeArea()
                    MessengerFullscreenZoomPhoto(dataUrl: item.dataUrl)
                    if let msg = photoSaveMessage {
                        VStack {
                            Spacer()
                            Text(msg)
                                .font(.subheadline)
                                .foregroundStyle(.white)
                                .padding(.horizontal, 16)
                                .padding(.vertical, 8)
                                .background(Color.black.opacity(0.6))
                                .clipShape(RoundedRectangle(cornerRadius: 8))
                                .padding(.bottom, 32)
                        }
                        .transition(.opacity)
                        .animation(.easeInOut, value: photoSaveMessage)
                    }
                }
                .navigationTitle(tr("photo_nav_title"))
                .navigationBarTitleDisplayMode(.inline)
                .toolbarBackground(Color.black.opacity(0.42), for: .navigationBar)
                .toolbarColorScheme(.dark, for: .navigationBar)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button(tr("save_photo")) {
                            savePhotoToLibrary(dataUrl: item.dataUrl)
                        }
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        Button(tr("done")) { presentedChatFullscreenImage = nil }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func chatDateSeparator(_ label: String) -> some View {
        HStack(spacing: 8) {
            Rectangle()
                .fill(MessengerTheme.secondaryText.opacity(0.22))
                .frame(height: 1)
            Text(label.uppercased())
                .font(.caption2.weight(.semibold))
                .foregroundStyle(MessengerTheme.secondaryText.opacity(0.9))
                .tracking(0.35)
            Rectangle()
                .fill(MessengerTheme.secondaryText.opacity(0.22))
                .frame(height: 1)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private func messageSenderAvatar(senderFp: String, isSelf: Bool) -> some View {
        let url = isSelf ? app.profileAvatar : app.peerAvatars[senderFp]
        let display: String =
            isSelf
            ? (app.profileDisplayName.isEmpty ? tr("you") : app.profileDisplayName)
            : (app.peerNames[senderFp].flatMap { $0.isEmpty ? nil : $0 } ?? tr("contact_fallback"))
        let label = String(display.prefix(1))
        ZStack {
            Circle()
                .fill(MessengerTheme.cardFill)
                .frame(width: 28, height: 28)
            if let url, !url.isEmpty {
                DataUrlImageView(dataUrl: url)
                    .frame(width: 28, height: 28)
                    .clipShape(Circle())
            } else {
                Text(String(label.prefix(1)).uppercased())
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(MessengerTheme.secondaryText)
            }
        }
    }

    @ViewBuilder
    private func messageBubble(_ m: UiMessage) -> some View {
        let selfFp = app.myFingerprintHex
        let isSelf = m.sender == selfFp
        let canReact = m.systemEvent == nil && m.reactionEvent == nil
        let tid = app.selectedThreadId ?? ""
        let readAt = app.readReceiptAtByThread[tid] ?? 0
        HStack(alignment: .top, spacing: 8) {
            messageSenderAvatar(senderFp: m.sender, isSelf: isSelf)
            VStack(alignment: .leading, spacing: 6) {
            Text(
                isSelf
                    ? (app.profileDisplayName.isEmpty ? tr("you") : app.profileDisplayName)
                    : (app.peerNames[m.sender].flatMap { $0.isEmpty ? nil : $0 } ?? tr("contact_fallback"))
            )
                .font(.system(.caption, design: .serif).weight(.semibold))
                .foregroundStyle(MessengerTheme.accent)
            if let sys = m.systemEvent {
                switch sys {
                case let .ownershipTransferred(nu):
                    Text(
                        "ownership_transferred_fmt".localizedFormat(
                            for: locale,
                            app.peerNames[nu].flatMap { $0.isEmpty ? nil : $0 } ?? tr("contact_fallback")
                        )
                    )
                        .font(.subheadline)
                        .foregroundStyle(MessengerTheme.secondaryText)
                case .groupDeleted:
                    Text(tr("group_deleted"))
                        .font(.subheadline)
                        .foregroundStyle(MessengerTheme.secondaryText)
                case let .groupRenamed(nn):
                    Text("renamed_to_fmt".localizedFormat(for: locale, nn))
                        .font(.subheadline)
                        .foregroundStyle(MessengerTheme.secondaryText)
                }
            } else if m.reactionEvent != nil {
                EmptyView()
            } else {
                if !m.text.isEmpty {
                    Text(m.text)
                        .font(.system(.body, design: .serif))
                        .foregroundStyle(.white)
                        .textSelection(.enabled)
                }
                if let a = m.attachment {
                    if a.mime.lowercased().hasPrefix("image/") {
                        Button {
                            presentedChatFullscreenImage = PresentedChatFullscreenImage(dataUrl: a.dataUrl)
                        } label: {
                            DataUrlImageView(dataUrl: a.dataUrl, useFill: false)
                                .frame(maxHeight: 200)
                                .cornerRadius(8)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(tr("view_fullsize_photo_ax"))
                    } else {
                        DataUrlImageView(dataUrl: a.dataUrl, useFill: false)
                            .frame(maxHeight: 200)
                            .cornerRadius(8)
                    }
                }
            }
            if !m.reactions.isEmpty {
                reactionSummaryStrip(m.reactions)
            }
            HStack(spacing: 6) {
                Spacer(minLength: 12)
                Text(formatMessageTime(m.at, locale: locale))
                    .font(.caption2)
                    .foregroundStyle(MessengerTheme.secondaryText)
                if isSelf, !m.pendingRelayDelivery, readAt >= m.at {
                    Text("✓")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(MessengerTheme.accent)
                        .accessibilityLabel(tr("read_status"))
                }
                if isSelf, m.pendingRelayDelivery {
                    Image(systemName: "hourglass")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color(white: 0.5))
                        .accessibilityLabel(tr("sending_to_relay_ax"))
                }
            }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(isSelf ? MessengerTheme.accent.opacity(0.15) : MessengerTheme.cardFill)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(alignment: .top) {
            if reactionPickerMessageId == m.id {
                reactionPickerFloatingBar(messageId: m.id, text: reactionPickerMessageText)
                    .offset(y: -72)
            }
        }
        .zIndex(reactionPickerMessageId == m.id ? 100 : 0)
        .onLongPressGesture(minimumDuration: 0.45) {
            if canReact {
                reactionPickerMessageId = m.id
                reactionPickerMessageText = m.text
            }
        }
    }

    /// Anchored to the long-pressed bubble. Emoji are drawn into bitmaps — SwiftUI `Text` in overlays still
    /// often shows “?” for color emoji on some OS builds.
    @ViewBuilder
    private func reactionPickerFloatingBar(messageId: String, text: String) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
                if !text.isEmpty {
                    Button {
                        UIPasteboard.general.string = text
                        reactionPickerMessageId = nil
                    } label: {
                        Label(tr("copy_message"), systemImage: "doc.on.doc")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(MessengerTheme.secondaryText)
                    }
                    .buttonStyle(.plain)
                    Divider().frame(height: 28)
                }
                ForEach(reactionPresets, id: \.self) { emoji in
                    Button {
                        reactionPickerMessageId = nil
                        Task { await app.toggleReaction(targetMessageId: messageId, emoji: emoji) }
                    } label: {
                        Image(uiImage: renderEmojiBitmap(emoji, pointSize: 34))
                            .interpolation(.high)
                            .resizable()
                            .scaledToFit()
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                Button {
                    reactionPickerMessageId = nil
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.title2)
                        .symbolRenderingMode(.hierarchical)
                        .foregroundStyle(MessengerTheme.secondaryText)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .shadow(color: .black.opacity(0.35), radius: 10, y: 4)
    }

    /// Renders emoji with a system font so color emoji display correctly (caption styles often show “?”).
    @ViewBuilder
    private func reactionSummaryStrip(_ reactions: [String: [String]]) -> some View {
        let rows = reactions.map { (emoji: $0.key, count: $0.value.count) }.sorted { $0.emoji < $1.emoji }
        HStack(spacing: 8) {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                HStack(spacing: 4) {
                    Image(uiImage: renderEmojiBitmap(row.emoji, pointSize: 20))
                        .interpolation(.high)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 26, height: 26)
                    Text("\(row.count)")
                        .font(.caption2)
                        .foregroundStyle(MessengerTheme.secondaryText)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Color.white.opacity(0.1))
                .clipShape(Capsule())
            }
        }
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let p = pendingImageData {
                HStack {
                    Text("image_kb_fmt".localizedFormat(for: locale, p.data.count / 1024))
                        .font(.caption)
                        .foregroundStyle(MessengerTheme.secondaryText)
                    Spacer()
                    Button(tr("remove")) { pendingImageData = nil }
                        .font(.caption)
                }
                .padding(.horizontal, 12)
            }
            HStack(alignment: .bottom) {
                PhotosPicker(selection: $photosItem, matching: .images) {
                    Image(systemName: "paperclip")
                        .font(.title3)
                        .foregroundStyle(MessengerTheme.accent)
                }
                .onChange(of: photosItem) { _, item in
                    guard let item else { return }
                    Task {
                        if let data = try? await item.loadTransferable(type: Data.self) {
                            pendingImageData = ("image/jpeg", "photo.jpg", data)
                        }
                        photosItem = nil
                    }
                }
                TextField(tr("message_placeholder"), text: $draft, axis: .vertical)
                    .textFieldStyle(.plain)
                    .padding(10)
                    .background(MessengerTheme.cardFill)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .foregroundStyle(.white)
                    .lineLimit(1 ... 5)
                Button {
                    guard !composerSendInFlight else { return }
                    composerSendInFlight = true
                    Task { @MainActor in
                        defer { composerSendInFlight = false }
                        // Clear the composer immediately so the UI is ready for the next message,
                        // even if network send / relay ack takes time.
                        let captionOrText = draft
                        draft = ""
                        if let img = pendingImageData {
                            await app.sendAttachment(mime: img.mime, name: img.name, bytes: img.data, caption: captionOrText)
                            pendingImageData = nil
                        } else {
                            await app.sendDraft(captionOrText)
                        }
                    }
                } label: {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.title)
                        .symbolRenderingMode(.hierarchical)
                }
                .disabled(
                    app.selectedThreadId == nil
                        || app.busy
                        || composerSendInFlight
                        || (draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && pendingImageData == nil)
                )
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(MessengerTheme.backgroundTop.opacity(0.95))
        }
    }

    private var minimizedCallPill: some View {
        let session = app.activeLiveKitCall
        let isVideo = session?.media == "video" || session?.media == "av"
        return Button {
            app.reopenActiveLiveKitCall()
        } label: {
            HStack(spacing: 10) {
                Image(systemName: isVideo ? "video.fill" : "phone.fill")
                    .font(.body.weight(.semibold))
                Text(tr("call_reopen"))
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                Spacer(minLength: 4)
                Image(systemName: "arrow.up.left.and.arrow.down.right")
                    .font(.caption.weight(.bold))
            }
            .foregroundStyle(MessengerTheme.headingText)
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(MessengerTheme.accent.opacity(0.45), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .frame(maxWidth: 260)
        .accessibilityLabel(tr("call_reopen"))
    }

    private var groupInfoSheet: some View {
        let tid = app.selectedThreadId
        let ch = tid.flatMap { id in app.channels.first { $0.id == id } }
        let selfFp = app.myFingerprintHex
        let isOwner = ch?.ownerFingerprint == selfFp && !selfFp.isEmpty
        func displayNameOrContact(_ fp: String) -> String {
            let name = app.peerNames[fp]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !name.isEmpty { return name }
            if fp == selfFp { return tr("you") }
            return tr("contact_fallback")
        }
        return NavigationStack {
            if let tid, let ch {
                let groupTitle = ch.name.trimmingCharacters(in: .whitespacesAndNewlines)
                let navTitle = groupTitle.isEmpty ? tr("group") : groupTitle
                let members = Array(Set([selfFp] + ch.memberFingerprints)).filter { !$0.isEmpty }
                    .sorted { a, b in displayNameOrContact(a).localizedCaseInsensitiveCompare(displayNameOrContact(b)) == .orderedAscending }
                let inGroup = Set(members)
                let eligiblePeerIds = Set(app.relayPeerFingerprints)
                    .union(app.peerNames.keys)
                    .union(app.peerAvatars.keys)
                    .subtracting(inGroup)
                    .filter { !$0.isEmpty && $0 != selfFp }
                let eligiblePeers = Array(eligiblePeerIds)
                    .sorted { a, b in displayNameOrContact(a).localizedCaseInsensitiveCompare(displayNameOrContact(b)) == .orderedAscending }
                let transferCandidates = groupOwnershipTransferCandidates(
                    members: members,
                    selfFingerprint: selfFp,
                    displayName: displayNameOrContact
                )
                Form {
                    Section(tr("members_section")) {
                        ForEach(members, id: \.self) { fp in
                            Text(displayNameOrContact(fp))
                        }
                    }
                    if let ow = ch.ownerFingerprint, !ow.isEmpty {
                        Text("owner_line_fmt".localizedFormat(for: locale, displayNameOrContact(ow)))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if isOwner {
                        Section(tr("owner_section")) {
                            PhotosPicker(selection: $groupAvatarPhotosItem, matching: .images) {
                                Text(tr("change_group_avatar"))
                            }
                            if let existing = app.groupAvatars[tid], !existing.isEmpty {
                                Button(tr("remove_group_avatar"), role: .destructive) {
                                    Task { await app.setGroupAvatar(channelId: tid, dataUrl: nil) }
                                }
                            }
                            TextField(tr("group_rename_placeholder"), text: $groupRenameDraft)
                            Button(tr("rename")) {
                                Task {
                                    await app.renameGroup(channelId: tid, newName: groupRenameDraft)
                                    showGroupInfo = false
                                }
                            }
                            Button(tr("transfer_ownership")) {
                                showTransferOwnershipSheet = true
                            }
                            .disabled(app.busy)
                            Button(tr("add_members_btn")) {
                                addMembersSelection = []
                                showAddMembersSheet = true
                            }
                            .disabled(app.busy || eligiblePeers.isEmpty)

                            Button(tr("remove_members_btn")) {
                                removeMembersSelection = []
                                showRemoveMembersSheet = true
                            }
                            .disabled(app.busy || ch.memberFingerprints.isEmpty)
                            Button(tr("delete_group"), role: .destructive) {
                                Task {
                                    await app.deleteGroup(channelId: tid)
                                    showGroupInfo = false
                                }
                            }
                        }
                    }
                    Section(tr("actions_section")) {
                        Button(tr("leave_group")) {
                            Task {
                                await app.leaveGroup(channelId: tid)
                                showGroupInfo = false
                            }
                        }
                    }
                }
                .navigationTitle(navTitle)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(tr("close")) { showGroupInfo = false }
                    }
                }
                .sheet(isPresented: $showAddMembersSheet) {
                    NavigationStack {
                        VStack(spacing: 0) {
                            if eligiblePeers.isEmpty {
                                ContentUnavailableView(tr("no_eligible_members"), systemImage: "person.crop.circle.badge.xmark")
                                    .padding(.top, 12)
                            } else {
                                List(eligiblePeers, id: \.self) { fp in
                                    Toggle(isOn: Binding(
                                        get: { addMembersSelection.contains(fp) },
                                        set: { on in
                                            if on { addMembersSelection.insert(fp) } else { addMembersSelection.remove(fp) }
                                        }
                                    )) {
                                        groupMemberPickerRow(fingerprint: fp, displayName: displayNameOrContact(fp))
                                    }
                                }
                                .scrollContentBackground(.hidden)
                            }
                            Divider()
                            HStack(spacing: 12) {
                                Button(tr("cancel")) {
                                    showAddMembersSheet = false
                                }
                                .buttonStyle(.bordered)
                                .tint(MessengerTheme.accent)
                                .frame(maxWidth: .infinity)
                                Button(tr("add")) {
                                    let toAdd = Array(addMembersSelection)
                                    guard !toAdd.isEmpty else { return }
                                    Task {
                                        for fp in toAdd {
                                            await app.addGroupMember(channelId: tid, memberFingerprint: fp)
                                        }
                                        showAddMembersSheet = false
                                        showGroupInfo = false
                                        addMembersSelection = []
                                    }
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(MessengerTheme.accent)
                                .disabled(app.busy || addMembersSelection.isEmpty)
                                .frame(maxWidth: .infinity)
                            }
                            .padding(12)
                            .background(MessengerTheme.backgroundTop.opacity(0.95))
                        }
                        .navigationTitle(tr("add_members_title"))
                        .navigationBarTitleDisplayMode(.inline)
                    }
                }
                .sheet(isPresented: $showTransferOwnershipSheet) {
                    NavigationStack {
                        VStack(spacing: 0) {
                            if transferCandidates.isEmpty {
                                ContentUnavailableView(tr("no_transfer_candidates"), systemImage: "person.crop.circle.badge.xmark")
                                    .padding(.top, 12)
                            } else {
                                List(transferCandidates, id: \.self) { fp in
                                    let displayName = displayNameOrContact(fp)
                                    Button {
                                        transferOwnershipConfirmation = TransferOwnershipConfirmation(
                                            channelId: tid,
                                            fingerprint: fp,
                                            displayName: displayName
                                        )
                                        showTransferOwnershipSheet = false
                                    } label: {
                                        groupMemberPickerRow(fingerprint: fp, displayName: displayName, showsDisclosure: true)
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                }
                                .scrollContentBackground(.hidden)
                            }
                        }
                        .navigationTitle(tr("transfer_ownership_title"))
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button(tr("cancel")) {
                                    showTransferOwnershipSheet = false
                                }
                            }
                        }
                    }
                }
                .sheet(isPresented: $showRemoveMembersSheet) {
                    NavigationStack {
                        VStack(spacing: 0) {
                            let removable = ch.memberFingerprints
                                .filter { !$0.isEmpty && $0 != selfFp && $0 != ch.ownerFingerprint }
                                .sorted { a, b in displayNameOrContact(a).localizedCaseInsensitiveCompare(displayNameOrContact(b)) == .orderedAscending }
                            if removable.isEmpty {
                                ContentUnavailableView(tr("no_removable_members"), systemImage: "person.crop.circle.badge.xmark")
                                    .padding(.top, 12)
                            } else {
                                List(removable, id: \.self) { fp in
                                    Toggle(isOn: Binding(
                                        get: { removeMembersSelection.contains(fp) },
                                        set: { on in
                                            if on { removeMembersSelection.insert(fp) } else { removeMembersSelection.remove(fp) }
                                        }
                                    )) {
                                        groupMemberPickerRow(fingerprint: fp, displayName: displayNameOrContact(fp))
                                    }
                                }
                                .scrollContentBackground(.hidden)
                            }
                            Divider()
                            HStack(spacing: 12) {
                                Button(tr("cancel")) {
                                    showRemoveMembersSheet = false
                                }
                                .buttonStyle(.bordered)
                                .tint(MessengerTheme.accent)
                                .frame(maxWidth: .infinity)
                                Button(tr("remove")) {
                                    let toRemove = Array(removeMembersSelection)
                                    guard !toRemove.isEmpty else { return }
                                    Task {
                                        for fp in toRemove {
                                            await app.removeGroupMember(channelId: tid, memberFingerprint: fp)
                                        }
                                        showRemoveMembersSheet = false
                                        showGroupInfo = false
                                        removeMembersSelection = []
                                    }
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(.red)
                                .disabled(app.busy || removeMembersSelection.isEmpty)
                                .frame(maxWidth: .infinity)
                            }
                            .padding(12)
                            .background(MessengerTheme.backgroundTop.opacity(0.95))
                        }
                        .navigationTitle(tr("remove_members_title"))
                        .navigationBarTitleDisplayMode(.inline)
                    }
                }
                .alert(
                    tr("transfer_ownership_title"),
                    isPresented: Binding(
                        get: { transferOwnershipConfirmation != nil },
                        set: { if !$0 { transferOwnershipConfirmation = nil } }
                    ),
                    presenting: transferOwnershipConfirmation
                ) { pending in
                    Button(tr("yes")) {
                        Task {
                            await app.transferOwnership(channelId: pending.channelId, newOwnerFingerprint: pending.fingerprint)
                            transferOwnershipConfirmation = nil
                            showGroupInfo = false
                        }
                    }
                    Button(tr("cancel"), role: .cancel) {
                        transferOwnershipConfirmation = nil
                    }
                } message: { pending in
                    Text("transfer_ownership_confirm_message".localizedFormat(for: locale, pending.displayName))
                }
            } else {
                Text(tr("no_group_selected"))
                Button(tr("close")) { showGroupInfo = false }
            }
        }
    }
}

#Preview {
    NavigationStack {
        ChatsHomeView()
            .environmentObject(AppViewModel())
    }
}
