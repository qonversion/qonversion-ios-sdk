//
//  EntitlementsManagerTests.swift
//  QonversionUnitTests
//
//  entitlements(): gate → network → cache; on 5xx/connection errors — local
//  calculation over the cached mapping, merged with the cached entitlements,
//  persisted and returned. Other errors are rethrown (production behavior).
//

import XCTest
@testable import Qonversion

final class EntitlementsManagerTests: XCTestCase {

    private var service: MockEntitlementsService!
    private var facade: MockStoreKitFacade!
    private var productsManager: MockProductsManager!
    private var userManager: MockUserManager!
    private var storage: MockLocalStorage!
    private var config: InternalConfig!
    private var manager: EntitlementsManager!

    private let uid = "QON_holder"
    private let now = Date(timeIntervalSince1970: 1_700_000_000)

    override func setUp() {
        super.setUp()
        service = MockEntitlementsService()
        facade = MockStoreKitFacade()
        productsManager = MockProductsManager()
        userManager = MockUserManager()
        storage = MockLocalStorage()
        config = InternalConfig(userId: uid)
        userManager.user = try? JSONDecoder.qonversionTest.decode(
            Qonversion.User.self,
            from: Data(#"{"id": "QON_holder", "created_at": "2023-11-14T22:13:20Z", "environment": "prod"}"#.utf8))
        manager = makeManager()
    }

    private func makeManager(cacheLifetime: TimeInterval = Qonversion.EntitlementsCacheLifetime.month.seconds) -> EntitlementsManager {
        EntitlementsManager(
            entitlementsService: service,
            storeKitFacade: facade,
            productsDataSource: productsManager,
            userManager: userManager,
            userIdProvider: config,
            localStorage: storage,
            cacheLifetime: cacheLifetime,
            logger: LoggerWrapper()
        )
    }

    override func tearDown() {
        manager = nil
        config = nil
        storage = nil
        userManager = nil
        productsManager = nil
        facade = nil
        service = nil
        super.tearDown()
    }

    /// A live entitlement: the expiration must stay in the future, otherwise
    /// the cache read drops it as stale (production parity).
    private func serverEntitlement(id: String, active: Bool = true) -> Qonversion.Entitlement {
        Qonversion.Entitlement(id: id, active: active, source: .appStore, startedDate: now, expirationDate: Date().addingTimeInterval(3600))
    }

    /// An entitlement the SDK can never recalculate locally.
    private func webEntitlement(id: String) -> Qonversion.Entitlement {
        Qonversion.Entitlement(id: id, active: true, source: .stripe, startedDate: now, expirationDate: Date().addingTimeInterval(3600))
    }

    /// What the SDK actually hands to the host: with nothing to serve the
    /// call throws, which is the same observable outcome as "no access".
    private func servedEntitlements() async -> [String: Qonversion.Entitlement] {
        return (try? await manager.entitlements()) ?? [:]
    }

    /// With nothing at all to serve the call must FAIL — an empty success
    /// would be indistinguishable from a genuine "no access" answer.
    private func assertNothingServed(
        _ expectedType: QonversionErrorType,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        do {
            let entitlements: [String: Qonversion.Entitlement] = try await manager.entitlements()
            XCTFail("Expected the error to surface, got \(entitlements)", file: file, line: line)
        } catch let error as QonversionError {
            XCTAssertEqual(error.type, expectedType, file: file, line: line)
        } catch {
            XCTFail("Unexpected error type: \(error)", file: file, line: line)
        }
    }

    private func setupLocalCalculationContext() {
        // A month subscription bought recently + mapping — the local path can grant "premium".
        var product = Qonversion.Product(qonversionId: "pro", storeId: "com.app.pro")
        product.subscription = Qonversion.Product.SubscriptionInfo(
            subscriptionGroupId: "g",
            subscriptionPeriod: Qonversion.Product.SubscriptionPeriod(unit: .month, value: 1)
        )
        productsManager.cachedProductsResult = [product]
        productsManager.cachedMapping = ["pro": ["premium"]]
        facade.currentEntitlementsResult = [
            Qonversion.Transaction(id: "t1", productId: "com.app.pro", purchaseDate: Date().addingTimeInterval(-3600))
        ]
    }

    func testFreshServerGrantAfterRefusalSurvivesOnlyUntilANewerRefusal() async throws {
        let access = TransactionAccess(localStorage: storage)
        let json = #"{"id":"premium","source":"appstore","is_active":true,"store_transactions":[{"transaction_id":"t1","original_transaction_id":"original"}]}"#
        let grant = try JSONDecoder.qonversionTest.decode(Qonversion.Entitlement.self, from: Data(json.utf8))
        service.entitlementsResult = [grant, webEntitlement(id: "web")]
        try access.recordReplay("t1", reportedBy: uid, result: .blocked(since: 0))
        let first = try await manager.entitlements()
        let cached = try await makeManager().entitlements()
        XCTAssertEqual(first["premium"]?.active, true)
        XCTAssertEqual(cached["premium"]?.active, true)
        XCTAssertEqual(service.entitlementsCalls.count, 1)
        XCTAssertTrue(access.snapshot().blocksReport("t1", userId: uid))
        try access.recordReplay("t1", reportedBy: uid, result: .blocked(since: 0))
        let denied = try await makeManager().entitlements()
        XCTAssertNil(denied["premium"])
        XCTAssertEqual(denied["web"]?.active, true)
    }

    func testRefusalWhileFetchingGrantsStillInvalidatesTheCache() async throws {
        let access = TransactionAccess(localStorage: storage)
        access.reject("t1", reportedBy: uid)
        let json = #"{"id":"premium","source":"appstore","is_active":true,"store_transactions":[{"transaction_id":"t1"}]}"#
        service.entitlementsResult = [try JSONDecoder.qonversionTest.decode(Qonversion.Entitlement.self, from: Data(json.utf8))]
        service.onEntitlements = { access.reject("t1") }
        _ = try await manager.entitlements()
        let cached = try await manager.entitlements()
        XCTAssertNil(cached["premium"])
    }

    func testFreshServerGrantAfterRejectionDoesNotAuthorizeOfflineOrAnotherUser() async throws {
        let access = TransactionAccess(localStorage: storage)
        access.reject("t1", reportedBy: uid)
        let json = #"{"id":"premium","source":"appstore","is_active":true,"store_transactions":[{"transaction_id":"t1"}]}"#
        let grant = try JSONDecoder.qonversionTest.decode(Qonversion.Entitlement.self, from: Data(json.utf8))
        service.entitlementsResult = [grant]
        _ = try await manager.entitlements()
        let cached = try await manager.entitlements()
        XCTAssertEqual(cached["premium"]?.active, true)
        let offline = await manager.localFallbackEntitlements(for: [])
        XCTAssertNil(offline["premium"])
        config.userId = "second"
        service.entitlementsResult = []
        let second = try await makeManager().entitlements()
        XCTAssertNil(second["premium"])
    }

    func testServerGrantSurvivesOlderOwnerWithoutTransferringTheTransaction() async throws {
        setupLocalCalculationContext()
        let access = TransactionAccess(localStorage: storage)
        access.confirm("t1", ownerId: "previous")
        manager.userDidChange()
        let json = #"{"id":"premium","source":"appstore","is_active":true,"product":{"product_id":"pro"}}"#
        let grant = try JSONDecoder.qonversionTest.decode(Qonversion.Entitlement.self, from: Data(json.utf8))
        XCTAssertEqual(grant.productId, "pro")
        service.entitlementsResult = [grant, webEntitlement(id: "web")]
        _ = try await manager.entitlements()
        manager.invalidateFreshBackendCache()
        service.error = QonversionError(type: .internal)
        for _ in 0..<2 {
            let offline = try await makeManager().resolvedEntitlements()
            XCTAssertEqual(offline.source, .localCalculation)
            XCTAssertEqual(Set(offline.entitlements.keys), ["premium", "web"])
            XCTAssertEqual(access.owner(of: "t1"), "previous")
        }

        access.confirm("t1", ownerId: "third")
        let transferred = try await makeManager().entitlements()
        XCTAssertEqual(Set(transferred.keys), ["web"])
    }

    func testServerTransactionGrantIgnoresOnlyEarlierOwnershipForTheSameUser() async throws {
        let access = TransactionAccess(localStorage: storage)
        access.confirm("t1", ownerId: "previous")
        let json = #"{"id":"premium","source":"appstore","is_active":true,"store_transactions":[{"transaction_id":"t1"}]}"#
        let grant = try JSONDecoder.qonversionTest.decode(Qonversion.Entitlement.self, from: Data(json.utf8))
        XCTAssertEqual(grant.transactions.first?.transactionId, "t1")
        service.entitlementsResult = [grant]
        _ = try await manager.entitlements()
        access.confirm("unrelated", ownerId: "other")
        let fresh = try await makeManager().entitlements()
        XCTAssertEqual(fresh["premium"]?.active, true)
        XCTAssertEqual(service.entitlementsCalls.count, 1)
        let offline = await makeManager().localFallbackEntitlements(for: [])
        XCTAssertEqual(offline["premium"]?.active, true)
        XCTAssertEqual(access.owner(of: "t1"), "previous")

        access.reject("t1")
        let denied = try await makeManager().entitlements()
        XCTAssertNil(denied["premium"])
    }

    func testServerGrantCannotFollowAnotherUserBeforeCacheCleanup() async throws {
        service.entitlementsResult = [serverEntitlement(id: "premium")]
        _ = try await manager.entitlements()
        config.userId = "second"
        service.entitlementsResult = []
        let next = try await makeManager().entitlements()
        XCTAssertNil(next["premium"])
        XCTAssertEqual(service.entitlementsCalls, [uid, "second"])
    }

    func testConfirmationDuringGetIsNewerThanTheCachedGrant() async throws {
        setupLocalCalculationContext()
        let access = TransactionAccess(localStorage: storage)
        service.entitlementsResult = [serverEntitlement(id: "premium")]
        service.onEntitlements = { access.confirm("t1", ownerId: "other") }
        _ = try await manager.entitlements()
        let offline = await manager.localFallbackEntitlements(for: facade.currentEntitlementsResult)
        XCTAssertNil(offline["premium"])
    }

    func testOriginalRefusalOutweighsServerGrantForEitherOwner() async throws {
        setupLocalCalculationContext()
        let access = TransactionAccess(localStorage: storage)
        let renewal = Qonversion.Transaction(id: "renewal", originalId: "original", productId: "com.app.pro", purchaseDate: Date())
        for owner in [uid, "other"] {
            manager.userDidChange()
            access.confirm("original", ownerId: owner)
            access.reject("original")
            service.entitlementsResult = [serverEntitlement(id: "premium")]
            _ = try await manager.entitlements()
            let offline = await manager.localFallbackEntitlements(for: [renewal])
            XCTAssertNil(offline["premium"], owner)
        }
    }

    func testQueuedOriginalCannotInvalidateLegacyAccess() async throws {
        setupLocalCalculationContext()
        manager.userDidChange()
        let access = TransactionAccess(localStorage: storage)
        access.bindIfUnknown("original", to: "other")
        let renewal = Qonversion.Transaction(id: "renewal", originalId: "original", productId: "com.app.pro", purchaseDate: Date())
        try storage.set(["premium": serverEntitlement(id: "premium")], forKey: "qonversion.keys.entitlements")
        storage.set(double: Date().timeIntervalSince1970, forKey: "qonversion.keys.entitlementsTimestamp")
        XCTAssertFalse(access.snapshot().allows(renewal, userId: uid))
        let offline = await manager.localFallbackEntitlements(for: [renewal])
        XCTAssertEqual(offline["premium"]?.active, true)
    }

    func testLegacyGrantWithoutTransactionIdsExcludesAnotherOwnersRenewal() async throws {
        setupLocalCalculationContext()
        let cached = Qonversion.Entitlement(id: "premium", active: true, source: .appStore,
            startedDate: now, expirationDate: Date().addingTimeInterval(3600), productId: "pro")
        storage.set(double: Date().timeIntervalSince1970 - 7200, forKey: "qonversion.keys.entitlementsBackendTimestamp")
        try storage.set(["premium": cached, "web": webEntitlement(id: "web")], forKey: "qonversion.keys.entitlements")
        service.error = QonversionError(type: .internal)
        let access = TransactionAccess(localStorage: storage)
        access.bindIfUnknown("original", to: "other")
        access.userDidChange()
        try access.recordReplay("original", reportedBy: "other", result: .accepted(ownerId: "other"))
        let renewal = Qonversion.Transaction(id: "renewal", originalId: "original", productId: "com.app.pro", purchaseDate: Date())
        facade.currentEntitlementsResult = [renewal]
        XCTAssertFalse(access.snapshot().allows(renewal, userId: uid))
        let served = try await makeManager().resolvedEntitlements()
        XCTAssertEqual(served.source, .localCalculation)
        XCTAssertEqual(Set(served.entitlements.keys), ["web"])
    }

    func testOfflineMergeRechecksPurchaseOwnerBeforeCachingOrServing() async throws {
        setupLocalCalculationContext()
        service.entitlementsResult = [webEntitlement(id: "web")]
        _ = try await manager.entitlements()
        let access = TransactionAccess(localStorage: storage)
        var cacheReads = 0
        storage.onDoubleRead = { key in
            guard key == "qonversion.keys.entitlementsBackendTimestamp" else { return }
            cacheReads += 1
            // Context construction reads once. The merge then reads the cache
            // after taking its ownership snapshot, before committing the grant.
            if cacheReads == 2 { access.confirm("t1", ownerId: "another-user") }
        }
        let served = await manager.localFallbackEntitlements(for: facade.currentEntitlementsResult)
        XCTAssertGreaterThanOrEqual(cacheReads, 2)
        XCTAssertEqual(Set(served.keys), ["web"])
        let cached = try storage.object(forKey: "qonversion.keys.entitlements", dataType: [String: Qonversion.Entitlement].self)
        XCTAssertEqual(Set(try XCTUnwrap(cached).keys), ["web"])
    }

    func testExcludedTransactionCannotHideAnUnresolvedPurchase() async throws {
        service.error = QonversionError(type: .internal)
        let access = TransactionAccess(localStorage: storage)
        access.confirm("foreign", ownerId: "previous")
        access.confirm("owned", ownerId: uid)
        let foreign = Qonversion.Transaction(id: "foreign", productId: "store.other", purchaseDate: Date())
        let owned = Qonversion.Transaction(id: "owned", productId: "store.current", purchaseDate: Date())
        facade.currentEntitlementsResult = [foreign, owned]
        await assertNothingServed(.internal)

        // All rights have now been explicitly ruled out. No mapping is needed.
        access.reject("owned")
        let excluded = try await manager.resolvedEntitlements()
        XCTAssertTrue(excluded.entitlements.isEmpty)
        XCTAssertEqual(excluded.source, .localCalculation)
    }

    func testRestoredRenewalAllowsNextOfflineRenewalOnlyForItsConfirmedOwner() async throws {
        try await checkOfflineRenewal(.restore)
    }

    func testConfirmedPaymentAllowsNextOfflineRenewalOnlyForItsConfirmedOwner() async throws {
        try await checkOfflineRenewal(.purchase)
    }

    func testObservedRenewalAllowsNextOfflineRenewalOnlyForItsConfirmedOwner() async throws {
        try await checkOfflineRenewal(.initialization)
    }

    func testHandedRenewalAllowsNextOfflineRenewalOnlyForItsConfirmedOwner() async throws {
        try await checkOfflineRenewal(.handleStoreKit2Transactions)
    }

    private func checkOfflineRenewal(_ trigger: RequestTrigger) async throws {
        setupLocalCalculationContext()
        manager.userDidChange()
        config.launchMode = .subscriptionManagement
        let access = TransactionAccess(localStorage: storage)
        let reports = MockPurchasesService()
        reports.reportedOwnerUserId = uid
        userManager.identityUserId = { [uid] in uid }
        let purchases = PurchasesManager(
            purchasesService: reports, storeKitFacade: facade, userManager: userManager,
            entitlementsManager: manager, userIdProvider: config, launchModeProvider: config,
            purchaseAssociationsStorage: PurchaseAssociationsStorage(localStorage: storage),
            localStorage: storage, reportsGate: TransactionReportsGate(), logger: LoggerWrapper())
        func tx(_ id: String, _ days: Double) -> Qonversion.Transaction {
            Qonversion.Transaction(id: id, originalId: "O", productId: "com.app.pro", storeProductType: .autoRenewable,
                                   purchaseDate: Date().addingTimeInterval(-days * 86400), jws: "proof")
        }
        service.entitlementsResult = []
        let paid = tx("N", 32)
        switch trigger {
        case .restore:
            facade.restoreResult = [tx("O", 64), paid]
            _ = try await purchases.restore()
        case .purchase:
            facade.purchaseResult = paid
            _ = try await purchases.purchase(.init(qonversionId: "pro", storeId: paid.productId), options: nil)
        case .initialization:
            facade.unfinishedTransactionsResult = [paid]
            await purchases.processUnfinishedTransactions()
        case .handleStoreKit2Transactions:
            _ = await purchases.handle(transactions: [paid])
        default: XCTFail("Unexpected report source")
        }
        XCTAssertEqual(reports.sentTransactions.map(\.transaction.id), ["N"])
        XCTAssertNil(access.owner(of: "O"))
        let next = tx("N+1", 1)
        facade.currentEntitlementsResult = [next]
        facade.unfinishedTransactionsResult = [next]
        let failure = QonversionError(type: .internal, additionalInfo: [ErrorConstants.statusCodeKey.rawValue: 503])
        reports.error = failure
        service.error = failure
        await purchases.processUnfinishedTransactions()
        XCTAssertEqual(reports.sentTransactions.map(\.transaction.id), ["N", "N+1"])
        manager.invalidateFreshBackendCache()
        let after = await servedEntitlements()
        XCTAssertEqual(after["premium"]?.active, true)
        XCTAssertFalse(access.snapshot().allows(next, userId: "other"))
        XCTAssertFalse(access.snapshot().allows(tx("O", 64), userId: uid))
        access.confirm("O", ownerId: "other")
        XCTAssertFalse(access.snapshot().allows(next, userId: uid))
        XCTAssertTrue(access.snapshot().allows(next, userId: "other"))
    }

    func testAutomaticPaymentsCannotReplaceAnotherOwnersChainOrBypassRefusals() throws {
        let assembly = MiscAssembly(apiKey: "test", userDefaults: TestDefaults.makeIsolated(), internalConfig: config)
        let access = TransactionAccess(localStorage: assembly.localStorage())
        access.userDidChange()
        let paid = Qonversion.Transaction(id: "paid", originalId: "O", storeProductType: .autoRenewable,
                                         purchaseDate: Date(timeIntervalSince1970: 1_700_000_000.123))
        let next = Qonversion.Transaction(id: "next", originalId: "O", storeProductType: .autoRenewable)
        try access.recordHistory("paid", reportedBy: uid, transaction: paid)
        XCTAssertFalse(access.snapshot().allows(next, userId: uid))
        XCTAssertTrue(access.confirm("paid", ownerId: uid, transaction: paid, paymentOriginalId: "O"))
        let reopened = TransactionAccess(localStorage: assembly.localStorage())
        XCTAssertTrue(reopened.snapshot().allows(next, userId: uid))
        let unrelated = Qonversion.Transaction(id: "other", originalId: "O", storeProductType: .consumable)
        XCTAssertFalse(reopened.snapshot().allows(unrelated, userId: uid))

        try reopened.recordReplay("late", reportedBy: "other", result: .accepted(ownerId: "other"), paymentOriginalId: "O")
        XCTAssertFalse(reopened.snapshot().allows(next, userId: "other"))
        XCTAssertTrue(reopened.snapshot().allows(next, userId: uid))
        reopened.reject("paid")
        try reopened.recordReplay("late2", reportedBy: uid, result: .accepted(ownerId: uid), paymentOriginalId: "O")
        XCTAssertFalse(reopened.snapshot().allows(next, userId: uid))
    }

    func testPaymentLinkPreservesUnswitchedRenewalFallbackRegardlessOfRefusalOrder() {
        let next = Qonversion.Transaction(id: "next", originalId: "O", storeProductType: .autoRenewable)
        for refuseBefore in [true, false] {
            for refusal in ["O", "N"] {
                let access = TransactionAccess(localStorage: MockLocalStorage())
                if refuseBefore { access.reject(refusal) }
                access.confirm("N", ownerId: uid, paymentOriginalId: "O")
                if !refuseBefore { access.reject(refusal) }
                XCTAssertTrue(access.snapshot().allows(next, userId: uid))
                access.userDidChange()
                XCTAssertFalse(access.snapshot().allows(next, userId: "other"))
                if refusal == "O" || !refuseBefore {
                    XCTAssertFalse(access.snapshot().allows(next, userId: uid))
                }
            }
        }
        let restored = TransactionAccess(localStorage: MockLocalStorage())
        restored.confirm("N", ownerId: uid, restoredOriginalId: "O")
        restored.confirm("later", ownerId: uid, paymentOriginalId: "O")
        restored.reject("N")
        XCTAssertFalse(restored.snapshot().allows(next, userId: uid))
    }

    func testOlderQueuedReportsPreserveNewerSubscriptionAtCapacity() throws {
        for history in [true, false] {
            let storage = MockLocalStorage()
            let access = TransactionAccess(localStorage: storage)
            var state = TransactionAccess.State()
            state.recent = ["paid"] + (1...999).map { String($0) }
            state.subscriptionDates = ["paid": 20]
            state.confirm("paid", userId: uid, ownerId: uid, restoredOriginalId: nil, paymentOriginalId: "O")
            try storage.set(state, forKey: TransactionAccess.storageKey)
            let date = Date(timeIntervalSince1970: 10)
            if history {
                try access.recordHistory("older", reportedBy: uid, purchaseDate: date)
            } else {
                try access.recordReplay("older", reportedBy: uid, result: .accepted(ownerId: uid), paymentOriginalId: "O", purchaseDate: date)
            }
            let next = Qonversion.Transaction(id: "next", originalId: "O", storeProductType: .autoRenewable)
            XCTAssertTrue(access.snapshot().allows(next, userId: uid))
            XCTAssertFalse(access.snapshot().allows(next, userId: "other"))
            XCTAssertEqual(access.snapshot().recent.count, 1000)
        }
    }

    func testDelayedPaymentCannotReplaceNewerRenewalEvidence() throws {
        let access = TransactionAccess(localStorage: storage)
        access.userDidChange()
        func renewal(_ id: String, _ date: TimeInterval) -> Qonversion.Transaction {
            .init(id: id, originalId: "O", storeProductType: .autoRenewable, purchaseDate: Date(timeIntervalSince1970: date))
        }
        access.confirm("paid", ownerId: uid, restoredOriginalId: "O", transaction: renewal("paid", 20))
        access.confirm("older", ownerId: uid, transaction: renewal("older", 10), paymentOriginalId: "O")
        access.reject("older")
        let next = renewal("next", 40)
        XCTAssertTrue(access.snapshot().allows(next, userId: uid))
        try access.recordReplay("undated", reportedBy: uid, result: .accepted(ownerId: uid), paymentOriginalId: "O")
        access.reject("undated")
        XCTAssertTrue(access.snapshot().allows(next, userId: uid))

        access.confirm("newer", ownerId: uid, transaction: renewal("newer", 30), paymentOriginalId: "O")
        access.reject("paid")
        XCTAssertTrue(access.snapshot().allows(next, userId: uid))
        access.reject("newer")
        XCTAssertFalse(access.snapshot().allows(next, userId: uid))
    }

    func testRestoredRenewalCannotOverrideDenialsOrOutliveItsJournalEntry() {
        let access = TransactionAccess(localStorage: storage)
        access.userDidChange()
        let next = Qonversion.Transaction(id: "next", originalId: "O", productId: "pro", storeProductType: .autoRenewable)
        access.confirm("N", ownerId: uid, restoredOriginalId: "O")
        XCTAssertTrue(access.snapshot().allows(next, userId: uid))
        access.confirm("N", ownerId: uid)
        XCTAssertTrue(access.snapshot().allows(next, userId: uid))
        let unrelated = Qonversion.Transaction(id: "new", originalId: "another", productId: "pro", storeProductType: .autoRenewable)
        XCTAssertFalse(access.snapshot().allows(unrelated, userId: uid))
        access.reject("N")
        XCTAssertFalse(access.snapshot().allows(next, userId: uid))
        access.confirm("N", ownerId: uid, restoredOriginalId: "O")
        access.reject("O")
        XCTAssertFalse(access.snapshot().allows(next, userId: uid))
        var state = access.snapshot()
        for i in 0..<1000 { state.remember("unrelated-\(i)") }
        XCTAssertNil(state.restoredRenewals?["O"])
        XCTAssertFalse(state.allows(next, userId: uid))
    }

    func testOfflineRenewalInheritsKnownExclusionUnlessItHasItsOwnOwner() async throws {
        setupLocalCalculationContext()
        service.error = QonversionError(type: .internal)
        let access = TransactionAccess(localStorage: storage)
        access.confirm("original", ownerId: "other")
        facade.currentEntitlementsResult = [
            Qonversion.Transaction(id: "renewal", originalId: "original", productId: "com.app.pro", purchaseDate: Date())
        ]

        let excluded = try await manager.resolvedEntitlements()
        XCTAssertTrue(excluded.entitlements.isEmpty)
        XCTAssertEqual(excluded.source, .localCalculation)

        access.confirm("renewal", ownerId: uid)
        let owned = try await manager.resolvedEntitlements()
        XCTAssertEqual(owned.entitlements["premium"]?.active, true)
    }

    func testOfflineForeignRenewalDoesNotResolveUnknownOrQueuedTransactions() async {
        service.error = QonversionError(type: .internal)
        let access = TransactionAccess(localStorage: storage)
        access.userDidChange()
        access.confirm("original", ownerId: "other")
        let foreign = Qonversion.Transaction(id: "renewal", originalId: "original", productId: "store.foreign", purchaseDate: Date())
        let unresolved = Qonversion.Transaction(id: "pending", productId: "store.pending", purchaseDate: Date())
        facade.currentEntitlementsResult = [foreign, unresolved]
        await assertNothingServed(.internal)
        access.bindIfUnknown("pending", to: uid)
        await assertNothingServed(.internal)

        access.bindIfUnknown("renewal", to: uid)
        facade.currentEntitlementsResult = [foreign]
        await assertNothingServed(.internal)

        // A replay reservation for another UID is not an ownership verdict.
        access.bindIfUnknown("reserved", to: "other")
        facade.currentEntitlementsResult = [
            Qonversion.Transaction(id: "reserved", productId: "store.pending", purchaseDate: Date())
        ]
        await assertNothingServed(.internal)
    }

    func testOfflineForeignRenewalPreservesIndependentCachedAccess() async throws {
        setupLocalCalculationContext()
        service.entitlementsResult = [webEntitlement(id: "premium"), serverEntitlement(id: "independent")]
        _ = try await manager.entitlements()
        manager.invalidateFreshBackendCache()
        service.error = QonversionError(type: .internal)
        TransactionAccess(localStorage: storage).confirm("original", ownerId: "other")
        facade.currentEntitlementsResult = [
            Qonversion.Transaction(id: "renewal", originalId: "original", productId: "com.app.pro", purchaseDate: Date())
        ]

        let served = try await manager.resolvedEntitlements()
        XCTAssertEqual(served.source, .localCalculation)
        XCTAssertEqual(served.entitlements["premium"]?.source, .stripe)
        XCTAssertEqual(served.entitlements["independent"]?.active, true)
    }

    func testEvictedRejectionCannotResurrectAnOfflineGrant() async throws {
        setupLocalCalculationContext()
        let access = TransactionAccess(localStorage: storage)
        access.bindIfUnknown("t1", to: uid, directPurchase: true)
        service.entitlementsResult = [webEntitlement(id: "independent")]
        _ = try await manager.entitlements()
        let first = await manager.localFallbackEntitlements(for: facade.currentEntitlementsResult)
        XCTAssertEqual(Set(first.keys), ["premium", "independent"])
        access.reject("t1")

        // Fill the journal in memory to avoid 1000 JSON round trips.
        var state = access.snapshot()
        for index in 1...1000 { state.remember("other-\(index)") }
        XCTAssertFalse(state.denials.contains("t1"))
        XCTAssertNil(state.owners["t1"])
        try storage.set(state, forKey: TransactionAccess.storageKey)

        let fresh = try await makeManager().entitlements()
        XCTAssertEqual(Set(fresh.keys), ["independent"])
        let offline = await makeManager().localFallbackEntitlements(for: facade.currentEntitlementsResult)
        XCTAssertEqual(Set(offline.keys), ["independent"])
    }

    func testUnreadableJournalAfterUserSwitchCannotGrantUnknownPurchases() async throws {
        setupLocalCalculationContext()
        let access = TransactionAccess(localStorage: storage)
        access.confirm("t1", ownerId: "previous")
        manager.userDidChange()
        try storage.set(["owners": ["t1": "previous"]], forKey: TransactionAccess.storageKey)

        let incompatible = await makeManager().localFallbackEntitlements(for: facade.currentEntitlementsResult)
        XCTAssertNil(incompatible["premium"])
        storage.set(string: "damaged", forKey: TransactionAccess.storageKey)
        let damaged = await makeManager().localFallbackEntitlements(for: facade.currentEntitlementsResult)
        XCTAssertNil(damaged["premium"])

        // Rewriting the journal must not silently restore first-install trust.
        access.confirm("other", ownerId: uid)
        let unrelated = await makeManager().localFallbackEntitlements(for: facade.currentEntitlementsResult)
        XCTAssertNil(unrelated["premium"])
        access.confirm("t1", ownerId: uid)
        let confirmed = await makeManager().localFallbackEntitlements(for: facade.currentEntitlementsResult)
        XCTAssertEqual(confirmed["premium"]?.active, true)
    }

    func testUnreadableJournalAndSourcesCannotRestoreCachedLocalAccess() async throws {
        setupLocalCalculationContext()
        manager.userDidChange()
        let access = TransactionAccess(localStorage: storage)
        access.confirm("t1", ownerId: uid)
        service.entitlementsResult = [webEntitlement(id: "web")]
        _ = try await manager.entitlements()
        let cached = await manager.localFallbackEntitlements(for: facade.currentEntitlementsResult)
        XCTAssertEqual(Set(cached.keys), ["premium", "web"])

        try storage.set("bad data", forKey: TransactionAccess.storageKey)
        let brokenJournal = try await makeManager().entitlements()
        XCTAssertEqual(Set(brokenJournal.keys), ["web"])
        access.reject("t1")
        // Earlier Swift caches kept the transaction IDs in a separate index.
        try storage.set(cached, forKey: "qonversion.keys.entitlements")
        try storage.set(["old", "format"], forKey: TransactionAccess.localGrantsKey)
        let brokenSources = try await makeManager().entitlements()
        XCTAssertEqual(Set(brokenSources.keys), ["web"])
        let offline = await makeManager().localFallbackEntitlements(for: [])
        XCTAssertEqual(Set(offline.keys), ["web"])
    }

    func testMissingJournalOnCleanInstallStillAllowsOfflineCalculation() async {
        setupLocalCalculationContext()
        let first = await manager.localFallbackEntitlements(for: facade.currentEntitlementsResult)
        XCTAssertEqual(first["premium"]?.active, true)
        let relaunched = await makeManager().localFallbackEntitlements(for: [])
        XCTAssertEqual(relaunched["premium"]?.active, true)
    }

    func testRejectionAlsoContradictsAnOlderAppStoreCacheWithoutTransactionIds() async throws {
        setupLocalCalculationContext()
        service.entitlementsResult = [serverEntitlement(id: "premium"), webEntitlement(id: "web")]
        _ = try await manager.entitlements()
        TransactionAccess(localStorage: storage).reject("t1")

        let result = await manager.localFallbackEntitlements(for: facade.currentEntitlementsResult)
        XCTAssertEqual(Set(result.keys), ["web"])
    }

    func testRejectionDropsTheLocalGrantWithoutStoreDataAndPreservesIndependentAccess() async throws {
        setupLocalCalculationContext()
        service.entitlementsResult = [webEntitlement(id: "web")]
        _ = try await manager.entitlements()
        let cached = await manager.localFallbackEntitlements(for: facade.currentEntitlementsResult)
        XCTAssertEqual(Set(cached.keys), ["premium", "web"])

        TransactionAccess(localStorage: storage).reject("t1")
        let fresh = try await makeManager().entitlements()
        XCTAssertEqual(Set(fresh.keys), ["web"])
        let offline = await makeManager().localFallbackEntitlements(for: [])
        XCTAssertEqual(Set(offline.keys), ["web"])
    }

    func testCachedRenewalFollowsItsOriginalOwnerEvenWithoutStoreKitData() async throws {
        setupLocalCalculationContext()
        service.entitlementsResult = [webEntitlement(id: "web")]
        _ = try await manager.entitlements()
        let renewal = Qonversion.Transaction(id: "renewal", originalId: "original", productId: "com.app.pro",
                                             purchaseDate: Date().addingTimeInterval(-3600))
        let cached = await manager.localFallbackEntitlements(for: [renewal])
        XCTAssertEqual(Set(cached.keys), ["premium", "web"])
        let access = TransactionAccess(localStorage: storage)
        access.confirm("original", ownerId: "other")
        XCTAssertFalse(access.snapshot().allows(renewal, userId: uid))

        let fresh = try await makeManager().entitlements()
        XCTAssertEqual(Set(fresh.keys), ["web"])
        let offline = await makeManager().localFallbackEntitlements(for: [])
        XCTAssertEqual(Set(offline.keys), ["web"])
        let recalculated = await makeManager().localFallbackEntitlements(for: [renewal])
        XCTAssertEqual(Set(recalculated.keys), ["web"])
    }

    func testLegacyCachedRenewalLearnsItsOriginalFromStoreKitBeforeMerging() async throws {
        setupLocalCalculationContext()
        try storage.set(["premium": serverEntitlement(id: "premium")], forKey: "qonversion.keys.entitlements")
        try storage.set(["premium": "renewal"], forKey: TransactionAccess.localGrantsKey)
        storage.set(double: Date().timeIntervalSince1970, forKey: "qonversion.keys.entitlementsTimestamp")
        TransactionAccess(localStorage: storage).confirm("original", ownerId: "other")
        let renewal = Qonversion.Transaction(id: "renewal", originalId: "original", productId: "com.app.pro",
                                             purchaseDate: Date().addingTimeInterval(-3600))

        let result = await manager.localFallbackEntitlements(for: [renewal])
        XCTAssertNil(result["premium"])
    }

    func testAnExplicitOwnerForTheRenewalTakesPrecedenceOverTheOriginalOwner() async {
        setupLocalCalculationContext()
        let renewal = Qonversion.Transaction(id: "renewal", originalId: "original", productId: "com.app.pro",
                                             purchaseDate: Date().addingTimeInterval(-3600))
        let access = TransactionAccess(localStorage: storage)
        access.confirm("original", ownerId: "other")
        access.confirm("renewal", ownerId: uid)
        let calculated = await manager.localFallbackEntitlements(for: [renewal])
        XCTAssertEqual(calculated["premium"]?.active, true)
        let offline = await makeManager().localFallbackEntitlements(for: [])
        XCTAssertEqual(offline["premium"]?.active, true)
        access.reject("renewal")
        let denied = await makeManager().localFallbackEntitlements(for: [])
        XCTAssertNil(denied["premium"])
    }

    func testInterruptedLocalReplacementKeepsTheOriginalTransactionForDenial() async throws {
        setupLocalCalculationContext()
        service.entitlementsResult = [webEntitlement(id: "web")]
        _ = try await manager.entitlements()
        let cached = await manager.localFallbackEntitlements(for: facade.currentEntitlementsResult)
        XCTAssertEqual(Set(cached.keys), ["premium", "web"])
        let original = try XCTUnwrap(storage.data(forKey: "qonversion.keys.entitlements"))

        // A longer purchase wins the merge. Force JSONEncoder to fail at the
        // grant write, leaving only the preceding writes in storage.
        let replacement = Qonversion.Transaction(
            id: "t2", productId: "com.app.pro", purchaseDate: Date(timeIntervalSince1970: .infinity)
        )
        let merged = await manager.localFallbackEntitlements(for: [replacement])
        XCTAssertEqual(merged["premium"]?.startedDate, replacement.purchaseDate)
        XCTAssertEqual(storage.data(forKey: "qonversion.keys.entitlements"), original)

        TransactionAccess(localStorage: storage).reject("t1")
        let fresh = try await makeManager().entitlements()
        XCTAssertEqual(service.entitlementsCalls.count, 1)
        XCTAssertEqual(Set(fresh.keys), ["web"])
        let offline = await makeManager().localFallbackEntitlements(for: [])
        XCTAssertEqual(Set(offline.keys), ["web"])
    }

    func testInterruptedBackendReplacementPreservesOldSwiftSourcesUntilSuccess() async throws {
        let key = "qonversion.keys.entitlements"
        let old = ["premium": serverEntitlement(id: "premium"), "web": webEntitlement(id: "web")]
        try storage.set(old, forKey: key)
        try storage.set(["premium": "t1"], forKey: TransactionAccess.localGrantsKey)
        storage.set(double: Date().timeIntervalSince1970, forKey: "qonversion.keys.entitlementsTimestamp")
        let original = try XCTUnwrap(storage.data(forKey: key))

        service.entitlementsResult = [Qonversion.Entitlement(
            id: "new", active: true, source: .appStore, expirationDate: Date(timeIntervalSince1970: .infinity)
        )]
        _ = try await manager.entitlements()
        XCTAssertEqual(storage.data(forKey: key), original)
        TransactionAccess(localStorage: storage).reject("t1")
        let offline = await makeManager().localFallbackEntitlements(for: [])
        XCTAssertEqual(Set(offline.keys), ["web"])

        // A complete backend answer owns the same permission independently.
        service.entitlementsResult = [serverEntitlement(id: "premium")]
        _ = try await makeManager().entitlements()
        let fresh = try await makeManager().entitlements()
        XCTAssertEqual(service.entitlementsCalls.count, 2)
        XCTAssertEqual(Set(fresh.keys), ["premium"])
        let relaunched = await makeManager().localFallbackEntitlements(for: [])
        XCTAssertEqual(Set(relaunched.keys), ["premium"])
    }

    func testQueuedRestoreDoesNotGrantUnknownPurchaseAfterSwitchButAnAcknowledgementDoes() async {
        setupLocalCalculationContext()
        manager.userDidChange()
        let access = TransactionAccess(localStorage: storage)
        access.bindIfUnknown("t1", to: uid)
        let queued = await manager.localFallbackEntitlements(for: facade.currentEntitlementsResult)
        XCTAssertNil(queued["premium"])
        access.confirm("t1", ownerId: uid)
        let accepted = await manager.localFallbackEntitlements(for: facade.currentEntitlementsResult)
        XCTAssertEqual(accepted["premium"]?.active, true)
    }

    func testBuyingOfflineAfterSwitchStillGrantsTheCurrentUsersPurchase() async {
        setupLocalCalculationContext()
        manager.userDidChange()
        TransactionAccess(localStorage: storage).bindIfUnknown("t1", to: uid, directPurchase: true)
        let result = await manager.localFallbackEntitlements(for: facade.currentEntitlementsResult)
        XCTAssertEqual(result["premium"]?.active, true)
    }

    // MARK: - Network success

    func testSuccessReturnsEntitlementsKeyedByIdAndCaches() async throws {
        service.entitlementsResult = [serverEntitlement(id: "premium"), serverEntitlement(id: "extra")]

        let entitlements = try await manager.entitlements()

        XCTAssertEqual(userManager.obtainUserCallsCount, 1)
        XCTAssertEqual(service.entitlementsCalls, [uid])
        XCTAssertEqual(Set(entitlements.keys), ["premium", "extra"])

        // Cached: a follow-up local-calculation path can read them back.
        service.error = QonversionError(type: .internal)
        setupLocalCalculationContext()
        let fallback = try await manager.entitlements()
        XCTAssertTrue(fallback.keys.contains("extra"), "cached server entitlements must participate in the fallback")
    }

    // MARK: - Local calculation eligibility

    func testInternalErrorTriggersLocalCalculation() async throws {
        service.error = QonversionError(type: .internal)          // 5xx
        setupLocalCalculationContext()

        let entitlements = try await manager.entitlements()

        XCTAssertEqual(entitlements["premium"]?.active, true)
        XCTAssertEqual(entitlements["premium"]?.source, .appStore)
    }

    func testConnectionErrorTriggersLocalCalculation() async throws {
        service.error = QonversionError(type: .invalidResponse, error: URLError(.notConnectedToInternet))
        setupLocalCalculationContext()

        let entitlements = try await manager.entitlements()

        XCTAssertEqual(entitlements["premium"]?.active, true)
    }

    func testAnyErrorIsAnsweredFromTheLocalFallbackWhenItHasSomethingToServe() async throws {
        // Production parity: the cache and the StoreKit calculation answer on
        // ANY launch failure — a 401/403/429 must not drop the user's access.
        service.error = QonversionError(type: .critical)          // 401/402/403
        setupLocalCalculationContext()

        let entitlements = try await manager.entitlements()

        XCTAssertEqual(entitlements["premium"]?.active, true)
        XCTAssertEqual(service.entitlementsCalls, [uid], "the fallback answers a FAILED request — it may not replace it")
    }

    func testErrorIsRethrownWhenTheLocalFallbackHasNothingToServe() async {
        service.error = QonversionError(type: .critical)
        facade.currentEntitlementsResult = []

        await assertNothingServed(.critical)
    }

    func testGateFailureIsAnsweredFromTheLocalFallbackWithoutServiceCall() async throws {
        // The user gate must not short-circuit the fault-tolerance path: an
        // offline first call still has the cache and the store to answer from.
        userManager.error = MockError.stubbed
        setupLocalCalculationContext()

        let entitlements = try await manager.entitlements()

        XCTAssertEqual(entitlements["premium"]?.active, true)
        XCTAssertTrue(service.entitlementsCalls.isEmpty, "no request may go out without a backend user")
    }

    func testGateFailureIsRethrownWhenTheLocalFallbackIsEmpty() async {
        userManager.error = MockError.stubbed
        facade.currentEntitlementsResult = []

        do {
            let entitlements: [String: Qonversion.Entitlement] = try await manager.entitlements()
            XCTFail("Expected the gate error to be rethrown, got \(entitlements)")
        } catch {
            XCTAssertEqual(error as? MockError, MockError.stubbed, "the gate's own error must reach the caller unwrapped")
        }

        XCTAssertTrue(service.entitlementsCalls.isEmpty)
    }

    // MARK: - cache lifetime is measured from the last backend answer

    func testPermanentFailureCannotKeepTheCacheAliveForever() async throws {
        // The local fallback persists what it merged; refreshing the lifetime
        // timestamp there would mean an endlessly failing backend (revoked
        // key, permanent 401) keeps a lapsed user premium forever.
        manager = makeManager(cacheLifetime: Qonversion.EntitlementsCacheLifetime.week.seconds)
        service.entitlementsResult = [serverEntitlement(id: "premium")]
        _ = try await manager.entitlements()

        service.error = QonversionError(type: .critical)                        // permanent 401
        facade.currentEntitlementsResult = []

        // Six days in: still inside the lifetime, so the cached answer is
        // served — and that very call persists the merge result.
        let sixDaysAgo: TimeInterval = Date().timeIntervalSince1970 - 6 * 24 * 60 * 60
        storage.set(double: sixDaysAgo, forKey: "qonversion.keys.entitlementsBackendTimestamp")
        let served: [String: Qonversion.Entitlement] = await servedEntitlements()
        XCTAssertTrue(served.keys.contains("premium"))

        // The clock must keep running: serving from the cache is not a
        // backend answer and may not push the lifetime forward.
        XCTAssertEqual(storage.double(forKey: "qonversion.keys.entitlementsBackendTimestamp"), sixDaysAgo,
                       "a failing backend that keeps refreshing the lifetime would keep a lapsed user premium forever")

        // Two days later the lifetime has elapsed and the cache goes cold.
        storage.set(double: sixDaysAgo - 2 * 24 * 60 * 60, forKey: "qonversion.keys.entitlementsBackendTimestamp")

        await assertNothingServed(.critical)
    }

    func testBackendSuccessRefreshesTheLifetimeTimestamp() async throws {
        service.entitlementsResult = [serverEntitlement(id: "premium")]

        _ = try await manager.entitlements()

        let backendTimestamp: TimeInterval = storage.double(forKey: "qonversion.keys.entitlementsBackendTimestamp")
        XCTAssertGreaterThan(backendTimestamp, 0)
        XCTAssertLessThan(abs(backendTimestamp - Date().timeIntervalSince1970), 5)
    }

    func testLocalFallbackDoesNotRefreshTheLifetimeTimestamp() async throws {
        service.entitlementsResult = [serverEntitlement(id: "premium")]
        _ = try await manager.entitlements()
        let afterBackend: TimeInterval = storage.double(forKey: "qonversion.keys.entitlementsBackendTimestamp")

        service.error = QonversionError(type: .internal)
        setupLocalCalculationContext()
        let served: [String: Qonversion.Entitlement] = await servedEntitlements()

        // Without this the test cannot tell "the fallback ran and left the
        // clock alone" from "the call threw before touching it".
        XCTAssertEqual(served["premium"]?.active, true)
        XCTAssertEqual(storage.double(forKey: "qonversion.keys.entitlementsBackendTimestamp"), afterBackend)
    }

    // MARK: - provenance of the served entitlements

    func testResolvedEntitlementsReportTheBackendAsTheSource() async throws {
        service.entitlementsResult = [serverEntitlement(id: "premium")]

        let resolved = try await manager.resolvedEntitlements()

        XCTAssertEqual(resolved.source, .backend)
        XCTAssertEqual(resolved.entitlements.keys.sorted(), ["premium"])
    }

    func testResolvedEntitlementsReportTheLocalCalculationAsTheSource() async throws {
        // The fault-tolerance path answers successfully — the caller must
        // still be able to tell that the backend never spoke.
        service.error = QonversionError(type: .critical)
        setupLocalCalculationContext()

        let resolved = try await manager.resolvedEntitlements()

        XCTAssertEqual(resolved.source, .localCalculation)
        XCTAssertEqual(resolved.entitlements["premium"]?.active, true)
    }

    // MARK: - expired cache revalidation

    func testCachedActiveEntitlementPastItsExpirationIsNotServed() async throws {
        let expired = Qonversion.Entitlement(
            id: "premium",
            active: true,
            source: .appStore,
            startedDate: now,
            expirationDate: Date().addingTimeInterval(-3600)
        )
        try storage.set(["premium": expired], forKey: "qonversion.keys.entitlements")
        storage.set(double: Date().timeIntervalSince1970, forKey: "qonversion.keys.entitlementsTimestamp")

        service.error = QonversionError(type: .internal)
        facade.currentEntitlementsResult = []

        await assertNothingServed(.internal)
    }

    func testALifetimeEntitlementWithAZeroExpirationSurvivesTheCacheFilter() async throws {
        // The zero-timestamp sentinel used to decode as 1970, and the
        // stale-entry filter then dropped a lifetime subscriber's access.
        let json = #"{"data": [{"id": "premium", "is_active": true, "source": "appstore", "expires_at": 0}]}"#
        let list = try JSONDecoder.qonversionTolerantTest.decode(Qonversion.EntitlementsList.self, from: Data(json.utf8))
        let cached: [String: Qonversion.Entitlement] = Dictionary(list.data.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        XCTAssertNil(cached["premium"]?.expirationDate)

        try storage.set(cached, forKey: "qonversion.keys.entitlements")
        storage.set(double: Date().timeIntervalSince1970, forKey: "qonversion.keys.entitlementsTimestamp")
        storage.set(double: Date().timeIntervalSince1970, forKey: "qonversion.keys.entitlementsBackendTimestamp")

        service.error = QonversionError(type: .internal)
        facade.currentEntitlementsResult = []

        let entitlements: [String: Qonversion.Entitlement] = await servedEntitlements()

        XCTAssertEqual(entitlements["premium"]?.active, true, "a lifetime entitlement must survive the stale-entry filter")
    }

    func testTheFreshBackendAnswerIsNotJudgedByTheDeviceClock() async throws {
        // The backend owns `active`, and its just-received answer is not a
        // cache: re-judging it by the local clock loses access whenever the
        // clock runs ahead of the store's, or whenever the backend keeps a
        // subscription active past the expiration it sent (billing grace
        // period). ObjC parity: QNProductCenterManager.m:587-610 filters the
        // CACHE to decide whether to refetch, and serves the fresh answer as
        // it came.
        let gracePeriod = Qonversion.Entitlement(
            id: "premium",
            active: true,
            source: .appStore,
            startedDate: now,
            expirationDate: Date().addingTimeInterval(-3600)
        )
        service.entitlementsResult = [gracePeriod]

        let entitlements: [String: Qonversion.Entitlement] = try await manager.entitlements()

        XCTAssertEqual(entitlements["premium"]?.active, true, "the backend's own answer must reach the host intact")
    }

    // MARK: - the expiry filter serves, it does not delete

    func testAnExpiredStripeEntitlementSurvivesInStorageAfterAnOfflineCycle() async throws {
        // The SDK can regenerate App Store entitlements from StoreKit, but
        // never stripe or manual ones. Persisting the FILTERED merge deleted
        // them for good the first time the backend was unreachable.
        let expiredStripe = Qonversion.Entitlement(id: "web_premium", active: true, source: .stripe, startedDate: now, expirationDate: Date().addingTimeInterval(-60))
        try storage.set(["web_premium": expiredStripe], forKey: "qonversion.keys.entitlements")
        storage.set(double: Date().timeIntervalSince1970, forKey: "qonversion.keys.entitlementsTimestamp")
        storage.set(double: Date().timeIntervalSince1970, forKey: "qonversion.keys.entitlementsBackendTimestamp")
        service.error = QonversionError(type: .internal)
        setupLocalCalculationContext()

        let served = try await manager.entitlements()

        XCTAssertNil(served["web_premium"], "an expired entitlement is not served")
        let persisted: [String: Qonversion.Entitlement]? = try storage.object(
            forKey: "qonversion.keys.entitlements",
            dataType: [String: Qonversion.Entitlement].self
        )
        XCTAssertNotNil(persisted?["web_premium"], "but it must still be there when the backend renews it")
    }

    // MARK: - a refund contradicts what the cache holds

    func testARefundedPurchaseIsNotResurrectedFromTheCacheWhileOffline() async throws {
        // The backend granted "premium" before the refund and the SDK cached
        // it. Offline afterwards, the local calculation no longer produces it —
        // but the merge keeps whatever the cache holds, so the refunded
        // purchase comes back as live access, on this launch and every one
        // after it.
        service.entitlementsResult = [serverEntitlement(id: "premium"), webEntitlement(id: "web_premium")]
        _ = try await manager.entitlements()

        setupLocalCalculationContext()
        // What PurchasesManager.processRevocation does first: the cached answer
        // predates the refund.
        manager.invalidateFreshBackendCache()
        // A refunded transaction is gone from currentEntitlements(); only the
        // store's revoked list still names it.
        facade.currentEntitlementsResult = []
        facade.revokedTransactionsResult = [
            Qonversion.Transaction(id: "t1", productId: "com.app.pro", purchaseDate: Date().addingTimeInterval(-3600), revocationDate: Date())
        ]
        service.error = QonversionError(type: .internal)

        let entitlements: [String: Qonversion.Entitlement] = try await manager.entitlements()

        XCTAssertNil(entitlements["premium"], "a refunded purchase must not survive in the local fallback")
        XCTAssertEqual(entitlements["web_premium"]?.active, true, "an entitlement the refund says nothing about must stay")
    }

    func testARefundedPurchaseStaysGoneAfterARelaunch() async throws {
        // The pruning has to reach the persisted copy, or the next cold start
        // merges the pre-refund entitlement straight back in.
        service.entitlementsResult = [serverEntitlement(id: "premium")]
        _ = try await manager.entitlements()

        setupLocalCalculationContext()
        manager.invalidateFreshBackendCache()
        facade.currentEntitlementsResult = []
        facade.revokedTransactionsResult = [
            Qonversion.Transaction(id: "t1", productId: "com.app.pro", purchaseDate: Date().addingTimeInterval(-3600), revocationDate: Date())
        ]
        service.error = QonversionError(type: .internal)
        _ = try? await manager.entitlements()

        let persisted: [String: Qonversion.Entitlement]? = try storage.object(
            forKey: "qonversion.keys.entitlements",
            dataType: [String: Qonversion.Entitlement].self
        )

        XCTAssertNil(persisted?["premium"], "the refund must reach the cache the next launch reads")
    }

    func testARepurchaseAfterARefundGrantsTheEntitlementAgain() async throws {
        // The refunded transaction is still in the store's revoked list
        // forever: it may not veto the entitlement the NEW purchase grants.
        setupLocalCalculationContext()
        facade.revokedTransactionsResult = [
            Qonversion.Transaction(id: "old", productId: "com.app.pro", purchaseDate: Date().addingTimeInterval(-86400), revocationDate: Date().addingTimeInterval(-3600))
        ]
        service.error = QonversionError(type: .internal)

        let entitlements: [String: Qonversion.Entitlement] = try await manager.entitlements()

        XCTAssertEqual(entitlements["premium"]?.active, true)
    }

    // MARK: - the mapping the local calculation needs

    func testTheLocalFallbackLoadsTheProductMappingWhenNothingIsCached() async throws {
        // Analytics mode never preloads the mapping, and a single failed load
        // at launch leaves it empty for the whole session: without an on-demand
        // load the offline calculation grants nothing at all.
        service.error = QonversionError(type: .internal)
        setupLocalCalculationContext()
        productsManager.cachedMapping = nil
        productsManager.mappingAfterLoad = ["pro": ["premium"]]

        let entitlements: [String: Qonversion.Entitlement] = try await manager.entitlements()

        XCTAssertEqual(productsManager.loadPermissionsCallsCount, 1, "an empty mapping must be loaded on demand")
        XCTAssertEqual(entitlements["premium"]?.active, true)
    }

    // MARK: - the online fresh-cache short-circuit (ObjC parity)

    func testAFreshBackendCacheAnswersWithoutARequest() async throws {
        // QNProductCenterManager.m:594 answered from the cache while it was
        // younger than QNUtils' 5-minute default window; every gating check
        // costing a round trip is what that window exists to prevent.
        service.entitlementsResult = [serverEntitlement(id: "premium")]
        _ = try await manager.entitlements()
        XCTAssertEqual(service.entitlementsCalls.count, 1)

        let second = try await manager.entitlements()

        XCTAssertEqual(second["premium"]?.active, true)
        XCTAssertEqual(service.entitlementsCalls.count, 1, "a fresh cache must not cost a request")
    }

    func testACacheOlderThanTheFreshWindowIsRefreshed() async throws {
        try storage.set(["premium": serverEntitlement(id: "premium")], forKey: "qonversion.keys.entitlements")
        let stale: TimeInterval = Date().timeIntervalSince1970 - EntitlementsManager.freshCacheLifetime - 60
        storage.set(double: stale, forKey: "qonversion.keys.entitlementsTimestamp")
        storage.set(double: stale, forKey: "qonversion.keys.entitlementsBackendTimestamp")
        service.entitlementsResult = [serverEntitlement(id: "extra")]

        let result = try await manager.entitlements()

        XCTAssertEqual(service.entitlementsCalls.count, 1, "past the window the backend is authoritative again")
        XCTAssertEqual(result.keys.sorted(), ["extra"])
    }

    func testACacheTimestampFromTheFutureDoesNotKeepTheCacheFreshForever() async throws {
        // The device clock was rolled a year forward (a "free trial forever"
        // trick, or a plain misconfiguration) and rolled back afterwards. The
        // persisted timestamp now lies in the future, and an age check that
        // only looks at the upper bound calls that cache fresh for the whole
        // year — the SDK would never ask the backend again.
        try storage.set(["premium": serverEntitlement(id: "premium")], forKey: "qonversion.keys.entitlements")
        let aYearAhead: TimeInterval = Date().timeIntervalSince1970 + 365 * 24 * 60 * 60
        storage.set(double: aYearAhead, forKey: "qonversion.keys.entitlementsTimestamp")
        storage.set(double: aYearAhead, forKey: "qonversion.keys.entitlementsBackendTimestamp")
        service.entitlementsResult = [serverEntitlement(id: "extra")]

        let result = try await manager.entitlements()

        XCTAssertEqual(service.entitlementsCalls.count, 1, "a cache dated in the future is not a fresh cache")
        XCTAssertEqual(result.keys.sorted(), ["extra"])
    }

    func testACacheLifetimeTimestampFromTheFutureIsResetRatherThanTrusted() async throws {
        // Same rolled-back clock, seen from the other check: the configured
        // cache lifetime is measured from the same timestamp, so a future one
        // would also make the stored copy usable forever.
        try storage.set(["premium": serverEntitlement(id: "premium")], forKey: "qonversion.keys.entitlements")
        let aYearAhead: TimeInterval = Date().timeIntervalSince1970 + 365 * 24 * 60 * 60
        storage.set(double: aYearAhead, forKey: "qonversion.keys.entitlementsTimestamp")
        storage.set(double: aYearAhead, forKey: "qonversion.keys.entitlementsBackendTimestamp")
        service.error = QonversionError(type: .internal)
        setupLocalCalculationContext()

        _ = try await manager.entitlements()

        let backendTimestamp: TimeInterval = storage.double(forKey: "qonversion.keys.entitlementsBackendTimestamp")
        XCTAssertLessThanOrEqual(backendTimestamp, Date().timeIntervalSince1970,
                                 "a timestamp the local clock cannot have produced must be reset, not kept")
    }

    func testAFreshCacheWithAnExpiredActiveEntryIsRefreshed() async throws {
        // ObjC's second condition: an entitlement claiming to be active past
        // its own expiration means the cache no longer describes reality.
        let expired = Qonversion.Entitlement(id: "premium", active: true, source: .appStore, startedDate: now, expirationDate: Date().addingTimeInterval(-60))
        try storage.set(["premium": expired], forKey: "qonversion.keys.entitlements")
        storage.set(double: Date().timeIntervalSince1970, forKey: "qonversion.keys.entitlementsTimestamp")
        storage.set(double: Date().timeIntervalSince1970, forKey: "qonversion.keys.entitlementsBackendTimestamp")
        service.entitlementsResult = [serverEntitlement(id: "extra")]

        _ = try await manager.entitlements()

        XCTAssertEqual(service.entitlementsCalls.count, 1, "an expired-but-active entry must force a refresh")
    }

    func testALocallyCalculatedCacheDoesNotShortCircuitTheBackend() async throws {
        // Only a BACKEND answer opens the fresh window: a local calculation
        // must not stop the SDK from asking again.
        service.error = QonversionError(type: .internal)
        setupLocalCalculationContext()
        _ = try await manager.entitlements()
        service.error = nil
        service.entitlementsResult = [serverEntitlement(id: "premium")]

        _ = try await manager.entitlements()

        XCTAssertEqual(service.entitlementsCalls.count, 2, "the backend is asked again after a local fallback")
    }

    // MARK: - the fresh window is invalidated by a reported purchase

    func testInvalidatingTheFreshWindowSendsTheNextResolutionToTheBackend() async throws {
        // A purchase reported seconds after a gating check must not be
        // answered from the pre-purchase cache.
        service.entitlementsResult = [serverEntitlement(id: "premium")]
        _ = try await manager.entitlements()
        XCTAssertEqual(service.entitlementsCalls.count, 1)

        manager.invalidateFreshBackendCache()
        service.entitlementsResult = [serverEntitlement(id: "premium"), serverEntitlement(id: "extra")]

        let refreshed: [String: Qonversion.Entitlement] = try await manager.entitlements()

        XCTAssertEqual(service.entitlementsCalls.count, 2, "the invalidated window must cost a request")
        XCTAssertEqual(refreshed.keys.sorted(), ["extra", "premium"])
    }

    func testInvalidationKeepsTheCachedEntitlementsForTheDegradationPath() async throws {
        service.entitlementsResult = [serverEntitlement(id: "premium")]
        _ = try await manager.entitlements()

        manager.invalidateFreshBackendCache()
        // The follow-up fetch fails and StoreKit grants nothing: only the
        // kept cache can still answer.
        service.error = QonversionError(type: .internal)
        facade.currentEntitlementsResult = []

        let served: [String: Qonversion.Entitlement] = await servedEntitlements()

        XCTAssertEqual(served["premium"]?.active, true, "invalidating the window must not drop the cached entitlements")
    }

    func testInvalidationDoesNotRestartTheCacheLifetimeClock() async throws {
        // The lifetime is measured from the last BACKEND answer. Dropping the
        // marker instead of expiring it would hand the clock to the local
        // fallback, which refreshes it on every failure — a permanently
        // failing backend would then keep a lapsed user premium forever.
        let backendTimestampKey = "qonversion.keys.entitlementsBackendTimestamp"
        service.entitlementsResult = [serverEntitlement(id: "premium")]
        _ = try await manager.entitlements()
        let afterBackend: TimeInterval = storage.double(forKey: backendTimestampKey)

        manager.invalidateFreshBackendCache()

        let marker: TimeInterval = storage.double(forKey: backendTimestampKey)
        XCTAssertGreaterThan(marker, 0, "the lifetime must stay anchored to a backend answer")
        XCTAssertGreaterThan(marker, afterBackend - EntitlementsManager.freshCacheLifetime - 60,
                             "the cache may only be aged by the width of the fresh window")
    }

    func testInvalidationLeavesAnAlreadyStaleMarkerAlone() async throws {
        let backendTimestampKey = "qonversion.keys.entitlementsBackendTimestamp"
        let sixDaysAgo: TimeInterval = Date().timeIntervalSince1970 - 6 * 24 * 60 * 60
        try storage.set(["premium": serverEntitlement(id: "premium")], forKey: "qonversion.keys.entitlements")
        storage.set(double: sixDaysAgo, forKey: "qonversion.keys.entitlementsTimestamp")
        storage.set(double: sixDaysAgo, forKey: backendTimestampKey)

        manager.invalidateFreshBackendCache()

        XCTAssertEqual(storage.double(forKey: backendTimestampKey), sixDaysAgo,
                       "an expired window must not be moved forward")
    }

    // MARK: - in-flight coalescing

    func testConcurrentCallsShareOneRequest() async throws {
        service.entitlementsResult = [serverEntitlement(id: "premium")]
        let gate = TestGate()
        service.onEntitlements = { await gate.wait() }

        async let first: [String: Qonversion.Entitlement] = manager.entitlements()
        try await requireCheckpoint(gate.entered)
        // Inspect the selected tasks before the first result can enter the cache.
        let second = manager.joinedResolutionTask()
        let third = manager.joinedResolutionTask()
        XCTAssertEqual(second, third)
        await gate.open()
        let results = try await [first, second.value.entitlements, third.value.entitlements]

        XCTAssertEqual(service.entitlementsCalls.count, 1, "N concurrent gating checks must cost one request")
        XCTAssertEqual(results.map { $0.keys.sorted() }, [["premium"], ["premium"], ["premium"]])
    }

    func testAResolutionFinishingAfterAUserSwitchDoesNotEvictTheNewOne() async throws {
        // ABA on the single-flight slot: userDidChange() empties it out of
        // band while run A is still going, run B takes the empty slot, and A
        // then finishes. A must not wipe B out of the slot — a caller arriving
        // afterwards would start a THIRD concurrent resolution instead of
        // joining B, which is the single-flight silently degrading on every
        // identify/logout.
        let gateA = TestGate("old user")
        let gateB = TestGate("new user")
        // A must fail to reach cleanup without re-resolving for the new user.
        service.error = QonversionError(type: .internal)
        service.onEntitlements = { await gateA.wait() }

        async let runA = manager.entitlements()
        try await requireCheckpoint(gateA.entered)

        manager.userDidChange()
        service.error = nil
        service.entitlementsResult = [serverEntitlement(id: "premium")]
        service.onEntitlements = { await gateB.wait() }
        async let runB = manager.entitlements()
        try await requireCheckpoint(gateB.entered)
        XCTAssertEqual(service.entitlementsCalls.count, 2, "the user switch must start a run of its own")

        await gateA.open()
        do {
            _ = try await runA
            XCTFail("The old user's request should fail")
        } catch let error as QonversionError {
            XCTAssertEqual(error.type, .internal)
        }

        // Acquire C's task while B is still suspended. A stale completion
        // clearing B's slot would start a third request.
        let runC = manager.joinedResolutionTask()
        await gateB.open()
        let results = try await [runB, runC.value.entitlements]
        XCTAssertEqual(results.map { $0.keys.sorted() }, [["premium"], ["premium"]])
        XCTAssertEqual(service.entitlementsCalls.count, 2, "the caller after the switch must join the run in flight, not start a third one")
    }

    // MARK: - user switch during the fetch

    func testEntitlementsOfThePreviousUserAreNotPersistedAfterASwitch() async throws {
        service.entitlementsResult = [serverEntitlement(id: "premium")]
        let gate = TestGate()
        service.onEntitlements = { await gate.wait() }

        async let staleFetch: [String: Qonversion.Entitlement] = manager.entitlements()
        try await requireCheckpoint(gate.entered)
        manager.userDidChange()
        // The re-resolve the rejected persist triggers answers for the NEW
        // user; the old user's entitlements must reach nobody.
        service.entitlementsResult = [serverEntitlement(id: "for-the-new-user")]
        await gate.open()
        let returned: [String: Qonversion.Entitlement]? = try? await staleFetch

        let persisted: [String: Qonversion.Entitlement]? = try storage.object(
            forKey: "qonversion.keys.entitlements",
            dataType: [String: Qonversion.Entitlement].self
        )
        XCTAssertNil(persisted?["premium"], "the previous user's entitlements must not be persisted for the new one")
        XCTAssertNil(returned?["premium"], "nor returned to the caller as if they were the new user's")
    }

    func testLocalFallbackOfThePreviousUserIsNotPersistedAfterASwitch() async throws {
        service.error = QonversionError(type: .internal)
        setupLocalCalculationContext()
        let gate = TestGate()
        service.onEntitlements = { await gate.wait() }

        async let staleFetch: [String: Qonversion.Entitlement] = manager.entitlements()
        try await requireCheckpoint(gate.entered)
        manager.userDidChange()
        await gate.open()
        _ = try? await staleFetch

        let persisted: [String: Qonversion.Entitlement]? = try storage.object(
            forKey: "qonversion.keys.entitlements",
            dataType: [String: Qonversion.Entitlement].self
        )
        XCTAssertNil(persisted, "the offline merge path must not leak the previous user's access")
    }

    // MARK: - Local calculation persists to the same cache

    func testLocalCalculationResultIsPersisted() async throws {
        service.error = QonversionError(type: .internal)
        setupLocalCalculationContext()

        _ = try await manager.entitlements()

        // A fresh manager over the same storage sees the locally calculated
        // entitlement in its fallback chain even with no StoreKit data.
        facade.currentEntitlementsResult = []
        let recreated = makeManager()
        let entitlements = try await recreated.entitlements()

        XCTAssertEqual(entitlements["premium"]?.active, true)
    }

    // MARK: - configured cache lifetime

    func testCacheOlderThanConfiguredLifetimeIsIgnoredInFallback() async throws {
        manager = makeManager(cacheLifetime: Qonversion.EntitlementsCacheLifetime.week.seconds)
        service.entitlementsResult = [serverEntitlement(id: "premium")]
        _ = try await manager.entitlements()

        // Age the cache beyond the configured week: the lifetime runs from
        // the last backend answer.
        storage.set(double: Date().timeIntervalSince1970 - 8 * 24 * 60 * 60, forKey: "qonversion.keys.entitlementsBackendTimestamp")

        service.error = QonversionError(type: .internal)
        facade.currentEntitlementsResult = []

        await assertNothingServed(.internal)
    }

    func testCacheWithinConfiguredLifetimeIsUsedInFallback() async throws {
        manager = makeManager(cacheLifetime: Qonversion.EntitlementsCacheLifetime.week.seconds)
        service.entitlementsResult = [serverEntitlement(id: "premium")]
        _ = try await manager.entitlements()

        storage.set(double: Date().timeIntervalSince1970 - 6 * 24 * 60 * 60, forKey: "qonversion.keys.entitlementsBackendTimestamp")

        service.error = QonversionError(type: .internal)
        facade.currentEntitlementsResult = []
        let entitlements = try await manager.entitlements()

        XCTAssertTrue(entitlements.keys.contains("premium"))
    }

    // MARK: - User change

    func testUserDidChangeClearsPersistedEntitlementsCache() async throws {
        service.entitlementsResult = [serverEntitlement(id: "premium")]
        _ = try await manager.entitlements()

        manager.userDidChange()

        // Backend unreachable + no StoreKit data: without the cleanup the new
        // user would inherit the previous user's cached entitlements.
        service.error = QonversionError(type: .internal)
        facade.currentEntitlementsResult = []

        await assertNothingServed(.internal)
    }

    func testAppleRefundPreservesStripeAccessWithTheSamePermission() async throws {
        service.entitlementsResult = [webEntitlement(id: "premium"), webEntitlement(id: "other")]
        _ = try await manager.entitlements()
        setupLocalCalculationContext()
        manager.invalidateFreshBackendCache()
        facade.currentEntitlementsResult = []
        facade.revokedTransactionsResult = [Qonversion.Transaction(id: "t1", productId: "com.app.pro", purchaseDate: Date().addingTimeInterval(-3600), revocationDate: Date())]
        service.error = QonversionError(type: .internal)
        let result = try await manager.entitlements()
        XCTAssertEqual(result["other"]?.active, true)
        XCTAssertEqual(result["premium"]?.source, .stripe)
        let relaunched = try await makeManager().entitlements()
        XCTAssertEqual(relaunched["premium"]?.active, true)
    }

    func testInvalidationDuringFirstRequestDiscardsTheOldResponse() async throws {
        service.entitlementsResult = []
        let gate = TestGate()
        service.onEntitlements = { await gate.wait() }
        async let first = manager.entitlements()
        try await requireCheckpoint(gate.entered)
        manager.invalidateFreshBackendCache()
        service.entitlementsResult = [serverEntitlement(id: "premium")]
        service.onEntitlements = nil
        await gate.open()
        let refreshed = try await first
        XCTAssertEqual(refreshed["premium"]?.active, true)
        let current = try await manager.entitlements()
        XCTAssertEqual(current["premium"]?.active, true)
        XCTAssertEqual(service.entitlementsCalls.count, 2)
    }

    func testInvalidatingTwoRequestsDuringABatchStillReturnsUpdatedAccess() async throws {
        let first = TestGate("before first report")
        let second = TestGate("before second report")
        service.onEntitlements = { await first.wait() }
        async let pending = manager.entitlements()
        try await requireCheckpoint(first.entered)
        manager.invalidateFreshBackendCache()
        service.onEntitlements = { await second.wait() }
        await first.open()
        try await requireCheckpoint(second.entered)
        manager.invalidateFreshBackendCache()
        service.entitlementsResult = [serverEntitlement(id: "premium")]
        service.onEntitlements = nil
        await second.open()
        let current = try await pending
        XCTAssertEqual(current["premium"]?.active, true)
        XCTAssertEqual(service.entitlementsCalls.count, 3)
    }

    func testInvalidatingAFailedRequestPreservesOfflineAccess() async throws {
        setupLocalCalculationContext()
        service.error = QonversionError(type: .internal)
        let gate = TestGate()
        service.onEntitlements = { await gate.wait() }
        async let pending = manager.entitlements()
        try await requireCheckpoint(gate.entered)
        manager.invalidateFreshBackendCache()
        await gate.open()
        let current = try await pending
        XCTAssertEqual(current["premium"]?.active, true)
    }

    func testPurchaseFallbackRecomputesAfterConcurrentInvalidation() async throws {
        setupLocalCalculationContext()
        service.entitlementsResult = [webEntitlement(id: "web")]
        _ = try await manager.entitlements()
        storage.onDoubleRead = { [weak self] _ in
            self?.storage.onDoubleRead = nil
            self?.manager.invalidateFreshBackendCache()
        }
        let current = await manager.localFallbackEntitlements(for: facade.currentEntitlementsResult)
        XCTAssertEqual(Set(current.keys), ["premium", "web"])
    }

    func testLateResponseCannotReplaceAnAlreadyRefreshedPurchase() async throws {
        let gate = TestGate()
        service.onEntitlements = { await gate.wait() }
        async let stale = manager.entitlements()
        try await requireCheckpoint(gate.entered)
        manager.invalidateFreshBackendCache()
        service.onEntitlements = nil
        service.entitlementsResult = [serverEntitlement(id: "premium")]
        let completed = XCTestExpectation(description: "New response precedes the old one")
        let manager = try XCTUnwrap(self.manager)
        let newRequest = Task {
            defer { completed.fulfill() }
            return try await manager.entitlements()
        }
        await fulfillment(of: [completed], timeout: 2)
        await gate.open()
        let results = try await [stale, newRequest.value]
        XCTAssertEqual(results.map { $0["premium"]?.active }, [true, true])
        XCTAssertEqual(service.entitlementsCalls.count, 2)
    }

    func testLegacyAccountSwitchPreventsOfflineGrantOfAnUnownedPurchase() async throws {
        storage.set(string: uid, forKey: "com.qonversion.keys.storedUserID")
        storage.set(string: "QON_true_original", forKey: "com.qonversion.keys.originalUserID")
        _ = UserService(requestProcessor: MockRequestProcessor(), localStorage: storage, internalConfig: config)
        XCTAssertEqual(storage.string(forKey: UserServiceStorageKeys.originalUserIdKey.rawValue), "QON_true_original")
        XCTAssertEqual(storage.string(forKey: UserServiceStorageKeys.userIdKey.rawValue), uid)
        setupLocalCalculationContext()
        service.error = QonversionError(type: .internal)
        let result = try? await makeManager().entitlements()
        XCTAssertNotEqual(result?["premium"]?.active, true)
    }
}
