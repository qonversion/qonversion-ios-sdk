//
//  PurchasesManager.swift
//  Qonversion
//

import Foundation
import StoreKit

fileprivate enum Constants: String {
    case historicalDataSyncedKey = "qonversion.keys.historicalDataSynced"
    // The transactions the host has already been told about, persisted:
    // StoreKit re-delivers every unfinished transaction on each cold start.
    case surfacedTransactionsKey = "qonversion.keys.surfacedTransactions"
    // A revocation carries the id of the purchase it undoes, which that set
    // already holds; this prefix gives it a namespace of its own.
    case revokedTransactionPrefix = "revoked:"
    // The transactions the backend refused for good, persisted: the store
    // re-delivers them forever, and every re-report gets the same refusal.
    case rejectedTransactionsKey = "qonversion.keys.rejectedTransactions"
}

fileprivate enum IntConstants {
    /// Bounds the surfaced-transactions set; the oldest ids are dropped first.
    static let maxSurfacedTransactions = 200
    /// Bounds the rejected-transactions set; the oldest ids are dropped first.
    static let maxRejectedTransactions = 200
}

// @unchecked: mutable state lives in the actor gate and lock-guarded storages.
final class PurchasesManager: PurchasesManagerInterface, @unchecked Sendable {

    private let purchasesService: PurchasesServiceInterface
    private let storeKitFacade: StoreKitFacadeInterface
    private let userManager: UserManagerInterface
    private let entitlementsManager: EntitlementsManagerInterface
    private let userIdProvider: UserIdProvider
    private let launchModeProvider: LaunchModeProvider
    private let purchaseAssociationsStorage: PurchaseAssociationsStorage
    private let localStorage: LocalStorageInterface
    private let logger: LoggerWrapper

    // Joined by concurrent restore() calls; guarded by restoreTaskLock.
    private let restoreTaskLock = NSLock()
    private var restoreGeneration = 0

    struct RestoreOutcome: Sendable {
        let result: Qonversion.RestoreResult
        let legacyError: QonversionError?
        let pendingRead: UserIdentitySnapshot?

        init(_ entitlements: [String: Qonversion.Entitlement],
             failures: [Qonversion.RestoreFailure] = [], legacyError: QonversionError? = nil,
             pendingRead: UserIdentitySnapshot? = nil) {
            result = .init(entitlements: entitlements, failures: failures)
            self.legacyError = legacyError
            self.pendingRead = pendingRead
        }
    }

    private var restoreTask: Task<RestoreOutcome, Error>?

    // Concurrent syncHistoricalData() calls must join one store read and one
    // set of backend reports.
    private let historicalSyncTaskLock = NSLock()
    private var historicalSyncTask: Task<Bool, Never>?
    private var historicalSyncGeneration = 0
    // UserManager notifies synchronous observers in the task committing the
    // owner switch. An independent identify/logout runs outside this scope.
    private enum OwnerSwitchSource: Sendable { case restore, history }
    @TaskLocal private static var ownerSwitch: (source: OwnerSwitchSource, manager: ObjectIdentifier, generation: Int, owner: String?)?

    // Products with a payment sheet in flight; a second purchase of the same
    // product must not present a second sheet. Helpers stay sync: NSLock must
    // not be held across a suspension point.
    private let purchasingLock = NSLock()
    private var purchasingStoreIds: Set<String> = []

    private func beginPurchasing(_ storeId: String) -> Bool {
        purchasingLock.lock()
        defer { purchasingLock.unlock() }
        guard !purchasingStoreIds.contains(storeId) else { return false }
        purchasingStoreIds.insert(storeId)
        return true
    }

    private func endPurchasing(_ storeId: String) {
        purchasingLock.lock()
        defer { purchasingLock.unlock() }
        purchasingStoreIds.remove(storeId)
    }

    private func isPurchasing(_ storeId: String) -> Bool {
        purchasingLock.lock()
        defer { purchasingLock.unlock() }
        return purchasingStoreIds.contains(storeId)
    }

    private let reportsGate: TransactionReportsGate

    // Guards the surfaced bookkeeping below.
    private let surfacedLock = NSLock()

    // Emitted for the host in this launch but not heard by it yet: the claim
    // keeps a second path from emitting the same transaction, the persisted
    // record is what survives a relaunch.
    private var claimedTransactions: Set<String> = []

    /// Ids the store still holds unfinished, refreshed by every launch sweep.
    /// They are exactly the deliveries that come back, so the surfaced set may
    /// not evict them to stay within its size bound.
    private var protectedTransactionIds: Set<String> = []

    private func protectUnfinished(_ transactionIds: [String]) {
        surfacedLock.lock()
        defer { surfacedLock.unlock() }

        protectedTransactionIds = Set(transactionIds)
    }

    /// Caller holds `surfacedLock`.
    private func isProtected(_ key: String) -> Bool {
        let prefix: String = Constants.revokedTransactionPrefix.rawValue
        let transactionId: String = key.hasPrefix(prefix) ? String(key.dropFirst(prefix.count)) : key

        return protectedTransactionIds.contains(transactionId)
    }

    /// Trims the surfaced set back to its bound by dropping the OLDEST ids the
    /// store can no longer re-deliver. An id it still holds unfinished survives
    /// even over the bound: in Analytics mode nothing is ever finished, so
    /// forgetting one repeats that purchase to the host on every launch from
    /// then on. Caller holds `surfacedLock`.
    private func withinBound(_ surfaced: [String]) -> [String] {
        var excess: Int = surfaced.count - IntConstants.maxSurfacedTransactions
        guard excess > 0 else { return surfaced }

        var result: [String] = []
        result.reserveCapacity(surfaced.count)
        for key in surfaced {
            if excess > 0, !isProtected(key) {
                excess -= 1
                continue
            }
            result.append(key)
        }

        return result
    }

    /// True when the host has not heard about this transaction yet — and
    /// claims it for this launch.
    private func claimForHost(_ transactionId: String) -> Bool {
        surfacedLock.lock()
        defer { surfacedLock.unlock() }

        let surfaced: [String] = storedSurfacedTransactions()
        guard !claimedTransactions.contains(transactionId), !surfaced.contains(transactionId) else { return false }

        claimedTransactions.insert(transactionId)

        return true
    }

    /// Records that the host actually received this transaction. Persisted:
    /// StoreKit re-delivers unfinished transactions on every launch, and
    /// Analytics mode never finishes any. Recording it only after the delivery
    /// is what brings an event nobody received back on the next launch.
    private func markHeardByHost(_ transactionId: String) {
        surfacedLock.lock()
        defer { surfacedLock.unlock() }

        claimedTransactions.insert(transactionId)
        var surfaced: [String] = storedSurfacedTransactions()
        guard !surfaced.contains(transactionId) else { return }

        surfaced.append(transactionId)
        try? localStorage.set(withinBound(surfaced), forKey: Constants.surfacedTransactionsKey.rawValue)
    }

    private func storedSurfacedTransactions() -> [String] {
        return (try? localStorage.object(forKey: Constants.surfacedTransactionsKey.rawValue, dataType: [String].self)) ?? []
    }

    /// Ids the SDK itself finished in this launch. The store re-delivers
    /// neither through the sweep nor through the updates listener, so nothing
    /// can produce their deliveries a second time.
    private var sdkFinishedTransactions: Set<String> = []

    private func recordSDKFinished(_ transactionId: String) {
        surfacedLock.lock()
        defer { surfacedLock.unlock() }

        sdkFinishedTransactions.insert(transactionId)
    }

    private func isFinishedBySDK(_ transactionId: String) -> Bool {
        surfacedLock.lock()
        defer { surfacedLock.unlock() }

        return sdkFinishedTransactions.contains(transactionId)
    }

    // Guards the rejected bookkeeping below.
    private let rejectedLock = NSLock()

    /// True when the backend refused this transaction in a way no repetition
    /// can change — a 4xx that is neither throttling nor a timeout.
    private func isRejectedTransaction(_ transactionId: String) -> Bool {
        rejectedLock.lock()
        defer { rejectedLock.unlock() }

        return storedRejectedTransactions().contains(transactionId)
    }

    private var transactionAccess: TransactionAccess {
        TransactionAccess(localStorage: localStorage)
    }

