//
//  PurchasesManagerTests.swift
//  QonversionUnitTests
//
//  Contract tests for the purchase and restore flows (TDD).
//
//  purchase(): user gate → store purchase → backend report → finish ONLY after
//  the backend confirmed → PurchaseResult with entitlements. On a 5xx /
//  connection report failure the purchase still SUCCEEDS with locally
//  calculated entitlements (production fault tolerance) and the transaction
//  stays unfinished. Observed out-of-band updates are reported, never finished.
//

import XCTest
import StoreKit
@testable import Qonversion

final class PurchasesManagerTests: XCTestCase {

    private var service: MockPurchasesService!
    private var facade: MockStoreKitFacade!
    private var userManager: MockUserManager!
    private var entitlementsManager: MockEntitlementsManager!
    private var config: InternalConfig!
    private var localStorage: MockLocalStorage!
    private var manager: PurchasesManager!

    private let uid = "QON_buyer"

    override func setUp() {
        super.setUp()
        service = MockPurchasesService()
        facade = MockStoreKitFacade()
        userManager = MockUserManager()
        entitlementsManager = MockEntitlementsManager()
        config = InternalConfig(userId: uid)
        localStorage = MockLocalStorage()
        userManager.user = try? JSONDecoder.qonversionTest.decode(
            Qonversion.User.self,
            from: Data(#"{"id": "QON_buyer", "created_at": "2023-11-14T22:13:20Z", "environment": "prod"}"#.utf8))
        manager = makeManager()
    }

    private func makeManager(
        launchMode: Qonversion.LaunchMode = .analytics,
        reportsGate: TransactionReportsGate = TransactionReportsGate(),
        entitlements: EntitlementsManagerInterface? = nil,
        purchaseService: PurchasesServiceInterface? = nil
    ) -> PurchasesManager {
        config.launchMode = launchMode
        userManager.identityUserId = { [config = self.config!] in config.userId }
        userManager.onSwitchToUser = { [weak config] owner in config?.userId = owner }
        return PurchasesManager(
            purchasesService: purchaseService ?? service,
            storeKitFacade: facade,
            userManager: userManager,
            entitlementsManager: entitlements ?? entitlementsManager,
            userIdProvider: config,
            launchModeProvider: config,
            purchaseAssociationsStorage: PurchaseAssociationsStorage(localStorage: localStorage),
            localStorage: localStorage,
            reportsGate: reportsGate,
            logger: LoggerWrapper()
        )
    }

    override func tearDown() {
        manager = nil
        config = nil
        entitlementsManager = nil
        userManager = nil
        facade = nil
        service = nil
        super.tearDown()
    }

    private func makeProduct(storeId: String = "com.app.pro") -> Qonversion.Product {
        Qonversion.Product(qonversionId: "pro", storeId: storeId)
    }

    private func makeTransaction(id: String, productId: String = "com.app.pro", purchaseDate: Date? = nil, jws: String? = "jws-proof") -> Qonversion.Transaction {
        Qonversion.Transaction(id: id, productId: productId, purchaseDate: purchaseDate, jws: jws)
    }

    private func entitlement(id: String) -> Qonversion.Entitlement {
        Qonversion.Entitlement(id: id, active: true, source: .appStore)
    }

    private func waitUntil(timeout: TimeInterval = 3.0, _ condition: @escaping () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    private func waitUntil(timeout: TimeInterval = 3.0, _ condition: @escaping () async -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while await !condition() && Date() < deadline {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    // MARK: - purchase happy path

    func testEachFlowReportsWithItsOwnTrigger() async throws {
        // purchase
        facade.purchaseResult = makeTransaction(id: "trig-1")
        entitlementsManager.entitlementsResult = [:]
        _ = try await manager.purchase(makeProduct(), options: nil)
        XCTAssertEqual(service.sentTriggers, [.purchase])

        // restore
        facade.restoreResult = [makeTransaction(id: "trig-2")]
        _ = try await manager.restore()
        XCTAssertEqual(service.sentTriggers.last, .restore)

        // analytics ingestion
        await manager.handle(transactions: [makeTransaction(id: "trig-3")])
        XCTAssertEqual(service.sentTriggers.last, .handleStoreKit2Transactions)
    }

    func testSyncAndSweepReportWithTheirOwnTriggers() async throws {
        // historical data sync
        facade.historicalDataResult = [makeTransaction(id: "trig-4")]
        await manager.syncHistoricalData()
        XCTAssertEqual(service.sentTriggers.last, .syncHistoricalData)

        // unfinished transactions sweep
        manager = makeManager(launchMode: .subscriptionManagement)
        facade.unfinishedTransactionsResult = [makeTransaction(id: "trig-5")]
        await manager.processUnfinishedTransactions()
        XCTAssertEqual(service.sentTriggers.last, .initialization)
    }

    func testPurchaseGoesGateStorePurchaseReportFinishAndReturnsEntitlements() async throws {
        manager = makeManager(launchMode: .subscriptionManagement)
        facade.purchaseResult = makeTransaction(id: "t1")
        entitlementsManager.entitlementsResult = ["premium": entitlement(id: "premium")]

        let result = try await manager.purchase(makeProduct(storeId: "com.app.pro"))

        XCTAssertEqual(userManager.obtainUserCallsCount, 1, "the user gate must be passed first")
        XCTAssertEqual(facade.purchasedStoreIds, ["com.app.pro"])
        XCTAssertEqual(service.sentTransactions.count, 1)
        XCTAssertEqual(service.sentTransactions.first?.userId, uid)
        XCTAssertEqual(facade.finishedTransactions.map(\.id), ["t1"], "finish only after the backend confirmed")
        XCTAssertEqual(result.transaction.id, "t1")
        XCTAssertEqual(result.entitlements.keys.sorted(), ["premium"])
    }

    func testConfirmationWriteFailureLeavesAPaidPurchaseUnfinished() async throws {
        manager = makeManager(launchMode: .subscriptionManagement)
        let tx = makeTransaction(id: "paid")
        facade.purchaseResult = tx
        service.onSend = { [weak self] in self?.localStorage.setError = MockError.stubbed }
        do {
            _ = try await manager.purchase(makeProduct())
            XCTFail("Unrecorded purchase must stay unfinished")
        } catch {
            XCTAssertTrue(facade.finishedTransactions.isEmpty)
        }
        let access = TransactionAccess(localStorage: localStorage)
        XCTAssertFalse(access.snapshot().isConfirmed("paid", userId: uid))
        service.onSend = nil
        localStorage.setError = nil
        facade.unfinishedTransactionsResult = [tx]
        await manager.processUnfinishedTransactions()
        XCTAssertTrue(access.snapshot().isConfirmed("paid", userId: uid))
        XCTAssertEqual(facade.finishedTransactions.map(\.id), ["paid"])
    }

    func testExistingJournalCannotHideNewerRefusalsOrAnAccountSwitch() throws {
        let access = TransactionAccess(localStorage: localStorage)
        access.confirm("paid", ownerId: uid)
        localStorage.set(string: uid, forKey: UserServiceStorageKeys.userIdKey.rawValue)
        localStorage.set(string: "original", forKey: UserServiceStorageKeys.originalUserIdKey.rawValue)
        try localStorage.set(["paid"], forKey: "qonversion.keys.rejectedTransactions")
        XCTAssertFalse(access.snapshot().allows(makeTransaction(id: "paid"), userId: uid))
        XCTAssertFalse(access.snapshot().allows(makeTransaction(id: "unknown"), userId: uid))
    }

    func testPurchaseAcknowledgedAfterLogoutPreservesConfirmedOwnerWithoutChangingTheNewSession() async throws {
        manager = makeManager(launchMode: .subscriptionManagement)
        let access = TransactionAccess(localStorage: localStorage)
        facade.purchaseResult = makeTransaction(id: "paid")
        service.reportedOwnerUserId = "QON_owner"
        service.onSend = { [weak self] in
            self?.config.userId = "new"
            self?.manager.userDidChange()
            try? self?.localStorage.set(["paid"], forKey: "qonversion.keys.rejectedTransactions")
        }

        _ = try await manager.purchase(makeProduct())

        XCTAssertEqual(access.owner(of: "paid"), "QON_owner")
        XCTAssertEqual(config.userId, "new")
        XCTAssertEqual(service.sentTransactions.map(\.userId), [uid])
        XCTAssertTrue(userManager.switchedToUserIds.isEmpty)
        XCTAssertEqual(facade.finishedTransactions.map(\.id), ["paid"])
        let rejected = try localStorage.object(forKey: "qonversion.keys.rejectedTransactions", dataType: [String].self)
        XCTAssertEqual(rejected, ["paid"])
    }

    func testPaymentSheetOutlivingLogoutDoesNotClaimTheNewAccountsReportGate() async throws {
        let gate = TransactionReportsGate()
        manager = makeManager(launchMode: .subscriptionManagement, reportsGate: gate)
        facade.purchaseResult = makeTransaction(id: "paid")
        facade.onPurchase = { [weak self] in
            self?.config.userId = "new"
            self?.manager.userDidChange()
        }
        service.reportedOwnerUserId = "QON_owner"

        _ = try await manager.purchase(makeProduct())

        XCTAssertEqual(service.sentTransactions.map(\.userId), [uid])
        XCTAssertEqual(TransactionAccess(localStorage: localStorage).owner(of: "paid"), "QON_owner")
        XCTAssertFalse(gate.wasReported("paid"))
        XCTAssertNotNil(gate.tryTake("paid"))
    }

    func testLatePurchaseAcknowledgementCannotReplaceANewerOwnershipTransfer() async throws {
        let access = TransactionAccess(localStorage: localStorage)
        facade.purchaseResult = makeTransaction(id: "paid")
        service.reportedOwnerUserId = "first-owner"
        service.onSend = { [weak self] in
            self?.config.userId = "new"
            self?.manager.userDidChange()
            access.confirm("paid", ownerId: "later-owner")
        }

        _ = try await manager.purchase(makeProduct())

        XCTAssertEqual(access.owner(of: "paid"), "later-owner")
    }

    func testPurchaseFinishHappensAfterReportNotBefore() async throws {
        manager = makeManager(launchMode: .subscriptionManagement)
        facade.purchaseResult = makeTransaction(id: "t1")
        var finishedAtSendTime = false
        service.onSend = { [weak self] in
            finishedAtSendTime = !(self?.facade.finishedTransactions.isEmpty ?? true)
        }

        _ = try await manager.purchase(makeProduct())

        XCTAssertFalse(finishedAtSendTime, "the transaction must NOT be finished before the backend report")
        XCTAssertEqual(facade.finishedTransactions.count, 1)
    }

    func testPurchaseDoesNotFinishTheTransactionInAnalyticsMode() async throws {
        // In Analytics mode the host app owns the transaction lifecycle —
        // finishing it here would leave the app unable to process the purchase.
        manager = makeManager(launchMode: .analytics)
        facade.purchaseResult = makeTransaction(id: "t1")
        entitlementsManager.entitlementsResult = [:]

        _ = try await manager.purchase(makeProduct())

        XCTAssertEqual(service.sentTransactions.count, 1, "the purchase is still reported")
        XCTAssertTrue(facade.finishedTransactions.isEmpty)
    }

    func testPurchaseFinishesTheTransactionInSubscriptionManagementMode() async throws {
        manager = makeManager(launchMode: .subscriptionManagement)
        facade.purchaseResult = makeTransaction(id: "t1")
        entitlementsManager.entitlementsResult = [:]

        _ = try await manager.purchase(makeProduct())

        XCTAssertEqual(facade.finishedTransactions.map(\.id), ["t1"])
    }

    func testPurchaseResultCarriesTheEntitlementsProvenance() async throws {
        // A locally computed answer must be distinguishable from a
        // backend-confirmed one.
        manager = makeManager(launchMode: .subscriptionManagement)
        facade.purchaseResult = makeTransaction(id: "t1")
        entitlementsManager.entitlementsResult = ["premium": entitlement(id: "premium")]
        entitlementsManager.entitlementsSource = .localCalculation

        let result = try await manager.purchase(makeProduct())

        XCTAssertEqual(result.entitlementsSource, .localCalculation)
    }

    func testPurchaseResultReportsTheBackendWhenItAnswered() async throws {
        manager = makeManager(launchMode: .subscriptionManagement)
        facade.purchaseResult = makeTransaction(id: "t1")
        entitlementsManager.entitlementsResult = ["premium": entitlement(id: "premium")]
        entitlementsManager.entitlementsSource = .backend

        let result = try await manager.purchase(makeProduct())

        XCTAssertEqual(result.entitlementsSource, .backend)
    }

    func testAnOfflinePurchaseReportsTheLocalCalculation() async throws {
        facade.purchaseResult = makeTransaction(id: "t1")
        service.error = QonversionError(type: .internal)
        entitlementsManager.localFallbackResult = ["premium": entitlement(id: "premium")]

        let result = try await manager.purchase(makeProduct())

        XCTAssertEqual(result.entitlementsSource, .localCalculation)
    }

    // MARK: - purchase options

    func testPurchaseForwardsOptionsToStoreAndReport() async throws {
        facade.purchaseResult = makeTransaction(id: "t1")
        let options = Qonversion.PurchaseOptions(quantity: 2, contextKeys: ["main"], screenUid: "screen_1")

        _ = try await manager.purchase(makeProduct(storeId: "com.app.pro"), options: options)

        XCTAssertEqual(facade.purchasedOptions.count, 1)
        XCTAssertEqual(facade.purchasedOptions.first?.quantity, 2)
        XCTAssertEqual(service.sentTransactions.first?.options?.contextKeys, ["main"])
        XCTAssertEqual(service.sentTransactions.first?.options?.screenUid, "screen_1")
    }

    func testPurchaseWithoutOptionsReportsWithoutOptions() async throws {
        facade.purchaseResult = makeTransaction(id: "t1")

        _ = try await manager.purchase(makeProduct())

        XCTAssertEqual(facade.purchasedOptions.first?.quantity, 1)
        XCTAssertNil(service.sentTransactions.first?.options ?? nil)
    }

    func testRestoreReportsWithoutOptions() async throws {
        facade.restoreResult = [makeTransaction(id: "t1")]

        _ = try await manager.restore()

        XCTAssertNil(service.sentTransactions.first?.options ?? nil)
    }

    // MARK: - purchase fault tolerance (production behavior)

    func testEligibleReportFailureSucceedsWithLocalEntitlementsAndNoFinish() async throws {
        facade.purchaseResult = makeTransaction(id: "t1")
        service.error = QonversionError(type: .internal)                       // 5xx
        entitlementsManager.localFallbackResult = ["premium": entitlement(id: "premium")]

        let result = try await manager.purchase(makeProduct())

        XCTAssertEqual(result.transaction.id, "t1")
        XCTAssertEqual(result.entitlements.keys.sorted(), ["premium"])
        XCTAssertEqual(entitlementsManager.localFallbackTransactions.first?.map(\.id), ["t1"])
        XCTAssertTrue(facade.finishedTransactions.isEmpty,
                      "an unreported transaction must stay unfinished so it can be re-reported later")
    }

    func testConnectionErrorOnReportAlsoSucceedsWithLocalEntitlements() async throws {
        facade.purchaseResult = makeTransaction(id: "t1")
        service.error = QonversionError(type: .invalidResponse, error: URLError(.timedOut))
        entitlementsManager.localFallbackResult = ["premium": entitlement(id: "premium")]

        let result = try await manager.purchase(makeProduct())

        XCTAssertEqual(result.entitlements.keys.sorted(), ["premium"])
    }

    func testNonEligibleReportFailureThrowsAndLeavesTransactionUnfinished() async {
        facade.purchaseResult = makeTransaction(id: "t1")
        service.error = MockError.stubbed

        do {
            _ = try await manager.purchase(makeProduct())
            XCTFail("Expected purchase to throw when the backend report fails non-eligibly")
        } catch let error as QonversionError {
            XCTAssertEqual(error.type, .purchaseReportingFailed)
        } catch {
            XCTFail("Unexpected error type: \(error)")
        }

        XCTAssertTrue(facade.finishedTransactions.isEmpty)
        XCTAssertTrue(entitlementsManager.localFallbackTransactions.isEmpty)
    }

    func testEntitlementsFetchFailureAfterSuccessfulReportFallsBackLocally() async throws {
        manager = makeManager(launchMode: .subscriptionManagement)
        facade.purchaseResult = makeTransaction(id: "t1")
        entitlementsManager.entitlementsError = QonversionError(type: .critical)
        entitlementsManager.localFallbackResult = ["premium": entitlement(id: "premium")]

        let result = try await manager.purchase(makeProduct())

        XCTAssertEqual(result.entitlements.keys.sorted(), ["premium"],
                       "a reported purchase must not fail because of the entitlements fetch")
        XCTAssertEqual(facade.finishedTransactions.count, 1)
    }

    // MARK: - a reported purchase invalidates the fresh entitlements window

    func testReportedPurchaseInvalidatesTheFreshWindowBeforeResolvingEntitlements() async throws {
        // The entitlements manager serves a cached backend answer for five
        // minutes; without this the result of a purchase made right after a
        // gating check carries the PRE-purchase entitlements.
        manager = makeManager(launchMode: .subscriptionManagement)
        facade.purchaseResult = makeTransaction(id: "t1")
        entitlementsManager.entitlementsResult = ["premium": entitlement(id: "premium")]

        _ = try await manager.purchase(makeProduct())

        XCTAssertEqual(entitlementsManager.invalidationCallsCount, 1)
        XCTAssertEqual(entitlementsManager.calls.first, .invalidateFreshBackendCache,
                       "the window must be closed before the result is resolved")
        XCTAssertTrue(entitlementsManager.calls.contains(.resolvedEntitlements))
    }

    func testFailedPurchaseReportDoesNotInvalidateTheFreshWindow() async throws {
        // Nothing reached the backend, so nothing there changed — the local
        // fallback path must stay exactly as it was.
        facade.purchaseResult = makeTransaction(id: "t1")
        service.error = QonversionError(type: .internal)
        entitlementsManager.localFallbackResult = ["premium": entitlement(id: "premium")]

        _ = try await manager.purchase(makeProduct())

        XCTAssertEqual(entitlementsManager.invalidationCallsCount, 0)
    }

    func testPurchaseThatDoesNotOwnTheReportDoesNotInvalidateTheFreshWindow() async throws {
        // Another flow owns the report of this transaction and invalidates
        // the window itself.
        let reportsGate = TransactionReportsGate()
        XCTAssertNotNil(reportsGate.tryTake("t1"))
        manager = makeManager(launchMode: .subscriptionManagement, reportsGate: reportsGate)
        facade.purchaseResult = makeTransaction(id: "t1")
        entitlementsManager.entitlementsResult = ["premium": entitlement(id: "premium")]

        _ = try await manager.purchase(makeProduct())

        XCTAssertTrue(service.sentTransactions.isEmpty, "the report belongs to the other flow")
        XCTAssertEqual(entitlementsManager.invalidationCallsCount, 0)
    }

    func testRestoreInvalidatesTheFreshWindowAfterTheReport() async throws {
        facade.restoreResult = [makeTransaction(id: "t1")]
        entitlementsManager.entitlementsResult = ["premium": entitlement(id: "premium")]

        _ = try await manager.restore()

        XCTAssertEqual(entitlementsManager.invalidationCallsCount, 1)
        XCTAssertEqual(entitlementsManager.calls.first, .invalidateFreshBackendCache)
    }

    func testFailedRestoreReportDoesNotInvalidateTheFreshWindow() async throws {
        facade.restoreResult = [makeTransaction(id: "t1")]
        service.error = QonversionError(type: .internal)
        entitlementsManager.localFallbackResult = ["premium": entitlement(id: "premium")]

        _ = try await manager.restore()

        XCTAssertEqual(entitlementsManager.invalidationCallsCount, 0)
    }

    func testDeferredPurchaseDeliveryInvalidatesTheFreshWindowAfterTheReport() async {
        manager = makeManager(launchMode: .subscriptionManagement)
        entitlementsManager.entitlementsResult = ["premium": entitlement(id: "premium")]
        let collector = StreamCollector(manager.deferredPurchases())

        manager.transactionUpdated(makeTransaction(id: "u1"))

        await waitUntil { await !collector.received.isEmpty }
        XCTAssertEqual(entitlementsManager.invalidationCallsCount, 1)
        XCTAssertEqual(entitlementsManager.calls.first, .invalidateFreshBackendCache,
                       "an Ask to Buy approval must be answered with post-report entitlements")
    }

    func testFailedDeferredPurchaseReportDoesNotInvalidateTheFreshWindow() async {
        manager = makeManager(launchMode: .subscriptionManagement)
        service.error = QonversionError(type: .internal)
        entitlementsManager.localFallbackResult = ["premium": entitlement(id: "premium")]
        let collector = StreamCollector(manager.deferredPurchases())

        manager.transactionUpdated(makeTransaction(id: "u1"))

        await waitUntil { await !collector.received.isEmpty }
        XCTAssertEqual(entitlementsManager.invalidationCallsCount, 0)
    }

    // MARK: - purchase failures

    func testPurchaseFailsWhenUserGateFails() async {
        userManager.error = MockError.stubbed

        do {
            _ = try await manager.purchase(makeProduct())
            XCTFail("Expected purchase to rethrow the gate error")
        } catch { }

        XCTAssertTrue(facade.purchasedStoreIds.isEmpty, "no store purchase without a backend user")
        XCTAssertTrue(service.sentTransactions.isEmpty)
    }

    func testPurchaseRethrowsStoreErrorWithoutReporting() async {
        facade.purchaseError = QonversionError(type: .purchaseCanceled)

        do {
            _ = try await manager.purchase(makeProduct())
            XCTFail("Expected purchase to rethrow the store error")
        } catch let error as QonversionError {
            XCTAssertEqual(error.type, .purchaseCanceled)
        } catch {
            XCTFail("Unexpected error type: \(error)")
        }

        XCTAssertTrue(service.sentTransactions.isEmpty)
        XCTAssertTrue(facade.finishedTransactions.isEmpty)
    }

    func testConcurrentPurchaseOfTheSameProductIsRefused() async throws {
        manager = makeManager(launchMode: .subscriptionManagement)
        entitlementsManager.entitlementsResult = [:]
        let gate = TestGate()
        facade.purchaseResult = makeTransaction(id: "slow-1")
        facade.onPurchase = { await gate.wait() }

        async let first = manager.purchase(makeProduct(), options: nil)
        try await requireCheckpoint(gate.entered)

        do {
            _ = try await manager.purchase(makeProduct(), options: nil)
            XCTFail("Expected the second concurrent purchase to be refused")
        } catch let error as QonversionError {
            XCTAssertEqual(error.type, .purchaseInProgress)
        }

        await gate.open()
        _ = try await first
        XCTAssertEqual(facade.purchasedStoreIds.count, 1, "one payment sheet per product")
    }

    func testEntitlementsUpdateEmittedBeforeSubscriptionIsBuffered() async {
        manager = makeManager(launchMode: .subscriptionManagement)
        entitlementsManager.entitlementsResult = ["premium": entitlement(id: "premium")]

        // The out-of-band transaction arrives before the host subscribes.
        await manager.transactionUpdated(makeTransaction(id: "early-1"))
        await waitUntil { !self.facade.finishedTransactions.isEmpty }

        let stream = manager.entitlementsUpdates()
        let consumer = Task { () -> [String: Qonversion.Entitlement]? in
            for await update in stream {
                return update
            }
            return nil
        }
        let timeout = Task { () -> [String: Qonversion.Entitlement]? in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            consumer.cancel()
            return nil
        }
        let received: [String: Qonversion.Entitlement]? = await consumer.value
        timeout.cancel()

        XCTAssertEqual(received?.keys.sorted(), ["premium"], "an Ask to Buy approval during launch must not be dropped")
    }

    // MARK: - report idempotency (review findings)

    func testPurchaseClaimsTheGateBeforeTheReportGoesOut() async throws {
        let reportsGate = TransactionReportsGate()
        manager = makeManager(launchMode: .subscriptionManagement, reportsGate: reportsGate)
        facade.purchaseResult = makeTransaction(id: "race-1")
        entitlementsManager.entitlementsResult = [:]
        let gate = PurchasesAsyncGate()
        service.onSend = { await gate.wait() }

        async let purchase = manager.purchase(makeProduct(), options: nil)
        await waitUntil { self.service.sentTransactions.count >= 1 }

        // The report is still in flight: an automatic path arriving now finds
        // the id already claimed and never posts it a second time.
        XCTAssertNil(reportsGate.tryTake("race-1"), "the id must be claimed before the report goes out")

        await gate.open()
        _ = try await purchase
    }

    func testFailedPurchaseReportReleasesTheGateForRetries() async throws {
        manager = makeManager(launchMode: .subscriptionManagement)
        facade.purchaseResult = makeTransaction(id: "retry-1")
        service.error = URLError(.notConnectedToInternet)
        entitlementsManager.localFallbackResult = [:]
        _ = try await manager.purchase(makeProduct(), options: nil)

        service.error = nil
        entitlementsManager.entitlementsResult = [:]
        facade.unfinishedTransactionsResult = [makeTransaction(id: "retry-1")]
        await manager.processUnfinishedTransactions()

        XCTAssertEqual(service.sentTransactions.map(\.transaction.id), ["retry-1", "retry-1"],
                       "the failed report must stay retriable by the sweep")
    }

    func testStaleReportCannotChangeTheNewSessionsClaim() throws {
        let gate = TransactionReportsGate()
        let id = "shared-id"
        let oldSession = gate.currentSession
        let oldClaim = try XCTUnwrap(gate.tryTake(id, in: oldSession))
        gate.reset()
        XCTAssertNil(gate.tryTake(id, in: oldSession), "the previous session must not claim a free ID after reset")
        let newClaim = try XCTUnwrap(gate.tryTake(id, in: gate.currentSession))

        gate.markDelivered(oldClaim)
        XCTAssertFalse(gate.wasReported(id))
        gate.release(oldClaim)
        XCTAssertNil(gate.tryTake(id))
        gate.markReported(oldClaim)
        XCTAssertFalse(gate.wasReported(id))
        XCTAssertNil(gate.tryTake(id))

        gate.markReported(newClaim)
        XCTAssertTrue(gate.wasReported(id))
        XCTAssertNotNil(gate.tryTake(id))
    }

    func testUserChangeResetsTheReportsGate() async throws {
        entitlementsManager.entitlementsResult = [:]
        facade.restoreResult = [makeTransaction(id: "shared-tx")]
        _ = try await manager.restore()
        XCTAssertEqual(service.sentTransactions.count, 1)

        manager.userDidChange()

        _ = try await manager.restore()

        XCTAssertEqual(service.sentTransactions.count, 2,
                       "after identify/logout the restore must attach the transactions to the new user")
    }

    func testUserChangeDropsThePreviousUsersEntitlementsBacklog() async {
        // A snapshot yielded for the departed user must not survive the owner
        // switch and replay to a subscriber that arrives afterwards.
        manager = makeManager(launchMode: .subscriptionManagement)
        entitlementsManager.entitlementsResult = ["premium": entitlement(id: "premium")]

        manager.transactionUpdated(makeTransaction(id: "old-user-tx"))
        await waitUntil { self.service.sentTransactions.count >= 1 }
        try? await Task.sleep(nanoseconds: 100_000_000)

        manager.userDidChange()

        let collector = StreamCollector(manager.entitlementsUpdates())
        try? await Task.sleep(nanoseconds: 100_000_000)
        let received = await collector.received
        XCTAssertTrue(received.isEmpty,
                      "the previous user's entitlements snapshot must not replay after the owner switch")
    }

    // MARK: - restore single-flight

    func testConcurrentRestoresShareOneStoreRun() async throws {
        let gate = TestGate()
        facade.onRestore = { await gate.wait() }
        entitlementsManager.entitlementsResult = [:]

        async let first: [String: Qonversion.Entitlement] = manager.restore()
        try await requireCheckpoint(gate.entered)
        // Join synchronously while the first restore is still at the store.
        let second = manager.joinedRestoreTask()
        await gate.open()
        _ = try await first
        _ = try await second.value

        XCTAssertEqual(facade.facadeRestoreCallsCount, 1, "concurrent restore() calls must join the in-flight run")
    }

    func testDisplacedStoreRestoreDoesNotReportTheReplacementUsersPurchaseTwice() async throws {
        let prompt = TestGate()
        facade.restoreResult = [makeTransaction(id: "paid")]
        facade.onRestore = { await prompt.wait() }
        let previous = manager.joinedRestoreTask()
        try await requireCheckpoint(prompt.entered)
        config.userId = "QON_next"
        manager.userDidChange()
        facade.onRestore = nil
        _ = try await manager.restore()
        await prompt.open()
        _ = try await previous.value

        XCTAssertEqual(facade.facadeRestoreCallsCount, 2)
        XCTAssertEqual(service.sentTransactions.map(\.userId), ["QON_next"])
    }

    func testStoreRestoreWithoutAReplacementStillReportsUnderThePostPromptIdentity() async throws {
        facade.restoreResult = [makeTransaction(id: "paid")]
        facade.onRestore = { [weak self] in
            self?.config.userId = "QON_next"
            self?.manager.userDidChange()
        }

        _ = try await manager.restore()

        XCTAssertEqual(service.sentTransactions.map(\.userId), ["QON_next"])
    }

    func testConcurrentRestoreJoinsDuringItsOwnOwnerSwitch() async throws {
        facade.restoreResult = [makeTransaction(id: "paid")]
        service.reportedOwnerUserId = "QON_owner"
        var second: Task<PurchasesManager.RestoreOutcome, Error>?
        userManager.onSwitchToUser = { [weak self] owner in
            guard let self else { return }
            self.config.userId = owner
            let current = self.manager.joinedRestoreTask()
            self.manager.userDidChange()
            let joining = self.manager.joinedRestoreTask()
            XCTAssertEqual(joining, current)
            second = joining
        }

        _ = try await manager.restore()
        let joining = try XCTUnwrap(second)
        _ = try await joining.value
        XCTAssertEqual(facade.facadeRestoreCallsCount, 1)
        XCTAssertEqual(service.sentTransactions.map(\.userId), [uid])
    }

    func testRestoreAfterSwitchDoesNotJoinTheOldReportOrLoseItsNewSlot() async throws {
        let reporting = TestGate("old report")
        let restoring = TestGate("new restore")
        facade.restoreResult = [makeTransaction(id: "payment")]
        service.onSend = { await reporting.wait() }
        let first = manager.joinedRestoreTask()
        try await requireCheckpoint(reporting.entered)
        config.userId = "second"
        manager.userDidChange()
        facade.onRestore = { await restoring.wait() }

        let second = manager.joinedRestoreTask()
        try await requireCheckpoint(restoring.entered)
        await reporting.open()
        _ = try await first.value
        XCTAssertEqual(TransactionAccess(localStorage: localStorage).owner(of: "payment"), uid)
        XCTAssertEqual(manager.joinedRestoreTask(), second, "the old completion must not release the second user's slot")
        await restoring.open()
        _ = try await second.value

        XCTAssertEqual(facade.facadeRestoreCallsCount, 2)
        XCTAssertEqual(service.sentTransactions.map(\.userId), [uid, "second"])
    }

    func testLateRestoreAcceptancePreservesTheNewlyConfirmedOwner() async throws {
        let reporting = TestGate("old report")
        facade.restoreResult = [makeTransaction(id: "payment")]
        service.onSend = { await reporting.wait() }
        let first = manager.joinedRestoreTask()
        try await requireCheckpoint(reporting.entered)
        config.userId = "second"
        manager.userDidChange()
        let access = TransactionAccess(localStorage: localStorage)
        access.confirm("payment", ownerId: "second")
        await reporting.open()
        _ = try await first.value
        XCTAssertEqual(access.owner(of: "payment"), "second")
    }

    func testRestoreRunsAgainAfterTheFirstOneFinishes() async throws {
        entitlementsManager.entitlementsResult = [:]

        _ = try await manager.restore()
        _ = try await manager.restore()

        XCTAssertEqual(facade.facadeRestoreCallsCount, 2)
    }

    func testARestoreJoiningAFinishedRunStillSyncsWithTheStore() async throws {
        // Awaiting the run through joinedRestoreTask() — the entry point
        // restore() itself goes through — instead of through restore(), so the
        // slot is proven empty by the run's own cleanup rather than by
        // anything restore() does around it.
        entitlementsManager.entitlementsResult = [:]
        let run: Task<PurchasesManager.RestoreOutcome, Error> = manager.joinedRestoreTask()
        _ = try await run.value

        _ = try await manager.restore()

        XCTAssertEqual(facade.facadeRestoreCallsCount, 2, "restore() must always sync with the store")
    }

    // MARK: - restore

    private func makeRestoreEntitlements(_ backend: MockEntitlementsService) -> EntitlementsManager {
        EntitlementsManager(
            entitlementsService: backend, storeKitFacade: facade, productsDataSource: MockProductsManager(),
            userManager: userManager, userIdProvider: config, localStorage: localStorage,
            cacheLifetime: Qonversion.EntitlementsCacheLifetime.month.seconds, logger: LoggerWrapper()
        )
    }

    func testEmptyStoreRestorePropagatesTheEntitlementsFailureWithoutEvidenceOfAccess() async throws {
        let backend = MockEntitlementsService()
        backend.error = QonversionError(type: .entitlementsLoadingFailed, error: URLError(.notConnectedToInternet))
        manager = makeManager(entitlements: makeRestoreEntitlements(backend))
        facade.restoreResult = []

        do {
            _ = try await manager.restore()
            XCTFail("An empty App Store history cannot rule out server-side grants")
        } catch let error as QonversionError {
            XCTAssertEqual(error.type, .entitlementsLoadingFailed)
            XCTAssertEqual((error.error as? URLError)?.code, .notConnectedToInternet)
        }
        XCTAssertEqual(backend.entitlementsCalls, [uid])
        XCTAssertTrue(service.sentTransactions.isEmpty)
    }

    func testEmptyStoreRestoreAcceptsAnEmptyBackendAnswerWhileItIsFresh() async throws {
        let backend = MockEntitlementsService()
        let resolver = makeRestoreEntitlements(backend)
        manager = makeManager(entitlements: resolver)
        facade.restoreResult = []

        let online = try await manager.restore()
        XCTAssertTrue(online.isEmpty)
        backend.error = QonversionError(type: .entitlementsLoadingFailed)
        let fresh = try await manager.restore()
        XCTAssertTrue(fresh.isEmpty)
        XCTAssertEqual(backend.entitlementsCalls, [uid])

        resolver.invalidateFreshBackendCache()
        do {
            _ = try await manager.restore()
            XCTFail("An old empty cache cannot answer an offline restore")
        } catch let error as QonversionError {
            XCTAssertEqual(error.type, .entitlementsLoadingFailed)
        }
        XCTAssertEqual(backend.entitlementsCalls, [uid, uid])
    }

    func testEmptyStoreRestoreStillServesCachedWebAccessDuringAnOutage() async throws {
        let backend = MockEntitlementsService()
        backend.entitlementsResult = [Qonversion.Entitlement(id: "web", active: true, source: .stripe)]
        let resolver = makeRestoreEntitlements(backend)
        manager = makeManager(entitlements: resolver)
        facade.restoreResult = []
        _ = try await resolver.entitlements()
        resolver.invalidateFreshBackendCache()
        backend.error = QonversionError(type: .entitlementsLoadingFailed)

        let restored = try await manager.restore()

        XCTAssertEqual(backend.entitlementsCalls, [uid, uid])
        XCTAssertEqual(restored["web"]?.active, true)
        XCTAssertEqual(restored["web"]?.source, .stripe)
    }

    private func mixedHistory() -> [Qonversion.Transaction] {
        func purchase(_ id: Int, _ original: String?, _ product: String, _ type: StoreKit.Product.ProductType,
                      revoked: Bool = false) -> Qonversion.Transaction {
            Qonversion.Transaction(id: String(id), originalId: original, productId: product, storeProductType: type,
                                   purchaseDate: Date(timeIntervalSince1970: Double(id)), jws: "proof",
                                   revocationDate: revoked ? Date() : nil)
        }
        return [
            purchase(1, "1", "A", .autoRenewable),
            purchase(2, "1", "B", .autoRenewable),
            purchase(3, "1", "A", .autoRenewable),
            purchase(4, "4", "A", .autoRenewable),
            purchase(5, "1", "A", .autoRenewable, revoked: true),
            purchase(6, "6", "coins", .consumable),
            purchase(7, "6", "coins", .consumable),
            purchase(6, "6", "coins", .consumable),
            purchase(8, "8", "book", .nonConsumable),
            purchase(9, "8", "book", .nonConsumable),
            purchase(10, "10", "pass", .nonRenewable),
            purchase(11, "10", "pass", .nonRenewable),
            purchase(12, nil, "A", .autoRenewable),
            purchase(13, nil, "A", .autoRenewable)
        ]
    }

    func testRestoreReportsEachChainProductAndUniqueOneTimePurchaseAndReturnsEntitlements() async throws {
        facade.restoreResult = mixedHistory()
        entitlementsManager.entitlementsResult = ["premium": entitlement(id: "premium")]

        let entitlements = try await manager.restore()

        XCTAssertEqual(userManager.obtainUserCallsCount, 1)
        XCTAssertEqual(service.sentTransactions.map(\.transaction.id), ["13", "12", "11", "9", "8", "7", "6", "4", "3", "2"])
        XCTAssertEqual(entitlements.keys.sorted(), ["premium"])
    }

    func testRestoreEligibleFailureSucceedsWithLocalEntitlements() async throws {
        facade.restoreResult = [makeTransaction(id: "t1")]
        service.error = QonversionError(type: .internal)
        entitlementsManager.localFallbackResult = ["premium": entitlement(id: "premium")]

        let entitlements = try await manager.restore()

        XCTAssertEqual(entitlements.keys.sorted(), ["premium"])
        XCTAssertEqual(entitlementsManager.localFallbackTransactions.first?.map(\.id), ["t1"])
    }

    func testRestoreDoesNotResurrectARefundedPurchaseOffline() async throws {
        // A non-renewing subscription bought twice with the latest purchase
        // refunded: such a product has no period to expire, so the paid
        // transaction the refund replaced would read as a lifetime grant.
        let entitlementsService = MockEntitlementsService()
        entitlementsService.error = QonversionError(type: .internal)
        let productsManager = MockProductsManager()
        productsManager.cachedProductsResult = [makeProduct()]
        productsManager.cachedMapping = ["pro": ["premium"]]
        let calculatingEntitlementsManager = EntitlementsManager(
            entitlementsService: entitlementsService,
            storeKitFacade: facade,
            productsDataSource: productsManager,
            userManager: userManager,
            userIdProvider: config,
            localStorage: localStorage,
            cacheLifetime: Qonversion.EntitlementsCacheLifetime.month.seconds,
            logger: LoggerWrapper()
        )
        manager = makeManager(entitlements: calculatingEntitlementsManager)
        let paid = makeTransaction(id: "paid", purchaseDate: Date(timeIntervalSince1970: 1_600_000_000))
        let refunded = makeRevokedTransaction(id: "refunded", purchaseDate: Date(timeIntervalSince1970: 1_700_000_000))
        facade.restoreResult = [paid, refunded]

        let entitlements: [String: Qonversion.Entitlement] = try await manager.restore()

        XCTAssertNil(entitlements["premium"], "the refunded purchase must not grant access offline")
        XCTAssertEqual(service.sentTransactions.map(\.transaction.id), ["paid"], "a refund is not a purchase, so the transaction that paid for the product is the one to report")
    }

    func testRestoreReportsThePaidTransactionARevocationReplaced() async throws {
        // The backend knows nothing about this user's purchases (a reinstall
        // makes a new anonymous one), so a product dropped from the report is
        // a product the user loses access to.
        let paid = makeTransaction(id: "paid-2024", productId: "com.app.year_access", purchaseDate: Date(timeIntervalSince1970: 1_704_067_200))
        let refunded = makeRevokedTransaction(id: "refunded-2025", productId: "com.app.year_access", purchaseDate: Date(timeIntervalSince1970: 1_735_689_600))
        facade.restoreResult = [paid, refunded]
        entitlementsManager.entitlementsResult = [:]

        _ = try await manager.restore()

        XCTAssertEqual(service.sentTransactions.map(\.transaction.id), ["paid-2024"],
                       "a revocation must not take its product's slot away from the transaction that paid for it")
    }

    func testRestoreNonEligibleFailureThrows() async {
        facade.restoreResult = [makeTransaction(id: "t1")]
        service.error = MockError.stubbed

        do {
            _ = try await manager.restore()
            XCTFail("Expected restore to throw")
        } catch let error as QonversionError {
            XCTAssertEqual(error.type, .restoreFailed)
        } catch {
            XCTFail("Unexpected error type: \(error)")
        }
    }

    // MARK: - observed updates

    func testStartObservingStartsFacadeObservation() {
        manager.startObservingTransactions()

        XCTAssertEqual(facade.startObservingCallsCount, 1)
    }

    func testObservedUpdateIsReportedThroughGateAndNeverFinished() async {
        manager.transactionUpdated(makeTransaction(id: "u1"))

        await waitUntil { self.service.sentTransactions.count >= 1 }
        XCTAssertEqual(userManager.obtainUserCallsCount, 1)
        XCTAssertEqual(service.sentTransactions.first?.transaction.id, "u1")
        XCTAssertTrue(facade.finishedTransactions.isEmpty, "observed updates are never finished by the SDK")
    }

    func testObservedUpdateKeepsTheReportIfUserCreationFails() async {
        userManager.error = MockError.stubbed
        manager.transactionUpdated(makeTransaction(id: "observed-cold"))

        await waitUntil { !self.service.pendingPurchases.isEmpty }
        XCTAssertEqual(service.pendingPurchases.first?.transaction.id, "observed-cold")
        XCTAssertEqual(service.pendingPurchases.first?.userId, uid)
        XCTAssertTrue(service.sentTransactions.isEmpty)
        XCTAssertTrue(facade.finishedTransactions.isEmpty)
    }

    func testObservedUpdateReportFailureIsSwallowed() async {
        service.error = MockError.stubbed

        manager.transactionUpdated(makeTransaction(id: "u1"))

        await waitUntil { self.service.sentTransactions.count >= 1 }
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(facade.finishedTransactions.isEmpty)
    }

    func testRestoredTransactionIsNotReReportedByTheListener() async throws {
        facade.restoreResult = [makeTransaction(id: "t1")]
        _ = try await manager.restore()

        manager.transactionUpdated(makeTransaction(id: "t1"))

        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(service.sentTransactions.map(\.transaction.id), ["t1"])
    }

    private func completeListenerReport(_ transaction: Qonversion.Transaction) async throws {
        // The send log precedes the mock response and entitlement reads.
        // Wait for delivery before changing either fixture for restore.
        let approvals = manager.deferredPurchases()
        let delivered = XCTestExpectation(description: "listener delivered its approval")
        let consumer = Task {
            var iterator = approvals.makeAsyncIterator()
            let approval = await iterator.next()
            XCTAssertEqual(approval?.transaction.id, transaction.id)
            delivered.fulfill()
        }
        defer { consumer.cancel() }
        manager.transactionUpdated(transaction)
        try await requireCheckpoint(delivered)
    }

    func testRestoreReportsATransactionTheListenerAlreadyTook() async throws {
        // The listener keeps the id in the dedup gate for the whole session,
        // and its answer is dropped — the restore report is the only one that
        // can name the owner of the purchase.
        let transaction = makeTransaction(id: "t1")
        try await completeListenerReport(transaction)

        facade.restoreResult = [transaction]
        entitlementsManager.entitlementsResult = ["premium": entitlement(id: "premium")]
        let entitlements = try await manager.restore()

        XCTAssertEqual(service.sentTriggers, [.purchase, .restore])
        XCTAssertEqual(entitlements.keys.sorted(), ["premium"], "restore still returns entitlements")
    }

    // MARK: - observed updates in subscription-management mode (Ask to Buy / renewals)

    func testObservedUpdateInSubscriptionManagementModeIsFinishedAfterAck() async {
        manager = makeManager(launchMode: .subscriptionManagement)
        var finishedAtSendTime = false
        service.onSend = { [weak self] in
            finishedAtSendTime = !(self?.facade.finishedTransactions.isEmpty ?? true)
        }

        manager.transactionUpdated(makeTransaction(id: "u1"))

        await waitUntil { self.facade.finishedTransactions.count >= 1 }
        XCTAssertFalse(finishedAtSendTime, "finish only after the backend confirmed the report")
        XCTAssertEqual(facade.finishedTransactions.map(\.id), ["u1"], "in subscription-management mode the SDK owns the lifecycle")
    }

    func testObservedUpdateInSubscriptionManagementModeEmitsUpdatedEntitlements() async {
        manager = makeManager(launchMode: .subscriptionManagement)
        entitlementsManager.entitlementsResult = ["premium": entitlement(id: "premium")]
        let collector = StreamCollector(manager.entitlementsUpdates())

        manager.transactionUpdated(makeTransaction(id: "u1"))

        await waitUntil { await !collector.received.isEmpty }
        let received = await collector.received
        XCTAssertEqual(received.first?.keys.sorted(), ["premium"])
    }

    func testEveryEntitlementsUpdatesStreamReceivesTheUpdate() async {
        // Transaction.updates style: each access is an independent stream.
        manager = makeManager(launchMode: .subscriptionManagement)
        entitlementsManager.entitlementsResult = ["premium": entitlement(id: "premium")]
        let first = StreamCollector(manager.entitlementsUpdates())
        let second = StreamCollector(manager.entitlementsUpdates())

        manager.transactionUpdated(makeTransaction(id: "u1"))

        await waitUntil {
            let firstEmpty = await first.received.isEmpty
            let secondEmpty = await second.received.isEmpty
            return !firstEmpty && !secondEmpty
        }
        let firstReceived = await first.received
        let secondReceived = await second.received
        XCTAssertEqual(firstReceived.count, 1)
        XCTAssertEqual(secondReceived.count, 1)
    }

    func testObservedUpdateReportFailureInSubscriptionManagementModeLeavesTransactionUnfinished() async {
        manager = makeManager(launchMode: .subscriptionManagement)
        service.error = MockError.stubbed
        let collector = StreamCollector(manager.entitlementsUpdates())

        manager.transactionUpdated(makeTransaction(id: "u1"))

        await waitUntil { self.service.sentTransactions.count >= 1 }
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(facade.finishedTransactions.isEmpty)
        let received = await collector.received
        XCTAssertTrue(received.isEmpty)
    }

    // MARK: - terminally rejected transactions (backend refused for good)

    private func blockedError(_ code: String) -> QonversionError {
        QonversionError(type: .purchaseReportingFailed, error: QonversionError(
            type: .unknown, additionalInfo: [ErrorConstants.statusCodeKey.rawValue: 422],
            apiCode: code, apiType: "logical"))
    }

    func testRestoreRequiredSurvivesRestartUntilExplicitRestore() async throws {
        manager = makeManager(launchMode: .subscriptionManagement)
        let transaction = makeTransaction(id: "paused")
        facade.purchaseResult = transaction
        service.error = blockedError("restore_required")
        do {
            _ = try await manager.purchase(makeProduct())
            XCTFail("No successful purchase before restore")
        } catch let error as QonversionError {
            XCTAssertEqual(error.apiCode, "restore_required")
        }
        let access = TransactionAccess(localStorage: localStorage)
        XCTAssertFalse(access.snapshot().allows(transaction, userId: uid))
        manager = makeManager(launchMode: .subscriptionManagement)
        service.error = nil
        facade.unfinishedTransactionsResult = [transaction]
        facade.historicalDataResult = [transaction]
        await manager.processUnfinishedTransactions()
        await manager.syncHistoricalData()
        XCTAssertTrue(facade.finishedTransactions.isEmpty)
        XCTAssertEqual(service.sentTriggers, [.purchase])

        facade.restoreResult = [transaction]
        entitlementsManager.entitlementsResult = [:]
        _ = try await manager.restore()
        XCTAssertTrue(access.snapshot().allows(transaction, userId: uid))
        await manager.processUnfinishedTransactions()
        XCTAssertEqual(service.sentTriggers, [.purchase, .restore])
        XCTAssertEqual(facade.finishedTransactions.count, 1)
    }

    func testInvalidTransactionNeverFinishesOnRepeatedSweeps() async {
        manager = makeManager(launchMode: .subscriptionManagement)
        let transaction = makeTransaction(id: "invalid")
        facade.unfinishedTransactionsResult = [transaction]
        service.error = blockedError("invalid_transaction")
        await manager.processUnfinishedTransactions()
        manager = makeManager(launchMode: .subscriptionManagement)
        await manager.processUnfinishedTransactions()
        XCTAssertEqual(service.sentTriggers, [.initialization])
        XCTAssertTrue(facade.finishedTransactions.isEmpty)
        XCTAssertFalse(TransactionAccess(localStorage: localStorage).snapshot().allows(transaction, userId: uid))
    }

    func testLateHistoryBlockCannotUndoSuccessfulRestore() async throws {
        try await assertLateHistoryRefusal("restore_required")
    }

    func testLateLegacyHistoryRefusalCannotUndoSuccessfulRestore() async throws {
        try await assertLateHistoryRefusal("conflicting_purchase_found")
    }

    private func assertLateHistoryRefusal(_ code: String) async throws {
        manager = makeManager(launchMode: .subscriptionManagement)
        let transaction = makeTransaction(id: "late")
        facade.historicalDataResult = [transaction]
        facade.restoreResult = [transaction]
        facade.unfinishedTransactionsResult = [transaction]
        entitlementsManager.entitlementsResult = [:]
        let gate = PurchasesAsyncGate()
        service.onSend = { [weak service] in
            if service?.sentTriggers.last == .syncHistoricalData { await gate.wait() }
        }
        let history = Task { await self.manager.syncHistoricalData() }
        await waitUntil { self.service.sentTriggers == [.syncHistoricalData] }
        _ = try await manager.restore()
        service.error = blockedError(code)
        await gate.open()
        _ = await history.value
        service.error = nil
        let state = TransactionAccess(localStorage: localStorage).snapshot()
        let refused = try localStorage.object(forKey: "qonversion.keys.rejectedTransactions", dataType: [String].self)
        XCTAssertFalse(refused?.contains("late") == true)
        XCTAssertTrue(state.allows(transaction, userId: uid))
        XCTAssertFalse(state.blocksReport("late", userId: uid))
        await manager.processUnfinishedTransactions()
        XCTAssertEqual(facade.finishedTransactions.count, 1)
    }

    func testHistorySuccessCannotFinishAnUnreportedPayment() async {
        manager = makeManager(launchMode: .subscriptionManagement)
        let transaction = makeTransaction(id: "same")
        facade.historicalDataResult = [transaction]
        facade.unfinishedTransactionsResult = [transaction]
        await manager.syncHistoricalData()
        service.error = blockedError("restore_required")
        await manager.processUnfinishedTransactions()
        XCTAssertEqual(service.sentTriggers, [.syncHistoricalData, .initialization])
        XCTAssertTrue(facade.finishedTransactions.isEmpty)
    }

    func testBlockedAnalyticsTransactionDoesNotSignalDeliveryOrRetry() async {
        let transaction = makeTransaction(id: "pending")
        service.error = blockedError("restore_required")
        let first = await manager.handle(transactions: [transaction])
        let second = await manager.handle(transactions: [transaction])
        XCTAssertFalse(first)
        XCTAssertFalse(second)
        XCTAssertEqual(service.sentTriggers, [.handleStoreKit2Transactions])
        XCTAssertTrue(facade.finishedTransactions.isEmpty)
    }

    func testBlockedRestorePreservesTheOtherUsersLocalAccess() async throws {
        let transaction = makeTransaction(id: "owned")
        let access = TransactionAccess(localStorage: localStorage)
        access.confirm("owned", ownerId: "A")
        facade.restoreResult = [transaction]
        entitlementsManager.entitlementsResult = [:]
        service.error = blockedError("restore_required")
        let result = try await manager.restoreWithResult()
        XCTAssertEqual(result.failures.first?.error.apiCode, "restore_required")
        XCTAssertTrue(access.snapshot().allows(transaction, userId: "A"))
        XCTAssertFalse(access.snapshot().allows(transaction, userId: uid))
        XCTAssertTrue(access.snapshot().blocksReport("owned", userId: uid))
    }

    private func rejectedError(statusCode: Int = 400) -> QonversionError {
        QonversionError(type: .unknown, additionalInfo: [ErrorConstants.statusCodeKey.rawValue: statusCode])
    }

    /// The backend's verdict on the purchase itself — no client version ever
    /// gets it accepted.
    private func unacceptablePurchaseError() -> QonversionError {
        QonversionError(type: .receiptValidationError,
                        additionalInfo: [ErrorConstants.statusCodeKey.rawValue: 422],
                        apiCode: "conflicting_purchase_found",
                        apiType: "logical")
    }

    /// The gateway refused a body the SDK built itself — a fixed client
    /// reports the very same purchase successfully.
    private func malformedBodyError() -> QonversionError {
        QonversionError(type: .invalidRequest,
                        additionalInfo: [ErrorConstants.statusCodeKey.rawValue: 400],
                        apiCode: "invalid_data",
                        apiType: "request")
    }

    func testLateTerminalRefusalBlocksOfflineAccessForTheOriginalBuyer() async throws {
        manager = makeManager(launchMode: .subscriptionManagement)
        let transaction = makeTransaction(id: "paid")
        facade.purchaseResult = transaction
        service.error = unacceptablePurchaseError()
        service.onSend = { [weak self] in
            guard let self else { return }
            self.config.userId = "QON_next"
            self.manager.userDidChange()
            try? self.localStorage.set(["other"], forKey: "qonversion.keys.rejectedTransactions")
        }

        do {
            _ = try await manager.purchase(makeProduct())
            XCTFail("the buyer must receive the refusal")
        } catch let error as QonversionError {
            XCTAssertEqual(error.type, .purchaseReportingFailed)
            XCTAssertEqual(error.apiCode, "conflicting_purchase_found")
        }
        XCTAssertEqual(service.sentTransactions.map(\.userId), [uid])
        XCTAssertTrue(facade.finishedTransactions.isEmpty)
        let current = try localStorage.object(forKey: "qonversion.keys.rejectedTransactions", dataType: [String].self)
        XCTAssertEqual(current, ["other"], "do not blacklist the buyer's transaction for the next user")

        config.userId = uid
        manager.userDidChange()
        let journal = TransactionAccess(localStorage: localStorage).snapshot()
        XCTAssertTrue(journal.denials.contains("paid"))
        XCTAssertFalse(journal.allows(transaction, userId: uid))
    }

    func testLateTerminalRefusalCannotUndoANewerOwnershipTransfer() async {
        let access = TransactionAccess(localStorage: localStorage)
        let transaction = makeTransaction(id: "paid")
        facade.purchaseResult = transaction
        service.error = unacceptablePurchaseError()
        service.onSend = { [weak self] in
            self?.config.userId = "QON_next"
            self?.manager.userDidChange()
            access.confirm("paid", ownerId: "QON_next")
        }

        _ = try? await manager.purchase(makeProduct())

        XCTAssertEqual(access.owner(of: "paid"), "QON_next")
        XCTAssertTrue(access.snapshot().allows(transaction, userId: "QON_next"))
    }

    func testLateTerminalRefusalDoesNotFinishWhenTheVerdictCannotBeSaved() async throws {
        manager = makeManager(launchMode: .subscriptionManagement)
        facade.purchaseResult = makeTransaction(id: "paid")
        service.error = unacceptablePurchaseError()
        service.onSend = { [weak self] in
            self?.config.userId = "QON_next"
            self?.manager.userDidChange()
            self?.localStorage.setError = MockError.stubbed
        }

        do {
            _ = try await manager.purchase(makeProduct())
            XCTFail("the original refusal must remain visible")
        } catch let error as QonversionError {
            XCTAssertEqual(error.type, .purchaseReportingFailed)
            XCTAssertEqual(error.apiCode, "conflicting_purchase_found")
        }
        XCTAssertTrue(facade.finishedTransactions.isEmpty)
    }

    func testAPurchaseTheGatewayRefusedOverTheBodyStaysReportable() async {
        // 400 invalid_data says the SDK sent a field the gateway would not
        // take, not that the purchase is bad. Finishing it would destroy the
        // store's only copy of a purchase the user paid for.
        manager = makeManager(launchMode: .subscriptionManagement)
        facade.purchaseResult = makeTransaction(id: "p1")
        service.error = malformedBodyError()

        _ = try? await manager.purchase(makeProduct())

        let rejected: [String]? = try? localStorage.object(forKey: "qonversion.keys.rejectedTransactions", dataType: [String].self)
        XCTAssertNil(rejected, "a body the SDK got wrong must not ban the purchase forever")
        XCTAssertTrue(facade.finishedTransactions.isEmpty, "an unreported transaction must stay unfinished for a re-report")

        service.error = nil
        facade.unfinishedTransactionsResult = [makeTransaction(id: "p1")]
        await manager.processUnfinishedTransactions()

        XCTAssertEqual(service.sentTransactions.map(\.transaction.id), ["p1", "p1"], "a fixed client must post the transaction again")
        XCTAssertEqual(facade.finishedTransactions.map(\.id), ["p1"])
    }

    func testAnObservedTransactionRefusedOverTheBodyStaysReportable() async {
        manager = makeManager(launchMode: .subscriptionManagement)
        service.error = malformedBodyError()
        facade.unfinishedTransactionsResult = [makeTransaction(id: "u1")]
        await manager.processUnfinishedTransactions()
        XCTAssertEqual(service.sentTransactions.count, 1)

        XCTAssertTrue(facade.finishedTransactions.isEmpty, "finishing a transaction the SDK never reported loses the purchase for good")
        let rejected: [String]? = try? localStorage.object(forKey: "qonversion.keys.rejectedTransactions", dataType: [String].self)
        XCTAssertNil(rejected, "a body the SDK got wrong must not ban the purchase forever")

        service.error = nil
        manager.transactionUpdated(makeTransaction(id: "u1"))

        await waitUntil { self.service.sentTransactions.count >= 2 }
        XCTAssertEqual(service.sentTransactions.count, 2, "a fixed client must post the transaction again")
    }

    func testTheSweepReReportsATransactionRestoreLostOverTheBody() async throws {
        // A malformed report fails restore without banning the transaction.
        // A corrected client must still be able to deliver it later.
        manager = makeManager(launchMode: .subscriptionManagement)
        facade.restoreResult = [makeTransaction(id: "t1")]
        service.error = malformedBodyError()
        entitlementsManager.entitlementsResult = ["unrelated": entitlement(id: "unrelated")]
        do {
            _ = try await manager.restore()
            XCTFail("unrelated entitlements must not hide an unsent restore report")
        } catch let error as QonversionError {
            XCTAssertEqual(error.type, .restoreFailed)
            XCTAssertEqual(error.apiCode, "invalid_data")
        }
        XCTAssertTrue(facade.finishedTransactions.isEmpty)
        XCTAssertTrue(entitlementsManager.calls.isEmpty)

        let rejected: [String]? = try? localStorage.object(forKey: "qonversion.keys.rejectedTransactions", dataType: [String].self)
        XCTAssertNil(rejected, "a body the SDK got wrong must not ban the purchase forever")

        service.error = nil
        facade.unfinishedTransactionsResult = [makeTransaction(id: "t1")]
        await manager.processUnfinishedTransactions()

        XCTAssertEqual(service.sentTransactions.count, 2, "a fixed client must post the transaction again")
        XCTAssertEqual(facade.finishedTransactions.map(\.id), ["t1"], "only a delivered report may finish the transaction")
    }

    func testHandleTransactionsRePostsATransactionLostOverTheBody() async {
        service.error = malformedBodyError()
        let firstResult: Bool = await manager.handle(transactions: [makeTransaction(id: "t1")])

        // The host hands its transactions over on every launch (Analytics mode).
        service.error = nil
        let secondResult: Bool = await manager.handle(transactions: [makeTransaction(id: "t1")])

        XCTAssertFalse(firstResult, "a report a fixed client can still deliver is a failure the host may retry")
        XCTAssertTrue(secondResult)
        XCTAssertEqual(service.sentTransactions.count, 2, "a fixed client must post the transaction again")
    }

    func testATerminallyRejectedTransactionIsNotFinishedInAnalyticsMode() async {
        manager = makeManager(launchMode: .analytics)
        service.error = unacceptablePurchaseError()

        manager.transactionUpdated(makeTransaction(id: "rejected-1"))

        await waitUntil { self.service.sentTransactions.count >= 1 }
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(facade.finishedTransactions.isEmpty, "Analytics mode never finishes a transaction the SDK did not purchase")
    }

    func testTerminalRejectionDoesNotFinishInSubscriptionManagement() async {
        manager = makeManager(launchMode: .subscriptionManagement)
        service.error = unacceptablePurchaseError()
        facade.unfinishedTransactionsResult = [makeTransaction(id: "rejected-1")]
        await manager.processUnfinishedTransactions()
        XCTAssertTrue(facade.finishedTransactions.isEmpty)
    }

    func testATerminallyRejectedTransactionIsNotReReportedOnRedelivery() async {
        manager = makeManager(launchMode: .analytics)
        service.error = unacceptablePurchaseError()
        manager.transactionUpdated(makeTransaction(id: "rejected-1"))
        await waitUntil { self.service.sentTransactions.count >= 1 }

        // The store re-delivers the still-unfinished transaction on the next
        // launch (or the listener fires again for the same one).
        manager.transactionUpdated(makeTransaction(id: "rejected-1"))
        try? await Task.sleep(nanoseconds: 100_000_000)

        XCTAssertEqual(service.sentTransactions.count, 1, "a terminally rejected transaction must not be posted again")
    }

    func testANonTerminalReportFailureRemainsRetriableUnlikeARejection() async {
        manager = makeManager(launchMode: .analytics)
        service.error = URLError(.notConnectedToInternet)
        facade.unfinishedTransactionsResult = [makeTransaction(id: "offline-1")]
        await manager.processUnfinishedTransactions()
        XCTAssertEqual(service.sentTransactions.count, 1)

        service.error = nil
        manager.transactionUpdated(makeTransaction(id: "offline-1"))
        await waitUntil { self.service.sentTransactions.count >= 2 }

        XCTAssertEqual(service.sentTransactions.count, 2, "an offline failure must stay retriable, unlike a terminal rejection")
    }

    func testRestoreDoesNotTreatAnUnclassified422AsAPermanentRefusal() async throws {
        facade.restoreResult = [makeTransaction(id: "unclassified")]
        service.error = rejectedError(statusCode: 422)

        do {
            _ = try await manager.restore()
            XCTFail("a status without a purchase verdict cannot silently skip a report")
        } catch let error as QonversionError {
            XCTAssertEqual(error.type, .restoreFailed)
        }
        XCTAssertFalse(TransactionAccess(localStorage: localStorage).snapshot().denials.contains("unclassified"))
    }

    func testDetailedRestoreReportsPartialFailureInEitherOrder() async throws {
        for failedID in ["first", "second"] {
            facade.restoreResult = [makeTransaction(id: "first", productId: "a", purchaseDate: .now),
                                    makeTransaction(id: "second", productId: "b", purchaseDate: .distantPast)]
            entitlementsManager.entitlementsResult = ["premium": entitlement(id: "premium")]
            service.onSend = { [weak service] in
                guard let service else { return }
                service.error = service.sentTransactions.last?.transaction.id == failedID
                    ? QonversionError(type: .unknown, additionalInfo: [ErrorConstants.statusCodeKey.rawValue: 422],
                                       apiCode: "restore_required") : nil
            }
            let result = try await manager.restoreWithResult()
            XCTAssertEqual(service.sentTransactions.suffix(2).map(\.transaction.id), ["first", "second"])
            XCTAssertEqual(result.failures.map(\.transactionId), [failedID])
            XCTAssertEqual(result.failures.first?.productId, failedID == "first" ? "a" : "b")
            XCTAssertEqual(result.failures.first?.error.apiCode, "restore_required")
            XCTAssertEqual(Array(result.entitlements.keys), ["premium"])
            XCTAssertTrue(facade.finishedTransactions.isEmpty)
        }
        XCTAssertEqual(service.sentTransactions.count, 4)
    }

    func testDetailedRestoreReturnsAllFailuresAndIndependentRights() async throws {
        facade.restoreResult = [makeTransaction(id: "a"), makeTransaction(id: "b")]
        service.error = malformedBodyError()
        entitlementsManager.entitlementsResult = ["manual": entitlement(id: "manual")]
        let result = try await manager.restoreWithResult()
        XCTAssertEqual(Set(result.failures.compactMap(\.transactionId)), ["a", "b"])
        XCTAssertEqual(Array(result.entitlements.keys), ["manual"])
        XCTAssertTrue(entitlementsManager.localFallbackTransactions.isEmpty)
    }

    func testDetailedRestoreOfflineAccessStillReportsDeliveryFailure() async throws {
        facade.restoreResult = [makeTransaction(id: "offline")]
        service.error = QonversionError(type: .internal)
        entitlementsManager.localFallbackResult = ["premium": entitlement(id: "premium")]
        let result = try await manager.restoreWithResult()
        XCTAssertEqual(Array(result.entitlements.keys), ["premium"])
        XCTAssertEqual(result.failures.map(\.transactionId), ["offline"])
        XCTAssertTrue(facade.finishedTransactions.isEmpty)
    }

    func testOfflineRestoreSpendsOneRetryBudgetAndReplaysEveryDistinctPurchaseForTheOriginalUser() async throws {
        let defaults = TestDefaults.makeIsolated()
        let queue = RequestsStorage(userDefaults: defaults, storeKey: "restore")
        let network = MockNetworkProvider()
        network.error = URLError(.notConnectedToInternet)
        let processor = RequestProcessor(
            baseURL: "https://api.qonversion.io/", networkProvider: network, headersBuilder: MockHeadersBuilder(),
            errorHandler: MockNetworkErrorHandler(), decoder: MockResponseDecoder(), retriableRequestKinds: [.createPurchase],
            requestsStorage: queue, rateLimiter: MockRateLimiter(), transportRetryDelayCeiling: 0,
            userIdProvider: config, transactionAccess: TransactionAccess(localStorage: localStorage)
        )
        let liveService = PurchasesService(requestProcessor: processor, appBundleId: "test")
        manager = makeManager(launchMode: .subscriptionManagement, purchaseService: liveService)
        let transactions = (1...3).map { index in
            makeTransaction(id: "tx-\(index)", productId: "same.sku", purchaseDate: Date(timeIntervalSince1970: Double(index)),
                            jws: "proof-\(index)")
        }
        facade.restoreResult = transactions + [transactions[0]]
        entitlementsManager.localFallbackResult = ["premium": entitlement(id: "premium")]
        let result = try await manager.restoreWithResult()
        let sends = RequestProcessor.maxTransportRetries + 1
        XCTAssertEqual(network.sentRequests.count, sends)
        XCTAssertEqual(result.failures.map(\.transactionId), ["tx-3", "tx-2", "tx-1"])
        XCTAssertTrue(result.failures.allSatisfy { $0.error.allowsLocalEntitlementsFallback })
        XCTAssertEqual(result.entitlements["premium"]?.active, true)
        XCTAssertTrue(facade.finishedTransactions.isEmpty)

        let saved = RequestsStorage(userDefaults: defaults, storeKey: "restore").fetchRequests()
        XCTAssertEqual(saved.map(\.transactionId), ["tx-3", "tx-2", "tx-1"])
        XCTAssertEqual(saved.map(\.attempt), [sends, 0, 0])
        XCTAssertTrue(saved.allSatisfy { $0.operation == .restore && $0.purchaseUserId == uid && !$0.requiresUserCreation })
        let body = try JSONSerialization.jsonObject(with: XCTUnwrap(saved.last?.body)) as? [String: Any]
        XCTAssertEqual((body?["store_data"] as? [String: Any])?["receipt"] as? String, "proof-1")

        config.userId = "another-user"
        network.error = nil
        network.responseData = Data("{\"user_id\":\"\(uid)\"}".utf8)
        try await requireReplayCompletion(processor.processStoredRequests())
        let replayed = network.sentRequests.dropFirst(sends)
        XCTAssertEqual(replayed.count, 3)
        XCTAssertTrue(replayed.allSatisfy { $0.url?.path == "/v4/users/\(uid)/purchases" && $0.value(forHTTPHeaderField: "Trigger") == "Restore" })
        XCTAssertEqual(replayed.compactMap { $0.value(forHTTPHeaderField: "Attempt") }.sorted(), ["1", "1", String(sends + 1)])
        XCTAssertTrue(queue.fetchRequests().isEmpty)
    }

    func testRestoreStillSendsNextReportAfterHTTPResponseOrCanceledTransport() async throws {
        for failure in [blockedError("restore_required"), rejectedError(statusCode: 429),
                        QonversionError(type: .internal, additionalInfo: [ErrorConstants.statusCodeKey.rawValue: 503]),
                        QonversionError(type: .invalidResponse, error: URLError(.cancelled))] {
            let prefix = String(service.sentTransactions.count)
            let before = service.sentTransactions.count
            facade.restoreResult = [makeTransaction(id: prefix + "-1"), makeTransaction(id: prefix + "-2")]
            service.onSend = { [weak service] in
                guard let service else { return }
                service.error = service.sentTransactions.count == before + 1 ? failure : nil
            }
            let result = try await manager.restoreWithResult()
            XCTAssertEqual(result.failures.count, 1)
            XCTAssertEqual(service.sentTransactions.count, before + 2)
            XCTAssertTrue(service.pendingPurchases.isEmpty)
        }
    }

    func testOfflineRestoreStillAttemptsAnUnqueueableTransaction() async throws {
        facade.restoreResult = [makeTransaction(id: "one", purchaseDate: Date()),
                                Qonversion.Transaction(id: nil, productId: "no-id", jws: "proof")]
        service.error = QonversionError(type: .networkConnectionFailed)
        let result = try await manager.restoreWithResult()
        XCTAssertEqual(service.sentTransactions.count, 2)
        XCTAssertEqual(result.failures.count, 2)
        XCTAssertTrue(service.pendingPurchases.isEmpty)
    }

    func testDetailedRestoreContinuesAfterTemporaryFailureAndRefreshesRights() async throws {
        facade.restoreResult = [makeTransaction(id: "a"), makeTransaction(id: "b")]
        service.onSend = { [weak service] in
            guard let service else { return }
            service.error = service.sentTransactions.count == 1 ? QonversionError(type: .internal) : nil
        }
        entitlementsManager.entitlementsResult = ["premium": entitlement(id: "premium")]
        let result = try await manager.restoreWithResult()
        XCTAssertEqual(service.sentTransactions.count, 2)
        XCTAssertEqual(result.failures.count, 1)
        XCTAssertEqual(Array(result.entitlements.keys), ["premium"])
        XCTAssertEqual(entitlementsManager.invalidationCallsCount, 1)
    }

    func testDetailedRestoreDoesNotExposeFailuresAfterAccountChange() async throws {
        facade.restoreResult = [makeTransaction(id: "old")]
        service.error = malformedBodyError()
        entitlementsManager.onResolve = { [weak self] in
            guard let self else { return }
            self.config.userId = "QON_next"
            self.entitlementsManager.onResolve = nil
            self.entitlementsManager.entitlementsResult = ["new": self.entitlement(id: "new")]
        }
        let result = try await manager.restoreWithResult()
        XCTAssertTrue(result.failures.isEmpty)
        XCTAssertEqual(Array(result.entitlements.keys), ["new"])
    }

    func testRestoreReportsTheRemainingTransactionsAfterARejectedOne() async throws {
        // A fraud verdict applies only to the refused transaction.
        // The others still have to reach the backend, and the
        // host still has to get its entitlements instead of an exception.
        facade.restoreResult = [makeTransaction(id: "rejected-1", productId: "com.app.gone"),
                                makeTransaction(id: "kept-1", productId: "com.app.pro")]
        entitlementsManager.entitlementsResult = ["premium": entitlement(id: "premium")]
        service.error = unacceptablePurchaseError()
        service.onSend = { [weak self] in
            guard let self, self.service.sentTransactions.count > 1 else { return }
            self.service.error = nil
        }

        let entitlements: [String: Qonversion.Entitlement] = try await manager.restore()

        try await requireRecordedRejection("rejected-1")
        XCTAssertEqual(service.sentTransactions.map(\.transaction.id), ["rejected-1", "kept-1"],
                       "one refused transaction must not cancel the reports that follow it")
        XCTAssertEqual(entitlements.keys.sorted(), ["premium"])
    }

    func testRestoreRetriesATransactionTheBackendRefusedForGood() async throws {
        // An explicit restore is the only recovery the host can offer, and the
        // refusal may have come from an outage the backend has since fixed.
        facade.restoreResult = [makeTransaction(id: "rejected-1")]
        service.error = unacceptablePurchaseError()
        _ = try await manager.restore()
        try await requireRecordedRejection("rejected-1")

        service.error = nil
        facade.restoreResult = [makeTransaction(id: "rejected-1")]
        let relaunched: PurchasesManager = makeManager()
        _ = try await relaunched.restore()

        XCTAssertEqual(service.sentTransactions.count, 2, "a restore the host asked for must report a refused transaction again")
        XCTAssertFalse(TransactionAccess(localStorage: localStorage).snapshot().denials.contains("rejected-1"))
    }

    func testExplicitRestoreAfterObservedRefusalAllowsRedeliveryInSameSession() async throws {
        let gate = TransactionReportsGate()
        manager = makeManager(launchMode: .subscriptionManagement, reportsGate: gate)
        let id = "refused-then-restored"
        let transaction = makeTransaction(id: id)
        let collector = StreamCollector(manager.deferredPurchases())
        facade.unfinishedTransactionsResult = [transaction]
        service.error = unacceptablePurchaseError()
        await manager.processUnfinishedTransactions()
        try await requireRecordedRejection(id)
        XCTAssertTrue(facade.finishedTransactions.isEmpty)
        XCTAssertFalse(gate.wasReported(id))

        service.error = nil
        facade.restoreResult = [transaction]
        entitlementsManager.entitlementsResult = ["premium": entitlement(id: "premium")]
        let outcome = try await manager.restoreWithResult()
        XCTAssertTrue(outcome.failures.isEmpty)
        XCTAssertTrue(TransactionAccess(localStorage: localStorage).snapshot().isConfirmed(id, userId: uid))
        XCTAssertEqual(service.sentTriggers, [.initialization, .restore])
        XCTAssertTrue(gate.wasReported(id))

        manager.transactionUpdated(transaction)
        await waitUntil { await !collector.received.isEmpty }
        let received = await collector.received
        XCTAssertEqual(facade.finishedTransactions.map(\.id), [id])
        XCTAssertEqual(received.map(\.transaction.id), [id])
        XCTAssertEqual(service.sentTransactions.count, 2)
    }

    func testSweepLeavesRefusedRestoreUnfinished() async throws {
        manager = makeManager(launchMode: .subscriptionManagement)
        facade.restoreResult = [makeTransaction(id: "t1")]
        service.error = unacceptablePurchaseError()
        _ = try await manager.restore()

        service.error = nil
        facade.unfinishedTransactionsResult = [makeTransaction(id: "t1")]
        await manager.processUnfinishedTransactions()

        XCTAssertTrue(facade.finishedTransactions.isEmpty)
        XCTAssertEqual(service.sentTransactions.count, 1, "a report the backend refused for good must not be posted again")
    }

    func testPurchaseFailsInsteadOfRePostingARefusedTransaction() async throws {
        // The store hands the very same transaction back on every re-buy of an
        // owned non-consumable, and it takes no money for it. Re-posting the
        // report the backend already refused cannot succeed — but answering
        // with a result the host cannot tell from a granted purchase is worse
        // than the exception the first refusal already gave it.
        manager = makeManager(launchMode: .subscriptionManagement)
        facade.restoreResult = [makeTransaction(id: "t1")]
        service.error = unacceptablePurchaseError()
        _ = try await manager.restore()

        service.error = nil
        facade.purchaseResult = makeTransaction(id: "t1")
        entitlementsManager.entitlementsResult = ["premium": entitlement(id: "premium")]

        do {
            _ = try await manager.purchase(makeProduct())
            XCTFail("Expected the refused transaction to throw")
        } catch let error as QonversionError {
            XCTAssertEqual(error.type, .purchaseReportingFailed, "the host must get the same failure the first refusal gave it")
        } catch {
            XCTFail("Unexpected error type: \(error)")
        }

        XCTAssertEqual(service.sentTransactions.count, 1, "a report the backend refused for good must not be posted again by a purchase")
    }

    func testAPurchaseTheBackendRefusedForGoodIsRecordedWithoutFinishing() async {
        manager = makeManager(launchMode: .subscriptionManagement)
        facade.purchaseResult = makeTransaction(id: "p1")
        service.error = unacceptablePurchaseError()

        do {
            _ = try await manager.purchase(makeProduct())
            XCTFail("Expected the refused report to throw")
        } catch let error as QonversionError {
            XCTAssertEqual(error.type, .purchaseReportingFailed)
        } catch {
            XCTFail("Unexpected error type: \(error)")
        }

        let rejected: [String]? = try? localStorage.object(forKey: "qonversion.keys.rejectedTransactions", dataType: [String].self)
        XCTAssertEqual(rejected, ["p1"], "the refusal must outlive this launch, or the next one posts it again")
        XCTAssertTrue(facade.finishedTransactions.isEmpty)
    }

    func testAPurchaseAnsweredWithNotFoundStaysRetriable() async {
        // The backend answers 404 when the user row is not there yet — the
        // report is not refused, so nothing may be banned or finished.
        manager = makeManager(launchMode: .subscriptionManagement)
        facade.purchaseResult = makeTransaction(id: "p1")
        service.error = rejectedError(statusCode: 404)

        _ = try? await manager.purchase(makeProduct())

        let rejected: [String]? = try? localStorage.object(forKey: "qonversion.keys.rejectedTransactions", dataType: [String].self)
        XCTAssertNil(rejected, "a missing user must not ban the transaction forever")
        XCTAssertTrue(facade.finishedTransactions.isEmpty, "an unreported transaction must stay unfinished for a re-report")

        service.error = nil
        facade.unfinishedTransactionsResult = [makeTransaction(id: "p1")]
        await manager.processUnfinishedTransactions()

        XCTAssertEqual(service.sentTransactions.map(\.transaction.id), ["p1", "p1"], "the next launch must post the transaction again")
        XCTAssertEqual(facade.finishedTransactions.map(\.id), ["p1"])
    }

    func testHandleTransactionsNeitherRePostsNorFailsOverARefusedTransaction() async {
        service.error = unacceptablePurchaseError()
        let firstResult: Bool = await manager.handle(transactions: [makeTransaction(id: "t1")])

        // The host hands its transactions over on every launch (Analytics mode).
        service.error = nil
        let secondResult: Bool = await manager.handle(transactions: [makeTransaction(id: "t1")])

        XCTAssertEqual(service.sentTransactions.count, 1, "a transaction the backend refused for good must not be posted again")
        XCTAssertTrue(firstResult, "a report nothing can make succeed is not a failure the host may retry")
        XCTAssertTrue(secondResult)
        XCTAssertTrue(facade.finishedTransactions.isEmpty, "the host app owns the transaction lifecycle here")
    }

    // Recording a send precedes the mock reading its error. Wait for the
    // manager to persist the refusal before changing the stub or the user.
    private func requireRecordedRejection(_ id: String) async throws {
        try await requireCacheCheckpoint {
            let rejected = try? localStorage.object(forKey: "qonversion.keys.rejectedTransactions", dataType: [String].self)
            return rejected?.contains(id) == true
        }
    }

    func testHistoricalSyncSkipsATransactionTheBackendRejectedForGood() async throws {
        service.error = unacceptablePurchaseError()
        manager.transactionUpdated(makeTransaction(id: "rejected-1"))
        try await requireRecordedRejection("rejected-1")

        service.error = nil
        facade.historicalDataResult = [makeTransaction(id: "rejected-1")]
        await manager.syncHistoricalData()

        XCTAssertEqual(service.sentTransactions.count, 1, "the sync must not re-post a report the backend already refused")
        XCTAssertTrue(localStorage.bool(forKey: "qonversion.keys.historicalDataSynced"),
                      "skipping a rejected transaction leaves nothing to retry")
    }

    func testUserChangeForgetsRejectedTransactionsSoTheNewUsersAttemptIsNotSkipped() async throws {
        manager = makeManager(launchMode: .analytics)
        service.error = unacceptablePurchaseError()
        manager.transactionUpdated(makeTransaction(id: "rejected-1"))
        try await requireRecordedRejection("rejected-1")

        manager.userDidChange()
        service.error = nil
        manager.transactionUpdated(makeTransaction(id: "rejected-1"))

        await waitUntil { self.service.sentTransactions.count >= 2 }
        XCTAssertEqual(service.sentTransactions.count, 2, "the previous user's rejection must not skip the new user's own attempt")
    }

    // MARK: - deferred purchases (Ask to Buy / SCA parity)

    func testDeferredPurchaseIsEmittedInAnalyticsModeWithoutFinishing() async {
        // The approval of a pending purchase must reach the host in BOTH
        // modes — only the transaction lifecycle differs.
        manager = makeManager(launchMode: .analytics)
        entitlementsManager.entitlementsResult = ["premium": entitlement(id: "premium")]
        let collector = StreamCollector(manager.deferredPurchases())

        manager.transactionUpdated(makeTransaction(id: "u1"))

        await waitUntil { await !collector.received.isEmpty }
        let received = await collector.received
        XCTAssertEqual(received.first?.transaction.id, "u1")
        XCTAssertEqual(received.first?.entitlements.keys.sorted(), ["premium"])
        XCTAssertEqual(received.first?.entitlementsSource, .backend)
        XCTAssertTrue(facade.finishedTransactions.isEmpty, "the host app owns the lifecycle in Analytics mode")
    }

    func testDeferredPurchaseIsEmittedInSubscriptionManagementMode() async {
        manager = makeManager(launchMode: .subscriptionManagement)
        entitlementsManager.entitlementsResult = ["premium": entitlement(id: "premium")]
        let collector = StreamCollector(manager.deferredPurchases())

        manager.transactionUpdated(makeTransaction(id: "u1"))

        await waitUntil { await !collector.received.isEmpty }
        let received = await collector.received
        XCTAssertEqual(received.first?.transaction.id, "u1")
        XCTAssertEqual(received.first?.entitlementsSource, .backend)
        await waitUntil { !self.facade.finishedTransactions.isEmpty }
        XCTAssertEqual(facade.finishedTransactions.map(\.id), ["u1"])
    }

    func testDeferredPurchaseIsEmittedWithLocalEntitlementsWhenTheReportFails() async {
        // An unreachable backend must not swallow the approval: production
        // calculates the entitlements locally and still notifies the host.
        manager = makeManager(launchMode: .subscriptionManagement)
        service.error = QonversionError(type: .internal)                       // 5xx
        entitlementsManager.localFallbackResult = ["premium": entitlement(id: "premium")]
        let collector = StreamCollector(manager.deferredPurchases())

        manager.transactionUpdated(makeTransaction(id: "u1"))

        await waitUntil { await !collector.received.isEmpty }
        let received = await collector.received
        XCTAssertEqual(received.first?.entitlements.keys.sorted(), ["premium"])
        XCTAssertEqual(received.first?.entitlementsSource, .localCalculation)
        XCTAssertEqual(entitlementsManager.localFallbackTransactions.first?.map(\.id), ["u1"])
        XCTAssertTrue(facade.finishedTransactions.isEmpty, "an unreported transaction stays unfinished")
    }

    func testDeferredPurchaseOfAConsumableIsIdentifiableWithoutEntitlements() async {
        // A consumable grants no entitlement: without the transaction in the
        // signal the host could not tell that anything happened at all.
        manager = makeManager(launchMode: .subscriptionManagement)
        entitlementsManager.entitlementsResult = [:]
        let collector = StreamCollector(manager.deferredPurchases())

        manager.transactionUpdated(makeTransaction(id: "coins-1", productId: "com.app.coins"))

        await waitUntil { await !collector.received.isEmpty }
        let received = await collector.received
        XCTAssertEqual(received.first?.transaction.id, "coins-1")
        XCTAssertEqual(received.first?.transaction.productId, "com.app.coins")
        XCTAssertTrue(received.first?.entitlements.isEmpty ?? false)
    }

    func testDeferredPurchaseLabelsLocallyCalculatedEntitlementsAsSuch() async {
        // The report reached the backend, but the entitlements request did
        // not: the entitlements manager answers from its fault-tolerance
        // path, and labelling that as .backend would be a lie.
        manager = makeManager(launchMode: .subscriptionManagement)
        entitlementsManager.entitlementsResult = ["premium": entitlement(id: "premium")]
        entitlementsManager.entitlementsSource = .localCalculation
        let collector = StreamCollector(manager.deferredPurchases())

        manager.transactionUpdated(makeTransaction(id: "u1"))

        await waitUntil { await !collector.received.isEmpty }
        let received = await collector.received
        XCTAssertEqual(received.first?.entitlementsSource, .localCalculation)
    }

    // MARK: - the host sees every purchase exactly once

    func testTransactionAlreadySurfacedInAPreviousSessionIsReportedButNotEmitted() async {
        // Transaction.updates redelivers every unfinished transaction on each
        // cold start; in Analytics mode nothing is ever finished, so without
        // this gate the host would get ancient purchases as fresh ones on
        // every launch.
        manager = makeManager(launchMode: .analytics)
        try? localStorage.set(["old-1"], forKey: "qonversion.keys.surfacedTransactions")
        manager = makeManager(launchMode: .analytics)
        entitlementsManager.entitlementsResult = ["premium": entitlement(id: "premium")]
        let collector = StreamCollector(manager.deferredPurchases())

        manager.transactionUpdated(makeTransaction(id: "old-1"))

        await waitUntil { self.service.sentTransactions.count >= 1 }
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(service.sentTransactions.map(\.transaction.id), ["old-1"], "reporting is unchanged")
        let received = await collector.received
        XCTAssertTrue(received.isEmpty, "the host has already seen this purchase")
    }

    func testNewTransactionIsEmittedOnceAndNotAgainOnRedelivery() async {
        manager = makeManager(launchMode: .analytics)
        entitlementsManager.entitlementsResult = ["premium": entitlement(id: "premium")]
        let collector = StreamCollector(manager.deferredPurchases())

        manager.transactionUpdated(makeTransaction(id: "fresh-1"))
        await waitUntil { await !collector.received.isEmpty }

        // The next cold start re-delivers the same unfinished transaction to
        // a brand new manager over the same storage.
        let relaunched: PurchasesManager = makeManager(launchMode: .analytics)
        let relaunchedCollector = StreamCollector(relaunched.deferredPurchases())
        relaunched.transactionUpdated(makeTransaction(id: "fresh-1"))
        try? await Task.sleep(nanoseconds: 200_000_000)

        let received = await collector.received
        let receivedAfterRelaunch = await relaunchedCollector.received
        XCTAssertEqual(received.count, 1)
        XCTAssertTrue(receivedAfterRelaunch.isEmpty, "a purchase the host already saw must not come back on the next launch")
    }

    func testSynchronousPurchaseWithAFailedReportIsNotReSurfacedAsDeferred() async throws {
        // The purchase answered its caller directly; the failed report
        // releases the dedup gate, so the updates listener may pick the same
        // transaction up — the host must not be told about it twice.
        manager = makeManager(launchMode: .subscriptionManagement)
        facade.purchaseResult = makeTransaction(id: "p1")
        service.error = QonversionError(type: .internal)                       // 5xx
        entitlementsManager.localFallbackResult = ["premium": entitlement(id: "premium")]
        let collector = StreamCollector(manager.deferredPurchases())

        _ = try await manager.purchase(makeProduct())
        service.error = nil
        manager.transactionUpdated(makeTransaction(id: "p1"))
        try? await Task.sleep(nanoseconds: 200_000_000)

        let received = await collector.received
        XCTAssertTrue(received.isEmpty, "the caller already got this transaction as a purchase result")
    }

    func testAPurchaseWhoseReportWasRejectedIsStillSurfacedOnRedelivery() async {
        // A rejected report (422 / 400 — nothing the local fallback may
        // answer) makes purchase() THROW: the host got an exception, not a
        // PurchaseResult, so it never learned about the transaction. Marking
        // it surfaced before the report means the store's next delivery of the
        // same unfinished transaction is swallowed as "already seen".
        manager = makeManager(launchMode: .subscriptionManagement)
        facade.purchaseResult = makeTransaction(id: "p1")
        service.error = QonversionError(type: .receiptValidationError)
        let collector = StreamCollector(manager.deferredPurchases())

        do {
            _ = try await manager.purchase(makeProduct())
            XCTFail("Expected the rejected report to throw")
        } catch let error as QonversionError {
            XCTAssertEqual(error.type, .purchaseReportingFailed)
        } catch {
            XCTFail("Unexpected error type: \(error)")
        }

        service.error = nil
        entitlementsManager.entitlementsResult = ["premium": entitlement(id: "premium")]
        manager.transactionUpdated(makeTransaction(id: "p1"))
        await waitUntil { await !collector.received.isEmpty }

        let received: [Qonversion.DeferredPurchase] = await collector.received
        XCTAssertEqual(received.map(\.transaction.id), ["p1"], "a purchase the host was never handed must still reach it")
    }

    func testMoreUnfinishedTransactionsThanTheSurfacedLimitAreNotRepeatedOnTheNextLaunch() async {
        // Analytics mode finishes nothing, so the store hands the whole
        // unfinished set back on every cold start. A surfaced set that evicts
        // its oldest ids at a fixed limit forgets the transactions above it and
        // re-delivers them as fresh purchases, launch after launch.
        manager = makeManager(launchMode: .analytics)
        entitlementsManager.entitlementsResult = [:]
        let total = 250
        let transactions: [Qonversion.Transaction] = (1...total).map {
            makeTransaction(id: "t\($0)", productId: "com.app.consumable")
        }
        facade.unfinishedTransactionsResult = transactions
        let subscription = manager.deferredPurchases()

        // Subscribe first but leave the consumer suspended for the entire sweep.
        // Scheduling must not decide whether a purchase reaches the host.
        await manager.processUnfinishedTransactions()
        let collector = StreamCollector(subscription)
        await waitUntil { await collector.received.last?.transaction.id == "t\(total)" }
        let firstLaunch: [Qonversion.DeferredPurchase] = await collector.received
        XCTAssertEqual(firstLaunch.count, total, "every unfinished transaction reaches the host once")

        // The next cold start: a fresh manager over the same storage, handed
        // the very same unfinished set.
        let relaunched: PurchasesManager = makeManager(launchMode: .analytics)
        let relaunchedCollector = StreamCollector(relaunched.deferredPurchases())

        await relaunched.processUnfinishedTransactions()
        // A transaction the listener DOES surface marks the point where the
        // sweep's emissions, if any, would already have arrived.
        relaunched.transactionUpdated(makeTransaction(id: "marker", productId: "com.app.lite"))
        await waitUntil(timeout: 20.0) { await !relaunchedCollector.received.isEmpty }

        let secondLaunch: [Qonversion.DeferredPurchase] = await relaunchedCollector.received
        XCTAssertEqual(secondLaunch.map(\.transaction.id), ["marker"],
                       "no purchase the host already saw may come back, however many are unfinished")
    }

    func testAnObservedTransactionOfAnInFlightPurchaseIsNotDeliveredTwice() async throws {
        // StoreKit may hand the same transaction to the updates listener while
        // the purchase call is still inside the payment sheet. The purchase
        // answers its caller with a PurchaseResult in every branch, so the
        // listener steps aside — and it steps aside BEFORE touching the
        // transaction: no report, no finish, nothing claimed while the sheet
        // is still up.
        manager = makeManager(launchMode: .subscriptionManagement)
        let transaction: Qonversion.Transaction = makeTransaction(id: "p1")
        facade.purchaseResult = transaction
        entitlementsManager.entitlementsResult = ["premium": entitlement(id: "premium")]
        let collector = StreamCollector(manager.deferredPurchases())
        var touchedDuringTheSheet = true

        facade.onPurchase = { [weak self] in
            guard let self else { return }
            self.manager.transactionUpdated(transaction)
            // Long enough for the listener task to have run to completion.
            try? await Task.sleep(nanoseconds: 200_000_000)
            touchedDuringTheSheet = !self.facade.finishedTransactions.isEmpty || !self.service.sentTransactions.isEmpty
        }

        let result: Qonversion.PurchaseResult = try await manager.purchase(makeProduct())

        XCTAssertFalse(touchedDuringTheSheet, "the listener must step aside before reporting or finishing")
        XCTAssertEqual(result.transaction.id, "p1")
        XCTAssertEqual(service.sentTransactions.map(\.transaction.id), ["p1"], "the purchase reports it exactly once")
        XCTAssertEqual(facade.finishedTransactions.map(\.id), ["p1"], "the purchase finishes it exactly once")
        let received = await collector.received
        XCTAssertTrue(received.isEmpty, "the caller gets this transaction as the purchase result")
    }

    func testATransactionSteppedAsideForAFailedPurchaseIsSurfacedOnRedelivery() async {
        // An Ask to Buy approval for product X lands while purchase(X) is in
        // flight, and the user then cancels the sheet. The listener stepped
        // aside, so the approval must still be intact: unreported, unfinished
        // and unsurfaced — and the store's next delivery of it reaches the
        // host as a deferred purchase.
        manager = makeManager(launchMode: .subscriptionManagement)
        let transaction: Qonversion.Transaction = makeTransaction(id: "p1")
        facade.purchaseError = QonversionError(type: .purchaseCanceled)
        entitlementsManager.entitlementsResult = ["premium": entitlement(id: "premium")]
        let collector = StreamCollector(manager.deferredPurchases())

        facade.onPurchase = { [weak self] in
            guard let self else { return }
            self.manager.transactionUpdated(transaction)
            try? await Task.sleep(nanoseconds: 200_000_000)
        }

        do {
            _ = try await manager.purchase(makeProduct())
            XCTFail("Expected the canceled purchase to throw")
        } catch let error as QonversionError {
            XCTAssertEqual(error.type, .purchaseCanceled)
        } catch {
            XCTFail("Unexpected error type: \(error)")
        }

        XCTAssertTrue(service.sentTransactions.isEmpty, "a stepped-aside transaction must stay unreported")
        XCTAssertTrue(facade.finishedTransactions.isEmpty, "a finished transaction never comes back — it must stay unfinished")

        // The store re-delivers it, now with nothing in flight.
        manager.transactionUpdated(transaction)
        await waitUntil { await !collector.received.isEmpty }

        let received: [Qonversion.DeferredPurchase] = await collector.received
        XCTAssertEqual(received.map(\.transaction.id), ["p1"], "the approval must still reach the host")
        XCTAssertEqual(service.sentTransactions.map(\.transaction.id), ["p1"])
        XCTAssertEqual(facade.finishedTransactions.map(\.id), ["p1"])
    }

    // MARK: - revocations (refund, family sharing revocation)

    private func makeRevokedTransaction(id: String, productId: String = "com.app.pro", purchaseDate: Date? = nil) -> Qonversion.Transaction {
        let revocationDate = Date(timeIntervalSince1970: 1_700_000_000)

        return Qonversion.Transaction(id: id, productId: productId, purchaseDate: purchaseDate, jws: "jws-proof", revocationDate: revocationDate)
    }

    func testRevokedTransactionEmitsUpdatedEntitlementsEvenWhenItsIdIsAlreadySurfaced() async {
        // StoreKit delivers a refund as the SAME transaction id that was
        // reported and surfaced when it was bought — both dedup gates already
        // hold it, and both would swallow the revocation.
        let gate = TransactionReportsGate()
        _ = gate.tryTake("t1")
        try? localStorage.set(["t1"], forKey: "qonversion.keys.surfacedTransactions")
        manager = makeManager(launchMode: .subscriptionManagement, reportsGate: gate)
        entitlementsManager.entitlementsResult = [:]
        let collector = StreamCollector(manager.entitlementsUpdates())

        manager.transactionUpdated(makeRevokedTransaction(id: "t1"))

        await waitUntil { await !collector.received.isEmpty }
        let received = await collector.received
        XCTAssertEqual(received.count, 1)
        XCTAssertTrue(received.first?.isEmpty ?? false, "the host must learn that the entitlement is gone")
        XCTAssertTrue(entitlementsManager.calls.contains(.invalidateFreshBackendCache),
                      "the cached answer predates the revocation")
    }

    func testRevokedTransactionIsNotReportedAsAPurchase() async {
        manager = makeManager(launchMode: .subscriptionManagement)
        entitlementsManager.entitlementsResult = [:]
        let collector = StreamCollector(manager.entitlementsUpdates())

        manager.transactionUpdated(makeRevokedTransaction(id: "r1"))

        await waitUntil { await !collector.received.isEmpty }
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(service.sentTransactions.isEmpty, "the App Store server already told the backend about the refund")
    }

    func testRevokedTransactionEmitsNoDeferredPurchase() async {
        manager = makeManager(launchMode: .subscriptionManagement)
        entitlementsManager.entitlementsResult = [:]
        let purchases = StreamCollector(manager.deferredPurchases())
        let updates = StreamCollector(manager.entitlementsUpdates())

        manager.transactionUpdated(makeRevokedTransaction(id: "r1"))

        await waitUntil { await !updates.received.isEmpty }
        try? await Task.sleep(nanoseconds: 100_000_000)
        let received = await purchases.received
        XCTAssertTrue(received.isEmpty, "a refund is not a purchase")
    }

    func testRevokedTransactionSeenByTheLaunchSweepEmitsUpdatedEntitlements() async {
        manager = makeManager(launchMode: .subscriptionManagement)
        entitlementsManager.entitlementsResult = [:]
        facade.unfinishedTransactionsResult = [makeRevokedTransaction(id: "r1")]
        let collector = StreamCollector(manager.entitlementsUpdates())

        await manager.processUnfinishedTransactions()

        await waitUntil { await !collector.received.isEmpty }
        let received = await collector.received
        XCTAssertEqual(received.count, 1)
        XCTAssertTrue(service.sentTransactions.isEmpty, "a revocation is never reported as a purchase")
    }

    func testRevokedTransactionIsFinishedInSubscriptionManagementMode() async {
        // An unfinished revocation is re-delivered by the store on every launch.
        manager = makeManager(launchMode: .subscriptionManagement)
        entitlementsManager.entitlementsResult = [:]

        manager.transactionUpdated(makeRevokedTransaction(id: "r1"))

        await waitUntil { !self.facade.finishedTransactions.isEmpty }
        XCTAssertEqual(facade.finishedTransactions.map(\.id), ["r1"])
    }

    func testRevokedTransactionIsNotFinishedInAnalyticsMode() async {
        manager = makeManager(launchMode: .analytics)
        entitlementsManager.entitlementsResult = [:]
        let collector = StreamCollector(manager.entitlementsUpdates())

        manager.transactionUpdated(makeRevokedTransaction(id: "r1"))

        await waitUntil { await !collector.received.isEmpty }
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(facade.finishedTransactions.isEmpty, "the host app owns the lifecycle in Analytics mode")
    }

    func testARevocationStaysReadableByAStreamCreatedAfterIt() async {
        // A revocation travels the same snapshot channel as a deferred
        // purchase's entitlements, and a snapshot is replayed state: a screen
        // that subscribes later must still read the access that is now gone.
        manager = makeManager(launchMode: .subscriptionManagement)
        entitlementsManager.entitlementsResult = [:]
        let first = StreamCollector(manager.entitlementsUpdates())

        manager.transactionUpdated(makeRevokedTransaction(id: "late-1"))
        await waitUntil { await !first.received.isEmpty }

        let second = StreamCollector(manager.entitlementsUpdates())

        await waitUntil { await !second.received.isEmpty }
        let received: [[String: Qonversion.Entitlement]] = await second.received
        XCTAssertEqual(received.count, 1)
        XCTAssertTrue(received.first?.isEmpty ?? false, "the first subscription must not consume the revocation snapshot")
    }

    func testARevocationAlreadyAccountedForIsNotProcessedAgainOnTheNextLaunch() async {
        // Analytics mode never finishes the transaction, so the store hands
        // the very same revocation over again on every launch.
        manager = makeManager(launchMode: .analytics)
        entitlementsManager.entitlementsResult = [:]
        let first = StreamCollector(manager.entitlementsUpdates())

        manager.transactionUpdated(makeRevokedTransaction(id: "twice-1"))
        await waitUntil { await !first.received.isEmpty }

        let surfaced: [String]? = try? localStorage.object(forKey: "qonversion.keys.surfacedTransactions", dataType: [String].self)
        XCTAssertEqual(surfaced, ["revoked:twice-1"], "the revocation is recorded under a namespace of its own")

        // "Next launch": a fresh manager over the same storage.
        let relaunched: PurchasesManager = makeManager(launchMode: .analytics)
        let second = StreamCollector(relaunched.entitlementsUpdates())
        relaunched.transactionUpdated(makeRevokedTransaction(id: "twice-1"))

        try? await Task.sleep(nanoseconds: 200_000_000)
        let received: [[String: Qonversion.Entitlement]] = await second.received
        XCTAssertTrue(received.isEmpty, "a revocation the SDK already accounted for must not be republished")
        XCTAssertEqual(entitlementsManager.invalidationCallsCount, 1, "the fresh window is invalidated once, by the launch that saw the refund")
    }

    func testTheBufferedLaunchEmissionReachesBothStreams() async {
        // The backlog exists for hosts that subscribe after launch; the
        // entitlements projection must not steal it from deferredPurchases.
        manager = makeManager(launchMode: .subscriptionManagement)
        entitlementsManager.entitlementsResult = ["premium": entitlement(id: "premium")]

        manager.transactionUpdated(makeTransaction(id: "early-1"))
        await waitUntil { !self.facade.finishedTransactions.isEmpty }

        let projection = StreamCollector(manager.entitlementsUpdates())
        let purchases = StreamCollector(manager.deferredPurchases())

        await waitUntil {
            let projectionEmpty = await projection.received.isEmpty
            let purchasesEmpty = await purchases.received.isEmpty
            return !projectionEmpty && !purchasesEmpty
        }
        let receivedEntitlements = await projection.received
        let receivedPurchases = await purchases.received
        XCTAssertEqual(receivedEntitlements.first?.keys.sorted(), ["premium"])
        XCTAssertEqual(receivedPurchases.first?.transaction.id, "early-1")
    }

    func testALiveEntitlementsSubscriberDoesNotConsumeTheBacklogOfALaterSubscriber() async {
        // The exact shape the Sample and the README show: the host subscribes
        // to entitlementsUpdates() first and KEEPS the stream alive, then
        // subscribes to deferredPurchases() later. The launch backlog must
        // still be waiting for the second subscription.
        manager = makeManager(launchMode: .subscriptionManagement)
        entitlementsManager.entitlementsResult = ["premium": entitlement(id: "premium")]

        let projection = StreamCollector(manager.entitlementsUpdates())
        // Let the projection actually attach before the launch emission.
        try? await Task.sleep(nanoseconds: 100_000_000)

        manager.transactionUpdated(makeTransaction(id: "early-1"))
        await waitUntil { !self.facade.finishedTransactions.isEmpty }
        await waitUntil { await !projection.received.isEmpty }

        let purchases = StreamCollector(manager.deferredPurchases())

        await waitUntil { await !purchases.received.isEmpty }
        let received = await purchases.received
        XCTAssertEqual(received.first?.transaction.id, "early-1")
        let projectionReceived = await projection.received
        XCTAssertEqual(projectionReceived.count, 1, "the live subscriber must not be replayed its own value")
    }

    func testAProjectionThatIsNeverIteratedDoesNotConsumeTheBacklog() async {
        manager = makeManager(launchMode: .subscriptionManagement)
        entitlementsManager.entitlementsResult = ["premium": entitlement(id: "premium")]

        // Created and dropped without iterating — a host may build the stream
        // long before it starts consuming it.
        _ = manager.entitlementsUpdates()

        manager.transactionUpdated(makeTransaction(id: "early-1"))
        await waitUntil { !self.facade.finishedTransactions.isEmpty }

        let purchases = StreamCollector(manager.deferredPurchases())

        await waitUntil { await !purchases.received.isEmpty }
        let received = await purchases.received
        XCTAssertEqual(received.first?.transaction.id, "early-1")
    }

    func testEntitlementsUpdatesProjectsTheDeferredPurchaseEntitlements() async {
        manager = makeManager(launchMode: .analytics)
        entitlementsManager.entitlementsResult = ["premium": entitlement(id: "premium")]
        let collector = StreamCollector(manager.entitlementsUpdates())

        manager.transactionUpdated(makeTransaction(id: "u1"))

        await waitUntil { await !collector.received.isEmpty }
        let received = await collector.received
        XCTAssertEqual(received.first?.keys.sorted(), ["premium"])
    }

    func testTheEntitlementsProjectionIsBoundedLikeItsSubscription() async {
        // A host that builds the projection and stops reading it must not turn
        // it into an unbounded queue: the subscription it wraps keeps only the
        // newest values, and the projection must keep exactly as many.
        manager = makeManager(launchMode: .analytics)
        let bufferSize: Int = AsyncMulticast<Qonversion.DeferredPurchase>.subscriberBufferSize
        let emissions: Int = bufferSize + 5
        // Subscribed here, iterated only at the end.
        let projection: AsyncStream<[String: Qonversion.Entitlement]> = manager.entitlementsUpdates()
        let purchases = StreamCollector(manager.deferredPurchases())

        for index in 0..<emissions {
            entitlementsManager.entitlementsResult = ["e\(index)": entitlement(id: "e\(index)")]
            manager.transactionUpdated(makeTransaction(id: "buffered-\(index)"))
            await waitUntil { await purchases.received.count >= index + 1 }
        }

        let collector = StreamCollector(projection)
        await waitUntil { await collector.received.last?.keys.first == "e\(emissions - 1)" }

        let received: [[String: Qonversion.Entitlement]] = await collector.received
        XCTAssertEqual(received.count, bufferSize, "the projection must drop the oldest values, not queue them all")
    }

    // MARK: - deferred purchases are delivered exactly once

    func testAPurchaseTheHostReceivedIsNotHandedToALaterSubscription() async {
        // The documented SwiftUI shape: a screen that re-appears builds a
        // second subscription. Handing it the same approval again would grant
        // the content twice.
        manager = makeManager(launchMode: .subscriptionManagement)
        entitlementsManager.entitlementsResult = ["premium": entitlement(id: "premium")]
        let first = StreamCollector(manager.deferredPurchases())

        manager.transactionUpdated(makeTransaction(id: "once-1"))
        await waitUntil { await !first.received.isEmpty }

        let second = StreamCollector(manager.deferredPurchases())
        try? await Task.sleep(nanoseconds: 200_000_000)

        let firstReceived: [Qonversion.DeferredPurchase] = await first.received
        let secondReceived: [Qonversion.DeferredPurchase] = await second.received
        XCTAssertEqual(firstReceived.map(\.transaction.id), ["once-1"])
        XCTAssertTrue(secondReceived.isEmpty, "a purchase the host already received must not be repeated")
    }

    func testFirstDeferredSubscriberReceivesEveryPurchaseFinishedDuringTheLaunchSweep() async {
        manager = makeManager(launchMode: .subscriptionManagement)
        let ids = (1...60).map { "approval-\($0)" }
        facade.unfinishedTransactionsResult = ids.map { makeTransaction(id: $0) }

        await manager.processUnfinishedTransactions()
        XCTAssertEqual(facade.finishedTransactions.map(\.id), ids)

        let first = StreamCollector(manager.deferredPurchases())
        await waitUntil { await first.received.last?.transaction.id == ids.last }
        let delivered = await first.received
        XCTAssertEqual(delivered.map(\.transaction.id), ids)

        let second = StreamCollector(manager.deferredPurchases())
        manager.transactionUpdated(makeTransaction(id: "live"))
        await waitUntil { await second.received.last?.transaction.id == "live" }
        let later = await second.received
        XCTAssertEqual(later.map(\.transaction.id), ["live"])
    }

    func testABufferedPurchaseGoesToTheFirstSubscriptionOnly() async {
        // The approval is processed before the host wires anything up: it
        // waits, and the subscription that takes it consumes it.
        manager = makeManager(launchMode: .subscriptionManagement)
        entitlementsManager.entitlementsResult = ["premium": entitlement(id: "premium")]

        manager.transactionUpdated(makeTransaction(id: "once-2"))
        await waitUntil { !self.facade.finishedTransactions.isEmpty }

        let first = StreamCollector(manager.deferredPurchases())
        await waitUntil { await !first.received.isEmpty }
        let second = StreamCollector(manager.deferredPurchases())
        try? await Task.sleep(nanoseconds: 200_000_000)

        let firstReceived: [Qonversion.DeferredPurchase] = await first.received
        let secondReceived: [Qonversion.DeferredPurchase] = await second.received
        XCTAssertEqual(firstReceived.map(\.transaction.id), ["once-2"])
        XCTAssertTrue(secondReceived.isEmpty, "the buffered purchase was already taken")
    }

    func testConcurrentSubscriptionsBothReceiveTheSamePurchase() async {
        // Broadcast, not hand-off: everybody listening at the moment of the
        // approval hears it.
        manager = makeManager(launchMode: .subscriptionManagement)
        entitlementsManager.entitlementsResult = ["premium": entitlement(id: "premium")]
        let first = StreamCollector(manager.deferredPurchases())
        let second = StreamCollector(manager.deferredPurchases())
        try? await Task.sleep(nanoseconds: 100_000_000)

        manager.transactionUpdated(makeTransaction(id: "both-1"))

        await waitUntil {
            let firstEmpty: Bool = await first.received.isEmpty
            let secondEmpty: Bool = await second.received.isEmpty
            return !firstEmpty && !secondEmpty
        }
        let firstReceived: [Qonversion.DeferredPurchase] = await first.received
        let secondReceived: [Qonversion.DeferredPurchase] = await second.received
        XCTAssertEqual(firstReceived.map(\.transaction.id), ["both-1"])
        XCTAssertEqual(secondReceived.map(\.transaction.id), ["both-1"])
    }

    func testAPurchaseNobodyReceivedComesBackOnTheNextLaunch() async {
        // Ask to Buy approved with the app in the background and no
        // subscription alive. The event must not be written off as delivered.
        manager = makeManager(launchMode: .analytics)
        entitlementsManager.entitlementsResult = ["premium": entitlement(id: "premium")]

        manager.transactionUpdated(makeTransaction(id: "unheard-1"))
        await waitUntil { self.service.sentTransactions.count >= 1 }
        try? await Task.sleep(nanoseconds: 100_000_000)

        // "Next launch": a fresh manager over the same storage, re-delivered
        // by the store because Analytics mode never finishes anything.
        let relaunched: PurchasesManager = makeManager(launchMode: .analytics)
        let collector = StreamCollector(relaunched.deferredPurchases())
        relaunched.transactionUpdated(makeTransaction(id: "unheard-1"))

        await waitUntil { await !collector.received.isEmpty }
        let received: [Qonversion.DeferredPurchase] = await collector.received
        XCTAssertEqual(received.map(\.transaction.id), ["unheard-1"], "a purchase nobody heard must not be lost")
    }

    func testCancellationDuringAccountRefreshDoesNotAcknowledgeThePurchase() async throws {
        // Use an SDK-finished purchase to exercise the cross-UID refresh.
        manager = makeManager(launchMode: .subscriptionManagement)
        let subscription = manager.deferredPurchases()
        facade.unfinishedTransactionsResult = [makeTransaction(id: "unread")]
        await manager.processUnfinishedTransactions()

        config.userId = "new"
        manager.userDidChange()
        let resolving = TestGate()
        entitlementsManager.onResolve = { await resolving.wait() }
        let read = Task {
            var iterator = subscription.makeAsyncIterator()
            return await iterator.next()
        }
        try await requireCheckpoint(resolving.entered)
        read.cancel()
        await resolving.open()
        let result = await read.value
        XCTAssertNil(result)
        XCTAssertEqual(manager.deferredPurchasesMulticast.subscriberCount, 0)
        let surfaced = try localStorage.object(forKey: "qonversion.keys.surfacedTransactions", dataType: [String].self)
        XCTAssertFalse(surfaced?.contains("unread") == true)
    }

    func testSubscriptionCanCancelWhileInitializationIsPending() async throws {
        let initialization = TestGate()
        let stream: AsyncStream<Int> = awaitingStream {
            await initialization.wait()
            return AsyncStream { $0.finish() }
        }
        let stopped = XCTestExpectation(description: "subscriber stopped before initialization")
        let consumer = Task {
            for await _ in stream { XCTFail("no values expected") }
            stopped.fulfill()
        }
        try await requireCheckpoint(initialization.entered)
        consumer.cancel()
        let result = await XCTWaiter.fulfillment(of: [stopped], timeout: 3)
        await initialization.open()
        XCTAssertEqual(result, .completed)
    }

    func testSwitchWhileResolvingFinishedApprovalPublishesOnlyRebuiltAccessToBothStreams() async throws {
        manager = makeManager(launchMode: .subscriptionManagement)
        let purchases = StreamCollector(manager.deferredPurchases())
        let updates = StreamCollector(manager.entitlementsUpdates())
        let resolving = TestGate()
        facade.unfinishedTransactionsResult = [makeTransaction(id: "approved")]
        entitlementsManager.entitlementsResult = ["old": entitlement(id: "old")]
        entitlementsManager.onResolve = { await resolving.wait() }

        let sweep = Task { await self.manager.processUnfinishedTransactions() }
        try await requireCheckpoint(resolving.entered)
        XCTAssertEqual(facade.finishedTransactions.map(\.id), ["approved"])
        config.userId = "new"
        manager.userDidChange()
        entitlementsManager.entitlementsResult = ["current": entitlement(id: "current")]
        await resolving.open()
        await sweep.value

        await waitUntil { await !purchases.received.isEmpty }
        await waitUntil { await !updates.received.isEmpty }
        let approvals = await purchases.received
        let snapshots = await updates.received
        XCTAssertEqual(approvals.map(\.transaction.id), ["approved"])
        XCTAssertEqual(approvals.map { $0.entitlements.keys.sorted() }, [["current"]])
        XCTAssertEqual(snapshots.map { $0.keys.sorted() }, [["current"]])
    }

    func testUserChangeClearsTheEntitlementsBacklogSoTheNewUserGetsNoStaleSnapshot() async {
        // A snapshot buffered for the previous user describes access that
        // belongs to nobody after the uid moves: a new subscriber must not
        // read it as its own.
        manager = makeManager(launchMode: .subscriptionManagement)
        entitlementsManager.entitlementsResult = ["premium": entitlement(id: "premium")]

        facade.unfinishedTransactionsResult = [makeTransaction(id: "before-switch")]
        await manager.processUnfinishedTransactions()

        manager.userDidChange()

        let collector = StreamCollector(manager.entitlementsUpdates())
        try? await Task.sleep(nanoseconds: 200_000_000)
        let received: [[String: Qonversion.Entitlement]] = await collector.received
        XCTAssertTrue(received.isEmpty, "the previous user's snapshot must not reach the new user's subscriber")
    }

    func testAnalyticsExistingStreamAcrossAccounts() async throws {
        manager = makeManager(launchMode: .analytics)
        let first = userManager.user
        let stream = manager.deferredPurchases()
        facade.unfinishedTransactionsResult = [makeTransaction(id: "owned-by-first")]
        await manager.processUnfinishedTransactions()
        XCTAssertEqual(manager.deferredPurchasesMulticast.backlogCount, 0)
        XCTAssertEqual(service.sentTransactions.count, 1)

        config.userId = "second"
        userManager.user = try JSONDecoder.qonversionTest.decode(
            Qonversion.User.self,
            from: Data(#"{"id":"second","created_at":"2023-11-14T22:13:20Z","environment":"prod"}"#.utf8))
        manager.userDidChange()
        await manager.processUnfinishedTransactions()
        XCTAssertEqual(manager.deferredPurchasesMulticast.backlogCount, 0)
        XCTAssertEqual(service.sentTransactions.count, 1)
        XCTAssertTrue(facade.finishedTransactions.isEmpty)
        facade.unfinishedTransactionsResult = [makeTransaction(id: "owned-by-second")]
        await manager.processUnfinishedTransactions()
        let collector = StreamCollector(stream)
        await waitUntil { await !collector.received.isEmpty }
        let records = await collector.received
        XCTAssertEqual(records.map { $0.transaction.id }, ["owned-by-second"])

        config.userId = uid
        userManager.user = first
        manager.userDidChange()
        facade.unfinishedTransactionsResult = [makeTransaction(id: "owned-by-first")]
        await manager.processUnfinishedTransactions()
        await waitUntil { await collector.received.count >= 2 }
        let delivered = await collector.received
        XCTAssertEqual(delivered.map { $0.transaction.id }, ["owned-by-second", "owned-by-first"])
        XCTAssertTrue(facade.finishedTransactions.isEmpty)
    }

    func testAnalyticsLiveStreamRefreshesUnreadPurchaseForSameUID() async {
        let stream = manager.deferredPurchases()
        facade.unfinishedTransactionsResult = [makeTransaction(id: "same-uid")]
        await manager.processUnfinishedTransactions()
        manager.userDidChange()
        entitlementsManager.entitlementsResult = ["fresh": entitlement(id: "fresh")]

        let collector = StreamCollector(stream)
        await waitUntil { await !collector.received.isEmpty }
        let delivered = await collector.received
        XCTAssertEqual(delivered.map { $0.transaction.id }, ["same-uid"])
        XCTAssertEqual(delivered.first?.entitlements.keys.sorted(), ["fresh"])
    }

    func testAnalyticsDoesNotReplayAnUnheardPurchaseToAnotherAccount() async throws {
        manager = makeManager(launchMode: .analytics)
        facade.unfinishedTransactionsResult = [makeTransaction(id: "owned-by-first")]
        await manager.processUnfinishedTransactions()
        XCTAssertEqual(manager.deferredPurchasesMulticast.backlogCount, 1)
        XCTAssertEqual(service.sentTransactions.count, 1)

        config.userId = "second"
        userManager.user = try JSONDecoder.qonversionTest.decode(
            Qonversion.User.self,
            from: Data(#"{"id":"second","created_at":"2023-11-14T22:13:20Z","environment":"prod"}"#.utf8))
        manager.userDidChange()
        await manager.processUnfinishedTransactions()
        XCTAssertEqual(manager.deferredPurchasesMulticast.backlogCount, 0)
        XCTAssertEqual(service.sentTransactions.count, 1)
        XCTAssertTrue(facade.finishedTransactions.isEmpty)
    }

    func testSameUIDCanReceiveAnUnfinishedTransactionAgainAfterSessionReset() async {
        // The session changes while the transaction still belongs to this UID.
        manager = makeManager(launchMode: .analytics)
        entitlementsManager.entitlementsResult = ["previous_user_entitlement": entitlement(id: "previous_user_entitlement")]

        facade.unfinishedTransactionsResult = [makeTransaction(id: "switch-1")]
        await manager.processUnfinishedTransactions()
        XCTAssertEqual(manager.deferredPurchasesMulticast.backlogCount, 1)

        manager.userDidChange()
        XCTAssertEqual(manager.deferredPurchasesMulticast.backlogCount, 0)
        entitlementsManager.entitlementsResult = ["new_user_entitlement": entitlement(id: "new_user_entitlement")]

        let collector = StreamCollector(manager.deferredPurchases())
        await waitUntil { self.manager.deferredPurchasesMulticast.subscriberCount >= 1 }
        manager.transactionUpdated(makeTransaction(id: "switch-1"))

        await waitUntil { await !collector.received.isEmpty }
        try? await Task.sleep(nanoseconds: 100_000_000)
        let received: [Qonversion.DeferredPurchase] = await collector.received
        XCTAssertEqual(received.count, 1, "the transaction must be surfaced exactly once, not lost and not doubled")
        XCTAssertEqual(received.first?.transaction.id, "switch-1")
        XCTAssertEqual(received.first?.entitlements.keys.sorted(), ["new_user_entitlement"],
                       "the redelivery must carry the NEW user's entitlements, not a replay of the stale pre-switch snapshot")
    }

    func testUserChangeKeepsAnSDKFinishedPurchaseInTheDeferredBacklog() async {
        // In Subscription Management mode the SDK finishes the transaction
        // before it can reach a subscriber, so the store never hands it over
        // again: dropping the backlog entry on a user switch would lose the
        // purchase in this session and in every later one.
        manager = makeManager(launchMode: .subscriptionManagement)
        entitlementsManager.entitlementsResult = ["premium": entitlement(id: "premium")]

        manager.transactionUpdated(makeTransaction(id: "finished-1"))
        await waitUntil { self.facade.finishedTransactions.map(\.id) == ["finished-1"] }
        try? await Task.sleep(nanoseconds: 100_000_000)

        manager.userDidChange()

        let collector = StreamCollector(manager.deferredPurchases())
        await waitUntil { await !collector.received.isEmpty }
        try? await Task.sleep(nanoseconds: 100_000_000)
        let received: [Qonversion.DeferredPurchase] = await collector.received
        XCTAssertEqual(received.map(\.transaction.id), ["finished-1"],
                       "a purchase the SDK already finished cannot come back from the store, so it must stay buffered")
    }

    func testUserChangeRebuildsAnSDKFinishedPurchaseWithTheNewUsersEntitlements() async {
        // The buffered entry was built while the previous user was current:
        // replaying that snapshot would grant the previous user's access to
        // whoever the user is now.
        manager = makeManager(launchMode: .subscriptionManagement)
        entitlementsManager.entitlementsResult = ["previous_user_entitlement": entitlement(id: "previous_user_entitlement")]

        manager.transactionUpdated(makeTransaction(id: "finished-1"))
        await waitUntil { self.facade.finishedTransactions.map(\.id) == ["finished-1"] }
        try? await Task.sleep(nanoseconds: 100_000_000)

        entitlementsManager.entitlementsResult = ["new_user_entitlement": entitlement(id: "new_user_entitlement")]
        manager.userDidChange()

        let collector = StreamCollector(manager.deferredPurchases())
        await waitUntil { await !collector.received.isEmpty }
        try? await Task.sleep(nanoseconds: 100_000_000)
        let received: [Qonversion.DeferredPurchase] = await collector.received
        XCTAssertEqual(received.map(\.transaction.id), ["finished-1"])
        XCTAssertEqual(received.first?.entitlements.keys.sorted(), ["new_user_entitlement"],
                       "the buffered purchase must carry the entitlements of the user it is delivered to")
    }

    func testUserChangeExpiresTheFreshBackendWindowBeforeTheRebuildCanReadIt() async {
        // The rebuild of a buffered purchase runs on the cooperative pool and
        // can start before the lower-priority observers drop their caches, so
        // the previous user's fresh window must be closed synchronously here.
        manager = makeManager(launchMode: .subscriptionManagement)
        entitlementsManager.entitlementsResult = ["previous_user_entitlement": entitlement(id: "previous_user_entitlement")]

        manager.transactionUpdated(makeTransaction(id: "finished-1"))
        await waitUntil { self.facade.finishedTransactions.map(\.id) == ["finished-1"] }
        try? await Task.sleep(nanoseconds: 100_000_000)

        let before: Int = entitlementsManager.invalidationCallsCount
        manager.userDidChange()
        let after: Int = entitlementsManager.invalidationCallsCount

        XCTAssertEqual(after, before + 1,
                       "the fresh window must be expired by the user switch itself, not by whoever wins the race with the rebuild")
    }

    func testAPromoIntentHandedToASubscriptionIsNotRepeatedToTheNextOne() async {
        // Acting on the same intent twice would run the purchase flow twice.
        manager.emitPromoPurchaseIntent(storeProductId: "com.app.promo")

        let first = StreamCollector(manager.promoPurchaseIntents())
        await waitUntil { await !first.received.isEmpty }
        let second = StreamCollector(manager.promoPurchaseIntents())
        try? await Task.sleep(nanoseconds: 200_000_000)

        let secondReceived: [Qonversion.PromoPurchaseIntent] = await second.received
        XCTAssertTrue(secondReceived.isEmpty, "the intent was already handed over")
    }

    func testTheDeferredPurchasesBufferHasNoExpiryDeadline() {
        // The replay window used to drop an approval the host had not
        // subscribed for yet; a deadline cannot be caught by waiting it out,
        // so the wiring itself is the assertion.
        XCTAssertEqual(manager.deferredPurchasesMulticast.backlog, .deliveredOnce)
        XCTAssertFalse(manager.deferredPurchasesMulticast.backlogLifetime.isFinite,
                       "an approval nobody received waits for the host, not for a deadline")
    }

    func testThePromoPurchaseIntentsBufferHasNoExpiryDeadline() {
        // A promo intent processed with the paywall not built yet must wait
        // for it, however long that takes — 300 seconds contradicted the
        // documented "no deadline" contract.
        XCTAssertEqual(manager.promoIntentsMulticast.backlog, .deliveredOnce)
        XCTAssertFalse(manager.promoIntentsMulticast.backlogLifetime.isFinite,
                       "a promo intent nobody received waits for the host, not for a deadline")
    }

    func testEntitlementsUpdatesStillReachesEveryLaterSubscription() async {
        // Unchanged on purpose: an entitlements snapshot is idempotent state,
        // so a host that re-subscribes must still be able to read the latest.
        manager = makeManager(launchMode: .subscriptionManagement)
        entitlementsManager.entitlementsResult = ["premium": entitlement(id: "premium")]

        manager.transactionUpdated(makeTransaction(id: "snapshot-1"))
        await waitUntil { !self.facade.finishedTransactions.isEmpty }

        let first = StreamCollector(manager.entitlementsUpdates())
        await waitUntil { await !first.received.isEmpty }
        let second = StreamCollector(manager.entitlementsUpdates())

        await waitUntil { await !second.received.isEmpty }
        let secondReceived: [[String: Qonversion.Entitlement]] = await second.received
        XCTAssertEqual(secondReceived.first?.keys.sorted(), ["premium"], "the snapshot stays readable by later subscriptions")
    }

    // MARK: - promotional offer signature

    func testPromotionalOfferPassesGateAndForwardsToService() async throws {
        facade.historicalDataResult = [makeTransaction(id: "history-1")]
        service.promotionalOfferResult = Qonversion.PromotionalOffer(offerId: "offer1", keyId: "KEY", nonce: UUID(), signature: Data([0x01]), timestamp: 1)

        let offer = try await manager.promotionalOffer(for: makeProduct(storeId: "com.app.pro"), discountId: "offer1")

        XCTAssertEqual(userManager.obtainUserCallsCount, 1, "the signature request must pass the current-user gate")
        XCTAssertEqual(service.promotionalOfferCalls.first?.userId, uid)
        XCTAssertEqual(service.promotionalOfferCalls.first?.offerId, "offer1")
        XCTAssertEqual(service.promotionalOfferCalls.first?.productStoreId, "com.app.pro")
        XCTAssertEqual(offer.offerId, "offer1")
    }

    func testPromotionalOfferDoesNotSyncThePurchaseHistory() async throws {
        facade.historicalDataResult = [makeTransaction(id: "history-1")]
        service.promotionalOfferResult = Qonversion.PromotionalOffer(offerId: "offer1", keyId: "KEY", nonce: UUID(), signature: Data(), timestamp: 1)

        _ = try await manager.promotionalOffer(for: makeProduct(), discountId: "offer1")

        XCTAssertEqual(facade.historicalDataCallsCount, 0, "signing must not upload the store history")
        XCTAssertTrue(service.sentTransactions.isEmpty)
    }

    func testPromotionalOfferIsSignedWhenTheStoreHistoryIsUnavailable() async throws {
        facade.historicalDataError = MockError.stubbed
        service.promotionalOfferResult = Qonversion.PromotionalOffer(offerId: "offer1", keyId: "KEY", nonce: UUID(), signature: Data(), timestamp: 1)

        let offer = try await manager.promotionalOffer(for: makeProduct(), discountId: "offer1")

        XCTAssertEqual(offer.offerId, "offer1", "an unreadable store history must not deny the signature")
        XCTAssertEqual(service.promotionalOfferCalls.count, 1)
    }

    func testPromotionalOfferReportsAFailedUserObtainAsASigningFailure() async {
        userManager.error = QonversionError(type: .networkConnectionFailed)

        do {
            _ = try await manager.promotionalOffer(for: makeProduct(), discountId: "offer1")
            XCTFail("Expected the signature request to fail")
        } catch let error as QonversionError {
            XCTAssertEqual(error.type, .promoOfferSigningFailed, "the host branches on the documented signing failure")
        } catch {
            XCTFail("Unexpected error type: \(error)")
        }

        XCTAssertTrue(service.promotionalOfferCalls.isEmpty, "no signature is asked for without a backend user")
    }

    func testPromotionalOfferKeepsTheCurrentUser() async throws {
        facade.historicalDataResult = [makeTransaction(id: "history-1")]
        service.reportedOwnerUserId = "QON_owner"
        service.promotionalOfferResult = Qonversion.PromotionalOffer(offerId: "offer1", keyId: "KEY", nonce: UUID(), signature: Data(), timestamp: 1)

        _ = try await manager.promotionalOffer(for: makeProduct(), discountId: "offer1")

        XCTAssertTrue(userManager.switchedToUserIds.isEmpty, "signing must not switch the Qonversion user")
        XCTAssertEqual(service.promotionalOfferCalls.first?.userId, uid)
    }

    // MARK: - promoted purchases (App Store promo intents)

    func testPromoIntentIsEmittedToTheStream() async {
        let collector = StreamCollector(manager.promoPurchaseIntents())

        manager.emitPromoPurchaseIntent(storeProductId: "com.app.promo")

        await waitUntil { await !collector.received.isEmpty }
        let received = await collector.received
        XCTAssertEqual(received.map(\.productId), ["com.app.promo"])
        XCTAssertTrue(facade.purchasedStoreIds.isEmpty, "nothing is purchased until the host asks")
    }

    private func winBackOffer(_ id: String) -> Qonversion.Product.SubscriptionOffer {
        .init(id: id, type: .winBack, price: 1, displayPrice: "$1", period: .init(unit: .month, value: 1),
              periodCount: 1, paymentMode: .payAsYouGo)
    }

    private func winBackIntent() async throws -> Qonversion.PromoPurchaseIntent {
        let collector = StreamCollector(manager.promoPurchaseIntents())
        manager.emitPromoPurchaseIntent(storeProductId: "com.app.promo", winBackOffer: winBackOffer("store"))
        await waitUntil { await !collector.received.isEmpty }
        let received = await collector.received
        return try XCTUnwrap(received.first)
    }

    func testPromotedPurchaseUsesTheStoresWinBackOfferByDefault() async throws {
        facade.purchaseResult = makeTransaction(id: "t1", productId: "com.app.promo")
        let intent = try await winBackIntent()
        XCTAssertEqual(intent.winBackOffer?.id, "store")

        _ = try await intent.purchase()
        XCTAssertEqual(facade.purchasedOptions.first?.winBackOffer?.id, "store")
    }

    func testPromotedPurchasePreservesClientOptionsAlongsideWinBackOffer() async throws {
        facade.purchaseResult = makeTransaction(id: "t1", productId: "com.app.promo")
        let token = UUID()
        let intent = try await winBackIntent()
        _ = try await intent.purchase(options: .init(contextKeys: ["main"], screenUid: "screen", appAccountToken: token))

        let options = try XCTUnwrap(facade.purchasedOptions.first)
        XCTAssertEqual(options.winBackOffer?.id, "store")
        XCTAssertEqual(options.contextKeys, ["main"])
        XCTAssertEqual(options.screenUid, "screen")
        XCTAssertEqual(options.appAccountToken, token)
    }

    func testPromotedPurchaseExplicitOffersOverrideTheStoreOffer() async throws {
        facade.purchaseResult = makeTransaction(id: "t1", productId: "com.app.promo")
        let first = try await winBackIntent()
        _ = try await first.purchase(options: .init(winBackOffer: winBackOffer("client")))
        XCTAssertEqual(facade.purchasedOptions.first?.winBackOffer?.id, "client")

        facade.purchaseResult = makeTransaction(id: "t2", productId: "com.app.promo")
        let second = try await winBackIntent()
        let promo = Qonversion.PromotionalOffer(offerId: "promo", keyId: "key", nonce: UUID(), signature: Data(), timestamp: 1)
        _ = try await second.purchase(options: .init(promoOffer: promo))
        XCTAssertNil(facade.purchasedOptions.last?.winBackOffer)
        XCTAssertEqual(facade.purchasedOptions.last?.promoOffer?.offerId, "promo")
    }

    func testIntentPurchaseRunsTheFullPurchaseFlow() async throws {
        manager = makeManager(launchMode: .subscriptionManagement)
        facade.purchaseResult = makeTransaction(id: "t1", productId: "com.app.promo")
        entitlementsManager.entitlementsResult = ["premium": entitlement(id: "premium")]
        let collector = StreamCollector(manager.promoPurchaseIntents())
        manager.emitPromoPurchaseIntent(storeProductId: "com.app.promo")
        await waitUntil { await !collector.received.isEmpty }
        let received = await collector.received
        let intent = try XCTUnwrap(received.first)

        let result = try await intent.purchase()

        XCTAssertEqual(facade.purchasedStoreIds, ["com.app.promo"])
        XCTAssertEqual(service.sentTransactions.map(\.transaction.id), ["t1"])
        XCTAssertEqual(facade.finishedTransactions.map(\.id), ["t1"])
        XCTAssertEqual(result.entitlements.keys.sorted(), ["premium"])
    }

    func testIntentPurchaseIsOneShot() async throws {
        facade.purchaseResult = makeTransaction(id: "t1", productId: "com.app.promo")
        let collector = StreamCollector(manager.promoPurchaseIntents())
        manager.emitPromoPurchaseIntent(storeProductId: "com.app.promo")
        await waitUntil { await !collector.received.isEmpty }
        let received = await collector.received
        let intent = try XCTUnwrap(received.first)
        _ = try await intent.purchase()

        do {
            _ = try await intent.purchase()
            XCTFail("Expected the second purchase() call to throw")
        } catch let error as QonversionError {
            XCTAssertEqual(error.type, .promoPurchaseIntentAlreadyHandled)
        } catch {
            XCTFail("Unexpected error type: \(error)")
        }

        XCTAssertEqual(facade.purchasedStoreIds, ["com.app.promo"], "the flow must run exactly once")
    }

    func testIntentEmittedBeforeAnySubscriberIsDeliveredToTheFirstOne() async {
        // The intent can arrive at app start before the host subscribes —
        // it must not be lost.
        manager.emitPromoPurchaseIntent(storeProductId: "com.app.promo")

        let collector = StreamCollector(manager.promoPurchaseIntents())

        await waitUntil { await !collector.received.isEmpty }
        let received = await collector.received
        XCTAssertEqual(received.map(\.productId), ["com.app.promo"])
    }

    // MARK: - handlePurchases (analytics ingestion)

    func testSwitchDuringHandoffKeepsTheRestOfTheBatchUnderItsOriginalUser() async {
        service.reportedOwnerUserId = "QON_owner"
        service.onSend = { [weak self] in
            self?.config.userId = "QON_new"
            self?.manager.userDidChange()
        }
        let confirmed = await manager.handle(transactions: [makeTransaction(id: "first"), makeTransaction(id: "second")])

        XCTAssertFalse(confirmed)
        XCTAssertEqual(service.sentTransactions.map(\.transaction.id), ["first"])
        XCTAssertEqual(TransactionAccess(localStorage: localStorage).owner(of: "first"), "QON_owner")
        XCTAssertEqual(config.userId, "QON_new")
        XCTAssertEqual(service.pendingPurchases.map(\.transaction.id), ["second"])
        XCTAssertEqual(service.pendingPurchases.map(\.userId), [uid])
    }

    func testPendingReportIsNotHandedOffOrSweptUnderADifferentUser() async {
        let payment = makeTransaction(id: "pending")
        TransactionAccess(localStorage: localStorage).bindIfUnknown("pending", to: uid)
        config.userId = "QON_new"
        manager.userDidChange()
        facade.unfinishedTransactionsResult = [payment]

        let confirmed = await manager.handle(transactions: [payment])
        await manager.processUnfinishedTransactions()

        XCTAssertFalse(confirmed)
        XCTAssertTrue(service.sentTransactions.isEmpty)
        XCTAssertTrue(facade.finishedTransactions.isEmpty)
    }

    func testRejectedReplayCompletesAPendingSweepWithoutPublishingSuccess() async throws {
        let reportsGate = TransactionReportsGate()
        manager = makeManager(launchMode: .subscriptionManagement, reportsGate: reportsGate)
        let replay = try XCTUnwrap(reportsGate.tryTakeForReplay("refused", in: reportsGate.currentSession))
        facade.unfinishedTransactionsResult = [makeTransaction(id: "refused")]
        await manager.processUnfinishedTransactions()
        XCTAssertTrue(facade.finishedTransactions.isEmpty)

        await reportsGate.completeReplay(replay, userId: uid, result: .rejected(since: 0))

        XCTAssertTrue(facade.finishedTransactions.isEmpty)
        XCTAssertTrue(service.sentTransactions.isEmpty)
        XCTAssertTrue(manager.deferredPurchasesMulticast.clearBacklog().isEmpty)
        XCTAssertFalse(reportsGate.wasReported("refused"))
    }

    func testAUserChangeDiscardsTheOldSessionsParkedObservationAndReplayResult() async throws {
        let reportsGate = TransactionReportsGate()
        manager = makeManager(launchMode: .subscriptionManagement, reportsGate: reportsGate)
        let payment = makeTransaction(id: "pending")
        let replay = try XCTUnwrap(reportsGate.tryTakeForReplay("pending", in: reportsGate.currentSession))
        facade.unfinishedTransactionsResult = [payment]
        await manager.processUnfinishedTransactions()
        config.userId = "QON_new"
        manager.userDidChange()

        await reportsGate.completeReplay(replay, userId: uid, result: .accepted(ownerId: uid))

        XCTAssertFalse(reportsGate.wasReported("pending"))
        XCTAssertNil(TransactionAccess(localStorage: localStorage).owner(of: "pending"))
        XCTAssertTrue(service.sentTransactions.isEmpty)
        XCTAssertTrue(facade.finishedTransactions.isEmpty)
    }

    func testObservedPurchaseAcknowledgedAfterSwitchKeepsItsOwnerWithoutFinishingForTheNextAccount() async {
        manager = makeManager(launchMode: .subscriptionManagement)
        facade.unfinishedTransactionsResult = [makeTransaction(id: "paid")]
        service.reportedOwnerUserId = "QON_owner"
        service.onSend = { [weak self] in
            self?.config.userId = "QON_new"
            self?.manager.userDidChange()
        }

        await manager.processUnfinishedTransactions()

        XCTAssertEqual(TransactionAccess(localStorage: localStorage).owner(of: "paid"), "QON_owner")
        XCTAssertEqual(config.userId, "QON_new")
        XCTAssertTrue(facade.finishedTransactions.isEmpty)
        XCTAssertTrue(manager.deferredPurchasesMulticast.clearBacklog().isEmpty)
    }

    func testConcurrentHandoffDoesNotConfirmAnUnacknowledgedPayment() async throws {
        let payment = makeTransaction(id: "handoff")
        let blocked = TestGate()
        service.onSend = { await blocked.wait() }
        service.error = malformedBodyError()
        let first = Task { await self.manager.handle(transactions: [payment]) }
        do {
            try await requireCheckpoint(blocked.entered)
        } catch {
            await blocked.open()
            throw error
        }
        let returned = XCTestExpectation(description: "duplicate handoff returned while the first report was in flight")
        let second = Task {
            defer { returned.fulfill() }
            return await self.manager.handle(transactions: [payment])
        }
        let result = await XCTWaiter.fulfillment(of: [returned], timeout: 3)
        await blocked.open()
        let initial = await first.value
        let duplicate = await second.value
        XCTAssertEqual(result, .completed)
        XCTAssertEqual(service.sentTransactions.count, 1)
        XCTAssertFalse(initial)
        XCTAssertFalse(duplicate, "A competing call returned success before an HTTP acknowledgement; pending report then failed.")
    }

    func testLateRestoreRefusalBlocksTheOriginalBuyersOfflineGrant() async throws {
        let payment = makeTransaction(id: "restore-denial")
        let access = TransactionAccess(localStorage: localStorage)
        access.confirm("restore-denial", ownerId: uid)
        facade.restoreResult = [payment]
        service.error = unacceptablePurchaseError()
        service.onSend = { [weak self] in
            self?.config.userId = "next"
            self?.manager.userDidChange()
        }

        _ = try await manager.restore()

        XCTAssertFalse(access.snapshot().allows(payment, userId: uid))
        XCTAssertEqual(access.owner(of: "restore-denial"), uid)
        XCTAssertTrue(facade.finishedTransactions.isEmpty)
    }

    func testLateHistoryRefusalCannotUndoAnOwnershipTransfer() async {
        let payment = makeTransaction(id: "history-denial")
        let access = TransactionAccess(localStorage: localStorage)
        access.confirm("history-denial", ownerId: uid)
        facade.historicalDataResult = [payment]
        service.error = unacceptablePurchaseError()
        service.onSend = { [weak self] in
            self?.config.userId = "next"
            self?.manager.userDidChange()
            access.confirm("history-denial", ownerId: "next")
        }

        let completed = await manager.syncHistoricalData()

        XCTAssertFalse(completed)
        XCTAssertTrue(access.snapshot().allows(payment, userId: "next"))
        XCTAssertEqual(access.owner(of: "history-denial"), "next")
    }

    func testLateObservedRefusalBlocksOfflineAccessWithoutFinishingForTheNextAccount() async {
        manager = makeManager(launchMode: .subscriptionManagement)
        let payment = makeTransaction(id: "observed-denial")
        let access = TransactionAccess(localStorage: localStorage)
        access.confirm("observed-denial", ownerId: uid)
        facade.unfinishedTransactionsResult = [payment]
        service.error = unacceptablePurchaseError()
        service.onSend = { [weak self] in
            self?.config.userId = "next"
            self?.manager.userDidChange()
        }

        await manager.processUnfinishedTransactions()

        XCTAssertFalse(access.snapshot().allows(payment, userId: uid))
        XCTAssertTrue(facade.finishedTransactions.isEmpty)
        XCTAssertTrue(manager.deferredPurchasesMulticast.clearBacklog().isEmpty)
    }

    func testReplayDecisionCannotRestoreARejectionAfterSameUIDLogout() async throws {
        let gate = TransactionReportsGate()
        manager = makeManager(reportsGate: gate)
        let session = gate.currentSession
        let payment = makeTransaction(id: "paid")
        let access = TransactionAccess(localStorage: localStorage)
        try access.recordReplay("paid", reportedBy: uid, result: .rejected(since: 0))
        manager.userDidChange()
        manager.recordReplayDecision("paid", userId: uid, result: .rejected(since: 0), session: session)

        let rejected = try localStorage.object(forKey: "qonversion.keys.rejectedTransactions", dataType: [String].self)
        XCTAssertNil(rejected)
        XCTAssertFalse(access.snapshot().allows(payment, userId: uid))
        facade.unfinishedTransactionsResult = [payment]
        await manager.processUnfinishedTransactions()
        XCTAssertEqual(service.sentTransactions.count, 1)
    }

    func testDelayedRefusalDoesNotBanTheNewUsersSweep() async {
        let payment = makeTransaction(id: "delayed-denial")
        let blocked = PurchasesAsyncGate()
        service.onSend = { await blocked.wait() }
        service.error = unacceptablePurchaseError()
        let first = Task { await self.manager.handle(transactions: [payment]) }
        await waitUntil { self.service.sentTransactions.count == 1 }
        config.userId = "QON_new"
        manager.userDidChange()
        await blocked.open()
        _ = await first.value
        let journal = TransactionAccess(localStorage: localStorage).snapshot()
        XCTAssertTrue(journal.denials.contains("delayed-denial"))
        XCTAssertNil(journal.owners["delayed-denial"], "a refusal cannot assign an unowned payment")
        service.error = nil
        service.onSend = nil
        facade.unfinishedTransactionsResult = [payment]
        await manager.processUnfinishedTransactions()
        XCTAssertEqual(service.sentTransactions.map { $0.userId }, [uid, "QON_new"])
    }

    func testHandleTransactionsReportsEachThroughGateAndNeverFinishes() async {
        await manager.handle(transactions: [makeTransaction(id: "t1"), makeTransaction(id: "t2", productId: "com.app.lite")])

        XCTAssertEqual(userManager.obtainUserCallsCount, 1, "the user gate must be passed before reporting")
        XCTAssertEqual(service.sentTransactions.map(\.transaction.id), ["t1", "t2"])
        XCTAssertTrue(facade.finishedTransactions.isEmpty, "the host app owns the transaction lifecycle")
    }

    func testHandleTransactionsIsDeduplicatedAgainstItselfAndTheListener() async {
        let transaction = makeTransaction(id: "t1")

        await manager.handle(transactions: [transaction])
        await manager.handle(transactions: [transaction])
        manager.transactionUpdated(transaction)

        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(service.sentTransactions.map(\.transaction.id), ["t1"])
    }

    func testHandleTransactionsReportFailureIsSwallowedAndRetriable() async {
        service.error = MockError.stubbed

        await manager.handle(transactions: [makeTransaction(id: "t1")])

        XCTAssertTrue(facade.finishedTransactions.isEmpty)

        service.error = nil
        await manager.handle(transactions: [makeTransaction(id: "t1")])

        XCTAssertEqual(service.sentTransactions.map(\.transaction.id), ["t1", "t1"], "a failed report must not poison the dedup")
    }

    func testHandleTransactionsWithEmptyInputDoesNothing() async {
        await manager.handle(transactions: [])

        XCTAssertEqual(userManager.obtainUserCallsCount, 0)
        XCTAssertTrue(service.sentTransactions.isEmpty)
    }

    func testHandleTransactionsUserGateFailureSkipsReporting() async {
        userManager.error = MockError.stubbed

        await manager.handle(transactions: [makeTransaction(id: "t1")])

        XCTAssertTrue(service.sentTransactions.isEmpty)
        XCTAssertEqual(service.pendingPurchases.map(\.userId), [uid])
        XCTAssertEqual(service.pendingPurchases.map(\.trigger), [.handleStoreKit2Transactions])
    }

    // MARK: - restore user switching

    private func historyWithDifferentOwners() -> [Qonversion.Transaction] {
        service.onSend = { [weak service] in
            guard let service else { return }
            service.reportedOwnerUserId = service.sentTransactions.last?.transaction.id == "new" ? "QON_new" : "QON_old"
        }
        return [makeTransaction(id: "old", purchaseDate: Date(timeIntervalSince1970: 1)),
                makeTransaction(id: "new", purchaseDate: Date(timeIntervalSince1970: 2))]
    }

    func testOlderReportForSameProductCannotReplaceRestoreOwner() async throws {
        facade.restoreResult = historyWithDifferentOwners()
        entitlementsManager.entitlementsResult = [:]
        _ = try await manager.restore()
        XCTAssertEqual(service.sentTransactions.count, 2)
        XCTAssertEqual(userManager.switchedToUserIds, ["QON_new"])
    }

    func testOlderReportForSameProductCannotReplaceHistoryOwner() async {
        facade.historicalDataResult = historyWithDifferentOwners()
        await manager.syncHistoricalData()
        XCTAssertEqual(service.sentTransactions.count, 2)
        XCTAssertEqual(userManager.switchedToUserIds, ["QON_new"])
    }

    func testRestoreSwitchesToTheTransactionsOwner() async throws {
        // The backend resolves the reported transaction to ANOTHER user.
        facade.restoreResult = [makeTransaction(id: "t1")]
        service.reportedOwnerUserId = "QON_owner"
        entitlementsManager.entitlementsResult = ["premium": entitlement(id: "premium")]

        let session = userManager.identitySnapshot
        _ = try await manager.restore()

        XCTAssertEqual(userManager.switchedToUserIds, ["QON_owner"])
        XCTAssertEqual(userManager.identitySnapshot, session.followingOwner("QON_owner"))
        do {
            try await userManager.switchToUser(with: "stale", from: session)
            XCTFail("the previous snapshot must not be accepted a second time")
        } catch is CancellationError {}
        XCTAssertEqual(userManager.identitySnapshot, session.followingOwner("QON_owner"))
    }

    func testRestoreKeepsOwnerGrantsWhenTheOwnerFetchIsCanceledAfterCommit() async throws {
        facade.restoreResult = [makeTransaction(id: "owned")]
        service.reportedOwnerUserId = "QON_owner"
        userManager.switchAfterCommitError = OwnerSwitchCommittedError(
            session: userManager.identitySnapshot.followingOwner("QON_owner"),
            underlying: CancellationError()
        )
        entitlementsManager.entitlementsSource = .localCalculation
        entitlementsManager.storeEntitlementsResult = ["owned": entitlement(id: "owned")]

        let result = try await manager.restore()

        XCTAssertEqual(config.userId, "QON_owner")
        XCTAssertEqual(result.keys.sorted(), ["owned"])
    }

    func testRestoreDoesNotSwitchWhenTheOwnerMatches() async throws {
        facade.restoreResult = [makeTransaction(id: "t1")]
        service.reportedOwnerUserId = uid
        entitlementsManager.entitlementsResult = [:]

        _ = try await manager.restore()

        XCTAssertTrue(userManager.switchedToUserIds.isEmpty)
    }

    func testRestoreDoesNotSwitchWhenTheOwnerIsEmpty() async throws {
        // An empty owner id must never move the uid — switching to "" wipes the
        // session (ObjC guards result.uid.length == 0).
        facade.restoreResult = [makeTransaction(id: "t1")]
        service.reportedOwnerUserId = ""
        entitlementsManager.entitlementsResult = [:]

        _ = try await manager.restore()

        XCTAssertTrue(userManager.switchedToUserIds.isEmpty)
    }

    func testRestoreCannotClaimTheNextUsersGateAfterItsIdentityCheck() async throws {
        let gate = TransactionReportsGate()
        manager = makeManager(reportsGate: gate)
        let transaction = makeTransaction(id: "paid")
        facade.restoreResult = [transaction]
        // Initial identity, then the pre-report check.
        switchAfterIdentityRead(2)

        _ = try await manager.restore()

        await verifyNewUserReports(transaction, gate: gate)
    }

    func testHistoricalSyncCannotClaimTheNextUsersGateAfterItsIdentityCheck() async {
        let gate = TransactionReportsGate()
        manager = makeManager(reportsGate: gate)
        let transaction = makeTransaction(id: "paid")
        facade.historicalDataResult = [transaction]
        // Initial identity, post-history check, then the pre-report check.
        switchAfterIdentityRead(3)

        let synced = await manager.syncHistoricalData()

        XCTAssertFalse(synced)
        await verifyNewUserReports(transaction, gate: gate)
    }

    private func switchAfterIdentityRead(_ target: Int) {
        // Return the snapshot that was valid when the read began. Account
        // teardown finishes before the suspended caller resumes with it.
        var reads = 0
        userManager.identityUserId = { [weak self] in
            guard let self else { return "" }
            let previous = self.config.userId
            reads += 1
            if reads == target {
                self.config.userId = "QON_next"
                self.manager.userDidChange()
            }
            return previous
        }
    }

    private func verifyNewUserReports(_ transaction: Qonversion.Transaction, gate: TransactionReportsGate) async {
        XCTAssertEqual(config.userId, "QON_next")
        XCTAssertFalse(gate.wasReported("paid"))
        XCTAssertTrue(service.sentTransactions.isEmpty)
        facade.unfinishedTransactionsResult = [transaction]
        await manager.processUnfinishedTransactions()
        XCTAssertEqual(service.sentTransactions.map(\.userId), ["QON_next"])
        XCTAssertEqual(service.sentTriggers, [.initialization])
    }

    func testRestoreReleasesItsClaimIfTheIdentityChangedBeforeGateTeardown() async throws {
        let gate = TransactionReportsGate()
        manager = makeManager(reportsGate: gate)
        facade.restoreResult = [makeTransaction(id: "paid")]
        service.onSend = { [weak config] in config?.userId = "QON_next" }

        _ = try await manager.restore()

        XCTAssertEqual(service.sentTransactions.map(\.userId), [uid])
        XCTAssertFalse(gate.wasReported("paid"))
        XCTAssertNotNil(gate.tryTake("paid"), "the old holder must release its claim")
    }

    func testRestoreDoesNotSwitchWhenTheHostMovedTheUserWhileReportsWereInFlight() async throws {
        // A6 cluster #7: a lingering restore must not override an identify() the
        // host completed mid-loop. identify() moves the uid without bumping the
        // session generation, so only checking that the SDK still sits on the uid
        // the reports went out under stops the stale owner switch from wiping the
        // newly identified session (and its identity key).
        facade.restoreResult = [makeTransaction(id: "t1")]
        service.reportedOwnerUserId = "QON_owner"
        entitlementsManager.entitlementsResult = [:]
        // The host identifies the user while the report is in flight.
        service.onSend = { [weak config] in config?.userId = "QON_identified" }

        _ = try await manager.restore()

        XCTAssertTrue(userManager.switchedToUserIds.isEmpty, "a lingering restore must not undo the user the host already switched to")
    }

    func testSyncHistoricalDataSwitchesToTheTransactionsOwner() async {
        facade.historicalDataResult = [makeTransaction(id: "t1")]
        service.reportedOwnerUserId = "QON_owner"

        await manager.syncHistoricalData()

        XCTAssertEqual(userManager.switchedToUserIds, ["QON_owner"])
    }

    func testRestoreSwitchesToTheOwnerEvenWhenTheListenerAlreadyClaimedTheGate() async throws {
        // A6 cluster #7: the observer keeps a transaction's id in the dedup
        // gate for the whole session. That used to make an explicit restore()
        // of the SAME transaction skip its own report — and with it, the only
        // response able to name the owner.
        let transaction = makeTransaction(id: "t1")
        try await completeListenerReport(transaction)

        facade.restoreResult = [transaction]
        service.reportedOwnerUserId = "QON_owner"
        entitlementsManager.entitlementsResult = [:]

        _ = try await manager.restore()

        XCTAssertEqual(service.sentTriggers, [.purchase, .restore], "restore must still reach the backend")
        XCTAssertEqual(userManager.switchedToUserIds, ["QON_owner"])
    }

    func testSyncHistoricalDataSwitchesToTheOwnerEvenWhenTheListenerAlreadyClaimedTheGate() async throws {
        let transaction = makeTransaction(id: "t1")
        try await completeListenerReport(transaction)

        facade.historicalDataResult = [transaction]
        service.reportedOwnerUserId = "QON_owner"

        await manager.syncHistoricalData()

        XCTAssertEqual(service.sentTriggers, [.purchase, .syncHistoricalData], "the sync must still reach the backend")
        XCTAssertEqual(userManager.switchedToUserIds, ["QON_owner"])
    }

    func testAFailedRestoreReportDoesNotReleaseTheIdTheListenerOwns() async throws {
        // The listener holds "t1" in the gate for the whole session. A failed
        // host-initiated report that BYPASSED the gate must not release that id
        // out from under the listener — the sweep would otherwise re-take it and
        // report/finish the same transaction a second time.
        let reportsGate = TransactionReportsGate()
        manager = makeManager(reportsGate: reportsGate)
        let transaction = makeTransaction(id: "t1")
        manager.transactionUpdated(transaction)
        await waitUntil { self.service.sentTransactions.count >= 1 }

        facade.restoreResult = [transaction]
        service.error = MockError.stubbed
        _ = try? await manager.restore()

        XCTAssertNil(reportsGate.tryTake("t1"), "a failed host-initiated report must not hand back an id another path still owns")
    }

    func testAFailedRestoreReportReleasesOnlyTheIdItClaimedItself() async throws {
        // The mirror case: a host-initiated report that DID claim the gate for
        // its own id must release it on failure, or the id stays locked and the
        // sweep/listener can never finish and surface the transaction.
        let reportsGate = TransactionReportsGate()
        manager = makeManager(reportsGate: reportsGate)
        facade.restoreResult = [makeTransaction(id: "t2")]
        service.error = MockError.stubbed

        _ = try? await manager.restore()

        XCTAssertNotNil(reportsGate.tryTake("t2"), "an id this call claimed must go back so the sweep or the listener can retry it")
    }

    func testRestoreSwitchesToTheOwnerEvenWhenALaterReportFails() async throws {
        // A6 cluster #7: the backend resolves an early restored transaction to
        // another user, then a later transaction's report is rejected hard
        // (e.g. a product not configured in the project). The already-resolved
        // owner must still be followed — a partial batch failure cannot strand
        // a user on the wrong account, or every retry repeats the same abort.
        facade.restoreResult = [makeTransaction(id: "t1", productId: "com.app.one"),
                                makeTransaction(id: "t2", productId: "com.app.two")]
        service.reportedOwnerUserId = "QON_owner"
        // The first report succeeds and names the owner; the next one fails.
        service.onSend = { [weak service] in
            guard let service else { return }
            if service.sentTransactions.count >= 2 {
                service.error = MockError.stubbed
            }
        }

        do {
            _ = try await manager.restore()
            XCTFail("Expected restore to throw on the non-eligible failure")
        } catch let error as QonversionError {
            XCTAssertEqual(error.type, .restoreFailed)
        }

        XCTAssertEqual(userManager.switchedToUserIds, ["QON_owner"],
                       "a resolved owner must survive a later report failure")
    }

    func testOwnerFallbackRechecksExpirationBeforeServingTheResult() async throws {
        facade.restoreResult = [makeTransaction(id: "owned")]
        service.reportedOwnerUserId = "QON_owner"
        userManager.onSwitchToUser = { [weak config] owner in config?.userId = owner }
        entitlementsManager.entitlementsSource = .localCalculation
        entitlementsManager.entitlementsResult = ["unrelated": entitlement(id: "unrelated")]
        entitlementsManager.storeEntitlementsResult = [
            "expired": Qonversion.Entitlement(id: "expired", active: true, source: .appStore, expirationDate: .distantPast),
            "lifetime": entitlement(id: "lifetime")
        ]

        let restored = try await manager.restore()
        XCTAssertEqual(Set(restored.keys), ["lifetime"])
    }

    func testRestoreAfterAPartialReportFailureOnlyReturnsTheNewOwnersStoreGrants() async throws {
        try await assertOfflineRestoreOwnership(failSecondReport: true)
    }

    func testRestoreAfterAnEntitlementsFetchFailureOnlyReturnsTheNewOwnersStoreGrants() async throws {
        try await assertOfflineRestoreOwnership(failSecondReport: false)
    }

    private func assertOfflineRestoreOwnership(failSecondReport: Bool) async throws {
        let backend = MockEntitlementsService()
        let products = MockProductsManager()
        products.cachedProductsResult = [makeProduct(), Qonversion.Product(qonversionId: "other", storeId: "com.app.other")]
        products.cachedMapping = ["pro": ["premium"], "other": ["other-access"]]
        let realEntitlements = EntitlementsManager(
            entitlementsService: backend, storeKitFacade: facade, productsDataSource: products,
            userManager: userManager, userIdProvider: config, localStorage: localStorage,
            cacheLifetime: Qonversion.EntitlementsCacheLifetime.month.seconds, logger: LoggerWrapper()
        )
        manager = makeManager(entitlements: realEntitlements)
        backend.entitlementsResult = [Qonversion.Entitlement(id: "staff", active: true, source: .manual),
                                      Qonversion.Entitlement(id: "web", active: true, source: .stripe)]
        let original = try await realEntitlements.entitlements()
        XCTAssertEqual(Set(original.keys), ["staff", "web"])
        backend.error = QonversionError(type: .internal)

        facade.restoreResult = [makeTransaction(id: "owned", purchaseDate: Date(timeIntervalSince1970: 2)),
                                makeTransaction(id: "other", productId: "com.app.other", purchaseDate: Date(timeIntervalSince1970: 1))]
        service.reportedOwnerUserId = "QON_owner"
        service.onSend = { [weak service, weak config] in
            guard service?.sentTransactions.last?.transaction.id == "other" else { return }
            if failSecondReport {
                service?.error = QonversionError(type: .internal)
            } else {
                service?.reportedOwnerUserId = config?.userId
            }
        }
        userManager.onSwitchToUser = { [weak config] owner in
            config?.userId = owner
            realEntitlements.userDidChange()
            products.cachedProductsResult = []
            products.cachedMapping = nil
        }

        let restored = try await manager.restore()

        XCTAssertEqual(config.userId, "QON_owner")
        XCTAssertEqual(Set(restored.keys), ["premium"])
    }

    func testAnEchoAfterAForeignOwnerDoesNotCancelTheSwitch() async throws {
        // The backend resolves t1 to another user, while t2 is the caller's own
        // purchase and comes back as an echo of the reporting uid. An echo is
        // not an owner resolution — the foreign owner resolved earlier must
        // still win, regardless of transaction order in the batch.
        facade.restoreResult = [makeTransaction(id: "t1", productId: "com.app.one"),
                                makeTransaction(id: "t2", productId: "com.app.two")]
        service.reportedOwnerUserId = "QON_owner"
        service.onSend = { [weak service, weak config] in
            guard let service, let config else { return }
            if service.sentTransactions.count >= 2 {
                service.reportedOwnerUserId = config.userId
            }
        }

        _ = try await manager.restore()

        XCTAssertEqual(userManager.switchedToUserIds, ["QON_owner"],
                       "an echo of the reporting uid must not clobber a resolved foreign owner")
    }

    // MARK: - automatic paths never switch the owner (ObjC parity)

    func testObservedUpdateNeverSwitchesTheUserEvenWhenTheBackendNamesAnotherOwner() async {
        // Only a host-initiated restore/sync may follow a purchase to another
        // Qonversion user — the transaction observer never does, no matter
        // whose uid the backend resolves the purchase to.
        service.reportedOwnerUserId = "QON_owner"

        manager.transactionUpdated(makeTransaction(id: "u1"))

        await waitUntil { self.service.sentTransactions.count >= 1 }
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(userManager.switchedToUserIds.isEmpty, "an automatic report must never move the uid")
    }

    func testHandleTransactionsNeverSwitchesTheUserEvenWhenTheBackendNamesAnotherOwner() async {
        service.reportedOwnerUserId = "QON_owner"

        await manager.handle(transactions: [makeTransaction(id: "h1")])

        XCTAssertEqual(service.sentTransactions.map(\.transaction.id), ["h1"], "the report itself must not be blocked by the resolved owner")
        XCTAssertTrue(userManager.switchedToUserIds.isEmpty)
    }

    func testUnfinishedSweepNeverSwitchesTheUserEvenWhenTheBackendNamesAnotherOwner() async {
        service.reportedOwnerUserId = "QON_owner"
        facade.unfinishedTransactionsResult = [makeTransaction(id: "s1")]

        await manager.processUnfinishedTransactions()

        XCTAssertEqual(service.sentTransactions.map(\.transaction.id), ["s1"], "the report itself must not be blocked by the resolved owner")
        XCTAssertTrue(userManager.switchedToUserIds.isEmpty)
    }

    // MARK: - backend entitlements survive a store failure on restore

    func testRestoreReturnsBackendEntitlementsWhenTheStoreFails() async throws {
        // A Stripe-only user on iOS: the store sync fails (no Apple receipt /
        // canceled sign-in), but the backend knows the entitlements.
        facade.restoreError = QonversionError(type: .purchaseFailed)
        entitlementsManager.entitlementsResult = ["stripe_premium": entitlement(id: "stripe_premium")]

        let entitlements = try await manager.restore()

        XCTAssertEqual(entitlements.keys.sorted(), ["stripe_premium"])
        XCTAssertTrue(service.sentTransactions.isEmpty)
    }

    func testRestoreRethrowsTheStoreErrorWhenTheBackendHasNothing() async {
        facade.restoreError = QonversionError(type: .purchaseFailed)
        entitlementsManager.entitlementsResult = [:]

        do {
            _ = try await manager.restore()
            XCTFail("Expected the store error")
        } catch let error as QonversionError {
            XCTAssertEqual(error.type, .purchaseFailed)
        } catch {
            XCTFail("Unexpected error type: \(error)")
        }
    }

    func testRestoreNamesARawStoreCancellationWhenTheBackendHasNothing() async {
        // The public API documents QonversionError: a raw StoreKitError
        // escaping restore() cannot be classified by the host at all.
        facade.restoreError = StoreKitError.userCancelled
        entitlementsManager.entitlementsResult = [:]

        do {
            _ = try await manager.restore()
            XCTFail("Expected the store error")
        } catch let error as QonversionError {
            XCTAssertEqual(error.type, .purchaseCanceled)
        } catch {
            XCTFail("Raw store errors must never reach the integrator: \(error)")
        }
    }

    func testRestoreNamesARawTransportFailureWhenTheBackendHasNothing() async {
        facade.restoreError = URLError(.notConnectedToInternet)
        entitlementsManager.entitlementsResult = [:]

        do {
            _ = try await manager.restore()
            XCTFail("Expected the store error")
        } catch let error as QonversionError {
            XCTAssertEqual(error.type, .restoreFailed)
            XCTAssertNotNil(error.error as? URLError, "the underlying store error must stay reachable")
        } catch {
            XCTFail("Raw store errors must never reach the integrator: \(error)")
        }
    }

    // MARK: - historical data sync

    func testSyncHistoricalDataReportsEachChainProductAndUniqueOneTimePurchaseWithoutFinishing() async {
        facade.historicalDataResult = mixedHistory()

        await manager.syncHistoricalData()

        XCTAssertEqual(userManager.obtainUserCallsCount, 1, "the user gate must be passed first")
        XCTAssertEqual(service.sentTransactions.map(\.transaction.id), ["13", "12", "11", "9", "8", "7", "6", "4", "3", "2"])
        XCTAssertTrue(facade.finishedTransactions.isEmpty, "historical transactions are never finished")
    }

    func testSyncHistoricalDataRunsOncePerInstall() async {
        facade.historicalDataResult = [makeTransaction(id: "t1")]

        await manager.syncHistoricalData()
        await manager.syncHistoricalData()

        XCTAssertEqual(service.sentTransactions.count, 1)

        // The flag is persisted: a fresh manager over the same storage skips too.
        let relaunched = makeManager()
        await relaunched.syncHistoricalData()
        XCTAssertEqual(service.sentTransactions.count, 1)
    }

    func testHistoricalSyncDoesNotAdoptTheNextUsersIdentityDuringAStoreRead() async throws {
        let gate = TestGate()
        facade.historicalDataResult = [makeTransaction(id: "historical")]
        facade.onHistoricalData = { await gate.wait() }
        let original = Task { await self.manager.syncHistoricalData() }
        try await requireCheckpoint(gate.entered)
        config.userId = "new"
        manager.userDidChange()
        await gate.open()

        let oldResult = await original.value
        XCTAssertFalse(oldResult)
        XCTAssertTrue(service.sentTransactions.isEmpty)
        let newResult = await manager.syncHistoricalData()
        XCTAssertTrue(newResult)
        XCTAssertEqual(service.sentTransactions.map(\.userId), ["new"])
    }

    func testIndependentIdentifySelectingTheSameOwnerDoesNotCompleteHistoricalSync() async {
        facade.historicalDataResult = [makeTransaction(id: "paid")]
        service.reportedOwnerUserId = "QON_owner"
        let initial = userManager.identitySnapshot
        // Model the competing identify selecting the same UID and revision
        // while the requested owner switch itself is canceled.
        userManager.switchAfterCommitError = CancellationError()

        let result = await manager.syncHistoricalData()

        XCTAssertEqual(userManager.identitySnapshot, initial.followingOwner("QON_owner"))
        XCTAssertFalse(result)
        XCTAssertFalse(localStorage.bool(forKey: "qonversion.keys.historicalDataSynced"))
    }

    func testHistoricalSyncIsJoinableDuringItsOwnOwnerSwitch() async throws {
        facade.historicalDataResult = [makeTransaction(id: "paid")]
        service.reportedOwnerUserId = "QON_owner"
        var second: Task<Bool, Never>?
        userManager.onSwitchToUser = { [weak self] owner in
            guard let self else { return }
            self.config.userId = owner
            let current = self.manager.historicalSyncOperation()
            self.manager.userDidChange()
            let joining = self.manager.historicalSyncOperation()
            XCTAssertEqual(joining.task, current.task)
            second = joining.task
        }

        let firstResult = await manager.syncHistoricalData()
        let joining = try XCTUnwrap(second)
        let joinedResult = await joining.value
        XCTAssertTrue(firstResult)
        XCTAssertTrue(joinedResult)
        XCTAssertEqual(facade.historicalDataCallsCount, 1)
        XCTAssertEqual(service.sentTransactions.map(\.userId), [uid])
    }

    func testConcurrentHistoricalSyncCallsShareOneStoreHistoryRead() async throws {
        let gate = TestGate()
        facade.historicalDataResult = [makeTransaction(id: "t1")]
        facade.onHistoricalData = { await gate.wait() }

        let first = Task { await self.manager.syncHistoricalData() }
        try await requireCheckpoint(gate.entered)
        let second = manager.historicalSyncOperation().task

        XCTAssertEqual(facade.historicalDataCallsCount, 1, "concurrent callers must join the same sync")
        await gate.open()
        let results = await (first.value, second.value)
        XCTAssertTrue(results.0)
        XCTAssertTrue(results.1)
        XCTAssertEqual(facade.historicalDataCallsCount, 1)
        XCTAssertEqual(service.sentTransactions.map(\.transaction.id), ["t1"])
    }

    func testSyncHistoricalDataFailureIsRetriableOnNextCall() async {
        facade.historicalDataResult = [makeTransaction(id: "t1")]
        service.error = MockError.stubbed

        await manager.syncHistoricalData()

        service.error = nil
        await manager.syncHistoricalData()

        XCTAssertEqual(service.sentTransactions.map(\.transaction.id), ["t1", "t1"], "a failed sync must not latch the once-per-install flag")
    }

    func testHistoricalSyncRetriesAfterARefusedRequestBody() async {
        facade.historicalDataResult = [makeTransaction(id: "t1")]
        service.error = malformedBodyError()
        let first = await manager.syncHistoricalData()
        XCTAssertFalse(first)
        XCTAssertFalse(localStorage.bool(forKey: "qonversion.keys.historicalDataSynced"))

        service.error = nil
        let next = await manager.syncHistoricalData()
        XCTAssertTrue(next)
        XCTAssertEqual(service.sentTransactions.map(\.transaction.id), ["t1", "t1"])
    }

    func testASyncCompletesWhenTheOnlyFailedReportWasRefusedForGood() async {
        facade.historicalDataResult = [makeTransaction(id: "t1")]
        service.error = unacceptablePurchaseError()

        let synced = await manager.syncHistoricalData()

        XCTAssertTrue(synced, "a permanently refused report must not keep the sync from completing")
        XCTAssertTrue(localStorage.bool(forKey: "qonversion.keys.historicalDataSynced"),
                      "the flag must latch: repeating this report gets the same refusal")

        service.error = nil
        await manager.syncHistoricalData()
        XCTAssertEqual(service.sentTransactions.count, 1, "the history must not be posted again on the next launch")
    }

    func testAHistoricalSyncThatOutlivesAUserSwitchDoesNotFlagTheNewUsersInstallAsSynced() async {
        // The reports are still in flight for the departing user when the uid
        // moves; the install-global "synced" flag and the owner switch belong
        // to the session that started the run, not to whoever is current when
        // it finishes.
        facade.historicalDataResult = [makeTransaction(id: "t1")]
        let gate = PurchasesAsyncGate()
        service.onSend = { await gate.wait() }

        let sync = Task { await self.manager.syncHistoricalData() }
        await waitUntil { self.service.sentTransactions.count >= 1 }

        manager.userDidChange()
        config.userId = "QON_other"
        await gate.open()
        let synced = await sync.value

        XCTAssertFalse(synced, "a sync racing a user switch must not report success")
        XCTAssertFalse(localStorage.bool(forKey: "qonversion.keys.historicalDataSynced"),
                       "the flag must not be set for a run that raced a user switch")
    }

    func testSyncHistoricalDataStartsAFreshRunAfterAUserSwitchInvalidatedTheInFlightOne() async {
        facade.historicalDataResult = [makeTransaction(id: "t1")]
        let gate = PurchasesAsyncGate()
        service.onSend = { await gate.wait() }
        let staleRun = Task { await self.manager.syncHistoricalData() }
        await waitUntil { self.service.sentTransactions.count >= 1 }

        manager.userDidChange()
        config.userId = "QON_other"
        let freshRun = Task { await self.manager.syncHistoricalData() }
        await waitUntil { self.facade.historicalDataCallsCount >= 2 }

        XCTAssertEqual(facade.historicalDataCallsCount, 2,
                       "a call made after the switch must start its own store fetch, not join the stale run")

        await gate.open()
        _ = await (staleRun.value, freshRun.value)
    }

    func testSyncHistoricalDataReportsATransactionTheListenerAlreadyTook() async {
        let transaction = makeTransaction(id: "t1")
        manager.transactionUpdated(transaction)
        await waitUntil { self.service.sentTransactions.count >= 1 }

        facade.historicalDataResult = [transaction]
        await manager.syncHistoricalData()

        XCTAssertEqual(service.sentTriggers, [.purchase, .syncHistoricalData])
    }

    func testSyncHistoricalDataCompletesWhenTheFunnelAlreadyDeliveredTheReport() async {
        let transaction = makeTransaction(id: "t1")
        manager.transactionUpdated(transaction)
        await waitUntil { self.service.sentTransactions.count >= 1 }

        facade.historicalDataResult = [transaction]
        let synced = await manager.syncHistoricalData()

        XCTAssertTrue(synced, "the funnel already delivered this report")
        XCTAssertTrue(localStorage.bool(forKey: "qonversion.keys.historicalDataSynced"),
                      "the history must not be re-posted on the next launch")
    }

    func testSyncHistoricalDataCompletesWhenPurchaseAlreadyDeliveredTheReport() async throws {
        let transaction = makeTransaction(id: "t1")
        facade.purchaseResult = transaction
        entitlementsManager.entitlementsResult = [:]
        _ = try await manager.purchase(makeProduct())

        facade.historicalDataResult = [transaction]
        let synced = await manager.syncHistoricalData()

        XCTAssertEqual(service.sentTriggers, [.purchase, .syncHistoricalData])
        XCTAssertTrue(synced, "the purchase already delivered this report")
        XCTAssertTrue(localStorage.bool(forKey: "qonversion.keys.historicalDataSynced"),
                      "the history must not be re-posted on the next launch")
    }

    func testUnrelatedVerificationFailureDoesNotRepeatVerifiedHistory() async {
        facade.historicalDataResult = [makeTransaction(id: "verified")]
        // An unrelated Transaction.updates event while Transaction.all is suspended.
        facade.onHistoricalData = { self.facade.unverifiedTransactionsCount += 1 }

        let first = await manager.syncHistoricalData()
        facade.onHistoricalData = nil
        let second = await manager.syncHistoricalData()

        XCTAssertTrue(first)
        XCTAssertTrue(second)
        XCTAssertEqual(facade.unverifiedTransactionsCount, 1)
        XCTAssertEqual(facade.historicalDataCallsCount, 1)
        XCTAssertEqual(service.sentTransactions.map(\.transaction.id), ["verified"])
    }

    func testPartialHistoryRetriesUntilStoreKitVerifiesTheMissingTransaction() async {
        let first = makeTransaction(id: "first", productId: "first.product")
        facade.historicalDataResult = [first]
        facade.historyHadUnverifiedTransactions = true

        let partial = await manager.syncHistoricalData()
        XCTAssertFalse(partial)
        XCTAssertEqual(service.sentTransactions.map(\.transaction.id), ["first"])

        facade.historicalDataResult = [first, makeTransaction(id: "recovered", productId: "second.product")]
        facade.historyHadUnverifiedTransactions = false
        let complete = await manager.syncHistoricalData()
        let repeated = await manager.syncHistoricalData()

        XCTAssertTrue(complete)
        XCTAssertTrue(repeated)
        XCTAssertEqual(facade.historicalDataCallsCount, 2)
        XCTAssertEqual(service.sentTransactions.filter { $0.transaction.id == "recovered" }.count, 1)
    }

    func testSyncHistoricalDataIsIncompleteWhenTheStoreDroppedTransactionsAsUnverified() async {
        // A rolled clock rejects every transaction locally: the fetch comes
        // back empty, and an empty history is not a synced history.
        facade.historicalDataResult = []
        facade.historyHadUnverifiedTransactions = true

        let synced = await manager.syncHistoricalData()

        XCTAssertFalse(synced, "a fetch that lost transactions to the local verification has not synced the history")
        XCTAssertFalse(localStorage.bool(forKey: "qonversion.keys.historicalDataSynced"),
                       "the flag must not latch: the dropped transactions are still unreported")
    }

    func testFailedHistoricalSyncWithAnotherHolderKeepsItsClaimAndRemainsRetriable() async {
        let reportsGate = TransactionReportsGate()
        manager = makeManager(reportsGate: reportsGate)
        XCTAssertNotNil(reportsGate.tryTake("t1"), "the other path holds the id, its report is not delivered yet")
        facade.historicalDataResult = [makeTransaction(id: "t1")]

        service.error = MockError.stubbed
        let synced = await manager.syncHistoricalData()

        XCTAssertEqual(service.sentTriggers, [.syncHistoricalData])
        XCTAssertNil(reportsGate.tryTake("t1"), "the other holder retains its claim")
        XCTAssertFalse(synced, "the host-initiated owner lookup failed")
        XCTAssertFalse(localStorage.bool(forKey: "qonversion.keys.historicalDataSynced"),
                       "the flag must not latch on a transaction nobody delivered")
    }

    func testSyncHistoricalDataInvalidatesTheFreshBackendCacheAfterReporting() async {
        facade.historicalDataResult = [makeTransaction(id: "t1")]

        await manager.syncHistoricalData()

        XCTAssertTrue(entitlementsManager.calls.contains(.invalidateFreshBackendCache),
                      "the store history reached the backend: the next answer must not come from the window opened before it")
    }

    func testSyncHistoricalDataKeepsTheFreshBackendCacheWhenNothingWasReported() async {
        facade.historicalDataResult = []

        await manager.syncHistoricalData()

        XCTAssertFalse(entitlementsManager.calls.contains(.invalidateFreshBackendCache),
                       "nothing was reported: the backend has no new answer to give")
    }

    // MARK: - persisted purchase associations (contextKeys / screenUid)

    func testSweepAttachesPersistedAssociationsOfTheOriginalPurchase() async {
        // The purchase was made through the SDK with associations, the report
        // failed, the app restarted: the sweep must re-report WITH them.
        manager = makeManager(launchMode: .subscriptionManagement)
        facade.purchaseResult = makeTransaction(id: "t1")
        service.error = QonversionError(type: .internal)
        _ = try? await manager.purchase(makeProduct(), options: Qonversion.PurchaseOptions(contextKeys: ["main"], screenUid: "scr_1"))

        // "Next launch": a fresh manager over the same storage.
        service.error = nil
        let relaunched = makeManager(launchMode: .subscriptionManagement)
        facade.unfinishedTransactionsResult = [makeTransaction(id: "t1")]
        await relaunched.processUnfinishedTransactions()

        let reported = service.sentTransactions.last
        XCTAssertEqual(reported?.transaction.id, "t1")
        XCTAssertEqual(reported?.options?.contextKeys, ["main"])
        XCTAssertEqual(reported?.options?.screenUid, "scr_1")
    }

    func testSuccessfulPurchaseReportClearsPersistedAssociations() async throws {
        facade.purchaseResult = makeTransaction(id: "t1")
        _ = try await manager.purchase(makeProduct(), options: Qonversion.PurchaseOptions(contextKeys: ["main"]))

        // A later out-of-band report of the same product must not inherit them.
        manager.transactionUpdated(makeTransaction(id: "t2"))
        await waitUntil { self.service.sentTransactions.count >= 2 }

        XCTAssertNil(service.sentTransactions.last?.options ?? nil)
    }

    func testFailedStorePurchaseClearsPersistedAssociations() async {
        facade.purchaseError = QonversionError(type: .purchaseCanceled)
        _ = try? await manager.purchase(makeProduct(), options: Qonversion.PurchaseOptions(contextKeys: ["main"]))

        // The next unrelated transaction of this product must not pick up
        // associations of a purchase that never happened.
        facade.unfinishedTransactionsResult = [makeTransaction(id: "t1")]
        let subMgmt = makeManager(launchMode: .subscriptionManagement)
        await subMgmt.processUnfinishedTransactions()

        XCTAssertNil(service.sentTransactions.last?.options ?? nil)
    }

    func testObservedUpdateAttachesPersistedAssociations() async {
        // Ask to Buy: the purchase started through the SDK, the approved
        // transaction arrives via the listener later.
        facade.purchaseError = QonversionError(type: .purchasePending)
        _ = try? await manager.purchase(makeProduct(), options: Qonversion.PurchaseOptions(contextKeys: ["main"], screenUid: "scr_1"))

        manager.transactionUpdated(makeTransaction(id: "t1"))
        await waitUntil { self.service.sentTransactions.count >= 1 }

        XCTAssertEqual(service.sentTransactions.last?.options?.contextKeys, ["main"])
        XCTAssertEqual(service.sentTransactions.last?.options?.screenUid, "scr_1")
    }

    // MARK: - unfinished transactions sweep at launch

    func testUnfinishedSweepInAnalyticsModeReportsButNeverFinishes() async {
        // Production parity: a purchase whose report failed offline must not
        // be lost in Analytics mode either — it is re-reported, but the host
        // app still owns the transaction lifecycle.
        manager = makeManager(launchMode: .analytics)
        facade.unfinishedTransactionsResult = [makeTransaction(id: "t1")]

        await manager.processUnfinishedTransactions()

        XCTAssertEqual(service.sentTransactions.map(\.transaction.id), ["t1"])
        XCTAssertTrue(facade.finishedTransactions.isEmpty, "the host app owns the transaction lifecycle in Analytics mode")
    }

    func testUnfinishedSweepReportsAndFinishesEachTransaction() async {
        manager = makeManager(launchMode: .subscriptionManagement)
        facade.unfinishedTransactionsResult = [makeTransaction(id: "t1"), makeTransaction(id: "t2", productId: "com.app.lite")]

        await manager.processUnfinishedTransactions()

        XCTAssertEqual(userManager.obtainUserCallsCount, 1, "the user gate must be passed before reporting")
        XCTAssertEqual(service.sentTransactions.map(\.transaction.id), ["t1", "t2"])
        XCTAssertEqual(facade.finishedTransactions.map(\.id), ["t1", "t2"])
    }

    func testUnfinishedSweepFinishesOnlyAfterReport() async {
        manager = makeManager(launchMode: .subscriptionManagement)
        facade.unfinishedTransactionsResult = [makeTransaction(id: "t1")]
        var finishedAtSendTime = false
        service.onSend = { [weak self] in
            finishedAtSendTime = !(self?.facade.finishedTransactions.isEmpty ?? true)
        }

        await manager.processUnfinishedTransactions()

        XCTAssertFalse(finishedAtSendTime, "finish only after the backend confirmed the report")
        XCTAssertEqual(facade.finishedTransactions.count, 1)
    }

    func testUnfinishedSweepReportFailureLeavesTransactionUnfinishedAndRetriable() async {
        manager = makeManager(launchMode: .subscriptionManagement)
        facade.unfinishedTransactionsResult = [makeTransaction(id: "t1")]
        service.error = MockError.stubbed

        await manager.processUnfinishedTransactions()

        XCTAssertTrue(facade.finishedTransactions.isEmpty)

        // The failed report must not poison the dedup: the next sweep retries.
        service.error = nil
        await manager.processUnfinishedTransactions()

        XCTAssertEqual(service.sentTransactions.map(\.transaction.id), ["t1", "t1"])
        XCTAssertEqual(facade.finishedTransactions.map(\.id), ["t1"])
    }

    func testUnfinishedSweepUserGateFailureSkipsReporting() async {
        manager = makeManager(launchMode: .subscriptionManagement)
        facade.unfinishedTransactionsResult = [makeTransaction(id: "t1")]
        userManager.error = MockError.stubbed

        await manager.processUnfinishedTransactions()

        XCTAssertTrue(service.sentTransactions.isEmpty)
        XCTAssertTrue(facade.finishedTransactions.isEmpty)
        XCTAssertEqual(service.pendingPurchases.map(\.userId), [uid])
        XCTAssertEqual(service.pendingPurchases.map(\.trigger), [.initialization])
    }

    // MARK: - sweep vs listener dedup

    func testObservedUpdateForPurchasedTransactionIsNotReportedAgain() async throws {
        let transaction = makeTransaction(id: "t1")
        facade.purchaseResult = transaction

        _ = try await manager.purchase(makeProduct())
        // The same transaction surfaces through Transaction.updates.
        manager.transactionUpdated(transaction)

        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(service.sentTransactions.count, 1, "a reported purchase must not be re-reported by the listener")
    }

    func testObservedUpdateAlreadySweptIsNotReportedTwice() async {
        manager = makeManager(launchMode: .subscriptionManagement)
        let transaction = makeTransaction(id: "t1")
        facade.unfinishedTransactionsResult = [transaction]

        await manager.processUnfinishedTransactions()
        // The same unfinished transaction arrives through Transaction.updates at launch.
        manager.transactionUpdated(transaction)

        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(service.sentTransactions.map(\.transaction.id), ["t1"], "the sweep and the listener must not double-report")
    }

    func testSweepSkipsTransactionAlreadyReportedByListener() async {
        manager = makeManager(launchMode: .subscriptionManagement)
        let transaction = makeTransaction(id: "t1")
        facade.unfinishedTransactionsResult = [transaction]

        manager.transactionUpdated(transaction)
        await waitUntil { self.service.sentTransactions.count >= 1 }

        await manager.processUnfinishedTransactions()

        XCTAssertEqual(service.sentTransactions.map(\.transaction.id), ["t1"])
    }

    // MARK: - the host hears the transaction whichever path claims it

    func testTheLaunchSweepSurfacesTheTransactionToTheHost() async {
        // The sweep and the listener race for the same transaction at launch.
        // Whichever wins, the host must hear the purchase — the sweep also
        // FINISHES it in subscription management mode, so a transaction it
        // claimed silently would never come back through the listener.
        manager = makeManager(launchMode: .subscriptionManagement)
        entitlementsManager.entitlementsResult = ["premium": entitlement(id: "premium")]
        facade.unfinishedTransactionsResult = [makeTransaction(id: "swept-1")]
        let collector = StreamCollector(manager.deferredPurchases())

        await manager.processUnfinishedTransactions()

        await waitUntil { await !collector.received.isEmpty }
        let received: [Qonversion.DeferredPurchase] = await collector.received
        XCTAssertEqual(received.map(\.transaction.id), ["swept-1"])
        XCTAssertEqual(received.first?.entitlements.keys.sorted(), ["premium"])
        XCTAssertEqual(service.sentTransactions.map(\.transaction.id), ["swept-1"])
        XCTAssertEqual(facade.finishedTransactions.map(\.id), ["swept-1"])
    }

    func testDelayedPaymentReplayCompletesEarlierUnfinishedSweep() async throws {
        try await checkDelayedPaymentReplay(.uninterrupted)
    }

    func testFailedRestoreDoesNotDiscardThrottledPaymentObservation() async throws {
        try await checkDelayedPaymentReplay(.failedRestore)
    }

    func testRevocationRetiresThrottledPaymentObservation() async throws {
        try await checkDelayedPaymentReplay(.revocation)
    }

    func testSecondRateLimitDoesNotDiscardThrottledPaymentObservation() async throws {
        try await checkDelayedPaymentReplay(.anotherRateLimit)
    }

    private enum ReplayInterruption { case uninterrupted, failedRestore, revocation, anotherRateLimit }

    func testReplayedPaymentCannotReplaceARestoredOwnerOrReachThePreviousBuyer() async throws {
        try await checkReplayedOwner(trigger: .purchase, expectedOwner: "restored-owner")
    }

    func testQueuedRestoreTransfersTheOwnerWhileAnObserverHoldsTheClaim() async throws {
        try await checkReplayedOwner(trigger: .restore, expectedOwner: uid, observer: true)
    }

    func testJoiningExplicitRestoreDoesNotApplyAnAcknowledgementTwice() async throws {
        try await checkReplayedOwner(trigger: .restore, expectedOwner: uid, join: true)
    }

    func testJoiningExplicitRestoreCannotReassignANewerOwner() async throws {
        try await checkReplayedOwner(trigger: .restore, expectedOwner: "newer-owner", transferDuringSend: true, join: true)
    }

    func testReplayedExplicitRestoreTransfersThePriorOwnerOnce() async throws {
        try await checkReplayedOwner(trigger: .restore, expectedOwner: uid)
    }

    func testReplayedRestoreCannotOverrideATransferDuringItsRequest() async throws {
        try await checkReplayedOwner(trigger: .restore, expectedOwner: "newer-owner", transferDuringSend: true)
    }

    func testReplayedRestoreCannotTransferAfterUidChangesBeforeSessionReset() async throws {
        try await checkReplayedOwner(trigger: .restore, expectedOwner: "restored-owner", switchDuringSend: true)
    }

    private func checkReplayedOwner(trigger: RequestTrigger, expectedOwner: String,
                                    transferDuringSend: Bool = false, switchDuringSend: Bool = false, observer: Bool = false, join: Bool = false) async throws {
        let gate = TransactionReportsGate()
        let queue = RequestsStorage(userDefaults: TestDefaults.makeIsolated(), storeKey: "delayed")
        let network = MockNetworkProvider()
        network.responseData = Data("{\"user_id\":\"\(uid)\"}".utf8)
        let access = TransactionAccess(localStorage: localStorage)
        let decoder = ResponseDecoder(decoder: JSONDecoder.qonversionTest)
        let processor = RequestProcessor(
            baseURL: "https://api.qonversion.io/", networkProvider: network, headersBuilder: MockHeadersBuilder(),
            errorHandler: NetworkErrorHandler(criticalErrorCodes: [], decoder: decoder), decoder: decoder,
            retriableRequestKinds: [.createPurchase],
            requestsStorage: queue, rateLimiter: MockRateLimiter(), transportRetryDelayCeiling: 0,
            reportsGate: gate, userIdProvider: config, transactionAccess: access
        )
        let liveService = PurchasesService(requestProcessor: processor, appBundleId: "test")
        manager = makeManager(launchMode: .subscriptionManagement, reportsGate: gate, purchaseService: liveService)
        let id = "restored-payment"
        let observerClaim = observer ? try XCTUnwrap(gate.tryTake(id)) : nil
        access.bindIfUnknown(id, to: uid)
        if trigger == .restore {
            facade.restoreResult = [makeTransaction(id: id)]
            XCTAssertTrue(liveService.enqueueRestore(makeTransaction(id: id), userId: uid, options: nil))
        } else {
            queue.append(StoredRequest(url: "https://api.qonversion.io/v4/users/\(uid)/purchases",
                method: "POST", body: Data("{}".utf8), dedupKey: "createPurchase-\(uid)-\(id)",
                trigger: trigger.rawValue, transactionId: id))
        }
        access.confirm(id, ownerId: "restored-owner")
        if transferDuringSend {
            network.onSend = { access.confirm(id, ownerId: "newer-owner") }
        } else if switchDuringSend {
            network.onSend = { [unowned self] in self.config.userId = "next-user" }
        }
        let revision = access.snapshot().revision(id)
        if join {
            let sending = TestGate("restore replay")
            network.onSend = {
                await sending.wait()
                if transferDuringSend { access.confirm(id, ownerId: "newer-owner") }
            }
            let replay = processor.processStoredRequests()
            try await requireCheckpoint(sending.entered)
            let live = manager.joinedRestoreTask()
            await waitUntil { gate.hasRestoreWaiter }
            XCTAssertTrue(gate.hasRestoreWaiter)
            await sending.open()
            try await requireReplayCompletion(replay)
            _ = try await live.value
        } else {
            try await requireReplayCompletion(processor.processStoredRequests())
        }
        XCTAssertTrue(queue.fetchRequests().isEmpty)
        XCTAssertEqual(access.owner(of: id), expectedOwner)
        if let observerClaim {
            XCTAssertNil(gate.tryTake(id))
            XCTAssertFalse(gate.wasReported(id))
            gate.release(observerClaim)
            return
        }
        XCTAssertEqual(gate.wasReported(id), expectedOwner == uid)
        XCTAssertEqual(access.snapshot().revision(id), revision + (transferDuringSend || expectedOwner == uid ? 1 : 0))
        facade.unfinishedTransactionsResult = [makeTransaction(id: id)]
        await manager.processUnfinishedTransactions()
        XCTAssertEqual(facade.finishedTransactions.count, expectedOwner == uid ? 1 : 0)
        XCTAssertEqual(manager.deferredPurchasesMulticast.clearBacklog().count, expectedOwner == uid ? 1 : 0)
        XCTAssertEqual(network.sentRequests.count, 1)
    }

    private func checkDelayedPaymentReplay(_ interruption: ReplayInterruption) async throws {
        let gate = TransactionReportsGate()
        let queue = RequestsStorage(userDefaults: TestDefaults.makeIsolated(), storeKey: "delayed")
        let network = MockNetworkProvider()
        network.responseData = Data("{\"user_id\":\"\(uid)\"}".utf8)
        let access = TransactionAccess(localStorage: localStorage)
        let decoder = ResponseDecoder(decoder: JSONDecoder.qonversionTest)
        let processor = RequestProcessor(
            baseURL: "https://api.qonversion.io/", networkProvider: network, headersBuilder: MockHeadersBuilder(),
            errorHandler: NetworkErrorHandler(criticalErrorCodes: [], decoder: decoder), decoder: decoder,
            retriableRequestKinds: [.createPurchase],
            requestsStorage: queue, rateLimiter: MockRateLimiter(), transportRetryDelayCeiling: 0,
            reportsGate: gate, userIdProvider: config, transactionAccess: access
        )
        let liveService = PurchasesService(requestProcessor: processor, appBundleId: "test")
        manager = makeManager(launchMode: .subscriptionManagement, reportsGate: gate, purchaseService: liveService)
        entitlementsManager.entitlementsResult = ["premium": entitlement(id: "premium")]
        let id = "retry-after-payment"
        facade.unfinishedTransactionsResult = [makeTransaction(id: id)]
        let collector = StreamCollector(manager.deferredPurchases())
        access.throttle(id, userId: uid, since: 0)
        let deadline = Date().addingTimeInterval(0.6)
        queue.append(StoredRequest(url: "https://api.qonversion.io/v4/users/\(uid)/purchases",
            method: "POST", body: Data("{}".utf8), dedupKey: "createPurchase-\(uid)-\(id)",
            trigger: RequestTrigger.purchase.rawValue, attempt: 0, transactionId: id, retry: .init(after: deadline, status: 429)))

        let replay = interruption == .uninterrupted ? processor.processStoredRequests() : nil
        await manager.processUnfinishedTransactions()
        XCTAssertLessThan(Date(), deadline)
        XCTAssertTrue(network.sentRequests.isEmpty)
        let url = try XCTUnwrap(URL(string: "https://api.qonversion.io/v4/users/\(uid)/purchases"))
        switch interruption {
        case .uninterrupted:
            break
        case .revocation:
            facade.unfinishedTransactionsResult = [makeRevokedTransaction(id: id)]
            await manager.processUnfinishedTransactions()
            XCTAssertEqual(facade.finishedTransactions.count, 1)
        case .failedRestore, .anotherRateLimit:
            let status = interruption == .failedRestore ? 400 : 429
            network.response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil))
            network.responseData = Data("{}".utf8)
            if interruption == .failedRestore {
                facade.restoreResult = [makeTransaction(id: id)]
                let result = try await manager.restoreWithResult()
                XCTAssertEqual(result.failures.first?.error.backendStatusCode, 400)
            } else {
                try await requireReplayCompletion(processor.processStoredRequests())
                XCTAssertEqual(queue.fetchRequests().first?.retry?.status, 429)
            }
            XCTAssertTrue(facade.finishedTransactions.isEmpty)
            network.response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
            network.responseData = Data("{\"user_id\":\"\(uid)\"}".utf8)
        }
        if interruption == .anotherRateLimit {
            await waitUntil(timeout: 3) { gate.wasReported(id) }
        } else {
            try await requireReplayCompletion(replay ?? processor.processStoredRequests())
        }
        XCTAssertEqual(network.sentRequests.count, interruption == .failedRestore || interruption == .anotherRateLimit ? 2 : 1)
        XCTAssertTrue(network.sentRequests.allSatisfy { $0.url?.path == url.path })
        XCTAssertTrue(queue.fetchRequests().isEmpty)
        XCTAssertTrue(gate.wasReported(id))
        if interruption == .revocation {
            XCTAssertEqual(facade.finishedTransactions.count, 1)
            XCTAssertTrue(facade.finishedTransactions.allSatisfy { $0.revocationDate != nil })
            let received = await collector.received
            XCTAssertTrue(received.isEmpty)
            return
        }
        await waitUntil(timeout: 0.5) { await !collector.received.isEmpty }
        let received = await collector.received
        XCTAssertEqual(facade.finishedTransactions.map(\.id), [id])
        XCTAssertEqual(received.map(\.transaction.id), [id])
    }

    func testTheSweepFinishesAndSurfacesATransactionTheReplayAlreadyReported() async throws {
        // The offline replay POSTs a queued report but cannot finish a StoreKit
        // transaction or emit a deferred purchase — the sweep completes the
        // outcome without posting the purchase a second time.
        let reportsGate = TransactionReportsGate()
        let claim = try XCTUnwrap(reportsGate.tryTake("replayed-1"))
        reportsGate.markReported(claim)
        manager = makeManager(launchMode: .subscriptionManagement, reportsGate: reportsGate)
        entitlementsManager.entitlementsResult = ["premium": entitlement(id: "premium")]
        facade.unfinishedTransactionsResult = [makeTransaction(id: "replayed-1")]
        let collector = StreamCollector(manager.deferredPurchases())

        await manager.processUnfinishedTransactions()

        await waitUntil { await !collector.received.isEmpty }
        XCTAssertTrue(service.sentTransactions.isEmpty, "the replay already delivered this report")
        XCTAssertEqual(facade.finishedTransactions.map(\.id), ["replayed-1"])
        let received: [Qonversion.DeferredPurchase] = await collector.received
        XCTAssertEqual(received.map(\.transaction.id), ["replayed-1"])
    }

    func testAReportDeliveredAfterAUserSwitchDoesNotKeepTheNewUsersRestoreFromPosting() async {
        // The sweep's POST is still in flight when identify() resolves another
        // uid: the delivery it records belongs to the previous user's session,
        // and the new user's restore still owes the backend this transaction.
        manager = makeManager(launchMode: .analytics)
        facade.unfinishedTransactionsResult = [makeTransaction(id: "t1")]
        var switched = false
        service.onSend = { [weak self] in
            guard let self, !switched else { return }

            switched = true
            self.manager.userDidChange()
            self.config.userId = "QON_switched"
        }

        await manager.processUnfinishedTransactions()

        facade.restoreResult = [makeTransaction(id: "t1")]
        _ = try? await manager.restore()

        XCTAssertEqual(service.sentTransactions.count, 2, "the new user's restore must post the transaction under its own uid")
        XCTAssertEqual(service.sentTransactions.last?.userId, "QON_switched")
    }

    func testAReportDeliveredAfterAUserSwitchDoesNotFlagTheNewUsersHistoryAsSynced() async {
        manager = makeManager(launchMode: .analytics)
        facade.unfinishedTransactionsResult = [makeTransaction(id: "t1")]
        var switched = false
        service.onSend = { [weak self] in
            guard let self, !switched else { return }

            switched = true
            self.manager.userDidChange()
            self.config.userId = "QON_switched"
        }

        await manager.processUnfinishedTransactions()

        facade.historicalDataResult = [makeTransaction(id: "t1")]
        let synced = await manager.syncHistoricalData()

        XCTAssertEqual(service.sentTransactions.count, 2, "the history of the new user must be posted, not skipped as delivered")
        XCTAssertEqual(service.sentTransactions.last?.userId, "QON_switched")
        XCTAssertTrue(synced, "the sync completes only after the report went out under the current uid")
        XCTAssertTrue(localStorage.bool(forKey: "qonversion.keys.historicalDataSynced"))
    }

    func testATransactionSurfacedByTheSweepIsNotEmittedAgainOnTheNextLaunch() async {
        // Analytics mode never finishes anything, so the store re-delivers the
        // same transaction on every cold start.
        manager = makeManager(launchMode: .analytics)
        entitlementsManager.entitlementsResult = ["premium": entitlement(id: "premium")]
        facade.unfinishedTransactionsResult = [makeTransaction(id: "swept-2")]
        let collector = StreamCollector(manager.deferredPurchases())

        await manager.processUnfinishedTransactions()
        await waitUntil { await !collector.received.isEmpty }

        // "Next launch": a fresh manager over the same storage, so only the
        // persisted surfaced-transactions set can stop the second emission.
        let relaunched: PurchasesManager = makeManager(launchMode: .analytics)
        let relaunchedCollector = StreamCollector(relaunched.deferredPurchases())
        relaunched.transactionUpdated(makeTransaction(id: "swept-2"))
        await waitUntil { self.service.sentTransactions.count >= 2 }

        // A transaction the listener DOES surface, delivered afterwards: its
        // emission is the marker that the previous one produced none.
        relaunched.transactionUpdated(makeTransaction(id: "fresh-2", productId: "com.app.lite"))
        await waitUntil { await !relaunchedCollector.received.isEmpty }

        let receivedAfterRelaunch: [Qonversion.DeferredPurchase] = await relaunchedCollector.received
        XCTAssertEqual(receivedAfterRelaunch.map(\.transaction.id), ["fresh-2"],
                       "a purchase the sweep already surfaced must not come back on the next launch")
    }

    func testTheListenerWinningTheGateKeepsTheSweepFromRepeatingTheOutcome() async {
        manager = makeManager(launchMode: .subscriptionManagement)
        entitlementsManager.entitlementsResult = ["premium": entitlement(id: "premium")]
        let transaction: Qonversion.Transaction = makeTransaction(id: "race-1")
        facade.unfinishedTransactionsResult = [transaction]
        let collector = StreamCollector(manager.deferredPurchases())

        manager.transactionUpdated(transaction)
        await waitUntil { self.service.sentTransactions.count >= 1 }

        await manager.processUnfinishedTransactions()
        await waitUntil { await !collector.received.isEmpty }

        let received: [Qonversion.DeferredPurchase] = await collector.received
        XCTAssertEqual(received.map(\.transaction.id), ["race-1"])
        XCTAssertEqual(service.sentTransactions.map(\.transaction.id), ["race-1"])
        XCTAssertEqual(facade.finishedTransactions.map(\.id), ["race-1"])
    }

    func testTheSweepAndTheListenerRacingOneTransactionProduceOneOutcome() async {
        // The sweep is already inside its report when the listener picks the
        // same transaction up: exactly one report, one finish, one emission.
        manager = makeManager(launchMode: .subscriptionManagement)
        entitlementsManager.entitlementsResult = ["premium": entitlement(id: "premium")]
        let transaction: Qonversion.Transaction = makeTransaction(id: "race-2")
        facade.unfinishedTransactionsResult = [transaction]
        let collector = StreamCollector(manager.deferredPurchases())
        let sweepIsReporting = PurchasesAsyncGate()
        let listenerHasArrived = PurchasesAsyncGate()
        service.onSend = {
            await sweepIsReporting.open()
            await listenerHasArrived.wait()
        }

        let sweep = Task { await self.manager.processUnfinishedTransactions() }
        await sweepIsReporting.wait()
        manager.transactionUpdated(transaction)
        await listenerHasArrived.open()
        await sweep.value

        await waitUntil { await !collector.received.isEmpty }
        // The listener may still be running: a transaction it does surface,
        // delivered now, marks the point where its earlier task is done.
        service.onSend = nil
        manager.transactionUpdated(makeTransaction(id: "marker-2", productId: "com.app.lite"))
        await waitUntil { await collector.received.count >= 2 }

        let received: [Qonversion.DeferredPurchase] = await collector.received
        XCTAssertEqual(received.map(\.transaction.id), ["race-2", "marker-2"])
        XCTAssertEqual(service.sentTransactions.map(\.transaction.id), ["race-2", "marker-2"])
        XCTAssertEqual(facade.finishedTransactions.map(\.id), ["race-2", "marker-2"])
    }
}

/// Collects everything a stream emits.
private actor StreamCollector<Element> {

    private(set) var received: [Element] = []
    private var task: Task<Void, Never>?

    init(_ stream: AsyncStream<Element>) {
        Task { await start(stream) }
    }

    private func start(_ stream: AsyncStream<Element>) {
        task = Task {
            for await element in stream {
                append(element)
            }
        }
    }

    private func append(_ element: Element) {
        received.append(element)
    }
}

/// A reusable async gate: wait() suspends until open() is called.
private actor PurchasesGateStorage {
    var isOpen = false
    var waiters: [CheckedContinuation<Void, Never>] = []

    func open() {
        isOpen = true
        waiters.forEach { $0.resume() }
        waiters.removeAll()
    }

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }
}

private final class PurchasesAsyncGate: @unchecked Sendable {
    private let storage = PurchasesGateStorage()
    func open() async { await storage.open() }
    func wait() async { await storage.wait() }
}

extension PurchasesManagerTests {

    func testHistoryPreservesOfflineOwnershipButCannotTransferOrUnblock() async {
        let access = TransactionAccess(localStorage: localStorage)
        access.confirm("foreign", ownerId: "other")
        access.throttle("limited", userId: uid, since: 0)
        facade.historicalDataResult = ["paid", "foreign", "limited"].map { makeTransaction(id: $0, productId: $0) }
        _ = await manager.syncHistoricalData()
        access.userDidChange()
        let state = access.snapshot()
        XCTAssertTrue(state.allows(makeTransaction(id: "paid"), userId: uid))
        XCTAssertFalse(state.allows(makeTransaction(id: "paid"), userId: "other"))
        XCTAssertEqual(state.owners["foreign"], "other")
        XCTAssertFalse(state.allows(makeTransaction(id: "limited"), userId: uid))
        XCTAssertEqual(state.revision("paid"), 0)
    }

    func testLateHistorySuccessCannotUndoPaymentRefusal() async throws {
        manager = makeManager(launchMode: .subscriptionManagement)
        let transaction = makeTransaction(id: "late")
        facade.historicalDataResult = [transaction]
        facade.unfinishedTransactionsResult = [transaction]
        let gate = PurchasesAsyncGate()
        service.onSend = { [weak service] in
            if service?.sentTriggers.last == .syncHistoricalData { await gate.wait() }
        }
        let history = Task { await self.manager.syncHistoricalData() }
        await waitUntil { self.service.sentTriggers == [.syncHistoricalData] }
        service.error = blockedError("restore_required")
        await manager.processUnfinishedTransactions()
        let journal = TransactionAccess(localStorage: localStorage)
        XCTAssertTrue(journal.snapshot().blocksReport("late", userId: uid))
        service.error = nil
        await gate.open()
        _ = await history.value
        XCTAssertTrue(journal.snapshot().blocksReport("late", userId: uid), "history removed block")
    }

    func testEarlierHistorySuccessCannotSuppressAPaymentRefusalInFlight() async {
        manager = makeManager(launchMode: .subscriptionManagement)
        let transaction = makeTransaction(id: "late-refusal")
        facade.historicalDataResult = [transaction]
        facade.unfinishedTransactionsResult = [transaction]
        let gate = PurchasesAsyncGate()
        service.onSend = { [weak service] in
            if service?.sentTriggers.last == .initialization { await gate.wait() }
        }
        let payment = Task { await self.manager.processUnfinishedTransactions() }
        await waitUntil { self.service.sentTriggers == [.initialization] }
        _ = await manager.syncHistoricalData()
        service.error = blockedError("restore_required")
        await gate.open()
        await payment.value
        let journal = TransactionAccess(localStorage: localStorage)
        XCTAssertTrue(journal.snapshot().blocksReport("late-refusal", userId: uid))
        XCTAssertTrue(facade.finishedTransactions.isEmpty)
    }

    func testTerminalRefusalDoesNotAttributeTheNextPurchaseOfTheSameProduct() async throws {
        facade.purchaseResult = makeTransaction(id: "t1")
        service.error = blockedError("invalid_transaction")
        _ = try? await manager.purchase(makeProduct(), options: Qonversion.PurchaseOptions(contextKeys: ["main"]))
        service.error = nil
        manager.transactionUpdated(makeTransaction(id: "t2"))
        await waitUntil { self.service.sentTransactions.count >= 2 }
        XCTAssertNil(service.sentTransactions.last?.options ?? nil)
    }

    func testThrottledPurchaseCannotGrantAccessOfflineUntilConfirmed() async throws {
        let backend = MockEntitlementsService()
        let products = MockProductsManager()
        var product = makeProduct()
        product.subscription = Qonversion.Product.SubscriptionInfo(subscriptionGroupId: "g", subscriptionPeriod: Qonversion.Product.SubscriptionPeriod(unit: .month, value: 1))
        products.cachedProductsResult = [product]
        products.cachedMapping = ["pro": ["premium"]]
        let real = EntitlementsManager(entitlementsService: backend, storeKitFacade: facade, productsDataSource: products,
            userManager: userManager, userIdProvider: config, localStorage: localStorage,
            cacheLifetime: Qonversion.EntitlementsCacheLifetime.month.seconds, logger: LoggerWrapper())
        manager = makeManager(launchMode: .subscriptionManagement, entitlements: real)
        let tx = makeTransaction(id: "t1", purchaseDate: Date().addingTimeInterval(-30))
        facade.purchaseResult = tx
        service.error = QonversionError(type: .rateLimitExceeded, additionalInfo: [ErrorConstants.statusCodeKey.rawValue: 429])
        do {
            _ = try await manager.purchase(product)
            XCTFail("A throttled report must not grant a purchase")
        } catch {
            XCTAssertEqual(error.backendStatusCode, 429)
        }
        XCTAssertTrue(facade.finishedTransactions.isEmpty)
        facade.currentEntitlementsResult = [tx]
        backend.error = QonversionError(type: .entitlementsLoadingFailed, error: URLError(.notConnectedToInternet))
        let current = try? await real.entitlements()
        XCTAssertNotEqual(current?["premium"]?.active, true)

        service.error = nil
        facade.unfinishedTransactionsResult = [tx]
        await manager.processUnfinishedTransactions()
        let confirmed = try await real.entitlements()
        XCTAssertEqual(confirmed["premium"]?.active, true)
        XCTAssertEqual(facade.finishedTransactions.count, 1)
    }

    func testCancelingAnotherAttemptKeepsThePendingPurchaseContext() async {
        facade.purchaseError = QonversionError(type: .purchasePending)
        _ = try? await manager.purchase(makeProduct(), options: Qonversion.PurchaseOptions(contextKeys: ["main"], screenUid: "scr_1"))
        facade.purchaseError = QonversionError(type: .purchaseCanceled)
        _ = try? await manager.purchase(makeProduct())
        manager.transactionUpdated(makeTransaction(id: "t1"))
        await waitUntil { self.service.sentTransactions.count >= 1 }
        XCTAssertEqual(service.sentTransactions.last?.options?.contextKeys, ["main"])
    }

    func testHandedTransactionsInvalidateTheFreshEntitlementsCache() async throws {
        let backend = MockEntitlementsService()
        let real = makeRestoreEntitlements(backend)
        manager = makeManager(launchMode: .analytics, entitlements: real)
        backend.entitlementsResult = []
        _ = try await real.entitlements()
        let success = await manager.handle(transactions: [makeTransaction(id: "tx")])
        XCTAssertTrue(success)
        backend.entitlementsResult = [entitlement(id: "premium")]
        let current = try await real.entitlements()
        XCTAssertEqual(current["premium"]?.active, true)
    }
}

extension PurchasesManagerTests {
    func testRefusedApprovalDoesNotAttributeAnotherTransactionOfTheSameProduct() async throws {
        facade.purchaseError = QonversionError(type: .purchasePending)
        let options = Qonversion.PurchaseOptions(contextKeys: ["paywall"], screenUid: "screen")
        _ = try? await manager.purchase(makeProduct(), options: options)

        service.error = blockedError("restore_required")
        let approved = makeTransaction(id: "approved")
        facade.unfinishedTransactionsResult = [approved]
        await manager.processUnfinishedTransactions()
        XCTAssertEqual(service.sentTransactions.first?.options?.screenUid, "screen")
        let storage = PurchaseAssociationsStorage(localStorage: localStorage)
        XCTAssertNil(storage.associations(for: approved))

        service.error = nil
        facade.unfinishedTransactionsResult = [makeTransaction(id: "other")]
        await manager.processUnfinishedTransactions()
        XCTAssertEqual(service.sentTransactions.last?.transaction.id, "other")
        XCTAssertNil(service.sentTransactions.last?.options)
    }

    func testFailedReportKeepsContextForItsOwnTransactionUntilTerminalRefusal() async {
        let payment = makeTransaction(id: "payment")
        facade.purchaseResult = payment
        service.error = QonversionError(type: .internal, additionalInfo: [ErrorConstants.statusCodeKey.rawValue: 503])
        _ = try? await manager.purchase(makeProduct(), options: Qonversion.PurchaseOptions(contextKeys: ["main"]))

        manager = makeManager(launchMode: .subscriptionManagement)
        service.error = nil
        facade.unfinishedTransactionsResult = [makeTransaction(id: "unrelated")]
        await manager.processUnfinishedTransactions()
        XCTAssertEqual(service.sentTransactions.last?.transaction.id, "unrelated")
        XCTAssertNil(service.sentTransactions.last?.options)

        service.error = blockedError("invalid_transaction")
        facade.unfinishedTransactionsResult = [payment]
        await manager.processUnfinishedTransactions()
        XCTAssertEqual(service.sentTransactions.last?.transaction.id, "payment")
        XCTAssertEqual(service.sentTransactions.last?.options?.contextKeys, ["main"])
        XCTAssertNil(PurchaseAssociationsStorage(localStorage: localStorage).associations(for: payment))
    }

    func testTerminalReplayForPreviousBuyerClearsOnlyItsOwnContext() async throws {
        let payment = makeTransaction(id: "payment")
        facade.purchaseResult = payment
        service.error = QonversionError(type: .internal)
        _ = try? await manager.purchase(makeProduct(), options: Qonversion.PurchaseOptions(screenUid: "old"))
        let storage = PurchaseAssociationsStorage(localStorage: localStorage)
        XCTAssertEqual(storage.associations(for: payment)?.screenUid, "old")

        config.userId = "new-buyer"
        manager.userDidChange()
        facade.purchaseError = QonversionError(type: .purchasePending)
        _ = try? await manager.purchase(makeProduct(), options: Qonversion.PurchaseOptions(screenUid: "new"))

        let url = "https://api.qonversion.io/v4/users/\(uid)/purchases"
        let network = MockNetworkProvider()
        network.response = try XCTUnwrap(HTTPURLResponse(url: XCTUnwrap(URL(string: url)), statusCode: 422, httpVersion: nil, headerFields: nil))
        let errors = MockNetworkErrorHandler()
        errors.errorToReturn = QonversionError(type: .unknown, additionalInfo: [ErrorConstants.statusCodeKey.rawValue: 422], apiCode: "invalid_transaction")
        let queue = MockRequestsStorage()
        queue.append(StoredRequest(url: url, method: "POST", body: Data(), dedupKey: nil, transactionId: payment.id))
        let processor = RequestProcessor(
            baseURL: "https://api.qonversion.io/", networkProvider: network, headersBuilder: MockHeadersBuilder(),
            errorHandler: errors, decoder: MockResponseDecoder(), retriableRequestKinds: [.createPurchase],
            requestsStorage: queue, rateLimiter: MockRateLimiter(), userIdProvider: config,
            transactionAccess: TransactionAccess(localStorage: localStorage)
        )
        try await requireReplayCompletion(processor.processStoredRequests())
        XCTAssertEqual(network.sentRequests.count, 1)
        XCTAssertTrue(queue.fetchRequests().isEmpty)
        XCTAssertEqual(storage.associations(for: makeTransaction(id: "new-payment"))?.screenUid, "new")
        XCTAssertNil(storage.associations(for: payment))
    }
}

extension PurchasesManagerTests {
    private func startPendingPaywallPurchase() async {
        facade.purchaseError = QonversionError(type: .purchasePending)
        _ = try? await manager.purchase(makeProduct(), options: Qonversion.PurchaseOptions(screenUid: "pending"))
        facade.purchaseError = nil
    }

    func testHistoryRefusalRetiresMatchingPendingContext() async {
        await startPendingPaywallPurchase()
        let approval = makeTransaction(id: "approval", purchaseDate: Date().addingTimeInterval(1))
        facade.historicalDataResult = [approval]
        service.error = blockedError("restore_required")
        _ = await manager.syncHistoricalData()
        service.error = nil
        facade.unfinishedTransactionsResult = [makeTransaction(id: "unrelated")]
        await manager.processUnfinishedTransactions()
        XCTAssertEqual(service.sentTransactions.map { $0.transaction.id }, ["approval", "unrelated"])
        XCTAssertNil(service.sentTransactions.last?.options)
    }

    func testReplayedRefusalRetiresPendingContextOnObservation() async throws {
        await startPendingPaywallPurchase()
        let approval = makeTransaction(id: "approval", purchaseDate: Date().addingTimeInterval(1))
        try TransactionAccess(localStorage: localStorage).recordReplay("approval", reportedBy: uid, result: .blocked(since: 0))
        facade.unfinishedTransactionsResult = [approval, makeTransaction(id: "other")]
        await manager.processUnfinishedTransactions()
        XCTAssertEqual(service.sentTransactions.map { $0.transaction.id }, ["other"])
        XCTAssertNil(service.sentTransactions.last?.options)
    }

    func testHostHandoffBindsPendingContextBeforeTheListenerSeesTheApproval() async {
        await startPendingPaywallPurchase()
        let approval = makeTransaction(id: "approval")
        let accepted = await manager.handle(transactions: [approval])
        XCTAssertTrue(accepted)
        XCTAssertEqual(service.sentTransactions.first?.options?.screenUid, "pending")

        facade.unfinishedTransactionsResult = [approval, makeTransaction(id: "unrelated")]
        await manager.processUnfinishedTransactions()
        XCTAssertEqual(service.sentTransactions.map { $0.transaction.id }, ["approval", "unrelated"])
        XCTAssertNil(service.sentTransactions.last?.options)
    }

    func testTerminalHostRefusalRetiresPendingContextWithoutObservation() async {
        await startPendingPaywallPurchase()
        service.error = blockedError("restore_required")
        let accepted = await manager.handle(transactions: [makeTransaction(id: "refused")])
        XCTAssertFalse(accepted)
        XCTAssertEqual(service.sentTransactions.first?.options?.screenUid, "pending")
        service.error = nil
        facade.unfinishedTransactionsResult = [makeTransaction(id: "unrelated")]
        await manager.processUnfinishedTransactions()
        XCTAssertEqual(service.sentTransactions.last?.transaction.id, "unrelated")
        XCTAssertNil(service.sentTransactions.last?.options)
    }

    func testObservationOfAnAlreadyReportedPurchasePreservesANewerPendingContext() async throws {
        let gate = TransactionReportsGate()
        manager = makeManager(reportsGate: gate)
        gate.markReported(try XCTUnwrap(gate.tryTake("old")))
        await startPendingPaywallPurchase()
        facade.unfinishedTransactionsResult = [makeTransaction(id: "old"), makeTransaction(id: "approval")]
        await manager.processUnfinishedTransactions()
        XCTAssertEqual(service.sentTransactions.map { $0.transaction.id }, ["approval"])
        XCTAssertEqual(service.sentTransactions.first?.options?.screenUid, "pending")
    }

    func testUntaggedDirectRetryDoesNotConsumeAnotherPendingPurchaseContext() async {
        await startPendingPaywallPurchase()
        let untagged = makeTransaction(id: "untagged")
        facade.purchaseResult = untagged
        service.error = QonversionError(type: .internal, additionalInfo: [ErrorConstants.statusCodeKey.rawValue: 503])
        _ = try? await manager.purchase(makeProduct())
        service.error = nil
        manager = makeManager(launchMode: .subscriptionManagement)
        facade.unfinishedTransactionsResult = [untagged, makeTransaction(id: "approval")]
        await manager.processUnfinishedTransactions()
        XCTAssertEqual(service.sentTransactions.map { $0.transaction.id }, ["untagged", "untagged", "approval"])
        XCTAssertNil(service.sentTransactions.dropFirst().first?.options)
        XCTAssertEqual(service.sentTransactions.last?.options?.screenUid, "pending")
    }

    func testRestoreAndObservationOfOlderPurchaseKeepThePendingApproval() async throws {
        await startPendingPaywallPurchase()
        let previous = makeTransaction(id: "old", purchaseDate: Date(timeIntervalSince1970: 1))
        facade.restoreResult = [previous]
        _ = try await manager.restore()
        XCTAssertNil(service.sentTransactions.first?.options)
        facade.unfinishedTransactionsResult = [previous, makeTransaction(id: "approval", purchaseDate: Date())]
        await manager.processUnfinishedTransactions()
        XCTAssertEqual(service.sentTransactions.last?.transaction.id, "approval")
        XCTAssertEqual(service.sentTransactions.last?.options?.screenUid, "pending")
    }

    func testRestoreOfRecentApprovalSettlesItsContextBeforeObservation() async throws {
        await startPendingPaywallPurchase()
        facade.restoreResult = [makeTransaction(id: "approval", purchaseDate: Date())]
        _ = try await manager.restore()
        XCTAssertEqual(service.sentTransactions.first?.options?.screenUid, "pending")
        facade.unfinishedTransactionsResult = [makeTransaction(id: "other")]
        await manager.processUnfinishedTransactions()
        XCTAssertEqual(service.sentTransactions.last?.transaction.id, "other")
        XCTAssertNil(service.sentTransactions.last?.options)
    }
}

extension PurchasesManagerTests {
    func testReplayedUntaggedPaymentStillCannotConsumeThePendingContext() async throws {
        await startPendingPaywallPurchase()
        let untagged = makeTransaction(id: "untagged")
        facade.purchaseResult = untagged
        service.error = QonversionError(type: .internal)
        _ = try? await manager.purchase(makeProduct())

        let gate = TransactionReportsGate()
        manager = makeManager(reportsGate: gate)
        let replay = try XCTUnwrap(gate.tryTakeForReplay("untagged", in: gate.currentSession))
        PurchaseAssociationsStorage(localStorage: localStorage).remove(transactionId: untagged.id)
        await gate.completeReplay(replay, userId: uid, result: .accepted(ownerId: uid))
        service.error = nil
        facade.unfinishedTransactionsResult = [untagged, makeTransaction(id: "approval")]
        await manager.processUnfinishedTransactions()
        XCTAssertEqual(service.sentTransactions.last?.transaction.id, "approval")
        XCTAssertEqual(service.sentTransactions.last?.options?.screenUid, "pending")
    }
}

extension PurchasesManagerTests {
    func testRedeliveredDirectPurchaseCannotConsumeAnEarlierPendingContext() async throws {
        for tagged in [false, true] {
            await startPendingPaywallPurchase()
            let unrelated = makeTransaction(id: "direct-\(tagged)", purchaseDate: Date())
            facade.purchaseResult = unrelated
            let options = tagged ? Qonversion.PurchaseOptions(screenUid: "direct") : nil
            _ = try await manager.purchase(makeProduct(), options: options)
            XCTAssertTrue(facade.finishedTransactions.isEmpty)
            manager = makeManager(launchMode: .analytics)
            facade.unfinishedTransactionsResult = [unrelated, makeTransaction(id: "approval-\(tagged)", purchaseDate: Date())]
            await manager.processUnfinishedTransactions()
            let sweep = service.sentTransactions.suffix(2)
            XCTAssertEqual(sweep.map(\.transaction.id), [unrelated.id, "approval-\(tagged)"])
            XCTAssertNil(sweep.first?.options)
            XCTAssertEqual(sweep.last?.options?.screenUid, "pending")
        }
    }
}

extension PurchasesManagerTests {
    func testLiveApprovalToleratesClockSkewButRestoreAndSweepUseExactDates() async throws {
        await startPendingPaywallPurchase()
        let recent = makeTransaction(id: "approval", purchaseDate: Date().addingTimeInterval(-15))
        facade.restoreResult = [makeTransaction(id: "restore", purchaseDate: recent.purchaseDate)]
        _ = try await manager.restore()
        facade.unfinishedTransactionsResult = [makeTransaction(id: "older", purchaseDate: recent.purchaseDate)]
        await manager.processUnfinishedTransactions()
        let sent = XCTestExpectation(description: "Live StoreKit approval")
        service.onSend = { sent.fulfill() }
        manager.transactionUpdated(recent)
        try await requireCheckpoint(sent)
        XCTAssertEqual(service.sentTransactions.map { $0.options?.screenUid }, [nil, nil, "pending"])
    }

    func testConfirmedTransactionCannotConsumeContextInsideClockTolerance() async throws {
        manager = makeManager(launchMode: .analytics)
        let earlier = makeTransaction(id: "earlier", purchaseDate: Date().addingTimeInterval(-10))
        _ = await manager.handle(transactions: [earlier])
        XCTAssertTrue(TransactionAccess(localStorage: localStorage).snapshot().isConfirmed("earlier", userId: uid))
        await startPendingPaywallPurchase()
        manager = makeManager(launchMode: .analytics)
        let retry = XCTestExpectation(description: "Retry from StoreKit")
        service.onSend = { retry.fulfill() }
        manager.transactionUpdated(earlier)
        try await requireCheckpoint(retry)
        XCTAssertNil(service.sentTransactions.last?.options)
    }

    func testOlderReplayCannotDisplacePaymentAcknowledgedAfterSwitch() async throws {
        manager = makeManager(launchMode: .subscriptionManagement)
        let paid = Qonversion.Transaction(id: "paid", originalId: "O", productId: "pro", storeProductType: .autoRenewable,
                                          purchaseDate: Date(timeIntervalSince1970: 20), jws: "proof")
        facade.unfinishedTransactionsResult = [paid]
        service.reportedOwnerUserId = uid
        service.onSend = { [weak self] in
            self?.config.userId = "QON_new"
            self?.manager.userDidChange()
        }
        let journal = TransactionAccess(localStorage: localStorage)
        journal.userDidChange()
        await manager.processUnfinishedTransactions()
        let access = TransactionAccess(localStorage: localStorage)
        let next = Qonversion.Transaction(id: "next", originalId: "O", productId: "pro", storeProductType: .autoRenewable)
        XCTAssertTrue(access.snapshot().allows(next, userId: uid))
        try access.recordReplay("older", reportedBy: uid, result: .accepted(ownerId: uid), paymentOriginalId: "O",
                                purchaseDate: Date(timeIntervalSince1970: 10))
        access.reject("older")
        XCTAssertTrue(access.snapshot().allows(next, userId: uid))
        XCTAssertFalse(access.snapshot().allows(next, userId: "QON_new"))
    }

    func testEarlierUntaggedRetryCannotConsumeContextInsideClockTolerance() async throws {
        let earlier = makeTransaction(id: "earlier", purchaseDate: Date().addingTimeInterval(-10))
        facade.purchaseResult = earlier
        service.error = QonversionError(type: .internal, additionalInfo: [ErrorConstants.statusCodeKey.rawValue: 503])
        _ = try? await manager.purchase(makeProduct(), options: nil)
        service.error = nil
        await startPendingPaywallPurchase()
        manager = makeManager(launchMode: .subscriptionManagement)
        let retry = XCTestExpectation(description: "Retry from StoreKit")
        service.onSend = { retry.fulfill() }
        manager.transactionUpdated(earlier)
        try await requireCheckpoint(retry)
        XCTAssertNil(service.sentTransactions.last?.options)
        XCTAssertEqual(PurchaseAssociationsStorage(localStorage: localStorage)
            .associations(for: makeTransaction(id: "approval", purchaseDate: Date()))?.screenUid, "pending")
    }
}

extension PurchasesManagerTests {
    func testOlderHistoryAndRestoreReportsDoNotEvictTheLatestSubscription() async throws {
        for restore in [false, true] {
            localStorage = MockLocalStorage()
            manager = makeManager(launchMode: .subscriptionManagement)
            let active = Qonversion.Transaction(id: "active", originalId: "O", productId: "pro", storeProductType: .autoRenewable,
                                               purchaseDate: Date(), jws: "proof")
            let reports = (1...1000).map {
                makeTransaction(id: String($0), productId: "coins", purchaseDate: Date(timeIntervalSince1970: Double($0)))
            } + [active]
            if restore {
                facade.restoreResult = reports
                _ = try await manager.restore()
            } else {
                facade.historicalDataResult = reports
                _ = await manager.syncHistoricalData()
            }
            let journal = TransactionAccess(localStorage: localStorage).snapshot()
            XCTAssertEqual(journal.recent.count, 1000)
            XCTAssertTrue(journal.allows(active, userId: uid))
            XCTAssertFalse(journal.allows(active, userId: "other"))
            XCTAssertEqual(journal.revision("active") > 0, restore)
            let next = Qonversion.Transaction(id: "new", originalId: "O", storeProductType: .autoRenewable)
            XCTAssertEqual(journal.allows(next, userId: uid), restore, "History must not confirm a renewal chain")
        }
    }
}
