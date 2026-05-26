import AVFoundation
import AVKit
import LiveKit
import SwiftUI

/// Holds the in-memory LiveKit controller so ``AppViewModel`` can disconnect when the peer hangs up
/// before clearing ``activeLiveKitCall`` (SwiftUI dismissal alone is not always sufficient).
@MainActor
enum LiveKitCallSessionBridge {
    private static weak var attached: LiveKitCallController?

    fileprivate static func attach(_ controller: LiveKitCallController) {
        attached = controller
    }

    fileprivate static func detach(_ controller: LiveKitCallController) {
        if attached === controller { attached = nil }
    }

    static func disconnectIfMatching(callId: String) async {
        guard let c = attached else { return }
        guard Self.idsMatch(c.session.callId, callId) else { return }
        await c.disconnect()
    }

    private static func idsMatch(_ a: String, _ b: String) -> Bool {
        let na = a.replacingOccurrences(of: "-", with: "").lowercased()
        let nb = b.replacingOccurrences(of: "-", with: "").lowercased()
        return na == nb
    }
}

/// Active LiveKit room session presented as full-screen calling UI.
struct ActiveLiveKitSession: Identifiable, Equatable {
    let callId: String
    let channelId: String
    let url: String
    let token: String
    let iceServersJSON: Data?
    let media: String
    let mediaKey: String

    var id: String { callId }

    static func == (lhs: ActiveLiveKitSession, rhs: ActiveLiveKitSession) -> Bool {
        lhs.callId == rhs.callId
    }
}

/// Outgoing invite that has been sent, but the peer has not accepted with a selected LiveKit relay yet.
struct PendingLiveKitSession: Identifiable, Equatable {
    let callId: String
    let channelId: String
    let media: String
    let mediaKey: String

    var id: String { callId }
}

struct LiveKitCallShellView: View {
    @EnvironmentObject private var app: AppViewModel
    @ObservedObject var controller: LiveKitCallController

    var body: some View {
        LiveKitCallInnerView(controller: controller)
            .environmentObject(app)
    }
}

// MARK: - LiveKit session controller

@MainActor
final class LiveKitCallController: ObservableObject {
    @Published private(set) var banner: String?
    @Published private(set) var speakerOutputPreferred: Bool = true
    @Published private(set) var audioRouteCaption: String?
    @Published private(set) var canFlipCamera: Bool = false
    @Published private(set) var microphoneEnabled: Bool = true
    @Published private(set) var cameraEnabled: Bool = false

    /// Bundled UI language for error strings (matches `AppLocaleStorage`).
    var stringsLocale: Locale = AppLocaleStorage.preferenceLocale(identifier: "en")

    let session: ActiveLiveKitSession
    let room: Room

    private var routeObserver: NSObjectProtocol?
    private var connectTaskStarted = false
    private var disconnected = false

    init(session: ActiveLiveKitSession) {
        self.session = session
        let keyProvider = BaseKeyProvider(isSharedKey: true, sharedKey: session.mediaKey)
        let encryptionOptions = EncryptionOptions(keyProvider: keyProvider)
        self.room = Room(roomOptions: RoomOptions(encryptionOptions: encryptionOptions))
    }

    func connect() async {
        guard !connectTaskStarted, !disconnected else { return }
        connectTaskStarted = true
        banner = nil
        audioRouteCaption = nil
        canFlipCamera = false
        do {
            try OutgoingCallRingback.configureAudioSession()
            let ice = Self.iceServers(from: session.iceServersJSON)
            let opts = ConnectOptions(iceServers: ice, enableMicrophone: true)
            try await room.connect(url: session.url, token: session.token, connectOptions: opts)
            let wantsCam = session.media == "video" || session.media == "av"
            try await room.localParticipant.setMicrophone(enabled: true)
            microphoneEnabled = true
            if wantsCam {
                try await room.localParticipant.setCamera(enabled: true)
                cameraEnabled = true
            } else {
                cameraEnabled = false
            }
            speakerOutputPreferred = AudioManager.shared.isSpeakerOutputPreferred
            startAudioRouteObserver()
            refreshAudioRouteCaption()
            await refreshFlipCameraAvailability()
        } catch {
            connectTaskStarted = false
            banner = error.localizedDescription
        }
    }

