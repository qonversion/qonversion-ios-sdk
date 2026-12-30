//
//  RequestProcessorTests.swift
//  QonversionUnitTests
//
//  Fixation tests for the real RequestProcessor wired with shared mocks.
//

import XCTest
@testable import Qonversion

private struct ProcessorTestPayload: Decodable, Equatable {
    let id: String
}

final class RequestProcessorTests: XCTestCase {

    private var networkProvider: MockNetworkProvider!
    private var headersBuilder: MockHeadersBuilder!
    private var errorHandler: MockNetworkErrorHandler!
    private var responseDecoder: MockResponseDecoder!
    private var requestsStorage: MockRequestsStorage!
    private var rateLimiter: MockRateLimiter!

    private let baseURL = "https://api.qonversion.io/"

    override func setUp() {
        super.setUp()
        networkProvider = MockNetworkProvider()
        headersBuilder = MockHeadersBuilder()
        errorHandler = MockNetworkErrorHandler()
        responseDecoder = MockResponseDecoder()
        requestsStorage = MockRequestsStorage()
        rateLimiter = MockRateLimiter()
    }

    override func tearDown() {
        networkProvider = nil
        headersBuilder = nil
        errorHandler = nil
        responseDecoder = nil
        requestsStorage = nil
        rateLimiter = nil
        super.tearDown()
    }

    private func makeProcessor(storage: RequestsStorageInterface? = nil, proxy: String? = nil, retriableRequestKinds: [Request.Kind] = [], reportsGate: TransactionReportsGate = TransactionReportsGate(), criticalErrorLatch: CriticalErrorLatch = CriticalErrorLatch(), networkProvider: NetworkProviderInterface? = nil, rateLimiter: RateLimiterInterface? = nil, transportRetryDelayCeiling: TimeInterval = 0, transactionAccess: TransactionAccess? = nil, monotonicNanoseconds: @escaping @Sendable () -> UInt64 = { clock_gettime_nsec_np(CLOCK_MONOTONIC) }) -> RequestProcessor {
        let provider: NetworkProviderInterface = networkProvider ?? self.networkProvider
        let limiter: RateLimiterInterface = rateLimiter ?? self.rateLimiter

        return RequestProcessor(
            baseURL: proxy ?? baseURL,
            networkProvider: provider,
            headersBuilder: headersBuilder,
            errorHandler: errorHandler,
            decoder: responseDecoder,
            retriableRequestKinds: retriableRequestKinds,
            requestsStorage: storage ?? requestsStorage,
            rateLimiter: limiter,
            delayCalculator: IncrementalDelayCalculator(),
            // The backoff itself is proven by IncrementalDelayCalculatorTests;
            // waiting it out here would only make the suite slow.
            transportRetryDelayCeiling: transportRetryDelayCeiling,
            reportsGate: reportsGate,
            criticalErrorLatch: criticalErrorLatch,
            transactionAccess: transactionAccess,
            monotonicNanoseconds: monotonicNanoseconds
        )
    }

