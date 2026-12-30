//
//  LegacyPurchaseStateMigration.swift
//  Qonversion
//

import CryptoKit
import Foundation

/// Carries the previous SDK generation's purchase bookkeeping into this one.
///
/// Two keys, both of which change what this SDK does on its very first launch
/// after an upgrade:
///
///   * `com.qonversion.keys.purchases.options` — an `NSKeyedArchiver` archive
///     of `NSDictionary<NSString *, QONPurchaseOptions *>`, keyed by store
///     product id. That SDK removed an entry only after the purchase report
///     SUCCEEDED, so anything still there belongs to a transaction it never
///     finished — exactly the transactions this SDK's unfinished sweep
///     re-reports on this launch. Without the contextKeys and screenUid, they
///     are re-reported with no paywall attribution at all, and the revenue
///     silently detaches from the experiment that produced it.
///   * `isHistoricalDataSynced` — a plain bool. Hosts are documented to call
///     `syncHistoricalData()` on every start; that flag is what made the call a
///     no-op after the first success. Losing it re-sends the user's entire
///     purchase history to the backend once more.
///
/// Existing values win. Consume undecodable options, but keep each usable
/// source until its own replacement can be read back.
struct LegacyPurchaseStateMigration {

    /// What the run actually managed to carry over. Returned (and logged) so
    /// the outcome is observable rather than guessed at.
    struct Outcome: Equatable {
        var migratedAssociations: Int = 0
        var migratedHistoricalFlag: Bool = false
        var optionsDecodeFailed: Bool = false
    }

    private enum LegacyKeys: String {
        case purchaseOptions = "com.qonversion.keys.purchases.options"
        case historicalDataSynced = "isHistoricalDataSynced"
    }

    /// Owned by PurchaseAssociationsStorage and PurchasesManager; repeated here
    /// because they are file-private there. Changing one without the other
    /// breaks the migration silently, so both sides carry this note.
    private enum TargetKeys: String {
        case purchaseAssociations = "qonversion.keys.purchaseAssociations"
        case historicalDataSynced = "qonversion.keys.historicalDataSynced"
    }

    private let localStorage: LocalStorageInterface
    private let logger: LoggerWrapper
    private let legacyDefaults: UserDefaults?
    private let hostDefaults: UserDefaults?

    init(
        localStorage: LocalStorageInterface,
        logger: LoggerWrapper,
        legacyDefaults: UserDefaults? = UserDefaults(suiteName: LegacyDefaults.suiteName),
        hostDefaults: UserDefaults? = nil
    ) {
        self.localStorage = localStorage
        self.logger = logger
        self.legacyDefaults = legacyDefaults
        self.hostDefaults = hostDefaults
    }

    @discardableResult
    func run(apiKey: String? = nil) -> Outcome {
        let migration = LegacyDefaults.CacheMigration(host: hostDefaults, suite: legacyDefaults, apiKey: apiKey)
        var outcome = Outcome()
        do {
            try migration.consume(LegacyKeys.purchaseOptions.rawValue) { sources in
                try migratePurchaseOptions(from: sources, into: &outcome)
                return !outcome.optionsDecodeFailed
            }
        } catch {
            logger.warning("Failed to store the migrated purchase contexts: " + error.message)
        }

        do {
            try migration.consume(LegacyKeys.historicalDataSynced.rawValue) { sources in
                try migrateHistoricalDataFlag(from: sources, into: &outcome)
                return true
            }
        } catch {
            logger.warning("Failed to store the historical sync flag: " + error.message)
        }

        if outcome != Outcome() {
            logger.info("Migrated the previous SDK generation's purchase state: \(outcome.migratedAssociations) purchase contexts, historical sync flag \(outcome.migratedHistoricalFlag ? "carried over" : "absent").")
        }

        return outcome
    }

    // MARK: - Private