    @discardableResult
    private func recordTransactionOwner(_ transaction: Qonversion.Transaction, ownerId: String, reportedBy userId: String,
                                        in session: Int, restoredOriginalId: String? = nil) throws -> Bool {
        guard let transactionId = transaction.id else { return false }
        rejectedLock.lock()
        defer { rejectedLock.unlock() }
        guard userId == userIdProvider.getUserId(), session == reportsGate.currentSession else { return false }

        let owner = ownerId.isEmpty ? userId : ownerId
        guard transactionAccess.confirm(transactionId, ownerId: owner, restoredOriginalId: restoredOriginalId,
                                        transaction: transaction, paymentOriginalId: owner == userId ? transaction.paymentChain : nil) else {
            throw QonversionError(type: .storageSerializationFailed)
        }
        clearSessionRejection(transactionId)
        return true
    }

    // Caller holds rejectedLock.
    private func clearSessionRejection(_ transactionId: String) {
        let rejected = storedRejectedTransactions()
        if rejected.contains(transactionId) {
            try? localStorage.set(rejected.filter { $0 != transactionId }, forKey: Constants.rejectedTransactionsKey.rawValue)
        }
    }

    @discardableResult
    private func recordRejectedTransaction(_ transactionId: String, userId: String, in session: Int, since revision: Int) -> Bool {
        rejectedLock.lock()
        defer { rejectedLock.unlock() }

        guard userId == userIdProvider.getUserId(), session == reportsGate.currentSession else { return false }
        // A refusal cannot revoke another owner or supersede a newer acknowledgement.
        guard transactionAccess.reject(transactionId, reportedBy: userId, since: revision)
                || transactionAccess.snapshot().denials.contains(transactionId) else { return true }
        var rejected: [String] = storedRejectedTransactions()
        guard !rejected.contains(transactionId) else { return true }

        rejected.append(transactionId)
        let excess: Int = rejected.count - IntConstants.maxRejectedTransactions
        if excess > 0 {
            rejected.removeFirst(excess)
        }
        try? localStorage.set(rejected, forKey: Constants.rejectedTransactionsKey.rawValue)
        return true
    }

    /// The refusal list belongs to one session. The offline journal follows
    /// the original purchase across sessions, unless ownership has moved.
    private func recordReportRefusal(_ id: String, userId: String, session: Int?, since revision: Int) {
        if let session, recordRejectedTransaction(id, userId: userId, in: session, since: revision) { return }
        transactionAccess.reject(id, reportedBy: userId, since: revision)
    }

    private func recordBlockIfNeeded(_ error: Error, _ id: String?, userId: String, since revision: Int, operation: StoredRequest.Operation = .payment) {
        guard let id else { return }
        if operation == .payment, error.backendStatusCode == 429 {
            transactionAccess.throttle(id, userId: userId, since: revision)
            return
        }
        guard error.blocksAutomaticPurchaseReport else { return }
        blockReport(id, userId: userId, since: revision)
    }

    private func recordAutomaticRefusal(_ transaction: Qonversion.Transaction, id: String, userId: String, session: Int, since revision: Int) {
        if reportsGate.sharedUsers(for: transaction) != nil {
            blockReport(id, userId: userId, since: revision)
        } else {
            recordReportRefusal(id, userId: userId, session: session, since: revision)
        }
    }

    private func blockReport(_ id: String, userId: String, since revision: Int) {
        do {
            try transactionAccess.recordReplay(id, reportedBy: userId, result: .blocked(since: revision))
        } catch {
            logger.error("Could not save the purchase refusal: " + error.message)
        }
    }

    private func clearRejectedTransactions() {
        rejectedLock.lock()
        defer { rejectedLock.unlock() }

        localStorage.removeObject(forKey: Constants.rejectedTransactionsKey.rawValue)
    }

    private func storedRejectedTransactions() -> [String] {
        return (try? localStorage.object(forKey: Constants.rejectedTransactionsKey.rawValue, dataType: [String].self)) ?? []
    }

    struct SessionValue<Value: Sendable>: Sendable {
        let session: Int
        let value: Value
    }

    // An approval processed before the host subscribes waits with no deadline
    // and is handed to the first subscription only. Internal for the test that
    // asserts the deadline it must NOT have.
    let deferredPurchasesMulticast = AsyncMulticast<SessionValue<Qonversion.DeferredPurchase>>(
        backlog: .deliveredOnce, backlogLifetime: .infinity, backlogLimit: nil
    )

    // Buffered until the first subscriber — an intent arriving at app start
    // must not be lost, and acting on the same one twice would purchase twice.
    // Internal for the test that asserts the deadline it must NOT have.
    let promoIntentsMulticast = AsyncMulticast<Qonversion.PromoPurchaseIntent>(
        backlog: .deliveredOnce, backlogLifetime: .infinity, backlogLimit: nil
    )

    // Snapshots, not events: a host that re-subscribes may read the latest
    // access state again. The single access-state channel — a revocation
    // carries no DeferredPurchase and reaches the host through this one.
    private let entitlementsMulticast = AsyncMulticast<SessionValue<[String: Qonversion.Entitlement]>>(backlog: .replayed)

    func deferredPurchases() -> AsyncStream<Qonversion.DeferredPurchase> {
        // Reserve the entire launch sweep immediately. Only acknowledge each
        // purchase when the reader can receive it with current access.
        deferredPurchasesMulticast.stream(bufferingPolicy: .unbounded) { [weak self] event in
            guard let self else { return nil }
            if event.session == self.reportsGate.currentSession { return event.value }
            // The subscription already owns the event. Refresh only its
            // access state, without broadcasting the purchase a second time.
            return await self.currentDeferredPurchase(event.value.transaction)?.value
        }
    }

    /// The entitlements-only projection of the deferred purchases, plus the
    /// revocations no deferred purchase can carry. Fed alongside them rather
    /// than derived from a subscription, so reading it never takes a purchase
    /// away from ``deferredPurchases()``.
    func entitlementsUpdates() -> AsyncStream<[String: Qonversion.Entitlement]> {
        let source = entitlementsMulticast.stream()
        return AsyncStream(unfolding: { [weak self] in
            var iterator = source.makeAsyncIterator()
            while let snapshot = await iterator.next() {
                guard let self else { return nil }
                if snapshot.session == self.reportsGate.currentSession { return snapshot.value }
            }
            return nil
        })
    }

    func promoPurchaseIntents() -> AsyncStream<Qonversion.PromoPurchaseIntent> {
        #if os(watchOS) || os(tvOS) || os(visionOS)
        // No promoted purchases on these platforms; the stream must finish
        // rather than hang `for await` forever.
        return AsyncStream { $0.finish() }
        #else
        return promoIntentsMulticast.stream(bufferingPolicy: .unbounded)
        #endif
    }

    init(
        purchasesService: PurchasesServiceInterface,
        storeKitFacade: StoreKitFacadeInterface,
        userManager: UserManagerInterface,
        entitlementsManager: EntitlementsManagerInterface,
        userIdProvider: UserIdProvider,
        launchModeProvider: LaunchModeProvider,
        purchaseAssociationsStorage: PurchaseAssociationsStorage,
        localStorage: LocalStorageInterface,
        reportsGate: TransactionReportsGate,
        logger: LoggerWrapper
    ) {
        self.purchasesService = purchasesService
        self.storeKitFacade = storeKitFacade
        self.userManager = userManager
        self.entitlementsManager = entitlementsManager
        self.userIdProvider = userIdProvider
        self.launchModeProvider = launchModeProvider
        self.purchaseAssociationsStorage = purchaseAssociationsStorage
        self.localStorage = localStorage
        self.reportsGate = reportsGate
        self.logger = logger
        reportsGate.observeReplay { [weak self] id, userId, result, session in
            self?.recordReplayDecision(id, userId: userId, result: result, session: session)
        }
    }

    // RequestProcessor already saved the durable verdict before dropping the
    // queued request. Do not replay old session effects after logout, even
    // when the next user has the same UID. Both writes use rejectedLock,
    // which also protects clearing the previous session's rejection list.
    func recordReplayDecision(_ id: String, userId: String, result: TransactionReportsGate.ReplayResult, session: Int) {
        switch result {
        case .accepted:
            // The journal may have preserved a newer owner's restore. An
            // observer must never turn that decision into a second transfer.
            rejectedLock.lock()
            defer { rejectedLock.unlock() }
            guard userId == userIdProvider.getUserId(), session == reportsGate.currentSession,
                  transactionAccess.snapshot().isConfirmed(id, userId: userId) else { return }
            clearSessionRejection(id)
        case .blocked:
            break // Already persisted before the replay released its claim.
        case .rejected(let revision):
            recordRejectedTransaction(id, userId: userId, in: session, since: revision)
        }
    }

