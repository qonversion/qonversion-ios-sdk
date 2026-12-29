//
//  UserPropertiesManagerTests.swift
//  QonversionUnitTests
//
//  Fixation tests for UserPropertiesManager: lock in the current behavior as-is.
//

import XCTest
#if canImport(UIKit) && !os(watchOS)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif
@testable import Qonversion

final class IncrementalDelayCalculatorClampTests: XCTestCase {

    func testHugeRetryCountDoesNotCrashAndRespectsMaxDelay() {
        let calculator = IncrementalDelayCalculator()

        let delay = calculator.countDelay(minDelay: 5, retriesCount: 500)

        XCTAssertLessThanOrEqual(delay, 1000)
        XCTAssertGreaterThan(delay, 0)
    }
}

// Stored legacy input that fails the gateway's per-item value limit.
private let oversizedPropertyValue = String(repeating: "x", count: 1025)
private let invalidProperties = QonversionError(
    type: .invalidRequest,
    additionalInfo: [ErrorConstants.statusCodeKey.rawValue: 400],
    apiCode: "invalid_data",
    apiType: "request"
)
private let propertiesSaved = SendUserPropertiesResult(savedProperties: [], propertyErrors: [])

final class UserPropertiesManagerTests: XCTestCase {

    private var requestProcessor: MockRequestProcessor!
    private var propertiesStorage: UserPropertiesStorage!
    private var integrationsCollector: MockIntegrationsInfoCollector!
    private var userManager: MockUserManager!
    private var config: InternalConfig!
    private var manager: UserPropertiesManager!

