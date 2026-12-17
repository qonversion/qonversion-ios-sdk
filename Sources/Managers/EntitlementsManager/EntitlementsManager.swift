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

    /// Bumped on every user switch: a fetch that started for the previous user
    /// must not persist its (stale) entitlements for the new one.
    private var cacheGeneration = 0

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
        let generation: Int = currentGeneration()
        let context: LocalCalculationContext = await localCalculationContext(for: transactions)

        return localFallbackEntitlements(for: transactions, context: context, generation: generation)?.grants ?? [:]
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

        let backendTimestamp: TimeInterval = localStorage.double(forKey: Constants.backendTimestampKey.rawValue)
        guard backendTimestamp > 0 else { return }

        // Expired, not removed: the cache LIFETIME is measured from this same
        // key, and handing that clock to the local fallback — which refreshes
        // its own timestamp on every failure — would keep a lapsed user premium.
        let expired: TimeInterval = Date().timeIntervalSince1970 - Self.freshCacheLifetime - 1
        guard expired < backendTimestamp else { return }

        localStorage.set(double: expired, forKey: Constants.backendTimestampKey.rawValue)
    }

    func resolvedEntitlements() async throws -> ResolvedEntitlements {
        // Inside the fresh window the cache is served as it is — no user gate,
        // no request, so a per-appearance gating check costs nothing.
        if let fresh: [String: Qonversion.Entitlement] = freshBackendEntitlements() {
            return ResolvedEntitlements(entitlements: servable(fresh), source: .backend)
        }

        let task: Task<ResolvedEntitlements, Error> = joinedResolutionTask()

        return try await task.value
    }
}

private struct LocalGrantSource {
    let id: String
    let originalId: String?
}

// MARK: - Private resolution

private extension EntitlementsManager {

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
        let task = Task { [weak self] () throws -> ResolvedEntitlements in
            guard let self else { throw QonversionError(type: .entitlementsLoadingFailed) }
            defer { self.clearResolutionTask(ticket: ticket) }

            return try await self.resolve(attemptsLeft: 1)
        }
        // Written under the lock this call still holds, so a run reaching its
        // defer immediately waits for it.
        _resolutionTask = task

        return task
    }

    func clearResolutionTask(ticket: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        guard resolutionTicket == ticket else { return }

        _resolutionTask = nil
    }

    /// `attemptsLeft` bounds the re-resolution a user switch triggers.
    func resolve(attemptsLeft: Int) async throws -> ResolvedEntitlements {
        // Snapshotted before the first suspension: a user switch mid-flight
        // must not leak the previous user's entitlements to the new one.
        let generation: Int = currentGeneration()

        do {
            _ = try await userManager.obtainUser()

            let list: [Qonversion.Entitlement] = try await entitlementsService.entitlements(userId: userIdProvider.getUserId())
            let entitlements = Dictionary(list.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
            guard persist(entitlements, ifGenerationIs: generation, isBackendAnswer: true) else {
                return try await resolveForTheNewUser(attemptsLeft: attemptsLeft)
            }

            // Served exactly as it arrived: the backend owns `active`, and
            // re-judging its answer by the device clock loses access whenever
            // that clock runs ahead. ObjC parity: the expiry check decides
            // whether to REFETCH (QNProductCenterManager.m:597-605), it never
            // filters the answer itself.
            return ResolvedEntitlements(entitlements: entitlements, source: .backend)
        } catch {
            // Deliberate fault tolerance: ANY failure is answered from cache
            // plus local calculation; the error surfaces only with nothing to serve.
            let transactions: [Qonversion.Transaction] = await storeKitFacade.currentEntitlements()
            let context: LocalCalculationContext = await localCalculationContext(for: transactions)
            // A local result can be served only for a stable user and purchase owner.
            guard let fallback = localFallbackEntitlements(for: transactions, context: context, generation: generation) else { throw error }
            // A refusal only settles that transaction. A different purchase
            // may still be unresolved because its mapping is unavailable.
            guard !fallback.grants.isEmpty || fallback.allExcluded else { throw error }

            return ResolvedEntitlements(entitlements: fallback.grants, source: .localCalculation)
        }
    }

    func resolveForTheNewUser(attemptsLeft: Int) async throws -> ResolvedEntitlements {
        guard attemptsLeft > 0 else {
            throw QonversionError(type: .entitlementsLoadingFailed, message: "The user changed while the entitlements were loading.")
        }

        return try await resolve(attemptsLeft: attemptsLeft - 1)
    }

    /// The cached backend answer, excluding contradicted grants. nil when
    /// there is none, when it is stale, or when it holds an entitlement active
    /// past its own expiration (ObjC parity: QNProductCenterManager.m:597-605).
    func freshBackendEntitlements() -> [String: Qonversion.Entitlement]? {
        lock.lock()
        defer { lock.unlock() }

        let backendTimestamp: TimeInterval = normalizedTimestamp(forKey: Constants.backendTimestampKey.rawValue)
        guard backendTimestamp > 0, Date().timeIntervalSince1970 - backendTimestamp <= Self.freshCacheLifetime else { return nil }

        guard let (stored, sources) = storedEntitlements() else { return nil }

        let now = Date()
        let holdsAnExpiredGrant: Bool = stored.values.contains { entitlement in
            guard entitlement.active, let expirationDate: Date = entitlement.expirationDate else { return false }

            return expirationDate < now
        }
        guard !holdsAnExpiredGrant else { return nil }

        let access = transactionAccess.snapshot()
        let userId = userIdProvider.getUserId()
        return stored.filter { access.allows($0.value, localSources: sources, userId: userId) }
    }
}

