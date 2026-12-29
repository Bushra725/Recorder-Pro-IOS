import AppTrackingTransparency
import GoogleMobileAds
import UIKit
import UserMessagingPlatform

/// Port of Android's `ads/AdsManager.kt` + `AppOpenManager.kt`.
///
/// Policy, unchanged from Android:
///  * Interstitials when the user opens an edit tool (edit / trim / compress /
///    merge / captions / photo / gif / file transfer) and when they *leave* a
///    finished feature — both honor the Remote Config cool-down and session cap.
///  * Rewarded: N completed videos → H hours of PRO. Credit comes only from the
///    SDK's reward callback, never from dismissal.
///  * App-open ad at launch and when returning to the app, never while recording.
///  * PRO users see nothing, checked at every entry point.
///
/// Every number above (N, H, cool-down, caps, per-format kill switches) comes
/// from `RemoteConfigManager` — nothing is hard-coded here.
///
/// Invalid-traffic hygiene: ads are requested only after UMP consent + ATT,
/// loads retry with exponential back-off (never a tight loop), full-screen ads
/// are shown only from a user action or app resume, and Debug builds use
/// Google's sample units.
@MainActor
final class AdsManager: NSObject, ObservableObject {
    static let shared = AdsManager()

    @Published private(set) var sdkReady = false
    @Published private(set) var rewardedLoading = false
    /// UMP says a "Privacy options" entry point must be offered (GDPR regions).
    @Published private(set) var privacyOptionsRequired = false

    private var interstitials: [InterstitialAd] = []
    private var rewarded: RewardedAd?
    private var rewardedInterstitial: RewardedInterstitialAd?
    private var appOpen: AppOpenAd?
    private var appOpenLoadedAt: Date?
    private var loadingAppOpen = false
    private var loadingInterstitialUnits: Set<String> = []
    private var loadingRewardedInterstitial = false

    private var featureExits = 0
    private var adOwed = false
    private var fullscreenShowing = false
    private var lastFullscreenAt = Date.distantPast
    private var lastInterstitialAt = Date.distantPast
    private var interstitialsThisSession = 0
    private let sessionStartedAt = Date()
    private var suppressUntil = Date.distantPast
    private var pendingDone: (() -> Void)?
    private var rewardEarned = false
    private var rewardCompletion: ((Bool) -> Void)?
    private var activeAdFormat = ""
    private var activeAdPlacement = ""
    private var activeAdUnit = ""
    private var activeAdNetwork: String?
    private var adShownAt = Date.distantPast

    private var consentFlowRunning = false
    /// Consent / ATT stay off until splash has exited and the first real
    /// screen (`onboarding_screen_1` or home) has logged `screen_view`.
    private var launchScreensReady = false
    private var retryAttempts: [String: Int] = [:]
    private var retryTasks: [String: Task<Void, Never>] = [:]

    private var rc: RemoteConfigManager { RemoteConfigManager.shared }

    private var adsAllowed: Bool {
        !Prefs.shared.hasProAccess && sdkReady && rc.adsEnabled
    }

    private var exitsPerInterstitial: Int { rc.interstitialExitInterval }

    // MARK: - Start-up: consent (UMP) → ATT → SDK

    /// Call after splash `screen_exit` and the next screen's `screen_view`.
    func markLaunchScreensReady() {
        launchScreensReady = true
        start()
    }

    /// Safe to call repeatedly (splash, every foreground) until the SDK runs.
    func start() {
        guard launchScreensReady else { return }
        Task { await startAfterRemoteConfig() }
    }

    /// Remote Config kill switch changed: stop loads when ads are off, start
    /// the SDK when they are turned back on.
    func remoteConfigDidChange() {
        if !rc.adsEnabled {
            retryTasks.values.forEach { $0.cancel() }
            retryTasks.removeAll()
            retryAttempts.removeAll()
            interstitials.removeAll()
            rewarded = nil
            rewardedInterstitial = nil
            appOpen = nil
            appOpenLoadedAt = nil
            return
        }
        if sdkReady { preload() }
        else { start() }
    }

