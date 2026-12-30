//
//  TransactionReportsGate.swift
//  Qonversion
//

import Foundation

/// Serializes transaction reporting across every path that can post the same
/// purchase: the launch sweep of unfinished transactions, the
/// Transaction.updates listener, and the offline replay of the requests queue
/// (which at launch runs concurrently with the sweep and may hold a queued
/// report for the very transaction the sweep is about to send).
///
/// The gate guards the POST, not the transaction's outcome. Reporting a
/// purchase is only one third of it: the SDK must also finish the StoreKit
/// transaction and surface one deferred purchase, and the replay does neither
/// — it is an HTTP resend with no StoreKit context. So a taken id is released
/// on every terminal outcome:
///
/// - the report failed — ``release(_:)``, the next attempt may retry it;
/// - the report was delivered — ``markReported(_:)``, which also records the
///   delivery so that a later path finishes and surfaces the transaction
///   through ``wasReported(_:)`` instead of posting it a second time.
///
/// A holder that produces the whole outcome itself (the purchases funnel) never
/// has to release: it keeps the id until ``reset()``.
///
/// ``release(_:)``, ``markReported(_:)`` and ``markDelivered(_:)`` belong to the
/// holder of the id and to the session it was taken in: after ``reset()`` they
/// do nothing, so an outcome that lands past a user switch cannot speak for the
/// new user's session.
///
/// One instance SDK-wide — see MiscAssembly.transactionReportsGate().
// @unchecked: the id sets are lock-guarded; synchronous on purpose — the reset
// on a user change must be ordered before the next restore call.
final class TransactionReportsGate: @unchecked Sendable {

    enum ReplayResult {
        case accepted(ownerId: String?)
        case rejected(since: Int)
        case blocked(since: Int)
    }

    typealias ReplayObserver = @Sendable (String, String, ReplayResult, Int) -> Void
    typealias Observation = @Sendable () async -> Void

    final class Claim: Sendable {
        fileprivate enum Kind {
            case report, replay, reservedObservation
        }

        fileprivate let transactionId: String
        fileprivate let kind: Kind
        let wasReported: Bool

        fileprivate init(transactionId: String, wasReported: Bool, kind: Kind) {
            self.kind = kind
            self.transactionId = transactionId
            self.wasReported = wasReported
        }
    }

    private let lock = NSLock()
    private var claims: [String: Claim] = [:]
    private var reportedIds: Set<String> = []
    // Restore can settle StoreKit without transmitting an archived payment's attribution.
    private var paymentIds: Set<String> = []

    private var replayObserver: ReplayObserver?
    private var pendingObservations: [String: Observation] = [:]
    private var session = 0
    private var paymentRetries: [UUID: Task<Void, Never>] = [:]

    // Unlike a live claim, this evidence belongs to the archive and survives
    // account switches. A recorded owner or an explicit restore takes priority.
    private var sharedPayments: LegacyPurchaseReportMigration.Payments = [:]
    private var legacyPayments: [String: LegacyPurchaseReportMigration.PendingPayment] = [:]

    func registerLegacyPayments(_ payments: [String: LegacyPurchaseReportMigration.PendingPayment]) {
        lock.withLock { legacyPayments = payments }
    }

    // A validated pair restricts automatic reporting even after both archive
    // entries were staged. Only the server can select an owner.
    func registerSharedPayments(_ payments: LegacyPurchaseReportMigration.Payments) {
        lock.withLock { sharedPayments = payments }
    }

    func sharedUsers(for transaction: Qonversion.Transaction) -> Set<String>? {
        guard let id = transaction.id, let payments = lock.withLock({ sharedPayments[id] }),
              payments.allSatisfy({ $0.matches(transaction) }) else { return nil }
        return Set(payments.map(\.userId))
    }

    func legacyOwner(of transaction: Qonversion.Transaction) -> String? {
        guard let id = transaction.id, let payment = lock.withLock({ legacyPayments[id] }),
              payment.matches(transaction) else { return nil }
        return payment.userId
    }

    // A throttled payment must outlive the launch pass but not a user reset.
    func schedulePaymentRetry(in expectedSession: Int, run: @escaping @Sendable () async -> Void) {
        lock.withLock {
            guard session == expectedSession else { return }
            let token = UUID()
            paymentRetries[token] = Task {
                await run()
                lock.withLock { paymentRetries[token] = nil }
            }
        }
    }

