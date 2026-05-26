import CallKit
import Foundation

/// Bridges relay-driven incoming rings to the system call UI; answers/declines route back into ``AppViewModel``.
///
/// CallKit invokes delegate methods on the queue passed to ``CXProvider/init(configuration:)`` (main).
/// Only that queue touches ``uuidByCallId`` / ``callIdByUUID``; `@unchecked Sendable` documents manual synchronization.
final class FamilyMeshCallKitAdapter: NSObject, CXProviderDelegate, @unchecked Sendable {
    static let shared = FamilyMeshCallKitAdapter()

    var onAnsweredCallId: (@Sendable (_ callId: String) async -> Void)?
    var onDeclinedCallId: (@Sendable (_ callId: String) async -> Void)?

    private var provider: CXProvider
    private let callController = CXCallController()
    private var uuidByCallId = [String: UUID]()
    private var callIdByUUID = [UUID: String]()
    private var uiOnlyEndUUIDs = Set<UUID>()

    private override init() {
        provider = CXProvider(configuration: Self.makeProviderConfiguration())
        super.init()
        provider.setDelegate(self, queue: .main)
    }

    private static func makeProviderConfiguration() -> CXProviderConfiguration {
        // iOS 14+: `init(localizedName:)` is deprecated; name comes from the app’s bundle display name.
        let cfg = CXProviderConfiguration()
        cfg.supportsVideo = true
        cfg.maximumCallsPerCallGroup = 2
        cfg.maximumCallGroups = 2
        cfg.includesCallsInRecents = true
        let raw = UserDefaults.standard.string(forKey: IncomingCallRingtone.userDefaultsKey)
        if let sound = IncomingCallRingtone.callKitBundleSoundFileName(for: IncomingCallRingtone.normalize(raw)) {
            cfg.ringtoneSound = sound
        }
        return cfg
    }

    /// Recreates the CallKit provider when the user changes the ringtone (only safe when no calls are tracked).
    func reloadRingtoneConfigurationIfIdle() {
        guard uuidByCallId.isEmpty, callIdByUUID.isEmpty else { return }
        let newProv = CXProvider(configuration: Self.makeProviderConfiguration())
        newProv.setDelegate(self, queue: .main)
        provider.invalidate()
        provider = newProv
    }

    func reportIncoming(callId: String, callerLabel: String, hasVideo: Bool) {
        let uuid = UUID()
        uuidByCallId[callId] = uuid
        callIdByUUID[uuid] = callId
        let update = CXCallUpdate()
        update.remoteHandle = CXHandle(type: .generic, value: callerLabel)
        update.hasVideo = hasVideo
        provider.reportNewIncomingCall(with: uuid, update: update) { err in
            if let err {
                NSLog("CallKit reportNewIncomingCall failed: \(err.localizedDescription)")
            }
        }
    }

    /// Removes the CallKit shell without signaling the relay (answer/decline paths already sent wire control).
    func endCallUIOnly(callId: String) {
        let resolvedKey: String
        if uuidByCallId[callId] != nil {
            resolvedKey = callId
        } else if let k = uuidByCallId.keys.first(where: { Self.idsMatch($0, callId) }) {
            resolvedKey = k
        } else {
            return
        }
        guard let uuid = uuidByCallId.removeValue(forKey: resolvedKey) else { return }
        callIdByUUID.removeValue(forKey: uuid)
        uiOnlyEndUUIDs.insert(uuid)
        let action = CXEndCallAction(call: uuid)
        let tx = CXTransaction(action: action)
        callController.request(tx) { err in
            if err != nil {
                DispatchQueue.main.async {
                    FamilyMeshCallKitAdapter.shared.uiOnlyEndUUIDs.remove(uuid)
                }
            }
        }
    }

    private static func idsMatch(_ a: String, _ b: String) -> Bool {
        let na = a.replacingOccurrences(of: "-", with: "").lowercased()
        let nb = b.replacingOccurrences(of: "-", with: "").lowercased()
        return na == nb
    }

    func providerDidReset(_: CXProvider) {
        uuidByCallId.removeAll()
        callIdByUUID.removeAll()
        uiOnlyEndUUIDs.removeAll()
    }

    func provider(_: CXProvider, perform action: CXAnswerCallAction) {
        let callId = callIdByUUID[action.callUUID] ?? ""
        action.fulfill()
        let handler = onAnsweredCallId
        Task { @MainActor in
            await handler?(callId)
        }
    }

    func provider(_: CXProvider, perform action: CXEndCallAction) {
        let uuid = action.callUUID
        let callId = callIdByUUID.removeValue(forKey: uuid) ?? ""
        uuidByCallId.removeValue(forKey: callId)
        if uiOnlyEndUUIDs.remove(uuid) != nil {
            action.fulfill()
            return
        }
        action.fulfill()
        let handler = onDeclinedCallId
        Task { @MainActor in
            await handler?(callId)
        }
    }
}
