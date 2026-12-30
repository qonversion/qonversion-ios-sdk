//
//  EntitlementsManager.swift
//  Qonversion
//

import Foundation

fileprivate enum Constants: String {
    case entitlementsKey = "qonversion.keys.entitlements"
    case entitlementsTimestampKey = "qonversion.keys.entitlementsTimestamp"
    // When the backend last answered. The local fallback must NOT touch this
    // key, or a permanently failing backend keeps a lapsed user premium forever.
    case backendTimestampKey = "qonversion.keys.entitlementsBackendTimestamp"
}

// @unchecked: the generation counter is lock-guarded, every dependency is thread-safe.
final class EntitlementsManager: EntitlementsManagerInterface, @unchecked Sendable {

    private let lock = NSLock()
    private var transactionAccess: TransactionAccess { TransactionAccess(localStorage: localStorage) }

    /// Invalidates reads started before a user switch or a change in purchases.
    fileprivate struct Generation: Equatable {
        var user = 0
        var purchases = 0
    }

    private var cacheGeneration = Generation()

    /// The resolution in flight, joined by every concurrent caller: N gating
    /// checks must cost one request.
    private var _resolutionTask: Task<ResolvedEntitlements, Error>?

    /// Owner of the resolution slot, so a run that ends after the slot changed
    /// hands releases nothing. Monotonic, issued under `lock`.
    private var resolutionTicket: UInt64 = 0

    /// How long a BACKEND answer is served without asking again (ObjC parity:
    /// QNUtils.m:18, QNProductCenterManager.m:594).
    static var freshCacheLifetime: TimeInterval { 300 }

    private let entitlementsService: EntitlementsServiceInterface
    private let storeKitFacade: StoreKitFacadeInterface
    private let productsDataSource: ProductsDataSource
    private let userManager: UserManagerInterface
    private let userIdProvider: UserIdProvider
    private let localStorage: LocalStorageInterface
    private let cacheLifetimeSeconds: TimeInterval
    private let logger: LoggerWrapper

    init(
        entitlementsService: EntitlementsServiceInterface,
        storeKitFacade: StoreKitFacadeInterface,
        productsDataSource: ProductsDataSource,
        userManager: UserManagerInterface,
        userIdProvider: UserIdProvider,
        localStorage: LocalStorageInterface,
        cacheLifetime: TimeInterval,
        logger: LoggerWrapper
    ) {
        self.entitlementsService = entitlementsService
        self.storeKitFacade = storeKitFacade
        self.productsDataSource = productsDataSource
        self.userManager = userManager
        self.userIdProvider = userIdProvider
        self.localStorage = localStorage
        self.cacheLifetimeSeconds = cacheLifetime
        self.logger = logger
    }

    func localFallbackEntitlements(for transactions: [Qonversion.Transaction]) async -> [String: Qonversion.Entitlement] {
        let generation = currentGeneration()
        return await fallback(for: transactions, user: generation.user)?.grants ?? [:]
    }

    func storeEntitlements(for transactions: [Qonversion.Transaction]) async -> [String: Qonversion.Entitlement] {
        let context = await localCalculationContext(for: transactions, includeCachedRevocations: false)
        return storeEntitlements(for: transactions, products: productsDataSource.cachedProducts(), context: context)
    }

    func entitlements() async throws -> [String: Qonversion.Entitlement] {
        return try await resolvedEntitlements().entitlements
    }

    func invalidateFreshBackendCache() {
        lock.lock()
        defer { lock.unlock() }

        // Even a first GET with no cached timestamp can predate the payment.
        cacheGeneration.purchases += 1
        _resolutionTask = nil

        let backendTimestamp: TimeInterval = localStorage.double(forKey: Constants.backendTimestampKey.rawValue)
        guard backendTimestamp > 0 else { return }

        // Expired, not removed: the cache LIFETIME is measured from this same
        // key, and handing that clock to the local fallback — which refreshes
        // its own timestamp on every failure — would keep a lapsed user premium.
        let expired: TimeInterval = Date().timeIntervalSince1970 - Self.freshCacheLifetime - 1
        guard expired < backendTimestamp else { return }

        localStorage.set(double: expired, forKey: Constants.backendTimestampKey.rawValue)
    }

    private struct StaleResponse: Error {}

    func resolvedEntitlements() async throws -> ResolvedEntitlements {
        let initialUser = currentGeneration().user
        while true {
            if let fresh = freshBackendEntitlements() {
                return ResolvedEntitlements(entitlements: servable(fresh), source: .backend)
            }
            do {
                return try await joinedResolutionTask().value
            } catch is StaleResponse {
                // A batch can invalidate multiple GETs in a row. Join the latest
                // request without counting each payment as an account switch.
                guard currentGeneration().user - initialUser <= 1, !Task.isCancelled else {
                    throw QonversionError(type: .entitlementsLoadingFailed)
                }
            }
        }
    }
}

// A GET supersedes earlier ownership evidence for this user's server grants
// only. It never transfers the underlying purchase or authorizes a local grant.
private struct BackendGrantContext: Codable {
    let userId: String
    let confirmation: Int
}

private struct LocalGrantSource {
    let id: String
    let originalId: String?
}

// MARK: - Private resolution

extension EntitlementsManager {

