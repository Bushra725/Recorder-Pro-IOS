import FirebaseInAppMessaging
import FirebaseMessaging
import Foundation
import UIKit
import UserNotifications

/// Firebase Cloud Messaging (push) + Firebase In-App Messaging for iOS.
///
/// * APNs registration happens at launch; the FCM token is refreshed through
///   `MessagingDelegate` and every device joins the `all_users` / `ios_users`
///   topics so campaigns from the console reach it.
/// * The notification permission is asked **once**, on the home screen, a few
///   seconds after the ATT / consent prompts (`push_prompt_delay_seconds`),
///   never on top of another system dialog.
/// * Foreground pushes are shown as banners; taps are logged and deep-link
///   through `PushManager.handleDeepLink` (`screenrecpro://paywall`, `record`,
///   `edit`, `settings`).
/// * In-App Messaging impressions / clicks / dismissals go to GA4 as
///   `select_content` with `content_type = in_app_message`.
final class PushManager: NSObject {
    static let shared = PushManager()

    static let topics = ["all_users", "ios_users"]
    private(set) var fcmToken: String?
    private var promptScheduled = false

    // MARK: - Launch

    func configure(application: UIApplication) {
        UNUserNotificationCenter.current().delegate = self
        Messaging.messaging().delegate = self
        InAppMessaging.inAppMessaging().delegate = self
        InAppMessaging.inAppMessaging().messageDisplaySuppressed = false
        application.registerForRemoteNotifications()
    }

    /// Ask for the notification permission once (sheet: `permission_event`,
    /// permission_type = notifications, trigger_source = auto_on_launch).
    func requestAuthorizationIfNeeded(after delay: TimeInterval) {
        guard !promptScheduled else { return }
        promptScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            Task { @MainActor in self?.requestWhenQuiet(retriesLeft: 20) }
        }
    }

    /// Only ask when nothing else is going on: app active, no recording or
    /// capture request pending, no sheet / alert / system picker presented,
    /// no full-screen ad. Otherwise look again in 30 s. A permission dialog
    /// that lands on top of the broadcast sheet or the microphone prompt makes
    /// iOS auto-deny one of them.
    @MainActor
    private func requestWhenQuiet(retriesLeft: Int) {
        let root = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first(where: \.isKeyWindow)?.rootViewController
        let quiet = UIApplication.shared.applicationState == .active
            && !RecordingController.shared.isBusy
            && !RecordingController.shared.captureRequestPending
            && !AdsManager.shared.isFullscreenActive
            && Router.shared.route == nil
            && Router.shared.paywall == nil
            && root?.presentedViewController == nil
        if quiet {
            requestAuthorizationNow()
        } else if retriesLeft > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in
                Task { @MainActor in self?.requestWhenQuiet(retriesLeft: retriesLeft - 1) }
            }
        }
    }

    private func requestAuthorizationNow() {
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            switch settings.authorizationStatus {
            case .notDetermined:
                let attempt = PermissionAttempts.next("notifications")
                AppAnalytics.permission(type: "notifications", status: "prompt_shown",
                                        feature: AppAnalytics.Feature.navigation,
                                        trigger: "auto_on_launch", attempt: attempt)
                UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .badge, .sound]) { granted, error in
                    AppAnalytics.permission(type: "notifications", status: granted ? "granted" : "denied",
                                            feature: AppAnalytics.Feature.navigation,
                                            trigger: "auto_on_launch", attempt: attempt)
                    if let error {
                        AppAnalytics.appError(category: "push_error", code: "UN_AUTH_\((error as NSError).code)",
                                              message: error.localizedDescription, trigger: "auto_on_launch")
                    }
                    DispatchQueue.main.async { UIApplication.shared.registerForRemoteNotifications() }
                }
            case .denied:
                break
            default:
                DispatchQueue.main.async { UIApplication.shared.registerForRemoteNotifications() }
            }
        }
    }

    // MARK: - APNs callbacks (forwarded from AppDelegate)

    func didRegister(deviceToken: Data) {
        Messaging.messaging().apnsToken = deviceToken
    }

    func didFailToRegister(error: Error) {
        AppAnalytics.appError(category: "push_error", code: "APNS_REGISTER_\((error as NSError).code)",
                              message: error.localizedDescription, trigger: "auto_on_launch")
    }

    // MARK: - Deep links

    /// `screenrecpro://<destination>` from a push payload (`deep_link` key) or an
    /// In-App Messaging action URL.
    @MainActor
    static func handleDeepLink(_ raw: String?) {
        guard let raw, let url = URL(string: raw) else { return }
        let destination = (url.host ?? url.path).trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
        switch destination {
        case "paywall", "pro", "upgrade":
            Router.shared.paywall = .general
        case "settings":
            NotificationCenter.default.post(name: .srpOpenTab, object: "settings")
        case "edit", "tools":
            NotificationCenter.default.post(name: .srpOpenTab, object: "edit")
        case "record":
            NotificationCenter.default.post(name: .srpOpenTab, object: "record")
        default:
            if url.scheme == "https" || url.scheme == "http" { UIApplication.shared.open(url) }
        }
    }
}

