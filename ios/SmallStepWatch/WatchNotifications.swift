import Foundation
import UserNotifications

/// Local reminders on the Watch. iPhone mirroring only appears when the phone is locked;
/// scheduling here keeps Done / Skip / free-time nudges on the wrist while the phone is in use.
@MainActor
final class WatchNotifications: NSObject, UNUserNotificationCenterDelegate {
    static let shared = WatchNotifications()

    private let center = UNUserNotificationCenter.current()
    private let outcomePrefix = "watch-outcome-"
    private let windowPrefix = "watch-window-"

    /// Set by WatchModel so notification taps can send Done / Skip / Snooze to the phone.
    var onOutcomeAction: ((UUID, WatchCommand) -> Void)?
    var onWindowTap: ((WatchWindowNudge) -> Void)?

    func start() {
        center.delegate = self
        registerCategories()
    }

    func requestPermission() async -> Bool {
        switch await center.notificationSettings().authorizationStatus {
        case .authorized, .provisional, .ephemeral: return true
        case .notDetermined:
            return (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false
        default: return false
        }
    }

    func registerCategories() {
        let done = UNNotificationAction(identifier: WatchNotify.Action.done, title: "Done", options: [.foreground])
        let skip = UNNotificationAction(identifier: WatchNotify.Action.skip, title: "Skip", options: [.foreground])
        let snooze = UNNotificationAction(
            identifier: WatchNotify.Action.snooze,
            title: "Snooze \(WatchNotify.snoozeMinutes) min",
            options: []
        )
        center.setNotificationCategories([
            UNNotificationCategory(identifier: WatchNotify.outcomeCategory, actions: [done, skip, snooze], intentIdentifiers: []),
            UNNotificationCategory(identifier: WatchNotify.outcomeLastCategory, actions: [done, skip], intentIdentifiers: []),
            UNNotificationCategory(identifier: WatchNotify.windowCategory, actions: [], intentIdentifiers: []),
        ])
    }

    /// Rebuild Watch-local alerts from the phone snapshot.
    func sync(from snapshot: WatchSnapshot) async {
        let pending = await center.pendingNotificationRequests().map(\.identifier)
            .filter { $0.hasPrefix(outcomePrefix) || $0.hasPrefix(windowPrefix) }
        center.removePendingNotificationRequests(withIdentifiers: pending)

        guard snapshot.remindersEnabled, snapshot.signedIn else { return }
        guard await requestPermission() else { return }

        // The phone omits fireDate when study rules suppress logging reminders
        // (for example, on a reminder-out day). Never invent a Watch reminder.
        if let pending = snapshot.pending, let fire = pending.fireDate {
            if fire > Date().addingTimeInterval(-60) {
                try? await center.add(outcomeRequest(pending, at: max(fire, Date().addingTimeInterval(1))))
            }
        }
        for nudge in snapshot.windowNudges where nudge.start > Date() {
            try? await center.add(windowRequest(nudge))
        }
    }

    private func outcomeRequest(_ pending: WatchPending, at date: Date) -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.title = "How did it go?"
        content.body = "Mark “\(pending.title)” done or skipped."
        content.sound = .default
        content.categoryIdentifier = pending.snoozes >= WatchNotify.maxSnoozes
            ? WatchNotify.outcomeLastCategory : WatchNotify.outcomeCategory
        content.userInfo = [
            "outcomeId": pending.outcomeId.uuidString,
            "title": pending.title,
            "durationMin": pending.durationMin,
            "snoozes": pending.snoozes,
        ]
        let seconds = max(1, Int(date.timeIntervalSinceNow))
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: TimeInterval(seconds), repeats: false)
        return UNNotificationRequest(identifier: outcomePrefix + pending.outcomeId.uuidString, content: content, trigger: trigger)
    }

    private func windowRequest(_ nudge: WatchWindowNudge) -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.title = "Free time"
        content.body = "\(nudge.label). Open SmallStep for ideas."
        content.sound = .default
        content.categoryIdentifier = WatchNotify.windowCategory
        content.userInfo = [
            "windowId": nudge.windowId.uuidString,
            "start": nudge.start.timeIntervalSince1970,
            "minutes": nudge.minutes,
            "label": nudge.label,
        ]
        let seconds = max(1, Int(nudge.start.timeIntervalSinceNow))
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: TimeInterval(seconds), repeats: false)
        return UNNotificationRequest(identifier: windowPrefix + nudge.id, content: content, trigger: trigger)
    }

    // MARK: UNUserNotificationCenterDelegate

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        // .alert works on watchOS 7; .banner/.list need newer OS.
        completionHandler([.alert, .sound])
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        let info = response.notification.request.content.userInfo
        Task { @MainActor in
            if let raw = info["windowId"] as? String, let windowId = UUID(uuidString: raw),
               let start = info["start"] as? Double, let minutes = info["minutes"] as? Int {
                if response.actionIdentifier == UNNotificationDefaultActionIdentifier {
                    let label = info["label"] as? String ?? "Free time"
                    onWindowTap?(WatchWindowNudge(
                        windowId: windowId, start: Date(timeIntervalSince1970: start),
                        minutes: minutes, label: label))
                }
                completionHandler()
                return
            }
            guard let raw = info["outcomeId"] as? String, let outcomeId = UUID(uuidString: raw) else {
                completionHandler(); return
            }
            switch response.actionIdentifier {
            case WatchNotify.Action.done:
                onOutcomeAction?(outcomeId, .done)
            case WatchNotify.Action.skip:
                onOutcomeAction?(outcomeId, .skip)
            case WatchNotify.Action.snooze:
                onOutcomeAction?(outcomeId, .snooze)
                await rescheduleSnooze(outcomeId: outcomeId, info: info)
            case UNNotificationDefaultActionIdentifier:
                // Open the app on the pending card; no remote command.
                break
            default:
                break
            }
            completionHandler()
        }
    }

    private func rescheduleSnooze(outcomeId: UUID, info: [AnyHashable: Any]) async {
        let title = info["title"] as? String ?? "Your break"
        let duration = info["durationMin"] as? Int ?? 10
        let snoozes = (info["snoozes"] as? Int ?? 0) + 1
        let pending = WatchPending(
            outcomeId: outcomeId, title: title, durationMin: duration,
            fireDate: Date().addingTimeInterval(Double(WatchNotify.snoozeMinutes) * 60),
            snoozes: snoozes
        )
        try? await center.add(outcomeRequest(pending, at: pending.fireDate!))
    }
}
