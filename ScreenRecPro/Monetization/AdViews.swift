import GoogleMobileAds
import SwiftUI
import UIKit

/// Anchored adaptive banner. Collapses to zero height for PRO users, when the
/// Remote Config kill switch is off, or when no ad was served, so the layout
/// never keeps an empty grey strip. Failed loads retry with exponential
/// back-off (Remote Config `ad_retry_*`), so a slow first request at launch no
/// longer leaves the strip empty for the whole session.
struct AdBanner: View {
    enum Slot { case home, editor }
    var slot: Slot = .home

    @ObservedObject private var ads = AdsManager.shared
    @ObservedObject private var store = Store.shared
    @ObservedObject private var rc = RemoteConfigManager.shared
    @State private var loaded = false
    @State private var slotHeight: CGFloat = 50

    private var enabled: Bool { ads.sdkReady && !store.hasPro && rc.bannerEnabled }

    var body: some View {
        GeometryReader { geo in
            if enabled {
                BannerContainer(unitID: slot == .home ? AdConfig.banner1 : AdConfig.banner2,
                                placement: slot == .home ? "home_bottom_banner" : "editor_bottom_banner",
                                width: max(320, geo.size.width), loaded: $loaded, slotHeight: $slotHeight)
                    .id(slot == .home ? "home_banner" : "editor_banner")
            }
        }
        // Keep a real height while the banner loads. Collapsing to 0 first
        // left BannerView with no size, so the request never filled.
        .frame(height: enabled ? slotHeight : 0)
        .opacity(enabled && loaded ? 1 : 0)
        .clipped()
        .allowsHitTesting(enabled && loaded)
    }
}

private struct BannerContainer: UIViewRepresentable {
    let unitID: String
    let placement: String
    let width: CGFloat
    @Binding var loaded: Bool
    @Binding var slotHeight: CGFloat

    func makeCoordinator() -> Coordinator { Coordinator(loaded: $loaded, slotHeight: $slotHeight) }

