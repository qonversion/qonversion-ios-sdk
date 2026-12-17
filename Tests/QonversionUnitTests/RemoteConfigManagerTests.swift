//
//  RemoteConfigManagerTests.swift
//  QonversionUnitTests
//
//  Fixation tests for RemoteConfigManager: lock in the current behavior as-is.
//

import XCTest
@testable import Qonversion

final class RemoteConfigManagerTests: XCTestCase {

    private var remoteConfigService: MockRemoteConfigService!
    private var userManager: MockUserManager!
    private var userPropertiesManager: MockUserPropertiesManager!
    private var fallbackService: MockFallbackService!
    private var manager: RemoteConfigManager!
    private let joins = CacheTestGate()

    override func setUp() {
        super.setUp()
        remoteConfigService = MockRemoteConfigService()
        userManager = MockUserManager()
        userManager.user = Qonversion.User(id: "user_abc")
        userPropertiesManager = MockUserPropertiesManager()
        fallbackService = MockFallbackService()
        manager = RemoteConfigManager(
            remoteConfigService: remoteConfigService,
            userManager: userManager,
            userPropertiesManager: userPropertiesManager,
            fallbackService: fallbackService,
            logger: LoggerWrapper(),
            onLoadJoined: { [joins] in joins.signal() }
        )
    }

    override func tearDown() {
        manager = nil
        fallbackService = nil
        userPropertiesManager = nil
        userManager = nil
        remoteConfigService = nil
        super.tearDown()
    }

    private func stubFallbackConfigs() {
        let configs: [Qonversion.RemoteConfig] = [
            makeRemoteConfig(contextKey: "main", identifier: "fallback-main"),
            makeRemoteConfig(contextKey: nil, identifier: "fallback-empty"),
        ]
        fallbackService.fallbackData = FallbackData(products: nil, productsPermissions: nil, remoteConfigs: configs)
    }

    private func retriableError() -> QonversionError {
        let transportError = URLError(.notConnectedToInternet)
        return QonversionError(type: .loadingRemoteConfigFailed, message: nil, error: transportError)
    }

    // MARK: - Helpers

    private func makeRemoteConfig(contextKey: String?, identifier: String = "source-id") -> Qonversion.RemoteConfig {
        let source = Qonversion.RemoteConfig.Source(
            identifier: identifier,
            name: "source-name",
            type: .remoteConfiguration,
            assignmentType: .auto,
            contextKey: contextKey
        )
        return Qonversion.RemoteConfig(payload: ["flag": "on"], experiment: nil, source: source)
    }

    // MARK: - bundled fallback file (production parity)

    func testSwitchDuringBundledReadCancelsSingleAndListLoads() async {
        final class SwitchingFallback: FallbackServiceInterface {
            weak var manager: RemoteConfigManager?
            var data: FallbackData?

            func obtainFallbackData() -> FallbackData? {
                manager?.userDidChange()
                return data
            }
        }

        stubFallbackConfigs()
        remoteConfigService.error = retriableError()
        let fallback = SwitchingFallback()
        fallback.data = fallbackService.fallbackData
        let manager = RemoteConfigManager(remoteConfigService: remoteConfigService, userManager: userManager,
                                          userPropertiesManager: userPropertiesManager, fallbackService: fallback, logger: LoggerWrapper())
        fallback.manager = manager
        let loads: [() async throws -> Void] = [
            { _ = try await manager.loadRemoteConfig(contextKey: "main") },
            { _ = try await manager.loadRemoteConfigList() },
            { _ = try await manager.loadRemoteConfigList(contextKeys: ["main"], includeEmptyContextKey: false) },
        ]
        for load in loads {
            do {
                try await load()
                XCTFail("A switch during fallback selection must cancel the load")
            } catch {
                XCTAssertEqual((error as? QonversionError)?.type, .cancelled)
            }
        }
    }

    func testRetriableLoadFailureFallsBackToTheBundledConfig() async throws {
        remoteConfigService.error = retriableError()
        stubFallbackConfigs()

        let config = try await manager.loadRemoteConfig(contextKey: "main")

        XCTAssertEqual(config.source?.identifier, "fallback-main")
    }

    func testFallbackMatchesTheEmptyContextKey() async throws {
        remoteConfigService.error = retriableError()
        stubFallbackConfigs()

        let config = try await manager.loadRemoteConfig(contextKey: nil)

        XCTAssertEqual(config.source?.identifier, "fallback-empty")
    }

    func testNonRetriableLoadFailureIgnoresTheFallbackFile() async {
        remoteConfigService.error = MockError.stubbed
        stubFallbackConfigs()

        do {
            _ = try await manager.loadRemoteConfig(contextKey: "main")
            XCTFail("Expected the original error")
        } catch {
            XCTAssertEqual(error as? MockError, .stubbed)
        }
    }

    func testRetriableFailureWithoutTheFileRethrows() async {
        remoteConfigService.error = retriableError()

        do {
            _ = try await manager.loadRemoteConfig(contextKey: "main")
            XCTFail("Expected the original error")
        } catch let error as QonversionError {
            XCTAssertEqual(error.type, .loadingRemoteConfigFailed)
        } catch {
            XCTFail("Expected QonversionError, got \(error)")
        }
    }

    func testOfflineUserGateFallsBackToTheBundledConfig() async throws {
        // The first launch without a network connection: even the user
        // creation fails, yet the bundled config must answer.
        userManager.error = QonversionError(type: .userCreationFailed, message: nil, error: URLError(.notConnectedToInternet))
        stubFallbackConfigs()

        let config = try await manager.loadRemoteConfig(contextKey: "main")

        XCTAssertEqual(config.source?.identifier, "fallback-main")
    }

    func testListLoadFailureFallsBackToAllBundledConfigs() async throws {
        remoteConfigService.error = retriableError()
        stubFallbackConfigs()

        let list = try await manager.loadRemoteConfigList()

        XCTAssertEqual(list.remoteConfigs.map { $0.source?.identifier }, ["fallback-main", "fallback-empty"])
    }

    func testListWithContextKeysFallsBackFiltered() async throws {
        remoteConfigService.error = retriableError()
        stubFallbackConfigs()

        let withEmpty = try await manager.loadRemoteConfigList(contextKeys: ["main"], includeEmptyContextKey: true)
        let withoutEmpty = try await manager.loadRemoteConfigList(contextKeys: ["main"], includeEmptyContextKey: false)

        XCTAssertEqual(withEmpty.remoteConfigs.map { $0.source?.identifier }, ["fallback-main", "fallback-empty"])
        XCTAssertEqual(withoutEmpty.remoteConfigs.map { $0.source?.identifier }, ["fallback-main"])
    }

    func testAttachInvalidatesTheCachedConfigs() async throws {
        remoteConfigService.remoteConfigResult = makeRemoteConfig(contextKey: "main", identifier: "before-attach")
        _ = try await manager.loadRemoteConfig(contextKey: "main")

        try await manager.attachUserToRemoteConfig(id: "rc-1")

        remoteConfigService.remoteConfigResult = makeRemoteConfig(contextKey: "main", identifier: "after-attach")
        let config = try await manager.loadRemoteConfig(contextKey: "main")

        XCTAssertEqual(config.source?.identifier, "after-attach", "attach exists to change the config — the cache must not survive it")
    }

    func testInFlightPreAttachResponseCannotRepopulateTheInvalidatedCache() async throws {
        remoteConfigService.remoteConfigResponses = [
            .success(makeRemoteConfig(contextKey: "main", identifier: "pre-attach")),
            .success(makeRemoteConfig(contextKey: "main", identifier: "post-attach")),
        ]
        let gate = CacheTestGate()
        holdLoadCall(1, on: gate)

        async let staleLoad = manager.loadRemoteConfig(contextKey: "main")
        defer { gate.open() }
        try await gate.requireArrivals()
        try await manager.attachUserToRemoteConfig(id: "rc-1")
        gate.open()
        _ = try await staleLoad

        let config = try await manager.loadRemoteConfig(contextKey: "main")

        XCTAssertEqual(config.source?.identifier, "post-attach", "the pre-attach response must not survive the invalidation")
        XCTAssertEqual(remoteConfigService.loadRemoteConfigContextKeys.count, 2, "only the re-issued evaluation is cached")
    }

    func testLoadWaitsForUserStability() async throws {
        remoteConfigService.remoteConfigResult = makeRemoteConfig(contextKey: "main")

        _ = try await manager.loadRemoteConfig(contextKey: "main")

        XCTAssertEqual(userManager.awaitUserStabilityCallsCount, 1, "a config requested during an identify would belong to the previous user")
    }

    // MARK: - user gate and properties flush (production parity)

    func testLoadWaitsForTheUserGateAndFlushesPropertiesFirst() async throws {
        remoteConfigService.remoteConfigResult = makeRemoteConfig(contextKey: "main")

        _ = try await manager.loadRemoteConfig(contextKey: "main")

        XCTAssertEqual(userManager.obtainUserCallsCount, 1)
        XCTAssertEqual(userPropertiesManager.sendPropertiesCallsCount, 1,
                       "pending properties must reach the backend before the config is computed")
    }

    func testLoadListFlushesPropertiesFirst() async throws {
        remoteConfigService.remoteConfigListResult = Qonversion.RemoteConfigList(remoteConfigs: [])

        _ = try await manager.loadRemoteConfigList()

        XCTAssertEqual(userManager.obtainUserCallsCount, 1)
        XCTAssertEqual(userPropertiesManager.sendPropertiesCallsCount, 1)
    }

