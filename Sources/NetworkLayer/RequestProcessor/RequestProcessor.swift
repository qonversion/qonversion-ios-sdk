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
        // Ready work goes first. A throttled transaction must not stall other payments.
        let requests = requestsStorage.fetchRequests().sorted {
            ($0.retry?.after ?? .distantPast) < ($1.retry?.after ?? .distantPast)
        }
        guard !requests.isEmpty else { return nil }

        // Seed the ownership journal before launching the parallel sweep,
        // including older queues and a restored project partition.
        let knownOwners = transactionAccess?.snapshot().owners ?? [:]
        for stored in requests {
            if let id = stored.ownershipTransactionId, knownOwners[id] == nil {
                bindPurchase(stored)
            }
        }

        return replay(requests, generation: generation, retriesLeft: 2)
    }

    private func replay(_ requests: [StoredRequest], generation: Int, retriesLeft: Int,
                        retrySession: Int? = nil) -> Task<Void, Never>? {
        let run: @Sendable () async -> Void = {
            // A cold-start purchase depends on its original UID, even if an
            // auxiliary createUser request was evicted or cleared by identify.
            let coldUsers = Set(requests.filter(\.requiresUserCreation).compactMap(\.purchaseUserId))
            var readyUsers = Set<String>()
            var creationKeys = Set<String>()
            for uid in coldUsers {
                // A scheduled retry already passed user creation in this session.
                if retrySession != nil { readyUsers.insert(uid); continue }
                guard !Task.isCancelled, self.criticalError == nil else { return }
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
            var pending = Array(requests.reversed())
            while let snapshot = pending.popLast() {
                guard !Task.isCancelled, self.criticalError == nil else { break }
                if let retrySession, gate.currentSession != retrySession || self.requestsStorage.cleanGeneration != generation { break }
                // Retry-After or a user prerequisite may have changed without
                // replacing the proof. A different payload or attempt is new work.
                guard let stored = self.requestsStorage.fetchRequests().first(where: { $0.matchesReplay(snapshot) }) else { continue }
                if let deadline = stored.retry?.after, deadline > Date() {
                    let next = pending.last
                    pending.append(stored)
                    if let next, (next.retry?.after ?? .distantPast) < deadline {
                        pending.sort { ($0.retry?.after ?? .distantPast) > ($1.retry?.after ?? .distantPast) }
                    } else {
                        let delay = min(max(deadline.timeIntervalSinceNow, 0), 86_400)
                        do { try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
                        catch { break }
                    }
                    continue
                }
                guard stored.isPurchaseReport || self.requestsStorage.cleanGeneration == generation else { continue }
                if let key = stored.dedupKey, creationKeys.contains(key) { continue }
                if stored.requiresUserCreation {
                    guard let uid = stored.purchaseUserId, readyUsers.contains(uid) else { continue }
                    // Staging and user creation can outlive a restore or a
                    // terminal rejection. Never post that stale assignment.
                    if let id = stored.transactionId, let state = self.transactionAccess?.snapshot(),
                       stored.legacyReportOnly ? state.blocksReport(id, userId: uid) : state.excludes(id, userId: uid) {
                        if state.denials.contains(id) { self.requestsStorage.remove(stored) }
                        continue
                    }
                }
                guard let url = self.replayURL(for: stored) else {
                    // Unknown routes must never receive the current credentials.
                    if !stored.isPurchaseReport { self.requestsStorage.remove(stored) }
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
                var restore: TransactionReportsGate.Restore?
                var restoreError: Error?
                if stored.operation == .restore, let id = stored.transactionId,
                   let uid = stored.purchaseUserId, let body = stored.body {
                    let key = TransactionReportsGate.Restore(id: id, userId: uid, session: replaySession, body: body)
                    guard gate.beginRestore(key) == nil else { continue }
                    restore = key
                }
                defer {
                    if let restore { gate.finishRestore(restore, error: restoreError) }
                }
                // A live send can remove this row while we acquire the slot.
                if restore != nil && !self.requestsStorage.fetchRequests().contains(stored) {
                    pending.append(stored)
                    restoreError = CancellationError()
                    continue
                }
                let isCurrentUser = self.userIdProvider == nil || stored.purchaseUserId == self.userIdProvider?.getUserId()
                // History cannot acknowledge a payment or take its StoreKit claim.
                let transactionId = isCurrentUser && stored.operation != .history ? stored.transactionId : nil
                let claim = transactionId.flatMap { self.reportsGate.tryTakeForReplay($0, in: replaySession) }
                if transactionId != nil && claim == nil && stored.operation != .restore {
                    continue
                }
                let state = stored.isPurchaseReport ? self.transactionAccess?.snapshot() : nil
                if stored.operation == .payment, let id = stored.transactionId {
                    if let retrySession, !isCurrentUser || replaySession != retrySession ||
                        self.requestsStorage.cleanGeneration != generation || Task.isCancelled {
                        if let claim { gate.release(claim) }
                        continue
                    }
                    if stored.retry != nil, !stored.legacyReportOnly, let owner = state?.owners[id], owner != stored.purchaseUserId {
                        if let claim { gate.release(claim) }
                        continue
                    }
                    // A concurrent pass may have advanced the row before our claim.
                    if !self.requestsStorage.fetchRequests().contains(stored) {
                        if let claim { gate.release(claim) }
                        pending.append(stored)
                        continue
                    }
                }
                let revision = state?.revision(stored.ownershipTransactionId ?? stored.transactionId) ?? 0
                if stored.operation != .restore, let id = stored.ownershipTransactionId, let uid = stored.purchaseUserId,
                   state?.blocksReport(id, userId: uid) == true {
                    self.requestsStorage.remove(stored)
                    if let claim { gate.release(claim) }
                    continue
                }
                if let claim, claim.wasReported, stored.operation == .payment,
                   let id = stored.transactionId, gate.wasPaymentReported(id) {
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

                    restoreError = responseError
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
                    if !accepted && responseError == nil { restoreError = QonversionError(type: .invalidResponse) }
                    let blocked = stored.isPurchaseReport && responseError?.blocksAutomaticPurchaseReport == true
                    let rejected = responseError?.isUnacceptablePurchase == true || blocked
                    if Self.isRetriableStatusCode(statusCode) || (stored.isPurchaseReport && !accepted && !rejected) {
                        let retry = stored.isPurchaseReport ? self.purchaseRetry(urlResponse, attempt: stored.attempt + 1) : nil
                        if statusCode == 429, stored.operation == .payment, !stored.legacyReportOnly,
                           let id = stored.transactionId, let userId = stored.purchaseUserId {
                            self.transactionAccess?.throttle(id, userId: userId, since: revision)
                        }
                        let updated = self.bumpAttempt(of: stored, ifGenerationIs: generation, retry: retry)
                        if let claim {
                            if statusCode >= 500 {
                                completions.append(Task { await gate.handOffFailedReplay(claim) })
                            } else {
                                // Respect throttling and avoid repeating a
                                // malformed request against the same server.
                                self.reportsGate.release(claim)
                            }
                        }
                        // Retry only this payment, never the entire queue.
                        if statusCode == 429, stored.operation == .payment, claim != nil,
                           retriesLeft > 0, !Task.isCancelled, retry != nil {
                            _ = self.replay([updated], generation: generation, retriesLeft: retriesLeft - 1,
                                            retrySession: replaySession)
                        }
                    } else {
                        let ownerId = stored.isPurchaseReport && accepted
                            ? try self.confirmedUID(in: data, expected: stored.purchaseUserId)
                            : nil
                        let result: TransactionReportsGate.ReplayResult
                        if blocked { result = .blocked(since: revision) }
                        else if rejected { result = .rejected(since: revision) }
                        else { result = .accepted(ownerId: ownerId) }
                        // A previous UID has no claim, or lost its claim while
                        // awaiting HTTP. Its durable outcome is independent of
                        // the current user's StoreKit callbacks.
                        if stored.legacyReportOnly, rejected, let id = stored.transactionId, let uid = stored.purchaseUserId {
                            // A refusal applies only to this archived UID.
                            try self.transactionAccess?.recordReplay(id, reportedBy: uid, result: .blocked(since: revision))
                        }
                        if let id = stored.ownershipTransactionId, let userId = stored.purchaseUserId {
                            if accepted && stored.operation == .history {
                                try self.transactionAccess?.recordHistory(id, reportedBy: userId, purchaseDate: stored.reportedPurchase?.date)
                            } else {
                                let currentRestore = stored.operation == .restore &&
                                    gate.currentSession == replaySession && self.userIdProvider?.getUserId() == userId
                                let report = stored.reportedPurchase
                                try self.transactionAccess?.recordReplay(id, reportedBy: userId, result: result,
                                                                         restoreRevision: currentRestore ? revision : nil,
                                                                         restoredOriginalId: stored.operation == .restore ? report?.originalId : nil,
                                                                         paymentOriginalId: stored.operation == .payment ? report?.originalId : nil,
                                                                         purchaseDate: report?.date)
                                if accepted, restore != nil, let owner = self.transactionAccess?.owner(of: id), owner != userId {
                                    restoreError = CancellationError()
                                }
                            }
                            // An inactive buyer has no gate callback. Retire only
                            // the settled payment, never a later same-SKU attempt.
                            if stored.operation == .payment, let access = self.transactionAccess {
                                PurchaseAssociationsStorage(localStorage: access.localStorage).remove(transactionId: id)
                            }
                        }
                        self.requestsStorage.remove(stored)
                        if let claim {
                            // Coordinate the active UID with the unfinished sweep without
                            // interpreting acknowledgement of an archive as ownership.
                            let userId = stored.legacyReportOnly ? nil : stored.purchaseUserId
                            if accepted, !stored.legacyReportOnly, let id = stored.transactionId, let owner = self.transactionAccess?.owner(of: id), owner != userId {
                                // The HTTP request succeeded, but a different account owns
                                // delivery. Resume any parked observation without marking
                                // this transaction as reported for the current user.
                                completions.append(Task { await gate.handOffFailedReplay(claim) })
                            } else {
                                completions.append(Task { await gate.completeReplay(claim, userId: userId, result: result, isPayment: stored.operation == .payment) })
                            }
                        }
                    }
                } catch {
                    restoreError = Self.isTransportFailure(error)
                        ? QonversionError(type: .networkConnectionFailed, error: error) : error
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
        if let retrySession {
            reportsGate.schedulePaymentRetry(in: retrySession, run: run)
            return nil
        }
        return Task { await run() }
    }
    
    /// Older rows contain an absolute URL, including a possibly retired proxy.
    /// Only the versioned SDK route belongs to the row. The origin and path
    /// prefix always come from the current configuration.
    private func replayURL(for stored: StoredRequest) -> URL? {
        guard var base = URLComponents(string: baseURL), base.host != nil,
              let source = URLComponents(string: stored.url) else { return nil }
        let parts = source.percentEncodedPath.split(separator: "/")
        guard let start = parts.indices.last(where: { index in
            (parts[index] == "v4" || parts[index] == "v3") &&
                index + 1 < parts.count && (parts[index + 1] == "users" || parts[index + 1] == "devices")
        }) else { return nil }
        let route = parts[start...]
        guard route.allSatisfy({ part in
            let value = part.removingPercentEncoding
            return value != nil && value != "." && value != ".."
        }) else { return nil }
        if !base.percentEncodedPath.hasSuffix("/") { base.percentEncodedPath += "/" }
        base.percentEncodedPath += route.joined(separator: "/")
        return base.url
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

    func enqueueForUserCreation(_ request: Request, trigger: RequestTrigger, legacyReportOnly: Bool) {
        guard request.replayTransactionId != nil, let urlRequest = request.convertToURLRequest(baseURL) else { return }
        queueForReplay(request, as: urlRequest, trigger: trigger, attempt: 0, ifGenerationIs: requestsStorage.cleanGeneration, requiresUserCreation: true, legacyReportOnly: legacyReportOnly)
    }

    func enqueueRestore(_ request: Request) -> Bool {
        guard case let .createPurchase(uid, _, _, _) = request, !uid.isEmpty,
              let id = request.replayTransactionId, retriableRequestKinds.contains(.createPurchase),
              let urlRequest = request.convertToURLRequest(baseURL), urlRequest.httpBody != nil else { return false }
        // Attempt zero: the first delivery will be the replay. A prior 429 or
        // 503 must still surface through the normal Retry-After check.
        queueForReplay(request, as: urlRequest, trigger: .restore, attempt: 0, ifGenerationIs: requestsStorage.cleanGeneration)
        guard let stored = requestsStorage.fetchRequests().first(where: {
            $0.matchesPayment(uid: uid, id: id, key: request.replayDedupKey, trigger: .restore)
        }) else { return false }
        return (stored.retry?.after ?? .distantPast) <= Date()
    }

    /// Only the UID in the original endpoint can acknowledge its payment.
    /// Use the same rule for live requests and for old users' queued reports.
    private func confirmedUID(in data: Data, expected: String?) throws -> String {
        let response = try decoder.decode(PurchaseReportResponse.self, from: data)
        guard let expected, !expected.isEmpty, response.userId == expected else {
            throw QonversionError(type: .invalidResponse)
        }
        return expected
    }

    private func purchaseRetry(_ response: URLResponse, attempt: Int) -> StoredRequest.Retry? {
        guard let http = response as? HTTPURLResponse, http.statusCode == 429 || http.statusCode == 503 else { return nil }
        let now = Date()
        let backoff = TimeInterval(delayCalculator.countDelay(minDelay: 0, retriesCount: max(0, attempt - 1)))
        var after = now.addingTimeInterval(backoff)
        if let value = http.value(forHTTPHeaderField: "Retry-After")?.trimmingCharacters(in: .whitespaces) {
            if let seconds = UInt(value) {
                after = max(after, now.addingTimeInterval(TimeInterval(seconds)))
            } else {
                let formatter = DateFormatter()
                formatter.locale = Locale(identifier: "en_US_POSIX")
                formatter.timeZone = TimeZone(secondsFromGMT: 0)
                formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
                if let date = formatter.date(from: value) { after = max(after, date) }
            }
        }
        return .init(after: after, status: http.statusCode)
    }

    private func bindPurchase(_ stored: StoredRequest) {
        if let id = stored.ownershipTransactionId, let userId = stored.purchaseUserId {
            transactionAccess?.bindIfUnknown(id, to: userId, purchaseDate: stored.reportedPurchase?.date)
        }
    }

    /// `attempt` is how many sends the request already cost, so the replay
    /// continues the Attempt sequence; `generation` pins the entry to the user
    /// it was made for, so a user switch landing in between is not undone.
    private func queueForReplay(_ request: Request, as urlRequest: URLRequest, trigger: RequestTrigger?, attempt: Int, ifGenerationIs generation: Int, requiresUserCreation: Bool = false, legacyReportOnly: Bool = false, retry: StoredRequest.Retry? = nil) {
        let stored = StoredRequest(
            url: urlRequest.url?.absoluteString ?? "",
            method: urlRequest.httpMethod ?? "POST",
            body: urlRequest.httpBody,
            dedupKey: request.replayDedupKey,
            trigger: trigger?.rawValue,
            attempt: attempt,
            transactionId: request.replayTransactionId,
            requiresUserCreation: requiresUserCreation, legacyReportOnly: legacyReportOnly, retry: retry
        )

        bindPurchase(stored)
        requestsStorage.append(stored, ifGenerationIs: generation)
    }

    /// Records one more failed send of a queued request, so the next replay
    /// reports the true attempt number. Keep the original account and
    /// user-creation prerequisite across failed attempts.
    @discardableResult
    private func bumpAttempt(of stored: StoredRequest, ifGenerationIs generation: Int, retry: StoredRequest.Retry? = nil) -> StoredRequest {
        let updated = StoredRequest(
            url: stored.url,
            method: stored.method,
            body: stored.body,
            dedupKey: stored.dedupKey,
            trigger: stored.trigger,
            attempt: stored.attempt + 1,
            transactionId: stored.transactionId,
            requiresUserCreation: stored.requiresUserCreation, legacyReportOnly: stored.legacyReportOnly, retry: retry
        )
        // One atomic step: a check followed by a separate remove and append
        // leaves two windows for a clean() to be undone.
        requestsStorage.replace(stored, with: updated, ifGenerationIs: generation)
        return updated
    }

    func process<T>(request: Request, responseType: T.Type, trigger: RequestTrigger?) async throws -> T where T : Decodable {
        guard trigger == .restore, case let .createPurchase(uid, _, _, _) = request,
              let id = request.replayTransactionId, let body = request.convertToURLRequest(baseURL)?.httpBody,
              let acknowledgement = PurchaseReportResponse(userId: uid) as? T else {
            return try await processLive(request: request, responseType: responseType, trigger: trigger)
        }
        let key = TransactionReportsGate.Restore(id: id, userId: uid, session: reportsGate.currentSession, body: body)
        if let pending = reportsGate.beginRestore(key) {
            for try await _ in pending {}
            try Task.checkCancellation()
            // Only a validated acknowledgement for this UID completes the stream.
            return acknowledgement
        }
        do {
            let response = try await processLive(request: request, responseType: responseType, trigger: trigger)
            reportsGate.finishRestore(key, error: nil)
            return response
        } catch {
            reportsGate.finishRestore(key, error: error)
            throw error
        }
    }

    private func processLive<T: Decodable>(request: Request, responseType: T.Type, trigger: RequestTrigger?) async throws -> T {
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

        // A successful device write supersedes only the retry that was
        // pending before this send. A newer payload can arrive in flight.
        let pendingDevice: StoredRequest?
        if (request.kind == .updateDevice || request.kind == .createDevice), let key = request.replayDedupKey {
            pendingDevice = requestsStorage.fetchRequests().first { !$0.isPurchaseReport && $0.dedupKey == key }
        } else {
            pendingDevice = nil
        }

        // A sweep and a queue replay can see the same payment on launch.
        // During the server's wait interval, preserve its original fallback policy.
        if case let .createPurchase(uid, _, _, _) = request, let id = request.replayTransactionId,
           let retry = requestsStorage.fetchRequests().compactMap({
               $0.matchesPayment(uid: uid, id: id, key: request.replayDedupKey, trigger: trigger) ? $0.retry : nil
           }).max(by: { $0.after < $1.after }), retry.after > Date() {
            throw QonversionError(type: retry.status == 429 ? .rateLimitExceeded : .internal,
                                  additionalInfo: [ErrorConstants.statusCodeKey.rawValue: retry.status])
        }

        // The in-session retries already burned attempts against this request;
        // a copy queued afterwards must continue that count, not restart it,
        // or the Attempt header lies to the backend on every replay.
        let attemptsMade = AttemptCounter()

        let responseBody: Data
        let error: QonversionError?
        let responseCode: Int
        let retry: StoredRequest.Retry?
        do {
            let (data, urlResponse) = try await sendWithTransportRetries(urlRequest, attemptsMade: attemptsMade)
            error = errorHandler.extractError(from: urlResponse, body: data)
            responseBody = data
            responseCode = (urlResponse as? HTTPURLResponse)?.statusCode ?? 0
            retry = request.replayTransactionId == nil ? nil : purchaseRetry(urlResponse, attempt: attemptsMade.total)
        } catch {
            // Only a transport failure proves the request never reached the
            // backend. A canceled send may well have been processed, so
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

        if let error {
            let latchesCriticalError: Bool = error.type == .critical
            if latchesCriticalError {
                criticalErrorLatch.latch(error)
            }

            // The backend did not process the request (5xx/429) — persist
            // retriable ones for the offline replay, like transport failures.
            // A revoked key (401/402/403) is queued too: every request AFTER
            // the latch is, and the one that tripped it carries data the store
            // already charged for.
            // A nested purchase endpoint can also time out or reference a
            // user/product the backend has not received yet.
            let pendingPurchase = request.replayTransactionId != nil &&
                (responseCode == 404 || responseCode == 408 || QonversionErrorType(apiCode: error.apiCode) == .fraudPurchase)
            if (Self.isRetriableStatusCode(responseCode) || latchesCriticalError || pendingPurchase) && retriableRequestKinds.contains(request.kind) {
                queueForReplay(request, as: urlRequest, trigger: trigger, attempt: attemptsMade.total, ifGenerationIs: generation, retry: retry)
            }

            if error.blocksAutomaticPurchaseReport || error.isUnacceptablePurchase {
                removeMatchingReport(request, trigger: trigger)
            }
            throw error
        }
        
        // A proxy can answer 200 with HTML, an error envelope, or a
        // truncated response. Keep the signed report until the backend
        // acknowledges it, even if a caller discards the response model.
        let result: T
        do {
            if case let .createPurchase(uid, _, _, _) = request {
                guard (200..<300).contains(responseCode) else { throw QonversionError(type: .invalidResponse) }
                let confirmed = try confirmedUID(in: responseBody, expected: uid)
                if let report = PurchaseReportResponse(userId: confirmed) as? T {
                    result = report
                } else {
                    result = try decoder.decode(responseType, from: responseBody)
                }
            } else if T.self is EmptyApiResponse.Type && (responseCode == ResponseCode.noContent.rawValue || ((200...299).contains(responseCode) && responseBody.isEmpty)) {
                return EmptyApiResponse() as! T
            } else {
                result = try decoder.decode(responseType, from: responseBody)
            }
        } catch {
            if request.replayTransactionId != nil && retriableRequestKinds.contains(request.kind) {
                queueForReplay(request, as: urlRequest, trigger: trigger, attempt: attemptsMade.total, ifGenerationIs: generation)
            }
            throw QonversionError(type: .invalidResponse, error: error)
        }

        if let pendingDevice, (200..<300).contains(responseCode) {
            // A concurrent retry can increment the attempt without changing the payload.
            requestsStorage.removeAll(ifGenerationIs: generation) { stored in
                !stored.isPurchaseReport && stored.dedupKey == pendingDevice.dedupKey &&
                    stored.url == pendingDevice.url && stored.method == pendingDevice.method &&
                    stored.body == pendingDevice.body
            }
        }

        // Evict only the original UID's exact transaction. A successful
        // delivery for another account is not proof this one was processed.
        removeMatchingReport(request, trigger: trigger, confirmed: true)
        return result
    }

    private func removeMatchingReport(_ request: Request, trigger: RequestTrigger?, confirmed: Bool = false) {
        guard case let .createPurchase(userId, _, _, _) = request, let transactionId = request.replayTransactionId else { return }
        let dedupKey = request.replayDedupKey
        requestsStorage.removeAll { [reportsGate] stored in
            guard stored.matchesPayment(uid: userId, id: transactionId, key: dedupKey, trigger: trigger) else { return false }
            // Observe acceptance under the queue lock, before the staged row
            // disappears. A transfer can start while the response is decoded.
            if confirmed && stored.operation == .payment {
                reportsGate.acknowledgeLivePayment(transactionId, userId: userId)
            }
            return true
        }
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
                    // Canceled while backing off: surface the transport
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