    func makeUIView(context: Context) -> BannerView {
        let adSize = currentOrientationAnchoredAdaptiveBanner(width: max(320, width))
        let banner = WindowAwareBannerView(adSize: adSize)
        // Request the moment the view lands in a window (updateUIView is not
        // guaranteed to run again after that), with a safety retry 1.5 s later.
        banner.onWindow = { [weak coordinator = context.coordinator] in coordinator?.requestIfNeeded() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak coordinator = context.coordinator] in
            coordinator?.requestIfNeeded()
        }
        banner.adUnitID = unitID
        banner.delegate = context.coordinator
        context.coordinator.unitID = unitID
        context.coordinator.placement = placement
        context.coordinator.banner = banner
        banner.rootViewController = UIApplication.topViewController()
        banner.paidEventHandler = { [weak banner] value in
            AdjustTracker.paid(
                value: value,
                format: "banner",
                unitId: unitID,
                network: loadedAdNetworkName(banner.flatMap { $0.responseInfo })
            )
        }
        let height = adSize.size.height
        if height > 0 {
            DispatchQueue.main.async { slotHeight = height }
        }
        return banner
    }

    func updateUIView(_ uiView: BannerView, context: Context) {
        if uiView.rootViewController == nil { uiView.rootViewController = UIApplication.topViewController() }
        // Load only after the banner is in a window with a real size.
        if uiView.window != nil { context.coordinator.requestIfNeeded() }
    }

    static func dismantleUIView(_ uiView: BannerView, coordinator: Coordinator) {
        coordinator.cancelRetry()
        uiView.delegate = nil
    }

    final class Coordinator: NSObject, BannerViewDelegate {
        var loaded: Binding<Bool>
        var slotHeight: Binding<CGFloat>
        var unitID = ""
        var placement = ""
        weak var banner: BannerView?
        private var requestedAt = Date()
        private var attempts = 0
        private var retry: DispatchWorkItem?
        private var didRequest = false

        init(loaded: Binding<Bool>, slotHeight: Binding<CGFloat>) {
            self.loaded = loaded
            self.slotHeight = slotHeight
        }

        func requestIfNeeded() {
            guard !didRequest else { return }
            request()
        }

        func request() {
            guard let banner, banner.window != nil,
                  RemoteConfigManager.bannerEnabledNow, !Prefs.shared.hasProAccess else { return }
            didRequest = true
            requestedAt = Date()
            if banner.rootViewController == nil {
                banner.rootViewController = UIApplication.topViewController()
            }
            AppAnalytics.ad(status: "requested", format: "banner", placement: placement, unitId: unitID)
            banner.load(Request())
        }

        func cancelRetry() {
            retry?.cancel()
            retry = nil
        }

        private func scheduleRetry() {
            cancelRetry()
            attempts += 1
            let attempt = attempts
            Task { @MainActor [weak self] in
                guard let self else { return }
                let delay = RemoteConfigManager.shared.retryDelay(attempt: attempt)
                let work = DispatchWorkItem { [weak self] in
                    guard let self, self.banner != nil else { return }
                    Task { @MainActor in
                        guard !Prefs.shared.hasProAccess, RemoteConfigManager.bannerEnabledNow else { return }
                        self.request()
                    }
                }
                self.retry = work
                DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
            }
        }

        func bannerViewDidReceiveAd(_ bannerView: BannerView) {
            attempts = 0
            loaded.wrappedValue = true
            let height = bannerView.adSize.size.height
            if height > 0 { slotHeight.wrappedValue = height }
            let ms = Int(Date().timeIntervalSince(requestedAt) * 1000)
            let network = loadedAdNetworkName(bannerView.responseInfo)
            AppAnalytics.ad(status: "loaded", format: "banner", placement: placement, unitId: unitID,
                            network: network, elapsedMs: ms)
            AppAnalytics.ad(status: "shown", format: "banner", placement: placement, unitId: unitID, network: network)
        }

        func bannerView(_ bannerView: BannerView, didFailToReceiveAdWithError error: Error) {
            loaded.wrappedValue = false
            didRequest = false
            let ms = Int(Date().timeIntervalSince(requestedAt) * 1000)
            AppAnalytics.ad(status: "not_ready", format: "banner", placement: placement, unitId: unitID,
                            errorCode: (error as NSError).code == 3 ? "no_fill" : "gad_\((error as NSError).code)",
                            elapsedMs: ms)
            scheduleRetry()
        }

        func bannerViewDidRecordImpression(_ bannerView: BannerView) {
            AppAnalytics.ad(status: "impression", format: "banner", placement: placement, unitId: unitID,
                            network: loadedAdNetworkName(bannerView.responseInfo))
        }

        func bannerViewDidRecordClick(_ bannerView: BannerView) {
            AppAnalytics.ad(status: "clicked", format: "banner", placement: placement, unitId: unitID,
                            network: loadedAdNetworkName(bannerView.responseInfo))
        }
    }
}

/// `BannerView` that tells its coordinator when it is attached to a window.
final class WindowAwareBannerView: BannerView {
    var onWindow: (() -> Void)?
    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { onWindow?() }
    }
}

/// Native ad card (Settings tab only). Pass `active: false` when Settings is
/// off-screen so we never keep a live GADMediaView around for Edit tools.
struct NativeAdCard: View {
    var active: Bool = true
    @ObservedObject private var ads = AdsManager.shared
    @ObservedObject private var store = Store.shared
    @ObservedObject private var rc = RemoteConfigManager.shared
    @State private var ad: NativeAd?
    @State private var loader: NativeLoader?

    var body: some View {
        // Always keep a non-empty host. An empty Group never appears, so the
        // native request never started and the Settings card stayed blank.
        ZStack {
            Color.clear.frame(height: 1)
            if active, let ad, !store.hasPro, rc.nativeEnabled {
                NativeAdViewRep(ad: ad)
                    .frame(maxWidth: .infinity)
                    .frame(height: 300)
                    .card()
                    .accessibilityIdentifier("srp.nativeAd.host")
            }
        }
        .onAppear {
            if active { load() }
        }
        .onChange(of: active) { isActive in
            if isActive { load() } else { tearDown(); AdsManager.shared.purgeOrphanedAdViews() }
        }
        .onChange(of: ads.sdkReady) { ready in if ready, active { load() } }
        .onChange(of: rc.revision) { _ in if active { load() } }
        .onChange(of: rc.nativeEnabled) { enabled in
            if enabled, active { load() } else if !enabled { tearDown() }
        }
        .task(id: "\(active)-\(ads.sdkReady)-\(rc.nativeEnabled)") {
            if active { load() }
        }
    }

