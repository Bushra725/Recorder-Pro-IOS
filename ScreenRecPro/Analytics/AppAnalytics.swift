import AppTrackingTransparency
import FirebaseAnalytics
import Foundation

/// GA4 / Firebase Analytics for ScreenRec Pro — iOS.
///
/// Event names, parameters and values follow the shared product analytics
/// sheet (same taxonomy as the Android build):
///
///   app_session_start                new session after close / 30 min idle (session_no)
///   screen_view / screen_exit        every main screen and sub-screen (ScreenTracker)
///   select_content                   every button / tab / toggle / chip / card tap
///   feature_start → feature_step_progress → feature_complete   every tool funnel
///   custom_ads                       every ad request / load / show / click / dismiss
///   permission_event                 ATT, UMP consent, mic, camera, photos, notifications
///   tutorial_begin / onboarding_step / tutorial_complete
///   view_promotion / begin_checkout / purchase / subscription_event
///   app_error                        with breadcrumbs (previous_screen / previous_action)
///   user properties                  app_sessions, subscription_tier, is_paying_user
///
/// Booleans are sent as "true" / "false" strings. Counts, seconds and sizes
/// are numeric so they can be registered as GA4 custom metrics.
enum AppAnalytics {
    // MARK: - Vocabulary

    /// `feature_category` values. `general_navigation` for non-tool screens.
    enum Feature {
        static let navigation = "general_navigation"
        static let recording = "screen_recording"
        static let screenshot = "screenshot"
        static let videoEditor = "video_editor"
        static let aiEdit = "ai_edit"
        static let captions = "auto_captions"
        static let merge = "video_merge"
        static let trim = "video_trim"
        static let compress = "video_compress"
        static let gif = "video_to_gif"
        static let photoEditor = "photo_editor"
        static let brush = "brush"
        static let facecam = "facecam"
        static let fileTransfer = "file_transfer"
        static let rewardedUnlock = "rewarded_unlock"
        static let subscription = "subscription"
        static let ads = "ads"
    }

    /// `screen_name` values.
    enum Screen {
        static let splash = "splash_screen"
        static let onboarding = "onboarding_screen"
        /// One GA4 screen per onboarding panel so each page gets its own
        /// `screen_view` / `screen_exit`.
        static func onboardingPage(_ step: Int) -> String { "onboarding_screen_\(step)" }
        static let homeVideo = "home_dashboard"
        static let homePhoto = "photo_tab_screen"
        static let homeEdit = "edit_tools_screen"
        static let settings = "settings_screen"
        static let paywall = "paywall_screen"
        static let player = "video_player_screen"
        static let photoViewer = "photo_viewer_screen"
        static let videoEditor = "video_editor_screen"
        static let aiEdit = "ai_edit_screen"
        static let captions = "captions_screen"
        static let merge = "merge_screen"
        static let trim = "trim_screen"
        static let compress = "compress_screen"
        static let gif = "gif_screen"
        static let photoEditor = "photo_editor_screen"
        static let brush = "brush_screen"
        static let facecam = "facecam_screen"
        static let trash = "trash_screen"
        static let recordSheet = "record_options_sheet"
        static let timedSheet = "timed_recording_sheet"
        static let audioSheet = "audio_choice_sheet"
        static let regionPicker = "region_picker_screen"
        static let mediaPicker = "media_picker_sheet"
        static let mediaActions = "media_action_sheet"
        static let achievements = "achievements_sheet"
        static let language = "language_sheet"
        static let privacy = "privacy_sheet"
        static let optionSheet = "setting_option_sheet"
        static let exportPreview = "export_preview_screen"
        static let share = "share_sheet"
        static let processing = "processing_screen"
        static let resultPreview = "result_preview_screen"
        static let screenshotResult = "screenshot_result_screen"
        static let firstRecordPrompt = "first_record_prompt"
        static let howToRecord = "how_to_record_dialog"
        static let screenshotHint = "screenshot_hint_dialog"
        static let liveInfo = "live_info_dialog"
        static let watermarkText = "watermark_text_dialog"
        static let leaveEditor = "leave_editor_dialog"
        static let exportSaved = "export_saved_dialog"
        static let renameDialog = "rename_dialog"
        static let facecamBubble = "facecam_bubble_screen"
        static func studioPanel(_ tool: String) -> String { "studio_panel_\(tool)" }
        static func photoPanel(_ tool: String) -> String { "photo_panel_\(tool)" }
    }

