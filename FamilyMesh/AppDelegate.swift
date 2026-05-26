import UIKit
import UserNotifications

extension Notification.Name {
    /// Hex string (64 chars) from `Data` device token.
    static let familyMeshApnsTokenHex = Notification.Name("familyMesh.apnsTokenHex")
    /// `object` is `String` (localized error). Simulator / missing Push capability / bad entitlements.
    static let familyMeshApnsRegistrationFailed = Notification.Name("familyMesh.apnsRegistrationFailed")
}

final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    /// Weak link so push delivery can trigger a relay sync without retaining the view model.
    static weak var viewModel: AppViewModel?

    /// Launched from a terminated state because of a remote notification (silent wake).
    private static var pendingWakeFromRemoteLaunch = false
    /// `fm.kind` from cold launch notification payload (feral PIN hint).
    private static var pendingFmKindFromNotificationLaunch: String?
    /// `didReceiveRemoteNotification` can run before SwiftUI constructs `AppViewModel` — queue completions until `bindViewModel`.
    private static var pendingFetchCompletions: [(UIBackgroundFetchResult) -> Void] = []

    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        if launchOptions?[UIApplication.LaunchOptionsKey.remoteNotification] != nil {
            AppNotificationCleaner.clearDeliveredNotificationsAndBadge()
            Self.pendingWakeFromRemoteLaunch = true
            if let remote = launchOptions?[UIApplication.LaunchOptionsKey.remoteNotification] as? [AnyHashable: Any] {
                let fm = remote["fm"] as? [String: Any]
                Self.pendingFmKindFromNotificationLaunch = fm?["kind"] as? String
            }
        }
        return true
    }

    /// Call once from `AppViewModel.init` after the object graph is ready (replaces assigning `viewModel` directly).
    static func bindViewModel(_ vm: AppViewModel) {
        viewModel = vm
        Task { @MainActor in
            await flushPendingRemoteWakeIfNeeded()
        }
    }

    @MainActor
    private static func flushPendingRemoteWakeIfNeeded() async {
        guard let vm = viewModel else { return }
        let fromLaunch = pendingWakeFromRemoteLaunch
        pendingWakeFromRemoteLaunch = false
        let fmLaunch = pendingFmKindFromNotificationLaunch
        pendingFmKindFromNotificationLaunch = nil
        if let k = fmLaunch {
            vm.noteOsNotificationTap(fmKind: k)
        }
        let completions = pendingFetchCompletions
        pendingFetchCompletions.removeAll()
        guard fromLaunch || !completions.isEmpty else { return }
        await vm.syncMessagesForPushWake()
        for c in completions {
            c(.newData)
        }
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        let hex = deviceToken.map { String(format: "%02x", $0) }.joined()
        NotificationCenter.default.post(name: .familyMeshApnsTokenHex, object: hex)
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        NotificationCenter.default.post(name: .familyMeshApnsRegistrationFailed, object: error.localizedDescription)
    }

    func application(
        _ application: UIApplication,
        didReceiveRemoteNotification userInfo: [AnyHashable: Any],
        fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void
    ) {
        Task { @MainActor in
            guard let vm = Self.viewModel else {
                Self.pendingFetchCompletions.append(completionHandler)
                return
            }
            await vm.syncMessagesForPushWake()
            completionHandler(.newData)
        }
    }

    nonisolated func userNotificationCenter(
        _: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        if notification.request.content.categoryIdentifier == "familyMesh.newMessage" {
            completionHandler([.banner, .badge, .sound])
        } else {
            // Relay alert APNs (“New message”) and any other notifications while the app is foregrounded.
            completionHandler([.banner, .sound])
        }
    }

    nonisolated func userNotificationCenter(
        _: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let userInfo = response.notification.request.content.userInfo
        let fm = userInfo["fm"] as? [String: Any]
        let kind = fm?["kind"] as? String
        AppNotificationCleaner.clearDeliveredNotificationsAndBadge()
        Task { @MainActor in
            Self.viewModel?.noteOsNotificationTap(fmKind: kind)
        }
        completionHandler()
    }
}