    // A verified payment can evict a just-staged row before the manager
    // releases its claim. Observe only during the synchronous queue transfer.
    private struct Payment: Hashable {
        let id: String
        let userId: String
    }
    // A restore can run alongside an observation, but the live request and
    // queue replay of the same restore must share one acknowledgement.
    struct Restore: Hashable {
        let id: String
        let userId: String
        let session: Int
        private let payload: Data

        init(id: String, userId: String, session: Int, body: Data) {
            self.id = id
            self.userId = userId
            self.session = session
            // JSONSerialization does not guarantee dictionary key order.
            if let object = try? JSONSerialization.jsonObject(with: body),
               let sorted = try? JSONSerialization.data(withJSONObject: object, options: .sortedKeys) {
                payload = sorted
            } else {
                payload = body
            }
        }
    }

    private var restores: [Restore: [AsyncThrowingStream<Void, Error>.Continuation]] = [:]

    // A nil stream elects the sender. Each follower has a separate stream
    // so cancelling it does not cancel the underlying request or its peers.
    func beginRestore(_ key: Restore) -> AsyncThrowingStream<Void, Error>? {
        lock.withLock {
            guard restores[key] != nil else {
                restores[key] = []
                return nil
            }
            return AsyncThrowingStream { restores[key]?.append($0) }
        }
    }

    func finishRestore(_ key: Restore, error: Error?) {
        let followers = lock.withLock { restores.removeValue(forKey: key) }
        followers?.forEach { $0.finish(throwing: error) }
    }

    var hasRestoreWaiter: Bool {
        lock.withLock { restores.values.contains { !$0.isEmpty } }
    }

    private var transfers: [Payment: Bool] = [:]

    func acceptedDuringTransfer(_ id: String, userId: String, transfer: () -> Void) -> Bool {
        let payment = Payment(id: id, userId: userId)
        lock.withLock { transfers[payment] = false }
        transfer()
        return lock.withLock { transfers.removeValue(forKey: payment) == true }
    }

    func acknowledgeLivePayment(_ id: String, userId: String) {
        let payment = Payment(id: id, userId: userId)
        lock.withLock {
            if transfers[payment] != nil { transfers[payment] = true }
        }
    }

    var currentSession: Int {
        lock.lock()
        defer { lock.unlock() }
        return session
    }

    /// Persist the backend decision while the replay still owns the id.
    func observeReplay(_ observer: @escaping ReplayObserver) {
        lock.lock()
        defer { lock.unlock() }
        replayObserver = observer
    }

    func tryTake(_ id: String) -> Claim? {
        take(id, kind: .report)
    }

    func tryTake(_ id: String, in session: Int) -> Claim? {
        take(id, kind: .report, in: session)
    }

    func tryTakeForReplay(_ id: String, in session: Int) -> Claim? {
        take(id, kind: .replay, in: session)
    }

    /// Never block an entire StoreKit sweep on one offline request. If the
    /// replay wins, retain one observation to complete the StoreKit lifecycle
    /// in this launch, after the backend has made a decision.
    func tryTakeForObservation(_ id: String, in session: Int, afterReplay: @escaping Observation) -> Claim? {
        take(id, kind: .report, in: session, afterReplay: afterReplay)
    }

    /// Only the parked callback can exchange its reservation for a live claim.
    /// Never fall back to a fresh take after a reset.
    func takeReservedObservation(_ id: String, in expectedSession: Int) -> Claim? {
        lock.lock()
        defer { lock.unlock() }
        guard session == expectedSession, let reservation = claims[id],
              reservation.kind == .reservedObservation else { return nil }
        let claim = Claim(transactionId: id, wasReported: reservation.wasReported, kind: .report)
        claims[id] = claim
        return claim
    }

    private func take(_ id: String, kind: Claim.Kind, in expectedSession: Int? = nil, afterReplay: Observation? = nil) -> Claim? {
        lock.lock()
        defer { lock.unlock() }
        guard expectedSession == nil || expectedSession == session else { return nil }
        if let holder = claims[id] {
            if holder.kind == .replay, let afterReplay {
                pendingObservations[id] = afterReplay
            }
            return nil
        }
        // A fresh live observation owns delivery now. Only a replay needs
        // the callback left by a throttled StoreKit observation.
        if afterReplay != nil { pendingObservations.removeValue(forKey: id) }
        let claim = Claim(transactionId: id, wasReported: reportedIds.contains(id), kind: kind)
        claims[id] = claim
        return claim
    }