    func testUserGateErrorFailsTheLoadWithoutServiceCall() async {
        userManager.error = MockError.stubbed

        do {
            _ = try await manager.loadRemoteConfig(contextKey: "main")
            XCTFail("Expected the user gate error to propagate")
        } catch {
            XCTAssertEqual(error as? MockError, .stubbed)
        }
        XCTAssertTrue(remoteConfigService.loadRemoteConfigContextKeys.isEmpty)
    }

    func testPropertiesFlushFailureDoesNotBlockTheLoad() async throws {
        userPropertiesManager.error = MockError.stubbed
        remoteConfigService.remoteConfigResult = makeRemoteConfig(contextKey: "main")

        let config = try await manager.loadRemoteConfig(contextKey: "main")

        XCTAssertEqual(config.source?.contextKey, "main")
    }

    func testCachedLoadStillWaitsForStabilityButSkipsTheGateAndTheFlush() async throws {
        remoteConfigService.remoteConfigResult = makeRemoteConfig(contextKey: "main")
        _ = try await manager.loadRemoteConfig(contextKey: "main")

        _ = try await manager.loadRemoteConfig(contextKey: "main")

        XCTAssertEqual(userManager.awaitUserStabilityCallsCount, 2, "the stability gate comes before the cache lookup")
        XCTAssertEqual(userManager.obtainUserCallsCount, 1, "a stable user with a cached config costs no request")
        XCTAssertEqual(userPropertiesManager.sendPropertiesCallsCount, 1)
        XCTAssertEqual(remoteConfigService.loadRemoteConfigContextKeys.count, 1)
    }

    func testCachedConfigIsNotServedWhileAnIdentifyIsStillSwitchingTheUser() async throws {
        remoteConfigService.remoteConfigResult = makeRemoteConfig(contextKey: "main", identifier: "previous-user-config")
        _ = try await manager.loadRemoteConfig(contextKey: "main")

        // The identify the stability gate is waiting for moves the uid: the
        // cached config belongs to the previous user and must not be served.
        userManager.onAwaitUserStability = { [weak manager] in manager?.userDidChange() }
        remoteConfigService.remoteConfigResult = makeRemoteConfig(contextKey: "main", identifier: "new-user-config")

        let config = try await manager.loadRemoteConfig(contextKey: "main")

        XCTAssertEqual(config.source?.identifier, "new-user-config")
    }

    func testUserSwitchBeforeCacheLookupCancelsSingleAndFilteredListHits() async throws {
        let gate = CacheTestGate()
        let manager = RemoteConfigManager(
            remoteConfigService: remoteConfigService,
            userManager: userManager,
            userPropertiesManager: userPropertiesManager,
            fallbackService: fallbackService,
            logger: LoggerWrapper(),
            beforeCacheLookup: { await gate.wait() }
        )
        async let single = manager.loadRemoteConfig(contextKey: "main")
        try await gate.requireArrivals()
        async let filtered = manager.loadRemoteConfigList(contextKeys: ["main"], includeEmptyContextKey: false)
        defer { gate.open() }
        try await gate.requireArrivals(2)

        manager.userDidChange()
        remoteConfigService.remoteConfigListResult = Qonversion.RemoteConfigList(remoteConfigs: [
            makeRemoteConfig(contextKey: "main", identifier: "new-user")
        ])
        // An unfiltered list fills the new user's cache without a lookup.
        _ = try await manager.loadRemoteConfigList()
        gate.open()

        do {
            _ = try await single
            XCTFail("The old caller received the new user's cached config")
        } catch let error as QonversionError {
            XCTAssertEqual(error.type, .cancelled)
        }
        do {
            _ = try await filtered
            XCTFail("The old caller received the new user's cached list")
        } catch let error as QonversionError {
            XCTAssertEqual(error.type, .cancelled)
        }
        XCTAssertTrue(remoteConfigService.loadRemoteConfigContextKeys.isEmpty)
        XCTAssertTrue(remoteConfigService.loadListContextKeysArgs.isEmpty)
        let current = try await manager.loadRemoteConfig(contextKey: "main")
        XCTAssertEqual(current.source?.identifier, "new-user")
    }

    func testIdentifyFailureDuringTheStabilityGateFailsTheLoad() async {
        // Production fails the queued remote config completions with the
        // identify error instead of answering for the wrong user.
        userManager.awaitUserStabilityError = MockError.stubbed
        remoteConfigService.remoteConfigResult = makeRemoteConfig(contextKey: "main")

        do {
            _ = try await manager.loadRemoteConfig(contextKey: "main")
            XCTFail("Expected the identify error to propagate")
        } catch {
            XCTAssertEqual(error as? MockError, .stubbed)
        }
        XCTAssertTrue(remoteConfigService.loadRemoteConfigContextKeys.isEmpty)
    }

    func testPropertiesFlushHappensStrictlyBeforeTheConfigRequest() async throws {
        let order = OrderRecorder()
        userPropertiesManager.onSendProperties = { await order.record("flush") }
        remoteConfigService.onLoadRemoteConfig = { await order.record("load") }
        remoteConfigService.remoteConfigResult = makeRemoteConfig(contextKey: "main")

        _ = try await manager.loadRemoteConfig(contextKey: "main")

        let events: [String] = await order.events
        XCTAssertEqual(events, ["flush", "load"])
    }

    func testLoadListWithContextKeysFlushesPropertiesFirst() async throws {
        remoteConfigService.remoteConfigListResult = Qonversion.RemoteConfigList(remoteConfigs: [
            makeRemoteConfig(contextKey: "a"),
        ])

        _ = try await manager.loadRemoteConfigList(contextKeys: ["a"], includeEmptyContextKey: false)

        XCTAssertEqual(userManager.obtainUserCallsCount, 1)
        XCTAssertEqual(userPropertiesManager.sendPropertiesCallsCount, 1)
    }

    func testAttachAndDetachWaitForTheUserGate() async {
        userManager.error = MockError.stubbed

        let operations: [() async throws -> Void] = [
            { try await self.manager.attachUserToRemoteConfig(id: "rc") },
            { try await self.manager.detachUserFromRemoteConfig(id: "rc") },
            { try await self.manager.attachUserToExperiment(id: "exp", groupId: "g") },
            { try await self.manager.detachUserFromExperiment(id: "exp") },
        ]
        for operation in operations {
            do {
                try await operation()
                XCTFail("Expected the user gate error to propagate")
            } catch {
                XCTAssertEqual(error as? MockError, .stubbed)
            }
        }
        XCTAssertTrue(remoteConfigService.attachedRemoteConfigIds.isEmpty)
        XCTAssertTrue(remoteConfigService.detachedRemoteConfigIds.isEmpty)
        XCTAssertTrue(remoteConfigService.attachedExperiments.isEmpty)
        XCTAssertTrue(remoteConfigService.detachedExperimentIds.isEmpty)
    }

    func testConcurrentLoadsOfTheSameContextKeyShareOneRequest() async throws {
        // Racing into the per-service rate limiter would answer callers 2..N
        // with rateLimitExceeded instead of the config.
        remoteConfigService.remoteConfigResult = makeRemoteConfig(contextKey: "main", identifier: "shared")
        let gate = CacheTestGate()
        remoteConfigService.onLoadRemoteConfig = { await gate.wait() }

        async let first: Qonversion.RemoteConfig = manager.loadRemoteConfig(contextKey: "main")
        defer { gate.open() }
        try await gate.requireArrivals()
        async let second: Qonversion.RemoteConfig = manager.loadRemoteConfig(contextKey: "main")
        try await joins.requireArrivals()
        async let third: Qonversion.RemoteConfig = manager.loadRemoteConfig(contextKey: "main")
        try await joins.requireArrivals(2)
        gate.open()

        let results: [Qonversion.RemoteConfig] = try await [first, second, third]

        XCTAssertEqual(remoteConfigService.loadRemoteConfigContextKeys.count, 1, "concurrent callers must share one request")
        XCTAssertEqual(results.map { $0.source?.identifier }, ["shared", "shared", "shared"])
    }

    func testConcurrentLoadsOfDifferentContextKeysDoNotShareARequest() async throws {
        remoteConfigService.remoteConfigResult = makeRemoteConfig(contextKey: "main")

        let gate = CacheTestGate()
        remoteConfigService.onLoadRemoteConfig = { await gate.wait() }
        async let first: Qonversion.RemoteConfig = manager.loadRemoteConfig(contextKey: "a")
        defer { gate.open() }
        try await gate.requireArrivals()
        async let second: Qonversion.RemoteConfig = manager.loadRemoteConfig(contextKey: "b")
        try await gate.requireArrivals(2)
        gate.open()
        _ = try await [first, second]

        XCTAssertEqual(Set(remoteConfigService.loadRemoteConfigContextKeys.compactMap { $0 }), ["a", "b"])
    }

    // MARK: - loadRemoteConfig caching

    func testLoadRemoteConfigCachesResultByContextKey() async throws {
        remoteConfigService.remoteConfigResult = makeRemoteConfig(contextKey: "main")

        let first = try await manager.loadRemoteConfig(contextKey: "main")
        let second = try await manager.loadRemoteConfig(contextKey: "main")

        XCTAssertEqual(remoteConfigService.loadRemoteConfigContextKeys.count, 1)
        XCTAssertEqual(remoteConfigService.loadRemoteConfigContextKeys.first, "main")
        XCTAssertEqual(first.source?.identifier, "source-id")
        XCTAssertEqual(second.source?.identifier, "source-id")
    }

