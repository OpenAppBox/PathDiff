//
//  SubscriptionStore.swift
//  PathDiff
//

import AppKit
import Foundation
import OSLog
import StoreKit

/// Whether PathDiff may be used: it needs an active yearly subscription (the first week is a
/// free trial offered by the App Store). Family Sharing members count as subscribed.
@Observable
final class SubscriptionStore {
    enum Access: Equatable {
        /// Not checked yet (only for a moment after launch).
        case checking
        case subscribed
        case notSubscribed
    }

    static let shared = SubscriptionStore()

    /// The auto-renewable yearly subscription, configured in App Store Connect.
    nonisolated static let productID = "com.openappbox.pathdiff.yearly"
    nonisolated static let privacyPolicyURL = URL(string: "https://openappbox.com/privacy")!
    /// Apple's standard license agreement, which PathDiff uses as its terms of use.
    nonisolated static let termsOfUseURL = URL(string: "https://www.apple.com/legal/internet-services/itunes/dev/stdeula/")!
    /// The App Store's subscription management page (the in-app sheet isn't available on macOS).
    nonisolated static let manageSubscriptionsURL = URL(string: "https://apps.apple.com/account/subscriptions")!

    private(set) var access = Access.checking
    /// What Settings shows about the subscription: renewal date, Family Sharing, payment problems.
    private(set) var details: SubscriptionDetails?

    @ObservationIgnored private var updates: Task<Void, Never>?
    /// A purchase made in this session. It unlocks PathDiff at once: right after a purchase,
    /// StoreKit's status can still describe the time before it for a moment.
    @ObservationIgnored private var sessionPurchase: SessionPurchase?
    /// The subscription group, read from the subscription's own transactions.
    @ObservationIgnored private var groupID: String?
    @ObservationIgnored private var expiryCheck: Task<Void, Never>?
    @ObservationIgnored private var activation: NSObjectProtocol?
    @ObservationIgnored private var lastRefresh = Date.distantPast
    @ObservationIgnored private let logger = Logger(subsystem: "com.openappbox.pathdiff", category: "Subscription")

