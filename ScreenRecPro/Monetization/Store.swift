import Foundation
import StoreKit
import UIKit
import FirebaseAnalytics

/// Port of Android's BillingManager + ProState, on StoreKit 2.
///
/// * Entitlement is written only from a *verified* transaction. StoreKit 2
///   checks Apple's JWS signature on device, which replaces Android's server
///   round-trip to the Play Developer API.
/// * "Ask to Buy" / deferred payments come back as `.pending` and grant nothing.
/// * Purchased PRO and rewarded / daily-bonus PRO stay in separate flags
///   (`Prefs.isPro` vs `Prefs.rewardUnlockUntil`) so a store refresh can never
///   revoke an unlock the user earned.
@MainActor
final class Store: ObservableObject {
    static let shared = Store()

    enum Outcome { case purchased, pending, cancelled, failed(String) }

    @Published private(set) var products: [String: Product] = [:]
    @Published private(set) var loadingProducts = false
    @Published private(set) var autoRenewing = true
    @Published private(set) var checking = false
    /// Bumped whenever any PRO source changes, so views re-read `hasPro`.
    @Published private(set) var revision = 0

    private var updatesTask: Task<Void, Never>?
    private var expiryTimer: Timer?

    var hasPro: Bool { Prefs.shared.hasProAccess }
    var isPurchased: Bool { Prefs.shared.isPro }
    var activeSku: String { Prefs.shared.proSku }

    var rewardHoursLeft: Int {
        let left = Prefs.shared.rewardUnlockUntil - Date().timeIntervalSince1970
        return max(0, Int((left / 3600).rounded(.up)))
    }

    func start() {
        guard updatesTask == nil else { return }
        updatesTask = Task.detached { [weak self] in
            for await update in Transaction.updates {
                if case .verified(let t) = update { await t.finish() }
                await self?.refresh()
            }
        }
        Task {
            await loadProducts()
            await refresh()
        }
        scheduleExpiryCheck()
    }

    func loadProducts() async {
        loadingProducts = true
        defer { loadingProducts = false }
        do {
            let list = try await Product.products(for: ProductID.all)
            products = Dictionary(uniqueKeysWithValues: list.map { ($0.id, $0) })
        } catch {
            products = [:]
        }
    }

    func price(_ id: String) -> String? { products[id]?.displayPrice }

    /// Re-reads current entitlements. A restored lifetime purchase still wins
    /// over yearly over monthly, even though lifetime is no longer sold.
    func refresh() async {
        checking = true
        defer { checking = false; bump() }
        var owned: Set<String> = []
        for await result in Transaction.currentEntitlements {
            guard case .verified(let t) = result, t.revocationDate == nil else { continue }
            if let exp = t.expirationDate, exp < Date() { continue }
            owned.insert(t.productID)
        }
        let sku: String
        if owned.contains(ProductID.lifetime) { sku = ProductID.lifetime }
        else if owned.contains(ProductID.yearly) { sku = ProductID.yearly }
        else if owned.contains(ProductID.monthly) { sku = ProductID.monthly }
        else { sku = "" }
        let wasPro = Prefs.shared.isPro
        let wasRenewing = autoRenewing
        Prefs.shared.isPro = !sku.isEmpty
        Prefs.shared.proSku = sku
        if sku == ProductID.lifetime || sku.isEmpty {
            autoRenewing = false
        } else if let subscription = products[sku]?.subscription,
                  let statuses = try? await subscription.status,
                  let status = statuses.first,
                  case .verified(let renewal) = status.renewalInfo {
            autoRenewing = renewal.willAutoRenew
        }
        if wasRenewing && !autoRenewing && !sku.isEmpty && sku != ProductID.lifetime {
            AppAnalytics.subscriptionCancelled(plan: AppAnalytics.planID(from: sku))
        }
        if wasPro && sku.isEmpty {
            AppAnalytics.proRevoked(reason: "entitlement_lost")
        }
        syncUserProperties()
    }

    /// GA4 user properties from the analytics sheet:
    /// `subscription_tier` (free / trial_active / pro_monthly / pro_yearly / pro_lifetime)
    /// and `is_paying_user`. Called after every billing sync, trial start and expiry.
    func syncUserProperties() {
        let tier: String
        if isPurchased { tier = AppAnalytics.planID(from: activeSku) }
        else if hasPro { tier = "trial_active" }
        else { tier = "free" }
        AppAnalytics.setSubscription(tier: tier, isPaying: hasPro)
    }

