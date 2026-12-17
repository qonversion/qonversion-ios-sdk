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
        case rejected
    }

    typealias ReplayObserver = @Sendable (String, String, ReplayResult) -> Void
    typealias Observation = @Sendable () async -> Void

    final class Claim: Sendable {
        fileprivate let transactionId: String
        fileprivate let isReplay: Bool
        let wasReported: Bool

        fileprivate init(transactionId: String, wasReported: Bool, isReplay: Bool) {
            self.isReplay = isReplay
            self.transactionId = transactionId
            self.wasReported = wasReported
        }
    }

    private let lock = NSLock()
    private var claims: [String: Claim] = [:]
    private var reportedIds: Set<String> = []

    private var replayObserver: ReplayObserver?
    private var pendingObservations: [String: Observation] = [:]
    private var session = 0

    var currentSession: Int {
        lock.lock()
        defer { lock.unlock() }
        return session
    }

    /// The observer only persists the backend decision. It runs synchronously
    /// before the next claimant can see the id and must not re-enter the gate.
    func observeReplay(_ observer: @escaping ReplayObserver) {
        lock.lock()
        defer { lock.unlock() }
        replayObserver = observer
    }

    func tryTake(_ id: String) -> Claim? {
        take(id, isReplay: false)
    }

    func tryTake(_ id: String, in session: Int) -> Claim? {
        take(id, isReplay: false, in: session)
    }

    func tryTakeForReplay(_ id: String, in session: Int) -> Claim? {
        take(id, isReplay: true, in: session)
    }

    /// Never block an entire StoreKit sweep on one offline request. If the
    /// replay wins, retain one observation to complete the StoreKit lifecycle
    /// in this launch, after the backend has made a decision.
    func tryTakeForObservation(_ id: String, in session: Int, afterReplay: @escaping Observation) -> Claim? {
        take(id, isReplay: false, in: session, afterReplay: afterReplay)
    }

    private func take(_ id: String, isReplay: Bool, in expectedSession: Int? = nil, afterReplay: Observation? = nil) -> Claim? {
        lock.lock()
        defer { lock.unlock() }
        guard expectedSession == nil || expectedSession == session else { return nil }
        if let holder = claims[id] {
            if holder.isReplay, let afterReplay {
                pendingObservations[id] = afterReplay
            }
            return nil
        }
        let claim = Claim(transactionId: id, wasReported: reportedIds.contains(id), isReplay: isReplay)
        claims[id] = claim
        return claim
    }

    func release(_ claim: Claim) {
        lock.lock()
        defer { lock.unlock() }
        guard claims[claim.transactionId] === claim else { return }
        claims.removeValue(forKey: claim.transactionId)
        pendingObservations.removeValue(forKey: claim.transactionId)
    }

    func completeReplay(_ claim: Claim, userId: String?, result: ReplayResult) async {
        let resume = resolveReplay(claim, userId: userId, result: result)
        await resume?()
    }

    /// Resume at most one sweep already waiting for this transaction.
    /// No new replay is scheduled. A reset invalidates the parked closure.
    func handOffFailedReplay(_ claim: Claim) async {
        let resume = resolveReplay(claim, userId: nil, result: nil)
        await resume?()
    }

    private func resolveReplay(_ claim: Claim, userId: String?, result: ReplayResult?) -> Observation? {
        lock.lock()
        defer { lock.unlock() }
        let id = claim.transactionId
        guard claims[id] === claim else { return nil }
        if let userId, let result {
            replayObserver?(id, userId, result)
        }
        if case .accepted? = result {
            reportedIds.insert(id)
        }
        claims.removeValue(forKey: id)
        return pendingObservations.removeValue(forKey: id)
    }

    /// The report reached the backend. Hands the id back so a path that can
    /// finish and surface the transaction may take it, while
    /// ``wasReported(_:)`` keeps that path from posting the purchase again.
    func markReported(_ claim: Claim) {
        lock.lock()
        defer { lock.unlock() }
        guard claims[claim.transactionId] === claim else { return }
        reportedIds.insert(claim.transactionId)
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
        defer { lock.unlock() }
        session &+= 1
        pendingObservations.removeAll()
        claims.removeAll()
        reportedIds.removeAll()
    }
}
