//
//  RequestProcessor.swift
//  Qonversion
//
//  Created by Suren Sarkisyan on 06.02.2024.
//

import Foundation

// @unchecked: the processor holds no mutable state of its own; every
// dependency is thread-safe.
class RequestProcessor: RequestProcessorInterface, @unchecked Sendable {
    let baseURL: String
    let networkProvider: NetworkProviderInterface
    let headersBuilder: HeadersBuilderInterface
    let errorHandler: NetworkErrorHandlerInterface
    let decoder: ResponseDecoderInterface
    let retriableRequestKinds: [Request.Kind]
    let requestsStorage: RequestsStorageInterface
    let rateLimiter: RateLimiterInterface
    private let delayCalculator: IncrementalDelayCalculator
    private let transportRetryDelayCeiling: TimeInterval
    private let monotonicNanoseconds: @Sendable () -> UInt64
    /// Shared with the purchases manager: the launch replay and the
    /// unfinished-transaction sweep run concurrently and must not both post
    /// the same purchase.
    let reportsGate: TransactionReportsGate
    /// Shared with every other processor of the Qonversion target.
    let criticalErrorLatch: CriticalErrorLatch
    private let userIdProvider: UserIdProvider?
    private let transactionAccess: TransactionAccess?

    var criticalError: QonversionError? {
        return criticalErrorLatch.error
    }

    init(baseURL: String, networkProvider: NetworkProviderInterface, headersBuilder: HeadersBuilderInterface, errorHandler: NetworkErrorHandlerInterface, decoder: ResponseDecoderInterface, retriableRequestKinds: [Request.Kind], requestsStorage: RequestsStorageInterface, rateLimiter: RateLimiterInterface, delayCalculator: IncrementalDelayCalculator = IncrementalDelayCalculator(), transportRetryDelayCeiling: TimeInterval = RequestProcessor.defaultTransportRetryDelayCeiling, reportsGate: TransactionReportsGate = TransactionReportsGate(), criticalErrorLatch: CriticalErrorLatch = CriticalErrorLatch(), userIdProvider: UserIdProvider? = nil, transactionAccess: TransactionAccess? = nil, monotonicNanoseconds: @escaping @Sendable () -> UInt64 = { clock_gettime_nsec_np(CLOCK_MONOTONIC) }) {
        self.baseURL = baseURL
        self.networkProvider = networkProvider
        self.headersBuilder = headersBuilder
        self.errorHandler = errorHandler
        self.decoder = decoder
        self.retriableRequestKinds = retriableRequestKinds
        self.requestsStorage = requestsStorage
        self.rateLimiter = rateLimiter
        self.delayCalculator = delayCalculator
        self.transportRetryDelayCeiling = transportRetryDelayCeiling
        self.monotonicNanoseconds = monotonicNanoseconds
        self.reportsGate = reportsGate
        self.criticalErrorLatch = criticalErrorLatch
        self.userIdProvider = userIdProvider
        self.transactionAccess = transactionAccess
    }