    override func setUp() {
        super.setUp()
        requestProcessor = MockRequestProcessor()
        propertiesStorage = UserPropertiesStorage()
        userManager = MockUserManager()
        userManager.user = try? JSONDecoder.qonversionTest.decode(Qonversion.User.self, from: Data(#"{"id": "test-user-id", "created_at": "2023-11-14T22:13:20Z", "environment": "sandbox"}"#.utf8))
        integrationsCollector = MockIntegrationsInfoCollector()
        config = InternalConfig(userId: "test-user-id")
        manager = UserPropertiesManager(
            requestProcessor: requestProcessor,
            propertiesStorage: propertiesStorage,
            delayCalculator: IncrementalDelayCalculator(),
            userIdProvider: config,
            userManager: userManager,
            integrationsInfoCollector: integrationsCollector,
            logger: LoggerWrapper()
        )
    }

    override func tearDown() {
        manager.clearDelayedProperties()
        manager = nil
        propertiesStorage = nil
        requestProcessor = nil
        config = nil
        super.tearDown()
    }

    func testStaleHandoffCannotClaimPropertiesSavedAfterAnotherTeardown() async {
        let provider = CallbackUIDProvider()
        let subject = UserPropertiesManager(requestProcessor: requestProcessor, propertiesStorage: propertiesStorage,
                                            delayCalculator: IncrementalDelayCalculator(), userIdProvider: provider,
                                            userManager: userManager, integrationsInfoCollector: integrationsCollector,
                                            logger: LoggerWrapper(), scheduleHandoff: { _ in })
        provider.read = { [weak subject] in
            // A second teardown commits after the first read the outgoing UID.
            subject?.userDidChange()
            subject?.setCustomUserProperty(key: "new_user_value", value: "new")
            return "previous-user"
        }
        await subject.userWillChange()
        XCTAssertEqual(propertiesStorage.all().map(\.key), ["new_user_value"])
        subject.clearDelayedProperties()
    }

    func testSettersAcrossPreparedSwitchDeliverEachUsersLatestValue() async throws {
        let jobs = CapturedHandoffs()
        let subject = UserPropertiesManager(
            requestProcessor: requestProcessor, propertiesStorage: propertiesStorage,
            delayCalculator: IncrementalDelayCalculator(), userIdProvider: config,
            userManager: userManager, integrationsInfoCollector: integrationsCollector,
            logger: LoggerWrapper(), scheduleHandoff: { jobs.append($0) },
            scheduleProperties: { _, _ in Task {} }
        )
        defer { subject.clearDelayedProperties() }
        config.userId = "outgoing"
        subject.setCustomUserProperty(key: "plan", value: "before")
        await subject.userWillChange()
        subject.setCustomUserProperty(key: "plan", value: "outgoing-latest")
        subject.setCustomUserProperty(key: "outgoing_only", value: "private")
        config.userId = "incoming"
        subject.setCustomUserProperty(key: "plan", value: "incoming-latest")
        requestProcessor.results = [propertiesSaved, propertiesSaved]
        try await subject.sendProperties(force: true)
        subject.userDidChange()
        for job in jobs.actions { await job() }
        try await subject.sendProperties(force: true)

        let writes = requestProcessor.processedRequests.flatMap { request -> [String] in
            guard case let .sendProperties(uid, _, body, _) = request,
                  let properties = body["properties"] as? [RequestBodyDict] else { return [] }
            return properties.compactMap { property in
                guard let key = property["key"] as? String, let value = property["value"] as? String else { return nil }
                return "\(uid):\(key)=\(value)"
            }
        }
        XCTAssertEqual(writes.sorted(), ["incoming:plan=incoming-latest", "outgoing:outgoing_only=private", "outgoing:plan=outgoing-latest"])
    }

    func testAbortedOwnerHandoffLeavesPendingPropertiesRetryable() async throws {
        let property = Qonversion.UserProperty(key: "outgoing", value: "pending")
        propertiesStorage.save(property)
        // The user gate prepares a transition, then rejects the restore after
        // a host identify wins. No userDidChange occurs for the rejected switch.
        await manager.userWillChange()
        XCTAssertEqual(propertiesStorage.all(), [property])
        requestProcessor.results = [propertiesSaved]
        try await manager.sendProperties(force: true)
        XCTAssertTrue(propertiesStorage.all().isEmpty)
    }

    func testTwoCommittedHandoffsForOneUIDDeliverNewestValueLast() async throws {
        let jobs = CapturedHandoffs()
        let subject = UserPropertiesManager(requestProcessor: requestProcessor, propertiesStorage: propertiesStorage,
                                           delayCalculator: IncrementalDelayCalculator(), userIdProvider: config,
                                           userManager: userManager, integrationsInfoCollector: integrationsCollector,
                                           logger: LoggerWrapper(), scheduleHandoff: { jobs.append($0) })
        for value in ["basic", "premium"] {
            propertiesStorage.save(.init(key: "plan", value: value))
            await subject.userWillChange()
            subject.userDidChange()
        }
        requestProcessor.results = [propertiesSaved, propertiesSaved]
        // Independently scheduled jobs may start in either order.
        for job in jobs.actions.reversed() { await job() }
        let values = requestProcessor.processedRequests.compactMap { request -> String? in
            guard case let .sendProperties(_, _, body, _) = request,
                  let properties = body["properties"] as? [RequestBodyDict] else { return nil }
            return properties.first?["value"] as? String
        }
        XCTAssertEqual(values, ["basic", "premium"])
    }

    // MARK: - setUserProperty

    func testSetUserPropertyWithCustomKeyIsRejected() {
        manager.setUserProperty(key: .custom, value: "some value")

        XCTAssertTrue(propertiesStorage.all().isEmpty)
    }

    func testSetUserPropertyWithDefinedKeySavesRawKeyToStorage() {
        manager.setUserProperty(key: .email, value: "test@qonversion.io")

        let saved = propertiesStorage.all()
        XCTAssertEqual(saved, [Qonversion.UserProperty(key: "_q_email", value: "test@qonversion.io")])
    }

    // MARK: - setCustomUserProperty

    // Fixates current behavior: an empty value is silently ignored.
    func testSetCustomUserPropertyWithEmptyValueIsIgnored() {
        manager.setCustomUserProperty(key: "my_key", value: "")

        XCTAssertTrue(propertiesStorage.all().isEmpty)
    }

    func testSetCustomUserPropertyWithNonEmptyValueIsSaved() {
        manager.setCustomUserProperty(key: "my_key", value: "my_value")

        XCTAssertEqual(propertiesStorage.all(), [Qonversion.UserProperty(key: "my_key", value: "my_value")])
    }

    // MARK: - integrations data auto-collection (production parity)

    func testCollectIntegrationsDataStoresAvailableIntegrationIds() {
        integrationsCollector.adjustUserIdResult = "adjust-123"
        integrationsCollector.appsFlyerUserIdResult = "af-456"
        integrationsCollector.facebookAnonymousIdResult = "fb-789"

        manager.collectIntegrationsData()

        let stored: [String: String] = Dictionary(propertiesStorage.all().map { ($0.key, $0.value) }, uniquingKeysWith: { first, _ in first })
        XCTAssertEqual(stored["_q_adjust_adid"], "adjust-123")
        XCTAssertEqual(stored["_q_appsflyer_user_id"], "af-456")
        XCTAssertEqual(stored["_q_fb_anon_id"], "fb-789")
    }

    func testCollectIntegrationsDataSkipsMissingIntegrations() {
        integrationsCollector.adjustUserIdResult = nil
        integrationsCollector.appsFlyerUserIdResult = nil
        integrationsCollector.facebookAnonymousIdResult = nil

        manager.collectIntegrationsData()

        XCTAssertTrue(propertiesStorage.all().isEmpty)
    }

    // MARK: - defined property keys

    func testTenjinKeyMatchesTheCrossPlatformContract() {
        XCTAssertEqual(Qonversion.UserPropertyKey.tenjinAnalyticsInstallationId.rawValue, "_q_tenjin_aiid")
    }

    // MARK: - sendProperties

    func testSendPropertiesSuccessClearsStorageAndSendsRequest() async throws {
        propertiesStorage.save(Qonversion.UserProperty(key: "_q_email", value: "test@qonversion.io"))
        requestProcessor.results = [SendUserPropertiesResult(savedProperties: [], propertyErrors: [])]

        try await manager.sendProperties()

        XCTAssertTrue(propertiesStorage.all().isEmpty)
        XCTAssertEqual(requestProcessor.processedRequests.count, 1)
        guard case let .sendProperties(userId, _, body, _) = requestProcessor.processedRequests[0] else {
            return XCTFail("Expected a .sendProperties request")
        }
        XCTAssertEqual(userId, "test-user-id")
        XCTAssertEqual(body.count, 1)
    }

    // Fixates current behavior: per-property errors in a successful response are only
    // logged — the storage is cleared anyway.
    func testSendPropertiesSuccessWithPropertyErrorsStillClearsStorage() async throws {
        propertiesStorage.save(Qonversion.UserProperty(key: "broken_key", value: "value"))
        requestProcessor.results = [
            SendUserPropertiesResult(
                savedProperties: [],
                propertyErrors: [SendUserPropertiesResult.UserPropertyError(key: "broken_key", error: "invalid")]
            )
        ]

        try await manager.sendProperties()

        XCTAssertTrue(propertiesStorage.all().isEmpty)
    }

    func testSendPropertiesWithEmptyStorageDoesNotHitProcessor() async throws {
        try await manager.sendProperties()

        XCTAssertTrue(requestProcessor.processedRequests.isEmpty)
    }

    // Fixates current behavior: a processor error is swallowed (sendProperties does not
    // rethrow), the properties stay in storage, and a retry is scheduled with a delay of
    // at least 5 seconds (not awaited here).
    func testSendPropertiesFailureKeepsPropertiesInStorage() async throws {
        let property = Qonversion.UserProperty(key: "_q_name", value: "John")
        propertiesStorage.save(property)
        requestProcessor.error = MockError.stubbed

        try await manager.sendProperties()

        XCTAssertEqual(propertiesStorage.all(), [property])
        XCTAssertEqual(requestProcessor.processedRequests.count, 1)
    }

    // MARK: - forceful sending

    func testForceSendPropertiesWaitsOutTheBatchInFlightAndSendsTheRest() async throws {
        // A silent early return here breaks both forceSendProperties() and the
        // properties-before-remote-config invariant.
        let joined = XCTestExpectation(description: "force sender joined the existing post")
        manager = UserPropertiesManager(requestProcessor: requestProcessor, propertiesStorage: propertiesStorage,
                                        delayCalculator: IncrementalDelayCalculator(), userIdProvider: config,
                                        userManager: userManager, integrationsInfoCollector: integrationsCollector,
                                        logger: LoggerWrapper(), onForceSendJoined: { joined.fulfill() })
        propertiesStorage.save(Qonversion.UserProperty(key: "first", value: "1"))
        let gate = PropertiesAsyncGate()
        let started = DoneFlag()
        requestProcessor.onProcess = {
            await started.markDone()
            await gate.wait()
        }
        requestProcessor.results = [
            SendUserPropertiesResult(savedProperties: [], propertyErrors: []),
            SendUserPropertiesResult(savedProperties: [], propertyErrors: []),
        ]

        async let batchInFlight: Void = manager.sendProperties()
        let didStart = await waitForCompletion(of: started, timeout: 3)
        XCTAssertTrue(didStart)
        propertiesStorage.save(Qonversion.UserProperty(key: "second", value: "2"))
        async let forced: Void = manager.sendProperties(force: true)
        do {
            try await requireCheckpoint(joined)
        } catch {
            await gate.open()
            throw error
        }
        await gate.open()
        _ = try await batchInFlight
        _ = try await forced

        XCTAssertEqual(requestProcessor.processedRequests.count, 2, "force must send what the in-flight batch did not cover")
        // A count alone would also pass if force re-sent the SAME batch: what
        // is being pinned is that the second request carries the property the
        // first one could not have covered.
        XCTAssertEqual(sentPropertyKeys(at: 0), ["first"])
        XCTAssertEqual(sentPropertyKeys(at: 1), ["second"])
        XCTAssertTrue(propertiesStorage.all().isEmpty)
    }

    /// The property keys carried by the n-th .sendProperties request body.
    private func sentPropertyKeys(at index: Int) -> [String] {
        guard index < requestProcessor.processedRequests.count else {
            XCTFail("No request at index \(index)")
            return []
        }
        guard case let .sendProperties(_, _, body, _) = requestProcessor.processedRequests[index] else {
            XCTFail("Expected a .sendProperties request at index \(index)")
            return []
        }
        guard let items: RequestBodyArray = body["properties"] as? RequestBodyArray else {
            XCTFail("Expected a `properties` array in the body")
            return []
        }
        return items.compactMap { ($0 as? RequestBodyDict)?["key"] as? String }.sorted()
    }

    // MARK: - user switch

    func testIncomingTimerIsRearmedOnlyIfItFiredWhileTheOldPostWasInFlight() async throws {
        for fireEarly in [true, false] {
            let requestProcessor = MockRequestProcessor()
            let timer = AttributionSchedule()
            let manager = UserPropertiesManager(
                requestProcessor: requestProcessor, propertiesStorage: propertiesStorage,
                delayCalculator: IncrementalDelayCalculator(), userIdProvider: config,
                userManager: userManager, integrationsInfoCollector: integrationsCollector, logger: LoggerWrapper(),
                scheduleProperties: { delay, action in
                    timer.schedule(delay, action: action)
                    return Task {}
                }
            )
            defer { manager.clearDelayedProperties() }
            let oldPost = TestGate("outgoing property post")
            config.userId = "old"
            requestProcessor.results = [MockError.stubbed, propertiesSaved]
            requestProcessor.onProcess = { await oldPost.wait() }
            propertiesStorage.save(.init(key: "shared", value: "value"))
            async let sending: Void = manager.sendProperties()
            try await requireCheckpoint(oldPost.entered)

            config.userId = "new"
            manager.userDidChange()
            manager.setCustomUserProperty(key: "shared", value: "value")
            if fireEarly { try await timer.take(5)() }
            await oldPost.open()
            try await sending

            XCTAssertEqual(timer.delays, [5])
            XCTAssertEqual(propertiesStorage.all().count, 1)
            try await timer.take(5)()
            XCTAssertTrue(propertiesStorage.all().isEmpty)
            XCTAssertTrue(timer.delays.isEmpty)
            XCTAssertEqual(requestProcessor.processedRequests.compactMap { request -> String? in
                if case .sendProperties(let uid, _, _, _) = request { return uid }
                return nil
            }, ["old", "new"])
        }
    }

    func testAUserSwitchDropsThePendingPropertiesBatch() async throws {
        // Properties queued under the previous uid must never be posted under
        // the new one.
        manager.setCustomUserProperty(key: "first", value: "1")
        XCTAssertFalse(propertiesStorage.all().isEmpty, "precondition: the property is pending")

        manager.userDidChange()

        XCTAssertTrue(propertiesStorage.all().isEmpty, "the previous user's batch is dropped")
        try await manager.sendProperties(force: true)
        XCTAssertTrue(requestProcessor.processedRequests.isEmpty, "nothing is sent under the new uid")
    }

    func testThePendingPropertiesBatchIsTornDownWithTheOtherCaches() {
        XCTAssertEqual(manager.userChangeTeardownPriority, UserChangeTeardownPriority.cache)
    }

    func testForceSendPropertiesReturnsWhenNothingIsPending() async throws {
        try await manager.sendProperties(force: true)

        XCTAssertTrue(requestProcessor.processedRequests.isEmpty)
    }

    func testForceSendReturnsWhenTheOwnedBatchIsRewrittenWithNewValues() async throws {
        // A host that updates a property on a timer rewrites the same key with
        // a new value on every round trip. Bounding the drain loop by KEYS lets
        // that keep the loop alive forever.
        propertiesStorage.save(Qonversion.UserProperty(key: "ticking", value: "0"))
        requestProcessor.results = [SendUserPropertiesResult(savedProperties: [], propertyErrors: [])]
        requestProcessor.onProcess = { [weak self] in
            guard let self else { return }
            let round: Int = self.requestProcessor.processedRequests.count
            self.propertiesStorage.save(Qonversion.UserProperty(key: "ticking", value: "\(round)"))
            self.requestProcessor.results.append(SendUserPropertiesResult(savedProperties: [], propertyErrors: []))
        }

        let done = DoneFlag()
        Task { [manager] in
            try? await manager?.sendProperties(force: true)
            await done.markDone()
        }
        let finished: Bool = await waitForCompletion(of: done, timeout: 3)

        requestProcessor.onProcess = nil
        XCTAssertTrue(finished, "a rewritten property must not hold the forced send open forever")
        XCTAssertLessThanOrEqual(requestProcessor.processedRequests.count, 3, "the forced send owns the batch that existed when it was called")
    }

    func testForceSendGivesUpAfterItsBoundedNumberOfRounds() async throws {
        // The pathological shape the key+value snapshot alone cannot bound: the
        // very same property is pending again after every successful post.
        let property = Qonversion.UserProperty(key: "ticking", value: "always")
        let storage = RepopulatingPropertiesStorage(property: property)
        let processor = MockRequestProcessor()
        processor.results = Array(repeating: SendUserPropertiesResult(savedProperties: [], propertyErrors: []), count: 10)
        let boundedManager = UserPropertiesManager(
            requestProcessor: processor,
            propertiesStorage: storage,
            delayCalculator: IncrementalDelayCalculator(),
            userIdProvider: InternalConfig(userId: "test-user-id"),
            userManager: userManager,
            integrationsInfoCollector: integrationsCollector,
            logger: LoggerWrapper()
        )

        defer { boundedManager.clearDelayedProperties() }
        let done = DoneFlag()
        Task {
            try? await boundedManager.sendProperties(force: true)
            await done.markDone()
        }
        let finished: Bool = await waitForCompletion(of: done, timeout: 3)

        XCTAssertTrue(finished, "the forced send must terminate whatever the storage keeps handing back")
        XCTAssertEqual(processor.processedRequests.count, 3, "the drain loop is capped at three rounds")
    }

    // MARK: - the batch and the uid it belongs to

    func testAUserSwitchDuringTheUserGateDoesNotPostTheBatchUnderTheNewUid() async throws {
        // The batch is snapshotted before the gate and the uid was read after
        // it: a switch landing in that window posts the previous user's
        // properties under the uid the SDK just moved to.
        let gatedUserManager = GatedUserManager()
        gatedUserManager.user = userManager.user
        let switchConfig = InternalConfig(userId: "old-uid")
        let storage = UserPropertiesStorage()
        let processor = MockRequestProcessor()
        processor.results = [
            SendUserPropertiesResult(savedProperties: [], propertyErrors: []),
            SendUserPropertiesResult(savedProperties: [], propertyErrors: []),
        ]
        let handoff = HandoffRecorder()
        let switchingManager = UserPropertiesManager(
            requestProcessor: processor,
            propertiesStorage: storage,
            delayCalculator: IncrementalDelayCalculator(),
            userIdProvider: switchConfig,
            userManager: gatedUserManager,
            integrationsInfoCollector: integrationsCollector,
            logger: LoggerWrapper(),
            scheduleHandoff: { handoff.start($0) }
        )
        storage.save(Qonversion.UserProperty(key: "old_user_key", value: "1"))

        let sending = Task { try? await switchingManager.sendProperties() }
        await pollUntil { gatedUserManager.obtainUserCalls == 1 }
        XCTAssertEqual(gatedUserManager.obtainUserCalls, 1)
        await switchingManager.userWillChange()
        switchConfig.userId = "new-uid"
        switchingManager.userDidChange()
        await gatedUserManager.openGate()
        _ = await sending.value
        try await handoff.wait()

        XCTAssertEqual(
            sentPropertyUserIds(processor),
            ["old-uid"],
            "the batch leaves under the uid that queued it, and only once — the handoff owns it after the switch"
        )
    }

    private func sentPropertyUserIds(_ processor: MockRequestProcessor) -> [String] {
        return processor.processedRequests.compactMap { request in
            guard case let .sendProperties(userId, _, _, _) = request else { return nil }
            return userId
        }
    }

    func testForceSendPropertiesStopsAfterAFailedSend() async throws {
        propertiesStorage.save(Qonversion.UserProperty(key: "first", value: "1"))
        requestProcessor.error = MockError.stubbed

        try await manager.sendProperties(force: true)

        XCTAssertEqual(requestProcessor.processedRequests.count, 1, "a failing backend must not be hammered in a loop")
        XCTAssertEqual(propertiesStorage.all().count, 1)
    }

    func testStoredOversizedValueDoesNotCostItsValidSiblings() async throws {
        // Older input bypasses today's setter and fails gateway validation
        // before any per-key results can be returned.
        propertiesStorage.save(.init(key: "first", value: "1"))
        propertiesStorage.save(.init(key: "legacy", value: oversizedPropertyValue))
        propertiesStorage.save(.init(key: "last", value: "2"))
        requestProcessor.results = [invalidProperties, propertiesSaved, invalidProperties, invalidProperties, propertiesSaved]

        try await manager.sendProperties(force: true)

        XCTAssertEqual(requestProcessor.processedRequests.count, 5)
        XCTAssertEqual(sentPropertyKeys(at: 0), ["first", "last", "legacy"])
        XCTAssertEqual(sentPropertyKeys(at: 1), ["first"])
        XCTAssertEqual(sentPropertyKeys(at: 2), ["last", "legacy"])
        XCTAssertEqual(sentPropertyKeys(at: 3), ["legacy"])
        XCTAssertEqual(sentPropertyKeys(at: 4), ["last"])
        XCTAssertTrue(propertiesStorage.all().isEmpty)
    }

    func testValidationIsolatesARefusedPropertyAndPreservesItsReplacement() async throws {
        propertiesStorage.save(.init(key: "key_0", value: oversizedPropertyValue))
        propertiesStorage.save(.init(key: "key_1", value: "1"))
        let replacement = Qonversion.UserProperty(key: "key_0", value: "new")
        requestProcessor.results = [invalidProperties, invalidProperties, propertiesSaved]
        requestProcessor.onProcess = { [propertiesStorage] in propertiesStorage?.save(replacement) }

        try await manager.sendProperties(force: true)

        XCTAssertEqual(requestProcessor.processedRequests.count, 3)
        XCTAssertEqual(sentPropertyKeys(at: 1), ["key_0"])
        XCTAssertEqual(sentPropertyKeys(at: 2), ["key_1"])
        XCTAssertEqual(propertiesStorage.all(), [replacement])
    }

    func testTransientFailureDuringSplitKeepsOnlyUnresolvedPropertiesForRetry() async throws {
        for index in 0..<4 {
            propertiesStorage.save(.init(key: "key_\(index)", value: index == 1 ? oversizedPropertyValue : "valid"))
        }
        let original = propertiesStorage.all()
        requestProcessor.results = [invalidProperties, invalidProperties, propertiesSaved, URLError(.timedOut)]

        try await manager.sendProperties(force: true)

        XCTAssertEqual(requestProcessor.processedRequests.count, 4)
        XCTAssertEqual(sentPropertyKeys(at: 2), ["key_0"])
        XCTAssertEqual(sentPropertyKeys(at: 3), ["key_1"])
        XCTAssertEqual(propertiesStorage.all(), Array(original.dropFirst()))

        requestProcessor.results = [propertiesSaved]
        try await manager.sendProperties(force: true)
        XCTAssertEqual(sentPropertyKeys(at: 4), ["key_1", "key_2", "key_3"])
        XCTAssertTrue(propertiesStorage.all().isEmpty)
    }

    func testScheduledSendStopsBeforeNextChunkOnTransportOrNonPropertyFailures() async throws {
        saveProperties(count: 101)
        let pending = propertiesStorage.all()
        let failures: [Error] = [
            URLError(.notConnectedToInternet),
            QonversionError(type: .internal, additionalInfo: [ErrorConstants.statusCodeKey.rawValue: 503]),
            QonversionError(type: .rateLimitExceeded, additionalInfo: [ErrorConstants.statusCodeKey.rawValue: 429]),
            QonversionError(type: .critical, additionalInfo: [ErrorConstants.statusCodeKey.rawValue: 401]),
            QonversionError(type: .unknown, additionalInfo: [ErrorConstants.statusCodeKey.rawValue: 400], apiType: "logical"),
            QonversionError(type: .userCreationFailed, error: invalidProperties),
            QonversionError(type: .authorizationFailed, additionalInfo: [ErrorConstants.statusCodeKey.rawValue: 400]),
            QonversionError(type: .unknown, additionalInfo: [ErrorConstants.statusCodeKey.rawValue: 400], apiCode: "login_required"),
        ]
        for (index, failure) in failures.enumerated() {
            requestProcessor.error = failure
            try await manager.sendProperties(force: true)
            XCTAssertEqual(requestProcessor.processedRequests.count, index + 1)
            XCTAssertEqual(propertiesStorage.all(), pending)
        }
    }

    func testValidationErrorFromUserGateDoesNotSplitOrClearProperties() async throws {
        saveProperties(count: 2)
        userManager.error = invalidProperties

        try await manager.sendProperties(force: true)

        XCTAssertTrue(requestProcessor.processedRequests.isEmpty)
        XCTAssertEqual(propertiesStorage.all().count, 2)
    }

    func testSplitBudgetRetainsUntestedPropertiesAndAllowsNextChunk() async throws {
        for index in 0..<101 {
            propertiesStorage.save(.init(key: "key_\(index)", value: index < 100 ? oversizedPropertyValue : "valid"))
        }
        let original = propertiesStorage.all()
        requestProcessor.results = Array(repeating: invalidProperties, count: 33)
        requestProcessor.results.append(propertiesSaved)

        try await manager.sendProperties(force: true)

        XCTAssertEqual(requestProcessor.processedRequests.count, 34)
        XCTAssertEqual(sentPropertyKeys(at: 33), ["key_100"])
        let isolated = (0..<33).map { sentPropertyKeys(at: $0) }.filter { $0.count == 1 }.flatMap { $0 }
        XCTAssertFalse(isolated.isEmpty)
        XCTAssertEqual(propertiesStorage.all(), original.dropLast().filter { !isolated.contains($0.key) })

        requestProcessor.results = [propertiesSaved]
        try await manager.sendProperties(force: true)
        XCTAssertTrue(propertiesStorage.all().isEmpty)
    }

    // A single property refused by validation must not block later sends.
    func testATerminallyRejectedBatchIsDroppedInsteadOfKeptForRetry() async throws {
        propertiesStorage.save(.init(key: "poison", value: oversizedPropertyValue))
        requestProcessor.error = invalidProperties

        try await manager.sendProperties(force: true)

        XCTAssertEqual(requestProcessor.processedRequests.count, 1, "a terminal refusal must not be retried")
        XCTAssertTrue(propertiesStorage.all().isEmpty, "a batch the backend refuses for good must not block every later property")
    }

    func testANewPropertyCanStillBeSentAfterATerminallyRejectedBatch() async throws {
        propertiesStorage.save(.init(key: "poison", value: oversizedPropertyValue))
        requestProcessor.error = invalidProperties
        try await manager.sendProperties(force: true)
        XCTAssertTrue(propertiesStorage.all().isEmpty)

        requestProcessor.error = nil
        requestProcessor.results = [SendUserPropertiesResult(savedProperties: [], propertyErrors: [])]
        propertiesStorage.save(Qonversion.UserProperty(key: "second", value: "2"))
        try await manager.sendProperties(force: true)

        XCTAssertEqual(requestProcessor.processedRequests.count, 2)
        XCTAssertTrue(propertiesStorage.all().isEmpty, "a good property must still reach the backend after the previous batch was dropped")
    }

    // A scheduled batch cancels its own schedule when it starts, so the trailing
    // reschedule is the only thing left to send a property queued while it was
    // in flight — a refused batch must not take that property down with it.
    func testAPropertyQueuedWhileARefusedBatchWasInFlightIsStillSent() async throws {
        propertiesStorage.save(.init(key: "poison", value: oversizedPropertyValue))
        let acknowledgement = SendUserPropertiesResult(savedProperties: [], propertyErrors: [])
        requestProcessor.results = [invalidProperties, acknowledgement]
        let gate = PropertiesAsyncGate()
        let started = DoneFlag()
        requestProcessor.onProcess = {
            await started.markDone()
            await gate.wait()
        }

        async let batchInFlight: Void = manager.sendProperties()
        let didStart = await waitForCompletion(of: started, timeout: 3)
        XCTAssertTrue(didStart)
        propertiesStorage.save(Qonversion.UserProperty(key: "second", value: "2"))
        await gate.open()
        _ = try await batchInFlight

        // The mock records a request before the manager commits its result.
        await pollUntil(timeout: 15) { self.propertiesStorage.all().isEmpty }
        guard propertiesStorage.all().isEmpty else { return XCTFail("Trailing send did not clear storage") }
        XCTAssertEqual(sentPropertyKeys(at: 1), ["second"], "nothing else is left to send the property queued during the refused batch")
    }

    // A 5xx / connection failure is NOT a terminal refusal: it may clear on
    // its own, so the batch must stay for the retry ladder, exactly as it did
    // before terminal refusals existed.
    func testANonTerminalFailureIsStillKeptForRetryNotDropped() async throws {
        propertiesStorage.save(Qonversion.UserProperty(key: "first", value: "1"))
        requestProcessor.error = QonversionError(type: .internal, additionalInfo: [ErrorConstants.statusCodeKey.rawValue: 500])

        try await manager.sendProperties(force: true)

        XCTAssertEqual(requestProcessor.processedRequests.count, 1)
        XCTAssertEqual(propertiesStorage.all().count, 1, "a 5xx may still succeed on retry and must not be dropped")
    }

    // The backend refuses a request carrying more than 100 properties, and a
    // refusal is terminal: an oversized batch posted whole would be dropped in
    // full instead of delivered.
    func testABatchLargerThanTheBackendLimitIsSplitIntoRequestsOfAtMostOneHundred() async throws {
        saveProperties(count: 101)
        requestProcessor.results = [
            SendUserPropertiesResult(savedProperties: [], propertyErrors: []),
            SendUserPropertiesResult(savedProperties: [], propertyErrors: []),
        ]

        try await manager.sendProperties(force: true)

        XCTAssertEqual(requestProcessor.processedRequests.count, 2)
        XCTAssertEqual(sentPropertyKeys(at: 0).count, 100)
        XCTAssertEqual(sentPropertyKeys(at: 1).count, 1)
        XCTAssertTrue(propertiesStorage.all().isEmpty)
    }

    func testAnOversizedBatchIsNotDroppedWholesaleWhenOnlyOneChunkIsRefused() async throws {
        saveProperties(count: 100)
        propertiesStorage.save(.init(key: "key_100", value: oversizedPropertyValue))
        requestProcessor.results = [
            SendUserPropertiesResult(savedProperties: [], propertyErrors: []),
            invalidProperties,
        ]

        try await manager.sendProperties(force: true)

        XCTAssertEqual(requestProcessor.processedRequests.count, 2)
        XCTAssertEqual(sentPropertyKeys(at: 0).count, 100, "the properties the backend accepts must reach it even when another chunk is refused")
        XCTAssertTrue(propertiesStorage.all().isEmpty)
    }

    private func saveProperties(count: Int) {
        for index in 0..<count {
            propertiesStorage.save(Qonversion.UserProperty(key: "key_\(index)", value: "\(index)"))
        }
    }

    // MARK: - userProperties

    func testUserPropertiesReturnsPropertiesFromProcessor() async throws {
        let properties: [Qonversion.UserProperty] = [
            Qonversion.UserProperty(key: "_q_email", value: "test@qonversion.io"),
            Qonversion.UserProperty(key: "custom_key", value: "custom_value"),
        ]
        requestProcessor.results = [ListEnvelope<Qonversion.UserProperty>(data: properties)]

        let result = try await manager.userProperties()

        XCTAssertEqual(result.properties, properties)
        XCTAssertEqual(result.flatDefinedPropertiesMap[.email], "test@qonversion.io")
        XCTAssertEqual(result.customProperties, [Qonversion.UserProperty(key: "custom_key", value: "custom_value")])
        XCTAssertEqual(requestProcessor.processedRequests.count, 1)
        guard case let .getProperties(userId, _, _) = requestProcessor.processedRequests[0] else {
            return XCTFail("Expected a .getProperties request")
        }
        XCTAssertEqual(userId, "test-user-id")
    }

    // Fixates current behavior: processor errors are swallowed via `try?` and an empty
    // properties list is returned instead of throwing.
    func testUserPropertiesRethrowsTheRequestError() async {
        // The caller must be able to tell "no properties" from "request failed".
        requestProcessor.error = MockError.stubbed

        do {
            _ = try await manager.userProperties()
            XCTFail("Expected the request error to propagate")
        } catch {
            XCTAssertEqual(error as? MockError, .stubbed)
        }
    }

    func testMalformedCustomPropertyKeyIsRejected() {
        manager.setCustomUserProperty(key: "user name!", value: "v")

        XCTAssertTrue(propertiesStorage.all().isEmpty, "the production key contract rejects invalid keys before the batch")
    }

    // MARK: - collectAppleSearchAdsAttribution

    // Smoke test only: AdServices attribution token retrieval is unavailable/unentitled
    // in the unit test environment, so we just verify the call does not crash.
    func testCollectAppleSearchAdsAttributionDoesNotCrash() {
        manager.collectAppleSearchAdsAttribution()
    }

    /// Records every attribution token read: how many, and on which thread.
    private final class AttributionReadRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        private var onMainThread = 0
        func record() {
            lock.lock()
            defer { lock.unlock() }
            count += 1
            if Thread.isMainThread { onMainThread += 1 }
        }

        var reads: Int {
            lock.lock()
            defer { lock.unlock() }
            return count
        }

        var mainThreadReads: Int {
            lock.lock()
            defer { lock.unlock() }
            return onMainThread
        }
    }

    private final class AttributionSchedule: @unchecked Sendable {
        typealias Action = @Sendable () async -> Void
        private let lock = NSLock()
        private var entries: [(delay: TimeInterval, action: Action)] = []

        var delays: [TimeInterval] {
            lock.lock()
            defer { lock.unlock() }
            return entries.map(\.delay)
        }

        func schedule(_ delay: TimeInterval, action: @escaping Action) {
            lock.lock()
            defer { lock.unlock() }
            entries.append((delay, action))
        }

        func take(_ delay: TimeInterval) throws -> Action {
            lock.lock()
            defer { lock.unlock() }
            let index = try XCTUnwrap(entries.firstIndex { $0.delay == delay })
            return entries.remove(at: index).action
        }
    }

    private func makeAppleSearchAdsManager(
        schedule: AttributionSchedule,
        now: @escaping @Sendable () -> Date = { Date() },
        reader: @escaping UserPropertiesManager.AttributionTokenReader
    ) -> UserPropertiesManager {
        UserPropertiesManager(
            requestProcessor: requestProcessor,
            propertiesStorage: propertiesStorage,
            delayCalculator: IncrementalDelayCalculator(),
            userIdProvider: config,
            userManager: userManager,
            integrationsInfoCollector: integrationsCollector,
            logger: LoggerWrapper(),
            attributionTokenReader: reader,
            scheduleAttribution: { delay, action in schedule.schedule(delay, action: action) },
            now: now
        )
    }

    func testAttributionStampsEachTokenAfterTheBlockingRead() async throws {
        let recorder = AttributionReadRecorder()
        let schedule = AttributionSchedule()
        let manager = makeAppleSearchAdsManager(schedule: schedule, now: {
            Date(timeIntervalSince1970: 1_700_000_000 + Double(recorder.reads * 20))
        }) {
            recorder.record()
            return "token-\(recorder.reads)"
        }
        requestProcessor.results = [EmptyApiResponse(), EmptyApiResponse()]
        manager.collectAppleSearchAdsAttribution()

        try await schedule.take(5)()
        try await schedule.take(360)()

        let timestamps = requestProcessor.processedRequests.compactMap { request -> Int? in
            guard case let .appleSearchAds(_, _, body, _) = request else { return nil }
            return body["requested_at"] as? Int
        }
        XCTAssertEqual(timestamps, [1_700_000_020, 1_700_000_040])
    }

    func testAttributionReadsOffMainAndMakesOneDelayedAttemptEvenAfterSuccess() async throws {
        let recorder = AttributionReadRecorder()
        let schedule = AttributionSchedule()
        let manager = makeAppleSearchAdsManager(schedule: schedule) {
            recorder.record()
            return "token-\(recorder.reads)"
        }
        requestProcessor.results = [EmptyApiResponse(), EmptyApiResponse()]

        DispatchQueue.concurrentPerform(iterations: 4) { _ in manager.collectAppleSearchAdsAttribution() }
        XCTAssertEqual(recorder.reads, 0)
        XCTAssertEqual(schedule.delays.sorted(), [5, 5, 5, 5, 360])

        try await schedule.take(5)()
        try await schedule.take(360)()
        XCTAssertEqual(recorder.mainThreadReads, 0)
        XCTAssertEqual(attributionRequestTokens(), ["token-1", "token-2"])
        XCTAssertEqual(schedule.delays, [5, 5, 5])
    }

    func testAttributionRetriesTransientTokenErrorsAndEmptyTokensWithinTheLadder() async throws {
        let recorder = AttributionReadRecorder()
        let schedule = AttributionSchedule()
        let manager = makeAppleSearchAdsManager(schedule: schedule) {
            recorder.record()
            switch recorder.reads {
            case 1: throw NSError(domain: "AdServices", code: 1)
            case 2: throw NSError(domain: "AdServices", code: 2)
            default: return ""
            }
        }
        manager.collectAppleSearchAdsAttribution()

        for delay: TimeInterval in [5, 30, 120, 600, 360] {
            try await schedule.take(delay)()
        }
        XCTAssertTrue(schedule.delays.isEmpty)
        XCTAssertEqual(recorder.reads, 5)
        XCTAssertTrue(requestProcessor.processedRequests.isEmpty)
    }

    func testAttributionDoesNotRetryUnavailablePlatformsOrPermanentReadErrors() async throws {
        let recorder = AttributionReadRecorder()
        let schedule = AttributionSchedule()
        let manager = makeAppleSearchAdsManager(schedule: schedule) {
            recorder.record()
            if recorder.reads == 1 { throw NSError(domain: "AdServices", code: 3) }
            return nil
        }
        manager.collectAppleSearchAdsAttribution()
        manager.collectAppleSearchAdsAttribution()

        try await schedule.take(5)()
        try await schedule.take(5)()
        XCTAssertEqual(schedule.delays, [360])
        XCTAssertTrue(requestProcessor.processedRequests.isEmpty)
    }

    func testAttributionReadsANewTokenAfterTransportFailureAndStopsAfterServerRefusal() async throws {
        let recorder = AttributionReadRecorder()
        let schedule = AttributionSchedule()
        let manager = makeAppleSearchAdsManager(schedule: schedule) {
            recorder.record()
            return "token-\(recorder.reads)"
        }
        requestProcessor.results = [QonversionError(type: .networkConnectionFailed, error: URLError(.timedOut)),
                                    QonversionError(type: .invalidRequest)]
        manager.collectAppleSearchAdsAttribution()

        try await schedule.take(5)()
        try await schedule.take(30)()
        XCTAssertEqual(attributionRequestTokens(), ["token-1", "token-2"])
        XCTAssertEqual(schedule.delays, [360])
    }

    private func attributionRequestTokens() -> [String] {
        requestProcessor.processedRequests.compactMap { request in
            guard case let .appleSearchAds(_, _, body, _) = request else { return nil }
            return body["token"] as? String
        }
    }

    func testAppleSearchAdsTokenIsSentAfterTheUserGateAndAcceptsAnEmptyAcknowledgement() async throws {
        // The endpoint answers with an empty body: decoding it as a String
        // turned every successful call into an invalidResponse failure.
        requestProcessor.results = [EmptyApiResponse()]

        try await manager.sendAppleSearchAdsToken("attribution-token", requestedAt: 1_700_000_000)

        XCTAssertEqual(userManager.obtainUserCallsCount, 1, "no data is sent before the backend user exists")
        XCTAssertEqual(requestProcessor.processedRequests.count, 1)
        guard case let .appleSearchAds(userId, _, body, _) = requestProcessor.processedRequests[0] else {
            return XCTFail("Expected an .appleSearchAds request")
        }
        XCTAssertEqual(userId, "test-user-id")
        XCTAssertEqual(body["token"] as? String, "attribution-token")
        XCTAssertEqual(body["provider"] as? String, "apple_adservices_token")
        XCTAssertEqual(body["requested_at"] as? Int, 1_700_000_000, "the backend matches the attribution window by this timestamp")
    }

    func testTheAppleSearchAdsTokenIsStillSentWhenTheUserGateFails() async throws {
        // An offline launch is exactly the attribution window ASA exists for.
        // The queue that survives it is filled by RequestProcessor from the
        // requests it could not deliver — a request never built never gets
        // there.
        userManager.error = MockError.stubbed
        requestProcessor.results = [EmptyApiResponse()]

        try await manager.sendAppleSearchAdsToken("attribution-token", requestedAt: 1_700_000_000)

        XCTAssertEqual(requestProcessor.processedRequests.count, 1)
        guard case let .appleSearchAds(userId, _, body, _) = requestProcessor.processedRequests[0] else {
            return XCTFail("Expected an .appleSearchAds request")
        }
        XCTAssertEqual(userId, "test-user-id")
        XCTAssertEqual(body["token"] as? String, "attribution-token")
    }

    // MARK: - user gate

    // Data-sending flows must pass the user gate first: the backend user has to
    // exist before properties are sent.
    func testSendPropertiesObtainsUserBeforeSendingRequest() async throws {
        manager.setCustomUserProperty(key: "k", value: "v")
        requestProcessor.results = [SendUserPropertiesResult(savedProperties: [], propertyErrors: [])]

        try await manager.sendProperties()

        XCTAssertEqual(userManager.obtainUserCallsCount, 1)
        XCTAssertEqual(requestProcessor.processedRequests.count, 1)
    }

    func testSendPropertiesDoesNotFireWhenUserGateFails() async throws {
        manager.setCustomUserProperty(key: "k", value: "v")
        userManager.error = MockError.stubbed

        try? await manager.sendProperties()

        XCTAssertTrue(requestProcessor.processedRequests.isEmpty, "no request may be sent when the user is not created")
        XCTAssertEqual(propertiesStorage.all().count, 1, "properties must be kept for a later retry")
    }

    func testUserPropertiesObtainsUserBeforeRequest() async throws {
        requestProcessor.results = [ListEnvelope<Qonversion.UserProperty>(data: [])]

        _ = try await manager.userProperties()

        XCTAssertEqual(userManager.obtainUserCallsCount, 1)
    }
}

extension JSONDecoder {
    static var qonversionTest: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    /// The strategy the SDK actually installs.
    static var qonversionTolerantTest: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .qonversionTolerant
        return decoder
    }
}