    func disconnect() async {
        guard !disconnected else { return }
        disconnected = true
        stopAudioRouteObserver()
        await room.disconnect()
        try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
    }

    func setSpeakerOutputPreferred(_ preferred: Bool) {
        AudioManager.shared.isSpeakerOutputPreferred = preferred
        speakerOutputPreferred = preferred
        refreshAudioRouteCaption()
    }

    func flipCamera() async {
        banner = nil
        guard let track = room.localParticipant.firstCameraVideoTrack as? LocalVideoTrack,
              let capturer = track.capturer as? CameraCapturer
        else {
            banner = "call_flip_camera_err".localized(for: stringsLocale)
            return
        }
        do {
            _ = try await capturer.switchCameraPosition()
        } catch {
            banner = "call_flip_camera_err".localized(for: stringsLocale)
        }
    }

    func toggleMicrophone() async {
        banner = nil
        do {
            let next = !microphoneEnabled
            try await room.localParticipant.setMicrophone(enabled: next)
            microphoneEnabled = next
        } catch {
            banner = error.localizedDescription
        }
    }

    func toggleCamera() async {
        banner = nil
        let wantsCam = session.media == "video" || session.media == "av"
        guard wantsCam else { return }
        do {
            let next = !cameraEnabled
            try await room.localParticipant.setCamera(enabled: next)
            cameraEnabled = next
            await refreshFlipCameraAvailability()
        } catch {
            banner = error.localizedDescription
        }
    }

    private func refreshFlipCameraAvailability() async {
        let wantsCam = session.media == "video" || session.media == "av"
        guard wantsCam else {
            canFlipCamera = false
            return
        }
        let can = (try? await CameraCapturer.canSwitchPosition()) ?? false
        canFlipCamera = can
    }

    private func startAudioRouteObserver() {
        guard routeObserver == nil else { return }
        routeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil,
            queue: .main,
        ) { [weak self] _ in
            Task { @MainActor in
                self?.refreshAudioRouteCaption()
            }
        }
    }

    private func stopAudioRouteObserver() {
        if let routeObserver {
            NotificationCenter.default.removeObserver(routeObserver)
        }
        routeObserver = nil
    }

    private func refreshAudioRouteCaption() {
        let session = AVAudioSession.sharedInstance()
        let names = session.currentRoute.outputs.map(\.portName).filter { !$0.isEmpty }
        audioRouteCaption = names.isEmpty ? nil : names.joined(separator: ", ")
    }

    private static func iceServers(from data: Data?) -> [IceServer] {
        guard let data, !data.isEmpty,
              let raw = try? JSONSerialization.jsonObject(with: data)
        else { return [] }

        let objects: [[String: Any]]
        if let arr = raw as? [[String: Any]] {
            objects = arr
        } else if let obj = raw as? [String: Any] {
            objects = [obj]
        } else {
            objects = []
        }

        var out: [IceServer] = []
        for obj in objects {
            let urlsVal = obj["urls"]
            let urls: [String] =
                switch urlsVal {
                case let s as String: [s]
                case let a as [String]: a
                default: []
                }
            guard !urls.isEmpty else { continue }
            let u = obj["username"] as? String
            let c = obj["credential"] as? String
            out.append(IceServer(urls: urls, username: u, credential: c))
        }
        return out
    }
}

// MARK: - SwiftUI

private struct LiveKitCallInnerView: View {
    @EnvironmentObject private var app: AppViewModel
    @ObservedObject var controller: LiveKitCallController

    @AppStorage(AppLocaleStorage.key) private var localeTag: String = "en"
    @State private var sawRemoteParticipant = false

    private var session: ActiveLiveKitSession {
        controller.session
    }

    private var uiLocale: Locale {
        AppLocaleStorage.preferenceLocale(identifier: localeTag)
    }

    private var wantsVideo: Bool {
        session.media == "video" || session.media == "av"
    }