    /// Replays pending writes with fresh headers. A purchase leaves the
    /// queue only after a decoded acknowledgement or a terminal verdict.
    /// The shared gate hands the outcome to any waiting StoreKit sweep.
    @discardableResult
    func processStoredRequests() -> Task<Void, Never>? {
        guard criticalError == nil else { return nil }

        let generation: Int = requestsStorage.cleanGeneration
        let requests = requestsStorage.fetchRequests()
        guard !requests.isEmpty else { return nil }

        // Seed the ownership journal before launching the parallel sweep,
        // including older queues and a restored project partition.
        let knownOwners = transactionAccess?.snapshot().owners ?? [:]
        for stored in requests {
            if let id = stored.transactionId, knownOwners[id] == nil {
                bindPurchase(stored)
            }
        }

        // Strong capture on purpose: the caller does not retain this
        // processor, and a weak capture would let it deallocate before the
        // task runs — the replay would silently do nothing. The task holds
        // the processor exactly until the replay finishes.
        return Task {
            // A cold-start purchase depends on its original UID, even if an
            // auxiliary createUser request was evicted or cleared by identify.
            let coldUsers = Set(requests.filter(\.requiresUserCreation).compactMap(\.purchaseUserId))
            var readyUsers = Set<String>()
            var creationKeys = Set<String>()
            for uid in coldUsers {
                guard self.criticalError == nil else { return }
                let creation = Request.createUser(body: ["id": uid])
                guard let key = creation.replayDedupKey else { continue }
                creationKeys.insert(key)
                do {
                    try await self.process(request: creation, responseType: Qonversion.User.self, trigger: .initialization)
                } catch {
                    guard (error as? QonversionError)?.apiCode == "already_exists" else { continue }
                }
                readyUsers.insert(uid)
                if let original = requests.first(where: { $0.dedupKey == key }) {
                    self.requestsStorage.remove(original)
                }
            }

            // The gate still owns each claim until the parked StoreKit work
            // takes it. Drain the HTTP queue without waiting for a finish,
            // entitlement lookup, or a retry initiated by that observation.
            var completions: [Task<Void, Never>] = []
            let gate = self.reportsGate
            for stored in requests {
                guard self.criticalError == nil else { break }
                guard stored.isPurchaseReport || self.requestsStorage.cleanGeneration == generation else { continue }
                if let key = stored.dedupKey, creationKeys.contains(key) { continue }
                if stored.requiresUserCreation {
                    guard let uid = stored.purchaseUserId, readyUsers.contains(uid) else { continue }
                    // Staging and user creation can outlive a restore or a
                    // terminal rejection. Never post that stale assignment.
                    if let id = stored.transactionId, let state = self.transactionAccess?.snapshot(), state.excludes(id, userId: uid) {
                        if state.denials.contains(id) { self.requestsStorage.remove(stored) }
                        continue
                    }
                }
                // The snapshot is not the queue: another path (the launch
                // sweep delivering the same purchase, a live report
                // superseding a queued copy) may have removed this entry while
                // the previous ones were in flight.
                guard self.requestsStorage.fetchRequests().contains(stored) else { continue }
                guard let url = URL(string: stored.url) else {
                    self.requestsStorage.remove(stored)
                    continue
                }

                // A purchase report is owned by whoever takes its transaction
                // id first — here or in the unfinished-transaction sweep that
                // initialize() starts alongside this replay. Entries queued by
                // an older build carry no transaction id; those rely on the
                // presence check above, which the sweep triggers by evicting
                // the queued copy when its own report is delivered.
                // An older user's report still goes to its original endpoint,
                // but cannot mark a claim delivered in the active user's gate.
                let replaySession = self.reportsGate.currentSession
                let isCurrentUser = self.userIdProvider == nil || stored.purchaseUserId == self.userIdProvider?.getUserId()
                let transactionId = isCurrentUser ? stored.transactionId : nil
                let claim = transactionId.flatMap { self.reportsGate.tryTakeForReplay($0, in: replaySession) }
                if transactionId != nil && claim == nil {
                    continue
                }
                if let claim, claim.wasReported {
                    // A live send beat our queue snapshot. Preserve its owner
                    // and wake any sweep that arrived after we took the claim.
                    self.requestsStorage.remove(stored)
                    completions.append(Task { await gate.completeReplay(claim, userId: nil, result: .accepted(ownerId: nil)) })
                    continue
                }

                var urlRequest = URLRequest(url: url, timeoutInterval: Self.transportBudget)
                urlRequest.httpMethod = stored.method
                urlRequest.httpBody = stored.body
                self.headersBuilder.addHeaders(to: &urlRequest)
                urlRequest.addValue("\(stored.attempt + 1)", forHTTPHeaderField: Self.attemptHeader)
                if let trigger: String = stored.trigger {
                    urlRequest.addValue(trigger, forHTTPHeaderField: Self.triggerHeader)
                }

                do {
                    let (data, urlResponse) = try await self.networkProvider.send(request: urlRequest)
                    let responseError: QonversionError? = self.errorHandler.extractError(from: urlResponse, body: data)

                    // Checked before the entry is touched: a revoked project key
                    // stops the replay with the queue intact, so the entries
                    // wait for a launch where the key works again.
                    if let responseError, responseError.type == .critical {
                        if let claim {
                            self.reportsGate.release(claim)
                        }
                        self.criticalErrorLatch.latch(responseError)
                        break
                    }

                    // For a purchase, a bad request body or a missing user
                    // is not a verdict on the transaction. Preserve it for
                    // retry and never let the sweep infer success from a 4xx.
                    let statusCode = (urlResponse as? HTTPURLResponse)?.statusCode ?? 0
                    let accepted = (200..<300).contains(statusCode) && responseError == nil
                    let rejected = responseError?.isUnacceptablePurchase == true
                    if Self.isRetriableStatusCode(statusCode) || (stored.isPurchaseReport && !accepted && !rejected) {
                        self.bumpAttempt(of: stored, ifGenerationIs: generation)
                        if let claim {
                            if statusCode >= 500 {
                                completions.append(Task { await gate.handOffFailedReplay(claim) })
                            } else {
                                // Respect throttling and avoid repeating a
                                // malformed request against the same server.
                                self.reportsGate.release(claim)
                            }
                        }
                    } else {
                        // An optional owner is valid only inside a decoded
                        // response. A decoding failure follows the retry path,
                        // even for another UID's report with no active claim.
                        let ownerId = stored.isPurchaseReport && accepted
                            ? try self.decoder.decode(PurchaseReportResponse.self, from: data).userId
                            : nil
                        let result: TransactionReportsGate.ReplayResult = rejected ? .rejected : .accepted(ownerId: ownerId)
                        // A previous UID has no claim, or lost its claim while
                        // awaiting HTTP. Its durable outcome is independent of
                        // the current user's StoreKit callbacks.
                        if let id = stored.transactionId, let userId = stored.purchaseUserId {
                            try self.transactionAccess?.recordReplay(id, reportedBy: userId, result: result)
                        }
                        self.requestsStorage.remove(stored)
                        if let claim {
                            let userId = stored.purchaseUserId
                            completions.append(Task { await gate.completeReplay(claim, userId: userId, result: result) })
                        }
                    }
                } catch {
                    // Kept in the queue for the next session.
                    self.bumpAttempt(of: stored, ifGenerationIs: generation)
                    if let claim {
                        if Self.isTransportFailure(error) {
                            completions.append(Task { await gate.handOffFailedReplay(claim) })
                        } else {
                            self.reportsGate.release(claim)
                        }
                    }
                }
            }
            // Keep the replay task joinable until every scheduled callback
            // finishes, including when a later request trips the latch.
            for completion in completions { await completion.value }
        }
    }
    
