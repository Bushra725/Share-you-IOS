import Foundation
import StoreKit

/// Share you Premium with StoreKit 2 (port of Android's Play Billing `Premium`).
///
/// App Store Connect › Monetization — product ids (same names as Google Play):
///  - Auto-renewable subscriptions (one group "Premium"): zapshare_premium_monthly, zapshare_premium_yearly
///  - Non-consumable: zapshare_premium_lifetime
/// Transactions are verified on device by StoreKit 2 (JWS signature). Premium also unlocks for
/// 24 hours after a rewarded ad (same as Android), kept separate so "Restore" never clears it.
@MainActor
final class StoreService: ObservableObject {
    static let shared = StoreService()

    static let monthly = "zapshare_premium_monthly"
    static let yearly = "zapshare_premium_yearly"
    static let lifetime = "zapshare_premium_lifetime"
    static let allIDs = [monthly, yearly, lifetime]
    private static let adUnlockSeconds: TimeInterval = 24 * 60 * 60

    enum Entitlement { case none, monthly, yearly, lifetime, adTemp, debug }

    @Published private(set) var products: [Product] = []
    @Published private(set) var entitlement: Entitlement = .none
    @Published private(set) var willRenew = true
    @Published private(set) var expiration: Date?
    @Published private(set) var isPremium = false
    /// True only for real StoreKit / Play purchases — not debug toggle or rewarded temp unlock.
    var hasPaidPremium: Bool {
        switch entitlement {
        case .monthly, .yearly, .lifetime: return true
        case .none, .adTemp, .debug: return false
        }
    }
    @Published var message: String?
    @Published private(set) var purchasing = false
    @Published private(set) var loadingProducts = false

    private var updates: Task<Void, Never>?

    func start() {
        refresh()
        updates?.cancel()
        updates = Task.detached { [weak self] in
            for await result in Transaction.updates {
                if case .verified(let t) = result { await t.finish() }
                await self?.refreshEntitlements()
            }
        }
        Task { await loadProducts() }
        refreshEntitlements()
    }

    func loadProducts() async {
        loadingProducts = true
        defer { loadingProducts = false }
        do {
            let loaded = try await Product.products(for: Self.allIDs)
            products = Self.allIDs.compactMap { id in loaded.first { $0.id == id } }
            if products.isEmpty {
                message = String(localized: "Plans are not available yet. Create the IAP products in App Store Connect, or check your connection and try again.")
            } else if message?.contains("not available") == true {
                message = nil
            }
        } catch {
            message = String(localized: "The App Store is not available right now. \(error.localizedDescription)")
            Log.e("StoreKit products failed", error)
        }
    }

    func product(_ id: String) -> Product? { products.first { $0.id == id } }

    /// Buy the selected plan id. Reloads products if needed and always surfaces a message on failure.
    func purchase(productID: String) async {
        if purchasing { return }
        if product(productID) == nil {
            await loadProducts()
        }
        guard let product = product(productID) else {
            message = String(localized: "This plan could not be loaded from the App Store. Confirm \(productID) exists in App Store Connect and try again.")
            return
        }
        await purchase(product)
    }

    func purchase(_ product: Product) async {
        purchasing = true
        message = nil
        defer { purchasing = false }
        let price = NSDecimalNumber(decimal: product.price).doubleValue
        AnalyticsService.beginCheckout(itemID: product.id, value: price,
                                       currency: product.priceFormatStyle.currencyCode)
        do {
            let result = try await product.purchase()
            switch result {
            case .success(let verification):
                guard case .verified(let transaction) = verification else {
                    message = String(localized: "The purchase could not be verified.")
                    AnalyticsService.log(.purchaseFailed, ["product_id": product.id, "reason": "unverified"])
                    return
                }
                await transaction.finish()
                await refreshEntitlementsNow()
                AnalyticsService.logPurchase(
                    productID: product.id,
                    value: price,
                    currency: product.priceFormatStyle.currencyCode,
                    transactionID: String(transaction.id)
                )
                message = nil
            case .pending:
                AnalyticsService.subscriptionEvent(status: "payment_pending", planId: product.id,
                                                   billingErrorCode: "ask_to_buy_or_sca")
                message = String(localized: "Purchase pending approval.")
            case .userCancelled:
                AnalyticsService.log(.purchaseFailed, ["product_id": product.id, "reason": "cancelled"])
                message = String(localized: "Purchase cancelled.")
            @unknown default:
                AnalyticsService.log(.purchaseFailed, ["product_id": product.id, "reason": "unknown"])
                message = String(localized: "Purchase did not complete.")
            }
        } catch {
            AnalyticsService.log(.purchaseFailed, ["product_id": product.id, "reason": error.localizedDescription])
            message = String(localized: "Purchase failed. \(error.localizedDescription)")
            Log.e("StoreKit purchase failed", error)
        }
    }

