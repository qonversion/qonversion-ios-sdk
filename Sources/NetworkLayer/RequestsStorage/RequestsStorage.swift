//
//  RequestsStorage.swift
//  Qonversion
//
//  Created by Suren Sarkisyan on 08.02.2024.
//

import Foundation

// @unchecked: lock-guarded over thread-safe UserDefaults.
class RequestsStorage: RequestsStorageInterface, @unchecked Sendable {

    /// Applies to auxiliary traffic only. A paid consumable may have no
    /// second source once the host has finished the StoreKit transaction.
    static let maxStoredRequests = 50

    let userDefaults: UserDefaults
    let storeKey: String

    // append (live failures) and remove (replay) run concurrently; the
    // fetch-mutate-persist sequence must be atomic to avoid lost updates.
    // Migration can overlap a queue writer from another SDK instance.
    // UserDefaults protects individual operations, not read-modify-write.
    static let persistenceLock = NSLock()
    private var lock: NSLock { Self.persistenceLock }

    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    private var _cleanGeneration = 0

    var cleanGeneration: Int {
        lock.lock()
        defer { lock.unlock() }
        return _cleanGeneration
    }

    init(userDefaults: UserDefaults, storeKey: String) {
        self.userDefaults = userDefaults
        self.storeKey = storeKey
    }

    func append(_ request: StoredRequest, ifGenerationIs generation: Int) {
        lock.lock()
        defer { lock.unlock() }

        guard request.isPurchaseReport || _cleanGeneration == generation else { return }

        var requests: [StoredRequest] = fetchStoredRequests()
        if let dedupKey = request.dedupKey, let index = requests.firstIndex(where: {
            $0.dedupKey == dedupKey && (!request.isPurchaseReport ||
                ($0.purchaseUserId == request.purchaseUserId && $0.operation == request.operation))
        }) {
            if request.isPurchaseReport {
                let original = requests[index]
                let updated = original.mergingPurchaseDuplicate(request)
                if updated != original {
                    requests[index] = updated
                    persist(requests)
                }
                return
            }

            // Device and attribution keys identify the RESOURCE, not the
            // payload, so a second append under the same key is usually a
            // fresher state (an IDFA collected after the first failure) that
            // must supersede the queued one — in place, to keep the send order.
            // An identical payload is a true duplicate: keep the queued entry,
            // whose attempt count is the real one.
            if requests[index].body != request.body {
                requests[index] = request
                persist(requests)
            }

            return
        }

        requests.append(request)
        if !request.isPurchaseReport && requests.count > Self.maxStoredRequests {
            let auxiliary = requests.indices.filter { !requests[$0].isPurchaseReport }
            for index in auxiliary.dropLast(Self.maxStoredRequests).reversed() {
                requests.remove(at: index)
            }
        }

        persist(requests)
    }

    func removeAll(ifGenerationIs generation: Int, where shouldRemove: @Sendable (StoredRequest) -> Bool) {
        lock.lock()
        defer { lock.unlock() }

        guard _cleanGeneration == generation else { return }

        var requests: [StoredRequest] = fetchStoredRequests()
        requests.removeAll(where: shouldRemove)
        persist(requests)
    }

    func replace(_ request: StoredRequest, with replacement: StoredRequest, ifGenerationIs generation: Int) {
        lock.lock()
        defer { lock.unlock() }

        guard request.isPurchaseReport || _cleanGeneration == generation else { return }

        var requests: [StoredRequest] = fetchStoredRequests()
        guard let index = requests.firstIndex(where: { $0.matchesReplay(request) }) else { return }

        let current = requests[index]
        var updated = replacement.addingPrerequisites(from: current) ?? replacement
        if current.retry != request.retry, let retry = current.retry, retry.after > (updated.retry?.after ?? .distantPast) {
            updated.retry = retry
        }
        requests[index] = updated
        persist(requests)
    }

    func remove(_ request: StoredRequest) {
        lock.lock()
        defer { lock.unlock() }

        var requests: [StoredRequest] = fetchStoredRequests()
        guard let index = requests.firstIndex(where: { $0.matchesReplay(request) }) else { return }

        requests.remove(at: index)
        persist(requests)
    }

    private func persist(_ requests: [StoredRequest]) {
        guard let data = try? encoder.encode(requests) else { return }
        userDefaults.set(data, forKey: storeKey)
    }

    func fetchRequests() -> [StoredRequest] {
        lock.lock()
        defer { lock.unlock() }

        return fetchStoredRequests()
    }

    func clean() {
        lock.lock()
        defer { lock.unlock() }

        _cleanGeneration += 1
        let purchases = fetchStoredRequests().filter(\.isPurchaseReport)
        if purchases.isEmpty {
            userDefaults.removeObject(forKey: storeKey)
        } else {
            persist(purchases)
        }
    }

    private func fetchStoredRequests() -> [StoredRequest] {
        guard let data = userDefaults.data(forKey: storeKey),
              let requests = try? decoder.decode([StoredRequest].self, from: data) else {
            return []
        }

        return requests
    }
}

extension StoredRequest {
    /// Queue append and suite migration must preserve the same retry window.
    func mergingPurchaseDuplicate(_ duplicate: StoredRequest) -> StoredRequest {
        var updated = addingPrerequisites(from: duplicate) ?? self
        if let later = duplicate.retry, later.after > (retry?.after ?? .distantPast) {
            updated.retry = later
        }
        return updated
    }

    /// A concurrent append can extend Retry-After or add a user prerequisite.
    /// The original payload, UID, operation and attempt must all still match.
    fileprivate func matchesReplay(_ sent: StoredRequest) -> Bool {
        guard sent.isPurchaseReport else { return self == sent }
        var expected = sent.addingPrerequisites(from: self) ?? sent
        expected.retry = retry
        return self == expected
    }

    /// A duplicate may establish a missing user dependency, but cannot
    /// replace the original proof, attribution or delivery attempt.
    func addingPrerequisites(from duplicate: StoredRequest) -> StoredRequest? {
        guard duplicate.requiresUserCreation, !requiresUserCreation else { return nil }
        return StoredRequest(url: url, method: method, body: body, dedupKey: dedupKey, trigger: trigger,
                             attempt: attempt, transactionId: transactionId, requiresUserCreation: true, retry: retry)
    }
}