    private func startAfterRemoteConfig() async {
        if !rc.ready { _ = await rc.fetch() }
        guard rc.adsEnabled else { return }
        guard !sdkReady, !consentFlowRunning else { return }
        consentFlowRunning = true

        // Consent already gathered on a previous launch → ads may start now,
        // in parallel with the (possibly offline) consent refresh below.
        if ConsentInformation.shared.canRequestAds {
            afterConsent(skipATTDelay: false)
        }

        let params = RequestParameters()
        ConsentInformation.shared.requestConsentInfoUpdate(with: params) { [weak self] error in
            Task { @MainActor in
                guard let self else { return }
                if let error {
                    AppAnalytics.appError(category: "ads_error", code: "UMP_INFO_\((error as NSError).code)",
                                          message: error.localizedDescription, feature: AppAnalytics.Feature.ads,
                                          trigger: "auto_on_launch", isFatal: false)
                    self.consentFlowRunning = false
                    self.updatePrivacyOptionsFlag()
                    self.umpFailures += 1
                    if ConsentInformation.shared.canRequestAds {
                        self.afterConsent(skipATTDelay: false)
                    } else if self.umpFailures >= 2 {
                        // Consent info unreachable twice (no network, or no consent
                        // message published in AdMob yet): do not leave the app with
                        // no ads at all — run ATT and start the SDK; UMP is retried
                        // on the next foreground and will gate EEA traffic then.
                        AppAnalytics.ad(status: "not_ready", format: "interstitial", placement: "app_launch",
                                        errorCode: "no_fill")
                        self.afterConsent(skipATTDelay: false, force: true)
                    } else {
                        onMain(after: 5) { [weak self] in self?.start() }
                    }
                    return
                }
                guard let vc = UIApplication.topViewController() else {
                    self.consentFlowRunning = false
                    self.logConsentOutcome("not_required")
                    self.afterConsent(skipATTDelay: false)
                    return
                }
                if ConsentInformation.shared.consentStatus == .required {
                    self.consentPrompted = true
                    AppAnalytics.permission(type: "ad_consent", status: "prompt_shown",
                                            feature: AppAnalytics.Feature.ads, trigger: "auto_on_launch",
                                            popup: "consent_form")
                }
                ConsentForm.loadAndPresentIfRequired(from: vc) { formError in
                    Task { @MainActor in
                        self.consentFlowRunning = false
                        if let formError {
                            AppAnalytics.appError(category: "ads_error", code: "UMP_FORM_\((formError as NSError).code)",
                                                  message: formError.localizedDescription,
                                                  feature: AppAnalytics.Feature.ads, trigger: "auto_on_launch", isFatal: false)
                        }
                        let status = ConsentInformation.shared.consentStatus
                        let result = status == .obtained ? "obtained"
                            : status == .required ? "required"
                            : status == .notRequired ? "not_required" : "unknown"
                        self.logConsentOutcome(result)
                        self.updatePrivacyOptionsFlag()
                        self.afterConsent(skipATTDelay: false)
                    }
                }
            }
        }
    }

    private func updatePrivacyOptionsFlag() {
        privacyOptionsRequired = ConsentInformation.shared.privacyOptionsRequirementStatus == .required
    }

    /// GDPR: lets the user change their consent choice from Settings.
    func presentPrivacyOptions() {
        guard let vc = UIApplication.topViewController() else { return }
        AppAnalytics.tap("btn_privacy_options", feature: AppAnalytics.Feature.ads)
        ConsentForm.presentPrivacyOptionsForm(from: vc) { error in
            Task { @MainActor in
                if let error {
                    AppAnalytics.appError(category: "ads_error", code: "UMP_PRIVACY_\((error as NSError).code)",
                                          message: error.localizedDescription, feature: AppAnalytics.Feature.ads,
                                          trigger: "btn_privacy_options", isFatal: false)
                }
                self.updatePrivacyOptionsFlag()
            }
        }
    }

    private var attRequested = false
    private var umpFailures = 0
    private var consentPrompted = false

    private func afterConsent(skipATTDelay: Bool, force: Bool = false) {
        guard force || ConsentInformation.shared.canRequestAds, !sdkReady else { return }
        if attRequested { startSDK(); return }
        attRequested = true
        // ATT after the consent form, and only once the app is active.
        onMain(after: skipATTDelay ? 0 : 0.6) {
            let before = ATTrackingManager.trackingAuthorizationStatus
            if before == .notDetermined {
                AppAnalytics.attPromptShown()
                ATTrackingManager.requestTrackingAuthorization { status in
                    AppAnalytics.attResult(status)
                    AdjustTracker.updateTrackingConsent(status)
                    Task { @MainActor in self.startSDK() }
                }
            } else {
                AdjustTracker.updateTrackingConsent(before)
                self.startSDK()
            }
        }
    }

    /// Log UMP when the form was shown, or once for the first silent outcome.
    private func logConsentOutcome(_ result: String) {
        let key = "ga4_consent_logged"
        if !consentPrompted, UserDefaults.standard.bool(forKey: key) { return }
        UserDefaults.standard.set(true, forKey: key)
        AppAnalytics.consentResult(result)
    }

    private func startSDK() {
        guard !sdkReady else { return }
        MobileAds.shared.start { [weak self] _ in
            Task { @MainActor in
                self?.sdkReady = true
                self?.preload()
            }
        }
    }

    // MARK: - Preload