    func testLoadRemoteConfigCachesNilContextKeyUnderEmptyKey() async throws {
        remoteConfigService.remoteConfigResult = makeRemoteConfig(contextKey: nil)

        _ = try await manager.loadRemoteConfig(contextKey: nil)
        _ = try await manager.loadRemoteConfig(contextKey: nil)

        XCTAssertEqual(remoteConfigService.loadRemoteConfigContextKeys.count, 1)
        XCTAssertNil(remoteConfigService.loadRemoteConfigContextKeys.first ?? nil)
    }

    func testLoadRemoteConfigHitsServiceForEachNewContextKey() async throws {
        remoteConfigService.remoteConfigResult = makeRemoteConfig(contextKey: "a")

        _ = try await manager.loadRemoteConfig(contextKey: "a")
        _ = try await manager.loadRemoteConfig(contextKey: "b")

        XCTAssertEqual(remoteConfigService.loadRemoteConfigContextKeys.count, 2)
        XCTAssertEqual(remoteConfigService.loadRemoteConfigContextKeys[0], "a")
        XCTAssertEqual(remoteConfigService.loadRemoteConfigContextKeys[1], "b")
    }

    func testLoadRemoteConfigErrorIsNotCached() async throws {
        remoteConfigService.error = MockError.stubbed

        do {
            _ = try await manager.loadRemoteConfig(contextKey: "main")
            XCTFail("Expected loadRemoteConfig to rethrow the service error")
        } catch {
            XCTAssertEqual(error as? MockError, .stubbed)
        }

        remoteConfigService.error = nil
        remoteConfigService.remoteConfigResult = makeRemoteConfig(contextKey: "main")

        _ = try await manager.loadRemoteConfig(contextKey: "main")

        XCTAssertEqual(remoteConfigService.loadRemoteConfigContextKeys.count, 2)
    }

    // MARK: - loadRemoteConfigList

    func testLoadRemoteConfigListForwardsAndPopulatesCache() async throws {
        remoteConfigService.remoteConfigListResult = Qonversion.RemoteConfigList(remoteConfigs: [
            makeRemoteConfig(contextKey: "a", identifier: "id-a"),
            makeRemoteConfig(contextKey: nil, identifier: "id-empty"),
        ])

        let list = try await manager.loadRemoteConfigList()

        XCTAssertEqual(remoteConfigService.loadListCallsCount, 1)
        XCTAssertEqual(list.remoteConfigs.map { $0.source?.identifier }, ["id-a", "id-empty"])

        // Loaded list entries are cached by their source contextKey (nil -> ""), so
        // subsequent single loads do not hit the service at all.
        let cachedA = try await manager.loadRemoteConfig(contextKey: "a")
        let cachedEmpty = try await manager.loadRemoteConfig(contextKey: nil)

        XCTAssertTrue(remoteConfigService.loadRemoteConfigContextKeys.isEmpty)
        XCTAssertEqual(cachedA.source?.identifier, "id-a")
        XCTAssertEqual(cachedEmpty.source?.identifier, "id-empty")
    }

    func testCachedNamedKeysStillFetchWhenTheEmptyKeyIsRequestedButNotCached() async throws {
        // Production parity: includeEmptyContextKey participates in the cache
        // check — a partial cache must not silently drop the empty-key config.
        remoteConfigService.remoteConfigResult = makeRemoteConfig(contextKey: "a", identifier: "id-a")
        _ = try await manager.loadRemoteConfig(contextKey: "a")
        remoteConfigService.remoteConfigResult = makeRemoteConfig(contextKey: "b", identifier: "id-b")
        _ = try await manager.loadRemoteConfig(contextKey: "b")

        remoteConfigService.remoteConfigListResult = Qonversion.RemoteConfigList(remoteConfigs: [
            makeRemoteConfig(contextKey: "a", identifier: "id-a"),
            makeRemoteConfig(contextKey: "b", identifier: "id-b"),
            makeRemoteConfig(contextKey: nil, identifier: "id-empty"),
        ])

        let list = try await manager.loadRemoteConfigList(contextKeys: ["a", "b"], includeEmptyContextKey: true)

        XCTAssertEqual(remoteConfigService.loadListContextKeysArgs.count, 1)
        XCTAssertEqual(list.remoteConfigs.count, 3)
        XCTAssertNotNil(list.remoteConfigForEmptyContextKey())
    }

    func testFullyCachedListIncludingTheEmptyKeyIsServedFromCache() async throws {
        remoteConfigService.remoteConfigResult = makeRemoteConfig(contextKey: "a", identifier: "id-a")
        _ = try await manager.loadRemoteConfig(contextKey: "a")
        remoteConfigService.remoteConfigResult = makeRemoteConfig(contextKey: nil, identifier: "id-empty")
        _ = try await manager.loadRemoteConfig(contextKey: nil)

        let list = try await manager.loadRemoteConfigList(contextKeys: ["a", "a"], includeEmptyContextKey: true)

        XCTAssertTrue(remoteConfigService.loadListContextKeysArgs.isEmpty, "duplicate keys must not fake a miss, a full cache serves locally")
        XCTAssertEqual(list.remoteConfigs.map { $0.source?.identifier }, ["id-a", "id-empty"])
    }

    func testLoadRemoteConfigListWithContextKeysForwardsToServiceWhenNotFullyCached() async throws {
        remoteConfigService.remoteConfigListResult = Qonversion.RemoteConfigList(remoteConfigs: [
            makeRemoteConfig(contextKey: "a", identifier: "id-a"),
            makeRemoteConfig(contextKey: "b", identifier: "id-b"),
        ])

        let list = try await manager.loadRemoteConfigList(contextKeys: ["a", "b"], includeEmptyContextKey: false)

        XCTAssertEqual(remoteConfigService.loadListContextKeysArgs.count, 1)
        XCTAssertEqual(remoteConfigService.loadListContextKeysArgs.first?.contextKeys, ["a", "b"])
        XCTAssertEqual(remoteConfigService.loadListContextKeysArgs.first?.includeEmpty, false)
        XCTAssertEqual(list.remoteConfigs.count, 2)

        // The loaded list populates the cache for subsequent single loads.
        _ = try await manager.loadRemoteConfig(contextKey: "a")
        XCTAssertTrue(remoteConfigService.loadRemoteConfigContextKeys.isEmpty)
    }

    func testLoadRemoteConfigListErrorPropagates() async {
        remoteConfigService.error = MockError.stubbed

        do {
            _ = try await manager.loadRemoteConfigList()
            XCTFail("Expected loadRemoteConfigList to rethrow the service error")
        } catch {
            XCTAssertEqual(error as? MockError, .stubbed)
        }
    }

    // MARK: - Attach / detach pass-through

    func testAttachDetachMethodsForwardArgumentsToService() async throws {
        try await manager.attachUserToRemoteConfig(id: "rc-1")
        try await manager.detachUserFromRemoteConfig(id: "rc-2")
        try await manager.attachUserToExperiment(id: "exp-1", groupId: "group-1")
        try await manager.detachUserFromExperiment(id: "exp-2")

        XCTAssertEqual(remoteConfigService.attachedRemoteConfigIds, ["rc-1"])
        XCTAssertEqual(remoteConfigService.detachedRemoteConfigIds, ["rc-2"])
        XCTAssertEqual(remoteConfigService.attachedExperiments.count, 1)
        XCTAssertEqual(remoteConfigService.attachedExperiments.first?.id, "exp-1")
        XCTAssertEqual(remoteConfigService.attachedExperiments.first?.groupId, "group-1")
        XCTAssertEqual(remoteConfigService.detachedExperimentIds, ["exp-2"])
    }

    // MARK: - User change

    func testResponseForThePreviousUserIsNotCachedAfterUserChange() async throws {
        remoteConfigService.remoteConfigResult = makeRemoteConfig(contextKey: "main", identifier: "old-user-config")
        let gate = CacheTestGate()
        remoteConfigService.onLoadRemoteConfig = { await gate.wait() }

        // The load starts for the previous user and resolves after the switch.
        async let staleLoad = manager.loadRemoteConfig(contextKey: "main")
        try await gate.requireArrivals()
        manager.userDidChange()
        gate.open()
        _ = try? await staleLoad

        // The next load must hit the service, not the stale cache.
        remoteConfigService.onLoadRemoteConfig = nil
        remoteConfigService.remoteConfigResult = makeRemoteConfig(contextKey: "main", identifier: "new-user-config")
        let fresh = try await manager.loadRemoteConfig(contextKey: "main")

        XCTAssertEqual(fresh.source?.identifier, "new-user-config")
        XCTAssertEqual(remoteConfigService.loadRemoteConfigContextKeys.count, 2)
    }

    func testACallerArrivingAfterTheSwitchDoesNotJoinThePreviousUsersLoad() async throws {
        // The generation guard stops the stale response from being CACHED, but
        // a caller joining the in-flight task would still be handed it.
        remoteConfigService.remoteConfigResponses = [
            .success(makeRemoteConfig(contextKey: "main", identifier: "previous-user-config")),
            .success(makeRemoteConfig(contextKey: "main", identifier: "new-user-config")),
        ]
        let gate = CacheTestGate()
        remoteConfigService.onLoadRemoteConfig = { await gate.wait() }

        async let staleLoad: Qonversion.RemoteConfig = manager.loadRemoteConfig(contextKey: "main")
        try await gate.requireArrivals()
        manager.userDidChange()

        // The new user asks while the previous user's request is STILL in
        // flight — that is the only moment the stale task can be joined.
        async let freshLoad: Qonversion.RemoteConfig = manager.loadRemoteConfig(contextKey: "main")
        try await gate.requireArrivals(2)
        gate.open()

        let fresh: Qonversion.RemoteConfig = try await freshLoad
        _ = try? await staleLoad

        XCTAssertEqual(fresh.source?.identifier, "new-user-config")
        XCTAssertEqual(remoteConfigService.loadRemoteConfigContextKeys.count, 2, "the new user must start its own request")
    }