    func joinedResolutionTask() -> Task<ResolvedEntitlements, Error> {
        lock.lock()
        defer { lock.unlock() }

        if let inFlight: Task<ResolvedEntitlements, Error> = _resolutionTask {
            return inFlight
        }

        // The run releases the slot itself, and by ticket: userDidChange()
        // empties the slot out of band, so a run must never evict its successor.
        resolutionTicket += 1
        let ticket: UInt64 = resolutionTicket
        let generation = cacheGeneration
        let task = Task { [weak self] () throws -> ResolvedEntitlements in
            guard let self else { throw QonversionError(type: .entitlementsLoadingFailed) }
            defer { self.clearResolutionTask(ticket: ticket) }

            return try await self.resolve(generation: generation)
        }
        // Written under the lock this call still holds, so a run reaching its
        // defer immediately waits for it.
        _resolutionTask = task

        return task
    }

}

private extension EntitlementsManager {

    func clearResolutionTask(ticket: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        guard resolutionTicket == ticket else { return }

        _resolutionTask = nil
    }

    func resolve(generation: Generation) async throws -> ResolvedEntitlements {
        let list: [Qonversion.Entitlement]
        let backend: BackendGrantContext
        do {
            _ = try await userManager.obtainUser()

            // A confirmation during the request must still invalidate its cache.
            backend = BackendGrantContext(userId: userIdProvider.getUserId(), confirmation: transactionAccess.snapshot().latestConfirmation)
            list = try await entitlementsService.entitlements(userId: backend.userId)
        } catch {
            let current = currentGeneration()
            if generation != current, generation.user == current.user,
               let fresh = freshBackendEntitlements() {
                return ResolvedEntitlements(entitlements: servable(fresh), source: .backend)
            }
            // Recover from a failed GET even if purchases changed while it was
            // pending. A switch of account still invalidates the entire result.
            guard let result = await fallback(for: nil, user: generation.user),
                  !result.grants.isEmpty || result.allExcluded else { throw error }
            return ResolvedEntitlements(entitlements: result.grants, source: .localCalculation)
        }

        let entitlements = Dictionary(list.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        guard persist(entitlements, ifGenerationIs: generation, backend: entitlements.mapValues { _ in backend }, isBackendAnswer: true) else {
            throw StaleResponse()
        }

        // Served exactly as it arrived: the backend owns `active`, and
        // re-judging its answer by the device clock loses access whenever
        // that clock runs ahead. ObjC parity: the expiry check decides
        // whether to REFETCH (QNProductCenterManager.m:597-605), it never
        // filters the answer itself.
        return ResolvedEntitlements(entitlements: entitlements, source: .backend)
    }

    func fallback(for purchase: [Qonversion.Transaction]?, user: Int) async -> (grants: [String: Qonversion.Entitlement], allExcluded: Bool)? {
        while true {
            let generation = currentGeneration()
            guard generation.user == user else { return nil }
            let transactions: [Qonversion.Transaction]
            if let purchase {
                transactions = purchase
            } else {
                transactions = await storeKitFacade.currentEntitlements()
            }
            let context = await localCalculationContext(for: transactions)
            if let result = localFallbackEntitlements(for: transactions, context: context, generation: generation) {
                return result
            }
            // Only a new purchase revision requires another StoreKit snapshot.
            guard currentGeneration() != generation, !Task.isCancelled else { return nil }
        }
    }

    /// The cached backend answer, excluding contradicted grants. nil when
    /// there is none, when it is stale, or when it holds an entitlement active
    /// past its own expiration (ObjC parity: QNProductCenterManager.m:597-605).
    func freshBackendEntitlements() -> [String: Qonversion.Entitlement]? {
        lock.lock()
        defer { lock.unlock() }

        let backendTimestamp: TimeInterval = normalizedTimestamp(forKey: Constants.backendTimestampKey.rawValue)
        guard backendTimestamp > 0, Date().timeIntervalSince1970 - backendTimestamp <= Self.freshCacheLifetime else { return nil }

        guard let (stored, sources, backend) = storedEntitlements() else { return nil }

        let now = Date()
        let holdsAnExpiredGrant: Bool = stored.values.contains { entitlement in
            guard entitlement.active, let expirationDate: Date = entitlement.expirationDate else { return false }

            return expirationDate < now
        }
        guard !holdsAnExpiredGrant else { return nil }

        let access = transactionAccess.snapshot()
        let userId = userIdProvider.getUserId()
        return stored.filter { access.allows($0.value, localSources: sources, userId: userId, backend: backend[$0.key], fresh: true) }
    }
}

// MARK: - UserChangedObserver

extension EntitlementsManager: UserChangedObserver {

    func userDidChange() {
        // The bump and the wipe are one step: a persist slipping in between
        // would write the previous user's entitlements right back.
        lock.lock()
        defer { lock.unlock() }

        cacheGeneration.user += 1
        transactionAccess.userDidChange()
        // The resolution in flight belongs to the previous user: the next
        // caller must start its own. The ticket is deliberately left alone —
        // only the next caller taking the slot over revokes the run's claim.
        _resolutionTask = nil
        localStorage.removeObject(forKey: Constants.entitlementsKey.rawValue)
        localStorage.removeObject(forKey: TransactionAccess.localGrantsKey)
        localStorage.removeObject(forKey: Constants.entitlementsTimestampKey.rawValue)
        localStorage.removeObject(forKey: Constants.backendTimestampKey.rawValue)
    }
}

// MARK: - Private

private extension EntitlementsManager {

    func currentGeneration() -> Generation {
        lock.lock()
        defer { lock.unlock() }
        return cacheGeneration
    }