    private var isGroupCall: Bool {
        !session.channelId.hasPrefix("dm:")
    }

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [MessengerTheme.backgroundTop, MessengerTheme.backgroundBottom],
                startPoint: .top,
                endPoint: .bottom,
            )
            .ignoresSafeArea()

            VStack(spacing: 16) {
                HStack {
                    Text(wantsVideo ? "video_call_title".localized(for: uiLocale) : "voice_call_title".localized(for: uiLocale))
                        .font(.headline)
                        .foregroundStyle(MessengerTheme.headingText)
                    Spacer()
                    Button {
                        app.minimizeActiveLiveKitCall()
                    } label: {
                        Image(systemName: "chevron.down")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(MessengerTheme.headingText)
                            .frame(width: 44, height: 44)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("call_minimize".localized(for: uiLocale))
                }
                .padding(.horizontal)

                if let msg = controller.banner {
                    Text(msg)
                        .font(.subheadline)
                        .foregroundStyle(.red)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal)
                }

                Spacer(minLength: 8)

                if wantsVideo {
                    RoomVideoStage(
                        room: controller.room,
                        isGroupCall: isGroupCall,
                        canFlipCamera: controller.canFlipCamera,
                        onFlipCamera: {
                            Task { await controller.flipCamera() }
                        },
                        flipAccessibilityLabel: "call_flip_camera_ax".localized(for: uiLocale),
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    Image(systemName: "phone.fill")
                        .font(.system(size: 56))
                        .foregroundStyle(MessengerTheme.accent)
                }

                Spacer(minLength: 8)

                CallControlsRow(
                    wantsVideo: wantsVideo,
                    speakerOutputPreferred: controller.speakerOutputPreferred,
                    microphoneEnabled: controller.microphoneEnabled,
                    cameraEnabled: controller.cameraEnabled,
                    audioRouteCaption: controller.audioRouteCaption,
                    locale: uiLocale,
                    onToggleSpeaker: {
                        controller.setSpeakerOutputPreferred(!controller.speakerOutputPreferred)
                    },
                    onToggleMicrophone: {
                        Task { await controller.toggleMicrophone() }
                    },
                    onToggleCamera: {
                        Task { await controller.toggleCamera() }
                    },
                    onEndCall: {
                        Task { await app.endActiveLiveKitCall() }
                    },
                )
                .padding(.horizontal, 18)
                .padding(.bottom, 28)
            }
        }
        .task {
            controller.stringsLocale = uiLocale
            await controller.connect()
        }
        .task(id: session.callId) {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard isGroupCall else { continue }
                let remoteCount = controller.room.remoteParticipants.count
                if remoteCount > 0 {
                    sawRemoteParticipant = true
                } else if sawRemoteParticipant {
                    await app.endActiveLiveKitCall()
                    break
                }
            }
        }
        .onAppear {
            LiveKitCallSessionBridge.attach(controller)
            controller.stringsLocale = uiLocale
        }
        .onChange(of: localeTag) { _, new in
            controller.stringsLocale = AppLocaleStorage.preferenceLocale(identifier: new)
        }
        .onDisappear {
            LiveKitCallSessionBridge.detach(controller)
        }
    }
}

private struct CallControlsRow: View {
    let wantsVideo: Bool
    let speakerOutputPreferred: Bool
    let microphoneEnabled: Bool
    let cameraEnabled: Bool
    let audioRouteCaption: String?
    let locale: Locale
    let onToggleSpeaker: () -> Void
    let onToggleMicrophone: () -> Void
    let onToggleCamera: () -> Void
    let onEndCall: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            RoutePickerControl(
                accessibilityLabel: "call_route_picker_ax".localized(for: locale),
                accessibilityValue: audioRouteCaption,
            )

            CallIconButton(
                systemImage: speakerOutputPreferred ? "speaker.wave.2.fill" : "iphone",
                accessibilityLabel: "call_audio_output_ax".localized(for: locale),
                accessibilityValue: speakerOutputPreferred
                    ? "call_audio_speaker".localized(for: locale)
                    : "call_audio_phone".localized(for: locale),
                action: onToggleSpeaker,
            )

            CallIconButton(
                systemImage: microphoneEnabled ? "mic.fill" : "mic.slash.fill",
                accessibilityLabel: microphoneEnabled
                    ? "call_mute".localized(for: locale)
                    : "call_unmute".localized(for: locale),
                isActive: microphoneEnabled,
                action: onToggleMicrophone,
            )

            if wantsVideo {
                CallIconButton(
                    systemImage: cameraEnabled ? "video.fill" : "video.slash.fill",
                    accessibilityLabel: cameraEnabled
                        ? "call_video_off".localized(for: locale)
                        : "call_video_on".localized(for: locale),
                    isActive: cameraEnabled,
                    action: onToggleCamera,
                )
            }