    func preload() {
        guard adsAllowed else { return }
        if rc.interstitialEnabled {
            // Pool of two, one per unit; loadInterstitial() is a no-op when the slot is taken or loading.
            if !interstitials.contains(where: { $0.adUnitID == AdConfig.interstitial1 }) { loadInterstitial(AdConfig.interstitial1) }
            if !interstitials.contains(where: { $0.adUnitID == AdConfig.interstitial2 }) { loadInterstitial(AdConfig.interstitial2) }
        }
        if rc.rewardedEnabled, rewarded == nil, !rewardedLoading { loadRewarded() }
        if rc.rewardedInterstitialEnabled, rewardedInterstitial == nil, !loadingRewardedInterstitial { loadRewardedInterstitial() }
        if rc.appOpenEnabled, appOpen == nil { loadAppOpen() }
    }

    // MARK: - Retry with exponential back-off

    private func scheduleRetry(_ key: String, _ reload: @escaping @MainActor () -> Void) {
        retryTasks[key]?.cancel()
        let attempt = (retryAttempts[key] ?? 0) + 1
        retryAttempts[key] = attempt
        let delay = rc.retryDelay(attempt: attempt)
        retryTasks[key] = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled, let self, self.adsAllowed else { return }
            reload()
        }
    }

    private func clearRetry(_ key: String) {
        retryAttempts[key] = 0
        retryTasks[key]?.cancel()
        retryTasks[key] = nil
    }

    private static func network(_ ad: FullScreenPresentingAd) -> String? {
        if let a = ad as? InterstitialAd { return loadedAdNetworkName(a.responseInfo) }
        if let a = ad as? RewardedAd { return loadedAdNetworkName(a.responseInfo) }
        if let a = ad as? RewardedInterstitialAd { return loadedAdNetworkName(a.responseInfo) }
        if let a = ad as? AppOpenAd { return loadedAdNetworkName(a.responseInfo) }
        return nil
    }

    // MARK: - Loading

    private func loadInterstitial(_ unit: String) {
        // One request per free pool slot (pool size 2); never while a retry for this unit is pending.
        guard adsAllowed, rc.interstitialEnabled,
              interstitials.count + loadingInterstitialUnits.count < 2,
              !loadingInterstitialUnits.contains(unit),
              !interstitials.contains(where: { $0.adUnitID == unit }) else { return }
        let started = Date()
        loadingInterstitialUnits.insert(unit)
        AppAnalytics.ad(status: "requested", format: "interstitial", placement: "back_to_home", unitId: unit)
        InterstitialAd.load(with: unit, request: Request()) { [weak self] ad, error in
            Task { @MainActor in
                guard let self else { return }
                self.loadingInterstitialUnits.remove(unit)
                let ms = Int(Date().timeIntervalSince(started) * 1000)
                guard let ad else {
                    AppAnalytics.ad(status: "load_failed", format: "interstitial", placement: "back_to_home",
                                    unitId: unit, errorCode: Self.code(error), elapsedMs: ms)
                    self.scheduleRetry("int_\(unit)") { [weak self] in self?.preload() }
                    return
                }
                self.clearRetry("int_\(unit)")
                let network = loadedAdNetworkName(ad.responseInfo)
                AppAnalytics.ad(status: "loaded", format: "interstitial", placement: "back_to_home",
                                unitId: unit, network: network, elapsedMs: ms)
                ad.fullScreenContentDelegate = self
                ad.paidEventHandler = { value in
                    AdjustTracker.paid(value: value, format: "interstitial", unitId: unit, network: network)
                }
                if self.interstitials.count < 2 { self.interstitials.append(ad) }
            }
        }
    }

    private func loadRewarded() {
        guard adsAllowed, rc.rewardedEnabled, rewarded == nil, !rewardedLoading else { return }
        rewardedLoading = true
        let started = Date()
        AppAnalytics.ad(status: "requested", format: "rewarded", placement: "paywall_reward_button", unitId: AdConfig.rewarded)
        RewardedAd.load(with: AdConfig.rewarded, request: Request()) { [weak self] ad, error in
            Task { @MainActor in
                guard let self else { return }
                self.rewardedLoading = false
                let ms = Int(Date().timeIntervalSince(started) * 1000)
                guard let ad else {
                    AppAnalytics.ad(status: "load_failed", format: "rewarded", placement: "paywall_reward_button",
                                    unitId: AdConfig.rewarded, errorCode: Self.code(error), elapsedMs: ms)
                    self.scheduleRetry("rewarded") { [weak self] in self?.preload() }
                    return
                }
                self.clearRetry("rewarded")
                let network = loadedAdNetworkName(ad.responseInfo)
                AppAnalytics.ad(status: "loaded", format: "rewarded", placement: "paywall_reward_button",
                                unitId: AdConfig.rewarded, network: network, elapsedMs: ms)
                ad.fullScreenContentDelegate = self
                ad.paidEventHandler = { value in
                    AdjustTracker.paid(value: value, format: "rewarded", unitId: AdConfig.rewarded, network: network)
                }
                self.rewarded = ad
            }
        }
    }

    private func loadRewardedInterstitial() {
        guard adsAllowed, rc.rewardedInterstitialEnabled, rewardedInterstitial == nil, !loadingRewardedInterstitial else { return }
        loadingRewardedInterstitial = true
        let started = Date()
        AppAnalytics.ad(status: "requested", format: "rewarded_interstitial", placement: "paywall_reward_button",
                        unitId: AdConfig.rewardedInterstitial)
        RewardedInterstitialAd.load(with: AdConfig.rewardedInterstitial, request: Request()) { [weak self] ad, error in
            Task { @MainActor in
                guard let self else { return }
                self.loadingRewardedInterstitial = false
                let ms = Int(Date().timeIntervalSince(started) * 1000)
                guard let ad else {
                    AppAnalytics.ad(status: "load_failed", format: "rewarded_interstitial", placement: "paywall_reward_button",
                                    unitId: AdConfig.rewardedInterstitial, errorCode: Self.code(error), elapsedMs: ms)
                    self.scheduleRetry("rewarded_int") { [weak self] in self?.preload() }
                    return
                }
                self.clearRetry("rewarded_int")
                let network = loadedAdNetworkName(ad.responseInfo)
                AppAnalytics.ad(status: "loaded", format: "rewarded_interstitial", placement: "paywall_reward_button",
                                unitId: AdConfig.rewardedInterstitial, network: network, elapsedMs: ms)
                ad.fullScreenContentDelegate = self
                ad.paidEventHandler = { value in
                    AdjustTracker.paid(value: value, format: "rewarded_interstitial",
                                       unitId: AdConfig.rewardedInterstitial, network: network)
                }
                self.rewardedInterstitial = ad
            }
        }
    }

    private func loadAppOpen() {
        guard adsAllowed, rc.appOpenEnabled, appOpen == nil, !loadingAppOpen else { return }
        loadingAppOpen = true
        let started = Date()
        AppAnalytics.ad(status: "requested", format: "app_open", placement: "app_launch", unitId: AdConfig.appOpen)
        AppOpenAd.load(with: AdConfig.appOpen, request: Request()) { [weak self] ad, error in
            Task { @MainActor in
                guard let self else { return }
                self.loadingAppOpen = false
                let ms = Int(Date().timeIntervalSince(started) * 1000)
                guard let ad else {
                    self.appOpen = nil
                    self.appOpenLoadedAt = nil
                    AppAnalytics.ad(status: "load_failed", format: "app_open", placement: "app_launch",
                                    unitId: AdConfig.appOpen, errorCode: Self.code(error), elapsedMs: ms)
                    self.scheduleRetry("app_open") { [weak self] in self?.preload() }
                    return
                }
                self.clearRetry("app_open")
                let network = loadedAdNetworkName(ad.responseInfo)
                AppAnalytics.ad(status: "loaded", format: "app_open", placement: "app_launch",
                                unitId: AdConfig.appOpen, network: network, elapsedMs: ms)
                ad.fullScreenContentDelegate = self
                ad.paidEventHandler = { value in
                    AdjustTracker.paid(value: value, format: "app_open", unitId: AdConfig.appOpen, network: network)
                }
                self.appOpen = ad
                self.appOpenLoadedAt = Date()
                self.showLaunchAppOpenIfStillFresh()
            }
        }
    }

    private static func code(_ error: Error?) -> String {
        guard let e = error as NSError? else { return "no_fill" }
        switch e.code {
        case 1: return "invalid_request"
        case 2: return "network_error"
        case 3: return "no_fill"
        case 8: return "os_version_too_low"
        case 9: return "timeout"
        case 15: return "ad_already_used"
        case 17: return "application_identifier_missing"
        default: return "gad_\(e.code)"
        }
    }

    // MARK: - Guards

    var isFullscreenActive: Bool { fullscreenShowing }

    /// Call before opening a share sheet / picker so coming back is not
    /// "returning to the app".
    func suppressAppOpenBriefly(_ seconds: TimeInterval = 20) {
        suppressUntil = Date().addingTimeInterval(seconds)
    }

    /// GAD native `MediaView` creatives can detach and float on the key window
    /// after leaving Settings — they then sit on top of Compress/Merge pickers
    /// looking like a tiny video (often the "Test mode / OPEN" sample ad).
    /// Strip those orphans whenever we open an edit flow.
    func purgeOrphanedAdViews() {
        for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) {
            for window in scene.windows {
                Self.removeFloatingAdViews(in: window, window: window)
            }
        }
    }

    private static func removeFloatingAdViews(in root: UIView, window: UIWindow) {
        var orphans: [UIView] = []
        func walk(_ view: UIView) {
            for sub in view.subviews {
                walk(sub)
                if isOrphanAdView(sub, window: window) { orphans.append(sub) }
            }
        }
        walk(root)
        for sub in orphans {
            if let native = sub as? NativeAdView {
                native.nativeAd = nil
                native.mediaView?.mediaContent = nil
            }
            if let media = sub as? MediaView {
                media.mediaContent = nil
            }
            sub.removeFromSuperview()
        }
    }

    /// Only strip ad views that escaped onto the window. Walking internals of
    /// a live BannerView / NativeAdView was removing the creative, so banners
    /// and the Settings native card disappeared while app-open / rewarded
    /// (which never sit in the view tree) kept working.
    private static func isOrphanAdView(_ view: UIView, window: UIWindow) -> Bool {
        let name = String(describing: type(of: view))
        let isNative = view is NativeAdView || name.contains("GADNative")
        let isMedia = view is MediaView || name.contains("GADMedia")
        let isBanner = view is BannerView || name.contains("GADBanner")
        guard isNative || isMedia || isBanner else { return false }
        if isUnderNativeHost(view) { return false }
        return view.superview === window
    }

    private static func isUnderNativeHost(_ view: UIView) -> Bool {
        var cur: UIView? = view
        while let node = cur {
            if node.accessibilityIdentifier == "srp.nativeAd.host" { return true }
            cur = node.superview
        }
        return false
    }

    /// Any full-screen ad: not while one is showing and not while recording.
    private func canShowFullscreen() -> Bool {
        guard adsAllowed, !fullscreenShowing else { return false }
        guard LiveClock.status == .idle || !LiveClock.isExtensionAlive else { return false }
        return UIApplication.adPresenter() != nil
    }

    /// Sheets / pickers must finish dismissing or the interstitial presents
    /// on a controller that is about to disappear and the user never sees it.
    private func waitForPresentableHost() async {
        for _ in 0..<20 {
            if let root = UIApplication.keyRootViewController() {
                let presented = root.presentedViewController
                if presented == nil || presented?.isBeingDismissed == true {
                    return
                }
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    private func waitForInterstitialFill() async {
        if !interstitials.isEmpty { return }
        preload()
        for _ in 0..<20 {
            if !interstitials.isEmpty { return }
            try? await Task.sleep(nanoseconds: 400_000_000)
        }
    }

    /// Seconds left on the interstitial cool-down (Remote Config
    /// `interstitial_cooldown_seconds`), counted from the moment the previous
    /// interstitial was **dismissed**. 0 = an interstitial may show now.
    var interstitialCooldownRemaining: TimeInterval {
        guard lastInterstitialAt != Date.distantPast else { return 0 }
        return max(0, rc.interstitialCooldownSeconds - Date().timeIntervalSince(lastInterstitialAt))
    }

    /// Interstitial gates, all from Remote Config: kill switch, cool-down timer,
    /// first-show delay after launch, per-session cap. Nothing hard-coded.
    private func interstitialGate() -> String? {
        guard rc.interstitialEnabled else { return "skipped_disabled" }
        if interstitialCooldownRemaining > 0 { return "skipped_cooldown" }
        if Date().timeIntervalSince(sessionStartedAt) < rc.interstitialFirstShowDelaySeconds { return "skipped_first_delay" }
        let cap = rc.interstitialMaxPerSession
        if cap > 0, interstitialsThisSession >= cap { return "skipped_session_cap" }
        return nil
    }

    // MARK: - Temporary debug helpers (home top-bar chips)

    var debugAdsAllowed: Bool { adsAllowed }
    var debugPoolSummary: String {
        "inter=\(interstitials.count)(loading \(loadingInterstitialUnits.count)) rewarded=\(rewarded != nil ? 1 : 0) rewardedInt=\(rewardedInterstitial != nil ? 1 : 0) appOpen=\(appOpen != nil ? 1 : 0)"
    }

    /// Seconds left on the interstitial cool-down (0 = ready).
    var debugInterstitialCooldownRemaining: Int { Int(interstitialCooldownRemaining.rounded(.up)) }

    /// Clears interstitial cool-down / session counters so the next leave can show an ad.
    func debugResetInterstitialCooldown() {
        lastInterstitialAt = Date.distantPast
        lastFullscreenAt = Date.distantPast
        interstitialsThisSession = 0
        adOwed = true
        preload()
    }

    // MARK: - App open

    func showAppOpenIfAvailable(placement: String = "app_resume", onDone: @escaping () -> Void = {}) {
        if Prefs.shared.hasProAccess { onDone(); return }
        guard rc.adsEnabled, rc.appOpenEnabled else {
            onDone(); return
        }
        if placement.hasPrefix("app_launch"), !rc.appOpenShowOnLaunch { onDone(); return }
        if Date().timeIntervalSince(lastFullscreenAt) < rc.appOpenCooldownSeconds {
            AppAnalytics.ad(status: "skipped_cooldown", format: "app_open", placement: placement, unitId: AdConfig.appOpen)
            onDone(); return
        }
        // Never right after a recording: the user came back to see their video.
        guard canShowFullscreen(), Date() > suppressUntil,
              !PostProcessor.hasPendingCaptures, !PostProcessor.shared.working,
              PostProcessor.shared.lastVideo == nil,
              let ad = appOpen, let at = appOpenLoadedAt,
              Date().timeIntervalSince(at) < rc.appOpenMaxAge,
              let vc = UIApplication.topViewController() else {
            if sdkReady, appOpen == nil || (appOpenLoadedAt.map { Date().timeIntervalSince($0) >= rc.appOpenMaxAge } ?? false) {
                appOpen = nil
                AppAnalytics.ad(status: "not_ready", format: "app_open", placement: placement, unitId: AdConfig.appOpen)
                loadAppOpen()
            }
            if placement == "app_launch" {
                // Consent/ATT usually finish after the splash: show the launch ad as
                // soon as it loads, while the user is still on a fresh home screen.
                launchAppOpenDeadline = Date().addingTimeInterval(rc.appOpenLaunchWindowSeconds)
            }
            onDone()
            return
        }
        appOpen = nil
        pendingDone = onDone
        present(ad, format: "app_open", placement: placement, unit: AdConfig.appOpen, from: vc)
    }

    private var launchAppOpenDeadline: Date?

    /// Deferred cold-start app-open: only within the launch window, only on
    /// the untouched home screen (no feature, sheet, paywall or capture).
    private func showLaunchAppOpenIfStillFresh() {
        guard let deadline = launchAppOpenDeadline else { return }
        launchAppOpenDeadline = nil
        guard Date() < deadline, Router.shared.route == nil, Router.shared.paywall == nil,
              !RecordingController.shared.isBusy, !RecordingController.shared.captureRequestPending,
              UIApplication.shared.applicationState == .active else { return }
        showAppOpenIfAvailable(placement: "app_launch_deferred")
    }

    // MARK: - Interstitial on opening an edit tool

    /// Shows an interstitial before the listed edit tools open. If ads are off,
    /// cooling down, or not loaded, `onDone` runs immediately so the tool is
    /// never blocked.
    func showFeatureOpenInterstitial(placement: String, onDone: @escaping () -> Void) {
        guard adsAllowed, rc.interstitialEnabled else { onDone(); return }
        Task { @MainActor in
            await self.waitForPresentableHost()
            if let skipped = self.interstitialGate() {
                AppAnalytics.ad(status: "not_ready", format: "interstitial", placement: placement,
                                errorCode: skipped)
                onDone(); return
            }
            await self.waitForInterstitialFill()
            guard self.canShowFullscreen(), !self.interstitials.isEmpty,
                  let vc = UIApplication.adPresenter() else {
                AppAnalytics.ad(status: "not_ready", format: "interstitial", placement: placement,
                                errorCode: self.interstitials.isEmpty ? "no_fill" : "busy")
                self.preload()
                onDone()
                return
            }
            let ad = self.interstitials.removeFirst()
            self.pendingDone = onDone
            self.present(ad, format: "interstitial", placement: placement, unit: ad.adUnitID, from: vc)
        }
    }

    // MARK: - Interstitial on leaving a feature

    /// Counts a leave from a feature; on every N-th one shows an interstitial,
    /// then calls `onDone`. Free leaves call `onDone` immediately.
    func showReturnInterstitial(onDone: @escaping () -> Void = {}) {
        guard adsAllowed, rc.interstitialEnabled else { onDone(); return }
        featureExits += 1
        let due = adOwed || featureExits % exitsPerInterstitial == 0
        guard due else { onDone(); return }
        Task { @MainActor in
            await self.waitForPresentableHost()
            if let skipped = self.interstitialGate() {
                // Cool-down (or cap / first delay) still running: this leave is free.
                // Nothing is "owed" — the next leave after the timer ends shows the ad.
                AppAnalytics.ad(status: "not_ready", format: "interstitial", placement: "back_to_home",
                                errorCode: skipped)
                onDone(); return
            }
            await self.waitForInterstitialFill()
            guard self.canShowFullscreen(), !self.interstitials.isEmpty,
                  let vc = UIApplication.adPresenter() else {
                AppAnalytics.ad(status: "not_ready", format: "interstitial", placement: "back_to_home",
                                errorCode: self.interstitials.isEmpty ? "no_fill" : "busy")
                self.adOwed = true
                self.preload()
                onDone()
                return
            }
            self.adOwed = false
            let ad = self.interstitials.removeFirst()
            self.pendingDone = onDone
            self.present(ad, format: "interstitial", placement: "back_to_home", unit: ad.adUnitID, from: vc)
        }
    }

    /// Shows an owed interstitial when the home screen reappears.
    func maybeShowOwedInterstitial() {
        guard adOwed, adsAllowed, canShowFullscreen(), interstitialGate() == nil, !interstitials.isEmpty,
              let vc = UIApplication.topViewController() else { return }
        adOwed = false
        let ad = interstitials.removeFirst()
        present(ad, format: "interstitial", placement: "back_to_home", unit: ad.adUnitID, from: vc)
    }

    private func present(_ ad: FullScreenPresentingAd, format: String, placement: String,
                         unit: String, from vc: UIViewController) {
        activeAdFormat = format
        activeAdPlacement = placement
        activeAdUnit = unit
        activeAdNetwork = Self.network(ad)
        if format == "interstitial" {
            interstitialsThisSession += 1
            // Cool-down starts when the ad is dismissed (see fullscreenEnded).
        }
        AdjustTracker.impression(format: format, unitId: unit)
        AppAnalytics.ad(status: "shown", format: format, placement: placement, unitId: unit, network: activeAdNetwork)
        if let a = ad as? InterstitialAd { a.present(from: vc) }
        else if let a = ad as? AppOpenAd { a.present(from: vc) }
    }

    // MARK: - Rewarded

    var isRewardedReady: Bool { rewarded != nil || rewardedInterstitial != nil }

    /// `completion(true)` only when the SDK reported the reward.
    func showRewarded(placement: String = "paywall_reward_button", completion: @escaping (Bool) -> Void) {
        guard sdkReady, rc.adsEnabled, rc.rewardedEnabled || rc.rewardedInterstitialEnabled else {
            completion(false); return
        }
        // If nothing is cached yet, kick a load and wait briefly instead of failing immediately.
        if !isRewardedReady {
            preload()
            Task { @MainActor in
                for _ in 0..<20 {
                    if self.isRewardedReady { break }
                    try? await Task.sleep(nanoseconds: 400_000_000)
                }
                self.presentRewardedIfReady(placement: placement, completion: completion)
            }
            return
        }
        presentRewardedIfReady(placement: placement, completion: completion)
    }

    private func presentRewardedIfReady(placement: String, completion: @escaping (Bool) -> Void) {
        guard let vc = UIApplication.topViewController() else {
            AppAnalytics.ad(status: "not_ready", format: "rewarded", placement: placement, unitId: AdConfig.rewarded,
                            errorCode: "no_view_controller")
            completion(false); return
        }
        rewardEarned = false
        rewardCompletion = completion
        if rc.rewardedEnabled, let ad = rewarded {
            rewarded = nil
            activeAdFormat = "rewarded"
            activeAdPlacement = placement
            activeAdUnit = AdConfig.rewarded
            activeAdNetwork = loadedAdNetworkName(ad.responseInfo)
            AdjustTracker.impression(format: "rewarded", unitId: AdConfig.rewarded)
            AppAnalytics.ad(status: "shown", format: "rewarded", placement: placement, unitId: AdConfig.rewarded, network: activeAdNetwork)
            ad.present(from: vc) { [weak self] in
                Task { @MainActor in
                    self?.rewardEarned = true
                    AppAnalytics.ad(status: "reward_earned", format: "rewarded", placement: placement, unitId: AdConfig.rewarded)
                }
            }
        } else if rc.rewardedInterstitialEnabled, let ad = rewardedInterstitial {
            rewardedInterstitial = nil
            activeAdFormat = "rewarded_interstitial"
            activeAdPlacement = placement
            activeAdUnit = AdConfig.rewardedInterstitial
            activeAdNetwork = loadedAdNetworkName(ad.responseInfo)
            AdjustTracker.impression(format: "rewarded_interstitial", unitId: AdConfig.rewardedInterstitial)
            AppAnalytics.ad(status: "shown", format: "rewarded_interstitial", placement: placement,
                            unitId: AdConfig.rewardedInterstitial, network: activeAdNetwork)
            ad.present(from: vc) { [weak self] in
                Task { @MainActor in
                    self?.rewardEarned = true
                    AppAnalytics.ad(status: "reward_earned", format: "rewarded_interstitial", placement: placement,
                                    unitId: AdConfig.rewardedInterstitial)
                }
            }
        } else {
            rewardCompletion = nil
            AppAnalytics.ad(status: "not_ready", format: "rewarded", placement: placement, unitId: AdConfig.rewarded,
                            errorCode: "no_fill")
            preload()
            completion(false)
        }
    }

    /// One completed rewarded video toward the N-video unlock.
    /// Returns true when this video completed the set.
    @discardableResult
    func creditRewardedVideo() -> Bool {
        let p = Prefs.shared
        let needed = rc.rewardAdsNeeded
        p.rewardProgress += 1
        AppAnalytics.featureStep(AppAnalytics.Feature.rewardedUnlock, step: p.rewardProgress,
                                 name: "processing_started")
        if p.rewardProgress >= needed {
            p.rewardProgress = 0
            let hours = rc.rewardUnlockHours
            Store.shared.grantUnlock(seconds: TimeInterval(hours * 3600))
            SoundFx.reward()
            AppAnalytics.featureComplete(AppAnalytics.Feature.rewardedUnlock, status: "success",
                                         outputAction: "none", dataTypes: "none", itemCount: needed)
            return true
        }
        return false
    }

    fileprivate func fullscreenEnded(failed: Bool = false, error: Error? = nil) {
        fullscreenShowing = false
        lastFullscreenAt = Date()
        let elapsed = Int(max(0, Date().timeIntervalSince(adShownAt) * 1000))
        let format = activeAdFormat.isEmpty ? "unknown" : activeAdFormat
        if failed {
            AppAnalytics.ad(status: "show_failed", format: format, placement: activeAdPlacement,
                            unitId: activeAdUnit, network: activeAdNetwork,
                            errorCode: error.map { "gad_\(($0 as NSError).code)" } ?? "present_failed")
            if format == "interstitial" { interstitialsThisSession = max(0, interstitialsThisSession - 1) }
        } else if !activeAdFormat.isEmpty {
            AppAnalytics.ad(status: "dismissed", format: format, placement: activeAdPlacement,
                            unitId: activeAdUnit, network: activeAdNetwork, elapsedMs: elapsed)
            // The RC cool-down timer runs from the end of the ad, not its start.
            if format == "interstitial" { lastInterstitialAt = Date() }
        }
        activeAdFormat = ""
        activeAdPlacement = ""
        activeAdUnit = ""
        activeAdNetwork = nil
        let done = pendingDone
        pendingDone = nil
        done?()
        if let cb = rewardCompletion {
            rewardCompletion = nil
            let earned = rewardEarned
            // The reward callback can land just after dismissal.
            onMain(after: 0.3) {
                cb(earned || self.rewardEarned)
                self.rewardEarned = false
            }
        }
        preload()
    }
}

extension AdsManager: FullScreenContentDelegate {
    nonisolated func adWillPresentFullScreenContent(_ ad: FullScreenPresentingAd) {
        Task { @MainActor in
            self.fullscreenShowing = true
            self.adShownAt = Date()
        }
    }

    nonisolated func adDidRecordImpression(_ ad: FullScreenPresentingAd) {
        Task { @MainActor in
            AppAnalytics.ad(status: "impression", format: self.activeAdFormat.isEmpty ? "unknown" : self.activeAdFormat,
                            placement: self.activeAdPlacement, unitId: self.activeAdUnit, network: self.activeAdNetwork)
        }
    }

    nonisolated func adDidDismissFullScreenContent(_ ad: FullScreenPresentingAd) {
        Task { @MainActor in self.fullscreenEnded() }
    }

    nonisolated func ad(_ ad: FullScreenPresentingAd, didFailToPresentFullScreenContentWithError error: Error) {
        Task { @MainActor in self.fullscreenEnded(failed: true, error: error) }
    }

    nonisolated func adDidRecordClick(_ ad: FullScreenPresentingAd) {
        Task { @MainActor in
            AppAnalytics.ad(status: "clicked", format: self.activeAdFormat.isEmpty ? "unknown" : self.activeAdFormat,
                            placement: self.activeAdPlacement, unitId: self.activeAdUnit, network: self.activeAdNetwork)
        }
    }
}

extension UIApplication {
    static func topViewController(_ base: UIViewController? = nil) -> UIViewController? {
        let root = base ?? UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first(where: \.isKeyWindow)?.rootViewController
        if let nav = root as? UINavigationController { return topViewController(nav.visibleViewController) }
        if let tab = root as? UITabBarController { return topViewController(tab.selectedViewController) }
        if let presented = root?.presentedViewController, !presented.isBeingDismissed {
            return topViewController(presented)
        }
        return root
    }

    /// Presenter for full-screen ads: skip a sheet that is still dismissing.
    static func adPresenter() -> UIViewController? {
        topViewController()
    }

    static func keyRootViewController() -> UIViewController? {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first(where: \.isKeyWindow)?.rootViewController
    }
}

/// Accepts optional or non-optional `responseInfo` so banner, native, and
/// fullscreen GMA types all compile against the same lookup.
func loadedAdNetworkName(_ responseInfo: ResponseInfo?) -> String? {
    responseInfo?.loadedAdNetworkResponseInfo?.adNetworkClassName
}