/// A reusable async gate: wait() suspends until open() is called.
private actor PropertiesGateStorage {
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

private final class PropertiesAsyncGate: @unchecked Sendable {
    private let storage = PropertiesGateStorage()
    func open() async { await storage.open() }
    func wait() async { await storage.wait() }
}

/// A user gate that suspends until the test opens it, so a test can act while
/// a send is parked inside `obtainUser`.
private final class GatedUserManager: UserManagerInterface, @unchecked Sendable {

    var user: Qonversion.User?

    private let gate = PropertiesAsyncGate()
    private let callsLock = NSLock()
    private var calls: Int = 0

    var obtainUserCalls: Int {
        callsLock.lock()
        defer { callsLock.unlock() }
        return calls
    }

    func openGate() async {
        await gate.open()
    }

    private func recordCall() {
        callsLock.lock()
        calls += 1
        callsLock.unlock()
    }

    @discardableResult
    func obtainUser() async throws -> Qonversion.User {
        recordCall()

        await gate.wait()
        guard let user else { throw MockError.noStub }
        return user
    }

    @discardableResult
    func identify(_ externalId: String) async throws -> Qonversion.User {
        throw MockError.noStub
    }

    func logout() async {}

    func awaitUserStability() async throws {}

    var identitySnapshot: UserIdentitySnapshot { UserIdentitySnapshot(userId: user?.id ?? "", revision: 0) }
    func switchToUser(with uid: String, from session: UserIdentitySnapshot) async throws {}

    func userInfo() async throws -> Qonversion.User {
        throw MockError.noStub
    }
}

/// Hands the same property back after every clear — what a host re-setting a
/// property on a timer looks like to the manager.
private final class RepopulatingPropertiesStorage: PropertiesStorage, @unchecked Sendable {

    private let inner = UserPropertiesStorage()
    private let property: Qonversion.UserProperty

    init(property: Qonversion.UserProperty) {
        self.property = property
        inner.save(property)
    }

    func save(_ userProperty: Qonversion.UserProperty) {
        inner.save(userProperty)
    }

    func clear(properties: [Qonversion.UserProperty]) {
        inner.clear(properties: properties)
        inner.save(property)
    }

    func clear() {
        inner.clear()
    }

    func all() -> [Qonversion.UserProperty] {
        return inner.all()
    }
}

/// A one-shot "it finished" marker: lets a test bound an await that would
/// otherwise hang forever, so a regression fails instead of stalling the suite.
private actor DoneFlag {
    private var isDone = false

    func markDone() { isDone = true }

    func value() -> Bool { isDone }
}

private func waitForCompletion(of flag: DoneFlag, timeout: TimeInterval) async -> Bool {
    let deadline: Date = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if await flag.value() { return true }
        try? await Task.sleep(nanoseconds: 20_000_000)
    }

    return await flag.value()
}

