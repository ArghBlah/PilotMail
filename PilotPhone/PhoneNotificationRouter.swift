import Foundation
import UIKit
import UserNotifications

// MARK: - iPhone Notification Routing & Quick Actions (iPhone 5.2)
//
// Tapping a to-do notification opens that to-do directly in the To-dos tab.
// Long-pressing / pulling down a to-do notification offers Mark Done and Snooze 1 hour.

final class PhoneAppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.setNotificationCategories([PhoneNotificationRouter.todoCategory])
        return true
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .sound, .list]
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                didReceive response: UNNotificationResponse) async {
        PhoneNotificationRouter.shared.handle(response)
    }
}

@MainActor @Observable
final class PhoneNotificationRouter {
    static let shared = PhoneNotificationRouter()

    static let todoCategoryID = "PILOT_TODO"
    static let doneActionID = "PILOT_TODO_DONE"
    static let snoozeActionID = "PILOT_TODO_SNOOZE_1H"

    static var todoCategory: UNNotificationCategory {
        let done = UNNotificationAction(identifier: doneActionID, title: "Mark Done", options: [])
        let snooze = UNNotificationAction(identifier: snoozeActionID, title: "Snooze 1 hour", options: [])
        return UNNotificationCategory(identifier: todoCategoryID, actions: [done, snooze], intentIdentifiers: [], options: [])
    }

    enum Target: Equatable {
        case todo(String)
        case renew
    }

    var pending: Target?

    private init() {}

    func handle(_ response: UNNotificationResponse) {
        let req = response.notification.request
        let info = req.content.userInfo
        let kind = info["kind"] as? String
        let actionID = response.actionIdentifier

        // Renew reminder
        if req.identifier.hasPrefix("pilot-expiry-") || kind == "renew" {
            pending = .renew
            return
        }

        // To-do notification (from userInfo or fallback from identifier "todo-remind|<id>" / "todo-due|<id>")
        let todoID: String? = (info["id"] as? String) ?? {
            let parts = req.identifier.split(separator: "|", maxSplits: 1).map(String.init)
            guard parts.count == 2, parts[0].hasPrefix("todo-") else { return nil }
            return parts[1]
        }()

        guard let todoID else { return }

        switch actionID {
        case Self.doneActionID:
            if let item = PhoneTodos.shared.live.first(where: { $0.id == todoID }), !item.done {
                PhoneTodos.shared.toggleDone(item)
            }
        case Self.snoozeActionID:
            if let item = PhoneTodos.shared.live.first(where: { $0.id == todoID }) {
                item.remindAt = Date().addingTimeInterval(3600)
                PhoneTodos.shared.save()
                PhoneTodos.shared.schedule(item)
            }
        default:
            pending = .todo(todoID)
        }
    }
}