    private func migratePurchaseOptions(from sources: [UserDefaults], into outcome: inout Outcome) throws {
        let legacyKey = LegacyKeys.purchaseOptions.rawValue
        guard let (archived, _) = LegacyDefaults.archive(
            forKey: legacyKey, in: sources, as: [String: LegacyArchivedPurchaseOptions].self,
            classMappings: ["QONPurchaseOptions": LegacyArchivedPurchaseOptions.self]
        ) else {
            outcome.optionsDecodeFailed = true
            return
        }

        let key = TargetKeys.purchaseAssociations.rawValue
        var associations = try localStorage.object(forKey: key, dataType: [String: PurchaseAssociations].self) ?? [:]
        var migrated = 0
        for (storeProductId, options) in archived {
            // Never over an answer this SDK already has.
            guard associations[storeProductId] == nil else { continue }
            guard let association: PurchaseAssociations = options.associations() else { continue }

            associations[storeProductId] = association
            migrated += 1
        }
        guard migrated > 0 else { return }

        try LegacyDefaults.storeVerified(associations, forKey: key, in: localStorage)
        outcome.migratedAssociations = migrated
    }

    private func migrateHistoricalDataFlag(from sources: [UserDefaults], into outcome: inout Outcome) throws {
        let key = TargetKeys.historicalDataSynced.rawValue
        guard !localStorage.bool(forKey: key) else { return }
        guard LegacyDefaults.bool(forKey: LegacyKeys.historicalDataSynced.rawValue, in: sources) else { return }

        localStorage.set(bool: true, forKey: key)
        guard localStorage.bool(forKey: key) else { throw LegacyDefaults.UnverifiedWrite(key: key) }
        outcome.migratedHistoricalFlag = true
    }
}

// MARK: - Archived shapes

/// Key-compatible stand-in for the Objective-C `QONPurchaseOptions`: the archive
/// keys are the property names, so decoding through this reads the real
/// payload. Only ever used for reading (and, in tests, for writing fixtures in
/// the genuine legacy format).
final class LegacyArchivedPurchaseOptions: NSObject, NSCoding {

    let quantity: Int
    let contextKeys: [String]?
    let screenUid: String?

    init(quantity: Int, contextKeys: [String]?, screenUid: String?) {
        self.quantity = quantity
        self.contextKeys = contextKeys
        self.screenUid = screenUid
    }

    init?(coder: NSCoder) {
        quantity = coder.decodeInteger(forKey: "quantity")
        contextKeys = coder.decodeObject(forKey: "contextKeys") as? [String]
        screenUid = coder.decodeObject(forKey: "screenUid") as? String
    }

    func encode(with coder: NSCoder) {
        coder.encode(quantity, forKey: "quantity")
        coder.encode(contextKeys, forKey: "contextKeys")
        coder.encode(screenUid, forKey: "screenUid")
    }

    /// nil when the entry carries no association at all — quantity and promo
    /// offer are store-affecting options that the report does not take, so an
    /// entry without context or screen is nothing to migrate.
    func associations() -> PurchaseAssociations? {
        let keys: [String]? = (contextKeys?.isEmpty == false) ? contextKeys : nil
        guard keys != nil || screenUid != nil else { return nil }

        return PurchaseAssociations(contextKeys: keys, screenUid: screenUid)
    }
}

// MARK: - Shared legacy storage

/// The Objective-C SDK wrote every blob to BOTH its own suite and the
/// host-provided `customUserDefaults`, and read the custom one first. Every
/// migration therefore has to look in, and clean, both.
enum LegacyDefaults {

    static let suiteName = "qonversion.localstorage.main"
    static let userIdKey = "com.qonversion.keys.storedUserID"
    static let migrationCompleteKey = "qonversion.keys.legacyAccountMigrated"

    struct UnverifiedWrite: LocalizedError {
        let key: String
        var errorDescription: String? { "Could not verify the stored value for \(key)." }
    }

