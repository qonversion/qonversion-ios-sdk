import CryptoKit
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

    func move(keys: [String], legacyProject: String? = nil, internalConfig: InternalConfig? = nil) {
        Self.lock.withLock {
            // The account and project form a single snapshot. Filling individual
            // gaps from a different domain can grant its cached access to this user.
            // Only project-scoped reports can survive a switch to another account.
            var identityKeys = [SDKStorageKeys.apiKey, UserServiceStorageKeys.userIdKey.rawValue]
            if keys.contains(LegacyDefaults.userIdKey) {
                if destination.bool(forKey: LegacyDefaults.migrationCompleteKey) {
                    if let legacyProject, !legacyProject.isEmpty,
                       destination.string(forKey: SDKStorageKeys.apiKey) == legacyProject,
                       (source.string(forKey: SDKStorageKeys.apiKey) ?? legacyProject) == legacyProject,
                       let uid = source.string(forKey: LegacyDefaults.userIdKey), !uid.isEmpty,
                       (destination.string(forKey: LegacyDefaults.userIdKey) ?? uid) == uid,
                       destination.string(forKey: UserServiceStorageKeys.userIdKey.rawValue) == uid {
                        let original = source.string(forKey: "com.qonversion.keys.originalUserID")
                        let adopted = destination.string(forKey: UserServiceStorageKeys.originalUserIdKey.rawValue)
                        LegacyPurchaseReportMigration(host: destination, mirror: nil, apiKey: legacyProject,
                                                      userId: uid, originalUserId: original == adopted ? original : nil)
                            .resumeArchives(from: source)
                        retryLegacyCaches(keys: keys, project: legacyProject, uid: uid)
                        // A failed merge may also leave a project-scoped queue
                        // behind after the legacy identity has been adopted.
                        movePurchaseReports(keys: keys)
                    }
                    return
                }
                identityKeys.append(LegacyDefaults.userIdKey)
            }
            for identityKey in identityKeys {
                // The cleaner records the current project on first launch.
                // A 6.x source normally has no Swift project key.
                if identityKey == SDKStorageKeys.apiKey, keys.contains(LegacyDefaults.userIdKey),
                   let legacyProject, destination.string(forKey: identityKey) == legacyProject,
                   source.object(forKey: identityKey) == nil { continue }
                if let current = destination.string(forKey: identityKey),
                   current != source.string(forKey: identityKey) {
                    if identityKey == UserServiceStorageKeys.userIdKey.rawValue {
                        movePurchaseReports(keys: keys)
                    }
                    return
                }
            }

            // Initialization continues even if a queue merge must wait. Establish
            // the project and UID before publishing user state, and copy the
            // rest of the account before UserService can seed a new identity.
            let allowed = Set(keys)
            // Preserve the logout target and external identity before the
            // archive step can fail. The legacy UID starts that step below.
            let identity = [
                SDKStorageKeys.apiKey,
                UserServiceStorageKeys.userIdKey.rawValue,
                UserServiceStorageKeys.originalUserIdKey.rawValue,
                UserServiceStorageKeys.externalIdentityKey.rawValue,
                "com.qonversion.keys.originalUserID",
                "com.qonversion.keys.identityUserID",
                LegacyDefaults.userIdKey
            ].filter(allowed.contains)
            let queues = allowed.filter { $0.hasPrefix(SDKStorageKeys.requests(forApiKey: "")) }
            // Copy the dedicated archive directly after the mixed one so
            // an unrelated preference cannot interrupt payment migration.
            let archive = LegacyPurchaseReportMigration.keyed
            let remaining = allowed.subtracting(identity).subtracting(queues)
            // Publish the entitlement archive after its clock, never before it.
            let priority = ([archive] + Self.cacheGroups.flatMap { $0.reversed() }).filter(remaining.contains)
            let ordinary = priority + remaining.subtracting(priority)
            var copied: [String] = []
            var reports: LegacyPurchaseReportMigration?
            for key in identity + ordinary {
                guard let sourceValue = source.object(forKey: key) else { continue }
                if destination.object(forKey: key) == nil {
                    destination.set(sourceValue, forKey: key)
                    guard let stored = destination.object(forKey: key) as? NSObject,
                          stored.isEqual(sourceValue) else {
                        // Account checks above must succeed before reading the old
                        // UID. A refused write is not evidence of a fresh install.
                        if identity.contains(key), allowed.contains(LegacyDefaults.userIdKey),
                           let legacyProject, !legacyProject.isEmpty,
                           (source.string(forKey: SDKStorageKeys.apiKey) ?? legacyProject) == legacyProject,
                           let uid = source.string(forKey: LegacyDefaults.userIdKey), !uid.isEmpty {
                            let original = source.string(forKey: "com.qonversion.keys.originalUserID") ?? ""
                            let external = source.string(forKey: "com.qonversion.keys.identityUserID")
                            // A same-UID identify may close adoption before
                            // the next launch. Retain the exact source fingerprints.
                            retryLegacyCaches(keys: keys, project: legacyProject, uid: uid, mode: .recordFailure)
                            let keyed = source.data(forKey: LegacyPurchaseReportMigration.keyed)
                            let mixed = source.data(forKey: LegacyPurchaseReportMigration.mixed)
                            if keyed != nil || mixed != nil {
                                let migration = LegacyPurchaseReportMigration(host: destination, mirror: nil, apiKey: legacyProject,
                                                                              userId: uid, originalUserId: original.isEmpty ? nil : original)
                                if !migration.preservePurchases(mixed: mixed, keyed: keyed) {
                                    migration.recordFailure(keyed: keyed, mixed: mixed)
                                }
                            }
                            internalConfig?.pendingLegacyAccount = (uid, original.isEmpty ? uid : original, external)
                        }
                        if key == LegacyPurchaseReportMigration.keyed {
                            reports?.recordFailure(keyed: sourceValue as? Data)
                        }
                        if let reports {
                            retryLegacyCaches(keys: keys, project: reports.apiKey, uid: reports.userId, mode: .recordFailure)
                        }
                        return
                    }
                }
                // Only a verified 6.x identity transfer authorizes reading
                // its mixed archive. The generic key stays with the host.
                if key == LegacyDefaults.userIdKey, let legacyProject,
                   let uid = sourceValue as? String, !uid.isEmpty, destination.string(forKey: key) == uid {
                    let original = source.string(forKey: "com.qonversion.keys.originalUserID")
                    let copiedOriginal = destination.string(forKey: "com.qonversion.keys.originalUserID")
                    let migration = LegacyPurchaseReportMigration(host: destination, mirror: nil, apiKey: legacyProject,
                                                                  userId: uid, originalUserId: original == copiedOriginal ? original : nil)
                    reports = migration
                    let mixed = source.data(forKey: LegacyPurchaseReportMigration.mixed)
                    guard migration.preservePurchases(mixed: mixed) else {
                        // The dedicated archive follows the UID and has not been copied yet.
                        let keyed = LegacyPurchaseReportMigration.keyed
                        migration.recordFailure(keyed: allowed.contains(keyed) ? source.data(forKey: keyed) : nil, mixed: mixed)
                        retryLegacyCaches(keys: keys, project: legacyProject, uid: uid, mode: .recordFailure)
                        return
                    }
                }
                copied.append(key)
            }
            // The previous run may have stopped before UserService adopted the UID.
            // Retire only our own marker for an identical, fully verified cache.
            if let reports {
                retryLegacyCaches(keys: keys, project: reports.apiKey, uid: reports.userId, mode: .verifiedCopy)
            }
            for key in queues {
                guard let sourceValue = source.object(forKey: key) else { continue }
                guard let data = sourceValue as? Data, copyQueue(data, forKey: key, onAuxiliaryOverflow: {
                    // A full device or attribution queue must not block a payment.
                    movePurchaseReports(keys: [key])
                }) else { return }
                copied.append(key)
            }
            // Keep the source intact until every copy is verified. Retire
            // identity last so interrupted cleanup can resume for this owner.
            for key in copied.reversed() {
                source.removeObject(forKey: key)
            }
        }
    }

    // Match LegacyDefaults.CacheMigration's archive-first fingerprint. Its
    // normal retry path still decodes the groups and protects newer answers.
    private static let cacheGroups = [
        ["com.qonversion.keys.entitlements", "com.qonversion.keys.permissions.timestamp", "com.qonversion.keys.entitlements.transfered"],
        ["com.qonversion.keys.products.permissions.relation"]
    ]

    private enum CacheRetry { case recordFailure, verifiedCopy, resume }

    private func retryLegacyCaches(keys: [String], project: String, uid: String, mode: CacheRetry = .resume) {
        for group in Self.cacheGroups where group.allSatisfy(keys.contains) {
            let archive = group[0]
            let marker = "qonversion.keys.legacyRetry." + archive
            guard source.data(forKey: archive) != nil else { continue }
            if mode == .verifiedCopy {
                guard destination.object(forKey: marker) != nil else { continue }
            } else if destination.object(forKey: archive) != nil { continue }
            let values = group.map { source.object(forKey: $0) }
            guard let data = try? PropertyListSerialization.data(fromPropertyList: values.map { $0 ?? "" }, format: .binary, options: 0)
            else { continue }
            let digest = Data(SHA256.hash(data: data)).base64EncodedString()
            let pending = ["project": project, "uid": uid, "host": digest, "standard": digest]
            if mode == .recordFailure {
                if destination.object(forKey: marker) == nil { destination.set(pending, forKey: marker) }
                continue
            }
            guard destination.dictionary(forKey: marker) as? [String: String] == pending else { continue }
            if mode == .verifiedCopy {
                if zip(group, values).allSatisfy({ (destination.object(forKey: $0.0) as? NSObject) == ($0.1 as? NSObject) }) {
                    destination.removeObject(forKey: marker)
                }
                continue
            }
            // Never mix a changed snapshot or a different clock with the grants.
            for (key, value) in zip(group, values).reversed() {
                if destination.object(forKey: key) == nil, let value { destination.set(value, forKey: key) }
                let stored = destination.object(forKey: key) as? NSObject
                guard stored == value as? NSObject else { break }
                if key == archive {
                    for key in group { source.removeObject(forKey: key) }
                }
            }
        }
    }

    // A failed copy can leave the old queue behind after sign-in. Replay
    // uses each purchase endpoint's original UID, never the active account.
    private func movePurchaseReports(keys: [String]) {
        guard let project = source.string(forKey: SDKStorageKeys.apiKey), !project.isEmpty,
              destination.string(forKey: SDKStorageKeys.apiKey) == project else { return }
        let key = SDKStorageKeys.requests(forApiKey: project)
        guard keys.contains(key), let data = source.data(forKey: key),
              let requests = try? JSONDecoder().decode([StoredRequest].self, from: data) else { return }
        let reports = requests.filter(\.isPurchaseReport)
        let remaining = requests.filter { !$0.isPurchaseReport }
        guard !reports.isEmpty, reports.allSatisfy({ ReportIdentity($0) != nil }),
              let payload = try? JSONEncoder().encode(reports),
              let remainder = try? JSONEncoder().encode(remaining),
              copyQueue(payload, forKey: key) else { return }
        if remaining.isEmpty {
            source.removeObject(forKey: key)
        } else {
            source.set(remainder, forKey: key)
        }
    }

    /// Keep destination updates for the same resource. Distinct auxiliary
    /// requests share the usual limit, independently of purchase reports.
    private func copyQueue(_ sourceData: Data, forKey key: String, onAuxiliaryOverflow: () -> Void = {}) -> Bool {
        var result = sourceData
        if let existing = destination.object(forKey: key) {
            let decoder = JSONDecoder()
            guard let data = existing as? Data,
                  var current = try? decoder.decode([StoredRequest].self, from: data),
                  let previous = try? decoder.decode([StoredRequest].self, from: sourceData) else { return false }

            var reportIndices: [ReportIdentity: Int] = [:]
            for (index, request) in current.enumerated() where request.isPurchaseReport {
                guard let id = ReportIdentity(request) else { return false }
                reportIndices[id] = index
            }
            let auxiliary = current.filter { !$0.isPurchaseReport }
            var available = RequestsStorage.maxStoredRequests - auxiliary.count
            var resources = Set(auxiliary.compactMap(\.dedupKey))
            var unkeyed = auxiliary.filter { $0.dedupKey == nil }
            var changed = false
            for request in previous {
                if request.isPurchaseReport {
                    guard let id = ReportIdentity(request) else { return false }
                    if let index = reportIndices[id] {
                        let updated = current[index].mergingPurchaseDuplicate(request)
                        if updated != current[index] {
                            current[index] = updated
                            changed = true
                        }
                        continue
                    }
                    reportIndices[id] = current.count
                } else {
                    if let key = request.dedupKey {
                        guard resources.insert(key).inserted else { continue }
                    } else if let index = unkeyed.firstIndex(of: request) {
                        // An interrupted copy can leave the same queue in both
                        // suites. Match each identical unkeyed row at most once.
                        unkeyed.remove(at: index)
                        continue
                    }
                    // Neither suite establishes global recency. Retry after
                    // replay frees space rather than evicting either side.
                    guard available > 0 else {
                        onAuxiliaryOverflow()
                        return false
                    }
                    available -= 1
                }
                current.append(request)
                changed = true
            }
            guard changed else { return true }
            guard let data = try? JSONEncoder().encode(current) else { return false }
            result = data
        }
        destination.set(result, forKey: key)
        return destination.data(forKey: key) == result
    }

    private struct ReportIdentity: Hashable {
        let user: String
        let transaction: String
        // Match live queue deduplication: a restore or history report cannot
        // replace a payment for the same user and transaction.
        let operation: StoredRequest.Operation

        init?(_ request: StoredRequest) {
            guard let uid = request.purchaseUserId else { return nil }
            user = uid
            operation = request.operation
            guard let id = request.archivedTransactionId else { return nil }
            transaction = id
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
