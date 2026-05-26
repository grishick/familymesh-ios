import Combine
import Foundation
import UIKit
import UserNotifications

/// Generic push surface while feral-locked (relay `fm.kind` on APNs; no sender metadata).
enum FeralPendingPushSurface: String, Equatable {
    case message
    case call
}

@MainActor
final class AppViewModel: ObservableObject {
    enum Phase: Equatable {
        /// Until first identity load completes; avoids showing Login before we know if keys exist.
        case bootstrapping
        case login
        case onboarding
        /// Relay `minThreatMode` is `feral` and we have not set up Unlock + Red codes yet.
        /// Shown after a successful redeem/resume but before onboarding/chats.
        case feralRelaySignup
        /// Feral cold start or return from background while locked — show PIN entry.
        case feralPin
        case chats
    }

    @Published var phase: Phase = .bootstrapping
    @Published var relayURL: String = ""
    /// Extra relay base URLs (one per line), tried after `relayURL` when the first host is down.
    @Published var relayFallbackLines: String = ""
    /// Connectivity probe timeout (seconds) for health/version and relay ordering.
    @Published var relayProbeTimeoutSeconds: Double = 10
    /// Consecutive failures before deeming a relay unavailable (per operation).
    @Published var relayRetryCount: Int = 3
    @Published var inviteCode: String = ""
    @Published var busy = false
    @Published var banner: String?
    @Published var statusLine: String?
    @Published var promptForInviteQr: Bool = false

    // Messenger
    @Published var channels: [ChannelRow] = []
    /// Sidebar-only: per-thread last message metadata (loaded from SQLite).
    @Published var chatThreads: [ChatThreadSummary] = []
    /// In-memory page for the currently open thread only.
    @Published var threadMessages: [UiMessage] = []
    /// Whether older rows may exist in SQLite beyond the loaded window (updated after each page load).
    @Published var threadHasMoreHistory: Bool = false
    /// True while prepending an older page from local SQLite (scroll-triggered).
    @Published var threadLoadingOlder: Bool = false
    @Published var peerNames: [String: String] = [:]
    @Published var peerAvatars: [String: String] = [:]
    /// Group channel id → avatar data URL set by the group owner via `av` gctl.
    @Published var groupAvatars: [String: String] = [:]
    /// Fingerprints returned by the relay `/peers` roster (excluding self). Used for “new chat” so users without a display name still appear.
    @Published var relayPeerFingerprints: [String] = []
    @Published var profileDisplayName: String = ""
    @Published var profileAvatar: String?
    @Published var relayLogoData: Data?
    @Published var selectedThreadId: String?
    @Published var selectedThreadBackgroundDataUrl: String?
    @Published var syncError: String?
    /// Relay rejected `POST /device/apns-token`, or APNs token never obtained (see Settings footer).
    @Published var apnsRelayRegistrationError: String?
    @Published var showChatList = true
    /// Surfaced on `feralRelaySignup` and `feralPin` views.
    @Published var feralPinError: String?
    /// Set when the relay's `minThreatMode == feral` and the local mode is below feral after
    /// redeem/resume — drives the `feralRelaySignup` phase before onboarding/home. Cleared after
    /// the user completes the unlock + red code setup.
    private var needsFeralRelaySignupSetup: Bool = false
    /// Populated after identity load / messenger entry (for sidebar + bubbles).
    @Published var myFingerprintHex: String = ""
    /// Drives onboarding UI: local username/password vs passphrase-only profile.
    @Published var onboardingRequiresDevicePin: Bool = true
    /// True when the relay session exists but welcome profile is not finished — show login first, then profile onboarding.
    @Published var pendingRelayProfileSetup: Bool = false
    /// Thread id -> newest "read up to" timestamp (ms) from the other side (DM only).
    @Published var readReceiptAtByThread: [String: Int64] = [:]
    /// DM only: last peer message id we already relayed a read receipt for (avoids duplicate APN wakes).
    private var outboundReadAckPeerMessageIdByThread: [String: String] = [:]
    /// Thread id -> last time the user opened/read the thread (ms).
    @Published var lastSeenAtByThread: [String: Int64] = [:]
    /// Latest incoming LiveKit invite (sync); dismissed on accept/decline.
    @Published var incomingCallInviteBanner: CallInviteNotice?
    /// OS notification (`fm.kind`) while the feral PIN gate is visible — generic banner only.
    @Published var feralPendingPushSurface: FeralPendingPushSurface?
    /// Set after the first Accept tap so the UI cannot start overlapping LiveKit accept flows.
    @Published var acceptingIncomingCallId: String?
    /// Current LiveKit call session, if a call is connected or connecting.
    @Published var activeLiveKitCall: ActiveLiveKitSession?
    /// Outgoing invite that is waiting for the remote side to accept.
    @Published var outgoingLiveKitCall: PendingLiveKitSession? {
        didSet {
            if outgoingLiveKitCall == nil {
                OutgoingCallRingback.shared.stop(deactivateAudioSession: activeLiveKitCall == nil)
            } else {
                OutgoingCallRingback.shared.start()
            }
        }
    }
    /// The LiveKit controller is owned by the app model so minimizing the full-screen UI does not hang up.
    @Published var activeLiveKitCallController: LiveKitCallController?
    /// Separates call UI presentation from the actual call lifetime.
    @Published var isLiveKitCallScreenPresented = false
    /// Newest-first call history for the active identity (capped in [CallLogStore]).
    @Published var callLog: [CallLogEntry] = []
    /// Plan §338–341: one-time home banner when relay `minThreatMode` rises above local mode.
    @Published var showRelayMinUpgradeBanner = false
    /// When opening Settings from the banner, expand Privacy & Threat Mode on first appear.
    @Published var openSettingsWithThreatExpanded = false
    /// Set to switch the main tab programmatically (0=Chats, 1=Calls, 2=Settings). Consumed by MainTabView.
    @Published var requestedTab: Int? = nil
    /// True while a Threat Mode transition is in progress (survives Settings sheet dismissal).
    @Published var threatTransitionBusy = false
    /// The target mode for the currently active transition.
    @Published var threatTransitionTarget: ThreatMode?
    /// User-facing status message for the active transition.
    @Published var threatTransitionStatus: String?
    /// Error message from the last failed transition (cleared on next attempt).
    @Published var threatTransitionError: String?
    /// Counts active `/sync` + `/history` runs so Threat Mode migration can wait for SQLite writes
    /// to quiesce before closing/re-keying the chat database.
    private var syncInFlightCount = 0