    static func storeVerified<Value: Codable>(_ value: Value, forKey key: String, in storage: LocalStorageInterface) throws {
        try storage.set(value, forKey: key)
        guard let stored = try storage.object(forKey: key, dataType: Value.self) else {
            throw UnverifiedWrite(key: key)
        }

        // Entitlement and PurchaseAssociations aren't Equatable. Compare their
        // complete cache representations at the SDK encoder's date precision.
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = .sortedKeys
        guard try encoder.encode(stored) == encoder.encode(value) else {
            throw UnverifiedWrite(key: key)
        }
    }

    /// The 6.x host defaults have priority. A mirror naming another account
    /// cannot fill in missing values for this one.
    static func matchingMirror(for hostUid: String?, suite: UserDefaults?) -> UserDefaults? {
        if let hostUid, !hostUid.isEmpty,
           let suiteUid = suite?.string(forKey: userIdKey), !suiteUid.isEmpty, suiteUid != hostUid {
            return nil
        }
        return suite
    }

    /// Account adoption is one-shot. Each failed cache group can retry only
    /// for the project and UID that owned it before UserService consumed the
    /// legacy identity. The logout destination may be a different UID.
    struct CacheMigration {
        private let host: UserDefaults?
        private let mirror: UserDefaults?
        private let apiKey: String?
        private let uid: String?
        private let completed: Bool

        init(host: UserDefaults?, suite: UserDefaults?, apiKey: String?) {
            self.host = host
            self.apiKey = apiKey
            // 6.x did not stamp its cache with a project. If the suite also
            // carries an explicit project, never use a conflicting mirror.
            let suite = suite.flatMap { defaults -> UserDefaults? in
                if let apiKey, let project = defaults.string(forKey: SDKStorageKeys.apiKey),
                   project != apiKey { return nil }
                return defaults
            }
            completed = host?.bool(forKey: migrationCompleteKey) == true
            let currentUid = host?.string(forKey: UserServiceStorageKeys.userIdKey.rawValue)
            if completed {
                uid = currentUid
                mirror = matchingMirror(for: currentUid, suite: suite)
            } else {
                let hostUid = host?.string(forKey: userIdKey)
                mirror = matchingMirror(for: hostUid ?? currentUid, suite: suite)
                uid = [hostUid, mirror?.string(forKey: userIdKey), currentUid].compactMap { $0 }.first { !$0.isEmpty }
            }
        }

        func consume(_ key: String, metadata: [String] = [], write: ([UserDefaults]) throws -> Bool) rethrows {
            let pendingKey = "qonversion.keys.legacyRetry." + key
            let keys = [key] + metadata
            let sources = readableSources(pendingKey: pendingKey, keys: keys)
            guard !sources.isEmpty else { return }
            if sources.contains(where: { $0.object(forKey: key) != nil }) {
                do {
                    let decoded = try write(sources)
                    // The only usable copy may be a temporarily unavailable
                    // mirror. Retire corrupt archives only after checking both.
                    if !decoded, completed, host?.dictionary(forKey: pendingKey)?["mirror"] != nil,
                       !sources.contains(where: { $0 === mirror }) { return }
                } catch {
                    if !completed { recordFailure(pendingKey: pendingKey, keys: keys, sources: sources) }
                    throw error
                }
            } else if completed {
                // Metadata alone cannot complete a retry.
                return
            }

            for key in keys { remove(key, from: sources) }
            if completed {
                if let mirror, sources.contains(where: { $0 === mirror }) {
                    mirror.removeObject(forKey: pendingKey)
                }
                host?.removeObject(forKey: pendingKey)
            }
        }

        private func readableSources(pendingKey: String, keys: [String]) -> [UserDefaults] {
            if !completed {
                // A failed mirror can outlive its legacy UID. A fresh host
                // must neither adopt that orphaned entry nor remove it.
                return [host, mirror].compactMap { $0 }.filter { $0.object(forKey: pendingKey) == nil }
            }

            guard let host, let apiKey, let uid,
                  let pending = host.dictionary(forKey: pendingKey) as? [String: String],
                  pending["project"] == apiKey, pending["uid"] == uid else { return [] }

            var sources: [UserDefaults] = []
            if let digest = pending["host"] {
                guard fingerprint(host, keys: keys) == digest else { return [] }
                sources.append(host)
            }
            if let digest = pending["mirror"], let mirror,
               mirror.string(forKey: pendingKey) == digest, fingerprint(mirror, keys: keys) == digest {
                sources.append(mirror)
            }
            return sources
        }