    /// AdMob native ads stay valid for 1 h; keep the last one so flipping to
    /// Settings and back does not issue a new request every time.
    private static var cache: (ad: NativeAd, loadedAt: Date)?
    private static let cacheTTL: TimeInterval = 50 * 60

    private func load() {
        guard active, ads.sdkReady, !store.hasPro, rc.nativeEnabled, ad == nil else { return }
        if loader != nil { return }
        if let c = Self.cache, Date().timeIntervalSince(c.loadedAt) < Self.cacheTTL {
            ad = c.ad
            return
        }
        let l = NativeLoader { fresh in
            Self.cache = (fresh, Date())
            self.ad = fresh
        }
        loader = l
        l.load()
    }

    private func tearDown() {
        loader?.cancel()
        ad = nil
        loader = nil
    }
}

final class NativeLoader: NSObject, NativeAdLoaderDelegate, NativeAdDelegate {
    private var adLoader: AdLoader?
    private let onAd: (NativeAd) -> Void
    private var requestedAt = Date()
    private var attempts = 0
    private var retry: DispatchWorkItem?
    private static let placement = "settings_native_card"

    init(onAd: @escaping (NativeAd) -> Void) { self.onAd = onAd }

    func load() {
        guard RemoteConfigManager.nativeEnabledNow, !Prefs.shared.hasProAccess else { return }
        requestedAt = Date()
        AppAnalytics.ad(status: "requested", format: "native", placement: Self.placement, unitId: AdConfig.native)
        let loader = AdLoader(adUnitID: AdConfig.native,
                              rootViewController: UIApplication.adPresenter() ?? UIApplication.topViewController(),
                              adTypes: [.native], options: nil)
        loader.delegate = self
        adLoader = loader
        loader.load(Request())
    }

    func cancel() {
        retry?.cancel()
        retry = nil
        adLoader = nil
    }

    func adLoader(_ adLoader: AdLoader, didReceive nativeAd: NativeAd) {
        attempts = 0
        let ms = Int(Date().timeIntervalSince(requestedAt) * 1000)
        let network = loadedAdNetworkName(nativeAd.responseInfo)
        AppAnalytics.ad(status: "loaded", format: "native", placement: Self.placement, unitId: AdConfig.native,
                        network: network, elapsedMs: ms)
        AppAnalytics.ad(status: "shown", format: "native", placement: Self.placement, unitId: AdConfig.native, network: network)
        nativeAd.delegate = self
        nativeAd.paidEventHandler = { value in
            AdjustTracker.paid(value: value, format: "native", unitId: AdConfig.native, network: network)
        }
        DispatchQueue.main.async { self.onAd(nativeAd) }
    }

    func adLoader(_ adLoader: AdLoader, didFailToReceiveAdWithError error: Error) {
        let ms = Int(Date().timeIntervalSince(requestedAt) * 1000)
        AppAnalytics.ad(status: "not_ready", format: "native", placement: Self.placement, unitId: AdConfig.native,
                        errorCode: (error as NSError).code == 3 ? "no_fill" : "gad_\((error as NSError).code)",
                        elapsedMs: ms)
        attempts += 1
        let attempt = attempts
        Task { @MainActor [weak self] in
            guard let self else { return }
            let delay = RemoteConfigManager.shared.retryDelay(attempt: attempt)
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                Task { @MainActor in
                    guard !Prefs.shared.hasProAccess, RemoteConfigManager.nativeEnabledNow else { return }
                    self.load()
                }
            }
            self.retry = work
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }

    func nativeAdDidRecordImpression(_ nativeAd: NativeAd) {
        AppAnalytics.ad(status: "impression", format: "native", placement: Self.placement, unitId: AdConfig.native,
                        network: loadedAdNetworkName(nativeAd.responseInfo))
    }