    @discardableResult
    func purchase(_ product: Qonversion.Product, options: Qonversion.PurchaseOptions?) async throws -> Qonversion.PurchaseResult {
        guard beginPurchasing(product.storeId) else {
            throw QonversionError(type: .purchaseInProgress)
        }
        defer { endPurchasing(product.storeId) }

        if launchModeProvider.launchMode == .analytics {
            logger.warning("Making purchases via Qonversion in the Analytics mode can lead to an inconsistent state in the store. Consider switching to the Subscription management mode.")
        }

        // An existing user can be returned immediately while identify is still
        // resolving another account. Settle that link before opening the sheet.
        try await userManager.awaitUserStability()
        // The uid is captured HERE: a logout during the payment sheet must not
        // reroute the report to the next anonymous user.
        _ = try await userManager.obtainUser()
        let buyerSession = reportsGate.currentSession
        let buyer = await userManager.identitySnapshot
        let userId = buyer.userId

        // Persisted for the whole lifecycle: a report happening after a
        // relaunch must still carry the paywall context of THIS call.
        let associationAttempt = purchaseAssociationsStorage.begin(options, for: product.storeId)

        let transaction: Qonversion.Transaction
        do {
            transaction = try await storeKitFacade.purchase(storeId: product.storeId, options: options ?? Qonversion.PurchaseOptions())
        } catch {
            // A pending purchase arrives later via the listener and must keep
            // its associations; any other failure never matches them again.
            if (error as? QonversionError)?.type != .purchasePending {
                purchaseAssociationsStorage.end(associationAttempt)
            }
            throw StoreKitPurchaseOutcome.storeError(error, fallbackType: .purchaseFailed)
        }

        purchaseAssociationsStorage.end(associationAttempt, transactionId: transaction.id)

        // The id is claimed BEFORE the report goes out: a concurrent restore
        // or sweep must not report the same transaction. A failed report
        // releases the id for retries.
        let claim: TransactionReportsGate.Claim?
        if let id: String = transaction.id {
            // The store re-delivered a transaction the backend refused for
            // good: the report cannot succeed, so it is not repeated — but a
            // result here would be indistinguishable from a granted purchase.
            guard !transactionAccess.snapshot().blocksReport(id, userId: userId),
                  !isRejectedTransaction(id) || buyerSession != reportsGate.currentSession else {
                purchaseAssociationsStorage.remove(transactionId: id)
                logger.error("Qonversion refused this transaction for good, it is not reported again.")

                throw QonversionError(type: .purchaseReportingFailed)
            }
            // The buyer is known even if the purchase sheet outlives logout.
            // A re-delivered transaction must keep its prior attribution.
            transactionAccess.bindIfUnknown(id, to: userId, directPurchase: true, purchaseDate: transaction.purchaseDate)
            claim = reportsGate.tryTake(id, in: buyerSession)
            // A changed session cannot claim on behalf of the original buyer.
            // Only a competing report in the same session owns the lifecycle.
            guard claim != nil || buyerSession != reportsGate.currentSession else {
                let result: Qonversion.PurchaseResult = await purchaseResult(for: transaction)

                return heard(result)
            }
        } else {
            claim = nil
        }

        let revision = transactionAccess.snapshot().revision(transaction.id)
        do {
            let owner = try await purchasesService.send(transaction, userId: userId, options: options, trigger: .purchase)
            if let id = transaction.id {
                let sameBuyer = await userManager.identitySnapshot == buyer && buyerSession == reportsGate.currentSession
                if try !sameBuyer || !recordTransactionOwner(transaction, ownerId: owner ?? userId, reportedBy: userId, in: buyerSession) {
                    // The payment outlived its account. Persist the verdict
                    // for the original account, without replacing a newer transfer or
                    // touching the current user's rejected transactions.
                    try transactionAccess.recordReplay(id, reportedBy: userId, result: .accepted(ownerId: owner),
                                                       paymentOriginalId: transaction.paymentChain, purchaseDate: transaction.purchaseDate)
                }
            }
            // The id stays taken — this call finishes and surfaces the
            // transaction itself — so the gate only records the delivery.
            if let claim {
                reportsGate.markDelivered(claim)
            }
            purchaseAssociationsStorage.remove(transactionId: transaction.id)
        } catch {
            recordBlockIfNeeded(error, transaction.id, userId: userId, since: revision)
            if error.blocksAutomaticPurchaseReport || error.isUnacceptablePurchase {
                purchaseAssociationsStorage.remove(transactionId: transaction.id)
            }
            if let claim {
                reportsGate.release(claim)
            }
            // Deliberate: an unreachable backend still yields a successful
            // purchase, and the transaction stays unfinished for a re-report.
            if error.allowsLocalEntitlementsFallback {
                let entitlements: [String: Qonversion.Entitlement] = await entitlementsManager.localFallbackEntitlements(for: [transaction])
                let result = Qonversion.PurchaseResult(transaction: transaction, entitlements: entitlements, entitlementsSource: .localCalculation)

                return heard(result)
            }
            // A refusal can stop automatic reporting but never confirms delivery.
            if error.isUnacceptablePurchase, let id: String = transaction.id {
                let sameBuyer = await userManager.identitySnapshot == buyer && buyerSession == reportsGate.currentSession
                if !sameBuyer || !recordRejectedTransaction(id, userId: userId, in: buyerSession, since: revision) {
                    // A refused purchase can remain in StoreKit's entitlement
                    // history. Its original buyer must not regain it offline.
                    do {
                        try transactionAccess.recordReplay(id, reportedBy: userId, result: .rejected(since: revision))
                    } catch let storageError {
                        logger.error("Could not save the purchase refusal: " + storageError.message)
                        throw QonversionError(type: .purchaseReportingFailed, error: error)
                    }
                }
            }
            // Nothing is recorded as heard: the caller gets an exception, not a
            // result, so it never learned about this purchase.
            throw QonversionError(type: .purchaseReportingFailed, message: nil, error: error)
        }

        // The report changed what the backend knows: without this the result
        // is served from the pre-purchase fresh-cache window.
        entitlementsManager.invalidateFreshBackendCache()

        // Finish strictly after the backend ack, and only when the SDK owns
        // the lifecycle — in Analytics mode the host app does.
        if launchModeProvider.launchMode == .subscriptionManagement {
            await storeKitFacade.finish(transaction)
        }

        let result: Qonversion.PurchaseResult = await purchaseResult(for: transaction)

        return heard(result)
    }

    /// Records the purchase as delivered, on the paths that actually hand the
    /// host a result. A re-delivery through the updates listener must not
    /// repeat it as a deferred purchase — but a call that THREW told the host
    /// nothing, and the store's next delivery is its only way to learn.
    private func heard(_ result: Qonversion.PurchaseResult) -> Qonversion.PurchaseResult {
        if let id: String = result.transaction.id {
            markHeardByHost(id)
        }

        return result
    }

    /// A reported purchase must not fail because of the entitlements fetch —
    /// and the caller is told which of the two answered.
    private func purchaseResult(for transaction: Qonversion.Transaction) async -> Qonversion.PurchaseResult {
        if let resolved: ResolvedEntitlements = try? await entitlementsManager.resolvedEntitlements() {
            return Qonversion.PurchaseResult(transaction: transaction, entitlements: resolved.entitlements, entitlementsSource: resolved.source)
        }

        let entitlements: [String: Qonversion.Entitlement] = await entitlementsManager.localFallbackEntitlements(for: [transaction])

        return Qonversion.PurchaseResult(transaction: transaction, entitlements: entitlements, entitlementsSource: .localCalculation)
    }

    @discardableResult
    func restore() async throws -> [String: Qonversion.Entitlement] {
        let outcome = try await joinedRestoreTask().value
        if let error = outcome.legacyError { throw error }
        return outcome.result.entitlements
    }

    func restoreWithResult() async throws -> Qonversion.RestoreResult {
        let outcome = try await joinedRestoreTask().value
        guard let session = outcome.pendingRead else { return outcome.result }
        // The simple API throws without reading access when every report failed.
        // Only the detailed caller requests independent grants in that case.
        entitlementsManager.invalidateFreshBackendCache()
        let fetched = try await entitlementsManager.resolvedEntitlements()
        guard await userManager.identitySnapshot == session else {
            return .init(entitlements: try await entitlementsManager.entitlements(), failures: [])
        }
        guard fetched.source == .backend else { throw outcome.legacyError ?? QonversionError(type: .restoreFailed) }
        return .init(entitlements: fetched.entitlements, failures: outcome.result.failures)
    }

    func joinedRestoreTask() -> Task<RestoreOutcome, Error> {
        restoreTaskLock.lock()
        defer { restoreTaskLock.unlock() }

        if let inFlight = restoreTask {
            return inFlight
        }

        // The run releases the slot itself, or a joining call would get a
        // finished run's entitlements without the store sync restore() promises.
        // A switch can replace this task while it is still reporting.
        restoreGeneration += 1
        let generation = restoreGeneration
        let task = Task { [weak self] () throws -> RestoreOutcome in
            guard let self else { return RestoreOutcome([:]) }
            defer { self.clearRestoreTask(generation: generation) }

            return try await self.performRestore(generation: generation)
        }
        restoreTask = task

        return task
    }