        private func recordFailure(pendingKey: String, keys: [String], sources: [UserDefaults]) {
            guard let host, sources.contains(where: { $0 === host }),
                  let apiKey, !apiKey.isEmpty, let uid else { return }
            var pending = ["project": apiKey, "uid": uid]
            pending["host"] = fingerprint(host, keys: keys)
            if let mirror, sources.contains(where: { $0 === mirror }),
               let digest = fingerprint(mirror, keys: keys) {
                pending["mirror"] = digest
                mirror.set(digest, forKey: pendingKey)
            }
            host.set(pending, forKey: pendingKey)
        }

        // Match the exact retained archive and metadata even if the shared
        // suite has since been repopulated without a UID.
        private func fingerprint(_ defaults: UserDefaults, keys: [String]) -> String? {
            let values = keys.map { defaults.object(forKey: $0) }
            guard values.contains(where: { $0 != nil }),
                  let data = try? PropertyListSerialization.data(fromPropertyList: values.map { $0 ?? "" }, format: .binary, options: 0)
            else { return nil }
            return Data(SHA256.hash(data: data)).base64EncodedString()
        }
    }

    /// Validate the root before choosing a copy. Only a decode failure can
    /// fall through to the mirror; a failed write must retry the same snapshot.
    static func archive<Value>(
        forKey key: String, in sources: [UserDefaults], as type: Value.Type,
        classMappings: [String: AnyClass] = [:], accepting: (Value) -> Bool = { _ in true }
    ) -> (Value, UserDefaults)? {
        for source in sources {
            guard let data = source.data(forKey: key),
                  let value = unarchivedRoot(from: data, classMappings: classMappings) as? Value,
                  accepting(value) else { continue }
            return (value, source)
        }

        return nil
    }

    static func double(forKey key: String, in sources: [UserDefaults]) -> Double {
        for source in sources {
            let value: Double = source.double(forKey: key)
            if value != 0 {
                return value
            }
        }

        return 0
    }

    static func bool(forKey key: String, in sources: [UserDefaults]) -> Bool {
        return sources.contains { $0.bool(forKey: key) }
    }

    static func remove(_ key: String, from sources: [UserDefaults]) {
        for source in sources {
            source.removeObject(forKey: key)
        }
    }

    /// `NSKeyedArchiver.archivedDataWithRootObject:` (which is what wrote these
    /// payloads) is the non-secure form, so secure coding has to be off and the
    /// root read by key.
    static func unarchivedRoot(from data: Data, classMappings: [String: AnyClass]) -> Any? {
        guard let unarchiver = try? NSKeyedUnarchiver(forReadingFrom: data) else { return nil }

        unarchiver.requiresSecureCoding = false
        for mapping in classMappings {
            // Bound explicitly: destructuring the pair infers AnyClass, which
            // the compiler warns about (and the house style asks for the
            // annotation anyway).
            let shimClass: AnyClass = mapping.value
            unarchiver.setClass(shimClass, forClassName: mapping.key)
        }

        let root: Any? = unarchiver.decodeObject(forKey: NSKeyedArchiveRootObjectKey)
        unarchiver.finishDecoding()

        return root
    }
}


/// Recover identifiers and attribution from 6.18's archives. The original
/// request, receipt, URL and credentials never leave the archive. Reports are
/// rebuilt from locally verified StoreKit history and use the normal v4 queue.
struct LegacyPurchaseReportMigration {
    static let keyed = "com.qonversion.keys.requests.stored.purchases"
    static let mixed = "storedRequests"

