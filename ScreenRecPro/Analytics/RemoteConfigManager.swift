import FirebaseRemoteConfig
import Foundation

/// Firebase Remote Config for production kill-switches and monetisation knobs.
///
/// Every ad decision reads from here — nothing about ad cadence is hard-coded
/// in `AdsManager` / `AdViews`. Defaults match the shipped behaviour so a
/// failed fetch never changes the product. Real-time updates are activated
/// as soon as the console publishes them (no restart needed).
@MainActor
final class RemoteConfigManager: ObservableObject {
    static let shared = RemoteConfigManager()

    private let rc = RemoteConfig.remoteConfig()
    @Published private(set) var ready = false
    /// Bumped on every activation so observers re-read values.
    @Published private(set) var revision = 0
    private var listener: ConfigUpdateListenerRegistration?

    // Keys — create matching parameters in Firebase Console › Remote Config.
    enum Key {
        // Global
        static let adsEnabled = "ads_enabled"
        static let useTestAds = "use_test_ads"
        // Per format
        static let appOpenEnabled = "app_open_enabled"
        static let bannerEnabled = "banner_enabled"
        static let nativeEnabled = "native_enabled"
        static let interstitialEnabled = "interstitial_enabled"
        static let rewardedEnabled = "rewarded_enabled"
        static let rewardedInterstitialEnabled = "rewarded_interstitial_enabled"
        // Interstitial cadence
        static let interstitialExitInterval = "interstitial_exit_interval"
        static let interstitialCooldownSeconds = "interstitial_cooldown_seconds"
        static let interstitialMaxPerSession = "interstitial_max_per_session"
        static let interstitialFirstShowDelaySeconds = "interstitial_first_show_delay_seconds"
        // App open
        static let appOpenCooldownSeconds = "app_open_cooldown_seconds"
        static let appOpenMaxAgeHours = "app_open_max_age_hours"
        static let appOpenShowOnLaunch = "app_open_show_on_launch"
        static let appOpenLaunchWindowSeconds = "app_open_launch_window_seconds"
        // Loading
        static let adRetryBaseSeconds = "ad_retry_base_seconds"
        static let adRetryMaxSeconds = "ad_retry_max_seconds"
        static let bannerRefreshSeconds = "banner_refresh_seconds"
        // Rewarded unlock
        static let rewardAdsNeeded = "reward_ads_needed"
        static let rewardUnlockHours = "reward_unlock_hours"
        // Product
        static let minAppVersion = "min_app_version"
        static let paywallSoftPrompt = "paywall_soft_prompt"
        static let pushPromptDelaySeconds = "push_prompt_delay_seconds"
    }

    static let defaults: [String: NSObject] = [
        Key.adsEnabled: true as NSObject,
        Key.useTestAds: false as NSObject,
        Key.appOpenEnabled: true as NSObject,
        Key.bannerEnabled: true as NSObject,
        Key.nativeEnabled: true as NSObject,
        Key.interstitialEnabled: true as NSObject,
        Key.rewardedEnabled: true as NSObject,
        Key.rewardedInterstitialEnabled: true as NSObject,
        Key.interstitialExitInterval: 1 as NSObject,                // cadence is the cool-down timer
        Key.interstitialCooldownSeconds: 30 as NSObject,
        Key.interstitialMaxPerSession: 0 as NSObject,          // 0 = unlimited
        Key.interstitialFirstShowDelaySeconds: 0 as NSObject,  // seconds after launch before 1st interstitial
        Key.appOpenCooldownSeconds: 8 as NSObject,
        Key.appOpenMaxAgeHours: 4 as NSObject,
        Key.appOpenShowOnLaunch: true as NSObject,
        Key.appOpenLaunchWindowSeconds: 25 as NSObject,
        Key.adRetryBaseSeconds: 5 as NSObject,
        Key.adRetryMaxSeconds: 300 as NSObject,
        Key.bannerRefreshSeconds: 0 as NSObject,               // 0 = AdMob console setting
        Key.rewardAdsNeeded: 3 as NSObject,
        Key.rewardUnlockHours: 24 as NSObject,
        Key.minAppVersion: "1.0.0" as NSObject,
        Key.paywallSoftPrompt: true as NSObject,
        Key.pushPromptDelaySeconds: 20 as NSObject,
    ]

