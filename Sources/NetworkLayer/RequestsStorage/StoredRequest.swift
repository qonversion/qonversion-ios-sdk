//
//  StoredRequest.swift
//  Qonversion
//

import Foundation

/// A failed retriable request persisted for the offline replay. Headers are
/// intentionally not stored — they are rebuilt fresh on resend.
struct StoredRequest: Codable, Equatable {

    let url: String
    let method: String
    let body: Data?

    /// Identifies the payload (e.g. by transaction id) so the same failed
    /// request never queues twice. Nil disables deduplication.
    let dedupKey: String?

    /// The original flow that produced the request — replayed in the Trigger
    /// header on resend.
    let trigger: String?

    /// How many times the request has been sent so far.
    let attempt: Int

    struct Retry: Codable, Equatable {
        let after: Date
        let status: Int
    }
    var retry: Retry?

    /// The store transaction this request reports, when it reports one. A
    /// delivered report evicts its queued copy by this value: substring
    /// matching on the dedup key could evict an unrelated purchase whose uid
    /// happens to end the same way.
    let transactionId: String?

    /// The UID is permanently part of the v4 purchase endpoint. Read its
    /// encoded path before unescaping, since an escaped slash belongs to the UID.
    var purchaseUserId: String? {
        guard let path = URLComponents(string: url)?.percentEncodedPath else { return nil }
        let components = path.split(separator: "/")
        guard components.count >= 3, components.last == "purchases",
              components[components.count - 3] == "users" else { return nil }

        return String(components[components.count - 2]).removingPercentEncoding
    }

    // Launch sweeps and the listener can deliver the same payment. A history
    // sync or an explicit restore has a different contract even for the same JWS.
    enum Operation {
        case payment, history, restore

        init(trigger: String?) {
            switch trigger {
            case RequestTrigger.syncHistoricalData.rawValue: self = .history
            case RequestTrigger.restore.rawValue: self = .restore
            default: self = .payment
            }
        }
    }

    var operation: Operation { Operation(trigger: trigger) }

    /// Older Swift queues encoded the transaction ID only in the dedup key.
    /// Strip the exact endpoint UID, since either ID may contain a hyphen.
    var archivedTransactionId: String? {
        if let transactionId, !transactionId.isEmpty { return transactionId }
        guard let uid = purchaseUserId, let dedupKey else { return nil }
        let prefix = "createPurchase-\(uid)-"
        guard dedupKey.hasPrefix(prefix), dedupKey != prefix else { return nil }
        return String(dedupKey.dropFirst(prefix.count))
    }

    /// Only a payment may recover its ownership from the older queue key.
    var ownershipTransactionId: String? {
        guard !legacyReportOnly else { return nil }
        return operation == .payment ? archivedTransactionId : transactionId
    }

    func matchesPayment(uid: String, id: String, key: String?, trigger: RequestTrigger?) -> Bool {
        guard purchaseUserId == uid, operation == Operation(trigger: trigger?.rawValue) else { return false }
        if let transactionId { return transactionId == id }
        // Older SDKs only stored the dedup key. Never match a suffix of it.
        return key != nil && dedupKey == key
    }

    var reportedPurchase: (originalId: String, date: Date?)? {
        guard operation != .history, let transactionId, let body,
              let payload = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              payload["platform"] as? String == "app_store",
              let store = payload["store_data"] as? [String: Any],
              store["transaction_id"] as? String == transactionId,
              let original = store["original_transaction_id"] as? String, !original.isEmpty else { return nil }
        let date = (payload["purchased_at"] as? String).flatMap { ISO8601DateFormatter().date(from: $0) }
        return (original, date)
    }

    var isPurchaseReport: Bool {
        transactionId != nil || dedupKey?.hasPrefix("createPurchase-") == true
    }

    /// The host handed over the report before the backend user was ready.
    /// This prerequisite must survive eviction of a separate createUser retry.
    let requiresUserCreation: Bool

    /// A shared 6.18 archive entry can be reported but cannot establish a local owner.
    let legacyReportOnly: Bool

    init(url: String, method: String, body: Data?, dedupKey: String?, trigger: String? = nil, attempt: Int = 1, transactionId: String? = nil, requiresUserCreation: Bool = false, legacyReportOnly: Bool = false, retry: Retry? = nil) {
        self.url = url
        self.method = method
        self.body = body
        self.dedupKey = dedupKey
        self.trigger = trigger
        self.attempt = attempt
        self.transactionId = transactionId
        self.requiresUserCreation = requiresUserCreation
        self.legacyReportOnly = legacyReportOnly
        self.retry = retry
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        url = try container.decode(String.self, forKey: .url)
        method = try container.decode(String.self, forKey: .method)
        body = try container.decodeIfPresent(Data.self, forKey: .body)
        dedupKey = try container.decodeIfPresent(String.self, forKey: .dedupKey)
        // Entries queued by older SDK builds carry neither field.
        trigger = try container.decodeIfPresent(String.self, forKey: .trigger)
        attempt = try container.decodeIfPresent(Int.self, forKey: .attempt) ?? 1
        transactionId = try container.decodeIfPresent(String.self, forKey: .transactionId)
        retry = try container.decodeIfPresent(Retry.self, forKey: .retry)
        legacyReportOnly = try container.decodeIfPresent(Bool.self, forKey: .legacyReportOnly) ?? false
        requiresUserCreation = try container.decodeIfPresent(Bool.self, forKey: .requiresUserCreation) ?? false
    }

    private enum CodingKeys: String, CodingKey {
        case url
        case method
        case body
        case dedupKey
        case trigger
        case attempt
        case transactionId
        case retry
        case requiresUserCreation
        case legacyReportOnly
    }
}