    func testTheAbandonedLoaderSurfacesAQonversionError() async throws {
        // The awaiter of a load cancelled by a user switch used to receive a
        // bare CancellationError — a Swift runtime type leaking straight out
        // of the public API, which no `catch let error as QonversionError`
        // can classify.
        remoteConfigService.remoteConfigResult = makeRemoteConfig(contextKey: "main", identifier: "previous-user-config")
        let gate = CacheTestGate()
        remoteConfigService.onLoadRemoteConfig = { await gate.wait() }

        async let staleLoad: Qonversion.RemoteConfig = manager.loadRemoteConfig(contextKey: "main")
        try await gate.requireArrivals()
        manager.userDidChange()
        gate.open()

        do {
            _ = try await staleLoad
            XCTFail("Expected the abandoned load to fail")
        } catch let error as QonversionError {
            XCTAssertEqual(error.type, .cancelled)
        } catch {
            XCTFail("A raw \(type(of: error)) must never reach the host")
        }
    }

    func testACancelledLoadIsNotAnsweredFromTheBundledFallback() async throws {
        // URLError(.cancelled) satisfies allowsLocalEntitlementsFallback, so
        // without an explicit check the abandoned load quietly served the
        // bundled config for a user that is no longer current.
        stubFallbackConfigs()
        remoteConfigService.remoteConfigResult = makeRemoteConfig(contextKey: "main", identifier: "previous-user-config")
        let gate = CacheTestGate()
        remoteConfigService.onLoadRemoteConfig = { await gate.wait() }

        async let staleLoad: Qonversion.RemoteConfig = manager.loadRemoteConfig(contextKey: "main")
        try await gate.requireArrivals()
        manager.userDidChange()
        gate.open()

        do {
            _ = try await staleLoad
            XCTFail("Expected the abandoned load to fail")
        } catch let error as QonversionError {
            XCTAssertEqual(error.type, .cancelled, "a user switch is not an outage — the fallback must not answer it")
        } catch {
            XCTFail("A raw \(type(of: error)) must never reach the host")
        }
    }

    func testACancelledListLoadIsNotAnsweredFromTheBundledFallback() async throws {
        stubFallbackConfigs()
        let cancelled = QonversionError(type: .loadingRemoteConfigListFailed, message: nil, error: URLError(.cancelled))
        remoteConfigService.error = cancelled

        do {
            _ = try await manager.loadRemoteConfigList()
            XCTFail("Expected the cancelled load to fail")
        } catch let error as QonversionError {
            XCTAssertEqual(error.type, .cancelled)
        } catch {
            XCTFail("A raw \(type(of: error)) must never reach the host")
        }
    }

    func testACancelledContextKeyedListLoadIsNotAnsweredFromTheBundledFallback() async throws {
        stubFallbackConfigs()
        let cancelled = QonversionError(type: .loadingRemoteConfigListFailed, message: nil, error: URLError(.cancelled))
        remoteConfigService.error = cancelled

        do {
            _ = try await manager.loadRemoteConfigList(contextKeys: ["main"], includeEmptyContextKey: false)
            XCTFail("Expected the cancelled load to fail")
        } catch let error as QonversionError {
            XCTAssertEqual(error.type, .cancelled)
        } catch {
            XCTFail("A raw \(type(of: error)) must never reach the host")
        }
    }

    // MARK: - list loads abandoned by a user switch

    func testAListLoadedForThePreviousUserIsNotServed() async throws {
        // The single-config loader is guarded; the list loader used to hand the
        // previous user's configs straight to the host.
        remoteConfigService.remoteConfigListResult = Qonversion.RemoteConfigList(remoteConfigs: [
            makeRemoteConfig(contextKey: "main", identifier: "previous-user-config"),
        ])
        let gate = CacheTestGate()
        remoteConfigService.onLoadRemoteConfigList = { await gate.wait() }

        async let staleLoad: Qonversion.RemoteConfigList = manager.loadRemoteConfigList()
        try await gate.requireArrivals()
        manager.userDidChange()
        gate.open()

        do {
            _ = try await staleLoad
            XCTFail("Expected the abandoned list load to fail")
        } catch let error as QonversionError {
            XCTAssertEqual(error.type, .cancelled, "the previous user's configs must never reach the host")
        } catch {
            XCTFail("A raw \(type(of: error)) must never reach the host")
        }
    }

    func testAContextKeyedListLoadedForThePreviousUserIsNotServed() async throws {
        remoteConfigService.remoteConfigListResult = Qonversion.RemoteConfigList(remoteConfigs: [
            makeRemoteConfig(contextKey: "main", identifier: "previous-user-config"),
        ])
        let gate = CacheTestGate()
        remoteConfigService.onLoadRemoteConfigList = { await gate.wait() }

        async let staleLoad: Qonversion.RemoteConfigList = manager.loadRemoteConfigList(contextKeys: ["main"], includeEmptyContextKey: false)
        try await gate.requireArrivals()
        manager.userDidChange()
        gate.open()

        do {
            _ = try await staleLoad
            XCTFail("Expected the abandoned list load to fail")
        } catch let error as QonversionError {
            XCTAssertEqual(error.type, .cancelled, "the previous user's configs must never reach the host")
        } catch {
            XCTFail("A raw \(type(of: error)) must never reach the host")
        }
    }

    func testAListLoadedWithoutAUserSwitchIsStillServed() async throws {
        remoteConfigService.remoteConfigListResult = Qonversion.RemoteConfigList(remoteConfigs: [
            makeRemoteConfig(contextKey: "main", identifier: "current-user-config"),
        ])

        let list: Qonversion.RemoteConfigList = try await manager.loadRemoteConfigList()

        XCTAssertEqual(list.remoteConfigs.map { $0.source?.identifier }, ["current-user-config"])
    }

    // MARK: - attach / detach and the user-stability gate

    func testAttachAndDetachWaitForUserStability() async throws {
        try await manager.attachUserToRemoteConfig(id: "rc-1")
        try await manager.detachUserFromRemoteConfig(id: "rc-1")
        try await manager.attachUserToExperiment(id: "exp-1", groupId: "group-1")
        try await manager.detachUserFromExperiment(id: "exp-1")

        XCTAssertEqual(userManager.awaitUserStabilityCallsCount, 4,
                       "an attach landing mid-identify would bind the pre-identify user")
    }

    func testACallerArrivingAfterAttachIsAnsweredByTheReissueNotThePreAttachRequest() async throws {
        remoteConfigService.remoteConfigResponses = [
            .success(makeRemoteConfig(contextKey: "main", identifier: "pre-attach")),
            .success(makeRemoteConfig(contextKey: "main", identifier: "post-attach")),
        ]
        let gate = CacheTestGate()
        holdLoadCall(1, on: gate)

        async let staleLoad: Qonversion.RemoteConfig = manager.loadRemoteConfig(contextKey: "main")
        defer { gate.open() }
        try await gate.requireArrivals()
        try await manager.attachUserToRemoteConfig(id: "rc-1")

        // The host redraws right after the successful attach, while the
        // pre-attach request is still in flight.
        async let freshLoad: Qonversion.RemoteConfig = manager.loadRemoteConfig(contextKey: "main")
        try await joins.requireArrivals()
        gate.open()

        let results: [Qonversion.RemoteConfig] = try await [staleLoad, freshLoad]

        XCTAssertEqual(results.map { $0.source?.identifier }, ["post-attach", "post-attach"],
                       "the post-attach caller must not be answered by the pre-attach request")
        XCTAssertEqual(remoteConfigService.loadRemoteConfigContextKeys.count, 2, "the joiner shares the single re-issue")
    }

    func testFailedPreAttachRequestReissuesOnceForStarterAndPostAttachCaller() async throws {
        stubFallbackConfigs()
        remoteConfigService.remoteConfigResponses = [
            .failure(QonversionError(type: .internal, additionalInfo: [ErrorConstants.statusCodeKey.rawValue: 503])),
            .success(makeRemoteConfig(contextKey: "main", identifier: "post-attach")),
        ]
        let gate = CacheTestGate()
        holdLoadCall(1, on: gate)
        async let starter = manager.loadRemoteConfig(contextKey: "main")
        defer { gate.open() }
        try await gate.requireArrivals()
        try await manager.attachUserToRemoteConfig(id: "rc-1")
        async let joiner = manager.loadRemoteConfig(contextKey: "main")
        try await joins.requireArrivals()
        gate.open()

        let results = try await [starter, joiner]
        XCTAssertEqual(results.map { $0.source?.identifier }, ["post-attach", "post-attach"])
        XCTAssertEqual(remoteConfigService.loadRemoteConfigContextKeys, ["main", "main"])
        let cached = try await manager.loadRemoteConfig(contextKey: "main")
        XCTAssertEqual(cached.source?.identifier, "post-attach")
        XCTAssertEqual(remoteConfigService.loadRemoteConfigContextKeys.count, 2)
    }

