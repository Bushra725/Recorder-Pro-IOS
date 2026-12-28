import FirebaseInAppMessaging
import FirebaseInstallations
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

    /// Firebase Installation ID — the "test device" id for In-App Messaging and
    /// Remote Config test campaigns (Firebase Console asks for it).
    func fetchInstallationID(_ done: @escaping (String?) -> Void) {
        Installations.installations().installationID { id, error in
            if let error {
                AppAnalytics.appError(category: "push_error", code: "FID_\((error as NSError).code)",
                                      message: error.localizedDescription, trigger: "debug_chip")
            }
            DispatchQueue.main.async { done(id) }
        }
    }

    // MARK: - Launch

    func configure(application: UIApplication) {
        UNUserNotificationCenter.current().delegate = self
        Messaging.messaging().isAutoInitEnabled = true
        Messaging.messaging().delegate = self
        InAppMessaging.inAppMessaging().automaticDataCollectionEnabled = true
        InAppMessaging.inAppMessaging().delegate = self
        InAppMessaging.inAppMessaging().messageDisplaySuppressed = false
        // Installation ID must exist before a console "Test on device" campaign
        // can target this phone. Fetching it at launch also wakes FIAM.
        fetchInstallationID { _ in }
        application.registerForRemoteNotifications()
        refreshFCMTokenIfPossible()
    }

    /// SwiftUI can miss the first APNs callback; re-register whenever the app
    /// is active so FCM and In-App Messaging both see a live foreground session.
    func applicationDidBecomeActive() {
        InAppMessaging.inAppMessaging().messageDisplaySuppressed = false
        UIApplication.shared.registerForRemoteNotifications()
        refreshFCMTokenIfPossible()
    }

    func handleRemoteNotification(_ userInfo: [AnyHashable: Any]) {
        _ = Messaging.messaging().appDidReceiveMessage(userInfo)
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
            DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
                Task { @MainActor in self?.requestWhenQuiet(retriesLeft: retriesLeft - 1) }
            }
        } else if UIApplication.shared.applicationState == .active {
            // Consent / ATT can keep a presented controller around longer than
            // the retry window. Ask anyway once the app is in the foreground
            // so push is not left permanently unauthorised.
            requestAuthorizationNow()
        }
    }

    /// Explicit user intent (Settings › Notifications, debug chip): ask right
    /// now; if already denied, open the system Settings page.
    @MainActor
    func requestOrOpenSettings() {
        UNUserNotificationCenter.current().getNotificationSettings { [weak self] settings in
            DispatchQueue.main.async {
                switch settings.authorizationStatus {
                case .notDetermined:
                    self?.requestAuthorizationNow(trigger: "feature_click")
                case .denied:
                    AppAnalytics.permission(type: "notifications", status: "settings_redirect",
                                            feature: AppAnalytics.Feature.navigation, trigger: "feature_click",
                                            popup: "settings_redirect_popup")
                    AdsManager.shared.suppressAppOpenBriefly()
                    UIApplication.shared.open(URL(string: UIApplication.openSettingsURLString)!)
                default:
                    UIApplication.shared.registerForRemoteNotifications()
                    RecordingController.shared.notice = L("ios_notifications_on")
                }
            }
        }
    }

    private func requestAuthorizationNow(trigger: String = "auto_on_launch") {
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            switch settings.authorizationStatus {
            case .notDetermined:
                let attempt = PermissionAttempts.next("notifications")
                AppAnalytics.permission(type: "notifications", status: "prompt_shown",
                                        feature: AppAnalytics.Feature.navigation,
                                        trigger: trigger, attempt: attempt)
                UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .badge, .sound]) { granted, error in
                    AppAnalytics.permission(type: "notifications", status: granted ? "granted" : "denied",
                                            feature: AppAnalytics.Feature.navigation,
                                            trigger: trigger, attempt: attempt)
                    if let error {
                        AppAnalytics.appError(category: "push_error", code: "UN_AUTH_\((error as NSError).code)",
                                              message: error.localizedDescription, trigger: "auto_on_launch")
                    }
                    DispatchQueue.main.async {
                        UIApplication.shared.registerForRemoteNotifications()
                        self.refreshFCMTokenIfPossible()
                    }
                }
            case .denied:
                break
            default:
                DispatchQueue.main.async {
                    UIApplication.shared.registerForRemoteNotifications()
                    self.refreshFCMTokenIfPossible()
                }
            }
        }
    }

    // MARK: - APNs callbacks (forwarded from AppDelegate)

    private(set) var apnsTokenHex: String?
    private(set) var apnsError: String?

    func didRegister(deviceToken: Data) {
        // Proxy swizzling is off for SwiftUI, so FCM only learns the APNs
        // token here. Debug builds talk to sandbox APNs; Release/TestFlight
        // talk to production.
        #if DEBUG
        Messaging.messaging().setAPNSToken(deviceToken, type: .sandbox)
        #else
        Messaging.messaging().setAPNSToken(deviceToken, type: .prod)
        #endif
        apnsTokenHex = deviceToken.map { String(format: "%02x", $0) }.joined()
        apnsError = nil
        refreshFCMTokenIfPossible()
        #if DEBUG
        print("[APNs] token: \(apnsTokenHex ?? "")")
        #endif
    }

    private func refreshFCMTokenIfPossible() {
        Messaging.messaging().token { [weak self] token, error in
            if let token, !token.isEmpty {
                self?.fcmToken = token
                UserDefaults.standard.set(token, forKey: "fcm_token")
            }
            // Token fetch fails until APNs has answered; that is expected at launch.
            if let error, self?.apnsTokenHex != nil {
                AppAnalytics.appError(category: "push_error", code: "FCM_TOKEN_\((error as NSError).code)",
                                      message: error.localizedDescription, trigger: "auto_on_launch")
            }
        }
    }

    func didFailToRegister(error: Error) {
        apnsError = error.localizedDescription
        AppAnalytics.appError(category: "push_error", code: "APNS_REGISTER_\((error as NSError).code)",
                              message: error.localizedDescription, trigger: "auto_on_launch")
        #if DEBUG
        print("[APNs] register failed: \(error.localizedDescription)")
        Task { @MainActor in
            RecordingController.shared.notice = "Push APNs failed: \(error.localizedDescription)"
        }
        #endif
    }

    // MARK: - Debug helpers (home top-bar chip)

    /// One-line status of the whole push chain, plus the full report on the clipboard.
    func debugReport(_ done: @escaping (String) -> Void) {
        UNUserNotificationCenter.current().getNotificationSettings { [weak self] settings in
            let auth: String
            switch settings.authorizationStatus {
            case .authorized: auth = "authorized"
            case .denied: auth = "DENIED"
            case .notDetermined: auth = "not asked"
            case .provisional: auth = "provisional"
            case .ephemeral: auth = "ephemeral"
            @unknown default: auth = "unknown"
            }
            let apns = self?.apnsTokenHex != nil ? "yes" : (self?.apnsError.map { "FAILED (\($0))" } ?? "no (not yet)")
            let fcm = (self?.fcmToken ?? UserDefaults.standard.string(forKey: "fcm_token")) ?? ""
            #if DEBUG
            let env = "development (sandbox APNs)"
            #else
            let env = "production"
            #endif
            let full = [
                "Push diagnostics",
                "permission: \(auth)",
                "APNs token: \(self?.apnsTokenHex ?? (self?.apnsError ?? "none"))",
                "FCM token: \(fcm.isEmpty ? "none" : fcm)",
                "aps-environment: \(env)",
                "bundle: \(Bundle.main.bundleIdentifier ?? "?")"
            ].joined(separator: "\n")
            DispatchQueue.main.async {
                UIPasteboard.general.string = full
                done("Push: perm \(auth) · APNs \(apns) · FCM \(fcm.isEmpty ? "no" : "yes") — report copied")
            }
        }
    }

    /// In-App Messaging test hook: fires the programmatic trigger event
    /// `iam_test` (create a campaign in Firebase Console with trigger
    /// "Custom event → iam_test" and the phone added as a test device, then tap
    /// the IAM chip). Also logs the Analytics event of the same name so an
    /// Analytics-event trigger works too.
    func debugTriggerInAppMessage() {
        InAppMessaging.inAppMessaging().messageDisplaySuppressed = false
        InAppMessaging.inAppMessaging().triggerEvent("iam_test")
        AppAnalytics.log("iam_test")
    }

    /// Proves the display path (permission + delegate + banner) without a server:
    /// a local notification 5 s from now. Background the app to see the banner.
    func debugLocalTest() {
        let content = UNMutableNotificationContent()
        content.title = "ScreenRec Pro"
        content.body = "Local test notification — the display path works."
        content.sound = .default
        content.userInfo = ["deep_link": "screenrecpro://record", "campaign": "local_test"]
        let req = UNNotificationRequest(identifier: "srp.debug.local",
                                        content: content,
                                        trigger: UNTimeIntervalNotificationTrigger(timeInterval: 5, repeats: false))
        UNUserNotificationCenter.current().add(req) { error in
            if let error {
                AppAnalytics.appError(category: "push_error", code: "LOCAL_TEST_\((error as NSError).code)",
                                      message: error.localizedDescription, trigger: "debug_chip")
            }
        }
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