            CallIconButton(
                systemImage: "phone.down.fill",
                accessibilityLabel: "call_end".localized(for: locale),
                foregroundStyle: .white,
                backgroundStyle: .red,
                action: onEndCall,
            )
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
        .padding(.horizontal, 8)
        .background(.ultraThinMaterial, in: Capsule())
    }
}

private struct CallIconButton: View {
    let systemImage: String
    let accessibilityLabel: String
    var accessibilityValue: String? = nil
    var isActive: Bool = true
    var foregroundStyle: Color = MessengerTheme.headingText
    var backgroundStyle: Color? = nil
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(foregroundStyle)
                .frame(width: 46, height: 46)
                .background(buttonBackground, in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityValue(accessibilityValue ?? "")
    }

    private var buttonBackground: Color {
        if let backgroundStyle { return backgroundStyle }
        return isActive ? Color.white.opacity(0.16) : Color.white.opacity(0.07)
    }
}

// MARK: - Route picker (AirPlay / Bluetooth)

private struct RoutePickerControl: View {
    let accessibilityLabel: String
    let accessibilityValue: String?

    var body: some View {
        RoutePickerButton()
            .frame(width: 46, height: 46)
            .background(Color.white.opacity(0.16), in: Circle())
            .contentShape(Circle())
            .accessibilityLabel(accessibilityLabel)
            .accessibilityValue(accessibilityValue ?? "")
    }
}

private struct RoutePickerButton: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let v = AVRoutePickerView()
        v.prioritizesVideoDevices = false
        v.tintColor = UIColor(MessengerTheme.headingText)
        v.activeTintColor = UIColor(MessengerTheme.accent)
        return v
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {
        uiView.tintColor = UIColor(MessengerTheme.headingText)
        uiView.activeTintColor = UIColor(MessengerTheme.accent)
    }
}

private struct VideoFeed: Identifiable {
    let id: String
    let track: VideoTrack
    let isLocal: Bool
    let isSpeaking: Bool
    let lastSpokeAt: Date?

    var aspectRatio: CGFloat {
        guard let dimensions = track.dimensions,
              dimensions.width > 0,
              dimensions.height > 0
        else { return 16.0 / 9.0 }
        return CGFloat(dimensions.width) / CGFloat(dimensions.height)
    }
}

private struct RoomVideoStage: View {
    @ObservedObject var room: Room
    let isGroupCall: Bool
    let canFlipCamera: Bool
    let onFlipCamera: () -> Void
    let flipAccessibilityLabel: String

    @State private var pageSelection = 0
    @State private var localVideoMinimized = false

    private var videoFeeds: [VideoFeed] {
        var feeds: [VideoFeed] = []
        let remotes = room.remoteParticipants.values.sorted { a, b in
            let left = a.identity?.stringValue ?? a.sid?.stringValue ?? ""
            let right = b.identity?.stringValue ?? b.sid?.stringValue ?? ""
            return left.localizedStandardCompare(right) == .orderedAscending
        }
        for participant in remotes {
            guard let track = participant.firstCameraVideoTrack else { continue }
            feeds.append(VideoFeed(
                id: participant.identity?.stringValue ?? participant.sid?.stringValue ?? UUID().uuidString,
                track: track,
                isLocal: false,
                isSpeaking: participant.isSpeaking,
                lastSpokeAt: participant.lastSpokeAt,
            ))
        }
        return feeds
    }

    private var activeSpeakerFeed: VideoFeed? {
        let feeds = videoFeeds
        if let speaking = feeds
            .filter(\.isSpeaking)
            .max(by: { ($0.lastSpokeAt ?? .distantPast) < ($1.lastSpokeAt ?? .distantPast) })
        {
            return speaking
        }
        return feeds.max(by: { ($0.lastSpokeAt ?? .distantPast) < ($1.lastSpokeAt ?? .distantPast) }) ?? feeds.first
    }

    private var singlePages: [VideoFeed] {
        guard let active = activeSpeakerFeed else { return videoFeeds }
        return [active] + videoFeeds.filter { $0.id != active.id }
    }