// MARK: - UserChangedObserver

extension EntitlementsManager: UserChangedObserver {

    func userDidChange() {
        // The bump and the wipe are one step: a persist slipping in between
        // would write the previous user's entitlements right back.
        lock.lock()
        defer { lock.unlock() }

        cacheGeneration += 1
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

    func currentGeneration() -> Int {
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
        generation: Int,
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
        // Old cached StoreKit grants may lack transaction IDs. Match those
        // through their product, leaving independent sources and purchases alone.
        let excluded = transactions.filter { access.excludes($0.id, userId: userId) }
        let excludedStoreIds = Set(excluded.map(\.productId))
        let excludedProducts = Set(products.filter { excludedStoreIds.contains($0.storeId) }.map(\.qonversionId))
        let excludedPermissions = Set(excludedProducts.flatMap { context.mapping[$0] ?? [] })
        let (cached, storedSources) = storedEntitlements() ?? ([:], nil)
        // Older caches only carry the renewal ID. Recover the chain when
        // verified StoreKit history is available, before filtering the grant.
        let cachedSources = storedSources?.mapValues { source in
            LocalGrantSource(id: source.id, originalId: source.originalId ?? originals[source.id])
        }
        let uncontradicted = cached.filter { id, grant in
            guard !revokedIds.contains(id), access.allows(grant, localSources: cachedSources, userId: userId) else { return false }
            guard grant.source == .appStore || grant.source == .unknown,
                  cachedSources?[id] == nil, grant.transactions.isEmpty else { return true }
            if let product = grant.productId { return !excludedProducts.contains(product) }
            return !excludedPermissions.contains(id)
        }

        // Persisted UNFILTERED: the expiry filter decides what is served, never
        // what is kept, or entitlements the SDK cannot regenerate locally
        // (stripe, manual) would be lost the first time the backend is down.
        // A re-purchase comes back through `calculated`, which merges on top.
        // Preserve the transaction ID only while this particular local grant
        // wins the merge. It must not be attributed to an independent grant.
        var sources = (cachedSources ?? [:]).filter { uncontradicted[$0.key] != nil }
        let merged = EntitlementsCalculator.merge(calculated, into: uncontradicted) { id in
            sources[id] = calculatedSources[id]
        }
        guard persist(merged, ifGenerationIs: generation, isBackendAnswer: false, localSources: sources, expectedAccess: access) else {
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
        }

        let grant: Qonversion.Entitlement
        let source: LocalGrantSource?
        let isLegacy: Bool

        init(grant: Qonversion.Entitlement, source: LocalGrantSource?) {
            self.grant = grant
            self.source = source
            isLegacy = false
        }

        init(from decoder: Decoder) throws {
            grant = try Qonversion.Entitlement(from: decoder)
            let container = try decoder.container(keyedBy: CodingKeys.self)
            isLegacy = !container.contains(.localTransactionId)
            let originalId = try container.decodeIfPresent(String.self, forKey: .localOriginalId)
            source = try container.decodeIfPresent(String.self, forKey: .localTransactionId).map {
                LocalGrantSource(id: $0, originalId: originalId)
            }
        }

        func encode(to encoder: Encoder) throws {
            try grant.encode(to: encoder)
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(source?.id, forKey: .localTransactionId)
            try container.encodeIfPresent(source?.originalId, forKey: .localOriginalId)
        }
    }

    /// The persisted entitlements, as they were written. Honors the configured
    /// cache lifetime — past it there is nothing to serve at all.
    func storedEntitlements() -> (grants: [String: Qonversion.Entitlement], sources: [String: LocalGrantSource]?)? {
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

        let grants = cached.mapValues(\.grant)
        if cached.values.allSatisfy(\.isLegacy) {
            return (grants, transactionAccess.localGrantSources()?.mapValues {
                LocalGrantSource(id: $0, originalId: nil)
            })
        }
        // A mixed snapshot cannot reliably attribute App Store grants.
        guard !cached.values.contains(where: \.isLegacy) else { return (grants, nil) }
        return (grants, cached.compactMapValues(\.source))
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
    func persist(_ entitlements: [String: Qonversion.Entitlement], ifGenerationIs generation: Int, isBackendAnswer: Bool, localSources: [String: LocalGrantSource] = [:], expectedAccess: TransactionAccess.State? = nil) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard generation == cacheGeneration else { return false }
        if let expectedAccess {
            return transactionAccess.withUnchangedState(expectedAccess) {
                writeEntitlements(entitlements, isBackendAnswer: isBackendAnswer, localSources: localSources)
            }
        }
        writeEntitlements(entitlements, isBackendAnswer: isBackendAnswer, localSources: localSources)
        return true
    }

    private func writeEntitlements(_ entitlements: [String: Qonversion.Entitlement], isBackendAnswer: Bool, localSources: [String: LocalGrantSource]) {
        do {
            // A failed replacement must leave the previous grants and their
            // provenance together, including the index of a pre-upgrade cache.
            let snapshot = entitlements.mapValues { CachedGrant(grant: $0, source: localSources[$0.id]) }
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
    static let localGrantsKey = "qonversion.keys.localGrantSources"
    private static let lock = NSLock()
    let localStorage: LocalStorageInterface

    struct State: Codable, Equatable {
        var owners: [String: String] = [:]
        var denials: Set<String> = []
        var queued: Set<String> = []
        var userChanged = false
        var recent: [String] = []

        func excludes(_ id: String?, userId: String) -> Bool {
            guard let id else { return false }
            return denials.contains(id) || owners[id].map { $0 != userId } == true
        }

        fileprivate enum Decision { case allowed, excluded, unresolved }

        func allows(_ transaction: Qonversion.Transaction, userId: String) -> Bool {
            decision(for: transaction, userId: userId) == .allowed
        }

        fileprivate func decision(for transaction: Qonversion.Transaction, userId: String) -> Decision {
            decision(id: transaction.id, originalId: transaction.originalId, userId: userId)
        }

        private func decision(id: String?, originalId: String?, userId: String) -> Decision {
            if let id, denials.contains(id) { return .excluded }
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
            // An unassigned StoreKit purchase is not evidence that the SDK
            // account selected after a switch owns it.
            return userChanged ? .unresolved : .allowed
        }

        fileprivate func allows(_ grant: Qonversion.Entitlement, localSources: [String: LocalGrantSource]?, userId: String) -> Bool {
            guard grant.source == .appStore || grant.source == .unknown else { return true }
            // A damaged index cannot establish which cached grants came from
            // StoreKit. Only independent sources can be reused in that case.
            guard let localSources else { return false }
            if let source = localSources[grant.id] {
                return decision(id: source.id, originalId: source.originalId, userId: userId) == .allowed
            }
            let ids = grant.transactions.compactMap(\.transactionId)
            return ids.isEmpty || ids.contains { !excludes($0, userId: userId) }
        }

        mutating func remember(_ id: String) {
            recent.removeAll { $0 == id }
            recent.append(id)
            // Bound storage even on devices with long consumable histories.
            // Eviction makes unknown ownership conservative, as on a switch.
            if recent.count > 1000 {
                let expired = recent.removeFirst()
                owners[expired] = nil
                denials.remove(expired)
                queued.remove(expired)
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
        var unreadable = false
        do {
            if let state = try stored(State.self, forKey: Self.storageKey) { return state }
        } catch {
            // The journal may have held a switch, a refusal or another owner.
            // Preserve this restriction on the next successful journal write.
            unreadable = true
        }
        let previous = try? localStorage.object(forKey: "qonversion.keys.rejectedTransactions", dataType: [String].self)
        return State(denials: Set(previous ?? []), userChanged: unreadable, recent: previous ?? [])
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

    private func update(_ change: (inout State) -> Void) {
        Self.lock.withLock {
            var state = read()
            change(&state)
            try? localStorage.set(state, forKey: Self.storageKey)
        }
    }

    /// Queued reports reserve a UID for redelivery. A queued restore alone
    /// cannot authorize a purchase after an account switch. The payment
    /// sheet initiated by this user is a separate source of attribution.
    func bindIfUnknown(_ transactionId: String, to userId: String, directPurchase: Bool = false) {
        update { state in
            guard state.owners[transactionId] == nil else { return }
            state.remember(transactionId)
            state.owners[transactionId] = userId
            if !directPurchase { state.queued.insert(transactionId) }
        }
    }

    /// The reporting UID lives in the queued endpoint. A valid decision
    /// outlives that UID's gate session, but cannot undo a later ownership
    /// transfer. Persist before the caller drops the only queued copy.
    func recordReplay(_ transactionId: String, reportedBy userId: String, result: TransactionReportsGate.ReplayResult) throws {
        try Self.lock.withLock {
            var state = read()
            if let owner = state.owners[transactionId], owner != userId { return }
            state.remember(transactionId)
            state.queued.remove(transactionId)
            switch result {
            case .accepted(let ownerId):
                state.owners[transactionId] = ownerId.flatMap { $0.isEmpty ? nil : $0 } ?? userId
                state.denials.remove(transactionId)
            case .rejected:
                state.owners[transactionId] = userId
                state.denials.insert(transactionId)
            }
            try localStorage.set(state, forKey: Self.storageKey)
        }
    }

    func confirm(_ transactionId: String, ownerId: String) {
        update { state in
            state.remember(transactionId)
            state.owners[transactionId] = ownerId
            state.denials.remove(transactionId)
            state.queued.remove(transactionId)
        }
    }

    func reject(_ transactionId: String, reportedBy userId: String? = nil) {
        update { state in
            // A late refusal cannot undo a transfer. For an unassigned
            // purchase, deny offline access without inventing an owner.
            if let userId, let owner = state.owners[transactionId], owner != userId { return }
            state.remember(transactionId)
            state.denials.insert(transactionId)
        }
    }

    func userDidChange() {
        update { $0.userChanged = true }
    }
}