    func testFailedInvalidatedRequestUsesReissueErrorForFallbackWithoutAnotherRetry() async throws {
        stubFallbackConfigs()
        remoteConfigService.remoteConfigResponses = [.failure(MockError.stubbed), .failure(retriableError())]
        let gate = CacheTestGate()
        holdLoadCall(1, on: gate)
        async let load = manager.loadRemoteConfig(contextKey: "main")
        defer { gate.open() }
        try await gate.requireArrivals()
        manager.userIdentityDidChange()
        gate.open()

        let result = try await load
        XCTAssertEqual(result.source?.identifier, "fallback-main")
        XCTAssertEqual(remoteConfigService.loadRemoteConfigContextKeys.count, 2)
    }

    func testCancelledFirstRequestAfterInvalidationNeverReissues() async throws {
        stubFallbackConfigs()
        remoteConfigService.remoteConfigResponses = [.failure(URLError(.cancelled))]
        let gate = CacheTestGate()
        holdLoadCall(1, on: gate)
        let load = Task { try await manager.loadRemoteConfig(contextKey: "main") }
        defer { gate.open() }
        try await gate.requireArrivals()
        manager.invalidateRemoteConfigsCache()
        gate.open()

        assertAbandoned(await load.result, "Cancellation wins over invalidation")
        XCTAssertEqual(remoteConfigService.loadRemoteConfigContextKeys.count, 1)
    }

    // MARK: - invalidateRemoteConfigsCache (6.x parity, DEV-1236 / DEV-2301)

    /// Holds the N-th single-config request (1-based) open on `gate`.
    private func holdLoadCall(_ index: Int, on gate: CacheTestGate) {
        let previous: (() async -> Void)? = remoteConfigService.onLoadRemoteConfig
        remoteConfigService.onLoadRemoteConfig = { [weak service = remoteConfigService] in
            if service?.loadRemoteConfigContextKeys.count == index {
                await gate.wait()
            } else {
                await previous?()
            }
        }
    }

    func testInvalidateDropsTheCachedSingleAndListConfigs() async throws {
        remoteConfigService.remoteConfigResult = makeRemoteConfig(contextKey: "main", identifier: "before")
        remoteConfigService.remoteConfigListResult = Qonversion.RemoteConfigList(remoteConfigs: [
            makeRemoteConfig(contextKey: "list-key", identifier: "list-before"),
        ])
        _ = try await manager.loadRemoteConfig(contextKey: "main")
        _ = try await manager.loadRemoteConfigList(contextKeys: ["list-key"], includeEmptyContextKey: false)

        manager.invalidateRemoteConfigsCache()

        remoteConfigService.remoteConfigResult = makeRemoteConfig(contextKey: "main", identifier: "after")
        remoteConfigService.remoteConfigListResult = Qonversion.RemoteConfigList(remoteConfigs: [
            makeRemoteConfig(contextKey: "list-key", identifier: "list-after"),
        ])
        let config: Qonversion.RemoteConfig = try await manager.loadRemoteConfig(contextKey: "main")
        let list: Qonversion.RemoteConfigList = try await manager.loadRemoteConfigList(contextKeys: ["list-key"], includeEmptyContextKey: false)

        XCTAssertEqual(config.source?.identifier, "after")
        XCTAssertEqual(list.remoteConfigs.map { $0.source?.identifier }, ["list-after"])
        XCTAssertEqual(remoteConfigService.loadRemoteConfigContextKeys.count, 2)
        XCTAssertEqual(remoteConfigService.loadListContextKeysArgs.count, 2)
    }

    func testInvalidateSendsNoRequestOfItsOwn() async throws {
        remoteConfigService.remoteConfigResult = makeRemoteConfig(contextKey: "main")
        _ = try await manager.loadRemoteConfig(contextKey: "main")

        manager.invalidateRemoteConfigsCache()

        XCTAssertEqual(remoteConfigService.loadRemoteConfigContextKeys.count, 1)
        XCTAssertEqual(userPropertiesManager.sendPropertiesCallsCount, 1)
    }

    func testTheRefetchAfterInvalidateFlushesPropertiesBeforeTheRequest() async throws {
        // The documented use: set properties, invalidate, ask again — the
        // properties must reach the backend before the fresh evaluation.
        remoteConfigService.remoteConfigResult = makeRemoteConfig(contextKey: "main")
        _ = try await manager.loadRemoteConfig(contextKey: "main")
        let order = OrderRecorder()
        userPropertiesManager.onSendProperties = { await order.record("flush") }
        remoteConfigService.onLoadRemoteConfig = { await order.record("load") }

        manager.invalidateRemoteConfigsCache()
        _ = try await manager.loadRemoteConfig(contextKey: "main")

        let events: [String] = await order.events
        XCTAssertEqual(events, ["flush", "load"])
    }

    func testInvalidateMidFlightReissuesOnceAndDeliversTheFreshEvaluationToEveryAwaiter() async throws {
        remoteConfigService.remoteConfigResponses = [
            .success(makeRemoteConfig(contextKey: "main", identifier: "superseded")),
            .success(makeRemoteConfig(contextKey: "main", identifier: "fresh")),
        ]
        let gate = CacheTestGate()
        holdLoadCall(1, on: gate)

        async let starter: Qonversion.RemoteConfig = manager.loadRemoteConfig(contextKey: "main")
        try await gate.requireArrivals()
        defer { gate.open() }
        async let earlyJoiner: Qonversion.RemoteConfig = manager.loadRemoteConfig(contextKey: "main")
        try await joins.requireArrivals()

        manager.invalidateRemoteConfigsCache()

        async let lateJoiner: Qonversion.RemoteConfig = manager.loadRemoteConfig(contextKey: "main")
        try await joins.requireArrivals(2)
        gate.open()

        let results: [Qonversion.RemoteConfig] = try await [starter, earlyJoiner, lateJoiner]

        XCTAssertEqual(results.map { $0.source?.identifier }, ["fresh", "fresh", "fresh"],
                       "the starter and every joiner, before or after the invalidation, get the fresh evaluation")
        XCTAssertEqual(remoteConfigService.loadRemoteConfigContextKeys.count, 2, "exactly one re-issue")

        let cached: Qonversion.RemoteConfig = try await manager.loadRemoteConfig(contextKey: "main")
        XCTAssertEqual(cached.source?.identifier, "fresh", "the re-issued evaluation is cached")
        XCTAssertEqual(remoteConfigService.loadRemoteConfigContextKeys.count, 2)
    }

    func testTheReissueFlushesPropertiesBeforeItsRequest() async throws {
        remoteConfigService.remoteConfigResponses = [
            .success(makeRemoteConfig(contextKey: "main", identifier: "superseded")),
            .success(makeRemoteConfig(contextKey: "main", identifier: "fresh")),
        ]
        let gate = CacheTestGate()
        let order = OrderRecorder()
        userPropertiesManager.onSendProperties = { await order.record("flush") }
        remoteConfigService.onLoadRemoteConfig = { [weak service = remoteConfigService] in
            await order.record("load")
            if service?.loadRemoteConfigContextKeys.count == 1 { await gate.wait() }
        }

        async let load: Qonversion.RemoteConfig = manager.loadRemoteConfig(contextKey: "main")
        try await gate.requireArrivals()
        manager.invalidateRemoteConfigsCache()
        gate.open()
        _ = try await load

        let events: [String] = await order.events
        XCTAssertEqual(events, ["flush", "load", "flush", "load"])
        XCTAssertEqual(userManager.awaitUserStabilityCallsCount, 2, "the re-issue goes through the user stability gate too")
    }

    func testAFailedReissueDeliversTheSupersededEvaluationWithoutCachingIt() async throws {
        remoteConfigService.remoteConfigResponses = [
            .success(makeRemoteConfig(contextKey: "main", identifier: "superseded")),
            .failure(MockError.stubbed),
        ]
        let gate = CacheTestGate()
        holdLoadCall(1, on: gate)

        async let starter: Qonversion.RemoteConfig = manager.loadRemoteConfig(contextKey: "main")
        try await gate.requireArrivals()
        manager.invalidateRemoteConfigsCache()
        defer { gate.open() }
        async let lateJoiner: Qonversion.RemoteConfig = manager.loadRemoteConfig(contextKey: "main")
        try await joins.requireArrivals()
        gate.open()

        let results: [Qonversion.RemoteConfig] = try await [starter, lateJoiner]
        XCTAssertEqual(results.map { $0.source?.identifier }, ["superseded", "superseded"],
                       "a failed re-issue must not turn a success into an error")

        remoteConfigService.remoteConfigResult = makeRemoteConfig(contextKey: "main", identifier: "next")
        let next: Qonversion.RemoteConfig = try await manager.loadRemoteConfig(contextKey: "main")
        XCTAssertEqual(next.source?.identifier, "next", "the superseded evaluation must not be cached as fresh")
        XCTAssertEqual(remoteConfigService.loadRemoteConfigContextKeys.count, 3)
    }

    func testAFailedReissuePrefersTheSupersededEvaluationOverTheBundledFallback() async throws {
        stubFallbackConfigs()
        remoteConfigService.remoteConfigResponses = [
            .success(makeRemoteConfig(contextKey: "main", identifier: "superseded")),
            .failure(retriableError()),
        ]
        let gate = CacheTestGate()
        holdLoadCall(1, on: gate)

        async let load: Qonversion.RemoteConfig = manager.loadRemoteConfig(contextKey: "main")
        try await gate.requireArrivals()
        manager.invalidateRemoteConfigsCache()
        gate.open()

        let config: Qonversion.RemoteConfig = try await load
        XCTAssertEqual(config.source?.identifier, "superseded",
                       "a user-specific evaluation seconds old beats shipped-in-binary defaults")
    }

