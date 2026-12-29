//
//  Transaction.swift
//  Qonversion
//
//  Created by Suren Sarkisyan on 01.03.2024.
//

import Foundation
import StoreKit

extension Qonversion {

    /// StoreKit [Transaction](https://developer.apple.com/documentation/storekit/transaction) wrapper.
    // @unchecked: the StoreKit handles inside are reference types managed
    // by StoreKit itself.
    public struct Transaction: @unchecked Sendable {
        
        /// The raw JSON representation of the transaction information.
        public var jsonRepresentation: Data?

        /// The unique identifier for the transaction.
        public let id: String?

        /// The original transaction identifier of a purchase.
        public let originalId: String?

        /// A unique ID that identifies subscription purchase events across devices, including subscription renewals.
        public var webOrderLineItemId: String? { storeKitTransaction?.webOrderLineItemID }

        /// The product identifier of the in-app purchase.
        public let productId: String

        /// The identifier of the subscription group that the subscription belongs to.
        public let subscriptionGroupId: String?
        
        /// The bundle identifier for the app.
        public var appBundleId: String? { storeKitTransaction?.appBundleID }

        /// The date that the App Store charged the user’s account for a purchased or restored product, or for a subscription purchase or renewal after a lapse.
        public let purchaseDate: Date?

        /// The date of purchase for the original transaction.
        public let originalPurchaseDate: Date?

        /// The date the subscription expires or renews.
        public var expirationDate: Date? { storeKitTransaction?.expirationDate }

        /// The number of consumable products purchased.
        public let purchasedQuantity: Int

        /// A Boolean that indicates whether the user upgraded to another subscription.
        public var isUpgraded: Bool? { storeKitTransaction?.isUpgraded }
        
        /// The subscription offer that applies to the transaction, including its offer type, payment mode, and ID.
        public var offer: Qonversion.Transaction.Offer? { _offer }
        
        /// The reason that the App Store refunded the transaction or revoked it from Family Sharing.
        public var revocationReason: Qonversion.Transaction.RevocationReason? { Qonversion.Transaction.RevocationReason.from(revocataionReason: storeKitTransaction?.revocationReason) }
        
        /// The date that the App Store refunded the transaction or revoked it from Family Sharing.
        /// A non-nil value means the purchase no longer grants access.
        public let revocationDate: Date?
        
        /// A UUID that associates the transaction with a user on your own service.
        public var appAccountToken: UUID? { storeKitTransaction?.appAccountToken }
        
        /// The Apple server environment that generates and signs the transaction.
        @available(iOS 16.0, macOS 13.0, tvOS 16.0, watchOS 9.0, visionOS 1.0, *)
        public var environment: Qonversion.Transaction.Environment? { Qonversion.Transaction.Environment.from(environment: storeKitTransaction?.environment) }
        
        /// A cause of a purchase transaction, indicating whether it’s a customer’s purchase or an auto-renewable subscription renewal that the system initiates.
        @available(iOS 17.0, macOS 14.0, tvOS 17.0, watchOS 10.0, *)
        public var reason: Qonversion.Transaction.Reason { Qonversion.Transaction.Reason.from(reason: storeKitTransaction?.reason) }
        
        /// The decimal representation of the cost of the product, in local currency.
        public let price: Decimal?
        
        /// Transaction currency info.
        public let currency: Qonversion.Currency?
        
        /// Transaction storefront info.
        public let storefront: Qonversion.Storefront?
        
        /// The device verification value to use to verify whether the renewal information belongs to the device.
        public var deviceVerification: Data? { storeKitTransaction?.deviceVerification }
        
        /// The UUID to use to compute the device verification value.
        public var deviceVerificationNonce: UUID? { storeKitTransaction?.deviceVerificationNonce }
        
        /// The date that the App Store signed the JWS renewal information.
        public var signedDate: Date? { storeKitTransaction?.signedDate }
        
        /// A value that indicates whether the transaction was purchased by the user, or is made available to them through Family Sharing.
        public var ownershipType: Qonversion.Transaction.OwnershipType { Qonversion.Transaction.OwnershipType.from(ownershipType: storeKitTransaction?.ownershipType) }
        
