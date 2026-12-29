//
//  ProductsManager.swift
//  Qonversion
//
//  Created by Suren Sarkisyan on 22.04.2024.
//

import Foundation
import StoreKit

fileprivate enum Constants: String {
    case productPermissionsKey = "qonversion.keys.productsPermissions"
    case productsKey = "qonversion.keys.products"
}

// @unchecked: the caches are lock-guarded.
final class ProductsManager: ProductsManagerInterface, ProductsDataSource, @unchecked Sendable {
    
    let productsService: ProductsServiceInterface
    let storeKitFacade: StoreKitFacadeInterface
    let localStorage: LocalStorageInterface
    private let fallbackService: FallbackServiceInterface
    private let logger: LoggerWrapper

    /// Scoped by apiKey: an app that switches project keys must never see the
    /// other project's catalog. The old unscoped blob is deliberately ignored
    /// rather than migrated — it was never served publicly.
    private let productsKey: String
    
    private let lock = NSLock()
    private var _loadedProducts: [Qonversion.Product] = []
    // Only the project ID pairs needed by the local entitlement calculator.
    // These are never a cache hit or a refresh fallback for products().
    private var localCatalog: [Qonversion.Product]?
    private var _loadedProductPermissions: [String: [String]]?
    private var _productsTask: Task<[Qonversion.Product], Error>?
    private var _storefrontTask: Task<Void, Never>?
    private var _permissionsTask: Task<Void, Never>?

    /// When the last on-demand mapping load was started. The reload is driven
    /// by demand, so a permanently failing backend would otherwise be asked
    /// once per entitlements check.
    private var lastPermissionsLoadAttempt: TimeInterval?

    /// Minimum gap between two on-demand mapping loads.
    private static let permissionsReloadInterval: TimeInterval = 60

    /// How long a loaded catalog counts as current.
    ///
    /// Without a bound the in-memory catalog outlived the process: a product
    /// added in the dashboard never reached an install that had already loaded
    /// once, for as long as the app stayed open. The entitlement mapping had
    /// the same hole — its reload interval only applied while the cache was
    /// EMPTY, so a populated one was never refreshed either.
    ///
    /// A minute is short enough that a dashboard change shows up while someone
    /// is still looking at the app, and long enough that a paywall opened
    /// repeatedly costs one request rather than one per appearance.
    static let defaultCatalogCacheLifetime: TimeInterval = 60

    /// Injectable so a test can make the catalog expire without waiting a
    /// minute of wall-clock time.
    private let catalogCacheLifetime: TimeInterval
    private let now: @Sendable () -> TimeInterval
    private let onLoadJoined: (@Sendable () -> Void)?

    /// When the catalog and the mapping were last loaded SUCCESSFULLY — the
    /// attempt timestamps above throttle retries and cannot answer freshness.
    private var lastProductsLoadedAt: TimeInterval?
    private var lastPermissionsLoadedAt: TimeInterval?

    /// Bumped on every user switch: a load started for the previous user must
    /// not cache or persist its catalog for the new one.
    private var cacheGeneration = 0
    // A user switch invalidates cache writes but leaves StoreKit prices valid.
    private var storefrontGeneration = 0