    static func isRetriableStatusCode(_ statusCode: Int) -> Bool {
        return statusCode >= 500 || statusCode == 429
    }

    /// Requests the SDK emits on its own schedule, which the host cannot spam.
    /// Offer signing is deliberately not here: it is public API, so its rate is
    /// the host's to set.
    static let rateLimitExemptKinds: [Request.Kind] = [.sendProperties]

    static let attemptHeader: String = "Attempt"
    static let triggerHeader: String = "Trigger"

    func enqueueForUserCreation(_ request: Request, trigger: RequestTrigger) {
        guard request.replayTransactionId != nil, let urlRequest = request.convertToURLRequest(baseURL) else { return }
        queueForReplay(request, as: urlRequest, trigger: trigger, attempt: 0, ifGenerationIs: requestsStorage.cleanGeneration, requiresUserCreation: true)
    }

    private func bindPurchase(_ stored: StoredRequest) {
        if let id = stored.transactionId, let userId = stored.purchaseUserId {
            transactionAccess?.bindIfUnknown(id, to: userId)
        }
    }

    /// `attempt` is how many sends the request already cost, so the replay
    /// continues the Attempt sequence; `generation` pins the entry to the user
    /// it was made for, so a user switch landing in between is not undone.
    private func queueForReplay(_ request: Request, as urlRequest: URLRequest, trigger: RequestTrigger?, attempt: Int, ifGenerationIs generation: Int, requiresUserCreation: Bool = false) {
        let stored = StoredRequest(
            url: urlRequest.url?.absoluteString ?? "",
            method: urlRequest.httpMethod ?? "POST",
            body: urlRequest.httpBody,
            dedupKey: request.replayDedupKey,
            trigger: trigger?.rawValue,
            attempt: attempt,
            transactionId: request.replayTransactionId,
            requiresUserCreation: requiresUserCreation
        )

        bindPurchase(stored)
        requestsStorage.append(stored, ifGenerationIs: generation)
    }

    /// Records one more failed send of a queued request, so the next replay
    /// reports the true attempt number. Keep the original account and
    /// user-creation prerequisite across failed attempts.
    private func bumpAttempt(of stored: StoredRequest, ifGenerationIs generation: Int) {
        let updated = StoredRequest(
            url: stored.url,
            method: stored.method,
            body: stored.body,
            dedupKey: stored.dedupKey,
            trigger: stored.trigger,
            attempt: stored.attempt + 1,
            transactionId: stored.transactionId,
            requiresUserCreation: stored.requiresUserCreation
        )
        // One atomic step: a check followed by a separate remove and append
        // leaves two windows for a clean() to be undone.
        requestsStorage.replace(stored, with: updated, ifGenerationIs: generation)
    }