    /// Everything the local calculation needs besides the transactions: the
    /// mapping without which it grants nothing, what the store reports as
    /// refunded, and which subscriptions it still serves through a billing
    /// grace period.
    struct LocalCalculationContext {
        let mapping: [String: [String]]
        let gracePeriodExpirations: [String: Date]
        let revokedTransactions: [Qonversion.Transaction]
    }

    func localCalculationContext(for transactions: [Qonversion.Transaction], includeCachedRevocations: Bool = true) async -> LocalCalculationContext {
        // Loaded on demand: a launch that failed to fetch the mapping (or never
        // tried, as Analytics mode used to) must not leave the offline
        // calculation dead for the rest of the session.
        let mapping: [String: [String]] = await productsDataSource.productPermissions()

        let now = Date()
        let lapsedStoreIds: [String] = transactions.compactMap { transaction in
            guard let expiration: Date = transaction.expirationDate, expiration <= now else { return nil }

            return transaction.productId
        }
        // Asked only about subscriptions whose paid period is already over —
        // for anything else the grace period cannot change the outcome.
        let gracePeriodExpirations: [String: Date] = lapsedStoreIds.isEmpty ? [:] : await storeKitFacade.gracePeriodExpirations(for: lapsedStoreIds)

        // A refund can only contradict an entitlement that was persisted before
        // it; with an empty cache there is nothing to correct.
        let hasCachedEntitlements: Bool = includeCachedRevocations && storedEntitlements()?.grants.isEmpty == false
        let revokedTransactions: [Qonversion.Transaction] = hasCachedEntitlements ? await storeKitFacade.revokedTransactions() : []

        return LocalCalculationContext(
            mapping: mapping,
            gracePeriodExpirations: gracePeriodExpirations,
            revokedTransactions: revokedTransactions
        )
    }

    func storeEntitlements(
        for transactions: [Qonversion.Transaction],
        products: [Qonversion.Product],
        context: LocalCalculationContext
    ) -> [String: Qonversion.Entitlement] {
        return EntitlementsCalculator.calculate(
            transactions: transactions,
            products: products,
            mapping: context.mapping,
            gracePeriodExpirations: context.gracePeriodExpirations
        )
    }

    /// Returns nil if the session changed or ongoing ownership updates
    /// prevent committing a consistent result.
    func localFallbackEntitlements(
        for transactions: [Qonversion.Transaction],
        context: LocalCalculationContext,
        generation: Generation,
        retryOnAccessChange: Bool = true
    ) -> (grants: [String: Qonversion.Entitlement], allExcluded: Bool)? {
        let products = productsDataSource.cachedProducts()
        let access = transactionAccess.snapshot()
        let userId = userIdProvider.getUserId()
        var allowed: [Qonversion.Transaction] = []
        var allExcluded = !transactions.isEmpty
        for transaction in transactions {
            let decision = access.decision(for: transaction, userId: userId)
            if decision == .allowed { allowed.append(transaction) }
            if decision != .excluded { allExcluded = false }
        }
        // The calculator returns the winning transaction ID per permission.
        // Keep its subscription chain so a later transfer of the original
        // purchase also governs cached renewals, even without StoreKit data.
        var originals: [String: String] = [:]
        for transaction in transactions {
            if let id = transaction.id, let original = transaction.originalId, id != original {
                originals[id] = original
            }
        }
        var calculatedSources: [String: LocalGrantSource] = [:]
        let calculated = EntitlementsCalculator.calculate(
            transactions: allowed, products: products, mapping: context.mapping,
            gracePeriodExpirations: context.gracePeriodExpirations
        ) { permission, transactionId in
            calculatedSources[permission] = transactionId.map { LocalGrantSource(id: $0, originalId: originals[$0]) }
        }
        // The local calculation cannot express a refund — it just stops
        // producing the entitlement — so a copy persisted before the refund
        // would survive the merge and keep a refunded user premium offline.
        let revokedIds: Set<String> = EntitlementsCalculator.revokedEntitlementIds(
            revokedTransactions: context.revokedTransactions,
            products: products,
            mapping: context.mapping
        )
        let (cached, storedSources, backend) = storedEntitlements() ?? ([:], nil, [:])
        // Older caches only carry the renewal ID. Recover the chain when
        // verified StoreKit history is available, before filtering the grant.
        let cachedSources = storedSources?.mapValues { source in
            LocalGrantSource(id: source.id, originalId: source.originalId ?? originals[source.id])
        }
        let productsByStoreId = Dictionary(grouping: products, by: \.storeId)
        let uncontradicted = cached.filter { id, grant in
            // A permission may also be granted by Stripe, Play or a manual grant.
            // A historical Apple refund has no authority over those sources.
            guard grant.source == .appStore || grant.source == .unknown else { return true }
            let provenance = backend[id]
            guard !revokedIds.contains(id),
                  access.allows(grant, localSources: cachedSources, userId: userId, backend: provenance) else { return false }
            guard cachedSources?[id] == nil, grant.transactions.isEmpty else { return true }
            // Without transaction IDs only a contradiction for the matching
            // product (or its permission on older caches) is relevant.
            return !transactions.contains { transaction in
                guard access.excludesCached(transaction.id, originalId: transaction.originalId,
                                            userId: userId, backend: provenance) else { return false }
                return (productsByStoreId[transaction.productId] ?? []).contains { product in
                    if let productId = grant.productId { return product.qonversionId == productId }
                    return context.mapping[product.qonversionId]?.contains(id) == true
                }
            }
        }

        // Persisted UNFILTERED: the expiry filter decides what is served, never
        // what is kept, or entitlements the SDK cannot regenerate locally
        // (stripe, manual) would be lost the first time the backend is down.
        // A re-purchase comes back through `calculated`, which merges on top.
        // Preserve the transaction ID only while this particular local grant
        // wins the merge. It must not be attributed to an independent grant.
        var retained = backend.filter { uncontradicted[$0.key] != nil }
        var sources = (cachedSources ?? [:]).filter { uncontradicted[$0.key] != nil }
        let merged = EntitlementsCalculator.merge(calculated, into: uncontradicted) { id in
            retained[id] = nil
            sources[id] = calculatedSources[id]
        }
        guard persist(merged, ifGenerationIs: generation, backend: retained, isBackendAnswer: false, localSources: sources, expectedAccess: access) else {
            // A refusal or transfer can arrive on the same account. Reuse the
            // StoreKit context and recompute once, keeping independent grants.
            guard retryOnAccessChange, currentGeneration() == generation else { return nil }
            return localFallbackEntitlements(for: transactions, context: context, generation: generation, retryOnAccessChange: false)
        }

        return (servable(merged), allExcluded)
    }