        /// Original StoreKit 2 Transaction.
        public var storeKitTransaction: StoreKit.Transaction? { _storeKitTransaction as? StoreKit.Transaction }
        
        /// Original old StoreKit Transaction
        
        // MARK: - Nested structures and enums
        
        /// Enum describes possible reasons of transaction's revocation.
        /// This enum is a wrapper of StoreKit Transaction's [RevocationReason](https://developer.apple.com/documentation/storekit/transaction/revocationreason)
        public enum RevocationReason: Sendable {
            
            /// The user refunded the transaction due to an issue in your app.
            case developerIssue
            
            /// The transaction was revoked for some other reason.
            case other
            
            static func from(revocataionReason: StoreKit.Transaction.RevocationReason?) -> Qonversion.Transaction.RevocationReason? {
                guard let reason: StoreKit.Transaction.RevocationReason = revocataionReason else { return nil }
                
                switch reason {
                case .developerIssue:
                    return .developerIssue
                default:
                    return .other
                }
            }
            
        }
        
        /// Transaction ownership type.
        /// StoreKit [OwnershipType](https://developer.apple.com/documentation/storekit/transaction/ownershiptype) wrapper
        public enum OwnershipType: String, Sendable {
            
            /// The current user is the purchaser of the transaction.
            case purchased
            
            /// The user has access to this transaction through family sharing.
            case familyShared

            // StoreKit spells these "PURCHASED"/"FAMILY_SHARED", not the case names.
            static func from(ownershipType: StoreKit.Transaction.OwnershipType?) -> Qonversion.Transaction.OwnershipType {
                guard let ownershipType: StoreKit.Transaction.OwnershipType = ownershipType else { return Qonversion.Transaction.OwnershipType.purchased }

                switch ownershipType {
                case .familyShared:
                    return Qonversion.Transaction.OwnershipType.familyShared
                default:
                    return Qonversion.Transaction.OwnershipType.purchased
                }
            }

        }
        
        /// Transaction environment type.
        /// App Store [Environment](https://developer.apple.com/documentation/storekit/appstore/environment) wrapper.
        public enum Environment: String, Sendable {
            
            /// A value that indicates the production server environment.
            case production
            
            /// A value that indicates the sandbox server environment.
            case sandbox
            
            /// A value that indicates the StoreKit Testing in Xcode environment.
            case xcode

            // StoreKit spells these "Production"/"Sandbox"/"Xcode", not the case names.
            @available(iOS 16.0, macOS 13.0, tvOS 16.0, watchOS 9.0, visionOS 1.0, *)
            static func from(environment: StoreKit.AppStore.Environment?) -> Qonversion.Transaction.Environment? {
                guard let environment: StoreKit.AppStore.Environment = environment else { return nil }

                switch environment {
                case .production:
                    return Qonversion.Transaction.Environment.production
                case .sandbox:
                    return Qonversion.Transaction.Environment.sandbox
                case .xcode:
                    return Qonversion.Transaction.Environment.xcode
                default:
                    return nil
                }
            }

        }
        
        /// The subscription offers that apply to a transaction.
        public struct Offer: @unchecked Sendable {
            
            /// A string that identifies the subscription offer that applies to the transaction.
            public let id: String?
            
            /// The type of subscription offer that applies to the transaction.
            public let type: Transaction.Offer.OfferType?
            
            /// The payment modes for subscription offers that apply to a transaction.
            @available(iOS 17.2, macOS 14.2, tvOS 17.2, watchOS 10.2, visionOS 1.1, *)
            public var paymentMode: Qonversion.Transaction.Offer.PaymentMode? {
                guard let offer = _offer as? StoreKit.Transaction.Offer else { return nil }
                return Qonversion.Transaction.Offer.PaymentMode.from(paymentMode: offer.paymentMode)
            }
            
            /// Original object of StoreKit Transaction [Offer](https://developer.apple.com/documentation/storekit/transaction/offer)
            @available(iOS 17.2, macOS 14.2, tvOS 17.2, watchOS 10.2, visionOS 1.1, *)
            public var originalOffer: StoreKit.Transaction.Offer? { _offer as? StoreKit.Transaction.Offer }
            
