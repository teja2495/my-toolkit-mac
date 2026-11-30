import Foundation
import UserNotifications

/// Posts a single notification when the battery drops to the low threshold while unplugged.
/// It re-arms once a charger is connected or the level rises back above the threshold.
@MainActor
final class LowBatteryNotifier: NSObject, UNUserNotificationCenterDelegate {
    static let threshold: Double = 15

    private let center = UNUserNotificationCenter.current()
    private let notificationIdentifier = "system-health.low-battery"
    private var hasNotified = false

    func start() {
        center.delegate = self
        center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    func stop() {
        hasNotified = false
        center.removeDeliveredNotifications(withIdentifiers: [notificationIdentifier])
    }

    func evaluate(_ snapshot: SystemHealthSnapshot) {
        guard let level = snapshot.batteryLevel else { return }
        let percent = level.rounded()
        let isLow = snapshot.batteryIsCharging != true && percent <= Self.threshold

        guard isLow else {
            if hasNotified {
                hasNotified = false
                center.removeDeliveredNotifications(withIdentifiers: [notificationIdentifier])
            }
            return
        }

        guard !hasNotified else { return }
        hasNotified = true

        let content = UNMutableNotificationContent()
        content.title = "Low Battery"
        content.body = "Battery is at \(Int(percent))%. Connect a charger."
        content.sound = .default

        let request = UNNotificationRequest(identifier: notificationIdentifier, content: content, trigger: nil)
        center.add(request)
    }

    // Show the banner even when Toolkit is the active app (e.g. the popover is open).
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound])
    }
}