    private func clearRestoreTask(generation: Int? = nil) {
        restoreTaskLock.lock()
        defer { restoreTaskLock.unlock() }
        guard generation == nil || generation == restoreGeneration else { return }
        if generation == nil, isFollowingOwner(.restore, generation: restoreGeneration) { return }
        restoreTask = nil
    }

    /// The backend reconstructs renewals only for known chain/product pairs.
    /// One-time purchases and incomplete metadata require individual reports.
    private static func historyReports(_ transactions: [Qonversion.Transaction]) -> [Qonversion.Transaction] {
        enum Key: Hashable {
            case subscription(originalId: String, productId: String)
            case purchase(id: String)
        }

        let purchases = transactions.filter { $0.revocationDate == nil }.sorted {
            ($0.purchaseDate ?? .distantPast) > ($1.purchaseDate ?? .distantPast)
        }
        var seen = Set<Key>()
        return purchases.filter { transaction in
            if transaction.storeProductType == .autoRenewable || transaction.storeProductType == .nonRenewable,
               let originalId = transaction.originalId, !originalId.isEmpty {
                return seen.insert(.subscription(originalId: originalId, productId: transaction.productId)).inserted
            }
            guard let id = transaction.id, !id.isEmpty else { return true }
            return seen.insert(.purchase(id: id)).inserted
        }
    }

    private func performRestore(generation: Int) async throws -> RestoreOutcome {
        _ = try await userManager.obtainUser()

        let restored: [Qonversion.Transaction]
        do {
            restored = try await storeKitFacade.restore()
        } catch {
            // A store failure (e.g. a Stripe-only user without an Apple
            // receipt) must not discard the entitlements the backend knows.
            if let fetched: [String: Qonversion.Entitlement] = try? await entitlementsManager.entitlements(), !fetched.isEmpty {
                logger.warning("Store restore failed, returning backend entitlements: " + error.message)
                return RestoreOutcome(fetched)
            }
            // restore() is public: whatever the injected store layer raised,
            // the host must be able to classify it as a QonversionError.
            throw StoreKitPurchaseOutcome.storeError(error, fallbackType: .restoreFailed)
        }

        // With no StoreKit transactions there is nothing to report or
        // invalidate. The regular resolver can serve a fresh empty answer or
        // offline grants, and propagates the original error if access is unknown.
        guard !restored.isEmpty else {
            return RestoreOutcome(try await entitlementsManager.entitlements())
        }

        // Read the uid AFTER the store call (ObjC parity): the auth sheet
        // AppStore.sync() opens is a window in which a concurrent logout/identify
        // may move the uid — reporting under the pre-sync snapshot would echo a
        // uid the SDK has already left and resurrect that session.
        let gateSession = reportsGate.currentSession
        let reportSession = await userManager.identitySnapshot
        let userId = reportSession.userId

        // A switch during the prompt can detach this task. If the new
        // account already started its own restore, only that run reports.
        guard restoreTaskLock.withLock({ generation == restoreGeneration }) else {
            return RestoreOutcome(try await entitlementsManager.entitlements())
        }

        // Offline grants still use the latest transaction per product,
        // including revocations so a refund cannot resurrect paid access.
        let latest = EntitlementsCalculator.latestTransactionsPerProduct(restored)
        let reportable = Self.historyReports(restored)

        var resolvedOwnerUserId: String?
        var ownerByTransaction: [String: String] = [:]
        var failures: [Qonversion.RestoreFailure] = []
        var legacyError: QonversionError?
        var reportedAny = false
        var transportFailure: QonversionError?
        // Preserve the previous owner selection. Older purchases of the same
        // product fill gaps in history but must not switch the signed-in user.
        var seenProducts = Set<String>()
        for transaction in reportable {
            let canSelectOwner = seenProducts.insert(transaction.productId).inserted
            guard await userManager.identitySnapshot == reportSession, gateSession == reportsGate.currentSession else {
                return RestoreOutcome(try await entitlementsManager.entitlements())
            }
            do {
                let owner = try await reportHostInitiated(transaction, session: reportSession, gateSession: gateSession,
                                                          trigger: .restore, transportFailure: transportFailure)
                transportFailure = nil
                reportedAny = true
                if canSelectOwner, let owner, !owner.isEmpty, owner != userId {
                    resolvedOwnerUserId = owner
                    if let id = transaction.id { ownerByTransaction[id] = owner }
                }
            } catch {
                let failure = error as? QonversionError ?? QonversionError(type: .restoreFailed, error: error)
                // Only an exhausted transport failure applies to the batch. HTTP
                // responses and cancellations belong to the individual report.
                if !Task.isCancelled, !error.isCancellation, error.backendStatusCode == nil,
                   failure.type == .networkConnectionFailed || (failure.error as? QonversionError)?.type == .networkConnectionFailed {
                    transportFailure = failure
                }
                failures.append(.init(transactionId: transaction.id, productId: transaction.productId, error: failure))
                if !error.isUnacceptablePurchase && !error.allowsLocalEntitlementsFallback && legacyError == nil {
                    legacyError = QonversionError(type: .restoreFailed, error: error)
                }
            }
        }

        if !reportedAny, let legacyError, !failures.contains(where: { $0.error.allowsLocalEntitlementsFallback }) {
            return RestoreOutcome([:], failures: failures, legacyError: legacyError, pendingRead: reportSession)
        }

        // A user switch clears the catalog. Only transactions the backend
        // assigned to this owner can carry grants across it. Cached grants
        // (including manual and Stripe access) belong to the outgoing uid.
        var ownerFallback: [String: Qonversion.Entitlement]?
        if let resolvedOwnerUserId {
            let access = transactionAccess.snapshot()
            let owned = latest.filter { transaction in
                guard let id = transaction.id else { return false }
                return ownerByTransaction[id] == resolvedOwnerUserId && access.allows(transaction, userId: resolvedOwnerUserId)
            }
            ownerFallback = await entitlementsManager.storeEntitlements(for: owned)
        }
        let transition = (source: OwnerSwitchSource.restore, manager: ObjectIdentifier(self), generation: generation, owner: resolvedOwnerUserId)
        let switched = await Self.$ownerSwitch.withValue(transition) {
            await switchToOwnerIfNeeded(resolvedOwnerUserId, reportedUnder: reportSession)
        }
        let expected = reportSession.followingOwner(resolvedOwnerUserId)

        func outcome(_ grants: [String: Qonversion.Entitlement]) -> RestoreOutcome {
            RestoreOutcome(grants, failures: failures, legacyError: legacyError)
        }

        // Re-read access after partial success. An entirely offline batch
        // still needs its verified StoreKit purchases for the local calculation.
        if reportedAny || !failures.contains(where: { $0.error.allowsLocalEntitlementsFallback }) {
            entitlementsManager.invalidateFreshBackendCache()
            if let fetched = try? await entitlementsManager.resolvedEntitlements(),
               fetched.source == .backend || (ownerFallback == nil && legacyError == nil) {
                guard switched, await userManager.identitySnapshot == expected else {
                    return RestoreOutcome(try await entitlementsManager.entitlements())
                }
                return outcome(fetched.entitlements)
            }
        }
        // An identify during the reports or owner switch may have selected a
        // third user. Only that user's own entitlements may reach the caller.
        guard switched, await userManager.identitySnapshot == expected else {
            return RestoreOutcome(try await entitlementsManager.entitlements())
        }
        if let ownerFallback {
            // The owner switch and the following request can outlive a trial.
            let now = Date()
            return outcome(ownerFallback.filter { $0.value.expirationDate.map { $0 > now } ?? true })
        }
        let eligible = latest.filter { transaction in
            !failures.contains {
                $0.transactionId == transaction.id && $0.productId == transaction.productId &&
                    !$0.error.allowsLocalEntitlementsFallback
            }
        }
        let local = await entitlementsManager.localFallbackEntitlements(for: eligible)
        guard await userManager.identitySnapshot == expected else {
            return RestoreOutcome(try await entitlementsManager.entitlements())
        }
        return outcome(local)
    }