    // MARK: - Core

    /// GA4's default inactivity window. A brief background / relaunch keeps
    /// the same session; a new `app_session_start` waits until this elapses.
    static let sessionTimeout: TimeInterval = 30 * 60
    private static let sessionCountKey = "ga4_app_sessions"
    private static let sessionActiveKey = "ga4_session_last_active"
    private static var sessionOpen = false

    static func start() {
        Analytics.setAnalyticsCollectionEnabled(true)
        Analytics.setSessionTimeoutInterval(sessionTimeout)
        ScreenTracker.shared.activate()
        resumeOrStartSession()
    }

    /// Continues the current session when the app was only briefly away.
    /// Starts a new session after a close or idle period longer than
    /// `sessionTimeout`.
    static func resumeOrStartSession() {
        let now = Date().timeIntervalSince1970
        let last = UserDefaults.standard.double(forKey: sessionActiveKey)
        let idle = last > 0 ? now - last : .infinity
        if idle < sessionTimeout, UserDefaults.standard.integer(forKey: sessionCountKey) > 0 {
            sessionOpen = true
            markSessionActive()
            let n = UserDefaults.standard.integer(forKey: sessionCountKey)
            Analytics.setUserProperty(String(n), forName: "app_sessions")
            return
        }
        let n = UserDefaults.standard.integer(forKey: sessionCountKey) + 1
        UserDefaults.standard.set(n, forKey: sessionCountKey)
        Analytics.setUserProperty(String(n), forName: "app_sessions")
        sessionOpen = true
        markSessionActive()
        log("app_session_start", [
            "session_no": n,
            "screen_name": ScreenTracker.shared.currentScreen
        ])
    }

