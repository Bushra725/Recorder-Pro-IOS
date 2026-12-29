import AppTrackingTransparency
import Foundation
import GoogleMobileAds
import UIKit
import UserMessagingPlatform

/// In-memory trace of every ad event (request, fill, no-fill, show, skip…)
/// plus a snapshot of every gate an ad has to pass. Debug chip **ADS** shows
/// it and copies it to the clipboard. Nothing here is sent anywhere.
enum AdDiagnostics {
    struct Event {
        let at: Date
        let status: String
        let format: String
        let placement: String
        let unitId: String
        let network: String?
        let errorCode: String
        let elapsedMs: Int?
    }

    private static let lock = NSLock()
    private static var events: [Event] = []
    private static var lastByFormat: [String: Event] = [:]

    static func record(status: String, format: String, placement: String, unitId: String,
                       network: String?, errorCode: String, elapsedMs: Int?) {
        let e = Event(at: Date(), status: status, format: format, placement: placement, unitId: unitId,
                      network: network, errorCode: errorCode, elapsedMs: elapsedMs)
        lock.lock()
        events.append(e)
        if events.count > 60 { events.removeFirst(events.count - 60) }
        lastByFormat[format] = e
        lock.unlock()
    }

    @MainActor
    static func report() -> String {
        let rc = RemoteConfigManager.shared
        let ads = AdsManager.shared
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss"
        var lines: [String] = []
        #if DEBUG
        lines.append("build: DEBUG (Google test ad units)")
        #else
        lines.append("build: RELEASE (" + (AdConfig.useTestAds ? "TEST units via RC use_test_ads" : "LIVE units") + ")")
        #endif
        lines.append("GMA SDK: \(string(forVersion: MobileAds.shared.versionNumber))")
        lines.append("sdkReady: \(ads.sdkReady)  pro: \(Prefs.shared.hasProAccess)  adsAllowed: \(ads.debugAdsAllowed)")
        let ci = ConsentInformation.shared
        lines.append("UMP: status=\(consentName(ci.consentStatus)) canRequestAds=\(ci.canRequestAds) privacyOptions=\(ci.privacyOptionsRequirementStatus == .required)")
        lines.append("ATT: \(attName())")
        lines.append("RC ready=\(rc.ready) ads=\(rc.adsEnabled) banner=\(rc.bannerEnabled) native=\(rc.nativeEnabled) inter=\(rc.interstitialEnabled) appOpen=\(rc.appOpenEnabled) rewarded=\(rc.rewardedEnabled)")
        lines.append("RC raw: " + ["ads_enabled", "banner_enabled", "native_enabled", "interstitial_enabled", "interstitial_cooldown_seconds", "interstitial_exit_interval"]
            .map { "\($0)=\(rc.debugRaw($0))" }.joined(separator: " "))
        lines.append("cooldown left: \(Int(ads.interstitialCooldownRemaining))s  pool: \(ads.debugPoolSummary)")
        lines.append("")
        lines.append("last per format:")
        lock.lock()
        let last = lastByFormat
        let all = events
        lock.unlock()
        for (fmt, e) in last.sorted(by: { $0.key < $1.key }) {
            lines.append("  \(fmt): \(e.status) \(e.errorCode == "none" ? "" : "(" + e.errorCode + ")") @\(f.string(from: e.at))")
        }
        lines.append("")
        lines.append("recent events:")
        for e in all.suffix(25) {
            var s = "  \(f.string(from: e.at)) \(e.format) \(e.status)"
            if e.errorCode != "none" { s += " err=\(e.errorCode)" }
            if let ms = e.elapsedMs { s += " \(ms)ms" }
            if !e.placement.isEmpty { s += " @\(e.placement)" }
            lines.append(s)
        }
        return lines.joined(separator: "\n")
    }

    private static func consentName(_ s: ConsentStatus) -> String {
        switch s {
        case .obtained: return "obtained"
        case .required: return "required"
        case .notRequired: return "notRequired"
        case .unknown: return "unknown"
        @unknown default: return "?"
        }
    }

    private static func attName() -> String {
        switch ATTrackingManager.trackingAuthorizationStatus {
        case .notDetermined: return "notDetermined"
        case .restricted: return "restricted"
        case .denied: return "denied"
        case .authorized: return "authorized"
        @unknown default: return "?"
        }
    }

    private static func string(forVersion v: VersionNumber) -> String {
        "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
    }
}