    /// "Restore purchases" — syncs with the App Store (may ask the user to sign in).
    func restore() async {
        do {
            try await AppStore.sync()
            await refreshEntitlementsNow()
            AnalyticsService.log(.restorePurchases, ["found": isPurchased ? 1 : 0,
                                                     "product_id": isPurchased ? Self.planID(entitlement) : "none"])
            message = isPurchased ? String(localized: "Purchases restored.") : String(localized: "No previous purchase was found for this Apple ID.")
        } catch {
            AnalyticsService.subscriptionEvent(status: "restore_failed", planId: "none",
                                               billingErrorCode: "sync_error_\((error as NSError).code)")
            message = String(localized: "Restore failed. \(error.localizedDescription)")
        }
    }

    func refreshEntitlements() { Task { await refreshEntitlementsNow() } }

    static func planID(_ e: Entitlement) -> String {
        switch e {
        case .monthly: return monthly
        case .yearly: return yearly
        case .lifetime: return lifetime
        default: return "none"
        }
    }

    private var isPurchased: Bool { [.monthly, .yearly, .lifetime].contains(entitlement) }

    func refreshEntitlementsNow() async {
        var best: Entitlement = .none
        var renew = true
        var expires: Date?
        for await result in Transaction.currentEntitlements {
            guard case .verified(let t) = result, t.revocationDate == nil else { continue }
            switch t.productID {
            case Self.lifetime:
                best = .lifetime
            case Self.yearly where best != .lifetime:
                best = .yearly; expires = t.expirationDate
            case Self.monthly where best == .none:
                best = .monthly; expires = t.expirationDate
            default: break
            }
        }
        if best == .monthly || best == .yearly,
           let product = product(best == .yearly ? Self.yearly : Self.monthly),
           let status = try? await product.subscription?.status.first,
           case .verified(let info) = status.renewalInfo {
            renew = info.willAutoRenew
        }
        // A paid plan that is no longer in the current entitlements has expired (or was refunded).
        let lastPlan = UserDefaults.standard.string(forKey: "sy_last_paid_plan") ?? ""
        if best == .none, !lastPlan.isEmpty {
            AnalyticsService.subscriptionEvent(status: "expired", planId: lastPlan, billingErrorCode: "none")
        }
        UserDefaults.standard.set(best == .none ? "" : Self.planID(best), forKey: "sy_last_paid_plan")
        purchasedEntitlement = best
        willRenew = renew
        expiration = expires
        refresh()
    }

    private var purchasedEntitlement: Entitlement = .none

    /// Rewarded-ad unlock: Premium for 24 hours.
    func grantFromAd() {
        Prefs.shared.premiumAdUntil = Date().addingTimeInterval(Self.adUnlockSeconds)
        refresh()
        AnalyticsService.subscriptionEvent(status: "trial_started", planId: "premium_24h", offerType: "rewarded_ad")
        AdjustService.trackStartTrial(rewardType: "premium_24h")
    }

    /// Debug builds only: test Premium screens without a sandbox account.
    func setDebugPremium(_ on: Bool) {
        Prefs.shared.premiumDebug = on
        refresh()
    }

    func refresh() {
        let prefs = Prefs.shared
        #if DEBUG
        let debug = prefs.premiumDebug
        #else
        let debug = false
        #endif
        if debug { entitlement = .debug }
        else if purchasedEntitlement != .none { entitlement = purchasedEntitlement }
        else if Date() < prefs.premiumAdUntil { entitlement = .adTemp }
        else { entitlement = .none }
        let wasPremium = isPremium
        isPremium = entitlement != .none
        CrashReporter.log("premium=\(isPremium)")
        let tier: String
        switch entitlement {
        case .none: tier = "free"
        case .debug: tier = "pro_debug"
        case .adTemp: tier = "trial_active"
        case .monthly: tier = "pro_monthly"
        case .yearly: tier = "pro_yearly"
        case .lifetime: tier = "pro_lifetime"
        }
        // is_paying_user is true only for a real App Store purchase (not ad unlocks or debug).
        AnalyticsService.setSubscriptionUserProperties(tier: tier, isPaying: isPurchased)
        // Turning Premium off must re-enable banners / app-open immediately.
        if wasPremium != isPremium {
            AdsManager.shared.applyRemoteLimits()
        }
    }

    var statusLabel: String {
        switch entitlement {
        case .none: return String(localized: "Free")
        case .debug: return String(localized: "Premium (debug)")
        case .lifetime: return String(localized: "Lifetime")
        case .adTemp: return String(localized: "Premium for 24 hours (ad unlock)")
        case .monthly:
            return willRenew ? String(localized: "Monthly · renews via the App Store")
                             : String(localized: "Monthly · cancelled (active until period ends)")
        case .yearly:
            return willRenew ? String(localized: "Yearly · renews via the App Store")
                             : String(localized: "Yearly · cancelled (active until period ends)")
        }
    }
}