    func purchase(_ id: String) async -> Outcome {
        let plan = AppAnalytics.planID(from: id)
        if products.isEmpty { await loadProducts() }
        guard let product = products[id] else {
            AppAnalytics.beginCheckout(itemId: plan, value: 0, currency: "USD")
            AppAnalytics.purchaseFailed(plan: plan, reason: "unavailable", errorCode: "item_unavailable")
            return .failed(L("ios_plan_unavailable"))
        }
        let price = NSDecimalNumber(decimal: product.price).doubleValue
        let currency = product.priceFormatStyle.currencyCode
        var offer = "standard_price"
        if let sub = product.subscription, let intro = sub.introductoryOffer {
            let eligible = await sub.isEligibleForIntroOffer
            if eligible { offer = intro.paymentMode == .freeTrial ? "free_trial" : "intro_discount" }
        }
        AppAnalytics.beginCheckout(itemId: plan, value: price, currency: currency)
        do {
            let result = try await product.purchase()
            switch result {
            case .success(let verification):
                guard case .verified(let t) = verification else {
                    AppAnalytics.purchaseFailed(plan: plan, reason: "verify_failed", errorCode: "verification_failed")
                    return .failed(L("purchase_verify_failed"))
                }
                await t.finish()
                await refresh()
                AppAnalytics.purchase(transactionId: String(t.id), itemId: plan, value: price, currency: currency)
                if offer == "free_trial" {
                    AppAnalytics.subscriptionEvent(status: "trial_started", plan: plan, offer: offer)
                }
                return .purchased
            case .pending:
                AppAnalytics.purchaseFailed(plan: plan, reason: "pending")
                return .pending
            case .userCancelled:
                AppAnalytics.purchaseFailed(plan: plan, reason: "cancelled")
                return .cancelled
            @unknown default:
                AppAnalytics.purchaseFailed(plan: plan, reason: "unknown")
                return .cancelled
            }
        } catch {
            AppAnalytics.purchaseFailed(plan: plan, reason: "store_error",
                                        errorCode: String((error as NSError).code))
            return .failed(error.localizedDescription)
        }
    }

    func restore() async {
        let hadPro = isPurchased
        let previousSku = activeSku
        try? await AppStore.sync()
        await refresh()
        if isPurchased {
            AppAnalytics.purchaseRestored(plan: AppAnalytics.planID(from: activeSku.isEmpty ? previousSku : activeSku))
        } else if hadPro {
            AppAnalytics.proRevoked(reason: "restore_empty")
        }
    }

    func manageSubscriptions() {
        guard let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene else { return }
        Task { try? await AppStore.showManageSubscriptions(in: scene) }
    }

    // MARK: - Earned unlocks (rewarded video, daily bonus)

    func grantUnlock(seconds: TimeInterval) {
        let p = Prefs.shared
        let base = max(p.rewardUnlockUntil, Date().timeIntervalSince1970)
        p.rewardUnlockUntil = base + seconds
        AdjustTracker.startTrial()
        AppAnalytics.subscriptionEvent(status: "trial_started", plan: "rewarded_unlock",
                                       offer: "rewarded_unlock_\(Int(seconds / 3600))h")
        syncUserProperties()
        bump()
        scheduleExpiryCheck()
    }

    /// Re-renders when a temporary unlock runs out while the app is open.
    private func scheduleExpiryCheck() {
        expiryTimer?.invalidate()
        let left = Prefs.shared.rewardUnlockUntil - Date().timeIntervalSince1970
        guard left > 0 else { return }
        expiryTimer = Timer.scheduledTimer(withTimeInterval: left + 1, repeats: false) { [weak self] _ in
            Task { @MainActor in
                if let self, !self.isPurchased {
                    AppAnalytics.subscriptionEvent(status: "expired", plan: "rewarded_unlock", offer: "rewarded_unlock")
                }
                self?.syncUserProperties()
                self?.bump()
            }
        }
    }

    func bump() { revision &+= 1 }
}