    /// When a sweep reaches a throttled payment before its queued replay,
    /// leave the StoreKit work for that replay without holding the POST claim.
    func release(_ claim: Claim, afterReplay: Observation? = nil) {
        lock.lock()
        defer { lock.unlock() }
        guard claims[claim.transactionId] === claim else { return }
        claims.removeValue(forKey: claim.transactionId)
        // An unrelated restore or another throttled replay can release its
        // claim without taking responsibility for the pending StoreKit work.
        if let afterReplay { pendingObservations[claim.transactionId] = afterReplay }
    }

    /// A refund supersedes the pending positive observation, including the
    /// short handoff window between resolving a replay and running its callback.
    func discardObservation(_ id: String) {
        lock.lock()
        defer { lock.unlock() }
        pendingObservations.removeValue(forKey: id)
        if claims[id]?.kind == .reservedObservation { claims.removeValue(forKey: id) }
    }

    func completeReplay(_ claim: Claim, userId: String?, result: ReplayResult, isPayment: Bool = true) async {
        // Consume the caller's claim before invoking the observer. While it
        // persists the decision, observations can still park on this replay.
        let id = claim.transactionId
        let resolving = Claim(transactionId: id, wasReported: claim.wasReported, kind: .replay)
        let decision = lock.withLock { () -> (ReplayObserver?, Int)? in
            guard claims[id] === claim else { return nil }
            claims[id] = resolving
            return (replayObserver, session)
        }
        guard let (observer, generation) = decision else { return }
        // Observers can re-enter the gate. Pass the original generation so
        // bookkeeping can validate it under its own lock, outside this one.
        if let userId { observer?(id, userId, result, generation) }
        let resume = resolveReplay(resolving, result: result, isPayment: isPayment)
        await resume?()
    }

    /// Resume at most one sweep already waiting for this transaction.
    /// No new replay is scheduled. A reset invalidates the parked closure.
    func handOffFailedReplay(_ claim: Claim) async {
        let resume = resolveReplay(claim, result: nil, isPayment: false)
        await resume?()
    }

    private func resolveReplay(_ claim: Claim, result: ReplayResult?, isPayment: Bool) -> Observation? {
        lock.lock()
        defer { lock.unlock() }
        let id = claim.transactionId
        guard claims[id] === claim else { return nil }
        if case .accepted? = result {
            reportedIds.insert(id)
            if isPayment { paymentIds.insert(id) }
        }
        guard let observation = pendingObservations.removeValue(forKey: id) else {
            claims.removeValue(forKey: id)
            return nil
        }

        // Keep restore out until the parked observation re-enters the funnel.
        let reservation = Claim(transactionId: id, wasReported: reportedIds.contains(id), kind: .reservedObservation)
        claims[id] = reservation
        return { [self] in
            await observation()
            // Early exits leave the reservation unused. An exchanged claim
            // has a different identity and stays with the observation.
            release(reservation)
        }
    }

    /// The report reached the backend. Hands the id back so a path that can
    /// finish and surface the transaction may take it, while
    /// ``wasReported(_:)`` keeps that path from posting the purchase again.
    func markReported(_ claim: Claim, isPayment: Bool = true) {
        lock.lock()
        defer { lock.unlock() }
        guard claims[claim.transactionId] === claim else { return }
        reportedIds.insert(claim.transactionId)
        if isPayment { paymentIds.insert(claim.transactionId) }
        claims.removeValue(forKey: claim.transactionId)
    }

    /// The report reached the backend, but the id stays taken: for the holder
    /// that produces the whole outcome itself and never hands the transaction
    /// over. Only ``wasReported(_:)`` learns anything from it.
    func markDelivered(_ claim: Claim) {
        lock.lock()
        defer { lock.unlock() }
        guard claims[claim.transactionId] === claim else { return }
        reportedIds.insert(claim.transactionId)
        paymentIds.insert(claim.transactionId)
    }

    func wasPaymentReported(_ id: String) -> Bool {
        lock.withLock { paymentIds.contains(id) }
    }

    /// True when this transaction's report already reached the backend in this
    /// session — the caller still owes it a finish and a deferred purchase.
    func wasReported(_ id: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return reportedIds.contains(id)
    }

    /// The new user's restore must re-report everything: the gate belongs to
    /// the reporting session of one user.
    func reset() {
        lock.lock()
        let retries = paymentRetries
        paymentRetries.removeAll()
        session &+= 1
        pendingObservations.removeAll()
        claims.removeAll()
        reportedIds.removeAll()
        paymentIds.removeAll()
        lock.unlock()
        for retry in retries.values { retry.cancel() }
    }
}
