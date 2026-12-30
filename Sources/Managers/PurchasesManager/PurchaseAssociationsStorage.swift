//
//  PurchaseAssociationsStorage.swift
//  Qonversion
//

import Foundation

/// Pending Ask to Buy and legacy options start under a product ID. Once
/// StoreKit supplies a transaction ID, only that transaction can reuse them.
struct PurchaseAssociations: Codable {

    let contextKeys: [String]?
    let screenUid: String?
    // Absent on 6.x contexts, which must not be assigned from history alone.
    var startedAt: Date? = nil
    // A redelivered purchase from another sheet cannot approve this request.
    // These exclusions disappear with the pending context.
    var excludedTransactions: Set<String>? = nil
}

// @unchecked: lock-guarded.
final class PurchaseAssociationsStorage: @unchecked Sendable {

    private enum Constants: String {
        case storageKey = "qonversion.keys.purchaseAssociations"
    }

    // A replay can settle in a separate processor while the next sheet opens.
    private static let lock = NSLock()
    private static func key(_ id: String) -> String { "transaction:" + id }
    private let localStorage: LocalStorageInterface

    init(localStorage: LocalStorageInterface) {
        self.localStorage = localStorage
    }

    struct Attempt {
        fileprivate let storeProductId: String
        fileprivate let previous: PurchaseAssociations?
        fileprivate let hasContext: Bool
    }

    // Only one direct purchase per SKU can be in flight. A previous Ask to
    // Buy request can still be waiting for approval when that purchase starts.
    func begin(_ options: Qonversion.PurchaseOptions?, for storeProductId: String) -> Attempt? {
        Self.lock.lock()
        defer { Self.lock.unlock() }

        var all: [String: PurchaseAssociations] = load()
        let previous = all[storeProductId]
        guard let options, options.contextKeys?.isEmpty == false || options.screenUid != nil else {
            // An untagged purchase must not take another pending request's context on retry.
            return Attempt(storeProductId: storeProductId, previous: previous, hasContext: false)
        }
        let attempt = Attempt(storeProductId: storeProductId, previous: previous, hasContext: true)
        all[storeProductId] = PurchaseAssociations(contextKeys: options.contextKeys, screenUid: options.screenUid, startedAt: Date())
        persist(all)
        return attempt
    }

    // Restore any earlier pending request. A successful StoreKit sheet
    // moves its own context out of the SKU slot before attempting delivery.
    func end(_ attempt: Attempt?, transactionId: String? = nil) {
        guard let attempt else { return }
        Self.lock.lock()
        defer { Self.lock.unlock() }

        var all = load()
        // An untagged sheet can fail to report before a later pending
        // purchase of the same SKU even starts. Remember that exact ID.
        let current = all[attempt.storeProductId]
        guard !attempt.hasContext || current != nil else { return }
        if let id = transactionId, !id.isEmpty, all[Self.key(id)] == nil {
            all[Self.key(id)] = attempt.hasContext ? current : PurchaseAssociations(contextKeys: nil, screenUid: nil)
        }
        if attempt.hasContext { all[attempt.storeProductId] = attempt.previous }
        if let id = transactionId, !id.isEmpty, var pending = all[attempt.storeProductId] {
            pending.excludedTransactions = (pending.excludedTransactions ?? []).union([id])
            all[attempt.storeProductId] = pending
        }
        persist(all)
    }

    func associations(for transaction: Qonversion.Transaction, restoring: Bool = false, liveUpdate: Bool = false) -> PurchaseAssociations? {
        guard let id = transaction.id, !id.isEmpty else { return nil }
        Self.lock.lock()
        defer { Self.lock.unlock() }

        var all = load()
        let key = Self.key(id)
        if let known = all[key] {
            return known.contextKeys == nil && known.screenUid == nil ? nil : known
        }
        guard var pending = all[transaction.productId], transaction.revocationDate == nil,
              pending.excludedTransactions?.contains(id) != true else { return nil }
        if #available(iOS 17.0, macOS 14.0, tvOS 17.0, watchOS 10.0, *), transaction.reason == .renewal { return nil }
        // StoreKit dates a live approval on the store clock, while the attempt
        // starts on the device clock. A restore can include older purchases
        // of this SKU, so it must still meet the exact start time.
        if let started = pending.startedAt, let purchased = transaction.purchaseDate {
            let clockTolerance: TimeInterval = liveUpdate && !restoring ? 30 : 0
            guard purchased.timeIntervalSince(started) >= -clockTolerance else { return nil }
        } else if restoring {
            return nil
        }
        all[transaction.productId] = nil
        pending.excludedTransactions = nil
        all[key] = pending
        persist(all)
        return pending
    }

    func remove(transactionId: String?) {
        guard let id = transactionId, !id.isEmpty else { return }
        Self.lock.lock()
        defer { Self.lock.unlock() }

        var all = load()
        guard all.removeValue(forKey: Self.key(id)) != nil else { return }
        persist(all)
    }

    private func load() -> [String: PurchaseAssociations] {
        (try? localStorage.object(forKey: Constants.storageKey.rawValue, dataType: [String: PurchaseAssociations].self)) ?? [:]
    }

    private func persist(_ all: [String: PurchaseAssociations]) {
        try? localStorage.set(all, forKey: Constants.storageKey.rawValue)
    }
}