    /// Keep the dictionary readable as [String: Entitlement] by migration code.
    /// An explicit null means this grant has no local transaction. Only older
    /// caches omit the field and need the separate Swift index, if present.
    struct CachedGrant: Codable {
        private enum CodingKeys: String, CodingKey {
            case localTransactionId = "sdk_local_transaction_id"
            case localOriginalId = "sdk_local_original_transaction_id"
            case backend = "sdk_backend_grant_context"
        }

        let grant: Qonversion.Entitlement
        let backend: BackendGrantContext?
        let source: LocalGrantSource?
        let isLegacy: Bool

        init(grant: Qonversion.Entitlement, source: LocalGrantSource?, backend: BackendGrantContext?) {
            self.backend = backend
            self.grant = grant
            self.source = source
            isLegacy = false
        }

        init(from decoder: Decoder) throws {
            grant = try Qonversion.Entitlement(from: decoder)
            let container = try decoder.container(keyedBy: CodingKeys.self)
            isLegacy = !container.contains(.localTransactionId)
            backend = try container.decodeIfPresent(BackendGrantContext.self, forKey: .backend)
            let originalId = try container.decodeIfPresent(String.self, forKey: .localOriginalId)
            source = try container.decodeIfPresent(String.self, forKey: .localTransactionId).map {
                LocalGrantSource(id: $0, originalId: originalId)
            }
        }

        func encode(to encoder: Encoder) throws {
            try grant.encode(to: encoder)
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encodeIfPresent(backend, forKey: .backend)
            try container.encode(source?.id, forKey: .localTransactionId)
            try container.encodeIfPresent(source?.originalId, forKey: .localOriginalId)
        }
    }

    /// The persisted entitlements, as they were written. Honors the configured
    /// cache lifetime — past it there is nothing to serve at all.
    func storedEntitlements() -> (grants: [String: Qonversion.Entitlement], sources: [String: LocalGrantSource]?, backend: [String: BackendGrantContext])? {
        guard let cached = try? localStorage.object(forKey: Constants.entitlementsKey.rawValue, dataType: [String: CachedGrant].self) else {
            return nil
        }

        // The lifetime runs from the last backend answer; an install that never
        // had one falls back to the write timestamp.
        let backendTimestamp: TimeInterval = normalizedTimestamp(forKey: Constants.backendTimestampKey.rawValue)
        let timestamp: TimeInterval = backendTimestamp > 0 ? backendTimestamp : normalizedTimestamp(forKey: Constants.entitlementsTimestampKey.rawValue)
        guard timestamp > 0, Date().timeIntervalSince1970 - timestamp <= cacheLifetimeSeconds else {
            return nil
        }

        let backend = cached.compactMapValues(\.backend)
        let userId = userIdProvider.getUserId()
        guard backend.values.allSatisfy({ $0.userId == userId }) else { return nil }
        let grants = cached.mapValues(\.grant)
        if cached.values.allSatisfy(\.isLegacy) {
            return (grants, transactionAccess.localGrantSources()?.mapValues {
                LocalGrantSource(id: $0, originalId: nil)
            }, [:])
        }
        // A mixed snapshot cannot reliably attribute App Store grants.
        guard !cached.values.contains(where: \.isLegacy) else { return (grants, nil, [:]) }
        return (grants, cached.compactMapValues(\.source), backend)
    }

    /// A stored timestamp, with one from the FUTURE rewritten to just outside
    /// the fresh window. The local clock is the only source of these values, so
    /// a future one means it was rolled forward and back — and both age checks
    /// read it as "written moments ago" forever.
    func normalizedTimestamp(forKey key: String) -> TimeInterval {
        let stored: TimeInterval = localStorage.double(forKey: key)
        let now: TimeInterval = Date().timeIntervalSince1970
        guard stored > now else { return stored }

        // Expired rather than removed, exactly as invalidateFreshBackendCache
        // does it: the cached entitlements stay usable offline, they just stop
        // counting as fresh.
        let expired: TimeInterval = now - Self.freshCacheLifetime - 1
        localStorage.set(double: expired, forKey: key)

        return expired
    }

    /// Drops entries claiming active past their own expiration. Applied to
    /// CACHED data on the way out only — never to what the backend just
    /// answered, and never to what is persisted; see localFallbackEntitlements.
    func servable(_ entitlements: [String: Qonversion.Entitlement]) -> [String: Qonversion.Entitlement] {
        let now = Date()

        return entitlements.filter { _, entitlement in
            guard entitlement.active, let expirationDate: Date = entitlement.expirationDate else { return true }

            return expirationDate >= now
        }
    }