    /// Reports a transaction on a path the host started itself — restore or the
    /// historical data sync. Only explicit restore can settle an unfinished
    /// payment. History neither claims the payment nor marks it delivered.
    private func reportHostInitiated(
        _ transaction: Qonversion.Transaction,
        session: UserIdentitySnapshot,
        gateSession: Int,
        trigger: RequestTrigger,
        transportFailure: QonversionError? = nil
    ) async throws -> String? {
        let userId = session.userId
        // Reset can race the caller's identity check. Only contention in
        // this same session permits a host report without its own claim.
        let claim = trigger == .restore ? transaction.id.flatMap { reportsGate.tryTake($0, in: gateSession) } : nil
        guard gateSession == reportsGate.currentSession else { return nil }

        let revision = transactionAccess.snapshot().revision(transaction.id)
        do {
            let options = trigger == .restore && claim != nil && !isPurchasing(transaction.productId)
                ? reportOptions(for: transaction, restoring: true) : nil
            // Keep the original account, associations and claim lifecycle. A
            // skipped POST is a delivery failure, never an acknowledgement.
            if let transportFailure, trigger == .restore,
               purchasesService.enqueueRestore(transaction, userId: userId, options: options) {
                throw transportFailure
            }
            let ownerUserId = try await purchasesService.send(transaction, userId: userId, options: options, trigger: trigger)
            if claim != nil { purchaseAssociationsStorage.remove(transactionId: transaction.id) }
            // A joined replay has already journaled this acknowledgement.
            // Do not advance it twice or overwrite a transfer during the POST.
            if trigger == .restore, let id = transaction.id, ownerUserId == userId {
                let state = transactionAccess.snapshot()
                if state.revision(id) != revision {
                    guard state.isConfirmed(id, userId: userId), gateSession == reportsGate.currentSession,
                          await userManager.identitySnapshot == session else {
                        if let claim { reportsGate.release(claim) }
                        return nil
                    }
                    if let claim { reportsGate.markReported(claim, isPayment: false) }
                    return ownerUserId
                }
            }
            guard await userManager.identitySnapshot == session, gateSession == reportsGate.currentSession else {
                // A successful restore still belongs to the reporting account.
                // Keep its confirmation without replacing a newer owner.
                if trigger == .restore, let id = transaction.id {
                    try transactionAccess.recordReplay(id, reportedBy: userId, result: .accepted(ownerId: ownerUserId),
                                                       restoredOriginalId: transaction.originalId, purchaseDate: transaction.purchaseDate)
                }
                if let claim { reportsGate.release(claim) }
                return nil
            }
            // History can race a payment refusal. Its acknowledgement cannot
            // clear that refusal or invalidate one still in flight.
            if let id = transaction.id {
                if trigger == .restore {
                    guard try recordAutomaticReport(transaction, ownerId: ownerUserId, reportedBy: userId,
                                                    session: gateSession, restoredOriginalId: transaction.originalId) else {
                        if let claim { reportsGate.release(claim) }
                        return nil
                    }
                } else if ownerUserId == nil || ownerUserId == userId {
                    try transactionAccess.recordHistory(id, reportedBy: userId, transaction: transaction)
                }
            }
            if let claim {
                reportsGate.markReported(claim, isPayment: false)
            }
            return ownerUserId
        } catch {
            recordBlockIfNeeded(error, transaction.id, userId: userId, since: revision,
                                operation: .init(trigger: trigger.rawValue))
            if error.blocksAutomaticPurchaseReport || error.isUnacceptablePurchase {
                discardRefusedContext(transaction)
            }
            if error.isUnacceptablePurchase, let id = transaction.id {
                let current = await userManager.identitySnapshot == session
                recordReportRefusal(id, userId: userId, session: current ? gateSession : nil, since: revision)
            }
            // Only an id this call took may be released — the other holder
            // still owes the rest of that transaction's outcome.
            if let claim {
                reportsGate.release(claim)
            }
            throw error
        }
    }

    /// The restored transactions may belong to another Qonversion user — the
    /// backend resolves the owner and the SDK follows it (production parity).
    /// Host-initiated paths only: an automatic report never moves the uid, no
    /// matter who the backend resolved the purchase to.
    @discardableResult
    private func switchToOwnerIfNeeded(_ ownerUserId: String?, reportedUnder session: UserIdentitySnapshot) async -> Bool {
        guard let ownerUserId, !ownerUserId.isEmpty, ownerUserId != session.userId else { return true }

        do {
            try await userManager.switchToUser(with: ownerUserId, from: session)
            return true
        } catch let failure as OwnerSwitchCommittedError {
            // An independent identify can land on the same UID and revision.
            // Only UserManager knows whether this switch actually committed.
            guard failure.session == session.followingOwner(ownerUserId) else { return false }
            if !failure.underlying.isCancellation {
                logger.error("Failed to load the transactions owner: " + failure.underlying.message)
            }
            return await userManager.identitySnapshot == failure.session
        } catch {
            if !error.isCancellation {
                logger.error("Failed to switch to the transactions owner: " + error.message)
            }
            return false
        }
    }

    func promotionalOffer(for product: Qonversion.Product, discountId: String, appAccountToken: UUID?) async throws -> Qonversion.PromotionalOffer {
        // Eligibility is the backend's answer, decided on the purchase history
        // it already holds: it replies not_eligible when that history is not
        // enough. Uploading the store history first would neither be needed for
        // that answer nor be able to gate it — one permanently rejected report
        // would deny every signature from then on, and the paywall would wait
        // out a sequential network pass over the whole history.
        do {
            _ = try await userManager.obtainUser()
        } catch {
            throw QonversionError(type: .promoOfferSigningFailed, message: nil, error: error)
        }
        let userId: String = userIdProvider.getUserId()

        return try await purchasesService.promotionalOffer(userId: userId, offerId: discountId, productStoreId: product.storeId, appAccountToken: appAccountToken)
    }

    private func discardRefusedContext(_ transaction: Qonversion.Transaction) {
        guard !isPurchasing(transaction.productId) else { return }
        // A history refusal can precede both the listener and a host handoff.
        // Match by purchase time before touching a still-pending SKU.
        _ = purchaseAssociationsStorage.associations(for: transaction, restoring: true)
        purchaseAssociationsStorage.remove(transactionId: transaction.id)
    }

    /// Associations of the original SDK-initiated purchase of this product,
    /// if the report has not delivered them yet.
    private func reportOptions(for transaction: Qonversion.Transaction, restoring: Bool = false, liveUpdate: Bool = false) -> Qonversion.PurchaseOptions? {
        // A redelivery after launch cannot be the new pending approval.
        let allowSkew = liveUpdate && transactionAccess.snapshot().revision(transaction.id) == 0
        guard let associations = purchaseAssociationsStorage.associations(for: transaction, restoring: restoring, liveUpdate: allowSkew) else { return nil }

        return Qonversion.PurchaseOptions(contextKeys: associations.contextKeys, screenUid: associations.screenUid)
    }

    #if os(iOS) || os(visionOS)
    func presentCodeRedemptionSheet() {
        storeKitFacade.presentCodeRedemptionSheet()
    }

    @available(iOS 16.0, *)
    func presentOfferCodeRedeemSheet(in scene: UIWindowScene) async throws {
        try await storeKitFacade.presentOfferCodeRedeemSheet(in: scene)
    }
    #endif

    #if os(visionOS)
    @MainActor
    func setPurchaseConfirmationScene(_ scene: UIScene?) {
        storeKitFacade.setPurchaseConfirmationScene(scene)
    }
    #endif

    func startObservingTransactions() {
        storeKitFacade.startObservingTransactionUpdates()
    }

    @discardableResult
    func handle(purchasedTransactions: [VerificationResult<StoreKit.Transaction>]) async -> Bool {
        let transactions: [Qonversion.Transaction] = purchasedTransactions.compactMap { storeKitFacade.map($0) }
        // Unverified results are dropped by the mapping — that is a failure
        // signal for the caller, not a silent success.
        let allVerified: Bool = transactions.count == purchasedTransactions.count

        let allReported: Bool = await handle(transactions: transactions)
        return allReported && allVerified
    }