    private let store = IdentityStore.shared
    private let localAccount = LocalAccountStore.shared
    private let relay = RelayClient()
    /// In-memory only; cold start requires unlock again (parity with Android).
    private var sessionUnlocked = false
    private let rootDir = AppPaths.supportDirectory
    private let engine: SessionEngine
    private let groupNamesStore: GroupNamesStore
    private let groupAvatarsStore: GroupAvatarsStore
    private let leftGroupsStore: LeftGroupsStore
    private let peerDisplayStore: PeerDisplayStore
    private let chatStore: ChatSqliteStore
    private let callLogStore: CallLogStore
    private let readReceiptStore: ReadReceiptStore
    private let outboundReadReceiptAckStore: OutboundReadReceiptAckStore
    private let lastSeenThreadsStore: LastSeenThreadsStore
    private let dmChatBackgroundsStore: DmChatBackgroundsStore
    private let relayHistoryCursorStore: RelayHistoryCursorStore
    private let attachmentStore: AttachmentFileSystemStore
    /// Runs synchronous disk/SQLite reads off the main actor to avoid scene-update watchdog kills.
    private let diskLoader: DiskLoader
    private lazy var syncProcessor: MessageSyncProcessor = {
        MessageSyncProcessor(
            groupNamesStore: groupNamesStore,
            leftGroupsStore: leftGroupsStore,
            onLeftGroup: { [weak self] identityFp, threadId in
                guard let self else { return }
                await self.diskLoader.deleteThread(identityFingerprint: identityFp, threadId: threadId)
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    if self.selectedThreadId == threadId {
                        self.selectedThreadId = nil
                        self.threadMessages = []
                        self.threadHasMoreHistory = false
                        self.threadLoadingOlder = false
                    }
                }
            },
            onReadReceipt: { [weak self] threadId, atMs in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    guard threadId.hasPrefix("dm:") else { return }
                    let prev = self.readReceiptAtByThread[threadId] ?? 0
                    if atMs > prev {
                        self.readReceiptAtByThread[threadId] = atMs
                        self.readReceiptStore.save(self.readReceiptAtByThread)
                    }
                }
            },
            refreshPeers: { [weak self] in
                guard let self else { return }
                guard let id = await self.store.loadIdentity(),
                      let token = await self.store.authToken(), !token.isEmpty
                else { return }
                await self.discoverPeers(token: token, id: id)
            },
            onCallInvite: { notice in
                Task { @MainActor [weak self] in
                    await self?.handleIncomingCallInvite(notice)
                }
            },
            onCallAccepted: { call in
                Task { @MainActor [weak self] in
                    await self?.handleIncomingCallAccepted(call)
                }
            },
            onRemotePeerCallEnded: { callId in
                Task { @MainActor [weak self] in
                    await self?.handleRemotePeerEndedCall(callId: callId)
                }
            },
            onLegacyCallInvite: { call, env, localChannelId in
                Task { @MainActor [weak self] in
                    self?.recordLegacyCallInviteFromHistory(call: call, env: env, localChannelId: localChannelId)
                }
            },
            groupAvatarsStoreCallback: { [weak self] channelId, dataUrl in
                guard let self else { return }
                await Task.detached { [weak self] in
                    guard let self else { return }
                    var map = self.groupAvatarsStore.load()
                    if let url = dataUrl {
                        map[channelId] = url
                    } else {
                        map.removeValue(forKey: channelId)
                    }
                    self.groupAvatarsStore.save(map)
                    await MainActor.run { [weak self] in
                        guard let self else { return }
                        if let url = dataUrl {
                            self.groupAvatars[channelId] = url
                        } else {
                            self.groupAvatars.removeValue(forKey: channelId)
                        }
                    }
                }.value
            }
        )
    }()
    private var threadOldestLoadedAt: Int64?
    /// Cancels when switching threads so a stale catch-up cannot overwrite the open conversation.
    private var threadCatchUpTask: Task<Void, Never>?
    /// Registered after `init` finishes so the observer closure does not capture `self` before all stored properties exist.
    /// `nonisolated(unsafe)`: removed in `deinit` (nonisolated); tokens are only written on the main actor.
    nonisolated(unsafe) private var apnsTokenObserver: NSObjectProtocol?
    nonisolated(unsafe) private var apnsRegisterFailedObserver: NSObjectProtocol?
    /// Periodically re-fetches `GET /relays` while signed in (parity with desktop relay directory timer).
    private var relayDirectoryRefreshTask: Task<Void, Never>?
    /// Foreground `/sync` loop while in messenger (desktop polls every ~5s).
    private var messageSyncPollTask: Task<Void, Never>?
    /// Twice-daily relay + LiveKit probe telemetry while signed in.
    private var reachabilityTelemetryTask: Task<Void, Never>?
    private var lastReachabilityTelemetryAt: TimeInterval = 0
    /// Throttle `GET /relays` during silent `/sync` polling (discover + manual sync still merge freely).
    private var lastMessengerRosterMergeAt: TimeInterval = 0
    private let messengerRosterMergeMinInterval: TimeInterval = 45
    private let reachabilityTelemetryMinInterval: TimeInterval = 5 * 60
    private let reachabilityProbeSuccessPeriod: TimeInterval = 12 * 60 * 60
    private let reachabilityProbeSuccessJitter: TimeInterval = 15 * 60
    private let reachabilityProbeFailurePeriod: TimeInterval = 5 * 60
    private let reachabilityProbeFailureJitter: TimeInterval = 3 * 60
    /// In-memory consecutive failure streaks by normalized base URL.
    private var relayFailureStreak: [String: Int] = [:]
    private var callInviteByCallId: [String: CallInviteNotice] = [:]
    private var outgoingCallPendingByCallId: [String: (channelId: String, media: String, peerFingerprint: String, mediaKey: String)] = [:]
    private var selectedLiveKitByCallId: [String: WireLiveKitCandidate] = [:]
    private var reportedCallKitForCallId = Set<String>()
    private var closedCallIds = [String]()
    private var closedCallIdSet = Set<String>()

    private var uiLocale: Locale {
        AppLocaleStorage.preferenceLocale(identifier: UserDefaults.standard.string(forKey: AppLocaleStorage.key) ?? "en")
    }

    nonisolated private func L(_ key: String) -> String {
        // Fallback to English if we can't get a locale in a nonisolated context.
        // In practice, this is used for transition status strings which are 
        // localized for the system's preferred language.
        key.localized(for: Locale(identifier: "en"))
    }

    nonisolated private func LF(_ key: String, _ args: CVarArg...) -> String {
        let format = key.localized(for: Locale(identifier: "en"))
        return withVaList(args) {
            NSString(format: format, locale: Locale(identifier: "en"), arguments: $0) as String
        }
    }

    nonisolated private func updateTransitionStatus(_ status: String) {
        Task { @MainActor [weak self] in
            self?.threatTransitionStatus = status
        }
    }

    init() {
        /*
         * Threat Mode boot path (docs/PLAN_THREAT_MODE_ENCRYPTED_STORAGE.md):
         *  - housecat → open chat.sqlite3 plaintext + sidecars plaintext.
         *  - indoorOutdoor → read the auto-unlock Master Key directly from the Keychain (sync;
         *    actor not yet alive in init), pass `x'<hex>'` to ChatSqliteStore so SQLCipher binds
         *    the key before any other statement runs, derive per-purpose subkeys for each
         *    sidecar EncryptedFileStore, and seed MasterKeyStore's RAM state in a follow-up
         *    Task so subKeyForPurpose works for IdentityStore/LocalAccountStore.
         *  - feral → boot still plaintext until PIN unlock; the lock-screen ios-ui slice will
         *    re-create AppViewModel after unlock.
         */
        // Recover from any unfinished Threat Mode transition (plan §235) before any store
        // touches `chat.sqlite3` or sidecars. We just clean up `*.transition.tmp` files;
        // committed atomic renames have already produced a consistent on-disk DB / sidecar.
        ThreatModeTransitionMarker(rootDir: AppPaths.supportDirectory).recoverIfNeeded()

        let mode = ThreatModeSettings.shared.mode
        var bootPassphrase: String?
        var bootMasterKey: Data?
        if mode == .indoorOutdoor, let mk = MasterKeyStore.bootReadAutoUnlockKey() {
            bootPassphrase = MasterKeyStore.sqlcipherPassphraseFromKey(mk)
            bootMasterKey = mk
            Task { await MasterKeyStore.shared.adoptMasterKey(mk) }
        }
        let efs: (String) -> EncryptedFileStore? = { purpose in
            guard let mk = bootMasterKey else { return nil }
            let sub = MasterKeyStore.subKeyFromMasterKey(mk, purpose: purpose)
            return EncryptedFileStore(key: sub, aadPurpose: purpose)
        }
        groupNamesStore = GroupNamesStore(rootDir: rootDir, enc: efs("group-names"))
        groupAvatarsStore = GroupAvatarsStore(rootDir: rootDir, enc: efs("group-avatars"))
        leftGroupsStore = LeftGroupsStore(rootDir: rootDir, enc: efs("left-groups"))
        peerDisplayStore = PeerDisplayStore(rootDir: rootDir, enc: efs("peer-display"))
        chatStore = ChatSqliteStore(rootDir: rootDir, sqlcipherPassphrase: bootPassphrase)
        callLogStore = CallLogStore(rootDir: rootDir, enc: efs("call-log"))
        readReceiptStore = ReadReceiptStore(rootDir: rootDir, enc: efs("read-receipts"))
        outboundReadReceiptAckStore = OutboundReadReceiptAckStore(
            rootDir: rootDir,
            enc: efs("read-receipt-outbound-ack")
        )
        lastSeenThreadsStore = LastSeenThreadsStore(rootDir: rootDir, enc: efs("last-seen-threads"))
        dmChatBackgroundsStore = DmChatBackgroundsStore(rootDir: rootDir, enc: efs("dm-chat-backgrounds"))
        engine = SessionEngine(rootDir: AppPaths.supportDirectory, enc: efs("local-state"))
        relayHistoryCursorStore = RelayHistoryCursorStore(
            rootDir: AppPaths.supportDirectory,
            enc: efs("relay-history-cursor")
        )
        attachmentStore = AttachmentFileSystemStore(rootDir: rootDir)
        attachmentStore.setEnc(efs("attachments"))
        // Important: DiskLoader must not do heavy SQLite work synchronously during init,
        // or the app can hang on launch and trigger watchdogs.
        // Use the same `ChatSqliteStore` / `PeerDisplayStore` as the rest of the view model so
        // Threat Mode `reopen` / `setEnc` applies to background loads too (otherwise DiskLoader
        // would open a second plaintext handle to an encrypted `chat.sqlite3` and show empty chats).
        diskLoader = DiskLoader(
            chatStore: chatStore,
            peerDisplayStore: peerDisplayStore,
            attachmentStore: attachmentStore
        )
        readReceiptAtByThread = readReceiptStore.load()
        outboundReadAckPeerMessageIdByThread = outboundReadReceiptAckStore.load()
        lastSeenAtByThread = lastSeenThreadsStore.load()
        Task { @MainActor in
            self.installApnsTokenObserverIfNeeded()
        }
        Task { await bootstrap() }
        // Before WindowGroup.onAppear — ties push wake + deferred completions to this instance.
        AppDelegate.bindViewModel(self)
        FamilyMeshCallKitAdapter.shared.onAnsweredCallId = { [weak self] callId in
            await self?.acceptIncomingCall(callId: callId)
        }
        FamilyMeshCallKitAdapter.shared.onDeclinedCallId = { [weak self] callId in
            await self?.declineIncomingCall(callId: callId)
        }
    }

    deinit {
        threadCatchUpTask?.cancel()
        messageSyncPollTask?.cancel()
        relayDirectoryRefreshTask?.cancel()
        reachabilityTelemetryTask?.cancel()
        if let apnsTokenObserver {
            NotificationCenter.default.removeObserver(apnsTokenObserver)
        }
        if let apnsRegisterFailedObserver {
            NotificationCenter.default.removeObserver(apnsRegisterFailedObserver)
        }
    }

    private func installApnsTokenObserverIfNeeded() {
        guard apnsTokenObserver == nil, apnsRegisterFailedObserver == nil else { return }
        apnsTokenObserver = NotificationCenter.default.addObserver(
            forName: .familyMeshApnsTokenHex,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let hex = note.object as? String else { return }
            Task { [weak self] in
                guard let self else { return }
                await self.registerApnsTokenWithRelayIfPossible(hex)
            }
        }
        apnsRegisterFailedObserver = NotificationCenter.default.addObserver(
            forName: .familyMeshApnsRegistrationFailed,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let raw = note.object as? String
            Task { @MainActor [weak self] in
                guard let self else { return }
                let msg = raw ?? self.L("vm_apns_register_failed_default")
                self.apnsRelayRegistrationError =
                    self.LF("vm_apns_no_push_token_fmt", msg)
            }
        }
    }

    /// Called from `AppDelegate` when a remote notification arrives; refresh peers then `/sync`. Banners are shown by the relay’s alert APNs (generic “New message”), not a follow-up local notification.
    func syncMessagesForPushWake() async {
        // Feral: no Master Key in RAM while locked — skip silent fetch (plan: sync on next user unlock).
        if ThreatModeSettings.shared.mode == .feral {
            let unlocked = await MasterKeyStore.shared.isUnlocked
            if !unlocked { return }
        }
        await refreshRelayMessengerState()
    }

    /// User tapped an APNs banner (or cold-launched from one); while feral-locked, record a generic surface hint.
    func noteOsNotificationTap(fmKind: String?) {
        guard phase == .feralPin else { return }
        switch fmKind?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "call":
            feralPendingPushSurface = .call
        case "message":
            feralPendingPushSurface = .message
        default:
            break
        }
    }

    /// Reloads `/peers` from the relay and runs `/sync` (use on foreground and after push).
    func refreshRelayMessengerState() async {
        syncError = nil
        guard let id = await store.loadIdentity(),
              let token = await store.authToken(), !token.isEmpty
        else { return }
        // If the UI currently shows an empty thread (e.g. re-opening the same chat without a selectedThreadId change),
        // load the latest local page immediately before network refresh.
        if let tid = selectedThreadId, threadMessages.isEmpty {
            let page = await diskLoader.loadThreadPage(
                identityFingerprint: id.fingerprintHex,
                threadId: tid,
                beforeAtMs: nil,
                limit: 50
            )
            applyLoadedThreadPage(threadId: tid, page: page, limit: 50)
        }
        await discoverPeers(token: token, id: id)
        await refreshRelayLogo(token: token)
        await syncMessages()
    }

    /// Resets the relay `GET /history` cursor and runs sync so archived ciphertext replays from the start (parity with Android `restoreHistoryFromRelay`).
    func restoreHistoryFromRelay() async {
        guard let id = await store.loadIdentity() else { return }
        relayHistoryCursorStore.save(identityFingerprint: id.fingerprintHex, afterRowId: 0)
        await syncMessages(silentPoll: false)
    }

    /// Runs after sign-in and whenever entering messenger so returning users still call `registerForRemoteNotifications` after an app restart.
    private func ensurePushRegistrationPipeline() {
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            let status = settings.authorizationStatus
            DispatchQueue.main.async {
                switch status {
                case .notDetermined:
                    UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .badge, .sound]) { _, _ in
                        Task { @MainActor in
                            UIApplication.shared.registerForRemoteNotifications()
                        }
                    }
                default:
                    Task { @MainActor in
                        UIApplication.shared.registerForRemoteNotifications()
                    }
                }
            }
        }
    }

    private func scheduleApnsRegistrationAfterAuth() {
        ensurePushRegistrationPipeline()
    }

    private func registerApnsTokenWithRelayIfPossible(_ hex: String) async {
        guard let bearer = await store.authToken(), !bearer.isEmpty else { return }
        let urls = await orderedRelayBaseURLsFromStore()
        do {
            _ = try await withRelayFallback(ordered: urls) { base in
                try await self.relay.registerApnsDeviceToken(baseURL: base, token: bearer, deviceTokenHex: hex)
            }
            await store.setLastApnsTokenHex(hex)
            apnsRelayRegistrationError = nil
        } catch {
            apnsRelayRegistrationError =
                LF("vm_apns_relay_register_fmt", error.localizedDescription)
        }
    }

    private func unregisterApnsFromRelayIfNeeded() async {
        guard let hex = await store.lastApnsTokenHex(),
              let bearer = await store.authToken(), !bearer.isEmpty
        else { return }
        let urls = await orderedRelayBaseURLsFromStore()
        _ = try? await withRelayFallback(ordered: urls) { base in
            try await self.relay.unregisterApnsDeviceToken(baseURL: base, token: bearer, deviceTokenHex: hex)
        }
        await store.setLastApnsTokenHex(nil)
    }

    private func orderedRelayBaseURLsForAuthUI() -> [String] {
        RelayDirectory.buildOrdered(primary: relayURL, fallbacks: RelayDirectory.fallbackURLsFromMultiline(relayFallbackLines))
    }

    private func orderedRelayBaseURLsFromStore() async -> [String] {
        let p = await store.loadRelayURL()
        let f = await store.loadRelayFallbackURLs()
        return RelayDirectory.buildOrdered(primary: p, fallbacks: f)
    }

    private func refreshWirePayloadLimitsFromRelay() async {
        let urls = await orderedRelayBaseURLsFromStore()
        guard !urls.isEmpty else { return }
        guard let tok = await store.authToken(), !tok.isEmpty else { return }
        for base in urls {
            do {
                let cap = try await relay.capabilities(baseURL: base, bearerToken: tok)
                WirePayloadLimits.applyFromRelay(
                    maxAttachmentDecodedBytes: cap.maxAttachmentDecodedBytes,
                    plaintextHint: cap.maxPlaintextPayloadBytes,
                    remoteAttachmentsSupported: cap.remoteAttachmentsSupported,
                    maxRelayAttachmentBodyBytesHint: cap.maxRelayAttachmentBodyBytes,
                    livekitUrlHint: cap.livekitUrl,
                )
                return
            } catch {
                continue
            }
        }
    }

    /// Host that just answered (e.g. US) first, then saved directory — matches desktop `mergeRelayDirectoryFromServer(baseUrl, …)`.
    private func orderedRelayBaseURLsForMerge(tryHostsFirst: [String]) async -> [String] {
        let fromStore = await orderedRelayBaseURLsFromStore()
        var seen = Set<String>()
        var out: [String] = []
        for raw in tryHostsFirst {
            let u = RelayDirectory.normalize(raw)
            guard !u.isEmpty else { continue }
            let k = u.lowercased()
            guard !seen.contains(k) else { continue }
            seen.insert(k)
            out.append(u)
        }
        for u in fromStore {
            let k = u.lowercased()
            guard !seen.contains(k) else { continue }
            seen.insert(k)
            out.append(u)
        }
        return out
    }

    private func applyRelayDirectoryFromRosterEntries(_ roster: [RelayRosterEntry]) async {
        guard !roster.isEmpty else { return }
        let primary = await store.loadRelayURL()
        let fb = await store.loadRelayFallbackURLs()
        let merged = RelayDirectory.mergeRoster(primary: primary, fallbacks: fb, roster: roster)
        let oldKey = ([RelayDirectory.normalize(primary)] + fb.map { RelayDirectory.normalize($0) }).map { $0.lowercased() }
        let newKey = ([RelayDirectory.normalize(merged.primary)] + merged.fallbacks.map { RelayDirectory.normalize($0) }).map { $0.lowercased() }
        await store.saveRelayDirectory(primary: merged.primary, fallbacks: merged.fallbacks)
        if oldKey != newKey {
            startReachabilityTelemetrySchedule()
        }
    }

    private func refreshRelayURLFromStore() async {
        relayURL = await store.loadRelayURL()
        relayFallbackLines = (await store.loadRelayFallbackURLs()).joined(separator: "\n")
        relayProbeTimeoutSeconds = await store.loadRelayProbeTimeoutSeconds()
        relayRetryCount = await store.loadRelayRetryCount()
    }

    private func persistRelayDirectoryFromUI() async {
        await store.saveRelayDirectory(primary: relayURL, fallbacks: RelayDirectory.fallbackURLsFromMultiline(relayFallbackLines))
        await store.saveRelayProbeTimeoutSeconds(relayProbeTimeoutSeconds)
        await store.saveRelayRetryCount(relayRetryCount)
        await refreshRelayURLFromStore()
    }

    private func promoteRelayIfNeeded(usedBaseURL: String) async {
        let cur = await store.loadRelayURL()
        guard RelayDirectory.normalize(cur).lowercased() != RelayDirectory.normalize(usedBaseURL).lowercased() else { return }
        let fallbacks = await store.loadRelayFallbackURLs()
        let newFb = RelayDirectory.fallbacksAfterPromoting(
            oldPrimary: cur,
            newPrimary: usedBaseURL,
            previousFallbacks: fallbacks
        )
        await store.saveRelayDirectory(primary: usedBaseURL, fallbacks: newFb)
        await refreshRelayURLFromStore()
    }

    /// Parallel `GET /health` probes; faster relays are tried first for fallbacks.
    /// Primary stays first unless retry logic deems it unavailable.
    private func orderRelayUrlsByLatency(_ urls: [String]) async -> [String] {
        guard urls.count > 2 else { return urls }
        let head = urls.first!
        let tailUrls = Array(urls.dropFirst())
        var pairs: [(String, Double?)] = []
        pairs.reserveCapacity(tailUrls.count)
        let timeout = min(60, max(1, relayProbeTimeoutSeconds))
        await withTaskGroup(of: (String, Double?).self) { group in
            for u in tailUrls {
                group.addTask {
                    let nu = RelayDirectory.normalize(u)
                    guard let url = URL(string: "\(nu)/health") else { return (u, nil) }
                    var req = URLRequest(url: url)
                    req.httpMethod = "GET"
                    req.timeoutInterval = timeout
                    let t0 = CFAbsoluteTimeGetCurrent()
                    do {
                        let (_, resp) = try await URLSession.shared.data(for: req)
                        guard let http = resp as? HTTPURLResponse, (200 ..< 300).contains(http.statusCode) else {
                            return (u, nil)
                        }
                        return (u, CFAbsoluteTimeGetCurrent() - t0)
                    } catch {
                        return (u, nil)
                    }
                }
            }
            for await p in group {
                pairs.append(p)
            }
        }
        let sorted = pairs.filter { $0.1 != nil }.sorted { $0.1! < $1.1! }.map(\.0)
        let tail = pairs.filter { $0.1 == nil }.map(\.0)
        return [head] + sorted + tail
    }

    /// Tries each relay in order; promotes the host that succeeds. With multiple URLs, a 401 from a host that does not know this token is treated as “try next”; if every host returns 401, surfaces `sessionRevoked`.
    private func withRelayFallback<T>(
        ordered: [String],
        op: @escaping (String) async throws -> T
    ) async throws -> (T, String) {
        guard !ordered.isEmpty else { throw RelayClientError.invalidURL }
        let orderedHosts = ordered.count <= 1 ? ordered : await orderRelayUrlsByLatency(ordered)
        let multi = orderedHosts.count > 1
        var last: Error?
        var lastSessionRevoked = false
        let maxAttempts = min(10, max(1, relayRetryCount))
        let primaryKey = RelayDirectory.normalize(orderedHosts.first!).lowercased()
        var primaryFailedOut = false
        for base in orderedHosts {
            let baseKey = RelayDirectory.normalize(base).lowercased()
            do {
                var attempt = 0
                while true {
                    do {
                        let v = try await op(base)
                        relayFailureStreak[baseKey] = 0
                        // Only switch primaries when the current primary has been deemed unavailable.
                        if baseKey != primaryKey, primaryFailedOut {
                            await promoteRelayIfNeeded(usedBaseURL: base)
                        }
                        return (v, base)
                    } catch let e as RelayClientError {
                        if case .sessionRevoked = e { throw e }
                        if !e.shouldTryNextRelay { throw e }
                        attempt += 1
                        let next = (relayFailureStreak[baseKey] ?? 0) + 1
                        relayFailureStreak[baseKey] = next
                        if baseKey == primaryKey, next >= maxAttempts { primaryFailedOut = true }
                        if attempt < maxAttempts { continue }
                        last = e
                        break
                    } catch let u as URLError {
                        attempt += 1
                        let next = (relayFailureStreak[baseKey] ?? 0) + 1
                        relayFailureStreak[baseKey] = next
                        if baseKey == primaryKey, next >= maxAttempts { primaryFailedOut = true }
                        if attempt < maxAttempts { continue }
                        last = u
                        break
                    } catch {
                        attempt += 1
                        let next = (relayFailureStreak[baseKey] ?? 0) + 1
                        relayFailureStreak[baseKey] = next
                        if baseKey == primaryKey, next >= maxAttempts { primaryFailedOut = true }
                        if attempt < maxAttempts { continue }
                        last = error
                        break
                    }
                }
                continue
            } catch let e as RelayClientError {
                if case .sessionRevoked = e {
                    if !multi { throw e }
                    last = e
                    lastSessionRevoked = true
                    continue
                }
                if e.shouldTryNextRelay {
                    last = e
                    continue
                }
                throw e
            } catch let u as URLError {
                last = u
                continue
            } catch {
                last = error
                continue
            }
        }
        if lastSessionRevoked, last != nil {
            throw RelayClientError.sessionRevoked
        }
        throw last ?? RelayClientError.badResponse
    }

    private func stopRelayDirectoryRefreshSchedule() {
        relayDirectoryRefreshTask?.cancel()
        relayDirectoryRefreshTask = nil
    }

    private func startRelayDirectoryRefreshSchedule() {
        stopRelayDirectoryRefreshSchedule()
        relayDirectoryRefreshTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(600))
                guard let self, !Task.isCancelled else { return }
                guard let t = await self.store.authToken(), !t.isEmpty else { return }
                await self.mergeRelaysFromServerIfPossible(token: t)
                await self.refreshRelayURLFromStore()
            }
        }
    }

    private func stopMessageSyncPoll() {
        messageSyncPollTask?.cancel()
        messageSyncPollTask = nil
    }

    private func startMessageSyncPoll() {
        stopMessageSyncPoll()
        messageSyncPollTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var discoverTick = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                guard !Task.isCancelled else { return }
                guard self.phase == .chats, self.sessionUnlocked else { continue }
                guard let id = await self.store.loadIdentity(),
                      let token = await self.store.authToken(), !token.isEmpty
                else { continue }
                await self.syncMessages(silentPoll: true)
                discoverTick += 1
                if discoverTick % 3 == 0 {
                    await self.discoverPeers(token: token, id: id)
                }
            }
        }
    }

    private func stopReachabilityTelemetrySchedule() {
        reachabilityTelemetryTask?.cancel()
        reachabilityTelemetryTask = nil
    }

    private func startReachabilityTelemetrySchedule() {
        stopReachabilityTelemetrySchedule()
        reachabilityTelemetryTask = Task { @MainActor [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                var nextDelay = self.nextReachabilityProbeDelay(success: false)
                let observedRelayKey = await self.reachabilityRelayDirectoryKey()
                if self.phase == .chats, self.sessionUnlocked,
                   let token = await self.store.authToken(), !token.isEmpty
                {
                    let result = await self.liveKitCandidatesFromKnownRelays(token: token)
                    nextDelay = self.nextReachabilityProbeDelay(success: result.probeSucceeded)
                }
                await self.sleepUntilNextReachabilityProbe(delay: nextDelay, observedRelayKey: observedRelayKey)
            }
        }
    }

    private func reachabilityRelayDirectoryKey() async -> String {
        let primary = await store.loadRelayURL().trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let fallbacks = await store.loadRelayFallbackURLs()
        return ([primary] + fallbacks.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }).joined(separator: "\n")
    }

    private func sleepUntilNextReachabilityProbe(delay: TimeInterval, observedRelayKey: String) async {
        let start = Date()
        while !Task.isCancelled {
            let elapsed = Date().timeIntervalSince(start)
            let remaining = max(0, delay - elapsed)
            if remaining <= 0 { return }
            try? await Task.sleep(nanoseconds: UInt64(min(30, remaining) * 1_000_000_000))
            if await reachabilityRelayDirectoryKey() != observedRelayKey {
                return
            }
        }
    }

    private func nextReachabilityProbeDelay(success: Bool) -> TimeInterval {
        if success {
            return reachabilityProbeSuccessPeriod + Double.random(in: -reachabilityProbeSuccessJitter...reachabilityProbeSuccessJitter)
        }
        return reachabilityProbeFailurePeriod + Double.random(in: 0...reachabilityProbeFailureJitter)
    }

    private func mergeRelaysFromServerIfPossible(token: String, tryHostsFirst: [String] = []) async {
        var urls = await orderedRelayBaseURLsForMerge(tryHostsFirst: tryHostsFirst)
        if urls.count > 1 {
            urls = await orderRelayUrlsByLatency(urls)
        }
        for base in urls {
            do {
                let dir = try await relay.fetchRelaysDirectory(baseURL: base, token: token)
                guard !dir.relays.isEmpty else { continue }
                await applyRelayDirectoryFromRosterEntries(dir.relays)
                await refreshRelayURLFromStore()
                return
            } catch let e as RelayClientError {
                if case .httpStatus(let code, _) = e, code == 401 { continue }
                if e.shouldTryNextRelay { continue }
                return
            } catch {
                continue
            }
        }
    }

    /// Recomputes banner visibility from `ThreatModeSettings` (e.g. after foreground or relay min update).
    func refreshRelayMinUpgradeBanner() {
        showRelayMinUpgradeBanner = ThreatModeSettings.shared.shouldShowRelayMinUpgradeBanner()
    }

    func dismissRelayMinUpgradeBanner() {
        ThreatModeSettings.shared.relayMinBannerDismissedForWire = ThreatModeSettings.shared.lastKnownRelayMin.rawValue
        showRelayMinUpgradeBanner = false
    }

    /**
     * Apply the relay's effective `minThreatMode` from a redeem/resume response.
     *
     * - Always caches the value in `ThreatModeSettings.lastKnownRelayMin` so the Settings picker
     *   can clamp the lower bound.
     * - If the local mode is below the relay min, runs the auto-bump transition silently for
     *   `indoorOutdoor`: ensures a Keychain auto-unlock Master Key exists, then runs the same
     *   lossless SQLCipher + sidecar migration as Settings `housecat → indoorOutdoor` so
     *   existing local chat history is preserved (relay minimum can rise after the user already
     *   has plaintext data on disk).
     * - Feral relay-min is cached but not auto-applied yet — the PIN-setup UI is the next
     *   ios-ui sub-slice. Push-wake `/sync` is skipped while feral is locked (`syncMessagesForPushWake`).
     */
    private func applyMinThreatModeFromRelay(_ wire: String?) async {
        guard let wire, let relayMin = ThreatMode.fromWire(wire) else { return }
        ThreatModeSettings.shared.lastKnownRelayMin = relayMin
        refreshRelayMinUpgradeBanner()
        if relayMin == .housecat { return }
        let current = ThreatModeSettings.shared.mode
        if current.rank >= relayMin.rank { return }
        if relayMin == .feral {
            needsFeralRelaySignupSetup = true
            return
        }
        if relayMin != .indoorOutdoor { return }

        threatTransitionBusy = true
        threatTransitionTarget = .indoorOutdoor
        threatTransitionStatus = L("threat_mode_progress_encrypting")
        defer {
            threatTransitionBusy = false
            threatTransitionTarget = nil
            threatTransitionStatus = nil
        }

        do {
            if !(await MasterKeyStore.shared.hasAutoUnlock()) {
                _ = try await MasterKeyStore.shared.setupAutoUnlock()
            } else if !(await MasterKeyStore.shared.isUnlocked) {
                try await MasterKeyStore.shared.unlockAutomatic()
            }

            stopMessageSyncPoll()
            defer { startMessageSyncPoll() }

            let id = await store.loadIdentity()
            let tok = await store.authToken()
            let creds = await localAccount.loadCredentials()
            try await migrateHousecatPlaintextToEncryptedWithAutoUnlockMasterAlreadyProvisioned(
                snapshotIdentity: id,
                snapshotToken: tok,
                snapshotLocalCreds: creds
            )
            await refreshMessengerDiskStateAfterThreatModeChangeIfInChats()
        } catch {
            #if DEBUG
            print("Threat Mode auto-bump failed: \(error)")
            #endif
        }
    }

    /// Result of an interactive Settings-driven Threat Mode transition.
    enum ThreatModeTransitionResult: Equatable, Sendable {
        case ok
        case error(String)
    }

    /**
     * Settings-driven Threat Mode change covering all six pair-wise transitions
     * (housecat ↔ indoorOutdoor ↔ feral). Mirrors Android's
     * `FamilyMeshViewModel.transitionThreatMode` and the "Threat Mode setting and transitions"
     * section of `docs/PLAN_THREAT_MODE_ENCRYPTED_STORAGE.md`.
     *
     * Lossless transitions (chat history preserved):
     *  - **indoorOutdoor → feral**: re-wrap the existing Master Key under
     *    PBKDF2(unlockCode); delete the Keychain entry. Plan §211–215.
     *  - **feral → indoorOutdoor**: write the in-RAM Master Key to the Keychain; delete the
     *    feral wrap blob. Plan §212–219.
     *
     * Lossless transitions across the housecat boundary (`sqlcipher_export` rebuild +
     * sidecar re-encrypt under the new Master Key):
     *  - housecat ↔ indoorOutdoor and housecat ↔ feral, plus indoorOutdoor → housecat,
     *    feral → housecat. Chat history (`chat.sqlite3`) and every JSON sidecar are
     *    preserved through the swap; secrets (identity, auth token, local credentials) are
     *    re-saved through the now-active or now-plaintext repos.
     *
     * For `target == .feral` the Master Key is dropped from RAM after the transition so the
     * UI lands on `.feralPin` and the user re-enters the unlock code (plan §202, §215).
     *
     * `unlock` / `red` are required for `target == .feral`, validated as 4–10 digits, and
     * must differ from each other.
     */
    @discardableResult
    func transitionThreatMode(target: ThreatMode, unlock: String? = nil, red: String? = nil) async -> ThreatModeTransitionResult {
        let current = ThreatModeSettings.shared.mode
        if current == target { return .ok }

        threatTransitionBusy = true
        threatTransitionTarget = target
        threatTransitionError = nil
        // Pick initial wording based on which side of the housecat boundary we're crossing.
        let sameKey = (current == .indoorOutdoor && target == .feral) || (current == .feral && target == .indoorOutdoor)
        if sameKey {
            threatTransitionStatus = L("threat_mode_progress_rewrapping")
        } else if target == .housecat {
            threatTransitionStatus = L("threat_mode_progress_decrypting")
        } else {
            threatTransitionStatus = L("threat_mode_progress_encrypting")
        }

        defer {
            threatTransitionBusy = false
            threatTransitionTarget = nil
            threatTransitionStatus = nil
        }

        let relayMin = ThreatModeSettings.shared.lastKnownRelayMin
        if target.rank < relayMin.rank {
            return .error(L("threat_mode_err_below_relay_min"))
        }

        if target == .feral {
            let unlockOk = unlock?.range(of: "^[0-9]{4,10}$", options: .regularExpression) != nil
            let redOk = red?.range(of: "^[0-9]{4,10}$", options: .regularExpression) != nil
            guard unlockOk, redOk, unlock != red else {
                return .error(L("feral_err_invalid_length"))
            }
        }

        let unlocked = await MasterKeyStore.shared.isUnlocked
        if current == .feral && !unlocked {
            return .error(L("threat_mode_err_locked"))
        }

        // For feral → * we already require the master key in RAM (checked above); for the
        // remaining transitions starting from indoorOutdoor we also need it in RAM so we can
        // re-wrap or copy it. Auto-unlock if needed.
        if current == .indoorOutdoor && !unlocked {
            do {
                try await MasterKeyStore.shared.unlockAutomatic()
            } catch {
                return .error(L("threat_mode_err_locked"))
            }
        }

        stopMessageSyncPoll()
        defer { startMessageSyncPoll() }
        await waitForSyncToQuiesceBeforeThreatTransition()

        var threatTransitionBackgroundTask = UIBackgroundTaskIdentifier.invalid
        threatTransitionBackgroundTask = UIApplication.shared.beginBackgroundTask(withName: "ThreatModeTransition") {
            if threatTransitionBackgroundTask != .invalid {
                UIApplication.shared.endBackgroundTask(threatTransitionBackgroundTask)
                threatTransitionBackgroundTask = .invalid
            }
        }
        defer {
            if threatTransitionBackgroundTask != .invalid {
                UIApplication.shared.endBackgroundTask(threatTransitionBackgroundTask)
                threatTransitionBackgroundTask = .invalid
            }
        }

        do {
            // Keep the device awake for the full migration (sqlcipher_export can take minutes).
            let previousIdleTimerDisabled = UIApplication.shared.isIdleTimerDisabled
            defer { UIApplication.shared.isIdleTimerDisabled = previousIdleTimerDisabled }
            UIApplication.shared.isIdleTimerDisabled = true

            let lossless = (current == .indoorOutdoor && target == .feral)
                || (current == .feral && target == .indoorOutdoor)

            let marker = ThreatModeTransitionMarker(rootDir: AppPaths.supportDirectory)
            marker.write(from: current, to: target)
            if lossless {
                try await applyLosslessThreatModeTransition(from: current, to: target, unlock: unlock, red: red)
            } else {
                try await applyDestructiveThreatModeTransition(from: current, to: target, unlock: unlock, red: red)
            }
            marker.clear()
            refreshRelayMinUpgradeBanner()
            await refreshMessengerDiskStateAfterThreatModeChangeIfInChats()
            return .ok
        } catch {
            let msg = L("threat_mode_err_transition_failed")
            threatTransitionError = msg
            #if DEBUG
            print("transitionThreatMode failed: \(error)")
            #endif
            return .error(msg)
        }
    }

    private func applyLosslessThreatModeTransition(from current: ThreatMode, to target: ThreatMode, unlock: String?, red: String?) async throws {
        if current == .indoorOutdoor && target == .feral {
            // Re-wrap the existing Master Key under the new PIN; drop the Keychain copy.
            try await MasterKeyStore.shared.rewrapAutoUnlockAsFeral(unlockCode: unlock!, redCode: red!)
            ThreatModeSettings.shared.mode = .feral
            await rebindStoresForActiveMode()
            // Drop key + force PIN entry to verify the user remembers it.
            await MasterKeyStore.shared.lock()
            phase = .feralPin
            return
        }
        if current == .feral && target == .indoorOutdoor {
            // Persist the in-RAM key to the Keychain; delete the feral wrap blob.
            try await MasterKeyStore.shared.promoteFeralUnlockToAutoUnlock()
            ThreatModeSettings.shared.mode = .indoorOutdoor
            await rebindStoresForActiveMode()
            return
        }
        throw NSError(domain: "AppViewModel", code: -1)
    }

    private func waitForSyncToQuiesceBeforeThreatTransition() async {
        guard syncInFlightCount > 0 else { return }
        threatTransitionStatus = L("threat_mode_progress_waiting_for_sync")
        while syncInFlightCount > 0 {
            try? await Task.sleep(for: .milliseconds(200))
        }
    }

    /**
     * Crosses the housecat boundary (housecat ↔ indoorOutdoor or housecat ↔ feral).
     * Lossless: rebuilds `chat.sqlite3` with the new SQLCipher key (or strips it for
     * housecat), re-encrypts every JSON sidecar under the new per-purpose subkey, then
     * re-saves identity / token / local creds through the repos so they land in the right
     * backing store (`UserDefaults` for housecat, `.fmenc` sidecar otherwise).
     */
    private func applyDestructiveThreatModeTransition(from current: ThreatMode, to target: ThreatMode, unlock: String?, red: String?) async throws {
        // Snapshot identity / token / local creds while the prior key state is still active.
        let id = await store.loadIdentity()
        let tok = await store.authToken()
        let creds = await localAccount.loadCredentials()

        let oldMaster: Data? = (current == .housecat) ? nil : await MasterKeyStore.shared.masterKeyOrNil()
        let oldPass: String? = oldMaster.map { MasterKeyStore.sqlcipherPassphraseFromKey($0) }

        // Generate the new key in RAM only — do **not** call setupAutoUnlock / setupFeral
        // yet. We commit the wrap after the data phase succeeds so a data-phase throw can
        // roll back the .pre-transition.bak snapshots without having to undo a half-written
        // wrap (parity with Android `applyKeyChangingTransition` and plan §189
        // "abort to previous mode on any transition error").
        let newMaster: Data?
        switch target {
        case .housecat:
            newMaster = nil
        case .indoorOutdoor, .feral:
            newMaster = try await MasterKeyStore.shared.randomMasterKey()
        }
        let newPass: String? = newMaster.map { MasterKeyStore.sqlcipherPassphraseFromKey($0) }

        let rootDir = AppPaths.supportDirectory
        let backup = TransitionBackup(files: TransitionBackup.threatTransitionTrackedFiles(rootDir: rootDir))

        // Offload heavy data work to a background thread to avoid blocking the Main Actor
        // and triggering the iOS watchdog.
        try await Task.detached { [chatStore, weak self] in
            if current == .housecat {
                if let self {
                    self.updateTransitionStatus(self.L("threat_mode_progress_preparing_database"))
                }
                chatStore.finalizePlaintextStateBeforeSqlcipherExport(rootDir: rootDir)
            }
            chatStore.close()

            if let self {
                self.updateTransitionStatus(self.L("threat_mode_progress_backing_up"))
            }
            backup.backup()

            do {
                // 1. Re-key (or encrypt / decrypt) `chat.sqlite3` losslessly.
                if let self {
                    self.updateTransitionStatus(self.L("threat_mode_progress_encrypting_database"))
                }
                try chatStore.transitionDatabase(oldPass: oldPass, newPass: newPass)
                // 2. Re-encrypt every JSON sidecar.
                if let self {
                    self.updateTransitionStatus(self.L("threat_mode_progress_encrypting_sidecars"))
                }
                try SidecarTransition.migrate(rootDir: rootDir, oldKey: oldMaster, newKey: newMaster) { message in
                    self?.updateTransitionStatus(message)
                }
                // 3. Identity / local-account secrets live in `.fmenc` files.
                if let self {
                    self.updateTransitionStatus(self.L("threat_mode_progress_saving_secrets"))
                }
                let identitySecrets = rootDir.appendingPathComponent("identity-secrets.fmenc")
                let localAccountSecrets = rootDir.appendingPathComponent("local-account-secrets.fmenc")
                try? FileManager.default.removeItem(at: identitySecrets)
                try? FileManager.default.removeItem(at: localAccountSecrets)
            } catch {
                // Data phase failed. Restore every tracked file from .pre-transition.bak so the
                // user lands back on the previous mode (chat history + sidecars + .fmenc). The
                // master key wrap on disk is unchanged because we haven't called
                // setupAutoUnlockWithKey / setupFeralWithKey yet.
                backup.restore()
                throw error
            }
        }.value

        // === Master-key wrap commit window — kept as small as possible. ===
        threatTransitionStatus = L("threat_mode_progress_saving_key")
        await MasterKeyStore.shared.lock()
        await MasterKeyStore.shared.clearAutoUnlock()
        await MasterKeyStore.shared.clearFeralBlob()
        switch target {
        case .housecat:
            break
        case .indoorOutdoor:
            _ = try await MasterKeyStore.shared.setupAutoUnlockWithKey(newMaster!)
        case .feral:
            _ = try await MasterKeyStore.shared.setupFeralWithKey(newMaster!, unlockCode: unlock!, redCode: red!)
        }

        ThreatModeSettings.shared.mode = target
        threatTransitionStatus = L("threat_mode_progress_reloading")
        await rebindStoresForActiveMode()

        // Re-save preserved secrets through the now-active or now-plaintext repos.
        if let id { await store.saveIdentity(id) }
        if let tok, !tok.isEmpty { await store.saveAuthToken(tok) }
        if let creds {
            await localAccount.saveCredentials(
                username: creds.username,
                saltHex: creds.saltHex,
                hashHex: creds.hashHex
            )
        }

        if target == .feral {
            await MasterKeyStore.shared.lock()
            phase = .feralPin
        }
        // For non-feral target the chat handle was reopened by `rebindStoresForActiveMode`
        // and the in-memory caches stay valid (they reflect the same data we just re-keyed).

        backup.commit()
    }

    /// Rebuild the per-purpose `EncryptedFileStore` references on every sidecar store and
    /// reopen the SQLCipher chat handle with the active passphrase. Called after every
    /// Threat Mode transition so stores constructed at `init()` time pick up the new key.
    private func rebindStoresForActiveMode() async {
        let mode = ThreatModeSettings.shared.mode
        let mk: Data? = (mode == .housecat) ? nil : await MasterKeyStore.shared.masterKeyOrNil()
        func efs(_ purpose: String) -> EncryptedFileStore? {
            guard let mk else { return nil }
            let sub = MasterKeyStore.subKeyFromMasterKey(mk, purpose: purpose)
            return EncryptedFileStore(key: sub, aadPurpose: purpose)
        }
        groupNamesStore.setEnc(efs("group-names"))
        leftGroupsStore.setEnc(efs("left-groups"))
        peerDisplayStore.setEnc(efs("peer-display"))
        callLogStore.setEnc(efs("call-log"))
        readReceiptStore.setEnc(efs("read-receipts"))
        outboundReadReceiptAckStore.setEnc(efs("read-receipt-outbound-ack"))
        lastSeenThreadsStore.setEnc(efs("last-seen-threads"))
        dmChatBackgroundsStore.setEnc(efs("dm-chat-backgrounds"))
        relayHistoryCursorStore.setEnc(efs("relay-history-cursor"))
        await engine.setEnc(efs("local-state"))

        let pass: String? = mk.map { MasterKeyStore.sqlcipherPassphraseFromKey($0) }
        await Task.detached { [chatStore] in
            chatStore.reopen(passphrase: pass)
        }.value
    }

    /**
     * Relay `minThreatMode` auto-bump: encrypt existing housecat plaintext `chat.sqlite3` and
     * JSON sidecars using the Master Key already provisioned in the Keychain (`setupAutoUnlock` /
     * `unlockAutomatic`). Flips `ThreatModeSettings.mode` to `indoorOutdoor` only after the data
     * phase succeeds. Caller must still be in **housecat** mode for identity reads.
     */
    private func migrateHousecatPlaintextToEncryptedWithAutoUnlockMasterAlreadyProvisioned(
        snapshotIdentity: DeviceIdentity?,
        snapshotToken: String?,
        snapshotLocalCreds: (username: String, saltHex: String, hashHex: String)?
    ) async throws {
        let rootDir = AppPaths.supportDirectory
        guard let mk = await MasterKeyStore.shared.masterKeyOrNil(), mk.count == 32 else {
            throw NSError(
                domain: "AppViewModel",
                code: -40,
                userInfo: [NSLocalizedDescriptionKey: "Master key not in RAM after auto-unlock setup"]
            )
        }
        let newPass = MasterKeyStore.sqlcipherPassphraseFromKey(mk)
        let tracked = TransitionBackup.threatTransitionTrackedFiles(rootDir: rootDir)
        let backup = TransitionBackup(files: tracked)
        updateTransitionStatus(L("threat_mode_progress_preparing_database"))
        chatStore.finalizePlaintextStateBeforeSqlcipherExport(rootDir: rootDir)

        try await Task.detached { [chatStore, weak self] in
            chatStore.close()
            if let self {
                self.updateTransitionStatus(self.L("threat_mode_progress_backing_up"))
            }
            backup.backup()
            do {
                if let self {
                    self.updateTransitionStatus(self.L("threat_mode_progress_encrypting_database"))
                }
                try chatStore.transitionDatabase(oldPass: nil, newPass: newPass)
                if let self {
                    self.updateTransitionStatus(self.L("threat_mode_progress_encrypting_sidecars"))
                }
                try SidecarTransition.migrate(rootDir: rootDir, oldKey: nil, newKey: mk) { message in
                    self?.updateTransitionStatus(message)
                }
                if let self {
                    self.updateTransitionStatus(self.L("threat_mode_progress_saving_secrets"))
                }
                try? FileManager.default.removeItem(at: rootDir.appendingPathComponent("identity-secrets.fmenc"))
                try? FileManager.default.removeItem(at: rootDir.appendingPathComponent("local-account-secrets.fmenc"))
            } catch {
                backup.restore()
                throw error
            }
        }.value

        ThreatModeSettings.shared.mode = .indoorOutdoor
        threatTransitionStatus = L("threat_mode_progress_reloading")
        await rebindStoresForActiveMode()
        if let snapshotIdentity {
            await store.saveIdentity(snapshotIdentity)
        }
        if let t = snapshotToken, !t.isEmpty {
            await store.saveAuthToken(t)
        }
        if let c = snapshotLocalCreds {
            await localAccount.saveCredentials(
                username: c.username,
                saltHex: c.saltHex,
                hashHex: c.hashHex
            )
        }
        let legacyJson = rootDir.appendingPathComponent("chat-messages.json")
        try? FileManager.default.removeItem(at: legacyJson)
        backup.commit()
    }

    /// Reload thread list + in-memory sidecar caches after a Threat Mode change while staying on Chats.
    private func refreshMessengerDiskStateAfterThreatModeChangeIfInChats() async {
        guard sessionUnlocked, phase == .chats else { return }
        guard let id = await store.loadIdentity(),
              let token = await store.authToken(), !token.isEmpty
        else { return }
        readReceiptAtByThread = readReceiptStore.load()
        outboundReadAckPeerMessageIdByThread = outboundReadReceiptAckStore.load()
        lastSeenAtByThread = lastSeenThreadsStore.load()
        await loadChatThreadsFromDisk(id)
        reloadCallLog()
        if selectedThreadId != nil {
            await loadInitialThreadPage()
        }
    }

    /**
     * Best-effort removal of leftover plaintext stores from a previous housecat session, called
     * during the housecat → indoorOutdoor auto-bump. Idempotent + non-throwing.
     */
    nonisolated private static func purgeFreshSignupResidualPlaintext(rootDir: URL) async {
        let names: [String] = [
            "chat.sqlite3", "chat.sqlite3-wal", "chat.sqlite3-shm",
            "state.json", "group-names.json", "left-groups.json",
            "peer-display.json", "read-receipts.json", "last-seen-threads.json",
            "dm-chat-backgrounds.json", "call-log.json",
            "read-receipt-outbound-ack.json", "relay-history-cursor.json",
            "identity-secrets.fmenc", "local-account-secrets.fmenc",
        ]
        for name in names {
            let url = rootDir.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: url.path) {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    private func applyRelayAuthBootstrap(_ session: RelayAuthSession) async {
        await applyMinThreatModeFromRelay(session.minThreatMode)
        if session.relayProfileDisplayName != nil || session.relayProfileAvatarDataUrl != nil {
            let prevDn = await store.loadProfileDisplayName()
            let prevAv = await store.loadProfileAvatar()
            let dn = session.relayProfileDisplayName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? prevDn
            let av = session.relayProfileAvatarDataUrl ?? prevAv
            // Never default to a placeholder name; missing name should force welcome onboarding.
            if !dn.isEmpty || av != nil {
                await store.saveProfile(displayName: dn, avatarDataUrl: av)
                profileDisplayName = dn
                profileAvatar = av
            }
            // Relay already has a public profile (set from another device) — do not force welcome onboarding here.
            let nameFromRelay =
                !(session.relayProfileDisplayName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "").isEmpty
            let avatarFromRelay = !(session.relayProfileAvatarDataUrl ?? "").isEmpty
            if nameFromRelay || avatarFromRelay {
                await store.setWelcomeProfileCompleted(true)
            }
        }
        if session.passwordChangeRequired {
            await localAccount.clear()
            await store.setRequiresLocalDevicePin(true)
            await store.setWelcomeProfileCompleted(false)
        } else if let u = session.localAccountUsername,
                  let s = session.localAccountSaltHex,
                  let h = session.localAccountHashHex,
                  !u.isEmpty, !s.isEmpty, !h.isEmpty
        {
            await localAccount.saveCredentials(username: u, saltHex: s, hashHex: h)
        }
    }

    private func pushLocalCredentialsToRelayIfPossible(token: String, username: String, saltHex: String, hashHex: String) async {
        let urls = await orderedRelayBaseURLsFromStore()
        _ = try? await withRelayFallback(ordered: urls) { base in
            try await self.relay.postLocalAccountCredentials(
                baseURL: base,
                token: token,
                username: username,
                saltHex: saltHex,
                hashHex: hashHex
            )
            return true
        }
    }

    /// Resolves ciphertext from `GET /attachments/:id` across relay fallbacks when `WirePayloadLimits.remoteAttachmentsSupported`.
    private func remoteAttachmentDownloader(token: String) -> (@Sendable (String) async throws -> Data)? {
        guard WirePayloadLimits.remoteAttachmentsSupported, !token.isEmpty else { return nil }
        return { [weak self] ref in
            guard let self else { throw RelayClientError.invalidURL }
            let urls = await Task { @MainActor [weak self] in
                guard let self else { return [String]() }
                return await self.orderedRelayBaseURLsFromStore()
            }.value
            guard !urls.isEmpty else { throw RelayClientError.invalidURL }
            return try await Task { @MainActor [weak self] in
                guard let self else { throw RelayClientError.invalidURL }
                return try await self.withRelayFallback(ordered: urls) { base in
                    try await self.relay.downloadAttachment(baseURL: base, token: token, attachmentId: ref)
                }.0
            }.value
        }
    }

    private func ingestWithRelayFallback(token: String, envelope: SessionEnvelope) async throws {
        let urls = await orderedRelayBaseURLsFromStore()
        let r = relay
        let (roster, _) = try await withRelayFallback(ordered: urls) { base in
            try await r.ingest(baseURL: base, token: token, envelope: envelope)
        }
        if !roster.isEmpty {
            await applyRelayDirectoryFromRosterEntries(roster)
            await refreshRelayURLFromStore()
        }
    }

    private func reserveAttachmentWithRelayFallback(token: String, recipients: [String]) async throws -> String {
        let urls = await orderedRelayBaseURLsFromStore()
        let r = relay
        let (aid, _) = try await withRelayFallback(ordered: urls) { base in
            try await r.reserveAttachment(baseURL: base, token: token, recipientsFingerprints: recipients)
        }
        return aid
    }

    private func uploadAttachmentWithRelayFallback(token: String, attachmentId: String, ciphertext: Data) async throws {
        let urls = await orderedRelayBaseURLsFromStore()
        let r = relay
        _ = try await withRelayFallback(ordered: urls) { base in
            try await r.uploadAttachment(baseURL: base, token: token, attachmentId: attachmentId, ciphertext: ciphertext)
            return true
        }
    }

    private func downloadAttachmentWithRelayFallback(token: String, attachmentId: String) async throws -> Data {
        let urls = await orderedRelayBaseURLsFromStore()
        let r = relay
        let (blob, _) = try await withRelayFallback(ordered: urls) { base in
            try await r.downloadAttachment(baseURL: base, token: token, attachmentId: attachmentId)
        }
        return blob
    }

    private func ingestReadReceiptWithRelayFallback(token: String, envelope: SessionEnvelope) async throws {
        let urls = await orderedRelayBaseURLsFromStore()
        let r = relay
        let (roster, _) = try await withRelayFallback(ordered: urls) { base in
            try await r.ingestReadReceipt(baseURL: base, token: token, envelope: envelope)
        }
        if !roster.isEmpty {
            await applyRelayDirectoryFromRosterEntries(roster)
            await refreshRelayURLFromStore()
        }
    }

    private func handleSessionRevokedFromRelay() async {
        threadCatchUpTask?.cancel()
        threadCatchUpTask = nil
        stopMessageSyncPoll()
        stopRelayDirectoryRefreshSchedule()
        stopReachabilityTelemetrySchedule()
        await unregisterApnsFromRelayIfNeeded()
        await store.clearAuthToken()
        sessionUnlocked = false
        pendingRelayProfileSetup = false
        phase = .login
        promptForInviteQr = true
        banner = L("vm_session_revoked_upload_qr")
        chatThreads = []
        threadMessages = []
        channels = []
        selectedThreadId = nil
        peerNames = [:]
        peerAvatars = [:]
        relayPeerFingerprints = []
        apnsRelayRegistrationError = nil
        syncError = nil
    }

    func bootstrap() async {
        await refreshRelayURLFromStore()
        profileDisplayName = await store.loadProfileDisplayName()
        profileAvatar = await store.loadProfileAvatar()
        guard let id = await store.loadIdentity() else {
            myFingerprintHex = ""
            pendingRelayProfileSetup = false
            phase = .login
            return
        }
        myFingerprintHex = id.fingerprintHex
        onboardingRequiresDevicePin = await store.requiresLocalDevicePin()
        guard let token = await store.authToken(), !token.isEmpty else {
            pendingRelayProfileSetup = false
            phase = .login
            return
        }
        // Feral cold start: master key is not in RAM. Show PIN entry before /auth/resume,
        // /sync, /history, or any disk read that would require the SQLCipher key.
        if ThreatModeSettings.shared.mode == .feral,
           await MasterKeyStore.shared.hasFeralBlob(),
           !(await MasterKeyStore.shared.isUnlocked)
        {
            pendingRelayProfileSetup = false
            phase = .feralPin
            return
        }
        // Enter messenger while showing local SQLite (if any), but always refresh `/auth/resume`
        // before `/sync` and `/history`. Concurrent `enterMessenger` + `resumeSession` used to race on
        // cold start: sync could run with a stale bearer while resume saved a new token, leaving a wiped
        // device with empty threads after sign-in.
        let welcomeDone = await isWelcomeProfileCompleted()
        if !welcomeDone {
            pendingRelayProfileSetup = true
            phase = .login
            return
        }
        pendingRelayProfileSetup = false
        sessionUnlocked = true
        phase = .chats
        refreshRelayMinUpgradeBanner()
        Task { [weak self] in
            guard let self else { return }
            await self.resumeSession(silentFailure: true, avoidRouting: true)
            await self.enterMessenger()
        }
    }

    /// After bearer token exists: onboarding → unlock → messenger.
    private func applyPostAuthScreen() async {
        guard !(await store.authToken() ?? "").isEmpty else { return }
        if needsFeralRelaySignupSetup {
            phase = .feralRelaySignup
            return
        }
        let welcomeDone = await isWelcomeProfileCompleted()
        if !welcomeDone {
            onboardingRequiresDevicePin = await store.requiresLocalDevicePin()
            // Keep the main sign-in / relay screen visible first (parity with Android); user taps through to profile.
            pendingRelayProfileSetup = true
            phase = .login
            return
        }
        pendingRelayProfileSetup = false
        // New UX: no local device PIN / unlock screen.
        await store.setRequiresLocalDevicePin(false)
        onboardingRequiresDevicePin = false
        sessionUnlocked = true
        phase = .chats
        refreshRelayMinUpgradeBanner()
        // Enter messenger in the background so synchronous work (SQLite, crypto) cannot freeze UI transitions.
        Task { [weak self] in
            guard let self else { return }
            await self.enterMessenger()
        }
    }

    private func isWelcomeProfileCompleted() async -> Bool {
        if await store.welcomeProfileCompleted() { return true }
        // Persisted display name (e.g. merged from GET /auth/resume relayProfile) without legacy welcome flag.
        let dn = await store.loadProfileDisplayName().trimmingCharacters(in: .whitespacesAndNewlines)
        return !dn.isEmpty
    }

    /// Reactions arrive as separate envelopes; merge into each thread before writing so targets keep `reactions`.
    ///
    /// Important: callers must `await` this so subsequent reads (thread lists/pages) see the new history.
    private func persistIncomingSyncBatch(identityFingerprint: String, incoming: [UiMessage]) async {
        // This is heavy (loadEntireThread + JSON decode + merge + rewrite). Keep it off the main actor
        // but ensure ordering by awaiting completion.
        await diskLoader.persistIncomingSyncBatch(identityFingerprint: identityFingerprint, incoming: incoming)
    }

    private func persistMessages() async {
        guard let id = await store.loadIdentity() else { return }
        let messages = threadMessages
        let threads = await diskLoader.persistThreadAndListThreads(
            identityFingerprint: id.fingerprintHex,
            messages: messages,
            retentionDays: 90,
            listLimit: 1500
        )
        chatThreads = threads
    }

    private func loadChatThreadsFromDisk(_ id: DeviceIdentity) async {
        // SQLite reads can be slow on large DBs; keep off the main actor.
        let threads = await diskLoader.listThreads(identityFingerprint: id.fingerprintHex, limit: 1500)
        chatThreads = threads
    }

    private func markMessageRelayDelivered(id: String) {
        guard let idx = threadMessages.firstIndex(where: { $0.id == id }) else { return }
        var copy = threadMessages
        var m = copy[idx]
        guard m.pendingRelayDelivery else { return }
        m.pendingRelayDelivery = false
        copy[idx] = m
        threadMessages = copy
    }

    private func removeOutgoingMessage(id: String) {
        threadMessages.removeAll { $0.id == id }
    }

    func enterMessenger() async {
        guard let id = await store.loadIdentity(),
              let token = await store.authToken(), !token.isEmpty
        else { return }
        myFingerprintHex = id.fingerprintHex
        await engine.registerSelf(identity: id)
        await loadChatThreadsFromDisk(id)
        reloadCallLog()
        await discoverPeers(token: token, id: id)
        await syncMessages()
        ensurePushRegistrationPipeline()
        startRelayDirectoryRefreshSchedule()
        startMessageSyncPoll()
        startReachabilityTelemetrySchedule()
    }

    private func refreshRelayLogo(token: String) async {
        let urls = await orderedRelayBaseURLsFromStore()
        for base in urls {
            do {
                relayLogoData = try await relay.brandLogo(baseURL: base, token: token)
                return
            } catch {
                continue
            }
        }
    }

    func refreshChannelList() async {
        channels = await engine.listChannels().sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    func discoverPeers(token: String, id: DeviceIdentity) async {
        let urls = await orderedRelayBaseURLsFromStore()
        // Note: we intentionally do not prune peers from a `/peers` snapshot.
        do {
            let (rows, usedBase) = try await withRelayFallback(ordered: urls) { base in
                try await self.relay.listPeers(baseURL: base, token: token)
            }
            relayPeerFingerprints = rows.map(\.fingerprint).filter { $0 != id.fingerprintHex }.sorted()
            var cache = await diskLoader.loadPeerDisplay()
            for p in rows {
                await engine.registerPeer(fingerprint: p.fingerprint, publicKey: p.publicKey)
                if let dn = p.displayName { cache.names[p.fingerprint] = dn }
                if let av = p.avatarDataUrl { cache.avatars[p.fingerprint] = av }
            }
            // Do not prune peers based on a single `/peers` snapshot:
            // - Mesh relays or transient failures can cause incomplete rosters.
            // - Pruning breaks decrypt for existing group threads and causes “missing groups” symptoms.
            // We keep peers once learned; `/peers` only drives the “new chat” picker roster.
            if let selfAv = await store.loadProfileAvatar(), !selfAv.isEmpty {
                cache.avatars[id.fingerprintHex] = selfAv
            }
            await diskLoader.savePeerDisplay(cache)
            peerNames = cache.names
            peerAvatars = cache.avatars
            await refreshChannelList()
            await mergeRelaysFromServerIfPossible(token: token, tryHostsFirst: [usedBase])
            await refreshRelayURLFromStore()
        } catch is CancellationError {
            return
        } catch let urlErr as URLError where urlErr.code == .cancelled {
            return
        } catch let e as RelayClientError {
            if case .sessionRevoked = e {
                // Do not immediately clear local session on a stale/expired bearer:
                // `POST /auth/resume` can often re-issue a fresh token for the same identity.
                await resumeSession(silentFailure: true, avoidRouting: true)
                if let refreshed = await store.authToken(), !refreshed.isEmpty, refreshed != token {
                    await discoverPeers(token: refreshed, id: id)
                    return
                }
                await handleSessionRevokedFromRelay()
            } else {
                syncError = e.localizedDescription
            }
        } catch {
            if error is CancellationError { return }
            if let urlErr = error as? URLError, urlErr.code == .cancelled { return }
            let ns = error as NSError
            if ns.domain == NSURLErrorDomain, ns.code == NSURLErrorCancelled { return }
            syncError = error.localizedDescription
        }
    }

    func syncMessages(silentPoll: Bool = false, attemptedRecovery: Bool = false) async {
        guard !threatTransitionBusy else { return }
        guard let id = await store.loadIdentity(),
              let token = await store.authToken(), !token.isEmpty
        else { return }
        syncInFlightCount += 1
        defer { syncInFlightCount = max(0, syncInFlightCount - 1) }
        await refreshWirePayloadLimitsFromRelay()
        let localHasAnyMessages = await diskLoader.hasAnyMessages(identityFingerprint: id.fingerprintHex)
        if !silentPoll {
            NSLog("[Sync] identity=%@ relay=%@", String(id.fingerprintHex.prefix(12)), (await orderedRelayBaseURLsFromStore()).first ?? "")
        }
        if !silentPoll {
            busy = true
            syncError = nil
        }
        defer {
            if !silentPoll { busy = false }
        }
        let urls = await orderedRelayBaseURLsFromStore()
        do {
            let (syncBatch, usedBase) = try await withRelayFallback(ordered: urls) { base in
                try await self.relay.sync(baseURL: base, token: token, recipientFingerprint: id.fingerprintHex)
            }
            // History restore depends on being able to decrypt envelopes; decrypt fails when the sender peer
            // hasn't been learned yet. On fresh installs or after long inactivity, pull `/peers` again
            // if we see unknown senders in the incoming batch.
            do {
                let selfFp = id.fingerprintHex
                let known = Set(await engine.listPeers().map(\.fingerprint))
                // For incoming envelopes we need the sender key; for self-sent (history replay / multi-device),
                // decrypt uses the recipient peer key.
                let neededPeers = Set(
                    syncBatch.envelopes.map { env in
                        env.senderFingerprint == selfFp ? env.recipientFingerprint : env.senderFingerprint
                    }
                )
                let missing = neededPeers.subtracting(known)
                if !missing.isEmpty {
                    await discoverPeers(token: token, id: id)
                }
            }
            let syncResult = await syncProcessor.process(
                identity: id,
                batch: syncBatch.envelopes,
                engine: engine,
                remoteAttachmentFetcher: remoteAttachmentDownloader(token: token)
            )
            let incoming = syncResult.messages
            if !silentPoll {
                NSLog("[Sync] /sync processed incoming=%d", incoming.count)
            }
            if !silentPoll, syncResult.attemptedEnvelopeCount > 0, syncResult.decryptedEnvelopeCount == 0 {
                syncError =
                    LF(
                        "vm_sync_decrypt_zero_live_fmt",
                        String(syncResult.attemptedEnvelopeCount),
                        String(id.fingerprintHex.prefix(12))
                    )
            }
            await persistIncomingSyncBatch(identityFingerprint: id.fingerprintHex, incoming: incoming)
            chatThreads = await diskLoader.pruneAndListThreads(
                identityFingerprint: id.fingerprintHex,
                retentionDays: 90,
                listLimit: 1500
            )
            if let tid = selectedThreadId {
                let relevant = incoming.filter { $0.channelId == tid }
                if !relevant.isEmpty {
                    threadMessages = mergeChatMessages(prev: threadMessages, incoming: relevant)
                }
            }
            await refreshChannelList()
            let now = Date().timeIntervalSince1970
            if !syncBatch.relays.isEmpty {
                await applyRelayDirectoryFromRosterEntries(syncBatch.relays)
                await refreshRelayURLFromStore()
                lastMessengerRosterMergeAt = now
            } else if !silentPoll || now - lastMessengerRosterMergeAt >= messengerRosterMergeMinInterval {
                lastMessengerRosterMergeAt = now
                await mergeRelaysFromServerIfPossible(token: token, tryHostsFirst: [usedBase])
                await refreshRelayURLFromStore()
            }

            // Use the latest bearer in case `/auth/resume` (or another task) refreshed it while we processed `/sync`.
            let tokenForHistory = await store.authToken() ?? token

            do {
                // Important: relay roster may change during this sync (mesh), so refresh the URL list
                // before attempting `/history` paging. Otherwise a fresh install can miss history until restart.
                let historyUrls = await orderedRelayBaseURLsFromStore()
                var after = relayHistoryCursorStore.load(identityFingerprint: id.fingerprintHex)
                let histLimit = 200
                for _ in 0 ..< 10 {
                    // Mesh note: `/auth/resume` can succeed on a node that doesn't yet have ciphertext history rows.
                    // If local DB is empty and we’re paging from `after=0`, treat an empty page as “try next relay”.
                    var chosenPage: RelayHistoryPage?
                    for base in historyUrls {
                        do {
                            let page = try await self.relay.historyPage(
                                baseURL: base,
                                token: tokenForHistory,
                                recipientFingerprint: id.fingerprintHex,
                                afterRowId: after,
                                limit: histLimit
                            )
                        if !localHasAnyMessages, after <= 0, page.historyDays > 0, page.envelopes.isEmpty {
                                continue
                            }
                            chosenPage = page
                            break
                        } catch let e as RelayClientError {
                            if e.shouldTryNextRelay { continue }
                            throw e
                        } catch {
                            continue
                        }
                    }
                    guard let page = chosenPage else {
                        if !silentPoll, !localHasAnyMessages, after <= 0 {
                            syncError =
                                LF("vm_sync_no_relay_history_fmt", String(id.fingerprintHex.prefix(12)))
                        }
                        break
                    }
                    if page.historyDays <= 0 {
                        if !silentPoll {
                            syncError =
                                (!localHasAnyMessages)
                                    ? L("vm_sync_history_disabled_new_device")
                                    : L("vm_sync_history_disabled_relay")
                        }
                        break
                    }
                    if page.envelopes.isEmpty {
                        if !silentPoll, !localHasAnyMessages, after <= 0 {
                            syncError =
                                LF(
                                    "vm_sync_history_zero_envelopes_fmt",
                                    String(page.historyDays),
                                    String(id.fingerprintHex.prefix(12))
                                )
                        }
                        break
                    }
                    // Same as `/sync` batch: ensure we know all senders before attempting decrypt,
                    // otherwise we silently drop history rows and groups never materialize until a new message.
                    do {
                        let selfFp = id.fingerprintHex
                        let known = Set(await engine.listPeers().map(\.fingerprint))
                        let neededPeers = Set(
                            page.envelopes.map { env in
                                env.senderFingerprint == selfFp ? env.recipientFingerprint : env.senderFingerprint
                            }
                        )
                        let missing = neededPeers.subtracting(known)
                        if !missing.isEmpty {
                            await discoverPeers(token: token, id: id)
                        }
                    }
                    let histResult = await syncProcessor.process(
                        identity: id,
                        batch: page.envelopes,
                        engine: engine,
                        remoteAttachmentFetcher: remoteAttachmentDownloader(token: tokenForHistory)
                    )
                    let histIncoming = histResult.messages
                    if !silentPoll {
                        let nonEmptyText = histIncoming.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.count
                        let hasAttachment = histIncoming.filter { $0.attachment != nil }.count
                        NSLog("[Sync] /history processed incoming=%d text=%d attach=%d", histIncoming.count, nonEmptyText, hasAttachment)
                    }
                    if !silentPoll, histResult.attemptedEnvelopeCount > 0, histResult.decryptedEnvelopeCount == 0 {
                        syncError =
                            LF(
                                "vm_sync_history_decrypt_zero_fmt",
                                String(histResult.attemptedEnvelopeCount),
                                String(page.historyDays),
                                String(id.fingerprintHex.prefix(12))
                            )
                    }
                    await persistIncomingSyncBatch(identityFingerprint: id.fingerprintHex, incoming: histIncoming)
                    chatThreads = await diskLoader.pruneAndListThreads(
                        identityFingerprint: id.fingerprintHex,
                        retentionDays: 90,
                        listLimit: 1500
                    )
                    if let tid = selectedThreadId {
                        let relevant = histIncoming.filter { $0.channelId == tid }
                        if !relevant.isEmpty {
                            threadMessages = mergeChatMessages(prev: threadMessages, incoming: relevant)
                        }
                    }
                    after = page.nextAfterRowId
                    relayHistoryCursorStore.save(identityFingerprint: id.fingerprintHex, afterRowId: after)
                    if !page.relays.isEmpty {
                        await applyRelayDirectoryFromRosterEntries(page.relays)
                        await refreshRelayURLFromStore()
                    }
                    if !page.hasMore { break }
                }
            } catch {
                NSLog("[Sync] /history paging failed: %@", String(describing: error))
                // Same recovery as the outer `/sync` path: `/history` used to surface `sessionRevoked`
                // here without calling `/auth/resume`, e.g. after Threat Mode migration when the
                // bearer is still valid but the first history host returned 401.
                if let e = error as? RelayClientError, case .sessionRevoked = e, !attemptedRecovery {
                    await resumeSession(silentFailure: true, avoidRouting: true)
                    if let refreshed = await store.authToken(), !refreshed.isEmpty {
                        await syncMessages(silentPoll: silentPoll, attemptedRecovery: true)
                        return
                    }
                }
                if !silentPoll, syncError == nil {
                    syncError =
                        LF("vm_sync_history_load_failed_fmt", error.localizedDescription)
                }
            }
        } catch let e as RelayClientError {
            if case .sessionRevoked = e {
                // If the bearer token went stale (or we hit a relay node that lost state),
                // try to refresh it via `/auth/resume` before forcing a sign-out UX.
                if !attemptedRecovery {
                    await resumeSession(silentFailure: true, avoidRouting: true)
                    if let refreshed = await store.authToken(), !refreshed.isEmpty {
                        await syncMessages(silentPoll: silentPoll, attemptedRecovery: true)
                        return
                    }
                }
                await handleSessionRevokedFromRelay()
            } else if !silentPoll {
                syncError = e.localizedDescription
            }
        } catch {
            if error is CancellationError { return }
            if let urlErr = error as? URLError, urlErr.code == .cancelled { return }
            let ns = error as NSError
            if ns.domain == NSURLErrorDomain, ns.code == NSURLErrorCancelled { return }
            if !silentPoll {
                syncError = error.localizedDescription
            }
        }
    }

    /// Leave profile setup and return to relay sign-in (clears session token, keeps device keys).
    func cancelOnboarding() async {
        banner = nil
        await store.clearAuthToken()
        sessionUnlocked = false
        pendingRelayProfileSetup = false
        phase = .login
    }

    /// From relay profile onboarding, return to the main login screen without revoking the relay session.
    func retreatFromProfileOnboardingToLogin() async {
        let welcomeDone = await isWelcomeProfileCompleted()
        pendingRelayProfileSetup = !welcomeDone
        phase = .login
    }

    /// Continue to display-name / avatar onboarding after redeem (or on cold start with a pending profile).
    func openRelayProfileOnboarding() {
        pendingRelayProfileSetup = false
        phase = .onboarding
    }

    func randomRecoveryPhrase() throws -> String {
        try MnemonicDerivation.generateRandomPhrase()
    }

    func applyRecoveryPhrase(_ raw: String, redeemLoadedInviteIfPresent: Bool = false) async {
        banner = nil
        promptForInviteQr = false
        busy = true
        defer { busy = false }
        do {
            let id = try DeviceIdentity.fromRecoveryPhrase(raw)
            await store.saveIdentity(id)
            await store.setRequiresLocalDevicePin(false)
            onboardingRequiresDevicePin = false
            myFingerprintHex = id.fingerprintHex
            let token = await store.authToken()
            // If this device previously wiped keys+token but kept relay URLs encrypted,
            // restore them now so the user doesn’t need to rescan the original invite QR.
            if let dir = await store.loadEncryptedRelayDirectoryV1(secretKeyBase64: id.secretKeyBase64) {
                await store.saveRelayDirectory(primary: dir.primary, fallbacks: dir.fallbacks)
            } else {
                // No encrypted directory (or wrong passphrase) — prompt for QR if we also don't have a configured relay.
                let cur = await store.loadRelayURL().trimmingCharacters(in: .whitespacesAndNewlines)
                if cur.isEmpty || cur == RelayConfig.defaultRelayURL {
                    promptForInviteQr = true
                    // New device / missing relay metadata: don't attempt network (would just produce a DNS error).
                    if (token ?? "").isEmpty, inviteCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        return
                    }
                }
            }
            if (token ?? "").isEmpty {
                // Join-with-invite (after confirming a new passphrase): redeem the loaded Burashka/legacy
                // invite once. “I have an account” clears `inviteCode` before this so we only `/auth/resume`.
                if redeemLoadedInviteIfPresent,
                   !inviteCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                {
                    await redeemInvite()
                    return
                }
            }
            // Always resume so `/auth/resume` merges relayProfile (display name / avatar from other devices).
            await resumeSession()
        } catch {
            banner = error.localizedDescription
        }
    }

    func saveRelayDraft() {
        Task { await persistRelayDirectoryFromUI() }
    }

    func testRelayHealth() async {
        banner = nil
        busy = true
        defer { busy = false }
        do {
            let urls = orderedRelayBaseURLsForAuthUI()
            let (body, _) = try await withRelayFallback(ordered: urls) { base in
                let r = RelayClient(publicTimeoutSeconds: self.relayProbeTimeoutSeconds)
                return try await r.health(baseURL: base)
            }
            statusLine = body
            await persistRelayDirectoryFromUI()
            if let token = await store.authToken(), !token.isEmpty {
                _ = await liveKitCandidatesFromKnownRelays(token: token, forceTelemetry: true)
            }
        } catch {
            banner = error.localizedDescription
        }
    }

    func fetchRelayVersion() async {
        banner = nil
        busy = true
        defer { busy = false }
        do {
            let urls = orderedRelayBaseURLsForAuthUI()
            let (body, _) = try await withRelayFallback(ordered: urls) { base in
                let r = RelayClient(publicTimeoutSeconds: self.relayProbeTimeoutSeconds)
                return try await r.version(baseURL: base)
            }
            statusLine = body
            await persistRelayDirectoryFromUI()
        } catch {
            banner = error.localizedDescription
        }
    }

    func loadBurashkaInviteFromQrText(_ text: String) async {
        banner = nil
        busy = true
        defer { busy = false }
        do {
            let inv = try BurashkaInviteCodec.parseFM1(text)
            let urls = inv.relayHosts.map { "https://\($0)" }
            var chosen: String? = nil
            for u in urls {
                do {
                    _ = try await relay.health(baseURL: u)
                    chosen = u
                    break
                } catch {
                    continue
                }
            }
            guard let primary = chosen else {
                banner = L("vm_invite_unreachable")
                return
            }
            relayURL = primary
            relayFallbackLines = urls.filter { $0.lowercased() != primary.lowercased() }.joined(separator: "\n")
            inviteCode = inv.inviteSecretBase64
            await persistRelayDirectoryFromUI()
            statusLine = LF("vm_invite_loaded_primary_fmt", primary)
        } catch {
            banner = error.localizedDescription
        }
    }

    func loadBurashkaInviteFromQrTextAndResume(_ text: String) async {
        await loadBurashkaInviteFromQrText(text)
        // If we already have device keys, use the invite only to restore relay URLs, then resume.
        if await store.loadIdentity() != nil {
            await resumeSession()
        }
    }

    func redeemInvite() async {
        banner = nil
        busy = true
        defer { busy = false }
        do {
            guard let id = await store.loadIdentity() else {
                banner = L("vm_setup_passphrase_first")
                return
            }
            let secret = inviteCode.trimmingCharacters(in: .whitespacesAndNewlines)
            if secret.isEmpty {
                banner = L("vm_choose_burashka_first")
                return
            }
            let urls = orderedRelayBaseURLsForAuthUI()
            let (session, usedBase) = try await withRelayFallback(ordered: urls) { base in
                try await self.relay.redeemInviteSecret(
                    baseURL: base,
                    inviteSecretBase64: secret,
                    fingerprintHex: id.fingerprintHex,
                    publicKeyBase64: id.publicKeyBase64
                )
            }
            // Pin primary to the relay that issued the token; history is not guaranteed cross-relay.
            await promoteRelayIfNeeded(usedBaseURL: usedBase)
            await store.saveAuthToken(session.token)
            await applyRelayAuthBootstrap(session)
            if !session.relaysFromAuth.isEmpty {
                await applyRelayDirectoryFromRosterEntries(session.relaysFromAuth)
            }
            await mergeRelaysFromServerIfPossible(token: session.token, tryHostsFirst: [usedBase])
            await refreshRelayURLFromStore()
            inviteCode = ""
            scheduleApnsRegistrationAfterAuth()
            // For new sign-ups, go straight to profile setup after invite redeem.
            let welcomeDone = await isWelcomeProfileCompleted()
            if !welcomeDone {
                openRelayProfileOnboarding()
                return
            }
            await applyPostAuthScreen()
        } catch {
            banner = error.localizedDescription
        }
    }

    /// - Parameter silentFailure: When true, errors do not set `banner`; `applyPostAuthScreen` still runs on failure (e.g. cold start offline).
    /// - Parameter avoidRouting: When true, a successful resume refreshes stores but does not change `phase` / navigation.
    func resumeSession(silentFailure: Bool = false, avoidRouting: Bool = false) async {
        if !silentFailure {
            banner = nil
            busy = true
        }
        defer {
            if !silentFailure { busy = false }
        }
        do {
            guard let id = await store.loadIdentity() else {
                if !silentFailure {
                    banner = L("vm_device_keys_missing")
                }
                return
            }
            let urls = orderedRelayBaseURLsForAuthUI()
            let (session, usedBase) = try await withRelayFallback(ordered: urls) { base in
                try await self.relay.resumeSession(
                    baseURL: base,
                    fingerprintHex: id.fingerprintHex,
                    publicKeyBase64: id.publicKeyBase64
                )
            }
            // Pin primary to the relay that issued the token; history is not guaranteed cross-relay.
            await promoteRelayIfNeeded(usedBaseURL: usedBase)
            await store.saveAuthToken(session.token)
            await applyRelayAuthBootstrap(session)
            if !session.relaysFromAuth.isEmpty {
                await applyRelayDirectoryFromRosterEntries(session.relaysFromAuth)
            }
            await mergeRelaysFromServerIfPossible(token: session.token, tryHostsFirst: [usedBase])
            await refreshRelayURLFromStore()
            scheduleApnsRegistrationAfterAuth()
            // If we were in the "missing relay URLs, please provide QR" flow, only dismiss that screen
            // after we've successfully resumed and are ready to route forward. Otherwise the UI briefly
            // falls back to the passphrase entry screen while network resumes.
            promptForInviteQr = false
            if !avoidRouting {
                await applyPostAuthScreen()
            }
        } catch {
            if silentFailure {
                if !avoidRouting {
                    await applyPostAuthScreen()
                }
            } else {
                // Do not force the “missing relay URLs” flow on generic network errors.
                // `promptForInviteQr` is set by passphrase restore when relay URLs are actually missing.
                banner = error.localizedDescription
            }
        }
    }

    func completeOnboarding(
        displayName: String,
        avatarDataUrl: String?,
        username: String,
        password: String
    ) async {
        banner = nil
        let dn = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        if dn.isEmpty {
            banner = L("vm_error_display_name_required")
            return
        }
        let u = LocalAccountValidation.normalizeUsername(username)
        if !LocalAccountValidation.isValidUsername(u) {
            banner = L("vm_error_username_rules")
            return
        }
        if password.count < 8 {
            banner = L("vm_error_password_short")
            return
        }
        if password.count > 256 {
            banner = L("vm_error_password_long")
            return
        }
        guard let token = await store.authToken(), !token.isEmpty else {
            banner = L("vm_error_not_signed_in")
            return
        }
        busy = true
        defer { busy = false }
        do {
            let pw = password
            let creds: (saltHex: String, hashHex: String) = try await Task.detached {
                let saltData = try PasswordHasher.randomSalt32()
                let hashData = try PasswordHasher.hash(password: pw, salt: saltData)
                return (PasswordHasher.hexEncode(saltData), PasswordHasher.hexEncode(hashData))
            }.value

            let urls = await orderedRelayBaseURLsFromStore()
            _ = try await withRelayFallback(ordered: urls) { base in
                try await self.relay.postProfile(baseURL: base, token: token, displayName: dn, avatarDataUrl: avatarDataUrl)
                return true
            }
            await localAccount.saveCredentials(username: u, saltHex: creds.saltHex, hashHex: creds.hashHex)
            await pushLocalCredentialsToRelayIfPossible(token: token, username: u, saltHex: creds.saltHex, hashHex: creds.hashHex)
            await store.saveProfile(displayName: dn, avatarDataUrl: avatarDataUrl)
            await store.setWelcomeProfileCompleted(true)
            profileDisplayName = dn
            profileAvatar = avatarDataUrl
            sessionUnlocked = true
            pendingRelayProfileSetup = false
            phase = .chats
            await enterMessenger()
        } catch let e as RelayClientError {
            if case .sessionRevoked = e {
                await handleSessionRevokedFromRelay()
            } else {
                banner = e.localizedDescription
            }
        } catch {
            banner = error.localizedDescription
        }
    }

    func completePassphraseOnboarding(
        displayName: String,
        avatarDataUrl: String?
    ) async {
        banner = nil
        let dn = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        if dn.isEmpty {
            banner = L("vm_error_display_name_required")
            return
        }
        guard let token = await store.authToken(), !token.isEmpty else {
            banner = L("vm_error_not_signed_in")
            return
        }
        busy = true
        defer { busy = false }
        do {
            let urls = await orderedRelayBaseURLsFromStore()
            _ = try await withRelayFallback(ordered: urls) { base in
                try await self.relay.postProfile(baseURL: base, token: token, displayName: dn, avatarDataUrl: avatarDataUrl)
                return true
            }
            await store.saveProfile(displayName: dn, avatarDataUrl: avatarDataUrl)
            await store.setWelcomeProfileCompleted(true)
            profileDisplayName = dn
            profileAvatar = avatarDataUrl
            sessionUnlocked = true
            pendingRelayProfileSetup = false
            phase = .chats
            await enterMessenger()
        } catch let e as RelayClientError {
            if case .sessionRevoked = e {
                await handleSessionRevokedFromRelay()
            } else {
                banner = e.localizedDescription
            }
        } catch {
            banner = error.localizedDescription
        }
    }

    func verifyUnlock(username: String, password: String) async {
        banner = nil
        guard let creds = await localAccount.loadCredentials() else {
            banner = L("vm_error_no_local_account")
            return
        }
        let inputUser = LocalAccountValidation.normalizeUsername(username)
        guard inputUser == creds.username else {
            banner = L("vm_unlock_username_mismatch")
            return
        }
        busy = true
        defer { busy = false }
        let saltHex = creds.saltHex
        let hashHex = creds.hashHex
        let pw = password
        let ok: Bool
        do {
            ok = try await Task.detached {
                try PasswordHasher.verify(password: pw, saltHex: saltHex, expectedHashHex: hashHex)
            }.value
        } catch let e as PasswordHasherError {
            banner = e.localizedDescription
            return
        } catch {
            banner = error.localizedDescription
            return
        }
        if ok {
            sessionUnlocked = true
            phase = .chats
            await resumeSession(silentFailure: true, avoidRouting: true)
            await enterMessenger()
        } else {
            banner = L("vm_unlock_wrong_password")
        }
    }

    func signOut() {
        Task {
            threadCatchUpTask?.cancel()
            threadCatchUpTask = nil
            stopMessageSyncPoll()
            stopRelayDirectoryRefreshSchedule()
            stopReachabilityTelemetrySchedule()
            await unregisterApnsFromRelayIfNeeded()
            await store.signOut()
            sessionUnlocked = false
            pendingRelayProfileSetup = false
            needsFeralRelaySignupSetup = false
            await MasterKeyStore.shared.lock()
            if let id = await store.loadIdentity() {
                myFingerprintHex = id.fingerprintHex
            } else {
                myFingerprintHex = ""
            }
            chatThreads = []
            threadMessages = []
            channels = []
            relayPeerFingerprints = []
            selectedThreadId = nil
            apnsRelayRegistrationError = nil
            phase = .login
        }
    }

    // MARK: - Feral PIN flows

    func clearFeralPinError() {
        feralPinError = nil
    }

    /// Lock-on-background for feral. Wired to scenePhase in `ContentView`.
    func lockFeralIfNeeded() async {
        guard ThreatModeSettings.shared.mode == .feral else { return }
        // Don't drop the key while a LiveKit call is in progress (suspended timer per plan).
        if activeLiveKitCall != nil { return }
        guard await MasterKeyStore.shared.isUnlocked else { return }
        await MasterKeyStore.shared.lock()
        // Stop background work that would touch the now-locked DB / network.
        threadCatchUpTask?.cancel()
        threadCatchUpTask = nil
        stopMessageSyncPoll()
        stopRelayDirectoryRefreshSchedule()
        stopReachabilityTelemetrySchedule()
        /*
         * Always surface the PIN screen after dropping the Master Key, unless we're already on
         * a pre-auth screen that doesn't depend on the key (.bootstrapping / .login /
         * .feralRelaySignup / .feralPin). Otherwise the user can see a stale UI screen with
         * the key dropped from RAM but no clear path to re-unlock.
         */
        switch phase {
        case .bootstrapping, .login, .feralRelaySignup, .feralPin:
            break
        case .onboarding, .chats:
            phase = .feralPin
        }
    }

    /// Called from `FeralRelaySignupView` after user enters Unlock + Red codes.
    func submitFeralRelaySignup(unlock: String, unlockConfirm: String, red: String, redConfirm: String) async {
        feralPinError = nil
        let unlockOk = unlock.range(of: "^[0-9]{4,10}$", options: .regularExpression) != nil
        let redOk = red.range(of: "^[0-9]{4,10}$", options: .regularExpression) != nil
        guard unlockOk, redOk else {
            feralPinError = L("feral_err_invalid_length")
            return
        }
        guard unlock == unlockConfirm, red == redConfirm else {
            feralPinError = L("feral_err_codes_mismatch")
            return
        }
        guard unlock != red else {
            feralPinError = L("feral_err_same_codes")
            return
        }
        busy = true
        defer { busy = false }
        do {
            _ = try await MasterKeyStore.shared.setupFeral(unlockCode: unlock, redCode: red)
            ThreatModeSettings.shared.mode = .feral
            chatStore.close()
            await Self.purgeFreshSignupResidualPlaintext(rootDir: AppPaths.supportDirectory)
            // Sidecar stores were constructed at init() with `enc: nil` (boot was housecat).
            // Repoint them at the now-active per-purpose EFS / SQLCipher passphrase before
            // re-saving secrets so identity-secrets, etc. land in encrypted form.
            await rebindStoresForActiveMode()
            if let id = await store.loadIdentity() {
                await store.saveIdentity(id)
            }
            if let tok = await store.authToken(), !tok.isEmpty {
                await store.saveAuthToken(tok)
            }
            if let creds = await localAccount.loadCredentials() {
                await localAccount.saveCredentials(
                    username: creds.username,
                    saltHex: creds.saltHex,
                    hashHex: creds.hashHex
                )
            }
            // Drop key from RAM and require PIN unlock to confirm the user remembers it.
            await MasterKeyStore.shared.lock()
            needsFeralRelaySignupSetup = false
            phase = .feralPin
        } catch {
            feralPinError = L("feral_err_setup_failed")
        }
    }

    /// Called from `FeralPinView`. Routes to the next phase on success and silently wipes on Red Code.
    func submitFeralPin(_ code: String) async {
        feralPinError = nil
        guard code.range(of: "^[0-9]{4,10}$", options: .regularExpression) != nil else {
            feralPinError = L("feral_err_invalid_length")
            return
        }
        busy = true
        defer { busy = false }
        switch await MasterKeyStore.shared.verifyPin(code) {
        case .unlockOk:
            await routeAfterFeralPinSuccess()
        case .redTriggered:
            await silentRedCodeWipe()
        case .reject:
            feralPinError = L("feral_err_wrong_code")
        }
    }

    private func routeAfterFeralPinSuccess() async {
        feralPendingPushSurface = nil
        // After PIN unlock the master key is in RAM. The sidecar stores were constructed at
        // init() time with `enc: nil` (boot key was unavailable while feral was locked) and
        // ChatSqliteStore was opened plaintext. Re-point them at the now-active per-purpose
        // EFS / SQLCipher passphrase before bootstrap reads any persisted state.
        await rebindStoresForActiveMode()
        await bootstrap()
    }

    private func silentRedCodeWipe() async {
        // Same animation timing as a successful unlock — see plan "Wipe semantics".
        threadCatchUpTask?.cancel()
        threadCatchUpTask = nil
        stopMessageSyncPoll()
        stopRelayDirectoryRefreshSchedule()
        let extras: [URL] = [
            "chat.sqlite3", "chat.sqlite3-wal", "chat.sqlite3-shm",
            "state.json", "group-names.json", "left-groups.json",
            "peer-display.json", "read-receipts.json", "last-seen-threads.json",
            "dm-chat-backgrounds.json", "call-log.json",
            "read-receipt-outbound-ack.json", "relay-history-cursor.json",
            "attachments",
            /*
             * AES-GCM-wrapped sidecars (`.fmenc`). The wrap key is destroyed by
             * `MasterKeyStore.wipeRedCode` so the ciphertext is unrecoverable, but its lingering
             * presence is metadata that "this device had a session" — wipe explicitly. Parity
             * with Android Red Code extras.
             */
            "identity-secrets.fmenc",
            "local-account-secrets.fmenc",
        ].map { AppPaths.supportDirectory.appendingPathComponent($0) }
        await MasterKeyStore.shared.wipeRedCode(extraFiles: extras)
        await store.clearAll()
        await localAccount.clear()
        ThreatModeSettings.shared.clear()
        sessionUnlocked = false
        pendingRelayProfileSetup = false
        needsFeralRelaySignupSetup = false
        chatThreads = []
        threadMessages = []
        channels = []
        peerNames = [:]
        peerAvatars = [:]
        relayPeerFingerprints = []
        selectedThreadId = nil
        myFingerprintHex = ""
        profileDisplayName = ""
        profileAvatar = nil
        apnsRelayRegistrationError = nil
        syncError = nil
        phase = .login
    }

    func clearLocalData() {
        Task {
            threadCatchUpTask?.cancel()
            threadCatchUpTask = nil
            stopMessageSyncPoll()
            stopRelayDirectoryRefreshSchedule()
            await unregisterApnsFromRelayIfNeeded()
            // Keep relay URLs for same-passphrase re-login, but do not keep them in plaintext.
            if let id = await store.loadIdentity() {
                let primary = await store.loadRelayURL()
                let fallbacks = await store.loadRelayFallbackURLs()
                await store.saveEncryptedRelayDirectoryV1(
                    secretKeyBase64: id.secretKeyBase64,
                    primary: primary,
                    fallbacks: fallbacks
                )
                await store.clearRelayDirectoryPlaintext()
            }
            await localAccount.clear()
            await store.clearAll()
            try? FileManager.default.removeItem(at: rootDir)
            _ = try? FileManager.default.createDirectory(at: rootDir, withIntermediateDirectories: true)
            await engine.reloadFromDisk()
            pendingRelayProfileSetup = false
            if let id = await store.loadIdentity() {
                myFingerprintHex = id.fingerprintHex
                phase = .login
            } else {
                myFingerprintHex = ""
                phase = .login
            }
            chatThreads = []
            threadMessages = []
            channels = []
            selectedThreadId = nil
            peerNames = [:]
            peerAvatars = [:]
            relayPeerFingerprints = []
            apnsRelayRegistrationError = nil
            sessionUnlocked = false
            banner = nil
            statusLine = nil
        }
    }

    func selectThread(_ id: String?) {
        // Re-selecting the same thread: keep messages if we already have them; otherwise reload (e.g. list remount).
        if id == selectedThreadId {
            if threadMessages.isEmpty, id != nil {
                Task { await loadInitialThreadPage() }
            }
            return
        }
        threadCatchUpTask?.cancel()
        threadCatchUpTask = nil
        selectedThreadId = id
        selectedThreadBackgroundDataUrl = nil
        threadMessages = []
        threadOldestLoadedAt = nil
        threadHasMoreHistory = false
        threadLoadingOlder = false
    }

    private func applyLoadedThreadPage(threadId: String, page: [UiMessage], limit: Int) {
        guard selectedThreadId == threadId else { return }
        threadMessages = page.sorted { $0.at < $1.at }.map { var m = $0; m.pendingRelayDelivery = false; return m }
        threadOldestLoadedAt = threadMessages.first?.at
        threadHasMoreHistory = page.count >= limit

        // Mark thread as seen at the newest loaded message.
        let latestAt = threadMessages.last?.at ?? 0
        if latestAt > 0 {
            let prev = lastSeenAtByThread[threadId] ?? 0
            if latestAt > prev {
                lastSeenAtByThread[threadId] = latestAt
                lastSeenThreadsStore.save(lastSeenAtByThread)
            }
        }
    }

    /// Shows the latest page from SQLite immediately, then `/peers` + `/sync` in the background (does not block on network).
    func loadInitialThreadPage() async {
        guard !threatTransitionBusy else { return }
        guard let id = await store.loadIdentity(),
              let tid = selectedThreadId
        else { return }
        syncError = nil
        let diskPeers = await diskLoader.loadPeerDisplay()
        peerNames = diskPeers.names
        peerAvatars = diskPeers.avatars

        let page = await diskLoader.loadThreadPage(
            identityFingerprint: id.fingerprintHex,
            threadId: tid,
            beforeAtMs: nil,
            limit: 50
        )
        applyLoadedThreadPage(threadId: tid, page: page, limit: 50)

        await refreshSelectedThreadBackground(threadId: tid)

        threadCatchUpTask?.cancel()
        threadCatchUpTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.runThreadCatchUp(savedThreadId: tid, identity: id)
        }
    }

    func setDmChatBackground(threadId: String, dataUrl: String?) {
        let tid = threadId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard tid.hasPrefix("dm:") else { return }
        var map = dmChatBackgroundsStore.load()
        if let s = dataUrl?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
            if s.count > 3_500_000 {
                syncError = L("vm_dm_bg_too_large")
                return
            }
            map[tid] = s
        } else {
            map.removeValue(forKey: tid)
        }
        dmChatBackgroundsStore.save(map)
        if selectedThreadId == tid {
            selectedThreadBackgroundDataUrl = map[tid]
        }
    }

    func setGroupChatBackground(channelId: String, jpegBytes: Data) async {
        guard let id = await store.loadIdentity(),
              let token = await store.authToken(), !token.isEmpty
        else { return }
        let cid = channelId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cid.isEmpty, !cid.hasPrefix("dm:") else { return }
        guard let ch = await engine.getChannel(id: cid) else { return }
        guard let owner = ch.ownerFingerprint, !owner.isEmpty, owner == id.fingerprintHex else {
            syncError = L("vm_group_bg_owner_only")
            return
        }
        guard WirePayloadLimits.remoteAttachmentsSupported else {
            syncError = L("vm_group_bg_remote_unsupported")
            return
        }
        if jpegBytes.count > WirePayloadLimits.maxAttachmentDecodedBytes {
            syncError = LF(
                "vm_image_too_large_mib_fmt",
                String(WirePayloadLimits.maxAttachmentDecodedBytes / (1024 * 1024))
            )
            return
        }
        let recipients = ch.memberFingerprints.filter { $0 != id.fingerprintHex }
        guard !recipients.isEmpty else {
            syncError = L("vm_group_bg_no_others")
            return
        }
        do {
            let symKey = try await engine.attachmentRandomSymmetricKey()
            let cipherBlob = try await engine.attachmentEncryptEnvelope(plain: jpegBytes, symmetricKey32: symKey)
            if cipherBlob.count > WirePayloadLimits.maxRelayAttachmentBodyBytes {
                syncError = L("vm_encrypted_image_relay_limit")
                return
            }
            let remoteId = try await reserveAttachmentWithRelayFallback(token: token, recipients: recipients)
            try await uploadAttachmentWithRelayFallback(token: token, attachmentId: remoteId, ciphertext: cipherBlob)
            let logicalId = UUID().uuidString
            let memberFps = Array(Set([id.fingerprintHex] + ch.memberFingerprints))
            let groupLabel = resolveOutgoingGroupLabel(payloadChannelName: ch.name, channel: ch)
            for recipient in recipients {
                let wrap = try await engine.attachmentSealSymmetricKey(
                    identity: id,
                    peerFingerprint: recipient,
                    attachmentRef: remoteId,
                    symmetricKey32: symKey
                )
                let plain = encodeGctlChatBackgroundRemote(channelId: cid, mime: "image/jpeg", relayRef: remoteId, wrapKeyB64: wrap)
                let env = try await engine.encryptWithId(
                    identity: id,
                    plain: plain,
                    recipientFingerprint: recipient,
                    envelopeId: logicalId,
                    channelId: ch.id,
                    channelName: groupLabel,
                    channelMemberFingerprints: memberFps,
                    channelOwnerFingerprint: owner
                )
                try await ingestWithRelayFallback(token: token, envelope: env)
            }
            let wrapSelf = try await engine.attachmentSealSymmetricKey(
                identity: id,
                peerFingerprint: id.fingerprintHex,
                attachmentRef: remoteId,
                symmetricKey32: symKey
            )
            var localCopy = ch
            localCopy.chatBackgroundRemote = ChatBackgroundRemote(mime: "image/jpeg", relayRef: remoteId, wrapKeyB64: wrapSelf)
            localCopy.chatBackgroundRemotePresent = true
            await engine.upsertChannel(localCopy)
            if selectedThreadId == cid {
                selectedThreadBackgroundDataUrl = "data:image/jpeg;base64,\(jpegBytes.base64EncodedString())"
            }
        } catch {
            syncError = error.localizedDescription
        }
    }

    func clearGroupChatBackground(channelId: String) async {
        guard let id = await store.loadIdentity(),
              let token = await store.authToken(), !token.isEmpty
        else { return }
        let cid = channelId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cid.isEmpty, !cid.hasPrefix("dm:") else { return }
        guard let ch = await engine.getChannel(id: cid) else { return }
        guard let owner = ch.ownerFingerprint, !owner.isEmpty, owner == id.fingerprintHex else {
            syncError = L("vm_group_bg_clear_owner_only")
            return
        }
        let recipients = ch.memberFingerprints.filter { $0 != id.fingerprintHex }
        do {
            let logicalId = UUID().uuidString
            let memberFps = Array(Set([id.fingerprintHex] + ch.memberFingerprints))
            let groupLabel = resolveOutgoingGroupLabel(payloadChannelName: ch.name, channel: ch)
            let plain = encodeGctlChatBackgroundClear(channelId: cid)
            for recipient in recipients {
                let env = try await engine.encryptWithId(
                    identity: id,
                    plain: plain,
                    recipientFingerprint: recipient,
                    envelopeId: logicalId,
                    channelId: ch.id,
                    channelName: groupLabel,
                    channelMemberFingerprints: memberFps,
                    channelOwnerFingerprint: owner
                )
                try await ingestWithRelayFallback(token: token, envelope: env)
            }
            var localCopy = ch
            localCopy.chatBackgroundRemote = nil
            localCopy.chatBackgroundRemotePresent = true
            await engine.upsertChannel(localCopy)
            if selectedThreadId == cid {
                selectedThreadBackgroundDataUrl = nil
            }
        } catch {
            syncError = error.localizedDescription
        }
    }

    private func refreshSelectedThreadBackground(threadId: String) async {
        let tid = threadId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !tid.isEmpty else { return }
        if tid.hasPrefix("dm:") {
            let map = dmChatBackgroundsStore.load()
            if selectedThreadId == tid {
                selectedThreadBackgroundDataUrl = map[tid]
            }
            return
        }
        guard let id = await store.loadIdentity(),
              let token = await store.authToken(), !token.isEmpty
        else { return }
        guard let ch = await engine.getChannel(id: tid),
              let bg = ch.chatBackgroundRemote,
              let ownerFp = ch.ownerFingerprint, !ownerFp.isEmpty
        else {
            if selectedThreadId == tid { selectedThreadBackgroundDataUrl = nil }
            return
        }
        guard WirePayloadLimits.remoteAttachmentsSupported else { return }
        do {
            let blob = try await downloadAttachmentWithRelayFallback(token: token, attachmentId: bg.relayRef)
            let sym = try await engine.attachmentOpenSymmetricKey(
                identity: id,
                senderFingerprint: ownerFp,
                attachmentRef: bg.relayRef,
                wrapKeyB64: bg.wrapKeyB64
            )
            let plain = try await engine.attachmentDecryptEnvelope(blob: blob, symmetricKey32: sym)
            let dataUrl = "data:\(bg.mime);base64,\(plain.base64EncodedString())"
            if selectedThreadId == tid {
                selectedThreadBackgroundDataUrl = dataUrl
            }
        } catch {
            if selectedThreadId == tid {
                selectedThreadBackgroundDataUrl = nil
            }
        }
    }

    /// For DMs: after opening a thread, send a best-effort "read up to" marker to the peer.
    func sendReadReceiptForOpenThread() async {
        guard let id = await store.loadIdentity(),
              let token = await store.authToken(), !token.isEmpty,
              let tid = selectedThreadId
        else { return }
        guard tid.hasPrefix("dm:") else { return }
        let peer = String(tid.dropFirst(3))
        guard !peer.isEmpty else { return }
        // Only acknowledge messages from the peer.
        guard let lastInbound = threadMessages.last(where: { $0.sender != id.fingerprintHex }) else { return }
        let peerMsgId = lastInbound.id
        if outboundReadAckPeerMessageIdByThread[tid] == peerMsgId { return }
        let logicalId = UUID().uuidString
        let plain = encodeReadReceiptPayload(channelId: tid, messageId: peerMsgId, atMs: lastInbound.at)
        do {
            let env = try await engine.encryptDm(
                identity: id,
                plain: plain,
                peerFingerprint: peer,
                envelopeId: logicalId,
                dmChannelId: directMessageChannelId(peerFingerprint: peer)
            )
            try await ingestReadReceiptWithRelayFallback(token: token, envelope: env)
            outboundReadAckPeerMessageIdByThread[tid] = peerMsgId
            outboundReadReceiptAckStore.save(outboundReadAckPeerMessageIdByThread)
        } catch {
            // Best-effort: ignore failures (offline / relay down / missing session).
        }
    }

    private func runThreadCatchUp(savedThreadId: String, identity: DeviceIdentity) async {
        guard selectedThreadId == savedThreadId else { return }
        guard let token = await store.authToken(), !token.isEmpty else { return }
        await discoverPeers(token: token, id: identity)
        guard selectedThreadId == savedThreadId else { return }
        await syncMessages(silentPoll: true)
        guard selectedThreadId == savedThreadId else { return }
        let rows = chatStore.loadPage(
            identityFingerprint: identity.fingerprintHex,
            threadId: savedThreadId,
            beforeAtMs: nil,
            limit: 50
        )
        let decoded = rows.compactMap { UiMessageCodec.fromDict($0) }
        let page = decoded.sorted { $0.at < $1.at }.map { var m = $0; m.pendingRelayDelivery = false; return m }
        threadMessages = mergeChatMessages(prev: threadMessages, incoming: page)
        threadOldestLoadedAt = threadMessages.first?.at
        threadHasMoreHistory = rows.count >= 50
        let refreshed = peerDisplayStore.load()
        peerNames = refreshed.names
        peerAvatars = refreshed.avatars
        groupAvatars = groupAvatarsStore.load()
    }

    func loadMoreThreadHistory() async {
        guard !threatTransitionBusy else { return }
        guard threadHasMoreHistory, !threadLoadingOlder else { return }
        guard let id = await store.loadIdentity(),
              let tid = selectedThreadId
        else { return }
        threadLoadingOlder = true
        defer { threadLoadingOlder = false }
        let before = threadOldestLoadedAt
        let decoded = await diskLoader.loadThreadPage(
            identityFingerprint: id.fingerprintHex,
            threadId: tid,
            beforeAtMs: before,
            limit: 50
        )
        guard selectedThreadId == tid else { return }
        if decoded.isEmpty {
            threadHasMoreHistory = false
            return
        }
        threadMessages = mergeChatMessages(prev: threadMessages, incoming: decoded)
        threadOldestLoadedAt = threadMessages.first?.at
        if decoded.count < 50 { threadHasMoreHistory = false }
    }

    /// Background actor to keep disk/SQLite reads off the main actor.
    private actor DiskLoader {
        private let chatStore: ChatSqliteStore
        private let peerDisplayStore: PeerDisplayStore
        private let attachmentStore: AttachmentFileSystemStore

        init(chatStore: ChatSqliteStore, peerDisplayStore: PeerDisplayStore, attachmentStore: AttachmentFileSystemStore) {
            self.chatStore = chatStore
            self.peerDisplayStore = peerDisplayStore
            self.attachmentStore = attachmentStore
        }

        func loadPeerDisplay() -> PeerDisplayCache {
            peerDisplayStore.load()
        }

        func savePeerDisplay(_ cache: PeerDisplayCache) {
            peerDisplayStore.save(cache)
        }

        func loadThreadPage(
            identityFingerprint: String,
            threadId: String,
            beforeAtMs: Int64?,
            limit: Int
        ) -> [UiMessage] {
            let rows = chatStore.loadPage(
                identityFingerprint: identityFingerprint,
                threadId: threadId,
                beforeAtMs: beforeAtMs,
                limit: limit
            )
            return rows.compactMap { UiMessageCodec.fromDict($0) }.map { restoreAttachment($0) }
        }

        func listThreads(identityFingerprint: String, limit: Int) -> [ChatThreadSummary] {
            chatStore.listThreads(identityFingerprint: identityFingerprint, limit: limit)
        }

        func hasAnyMessages(identityFingerprint: String) -> Bool {
            chatStore.hasAnyMessages(identityFingerprint: identityFingerprint)
        }

        func pruneAndListThreads(identityFingerprint: String, retentionDays: Int, listLimit: Int) -> [ChatThreadSummary] {
            chatStore.pruneIfDue(identityFingerprint: identityFingerprint, retentionDays: retentionDays)
            return chatStore.listThreads(identityFingerprint: identityFingerprint, limit: listLimit)
        }

        func persistThreadAndListThreads(
            identityFingerprint: String,
            messages: [UiMessage],
            retentionDays: Int,
            listLimit: Int
        ) -> [ChatThreadSummary] {
            let offloaded = messages.map { offloadAttachment($0) }
            let threadMessages = offloaded.map { UiMessageCodec.toDict($0) }
            chatStore.upsert(identityFingerprint: identityFingerprint, messages: threadMessages)
            chatStore.pruneIfDue(identityFingerprint: identityFingerprint, retentionDays: retentionDays)
            return chatStore.listThreads(identityFingerprint: identityFingerprint, limit: listLimit)
        }

        func persistIncomingSyncBatch(identityFingerprint: String, incoming: [UiMessage]) {
            // Keep history persistence fast, but don't persist reaction-carrier envelopes as standalone rows:
            // they must be merged onto the target message's `reactions` map or they'll re-render as empty bubbles.
            let offloaded = incoming.map { offloadAttachment($0) }
            let nonReaction = offloaded.filter { $0.reactionEvent == nil }
            let reaction = offloaded.compactMap { m -> (threadId: String, sender: String, ev: ReactionEventUi)? in
                guard let ev = m.reactionEvent else { return nil }
                return (m.channelId, m.sender, ev)
            }

            if !nonReaction.isEmpty {
                let dicts = nonReaction.map { UiMessageCodec.toDict($0) }
                chatStore.upsert(identityFingerprint: identityFingerprint, messages: dicts)
            }

            guard !reaction.isEmpty else { return }

            func applyReactionDict(
                _ base: [String: Any],
                emoji: String,
                senderFp: String,
                remove: Bool
            ) -> [String: Any] {
                var out = base
                var ro = (out["reactions"] as? [String: Any]) ?? [:]
                let prev = (ro[emoji] as? [String]) ?? []
                var set = Set(prev)
                if remove { set.remove(senderFp) } else { set.insert(senderFp) }
                if set.isEmpty {
                    ro.removeValue(forKey: emoji)
                } else {
                    ro[emoji] = Array(set)
                }
                if ro.isEmpty {
                    out.removeValue(forKey: "reactions")
                } else {
                    out["reactions"] = ro
                }
                return out
            }

            // Apply reaction envelopes after non-reaction rows so targets written in the same batch are visible.
            var updatedTargets: [[String: Any]] = []
            updatedTargets.reserveCapacity(reaction.count)
            for r in reaction {
                let targetId = r.ev.targetId.trimmingCharacters(in: .whitespacesAndNewlines)
                let emoji = r.ev.emoji.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !targetId.isEmpty, !emoji.isEmpty else { continue }
                guard let target = chatStore.getMessageById(identityFingerprint: identityFingerprint, messageId: targetId) else {
                    continue
                }
                let next = applyReactionDict(target, emoji: emoji, senderFp: r.sender, remove: r.ev.remove == true)
                updatedTargets.append(next)
            }
            if !updatedTargets.isEmpty {
                chatStore.upsert(identityFingerprint: identityFingerprint, messages: updatedTargets)
            }
        }

        func deleteThread(identityFingerprint: String, threadId: String) {
            // Delete all attachments for messages in this thread
            let msgs = chatStore.loadEntireThread(identityFingerprint: identityFingerprint, threadId: threadId)
            for m in msgs {
                if let mid = m["id"] as? String,
                   let att = m["attachment"] as? [String: Any],
                   (att["dataUrl"] as? String)?.hasPrefix("local://") == true {
                    attachmentStore.delete(messageId: mid)
                }
            }
            chatStore.deleteThread(identityFingerprint: identityFingerprint, threadId: threadId)
        }

        private func offloadAttachment(_ message: UiMessage) -> UiMessage {
            guard let att = message.attachment else { return message }
            if att.dataUrl.hasPrefix("local://") { return message }
            let prefix = "data:\(att.mime);base64,"
            guard att.dataUrl.hasPrefix(prefix) else { return message }
            let base64 = String(att.dataUrl.dropFirst(prefix.count))
            guard let data = Data(base64Encoded: base64) else { return message }
            do {
                try attachmentStore.save(messageId: message.id, data: data)
                var copy = message
                copy.attachment = AttachmentUi(mime: att.mime, dataUrl: "local://\(message.id)", name: att.name)
                return copy
            } catch {
                #if DEBUG
                print("Failed to offload attachment for \(message.id): \(error)")
                #endif
                return message
            }
        }

        private func restoreAttachment(_ message: UiMessage) -> UiMessage {
            guard let att = message.attachment else { return message }
            guard att.dataUrl == "local://\(message.id)" else { return message }
            if let data = attachmentStore.load(messageId: message.id) {
                let base64 = data.base64EncodedString()
                var copy = message
                copy.attachment = AttachmentUi(mime: att.mime, dataUrl: "data:\(att.mime);base64,\(base64)", name: att.name)
                return copy
            }
            return message
        }
    }

    func openDm(peerFingerprint: String) {
        selectThread(directMessageChannelId(peerFingerprint: peerFingerprint))
        showChatList = false
    }

    func sendDraft(_ text: String) async {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        guard let id = await store.loadIdentity(),
              let token = await store.authToken(), !token.isEmpty,
              let thread = selectedThreadId
        else { return }
        let logicalId = UUID().uuidString
        let at = Int64(Date().timeIntervalSince1970 * 1000)
        let channelNameRow = thread.hasPrefix("dm:") ? nil : channels.first { $0.id == thread }?.name
        let optimistic = UiMessage(
            id: logicalId,
            channelId: thread,
            sender: id.fingerprintHex,
            text: t,
            at: at,
            channelName: channelNameRow,
            reactionEvent: nil,
            systemEvent: nil,
            attachment: nil,
            reactions: [:],
            pendingRelayDelivery: true
        )
        threadMessages = mergeChatMessages(prev: threadMessages, incoming: [optimistic])
        await persistMessages()
        await Task.yield()

        let plain = encodeTextPayload(t)
        do {
            if thread.hasPrefix("dm:") {
                let peer = String(thread.dropFirst(3))
                let env = try await engine.encryptDm(
                    identity: id,
                    plain: plain,
                    peerFingerprint: peer,
                    envelopeId: logicalId,
                    dmChannelId: directMessageChannelId(peerFingerprint: peer)
                )
                try await ingestWithRelayFallback(token: token, envelope: env)
            } else {
                guard let ch = await engine.getChannel(id: thread) else {
                    removeOutgoingMessage(id: logicalId)
                    await persistMessages()
                    syncError = L("vm_err_unknown_channel")
                    return
                }
                let groupLabel = resolveOutgoingGroupLabel(payloadChannelName: nil, channel: ch)
                let selfFp = id.fingerprintHex
                let recipients = ch.memberFingerprints.filter { $0 != selfFp }
                guard !recipients.isEmpty else {
                    removeOutgoingMessage(id: logicalId)
                    await persistMessages()
                    syncError = L("vm_err_no_recipients")
                    return
                }
                let memberFps = Array(Set([selfFp] + ch.memberFingerprints))
                var sentCount = 0
                var failedCount = 0
                for recipient in recipients {
                    do {
                        let env = try await engine.encryptWithId(
                            identity: id,
                            plain: plain,
                            recipientFingerprint: recipient,
                            envelopeId: logicalId,
                            channelId: ch.id,
                            channelName: groupLabel,
                            channelMemberFingerprints: memberFps,
                            channelOwnerFingerprint: ch.ownerFingerprint
                        )
                        try await ingestWithRelayFallback(token: token, envelope: env)
                        sentCount += 1
                    } catch {
                        failedCount += 1
                        continue
                    }
                }
                if sentCount == 0 {
                    removeOutgoingMessage(id: logicalId)
                    await persistMessages()
                    syncError = L("vm_err_group_send_none")
                    return
                }
                if failedCount > 0 {
                    syncError = LF("vm_warn_partial_group_send_fmt", String(sentCount), String(recipients.count))
                }
                var gn = groupNamesStore.load()
                gn[ch.id] = String(groupLabel.prefix(60))
                groupNamesStore.save(gn)
                var copyCh = ch
                copyCh.name = String(groupLabel.prefix(60))
                await engine.upsertChannel(copyCh)
            }
            markMessageRelayDelivered(id: logicalId)
            await persistMessages()
            await refreshChannelList()
        } catch let e as RelayClientError {
            removeOutgoingMessage(id: logicalId)
            await persistMessages()
            if case .sessionRevoked = e {
                await handleSessionRevokedFromRelay()
            } else {
                syncError = e.localizedDescription
            }
        } catch {
            removeOutgoingMessage(id: logicalId)
            await persistMessages()
            syncError = error.localizedDescription
        }
    }

    // MARK: - LiveKit calls

    private func callerLabel(forFingerprint fp: String) -> String {
        let n = peerNames[fp]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !n.isEmpty { return n }
        let t = fp.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.count > 10 { return String(t.prefix(10)) + "…" }
        return t.isEmpty ? L("contact_fallback") : t
    }

    // MARK: - Call log

    private func reloadCallLog() {
        guard !myFingerprintHex.isEmpty else {
            callLog = []
            return
        }
        callLog = callLogStore.load(identityFingerprint: myFingerprintHex)
    }

    private func callIdsEqualNormalized(_ a: String, _ b: String) -> Bool {
        callIdsMatch(a, b)
    }

    private func recordCallLogStarted(
        callId: String,
        channelId: String,
        peerFingerprint: String,
        direction: String,
        media: String
    ) {
        let owner = myFingerprintHex
        guard !owner.isEmpty, !callId.isEmpty, !channelId.isEmpty else { return }
        var list = callLogStore.load(identityFingerprint: owner)
        list.removeAll { callIdsEqualNormalized($0.callId, callId) }
        list.append(
            CallLogEntry(
                callId: callId,
                channelId: channelId,
                peerFingerprint: peerFingerprint,
                direction: direction,
                media: media,
                startedAtMs: Int64(Date().timeIntervalSince1970 * 1000),
                endedAtMs: nil,
                missed: false
            )
        )
        callLogStore.save(identityFingerprint: owner, entries: list)
        callLog = list.sorted { $0.startedAtMs > $1.startedAtMs }
    }

    private func recordCallLogEnded(callId: String) {
        let owner = myFingerprintHex
        guard !owner.isEmpty, !callId.isEmpty else { return }
        var list = callLogStore.load(identityFingerprint: owner)
        guard let idx = list.firstIndex(where: { callIdsEqualNormalized($0.callId, callId) }) else { return }
        if list[idx].endedAtMs != nil { return }
        list[idx].endedAtMs = Int64(Date().timeIntervalSince1970 * 1000)
        callLogStore.save(identityFingerprint: owner, entries: list)
        callLog = list.sorted { $0.startedAtMs > $1.startedAtMs }
    }

    private func recordCallLogMissed(
        callId: String,
        channelId: String,
        peerFingerprint: String,
        media: String
    ) {
        let owner = myFingerprintHex
        guard !owner.isEmpty, !callId.isEmpty, !channelId.isEmpty else { return }
        var list = callLogStore.load(identityFingerprint: owner)
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        if let idx = list.firstIndex(where: { callIdsEqualNormalized($0.callId, callId) }) {
            let e = list[idx]
            list[idx] = CallLogEntry(
                callId: e.callId,
                channelId: e.channelId,
                peerFingerprint: e.peerFingerprint.isEmpty ? peerFingerprint : e.peerFingerprint,
                direction: e.direction,
                media: e.media.isEmpty ? media : e.media,
                startedAtMs: e.startedAtMs,
                endedAtMs: e.endedAtMs ?? now,
                missed: e.endedAtMs == nil && e.direction == "in"
            )
        } else {
            list.append(
                CallLogEntry(
                    callId: callId,
                    channelId: channelId,
                    peerFingerprint: peerFingerprint,
                    direction: "in",
                    media: media,
                    startedAtMs: now,
                    endedAtMs: now,
                    missed: true
                )
            )
        }
        callLogStore.save(identityFingerprint: owner, entries: list)
        callLog = list.sorted { $0.startedAtMs > $1.startedAtMs }
    }

    private func recordLegacyCallInviteFromHistory(
        call: WireCall,
        env: SessionEnvelope,
        localChannelId: String
    ) {
        let owner = myFingerprintHex
        guard !owner.isEmpty, !call.callId.isEmpty, !localChannelId.isEmpty else { return }
        var list = callLogStore.load(identityFingerprint: owner)
        if list.contains(where: { callIdsEqualNormalized($0.callId, call.callId) }) { return }
        let incoming = env.senderFingerprint != owner
        let peer: String
        if incoming {
            peer = env.senderFingerprint
        } else if !env.recipientFingerprint.isEmpty {
            peer = env.recipientFingerprint
        } else if call.channelId.hasPrefix("dm:") {
            peer = String(call.channelId.dropFirst(3))
        } else {
            peer = ""
        }
        list.append(
            CallLogEntry(
                callId: call.callId,
                channelId: localChannelId,
                peerFingerprint: peer,
                direction: incoming ? "in" : "out",
                media: call.media ?? "audio",
                startedAtMs: env.createdAt,
                endedAtMs: incoming ? env.createdAt : nil,
                missed: incoming
            )
        )
        callLogStore.save(identityFingerprint: owner, entries: list)
        callLog = list.sorted { $0.startedAtMs > $1.startedAtMs }
    }

    /// Redial a previously logged call. Reuses the same channel/media and follows the same flow as
    /// [startOutgoingVoiceCall].
    func redialFromCallLog(_ entry: CallLogEntry) async {
        let ch = entry.channelId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !ch.isEmpty else { return }
        selectThread(ch)
        await startOutgoingVoiceCall(media: entry.media.isEmpty ? "audio" : entry.media)
    }

    private func peerFingerprintForThread(_ threadId: String) -> String {
        if threadId.hasPrefix("dm:") { return String(threadId.dropFirst(3)) }
        let ch = channels.first(where: { $0.id == threadId })
        return ch?.memberFingerprints.first(where: { $0 != myFingerprintHex }) ?? ""
    }

    private func beginActiveLiveKitCall(_ session: ActiveLiveKitSession) {
        activeLiveKitCall = session
        outgoingLiveKitCall = nil
        activeLiveKitCallController = LiveKitCallController(session: session)
        isLiveKitCallScreenPresented = true
    }

    func minimizeActiveLiveKitCall() {
        guard activeLiveKitCall != nil else { return }
        isLiveKitCallScreenPresented = false
    }

    func reopenActiveLiveKitCall() {
        guard activeLiveKitCall != nil else { return }
        isLiveKitCallScreenPresented = true
    }

    private func clearActiveLiveKitCall() async {
        let controller = activeLiveKitCallController
        isLiveKitCallScreenPresented = false
        activeLiveKitCallController = nil
        activeLiveKitCall = nil
        await controller?.disconnect()
    }

    private func handleIncomingCallInvite(_ notice: CallInviteNotice) async {
        // Full `/sync` or history replay after Threat Mode migration can re-deliver old `call:invite`
        // rows; each has a distinct `callId`, so in-memory dedupe alone rings CallKit dozens of times.
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let maxInviteAgeMs: Int64 = 600_000 // 10 minutes — live rings are always fresh; replay is older.
        let age = nowMs - notice.inviteCreatedAtMs
        if age > maxInviteAgeMs { return }
        if isClosedCallId(notice.callId) { return }

        callInviteByCallId[notice.callId] = notice
        incomingCallInviteBanner = notice
        if !reportedCallKitForCallId.contains(notice.callId) {
            reportedCallKitForCallId.insert(notice.callId)
            let callerLabel: String =
                ThreatModeSettings.shared.mode == .feral
                    ? L("feral_incoming_call_label")
                    : callerLabel(forFingerprint: notice.senderFingerprint)
            FamilyMeshCallKitAdapter.shared.reportIncoming(
                callId: notice.callId,
                callerLabel: callerLabel,
                hasVideo: notice.media == "video" || notice.media == "av"
            )
        }
        Task { [weak self] in
            await self?.refreshWirePayloadLimitsFromRelay()
        }
    }

    /// Peer ended or declined the call — disconnect LiveKit and dismiss CallKit without sending another `end`.
    private func handleRemotePeerEndedCall(callId: String) async {
        let normalized = normalizedCallId(callId)
        if acceptingIncomingCallId == normalized {
            acceptingIncomingCallId = nil
        }
        outgoingCallPendingByCallId.removeValue(forKey: normalized)
        if let pending = outgoingLiveKitCall, callIdsMatch(pending.callId, callId) {
            outgoingLiveKitCall = nil
        }
        selectedLiveKitByCallId.removeValue(forKey: normalized)
        let pendingInvite = callInviteByCallId.first { callIdsMatch($0.key, callId) }?.value
        let wasActive = activeLiveKitCall.map { callIdsMatch($0.callId, callId) } ?? false
        if let inv = pendingInvite, !wasActive {
            recordCallLogMissed(
                callId: inv.callId,
                channelId: inv.channelId,
                peerFingerprint: inv.senderFingerprint,
                media: inv.media ?? "audio"
            )
        } else {
            recordCallLogEnded(callId: callId)
        }
        rememberClosedCallId(callId)
        if let active = activeLiveKitCall, callIdsMatch(active.callId, callId) {
            await clearActiveLiveKitCall()
        } else {
            await LiveKitCallSessionBridge.disconnectIfMatching(callId: callId)
        }
        if let inv = incomingCallInviteBanner, callIdsMatch(inv.callId, callId) {
            incomingCallInviteBanner = nil
        }
        for k in callInviteByCallId.keys where callIdsMatch(k, callId) {
            callInviteByCallId.removeValue(forKey: k)
        }
        FamilyMeshCallKitAdapter.shared.endCallUIOnly(callId: callId)
        for k in reportedCallKitForCallId where callIdsMatch(k, callId) {
            reportedCallKitForCallId.remove(k)
        }
        let refreshed = peerDisplayStore.load()
        peerNames = refreshed.names
        peerAvatars = refreshed.avatars
        groupAvatars = groupAvatarsStore.load()
    }

    private func handleIncomingCallAccepted(_ call: WireCall) async {
        let key = normalizedCallId(call.callId)
        guard let selected = call.selectedLiveKit else {
            syncError = L("vm_call_need_livekit")
            return
        }
        if selectedLiveKitByCallId[key] == nil {
            selectedLiveKitByCallId[key] = selected
        }
        guard let pending = outgoingCallPendingByCallId[key] else { return }
        guard let token = await store.authToken(), !token.isEmpty else { return }
        let dn = profileDisplayName.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            let bundle = try await relay.liveKitToken(
                baseURL: selected.relayUrl,
                token: token,
                room: call.callId,
                displayName: dn.isEmpty ? nil : dn
            )
            outgoingCallPendingByCallId.removeValue(forKey: key)
            beginActiveLiveKitCall(ActiveLiveKitSession(
                callId: call.callId,
                channelId: pending.channelId,
                url: bundle.url,
                token: bundle.token,
                iceServersJSON: bundle.iceServersJSON,
                media: pending.media,
                mediaKey: pending.mediaKey
            ))
        } catch let e as RelayClientError {
            if case .sessionRevoked = e {
                await handleSessionRevokedFromRelay()
            } else {
                syncError = e.localizedDescription
            }
        } catch {
            syncError = error.localizedDescription
        }
    }

    private func callIdsMatch(_ a: String, _ b: String) -> Bool {
        let na = a.replacingOccurrences(of: "-", with: "").lowercased()
        let nb = b.replacingOccurrences(of: "-", with: "").lowercased()
        return na == nb
    }

    private func relayId(forRelayURL raw: String) -> String {
        let n = RelayDirectory.normalize(raw)
        if let host = URL(string: n)?.host, !host.isEmpty {
            return String(host.prefix(64))
        }
        return String(n.prefix(64))
    }

    private func latencyBucket(ms: Double) -> String {
        if ms < 100 { return "lt100" }
        if ms < 250 { return "100-250" }
        if ms < 500 { return "250-500" }
        if ms < 1000 { return "500-1000" }
        if ms < 3000 { return "1000-3000" }
        return "gt3000"
    }

    private func callLatencyBucket(ms: Double) -> String {
        switch latencyBucket(ms: ms) {
        case "lt100": return "<100"
        case "1000-3000", "gt3000": return "1000+"
        default: return latencyBucket(ms: ms)
        }
    }

    private func liveKitCandidatesFromKnownRelays(
        token: String,
        forceTelemetry: Bool = false
    ) async -> (candidates: [WireLiveKitCandidate], probeSucceeded: Bool) {
        let urls = await orderedRelayBaseURLsFromStore()
        var out: [WireLiveKitCandidate] = []
        var telemetry: [ReachabilityTelemetryResult] = []
        for base in urls {
            let started = CFAbsoluteTimeGetCurrent()
            let elapsed: () -> Double = { (CFAbsoluteTimeGetCurrent() - started) * 1000 }
            do {
                let cap = try await relay.capabilities(baseURL: base, bearerToken: token)
                let lk = cap.livekitUrl?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                var livekitReachable = false
                var livekitTokenMintable = false
                if !lk.isEmpty {
                    let probeRoom = "probe_\(Int64(Date().timeIntervalSince1970 * 1000))_\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
                    if let probeBundle = try? await relay.liveKitToken(
                        baseURL: base,
                        token: token,
                        room: probeRoom,
                        displayName: "reachability probe"
                    ) {
                        livekitTokenMintable = true
                        livekitReachable = await LiveKitSDKReachability.probe(
                            livekitUrl: probeBundle.url,
                            participantToken: probeBundle.token,
                            iceServersJSON: probeBundle.iceServersJSON
                        )
                    }
                }
                telemetry.append(ReachabilityTelemetryResult(
                    relayId: relayId(forRelayURL: base),
                    relayUrl: RelayDirectory.normalize(base),
                    livekitUrl: lk.isEmpty ? nil : lk,
                    relayReachable: true,
                    livekitReachable: livekitReachable,
                    latencyBucketMs: latencyBucket(ms: elapsed()),
                    failure: !lk.isEmpty && !livekitReachable ? "websocket" : "none"
                ))
                guard !lk.isEmpty, livekitTokenMintable else { continue }
                out.append(WireLiveKitCandidate(
                    relayId: relayId(forRelayURL: base),
                    relayUrl: RelayDirectory.normalize(base),
                    livekitUrl: lk,
                    latencyBucketMs: callLatencyBucket(ms: elapsed())
                ))
            } catch {
                telemetry.append(ReachabilityTelemetryResult(
                    relayId: relayId(forRelayURL: base),
                    relayUrl: RelayDirectory.normalize(base),
                    livekitUrl: nil,
                    relayReachable: false,
                    livekitReachable: false,
                    latencyBucketMs: latencyBucket(ms: elapsed()),
                    failure: "unknown"
                ))
                continue
            }
            if out.count >= 8 { break }
        }
        let now = Date().timeIntervalSince1970
        let probeSucceeded = !telemetry.isEmpty && telemetry.allSatisfy { row in
            row.relayReachable && (row.livekitUrl == nil || row.livekitReachable == true)
        }
        if !telemetry.isEmpty,
           LiveKitReachability.shouldSubmitTelemetry(
               now: now,
               lastSubmittedAt: lastReachabilityTelemetryAt,
               minInterval: reachabilityTelemetryMinInterval,
               force: forceTelemetry
           )
        {
            lastReachabilityTelemetryAt = now
            let mode: String =
                switch ThreatModeSettings.shared.mode {
                case .housecat: "housecat"
                case .indoorOutdoor: "indoorOutdoor"
                case .feral: "feral"
                }
            for base in urls {
                do {
                    try await relay.postReachabilityTelemetry(
                        baseURL: base,
                        token: token,
                        clientPlatform: "iOS",
                        appVersion: AppVersion.fullLabel,
                        threatMode: mode,
                        results: telemetry
                    )
                    break
                } catch {
                    continue
                }
            }
        }
        return (out, probeSucceeded)
    }

    private func selectLiveKitCandidate(from candidates: [WireLiveKitCandidate], token: String) async -> WireLiveKitCandidate? {
        for candidate in candidates {
            do {
                let cap = try await relay.capabilities(baseURL: candidate.relayUrl, bearerToken: token)
                let lk = cap.livekitUrl?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if !lk.isEmpty {
                    let probeRoom = "probe_\(Int64(Date().timeIntervalSince1970 * 1000))_\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
                    let bundle = try await relay.liveKitToken(
                        baseURL: candidate.relayUrl,
                        token: token,
                        room: probeRoom,
                        displayName: "reachability probe"
                    )
                    guard await LiveKitSDKReachability.probe(
                        livekitUrl: bundle.url,
                        participantToken: bundle.token,
                        iceServersJSON: bundle.iceServersJSON
                    ) else {
                        continue
                    }
                    return WireLiveKitCandidate(
                        relayId: candidate.relayId,
                        relayUrl: RelayDirectory.normalize(candidate.relayUrl),
                        livekitUrl: lk,
                        latencyBucketMs: candidate.latencyBucketMs
                    )
                }
            } catch {
                continue
            }
        }
        return nil
    }

    private func normalizedCallId(_ callId: String) -> String {
        callId.replacingOccurrences(of: "-", with: "").lowercased()
    }

    private func rememberClosedCallId(_ callId: String) {
        let normalized = normalizedCallId(callId)
        guard !normalized.isEmpty else { return }
        if closedCallIdSet.insert(normalized).inserted {
            closedCallIds.append(normalized)
        }
        while closedCallIds.count > 256 {
            let old = closedCallIds.removeFirst()
            closedCallIdSet.remove(old)
        }
    }

    private func isClosedCallId(_ callId: String) -> Bool {
        closedCallIdSet.contains(normalizedCallId(callId))
    }

    private func sendCallControl(_ call: WireCall) async throws {
        let plain = try encodeCallPayload(
            op: call.op,
            callId: call.callId,
            channelId: call.channelId,
            media: call.media,
            mediaKey: call.mediaKey,
            livekitCandidates: call.livekitCandidates,
            selectedLiveKit: call.selectedLiveKit
        )
        let logicalId = UUID().uuidString
        let visiblePush = call.op.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "invite"
        guard let id = await store.loadIdentity(),
              let token = await store.authToken(), !token.isEmpty
        else { throw RelayClientError.badResponse }
        let thread = call.channelId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !thread.isEmpty else { throw RelayClientError.badResponse }
        if thread.hasPrefix("dm:") {
            let peer = String(thread.dropFirst(3))
            let env = try await engine.encryptDm(
                identity: id,
                plain: plain,
                peerFingerprint: peer,
                envelopeId: logicalId,
                dmChannelId: thread,
                relayPushCategory: visiblePush ? "call" : nil
            )
            if visiblePush {
                try await ingestWithRelayFallback(token: token, envelope: env)
            } else {
                try await ingestReadReceiptWithRelayFallback(token: token, envelope: env)
            }
        } else {
            guard let ch = await engine.getChannel(id: thread) else { throw RelayClientError.badResponse }
            let groupLabel = resolveOutgoingGroupLabel(payloadChannelName: nil, channel: ch)
            let selfFp = id.fingerprintHex
            let recipients = ch.memberFingerprints.filter { $0 != selfFp }
            guard !recipients.isEmpty else { throw RelayClientError.badResponse }
            let memberFps = Array(Set([selfFp] + ch.memberFingerprints))
            var sent = 0
            for recipient in recipients {
                do {
                    let env = try await engine.encryptWithId(
                        identity: id,
                        plain: plain,
                        recipientFingerprint: recipient,
                        envelopeId: logicalId,
                        channelId: ch.id,
                        channelName: groupLabel,
                        channelMemberFingerprints: memberFps,
                        channelOwnerFingerprint: ch.ownerFingerprint,
                        relayPushCategory: visiblePush ? "call" : nil
                    )
                    if visiblePush {
                        try await ingestWithRelayFallback(token: token, envelope: env)
                    } else {
                        try await ingestReadReceiptWithRelayFallback(token: token, envelope: env)
                    }
                    sent += 1
                } catch {
                    continue
                }
            }
            guard sent > 0 else { throw RelayClientError.badResponse }
            var gn = groupNamesStore.load()
            gn[ch.id] = String(groupLabel.prefix(60))
            groupNamesStore.save(gn)
            var copyCh = ch
            copyCh.name = String(groupLabel.prefix(60))
            await engine.upsertChannel(copyCh)
        }
    }

    func startOutgoingVoiceCall(media: String = "audio") async {
        let lk = (WirePayloadLimits.livekitUrl ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !lk.isEmpty else {
            syncError = L("vm_call_need_livekit")
            return
        }
        guard let thread = selectedThreadId else {
            syncError = L("vm_call_select_chat")
            return
        }
        guard await store.loadIdentity() != nil,
              let token = await store.authToken(), !token.isEmpty
        else { return }
        let callId = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let mediaKey: String
        do {
            mediaKey = try generateCallMediaKey()
        } catch {
            syncError = error.localizedDescription
            return
        }
        let normalizedMedia: String =
            switch media {
            case "video": "video"
            case "av": "av"
            default: "audio"
            }
        outgoingLiveKitCall = PendingLiveKitSession(callId: callId, channelId: thread, media: normalizedMedia, mediaKey: mediaKey)
        let livekitCandidates = await liveKitCandidatesFromKnownRelays(token: token).candidates
        guard !livekitCandidates.isEmpty else {
            if let pending = outgoingLiveKitCall, callIdsMatch(pending.callId, callId) {
                outgoingLiveKitCall = nil
            }
            syncError = L("vm_call_need_livekit")
            return
        }
        do {
            recordCallLogStarted(
                callId: callId,
                channelId: thread,
                peerFingerprint: peerFingerprintForThread(thread),
                direction: "out",
                media: normalizedMedia
            )
            outgoingCallPendingByCallId[normalizedCallId(callId)] = (
                channelId: thread,
                media: normalizedMedia,
                peerFingerprint: peerFingerprintForThread(thread),
                mediaKey: mediaKey
            )
            try await sendCallControl(WireCall(
                op: "invite",
                callId: callId,
                channelId: thread,
                media: normalizedMedia,
                mediaKey: mediaKey,
                livekitCandidates: livekitCandidates
            ))
            await syncMessages(silentPoll: true)
        } catch let e as RelayClientError {
            if let pending = outgoingLiveKitCall, callIdsMatch(pending.callId, callId) {
                outgoingLiveKitCall = nil
            }
            if case .sessionRevoked = e {
                await handleSessionRevokedFromRelay()
            } else {
                syncError = e.localizedDescription
            }
        } catch {
            if let pending = outgoingLiveKitCall, callIdsMatch(pending.callId, callId) {
                outgoingLiveKitCall = nil
            }
            syncError = error.localizedDescription
        }
    }

    func acceptIncomingCallInvite() async {
        guard let inv = incomingCallInviteBanner else { return }
        await acceptIncomingCall(callId: inv.callId)
    }

    func acceptIncomingCall(callId: String) async {
        let key = normalizedCallId(callId)
        if let active = activeLiveKitCall, callIdsMatch(active.callId, callId) {
            reopenActiveLiveKitCall()
            return
        }
        guard acceptingIncomingCallId == nil else { return }
        let lk = (WirePayloadLimits.livekitUrl ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !lk.isEmpty, let inv = callInviteByCallId[callId] else { return }
        let mediaKey = inv.mediaKey
        acceptingIncomingCallId = key
        defer {
            if acceptingIncomingCallId == key {
                acceptingIncomingCallId = nil
            }
        }
        guard await store.loadIdentity() != nil,
              let token = await store.authToken(), !token.isEmpty
        else { return }
        do {
            let selectedLiveKit: WireLiveKitCandidate?
            if let pinned = selectedLiveKitByCallId[key] {
                selectedLiveKit = pinned
            } else {
                selectedLiveKit = await selectLiveKitCandidate(from: inv.livekitCandidates, token: token)
            }
            guard let selectedLiveKit else {
                syncError = L("vm_call_need_livekit")
                return
            }
            selectedLiveKitByCallId[key] = selectedLiveKit
            try await sendCallControl(WireCall(
                op: "accept",
                callId: inv.callId,
                channelId: inv.channelId,
                media: nil,
                selectedLiveKit: selectedLiveKit
            ))
            let dn = profileDisplayName.trimmingCharacters(in: .whitespacesAndNewlines)
            let bundle = try await relay.liveKitToken(
                baseURL: selectedLiveKit.relayUrl,
                token: token,
                room: inv.callId,
                displayName: dn.isEmpty ? nil : dn
            )
            incomingCallInviteBanner = nil
            FamilyMeshCallKitAdapter.shared.endCallUIOnly(callId: inv.callId)
            selectThread(inv.channelId)
            let m = (inv.media ?? "audio").lowercased()
            let media = (m == "video" || m == "av") ? m : "audio"
            recordCallLogStarted(
                callId: inv.callId,
                channelId: inv.channelId,
                peerFingerprint: inv.senderFingerprint,
                direction: "in",
                media: media
            )
            beginActiveLiveKitCall(ActiveLiveKitSession(
                callId: inv.callId,
                channelId: inv.channelId,
                url: bundle.url,
                token: bundle.token,
                iceServersJSON: bundle.iceServersJSON,
                media: media,
                mediaKey: mediaKey
            ))
            callInviteByCallId.removeValue(forKey: inv.callId)
            await syncMessages(silentPoll: true)
        } catch let e as RelayClientError {
            if case .sessionRevoked = e {
                await handleSessionRevokedFromRelay()
            } else {
                syncError = e.localizedDescription
            }
        } catch {
            syncError = error.localizedDescription
        }
    }

    func declineIncomingCallInvite() async {
        guard let inv = incomingCallInviteBanner else { return }
        await declineIncomingCall(callId: inv.callId)
    }

    func declineIncomingCall(callId: String) async {
        guard let inv = callInviteByCallId[callId] else { return }
        try? await sendCallControl(WireCall(op: "decline", callId: inv.callId, channelId: inv.channelId, media: nil))
        recordCallLogMissed(
            callId: inv.callId,
            channelId: inv.channelId,
            peerFingerprint: inv.senderFingerprint,
            media: inv.media ?? "audio"
        )
        rememberClosedCallId(inv.callId)
        let normalized = normalizedCallId(inv.callId)
        if acceptingIncomingCallId == normalized {
            acceptingIncomingCallId = nil
        }
        selectedLiveKitByCallId.removeValue(forKey: normalized)
        incomingCallInviteBanner = nil
        callInviteByCallId.removeValue(forKey: callId)
        reportedCallKitForCallId.remove(callId)
        FamilyMeshCallKitAdapter.shared.endCallUIOnly(callId: callId)
        await syncMessages(silentPoll: true)
    }

    func endActiveLiveKitCall() async {
        guard let s = activeLiveKitCall else { return }
        let normalized = normalizedCallId(s.callId)
        outgoingCallPendingByCallId.removeValue(forKey: normalized)
        selectedLiveKitByCallId.removeValue(forKey: normalized)
        await clearActiveLiveKitCall()
        recordCallLogEnded(callId: s.callId)
        rememberClosedCallId(s.callId)
        let op = s.channelId.hasPrefix("dm:") ? "end" : "leave"
        try? await sendCallControl(WireCall(op: op, callId: s.callId, channelId: s.channelId, media: nil))
        await syncMessages(silentPoll: true)
    }

    func endOutgoingLiveKitCall() async {
        guard let pending = outgoingLiveKitCall else { return }
        let normalized = normalizedCallId(pending.callId)
        outgoingLiveKitCall = nil
        outgoingCallPendingByCallId.removeValue(forKey: normalized)
        selectedLiveKitByCallId.removeValue(forKey: normalized)
        recordCallLogEnded(callId: pending.callId)
        rememberClosedCallId(pending.callId)
        try? await sendCallControl(WireCall(op: "cancel", callId: pending.callId, channelId: pending.channelId, media: nil))
        await syncMessages(silentPoll: true)
    }

    func endActiveLiveKitCallIfMatches(_ callId: String) async {
        guard let active = activeLiveKitCall, callIdsMatch(active.callId, callId) else { return }
        await endActiveLiveKitCall()
    }

    func sendAttachment(mime: String, name: String?, bytes: Data, caption: String) async {
        guard bytes.count <= maxAttachmentDecodedBytes else {
            syncError = LF("vm_attachment_too_large_mb_fmt", String(maxAttachmentDecodedBytes / (1024 * 1024)))
            return
        }
        guard let id = await store.loadIdentity(),
              let token = await store.authToken(), !token.isEmpty,
              let thread = selectedThreadId
        else { return }
        let logicalId = UUID().uuidString
        let b64 = bytes.base64EncodedString()
        let dataUrl = "data:\(mime);base64,\(b64)"
        let cap = caption.trimmingCharacters(in: .whitespacesAndNewlines)
        let at = Int64(Date().timeIntervalSince1970 * 1000)
        let optimistic = UiMessage(
            id: logicalId,
            channelId: thread,
            sender: id.fingerprintHex,
            text: cap,
            at: at,
            channelName: nil,
            reactionEvent: nil,
            systemEvent: nil,
            attachment: AttachmentUi(mime: mime, dataUrl: dataUrl, name: name),
            reactions: [:],
            pendingRelayDelivery: true
        )
        threadMessages = mergeChatMessages(prev: threadMessages, incoming: [optimistic])
        await persistMessages()
        await Task.yield()

        let urls = await orderedRelayBaseURLsFromStore()
        guard !urls.isEmpty else {
            removeOutgoingMessage(id: logicalId)
            await persistMessages()
            syncError = L("vm_relay_url_missing")
            return
        }
        do {
            let rlc = relay
            if WirePayloadLimits.remoteAttachmentsSupported {
                let symKey = try await engine.attachmentRandomSymmetricKey()
                let cipherBlob = try await engine.attachmentEncryptEnvelope(plain: bytes, symmetricKey32: symKey)
                guard cipherBlob.count <= WirePayloadLimits.maxRelayAttachmentBodyBytes else {
                    removeOutgoingMessage(id: logicalId)
                    await persistMessages()
                    syncError = L("vm_encrypted_attach_relay_limit")
                    return
                }
                let attachmentAclRecipients: [String]
                var groupChannel: ChannelRow?
                var memberFpsForEnvelope: [String] = []
                var groupLabelResolved = ""

                if thread.hasPrefix("dm:") {
                    let peerFp = String(thread.dropFirst(3)).trimmingCharacters(in: .whitespacesAndNewlines)
                    attachmentAclRecipients = [peerFp]
                    groupChannel = nil
                } else {
                    guard let ch = await engine.getChannel(id: thread) else {
                        removeOutgoingMessage(id: logicalId)
                        await persistMessages()
                        syncError = L("vm_err_unknown_channel")
                        return
                    }
                    let selfFp = id.fingerprintHex
                    let acl = ch.memberFingerprints.filter { $0 != selfFp }
                    guard !acl.isEmpty else {
                        removeOutgoingMessage(id: logicalId)
                        await persistMessages()
                        syncError = L("vm_err_no_recipients")
                        return
                    }
                    attachmentAclRecipients = acl
                    groupChannel = ch
                    memberFpsForEnvelope = Array(Set([selfFp] + ch.memberFingerprints))
                    groupLabelResolved = resolveOutgoingGroupLabel(payloadChannelName: ch.name, channel: ch)
                }

                let (remoteId, _) = try await withRelayFallback(ordered: urls) { base in
                    try await rlc.reserveAttachment(
                        baseURL: base,
                        token: token,
                        recipientsFingerprints: attachmentAclRecipients
                    )
                }
                _ = try await withRelayFallback(ordered: urls) { base in
                    try await rlc.uploadAttachment(
                        baseURL: base,
                        token: token,
                        attachmentId: remoteId,
                        ciphertext: cipherBlob
                    )
                }

                if let ch = groupChannel {
                    let selfFp = id.fingerprintHex
                    let recipients = ch.memberFingerprints.filter { $0 != selfFp }
                    guard !recipients.isEmpty else {
                        removeOutgoingMessage(id: logicalId)
                        await persistMessages()
                        syncError = L("vm_err_no_recipients")
                        return
                    }
                    var sentCount = 0
                    var failedCount = 0
                    for recipient in recipients {
                        do {
                            let wrapB64 =
                                try await engine.attachmentSealSymmetricKey(
                                    identity: id,
                                    peerFingerprint: recipient,
                                    attachmentRef: remoteId,
                                    symmetricKey32: symKey
                                )
                            let encodedPlain = encodeRemoteAttachmentPayload(
                                mime: mime,
                                relayRef: remoteId,
                                wrapKeyB64: wrapB64,
                                caption: cap.isEmpty ? nil : caption,
                                name: name
                            )
                            guard encodedPlain.count <= maxPlaintextBytes else {
                                throw SessionEngineError.encryptFailed
                            }
                            let env = try await engine.encryptWithId(
                                identity: id,
                                plain: encodedPlain,
                                recipientFingerprint: recipient,
                                envelopeId: logicalId,
                                channelId: ch.id,
                                channelName: groupLabelResolved,
                                channelMemberFingerprints: memberFpsForEnvelope,
                                channelOwnerFingerprint: ch.ownerFingerprint
                            )
                            try await ingestWithRelayFallback(token: token, envelope: env)
                            sentCount += 1
                        } catch {
                            failedCount += 1
                            continue
                        }
                    }
                    if sentCount == 0 {
                        removeOutgoingMessage(id: logicalId)
                        await persistMessages()
                        syncError = L("vm_err_group_send_none")
                        return
                    }
                    if failedCount > 0 {
                        syncError = LF("vm_warn_partial_group_send_fmt", String(sentCount), String(recipients.count))
                    }
                    var gn = groupNamesStore.load()
                    gn[ch.id] = String(groupLabelResolved.prefix(60))
                    groupNamesStore.save(gn)
                    var copyCh = ch
                    copyCh.name = String(groupLabelResolved.prefix(60))
                    await engine.upsertChannel(copyCh)
                } else {
                    let peerFp = String(thread.dropFirst(3)).trimmingCharacters(in: .whitespacesAndNewlines)
                    let wrapB64 =
                        try await engine.attachmentSealSymmetricKey(
                            identity: id,
                            peerFingerprint: peerFp,
                            attachmentRef: remoteId,
                            symmetricKey32: symKey
                        )
                    let encodedPlain = encodeRemoteAttachmentPayload(
                        mime: mime,
                        relayRef: remoteId,
                        wrapKeyB64: wrapB64,
                        caption: cap.isEmpty ? nil : caption,
                        name: name
                    )
                    guard encodedPlain.count <= maxPlaintextBytes else {
                        removeOutgoingMessage(id: logicalId)
                        await persistMessages()
                        syncError = L("vm_message_too_large_remote_meta")
                        return
                    }
                    let env = try await engine.encryptDm(
                        identity: id,
                        plain: encodedPlain,
                        peerFingerprint: peerFp,
                        envelopeId: logicalId,
                        dmChannelId: directMessageChannelId(peerFingerprint: peerFp)
                    )
                    try await ingestWithRelayFallback(token: token, envelope: env)
                }
            } else {
                let plain = encodeFilePayload(mime: mime, base64: b64, caption: cap.isEmpty ? nil : caption, name: name)
                guard plain.count <= maxPlaintextBytes else {
                    removeOutgoingMessage(id: logicalId)
                    await persistMessages()
                    syncError = L("vm_message_too_large_file_caption")
                    return
                }
                if thread.hasPrefix("dm:") {
                    let peer = String(thread.dropFirst(3))
                    let env = try await engine.encryptDm(
                        identity: id,
                        plain: plain,
                        peerFingerprint: peer,
                        envelopeId: logicalId,
                        dmChannelId: directMessageChannelId(peerFingerprint: peer)
                    )
                    try await ingestWithRelayFallback(token: token, envelope: env)
                } else {
                    guard let ch = await engine.getChannel(id: thread) else {
                        removeOutgoingMessage(id: logicalId)
                        await persistMessages()
                        syncError = L("vm_err_unknown_channel")
                        return
                    }
                    let groupLabel = resolveOutgoingGroupLabel(payloadChannelName: ch.name, channel: ch)
                    let selfFp = id.fingerprintHex
                    let recipients = ch.memberFingerprints.filter { $0 != selfFp }
                    guard !recipients.isEmpty else {
                        removeOutgoingMessage(id: logicalId)
                        await persistMessages()
                        syncError = L("vm_err_no_recipients")
                        return
                    }
                    let memberFps = Array(Set([selfFp] + ch.memberFingerprints))
                    var sentCount = 0
                    var failedCount = 0
                    for recipient in recipients {
                        do {
                            let env = try await engine.encryptWithId(
                                identity: id,
                                plain: plain,
                                recipientFingerprint: recipient,
                                envelopeId: logicalId,
                                channelId: ch.id,
                                channelName: groupLabel,
                                channelMemberFingerprints: memberFps,
                                channelOwnerFingerprint: ch.ownerFingerprint
                            )
                            try await ingestWithRelayFallback(token: token, envelope: env)
                            sentCount += 1
                        } catch {
                            failedCount += 1
                            continue
                        }
                    }
                    if sentCount == 0 {
                        removeOutgoingMessage(id: logicalId)
                        await persistMessages()
                        syncError = L("vm_err_group_send_none")
                        return
                    }
                    if failedCount > 0 {
                        syncError = LF("vm_warn_partial_group_send_fmt", String(sentCount), String(recipients.count))
                    }
                    var gn = groupNamesStore.load()
                    gn[ch.id] = String(groupLabel.prefix(60))
                    groupNamesStore.save(gn)
                    var copyCh = ch
                    copyCh.name = String(groupLabel.prefix(60))
                    await engine.upsertChannel(copyCh)
                }
            }
            markMessageRelayDelivered(id: logicalId)
            await persistMessages()
            await refreshChannelList()
        } catch let e as RelayClientError {
            removeOutgoingMessage(id: logicalId)
            await persistMessages()
            if case .sessionRevoked = e {
                await handleSessionRevokedFromRelay()
            } else {
                syncError = e.localizedDescription
            }
        } catch {
            removeOutgoingMessage(id: logicalId)
            await persistMessages()
            syncError = error.localizedDescription
        }
    }

    func toggleReaction(targetMessageId: String, emoji: String) async {
        guard let id = await store.loadIdentity(),
              let token = await store.authToken(), !token.isEmpty,
              let thread = selectedThreadId
        else { return }
        let existing = threadMessages.first { $0.id == targetMessageId }
        let has = existing?.reactions[emoji]?.contains(id.fingerprintHex) == true
        let logicalId = UUID().uuidString
        let plain = encodeReactionPayload(targetMessageId: targetMessageId, emoji: emoji, remove: has)
        do {
            if thread.hasPrefix("dm:") {
                let peer = String(thread.dropFirst(3))
                let env = try await engine.encryptDm(
                    identity: id,
                    plain: plain,
                    peerFingerprint: peer,
                    envelopeId: logicalId,
                    dmChannelId: directMessageChannelId(peerFingerprint: peer)
                )
                try await ingestWithRelayFallback(token: token, envelope: env)
            } else if let ch = await engine.getChannel(id: thread) {
                let groupLabel = resolveOutgoingGroupLabel(payloadChannelName: ch.name, channel: ch)
                let selfFp = id.fingerprintHex
                let recipients = ch.memberFingerprints.filter { $0 != selfFp }
                let memberFps = Array(Set([selfFp] + ch.memberFingerprints))
                for recipient in recipients {
                    let env = try await engine.encryptWithId(
                        identity: id,
                        plain: plain,
                        recipientFingerprint: recipient,
                        envelopeId: logicalId,
                        channelId: ch.id,
                        channelName: groupLabel,
                        channelMemberFingerprints: memberFps,
                        channelOwnerFingerprint: ch.ownerFingerprint
                    )
                    try await ingestWithRelayFallback(token: token, envelope: env)
                }
            }
            threadMessages = applyReactionToMessages(
                threadMessages,
                targetId: targetMessageId,
                senderFp: id.fingerprintHex,
                emoji: emoji,
                remove: has
            )
            await persistMessages()
        } catch let e as RelayClientError {
            if case .sessionRevoked = e {
                await handleSessionRevokedFromRelay()
            }
        } catch {
            /* ignore */
        }
    }

    func createGroup(name: String, memberFingerprints: [String]) async {
        guard let id = await store.loadIdentity() else { return }
        do {
            let ch = try await engine.createChannel(name: name, memberFingerprints: memberFingerprints, ownerFingerprint: id.fingerprintHex)
            var gn = groupNamesStore.load()
            gn[ch.id] = ch.name
            groupNamesStore.save(gn)
            if let token = await store.authToken(), !token.isEmpty,
               let owner = ch.ownerFingerprint,
               owner == id.fingerprintHex
            {
                let selfFp = id.fingerprintHex
                let memberFps = Array(Set([selfFp] + ch.memberFingerprints))
                let groupLabel = effectiveStoredGroupLabel(gn: gn, channel: ch)
                let logicalId = UUID().uuidString
                for recipient in ch.memberFingerprints where recipient != selfFp {
                    let plain = encodeGctlAddMember(channelId: ch.id, memberFingerprint: recipient)
                    let env = try await engine.encryptWithId(
                        identity: id,
                        plain: plain,
                        recipientFingerprint: recipient,
                        envelopeId: logicalId,
                        channelId: ch.id,
                        channelName: groupLabel,
                        channelMemberFingerprints: memberFps,
                        channelOwnerFingerprint: owner
                    )
                    try await ingestWithRelayFallback(token: token, envelope: env)
                }
            }
            await refreshChannelList()
            selectedThreadId = ch.id
            showChatList = false
        } catch let e as RelayClientError {
            if case .sessionRevoked = e {
                await handleSessionRevokedFromRelay()
            } else {
                syncError = e.localizedDescription
            }
        } catch {
            syncError = error.localizedDescription
        }
    }

    func renameGroup(channelId: String, newName: String) async {
        guard let id = await store.loadIdentity(),
              let token = await store.authToken(), !token.isEmpty,
              let ch = await engine.getChannel(id: channelId),
              let owner = ch.ownerFingerprint
        else {
            syncError = L("vm_group_no_owner")
            return
        }
        guard owner == id.fingerprintHex else {
            syncError = L("vm_group_rename_owner_only")
            return
        }
        let name = String(newName.trimmingCharacters(in: .whitespacesAndNewlines).prefix(60))
        guard !name.isEmpty else { return }
        let plain = encodeGctlRename(channelId: channelId, newName: name)
        let logicalId = UUID().uuidString
        let selfFp = id.fingerprintHex
        let recipients = ch.memberFingerprints.filter { $0 != selfFp }
        let memberFps = Array(Set([selfFp] + ch.memberFingerprints))
        do {
            for recipient in recipients {
                let env = try await engine.encryptWithId(
                    identity: id,
                    plain: plain,
                    recipientFingerprint: recipient,
                    envelopeId: logicalId,
                    channelId: ch.id,
                    channelName: name,
                    channelMemberFingerprints: memberFps,
                    channelOwnerFingerprint: owner
                )
                try await ingestWithRelayFallback(token: token, envelope: env)
            }
            var gn = groupNamesStore.load()
            gn[ch.id] = name
            groupNamesStore.save(gn)
            var copy = ch
            copy.name = name
            await engine.upsertChannel(copy)
            await refreshChannelList()
            await syncMessages()
        } catch let e as RelayClientError {
            if case .sessionRevoked = e {
                await handleSessionRevokedFromRelay()
            } else {
                syncError = e.localizedDescription
            }
        } catch {
            syncError = error.localizedDescription
        }
    }

    /// Owner-only: set or clear the group avatar. `dataUrl` is a `data:image/…` string or nil to clear.
    func setGroupAvatar(channelId: String, dataUrl: String?) async {
        guard let id = await store.loadIdentity(),
              let token = await store.authToken(), !token.isEmpty,
              let ch = await engine.getChannel(id: channelId),
              let owner = ch.ownerFingerprint
        else {
            syncError = L("vm_group_no_owner")
            return
        }
        guard owner == id.fingerprintHex else {
            syncError = L("vm_group_rename_owner_only")
            return
        }
        // Validate / limit size.
        if let d = dataUrl, d.count > 400_000 {
            syncError = "Avatar image is too large."
            return
        }
        let plain: Data
        if let d = dataUrl {
            guard d.hasPrefix("data:image/") else { return }
            plain = encodeGctlSetAvatar(channelId: channelId, dataUrl: d)
        } else {
            plain = encodeGctlClearAvatar(channelId: channelId)
        }
        let logicalId = UUID().uuidString
        let selfFp = id.fingerprintHex
        let recipients = ch.memberFingerprints.filter { $0 != selfFp }
        let memberFps = Array(Set([selfFp] + ch.memberFingerprints))
        do {
            for recipient in recipients {
                let env = try await engine.encryptWithId(
                    identity: id,
                    plain: plain,
                    recipientFingerprint: recipient,
                    envelopeId: logicalId,
                    channelId: ch.id,
                    channelName: ch.name,
                    channelMemberFingerprints: memberFps,
                    channelOwnerFingerprint: owner
                )
                try await ingestWithRelayFallback(token: token, envelope: env)
            }
            // Apply locally.
            var map = groupAvatarsStore.load()
            if let d = dataUrl {
                map[channelId] = d
                groupAvatars[channelId] = d
            } else {
                map.removeValue(forKey: channelId)
                groupAvatars.removeValue(forKey: channelId)
            }
            groupAvatarsStore.save(map)
        } catch let e as RelayClientError {
            if case .sessionRevoked = e {
                await handleSessionRevokedFromRelay()
            } else {
                syncError = e.localizedDescription
            }
        } catch {
            syncError = error.localizedDescription
        }
    }

    func deleteGroup(channelId: String) async {
        guard let id = await store.loadIdentity(),
              let token = await store.authToken(), !token.isEmpty,
              let ch = await engine.getChannel(id: channelId),
              let owner = ch.ownerFingerprint
        else { return }
        guard owner == id.fingerprintHex else {
            syncError = L("vm_group_delete_owner_only")
            return
        }
        let plain = encodeGctlDelete(channelId: channelId)
        let logicalId = UUID().uuidString
        let selfFp = id.fingerprintHex
        let recipients = ch.memberFingerprints.filter { $0 != selfFp }
        let memberFps = Array(Set([selfFp] + ch.memberFingerprints))
        do {
            for recipient in recipients {
                let env = try await engine.encryptWithId(
                    identity: id,
                    plain: plain,
                    recipientFingerprint: recipient,
                    envelopeId: logicalId,
                    channelId: ch.id,
                    channelName: ch.name,
                    channelMemberFingerprints: memberFps,
                    channelOwnerFingerprint: owner
                )
                try await ingestWithRelayFallback(token: token, envelope: env)
            }
            await engine.deleteChannel(id: channelId)
            var lg = leftGroupsStore.load()
            lg.insert(channelId)
            leftGroupsStore.save(lg)
            var gn = groupNamesStore.load()
            gn.removeValue(forKey: channelId)
            groupNamesStore.save(gn)
            if selectedThreadId == channelId {
                threadMessages = []
            }
            if selectedThreadId == channelId { selectedThreadId = nil }
            await persistMessages()
            await refreshChannelList()
        } catch let e as RelayClientError {
            if case .sessionRevoked = e {
                await handleSessionRevokedFromRelay()
            } else {
                syncError = e.localizedDescription
            }
        } catch {
            syncError = error.localizedDescription
        }
    }

    func leaveGroup(channelId: String) async {
        guard let id = await store.loadIdentity(),
              let ch = await engine.getChannel(id: channelId)
        else { return }
        if channelId.hasPrefix("dm:") {
            syncError = L("vm_cannot_leave_dm")
            return
        }
        if ch.ownerFingerprint == id.fingerprintHex {
            syncError = L("vm_transfer_before_leave")
            return
        }
        await engine.deleteChannel(id: channelId)
        var lg = leftGroupsStore.load()
        lg.insert(channelId)
        leftGroupsStore.save(lg)
        var gn = groupNamesStore.load()
        gn.removeValue(forKey: channelId)
        groupNamesStore.save(gn)
        if selectedThreadId == channelId {
            threadMessages = []
        }
        if selectedThreadId == channelId { selectedThreadId = nil }
        await persistMessages()
        await refreshChannelList()
    }

    func addGroupMember(channelId: String, memberFingerprint: String) async {
        guard let id = await store.loadIdentity(),
              let token = await store.authToken(), !token.isEmpty,
              let ch = await engine.getChannel(id: channelId),
              let owner = ch.ownerFingerprint
        else { return }
        guard owner == id.fingerprintHex else {
            syncError = L("vm_group_add_owner_only")
            return
        }
        let nu = memberFingerprint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !nu.isEmpty, nu != id.fingerprintHex, !ch.memberFingerprints.contains(nu) else {
            syncError = L("vm_group_add_duplicate")
            return
        }
        let known = await engine.listPeers().map(\.fingerprint)
        guard known.contains(nu) else {
            syncError = L("vm_group_peer_unknown_hint")
            return
        }
        let plain = encodeGctlAddMember(channelId: channelId, memberFingerprint: nu)
        let logicalId = UUID().uuidString
        let selfFp = id.fingerprintHex
        let updatedMembers = Array(Set(ch.memberFingerprints + [nu]))
        let recipients = updatedMembers.filter { $0 != selfFp }
        let memberFps = Array(Set([selfFp] + updatedMembers))
        let groupLabel = effectiveStoredGroupLabel(gn: groupNamesStore.load(), channel: ch)
        do {
            for recipient in recipients {
                let env = try await engine.encryptWithId(
                    identity: id,
                    plain: plain,
                    recipientFingerprint: recipient,
                    envelopeId: logicalId,
                    channelId: ch.id,
                    channelName: groupLabel,
                    channelMemberFingerprints: memberFps,
                    channelOwnerFingerprint: owner
                )
                try await ingestWithRelayFallback(token: token, envelope: env)
            }
            var copy = ch
            copy.memberFingerprints = updatedMembers
            await engine.upsertChannel(copy)
            await refreshChannelList()
            await syncMessages()
        } catch let e as RelayClientError {
            if case .sessionRevoked = e {
                await handleSessionRevokedFromRelay()
            } else {
                syncError = e.localizedDescription
            }
        } catch {
            syncError = error.localizedDescription
        }
    }

    func removeGroupMember(channelId: String, memberFingerprint: String) async {
        guard let id = await store.loadIdentity(),
              let token = await store.authToken(), !token.isEmpty,
              let ch = await engine.getChannel(id: channelId),
              let owner = ch.ownerFingerprint
        else { return }
        guard owner == id.fingerprintHex else {
            syncError = L("vm_group_remove_owner_only")
            return
        }
        let fp = memberFingerprint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !fp.isEmpty else { return }
        guard fp != owner else {
            syncError = L("vm_transfer_before_remove_owner")
            return
        }
        guard ch.memberFingerprints.contains(fp) else {
            syncError = L("vm_group_peer_not_member")
            return
        }
        let plain = encodeGctlRemoveMember(channelId: channelId, memberFingerprint: fp)
        let logicalId = UUID().uuidString
        let selfFp = id.fingerprintHex
        let updatedMembers = ch.memberFingerprints.filter { $0 != fp }
        // Notify remaining members and the removed member.
        let recipients = Array(Set(updatedMembers + [fp])).filter { $0 != selfFp }
        let memberFps = Array(Set([selfFp] + updatedMembers))
        let groupLabel = effectiveStoredGroupLabel(gn: groupNamesStore.load(), channel: ch)
        do {
            for recipient in recipients {
                let env = try await engine.encryptWithId(
                    identity: id,
                    plain: plain,
                    recipientFingerprint: recipient,
                    envelopeId: logicalId,
                    channelId: ch.id,
                    channelName: groupLabel,
                    channelMemberFingerprints: memberFps,
                    channelOwnerFingerprint: owner
                )
                try await ingestWithRelayFallback(token: token, envelope: env)
            }
            var copy = ch
            copy.memberFingerprints = updatedMembers
            await engine.upsertChannel(copy)
            await refreshChannelList()
            await syncMessages()
        } catch let e as RelayClientError {
            if case .sessionRevoked = e {
                await handleSessionRevokedFromRelay()
            } else {
                syncError = e.localizedDescription
            }
        } catch {
            syncError = error.localizedDescription
        }
    }

    func transferOwnership(channelId: String, newOwnerFingerprint: String) async {
        guard let id = await store.loadIdentity(),
              let token = await store.authToken(), !token.isEmpty,
              let ch = await engine.getChannel(id: channelId),
              let owner = ch.ownerFingerprint
        else { return }
        guard owner == id.fingerprintHex else {
            syncError = L("vm_transfer_owner_only")
            return
        }
        let nu = newOwnerFingerprint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !nu.isEmpty, nu != id.fingerprintHex, ch.memberFingerprints.contains(nu) else {
            syncError = L("vm_transfer_pick_member")
            return
        }
        let plain = encodeGctlTransfer(channelId: channelId, newOwner: nu)
        let logicalId = UUID().uuidString
        let selfFp = id.fingerprintHex
        let recipients = ch.memberFingerprints.filter { $0 != selfFp }
        let memberFps = Array(Set([selfFp] + ch.memberFingerprints))
        do {
            for recipient in recipients {
                let env = try await engine.encryptWithId(
                    identity: id,
                    plain: plain,
                    recipientFingerprint: recipient,
                    envelopeId: logicalId,
                    channelId: ch.id,
                    channelName: ch.name,
                    channelMemberFingerprints: memberFps,
                    channelOwnerFingerprint: nu
                )
                try await ingestWithRelayFallback(token: token, envelope: env)
            }
            var copy = ch
            copy.ownerFingerprint = nu
            await engine.upsertChannel(copy)
            await refreshChannelList()
            await syncMessages()
        } catch let e as RelayClientError {
            if case .sessionRevoked = e {
                await handleSessionRevokedFromRelay()
            } else {
                syncError = e.localizedDescription
            }
        } catch {
            syncError = error.localizedDescription
        }
    }

    func updateProfile(displayName: String, avatarDataUrl: String?) async {
        let dn = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !dn.isEmpty else {
            syncError = L("vm_display_name_empty")
            return
        }
        await store.saveProfile(displayName: dn, avatarDataUrl: avatarDataUrl)
        profileDisplayName = dn
        profileAvatar = avatarDataUrl
        guard let token = await store.authToken(), !token.isEmpty else { return }
        do {
            let urls = await orderedRelayBaseURLsFromStore()
            _ = try await withRelayFallback(ordered: urls) { base in
                try await self.relay.postProfile(baseURL: base, token: token, displayName: dn, avatarDataUrl: avatarDataUrl)
                return true
            }
        } catch let e as RelayClientError {
            if case .sessionRevoked = e {
                await handleSessionRevokedFromRelay()
            } else {
                syncError = e.localizedDescription
            }
        } catch {
            syncError = error.localizedDescription
        }
        if let id = await store.loadIdentity() {
            await discoverPeers(token: token, id: id)
        }
    }

    private func isGenericGroupTitle(_ s: String) -> Bool {
        let n = s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return n == "group" || n == "group chat"
    }

    private func effectiveStoredGroupLabel(gn: [String: String], channel: ChannelRow?) -> String {
        let fromFile = gn[channel?.id ?? ""]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let engineName = channel?.name.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !fromFile.isEmpty, !isGenericGroupTitle(fromFile) { return String(fromFile.prefix(60)) }
        if !engineName.isEmpty, !isGenericGroupTitle(engineName) { return String(engineName.prefix(60)) }
        let combined = fromFile.isEmpty ? engineName : fromFile
        return String((combined.isEmpty ? L("group") : combined).prefix(60))
    }

    private func resolveOutgoingGroupLabel(payloadChannelName: String?, channel: ChannelRow) -> String {
        let gn = groupNamesStore.load()
        let stored = effectiveStoredGroupLabel(gn: gn, channel: channel)
        let fromPayload = payloadChannelName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if fromPayload.isEmpty { return stored.isEmpty ? L("group") : String(stored.prefix(60)) }
        if isGenericGroupTitle(fromPayload), !stored.isEmpty, !isGenericGroupTitle(stored) {
            return String(stored.prefix(60))
        }
        return String(fromPayload.prefix(60))
    }
}