    /// Check the session and, for local grants, the ownership used in the
    /// calculation. Neither can change between the check and the cache write.
    @discardableResult
    func persist(_ entitlements: [String: Qonversion.Entitlement], ifGenerationIs generation: Generation, backend: [String: BackendGrantContext], isBackendAnswer: Bool, localSources: [String: LocalGrantSource] = [:], expectedAccess: TransactionAccess.State? = nil) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard generation == cacheGeneration else { return false }
        if let expectedAccess {
            return transactionAccess.withUnchangedState(expectedAccess) {
                writeEntitlements(entitlements, backend: backend, isBackendAnswer: isBackendAnswer, localSources: localSources)
            }
        }
        writeEntitlements(entitlements, backend: backend, isBackendAnswer: isBackendAnswer, localSources: localSources)
        return true
    }

    private func writeEntitlements(_ entitlements: [String: Qonversion.Entitlement], backend: [String: BackendGrantContext], isBackendAnswer: Bool, localSources: [String: LocalGrantSource]) {
        do {
            // A failed replacement must leave the previous grants and their
            // provenance together, including the index of a pre-upgrade cache.
            let snapshot = entitlements.mapValues { CachedGrant(grant: $0, source: localSources[$0.id], backend: backend[$0.id]) }
            try localStorage.set(snapshot, forKey: Constants.entitlementsKey.rawValue)
            let now: TimeInterval = Date().timeIntervalSince1970
            localStorage.set(double: now, forKey: Constants.entitlementsTimestampKey.rawValue)
            if isBackendAnswer {
                localStorage.set(double: now, forKey: Constants.backendTimestampKey.rawValue)
            }
        } catch {
            logger.error("Failed to persist entitlements: " + error.message)
        }
    }
}

/// StoreKit lists purchases for an Apple account, which may be shared by
/// several SDK users. Keep the last attribution across UID changes and launches.
/// Project changes erase the journal together with the other SDK storage keys.
struct TransactionAccess {
    static let storageKey = "qonversion.keys.transactionAccess"
    static let restrictionsKey = "qonversion.keys.pendingTransactionRestrictions"
    static let localGrantsKey = "qonversion.keys.localGrantSources"
    private static let lock = NSLock()
    let localStorage: LocalStorageInterface

    struct State: Codable, Equatable {
        var owners: [String: String] = [:]
        // A restore or payment can confirm a renewal without the original. Link its chain to
        // that confirmation without assigning or acknowledging the original.
        var restoredRenewals: [String: String]?
        // Payment evidence may support a renewal after a switch. It must
        // never weaken restore restrictions or narrow the no-switch fallback.
        var paidRenewals: [String: String]?
        var denials: Set<String> = []
        var queued: Set<String> = []
        var userChanged = false
        var recent: [String] = []
        // Historical batches arrive newest first. Protect a newer subscription
        // while ingesting earlier purchases. Absent in older journals.
        // Numeric timestamps survive the SDK's whole-second ISO 8601 codec
        // without breaking the journal's exact read-back check.
        var subscriptionDates: [String: TimeInterval]?
        // Optional for journals written by earlier builds. A refusal for B
        // must never revoke A's confirmed access to the same transaction.
        var blockedUsers: [String: Set<String>]?

        // HTTP 429 postpones new StoreKit grants only. Keep retrying the
        // report and keep serving previously established access.
        var throttledUsers: [String: Set<String>]?

        // A delayed refusal must not undo a confirmation received during its POST.
        var confirmations: [String: Int]?
        // Keep the ordering of confirmations and refusals across evictions. Earlier journals only
        // counted per transaction, so start above their highest revision.
        var confirmationSequence: Int? = nil
        var latestConfirmation: Int { confirmationSequence ?? confirmations?.values.max() ?? 0 }

        // An authoritative GET can supersede an earlier refusal for this
        // exact transaction in its fresh cache, never for a local calculation.
        var lastRefusal: [String: Int]?

        mutating func recordRefusal(_ id: String) {
            confirmationSequence = latestConfirmation &+ 1
            if lastRefusal == nil { lastRefusal = [:] }
            lastRefusal?[id] = confirmationSequence
        }

        func revision(_ id: String?) -> Int {
            id.flatMap { confirmations?[$0] } ?? 0
        }

        // A direct purchase also reserves an owner before its first POST.
        // Only a backend acknowledgement advances the revision.
        func isConfirmed(_ id: String, userId: String) -> Bool {
            owners[id] == userId && revision(id) > 0
        }

        func blocksReport(_ id: String, userId: String) -> Bool {
            blockedUsers?[id]?.contains(userId) == true
        }