    /// Checks the subscription and follows changes (renewals, expiry, refunds, Family Sharing,
    /// Ask to Buy approvals, purchases on another Mac) for as long as the app runs.
    func start() {
        guard updates == nil else { return }
        updates = Task { [weak self] in
            for await result in Transaction.updates {
                guard case .verified(let transaction) = result else {
                    self?.logger.error("Ignoring an unverified transaction update")
                    continue
                }
                await transaction.finish()
                await self?.apply(transaction)
            }
        }
        // A long session also notices cancellations: check again when PathDiff comes to the
        // front, at most once an hour.
        activation = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, Date().timeIntervalSince(self.lastRefresh) > 3_600 else { return }
                Task { await self.refresh() }
            }
        }
        Task {
            for await result in Transaction.unfinished {
                if case .verified(let transaction) = result { await transaction.finish() }
            }
            await refresh()
        }
    }

    /// Decides access from StoreKit's status of every subscription in the group (the user's own
    /// and any shared through Family Sharing), never from a single transaction: an old period's
    /// refund, or a family member's expired purchase, must not lock out an active subscriber.
    /// Works offline: StoreKit keeps verified transactions on the Mac.
    func refresh() async {
        lastRefresh = Date()
        #if DEBUG
        // For screenshots of the subscription offer: the PathDiff scheme has this launch
        // argument (off by default) under Run ▸ Arguments. Debug builds only.
        if UserDefaults.standard.bool(forKey: "PathDiffShowSubscriptionOffer") && sessionPurchase == nil {
            access = .notSubscribed
            return
        }
        #endif
        let entitlements = await loadEntitlements()
        let decision = Self.decide(entitlements: entitlements, sessionPurchase: sessionPurchase, now: .now)
        access = decision.hasAccess ? .subscribed : .notSubscribed
        details = decision.details
        scheduleExpiryCheck(decision.nextCheck)
    }

    /// The subscription offer's purchase result. A completed purchase unlocks PathDiff at once:
    /// the purchase never arrives through `Transaction.updates`, and StoreKit's status can take
    /// a moment to include it.
    func purchaseCompleted(_ result: Result<Product.PurchaseResult, any Error>) async {
        switch result {
        case .success(.success(.verified(let transaction))):
            await transaction.finish()
            if transaction.productID == Self.productID {
                sessionPurchase = SessionPurchase(transaction)
                groupID = transaction.subscriptionGroupID ?? groupID
                access = .subscribed
            }
            await refresh()
        case .success(.success(.unverified)):
            logger.error("The purchase's transaction couldn't be verified")
            await refresh()
        case .success(.pending):
            // Ask to Buy or a payment that needs action; the approval arrives as an update.
            logger.info("Purchase pending")
        case .success(.userCancelled):
            break
        case .failure(let error):
            logger.error("Purchase failed: \(error.localizedDescription, privacy: .public)")
            await refresh()
        @unknown default:
            await refresh()
        }
    }

    /// A transaction StoreKit delivered (a renewal, refund, Family Sharing change or a purchase
    /// on another Mac): it only prompts a fresh look at the whole status.
    func apply(_ transaction: Transaction) async {
        guard transaction.productID == Self.productID else { return }
        groupID = transaction.subscriptionGroupID ?? groupID
        if let purchase = sessionPurchase, purchase.transactionID == transaction.id {
            sessionPurchase = SessionPurchase(transaction)   // a refund of the purchase itself
        }
        await refresh()
    }

    // MARK: Reading StoreKit

    private func loadEntitlements() async -> [Entitlement] {
        if groupID == nil, let result = await Transaction.latest(for: Self.productID), case .verified(let latest) = result {
            groupID = latest.subscriptionGroupID
        }
        if let groupID {
            do {
                let statuses = try await Product.SubscriptionInfo.status(for: groupID)
                return statuses.compactMap { Entitlement($0) }
            } catch {
                logger.error("Couldn’t read the subscription status: \(error.localizedDescription, privacy: .public)")
            }
        }
        // Fallback (no group known yet, or the status couldn't be read): the transactions that
        // entitle the user right now.
        var entitlements: [Entitlement] = []
        for await result in Transaction.currentEntitlements {
            guard case .verified(let transaction) = result, transaction.productID == Self.productID else { continue }
            entitlements.append(Entitlement(fallback: transaction))
        }
        return entitlements
    }

    /// An expiry doesn't always arrive as a transaction update while PathDiff is open; check again
    /// shortly after the current period (or grace period) ends.
    private func scheduleExpiryCheck(_ date: Date?) {
        expiryCheck?.cancel()
        guard let date, date > Date() else { return }
        let delay = date.timeIntervalSinceNow + 60
        expiryCheck = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            await self?.refresh()
        }
    }

    func manageSubscription() {
        NSWorkspace.shared.open(Self.manageSubscriptionsURL)
    }
}

// MARK: - Decision

extension SubscriptionStore {
    /// One subscription in the group as StoreKit describes it: the user's own, or one shared
    /// with them through Family Sharing.
    nonisolated struct Entitlement: Sendable, Equatable {
        enum State: Sendable, Equatable {
            case subscribed
            /// A renewal payment failed; access continues until the grace period ends.
            case inGracePeriod
            /// A renewal payment failed and there's no grace period (or it ended); no access,
            /// but the App Store keeps trying to charge.
            case inBillingRetry
            case expired
            case revoked
        }

        var state: State
        var expirationDate: Date?
        var gracePeriodEnd: Date?
        var willAutoRenew = true
        var isFamilyShared = false
    }

    /// A purchase made in this session, which grants access until StoreKit's status includes it.
    nonisolated struct SessionPurchase: Sendable, Equatable {
        var transactionID: UInt64
        var expirationDate: Date?
        var revocationDate: Date?
    }

    nonisolated struct Decision: Sendable, Equatable {
        var hasAccess: Bool
        var details: SubscriptionDetails?
        /// When to look again: the end of the current period or grace period.
        var nextCheck: Date?
    }

