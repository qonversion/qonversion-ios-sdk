//
//  PurchaseResult.swift
//  Qonversion
//

import Foundation

extension Qonversion {

    /// The outcome of a successful purchase: the verified store transaction
    /// and the user's entitlements. When the backend was unreachable, the
    /// entitlements are calculated locally (production fault-tolerance
    /// behavior) and the purchase still succeeds for the integrator.
    public struct PurchaseResult: Sendable {

        /// The purchase transaction that was verified by the store.
        public let transaction: Qonversion.Transaction

        /// The user's entitlements keyed by entitlement id.
        public let entitlements: [String: Qonversion.Entitlement]

        /// Whether the entitlements are backend-resolved or were calculated
        /// on the device because the backend was unreachable.
        public let entitlementsSource: Qonversion.EntitlementsSource
    }
}

extension Qonversion {
    /// The available entitlements and any individual reports that failed during Restore.
    public struct RestoreResult: Sendable {
        /// Access may include offline grants. Check each entitlement's active flag.
        public let entitlements: [String: Entitlement]
        /// Failed reports in submission order. A failure does not imply loss of access.
        public let failures: [RestoreFailure]
    }

    /// A single StoreKit transaction that could not be reported during Restore.
    public struct RestoreFailure: Sendable {
        /// The App Store transaction identifier, when available.
        public let transactionId: String?
        /// The App Store product identifier.
        public let productId: String
        /// The reporting error, including the API code when supplied by the backend.
        public let error: QonversionError
    }
}