        mutating func confirm(_ id: String, userId: String, ownerId: String, restoredOriginalId: String?,
                              paymentOriginalId: String? = nil) {
            // An automatic payment can support its own chain, but cannot
            // replace another account's restore or bypass a prior refusal.
            let paymentChain = paymentOriginalId.flatMap { original -> String? in
                guard userId == ownerId, !excludes(original, userId: userId) else { return nil }
                if let prior = restoredRenewals?[original] ?? paidRenewals?[original] {
                    guard !excludes(prior, userId: userId) else { return nil }
                    // A replay can arrive out of order. Its acknowledgement
                    // settles this payment but cannot date it after a known renewal.
                    if prior != id {
                        if let priorDate = subscriptionDates?[prior] {
                            guard let date = subscriptionDates?[id], date > priorDate else { return nil }
                        } else if restoredRenewals?[original] != nil {
                            return nil
                        }
                    }
                }
                return original
            }
            // A repeated acknowledgement for the same owner is harmless.
            // Never carry the previous restore across an ownership change.
            if restoredOriginalId != nil || excludes(id, userId: ownerId) {
                restoredRenewals = restoredRenewals?.filter { $0.value != id }
                paidRenewals = paidRenewals?.filter { $0.value != id }
            }
            owners[id] = ownerId
            if let original = restoredOriginalId, !original.isEmpty, id != original, owners[original] == nil {
                if restoredRenewals == nil { restoredRenewals = [:] }
                restoredRenewals?[original] = id
                paidRenewals?[original] = nil
            } else if let original = paymentChain, !original.isEmpty, id != original, owners[original] == nil {
                if restoredRenewals?[original] != nil {
                    // Advance the evidence while retaining the restore restrictions.
                    restoredRenewals?[original] = id
                } else {
                    if paidRenewals == nil { paidRenewals = [:] }
                    paidRenewals?[original] = id
                }
            }
            if confirmations == nil { confirmations = [:] }
            confirmationSequence = latestConfirmation &+ 1
            confirmations?[id] = confirmationSequence
            throttledUsers?[id]?.remove(userId)
            if throttledUsers?[id]?.isEmpty == true { throttledUsers?[id] = nil }
            blockedUsers?[id]?.remove(userId)
            if blockedUsers?[id]?.isEmpty == true { blockedUsers?[id] = nil }
        }

        func excludes(_ id: String?, userId: String) -> Bool {
            guard let id else { return false }
            return blocksReport(id, userId: userId) || denials.contains(id) || owners[id].map { $0 != userId } == true
        }

        fileprivate enum Decision { case allowed, excluded, unresolved }

        func allows(_ transaction: Qonversion.Transaction, userId: String) -> Bool {
            decision(for: transaction, userId: userId) == .allowed
        }

        fileprivate func decision(for transaction: Qonversion.Transaction, userId: String) -> Decision {
            if let id = transaction.id, throttledUsers?[id]?.contains(userId) == true,
               !isConfirmed(id, userId: userId) { return .excluded }
            return decision(id: transaction.id, originalId: transaction.originalId, userId: userId,
                            renewal: transaction.storeProductType == .autoRenewable)
        }

        private func decision(id: String?, originalId: String?, userId: String, renewal: Bool = true) -> Decision {
            if let id, blocksReport(id, userId: userId) || denials.contains(id) { return .excluded }
            let pending = id.map(queued.contains) ?? false
            if let id, let owner = owners[id] {
                if !pending { return owner == userId ? .allowed : .excluded }
                // A reservation routes replay but cannot settle access.
                if owner != userId { return .unresolved }
            }
            if let originalId, !queued.contains(originalId), let owner = owners[originalId] {
                if owner == userId && !denials.contains(originalId) { return .allowed }
                return pending ? .unresolved : .excluded
            }
            if renewal, let id, let originalId, id != originalId, owners[originalId] == nil,
               let renewal = restoredRenewals?[originalId] ?? paidRenewals?[originalId] {
                if restoredRenewals?[originalId] == nil && !userChanged && owners[renewal] == userId {
                    return .allowed
                }
                guard !queued.contains(originalId), !excludes(originalId, userId: userId),
                      throttledUsers?[originalId]?.contains(userId) != true,
                      !queued.contains(renewal), !excludes(renewal, userId: userId),
                      isConfirmed(renewal, userId: userId) else { return .unresolved }
                return .allowed
            }
            // An unassigned StoreKit purchase is not evidence that the SDK
            // account selected after a switch owns it.
            return userChanged ? .unresolved : .allowed
        }

        fileprivate func excludesCached(_ id: String?, originalId: String?, userId: String, backend: BackendGrantContext?) -> Bool {
            // An explicit renewal owner wins over the original. Throttling
            // only defers new grants and must not remove existing access.
            guard excludes(id, userId: userId) ||
                    decision(id: id, originalId: originalId, userId: userId) == .excluded else { return false }
            guard let backend, backend.userId == userId else { return true }
            let key = id.flatMap { owners[$0] == nil ? nil : $0 } ?? originalId
            guard let key, let owner = owners[key], owner != userId, isConfirmed(key, userId: owner),
                  !denials.contains(key), !blocksReport(key, userId: userId) else { return true }
            if let id, denials.contains(id) || blocksReport(id, userId: userId) { return true }
            return revision(key) > backend.confirmation
        }

        fileprivate func allows(_ grant: Qonversion.Entitlement, localSources: [String: LocalGrantSource]?, userId: String, backend: BackendGrantContext?, fresh: Bool = false) -> Bool {
            guard grant.source == .appStore || grant.source == .unknown else { return true }
            // A damaged index cannot establish which cached grants came from
            // StoreKit. Only independent sources can be reused in that case.
            guard let localSources else { return false }
            if let source = localSources[grant.id] {
                return decision(id: source.id, originalId: source.originalId, userId: userId) == .allowed
            }
            let transactions = grant.transactions.filter { $0.transactionId != nil }
            return transactions.isEmpty || transactions.contains {
                if fresh, let backend, backend.userId == userId, let id = $0.transactionId,
                   denials.contains(id) || blocksReport(id, userId: userId),
                   let refusal = lastRefusal?[id], refusal <= backend.confirmation,
                   max(revision(id), revision($0.originalTransactionId)) <= backend.confirmation {
                    return true
                }
                return !excludesCached($0.transactionId, originalId: $0.originalTransactionId, userId: userId, backend: backend)
            }
        }