    var body: some View {
        ZStack {
            if isGroupCall {
                groupStage
            } else {
                singleFeedStage(activeSpeakerFeed)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .padding(.horizontal)
        .onChange(of: videoFeeds.map(\.id)) { _, ids in
            let maxPage = isGroupCall ? ids.count : max(0, ids.count - 1)
            if pageSelection > maxPage {
                pageSelection = maxPage
            }
        }
    }

    private var groupStage: some View {
        TabView(selection: $pageSelection) {
            videoGrid
                .tag(0)

            ForEach(Array(singlePages.enumerated()), id: \.element.id) { index, feed in
                singleFeedStage(feed)
                    .tag(index + 1)
            }
        }
        .tabViewStyle(.page(indexDisplayMode: .automatic))
    }

    @ViewBuilder
    private var videoGrid: some View {
        let feeds = videoFeeds
        if feeds.isEmpty {
            waitingLayer
                .overlay(alignment: .topTrailing) {
                    localPreview
                }
        } else {
            GeometryReader { proxy in
                let count = feeds.count
                let columns = gridColumnCount(for: count, container: proxy.size)
                LazyVGrid(
                    columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: columns),
                    spacing: 6,
                ) {
                    ForEach(feeds) { feed in
                        VideoFeedTile(feed: feed)
                            .aspectRatio(feed.aspectRatio, contentMode: .fit)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                .padding(6)
                .background(Color.black)
            }
            .overlay(alignment: .topTrailing) {
                localPreview
            }
        }
    }

    @ViewBuilder
    private func singleFeedStage(_ feed: VideoFeed?) -> some View {
        if let feed {
            ZStack {
                VideoFeedTile(feed: feed)
                localPreview
            }
        } else {
            waitingLayer
                .overlay(alignment: .topTrailing) {
                    localPreview
                }
        }
    }

    private var waitingLayer: some View {
        Color.black
            .overlay {
                ProgressView()
                    .tint(.white)
            }
    }

    private var localPreview: some View {
        VStack {
            HStack {
                Spacer()
                if let track = room.localParticipant.firstCameraVideoTrack {
                    let previewWidth: CGFloat = localVideoMinimized ? 48 : 112
                    let previewHeight: CGFloat = localVideoMinimized ? 64 : 150
                    ZStack(alignment: .top) {
                        SwiftUIVideoView(track, layoutMode: .fit, mirrorMode: .mirror)
                            .frame(width: previewWidth, height: previewHeight)
                            .background(Color.black)
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                            .contentShape(RoundedRectangle(cornerRadius: 12))
                            .onTapGesture {
                                withAnimation(.spring(response: 0.25, dampingFraction: 0.86)) {
                                    localVideoMinimized.toggle()
                                }
                            }
                        HStack {
                            Button {
                                withAnimation(.spring(response: 0.25, dampingFraction: 0.86)) {
                                    localVideoMinimized.toggle()
                                }
                            } label: {
                                Image(systemName: localVideoMinimized ? "arrow.up.left.and.arrow.down.right" : "arrow.down.right.and.arrow.up.left")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.white)
                                    .padding(7)
                                    .background(.ultraThinMaterial, in: Circle())
                            }
                            .accessibilityLabel(localVideoMinimized ? "call_reopen".localized(for: Locale.current) : "call_minimize".localized(for: Locale.current))

                            Spacer()

                            if canFlipCamera && !localVideoMinimized {
                                Button(action: onFlipCamera) {
                                    Image(systemName: "camera.rotate")
                                        .font(.body)
                                        .foregroundStyle(.white)
                                        .padding(8)
                                        .background(.ultraThinMaterial, in: Circle())
                                }
                                .accessibilityLabel(flipAccessibilityLabel)
                            }
                        }
                        .padding(6)
                    }
                    .padding(12)
                }
            }
            Spacer()
        }
    }

    private func gridColumnCount(for count: Int, container: CGSize) -> Int {
        if count <= 1 { return 1 }
        if count == 2 && container.height > container.width { return 1 }
        if count <= 4 { return 2 }
        return 3
    }
}

private struct VideoFeedTile: View {
    let feed: VideoFeed

    var body: some View {
        SwiftUIVideoView(feed.track, layoutMode: .fit, mirrorMode: feed.isLocal ? .mirror : .auto)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.black)
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay(alignment: .topLeading) {
                if feed.isSpeaking {
                    Image(systemName: "waveform")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.white)
                        .padding(7)
                        .background(MessengerTheme.accent.opacity(0.85), in: Circle())
                        .padding(8)
                }
            }
    }
}