    func nativeAdDidRecordClick(_ nativeAd: NativeAd) {
        AppAnalytics.ad(status: "clicked", format: "native", placement: Self.placement, unitId: AdConfig.native,
                        network: loadedAdNetworkName(nativeAd.responseInfo))
    }
}

private struct NativeAdViewRep: UIViewRepresentable {
    let ad: NativeAd

    func makeUIView(context: Context) -> NativeAdView {
        let view = NativeAdView()
        view.backgroundColor = .clear
        view.accessibilityIdentifier = "srp.nativeAd.host"
        view.clipsToBounds = true

        let badge = UILabel()
        badge.text = "Ad"
        badge.font = .systemFont(ofSize: 11, weight: .bold)
        badge.textColor = .white
        badge.backgroundColor = UIColor(hex: 0xF6C445)
        badge.textAlignment = .center
        badge.layer.cornerRadius = 4
        badge.clipsToBounds = true

        let icon = UIImageView()
        icon.layer.cornerRadius = 8
        icon.clipsToBounds = true
        icon.contentMode = .scaleAspectFill

        let headline = UILabel()
        headline.font = .systemFont(ofSize: 16, weight: .semibold)
        headline.numberOfLines = 2

        let body = UILabel()
        body.font = .systemFont(ofSize: 13)
        body.textColor = .secondaryLabel
        body.numberOfLines = 2

        let media = MediaView()
        media.contentMode = .scaleAspectFill
        media.clipsToBounds = true

        let cta = UIButton(type: .system)
        cta.backgroundColor = Brand.uiPrimary
        cta.setTitleColor(.white, for: .normal)
        cta.titleLabel?.font = .systemFont(ofSize: 15, weight: .semibold)
        cta.layer.cornerRadius = 10
        cta.isUserInteractionEnabled = false // the SDK handles the tap

        [badge, icon, headline, body, media, cta].forEach {
            $0.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview($0)
        }
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 12),
            icon.topAnchor.constraint(equalTo: view.topAnchor, constant: 12),
            icon.widthAnchor.constraint(equalToConstant: 40),
            icon.heightAnchor.constraint(equalToConstant: 40),
            headline.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 10),
            headline.trailingAnchor.constraint(equalTo: badge.leadingAnchor, constant: -8),
            headline.topAnchor.constraint(equalTo: icon.topAnchor),
            badge.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -12),
            badge.topAnchor.constraint(equalTo: view.topAnchor, constant: 12),
            badge.widthAnchor.constraint(equalToConstant: 26),
            body.leadingAnchor.constraint(equalTo: headline.leadingAnchor),
            body.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -12),
            body.topAnchor.constraint(equalTo: headline.bottomAnchor, constant: 2),
            media.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 12),
            media.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -12),
            media.topAnchor.constraint(equalTo: body.bottomAnchor, constant: 10),
            media.heightAnchor.constraint(equalToConstant: 140),
            media.bottomAnchor.constraint(equalTo: cta.topAnchor, constant: -10),
            cta.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 12),
            cta.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -12),
            cta.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -12),
            cta.heightAnchor.constraint(equalToConstant: 44)
        ])

        view.iconView = icon
        view.headlineView = headline
        view.bodyView = body
        view.mediaView = media
        view.callToActionView = cta
        return view
    }

    func updateUIView(_ view: NativeAdView, context: Context) {
        (view.headlineView as? UILabel)?.text = ad.headline
        (view.bodyView as? UILabel)?.text = ad.body
        (view.iconView as? UIImageView)?.image = ad.icon?.image
        view.iconView?.isHidden = ad.icon == nil
        (view.callToActionView as? UIButton)?.setTitle(ad.callToAction, for: .normal)
        view.mediaView?.mediaContent = ad.mediaContent
        view.nativeAd = ad
    }

    static func dismantleUIView(_ view: NativeAdView, coordinator: ()) {
        view.nativeAd = nil
        view.mediaView?.mediaContent = nil
        view.mediaView?.removeFromSuperview()
        view.subviews.forEach { sub in
            if sub is MediaView {
                (sub as? MediaView)?.mediaContent = nil
                sub.removeFromSuperview()
            }
        }
        view.removeFromSuperview()
        AdsManager.shared.purgeOrphanedAdViews()
    }
}