    @discardableResult
    func handle(transactions: [Qonversion.Transaction]) async -> Bool {
        guard !transactions.isEmpty else { return true }

        // The user service has already reserved a local UID. Pin it before
        // awaiting user creation: an identify can complete during the wait.
        let userId = userIdProvider.getUserId()
        do {
            try await requireReportingUser(userId)
        } catch {
            for transaction in transactions {
                queueBeforeUserCreation(transaction, userId: userId, trigger: .handleStoreKit2Transactions)
            }
            logger.error("Deferring handed transactions: no backend user: " + error.message)
            return false
        }

        // The host app made these purchases and owns their lifecycle — the
        // SDK records ownership for local access without switching users or
        // finishing transactions on the app's behalf.
        let session = reportsGate.currentSession
        var allReported = true
        for transaction in transactions {
            guard session == reportsGate.currentSession, userId == userIdProvider.getUserId() else {
                // A switch during a batch must not lose the remaining reports
                // or redirect them to the new user.
                queueBeforeUserCreation(transaction, userId: userId, trigger: .handleStoreKit2Transactions)
                allReported = false
                continue
            }
            let claim: TransactionReportsGate.Claim?
            if let id: String = transaction.id {
                guard let taken = reportsGate.tryTake(id, in: session) else {
                    // A concurrent sender has not necessarily succeeded yet.
                    if !reportsGate.wasReported(id) && !isRejectedTransaction(id) { allReported = false }
                    continue
                }
                if transactionAccess.snapshot().blocksReport(id, userId: userId) {
                    discardRefusedContext(transaction)
                    reportsGate.release(taken)
                    allReported = false
                    continue
                }
                if taken.wasReported || isRejectedTransaction(id) {
                    if !taken.wasReported { discardRefusedContext(transaction) }
                    reportsGate.release(taken)
                    continue
                }
                // A stored report belongs to its original SDK user. A host
                // handoff is not an explicit restore or ownership transfer.
                if !canReportAutomatically(transaction, id: id, userId: userId) {
                    reportsGate.release(taken)
                    allReported = false
                    continue
                }
                claim = taken
            } else {
                claim = nil
            }
            let revision = transactionAccess.snapshot().revision(transaction.id)
            do {
                let options = isPurchasing(transaction.productId) ? nil : reportOptions(for: transaction)
                let ownerId = try await purchasesService.send(transaction, userId: userId, options: options, trigger: .handleStoreKit2Transactions)
                purchaseAssociationsStorage.remove(transactionId: transaction.id)
                guard try recordAutomaticReport(transaction, ownerId: ownerId, reportedBy: userId, session: session) else {
                    allReported = false
                    continue
                }
                entitlementsManager.invalidateFreshBackendCache()
                // Reported, but the host owns the lifecycle here: the id goes
                // back for the path that finishes and surfaces it.
                if let claim {
                    reportsGate.markReported(claim)
                }
            } catch {
                recordBlockIfNeeded(error, transaction.id, userId: userId, since: revision)
                if error.blocksAutomaticPurchaseReport || error.isUnacceptablePurchase {
                    purchaseAssociationsStorage.remove(transactionId: transaction.id)
                }
                if error.isUnacceptablePurchase, let id = transaction.id {
                    recordAutomaticRefusal(transaction, id: id, userId: userId, session: session, since: revision)
                }
                guard session == reportsGate.currentSession else {
                    allReported = false
                    continue
                }
                // Only a report that may yet succeed is a failure the host can
                // act on: a purchase the backend refused is refused again on
                // every launch, while a body the SDK built wrong is not — that
                // one stays reportable, so the host may retry it.
                if !error.isUnacceptablePurchase || transaction.id == nil {
                    allReported = false
                }
                if let claim {
                    reportsGate.release(claim)
                }
                logger.error("Failed to report a handed transaction: " + error.message)
            }
        }
        return allReported && session == reportsGate.currentSession
    }

    @discardableResult
    func syncHistoricalData() async -> Bool {
        // Once per install, like the production SDK; a failed attempt stays
        // retriable on the next call.
        guard !localStorage.bool(forKey: Constants.historicalDataSyncedKey.rawValue) else { return true }

        let operation = historicalSyncOperation()
        let result = await operation.task.value
        clearHistoricalSyncOperation(generation: operation.generation)
        return result
    }

    func historicalSyncOperation() -> (task: Task<Bool, Never>, generation: Int) {
        historicalSyncTaskLock.lock()
        defer { historicalSyncTaskLock.unlock() }

        if let historicalSyncTask {
            return (historicalSyncTask, historicalSyncGeneration)
        }

        historicalSyncGeneration += 1
        let generation = historicalSyncGeneration
        let task = Task { [weak self] in
            guard let self else { return false }
            return await self.performHistoricalDataSync(generation: generation)
        }
        historicalSyncTask = task
        return (task, generation)
    }

    private func clearHistoricalSyncOperation(generation: Int) {
        historicalSyncTaskLock.lock()
        defer { historicalSyncTaskLock.unlock() }

        guard historicalSyncGeneration == generation else { return }
        historicalSyncTask = nil
    }

    /// The run in the slot was computed for the previous user: a call made
    /// after the switch must start its own instead of joining that one.
    private func invalidateHistoricalSyncOperation() {
        historicalSyncTaskLock.lock()
        defer { historicalSyncTaskLock.unlock() }

        if isFollowingOwner(.history, generation: historicalSyncGeneration) { return }
        historicalSyncGeneration += 1
        historicalSyncTask?.cancel()
        historicalSyncTask = nil
    }

    private func isFollowingOwner(_ source: OwnerSwitchSource, generation: Int) -> Bool {
        guard let transition = Self.ownerSwitch else { return false }
        return transition.source == source && transition.manager == ObjectIdentifier(self)
            && transition.generation == generation && transition.owner == userIdProvider.getUserId()
    }

    private func performHistoricalDataSync(generation: Int) async -> Bool {
        // A caller could have completed the once-per-install work immediately
        // before this operation acquired the single-flight slot.
        guard !localStorage.bool(forKey: Constants.historicalDataSyncedKey.rawValue) else { return true }

        do {
            _ = try await userManager.obtainUser()
        } catch {
            logger.error("Skipping historical data sync: no backend user: " + error.message)
            return false
        }

        let gateSession = reportsGate.currentSession
        let reportSession = await userManager.identitySnapshot
        let userId = reportSession.userId

        // Transaction.all, deliberately WITHOUT AppStore.sync(): a background
        // sync must never trigger the App Store sign-in prompt.
        let history: StoreTransactionBatch
        do {
            history = try await storeKitFacade.historicalData()
        } catch {
            logger.error("Failed to fetch historical transactions: " + error.message)
            return false
        }

        guard !Task.isCancelled, await userManager.identitySnapshot == reportSession else { return false }

        let reportable = Self.historyReports(history.verified)

        // The local verification drops transactions for honest, temporary
        // reasons too (a rolled clock, a certificate rotation), so a fetch that
        // lost some of them has not synced the history.
        var hadFailures: Bool = history.hadUnverifiedTransactions
        var reportedAny = false
        var resolvedOwnerUserId: String?
        // Preserve the previous owner selection. Older purchases of the same
        // product fill gaps in history but must not switch the signed-in user.
        var seenProducts = Set<String>()
        for transaction in reportable {
            let canSelectOwner = seenProducts.insert(transaction.productId).inserted
            guard await userManager.identitySnapshot == reportSession, gateSession == reportsGate.currentSession else { return false }
            if let id = transaction.id, isRejectedTransaction(id) || transactionAccess.snapshot().blocksReport(id, userId: userId) { continue }
            do {
                let ownerUserId = try await reportHostInitiated(transaction, session: reportSession, gateSession: gateSession, trigger: .syncHistoricalData)
                reportedAny = true
                if canSelectOwner, let ownerUserId, !ownerUserId.isEmpty, ownerUserId != userId {
                    resolvedOwnerUserId = ownerUserId
                }
            } catch {
                // Only a report that may yet succeed keeps the sync from
                // completing: a rejected one is rejected again on every launch,
                // and waiting for it would re-post the whole history forever.
                if !error.isUnacceptablePurchase && !error.blocksAutomaticPurchaseReport {
                    hadFailures = true
                }
                logger.error("Failed to report a historical transaction: " + error.message)
            }
        }

        // The uid moved while the reports were in flight — the owner switch and
        // the install-global flag belong to the session that started this run.
        guard await userManager.identitySnapshot == reportSession else { return false }

        // The owner change is part of this run. Keep callers joined until
        // the install-wide result is known, including while owner data loads.
        let transition = (source: OwnerSwitchSource.history, manager: ObjectIdentifier(self), generation: generation, owner: resolvedOwnerUserId)
        let switched = await Self.$ownerSwitch.withValue(transition) {
            await switchToOwnerIfNeeded(resolvedOwnerUserId, reportedUnder: reportSession)
        }
        guard switched, await userManager.identitySnapshot == reportSession.followingOwner(resolvedOwnerUserId) else { return false }

        // The store sync reached the backend: the next answer must not come
        // from the window opened before it.
        if reportedAny {
            entitlementsManager.invalidateFreshBackendCache()
        }

        if !hadFailures {
            localStorage.set(bool: true, forKey: Constants.historicalDataSyncedKey.rawValue)
        }

        return !hadFailures
    }

