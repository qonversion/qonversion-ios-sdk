//
//  PromoPurchaseIntent.swift
//  Qonversion
//

import Foundation

extension Qonversion {

    /// A purchase promoted in the App Store. Call ``purchase(options:)`` to
    /// proceed — immediately or whenever the app is ready (e.g. after
    /// onboarding); dropping the intent defers the purchase. The intent is
    /// one-shot: the second purchase() call throws.
    public struct PromoPurchaseIntent: Sendable {

        private final class OneShotFlag: @unchecked Sendable {
            private let lock = NSLock()
            private var used = false

            /// True exactly once.
            func take() -> Bool {
                lock.lock()
                defer { lock.unlock() }
                guard !used else { return false }
                used = true
                return true
            }
        }

        /// The App Store product id of the promoted product.
        public let productId: String

        /// The win-back offer selected in the App Store, if any. Applied by
        /// default unless the app explicitly supplies an offer at purchase.
        public let winBackOffer: Qonversion.Product.SubscriptionOffer?

        private let flag = OneShotFlag()
        private let purchaseHandler: @Sendable (PurchaseOptions?) async throws -> PurchaseResult

        init(productId: String, winBackOffer: Qonversion.Product.SubscriptionOffer? = nil, purchaseHandler: @escaping @Sendable (PurchaseOptions?) async throws -> PurchaseResult) {
            self.productId = productId
            self.winBackOffer = winBackOffer
            self.purchaseHandler = purchaseHandler
        }

        /// Runs the regular purchase flow for the promoted product. One-shot.
        @discardableResult
        public func purchase(options: PurchaseOptions? = nil) async throws -> PurchaseResult {
            guard flag.take() else {
                throw QonversionError(type: .promoPurchaseIntentAlreadyHandled)
            }

            guard let winBackOffer, options?.promoOffer == nil, options?.winBackOffer == nil else {
                return try await purchaseHandler(options)
            }
            return try await purchaseHandler(PurchaseOptions(
                quantity: options?.quantity ?? 1, contextKeys: options?.contextKeys,
                screenUid: options?.screenUid, winBackOffer: winBackOffer,
                appAccountToken: options?.appAccountToken
            ))
        }
    }
}