extension Notification.Name {
    /// Object: "settings" | "edit" | "record" — HomeView switches tab / opens the record sheet.
    static let srpOpenTab = Notification.Name("srp.openTab")
}

// MARK: - UNUserNotificationCenterDelegate

extension PushManager: UNUserNotificationCenterDelegate {
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        let info = notification.request.content.userInfo
        _ = Messaging.messaging().appDidReceiveMessage(info)
        AppAnalytics.selectContent(type: "push_notification", itemId: "notification_received_foreground",
                                   feature: AppAnalytics.Feature.navigation,
                                   value: Self.campaign(info))
        completionHandler([.banner, .list, .sound, .badge])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        let info = response.notification.request.content.userInfo
        _ = Messaging.messaging().appDidReceiveMessage(info)
        AppAnalytics.selectContent(type: "push_notification", itemId: "notification_opened",
                                   feature: AppAnalytics.Feature.navigation,
                                   value: Self.campaign(info))
        let link = (info["deep_link"] as? String) ?? (info["link"] as? String)
        Task { @MainActor in PushManager.handleDeepLink(link) }
        completionHandler()
    }

    private static func campaign(_ info: [AnyHashable: Any]) -> String {
        if let c = info["campaign"] as? String { return c }
        if let c = info["gcm.notification.title"] as? String { return String(c.prefix(40)) }
        if let c = info["google.c.a.c_l"] as? String { return c }   // FCM console campaign label
        return "none"
    }
}

// MARK: - MessagingDelegate

extension PushManager: MessagingDelegate {
    func messaging(_ messaging: Messaging, didReceiveRegistrationToken fcmToken: String?) {
        self.fcmToken = fcmToken
        guard let fcmToken, !fcmToken.isEmpty else { return }
        UserDefaults.standard.set(fcmToken, forKey: "fcm_token")
        for topic in Self.topics {
            messaging.subscribe(toTopic: topic) { error in
                if let error {
                    AppAnalytics.appError(category: "push_error", code: "FCM_TOPIC_\((error as NSError).code)",
                                          message: "subscribe \(topic): \(error.localizedDescription)",
                                          trigger: "auto_on_launch")
                }
            }
        }
        #if DEBUG
        print("[FCM] token: \(fcmToken)")
        #endif
    }
}

// MARK: - InAppMessagingDisplayDelegate

extension PushManager: InAppMessagingDisplayDelegate {
    func impressionDetected(for inAppMessage: InAppMessagingDisplayMessage) {
        AppAnalytics.selectContent(type: "in_app_message", itemId: "iam_impression",
                                   feature: AppAnalytics.Feature.navigation,
                                   value: inAppMessage.campaignInfo.campaignName)
    }

    func messageClicked(_ inAppMessage: InAppMessagingDisplayMessage, with action: InAppMessagingAction) {
        AppAnalytics.selectContent(type: "in_app_message", itemId: "iam_clicked",
                                   feature: AppAnalytics.Feature.navigation,
                                   value: inAppMessage.campaignInfo.campaignName)
        let link = action.actionURL?.absoluteString
        Task { @MainActor in PushManager.handleDeepLink(link) }
    }

    func messageDismissed(_ inAppMessage: InAppMessagingDisplayMessage,
                          dismissType: InAppMessagingDismissType) {
        AppAnalytics.selectContent(type: "in_app_message", itemId: "iam_dismissed",
                                   feature: AppAnalytics.Feature.navigation,
                                   value: inAppMessage.campaignInfo.campaignName)
    }

    func displayError(for inAppMessage: InAppMessagingDisplayMessage, error: Error) {
        AppAnalytics.appError(category: "push_error", code: "IAM_DISPLAY_\((error as NSError).code)",
                              message: error.localizedDescription, trigger: "auto_in_app_message")
    }
}