    /// Persist the verdict even after a switch, without allowing the old
    /// caller to finish, publish or mark delivery in the replacement session.
    private func recordAutomaticReport(
        _ transaction: Qonversion.Transaction, ownerId: String?, reportedBy userId: String, session: Int,
        restoredOriginalId: String? = nil
    ) throws -> Bool {
        guard let id = transaction.id else { return session == reportsGate.currentSession }
        guard session == reportsGate.currentSession,
              try recordTransactionOwner(transaction, ownerId: ownerId ?? userId, reportedBy: userId, in: session,
                                         restoredOriginalId: restoredOriginalId) else {
            try transactionAccess.recordReplay(id, reportedBy: userId, result: .accepted(ownerId: ownerId),
                                               restoredOriginalId: restoredOriginalId, paymentOriginalId: transaction.paymentChain, purchaseDate: transaction.purchaseDate)
            return false
        }
        return session == reportsGate.currentSession
    }

    private func requireReportingUser(_ userId: String) async throws {
        _ = try await userManager.obtainUser()
        guard userId == userIdProvider.getUserId() else { throw CancellationError() }
    }

    /// Only stable transaction IDs can safely be recovered by a later replay.
    /// The signed transaction and attribution travel together with the UID.
    private func canReportAutomatically(_ transaction: Qonversion.Transaction, id: String, userId: String) -> Bool {
        if let owner = transactionAccess.owner(of: id) ?? reportsGate.legacyOwner(of: transaction) { return owner == userId }
        return reportsGate.sharedUsers(for: transaction)?.contains(userId) ?? true
    }

    private func queueBeforeUserCreation(_ transaction: Qonversion.Transaction, userId: String, trigger: RequestTrigger) {
        guard !userId.isEmpty, let id = transaction.id, !id.isEmpty,
              !isRejectedTransaction(id), !transactionAccess.snapshot().blocksReport(id, userId: userId),
              transaction.revocationDate == nil else { return }
        if !canReportAutomatically(transaction, id: id, userId: userId) { return }

        let options = isPurchasing(transaction.productId) ? nil : reportOptions(for: transaction, liveUpdate: trigger == .purchase)
        purchasesService.enqueueForUserCreation(transaction, userId: userId, options: options, trigger: trigger,
                                                 legacyReportOnly: reportsGate.sharedUsers(for: transaction) != nil)
    }

    func processUnfinishedTransactions() async {
        let transactions: [Qonversion.Transaction] = await storeKitFacade.unfinishedTransactions()
        // The store's own answer to "what can still come back": whatever is in
        // it must survive in the surfaced set, however large that set gets.
        protectUnfinished(transactions.compactMap(\.id))
        guard !transactions.isEmpty else { return }

        let userId = userIdProvider.getUserId()
        do {
            try await requireReportingUser(userId)
        } catch {
            for transaction in transactions where !isPurchasing(transaction.productId) {
                queueBeforeUserCreation(transaction, userId: userId, trigger: .initialization)
            }
            logger.error("Deferring unfinished transactions: no backend user: " + error.message)
            return
        }

        for transaction in transactions {
            await processObservedTransaction(transaction, userId: userId, trigger: .initialization)
        }
    }

    /// The single funnel for transactions the SDK did not purchase itself: the
    /// launch sweep and the updates listener race for the same deliveries, so
    /// whichever claims one produces the WHOLE outcome — report, finish per
    /// launch mode, one deferred purchase. A nil `userId` makes the funnel pass
    /// the user gate itself, and only once it owns the transaction.
    private func processObservedTransaction(
        _ transaction: Qonversion.Transaction, userId: String?, trigger: RequestTrigger, replaySession: Int? = nil
    ) async {
        let session = replaySession ?? reportsGate.currentSession
        guard session == reportsGate.currentSession, userId == nil || userId == userIdProvider.getUserId() else { return }
        // Checked before every dedup gate below: a revocation arrives as the
        // very transaction the purchase already reported and surfaced, so both
        // gates hold its id and both would swallow it.
        if transaction.revocationDate != nil {
            await processRevocation(of: transaction)
            return
        }

        // A purchase() call owns this product's lifecycle. Step aside BEFORE
        // reporting or finishing: a skipped transaction must stay unfinished so
        // the store re-delivers it.
        guard !isPurchasing(transaction.productId) else { return }

        // Transactions without a store id cannot be deduplicated.
        let claim: TransactionReportsGate.Claim?
        if let id: String = transaction.id {
            if let replaySession {
                claim = reportsGate.takeReservedObservation(id, in: replaySession)
            } else {
                claim = reportsGate.tryTakeForObservation(id, in: session) { [weak self] in
                    await self?.processObservedTransaction(transaction, userId: userId, trigger: trigger, replaySession: session)
                }
            }
            guard claim != nil else { return }
            // Read the decision after taking the claim. A replay may have
            // rejected this transaction immediately before handing it back.
            guard !isRejectedTransaction(id) else {
                discardRefusedContext(transaction)
                if let claim { reportsGate.release(claim) }
                return
            }
        } else {
            claim = nil
        }

        let reportUserId: String
        if let userId {
            reportUserId = userId
        } else {
            reportUserId = userIdProvider.getUserId()
            do {
                try await requireReportingUser(reportUserId)
            } catch {
                if claim?.wasReported != true {
                    queueBeforeUserCreation(transaction, userId: reportUserId, trigger: trigger)
                }
                if let claim {
                    reportsGate.release(claim)
                }
                logger.error("Skipping an observed transaction: no backend user: " + error.message)
                return
            }
        }

        // The offline replay may have delivered this report already. It cannot
        // finish or surface a transaction, so the rest of the outcome is still
        // owed — only the POST must not happen twice.
        let alreadyReported = claim?.wasReported ?? false
        guard session == reportsGate.currentSession else { return }
        if let claim, let id = transaction.id, transactionAccess.snapshot().blocksReport(id, userId: reportUserId) {
            discardRefusedContext(transaction)
            reportsGate.release(claim)
            return
        }
        if let claim, let id = transaction.id,
           !canReportAutomatically(transaction, id: id, userId: reportUserId) {
            // Neither post nor deliver a replay that belongs to a different account.
            reportsGate.release(claim)
            return
        }

        var reportFailed = false
        let revision = transactionAccess.snapshot().revision(transaction.id)
        do {
            if !alreadyReported {
                let ownerId = try await purchasesService.send(transaction, userId: reportUserId, options: reportOptions(for: transaction, liveUpdate: trigger == .purchase), trigger: trigger)
                purchaseAssociationsStorage.remove(transactionId: transaction.id)
                guard try recordAutomaticReport(transaction, ownerId: ownerId, reportedBy: reportUserId, session: session) else { return }
                // The id stays taken, so a later path only learns from the gate
                // that this report was delivered, not that it was skipped.
                if let claim {
                    reportsGate.markDelivered(claim)
                }
            } else {
                // The sender already bound its context. The SKU may be pending again.
                purchaseAssociationsStorage.remove(transactionId: transaction.id)
            }
            // The deferred purchase this delivery emits must carry the
            // entitlements the report produced, not the ones cached before it.
            entitlementsManager.invalidateFreshBackendCache()
        } catch {
            recordBlockIfNeeded(error, transaction.id, userId: reportUserId, since: revision)
            if error.blocksAutomaticPurchaseReport || error.isUnacceptablePurchase {
                purchaseAssociationsStorage.remove(transactionId: transaction.id)
            }
            if error.isUnacceptablePurchase, let id = transaction.id {
                recordAutomaticRefusal(transaction, id: id, userId: reportUserId, session: session, since: revision)
            }
            guard session == reportsGate.currentSession else { return }
            if let claim, error.backendStatusCode == 429 {
                reportsGate.release(claim) { [weak self] in
                    await self?.processObservedTransaction(transaction, userId: reportUserId, trigger: trigger, replaySession: session)
                }
            } else if let claim {
                // A recorded rejection must not block a later explicit restore.
                reportsGate.release(claim)
            }
            logger.error("Failed to report an observed transaction: " + error.message)
            // An unreachable backend must not swallow the update; a rejected
            // report stays silent.
            guard error.allowsLocalEntitlementsFallback else {
                return
            }

            reportFailed = true
        }

        // Only a reported transaction may be finished, and only when the SDK
        // owns the lifecycle — in Analytics mode the host app does.
        if !reportFailed && launchModeProvider.launchMode == .subscriptionManagement {
            await storeKitFacade.finish(transaction)
            if let id: String = transaction.id {
                recordSDKFinished(id)
            }
        }

        // Gates what the host sees, not the report: a relaunch re-delivers
        // every unfinished transaction, and the host must hear it once.
        let transactionId: String? = transaction.id
        if let transactionId, !claimForHost(transactionId) { return }

        let deferredPurchase: Qonversion.DeferredPurchase = await self.deferredPurchase(for: transaction, reportFailed: reportFailed)
        guard session == reportsGate.currentSession else {
            if let transactionId, isFinishedBySDK(transactionId) {
                await rebuildFinishedDeferredPurchase(transaction, publishEntitlements: true)
            } else if let transactionId {
                unclaim([transactionId])
            }
            return
        }
        // Marked heard only once it reaches a subscriber: an approval nobody
        // received must come back after the next launch.
        let scope = launchModeProvider.launchMode == .analytics ? reportUserId : nil
        let accepted = deferredPurchasesMulticast.yield(.init(session: session, value: deferredPurchase), scope: scope) { [weak self] in
            guard let transactionId else { return }

            self?.markHeardByHost(transactionId)
        }
        guard accepted else {
            if let transactionId { unclaim([transactionId]) }
            return
        }
        entitlementsMulticast.yield(.init(session: session, value: deferredPurchase.entitlements))
    }