    func testASecondInvalidationDuringTheReissueDoesNotReissueAgainNorLetNewCallersJoinIt() async throws {
        remoteConfigService.remoteConfigResponses = [
            .success(makeRemoteConfig(contextKey: "main", identifier: "superseded")),
            .success(makeRemoteConfig(contextKey: "main", identifier: "reissued")),
            .success(makeRemoteConfig(contextKey: "main", identifier: "after-second-invalidation")),
        ]
        let firstGate = CacheTestGate()
        let secondGate = CacheTestGate()
        holdLoadCall(1, on: firstGate)
        holdLoadCall(2, on: secondGate)

        async let starter: Qonversion.RemoteConfig = manager.loadRemoteConfig(contextKey: "main")
        try await firstGate.requireArrivals()
        manager.invalidateRemoteConfigsCache()
        firstGate.open()
        try await secondGate.requireArrivals()

        manager.invalidateRemoteConfigsCache()
        let completed = CacheTestGate()
        async let fresh: Qonversion.RemoteConfig = {
            defer { completed.signal() }
            return try await self.manager.loadRemoteConfig(contextKey: "main")
        }()
        defer { secondGate.open() }
        try await completed.requireArrivals()
        secondGate.open()
        let newCaller = try await fresh
        let starterResult: Qonversion.RemoteConfig = try await starter

        XCTAssertEqual(newCaller.source?.identifier, "after-second-invalidation",
                       "a caller after the second invalidation must not be handed the superseded re-issue")
        XCTAssertEqual(starterResult.source?.identifier, "reissued", "one re-issue per load")
        XCTAssertEqual(remoteConfigService.loadRemoteConfigContextKeys.count, 3)

        let cached: Qonversion.RemoteConfig = try await manager.loadRemoteConfig(contextKey: "main")
        XCTAssertEqual(cached.source?.identifier, "after-second-invalidation",
                       "the superseded re-issue must not overwrite the fresh cache")
    }

    func testAnInvalidationBeforeTheRequestIsSentCostsNoReissue() async throws {
        remoteConfigService.remoteConfigResult = makeRemoteConfig(contextKey: "main", identifier: "fresh")
        let flushGate = CacheTestGate()
        userPropertiesManager.onSendProperties = { await flushGate.wait() }

        async let load: Qonversion.RemoteConfig = manager.loadRemoteConfig(contextKey: "main")
        try await flushGate.requireArrivals()
        XCTAssertTrue(remoteConfigService.loadRemoteConfigContextKeys.isEmpty, "the request must still be held behind the flush")
        manager.invalidateRemoteConfigsCache()
        flushGate.open()

        let config: Qonversion.RemoteConfig = try await load
        XCTAssertEqual(config.source?.identifier, "fresh")
        XCTAssertEqual(remoteConfigService.loadRemoteConfigContextKeys.count, 1, "the request was sent after the invalidation — it is already fresh")

        _ = try await manager.loadRemoteConfig(contextKey: "main")
        XCTAssertEqual(remoteConfigService.loadRemoteConfigContextKeys.count, 1, "and it is cached")
    }

    func testAUserSwitchAfterTheInvalidationStillCancelsTheLoadWithoutAReissue() async throws {
        stubFallbackConfigs()
        remoteConfigService.remoteConfigResult = makeRemoteConfig(contextKey: "main", identifier: "previous-user-config")
        let gate = CacheTestGate()
        holdLoadCall(1, on: gate)

        async let load: Qonversion.RemoteConfig = manager.loadRemoteConfig(contextKey: "main")
        try await gate.requireArrivals()
        manager.invalidateRemoteConfigsCache()
        manager.userDidChange()
        gate.open()

        do {
            let config: Qonversion.RemoteConfig = try await load
            XCTFail("Expected the abandoned load to fail, got \(String(describing: config.source?.identifier))")
        } catch let error as QonversionError {
            XCTAssertEqual(error.type, .cancelled)
        } catch {
            XCTFail("A raw \(type(of: error)) must never reach the host")
        }
        XCTAssertEqual(remoteConfigService.loadRemoteConfigContextKeys.count, 1, "an abandoned load must not re-issue for the new user")
    }

    func testAUserSwitchDuringTheReissueCancelsItInsteadOfServingTheSupersededEvaluation() async throws {
        stubFallbackConfigs()
        remoteConfigService.remoteConfigResponses = [
            .success(makeRemoteConfig(contextKey: "main", identifier: "superseded")),
            .success(makeRemoteConfig(contextKey: "main", identifier: "reissued-for-previous-user")),
        ]
        let firstGate = CacheTestGate()
        let secondGate = CacheTestGate()
        holdLoadCall(1, on: firstGate)
        holdLoadCall(2, on: secondGate)

        async let load: Qonversion.RemoteConfig = manager.loadRemoteConfig(contextKey: "main")
        try await firstGate.requireArrivals()
        manager.invalidateRemoteConfigsCache()
        firstGate.open()
        try await secondGate.requireArrivals()
        manager.userDidChange()
        secondGate.open()

        do {
            let config: Qonversion.RemoteConfig = try await load
            XCTFail("Expected the abandoned load to fail, got \(String(describing: config.source?.identifier))")
        } catch let error as QonversionError {
            XCTAssertEqual(error.type, .cancelled, "the previous user's evaluations — superseded or not — must never reach the host")
        } catch {
            XCTFail("A raw \(type(of: error)) must never reach the host")
        }
    }

    func testAnInFlightListLoadCompletesWithTheEvaluationItStartedWithButIsNotCached() async throws {
        remoteConfigService.remoteConfigListResult = Qonversion.RemoteConfigList(remoteConfigs: [
            makeRemoteConfig(contextKey: "main", identifier: "superseded-list"),
        ])
        let gate = CacheTestGate()
        remoteConfigService.onLoadRemoteConfigList = { await gate.wait() }

        async let allList: Qonversion.RemoteConfigList = manager.loadRemoteConfigList()
        try await gate.requireArrivals()
        async let keyedList: Qonversion.RemoteConfigList = manager.loadRemoteConfigList(contextKeys: ["main"], includeEmptyContextKey: false)
        try await gate.requireArrivals(2)
        manager.invalidateRemoteConfigsCache()
        gate.open()

        let lists: [Qonversion.RemoteConfigList] = try await [allList, keyedList]
        XCTAssertEqual(lists.map { $0.remoteConfigs.map { $0.source?.identifier } }, [["superseded-list"], ["superseded-list"]],
                       "unlike a user switch, an invalidation does not fail an in-flight list")
        XCTAssertEqual(remoteConfigService.loadListCallsCount + remoteConfigService.loadListContextKeysArgs.count, 2, "lists are not re-issued")

        remoteConfigService.remoteConfigResult = makeRemoteConfig(contextKey: "main", identifier: "fresh")
        let config: Qonversion.RemoteConfig = try await manager.loadRemoteConfig(contextKey: "main")
        XCTAssertEqual(config.source?.identifier, "fresh", "the superseded list must not have repopulated the cache")
    }

    func testTheBundledFallbackIsNotCachedSoTheNextCallRetriesTheNetwork() async throws {
        stubFallbackConfigs()
        remoteConfigService.error = retriableError()
        let fallback: Qonversion.RemoteConfig = try await manager.loadRemoteConfig(contextKey: "main")
        XCTAssertEqual(fallback.source?.identifier, "fallback-main")

        remoteConfigService.error = nil
        remoteConfigService.remoteConfigResult = makeRemoteConfig(contextKey: "main", identifier: "network")
        let config: Qonversion.RemoteConfig = try await manager.loadRemoteConfig(contextKey: "main")

        XCTAssertEqual(config.source?.identifier, "network", "no invalidation is needed to recover from the fallback")
    }

    // MARK: - attach / detach invalidation (6.18 parity)

    func testEveryAttachAndDetachMidFlightReissuesTheLoadOnce() async throws {
        let operations: [(String, () async throws -> Void)] = [
            ("attachUserToRemoteConfig", { try await self.manager.attachUserToRemoteConfig(id: "rc") }),
            ("detachUserFromRemoteConfig", { try await self.manager.detachUserFromRemoteConfig(id: "rc") }),
            ("attachUserToExperiment", { try await self.manager.attachUserToExperiment(id: "exp", groupId: "group") }),
            ("detachUserFromExperiment", { try await self.manager.detachUserFromExperiment(id: "exp") }),
        ]

        for (index, (name, operation)) in operations.enumerated() {
            let key = "key-\(index)"
            let callsBefore: Int = remoteConfigService.loadRemoteConfigContextKeys.count
            remoteConfigService.remoteConfigResponses = [
                .success(makeRemoteConfig(contextKey: key, identifier: "pre-change")),
                .success(makeRemoteConfig(contextKey: key, identifier: "post-change")),
            ]
            let gate = CacheTestGate()
            remoteConfigService.onLoadRemoteConfig = { [weak service = remoteConfigService] in
                if service?.loadRemoteConfigContextKeys.count == callsBefore + 1 { await gate.wait() }
            }

            async let load: Qonversion.RemoteConfig = manager.loadRemoteConfig(contextKey: key)
            defer { gate.open() }
            try await gate.requireArrivals()
            try await operation()
            gate.open()

            let config: Qonversion.RemoteConfig = try await load
            XCTAssertEqual(config.source?.identifier, "post-change", "\(name): the in-flight load re-issues after the change")
            XCTAssertEqual(remoteConfigService.loadRemoteConfigContextKeys.count, callsBefore + 2, "\(name): exactly one re-issue")
        }
    }