        mutating func remember(_ id: String, transaction: Qonversion.Transaction? = nil, purchaseDate: Date? = nil) {
            if transaction?.storeProductType == .autoRenewable, let date = transaction?.purchaseDate {
                if subscriptionDates == nil { subscriptionDates = [:] }
                subscriptionDates?[id] = date.timeIntervalSince1970
            }
            recent.removeAll { $0 == id }
            recent.append(id)
            // Bound storage even on devices with long consumable histories.
            // Eviction makes unknown ownership conservative, as on a switch.
            if recent.count > 1000 {
                if confirmationSequence == nil { confirmationSequence = latestConfirmation }
                // Keep FIFO unless an older purchase would evict a newer
                // subscription. Always leave room for the incoming verdict.
                var index = 0
                if let date = (transaction?.purchaseDate ?? purchaseDate)?.timeIntervalSince1970, let dates = subscriptionDates {
                    for i in recent.dropLast().indices {
                        guard let time = dates[recent[i]], time >= date else { index = i; break }
                        if time < (dates[recent[index]] ?? time) { index = i }
                    }
                }
                let expired = recent.remove(at: index)
                subscriptionDates?[expired] = nil
                owners[expired] = nil
                restoredRenewals = restoredRenewals?.filter { $0.key != expired && $0.value != expired }
                paidRenewals = paidRenewals?.filter { $0.key != expired && $0.value != expired }
                denials.remove(expired)
                queued.remove(expired)
                blockedUsers?[expired] = nil
                throttledUsers?[expired] = nil
                confirmations?[expired] = nil
                lastRefusal?[expired] = nil
                userChanged = true
            }
        }
    }

    /// Only a missing value represents a clean install. LocalStorage also
    /// returns nil for old, non-Data defaults, so distinguish those explicitly.
    private func stored<T: Decodable>(_ type: T.Type, forKey key: String) throws -> T? {
        if let value = try localStorage.object(forKey: key, dataType: type) { return value }
        guard localStorage.string(forKey: key) == nil,
              localStorage.array(forKey: key) == nil,
              localStorage.dictionary(forKey: key) == nil else {
            throw QonversionError(type: .storageDeserializationFailed)
        }
        return nil
    }

    /// Empty for a missing legacy index, nil for an unreadable one.
    func localGrantSources() -> [String: String]? {
        do { return try stored([String: String].self, forKey: Self.localGrantsKey) ?? [:] }
        catch { return nil }
    }

    private func read() -> State {
        var state: State
        do {
            state = try stored(State.self, forKey: Self.storageKey) ?? State()
        } catch {
            state = State(userChanged: true)
        }
        // An older but readable journal can predate a switch or refusal.
        let uid = localStorage.string(forKey: UserServiceStorageKeys.userIdKey.rawValue)
        if let uid, let original = localStorage.string(forKey: UserServiceStorageKeys.originalUserIdKey.rawValue),
           uid != original { state.userChanged = true }
        if let previous = try? localStorage.object(forKey: "qonversion.keys.rejectedTransactions", dataType: [String].self) {
            for id in previous where !state.denials.contains(id) && (state.owners[id] == nil || state.owners[id] == uid) {
                state.remember(id)
                state.denials.insert(id)
                state.lastRefusal?[id] = nil
            }
        }
        if let data = localStorage.data(forKey: Self.restrictionsKey),
           let pending = try? JSONDecoder().decode(State.self, from: data) {
            state.userChanged = state.userChanged || pending.userChanged
            // A recovered refusal has no reliable position relative to a GET.
            for id in pending.denials { state.lastRefusal?[id] = nil }
            state.denials.formUnion(pending.denials)
            if let blocked = pending.blockedUsers {
                for id in blocked.keys { state.lastRefusal?[id] = nil }
                state.blockedUsers = (state.blockedUsers ?? [:]).merging(blocked) { $0.union($1) }
            }
        }
        return state
    }

    // UserDefaults does not acknowledge a disk flush. Verify that the exact
    // state is readable before finishing a transaction or deleting its retry.
    private func write(_ state: State) throws {
        try localStorage.set(state, forKey: Self.storageKey)
        guard try stored(State.self, forKey: Self.storageKey) == state else {
            throw QonversionError(type: .storageSerializationFailed)
        }
        if localStorage.data(forKey: Self.restrictionsKey) != nil {
            localStorage.removeObject(forKey: Self.restrictionsKey)
        }
    }

    // Recovery can only restrict access. Never use a fallback write to
    // acknowledge a payment. Fold it into the next successful journal write.
    private func writeRestrictions(_ state: State) throws {
        do {
            try write(state)
        } catch {
            let pending = State(denials: state.denials, userChanged: state.userChanged, blockedUsers: state.blockedUsers)
            if let data = try? JSONEncoder().encode(pending) {
                localStorage.set(rawData: data, forKey: Self.restrictionsKey)
            }
            throw error
        }
    }

    func snapshot() -> State {
        Self.lock.withLock { read() }
    }

    func withUnchangedState(_ expected: State, perform write: () -> Void) -> Bool {
        Self.lock.withLock {
            guard read() == expected else { return false }
            write()
            return true
        }
    }

    func owner(of transactionId: String) -> String? {
        snapshot().owners[transactionId]
    }

