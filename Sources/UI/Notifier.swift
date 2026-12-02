import AppKit
import UserNotifications

/// System notifications with buttons, for the post-call questions (naming voices, filing the note).
/// Falls back to `.open` (show the panel straight away) when notifications are off or unavailable.
final class Notifier: NSObject, UNUserNotificationCenterDelegate {
    enum Response { case primary, open, dismiss }

    enum Kind: String {
        case speakers = "parley.speakers"
        case filing = "parley.filing"
    }

    private var handlers: [String: (Response) -> Void] = [:]
    private var expiries: [String: DispatchWorkItem] = [:]
    /// An answer that comes after the pipeline moved on (or after a relaunch), with the session folder
    /// the notification was about. The notification stays in Notification Center until then.
    var onLateAnswer: ((Kind, String, Response) -> Void)?

    /// UNUserNotificationCenter traps without a bundle (a bare build/Parley binary).
    private var center: UNUserNotificationCenter? {
        Bundle.main.bundleIdentifier == nil ? nil : UNUserNotificationCenter.current()
    }

    func start() {
        guard let center else { return }
        center.delegate = self
        let dismiss = UNNotificationAction(identifier: "dismiss", title: "Dismiss")
        let speakers = UNNotificationCategory(
            identifier: Kind.speakers.rawValue,
            actions: [UNNotificationAction(identifier: "open", title: "Name Voices…", options: .foreground), dismiss],
            intentIdentifiers: [], options: .customDismissAction)
        let filing = UNNotificationCategory(
            identifier: Kind.filing.rawValue,
            actions: [UNNotificationAction(identifier: "primary", title: "Save"),
                      UNNotificationAction(identifier: "open", title: "Choose…", options: .foreground), dismiss],
            intentIdentifiers: [], options: .customDismissAction)
        center.setNotificationCategories([speakers, filing])
        center.requestAuthorization(options: [.alert, .sound]) { ok, error in
            if !ok { Log.warn("Notifications not allowed\(error.map { ": \($0.localizedDescription)" } ?? ""); Parley will open its panels directly"); return }
            center.getNotificationSettings { settings in
                // Banners leave the screen after a few seconds; Alerts stay until answered.
                if settings.alertStyle != .alert { Log.info("Notification style is \(settings.alertStyle == .banner ? "Banners" : "None"); Alerts keep the questions on screen") }
            }
        }
    }

    /// Posts a notification and calls `handler` once on main: the action picked, `.open` when the body
    /// is clicked or notifications are off, `.dismiss` when closed, `onExpiry` after `expiry` seconds unanswered.
    /// An expired notification stays in Notification Center; answering it then goes to `onLateAnswer`.
    func ask(_ kind: Kind, session: Session, title: String, body: String, expiry: TimeInterval, onExpiry: Response = .dismiss,
             handler: @escaping (Response) -> Void) {
        guard let center else { handler(.open); return }
        center.getNotificationSettings { settings in
            DispatchQueue.main.async {
                guard settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional else {
                    handler(.open); return
                }
                let id = UUID().uuidString
                let content = UNMutableNotificationContent()
                content.title = title
                content.body = body
                content.sound = .default
                content.categoryIdentifier = kind.rawValue
                content.userInfo = ["session": session.directory]
                self.handlers[id] = handler
                let expire = DispatchWorkItem {
                    Log.info("Notification unanswered after \(Int(expiry / 60)) min")
                    self.resolve(id, onExpiry)
                }
                self.expiries[id] = expire
                DispatchQueue.main.asyncAfter(deadline: .now() + expiry, execute: expire)
                center.add(UNNotificationRequest(identifier: id, content: content, trigger: nil)) { error in
                    guard let error else { return }
                    Log.warn("Could not post notification: \(error.localizedDescription)")
                    DispatchQueue.main.async { self.resolve(id, .open) }
                }
            }
        }
    }

    private func resolve(_ id: String, _ response: Response) {
        expiries.removeValue(forKey: id)?.cancel()
        handlers.removeValue(forKey: id)?(response)
    }

    // MARK: UNUserNotificationCenterDelegate

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        let id = response.notification.request.identifier
        let picked: Response
        switch response.actionIdentifier {
        case "primary": picked = .primary
        case "open", UNNotificationDefaultActionIdentifier: picked = .open
        default: picked = .dismiss
        }
        let kind = Kind(rawValue: response.notification.request.content.categoryIdentifier)
        let folder = response.notification.request.content.userInfo["session"] as? String
        DispatchQueue.main.async {
            if self.handlers[id] != nil { self.resolve(id, picked) }
            else if let kind, let folder { self.onLateAnswer?(kind, folder, picked) }
            completionHandler()
        }
    }

    /// A menu bar app counts as frontmost while a panel is up; show the banner anyway.
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound, .list])
    }
}