    func testSwitchWhileObtainingAssignmentUserCancelsBeforeSending() async {
        userManager.onObtainUser = { [manager] in
            manager?.userDidChange()
            return Qonversion.User(id: "new")
        }

        do {
            try await manager.detachUserFromExperiment(id: "exp")
            XCTFail("An assignment must not cross a switch at the user gate")
        } catch {
            XCTAssertEqual((error as? QonversionError)?.type, .cancelled)
        }
        XCTAssertTrue(remoteConfigService.detachedExperimentIds.isEmpty)
    }

    func testPreviousUsersAttachPreservesNewUsersCacheAndInFlightLoad() async throws {
        let processor = MockRequestProcessor()
        // The global uid can already be updated before our observer runs.
        let config = InternalConfig(userId: "new")
        userManager.user = Qonversion.User(id: "old")
        let service = RemoteConfigService(requestProcessor: processor, userIdProvider: config, logger: LoggerWrapper())
        let manager = RemoteConfigManager(remoteConfigService: service, userManager: userManager,
                                          userPropertiesManager: userPropertiesManager, fallbackService: fallbackService, logger: LoggerWrapper())
        let attach = TestGate("old user's attachment")
        let load = TestGate("new user's second load")
        // The mock consumes answers in completion order.
        processor.results = [makeRemoteConfig(contextKey: "cached"), EmptyApiResponse(), makeRemoteConfig(contextKey: "pending")]
        processor.onProcess = { [weak processor] in
            switch processor?.processedRequests.count {
            case 1: await attach.wait()
            case 3: await load.wait()
            default: break
            }
        }

        async let attaching: Void = manager.attachUserToRemoteConfig(id: "rc")
        try await requireCheckpoint(attach.entered)
        if case .attachUserToRemoteConfig(let uid, _, _, _) = processor.processedRequests.first {
            XCTAssertEqual(uid, "old")
        } else {
            XCTFail("Expected an attachment")
        }
        userManager.user = Qonversion.User(id: "new")
        manager.userDidChange()
        _ = try await manager.loadRemoteConfig(contextKey: "cached")
        async let pending = manager.loadRemoteConfig(contextKey: "pending")
        try await requireCheckpoint(load.entered)
        await attach.open()
        try await attaching
        await load.open()
        _ = try await pending
        XCTAssertEqual(processor.processedRequests.count, 3, "The new user's load should not reissue")
        _ = try await manager.loadRemoteConfig(contextKey: "cached")
        XCTAssertEqual(processor.processedRequests.count, 3, "The new user's cached result should survive")
    }

    func testAFailedAttachLeavesTheCacheAlone() async throws {
        remoteConfigService.remoteConfigResult = makeRemoteConfig(contextKey: "main", identifier: "cached")
        _ = try await manager.loadRemoteConfig(contextKey: "main")
        remoteConfigService.error = MockError.stubbed

        do {
            try await manager.attachUserToRemoteConfig(id: "rc-1")
            XCTFail("Expected the attach to fail even with a warm cache")
        } catch {
            XCTAssertEqual(error as? MockError, .stubbed)
        }

        remoteConfigService.error = nil
        let config: Qonversion.RemoteConfig = try await manager.loadRemoteConfig(contextKey: "main")
        XCTAssertEqual(config.source?.identifier, "cached", "the assignment did not change, so neither did the evaluation")
        XCTAssertEqual(remoteConfigService.loadRemoteConfigContextKeys.count, 1)
    }

    func testAnAttachMidFlightDeliversTheInFlightListUncached() async throws {
        remoteConfigService.remoteConfigListResult = Qonversion.RemoteConfigList(remoteConfigs: [
            makeRemoteConfig(contextKey: "main", identifier: "pre-attach-list"),
        ])
        let gate = CacheTestGate()
        remoteConfigService.onLoadRemoteConfigList = { await gate.wait() }

        async let list: Qonversion.RemoteConfigList = manager.loadRemoteConfigList(contextKeys: ["main"], includeEmptyContextKey: false)
        defer { gate.open() }
        try await gate.requireArrivals()
        try await manager.attachUserToRemoteConfig(id: "rc-1")
        gate.open()

        let delivered: Qonversion.RemoteConfigList = try await list
        XCTAssertEqual(delivered.remoteConfigs.map { $0.source?.identifier }, ["pre-attach-list"],
                       "an attach is not a user switch: the in-flight list is delivered")

        remoteConfigService.remoteConfigResult = makeRemoteConfig(contextKey: "main", identifier: "post-attach")
        let config: Qonversion.RemoteConfig = try await manager.loadRemoteConfig(contextKey: "main")
        XCTAssertEqual(config.source?.identifier, "post-attach", "the pre-attach list must not have repopulated the cache")
    }

    // MARK: - user isolation of deregistered and failing loads

    /// Drives one load through an invalidation (re-issue starts) and a second
    /// invalidation that deregisters the re-issue while its request is on the
    /// wire, then switches the user. `reissue` answers the re-issued request.
    private func loadDeregisteredByTwoInvalidationsThenSwitchUser(reissue: Result<Qonversion.RemoteConfig, Error>, reissueWasCancelled: CancellationProbe) async throws -> Result<Qonversion.RemoteConfig, Error> {
        remoteConfigService.remoteConfigResponses = [
            .success(makeRemoteConfig(contextKey: "main", identifier: "superseded")),
            reissue,
        ]
        let firstGate = CacheTestGate()
        let secondGate = CacheTestGate()
        remoteConfigService.onLoadRemoteConfig = { [weak service = remoteConfigService] in
            switch service?.loadRemoteConfigContextKeys.count {
            case 1:
                await firstGate.wait()
            case 2:
                await secondGate.wait()
                await reissueWasCancelled.record(Task.isCancelled)
            default:
                break
            }
        }

        let load = Task { try await self.manager.loadRemoteConfig(contextKey: "main") }
        try await firstGate.requireArrivals()
        manager.invalidateRemoteConfigsCache()
        firstGate.open()
        try await secondGate.requireArrivals()
        manager.invalidateRemoteConfigsCache()
        manager.userDidChange()
        secondGate.open()

        return await load.result
    }

    private func assertAbandoned(_ result: Result<Qonversion.RemoteConfig, Error>, _ message: String, file: StaticString = #filePath, line: UInt = #line) {
        switch result {
        case .success(let config):
            XCTFail("\(message), got \(String(describing: config.source?.identifier))", file: file, line: line)
        case .failure(let error as QonversionError):
            XCTAssertEqual(error.type, .cancelled, message, file: file, line: line)
        case .failure(let error):
            XCTFail("A raw \(type(of: error)) must never reach the host", file: file, line: line)
        }
    }

    func testAUserSwitchCancelsAReissueThatTwoInvalidationsDeregistered() async throws {
        let probe = CancellationProbe()

        let result = try await loadDeregisteredByTwoInvalidationsThenSwitchUser(
            reissue: .success(makeRemoteConfig(contextKey: "main", identifier: "reissued-for-previous-user")),
            reissueWasCancelled: probe
        )

        assertAbandoned(result, "a deregistered load must still not deliver the previous user's evaluation")
        let wasCancelled: Bool? = await probe.value
        XCTAssertEqual(wasCancelled, true, "the user switch must cancel the deregistered load too")
        XCTAssertEqual(remoteConfigService.loadRemoteConfigContextKeys.count, 2)
    }

    func testAFailedDeregisteredReissueAfterAUserSwitchServesNeitherBaselineNorFallback() async throws {
        stubFallbackConfigs()

        let result = try await loadDeregisteredByTwoInvalidationsThenSwitchUser(
            reissue: .failure(retriableError()),
            reissueWasCancelled: CancellationProbe()
        )

        assertAbandoned(result, "neither the previous user's baseline nor the bundled fallback may answer")
    }

    func testALoadFailingAfterAUserSwitchIsNotAnsweredFromTheBundledFallback() async throws {
        // The mock ignores cancellation, like a request that fails on its own
        // before URLSession sees the cancel.
        stubFallbackConfigs()
        remoteConfigService.remoteConfigResponses = [.failure(retriableError())]
        let gate = CacheTestGate()
        holdLoadCall(1, on: gate)

        let load = Task { try await self.manager.loadRemoteConfig(contextKey: "main") }
        try await gate.requireArrivals()
        manager.userDidChange()
        gate.open()

        assertAbandoned(await load.result, "a failure that outlived its user must not be answered by the fallback")
    }

    func testAListFailingAfterAUserSwitchIsNotAnsweredFromTheBundledFallback() async throws {
        stubFallbackConfigs()
        remoteConfigService.error = retriableError()
        let gate = CacheTestGate()
        remoteConfigService.onLoadRemoteConfigList = { await gate.wait() }

        let allList = Task { try await self.manager.loadRemoteConfigList() }
        try await gate.requireArrivals()
        let keyedList = Task { try await self.manager.loadRemoteConfigList(contextKeys: ["main"], includeEmptyContextKey: false) }
        try await gate.requireArrivals(2)
        manager.userDidChange()
        gate.open()

        for result in [await allList.result, await keyedList.result] {
            switch result {
            case .success:
                XCTFail("a list failure that outlived its user must not be answered by the fallback")
            case .failure(let error as QonversionError):
                XCTAssertEqual(error.type, .cancelled)
            case .failure(let error):
                XCTFail("A raw \(type(of: error)) must never reach the host")
            }
        }
    }

    // MARK: - local rate limiter and the bundled fallback (6.18 parity)

    private func localRateLimitError() -> QonversionError {
        // Exactly what RateLimiter throws: no status code, no API code.
        QonversionError(type: .rateLimitExceeded, message: "Rate limit exceeded for the current request", error: nil, additionalInfo: nil)
    }