    func process<T>(request: Request, responseType: T.Type, trigger: RequestTrigger?) async throws -> T where T : Decodable {
        if let error = criticalError {
            // Queued before refusing, so data the store already charged for
            // survives a latched key. Reads carry nothing and are just refused.
            if retriableRequestKinds.contains(request.kind), let urlRequest: URLRequest = request.convertToURLRequest(baseURL) {
                // Nothing was sent, so the replay must report attempt 1.
                queueForReplay(request, as: urlRequest, trigger: trigger, attempt: 0, ifGenerationIs: requestsStorage.cleanGeneration)
            }

            throw error
        }

        if !Self.rateLimitExemptKinds.contains(request.kind) {
            if let rateLimitError: QonversionError = rateLimiter.validateRateLimit(for: request) {
                throw rateLimitError
            }
        }

        guard var urlRequest: URLRequest = request.convertToURLRequest(baseURL) else {
            throw QonversionError(type: .invalidRequest)
        }
        headersBuilder.addHeaders(to: &urlRequest)
        if let trigger {
            urlRequest.addValue(trigger.rawValue, forHTTPHeaderField: Self.triggerHeader)
        }

        // A user switch while in flight invalidates auxiliary retries.
        // Purchases stay bound to the reporting UID across a switch.
        let generation: Int = requestsStorage.cleanGeneration

        // The in-session retries already burned attempts against this request;
        // a copy queued afterwards must continue that count, not restart it,
        // or the Attempt header lies to the backend on every replay.
        let attemptsMade = AttemptCounter()

        let responseBody: Data
        let error: QonversionError?
        let responseCode: Int
        do {
            let (data, urlResponse) = try await sendWithTransportRetries(urlRequest, attemptsMade: attemptsMade)
            error = errorHandler.extractError(from: urlResponse, body: data)
            responseBody = data
            responseCode = (urlResponse as? HTTPURLResponse)?.statusCode ?? 0
        } catch {
            // Only a transport failure proves the request never reached the
            // backend. A cancelled send may well have been processed, so
            // queueing it would report the same purchase twice (ObjC parity:
            // QNAPIClient.m queued strictly on [QNUtils isConnectionError:]).
            let isTransportFailure: Bool = Self.isTransportFailure(error)
            if isTransportFailure, retriableRequestKinds.contains(request.kind) {
                queueForReplay(request, as: urlRequest, trigger: trigger, attempt: attemptsMade.total, ifGenerationIs: generation)
            }
            // Named for what it is, so the host can branch on "offline"
            // instead of on a broken response.
            let type: QonversionErrorType = isTransportFailure ? .networkConnectionFailed : .invalidResponse
            throw QonversionError(type: type, error: error)
        }

        guard error == nil else {
            let latchesCriticalError: Bool = error?.type == .critical
            if let error, latchesCriticalError {
                criticalErrorLatch.latch(error)
            }

            // The backend did not process the request (5xx/429) — persist
            // retriable ones for the offline replay, like transport failures.
            // A revoked key (401/402/403) is queued too: every request AFTER
            // the latch is, and the one that tripped it carries data the store
            // already charged for.
            // A nested purchase endpoint can also time out or reference a
            // user/product the backend has not received yet.
            let pendingPurchase = request.replayTransactionId != nil && (responseCode == 404 || responseCode == 408)
            if (Self.isRetriableStatusCode(responseCode) || latchesCriticalError || pendingPurchase) && retriableRequestKinds.contains(request.kind) {
                queueForReplay(request, as: urlRequest, trigger: trigger, attempt: attemptsMade.total, ifGenerationIs: generation)
            }

            throw error!
        }
        
        // A proxy can answer 200 with HTML, an error envelope, or a
        // truncated response. Keep the signed report until the backend
        // acknowledges it, even if a caller discards the response model.
        let result: T
        do {
            if request.kind == .createPurchase {
                guard (200..<300).contains(responseCode) else { throw QonversionError(type: .invalidResponse) }
                if T.self != PurchaseReportResponse.self {
                    _ = try decoder.decode(PurchaseReportResponse.self, from: responseBody)
                }
            }

            // No-response endpoints tolerate an empty success body.
            if T.self is EmptyApiResponse.Type && (responseCode == ResponseCode.noContent.rawValue || ((200...299).contains(responseCode) && responseBody.isEmpty)) {
                return EmptyApiResponse() as! T
            }
            result = try decoder.decode(responseType, from: responseBody)
        } catch {
            if request.replayTransactionId != nil && retriableRequestKinds.contains(request.kind) {
                queueForReplay(request, as: urlRequest, trigger: trigger, attempt: attemptsMade.total, ifGenerationIs: generation)
            }
            throw QonversionError(type: .invalidResponse, error: error)
        }

        // Evict only the original UID's exact transaction. A successful
        // delivery for another account is not proof this one was processed.
        if case let .createPurchase(userId, _, _, _) = request, let transactionId = request.replayTransactionId {
            let dedupKey = request.replayDedupKey
            requestsStorage.removeAll { stored in
                guard stored.purchaseUserId == userId else { return false }
                if let storedId = stored.transactionId {
                    return storedId == transactionId
                }
                // Builds predating the dedicated transactionId field.
                return stored.dedupKey == dedupKey
            }
        }

        return result
    }