            // Workaround to make originalOffer variable available for specific OS versions
            let _offer: Any?
            
            init?(with transaction: StoreKit.Transaction) {
                let offerType: Qonversion.Transaction.Offer.OfferType? = Qonversion.Transaction.Offer.OfferType.from(transaction: transaction)

                if #available(iOS 17.2, macOS 14.2, tvOS 17.2, watchOS 10.2, visionOS 1.1, *) {
                    guard let offer = transaction.offer else { return nil }

                    self.type = offerType
                    self._offer = offer
                    self.id = offer.id
                } else {
                    let offerId: String? = transaction.offerID
                    guard Self.hasLegacyOfferData(id: offerId, type: offerType) else { return nil }

                    self.type = offerType
                    self.id = offerId
                    self._offer = nil
                }
            }

            /// Before iOS 17.2 StoreKit exposes the offer as two flat
            /// optionals instead of one object: with both absent the
            /// transaction simply carries no offer.
            static func hasLegacyOfferData(id: String?, type: Qonversion.Transaction.Offer.OfferType?) -> Bool {
                return id != nil || type != nil
            }
            
            // MARK: Nested stucts & enums
            
            /// The types of offers for auto-renewable subscriptions.
            public enum OfferType: String, Sendable {
                
                /// An introductory offer for an auto-renewable subscription.
                case introductory
                
                /// A promotional offer for an auto-renewable subscription.
                case promotional
                
                /// An offer with a subscription offer code, for an auto-renewable subscription.
                case code

                /// A win-back offer, shown to a lapsed subscriber (iOS 18+).
                case winBack

                static func from(transaction: StoreKit.Transaction?) -> Qonversion.Transaction.Offer.OfferType? {
                    guard let transaction: StoreKit.Transaction = transaction else { return nil }
                   
                    let type: StoreKit.Transaction.OfferType?
                    if #available(iOS 17.2, macOS 14.2, tvOS 17.2, watchOS 10.2, visionOS 1.1, *) {
                        type = transaction.offer?.type
                    } else {
                        type = transaction.offerType
                    }
                    
                    guard let type: StoreKit.Transaction.OfferType = type else { return nil }

                    if #available(iOS 18.0, macOS 15.0, tvOS 18.0, watchOS 11.0, visionOS 2.0, *), type == .winBack {
                        return Qonversion.Transaction.Offer.OfferType.winBack
                    }