    /// Persist the last activity time so a kill + quick relaunch is still
    /// the same session.
    static func markSessionActive() {
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: sessionActiveKey)
    }

    /// Sanitises and sends one event. Keys ≤ 40 chars, strings ≤ 100 chars,
    /// numbers kept numeric, bools → "true"/"false".
    static func log(_ name: String, _ params: [String: Any] = [:]) {
        var cleaned: [String: Any] = [:]
        for (k, v) in params {
            let key = String(k.prefix(40))
            switch v {
            case let s as String: cleaned[key] = String(s.prefix(100))
            case let i as Int: cleaned[key] = i
            case let i64 as Int64: cleaned[key] = Int(clamping: i64)
            case let d as Double: cleaned[key] = d
            case let b as Bool: cleaned[key] = b ? "true" : "false"
            case let n as NSNumber: cleaned[key] = n
            case let a as [[String: Any]]: cleaned[key] = a
            default: cleaned[key] = String(String(describing: v).prefix(100))
            }
        }
        // Every event carries the visible screen. Firebase otherwise attaches
        // the last `screen_view`, which left `tutorial_begin` tagged as splash.
        if cleaned["screen_name"] == nil {
            cleaned["screen_name"] = ScreenTracker.shared.currentScreen
        }
        Analytics.logEvent(String(name.prefix(40)), parameters: cleaned.isEmpty ? nil : cleaned)
        #if DEBUG
        print("[GA4] \(name) \(cleaned)")
        #endif
    }

    // MARK: - screen_view / screen_exit (called by ScreenTracker)

    static func screenView(name: String, screenClass: String, previousScreen: String,
                           entryMethod: String, feature: String) {
        log(AnalyticsEventScreenView, [
            AnalyticsParameterScreenName: name,
            AnalyticsParameterScreenClass: screenClass,
            "previous_screen": previousScreen,
            "entry_method": entryMethod,
            "feature_category": feature
        ])
    }

    static func screenExit(name: String, exitType: String, timeSpentSec: Int, lastAction: String) {
        log("screen_exit", [
            "screen_name": name,
            "exit_type": exitType,
            "time_spent_sec": max(0, timeSpentSec),
            "last_action": lastAction
        ])
    }

    // MARK: - select_content (every UI interaction)

    /// - Parameters:
    ///   - type: button, bottom_tab, toggle, chip, card, menu_item, tool, push_notification
    ///   - itemId: btn_settings, tab_photo, toggle_watermark …
    ///   - value: new state or option (`on`, `off`, `1080p`), `none` for plain taps
    static func selectContent(type: String, itemId: String, screen: String? = nil,
                              feature: String? = nil, value: String = "none") {
        let tracker = ScreenTracker.shared
        tracker.recordAction(itemId)
        log(AnalyticsEventSelectContent, [
            AnalyticsParameterContentType: sheetContentType(type),
            AnalyticsParameterItemID: itemId,
            "screen_name": screen ?? tracker.currentScreen,
            "feature_category": feature ?? tracker.currentFeature,
            "selection_value": value.isEmpty ? "none" : value
        ])
    }

    /// Sheet `content_type`: button, bottom_tab, toggle, chip, card.
    private static func sheetContentType(_ type: String) -> String {
        switch type {
        case "button", "bottom_tab", "toggle", "chip", "card": return type
        default: return "button"
        }
    }

    static func tap(_ itemId: String, screen: String? = nil, feature: String? = nil, value: String = "none") {
        selectContent(type: "button", itemId: itemId, screen: screen, feature: feature, value: value)
    }

    static func toggle(_ itemId: String, on: Bool, screen: String? = nil, feature: String? = nil) {
        selectContent(type: "toggle", itemId: itemId, screen: screen, feature: feature, value: on ? "on" : "off")
    }

    static func tab(_ itemId: String, screen: String? = nil) {
        selectContent(type: "bottom_tab", itemId: itemId, screen: screen, feature: Feature.navigation)
    }

    // MARK: - Feature funnel

    static func featureStart(_ feature: String, sourceScreen: String? = nil) {
        ScreenTracker.shared.featureStarted(feature)
        log("feature_start", [
            "feature_category": feature,
            "source_screen": sourceScreen ?? ScreenTracker.shared.currentScreen
        ])
    }

    /// Sheet: feature_category, step_number, step_name.
    static func featureStep(_ feature: String, step: Int, name: String) {
        log("feature_step_progress", [
            "feature_category": feature,
            "step_number": step,
            "step_name": name
        ])
    }

    /// - status: success, failed, cancelled
    static func featureComplete(_ feature: String, status: String, durationSec: Int = 0,
                                errorReason: String = "none", dataSizeMb: Double = 0,
                                outputAction: String = "none", dataTypes: String = "none",
                                itemCount: Int = 1) {
        ScreenTracker.shared.featureFinished(feature)
        let sheetStatus: String
        switch status {
        case "success", "failed", "cancelled": sheetStatus = status
        default: sheetStatus = "failed"
        }
        log("feature_complete", [
            "feature_category": feature,
            "status": sheetStatus,
            "duration_sec": max(0, durationSec),
            "error_reason": sheetStatus == "success" ? "none" : (errorReason.isEmpty ? "none" : errorReason),
            "data_size_mb": (dataSizeMb * 100).rounded() / 100,
            "output_action": sheetOutputAction(outputAction),
            "data_types": sheetDataTypes(dataTypes),
            "item_count": max(0, itemCount)
        ])
    }

    private static func sheetOutputAction(_ value: String) -> String {
        switch value {
        case "saved_to_device", "shared_external", "transfer_done", "none": return value
        default: return "none"
        }
    }

    private static func sheetDataTypes(_ value: String) -> String {
        switch value {
        case "photos_videos", "contacts", "apps", "documents", "mixed", "none": return value
        case "videos", "photos", "gif", "video", "photo": return "photos_videos"
        default: return value.isEmpty ? "none" : "photos_videos"
        }
    }

    // MARK: - custom_ads

    /// Sheet `ad_status` is `shown` or `not_ready`. Load / present failures and
    /// missed show attempts all become `not_ready` with an `error_code`.
    /// Preload chatter (`requested`, `loaded`, `impression` …) is dropped.
    private static var lastNotReadyKey = ""

    static func ad(status: String, format: String, placement: String, unitId: String = "",
                   network: String? = nil, errorCode: String = "none", elapsedMs: Int? = nil) {
        AdDiagnostics.record(status: status, format: format, placement: placement, unitId: unitId,
                             network: network, errorCode: errorCode, elapsedMs: elapsedMs)
        let sheetStatus: String
        switch status {
        case "shown":
            sheetStatus = "shown"
        case "not_ready", "load_failed", "show_failed":
            sheetStatus = "not_ready"
        default:
            if status.hasPrefix("skipped") { sheetStatus = "not_ready" }
            else { return }
        }
        if sheetStatus == "shown" { ScreenTracker.shared.recordAction("viewed_ad") }
        // Remote Config `ads_enabled = false` must silence ad telemetry as well
        // as ad requests. Otherwise DebugView fills with custom_ads after the
        // kill switch is published.
        guard RemoteConfigManager.adsEnabledNow else { return }
        let code = sheetAdError(status: status, sheetStatus: sheetStatus, errorCode: errorCode)
        if sheetStatus == "not_ready" {
            let key = "\(format)|\(placement)|\(code)"
            if key == lastNotReadyKey { return }
            lastNotReadyKey = key
        } else {
            lastNotReadyKey = ""
        }
        log("custom_ads", [
            "placement": placement.isEmpty ? "none" : placement,
            "ad_status": sheetStatus,
            "ad_format": sheetAdFormat(format),
            "screen_name": ScreenTracker.shared.currentScreen,
            "feature_category": ScreenTracker.shared.currentFeature,
            "ad_network": normalizeNetwork(network),
            "error_code": code
        ])
    }

    private static func sheetAdFormat(_ format: String) -> String {
        switch format {
        case "interstitial", "rewarded": return format
        case "rewarded_interstitial": return "rewarded"
        case "banner", "native", "app_open": return format
        default: return format.isEmpty ? "none" : format
        }
    }

    private static func sheetAdError(status: String, sheetStatus: String, errorCode: String) -> String {
        if sheetStatus == "shown" { return "none" }
        let raw = errorCode.trimmingCharacters(in: .whitespacesAndNewlines)
        if raw.isEmpty || raw == "none" {
            if status.hasPrefix("skipped") { return status }
            return "no_fill"
        }
        if raw == "no_fill" || raw == "not_loaded" { return "no_fill" }
        return String(raw.prefix(100))
    }

    static func normalizeNetwork(_ className: String?) -> String {
        guard let c = className, !c.isEmpty else { return "admob" }
        let lower = c.lowercased()
        if lower.contains("gadmobileads") || lower.contains("admob") { return "admob" }
        if lower.contains("applovin") { return "applovin_max" }
        if lower.contains("facebook") || lower.contains("meta") { return "meta_audience" }
        if lower.contains("unity") { return "unity_ads" }
        if lower.contains("ironsource") { return "ironsource" }
        if lower.contains("vungle") || lower.contains("liftoff") { return "liftoff" }
        if lower.contains("mintegral") { return "mintegral" }
        if lower.contains("pangle") { return "pangle" }
        if lower.contains("inmobi") { return "inmobi" }
        return String(lower.prefix(40))
    }

    // MARK: - permission_event

    /// - type: microphone, camera, storage_media, notifications, app_tracking, ad_consent
    /// - status: prompt_shown, granted, denied, permanently_denied, settings_redirect, not_required
    /// - popup: system_dialog, custom_rationale, settings_redirect_popup, consent_form
    static func permission(type: String, status: String, feature: String? = nil,
                           trigger: String = "feature_click", attempt: Int = 1,
                           popup: String = "system_dialog") {
        log("permission_event", [
            "permission_type": type,
            "permission_status": status,
            "screen_name": ScreenTracker.shared.currentScreen,
            "feature_category": feature ?? ScreenTracker.shared.currentFeature,
            "trigger_source": trigger,
            "request_attempt": max(1, attempt),
            "popup_type": popup
        ])
    }

    /// Maps the old `permissionResult(permission:granted:)` call sites.
    static func permissionResult(permission: String, granted: Bool, trigger: String = "feature_click") {
        let type: String
        switch permission {
        case "photos": type = "storage_media"
        default: type = permission
        }
        let attempt = PermissionAttempts.next(type)
        self.permission(type: type, status: granted ? "granted" : "denied", trigger: trigger, attempt: attempt)
    }

    static func attPromptShown() {
        permission(type: "app_tracking", status: "prompt_shown", feature: Feature.navigation,
                   trigger: "auto_on_launch", popup: "system_dialog")
    }

    static func attResult(_ status: ATTrackingManager.AuthorizationStatus) {
        let value: String
        switch status {
        case .authorized: value = "granted"
        case .denied: value = "denied"
        case .restricted: value = "permanently_denied"
        case .notDetermined: value = "denied"
        @unknown default: value = "denied"
        }
        permission(type: "app_tracking", status: value, feature: Feature.navigation,
                   trigger: "auto_on_launch", popup: "system_dialog")
    }

    /// UMP consent form outcome: obtained, required, not_required, unknown.
    static func consentResult(_ result: String) {
        let status: String
        switch result {
        case "obtained": status = "granted"
        case "required": status = "denied"
        case "not_required": status = "not_required"
        default: status = "denied"
        }
        permission(type: "ad_consent", status: status, feature: Feature.ads,
                   trigger: "auto_on_launch", popup: "consent_form")
    }

    // MARK: - Onboarding

    static func tutorialBegin(type: String = "first_launch_intro", screen: String? = nil) {
        log(AnalyticsEventTutorialBegin, [
            "onboarding_type": type,
            "screen_name": screen ?? ScreenTracker.shared.currentScreen
        ])
    }

    /// - action: viewed, next_clicked, swiped, skipped
    static func onboardingStep(step: Int, name: String, action: String, timeSpentSec: Int) {
        log("onboarding_step", [
            "step_number": step,
            "step_name": name,
            "user_action": action,
            "time_spent_sec": max(0, timeSpentSec),
            "screen_name": Screen.onboardingPage(step)
        ])
    }

    /// - type: completed_all_steps, skipped_early
    static func tutorialComplete(type: String, totalSec: Int, screen: String? = nil) {
        log(AnalyticsEventTutorialComplete, [
            "completion_type": type,
            "total_time_sec": max(0, totalSec),
            "screen_name": screen ?? ScreenTracker.shared.currentScreen
        ])
    }

    // MARK: - Subscription / monetisation

    static func viewPromotion(name: String = "pro_paywall_v1", slot: String) {
        log(AnalyticsEventViewPromotion, [
            AnalyticsParameterPromotionName: name,
            AnalyticsParameterCreativeSlot: slot
        ])
    }

    static func beginCheckout(itemId: String, value: Double, currency: String) {
        log(AnalyticsEventBeginCheckout, [
            AnalyticsParameterItemID: itemId,
            AnalyticsParameterValue: value,
            AnalyticsParameterCurrency: currency,
            AnalyticsParameterItems: [[AnalyticsParameterItemID: itemId, AnalyticsParameterItemName: itemId,
                                       AnalyticsParameterPrice: value, AnalyticsParameterQuantity: 1]]
        ])
        ScreenTracker.shared.recordAction("btn_subscribe_\(itemId)")
    }

    static func purchase(transactionId: String, itemId: String, value: Double, currency: String) {
        log(AnalyticsEventPurchase, [
            AnalyticsParameterTransactionID: transactionId,
            AnalyticsParameterItemID: itemId,
            AnalyticsParameterValue: value,
            AnalyticsParameterCurrency: currency,
            AnalyticsParameterItems: [[AnalyticsParameterItemID: itemId, AnalyticsParameterItemName: itemId,
                                       AnalyticsParameterPrice: value, AnalyticsParameterQuantity: 1]]
        ])
    }

    /// - status: trial_started, checkout_cancelled, payment_failed, restored, expired,
    ///           auto_renew_off, pending, switched_plan
    /// - offer: free_trial_3d, intro_discount, standard_price, rewarded_unlock
    static func subscriptionEvent(status: String, plan: String, offer: String = "standard_price",
                                  screen: String? = nil, billingError: String = "none") {
        log("subscription_event", [
            "sub_status": status,
            "plan_id": plan,
            "offer_type": offer,
            "screen_name": screen ?? ScreenTracker.shared.currentScreen,
            "billing_error_code": billingError.isEmpty ? "none" : billingError
        ])
    }

    /// User properties from the sheet — call after every billing sync.
    static func setSubscription(tier: String, isPaying: Bool) {
        Analytics.setUserProperty(tier, forName: "subscription_tier")
        Analytics.setUserProperty(isPaying ? "true" : "false", forName: "is_paying_user")
    }

    // MARK: - app_error

    /// - category: network_error, storage_error, billing_error, recording_error,
    ///             export_error, ads_error, permission_error, push_error
    static func appError(category: String, code: String, message: String,
                         feature: String? = nil, trigger: String = "none",
                         isFatal: Bool = false, screen: String? = nil) {
        let t = ScreenTracker.shared
        log("app_error", [
            "error_category": category,
            "error_code": code.isEmpty ? "UNKNOWN" : code,
            "error_message": sanitize(message),
            "screen_name": screen ?? t.currentScreen,
            "feature_category": feature ?? t.currentFeature,
            "trigger_action": trigger,
            "previous_screen": t.previousScreen,
            "previous_action": t.previousAction,
            "network_status": NetworkStatus.current(),
            "is_fatal": isFatal
        ])
    }

    /// Strips file paths / user names and truncates to 100 chars (PII rule).
    static func sanitize(_ message: String) -> String {
        var m = message
        let home = NSHomeDirectory()
        if !home.isEmpty { m = m.replacingOccurrences(of: home, with: "~") }
        // Drop anything that looks like an absolute path or a file URL.
        m = m.replacingOccurrences(of: #"file:///[^\s]*"#, with: "<file>", options: .regularExpression)
        m = m.replacingOccurrences(of: #"/(?:var|private|Users|Containers)[^\s]*"#, with: "<path>", options: .regularExpression)
        m = m.replacingOccurrences(of: "\n", with: " ")
        return String(m.prefix(100))
    }

    // MARK: - Compatibility wrappers (older call sites) → sheet events

    // Recording funnel
    static func recordRequested(source: String, captureMode: String = "broadcast") {
        featureStart(Feature.recording, sourceScreen: source == "home" ? ScreenTracker.shared.currentScreen : source)
        featureStep(Feature.recording, step: 1, name: "file_selected")
    }

    static func broadcastPickerShown() {
        featureStep(Feature.recording, step: 2, name: "quality_chosen")
    }

    static func recordAudioChoice(_ audioMode: String) {
        selectContent(type: "chip", itemId: "chip_audio_source", feature: Feature.recording,
                      value: audioMode.lowercased())
    }

    static func recordStarted(captureMode: String = "broadcast", resolution: Int, fps: Int,
                              audioMode: String, orientation: String) {
        // Capture settings travel in select_content.selection_value (sheet keeps
        // feature_step_progress to its three parameters).
        let settings = "\(resolution == 0 ? "native" : "\(resolution)p")_\(fps)fps_\(audioMode.lowercased())_\(orientation.lowercased())"
        selectContent(type: "chip", itemId: "chip_capture_settings", feature: Feature.recording, value: settings)
        featureStep(Feature.recording, step: 3, name: "processing_started")
    }

    /// Broadcast picker dismissed / never started: close the funnel.
    static func recordCancelled(reason: String) {
        featureComplete(Feature.recording, status: "cancelled", errorReason: reason)
    }

    static func recordPaused(captureMode: String = "broadcast") {
        tap("btn_pause_recording", feature: Feature.recording)
    }

    static func recordResumed(captureMode: String = "broadcast") {
        tap("btn_resume_recording", feature: Feature.recording)
    }

    static func recordStopped(captureMode: String = "broadcast", durationMs: Int64, sizeKb: Int) {
        featureComplete(Feature.recording, status: "success",
                        durationSec: Int(durationMs / 1000),
                        dataSizeMb: Double(sizeKb) / 1024,
                        outputAction: "saved_to_device", dataTypes: "photos_videos", itemCount: 1)
    }

    static func recordFailed(captureMode: String = "broadcast", reason: String, errorCode: String = "") {
        featureComplete(Feature.recording, status: "failed", errorReason: reason)
        appError(category: "recording_error",
                 code: errorCode.isEmpty ? "ERR_" + reason.uppercased() : errorCode,
                 message: reason, feature: Feature.recording, trigger: "btn_record", isFatal: true)
    }

    static func extensionMemoryWarning(elapsedMs: Int64) {
        appError(category: "recording_error", code: "EXT_MEMORY_WARNING",
                 message: "broadcast extension memory warning at \(elapsedMs / 1000)s",
                 feature: Feature.recording, trigger: "auto_background_capture", isFatal: false)
    }

    static func extensionTerminated(reason: String, elapsedMs: Int64) {
        appError(category: "recording_error", code: "EXT_TERMINATED",
                 message: "\(reason) after \(elapsedMs / 1000)s",
                 feature: Feature.recording, trigger: "auto_background_capture", isFatal: true)
        featureComplete(Feature.recording, status: "failed", durationSec: Int(elapsedMs / 1000), errorReason: reason)
    }

    static func screenshotTaken(source: String) {
        tap("btn_screenshot", feature: Feature.screenshot)
        featureStart(Feature.screenshot, sourceScreen: source)
        featureStep(Feature.screenshot, step: 1, name: "file_selected")
    }

    static func screenshotSaved(sizeKb: Int) {
        featureComplete(Feature.screenshot, status: "success", dataSizeMb: Double(sizeKb) / 1024,
                        outputAction: "saved_to_device", dataTypes: "photos_videos", itemCount: 1)
    }

    // Media
    static func mediaOpened(mediaType: String) {
        selectContent(type: "card", itemId: "card_open_\(mediaType)", feature: Feature.navigation, value: mediaType)
    }

    static func mediaShared(mediaType: String, target: String = "share_sheet") {
        tap("btn_share_media", value: mediaType)
    }

    static func mediaDeleted(mediaType: String) { tap("btn_delete_media", value: mediaType) }
    static func mediaRenamed() { tap("btn_rename_media") }

    static func mediaSaveFailed(mediaType: String, reason: String) {
        appError(category: "storage_error", code: "ERR_" + reason.uppercased(),
                 message: "save \(mediaType) failed: \(reason)", trigger: "btn_save", isFatal: true)
    }

    // Editor funnel
    static func editorOpened(_ editor: String) {
        featureStart(feature(forEditor: editor))
    }

    static func editToolUsed(editor: String, tool: String) {
        selectContent(type: "tool", itemId: "tool_\(tool)", feature: feature(forEditor: editor))
    }

    static func exportStarted(editor: String, durationMs: Int64, resolution: Int) {
        let f = feature(forEditor: editor)
        if resolution > 0 {
            selectContent(type: "chip", itemId: "chip_export_resolution", feature: f, value: "\(resolution)p")
            featureStep(f, step: 2, name: "quality_chosen")
            featureStep(f, step: 3, name: "processing_started")
        } else {
            featureStep(f, step: 2, name: "processing_started")
        }
    }

    static func exportCompleted(editor: String, elapsedMs: Int64, sizeKb: Int, itemCount: Int = 1) {
        let f = feature(forEditor: editor)
        featureComplete(f, status: "success", durationSec: Int(elapsedMs / 1000),
                        dataSizeMb: Double(sizeKb) / 1024, outputAction: "saved_to_device",
                        dataTypes: "photos_videos", itemCount: itemCount)
    }

    static func exportFailed(editor: String, reason: String, errorCode: String = "") {
        let f = feature(forEditor: editor)
        featureComplete(f, status: reason == "cancelled" ? "cancelled" : "failed", errorReason: reason)
        if reason != "cancelled" {
            appError(category: "export_error",
                     code: errorCode.isEmpty ? "ERR_" + reason.uppercased() : errorCode,
                     message: reason, feature: f, trigger: "btn_export", isFatal: true)
        }
    }

    // Paywall / billing
    static func paywallShown(source: String) {
        viewPromotion(slot: source)
    }

    static func paywallPlanSelected(_ plan: String) {
        selectContent(type: "card", itemId: "card_plan_\(plan)", feature: Feature.subscription, value: plan)
    }

    static func purchaseFailed(plan: String, reason: String, errorCode: String = "") {
        let status: String
        switch reason {
        case "cancelled": status = "checkout_cancelled"
        case "pending": status = "pending"
        default: status = "payment_failed"
        }
        subscriptionEvent(status: status, plan: plan,
                          billingError: errorCode.isEmpty ? (reason == "cancelled" ? "user_canceled" : reason) : errorCode)
        if status == "payment_failed" {
            appError(category: "billing_error", code: errorCode.isEmpty ? "ERR_" + reason.uppercased() : errorCode,
                     message: reason, feature: Feature.subscription, trigger: "btn_subscribe", isFatal: false)
        }
    }

    static func purchaseRestored(plan: String) { subscriptionEvent(status: "restored", plan: plan) }
    static func subscriptionCancelled(plan: String) { subscriptionEvent(status: "auto_renew_off", plan: plan) }
    static func proRevoked(reason: String) { subscriptionEvent(status: "expired", plan: "none", billingError: reason) }

    static func rewardedOffered(source: String) { tap("btn_watch_rewarded", feature: Feature.subscription) }
    static func watermarkRemoveTap() {
        selectContent(type: "toggle", itemId: "toggle_watermark", value: "off_locked")
    }

    // Settings / UI
    static func featureToggled(feature: String, enabled: Bool) { toggle("toggle_\(feature)", on: enabled) }

    static func settingChanged(feature: String, target: String) {
        selectContent(type: "chip", itemId: "setting_\(feature)", value: target)
    }

    static func languageChanged(_ language: String) {
        selectContent(type: "chip", itemId: "setting_language", value: language)
    }

    static func ratePromptRequested() { tap("rate_prompt_system") }
    static func appShared(source: String) { tap("btn_share_app", screen: source == "home" ? nil : source) }

    static func uiTap(screen: String, target: String) {
        tap("btn_\(target)", screen: screen == "edit" ? Screen.homeEdit : screen == "home" ? Screen.homeVideo : screen)
    }

    static func actionFailed(action: String, reason: String, screen: String, errorCode: String = "") {
        appError(category: action == "rename" || action == "delete" ? "storage_error" : "app_error",
                 code: errorCode.isEmpty ? "ERR_" + action.uppercased() + "_" + reason.uppercased() : errorCode,
                 message: "\(action): \(reason)", trigger: "btn_\(action)", isFatal: false)
    }

    // MARK: - Helpers

    static func planID(from productID: String) -> String {
        switch productID {
        case ProductID.monthly: return "pro_monthly"
        case ProductID.yearly: return "pro_yearly"
        case ProductID.lifetime: return "pro_lifetime"
        default: return productID.isEmpty ? "none" : "other"
        }
    }

    static func editorName(for mode: StudioMode) -> String {
        switch mode {
        case .edit: return "studio"
        case .ai: return "ai"
        case .captions: return "caption"
        case .merge: return "merge"
        case .facecam: return "facecam"
        }
    }

    static func feature(forEditor editor: String) -> String {
        switch editor {
        case "studio": return Feature.videoEditor
        case "ai": return Feature.aiEdit
        case "caption", "captions": return Feature.captions
        case "merge": return Feature.merge
        case "facecam": return Feature.facecam
        case "trim": return Feature.trim
        case "compress": return Feature.compress
        case "gif": return Feature.gif
        case "photo": return Feature.photoEditor
        case "brush": return Feature.brush
        default: return editor
        }
    }

    static func feature(for mode: StudioMode) -> String { feature(forEditor: editorName(for: mode)) }

    static func feature(for mode: TrimMode) -> String {
        switch mode {
        case .trim: return Feature.trim
        case .compress: return Feature.compress
        case .gif: return Feature.gif
        }
    }

    static func mediaType(for item: MediaItem) -> String {
        switch item.kind {
        case .video: return "video"
        case .photo: return "photo"
        case .gif: return "gif"
        }
    }

    static func fileSizeKb(_ url: URL) -> Int {
        let bytes = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        return max(0, bytes / 1024)
    }
}

/// Counts how often each permission was asked (request_attempt).
enum PermissionAttempts {
    private static let lock = NSLock()
    private static var counts: [String: Int] = [:]

    static func next(_ type: String) -> Int {
        lock.lock(); defer { lock.unlock() }
        let key = "ga4_perm_attempt_" + type
        let n = UserDefaults.standard.integer(forKey: key) + 1
        UserDefaults.standard.set(n, forKey: key)
        counts[type] = n
        return n
    }
}
