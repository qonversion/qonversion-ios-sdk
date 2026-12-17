import Foundation

/// Moves the SDK's allowlisted values out of the host application's standard
/// defaults and keeps externally-authored compatibility values synchronized.
///
/// One process-wide lock covers migrations so concurrent initialization cannot interleave a
/// destination check with another migration.
final class DefaultSuiteMigration {

    private static let lock = RequestsStorage.persistenceLock

    private let source: UserDefaults
    private let destination: UserDefaults

    init(source: UserDefaults, destination: UserDefaults) {
        self.source = source
        self.destination = destination
    }

    func move(keys: [String]) {
        Self.lock.withLock {
            // The account and project form a single snapshot. Filling individual
            // gaps from a different domain can grant its cached access to this user.
            // Leave a conflicting source intact, including undelivered payments.
            for identityKey in [SDKStorageKeys.apiKey, "qonversion.keys.userId"] {
                if let current = destination.string(forKey: identityKey),
                   current != source.string(forKey: identityKey) {
                    return
                }
            }

            // Keep the entire identity snapshot in the source until every
            // pending write has a destination. An interruption during copy
            // can then resume without failing the account check above.
            var copied: [String] = []
            for key in Set(keys) {
                guard let sourceValue = source.object(forKey: key) else {
                    continue
                }

                if key.hasPrefix(SDKStorageKeys.requests(forApiKey: "")) {
                    // Preserve the entire source, including its identity, if
                    // either queue cannot be reconciled or the write fails.
                    guard let data = sourceValue as? Data, copyQueue(data, forKey: key) else { return }
                } else if destination.object(forKey: key) == nil {
                    destination.set(sourceValue, forKey: key)
                }
                copied.append(key)
            }
            for key in copied {
                source.removeObject(forKey: key)
            }
        }
    }

    /// The destination wins for auxiliary traffic and for a report that
    /// already has a newer attempt here. Paid reports are never capacity-limited.
    private func copyQueue(_ sourceData: Data, forKey key: String) -> Bool {
        var result = sourceData
        if let existing = destination.object(forKey: key) {
            let decoder = JSONDecoder()
            guard let data = existing as? Data,
                  var current = try? decoder.decode([StoredRequest].self, from: data),
                  let previous = try? decoder.decode([StoredRequest].self, from: sourceData) else { return false }

            var seen = Set<ReportIdentity>()
            for request in current where request.isPurchaseReport {
                guard let id = ReportIdentity(request) else { return false }
                seen.insert(id)
            }
            let initialCount = current.count
            for request in previous where request.isPurchaseReport {
                guard let id = ReportIdentity(request) else { return false }
                if seen.insert(id).inserted { current.append(request) }
            }
            if current.count == initialCount { return true }
            guard let data = try? JSONEncoder().encode(current) else { return false }
            result = data
        }
        destination.set(result, forKey: key)
        return destination.data(forKey: key) == result
    }

    private struct ReportIdentity: Hashable {
        let user: String
        let transaction: String

        init?(_ request: StoredRequest) {
            guard let uid = request.purchaseUserId else { return nil }
            user = uid
            if let id = request.transactionId, !id.isEmpty {
                transaction = id
            } else {
                // Older Swift queues only carry the ID in the dedup key.
                // Match the exact endpoint UID before removing that prefix.
                let prefix = "createPurchase-\(uid)-"
                guard let key = request.dedupKey, key.hasPrefix(prefix), key != prefix else { return nil }
                transaction = String(key.dropFirst(prefix.count))
            }
        }
    }

    func synchronize(keys: [String]) {
        Self.lock.withLock {
            for key in Set(keys) {
                if let sourceValue = source.object(forKey: key) {
                    destination.set(sourceValue, forKey: key)
                } else {
                    destination.removeObject(forKey: key)
                }
            }
        }
    }
}