    private func serverRateLimitError() -> QonversionError {
        QonversionError(type: .rateLimitExceeded, message: "slow down", error: nil,
                        additionalInfo: [ErrorConstants.statusCodeKey.rawValue: 429],
                        apiCode: "too_many_requests", apiType: "request")
    }

    func testALocallyRateLimitedLoadFallsBackToTheBundledConfig() async throws {
        stubFallbackConfigs()
        remoteConfigService.error = localRateLimitError()

        let config: Qonversion.RemoteConfig = try await manager.loadRemoteConfig(contextKey: "main")
        let list: Qonversion.RemoteConfigList = try await manager.loadRemoteConfigList()
        let keyedList: Qonversion.RemoteConfigList = try await manager.loadRemoteConfigList(contextKeys: ["main"], includeEmptyContextKey: false)

        XCTAssertEqual(config.source?.identifier, "fallback-main")
        XCTAssertEqual(list.remoteConfigs.map { $0.source?.identifier }, ["fallback-main", "fallback-empty"])
        XCTAssertEqual(keyedList.remoteConfigs.map { $0.source?.identifier }, ["fallback-main"])
    }

    func testAWrappedLocalRateLimitStillFallsBack() async throws {
        stubFallbackConfigs()
        remoteConfigService.error = QonversionError(type: .loadingRemoteConfigFailed, message: nil, error: localRateLimitError())

        let config: Qonversion.RemoteConfig = try await manager.loadRemoteConfig(contextKey: "main")

        XCTAssertEqual(config.source?.identifier, "fallback-main")
    }

    func testAServerRateLimitIsNotAnsweredFromTheBundledFallback() async {
        stubFallbackConfigs()
        remoteConfigService.error = serverRateLimitError()

        do {
            _ = try await manager.loadRemoteConfig(contextKey: "main")
            XCTFail("Expected the server 429 to surface")
        } catch let error as QonversionError {
            XCTAssertEqual(error.type, .rateLimitExceeded)
            XCTAssertEqual(error.apiCode, "too_many_requests")
        } catch {
            XCTFail("Expected QonversionError, got \(error)")
        }
    }

    func testALocallyRateLimitedReissuePrefersTheSupersededEvaluationOverTheFallback() async throws {
        stubFallbackConfigs()
        remoteConfigService.remoteConfigResponses = [
            .success(makeRemoteConfig(contextKey: "main", identifier: "superseded")),
            .failure(localRateLimitError()),
        ]
        let gate = CacheTestGate()
        holdLoadCall(1, on: gate)

        async let load: Qonversion.RemoteConfig = manager.loadRemoteConfig(contextKey: "main")
        try await gate.requireArrivals()
        manager.invalidateRemoteConfigsCache()
        gate.open()

        let config: Qonversion.RemoteConfig = try await load
        XCTAssertEqual(config.source?.identifier, "superseded")
    }

    // MARK: - same-uid identity change

    func testAnIdentityChangeInvalidatesTheCache() async throws {
        remoteConfigService.remoteConfigResult = makeRemoteConfig(contextKey: "main", identifier: "pre-identify")
        _ = try await manager.loadRemoteConfig(contextKey: "main")

        manager.userIdentityDidChange()

        remoteConfigService.remoteConfigResult = makeRemoteConfig(contextKey: "main", identifier: "post-identify")
        let config: Qonversion.RemoteConfig = try await manager.loadRemoteConfig(contextKey: "main")
        XCTAssertEqual(config.source?.identifier, "post-identify")
    }

    func testAnIdentityChangeReissuesAnInFlightLoadInsteadOfCancellingIt() async throws {
        // Same uid: the in-flight evaluation still belongs to this user, so it
        // is refreshed, never failed like on a user switch.
        remoteConfigService.remoteConfigResponses = [
            .success(makeRemoteConfig(contextKey: "main", identifier: "pre-identify")),
            .success(makeRemoteConfig(contextKey: "main", identifier: "post-identify")),
        ]
        let gate = CacheTestGate()
        holdLoadCall(1, on: gate)

        async let load: Qonversion.RemoteConfig = manager.loadRemoteConfig(contextKey: "main")
        try await gate.requireArrivals()
        manager.userIdentityDidChange()
        gate.open()

        let config: Qonversion.RemoteConfig = try await load
        XCTAssertEqual(config.source?.identifier, "post-identify")
    }

    // MARK: - list cache keying

    func testAConfigWithoutASourceDoesNotOccupyTheEmptyContextKeySlot() async throws {
        let unassigned = Qonversion.RemoteConfig(payload: ["flag": "unassigned"], experiment: nil, source: nil)
        remoteConfigService.remoteConfigListResult = Qonversion.RemoteConfigList(remoteConfigs: [unassigned])

        _ = try await manager.loadRemoteConfigList(contextKeys: ["paywall"], includeEmptyContextKey: false)

        remoteConfigService.remoteConfigResult = makeRemoteConfig(contextKey: nil, identifier: "empty-key-config")
        let config: Qonversion.RemoteConfig = try await manager.loadRemoteConfig(contextKey: nil)

        XCTAssertEqual(config.source?.identifier, "empty-key-config",
                       "an unassigned config must not shadow the empty context key")
        XCTAssertEqual(remoteConfigService.loadRemoteConfigContextKeys.count, 1)
    }

    func testAConfigWithAnEmptyContextKeyStillFillsTheEmptyContextKeySlot() async throws {
        remoteConfigService.remoteConfigListResult = Qonversion.RemoteConfigList(remoteConfigs: [
            makeRemoteConfig(contextKey: nil, identifier: "empty-key-config"),
        ])

        _ = try await manager.loadRemoteConfigList(contextKeys: [], includeEmptyContextKey: true)
        let config: Qonversion.RemoteConfig = try await manager.loadRemoteConfig(contextKey: nil)

        XCTAssertEqual(config.source?.identifier, "empty-key-config")
        XCTAssertTrue(remoteConfigService.loadRemoteConfigContextKeys.isEmpty, "the list response must have filled the cache")
    }

    func testUserDidChangeClearsCachedConfigs() async throws {
        remoteConfigService.remoteConfigResult = makeRemoteConfig(contextKey: "main")
        _ = try await manager.loadRemoteConfig(contextKey: "main")

        manager.userDidChange()

        _ = try await manager.loadRemoteConfig(contextKey: "main")
        XCTAssertEqual(remoteConfigService.loadRemoteConfigContextKeys.count, 2, "the new user must not see the previous user's configs")
    }

    func testAttachDetachMethodsPropagateServiceErrors() async {
        remoteConfigService.error = MockError.stubbed

        let operations: [(String, () async throws -> Void)] = [
            ("attachUserToRemoteConfig", { try await self.manager.attachUserToRemoteConfig(id: "rc") }),
            ("detachUserFromRemoteConfig", { try await self.manager.detachUserFromRemoteConfig(id: "rc") }),
            ("attachUserToExperiment", { try await self.manager.attachUserToExperiment(id: "exp", groupId: "group") }),
            ("detachUserFromExperiment", { try await self.manager.detachUserFromExperiment(id: "exp") }),
        ]

        for (name, operation) in operations {
            do {
                try await operation()
                XCTFail("Expected \(name) to rethrow the service error")
            } catch {
                XCTAssertEqual(error as? MockError, .stubbed, "Unexpected error from \(name)")
            }
        }
    }
}

/// Shared by the cache tests. Checkpoints stop the test before it mutates
/// state, and a separate deadline releases even an abandoned request.
func requireCacheCheckpoint(file: StaticString = #filePath, line: UInt = #line, _ reached: () -> Bool) async throws {
    let deadline = DispatchTime.now() + 3
    while !reached() {
        guard DispatchTime.now() < deadline else {
            XCTFail("Cache checkpoint was not reached", file: file, line: line)
            throw MockError.stubbed
        }
        try await Task.sleep(nanoseconds: 1_000_000)
    }
}

final class CacheTestGate: @unchecked Sendable {
    private let lock = NSLock()
    private var arrivals = 0
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func signal() {
        lock.withLock { arrivals += 1 }
    }

    func requireArrivals(_ count: Int = 1, file: StaticString = #filePath, line: UInt = #line) async throws {
        do {
            try await requireCacheCheckpoint(file: file, line: line) {
                lock.withLock { arrivals >= count }
            }
        } catch {
            open()
            throw error
        }
    }

    func wait(file: StaticString = #filePath, line: UInt = #line) async {
        await withCheckedContinuation { continuation in
            lock.lock()
            arrivals += 1
            if isOpen {
                lock.unlock()
                continuation.resume()
                return
            }
            waiters.append(continuation)
            lock.unlock()
            DispatchQueue.global().asyncAfter(deadline: .now() + 5) { [weak self] in
                self?.release {
                    XCTFail("Cache request was never released", file: file, line: line)
                }
            }
        }
    }

    func open() {
        release()
    }

    private func release(onTimeout: (() -> Void)? = nil) {
        lock.lock()
        isOpen = true
        let pending = waiters
        waiters.removeAll()
        lock.unlock()
        if !pending.isEmpty { onTimeout?() }
        pending.forEach { $0.resume() }
    }
}

/// Records event ordering across concurrent async hooks.
private actor OrderRecorder {
    var events: [String] = []
    func record(_ event: String) { events.append(event) }
}

/// Records whether the task running a service hook was cancelled.
private actor CancellationProbe {
    var value: Bool?
    func record(_ isCancelled: Bool) { value = isCancelled }
}
