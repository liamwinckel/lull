import StoreKit
import UIKit
import WidgetKit

/// Lull Premium through the App Store (StoreKit 2): a yearly subscription with a free week to start,
/// a monthly subscription (no trial), and a one-time lifetime unlock. Apple handles payment; this only asks "does this person have Premium?"
@MainActor
final class Store {
    static let shared = Store()
    static let yearly = "com.liamwinckel.lull.premium.yearly"
    static let monthly = "com.liamwinckel.lull.premium.monthly"
    static let lifetime = "com.liamwinckel.lull.premium.lifetime"
    static let ids: Set<String> = [yearly, monthly, lifetime]

    private(set) var products: [String: Product] = [:]
    private(set) var premium = LullShared.premium      // last known answer, so the app opens unlocked straight away
    private(set) var trialEligible = true
    /// Called whenever anything above changes (the lamp updates its paywall and locks).
    var onChange: (() -> Void)?
    private var updates: Task<Void, Never>?

    private init() {
        // purchases that finish outside the app (Ask to Buy, renewals, refunds, a code redeemed in the App Store)
        updates = Task { [weak self] in
            for await result in Transaction.updates {
                if case .verified(let t) = result { await t.finish() }
                await self?.refresh()
            }
        }
        Task { await load() }
    }

    func load() async {
        if let found = try? await Product.products(for: Self.ids) {
            for p in found { products[p.id] = p }
        }
        await refresh()
    }

    /// Works out Premium from the App Store's own record of what this Apple ID owns.
    func refresh() async {
        var on = false
        for await result in Transaction.currentEntitlements {
            if case .verified(let t) = result, Self.ids.contains(t.productID), t.revocationDate == nil { on = true }
        }
        if let sub = products[Self.yearly]?.subscription { trialEligible = await sub.isEligibleForIntroOffer }
        premium = on
        #if !DEBUG
        // the widgets follow the App Store's answer directly (they stay right even if the app isn't opened)
        if LullShared.premium != on { LullShared.premium = on; WidgetCenter.shared.reloadAllTimelines() }
        #endif
        onChange?()
    }

    enum Outcome: String { case success, cancelled, pending, failed }

    func buy(_ id: String) async -> Outcome {
        if products[id] == nil { await load() }
        guard let product = products[id] else { return .failed }
        do {
            switch try await product.purchase() {
            case .success(let result):
                guard case .verified(let t) = result else { return .failed }
                await t.finish(); await refresh()
                return .success
            case .userCancelled: return .cancelled
            case .pending: return .pending              // e.g. Ask to Buy: unlocks by itself once approved
            @unknown default: return .failed
            }
        } catch { return .failed }
    }

    func restore() async -> Bool {
        try? await AppStore.sync()
        await refresh()
        return premium
    }

    /// Apple's own sheet for offer codes (free codes for family and friends, made in App Store Connect).
    func redeemCode() {
        guard let scene = UIApplication.shared.connectedScenes
            .first(where: { $0.activationState == .foregroundActive }) as? UIWindowScene else { return }
        Task { try? await AppStore.presentOfferCodeRedeemSheet(in: scene); await refresh() }
    }

    /// What the lamp needs for its paywall, as JSON.
    func stateJSON() -> String {
        var d: [String: Any] = ["premium": premium, "trial": trialEligible]
        #if DEBUG
        d["debug"] = true
        #else
        d["debug"] = false
        #endif
        var ps: [String: Any] = [:]
        // the plain number goes along too, so the paywall can work out "save 58%" in any currency
        func entry(_ p: Product) -> [String: Any] { ["price": p.displayPrice, "value": NSDecimalNumber(decimal: p.price).doubleValue] }
        if let y = products[Self.yearly] { ps["year"] = entry(y) }
        if let m = products[Self.monthly] { ps["month"] = entry(m) }
        if let l = products[Self.lifetime] { ps["life"] = entry(l) }
        d["products"] = ps
        let data = (try? JSONSerialization.data(withJSONObject: d)) ?? Data("{}".utf8)
        return String(decoding: data, as: UTF8.self)
    }
}