    // MARK: - Ads

    var adsEnabled: Bool { Self.adsEnabledNow }

    /// Ad SDK callbacks and `AppAnalytics.ad` are not MainActor-isolated, so
    /// they cannot read the instance `adsEnabled` property. Remote Config
    /// itself is safe to query from any thread.
    nonisolated static var adsEnabledNow: Bool {
        parseBool(RemoteConfig.remoteConfig()["ads_enabled"], defaultIfEmpty: true)
    }

    /// Release-build verification switch: `use_test_ads = true` in Remote
    /// Config makes every request use Google's sample units (never ship it on;
    /// it exists so a Release build can prove the pipeline without live fill).
    nonisolated static var useTestAdsNow: Bool {
        parseBool(RemoteConfig.remoteConfig()["use_test_ads"], defaultIfEmpty: false)
    }

    /// Banner/native SDK callbacks and UIViewRepresentable coordinators are
    /// not MainActor-isolated, so they cannot read the instance flags.
    nonisolated static var bannerEnabledNow: Bool {
        adsEnabledNow && parseBool(RemoteConfig.remoteConfig()["banner_enabled"], defaultIfEmpty: true)
    }
    nonisolated static var nativeEnabledNow: Bool {
        adsEnabledNow && parseBool(RemoteConfig.remoteConfig()["native_enabled"], defaultIfEmpty: true)
    }

    var appOpenEnabled: Bool { adsEnabled && bool(Key.appOpenEnabled) }
    var bannerEnabled: Bool { Self.bannerEnabledNow }
    var nativeEnabled: Bool { Self.nativeEnabledNow }
    var interstitialEnabled: Bool { adsEnabled && bool(Key.interstitialEnabled) }
    var rewardedEnabled: Bool { adsEnabled && bool(Key.rewardedEnabled) }
    var rewardedInterstitialEnabled: Bool { adsEnabled && bool(Key.rewardedInterstitialEnabled) }

    /// Show an interstitial on every N-th feature exit.
    var interstitialExitInterval: Int { max(1, int(Key.interstitialExitInterval)) }
    /// Minimum seconds between two interstitials (the "cool-down timer").
    var interstitialCooldownSeconds: TimeInterval { TimeInterval(max(0, int(Key.interstitialCooldownSeconds))) }
    /// 0 = unlimited.
    var interstitialMaxPerSession: Int { max(0, int(Key.interstitialMaxPerSession)) }
    var interstitialFirstShowDelaySeconds: TimeInterval { TimeInterval(max(0, int(Key.interstitialFirstShowDelaySeconds))) }

    var appOpenCooldownSeconds: TimeInterval { TimeInterval(max(0, int(Key.appOpenCooldownSeconds))) }
    var appOpenMaxAge: TimeInterval { TimeInterval(max(1, int(Key.appOpenMaxAgeHours))) * 3600 }
    var appOpenShowOnLaunch: Bool { bool(Key.appOpenShowOnLaunch) }
    var appOpenLaunchWindowSeconds: TimeInterval { TimeInterval(max(0, int(Key.appOpenLaunchWindowSeconds))) }

    var adRetryBaseSeconds: TimeInterval { TimeInterval(max(1, int(Key.adRetryBaseSeconds))) }
    var adRetryMaxSeconds: TimeInterval { TimeInterval(max(5, int(Key.adRetryMaxSeconds))) }
    var bannerRefreshSeconds: Int { max(0, int(Key.bannerRefreshSeconds)) }

    /// Exponential back-off delay for the n-th failed load (n starts at 1).
    func retryDelay(attempt: Int) -> TimeInterval {
        let n = max(1, min(attempt, 10))
        return min(adRetryMaxSeconds, adRetryBaseSeconds * pow(2, Double(n - 1)))
    }

    // MARK: - Rewarded unlock / product

    var rewardAdsNeeded: Int { max(1, int(Key.rewardAdsNeeded)) }
    var rewardUnlockHours: Int { max(1, int(Key.rewardUnlockHours)) }
    var minAppVersion: String { rc[Key.minAppVersion].stringValue }
    var paywallSoftPrompt: Bool { bool(Key.paywallSoftPrompt) }
    var pushPromptDelaySeconds: TimeInterval { TimeInterval(max(0, int(Key.pushPromptDelaySeconds))) }