    // MARK: - Transport retries

    /// How many times a connection-class failure is resent inside the call that
    /// produced it — four sends in total, the first one included. Matches the
    /// ObjC client, which resent up to three times (QNAPIClient.m:523-551,
    /// `tryCount < 3`) before giving up and handing the request to the offline
    /// queue.
    static let maxTransportRetries: Int = 3

    // A caller waiting for the offline fallback shares one budget across all
    // attempts, including the backoff between connection failures.
    static let transportBudget: TimeInterval = 15

    /// The in-session backoff is capped: the caller is usually blocked on this
    /// request (a purchase report, a paywall load), so a network that is
    /// genuinely down must fail fast enough to be handled, not hang the flow.
    /// The ObjC client retried with no delay at all.
    static let defaultTransportRetryDelayCeiling: TimeInterval = 2

    /// Counts the sends one process() call made, so a request queued after the
    /// in-session retries continues the true attempt sequence.
    // @unchecked: the counter is lock-guarded; the retry loop and the caller
    // touch it from the same task, the lock is belt and braces.
    final class AttemptCounter: @unchecked Sendable {

        private let lock = NSLock()
        private var _total: Int = 0

        var total: Int {
            lock.lock()
            defer { lock.unlock() }
            return max(_total, 1)
        }

        func record(_ attempt: Int) {
            lock.lock()
            _total = max(_total, attempt)
            lock.unlock()
        }
    }

    /// A failure with no response at all: the request never reached the
    /// backend, so resending it cannot duplicate anything. The connection-class
    /// URLErrors, plus the extra codes the ObjC client also treated as "no
    /// transport" (QNUtils.m:106-116).
    static func isTransportFailure(_ error: Error) -> Bool {
        guard let urlError = error as? URLError else { return false }

        switch urlError.code {
        case .notConnectedToInternet, .timedOut, .networkConnectionLost, .cannotConnectToHost, .dnsLookupFailed,
             .callIsActive, .dataNotAllowed,
             // CFNetwork reports an offline name lookup as -1003 far more often
             // than as -1006, and a TLS handshake that never completed carries
             // no response either.
             .cannotFindHost, .secureConnectionFailed:
            return true
        default:
            return false
        }
    }

    /// Retries ONLY when no response was received. Once the backend answered —
    /// with any status — the request is delivered and resending it would
    /// duplicate the work; those statuses are handled by the caller and, for
    /// the retriable kinds, by the offline queue.
    ///
    /// The rate limiter and the critical-error latch are deliberately outside
    /// this loop: a retry is not a new call.
    private func sendWithTransportRetries(_ request: URLRequest, attemptsMade: AttemptCounter) async throws -> (Data, URLResponse) {
        var attempt: Int = 1
        var attemptedRequest: URLRequest = request
        let start = monotonicNanoseconds()
        func remainingBudget() -> TimeInterval {
            let elapsed = monotonicNanoseconds() - start
            return Self.transportBudget - TimeInterval(elapsed) / 1_000_000_000
        }

        while true {
            let remaining = remainingBudget()
            guard remaining > 0 else { throw URLError(.timedOut) }
            attemptedRequest.timeoutInterval = min(remaining, Self.transportBudget)
            // Like the ObjC client, the backend is told which attempt this is.
            attemptedRequest.setValue("\(attempt)", forHTTPHeaderField: Self.attemptHeader)
            attemptsMade.record(attempt)

            do {
                return try await networkProvider.send(request: attemptedRequest)
            } catch let transportError {
                guard attempt <= Self.maxTransportRetries, Self.isTransportFailure(transportError), remainingBudget() > 0 else { throw transportError }

                do {
                    try await waitBeforeRetry(number: attempt, remaining: remainingBudget())
                } catch {
                    // Cancelled while backing off: surface the transport
                    // failure rather than the CancellationError, or the host
                    // loses its "offline" branch and the local fallback.
                    throw transportError
                }
                attempt += 1
            }
        }
    }

    private func waitBeforeRetry(number: Int, remaining: TimeInterval) async throws {
        guard transportRetryDelayCeiling > 0 else { return }

        let calculated: Int = delayCalculator.countDelay(minDelay: 0, retriesCount: number)
        let delay: TimeInterval = min(TimeInterval(calculated), transportRetryDelayCeiling, remaining)
        guard delay > 0 else { return }

        try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
    }
}