private func pollUntil(timeout: TimeInterval = 3.0, _ condition: @escaping () -> Bool) async {
    let deadline: Date = Date().addingTimeInterval(timeout)
    while !condition() && Date() < deadline {
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
}

/// Records the observer removals the manager performs on deinit.
final class SpyNotificationCenter: NotificationCenter, @unchecked Sendable {

    private(set) var removedObservers: [Any] = []

    override func removeObserver(_ observer: Any) {
        removedObservers.append(observer)
        super.removeObserver(observer)
    }
}

final class UserPropertiesObserverTests: XCTestCase {

    private func makeManager(center: NotificationCenter, name: Notification.Name, processor: MockRequestProcessor = MockRequestProcessor(), storage: UserPropertiesStorage = UserPropertiesStorage()) -> UserPropertiesManager {
        let userManager = MockUserManager()
        userManager.user = try? JSONDecoder.qonversionTest.decode(Qonversion.User.self, from: Data(#"{"id": "u", "created_at": "2023-11-14T22:13:20Z"}"#.utf8))

        return UserPropertiesManager(
            requestProcessor: processor,
            propertiesStorage: storage,
            delayCalculator: IncrementalDelayCalculator(),
            userIdProvider: InternalConfig(userId: "u"),
            userManager: userManager,
            integrationsInfoCollector: MockIntegrationsInfoCollector(),
            logger: LoggerWrapper(),
            notificationCenter: center,
            backgroundNotificationName: name
        )
    }

    func testTheBackgroundObserverIsRemovedOnDeinit() {
        // A token-less registration outlives the manager: the closure stays in
        // the notification center for the life of the process.
        let center = SpyNotificationCenter()
        var manager: UserPropertiesManager? = makeManager(center: center, name: Notification.Name("test.background"))
        XCTAssertTrue(center.removedObservers.isEmpty, "the registration must stay live while the manager is alive")

        manager = nil

        XCTAssertEqual(center.removedObservers.count, 1, "the background flush observer must be unregistered")
    }

    func testTheBackgroundNotificationFlushesThePendingBatch() async {
        // Proves the subscription is live, on every platform: the batch waits
        // on a delay timer that never fires once the process is suspended.
        let center = SpyNotificationCenter()
        let name = Notification.Name("test.background.flush")
        let processor = MockRequestProcessor()
        processor.results = [SendUserPropertiesResult(savedProperties: [], propertyErrors: [])]
        let storage = UserPropertiesStorage()
        let manager: UserPropertiesManager = makeManager(center: center, name: name, processor: processor, storage: storage)
        manager.setCustomUserProperty(key: "k", value: "v")

        center.post(name: name, object: nil)

        await pollUntil { storage.all().isEmpty }
        guard storage.all().isEmpty else { return XCTFail("Background send did not clear storage") }
        XCTAssertEqual(processor.processedRequests.count, 1)
    }

    func testEveryHostsBackgroundNotificationNameIsMapped() {
        // Runs on every platform and covers all of them: an #if-guarded
        // assertion only ever compiles the arm for the platform under test, so
        // a broken mapping for one of the others ships green. A name nothing
        // posts silently drops the pending batch on that platform.
        XCTAssertEqual(
            UserPropertiesManager.backgroundFlushNotificationName(for: .watchExtension).rawValue,
            "NSExtensionHostDidEnterBackgroundNotification"
        )
        XCTAssertEqual(
            UserPropertiesManager.backgroundFlushNotificationName(for: .uiKitApplication).rawValue,
            "UIApplicationDidEnterBackgroundNotification"
        )
        XCTAssertEqual(
            UserPropertiesManager.backgroundFlushNotificationName(for: .appKitApplication).rawValue,
            "NSApplicationDidResignActiveNotification"
        )
        XCTAssertNotEqual(
            UserPropertiesManager.backgroundFlushNotificationName(for: .watchExtension),
            UserPropertiesManager.backgroundFlushNotificationName(for: .uiKitApplication),
            "the watch host must not fall through to the UIKit name — watchOS imports UIKit but has no UIApplication"
        )
    }

    func testTheObservedNotificationIsTheOneTheCurrentPlatformPosts() {
        // The mapping above is spelled with string literals; this pins the
        // literal for the platform under test to the constant the system
        // actually posts, so the table cannot drift away from the frameworks.
        let observed: Notification.Name = UserPropertiesManager.backgroundNotificationName

        #if os(watchOS)
        XCTAssertEqual(UserPropertiesManager.currentBackgroundFlushHost, .watchExtension)
        XCTAssertEqual(observed, .NSExtensionHostDidEnterBackground)
        #elseif canImport(UIKit)
        XCTAssertEqual(UserPropertiesManager.currentBackgroundFlushHost, .uiKitApplication)
        XCTAssertEqual(observed, UIApplication.didEnterBackgroundNotification)
        #elseif canImport(AppKit)
        XCTAssertEqual(UserPropertiesManager.currentBackgroundFlushHost, .appKitApplication)
        XCTAssertEqual(observed, NSApplication.didResignActiveNotification)
        #endif
    }
}

/// Run the real handoff asynchronously and join it before inspecting
/// the mock or making another request through it.
private final class HandoffRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<Void, Never>?

    func start(_ action: @escaping @Sendable () async -> Void) {
        lock.withLock { task = Task { await action() } }
    }

    func wait() async throws {
        let started = try XCTUnwrap(lock.withLock { task })
        await started.value
    }
}

final class UserPropertiesUserSwitchTests: XCTestCase {
    func testReturningUserFlushWaitsForTheirOwnHandoffButAnotherUserCanSend() async throws {
        try await checkReturningUserFlush(failBoth: false)
    }

    func testFailedHandoffUnblocksReturningUserAndTheirFailedBatchRemainsRetryable() async throws {
        try await checkReturningUserFlush(failBoth: true)
    }

    private func checkReturningUserFlush(failBoth: Bool) async throws {
        let graph = try makeGraph(originalUid: oldUid)
        _ = try await graph.userManager.obtainUser()
        let manager = graph.propertiesManager
        defer { manager.clearDelayedProperties() }
        let processor = graph.processor
        let first = PropertiesAsyncGate()
        let started = XCTestExpectation(description: "A's old request is in flight")
        processor.results = failBoth
            ? [propertiesSaved, URLError(.timedOut), URLError(.timedOut), propertiesSaved]
            : [propertiesSaved, propertiesSaved, propertiesSaved]
        processor.onProcess = { [weak processor] in
            if processor?.processedRequests.count == 1 {
                started.fulfill()
                await first.wait()
            }
        }
        manager.setCustomUserProperty(key: "plan", value: "old")
        _ = try await graph.userManager.identify("external-id")
        try await requireCheckpoint(started)
        manager.setCustomUserProperty(key: "plan", value: "other")
        let other = XCTestExpectation(description: "B can flush while A is stalled")
        Task {
            try await manager.sendProperties(force: true)
            other.fulfill()
        }
        guard await XCTWaiter.fulfillment(of: [other], timeout: 3) == .completed else {
            await first.open()
            return XCTFail("Unrelated user was blocked by the handoff")
        }
        XCTAssertEqual(sentPropertyUserIds(processor), [oldUid, newUid])
        await graph.userManager.logout()
        XCTAssertEqual(graph.config.userId, oldUid)
        manager.setCustomUserProperty(key: "plan", value: "new")
        let finished = DoneFlag()
        let flush = Task {
            try await manager.sendProperties(force: !failBoth)
            await finished.markDone()
        }
        await pollUntil { graph.propertiesUserManager.obtainUserCallsCount == 2 }
        let overtook = await waitForCompletion(of: finished, timeout: 0.2)
        XCTAssertFalse(overtook, "The returning user's write overtook the earlier request")
        await first.open()
        try await graph.handoff.wait()
        try await flush.value
        if failBoth {
            XCTAssertEqual(graph.propertiesStorage.all(), [.init(key: "plan", value: "new")])
            try await manager.sendProperties()
        }
        XCTAssertTrue(graph.propertiesStorage.all().isEmpty)
        let writes = processor.processedRequests.compactMap { request -> String? in
            guard case let .sendProperties(uid, _, body, _) = request,
                  let item = (body["properties"] as? [RequestBodyDict])?.first,
                  let value = item["value"] as? String else { return nil }
            return "\(uid):\(value)"
        }
        let expected = ["\(oldUid):old", "\(newUid):other", "\(oldUid):new"]
        XCTAssertEqual(writes, failBoth ? expected + ["\(oldUid):new"] : expected)
    }

    func testSwitchWhileWaitingForOwnHandoffReleasesTheSenderForTheNextUser() async throws {
        let graph = try makeGraph(originalUid: oldUid)
        _ = try await graph.userManager.obtainUser()
        let manager = graph.propertiesManager
        defer { manager.clearDelayedProperties() }
        let processor = graph.processor
        processor.results = [propertiesSaved, propertiesSaved, propertiesSaved]
        let gate = PropertiesAsyncGate()
        let started = XCTestExpectation(description: "Old handoff started")
        processor.onProcess = { [weak processor] in
            if processor?.processedRequests.count == 1 {
                started.fulfill()
                await gate.wait()
            }
        }
        manager.setCustomUserProperty(key: "plan", value: "old")
        _ = try await graph.userManager.identify("external-id")
        try await requireCheckpoint(started)
        await graph.userManager.logout()
        manager.setCustomUserProperty(key: "plan", value: "new")
        let flush = Task { try await manager.sendProperties(force: true) }
        await pollUntil { graph.propertiesUserManager.obtainUserCallsCount == 1 }
        _ = try await graph.userManager.identify("external-id")
        manager.setCustomUserProperty(key: "plan", value: "other")
        let released = DoneFlag()
        let other = Task {
            try await flush.value
            try await manager.sendProperties(force: true)
            await released.markDone()
        }
        let independent = await waitForCompletion(of: released, timeout: 2)
        await gate.open()
        try await other.value
        try await graph.handoff.wait()
        XCTAssertTrue(independent)
        XCTAssertEqual(sentPropertyUserIds(processor), [oldUid, newUid, oldUid])
    }


    private let oldUid = "old-uid"
    private let newUid = "new-uid"

    private func makeUser(id: String) throws -> Qonversion.User {
        let json = #"{"id": "\#(id)", "created_at": "2023-11-14T22:13:20Z"}"#
        return try JSONDecoder.qonversionTest.decode(Qonversion.User.self, from: Data(json.utf8))
    }

    private struct Graph {
        let userManager: UserManager
        let propertiesManager: UserPropertiesManager
        let propertiesStorage: UserPropertiesStorage
        let processor: MockRequestProcessor
        let config: InternalConfig
        let handoff: HandoffRecorder
        /// The gate the properties manager is wired to. It is a stub, not the
        /// real UserManager above: the handed-over post is expected to skip the
        /// gate entirely, and a stub is what makes the call count observable.
        let propertiesUserManager: MockUserManager
    }

    private func makeGraph(originalUid: String) throws -> Graph {
        let config = InternalConfig(userId: oldUid)
        let storage = MockLocalStorage()
        storage.set(string: originalUid, forKey: UserServiceStorageKeys.originalUserIdKey.rawValue)
        let userService = MockUserService()
        let oldUser: Qonversion.User = try makeUser(id: oldUid)
        userService.createUserResult = oldUser
        userService.userResult = try makeUser(id: newUid)
        userService.identityLinkedUid = newUid
        let notifier = UserChangesNotifier()
        let logger = LoggerWrapper()
        let userManager = UserManager(userService: userService, localStorage: storage, internalConfig: config, userChangesNotifier: notifier, logger: logger)

        let processor = MockRequestProcessor()
        let sendResult = SendUserPropertiesResult(savedProperties: [], propertyErrors: [])
        processor.results = [sendResult]
        let propertiesStorage = UserPropertiesStorage()
        // A stub gate, so "the post never calls obtainUser" is observable as a
        // call count. It is not a claim that the real gate would misbehave —
        // UserManager is an actor, a reentrant call would suspend, not
        // deadlock. The post skips the gate because the outgoing user provably
        // exists by then, so the call would buy nothing.
        let propertiesUserManager = MockUserManager()
        propertiesUserManager.user = oldUser
        let handoff = HandoffRecorder()
        let propertiesManager = UserPropertiesManager(
            requestProcessor: processor,
            propertiesStorage: propertiesStorage,
            delayCalculator: IncrementalDelayCalculator(),
            userIdProvider: config,
            userManager: propertiesUserManager,
            integrationsInfoCollector: MockIntegrationsInfoCollector(),
            logger: logger,
            scheduleHandoff: { handoff.start($0) }
        )
        notifier.add(observer: propertiesManager)

        return Graph(userManager: userManager, propertiesManager: propertiesManager, propertiesStorage: propertiesStorage, processor: processor, config: config, handoff: handoff, propertiesUserManager: propertiesUserManager)
    }

    private func sentPropertyUserIds(_ processor: MockRequestProcessor) -> [String] {
        return processor.processedRequests.compactMap { request in
            guard case let .sendProperties(userId, _, _, _) = request else { return nil }
            return userId
        }
    }

    private func sentPropertyKeys(_ processor: MockRequestProcessor, at index: Int) -> [String] {
        let bodies: [RequestBodyDict] = processor.processedRequests.compactMap { request in
            guard case let .sendProperties(_, _, body, _) = request else { return nil }
            return body
        }
        guard index < bodies.count else {
            XCTFail("No .sendProperties request at index \(index)")
            return []
        }
        guard let items: RequestBodyArray = bodies[index]["properties"] as? RequestBodyArray else {
            XCTFail("Expected a `properties` array in the body")
            return []
        }

        return items.compactMap { ($0 as? RequestBodyDict)?["key"] as? String }.sorted()
    }

    func testIdentifySendsThePendingBatchUnderTheOldUid() async throws {
        let graph: Graph = try makeGraph(originalUid: oldUid)
        _ = try await graph.userManager.obtainUser()
        graph.propertiesManager.setCustomUserProperty(key: "my_key", value: "my_value")

        _ = try await graph.userManager.identify("external-id")

        XCTAssertEqual(graph.config.userId, newUid, "the identify must have switched the user")
        XCTAssertTrue(graph.propertiesStorage.all().isEmpty, "the new user must start with an empty batch")
        // The switch no longer implies delivery: the batch is handed to a
        // background post, so the delivery is awaited here rather than assumed.
        try await graph.handoff.wait()
        XCTAssertEqual(sentPropertyUserIds(graph.processor), [oldUid], "the batch belongs to the user that queued it")
        XCTAssertEqual(
            graph.propertiesUserManager.obtainUserCallsCount,
            0,
            "the post goes out under the uid it was handed, without asking the user gate"
        )
    }

    func testLogoutSendsThePendingBatchUnderTheIdentifiedUid() async throws {
        // The uid moved away from the install's anonymous user, so the logout
        // restores it — the same switch, reached from the other entry point.
        let graph: Graph = try makeGraph(originalUid: "anon-uid")
        _ = try await graph.userManager.obtainUser()
        graph.propertiesManager.setCustomUserProperty(key: "my_key", value: "my_value")

        await graph.userManager.logout()

        XCTAssertEqual(graph.config.userId, "anon-uid", "the logout must have restored the original user")
        XCTAssertTrue(graph.propertiesStorage.all().isEmpty, "the restored user must start with an empty batch")
        try await graph.handoff.wait()
        XCTAssertEqual(sentPropertyUserIds(graph.processor), [oldUid], "the batch belongs to the user that queued it")
        XCTAssertEqual(graph.propertiesUserManager.obtainUserCallsCount, 0, "the post does not go through the user gate")
    }

    // MARK: - the fire-and-forget handoff

    func testHandoffContinuesAfterATransientFailureUnderTheOutgoingUid() async throws {
        let graph = try makeGraph(originalUid: oldUid)
        _ = try await graph.userManager.obtainUser()
        for index in 0..<201 {
            graph.propertiesStorage.save(.init(key: "key_\(index)", value: "value"))
        }
        graph.processor.results = [URLError(.timedOut), propertiesSaved, propertiesSaved]

        _ = try await graph.userManager.identify("external-id")
        try await graph.handoff.wait()

        XCTAssertEqual(sentPropertyUserIds(graph.processor), [oldUid, oldUid, oldUid])
        XCTAssertEqual(sentPropertyKeys(graph.processor, at: 0), (0..<100).map { "key_\($0)" }.sorted())
        XCTAssertEqual(sentPropertyKeys(graph.processor, at: 1), (100..<200).map { "key_\($0)" }.sorted())
        XCTAssertEqual(sentPropertyKeys(graph.processor, at: 2), ["key_200"])
        XCTAssertTrue(graph.propertiesStorage.all().isEmpty)
    }

    func testHandoffStopsWhenTheProcessorLatchesAnAuthorizationFailure() async throws {
        let graph = try makeGraph(originalUid: oldUid)
        _ = try await graph.userManager.obtainUser()
        for index in 0..<101 {
            graph.propertiesStorage.save(.init(key: "key_\(index)", value: "value"))
        }
        graph.processor.error = QonversionError(type: .critical, additionalInfo: [ErrorConstants.statusCodeKey.rawValue: 403])

        _ = try await graph.userManager.identify("external-id")
        try await graph.handoff.wait()

        XCTAssertEqual(sentPropertyUserIds(graph.processor), [oldUid])
        XCTAssertTrue(graph.propertiesStorage.all().isEmpty)
    }

    func testHandoffAttemptsTheOtherHalfAfterATransientSplitFailure() async throws {
        let graph = try makeGraph(originalUid: oldUid)
        _ = try await graph.userManager.obtainUser()
        graph.propertiesStorage.save(.init(key: "bad", value: oversizedPropertyValue))
        graph.propertiesStorage.save(.init(key: "good", value: "2"))
        graph.processor.results = [invalidProperties, URLError(.timedOut), propertiesSaved]

        _ = try await graph.userManager.identify("external-id")
        try await graph.handoff.wait()

        XCTAssertEqual(sentPropertyUserIds(graph.processor), [oldUid, oldUid, oldUid])
        XCTAssertEqual(sentPropertyKeys(graph.processor, at: 1), ["bad"])
        XCTAssertEqual(sentPropertyKeys(graph.processor, at: 2), ["good"])
        XCTAssertTrue(graph.propertiesStorage.all().isEmpty)
    }

    func testSwitchDuringSplitStopsScheduledSenderAndPreservesIncomingValue() async throws {
        let graph = try makeGraph(originalUid: oldUid)
        _ = try await graph.userManager.obtainUser()
        let shared = Qonversion.UserProperty(key: "shared", value: "same")
        graph.propertiesStorage.save(shared)
        graph.propertiesStorage.save(.init(key: "other", value: oversizedPropertyValue))
        let started = DoneFlag()
        let gate = PropertiesAsyncGate()
        let processor = graph.processor
        processor.results = [invalidProperties, propertiesSaved, invalidProperties, propertiesSaved, invalidProperties]
        processor.onProcess = { [weak processor] in
            if processor?.processedRequests.count == 2 {
                await started.markDone()
                await gate.wait()
            }
        }

        let sending = Task { try await graph.propertiesManager.sendProperties() }
        let didStart = await waitForCompletion(of: started, timeout: 3)
        XCTAssertTrue(didStart)
        _ = try await graph.userManager.identify("external-id")
        graph.propertiesStorage.save(shared)
        await gate.open()
        try await sending.value
        try await graph.handoff.wait()

        XCTAssertEqual(sentPropertyUserIds(processor), Array(repeating: oldUid, count: 5))
        XCTAssertEqual(sentPropertyKeys(processor, at: 1), ["shared"])
        XCTAssertEqual(sentPropertyKeys(processor, at: 2), ["other", "shared"])
        XCTAssertEqual(sentPropertyKeys(processor, at: 3), ["shared"])
        XCTAssertEqual(sentPropertyKeys(processor, at: 4), ["other"])
        XCTAssertEqual(graph.propertiesStorage.all(), [shared])
    }

    func testAStalledPropertiesPostDoesNotHoldUpTheUserSwitch() async throws {
        // The switch used to await the post, and the post awaits the network:
        // an identify at launch or a logout behind a sign-out button inherited
        // the request timeout (60s by default, twice that when a round trip was
        // already in flight). The batch is handed over synchronously now, so
        // the switch never touches the network at all.
        let graph: Graph = try makeGraph(originalUid: oldUid)
        _ = try await graph.userManager.obtainUser()
        let stall = PropertiesAsyncGate()
        graph.processor.onProcess = { await stall.wait() }
        graph.propertiesManager.setCustomUserProperty(key: "my_key", value: "my_value")

        let startedAt: Date = Date()
        _ = try await graph.userManager.identify("external-id")
        let elapsed: TimeInterval = Date().timeIntervalSince(startedAt)
        let batchAfterSwitch: [Qonversion.UserProperty] = graph.propertiesStorage.all()
        await stall.open()
        try await graph.handoff.wait()

        XCTAssertLessThan(elapsed, 1, "the user switch must not wait for the properties post at all")
        XCTAssertEqual(graph.config.userId, newUid, "the identify must have switched the user")
        XCTAssertTrue(batchAfterSwitch.isEmpty, "the batch is handed over before the switch returns; the new user starts clean")
    }

    func testTheHandedOverPostDoesNotDeleteAnIdenticalPropertyOfTheNewUser() async throws {
        // The handoff took its batch out of the storage before posting it, so
        // anything the storage holds when the post lands belongs to the NEW
        // user. Clearing by key+value there deletes the incoming user's own
        // property whenever it happens to carry the same value — the ordinary
        // "set the email, identify, set the email again" sequence.
        let graph: Graph = try makeGraph(originalUid: oldUid)
        _ = try await graph.userManager.obtainUser()
        let handoffPost = PropertiesAsyncGate()
        graph.processor.onProcess = { await handoffPost.wait() }
        graph.processor.results = [
            SendUserPropertiesResult(savedProperties: [], propertyErrors: []),
            SendUserPropertiesResult(savedProperties: [], propertyErrors: []),
        ]
        let sharedProperty = Qonversion.UserProperty(key: "_q_email", value: "same@qonversion.io")
        graph.propertiesManager.setCustomUserProperty(key: sharedProperty.key, value: sharedProperty.value)

        _ = try await graph.userManager.identify("external-id")
        XCTAssertEqual(graph.config.userId, newUid, "the identify must have switched the user")
        graph.propertiesManager.setCustomUserProperty(key: sharedProperty.key, value: sharedProperty.value)
        await handoffPost.open()
        try await graph.handoff.wait()

        XCTAssertEqual(graph.propertiesStorage.all(), [sharedProperty], "the new user's property must survive the handed-over post")
        try await graph.propertiesManager.sendProperties(force: true)
        XCTAssertEqual(
            sentPropertyUserIds(graph.processor),
            [oldUid, newUid],
            "each user's property leaves under its own uid"
        )
    }

    func testARejectedHandedOverPostDoesNotDeleteAnIdenticalPropertyOfTheNewUser() async throws {
        // The same ownership rule as above, on the refusal path: dropping the
        // refused batch by key+value takes the incoming user's own property
        // with it, and that property then never reaches the backend.
        let graph: Graph = try makeGraph(originalUid: oldUid)
        _ = try await graph.userManager.obtainUser()
        let handoffPost = PropertiesAsyncGate()
        graph.processor.onProcess = { await handoffPost.wait() }
        let refusal = QonversionError(type: .unknown, additionalInfo: [ErrorConstants.statusCodeKey.rawValue: 400])
        graph.processor.results = [
            refusal,
            SendUserPropertiesResult(savedProperties: [], propertyErrors: []),
        ]
        let sharedProperty = Qonversion.UserProperty(key: "_q_email", value: "same@qonversion.io")
        graph.propertiesManager.setCustomUserProperty(key: sharedProperty.key, value: sharedProperty.value)

        _ = try await graph.userManager.identify("external-id")
        XCTAssertEqual(graph.config.userId, newUid, "the identify must have switched the user")
        graph.propertiesManager.setCustomUserProperty(key: sharedProperty.key, value: sharedProperty.value)
        await handoffPost.open()
        try await graph.handoff.wait()

        XCTAssertEqual(graph.propertiesStorage.all(), [sharedProperty], "the new user's property must survive a refused handed-over post")
        try await graph.propertiesManager.sendProperties(force: true)
        XCTAssertEqual(
            sentPropertyUserIds(graph.processor),
            [oldUid, newUid],
            "the refused batch belongs to the old user; the new user's property still leaves under the new uid"
        )
    }

    func testTheHandedOverBatchIsDeliveredUnderTheOldUidAfterTheSwitch() async throws {
        // The payoff over waiting: a post that is merely slow still lands, and
        // it lands under the user that queued it — long after that user stopped
        // being the current one.
        let graph: Graph = try makeGraph(originalUid: oldUid)
        _ = try await graph.userManager.obtainUser()
        defer { graph.propertiesManager.clearDelayedProperties() }
        let slowRequest = PropertiesAsyncGate()
        graph.processor.onProcess = { await slowRequest.wait() }
        graph.propertiesManager.setCustomUserProperty(key: "old_user_key", value: "1")

        _ = try await graph.userManager.identify("external-id")
        XCTAssertEqual(graph.config.userId, newUid, "the identify must have switched the user")
        // The new user queues its own property while the handed-over batch is
        // still on the wire.
        graph.propertiesManager.setCustomUserProperty(key: "new_user_key", value: "2")
        await slowRequest.open()
        try await graph.handoff.wait()

        XCTAssertEqual(
            sentPropertyUserIds(graph.processor),
            [oldUid],
            "the handed-over batch is delivered under the user that queued it, after the switch"
        )
        XCTAssertEqual(
            sentPropertyKeys(graph.processor, at: 0),
            ["old_user_key"],
            "the post carries the snapshot it was handed — the new user's property cannot leak into it"
        )
        XCTAssertEqual(graph.propertiesUserManager.obtainUserCallsCount, 0, "the post does not go through the user gate")
    }
}

private final class CallbackUIDProvider: UserIdProvider {
    var read: () -> String = { "previous-user" }
    func getUserId() -> String { read() }
}

private final class CapturedHandoffs: @unchecked Sendable {
    typealias Action = @Sendable () async -> Void
    private let lock = NSLock()
    private var jobs: [Action] = []
    func append(_ action: @escaping Action) { lock.withLock { jobs.append(action) } }
    var actions: [Action] { lock.withLock { jobs } }
}