    /// A refund or a family-sharing revocation. It is not a purchase: nothing
    /// is reported — the App Store server tells the backend about the refund —
    /// and no deferred purchase is emitted. The host learns about it from the
    /// recalculated entitlements published to ``entitlementsUpdates()``.
    private func processRevocation(of transaction: Qonversion.Transaction) async {
        if let id = transaction.id { reportsGate.discardObservation(id) }
        // Finished before the dedup gate below: an unfinished revocation is
        // re-delivered on every launch. In Analytics mode the host app owns
        // the lifecycle, exactly as for a purchase.
        if launchModeProvider.launchMode == .subscriptionManagement {
            await storeKitFacade.finish(transaction)
        }

        if let id: String = transaction.id {
            let revocationKey: String = Constants.revokedTransactionPrefix.rawValue + id
            guard claimForHost(revocationKey) else { return }

            // Recorded right away rather than on delivery: the snapshot below
            // is state a later resolve reproduces, so a revocation nobody
            // heard has nothing to come back for.
            markHeardByHost(revocationKey)
        }

        let session = reportsGate.currentSession
        // Whatever the fresh window holds was answered before the revocation.
        entitlementsManager.invalidateFreshBackendCache()

        let entitlements: [String: Qonversion.Entitlement]
        if let resolved: ResolvedEntitlements = try? await entitlementsManager.resolvedEntitlements() {
            entitlements = resolved.entitlements
        } else {
            entitlements = await entitlementsManager.localFallbackEntitlements(for: [transaction])
        }

        entitlementsMulticast.yield(.init(session: session, value: entitlements))
    }
}

// MARK: - UserChangedObserver

extension PurchasesManager: UserChangedObserver {

    var userChangeTeardownPriority: Int { UserChangeTeardownPriority.purchaseBookkeeping }

    func userDidChange() {
        // The reported-ids gate belongs to the previous user. Synchronous, so
        // it is ordered before any call following the user switch.
        reportsGate.reset()
        // Keep only the run committing this owner. An independent switch detaches both slots.
        clearRestoreTask()
        invalidateHistoricalSyncOperation()

        // Whatever waits for a future subscriber describes the previous user:
        // an access snapshot is invalid the moment the uid moves.
        entitlementsMulticast.clearBacklog()

        // Unfinished transactions remain eligible for StoreKit redelivery
        // to their owner. Never forward another account's Analytics event.
        // SDK-finished purchases cannot be redelivered by StoreKit, so
        // rebuild their pending events without the old entitlement snapshot.
        let scope = launchModeProvider.launchMode == .analytics ? userIdProvider.getUserId() : nil
        let undelivered = deferredPurchasesMulticast.clearBacklog(keepingLiveFor: scope).map(\.value)
        // The owner transition also expires the old fresh window for clients
        // that resolve entitlements during teardown.
        entitlementsManager.invalidateFreshBackendCache()
        var redeliverable: [String] = []
        for purchase in undelivered {
            guard let transactionId: String = purchase.transaction.id else { continue }

            guard isFinishedBySDK(transactionId) else {
                redeliverable.append(transactionId)
                continue
            }

            // Deliberately detached: the observer chain must not be blocked.
            let transaction: Qonversion.Transaction = purchase.transaction
            Task { [weak self] in
                await self?.rebuildFinishedDeferredPurchase(transaction)
            }
        }
        unclaim(redeliverable)

        // The refusals were answered for the previous user; the new one gets
        // its own attempt.
        clearRejectedTransactions()
    }

    private func rebuildFinishedDeferredPurchase(_ transaction: Qonversion.Transaction, publishEntitlements: Bool = false) async {
        guard let id = transaction.id, let rebuilt = await currentDeferredPurchase(transaction) else { return }
        deferredPurchasesMulticast.yield(rebuilt) { [weak self] in
            self?.markHeardByHost(id)
        }
        // Only an interrupted resolution owes both emissions. Rebuilding an
        // unclaimed purchase must not repeat a snapshot already delivered.
        if publishEntitlements {
            entitlementsMulticast.yield(.init(session: rebuilt.session, value: rebuilt.value.entitlements))
        }
    }

    private func currentDeferredPurchase(_ transaction: Qonversion.Transaction) async -> SessionValue<Qonversion.DeferredPurchase>? {
        // UserManager sends userDidChange synchronously on its actor. Reading
        // its snapshot waits for every cache observer to finish teardown.
        while !Task.isCancelled {
            let generation = reportsGate.currentSession
            let session = await userManager.identitySnapshot
            let rebuilt = await deferredPurchase(for: transaction, reportFailed: false)
            guard await userManager.identitySnapshot == session, reportsGate.currentSession == generation else { continue }
            return .init(session: generation, value: rebuilt)
        }
        return nil
    }

    private func unclaim(_ transactionIds: [String]) {
        guard !transactionIds.isEmpty else { return }

        surfacedLock.lock()
        defer { surfacedLock.unlock() }
        transactionIds.forEach { claimedTransactions.remove($0) }
    }
}

// MARK: - StoreKitFacadeDelegate

extension PurchasesManager: StoreKitFacadeDelegate {

    #if !os(watchOS) && !os(tvOS) && !os(visionOS)
    @available(iOS 16.4, macOS 14.4, *)
    func promoPurchaseIntent(_ intent: StoreKit.PurchaseIntent) {
        var offer: Qonversion.Product.SubscriptionOffer?
        if #available(iOS 18.0, macOS 15.0, *), let original = intent.offer, original.type == .winBack {
            offer = Qonversion.Product.SubscriptionOffer(originalOffer: original)
        }
        emitPromoPurchaseIntent(storeProductId: intent.product.id, winBackOffer: offer)
    }
    #endif

    /// The intent keys off the store product id, so no Qonversion product
    /// mapping is required.
    func emitPromoPurchaseIntent(storeProductId: String, winBackOffer: Qonversion.Product.SubscriptionOffer? = nil) {
        let intent = Qonversion.PromoPurchaseIntent(productId: storeProductId, winBackOffer: winBackOffer) { [weak self] options in
            guard let self else { throw QonversionError.initializationError() }

            return try await self.purchase(Qonversion.Product(qonversionId: storeProductId, storeId: storeProductId), options: options)
        }

        promoIntentsMulticast.yield(intent)
    }

    func transactionUpdated(_ transaction: Qonversion.Transaction) {
        // The host is notified in BOTH modes; only the lifecycle differs — in
        // Analytics mode the app owns it, otherwise the SDK finishes it.
        Task { [weak self] in
            guard let self else { return }

            await self.processObservedTransaction(transaction, userId: nil, trigger: .purchase)
        }
    }

    /// The source comes from the entitlements manager, never inferred from the
    /// absence of an error — its fallback path also answers successfully.
    private func deferredPurchase(for transaction: Qonversion.Transaction, reportFailed: Bool) async -> Qonversion.DeferredPurchase {
        if !reportFailed, let resolved: ResolvedEntitlements = try? await entitlementsManager.resolvedEntitlements() {
            return Qonversion.DeferredPurchase(transaction: transaction, entitlements: resolved.entitlements, entitlementsSource: resolved.source)
        }

        let calculated: [String: Qonversion.Entitlement] = await entitlementsManager.localFallbackEntitlements(for: [transaction])

        return Qonversion.DeferredPurchase(transaction: transaction, entitlements: calculated, entitlementsSource: .localCalculation)
    }
}

private extension Qonversion.Transaction {
    var paymentChain: String? { storeProductType == .autoRenewable ? originalId : nil }
}
