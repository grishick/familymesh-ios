import UserNotifications

enum AppNotificationCleaner {
    static func clearDeliveredNotificationsAndBadge() {
        let center = UNUserNotificationCenter.current()
        center.removeAllDeliveredNotifications()
        center.setBadgeCount(0) { _ in }
    }
}
