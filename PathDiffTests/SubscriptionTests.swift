//
//  SubscriptionTests.swift
//  PathDiffTests
//

import Foundation
import Testing

@Suite("Subscription")
struct SubscriptionTests {
    private let now = Date(timeIntervalSinceReferenceDate: 800_000_000)

    @Test func activeSubscriptionGrantsAccess() {
        #expect(SubscriptionStore.grantsAccess(revocationDate: nil, expirationDate: now.addingTimeInterval(86_400), now: now))
    }

    /// The free week is an introductory offer of the subscription: it expires like any period.
    @Test func expiredTrialOrPeriodDoesNot() {
        #expect(!SubscriptionStore.grantsAccess(revocationDate: nil, expirationDate: now.addingTimeInterval(-1), now: now))
    }

    /// Refunded or revoked (for example a family member leaving the Family Sharing group).
    @Test func revokedSubscriptionDoesNot() {
        #expect(!SubscriptionStore.grantsAccess(revocationDate: now.addingTimeInterval(-60), expirationDate: now.addingTimeInterval(86_400), now: now))
    }

    @Test func productAndLinksAreConfigured() {
        #expect(SubscriptionStore.productID == "com.openappbox.pathdiff.yearly")
        #expect(SubscriptionStore.privacyPolicyURL.absoluteString == "https://openappbox.com/privacy")
        #expect(SubscriptionStore.termsOfUseURL.host() == "www.apple.com")
    }

    // MARK: Access from the whole subscription group

    private typealias Entitlement = SubscriptionStore.Entitlement
    private var nextYear: Date { now.addingTimeInterval(365 * 86_400) }
    private var lastYear: Date { now.addingTimeInterval(-365 * 86_400) }

    private func decide(_ entitlements: [Entitlement], purchase: SubscriptionStore.SessionPurchase? = nil) -> SubscriptionStore.Decision {
        SubscriptionStore.decide(entitlements: entitlements, sessionPurchase: purchase, now: now)
    }

    @Test func renewingSubscriptionShowsItsRenewalDate() {
        let decision = decide([Entitlement(state: .subscribed, expirationDate: nextYear)])
        #expect(decision.hasAccess)
        #expect(decision.details == .renews(on: nextYear, isFamilyShared: false))
        #expect(decision.nextCheck == nextYear)
    }

    @Test func cancelledSubscriptionRunsToTheEndOfItsPeriod() {
        let decision = decide([Entitlement(state: .subscribed, expirationDate: nextYear, willAutoRenew: false)])
        #expect(decision.hasAccess)
        #expect(decision.details == .ends(on: nextYear, isFamilyShared: false))
    }

    @Test func expiredSubscriptionLocks() {
        #expect(!decide([Entitlement(state: .expired, expirationDate: lastYear)]).hasAccess)
        // A stale "subscribed" status (read offline) whose period has ended locks too.
        #expect(!decide([Entitlement(state: .subscribed, expirationDate: now.addingTimeInterval(-1))]).hasAccess)
        #expect(!decide([]).hasAccess)
    }

    /// 1.0 let any delivered transaction decide: a refund of last year's period locked out
    /// someone whose current period is paid.
    @Test func refundOfAnOldPeriodDoesNotLockAnActiveSubscriber() {
        let decision = decide([
            Entitlement(state: .revoked, expirationDate: lastYear),
            Entitlement(state: .subscribed, expirationDate: nextYear),
        ])
        #expect(decision.hasAccess)
    }

    @Test func familySharingCountsAlongsideAnExpiredOwnPurchase() {
        let decision = decide([
            Entitlement(state: .expired, expirationDate: lastYear),
            Entitlement(state: .subscribed, expirationDate: nextYear, isFamilyShared: true),
        ])
        #expect(decision.hasAccess)
        #expect(decision.details == .renews(on: nextYear, isFamilyShared: true))
    }

    @Test func ownSubscriptionIsShownBeforeAFamilyOne() {
        let decision = decide([
            Entitlement(state: .subscribed, expirationDate: nextYear.addingTimeInterval(86_400), isFamilyShared: true),
            Entitlement(state: .subscribed, expirationDate: nextYear),
        ])
        #expect(decision.details == .renews(on: nextYear, isFamilyShared: false))
    }

    @Test func gracePeriodKeepsAccessAndReportsThePaymentProblem() {
        let graceEnd = now.addingTimeInterval(10 * 86_400)
        let inGrace = Entitlement(state: .inGracePeriod, expirationDate: now.addingTimeInterval(-6 * 86_400), gracePeriodEnd: graceEnd)
        let decision = decide([inGrace])
        #expect(decision.hasAccess)
        #expect(decision.details == .paymentProblem(accessUntil: graceEnd))
        #expect(decision.nextCheck == graceEnd)

        var ended = inGrace
        ended.gracePeriodEnd = now.addingTimeInterval(-1)
        #expect(!decide([ended]).hasAccess)
    }

    @Test func billingRetryWithoutGraceLocksAndSaysWhy() {
        let decision = decide([Entitlement(state: .inBillingRetry, expirationDate: now.addingTimeInterval(-86_400))])
        #expect(!decision.hasAccess)
        #expect(decision.details == .paymentProblem(accessUntil: nil))
    }

    /// Right after buying, StoreKit's status can lag behind the purchase for a moment; the
    /// purchase itself unlocks (the fix for the 1.0 review rejection).
    @Test func aPurchaseInThisSessionUnlocksUntilTheStatusCatchesUp() {
        let purchase = SubscriptionStore.SessionPurchase(transactionID: 1, expirationDate: now.addingTimeInterval(7 * 86_400))
        #expect(decide([], purchase: purchase).hasAccess)
        #expect(decide([Entitlement(state: .expired, expirationDate: lastYear)], purchase: purchase).hasAccess)

        var refunded = purchase
        refunded.revocationDate = now
        #expect(!decide([], purchase: refunded).hasAccess)
    }
}