                    switch type {
                    case .introductory:
                        return Qonversion.Transaction.Offer.OfferType.introductory
                    case .promotional:
                        return Qonversion.Transaction.Offer.OfferType.promotional
                    case .code:
                        return Qonversion.Transaction.Offer.OfferType.code
                    default:
                        return nil
                    }
                }
            }
            
            /// The payment modes for subscription offers that apply to a transaction.
            public enum PaymentMode: String, Sendable {
                
                /// A payment mode of a product discount that indicates a free trial.
                case freeTrial
                
                /// A payment mode of a product discount that’s billed over a single or multiple billing periods.
                case payAsYouGo
                
                /// A payment mode of a product discount that’s paid up front.
                case payUpFront
                
                @available(iOS 17.2, macOS 14.2, tvOS 17.2, watchOS 10.2, visionOS 1.1, *)
                static func from(paymentMode: StoreKit.Transaction.Offer.PaymentMode?) -> Qonversion.Transaction.Offer.PaymentMode? {
                    guard let paymentMode = paymentMode else { return nil }
                    switch paymentMode {
                    case .freeTrial:
                        return Qonversion.Transaction.Offer.PaymentMode.freeTrial
                    case .payAsYouGo:
                        return Qonversion.Transaction.Offer.PaymentMode.payAsYouGo
                    case .payUpFront:
                        return Qonversion.Transaction.Offer.PaymentMode.payUpFront
                    default:
                        return nil
                    }
                }
            }
        }
        
        /// A cause of a purchase transaction, indicating whether it’s a customer’s purchase or an auto-renewable subscription renewal that the system initiates.
        public enum Reason: String, Sendable {
            
            /// A transaction reason that indicates a purchase is initiated by a customer.
            case purchase
            
            /// A transaction reason that indicates the App Store server initiated a purchase transaction to renew an auto-renewable subscription.
            case renewal

            // StoreKit spells these "PURCHASE"/"RENEWAL", not the case names.
            @available(iOS 17.0, macOS 14.0, tvOS 17.0, watchOS 10.0, *)
            static func from(reason: StoreKit.Transaction.Reason?) -> Qonversion.Transaction.Reason {
                guard let reason: StoreKit.Transaction.Reason = reason else { return Qonversion.Transaction.Reason.purchase }

                switch reason {
                case .renewal:
                    return Qonversion.Transaction.Reason.renewal
                default:
                    return Qonversion.Transaction.Reason.purchase
                }
            }

        }
        
        /// The JWS representation of the signed transaction — the purchase proof
        /// used for server-side validation. Available for StoreKit 2 transactions only.
        public let jws: String?

        // MARK: - Private
        
        let storeProductType: StoreKit.Product.ProductType?
        private let _storeKitTransaction: Any?
        
        // Workaround to make offer variable available for specific OS versions
        private let _offer: Qonversion.Transaction.Offer?
        
        init(
            id: String?,
            originalId: String? = nil,
            productId: String = "",
            storeProductType: StoreKit.Product.ProductType? = nil,
            subscriptionGroupId: String? = nil,
            purchaseDate: Date? = nil,
            originalPurchaseDate: Date? = nil,
            purchasedQuantity: Int = 1,
            price: Decimal? = nil,
            currency: Qonversion.Currency? = nil,
            storefront: Qonversion.Storefront? = nil,
            jws: String? = nil,
            revocationDate: Date? = nil
        ) {
            self.jsonRepresentation = nil
            self.id = id
            self.revocationDate = revocationDate
            self.originalId = originalId
            self.productId = productId
            self.storeProductType = storeProductType
            self.subscriptionGroupId = subscriptionGroupId
            self.purchaseDate = purchaseDate
            self.originalPurchaseDate = originalPurchaseDate
            self.purchasedQuantity = purchasedQuantity
            self.price = price
            self.currency = currency
            self.storefront = storefront
            self.jws = jws
            self._offer = nil
            self._storeKitTransaction = nil
        }

        init(transaction: StoreKit.Transaction, jws: String? = nil) {
            self.jsonRepresentation = transaction.jsonRepresentation
            self.jws = jws
            self.id = String(transaction.id)
            self.revocationDate = transaction.revocationDate
            self.originalId = String(transaction.originalID)
            self.productId = transaction.productID
            self.storeProductType = transaction.productType
            self.subscriptionGroupId = transaction.subscriptionGroupID
            self.purchaseDate = transaction.purchaseDate
            self.originalPurchaseDate = transaction.originalPurchaseDate
            self.purchasedQuantity = transaction.purchasedQuantity
            self.price = transaction.price
            
            if #available(iOS 16.0, macOS 13.0, tvOS 16.0, watchOS 9.0, visionOS 1.0, *) {
                self.currency = Qonversion.Currency(identifier: transaction.currency?.identifier, symbol: transaction.currency?.currencySymbol())
            } else {
                self.currency = Qonversion.Currency(identifier: transaction.currencyCode, symbol: transaction.currencyCode?.toCurrencySymbol())
            }
            
            #if os(visionOS)
            // visionOS starts at 1.0, which already has `storefront`; the
            // pre-17 `storefrontCountryCode` fallback is not merely
            // deprecated there, it is declared unavailable.
            self.storefront = Qonversion.Storefront(countryCode: transaction.storefront.countryCode, id: transaction.storefront.id)
            #else
            if #available(iOS 17.0, macOS 14.0, tvOS 17.0, watchOS 10.0, *) {
                self.storefront = Qonversion.Storefront(countryCode: transaction.storefront.countryCode, id: transaction.storefront.id)
            } else {
                self.storefront = Qonversion.Storefront(countryCode: transaction.storefrontCountryCode, id: nil)
            }
            #endif
            
            self._offer = Qonversion.Transaction.Offer(with: transaction)
            self._storeKitTransaction = transaction
        }
    }
}