    /// Firebase Console values are often stored as strings. `boolValue` on a
    /// string `"false"` can stay true if the in-app default was Boolean true,
    /// which would ignore an `ads_enabled = false` kill switch.
    private func bool(_ key: String) -> Bool {
        Self.parseBool(rc[key], defaultIfEmpty: Self.defaultBool(key))
    }

    /// The in-app default for a key (what ships when the console has nothing).
    static func defaultBool(_ key: String) -> Bool {
        (defaults[key] as? NSNumber)?.boolValue ?? false
    }

    /// Raw console value + source, for the ADS diagnostics report.
    func debugRaw(_ key: String) -> String {
        let v = rc[key]
        let src: String
        switch v.source {
        case .remote: src = "remote"
        case .default: src = "default"
        case .static: src = "unset"
        @unknown default: src = "?"
        }
        return "\"\(v.stringValue)\"[\(src)]"
    }

    nonisolated private static func parseBool(_ value: RemoteConfigValue, defaultIfEmpty: Bool) -> Bool {
        let text = value.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if ["false", "0", "no", "off", "n"].contains(text) { return false }
        if ["true", "1", "yes", "on", "y", "t"].contains(text) { return true }
        if text.isEmpty {
            // A parameter created in the console with no value (or a JSON/empty
            // string) must not switch a format off: use the in-app default.
            return defaultIfEmpty
        }
        return value.boolValue
    }

    /// Firebase Console values are often stored as strings. `numberValue` on a
    /// string parameter returns 0, which would silently ignore the live
    /// `interstitial_cooldown_seconds` the console just published.
    private func int(_ key: String) -> Int {
        let value = rc[key]
        let number = value.numberValue.intValue
        let text = value.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if number == 0, let parsed = Int(text) { return parsed }
        if number == 0, let parsed = Double(text) { return Int(parsed) }
        return number
    }

    // MARK: - Fetch

    func start() {
        let settings = RemoteConfigSettings()
        #if DEBUG
        settings.minimumFetchInterval = 0
        #else
        settings.minimumFetchInterval = 3_600
        #endif
        rc.configSettings = settings
        rc.setDefaults(Self.defaults)
        Task { await fetch() }

        // Real-time updates: activate as soon as the console publishes.
        listener = rc.addOnConfigUpdateListener { [weak self] update, error in
            guard error == nil, update != nil else { return }
            self?.rc.activate { _, _ in
                Task { @MainActor in
                    self?.revision &+= 1
                    AppAnalytics.log("remote_config_updated", ["keys": update?.updatedKeys.sorted().joined(separator: ",") ?? ""])
                    AdsManager.shared.remoteConfigDidChange()
                }
            }
        }
    }

    @discardableResult
    func fetch() async -> Bool {
        do {
            let status = try await rc.fetch()
            if status == .success {
                _ = try await rc.activate()
                revision &+= 1
            }
            ready = true
            AdsManager.shared.remoteConfigDidChange()
            return true
        } catch {
            ready = true // still usable via defaults
            // Never let this be the first event of a session (screen_view(splash) must come first).
            if ScreenTracker.shared.currentScreen != "none" {
                AppAnalytics.appError(category: "network_error", code: "RC_FETCH_FAILED",
                                      message: error.localizedDescription, trigger: "auto_remote_config", isFatal: false)
            }
            return false
        }
    }

    /// Cheap refresh when the app returns to the foreground (respects the
    /// minimum fetch interval, so it is a no-op most of the time).
    func refreshIfStale() {
        Task { await fetch() }
    }

    /// True when the installed marketing version is below Remote Config's floor.
    var needsUpdate: Bool {
        compareVersion(AppConfig.versionName, isLessThan: minAppVersion)
    }

    private func compareVersion(_ a: String, isLessThan b: String) -> Bool {
        let left = a.split(separator: ".").compactMap { Int($0) }
        let right = b.split(separator: ".").compactMap { Int($0) }
        let n = max(left.count, right.count)
        for i in 0..<n {
            let x = i < left.count ? left[i] : 0
            let y = i < right.count ? right[i] : 0
            if x != y { return x < y }
        }
        return false
    }
}

extension AppConfig {
    /// Marketing version only (`CFBundleShortVersionString`), for Remote Config.
    static var versionName: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0"
    }
}