    private struct Purchase: Codable, Hashable {
        let transaction_id: String
        let original_transaction_id: String
        let product: String
        let context_keys: [String]?
        let screen_uid: String?

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            transaction_id = try fields.decode(String.self, forKey: .transaction_id)
            original_transaction_id = try fields.decode(String.self, forKey: .original_transaction_id)
            product = try fields.decode(String.self, forKey: .product)
            // A malformed attribution field must never discard a paid transaction.
            let keys = try? fields.decode([String].self, forKey: .context_keys).filter { !$0.isEmpty }
            context_keys = keys?.isEmpty == false ? keys : nil
            if let screen = try? fields.decode(String.self, forKey: .screen_uid),
               !screen.isEmpty, screen.utf8.count <= PurchasesService.maxScreenUidLength {
                screen_uid = screen
            } else {
                screen_uid = nil
            }
        }

        static func options(from copies: [Purchase]) -> Qonversion.PurchaseOptions? {
            // Different archives of the same transaction can omit attribution.
            // Keep each unambiguous field and never infer it from another SKU attempt.
            let keys = Set(copies.compactMap(\.context_keys))
            let screens = Set(copies.compactMap(\.screen_uid))
            let contextKeys = keys.count == 1 ? keys.first : nil
            let screenUid = screens.count == 1 ? screens.first : nil
            guard contextKeys != nil || screenUid != nil else { return nil }
            return .init(contextKeys: contextKeys, screenUid: screenUid)
        }
    }

    private struct Body: Decodable {
        let access_token: String
        let debug_mode: Bool
        let q_uid: String
        let client_uid: String
        let purchase: Purchase
    }

    let host: UserDefaults
    let mirror: UserDefaults?
    let apiKey: String
    let userId: String

    var originalUserId: String? = nil

    // A pre-identify payment still belongs to the install's original UID.
    // Never discover additional accounts by enumerating the archive.
    private var owners: [Self] {
        guard let originalUserId, !originalUserId.isEmpty, originalUserId != userId else { return [self] }
        return [self, Self(host: host, mirror: nil, apiKey: apiKey, userId: originalUserId)]
    }

    private var sources: [UserDefaults] {
        [host, LegacyDefaults.matchingMirror(for: userId, suite: mirror)].compactMap { $0 }
    }

    private var mixedPurchasesKey: String {
        "qonversion.keys.legacyMixedPurchases.\(apiKey.utf8.count).\(apiKey).\(userId)"
    }

    private var mixedPurchases: [Purchase] {
        guard let data = host.data(forKey: mixedPurchasesKey) else { return [] }
        return (try? JSONDecoder().decode([Purchase].self, from: data)) ?? []
    }

    // One bounded marker for the one-shot account transfer. Only exact
    // snapshots can retry, without reopening profile or access migration.
    private static let retryKey = "qonversion.keys.legacyArchiveRetry"

    private func digest(_ data: Data) -> String {
        Data(SHA256.hash(data: data)).base64EncodedString()
    }

    func recordFailure(keyed: Data?, mixed: Data? = nil) {
        var pending = ["project": apiKey, "uid": userId]
        pending["original"] = originalUserId ?? ""
        pending[Self.keyed] = keyed.map(digest)
        pending[Self.mixed] = mixed.map(digest)
        host.set(pending, forKey: Self.retryKey)
    }

    func resumeArchives(from source: UserDefaults) {
        guard var pending = host.dictionary(forKey: Self.retryKey) as? [String: String],
              pending["project"] == apiKey, pending["uid"] == userId,
              pending["original"] == nil || pending["original"] == (originalUserId ?? "") else { return }
        func verified(_ key: String) -> Data? {
            guard let expected = pending[key], let data = source.data(forKey: key),
                  digest(data) == expected else { return nil }
            return data
        }
        let mixed = verified(Self.mixed)
        let keyed = verified(Self.keyed)
        guard mixed != nil || keyed != nil, preservePurchases(mixed: mixed, keyed: keyed) else { return }
        if mixed != nil { pending[Self.mixed] = nil }
        if keyed != nil { pending[Self.keyed] = nil }
        if pending[Self.mixed] == nil && pending[Self.keyed] == nil {
            host.removeObject(forKey: Self.retryKey)
        } else {
            host.set(pending, forKey: Self.retryKey)
        }
    }

    // A finished consumable may only appear after the host enables history.
    // Retain only identifiers and attribution, never the requests or credentials.
    func preservePurchases(mixed: Data?, keyed: Data? = nil) -> Bool {
        owners.allSatisfy { $0.preserveOwnerPurchases(mixed: mixed, keyed: keyed) }
    }

    private func preserveOwnerPurchases(mixed: Data?, keyed: Data?) -> Bool {
        let matches = purchases(mixed: mixed, keyed: keyed)
        guard !matches.isEmpty else { return true }
        let purchases = Set(mixedPurchases + matches)
        guard let data = try? JSONEncoder().encode(purchases) else { return false }
        host.set(data, forKey: mixedPurchasesKey)
        return Set(mixedPurchases) == purchases
    }

    var hasArchives: Bool {
        host.data(forKey: sharedKey) != nil || owners.contains { host.data(forKey: $0.mixedPurchasesKey) != nil }
            || sources.contains { $0.data(forKey: Self.keyed) != nil || $0.data(forKey: Self.mixed) != nil }
    }

    // Scoped independently of the current user's caches. A logout, a return
    // to the original account or a mirrored archive must not re-import a row.
    private func stagedKey(for userId: String) -> String {
        "qonversion.keys.legacyPurchaseReports.\(apiKey.utf8.count).\(apiKey).\(userId)"
    }

    struct PendingPayment {
        let userId: String
        let originalId: String
        let product: String
        let options: Qonversion.PurchaseOptions?
        let stagedKey: String

        func matches(_ transaction: Qonversion.Transaction) -> Bool {
            transaction.revocationDate == nil && transaction.jws?.isEmpty == false
                && transaction.originalId == originalId && transaction.productId == product
        }
    }

    typealias Payments = [String: [PendingPayment]]

    // Keep only validated purchase fields scoped to this project and install.
    // StoreKit history may first arrive after the active account has changed.
    private var sharedKey: String {
        let original = originalUserId.flatMap { $0.isEmpty ? nil : $0 } ?? userId
        return "qonversion.keys.legacySharedPurchases.\(apiKey.utf8.count).\(apiKey).\(original)"
    }

    private typealias SharedRows = [String: [String: [Purchase]]]

    func pendingPayments(queuedPayments: [StoredRequest] = [], access: TransactionAccess? = nil, gate: TransactionReportsGate? = nil) -> Payments {
        guard !apiKey.isEmpty, !userId.isEmpty else { return [:] }
        let archives = sources
        let cachedRows = host.data(forKey: sharedKey).flatMap { try? JSONDecoder().decode(SharedRows.self, from: $0) } ?? [:]
        let previousPairs = cachedRows.filter { $0.value.count == 2 }
        var rowsByID = previousPairs
        for owner in owners {
            let rows = owner.mixedPurchases + archives.flatMap { owner.purchases(in: $0) }
            for (id, matches) in Dictionary(grouping: rows, by: \.transaction_id) where previousPairs[id] == nil {
                guard let first = matches.first,
                      matches.allSatisfy({ $0.original_transaction_id == first.original_transaction_id && $0.product == first.product })
                else { continue }
                rowsByID[id, default: [:]][owner.userId] = matches
            }
        }
        // An account change can hide a single row. Do not let the saved
        // fallback hide a valid pair when a second archive becomes readable.
        for (id, rows) in cachedRows where rows.count == 1 && rowsByID[id]?.count != 2 {
            guard let (uid, saved) = rows.first, let prior = saved.first else { continue }
            let fresh = rowsByID[id]?[uid] ?? []
            guard fresh.allSatisfy({ $0.product == prior.product && $0.original_transaction_id == prior.original_transaction_id }) else {
                rowsByID[id] = nil
                continue
            }
            // A recovered copy for this buyer can carry previously missing context.
            rowsByID[id, default: [:]][uid] = fresh + saved.filter { !fresh.contains($0) }
        }
        let state = access?.snapshot()
        var pending: Payments = [:]
        var handled: [String: Set<String>] = [:]
        for (id, rows) in rowsByID {
            for (uid, matches) in rows {
                guard let first = matches.first, first.transaction_id == id else { continue }
                if previousPairs[id] == nil && rows.count > 1 && state?.excludes(id, userId: uid) == true { continue }
                let key = stagedKey(for: uid)
                if handled[uid] == nil { handled[uid] = Set(host.stringArray(forKey: key) ?? []) }
                pending[id, default: []].append(PendingPayment(
                    userId: uid, originalId: first.original_transaction_id, product: first.product,
                    options: Purchase.options(from: matches), stagedKey: key
                ))
            }
        }
        let pairs = rowsByID.filter { id, _ in
            guard let candidates = pending[id], candidates.count == 2 else { return false }
            return candidates[0].originalId == candidates[1].originalId && candidates[0].product == candidates[1].product
        }
        gate?.registerSharedPayments(pending.filter { pairs[$0.key] != nil })

        // Record queued payments before waiting for StoreKit. Keep both candidates
        // until both are staged so a restart never promotes the last one to owner.
        let previous = handled
        for request in queuedPayments where request.operation == .payment {
            guard let id = request.archivedTransactionId, let uid = request.purchaseUserId, let candidates = pending[id] else { continue }
            for candidate in candidates where candidates.count == 1 || candidate.userId == uid {
                handled[candidate.userId]?.insert(id)
            }
        }
        for (uid, ids) in handled where ids != previous[uid] {
            host.set(ids.sorted(), forKey: stagedKey(for: uid))
        }
        let outstanding = pending.filter { id, candidates in
            candidates.contains { handled[$0.userId]?.contains(id) == false }
        }
        // A single identified owner may no longer be active by the time
        // StoreKit returns the proof. Only pairs get shared-report semantics.
        let retained = rowsByID.filter { id, rows in
            pairs[id] != nil || (rows.count == 1 && outstanding[id] != nil)
        }
        if retained != cachedRows {
            if retained.isEmpty {
                host.removeObject(forKey: sharedKey)
            } else if let data = try? JSONEncoder().encode(retained) {
                host.set(data, forKey: sharedKey)
            }
        }
        return outstanding
    }

    @discardableResult
    func stage(store: StoreKitFacadeInterface, service: PurchasesServiceInterface, queue: RequestsStorageInterface,
               access: TransactionAccess, gate: TransactionReportsGate, prepared: Payments? = nil,
               alreadyHandled: (String, String) -> Bool = { _, _ in false }) async -> [String: Set<String>] {
        let pending = prepared ?? pendingPayments(access: access, gate: gate)
        guard !pending.isEmpty, let history = try? await store.historicalData().verified else { return [:] }

        var staged: [String: Set<String>] = [:]
        for payment in pending.values.joined() where staged[payment.userId] == nil {
            staged[payment.userId] = Set(host.stringArray(forKey: payment.stagedKey) ?? [])
        }
        var added: [String: Set<String>] = [:]
        for transaction in history {
            guard let id = transaction.id, let candidates = pending[id] else { continue }
            let matches = candidates.filter { $0.matches(transaction) }
            // 6.18 reported each archived UID. Two matching proofs do not tell
            // us which account owns the purchase. Let the server decide.
            let reportOnly = matches.count > 1
            for payment in matches where staged[payment.userId]?.contains(id) == false {
                let userId = payment.userId
                // A concurrent restore, listener or launch sweep can decide the
                // next entry while this loop is staging the previous one.
                let state = access.snapshot()
                if reportOnly ? state.blocksReport(id, userId: userId) : state.excludes(id, userId: userId) { continue }

                // Replay or the unfinished sweep may have delivered the purchase
                // while history was suspended. A live failure may have queued it.
                // The queue may now hold another owner's older payment with
                // the transaction ID only in its exact endpoint-based dedup key.
                let hasPayment = queue.fetchRequests().contains {
                    $0.operation == .payment && $0.archivedTransactionId == id && (!reportOnly || $0.purchaseUserId == userId)
                }
                if !alreadyHandled(userId, id) && !hasPayment {
                    var queued = false
                    let accepted = gate.acceptedDuringTransfer(id, userId: userId) {
                        service.enqueueForUserCreation(transaction, userId: userId, options: payment.options,
                                                       trigger: .handleStoreKit2Transactions, legacyReportOnly: reportOnly)
                        queued = queue.fetchRequests().contains {
                            $0.operation == .payment && $0.transactionId == id && $0.purchaseUserId == userId
                        }
                    }
                    guard queued || accepted else { continue }
                    if queued { added[id, default: []].insert(userId) }
                }
                staged[userId]?.insert(id)
                host.set(staged[userId]?.sorted(), forKey: payment.stagedKey)
            }
        }
        return added
    }

    private func purchases(in source: UserDefaults) -> [Purchase] {
        purchases(mixed: source.data(forKey: Self.mixed), keyed: source.data(forKey: Self.keyed))
    }

    private func purchases(mixed: Data?, keyed: Data?) -> [Purchase] {
        var purchases: [Purchase] = []
        if let requests = archive(keyed) as? [String: NSURLRequest] {
            for (id, request) in requests {
                if let purchase = purchase(in: request), purchase.transaction_id == id {
                    purchases.append(purchase)
                }
            }
        }
        if let requests = archive(mixed) as? [NSURLRequest] {
            purchases.append(contentsOf: requests.compactMap { purchase(in: $0) })
        }
        return purchases
    }

    private func purchase(in request: NSURLRequest) -> Purchase? {
        guard request.httpMethod == "POST", request.url?.path == "/v1/user/purchase",
              let data = request.httpBody, let body = try? JSONDecoder().decode(Body.self, from: data),
              body.q_uid == userId, body.client_uid == userId, !body.access_token.isEmpty,
              !body.purchase.transaction_id.isEmpty, !body.purchase.original_transaction_id.isEmpty,
              !body.purchase.product.isEmpty else { return nil }

        // 6.18 stored the unprefixed key in the body. The project actually
        // used for authorization has a test_ prefix when debug mode is on.
        let effectiveKey = body.debug_mode ? "test_" + body.access_token : body.access_token
        guard effectiveKey == apiKey, request.value(forHTTPHeaderField: "Authorization") == "Bearer " + apiKey else { return nil }
        return body.purchase
    }

    private func archive(_ outer: Data?) -> Any? {
        // QNUserDefaultsStorage wrapped QNAPIClient's archived collection in
        // a second keyed archive. Restrict decoding to Foundation types.
        guard let outer,
              let inner = try? NSKeyedUnarchiver.unarchivedObject(ofClass: NSData.self, from: outer) else { return nil }
        // Foundation cannot decode the archived NSURLRequest with secure
        // coding enabled on all supported versions. Validate the complete
        // archive class table before decoding 6.18's non-secure format.
        let allowed: Set<String> = [
            "NSObject", "NSArray", "NSMutableArray", "NSDictionary", "NSMutableDictionary",
            "NSURLRequest", "NSMutableURLRequest", "NSURL", "NSString", "NSMutableString",
            "NSData", "NSMutableData", "NSNumber", "NSValue"
        ]
        guard let plist = try? PropertyListSerialization.propertyList(from: inner as Data, format: nil) as? [String: Any],
              let objects = plist["$objects"] as? [Any] else { return nil }
        for case let object as [String: Any] in objects where object["$classname"] != nil {
            guard let name = object["$classname"] as? String, allowed.contains(name),
                  let classes = object["$classes"] as? [String], classes.allSatisfy(allowed.contains) else { return nil }
        }
        return LegacyDefaults.unarchivedRoot(from: inner as Data, classMappings: [:])
    }
}