    /// Whether PathDiff is unlocked, and what to tell the user, from every subscription in the
    /// group. Any one active subscription is enough.
    nonisolated static func decide(entitlements: [Entitlement], sessionPurchase: SessionPurchase?, now: Date) -> Decision {
        func isActive(_ entitlement: Entitlement) -> Bool {
            switch entitlement.state {
            case .subscribed: entitlement.expirationDate.map { $0 > now } ?? true
            case .inGracePeriod: (entitlement.gracePeriodEnd ?? entitlement.expirationDate).map { $0 > now } ?? true
            case .inBillingRetry, .expired, .revoked: false
            }
        }
        let active = entitlements.filter(isActive)
        // The user's own subscription first, then the one that lasts longest.
        let best = active.max { lhs, rhs in
            if lhs.isFamilyShared != rhs.isFamilyShared { return lhs.isFamilyShared }
            return (lhs.expirationDate ?? .distantFuture) < (rhs.expirationDate ?? .distantFuture)
        }
        let purchaseGrants = sessionPurchase.map {
            grantsAccess(revocationDate: $0.revocationDate, expirationDate: $0.expirationDate, now: now)
        } ?? false

        if let best {
            let details: SubscriptionDetails = switch best.state {
            case .inGracePeriod: .paymentProblem(accessUntil: best.gracePeriodEnd ?? best.expirationDate)
            default: best.willAutoRenew
                ? .renews(on: best.expirationDate, isFamilyShared: best.isFamilyShared)
                : .ends(on: best.expirationDate, isFamilyShared: best.isFamilyShared)
            }
            let next = best.state == .inGracePeriod ? (best.gracePeriodEnd ?? best.expirationDate) : best.expirationDate
            return Decision(hasAccess: true, details: details, nextCheck: next)
        }
        if purchaseGrants, let sessionPurchase {
            return Decision(hasAccess: true, details: .renews(on: sessionPurchase.expirationDate, isFamilyShared: false), nextCheck: sessionPurchase.expirationDate)
        }
        if entitlements.contains(where: { $0.state == .inBillingRetry }) {
            return Decision(hasAccess: false, details: .paymentProblem(accessUntil: nil), nextCheck: nil)
        }
        return Decision(hasAccess: false, details: nil, nextCheck: nil)
    }

    /// Whether a transaction for the subscription unlocks PathDiff `now`.
    nonisolated static func grantsAccess(revocationDate: Date?, expirationDate: Date?, now: Date = .now) -> Bool {
        guard revocationDate == nil else { return false }
        guard let expirationDate else { return true }
        return expirationDate > now
    }
}

/// What Settings says about the subscription.
nonisolated enum SubscriptionDetails: Sendable, Equatable {
    case renews(on: Date?, isFamilyShared: Bool)
    case ends(on: Date?, isFamilyShared: Bool)
    /// A renewal payment failed. With a date, access continues until then (the grace period).
    case paymentProblem(accessUntil: Date?)
}

private extension SubscriptionStore.Entitlement {
    init?(_ status: Product.SubscriptionInfo.Status) {
        guard case .verified(let transaction) = status.transaction else { return nil }
        let renewal: Product.SubscriptionInfo.RenewalInfo? = if case .verified(let info) = status.renewalInfo { info } else { nil }
        let state: State
        switch status.state {
        case .subscribed: state = .subscribed
        case .inGracePeriod: state = .inGracePeriod
        case .inBillingRetryPeriod: state = .inBillingRetry
        case .expired: state = .expired
        case .revoked: state = .revoked
        default: state = .expired
        }
        self.init(
            state: transaction.revocationDate == nil ? state : .revoked,
            expirationDate: transaction.expirationDate,
            gracePeriodEnd: renewal?.gracePeriodExpirationDate,
            willAutoRenew: renewal?.willAutoRenew ?? true,
            isFamilyShared: transaction.ownershipType == .familyShared
        )
    }

    init(fallback transaction: Transaction) {
        self.init(
            state: transaction.revocationDate == nil ? .subscribed : .revoked,
            expirationDate: transaction.expirationDate,
            isFamilyShared: transaction.ownershipType == .familyShared
        )
    }
}

private extension SubscriptionStore.SessionPurchase {
    init(_ transaction: Transaction) {
        self.init(transactionID: transaction.id, expirationDate: transaction.expirationDate, revocationDate: transaction.revocationDate)
    }
}