    func testSuccessfulDeviceUpdateSupersedesAnOfflineUpdateBeforeReplay() async throws {
        let queue = RequestsStorage(userDefaults: TestDefaults.makeIsolated(), storeKey: "device")
        let processor = makeProcessor(storage: queue, retriableRequestKinds: [.updateDevice])
        networkProvider.error = URLError(.notConnectedToInternet)
        _ = try? await processor.process(request: .updateDevice(userId: "u", body: ["os_version": "17"]), responseType: Device.self)
        XCTAssertEqual(queue.fetchRequests().count, 1)
        networkProvider.error = nil
        networkProvider.responseData = Data(#"{"os_version":"18"}"#.utf8)
        networkProvider.response = makeHTTPResponse(statusCode: 200)
        let newer = try await processor.process(request: .updateDevice(userId: "u", body: ["os_version": "18"]), responseType: Device.self)
        XCTAssertEqual(newer.osVersion, "18")
        let before = networkProvider.sentRequests.count
        await processor.processStoredRequests()?.value
        XCTAssertEqual(networkProvider.sentRequests.count, before)
        let last = try XCTUnwrap(networkProvider.sentRequests.last?.httpBody)
        XCTAssertEqual(try JSONDecoder().decode(Device.self, from: last).osVersion, "18")
    }

    func testDeviceSuccessSupersedesAnOlderRetryEvenAfterItsAttemptIncreases() async throws {
        let queue = RequestsStorage(userDefaults: TestDefaults.makeIsolated(), storeKey: "device")
        let processor = makeProcessor(storage: queue, retriableRequestKinds: [.updateDevice])
        let old = StoredRequest(url: baseURL + "v4/users/u/device", method: "PUT", body: Data("17".utf8),
                                dedupKey: "updateDevice-u")
        queue.append(old)
        networkProvider.onSend = {
            let attempted = StoredRequest(url: old.url, method: old.method, body: old.body,
                                          dedupKey: old.dedupKey, attempt: old.attempt + 1)
            queue.replace(old, with: attempted, ifGenerationIs: queue.cleanGeneration)
            XCTAssertEqual(queue.fetchRequests(), [attempted])
        }
        networkProvider.responseData = Data(#"{"os_version":"18"}"#.utf8)
        _ = try await processor.process(request: .updateDevice(userId: "u", body: ["os_version": "18"]), responseType: Device.self)
        XCTAssertTrue(queue.fetchRequests().isEmpty)
    }

    func testDeviceSuccessDoesNotRemoveAReplacementOrANewGeneration() async throws {
        for switchAccount in [false, true] {
            let queue = RequestsStorage(userDefaults: TestDefaults.makeIsolated(), storeKey: "device")
            let processor = makeProcessor(storage: queue, retriableRequestKinds: [.updateDevice])
            let old = StoredRequest(url: baseURL + "v4/users/u/device", method: "PUT", body: Data("17".utf8),
                                    dedupKey: "updateDevice-u")
            let next = switchAccount ? old : StoredRequest(url: old.url, method: old.method, body: Data("19".utf8),
                                                            dedupKey: old.dedupKey)
            queue.append(old)
            networkProvider.onSend = {
                if switchAccount { queue.clean() }
                queue.append(next)
            }
            networkProvider.responseData = Data(#"{"os_version":"18"}"#.utf8)
            _ = try await processor.process(request: .updateDevice(userId: "u", body: ["os_version": "18"]), responseType: Device.self)
            XCTAssertEqual(queue.fetchRequests(), [next])
        }
    }

    func testOnlySuccessfulDeviceCreationClearsTheSameUsersQueuedCreation() async throws {
        let queue = RequestsStorage(userDefaults: TestDefaults.makeIsolated(), storeKey: "device")
        let processor = makeProcessor(storage: queue, retriableRequestKinds: [.createDevice])
        let first = StoredRequest(url: baseURL + "v4/users/u/device", method: "POST", body: nil, dedupKey: "createDevice-u")
        let other = StoredRequest(url: baseURL + "v4/users/v/device", method: "POST", body: nil, dedupKey: "createDevice-v")
        queue.append(first)
        queue.append(other)
        let request = Request.createDevice(userId: "u", body: ["os_version": "18"])
        networkProvider.responseData = Data("invalid".utf8)
        _ = try? await processor.process(request: request, responseType: Device.self)
        XCTAssertEqual(queue.fetchRequests(), [first, other])
        networkProvider.responseData = Data(#"{"os_version":"18"}"#.utf8)
        _ = try await processor.process(request: request, responseType: Device.self)
        XCTAssertEqual(queue.fetchRequests(), [other])
    }

    // MARK: - in-session transport retry (ObjC parity)

    func testAConnectionFailureIsRetriedWithinTheSameCall() async throws {
        // QNAPIClient.m:523-551 resent the request on a connection error
        // instead of failing the caller on the first flap.
        networkProvider.errorSequence = [URLError(.networkConnectionLost), nil]
        networkProvider.responseData = Data("{\"id\": \"abc\"}".utf8)
        networkProvider.response = makeHTTPResponse(statusCode: 200)
        let processor = makeProcessor()

        let result = try await processor.process(request: .getUser(id: "u"), responseType: ProcessorTestPayload.self)

        XCTAssertEqual(result, ProcessorTestPayload(id: "abc"))
        XCTAssertEqual(networkProvider.sentRequests.count, 2)
    }

    func testEveryConnectionClassErrorIsRetried() async throws {
        let connectionErrors: [URLError.Code] = [.notConnectedToInternet, .timedOut, .networkConnectionLost, .cannotConnectToHost, .dnsLookupFailed]

        for code in connectionErrors {
            networkProvider = MockNetworkProvider()
            networkProvider.errorSequence = [URLError(code), nil]
            networkProvider.responseData = Data("{\"id\": \"abc\"}".utf8)
            networkProvider.response = makeHTTPResponse(statusCode: 200)
            let processor = makeProcessor()

            _ = try await processor.process(request: .getUser(id: "u"), responseType: ProcessorTestPayload.self)

            XCTAssertEqual(networkProvider.sentRequests.count, 2, "\(code) is a connection-class failure")
        }
    }

    func testTheRetriesAreBounded() async {
        networkProvider.error = URLError(.notConnectedToInternet)
        let processor = makeProcessor()

        do {
            _ = try await processor.process(request: .getUser(id: "u"), responseType: ProcessorTestPayload.self)
            XCTFail("Expected the transport error to surface")
        } catch {
            XCTAssertEqual((error as? QonversionError)?.type, .networkConnectionFailed)
        }

        XCTAssertEqual(networkProvider.sentRequests.count, RequestProcessor.maxTransportRetries + 1,
                       "a dead network must not be hammered without a bound")
    }

    func testEachRetryCarriesItsOwnAttemptNumber() async {
        networkProvider.error = URLError(.notConnectedToInternet)
        let processor = makeProcessor()

        _ = try? await processor.process(request: .getUser(id: "u"), responseType: ProcessorTestPayload.self)

        let attempts: [String?] = networkProvider.sentRequests.map { $0.value(forHTTPHeaderField: "Attempt") }
        XCTAssertEqual(attempts, ["1", "2", "3", "4"], "the backend counts the attempts, like the ObjC client did")
    }

    func testANonTransportErrorIsNotRetried() async {
        networkProvider.error = MockError.stubbed
        let processor = makeProcessor()

        _ = try? await processor.process(request: .getUser(id: "u"), responseType: ProcessorTestPayload.self)

        XCTAssertEqual(networkProvider.sentRequests.count, 1, "only connection-class failures are retried")
    }

    func testConnectionRetriesShareATimeBudget() async throws {
        networkProvider.errorSequence = [URLError(.networkConnectionLost), nil]
        networkProvider.responseData = Data(#"{"id":"abc"}"#.utf8)
        networkProvider.response = makeHTTPResponse(statusCode: 200)
        let network = try XCTUnwrap(networkProvider)
        let processor = makeProcessor(monotonicNanoseconds: { UInt64(network.sentRequests.count) * 4_000_000_000 })
        _ = try await processor.process(request: .getUser(id: "u"), responseType: ProcessorTestPayload.self)

        let budgets = network.sentRequests.map(\.timeoutInterval)
        XCTAssertEqual(budgets, [RequestProcessor.transportBudget, RequestProcessor.transportBudget - 4])
    }

    func testAnExhaustedTransportBudgetPreventsAnotherAttempt() async throws {
        let network = try XCTUnwrap(networkProvider)
        network.error = URLError(.networkConnectionLost)
        let processor = makeProcessor(monotonicNanoseconds: {
            network.sentRequests.isEmpty ? 0 : UInt64(RequestProcessor.transportBudget * 1_000_000_000)
        })
        do {
            _ = try await processor.process(request: .getUser(id: "u"), responseType: ProcessorTestPayload.self)
            XCTFail("The connection failure should reach the caller once the budget is spent")
        } catch {
            XCTAssertEqual((error as? QonversionError)?.type, .networkConnectionFailed)
        }
        XCTAssertEqual(network.sentRequests.count, 1)
    }

    func testAnErrorResponseIsNeverRetried() async {
        // A response was received: the backend has the request, resending it
        // would duplicate the work.
        networkProvider.response = makeHTTPResponse(statusCode: 503)
        errorHandler.errorToReturn = QonversionError(type: .internal)
        let processor = makeProcessor()

        _ = try? await processor.process(request: .getUser(id: "u"), responseType: ProcessorTestPayload.self)

        XCTAssertEqual(networkProvider.sentRequests.count, 1)
    }

    func testAnExhaustedRetryStillQueuesARetriableRequestOnce() async {
        networkProvider.error = URLError(.notConnectedToInternet)
        let processor = makeProcessor(retriableRequestKinds: [.createPurchase])
        let body: RequestBodyDict = ["store_data": ["transaction_id": "t1"] as RequestBodyDict]

        _ = try? await processor.process(request: .createPurchase(userId: "u", body: body), responseType: EmptyApiResponse.self)

        XCTAssertEqual(requestsStorage.storedRequests.count, 1, "the offline queue is fed once, after the retries are spent")
    }

    func testTheQueuedCopyContinuesTheAttemptSequence() async {
        // The in-session retries already burned attempts against this request.
        // Queueing it at attempt 1 would make the next session's replay claim
        // attempt 2 for what is really the fifth send.
        networkProvider.error = URLError(.notConnectedToInternet)
        let processor = makeProcessor(retriableRequestKinds: [.createPurchase])
        let body: RequestBodyDict = ["store_data": ["transaction_id": "t1"] as RequestBodyDict]

        _ = try? await processor.process(request: .createPurchase(userId: "u", body: body), responseType: EmptyApiResponse.self)

        XCTAssertEqual(networkProvider.sentRequests.count, RequestProcessor.maxTransportRetries + 1)
        XCTAssertEqual(requestsStorage.storedRequests.first?.attempt, RequestProcessor.maxTransportRetries + 1,
                       "the replay must continue the true sequence")
    }

    func testAQueuedCopyWithoutRetriesStaysAtAttemptOne() async {
        // A non-transport failure is not retried, so the count must not move.
        networkProvider.response = makeHTTPResponse(statusCode: 503)
        errorHandler.errorToReturn = QonversionError(type: .internal)
        let processor = makeProcessor(retriableRequestKinds: [.createPurchase])
        let body: RequestBodyDict = ["store_data": ["transaction_id": "t1"] as RequestBodyDict]

        _ = try? await processor.process(request: .createPurchase(userId: "u", body: body), responseType: EmptyApiResponse.self)

        XCTAssertEqual(requestsStorage.storedRequests.first?.attempt, 1)
    }

    func testTheReplayedAttemptHeaderContinuesFromTheStoredCount() async throws {
        // End to end: the queued attempt count becomes the next session's
        // Attempt header.
        networkProvider.error = URLError(.notConnectedToInternet)
        let processor = makeProcessor(retriableRequestKinds: [.createPurchase])
        let body: RequestBodyDict = ["store_data": ["transaction_id": "t1"] as RequestBodyDict]
        _ = try? await processor.process(request: .createPurchase(userId: "u", body: body), responseType: EmptyApiResponse.self)

        networkProvider = MockNetworkProvider()
        networkProvider.response = makeHTTPResponse(statusCode: 200)
        let replayProcessor = makeProcessor()
        replayProcessor.processStoredRequests()
        await waitUntil { !self.networkProvider.sentRequests.isEmpty }

        let sent = try XCTUnwrap(networkProvider.sentRequests.first)
        XCTAssertEqual(sent.value(forHTTPHeaderField: "Attempt"), "\(RequestProcessor.maxTransportRetries + 2)")
    }

    func testTheRateLimiterIsConsultedOncePerCallNotPerRetry() async {
        networkProvider.error = URLError(.notConnectedToInternet)
        let processor = makeProcessor()

        _ = try? await processor.process(request: .getUser(id: "u"), responseType: ProcessorTestPayload.self)

        XCTAssertEqual(rateLimiter.validatedRequests.count, 1, "a retry is not a new call")
    }

    // MARK: - replay vs the concurrent unfinished-transaction sweep

    func testTheReplaySkipsAnEntryRemovedWhileTheSnapshotWasBeingDrained() async {
        // The snapshot is not the queue: the sweep delivering the same
        // purchase evicts the queued copy while the previous entry is still
        // in flight.
        let first = StoredRequest(url: baseURL + "v4/users/u/purchases", method: "POST", body: nil, dedupKey: "first")
        let second = StoredRequest(url: baseURL + "v4/users/u/devices", method: "POST", body: nil, dedupKey: "second")
        requestsStorage.append(first)
        requestsStorage.append(second)
        let gate = ProcessorAsyncGate()
        networkProvider.onSend = { await gate.wait() }
        networkProvider.response = makeHTTPResponse(statusCode: 200)
        let processor = makeProcessor()

        processor.processStoredRequests()
        await waitUntil { self.networkProvider.sentRequests.count == 1 }
        requestsStorage.remove(second)
        await gate.open()
        try? await Task.sleep(nanoseconds: 200_000_000)

        XCTAssertEqual(networkProvider.sentRequests.count, 1, "an entry no longer queued must not be resent")
    }

    func testTheReplaySkipsAPurchaseTheSweepAlreadyTook() async {
        let reportsGate = TransactionReportsGate()
        requestsStorage.append(StoredRequest(
            url: baseURL + "v4/users/u/purchases",
            method: "POST",
            body: nil,
            dedupKey: "createPurchase-u-tx1",
            transactionId: "tx1"
        ))
        networkProvider.response = makeHTTPResponse(statusCode: 200)
        let processor = makeProcessor(reportsGate: reportsGate)
        // The sweep got there first.
        XCTAssertNotNil(reportsGate.tryTake("tx1"))

        processor.processStoredRequests()
        try? await Task.sleep(nanoseconds: 200_000_000)

        XCTAssertTrue(networkProvider.sentRequests.isEmpty, "the sweep owns this transaction")
        XCTAssertEqual(requestsStorage.storedRequests.count, 1, "the entry stays queued for the sweep to evict on delivery")
    }

    func testLegacyQueueWithoutTransactionIdStillDelaysTheSweep() async throws {
        for status in [429, 503] {
            requestsStorage = MockRequestsStorage()
            let provider = MockNetworkProvider()
            let processor = makeProcessor(retriableRequestKinds: [.createPurchase], networkProvider: provider)
            let request = Request.createPurchase(userId: "u", body: ["store_data": ["transaction_id": "tx"] as RequestBodyDict])
            requestsStorage.append(StoredRequest(url: baseURL + "v4/users/u/purchases", method: "POST",
                                                body: nil, dedupKey: request.replayDedupKey))
            provider.response = try XCTUnwrap(HTTPURLResponse(url: URL(string: baseURL)!, statusCode: status,
                httpVersion: nil, headerFields: ["Retry-After": "60"]))
            await processor.processStoredRequests()?.value
            XCTAssertNil(requestsStorage.fetchRequests().first?.transactionId)
            do {
                _ = try await processor.process(request: request, responseType: PurchaseReportResponse.self, trigger: .initialization)
                XCTFail("Legacy queue must also delay the sweep")
            } catch {
                XCTAssertEqual(error.backendStatusCode, status)
                XCTAssertEqual(error.allowsLocalEntitlementsFallback, status == 503)
            }
            XCTAssertEqual(provider.sentRequests.count, 1)
        }
    }

    func testOfflineRestoreCannotBypassAnEarlierHTTPRetryAfter() async {
        let processor = makeProcessor(retriableRequestKinds: [.createPurchase])
        for status in [429, 503] {
            let id = String(status)
            let request = Request.createPurchase(userId: "u", body: ["store_data": ["transaction_id": id] as RequestBodyDict])
            let delayed = StoredRequest(url: baseURL + "v4/users/u/purchases", method: "POST", body: Data(id.utf8),
                dedupKey: request.replayDedupKey, trigger: RequestTrigger.restore.rawValue, transactionId: id,
                retry: .init(after: Date().addingTimeInterval(60), status: status))
            requestsStorage.append(delayed)
            XCTAssertFalse(processor.enqueueRestore(request))
            do {
                _ = try await processor.process(request: request, responseType: PurchaseReportResponse.self, trigger: .restore)
                XCTFail("The original HTTP response must govern fallback")
            } catch {
                XCTAssertEqual(error.backendStatusCode, status)
                XCTAssertEqual(error.allowsLocalEntitlementsFallback, status == 503)
            }
            XCTAssertTrue(requestsStorage.fetchRequests().contains(delayed))
        }
        XCTAssertTrue(networkProvider.sentRequests.isEmpty)
    }

    func testRetryAfterAppliesToSweepAndPreservesFallbackPolicy() async throws {
        for status in [429, 503] {
            let uid = "u"
            let id = String(status)
            let provider = MockNetworkProvider()
            let processor = makeProcessor(retriableRequestKinds: [.createPurchase], networkProvider: provider)
            let request = Request.createPurchase(userId: uid, body: ["store_data": ["transaction_id": id] as RequestBodyDict])
            provider.response = try XCTUnwrap(HTTPURLResponse(url: URL(string: baseURL)!, statusCode: status,
                httpVersion: nil, headerFields: ["Retry-After": "60"]))
            errorHandler.errorToReturn = QonversionError(type: status == 429 ? .rateLimitExceeded : .internal,
                additionalInfo: [ErrorConstants.statusCodeKey.rawValue: status])
            let start = Date()
            _ = try? await processor.process(request: request, responseType: PurchaseReportResponse.self, trigger: .purchase)
            let item = try XCTUnwrap(requestsStorage.fetchRequests().first { $0.transactionId == id })
            let persisted = try JSONDecoder().decode(StoredRequest.self, from: JSONEncoder().encode(item))
            XCTAssertGreaterThanOrEqual(try XCTUnwrap(persisted.retry?.after).timeIntervalSince(start), 60)
            errorHandler.errorToReturn = nil
            provider.response = makeHTTPResponse(statusCode: 200)
            provider.responseData = Data(#"{"user_id":"u"}"#.utf8)
            do {
                _ = try await processor.process(request: request, responseType: PurchaseReportResponse.self, trigger: .initialization)
                XCTFail("A sweep must respect the prior wait interval")
            } catch {
                XCTAssertEqual(error.backendStatusCode, status)
                XCTAssertEqual(error.allowsLocalEntitlementsFallback, status == 503)
            }
            XCTAssertEqual(provider.sentRequests.count, 1)
        }
    }

    func testReplayFollowsAnExtendedDeadlineWithoutDelayingReadyPayments() async throws {
        let queue = RequestsStorage(userDefaults: TestDefaults.makeIsolated(), storeKey: "extended")
        let start = Date()
        let rows = ["first", "extended", "ready"].map { id in
            StoredRequest(url: baseURL + "v4/users/u/purchases", method: "POST", body: Data(id.utf8),
                          dedupKey: "createPurchase-u-" + id, trigger: id == "extended" ? RequestTrigger.restore.rawValue : nil,
                          transactionId: id)
        }
        for row in rows { queue.append(row) }
        networkProvider.responseData = Data(#"{"user_id":"u"}"#.utf8)
        networkProvider.onSend = { [networkProvider] in
            networkProvider?.onSend = nil
            var later = rows[1]
            later.retry = .init(after: start.addingTimeInterval(0.25), status: 503)
            queue.append(later)
        }
        try await requireReplayCompletion(makeProcessor(storage: queue).processStoredRequests())
        XCTAssertEqual(networkProvider.sentRequests.compactMap(\.httpBody), ["first", "ready", "extended"].map { Data($0.utf8) })
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(start), 0.24)
        XCTAssertTrue(queue.fetchRequests().isEmpty)
    }

    func testPaymentReplayRetries429WithoutAStoreKitObserver() async throws {
        requestsStorage.append(StoredRequest(url: baseURL + "v4/users/u/purchases", method: "POST", body: nil,
            dedupKey: "createPurchase-u-paid", attempt: 0, transactionId: "paid"))
        let processor = makeProcessor()
        let limited = makeHTTPResponse(statusCode: 429)
        let success = makeHTTPResponse(statusCode: 200)
        networkProvider.responseData = Data(#"{"user_id":"u"}"#.utf8)
        networkProvider.onSend = { [weak provider = networkProvider] in
            guard let provider else { return }
            provider.response = provider.sentRequests.count == 1 ? limited : success
        }
        try await requireReplayCompletion(processor.processStoredRequests())
        let deadline = try XCTUnwrap(requestsStorage.fetchRequests().first?.retry?.after)
        XCTAssertGreaterThan(deadline, Date())
        await waitUntil { self.requestsStorage.fetchRequests().isEmpty }
        XCTAssertEqual(networkProvider.sentRequests.count, 2)
        XCTAssertGreaterThanOrEqual(Date(), deadline)
    }

    func testScheduledPaymentStopsOnResetCleanOrTransfer() async throws {
        var providers: [MockNetworkProvider] = []
        for reason in ["reset", "clean", "transfer"] {
            let provider = MockNetworkProvider()
            providers.append(provider)
            provider.response = makeHTTPResponse(statusCode: 429)
            let storage = MockRequestsStorage()
            let gate = TransactionReportsGate()
            let access = TransactionAccess(localStorage: MockLocalStorage())
            let processor = makeProcessor(storage: storage, reportsGate: gate, networkProvider: provider, transactionAccess: access)
            storage.append(StoredRequest(url: baseURL + "v4/users/u/purchases", method: "POST", body: nil,
                dedupKey: "createPurchase-u-paid", attempt: 0, transactionId: "paid"))
            try await requireReplayCompletion(processor.processStoredRequests())
            XCTAssertEqual(storage.fetchRequests().first?.retry?.status, 429)
            if reason == "reset" { gate.reset() }
            if reason == "clean" { storage.clean() }
            if reason == "transfer" { access.confirm("paid", ownerId: "new-owner") }
        }
        try await Task.sleep(nanoseconds: 1_200_000_000)
        XCTAssertEqual(providers.map { $0.sentRequests.count }, [1, 1, 1])
    }

    func testRepeatedPayment429StopsAfterTwoAdditionalAttempts() async throws {
        requestsStorage.append(StoredRequest(url: baseURL + "v4/users/u/purchases", method: "POST", body: nil,
            dedupKey: "createPurchase-u-paid", attempt: 0, transactionId: "paid"))
        networkProvider.response = makeHTTPResponse(statusCode: 429)
        weak var retained: RequestProcessor?
        do {
            let processor = makeProcessor()
            retained = processor
            try await requireReplayCompletion(processor.processStoredRequests())
        }
        let end = Date().addingTimeInterval(6)
        while retained != nil && Date() < end { try await Task.sleep(nanoseconds: 30_000_000) }
        XCTAssertNil(retained, "No new timer should retain this processor after the retry budget expires")
        XCTAssertEqual(networkProvider.sentRequests.count, 3)
        XCTAssertEqual(requestsStorage.fetchRequests().first?.attempt, 3)
        XCTAssertEqual(requestsStorage.fetchRequests().first?.retry?.status, 429)
    }

    func testReplayKeepsLongRetryAfterScheduledUntilCancellation() async throws {
        for id in ["delayed", "ready"] {
            requestsStorage.append(StoredRequest(url: baseURL + "v4/users/u/purchases", method: "POST",
                body: Data(id.utf8), dedupKey: "createPurchase-u-" + id, transactionId: id,
                retry: id == "delayed" ? .init(after: Date().addingTimeInterval(90_000), status: 429) : nil))
        }
        networkProvider.responseData = Data(#"{"user_id":"u"}"#.utf8)
        let replay = try XCTUnwrap(makeProcessor().processStoredRequests())
        defer { replay.cancel() }
        await waitUntil { self.requestsStorage.fetchRequests().count == 1 }
        let exited = expectation(description: "The long retry should still be scheduled")
        exited.isInverted = true
        let observer = Task {
            await replay.value
            if !Task.isCancelled { exited.fulfill() }
        }
        await fulfillment(of: [exited], timeout: 0.1)
        observer.cancel()
        replay.cancel()
        await observer.value
        XCTAssertEqual(networkProvider.sentRequests.compactMap(\.httpBody), [Data("ready".utf8)])
        XCTAssertEqual(requestsStorage.fetchRequests().compactMap(\.transactionId), ["delayed"])
    }

    func testReplayDrainsReadyWorkBeforeDelayedReports() async throws {
        let start = Date()
        for id in ["delayed", "ready"] {
            requestsStorage.append(StoredRequest(url: baseURL + "v4/users/u/purchases", method: "POST",
                body: Data(id.utf8), dedupKey: "createPurchase-u-" + id, transactionId: id,
                retry: id == "delayed" ? .init(after: start.addingTimeInterval(0.2), status: 429) : nil))
        }
        networkProvider.responseData = Data(#"{"user_id":"u"}"#.utf8)
        await makeProcessor().processStoredRequests()?.value
        XCTAssertEqual(networkProvider.sentRequests.compactMap(\.httpBody), [Data("ready".utf8), Data("delayed".utf8)])
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(start), 0.19)
        XCTAssertTrue(requestsStorage.fetchRequests().isEmpty)
    }

    func testNumericLegacyFraudIsRetriable() async {
        let request = Request.createPurchase(userId: "u", body: ["store_data": ["transaction_id": "tx"] as RequestBodyDict])
        networkProvider.response = makeHTTPResponse(statusCode: 422)
        errorHandler.errorToReturn = QonversionError(type: .fraudPurchase,
            additionalInfo: [ErrorConstants.statusCodeKey.rawValue: 422], apiCode: "10008")
        _ = try? await makeProcessor(retriableRequestKinds: [.createPurchase]).process(request: request, responseType: PurchaseReportResponse.self)
        XCTAssertEqual(requestsStorage.fetchRequests().compactMap(\.transactionId), ["tx"])
    }

    func testRestoreJoiningRequiresTheSameUserSessionTransactionAndProof() {
        let gate = TransactionReportsGate()
        let body = Data(#"{"a":1,"b":2}"#.utf8)
        let key = TransactionReportsGate.Restore(id: "tx", userId: "u", session: 0, body: body)
        XCTAssertNil(gate.beginRestore(key))
        XCTAssertNotNil(gate.beginRestore(.init(id: "tx", userId: "u", session: 0, body: Data(#"{"b":2,"a":1}"#.utf8))))
        XCTAssertNil(gate.beginRestore(.init(id: "tx", userId: "u", session: 0, body: Data("{}".utf8))))
        XCTAssertNil(gate.beginRestore(.init(id: "tx", userId: "v", session: 0, body: body)))
        XCTAssertNil(gate.beginRestore(.init(id: "other", userId: "u", session: 0, body: body)))
        gate.reset()
        XCTAssertNil(gate.beginRestore(.init(id: "tx", userId: "u", session: gate.currentSession, body: body)))
        gate.finishRestore(key, error: nil)
        XCTAssertNil(gate.beginRestore(key))
    }

    func testLiveRestorePreventsSimultaneousReplay() async throws {
        let gate = TransactionReportsGate()
        let live = makeProcessor(retriableRequestKinds: [.createPurchase], reportsGate: gate)
        let replay = makeProcessor(reportsGate: gate)
        let request = Request.createPurchase(userId: "u", body: ["store_data": ["transaction_id": "tx"] as RequestBodyDict])
        XCTAssertTrue(live.enqueueRestore(request))
        networkProvider.responseData = Data(#"{"user_id":"u"}"#.utf8)
        let hold = ProcessorAsyncGate()
        networkProvider.onSend = { [networkProvider] in
            if networkProvider?.sentRequests.count == 1 { await hold.wait() }
        }
        let sending = Task { try await live.process(request: request, responseType: PurchaseReportResponse.self, trigger: .restore) }
        await waitUntil { self.networkProvider.sentRequests.count == 1 }
        await replay.processStoredRequests()?.value
        await hold.open()
        let response = try await sending.value
        XCTAssertEqual(response.userId, "u")
        XCTAssertEqual(networkProvider.sentRequests.count, 1)
        XCTAssertTrue(requestsStorage.fetchRequests().isEmpty)
    }

    func testLiveRestoreJoinsReplayAndReceivesAcknowledgement() async throws {
        try await checkRestoreJoin()
    }

    func testLiveRestoreJoinsReplayAndReceivesTimeout() async throws {
        try await checkRestoreJoin(timeout: true)
    }

    func testCancellingALiveRestoreWaiterDoesNotCancelReplay() async throws {
        try await checkRestoreJoin(cancel: true)
    }

    private func checkRestoreJoin(timeout: Bool = false, cancel: Bool = false) async throws {
        let gate = TransactionReportsGate()
        let live = makeProcessor(retriableRequestKinds: [.createPurchase], reportsGate: gate)
        let replay = makeProcessor(reportsGate: gate)
        let request = Request.createPurchase(userId: "u", body: ["store_data": ["transaction_id": "tx"] as RequestBodyDict])
        XCTAssertTrue(live.enqueueRestore(request))
        networkProvider.responseData = Data(#"{"user_id":"u"}"#.utf8)
        if timeout { networkProvider.error = URLError(.timedOut) }
        let hold = ProcessorAsyncGate()
        networkProvider.onSend = { [networkProvider] in
            if networkProvider?.sentRequests.count == 1 { await hold.wait() }
        }
        let delivery = try XCTUnwrap(replay.processStoredRequests())
        await waitUntil { self.networkProvider.sentRequests.count == 1 }
        let sending = Task { try await live.process(request: request, responseType: PurchaseReportResponse.self, trigger: .restore) }
        await waitUntil { gate.hasRestoreWaiter }
        if cancel { sending.cancel() }
        await hold.open()
        await delivery.value
        do {
            let response = try await sending.value
            XCTAssertFalse(timeout || cancel)
            XCTAssertEqual(response.userId, "u")
        } catch {
            if cancel { XCTAssertTrue(error.isCancellation) }
            else { XCTAssertTrue(timeout && (error as? QonversionError)?.type == .networkConnectionFailed) }
        }
        XCTAssertEqual(networkProvider.sentRequests.count, 1)
        XCTAssertEqual(requestsStorage.fetchRequests().count, timeout ? 1 : 0)
        XCTAssertEqual(gate.wasReported("tx"), !timeout)
        XCTAssertNotNil(gate.tryTake("tx"))
    }

    func testQueuedRestoreRetainsLaterDeadlineAfterConcurrentAppend() async throws {
        let queue = RequestsStorage(userDefaults: TestDefaults.makeIsolated(), storeKey: "restore")
        let request = Request.createPurchase(userId: "u", body: ["store_data": ["transaction_id": "tx"] as RequestBodyDict])
        let processor = makeProcessor(storage: queue, retriableRequestKinds: [.createPurchase])
        let url = try XCTUnwrap(URL(string: baseURL + "v4/users/u/purchases"))
        for (live, replay) in [(60, 120), (120, 60)] {
            XCTAssertTrue(processor.enqueueRestore(request))
            let initial = try XCTUnwrap(queue.fetchRequests().first)
            let start = Date()
            errorHandler.errorToReturn = QonversionError(type: .internal,
                additionalInfo: [ErrorConstants.statusCodeKey.rawValue: 503])
            networkProvider.onSend = { [unowned self] in
                self.networkProvider.onSend = nil
                var duplicate = initial
                duplicate.retry = .init(after: start.addingTimeInterval(Double(live)), status: 503)
                queue.append(duplicate)
                XCTAssertGreaterThanOrEqual(queue.fetchRequests().first?.retry?.after.timeIntervalSince(start) ?? 0, Double(live))
                self.networkProvider.response = HTTPURLResponse(url: url, statusCode: 503, httpVersion: nil,
                    headerFields: ["Retry-After": String(replay)])!
            }
            await processor.processStoredRequests()?.value
            let row = try XCTUnwrap(queue.fetchRequests().first)
            XCTAssertEqual(row.attempt, initial.attempt + 1)
            XCTAssertEqual(row.body, initial.body)
            XCTAssertGreaterThanOrEqual(try XCTUnwrap(row.retry).after.timeIntervalSince(start), 120)
            queue.remove(row)
        }
    }

    func testReplayRefusalCannotOverwriteConcurrentRestoreConfirmation() async {
        await assertReplayRefusalAfterRestore("restore_required")
    }

    func testLegacyReplayRefusalCannotOverwriteConcurrentRestoreConfirmation() async {
        await assertReplayRefusalAfterRestore("conflicting_purchase_found")
    }

    private func assertReplayRefusalAfterRestore(_ code: String) async {
        let access = TransactionAccess(localStorage: MockLocalStorage())
        let processor = makeProcessor(transactionAccess: access)
        networkProvider.response = makeHTTPResponse(statusCode: 422)
        networkProvider.onSend = { access.confirm("paid", ownerId: "u") }
        errorHandler.errorToReturn = QonversionError(type: .unknown,
            additionalInfo: [ErrorConstants.statusCodeKey.rawValue: 422], apiCode: code)
        requestsStorage.append(StoredRequest(url: baseURL + "v4/users/u/purchases", method: "POST",
            body: nil, dedupKey: "createPurchase-u-paid", transactionId: "paid"))
        await processor.processStoredRequests()?.value
        XCTAssertEqual(networkProvider.sentRequests.count, 1)
        XCTAssertTrue(requestsStorage.storedRequests.isEmpty)
        XCTAssertFalse(access.snapshot().blocksReport("paid", userId: "u"))
        XCTAssertFalse(access.snapshot().denials.contains("paid"))
        XCTAssertEqual(access.owner(of: "paid"), "u")
    }

    func testHistoryReplayCannotAcknowledgeStoreKitPayment() async {
        let gate = TransactionReportsGate()
        requestsStorage.append(StoredRequest(url: baseURL + "v4/users/u/purchases", method: "POST",
            body: nil, dedupKey: "createPurchase-u-t", trigger: "SyncHistoricalData", transactionId: "t"))
        networkProvider.response = makeHTTPResponse(statusCode: 200)
        networkProvider.responseData = Data(#"{"user_id":"u"}"#.utf8)
        await makeProcessor(reportsGate: gate).processStoredRequests()?.value
        XCTAssertTrue(requestsStorage.storedRequests.isEmpty)
        XCTAssertFalse(gate.wasReported("t"))
    }

    func testBlockedReplaysAreRemovedWithoutAcknowledgingOrChangingOwner() async throws {
        let gate = TransactionReportsGate()
        let access = TransactionAccess(localStorage: MockLocalStorage())
        let processor = makeProcessor(reportsGate: gate, transactionAccess: access)
        networkProvider.response = makeHTTPResponse(statusCode: 422)
        for code in ["restore_required", "invalid_transaction"] {
            let item = StoredRequest(url: baseURL + "v4/users/u/purchases", method: "POST",
                                     body: nil, dedupKey: "createPurchase-u-" + code, transactionId: code)
            errorHandler.errorToReturn = QonversionError(type: .unknown,
                additionalInfo: [ErrorConstants.statusCodeKey.rawValue: 422], apiCode: code)
            requestsStorage.append(item)
            await processor.processStoredRequests()?.value
            XCTAssertTrue(requestsStorage.storedRequests.isEmpty)
            XCTAssertFalse(gate.wasReported(code))
            XCTAssertTrue(access.snapshot().blocksReport(code, userId: "u"))
            XCTAssertFalse(access.snapshot().blocksReport(code, userId: "another"))
            requestsStorage.append(item)
            await processor.processStoredRequests()?.value
            XCTAssertTrue(requestsStorage.storedRequests.isEmpty)
        }
        XCTAssertEqual(networkProvider.sentRequests.count, 2)
    }

    func testDefinitivelyRejectedReplayDoesNotCountAsDelivered() async {
        let reportsGate = TransactionReportsGate()
        requestsStorage.append(StoredRequest(
            url: baseURL + "v4/users/u/purchases", method: "POST", body: nil,
            dedupKey: "createPurchase-u-tx1", transactionId: "tx1"
        ))
        networkProvider.response = makeHTTPResponse(statusCode: 422)
        errorHandler.errorToReturn = QonversionError(
            type: .receiptValidationError, additionalInfo: [ErrorConstants.statusCodeKey.rawValue: 422],
            apiCode: "conflicting_purchase_found", apiType: "logical"
        )
        let processor = makeProcessor(reportsGate: reportsGate)

        await processor.processStoredRequests()?.value

        XCTAssertTrue(requestsStorage.storedRequests.isEmpty)
        XCTAssertEqual(networkProvider.sentRequests.count, 1)
        XCTAssertFalse(reportsGate.wasReported("tx1"))
        XCTAssertNotNil(reportsGate.tryTake("tx1"))
    }

    func testReplayContinuesWhileTheFirstStoreKitObservationIsSuspended() async throws {
        for transient in [false, true] {
            let gate = TransactionReportsGate()
            let access = TransactionAccess(localStorage: MockLocalStorage())
            let provider = MockNetworkProvider()
            let processor = makeProcessor(reportsGate: gate, networkProvider: provider, transactionAccess: access)
            for id in ["first", "next"] {
                requestsStorage.append(StoredRequest(
                    url: baseURL + "v4/users/u/purchases", method: "POST", body: Data(id.utf8),
                    dedupKey: "createPurchase-u-" + id, transactionId: id
                ))
            }

            let observation = expectation(description: "StoreKit is waiting")
            let nextSend = expectation(description: "Next payment was sent")
            let blocked = ProcessorAsyncGate()
            let session = gate.currentSession
            provider.responseData = Data(#"{"user_id":"u"}"#.utf8)
            if transient { provider.errorSequence = [URLError(.networkConnectionLost), nil] }
            provider.onSend = { [weak provider] in
                guard provider?.sentRequests.count == 1 else {
                    nextSend.fulfill()
                    return
                }
                let claim = gate.tryTakeForObservation("first", in: session) {
                    observation.fulfill()
                    await blocked.wait()
                }
                XCTAssertNil(claim)
            }
            let replay = processor.processStoredRequests()
            await fulfillment(of: [observation, nextSend], timeout: 1)
            let first = requestsStorage.fetchRequests().first { $0.transactionId == "first" }
            XCTAssertEqual(first?.attempt, transient ? 2 : nil)
            XCTAssertEqual(access.snapshot().queued.contains("first"), transient)
            XCTAssertEqual(access.owner(of: "first"), "u")
            await blocked.open()
            await replay?.value
            XCTAssertEqual(provider.sentRequests.count, 2)
            XCTAssertTrue(gate.wasReported("next"))
            XCTAssertEqual(gate.wasReported("first"), !transient)
            XCTAssertEqual(requestsStorage.fetchRequests().compactMap(\.transactionId), transient ? ["first"] : [])
        }
    }

    func testReplayKeepsTheOriginalRequestUntilTheDecisionIsPersisted() async throws {
        let local = MockLocalStorage()
        let access = TransactionAccess(localStorage: local)
        access.bindIfUnknown("tx", to: "u")
        local.setError = MockError.stubbed
        let gate = TransactionReportsGate()
        let processor = makeProcessor(reportsGate: gate, transactionAccess: access)
        requestsStorage.append(StoredRequest(
            url: baseURL + "v4/users/u/purchases", method: "POST", body: Data("proof".utf8),
            dedupKey: "createPurchase-u-tx", transactionId: "tx"
        ))
        networkProvider.responseData = Data(#"{"user_id":"u"}"#.utf8)

        await processor.processStoredRequests()?.value
        XCTAssertEqual(requestsStorage.storedRequests.first?.attempt, 2)
        XCTAssertEqual(requestsStorage.storedRequests.first?.body, Data("proof".utf8))
        XCTAssertTrue(access.snapshot().queued.contains("tx"))
        XCTAssertFalse(gate.wasReported("tx"))

        local.setError = nil
        await processor.processStoredRequests()?.value
        XCTAssertTrue(requestsStorage.storedRequests.isEmpty)
        XCTAssertFalse(access.snapshot().queued.contains("tx"))
        XCTAssertTrue(gate.wasReported("tx"))
    }

    func testPreviousReplayCannotOverwriteANewerRestoredOwner() throws {
        let access = TransactionAccess(localStorage: MockLocalStorage())
        access.bindIfUnknown("tx", to: "a")
        access.confirm("tx", ownerId: "new-owner")

        try access.recordReplay("tx", reportedBy: "a", result: .accepted(ownerId: nil))
        try access.recordReplay("tx", reportedBy: "a", result: .rejected(since: 0))
        let state = access.snapshot()
        XCTAssertEqual(state.owners["tx"], "new-owner")
        XCTAssertFalse(state.denials.contains("tx"))
    }

    func testReplayOfAnInvalidPurchaseRequestStaysRetriable() async {
        let reportsGate = TransactionReportsGate()
        requestsStorage.append(StoredRequest(
            url: baseURL + "v4/users/u/purchases", method: "POST", body: nil,
            dedupKey: "createPurchase-u-tx1", transactionId: "tx1"
        ))
        networkProvider.response = makeHTTPResponse(statusCode: 400)
        errorHandler.errorToReturn = QonversionError(type: .invalidRequest, message: "invalid data")
        let processor = makeProcessor(reportsGate: reportsGate)

        await processor.processStoredRequests()?.value
        XCTAssertEqual(requestsStorage.storedRequests.first?.attempt, 2)

        XCTAssertEqual(requestsStorage.storedRequests.first?.transactionId, "tx1")
        XCTAssertFalse(reportsGate.wasReported("tx1"))
        XCTAssertNotNil(reportsGate.tryTake("tx1"))
    }

    func testUnparseablePurchaseReplayRetainsProofAndReleasesClaimUntilMatchingAck() async throws {
        let gate = TransactionReportsGate()
        let processor = makeProcessor(reportsGate: gate)
        let proof = Data("proof".utf8)
        requestsStorage.append(StoredRequest(
            url: baseURL + "v4/users/u/purchases", method: "POST", body: proof,
            dedupKey: "createPurchase-u-tx1", transactionId: "tx1"
        ))
        networkProvider.response = makeHTTPResponse(statusCode: 200)
        for (index, invalid) in ["<html>Proxy</html>", "{", "", "{}", #"{"user_id":null}"#, #"{"user_id":""}"#, #"{"user_id":"other"}"#, #"{"user_id":42}"#, #"{"error":{"code":"unknown"}}"#].enumerated() {
            networkProvider.responseData = Data(invalid.utf8)
            await processor.processStoredRequests()?.value

            let stored = try XCTUnwrap(requestsStorage.storedRequests.first)
            XCTAssertEqual(stored.attempt, index + 2)
            XCTAssertEqual(stored.body, proof)
            XCTAssertFalse(gate.wasReported("tx1"))
        }

        networkProvider.responseData = Data(#"{"user_id":"u"}"#.utf8)
        await processor.processStoredRequests()?.value
        XCTAssertTrue(requestsStorage.storedRequests.isEmpty)
        XCTAssertTrue(gate.wasReported("tx1"))
    }

    func testLivePurchaseDecodeFailureQueuesAndDoesNotEvictEarlierProof() async throws {
        let processor = makeProcessor(retriableRequestKinds: [.createPurchase])
        let request = Request.createPurchase(userId: "u", body: ["store_data": ["transaction_id": "tx1", "receipt": "proof"] as RequestBodyDict])
        networkProvider.response = makeHTTPResponse(statusCode: 200)
        for response in ["<html>Proxy</html>", "{", "", "{}", #"{"user_id":null}"#, #"{"user_id":""}"#, #"{"user_id":"other"}"#, #"{"user_id":42}"#, #"{"error":{"code":"unknown"}}"#] {
            networkProvider.responseData = Data(response.utf8)
            do {
                _ = try await processor.process(request: request, responseType: PurchaseReportResponse.self)
                XCTFail("An invalid acknowledgement must not confirm delivery")
            } catch {
                XCTAssertEqual((error as? QonversionError)?.type, .invalidResponse)
            }
            XCTAssertEqual(requestsStorage.storedRequests.compactMap(\.transactionId), ["tx1"])
            let body = try JSONSerialization.jsonObject(with: XCTUnwrap(requestsStorage.storedRequests.first?.body)) as? [String: Any]
            XCTAssertEqual((body?["store_data"] as? [String: Any])?["receipt"] as? String, "proof")
        }

        networkProvider.responseData = Data(#"{"user_id":"u"}"#.utf8)
        let delivered = try await processor.process(request: request, responseType: PurchaseReportResponse.self)
        XCTAssertEqual(delivered.userId, "u")
        XCTAssertTrue(requestsStorage.storedRequests.isEmpty)
    }

    func testADeliveredReplayHandsTheTransactionBackToTheSweepAsAlreadyReported() async {
        // The replay only POSTs — it never finishes the StoreKit transaction
        // and never surfaces a deferred purchase. Holding the id would strand
        // the transaction for the whole session.
        let reportsGate = TransactionReportsGate()
        requestsStorage.append(StoredRequest(
            url: baseURL + "v4/users/u/purchases",
            method: "POST",
            body: nil,
            dedupKey: "createPurchase-u-tx1",
            transactionId: "tx1"
        ))
        networkProvider.response = makeHTTPResponse(statusCode: 200)
        networkProvider.responseData = Data(#"{"user_id":"u"}"#.utf8)
        let processor = makeProcessor(reportsGate: reportsGate)

        await processor.processStoredRequests()?.value

        XCTAssertTrue(requestsStorage.storedRequests.isEmpty)
        XCTAssertEqual(networkProvider.sentRequests.count, 1)
        XCTAssertTrue(reportsGate.wasReported("tx1"), "the delivery must be recorded so nobody posts it twice")
        XCTAssertNotNil(reportsGate.tryTake("tx1"), "the sweep must still be able to finish and surface it")
    }

    func testAReplayThatTripsTheLatchKeepsItsEntryQueued() async {
        // The doc contract of processStoredRequests: a latched critical error
        // stops the replay WITHOUT removing anything.
        let latch = CriticalErrorLatch()
        requestsStorage.append(StoredRequest(
            url: baseURL + "v4/users/u/purchases",
            method: "POST",
            body: nil,
            dedupKey: "createPurchase-u-tx1",
            transactionId: "tx1"
        ))
        networkProvider.response = makeHTTPResponse(statusCode: 401)
        errorHandler.errorToReturn = QonversionError(type: .critical)
        let processor = makeProcessor(criticalErrorLatch: latch)

        processor.processStoredRequests()
        await waitUntil { latch.error != nil }

        XCTAssertNotNil(latch.error, "a revoked key must latch")
        XCTAssertEqual(requestsStorage.storedRequests.count, 1, "the entry must wait for a launch where the key works")
    }

    func testAReplayThatTripsTheLatchReleasesTheTransactionForTheNextLaunch() async {
        let reportsGate = TransactionReportsGate()
        let latch = CriticalErrorLatch()
        requestsStorage.append(StoredRequest(
            url: baseURL + "v4/users/u/purchases",
            method: "POST",
            body: nil,
            dedupKey: "createPurchase-u-tx1",
            transactionId: "tx1"
        ))
        networkProvider.response = makeHTTPResponse(statusCode: 401)
        errorHandler.errorToReturn = QonversionError(type: .critical)
        let processor = makeProcessor(reportsGate: reportsGate, criticalErrorLatch: latch)

        processor.processStoredRequests()
        await waitUntil { latch.error != nil }

        XCTAssertFalse(reportsGate.wasReported("tx1"), "a rejected report is not a delivery")
        XCTAssertNotNil(reportsGate.tryTake("tx1"), "an undelivered report must not block the sweep")
    }

    func testAFailedReplayReleasesTheTransactionForTheSweep() async {
        let reportsGate = TransactionReportsGate()
        requestsStorage.append(StoredRequest(
            url: baseURL + "v4/users/u/purchases",
            method: "POST",
            body: nil,
            dedupKey: "createPurchase-u-tx1",
            transactionId: "tx1"
        ))
        networkProvider.error = URLError(.notConnectedToInternet)
        let processor = makeProcessor(reportsGate: reportsGate)

        await processor.processStoredRequests()?.value
        XCTAssertEqual(requestsStorage.storedRequests.first?.attempt, 2)

        XCTAssertNotNil(reportsGate.tryTake("tx1"), "an undelivered report must not block the sweep")
    }

    // MARK: - Attempt and Trigger headers (production parity)

    func testLiveRequestCarriesAttemptOneAndNoTriggerByDefault() async throws {
        let processor = makeProcessor()
        networkProvider.responseData = Data("{}".utf8)

        _ = try? await processor.process(request: Request.getProducts(), responseType: EmptyApiResponse.self)

        let sent = try XCTUnwrap(networkProvider.sentRequests.first)
        XCTAssertEqual(sent.value(forHTTPHeaderField: "Attempt"), "1")
        XCTAssertNil(sent.value(forHTTPHeaderField: "Trigger"))
    }

    func testExplicitTriggerTravelsInTheHeader() async throws {
        let processor = makeProcessor()
        networkProvider.responseData = Data("{}".utf8)

        _ = try? await processor.process(request: Request.getProducts(), responseType: EmptyApiResponse.self, trigger: .restore)

        let sent = try XCTUnwrap(networkProvider.sentRequests.first)
        XCTAssertEqual(sent.value(forHTTPHeaderField: "Trigger"), "Restore")
    }

    func testReplayedRequestCarriesIncrementedAttemptAndOriginalTrigger() async throws {
        let stored = StoredRequest(
            url: baseURL + "v4/users/u1/purchases",
            method: "POST",
            body: nil,
            dedupKey: nil,
            trigger: "Purchase",
            attempt: 1
        )
        requestsStorage.append(stored)
        let processor = makeProcessor()
        networkProvider.response = makeHTTPResponse(statusCode: 200)

        processor.processStoredRequests()
        await waitUntil { !self.networkProvider.sentRequests.isEmpty }

        let sent = try XCTUnwrap(networkProvider.sentRequests.first)
        XCTAssertEqual(sent.value(forHTTPHeaderField: "Attempt"), "2")
        XCTAssertEqual(sent.value(forHTTPHeaderField: "Trigger"), "Purchase")
    }

    func testFailedReplayBumpsThePersistedAttempt() async throws {
        let stored = StoredRequest(
            url: baseURL + "v4/users/u1/purchases",
            method: "POST",
            body: nil,
            dedupKey: nil,
            trigger: "Purchase",
            attempt: 1
        )
        requestsStorage.append(stored)
        let processor = makeProcessor()
        networkProvider.response = makeHTTPResponse(statusCode: 500)

        await processor.processStoredRequests()?.value

        XCTAssertEqual(requestsStorage.storedRequests.count, 1)
        XCTAssertEqual(requestsStorage.storedRequests.first?.attempt, 2, "the next replay must report the true attempt number")
        XCTAssertEqual(requestsStorage.storedRequests.first?.trigger, "Purchase")
    }

    func testRejectedRetriableRequestStoresItsTrigger() async {
        let processor = makeProcessor(retriableRequestKinds: [.createPurchase])
        networkProvider.response = makeHTTPResponse(statusCode: 503)
        errorHandler.errorToReturn = QonversionError(type: .internal)
        let request = Request.createPurchase(userId: "u1", body: ["price": "1"])

        _ = try? await processor.process(request: request, responseType: EmptyApiResponse.self, trigger: .restore)

        XCTAssertEqual(requestsStorage.storedRequests.first?.trigger, "Restore", "the replay must repeat the original flow's trigger")
    }

    func testEmptyBodyOnAnyTwoHundredIsSuccessForNoResponseRequests() async throws {
        let processor = makeProcessor()
        networkProvider.response = makeHTTPResponse(statusCode: 200)
        networkProvider.responseData = Data()

        let result: EmptyApiResponse? = try? await processor.process(request: Request.detachUserFromExperiment(userId: "u1", experimentId: "e1"), responseType: EmptyApiResponse.self)

        XCTAssertNotNil(result, "an acknowledged no-response request must not fail on an empty body")
    }

    func testDeliveredPurchaseReportRemovesItsQueuedCopy() async throws {
        // Entries written before the separate transactionId field still
        // match by exact dedup key and original owner.
        requestsStorage.append(StoredRequest(url: "https://api2.qonversion.io/v4/users/OLD_UID/purchases", method: "POST", body: nil, dedupKey: "createPurchase-OLD_UID-tx42"))
        let processor = makeProcessor(retriableRequestKinds: [.createPurchase])
        networkProvider.response = makeHTTPResponse(statusCode: 200)
        networkProvider.responseData = Data(#"{"user_id":"NEW_UID"}"#.utf8)
        let body: RequestBodyDict = ["store_data": ["transaction_id": "tx42"] as RequestBodyDict]

        _ = try await processor.process(request: Request.createPurchase(userId: "NEW_UID", body: body), responseType: EmptyApiResponse.self)
        XCTAssertEqual(requestsStorage.storedRequests.count, 1, "an unrelated UID must not clear the report")

        networkProvider.responseData = Data()
        do {
            _ = try await processor.process(request: Request.createPurchase(userId: "OLD_UID", body: body), responseType: EmptyApiResponse.self)
            XCTFail("An empty acknowledgement cannot confirm a purchase")
        } catch {
            XCTAssertEqual((error as? QonversionError)?.type, .invalidResponse)
        }
        XCTAssertEqual(requestsStorage.storedRequests.count, 1, "an empty body cannot confirm a purchase")

        networkProvider.responseData = Data(#"{"user_id":"OLD_UID"}"#.utf8)
        _ = try await processor.process(request: Request.createPurchase(userId: "OLD_UID", body: body), responseType: PurchaseReportResponse.self)
        XCTAssertTrue(requestsStorage.storedRequests.isEmpty, "an exact match with an acknowledged response clears the queue")
    }

    func testDeliveredReportDoesNotEvictAnUnrelatedPurchaseOfAHostileUid() async {
        // A backend-issued uid that ends in "-<transactionId>" must not make a
        // delivered report evict somebody else's queued purchase.
        requestsStorage.append(StoredRequest(
            url: "https://api2.qonversion.io/v4/users/QON_evil-tx42/purchases",
            method: "POST",
            body: nil,
            dedupKey: "createPurchase-QON_evil-tx42",
            transactionId: "other-transaction"
        ))
        let processor = makeProcessor(retriableRequestKinds: [.createPurchase])
        networkProvider.response = makeHTTPResponse(statusCode: 200)
        networkProvider.responseData = Data(#"{"user_id":"QON_NEW"}"#.utf8)
        let body: RequestBodyDict = ["store_data": ["transaction_id": "tx42"] as RequestBodyDict]

        _ = try? await processor.process(request: Request.createPurchase(userId: "QON_NEW", body: body), responseType: EmptyApiResponse.self)

        XCTAssertEqual(requestsStorage.storedRequests.count, 1, "an unrelated queued purchase must survive")
    }

    func testQueuedPurchaseCarriesItsTransactionId() async {
        let processor = makeProcessor(retriableRequestKinds: [.createPurchase])
        networkProvider.error = URLError(.notConnectedToInternet)
        let body: RequestBodyDict = ["store_data": ["transaction_id": "tx42"] as RequestBodyDict]

        _ = try? await processor.process(request: Request.createPurchase(userId: "QON_u", body: body), responseType: EmptyApiResponse.self)

        XCTAssertEqual(requestsStorage.storedRequests.first?.transactionId, "tx42")
    }

    func testLegacyStoredRequestDecodesWithAttemptOne() throws {
        let legacyJson = #"{"url": "https://api2.qonversion.io/v4/users/u1/purchases", "method": "POST"}"#

        let stored: StoredRequest = try JSONDecoder().decode(StoredRequest.self, from: Data(legacyJson.utf8))

        XCTAssertEqual(stored.attempt, 1)
        XCTAssertNil(stored.trigger)
    }

    private func waitUntil(file: StaticString = #filePath, line: UInt = #line, _ condition: () -> Bool) async {
        let deadline = DispatchTime.now() + 3
        while !condition() {
            guard DispatchTime.now() < deadline else {
                XCTFail("Request processor checkpoint was not reached", file: file, line: line)
                return
            }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    private func makeHTTPResponse(statusCode: Int) -> HTTPURLResponse {
        HTTPURLResponse(
            url: URL(string: baseURL)!,
            statusCode: statusCode,
            httpVersion: nil,
            headerFields: nil
        )!
    }

    // MARK: - offline replay

    func testInitDoesNotTouchStoredRequests() {
        requestsStorage.append(StoredRequest(url: "https://api.qonversion.io/v3/users/u/purchases", method: "POST", body: nil, dedupKey: nil))

        _ = makeProcessor()

        // Replay is explicit (assembly triggers it once per session).
        XCTAssertEqual(requestsStorage.cleanCallsCount, 0)
        XCTAssertTrue(networkProvider.sentRequests.isEmpty)
    }

    func testProcessStoredRequestsResendsWithFreshHeadersAndRemovesDeliveredOnes() async {
        let body = Data("{\"price\": \"9.99\"}".utf8)
        requestsStorage.append(StoredRequest(url: "https://api.qonversion.io/v3/users/u/purchases", method: "POST", body: body, dedupKey: nil))
        let processor = makeProcessor()

        processor.processStoredRequests()

        await waitUntil { self.networkProvider.sentRequests.count >= 1 && self.requestsStorage.fetchRequests().isEmpty }
        let resent = networkProvider.sentRequests.first
        XCTAssertEqual(resent?.url?.absoluteString, "https://api.qonversion.io/v3/users/u/purchases")
        XCTAssertEqual(resent?.httpMethod, "POST")
        XCTAssertEqual(resent?.httpBody, body)
        XCTAssertEqual(resent?.value(forHTTPHeaderField: "X-Test-Header"), "test", "headers are rebuilt fresh on resend")
        XCTAssertTrue(requestsStorage.fetchRequests().isEmpty, "a delivered request is removed from the queue")
    }

    func testProcessStoredRequestsKeepsRequestForNextSessionOnTransportFailure() async {
        requestsStorage.append(StoredRequest(url: "https://api.qonversion.io/v3/users/u/purchases", method: "POST", body: nil, dedupKey: nil))
        networkProvider.error = URLError(.notConnectedToInternet)
        let processor = makeProcessor()

        processor.processStoredRequests()

        await waitUntil { self.networkProvider.sentRequests.count >= 1 }
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(requestsStorage.fetchRequests().map(\.url), ["https://api.qonversion.io/v3/users/u/purchases"])
        XCTAssertEqual(requestsStorage.cleanCallsCount, 0, "the queue must not be dropped wholesale")
    }

    func testCleanDuringReplayStopsTheSendsAndKeepsTheQueueEmpty() async {
        // The user switched mid-replay: the queue belongs to the previous user
        // and was just cleaned — the snapshot must not resurrect it, neither by
        // sending the remaining entries nor by re-queueing a failed one.
        requestsStorage.append(StoredRequest(url: "https://api.qonversion.io/v3/users/u/purchases", method: "POST", body: nil, dedupKey: "first"))
        requestsStorage.append(StoredRequest(url: "https://api.qonversion.io/v3/users/u/devices", method: "POST", body: nil, dedupKey: "second"))
        let gate = ProcessorAsyncGate()
        networkProvider.onSend = { await gate.wait() }
        networkProvider.error = URLError(.notConnectedToInternet)
        let processor = makeProcessor()

        processor.processStoredRequests()
        await waitUntil { self.networkProvider.sentRequests.count == 1 }
        requestsStorage.clean()
        await gate.open()
        try? await Task.sleep(nanoseconds: 200_000_000)

        XCTAssertTrue(requestsStorage.fetchRequests().isEmpty, "a failed entry must not be re-appended to a cleaned queue")
        XCTAssertEqual(networkProvider.sentRequests.count, 1, "the remaining snapshot entries belong to the previous user")
    }

    func testProcessStoredRequestsSkipsWhenCriticalErrorLatched() async {
        requestsStorage.append(StoredRequest(url: "https://api.qonversion.io/v3/users/u/purchases", method: "POST", body: nil, dedupKey: nil))
        let latch = CriticalErrorLatch()
        latch.latch(QonversionError(type: .critical))
        let processor = makeProcessor(criticalErrorLatch: latch)

        processor.processStoredRequests()

        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(networkProvider.sentRequests.isEmpty, "a revoked project key must stop the replay")
        XCTAssertEqual(requestsStorage.fetchRequests().count, 1)
    }

    func testProcessStoredRequestsKeepsRequestOn5xx() async {
        requestsStorage.append(StoredRequest(url: "https://api.qonversion.io/v3/users/u/purchases", method: "POST", body: nil, dedupKey: nil))
        networkProvider.response = makeHTTPResponse(statusCode: 503)
        let processor = makeProcessor()

        processor.processStoredRequests()

        await waitUntil { self.networkProvider.sentRequests.count >= 1 }
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(requestsStorage.fetchRequests().count, 1, "the backend did not process the request — it must stay queued")
    }

    func testProcessStoredRequestsRemovesRequestOnPermanent4xx() async {
        requestsStorage.append(StoredRequest(url: "https://api.qonversion.io/v3/users/u/purchases", method: "POST", body: nil, dedupKey: nil))
        networkProvider.response = makeHTTPResponse(statusCode: 400)
        let processor = makeProcessor()

        processor.processStoredRequests()

        await waitUntil { self.requestsStorage.fetchRequests().isEmpty }
        XCTAssertTrue(requestsStorage.fetchRequests().isEmpty, "a permanently rejected request must not loop forever")
    }

    func testServerErrorOnRetriableRequestIsStoredForReplay() async {
        networkProvider.response = makeHTTPResponse(statusCode: 503)
        errorHandler.errorToReturn = QonversionError(type: .internal)
        let processor = makeProcessor(retriableRequestKinds: [.createPurchase])

        _ = try? await processor.process(
            request: .createPurchase(userId: "u", body: ["store_data": ["transaction_id": "t1"] as RequestBodyDict]),
            responseType: EmptyApiResponse.self
        )

        XCTAssertEqual(requestsStorage.storedRequests.count, 1, "5xx means the backend did not process the purchase")
    }

    func testPurchaseWithoutTransactionIdGetsNoDedupKey() async {
        networkProvider.error = URLError(.notConnectedToInternet)
        let processor = makeProcessor(retriableRequestKinds: [.createPurchase])

        // Two DIFFERENT purchases, both without a transaction id.
        _ = try? await processor.process(request: .createPurchase(userId: "u", body: ["price": "1"]), responseType: EmptyApiResponse.self)
        _ = try? await processor.process(request: .createPurchase(userId: "u", body: ["price": "2"]), responseType: EmptyApiResponse.self)

        XCTAssertEqual(requestsStorage.storedRequests.count, 2, "without a transaction id the dedup must not collapse distinct purchases")
        XCTAssertNil(requestsStorage.storedRequests.first?.dedupKey ?? nil)
    }

    // MARK: - storing failed retriable requests

    func testTransportFailureOfRetriableRequestIsStored() async {
        networkProvider.error = URLError(.notConnectedToInternet)
        let processor = makeProcessor(retriableRequestKinds: [.createPurchase])

        _ = try? await processor.process(
            request: .createPurchase(userId: "u", body: ["price": "9.99", "store_data": ["transaction_id": "t1"] as RequestBodyDict]),
            responseType: EmptyApiResponse.self
        )

        XCTAssertEqual(requestsStorage.storedRequests.count, 1)
        XCTAssertEqual(requestsStorage.storedRequests.first?.url, "https://api.qonversion.io/v4/users/u/purchases")
        XCTAssertEqual(requestsStorage.storedRequests.first?.method, "POST")
        XCTAssertEqual(requestsStorage.storedRequests.first?.dedupKey, "createPurchase-u-t1",
                       "the transaction id keys the dedup so the same purchase never queues twice")
    }

    func testLiveTransportFailureIsQueuedForTheOriginalUserAfterASwitch() async {
        let gate = ProcessorAsyncGate()
        networkProvider.onSend = { await gate.wait() }
        networkProvider.error = URLError(.notConnectedToInternet)
        let processor = makeProcessor(retriableRequestKinds: [.createPurchase])
        let body: RequestBodyDict = ["store_data": ["transaction_id": "t1"] as RequestBodyDict]

        let sending = Task {
            _ = try? await processor.process(request: .createPurchase(userId: "OLD_UID", body: body), responseType: EmptyApiResponse.self)
        }
        await waitUntil { self.networkProvider.sentRequests.count == 1 }
        requestsStorage.clean()
        await gate.open()
        _ = await sending.value

        XCTAssertEqual(requestsStorage.storedRequests.compactMap(\.purchaseUserId), ["OLD_UID"])
    }

    func testLiveServerFailureIsQueuedForTheOriginalUserAfterASwitch() async {
        // Same window, the 5xx branch: the backend answered "not processed"
        // for a request that belongs to the previous user.
        let gate = ProcessorAsyncGate()
        networkProvider.onSend = { await gate.wait() }
        networkProvider.response = makeHTTPResponse(statusCode: 503)
        errorHandler.errorToReturn = QonversionError(type: .internal)
        let processor = makeProcessor(retriableRequestKinds: [.createPurchase])
        let body: RequestBodyDict = ["store_data": ["transaction_id": "t1"] as RequestBodyDict]

        let sending = Task {
            _ = try? await processor.process(request: .createPurchase(userId: "OLD_UID", body: body), responseType: EmptyApiResponse.self)
        }
        await waitUntil { self.networkProvider.sentRequests.count == 1 }
        requestsStorage.clean()
        await gate.open()
        _ = await sending.value

        XCTAssertEqual(requestsStorage.storedRequests.compactMap(\.purchaseUserId), ["OLD_UID"])
    }

    func testPurchaseTimeoutOrMissingRelationPreservesTheReport() async {
        let processor = makeProcessor(retriableRequestKinds: [.createPurchase])
        for status in [404, 408] {
            networkProvider.response = makeHTTPResponse(statusCode: status)
            errorHandler.errorToReturn = QonversionError(type: .invalidRequest)
            let body: RequestBodyDict = ["store_data": ["transaction_id": "tx-\(status)"] as RequestBodyDict]
            _ = try? await processor.process(request: .createPurchase(userId: "u", body: body), responseType: EmptyApiResponse.self)
        }

        XCTAssertEqual(requestsStorage.storedRequests.compactMap(\.transactionId), ["tx-404", "tx-408"])
    }

    func testSamePurchaseFailingTwiceIsQueuedOnce() async {
        networkProvider.error = URLError(.notConnectedToInternet)
        let processor = makeProcessor(retriableRequestKinds: [.createPurchase])
        let request = Request.createPurchase(userId: "u", body: ["price": "9.99", "store_data": ["transaction_id": "t1"] as RequestBodyDict])

        _ = try? await processor.process(request: request, responseType: EmptyApiResponse.self)
        _ = try? await processor.process(request: request, responseType: EmptyApiResponse.self)

        XCTAssertEqual(requestsStorage.storedRequests.count, 1)
    }

    func testTransportFailureOfNonRetriableRequestIsNotStored() async {
        networkProvider.error = URLError(.notConnectedToInternet)
        let processor = makeProcessor(retriableRequestKinds: [.createPurchase])

        _ = try? await processor.process(request: .getUser(id: "u"), responseType: EmptyApiResponse.self)

        XCTAssertTrue(requestsStorage.storedRequests.isEmpty)
    }

    func testHttpErrorOfRetriableRequestIsNotStored() async {
        // The backend answered — delivery succeeded, resending would duplicate.
        errorHandler.errorToReturn = QonversionError(type: .internal)
        let processor = makeProcessor(retriableRequestKinds: [.createPurchase])

        _ = try? await processor.process(
            request: .createPurchase(userId: "u", body: ["price": "9.99"]),
            responseType: EmptyApiResponse.self
        )

        XCTAssertTrue(requestsStorage.storedRequests.isEmpty)
    }

    // MARK: - Success path

    func testSuccessPathDecodesResponse() async throws {
        networkProvider.responseData = Data("{\"id\": \"abc\"}".utf8)
        networkProvider.response = makeHTTPResponse(statusCode: 200)
        let processor = makeProcessor()

        let result = try await processor.process(request: .getUser(id: "u"), responseType: ProcessorTestPayload.self)

        XCTAssertEqual(result, ProcessorTestPayload(id: "abc"))
        XCTAssertEqual(networkProvider.sentRequests.count, 1)
        XCTAssertEqual(networkProvider.sentRequests.first?.url?.absoluteString, "https://api.qonversion.io/v4/users/u")
        // Headers are added to the outgoing request via HeadersBuilder.
        XCTAssertEqual(headersBuilder.callsCount, 1)
        XCTAssertEqual(networkProvider.sentRequests.first?.value(forHTTPHeaderField: "X-Test-Header"), "test")
        // Error handler is consulted on every response.
        XCTAssertEqual(errorHandler.callsCount, 1)
        XCTAssertEqual(rateLimiter.validatedRequests, [.getUser(id: "u")])
    }

    // MARK: - Rate limiting

    func testRateLimitErrorIsThrownBeforeNetworkCall() async {
        rateLimiter.errorToReturn = QonversionError(type: .rateLimitExceeded)
        let processor = makeProcessor()

        do {
            _ = try await processor.process(request: .getUser(id: "u"), responseType: ProcessorTestPayload.self)
            XCTFail("Expected rate limit error")
        } catch {
            XCTAssertEqual((error as? QonversionError)?.type, .rateLimitExceeded)
        }

        XCTAssertTrue(networkProvider.sentRequests.isEmpty)
        XCTAssertEqual(headersBuilder.callsCount, 0)
    }

    // MARK: - Rate limit exemptions

    func testSdkInitiatedRequestsAreExemptFromTheRateLimit() async {
        // The legacy client rate-limited only what the host can spam. A
        // properties flush is emitted by the SDK itself, and dropping it loses
        // data the host never asked for twice.
        let propertiesBody: RequestBodyDict = ["key": "value"]
        let exempt: [Request] = [
            .sendProperties(userId: "u", body: propertiesBody)
        ]

        for request in exempt {
            networkProvider = MockNetworkProvider()
            rateLimiter = MockRateLimiter()
            rateLimiter.errorToReturn = QonversionError(type: .rateLimitExceeded)
            networkProvider.response = makeHTTPResponse(statusCode: 200)
            networkProvider.responseData = Data("{\"id\": \"abc\"}".utf8)
            let processor = makeProcessor()

            _ = try? await processor.process(request: request, responseType: ProcessorTestPayload.self)

            XCTAssertTrue(rateLimiter.validatedRequests.isEmpty, "\(request.kind) is SDK-initiated and must not be rate limited")
            XCTAssertEqual(networkProvider.sentRequests.count, 1, "\(request.kind) must reach the network")
        }
    }

    func testHostDrivenRequestsStayRateLimited() async {
        rateLimiter.errorToReturn = QonversionError(type: .rateLimitExceeded)
        let processor = makeProcessor()

        do {
            _ = try await processor.process(request: .getProperties(userId: "u"), responseType: ProcessorTestPayload.self)
            XCTFail("Expected rate limit error")
        } catch {
            XCTAssertEqual((error as? QonversionError)?.type, .rateLimitExceeded)
        }
        XCTAssertEqual(rateLimiter.validatedRequests.count, 1)
    }

    func testOfferSigningStaysRateLimited() async {
        // Qonversion.getPromotionalOffer(for:discountId:) is public API — the
        // host can call it in a loop, so the 5/s cap applies exactly as it did
        // in the legacy client.
        rateLimiter.errorToReturn = QonversionError(type: .rateLimitExceeded)
        let processor = makeProcessor()
        let offerBody: RequestBodyDict = ["product_id": "p"]

        do {
            _ = try await processor.process(request: .signPromoOffer(userId: "u", offerId: "o", body: offerBody), responseType: ProcessorTestPayload.self)
            XCTFail("Expected rate limit error")
        } catch {
            XCTAssertEqual((error as? QonversionError)?.type, .rateLimitExceeded)
        }
        XCTAssertEqual(rateLimiter.validatedRequests.count, 1)
        XCTAssertTrue(networkProvider.sentRequests.isEmpty)
    }

    // MARK: - Transport error

    func testTransportErrorIsWrappedIntoInvalidResponse() async {
        networkProvider.error = MockError.stubbed
        let processor = makeProcessor()

        do {
            _ = try await processor.process(request: .getUser(id: "u"), responseType: ProcessorTestPayload.self)
            XCTFail("Expected invalidResponse error")
        } catch {
            let qonversionError = error as? QonversionError
            XCTAssertEqual(qonversionError?.type, .invalidResponse)
            XCTAssertEqual(qonversionError?.error as? MockError, .stubbed)
        }
    }

    func testAConnectionFailureSurfacesAsNetworkConnectionFailed() async {
        // No response ever arrived, so ".invalidResponse" describes a response
        // that does not exist — and the host has no way to branch on "offline".
        let connectionErrors: [URLError.Code] = [.notConnectedToInternet, .timedOut, .networkConnectionLost, .cannotConnectToHost, .dnsLookupFailed, .callIsActive, .dataNotAllowed, .cannotFindHost, .secureConnectionFailed]

        for code in connectionErrors {
            networkProvider = MockNetworkProvider()
            networkProvider.error = URLError(code)
            let processor = makeProcessor()

            do {
                _ = try await processor.process(request: .getUser(id: "u"), responseType: ProcessorTestPayload.self)
                XCTFail("Expected the connection failure to surface")
            } catch {
                let qonversionError = error as? QonversionError
                XCTAssertEqual(qonversionError?.type, .networkConnectionFailed, "\(code) is a connection failure")
                XCTAssertEqual((qonversionError?.error as? URLError)?.code, code, "the underlying error stays attached")
            }
        }
    }

    func testAnUnresolvableHostIsRetriedLikeAnyConnectionFailure() async {
        // CFNetwork reports an offline DNS failure as -1003, not -1006.
        networkProvider.error = URLError(.cannotFindHost)
        let processor = makeProcessor()

        _ = try? await processor.process(request: .getUser(id: "u"), responseType: ProcessorTestPayload.self)

        XCTAssertEqual(networkProvider.sentRequests.count, RequestProcessor.maxTransportRetries + 1)
    }

    // MARK: - cancellation is not an offline failure

    func testACanceledSendIsNotQueuedForReplay() async {
        // The request may well have reached the backend — replaying it would
        // report the same purchase twice.
        networkProvider.error = URLError(.cancelled)
        let processor = makeProcessor(retriableRequestKinds: [.createPurchase])

        _ = try? await processor.process(
            request: .createPurchase(userId: "u", body: ["store_data": ["transaction_id": "t1"] as RequestBodyDict]),
            responseType: EmptyApiResponse.self
        )

        XCTAssertTrue(requestsStorage.storedRequests.isEmpty, "a canceled send must never be queued")
    }

    func testCancellationDuringTheBackoffStillSurfacesTheTransportFailure() async {
        // The host branches on .networkConnectionFailed to fall back to local
        // entitlements; a CancellationError would hide the outage.
        networkProvider.error = URLError(.notConnectedToInternet)
        let processor = makeProcessor(transportRetryDelayCeiling: 5)

        let task = Task { () -> ProcessorTestPayload in
            return try await processor.process(request: .getUser(id: "u"), responseType: ProcessorTestPayload.self)
        }
        await waitUntil { self.networkProvider.sentRequests.count >= 1 }
        task.cancel()

        do {
            _ = try await task.value
            XCTFail("Expected the transport failure to surface")
        } catch {
            let qonversionError = error as? QonversionError
            XCTAssertEqual(qonversionError?.type, .networkConnectionFailed)
            XCTAssertEqual((qonversionError?.error as? URLError)?.code, .notConnectedToInternet, "the original outage must stay attached")
        }
    }

    // MARK: - Handler-extracted errors

    func testHandlerExtractedErrorIsThrown() async {
        networkProvider.response = makeHTTPResponse(statusCode: 404)
        errorHandler.errorToReturn = QonversionError(type: .unknown, message: "not found")
        let processor = makeProcessor()

        do {
            _ = try await processor.process(request: .getUser(id: "u"), responseType: ProcessorTestPayload.self)
            XCTFail("Expected handler error")
        } catch {
            let qonversionError = error as? QonversionError
            XCTAssertEqual(qonversionError?.type, .unknown)
            XCTAssertEqual(qonversionError?.message, "not found")
        }
        // Non-critical errors do not latch: a second call still reaches the network.
        errorHandler.errorToReturn = nil
        networkProvider.response = makeHTTPResponse(statusCode: 200)
        networkProvider.responseData = Data("{\"id\": \"abc\"}".utf8)
        do {
            _ = try await processor.process(request: .getUser(id: "u"), responseType: ProcessorTestPayload.self)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        XCTAssertEqual(networkProvider.sentRequests.count, 2)
    }

    // MARK: - Critical error latch

    func testCriticalErrorLatchesAndBlocksSubsequentRequests() async {
        networkProvider.response = makeHTTPResponse(statusCode: 401)
        errorHandler.errorToReturn = QonversionError(type: .critical, message: "unauthorized")
        let processor = makeProcessor()

        do {
            _ = try await processor.process(request: .getUser(id: "u"), responseType: ProcessorTestPayload.self)
            XCTFail("Expected critical error")
        } catch {
            XCTAssertEqual((error as? QonversionError)?.type, .critical)
        }
        XCTAssertEqual(networkProvider.sentRequests.count, 1)

        // Even if the backend would now succeed, the processor throws immediately.
        errorHandler.errorToReturn = nil
        networkProvider.response = makeHTTPResponse(statusCode: 200)
        networkProvider.responseData = Data("{\"id\": \"abc\"}".utf8)

        do {
            _ = try await processor.process(request: .getProducts(), responseType: ProcessorTestPayload.self)
            XCTFail("Expected latched critical error")
        } catch {
            let qonversionError = error as? QonversionError
            XCTAssertEqual(qonversionError?.type, .critical)
            XCTAssertEqual(qonversionError?.message, "unauthorized")
        }
        // Fixates current behavior: the latch is checked before the rate limiter and
        // the network — neither is touched for the second request, and it stays
        // latched forever (no reset path exists).
        XCTAssertEqual(networkProvider.sentRequests.count, 1)
        XCTAssertEqual(rateLimiter.validatedRequests.count, 1)
    }

    func testACriticalErrorLatchesEveryProcessorSharingTheLatch() async {
        // A revoked project key kills the whole SDK, not the one service that
        // happened to notice: the ObjC client had a single QNAPIClient, so the
        // latch was global by construction. Here the processors are per
        // service on purpose, so they must share one latch object.
        let latch = CriticalErrorLatch()
        networkProvider.response = makeHTTPResponse(statusCode: 401)
        errorHandler.errorToReturn = QonversionError(type: .critical, message: "unauthorized")
        let first = makeProcessor(criticalErrorLatch: latch)

        let secondNetworkProvider = MockNetworkProvider()
        secondNetworkProvider.response = makeHTTPResponse(statusCode: 200)
        secondNetworkProvider.responseData = Data("{\"id\": \"abc\"}".utf8)
        let secondRateLimiter = MockRateLimiter()
        let second = makeProcessor(criticalErrorLatch: latch, networkProvider: secondNetworkProvider, rateLimiter: secondRateLimiter)

        do {
            _ = try await first.process(request: .getUser(id: "u"), responseType: ProcessorTestPayload.self)
            XCTFail("Expected critical error")
        } catch {
            XCTAssertEqual((error as? QonversionError)?.type, .critical)
        }

        do {
            _ = try await second.process(request: .getProducts(), responseType: ProcessorTestPayload.self)
            XCTFail("Expected the latched critical error on the other processor")
        } catch {
            let qonversionError = error as? QonversionError
            XCTAssertEqual(qonversionError?.type, .critical)
            XCTAssertEqual(qonversionError?.message, "unauthorized")
        }

        XCTAssertTrue(secondNetworkProvider.sentRequests.isEmpty, "the second processor must refuse before the network")
        XCTAssertTrue(secondRateLimiter.validatedRequests.isEmpty, "the latch is checked before the rate limiter")
    }

    func testALatchedProcessorStillQueuesADataDeliveryRequest() async {
        // The latch is shared SDK-wide, so an entitlements 401 can latch it
        // while a purchase is being reported. Refusing the report is right —
        // the key is dead — but DROPPING it loses money data the store already
        // charged for. It must go into the offline queue for a later launch,
        // where the key may work again.
        let latch = CriticalErrorLatch()
        latch.latch(QonversionError(type: .critical, message: "unauthorized"))
        let processor = makeProcessor(retriableRequestKinds: [.createPurchase], criticalErrorLatch: latch)
        let purchaseBody: RequestBodyDict = ["store_data": ["transaction_id": "tx-1"] as RequestBodyDict]

        do {
            _ = try await processor.process(request: .createPurchase(userId: "u", body: purchaseBody), responseType: ProcessorTestPayload.self)
            XCTFail("Expected the latched critical error")
        } catch {
            XCTAssertEqual((error as? QonversionError)?.type, .critical)
        }

        XCTAssertTrue(networkProvider.sentRequests.isEmpty, "a revoked key must not reach the network")
        let stored: [StoredRequest] = requestsStorage.fetchRequests()
        XCTAssertEqual(stored.count, 1, "the purchase report must be deferred, not lost")
        XCTAssertEqual(stored.first?.method, "POST")
        XCTAssertEqual(stored.first?.transactionId, "tx-1")
        XCTAssertEqual(stored.first?.dedupKey, "createPurchase-u-tx-1")
        XCTAssertEqual(stored.first?.attempt, 0, "no send was attempted, so the replay must report attempt 1")
    }

    func testALatchedProcessorQueuesNothingForANonRetriableRequest() async {
        let latch = CriticalErrorLatch()
        latch.latch(QonversionError(type: .critical, message: "unauthorized"))
        let processor = makeProcessor(retriableRequestKinds: [.createPurchase], criticalErrorLatch: latch)

        do {
            _ = try await processor.process(request: .getUser(id: "u"), responseType: ProcessorTestPayload.self)
            XCTFail("Expected the latched critical error")
        } catch {
            XCTAssertEqual((error as? QonversionError)?.type, .critical)
        }

        XCTAssertTrue(requestsStorage.fetchRequests().isEmpty, "a read carries no data to deliver — queueing it would only waste a replay")
        XCTAssertTrue(networkProvider.sentRequests.isEmpty)
    }

    func testTheRequestThatTripsTheLatchIsQueuedForReplay() async {
        // The FIRST request answered with a revoked key is the one that latches
        // it — and it carries data the store already charged for. Every request
        // after it is queued; dropping this one loses it permanently.
        networkProvider.response = makeHTTPResponse(statusCode: 401)
        errorHandler.errorToReturn = QonversionError(type: .critical, message: "unauthorized")
        let processor = makeProcessor(retriableRequestKinds: [.createPurchase])
        let purchaseBody: RequestBodyDict = ["store_data": ["transaction_id": "tx-1"] as RequestBodyDict]

        do {
            _ = try await processor.process(request: .createPurchase(userId: "u", body: purchaseBody), responseType: EmptyApiResponse.self)
            XCTFail("Expected the critical error")
        } catch {
            XCTAssertEqual((error as? QonversionError)?.type, .critical)
        }

        XCTAssertNotNil(processor.criticalError, "401 latches the revoked key")
        let stored: [StoredRequest] = requestsStorage.fetchRequests()
        XCTAssertEqual(stored.count, 1, "the purchase that tripped the latch must be deferred, not lost")
        XCTAssertEqual(stored.first?.transactionId, "tx-1")
    }

    func testTheRequestThatTripsTheLatchIsNotQueuedWhenItCarriesNoData() async {
        networkProvider.response = makeHTTPResponse(statusCode: 401)
        errorHandler.errorToReturn = QonversionError(type: .critical, message: "unauthorized")
        let processor = makeProcessor(retriableRequestKinds: [.createPurchase])

        do {
            _ = try await processor.process(request: .getUser(id: "u"), responseType: ProcessorTestPayload.self)
            XCTFail("Expected the critical error")
        } catch {
            XCTAssertEqual((error as? QonversionError)?.type, .critical)
        }

        XCTAssertNotNil(processor.criticalError)
        XCTAssertTrue(requestsStorage.fetchRequests().isEmpty, "a read carries nothing to deliver")
    }

    func testAPermanentlyRejectedPurchaseIsNotQueued() async {
        networkProvider.response = makeHTTPResponse(statusCode: 400)
        errorHandler.errorToReturn = QonversionError(type: .invalidRequest, message: "bad request")
        let processor = makeProcessor(retriableRequestKinds: [.createPurchase])
        let purchaseBody: RequestBodyDict = ["store_data": ["transaction_id": "tx-1"] as RequestBodyDict]

        _ = try? await processor.process(request: .createPurchase(userId: "u", body: purchaseBody), responseType: EmptyApiResponse.self)

        XCTAssertNil(processor.criticalError)
        XCTAssertTrue(requestsStorage.fetchRequests().isEmpty, "a rejected request would be rejected again on every replay")
    }

    func testADeliveredReportDoesNotEvictAQueuedEntryOfTheNextUser() async {
        // The report left for the PREVIOUS uid; the user switch cleaned the
        // queue while it was in flight, and the new user queued the same
        // transaction of its own. The delivery must supersede its own copy,
        // never the entry that belongs to the queue's new generation.
        let gate = ProcessorAsyncGate()
        networkProvider.onSend = { await gate.wait() }
        networkProvider.response = makeHTTPResponse(statusCode: 200)
        networkProvider.responseData = Data(#"{"user_id":"OLD_UID"}"#.utf8)
        let processor = makeProcessor(retriableRequestKinds: [.createPurchase])
        let body: RequestBodyDict = ["store_data": ["transaction_id": "tx42"] as RequestBodyDict]

        let sending = Task {
            _ = try? await processor.process(request: .createPurchase(userId: "OLD_UID", body: body), responseType: EmptyApiResponse.self)
        }
        await waitUntil { self.networkProvider.sentRequests.count == 1 }
        requestsStorage.clean()
        requestsStorage.append(StoredRequest(
            url: "https://api2.qonversion.io/v4/users/NEW_UID/purchases",
            method: "POST",
            body: nil,
            dedupKey: "createPurchase-NEW_UID-tx42",
            transactionId: "tx42"
        ))
        await gate.open()
        _ = await sending.value

        XCTAssertEqual(requestsStorage.fetchRequests().count, 1,
                       "the new user's queued purchase must survive the previous user's delivery")
    }

    func testTheFirstCriticalErrorWins() async {
        let latch = CriticalErrorLatch()
        let first = QonversionError(type: .critical, message: "first")
        let second = QonversionError(type: .critical, message: "second")

        latch.latch(first)
        latch.latch(second)

        XCTAssertEqual(latch.error?.message, first.message)
    }

    // MARK: - 204 No Content + EmptyApiResponse

    func testNoContentWithEmptyApiResponseSkipsDecoding() async throws {
        networkProvider.response = makeHTTPResponse(statusCode: 204)
        networkProvider.responseData = Data()
        // Prove the decoder is bypassed: it would throw if called.
        responseDecoder.error = MockError.stubbed
        let processor = makeProcessor()

        let result = try await processor.process(request: .entitlements(userId: "u"), responseType: EmptyApiResponse.self)

        XCTAssertTrue(type(of: result) == EmptyApiResponse.self)
        XCTAssertEqual(networkProvider.sentRequests.count, 1)
    }

    func testNoContentWithOtherTypeStillGoesThroughDecoder() async {
        // Fixates current behavior: the 204 short-circuit only applies when the expected
        // type is exactly EmptyApiResponse; any other type is decoded from the (empty)
        // body and fails with .invalidResponse.
        networkProvider.response = makeHTTPResponse(statusCode: 204)
        networkProvider.responseData = Data()
        let processor = makeProcessor()

        do {
            _ = try await processor.process(request: .getUser(id: "u"), responseType: ProcessorTestPayload.self)
            XCTFail("Expected decoding failure")
        } catch {
            XCTAssertEqual((error as? QonversionError)?.type, .invalidResponse)
        }
    }

    // MARK: - Decode failure

    func testDecodeFailureIsWrappedIntoInvalidResponse() async {
        networkProvider.response = makeHTTPResponse(statusCode: 200)
        networkProvider.responseData = Data("{\"unexpected\": true}".utf8)
        let processor = makeProcessor()

        do {
            _ = try await processor.process(request: .getUser(id: "u"), responseType: ProcessorTestPayload.self)
            XCTFail("Expected invalidResponse error")
        } catch {
            let qonversionError = error as? QonversionError
            XCTAssertEqual(qonversionError?.type, .invalidResponse)
            XCTAssertTrue(qonversionError?.error is DecodingError)
        }
    }
}

/// A reusable async gate: wait() suspends until open() is called.
private actor ProcessorGateStorage {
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

private final class ProcessorAsyncGate: @unchecked Sendable {
    private let storage = ProcessorGateStorage()
    func open() async { await storage.open() }
    func wait() async { await storage.wait() }
}

extension RequestProcessorTests {

    func testFinalRestoreRefusalDiscardsOnlyThatQueuedRestore() async throws {
        let processor = makeProcessor(retriableRequestKinds: [.createPurchase])
        let request = Request.createPurchase(userId: "u", body: ["store_data": ["transaction_id": "t1"] as RequestBodyDict])
        networkProvider.response = makeHTTPResponse(statusCode: 500)
        errorHandler.errorToReturn = QonversionError(type: .internal, additionalInfo: [ErrorConstants.statusCodeKey.rawValue: 500])
        _ = try? await processor.process(request: request, responseType: PurchaseReportResponse.self, trigger: .restore)
        XCTAssertEqual(requestsStorage.fetchRequests().count, 1)
        let unrelated = [
            StoredRequest(url: baseURL + "v4/users/another/purchases", method: "POST", body: nil,
                          dedupKey: nil, trigger: RequestTrigger.restore.rawValue, transactionId: "t1"),
            StoredRequest(url: baseURL + "v4/users/u/purchases", method: "POST", body: nil,
                          dedupKey: nil, trigger: RequestTrigger.purchase.rawValue, transactionId: "t1"),
            StoredRequest(url: baseURL + "v4/users/u/purchases", method: "POST", body: nil,
                          dedupKey: nil, trigger: RequestTrigger.restore.rawValue, transactionId: "t2")
        ]
        for item in unrelated { requestsStorage.append(item) }
        networkProvider.response = makeHTTPResponse(statusCode: 422)
        errorHandler.errorToReturn = QonversionError(type: .unknown, additionalInfo: [ErrorConstants.statusCodeKey.rawValue: 422], apiCode: "restore_required")
        _ = try? await processor.process(request: request, responseType: PurchaseReportResponse.self, trigger: .restore)
        XCTAssertEqual(networkProvider.sentRequests.count, 2)
        XCTAssertEqual(requestsStorage.fetchRequests(), unrelated)

        networkProvider.response = makeHTTPResponse(statusCode: 200)
        networkProvider.responseData = Data(#"{"user_id":"u"}"#.utf8)
        errorHandler.errorToReturn = nil
        _ = try await processor.process(request: request, responseType: PurchaseReportResponse.self, trigger: .restore)
        XCTAssertEqual(networkProvider.sentRequests.count, 3)
        XCTAssertEqual(requestsStorage.fetchRequests(), unrelated)
    }

    func testReplayUsesCurrentOriginAfterRemovingProxy() async {
        requestsStorage.append(StoredRequest(url: "https://retired.example/v4/users/u/purchases", method: "POST",
            body: Data("t1".utf8), dedupKey: "createPurchase-u-t1", transactionId: "t1"))
        networkProvider.responseData = Data(#"{"user_id":"u"}"#.utf8)
        await makeProcessor().processStoredRequests()?.value
        XCTAssertEqual(networkProvider.sentRequests.first?.url?.host, URL(string: baseURL)?.host)
    }
}

extension RequestProcessorTests {
    func testReplayReplacesProxyPrefixAndPreservesEscapedUID() async {
        let proxy = "https://current.example:8443/path/prefix/"
        requestsStorage.append(StoredRequest(url: "https://retired.example/old/v4/users/a%2Fb/purchases",
            method: "POST", body: Data("proof".utf8), dedupKey: "createPurchase-a/b-t", transactionId: "t"))
        requestsStorage.append(StoredRequest(url: "https://retired.example/old/v4/users/v4/device",
            method: "PUT", body: nil, dedupKey: "updateDevice-v4"))
        networkProvider.responseData = Data(#"{"user_id":"a/b"}"#.utf8)
        await makeProcessor(proxy: proxy).processStoredRequests()?.value
        XCTAssertEqual(networkProvider.sentRequests.compactMap { $0.url?.absoluteString },
                       [proxy + "v4/users/a%2Fb/purchases", proxy + "v4/users/v4/device"])
        XCTAssertTrue(requestsStorage.fetchRequests().isEmpty)
    }

    func testAcknowledgedHistorySettlesReservationWithoutConfirmingAPayment() async {
        let access = TransactionAccess(localStorage: MockLocalStorage())
        let processor = makeProcessor(transactionAccess: access)
        networkProvider.responseData = Data(#"{"user_id":"u"}"#.utf8)
        requestsStorage.append(StoredRequest(url: baseURL + "v4/users/u/purchases", method: "POST", body: nil,
            dedupKey: "createPurchase-u-t", trigger: RequestTrigger.syncHistoricalData.rawValue, transactionId: "t"))
        await processor.processStoredRequests()?.value
        access.userDidChange()
        let state = access.snapshot()
        XCTAssertTrue(requestsStorage.fetchRequests().isEmpty)
        XCTAssertFalse(state.queued.contains("t"))
        XCTAssertEqual(state.revision("t"), 0)
        XCTAssertTrue(state.allows(Qonversion.Transaction(id: "t"), userId: "u"))
        XCTAssertFalse(state.allows(Qonversion.Transaction(id: "t"), userId: "other"))
    }

    func testRestoredRenewalReplayPreservesChainUntilTransferOrRefusal() async throws {
        try await checkRenewalReplay(.restore)
    }

    func testPaymentReplayPreservesChainUntilTransferOrRefusal() async throws {
        try await checkRenewalReplay(.purchase)
    }

    func testBindingOlderQueuedReportAtCapacityKeepsNewerRenewal() async throws {
        for trigger in [RequestTrigger.purchase, .syncHistoricalData, .restore] {
            let storage = MockLocalStorage()
            let access = TransactionAccess(localStorage: storage)
            var state = TransactionAccess.State()
            state.recent = ["paid"] + (1...999).map { String($0) }
            state.subscriptionDates = ["paid": 20]
            state.confirm("paid", userId: "u", ownerId: "u", restoredOriginalId: nil, paymentOriginalId: "O")
            try storage.set(state, forKey: TransactionAccess.storageKey)
            let processor = makeProcessor(retriableRequestKinds: [.createPurchase], transactionAccess: access)
            networkProvider.responseData = Data(#"{"user_id":"u"}"#.utf8)
            let request = Request.createPurchase(userId: "u", body: ["platform": "app_store",
                "purchased_at": "1970-01-01T00:00:10Z",
                "store_data": ["transaction_id": "older", "original_transaction_id": "other", "receipt": "proof"] as RequestBodyDict])
            requestsStorage.append(StoredRequest(url: baseURL + "v4/users/u/purchases", method: "POST",
                body: request.convertToURLRequest(baseURL)?.httpBody, dedupKey: "createPurchase-u-older",
                trigger: trigger.rawValue, transactionId: "older"))
            await processor.processStoredRequests()?.value
            XCTAssertTrue(requestsStorage.fetchRequests().isEmpty)
            let next = Qonversion.Transaction(id: "next", originalId: "O", storeProductType: .autoRenewable)
            XCTAssertTrue(access.snapshot().allows(next, userId: "u"), trigger.rawValue)
            XCTAssertFalse(access.snapshot().allows(next, userId: "other"))
        }
    }

    func testDatedPaymentReplayAdvancesRenewalEvidenceInPurchaseOrder() async throws {
        let access = TransactionAccess(localStorage: MockLocalStorage())
        let processor = makeProcessor(retriableRequestKinds: [.createPurchase], transactionAccess: access)
        networkProvider.responseData = Data(#"{"user_id":"u"}"#.utf8)
        access.userDidChange()
        for (id, day) in [("first", "01"), ("latest", "03"), ("late", "02")] {
            let request = Request.createPurchase(userId: "u", body: ["platform": "app_store",
                "purchased_at": "2026-01-\(day)T00:00:00Z",
                "store_data": ["transaction_id": id, "original_transaction_id": "O", "receipt": "proof"] as RequestBodyDict])
            requestsStorage.append(StoredRequest(url: baseURL + "v4/users/u/purchases", method: "POST",
                body: request.convertToURLRequest(baseURL)?.httpBody, dedupKey: "createPurchase-u-\(id)",
                trigger: RequestTrigger.purchase.rawValue, transactionId: id))
            await processor.processStoredRequests()?.value
            XCTAssertTrue(requestsStorage.fetchRequests().isEmpty)
        }
        let next = Qonversion.Transaction(id: "next", originalId: "O", productId: "pro", storeProductType: .autoRenewable)
        access.reject("first")
        access.reject("late")
        XCTAssertTrue(access.snapshot().allows(next, userId: "u"))
        XCTAssertFalse(access.snapshot().allows(next, userId: "other"))
        access.reject("latest")
        XCTAssertFalse(access.snapshot().allows(next, userId: "u"))
    }

    private func checkRenewalReplay(_ trigger: RequestTrigger) async throws {
        let access = TransactionAccess(localStorage: MockLocalStorage())
        let processor = makeProcessor(retriableRequestKinds: [.createPurchase], transactionAccess: access)
        networkProvider.responseData = Data(#"{"user_id":"u"}"#.utf8)
        access.userDidChange()
        let request = Request.createPurchase(userId: "u", body: ["platform": "app_store",
            "store_data": ["transaction_id": "N", "original_transaction_id": "O", "receipt": "proof"] as RequestBodyDict])
        if trigger == .restore {
            XCTAssertTrue(processor.enqueueRestore(request))
        } else {
            requestsStorage.append(StoredRequest(url: baseURL + "v4/users/u/purchases", method: "POST",
                body: request.convertToURLRequest(baseURL)?.httpBody, dedupKey: "createPurchase-u-N",
                trigger: trigger.rawValue, transactionId: "N"))
        }
        let next = Qonversion.Transaction(id: "next", originalId: "O", productId: "pro", storeProductType: .autoRenewable)
        XCTAssertFalse(access.snapshot().allows(next, userId: "u"))
        await processor.processStoredRequests()?.value
        XCTAssertTrue(requestsStorage.fetchRequests().isEmpty)
        XCTAssertTrue(access.snapshot().allows(next, userId: "u"))
        XCTAssertFalse(access.snapshot().allows(next, userId: "other"))
        try access.recordReplay("N", reportedBy: "u", result: .blocked(since: access.snapshot().revision("N")))
        XCTAssertFalse(access.snapshot().allows(next, userId: "u"))
        access.confirm("N", ownerId: "other")
        XCTAssertFalse(access.snapshot().allows(next, userId: "other"))
        XCTAssertFalse(access.snapshot().allows(next, userId: "u"))
    }

    func testHistoryReplayCannotClearConcurrentPaymentRefusalOrAdvanceRevision() async {
        let access = TransactionAccess(localStorage: MockLocalStorage())
        let processor = makeProcessor(transactionAccess: access)
        networkProvider.responseData = Data(#"{"user_id":"u"}"#.utf8)
        networkProvider.onSend = { try? access.recordReplay("t", reportedBy: "u", result: .blocked(since: 0)) }
        requestsStorage.append(StoredRequest(url: baseURL + "v4/users/u/purchases", method: "POST", body: nil,
            dedupKey: "createPurchase-u-t", trigger: RequestTrigger.syncHistoricalData.rawValue, transactionId: "t"))
        await processor.processStoredRequests()?.value
        XCTAssertTrue(requestsStorage.fetchRequests().isEmpty)
        XCTAssertTrue(access.snapshot().blocksReport("t", userId: "u"))
        XCTAssertEqual(access.snapshot().revision("t"), 0)
    }

    func testHistoryReplayRateLimitDoesNotSuspendAnExistingPayment() async {
        let access = TransactionAccess(localStorage: MockLocalStorage())
        access.confirm("paid", ownerId: "u")
        requestsStorage.append(StoredRequest(url: baseURL + "v4/users/u/purchases", method: "POST", body: nil,
            dedupKey: "createPurchase-u-paid", trigger: RequestTrigger.syncHistoricalData.rawValue, transactionId: "paid"))
        networkProvider.response = makeHTTPResponse(statusCode: 429)
        await makeProcessor(transactionAccess: access).processStoredRequests()?.value
        XCTAssertEqual(requestsStorage.fetchRequests().first?.retry?.status, 429)
        XCTAssertTrue(access.snapshot().allows(Qonversion.Transaction(id: "paid"), userId: "u"))
    }

    func testHistoryAndRestore429KeepUnconfirmedStoreKitAccessAndRetry() async {
        let storage = MockLocalStorage()
        let access = TransactionAccess(localStorage: storage)
        for trigger in [RequestTrigger.restore, .syncHistoricalData] {
            let id = trigger.rawValue
            requestsStorage.append(StoredRequest(url: baseURL + "v4/users/u/purchases", method: "POST", body: nil,
                dedupKey: "createPurchase-u-" + id, trigger: trigger.rawValue, transactionId: id))
        }
        networkProvider.response = makeHTTPResponse(statusCode: 429)
        await makeProcessor(transactionAccess: access).processStoredRequests()?.value
        XCTAssertEqual(requestsStorage.fetchRequests().compactMap { $0.retry?.status }, [429, 429])
        let reloaded = TransactionAccess(localStorage: storage).snapshot()
        for trigger in [RequestTrigger.restore, .syncHistoricalData] {
            XCTAssertTrue(reloaded.allows(Qonversion.Transaction(id: trigger.rawValue), userId: "u"))
        }
    }

    func testPaymentAndRestore429PreserveConfirmedOwnerAfterUserSwitch() async {
        let storage = MockLocalStorage()
        let access = TransactionAccess(localStorage: storage)
        for trigger in [RequestTrigger.purchase, .restore] {
            let id = trigger.rawValue
            access.confirm(id, ownerId: "A")
            requestsStorage.append(StoredRequest(url: baseURL + "v4/users/A/purchases", method: "POST", body: nil,
                dedupKey: "createPurchase-A-" + id, trigger: trigger.rawValue, transactionId: id))
        }
        networkProvider.response = makeHTTPResponse(statusCode: 429)
        await makeProcessor(transactionAccess: access).processStoredRequests()?.value
        XCTAssertEqual(requestsStorage.fetchRequests().compactMap { $0.retry?.status }, [429, 429])
        access.userDidChange()
        let reloaded = TransactionAccess(localStorage: storage).snapshot()
        for trigger in [RequestTrigger.purchase, .restore] {
            let tx = Qonversion.Transaction(id: trigger.rawValue)
            XCTAssertFalse(reloaded.allows(tx, userId: "B"))
            XCTAssertTrue(reloaded.allows(tx, userId: "A"))
        }
    }

    func testReplayThrottlesLocalGrantsUntilPaymentConfirmationOnlyFor429() async {
        let storage = MockLocalStorage()
        let access = TransactionAccess(localStorage: storage)
        for status in [503, 429] {
            requestsStorage = MockRequestsStorage()
            let id = String(status)
            let transaction = Qonversion.Transaction(id: id)
            let processor = makeProcessor(transactionAccess: access)
            requestsStorage.append(StoredRequest(url: baseURL + "v4/users/u/purchases", method: "POST", body: nil,
                dedupKey: "createPurchase-u-" + id, trigger: RequestTrigger.purchase.rawValue, transactionId: id))
            networkProvider.response = makeHTTPResponse(statusCode: status)
            await processor.processStoredRequests()?.value
            let reloaded = TransactionAccess(localStorage: storage)
            XCTAssertEqual(reloaded.snapshot().allows(transaction, userId: "u"), status == 503)
            XCTAssertFalse(reloaded.snapshot().blocksReport(id, userId: "u"))
            XCTAssertTrue(reloaded.snapshot().allows(Qonversion.Transaction(id: "other"), userId: "u"))
            XCTAssertEqual(requestsStorage.fetchRequests().count, 1)
            reloaded.confirm(id, ownerId: "u")
            XCTAssertTrue(reloaded.snapshot().allows(transaction, userId: "u"))
        }
    }
}