    var loadedProducts: [Qonversion.Product] {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _loadedProducts
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            _loadedProducts = newValue
            // Assigning the catalog declares it current: without this the next
            // read would find it expired and go back to the backend, throwing
            // away what was just handed over.
            lastProductsLoadedAt = newValue.isEmpty ? nil : now()
        }
    }
    
    init(
        apiKey: String,
        productsService: ProductsServiceInterface,
        storeKitFacade: StoreKitFacadeInterface,
        localStorage: LocalStorageInterface,
        fallbackService: FallbackServiceInterface,
        logger: LoggerWrapper,
        catalogCacheLifetime: TimeInterval = ProductsManager.defaultCatalogCacheLifetime,
        now: @escaping @Sendable () -> TimeInterval = { TimeInterval(clock_gettime_nsec_np(CLOCK_MONOTONIC)) / 1_000_000_000 },
        onLoadJoined: (@Sendable () -> Void)? = nil
    ) {
        self.productsKey = Constants.productsKey.rawValue + "." + apiKey
        self.productsService = productsService
        self.storeKitFacade = storeKitFacade
        self.localStorage = localStorage
        self.fallbackService = fallbackService
        self.logger = logger
        self.catalogCacheLifetime = catalogCacheLifetime
        self.now = now
        self.onLoadJoined = onLoadJoined
    }
    
    func cachedProducts() -> [Qonversion.Product] {
        lock.lock()
        let loaded = _loadedProducts
        let catalog = localCatalog ?? (loaded.isEmpty ? persistedCatalog() : loaded)
        lock.unlock()

        // StoreKit can fail after a refresh has changed the ID pairs. Reuse
        // subscription periods from the enriched copy only for the same catalog.
        if let catalog, !catalog.isEmpty {
            if sameCatalog(loaded, catalog) {
                return loaded
            }
            reportProductsWithoutStoreId(catalog)
            return catalog
        }

        let fallbackProducts: [Qonversion.Product] = fallbackService.obtainFallbackData()?.products ?? []
        reportProductsWithoutStoreId(fallbackProducts)

        return fallbackProducts
    }

    func isFallbackFileAccessible() -> Bool {
        return fallbackService.obtainFallbackData() != nil
    }

    func loadProductPermissions() async {
        if let task = permissionsLookup(force: true).task {
            await task.value
            clearPermissionsTask(task)
        }
    }

    /// Check freshness, join or start a refresh, and apply the retry throttle
    /// in one critical section. Disk and bundled data never acquire a TTL.
    private func permissionsLookup(force: Bool) -> (cached: [String: [String]]?, task: Task<Void, Never>?) {
        lock.lock()
        let timestamp = now()
        if !force, let cached = _loadedProductPermissions, !cached.isEmpty,
           let lastPermissionsLoadedAt, timestamp - lastPermissionsLoadedAt < catalogCacheLifetime {
            lock.unlock()
            return (cached, nil)
        }
        if let inFlight = _permissionsTask {
            lock.unlock()
            onLoadJoined?()
            return (nil, inFlight)
        }
        defer { lock.unlock() }

        if !force, let lastPermissionsLoadAttempt, timestamp - lastPermissionsLoadAttempt < Self.permissionsReloadInterval {
            return (_loadedProductPermissions, nil)
        }

        lastPermissionsLoadAttempt = timestamp
        let task = Task { [weak self] () -> Void in
            await self?.performLoadProductPermissions()
        }
        _permissionsTask = task
        return (nil, task)
    }

    private func clearPermissionsTask(_ task: Task<Void, Never>) {
        lock.lock()
        defer { lock.unlock() }
        if _permissionsTask == task {
            _permissionsTask = nil
        }
    }

    private func performLoadProductPermissions() async {
        do {
            let mapping: [String: [String]] = try await productsService.productPermissions()
            storeLoadedPermissions(mapping)
            try localStorage.set(mapping, forKey: Constants.productPermissionsKey.rawValue)
        } catch {
            // The previously cached mapping stays — it still powers local
            // entitlements calculation while the backend is unreachable.
            logger.warning("Failed to refresh product permissions mapping: " + error.message)
        }
    }

    private func storeLoadedPermissions(_ mapping: [String: [String]]) {
        lock.lock()
        defer { lock.unlock() }
        _loadedProductPermissions = mapping
        lastPermissionsLoadedAt = now()
    }

    func productPermissions() async -> [String: [String]] {
        let lookup = permissionsLookup(force: false)
        if let cached = lookup.cached { return cached }
        if let task = lookup.task {
            await task.value
            clearPermissionsTask(task)
        }

        // Failed or throttled refreshes still allow local calculation.
        return cachedProductPermissions() ?? [:]
    }

    func cachedProductPermissions() -> [String: [String]]? {
        lock.lock()
        // A concurrent refresh must not be overwritten by a slower disk read.
        if _loadedProductPermissions == nil {
            _loadedProductPermissions = try? localStorage.object(forKey: Constants.productPermissionsKey.rawValue, dataType: [String: [String]].self)
        }
        let cached = _loadedProductPermissions
        lock.unlock()
        return cached ?? fallbackService.obtainFallbackData()?.productsPermissions
    }

    func products() async throws -> [Qonversion.Product] {
        let lookup = productsLookup()
        guard let task = lookup.task else { return lookup.cached }
        defer { clearProductsTask(task) }

        do {
            let products = try await task.value
            // A storefront update can arrive after enrichment and before the
            // caller resumes. Preserve only the catalog, as on a store outage.
            guard lock.withLock({ lookup.storefront == storefrontGeneration }) else {
                return products.map { Qonversion.Product(qonversionId: $0.qonversionId, storeId: $0.storeId) }
            }
            return products
        } catch {
            // An expired catalog can keep a paywall alive only for the same
            // user and storefront that supplied it.
            guard !lookup.cached.isEmpty, lookup.generation == currentGeneration() else { throw error }

            logger.warning("Products refresh failed, serving the previously loaded catalog: " + error.message)
            return lookup.cached
        }
    }

    /// Bind the task to its generation here, before the task can be scheduled
    /// on the far side of a user or storefront change.
    private func productsLookup() -> (cached: [Qonversion.Product], generation: Int, storefront: Int, task: Task<[Qonversion.Product], Error>?) {
        lock.lock()
        let cached = _loadedProducts
        let generation = cacheGeneration
        let storefront = storefrontGeneration
        if !cached.isEmpty, let lastProductsLoadedAt, now() - lastProductsLoadedAt < catalogCacheLifetime {
            lock.unlock()
            return (cached, generation, storefront, nil)
        }
        if let inFlight = _productsTask {
            lock.unlock()
            onLoadJoined?()
            return (cached, generation, storefront, inFlight)
        }
        defer { lock.unlock() }

        let task = Task { [weak self] () throws -> [Qonversion.Product] in
            guard let self else { return [] }
            return try await self.loadProducts(generation: generation)
        }
        _productsTask = task
        return (cached, generation, storefront, task)
    }

    private func clearProductsTask(_ task: Task<[Qonversion.Product], Error>) {
        lock.lock()
        defer { lock.unlock() }
        if _productsTask == task {
            _productsTask = nil
        }
    }

    private func loadProducts(generation: Int) async throws -> [Qonversion.Product] {
        let products: [Qonversion.Product]
        do {
            products = try await productsService.products()
        } catch {
            // Neither snapshot may shadow the API: the in-memory cache stays
            // empty so the next call retries.
            //
            // Two accepted trade-offs: the persisted catalog has no staleness
            // bound, and it beats the bundled file even when that file is newer.
            if let persistedProducts: [Qonversion.Product] = persistedCatalog(ifGenerationIs: generation), !persistedProducts.isEmpty {
                logger.warning("Products request failed, using the catalog of the last successful load: " + error.message)
                reportProductsWithoutStoreId(persistedProducts)

                return await enriched(persistedProducts, generation: generation)
            }

            guard let fallbackProducts: [Qonversion.Product] = fallbackService.obtainFallbackData()?.products, !fallbackProducts.isEmpty else {
                throw error
            }
            logger.warning("Products request failed, using the bundled fallback file: " + error.message)
            reportProductsWithoutStoreId(fallbackProducts)

            return await enriched(fallbackProducts, generation: generation)
        }

        reportProductsWithoutStoreId(products)

        // Persisted for the offline local entitlements calculation; the
        // StoreKit enrichment does not survive encoding and is not needed there.
        persist(products, ifGenerationIs: generation)

        do {
            let resultProducts: [Qonversion.Product] = try await storeEnriched(products)
            store(resultProducts, ifGenerationIs: generation)

            return resultProducts
        } catch is StoreKitFacade.StorefrontChanged {
            // The facade may observe the switch before this manager. Never
            // reuse the old storefront's cached prices in that window.
            return products
        } catch {
            // Answered but deliberately NOT cached: caching the unenriched
            // catalog would make a transient store outage last the session.
            logger.error("Store products could not be loaded: " + error.message)

            return matchingEnrichment(for: products, generation: generation)
        }
    }

    /// An empty storeId is legal (Stripe- or Play-only) but far more often a
    /// misconfigured row, so it is never swallowed silently.
    private func reportProductsWithoutStoreId(_ products: [Qonversion.Product]) {
        let unlinked: [String] = products.filter { $0.storeId.isEmpty }.map { $0.qonversionId }
        guard !unlinked.isEmpty else { return }

        logger.warning("These products carry no App Store product id and cannot be priced by the store: " + unlinked.joined(separator: ", "))
    }

    /// Unchecked read — callers holding a generation snapshot must use the
    /// checked overload below instead.
    private func persistedCatalog() -> [Qonversion.Product]? {
        return try? localStorage.object(forKey: productsKey, dataType: [Qonversion.Product].self)
    }

    /// The generation check and the read are one step: a user switch between
    /// them would hand the other user's catalog to this caller.
    private func persistedCatalog(ifGenerationIs generation: Int) -> [Qonversion.Product]? {
        lock.lock()
        defer { lock.unlock() }
        guard generation == cacheGeneration else { return nil }

        // Safe under the lock: the unchecked read never takes it.
        return persistedCatalog()
    }

    private func currentGeneration() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return cacheGeneration
    }

    /// The generation check and the write are one step: a user switch landing
    /// between them would resurrect the previous user's catalog.
    private func persist(_ products: [Qonversion.Product], ifGenerationIs generation: Int) {
        lock.lock()
        defer { lock.unlock() }
        guard generation == cacheGeneration else { return }

        localCatalog = products
        try? localStorage.set(products, forKey: productsKey)
    }

    private func store(_ products: [Qonversion.Product], ifGenerationIs generation: Int) {
        lock.lock()
        defer { lock.unlock() }
        guard generation == cacheGeneration else { return }

        _loadedProducts = products
        lastProductsLoadedAt = now()
    }

    func checkTrialIntroEligibility(productIds: [String]) async throws -> [String: Qonversion.IntroEligibilityStatus] {
        // The catalog is a lookup here — it maps a Qonversion id to a store id,
        // nothing more. An unreachable one is the documented ".unknown" case
        // ("the store did not answer, or the id is not in your catalog"), not a
        // reason to fail the whole paywall check.
        var allProducts: [Qonversion.Product] = (try? await products()) ?? []
        if allProducts.isEmpty {
            allProducts = cachedProducts()
        }
        if allProducts.isEmpty {
            logger.warning("Intro eligibility was requested with no products catalog available: every status is .unknown.")
        }

        var result: [String: Qonversion.IntroEligibilityStatus] = [:]
        var storeIdsToCheck: [String: String] = [:]
        for productId in productIds {
            guard let product: Qonversion.Product = allProducts.first(where: { $0.qonversionId == productId }) else {
                // .unknown alone hides a typo: the caller cannot tell "the
                // store would not say" from "not in your catalog at all".
                logger.warning("Intro eligibility was requested for \"" + productId + "\", which is not in the products catalog.")
                result[productId] = .unknown
                continue
            }
            guard product.isStoreProductLinked else {
                result[productId] = .unknown
                continue
            }

            guard product.subscription?.introductoryOffer != nil else {
                result[productId] = .nonIntroOrTrialProduct
                continue
            }

            storeIdsToCheck[productId] = product.storeId
        }

        let facade: StoreKitFacadeInterface = storeKitFacade
        let eligibilities: [String: Qonversion.IntroEligibilityStatus] = await Self.introEligibilities(for: storeIdsToCheck) { storeId in
            await facade.isEligibleForIntroOffer(storeId: storeId)
        }
        eligibilities.forEach { result[$0.key] = $0.value }

        return result
    }

    /// Checks CONCURRENTLY: serial checks made the call as slow as the paywall
    /// is long.
    static func introEligibilities(
        for storeIdsByProductId: [String: String],
        check: @escaping @Sendable (String) async -> Bool?
    ) async -> [String: Qonversion.IntroEligibilityStatus] {
        return await withTaskGroup(of: (String, Qonversion.IntroEligibilityStatus).self) { group in
            for (productId, storeId) in storeIdsByProductId {
                group.addTask {
                    switch await check(storeId) {
                    case .some(true):
                        return (productId, .eligible)
                    case .some(false):
                        return (productId, .ineligible)
                    case .none:
                        return (productId, .unknown)
                    }
                }
            }

            var collected: [String: Qonversion.IntroEligibilityStatus] = [:]
            for await eligibility in group {
                collected[eligibility.0] = eligibility.1
            }

            return collected
        }
    }

    /// Prices, availability and offers are per-storefront and must be refetched
    /// after a change.
    func startObservingStorefrontChanges() {
        // The check and the assignment are one step, or a concurrent second
        // start leaks an observation task.
        lock.lock()
        defer { lock.unlock() }
        guard _storefrontTask == nil else { return }

        _storefrontTask = Task { [weak self] in
            guard let self else { return }
            for await _ in self.storeKitFacade.storefrontUpdates() {
                guard !Task.isCancelled else { return }
                self.dropStoreEnrichment()
            }
        }
    }

    private func dropStoreEnrichment() {
        lock.lock()
        defer { lock.unlock() }
        // Only the enriched copy dies. The generation bump and the cleared task
        // stop a load started before the change from writing the old
        // storefront's prices straight back, or being joined after it.
        cacheGeneration += 1
        storefrontGeneration += 1
        _loadedProducts = []
        _productsTask = nil
        // An emptied catalog must not read as freshly loaded.
        lastProductsLoadedAt = nil
    }

    /// If StoreKit is offline, reuse enrichment from this storefront for matching product IDs.
    private func enriched(_ products: [Qonversion.Product], generation: Int) async -> [Qonversion.Product] {
        do {
            return try await storeEnriched(products)
        } catch is StoreKitFacade.StorefrontChanged {
            return products
        } catch {
            logger.error(error.localizedDescription)
            return matchingEnrichment(for: products, generation: generation)
        }
    }

    private func matchingEnrichment(for catalog: [Qonversion.Product], generation: Int) -> [Qonversion.Product] {
        lock.withLock {
            guard generation == cacheGeneration, sameCatalog(_loadedProducts, catalog) else { return catalog }
            return _loadedProducts
        }
    }

    private func sameCatalog(_ lhs: [Qonversion.Product], _ rhs: [Qonversion.Product]) -> Bool {
        lhs.elementsEqual(rhs) { $0.qonversionId == $1.qonversionId && $0.storeId == $1.storeId }
    }

    private func storeEnriched(_ products: [Qonversion.Product]) async throws -> [Qonversion.Product] {
        let productIds: [String] = products.filter { !$0.storeId.isEmpty }.map { $0.storeId }
        let storeProducts: [StoreProductWrapper] = try await storeKitFacade.products(for: productIds)

        var resultProducts: [Qonversion.Product] = []
        var missingStoreIds: [String] = []

        // Products the store does not know stay in the list unenriched — the
        // catalog is backend-driven.
        for var product in products {
            if let storeProduct: StoreKit.Product = storeProducts.first(where: { $0.id == product.storeId })?.product {
                product.enrich(storeProduct: storeProduct)
            } else if !product.storeId.isEmpty {
                missingStoreIds.append(product.storeId)
            }

            resultProducts.append(product)
        }

        // The half-enriched list IS cached — an unpriceable product is a real
        // state — but it is almost always a misconfiguration, so it is named.
        if !missingStoreIds.isEmpty {
            logger.warning("The App Store returned no product for these ids, so they stay unpriced: " + missingStoreIds.joined(separator: ", "))
        }

        return resultProducts
    }
}

// MARK: - UserChangedObserver

extension ProductsManager: UserChangedObserver {

    func userDidChange() {
        lock.lock()
        defer { lock.unlock() }

        // GET /v4/products has no UID. Keep its raw ID pairs available for
        // offline calculation even if identify precedes the first products()
        // call this launch. Public callers must still refresh for the new user.
        if localCatalog == nil { localCatalog = persistedCatalog() }
        cacheGeneration += 1
        _loadedProducts = []
        // The in-flight load belongs to the previous user — the next caller
        // must start its own.
        _productsTask = nil
        localStorage.removeObject(forKey: productsKey)
        // Freshness belongs to the catalog that just went away.
        lastProductsLoadedAt = nil
    }
}