    @discardableResult
    private func update(_ change: (inout State) -> Void) -> Bool {
        Self.lock.withLock {
            var state = read()
            change(&state)
            return (try? write(state)) != nil
        }
    }

    /// Queued reports reserve a UID for redelivery. A queued restore alone
    /// cannot authorize a purchase after an account switch. The payment
    /// sheet initiated by this user is a separate source of attribution.
    func bindIfUnknown(_ transactionId: String, to userId: String, directPurchase: Bool = false, purchaseDate: Date? = nil) {
        update { state in
            guard state.owners[transactionId] == nil else { return }
            state.remember(transactionId, purchaseDate: purchaseDate)
            state.owners[transactionId] = userId
            if !directPurchase { state.queued.insert(transactionId) }
        }
    }

    func throttle(_ transactionId: String, userId: String, since revision: Int) {
        update { state in
            guard state.revision(transactionId) == revision, !state.isConfirmed(transactionId, userId: userId) else { return }
            state.remember(transactionId)
            if state.throttledUsers == nil { state.throttledUsers = [:] }
            state.throttledUsers?[transactionId, default: []].insert(userId)
        }
    }

    /// History can settle an unclaimed transaction for offline use, but
    /// cannot transfer it, clear a refusal or acknowledge a pending payment.
    func recordHistory(_ id: String, reportedBy userId: String, transaction: Qonversion.Transaction? = nil, purchaseDate: Date? = nil) throws {
        try Self.lock.withLock {
            var state = read()
            guard !state.excludes(id, userId: userId),
                  state.throttledUsers?[id]?.contains(userId) != true else { return }
            state.remember(id, transaction: transaction, purchaseDate: purchaseDate)
            state.owners[id] = userId
            state.queued.remove(id)
            try write(state)
        }
    }

    /// The reporting UID lives in the queued endpoint. A valid decision
    /// outlives that UID's gate session, but cannot undo a later ownership
    /// transfer. Persist before the caller drops the only queued copy.
    func recordReplay(_ transactionId: String, reportedBy userId: String, result: TransactionReportsGate.ReplayResult,
                      restoreRevision: Int? = nil, restoredOriginalId: String? = nil,
                      paymentOriginalId: String? = nil, purchaseDate: Date? = nil) throws {
        try Self.lock.withLock {
            var state = read()
            switch result {
            case .blocked(let revision):
                guard state.revision(transactionId) == revision else { return }
                state.remember(transactionId, purchaseDate: purchaseDate)
                if state.blockedUsers == nil { state.blockedUsers = [:] }
                state.blockedUsers?[transactionId, default: []].insert(userId)
                state.recordRefusal(transactionId)
            case .accepted(let ownerId):
                // Only an explicit restore in the active session can replace
                // a prior owner. A transfer during the POST always wins.
                if let restoreRevision {
                    guard state.revision(transactionId) == restoreRevision else { return }
                } else if let owner = state.owners[transactionId], owner != userId {
                    return
                }
                state.remember(transactionId, purchaseDate: purchaseDate)
                state.queued.remove(transactionId)
                let owner = ownerId.flatMap { $0.isEmpty ? nil : $0 } ?? userId
                if let original = restoredOriginalId ?? paymentOriginalId, original != transactionId,
                   let purchaseDate, state.subscriptionDates?[transactionId] == nil {
                    if state.subscriptionDates == nil { state.subscriptionDates = [:] }
                    state.subscriptionDates?[transactionId] = purchaseDate.timeIntervalSince1970
                }
                state.confirm(transactionId, userId: userId, ownerId: owner, restoredOriginalId: restoredOriginalId,
                              paymentOriginalId: paymentOriginalId)
                state.denials.remove(transactionId)
            case .rejected(let revision):
                guard state.revision(transactionId) == revision else { return }
                guard state.owners[transactionId] == nil || state.owners[transactionId] == userId else { return }
                state.remember(transactionId, purchaseDate: purchaseDate)
                state.queued.remove(transactionId)
                state.owners[transactionId] = userId
                state.denials.insert(transactionId)
                state.recordRefusal(transactionId)
            }
            if case .accepted = result {
                try write(state)
            } else {
                try writeRestrictions(state)
            }
        }
    }

    @discardableResult
    func confirm(_ transactionId: String, ownerId: String, restoredOriginalId: String? = nil,
                 transaction: Qonversion.Transaction? = nil, paymentOriginalId: String? = nil) -> Bool {
        update { state in
            state.remember(transactionId, transaction: transaction)
            state.confirm(transactionId, userId: ownerId, ownerId: ownerId, restoredOriginalId: restoredOriginalId,
                          paymentOriginalId: paymentOriginalId)
            state.denials.remove(transactionId)
            state.queued.remove(transactionId)
        }
    }

    @discardableResult
    func reject(_ transactionId: String, reportedBy userId: String? = nil, since revision: Int? = nil) -> Bool {
        Self.lock.withLock {
            var state = read()
            if let revision, state.revision(transactionId) != revision { return false }
            // A late refusal cannot undo a transfer. For an unassigned
            // purchase, deny offline access without inventing an owner.
            if let userId, let owner = state.owners[transactionId], owner != userId { return false }
            state.remember(transactionId)
            state.denials.insert(transactionId)
            state.recordRefusal(transactionId)
            return (try? writeRestrictions(state)) != nil
        }
    }

    func userDidChange() {
        Self.lock.withLock {
            var state = read()
            state.userChanged = true
            try? writeRestrictions(state)
        }
    }
}
