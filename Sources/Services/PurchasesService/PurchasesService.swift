//
//  PurchasesService.swift
//  Qonversion
//

import Foundation

/// Wire shape of the created purchase; only the fields the SDK consumes.
struct PurchaseReportResponse: Decodable {

    /// RequestProcessor checks this against the endpoint UID before
    /// acknowledging a live or replayed purchase.
    let userId: String?

    private enum CodingKeys: String, CodingKey {
        case userId = "user_id"
        case error
    }

    init(userId: String?) {
        self.userId = userId
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if container.contains(.error), try !container.decodeNil(forKey: .error) {
            throw DecodingError.dataCorruptedError(forKey: .error, in: container, debugDescription: "A purchase error is not an acknowledgement.")
        }
        userId = try container.decodeIfPresent(String.self, forKey: .userId)
    }
}

/// Wire shape of the backend-signed promotional offer.
struct PromoOfferSignatureResponse: Decodable {

    let keyIdentifier: String
    let signature: String
    let nonce: String
    let timestamp: String

    private enum CodingKeys: String, CodingKey {
        case keyIdentifier = "key_identifier"
        case signature
        case nonce
        case timestamp
    }

    init(keyIdentifier: String, signature: String, nonce: String, timestamp: String) {
        self.keyIdentifier = keyIdentifier
        self.signature = signature
        self.nonce = nonce
        self.timestamp = timestamp
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        keyIdentifier = try container.decode(String.self, forKey: .keyIdentifier)
        signature = try container.decode(String.self, forKey: .signature)
        nonce = try container.decode(String.self, forKey: .nonce)
        timestamp = try container.decode(String.self, forKey: .timestamp)
    }
}

final class PurchasesService: PurchasesServiceInterface {

    /// The width of the `purchase.screen_uid` column, and the gateway's limit.
    /// Measured in UTF-8 bytes: the gateway compares it against Go's `len()`,
    /// however its rejection message words it as characters.
    static let maxScreenUidLength: Int = 255

    private let requestProcessor: RequestProcessorInterface
    private let appBundleId: String

    init(requestProcessor: RequestProcessorInterface, appBundleId: String) {
        self.requestProcessor = requestProcessor
        self.appBundleId = appBundleId
    }


    @discardableResult
    func send(_ transaction: Qonversion.Transaction, userId: String, options: Qonversion.PurchaseOptions?, trigger: RequestTrigger) async throws -> String? {
        let request = purchaseRequest(transaction, userId: userId, options: options)
        do {
            let response: PurchaseReportResponse = try await requestProcessor.process(request: request, responseType: PurchaseReportResponse.self, trigger: trigger)

            return response.userId
        } catch {
            throw QonversionError(type: .purchaseReportingFailed, message: nil, error: error)
        }
    }

    func enqueueForUserCreation(_ transaction: Qonversion.Transaction, userId: String, options: Qonversion.PurchaseOptions?, trigger: RequestTrigger, legacyReportOnly: Bool) {
        let request = purchaseRequest(transaction, userId: userId, options: options)
        requestProcessor.enqueueForUserCreation(request, trigger: trigger, legacyReportOnly: legacyReportOnly)
    }

    func enqueueRestore(_ transaction: Qonversion.Transaction, userId: String, options: Qonversion.PurchaseOptions?) -> Bool {
        requestProcessor.enqueueRestore(purchaseRequest(transaction, userId: userId, options: options))
    }

    private func purchaseRequest(_ transaction: Qonversion.Transaction, userId: String, options: Qonversion.PurchaseOptions?) -> Request {
        // The v4 store_data shape for the app_store platform; the signed
        // transaction (jws) travels in the receipt slot, the ids next to it
        // let the backend resolve and dedupe before verification.
        let storeData: RequestBodyDict = [
            "transaction_id": transaction.id ?? "",
            "original_transaction_id": transaction.originalId ?? "",
            "product_id": transaction.productId,
            "receipt": transaction.jws ?? "",
        ]
        var body: RequestBodyDict = [
            "platform": "app_store",
            "store_data": storeData,
        ]
        // Price and currency form one downstream value. Send both only when
        // both are known; a half-pair is ambiguous and the gateway rejects it.
        if let price: Decimal = transaction.price,
           let currency: String = transaction.currency?.identifier,
           !currency.isEmpty {
            body["price"] = "\(price)"
            body["currency"] = currency
        }
        if let purchaseDate: Date = transaction.purchaseDate {
            // A fresh formatter per call: ISO8601DateFormatter is not Sendable.
            body["purchased_at"] = ISO8601DateFormatter().string(from: purchaseDate)
        }
        // context_keys and screen_uid are not part of the documented v4
        // purchases contract yet — the backend is going to add them; the SDK
        // sends them from day one.
        // Attribution is auxiliary: a value the backend would refuse is left
        // out rather than allowed to reject the revenue report as a whole.
        if let contextKeys = options?.contextKeys {
            let keys: [String] = contextKeys.filter { !$0.isEmpty }
            if !keys.isEmpty {
                body["context_keys"] = keys
            }
        }
        if let screenUid = options?.screenUid, !screenUid.isEmpty, screenUid.utf8.count <= Self.maxScreenUidLength {
            body["screen_uid"] = screenUid
        }

        return .createPurchase(userId: userId, body: body)
    }

    func promotionalOffer(userId: String, offerId: String, productStoreId: String, appAccountToken: UUID?) async throws -> Qonversion.PromotionalOffer {
        // The App Store verifies the signed token against the one the purchase
        // carries, and Apple signs the lowercased form.
        let body: RequestBodyDict = [
            "product": productStoreId,
            "app_account_token": appAccountToken?.uuidString.lowercased() ?? "",
            "app_bundle_id": appBundleId,
        ]
        let request = Request.signPromoOffer(userId: userId, offerId: offerId, body: body)

        let response: PromoOfferSignatureResponse
        do {
            response = try await requestProcessor.process(request: request, responseType: PromoOfferSignatureResponse.self)
        } catch {
            // "Not eligible" is the backend's verdict on the offer, not a
            // failure of this call: it must stay distinguishable for the host.
            if let qonversionError = error as? QonversionError, qonversionError.type == .promoOfferNotEligible {
                throw qonversionError
            }
            throw QonversionError(type: .promoOfferSigningFailed, message: nil, error: error)
        }

        guard let nonce = UUID(uuidString: response.nonce),
              let signature = Data(base64Encoded: response.signature),
              let milliseconds = Int64(response.timestamp) else {
            throw QonversionError(type: .promoOfferSigningFailed, message: "Malformed signature response")
        }
        // A millisecond timestamp does not fit the 32-bit Int of watchOS, and
        // StoreKit's own promotional offer option takes an Int.
        guard let timestamp = Int(exactly: milliseconds) else {
            throw QonversionError(type: .promoOfferSigningFailed, message: "The signature timestamp does not fit this platform's Int")
        }

        return Qonversion.PromotionalOffer(
            offerId: offerId,
            keyId: response.keyIdentifier,
            nonce: nonce,
            signature: signature,
            timestamp: timestamp
        )
    }
}
