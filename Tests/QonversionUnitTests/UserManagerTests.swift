//
//  UserManagerTests.swift
//  QonversionUnitTests
//
//  Contract tests for the user lifecycle gate (TDD — written before the implementation).
//
//  The gate guarantees:
//  - user is created on the backend at most once (single-flight), no matter how
//    many concurrent callers need it;
//  - on failure the gate resets, so the next data-sending attempt retries creation;
//  - all concurrent callers receive the same user;
//  - when identify is pending, waiters are released only AFTER the identity
//    request has been sent (creation → identity → everyone else).
//

import XCTest
@testable import Qonversion

final class UserManagerTests: XCTestCase {

    private var service: MockUserService!
    private var storage: MockLocalStorage!
    private var config: InternalConfig!
    private var notifier: UserChangesNotifier!
    private var observer: UserChangeObserverSpy!
    private var manager: UserManager!
    private var appTransactionReader: MockAppTransactionReader!

    private let anonUid = "QON_anon_uid"
    private let identifiedUid = "QON_identified_uid"
    private let ownerUid = "QON_owner_uid"
    private let identityStorageKey = "qonversion.keys.identityExternalId"
    private let userStorageKey = "qonversion.keys.user"

    override func setUp() {
        super.setUp()
        service = MockUserService()
        storage = MockLocalStorage()
        config = InternalConfig(userId: anonUid)
        notifier = UserChangesNotifier()
        observer = UserChangeObserverSpy()
        appTransactionReader = MockAppTransactionReader()
        notifier.add(observer: observer)
        storage.set(string: anonUid, forKey: UserServiceStorageKeys.originalUserIdKey.rawValue)
        manager = makeManager()
    }

    override func tearDown() {
        manager = nil
        appTransactionReader = nil
        observer = nil
        notifier = nil
        config = nil
        storage = nil
        service = nil
        super.tearDown()
    }

    private func makeManager() -> UserManager {
        UserManager(userService: service, localStorage: storage, internalConfig: config, userChangesNotifier: notifier, logger: LoggerWrapper(), appTransactionReader: appTransactionReader)
    }

    private func makeUser(id: String, environment: String = "sandbox") throws -> Qonversion.User {
        let json = #"{"id": "\#(id)", "created_at": "2023-11-14T22:13:20Z", "environment": "\#(environment)"}"#
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(Qonversion.User.self, from: Data(json.utf8))
    }

    // MARK: - Creation

    func testObtainUserCreatesUserOnFirstCall() async throws {
        service.createUserResult = try makeUser(id: anonUid)

        let user = try await manager.obtainUser()

        XCTAssertEqual(user.id, anonUid)
        XCTAssertEqual(service.createUserCallsCount, 1)
    }

    func testObtainUserReturnsCachedUserWithoutSecondRequest() async throws {
        service.createUserResult = try makeUser(id: anonUid)

        _ = try await manager.obtainUser()
        let second = try await manager.obtainUser()

        XCTAssertEqual(second.id, anonUid)
        XCTAssertEqual(service.createUserCallsCount, 1)
    }

    func testObtainUserPersistsCreatedUserAcrossInstances() async throws {
        service.createUserResult = try makeUser(id: anonUid)
        _ = try await manager.obtainUser()

        // A fresh manager over the same storage must not create the user again.
        let secondManager = makeManager()
        let user = try await secondManager.obtainUser()

        XCTAssertEqual(user.id, anonUid)
        XCTAssertEqual(service.createUserCallsCount, 1)
    }

    // MARK: - Single-flight

    func testConcurrentObtainUserCreatesExactlyOneUser() async throws {
        service.createUserResult = try makeUser(id: anonUid)
        // Hold the creation open so all callers pile up on the same in-flight request.
        let gate = TestGate()
        service.onCreateUser = { await gate.wait() }

        let entered = XCTestExpectation(description: "All callers entered obtainUser")
        entered.expectedFulfillmentCount = 5
        async let first = obtainUser(manager, entered: entered)
        async let second = obtainUser(manager, entered: entered)
        async let third = obtainUser(manager, entered: entered)
        async let fourth = obtainUser(manager, entered: entered)
        async let fifth = obtainUser(manager, entered: entered)

        try await requireCheckpoint(gate.entered)
        try await requireCheckpoint(entered)
        await gate.open()

        let users = try await [first, second, third, fourth, fifth]

        XCTAssertEqual(service.createUserCallsCount, 1)
        XCTAssertEqual(Set(users.map(\.id)), [anonUid])
    }

    // MARK: - Failure & retry

    func testObtainUserFailureResetsGateSoNextCallRetries() async throws {
        service.error = MockError.stubbed

        do {
            _ = try await manager.obtainUser()
            XCTFail("Expected obtainUser to rethrow the creation error")
        } catch { }

        // Next demand retries with a NEW request.
        service.error = nil
        service.createUserResult = try makeUser(id: anonUid)

        let user = try await manager.obtainUser()

        XCTAssertEqual(user.id, anonUid)
        XCTAssertEqual(service.createUserCallsCount, 2)
    }

    func testConcurrentObtainUserFailureFailsAllWaitersWithOneRequest() async throws {
        service.error = MockError.stubbed
        let gate = TestGate()
        service.onCreateUser = { await gate.wait() }

        let entered = XCTestExpectation(description: "All callers entered obtainUser")
        entered.expectedFulfillmentCount = 3
        async let first: Qonversion.User? = try? obtainUser(manager, entered: entered)
        async let second: Qonversion.User? = try? obtainUser(manager, entered: entered)
        async let third: Qonversion.User? = try? obtainUser(manager, entered: entered)

        try await requireCheckpoint(gate.entered)
        try await requireCheckpoint(entered)
        await gate.open()

        let results = await [first, second, third]

        XCTAssertEqual(results.compactMap { $0 }.count, 0)
        XCTAssertEqual(service.createUserCallsCount, 1)
    }

    // MARK: - Migration from the previous SDK generation

    /// The whole upgrade path over a REAL UserService: the install adopts the
    /// legacy uid, the backend answers the create with `already_exists` (422),
    /// and the gate still completes with that existing user.
    func testObtainUserRecoversFromTheCreateConflictOfAMigratedInstall() async throws {
        let legacyUid = "QON_legacy_uid"
        let legacySuiteName = "qonversion.localstorage.main"
        let legacyDefaults = UserDefaults(suiteName: legacySuiteName)
        legacyDefaults?.removePersistentDomain(forName: legacySuiteName)
        defer { legacyDefaults?.removePersistentDomain(forName: legacySuiteName) }

        let migrationStorage = MockLocalStorage()
        migrationStorage.set(string: legacyUid, forKey: "com.qonversion.keys.storedUserID")
        let migrationConfig = InternalConfig(userId: "")
        let processor = MockRequestProcessor()
        let realService = UserService(requestProcessor: processor, localStorage: migrationStorage, internalConfig: migrationConfig)
        let migrationManager = UserManager(
            userService: realService,
            localStorage: migrationStorage,
            internalConfig: migrationConfig,
            userChangesNotifier: notifier,
            logger: LoggerWrapper()
        )

        XCTAssertEqual(migrationConfig.userId, legacyUid, "the legacy uid must be adopted before any request")

        let conflict = QonversionError(
            type: .unknown,
            message: "user already exists",
            error: nil,
            additionalInfo: [ErrorConstants.statusCodeKey.rawValue: 422],
            apiCode: "already_exists",
            apiType: "logical"
        )
        processor.results = [conflict, try makeUser(id: legacyUid)]

        let user = try await migrationManager.obtainUser()

        XCTAssertEqual(user.id, legacyUid)
        XCTAssertEqual(
            processor.processedRequests,
            [Request.createUser(body: ["id": legacyUid]), Request.getUser(id: legacyUid)]
        )
        XCTAssertEqual(migrationConfig.userId, legacyUid)

        // The recovered user is cached: a second demand costs no request.
        let cached = try await migrationManager.obtainUser()

        XCTAssertEqual(cached.id, legacyUid)
        XCTAssertEqual(processor.processedRequests.count, 2)
    }

    // MARK: - Identity

    func testIdentifyAfterCreationLinksIdentity() async throws {
        service.createUserResult = try makeUser(id: anonUid)
        _ = try await manager.obtainUser()

        let user = try await manager.identify("external_1")

        XCTAssertEqual(user.id, anonUid)
        XCTAssertEqual(service.identityCalls, ["external_1"])
        XCTAssertEqual(service.createIdentityCalls.count, 1)
        XCTAssertEqual(service.createIdentityCalls.first?.externalId, "external_1")
        XCTAssertEqual(service.createIdentityCalls.first?.userId, anonUid)
    }

    func testIdentifyNewAccountWithoutLogoutSwitchesAndPreservesInstallUid() async throws {
        service.createUserResult = try makeUser(id: anonUid)
        _ = try await manager.identify("X")
        service.createIdentityResultUid = identifiedUid
        service.userResult = try makeUser(id: identifiedUid)
        service.onCreateIdentity = { [service] in
            service?.createIdentityError = service?.createIdentityCalls.last?.userId != nil
                ? QonversionError(type: .identityCreationFailed, apiCode: "user_already_converted") : nil
        }

        let user = try await manager.identify("Y")

        XCTAssertEqual(user.id, identifiedUid)
        XCTAssertEqual(service.createIdentityCalls.map(\.externalId), ["X", "Y", "Y"])
        XCTAssertEqual(service.createIdentityCalls.map(\.userId), [anonUid, anonUid, nil])
        XCTAssertEqual(storage.string(forKey: identityStorageKey), "Y")
        XCTAssertEqual(observer.userDidChangeCallsCount, 1)
        await manager.logout()
        XCTAssertEqual(config.getUserId(), anonUid)
    }

    func testIdentifyNewAccountFromExistingProfileWithoutLogout() async throws {
        service.createUserResult = try makeUser(id: anonUid)
        service.identityLinkedUid = identifiedUid
        service.userResult = try makeUser(id: identifiedUid)
        _ = try await manager.identify("X")
        service.identityLinkedUid = nil
        service.createIdentityResultUid = ownerUid
        service.userResult = try makeUser(id: ownerUid)
        service.onCreateIdentity = { [service] in
            service?.createIdentityError = service?.createIdentityCalls.count == 1
                ? QonversionError(type: .identityCreationFailed, apiCode: "user_already_converted") : nil
        }

        let user = try await manager.identify("Y")

        XCTAssertEqual(user.id, ownerUid)
        XCTAssertEqual(service.createIdentityCalls.map(\.userId), [identifiedUid, nil])
        XCTAssertEqual(observer.userDidChangeCallsCount, 2)
        await manager.logout()
        XCTAssertEqual(config.getUserId(), anonUid)
    }

    func testIdentifyFailedSeparateProfileCreationKeepsActiveAccount() async throws {
        service.createUserResult = try makeUser(id: anonUid)
        _ = try await manager.identify("X")
        service.onCreateIdentity = { [service] in
            let code = service?.createIdentityCalls.count == 2 ? "user_already_converted" : "conflicting_purchases"
            service?.createIdentityError = QonversionError(type: .identityCreationFailed, apiCode: code)
        }

        do {
            _ = try await manager.identify("Y")
            XCTFail("Expected the separate profile request to fail")
        } catch let error as QonversionError {
            XCTAssertEqual(error.apiCode, "conflicting_purchases")
        }
        XCTAssertEqual(service.createIdentityCalls.map(\.userId), [anonUid, anonUid, nil])
        XCTAssertEqual(config.getUserId(), anonUid)
        XCTAssertEqual(storage.string(forKey: identityStorageKey), "X")
        XCTAssertEqual(observer.userDidChangeCallsCount, 0)
    }

    func testNewAccountAfterLogoutGetsSeparateProfileOnlyOnConvertedError() async throws {
        service.createUserResult = try makeUser(id: anonUid)
        _ = try await manager.identify("X")
        await manager.logout()
        service.userResult = try makeUser(id: identifiedUid)
        service.onCreateIdentity = { [service] in
            service?.createIdentityError = service?.createIdentityCalls.count == 2
                ? QonversionError(type: .identityCreationFailed, apiCode: "user_already_converted") : nil
        }
        service.createIdentityResultUid = identifiedUid
        let user = try await manager.identify("Y")
        XCTAssertEqual(user.id, identifiedUid)
        XCTAssertEqual(service.createIdentityCalls.map(\.userId), [anonUid, anonUid, nil])
        XCTAssertEqual(storage.string(forKey: identityStorageKey), "Y")
        await manager.logout()
        XCTAssertEqual(config.getUserId(), anonUid)
    }

    func testLogoutDuringSeparateProfileCreationCancelsSwitch() async throws {
        service.createUserResult = try makeUser(id: anonUid)
        _ = try await manager.identify("X")
        await manager.logout()
        let gate = TestGate()
        service.createIdentityResultUid = identifiedUid
        service.onCreateIdentity = { [service] in
            if service?.createIdentityCalls.count == 2 {
                service?.createIdentityError = QonversionError(type: .identityCreationFailed, apiCode: "user_already_converted")
            } else {
                service?.createIdentityError = nil
                await gate.wait()
            }
        }
        async let identifying = manager.identify("Y")
        try await requireCheckpoint(gate.entered)
        await manager.logout()
        await gate.open()
        let result = try? await identifying
        XCTAssertNil(result)
        XCTAssertEqual(config.getUserId(), anonUid)
        XCTAssertNil(storage.string(forKey: identityStorageKey))
    }

    func testConflictingPurchasesDoNotCreateSeparateProfile() async throws {
        service.createUserResult = try makeUser(id: anonUid)
        _ = try await manager.identify("X")
        await manager.logout()
        service.createIdentityError = QonversionError(type: .identityCreationFailed, apiCode: "conflicting_purchases")
        do {
            _ = try await manager.identify("Y")
            XCTFail("Expected conflict")
        } catch let error as QonversionError {
            XCTAssertEqual(error.apiCode, "conflicting_purchases")
        }
        XCTAssertEqual(service.createIdentityCalls.count, 2)
        XCTAssertEqual(config.getUserId(), anonUid)
    }

    func testIdentifySwitchesToExistingLinkedUser() async throws {
        service.createUserResult = try makeUser(id: anonUid)
        _ = try await manager.obtainUser()

        // The external id is already linked to another Qonversion user.
        service.identityLinkedUid = "QON_other_uid"
        service.userResult = try makeUser(id: "QON_other_uid")

        let user = try await manager.identify("external_1")

        XCTAssertEqual(user.id, "QON_other_uid")
        XCTAssertEqual(config.getUserId(), "QON_other_uid")
        // No createIdentity: the link already exists.
        XCTAssertEqual(service.createIdentityCalls.count, 0)
    }

    func testIdentifyBeforeCreationRunsAfterCreateAndBeforeWaiters() async throws {
        service.createUserResult = try makeUser(id: anonUid)
        let identityGate = TestGate()
        service.onCreateIdentity = { await identityGate.wait() }

        // Wait for creation to finish and the pending identity to reach the service.
        async let identified = manager.identify("external_1")
        try await requireCheckpoint(identityGate.entered)

        // A data-sender arrives while identity is still in flight.
        let entered = XCTestExpectation(description: "Waiter joined the pipeline")
        async let waiter = obtainUser(manager, entered: entered)
        try await requireCheckpoint(entered)
        await identityGate.open()
        _ = try await identified
        let user = try await waiter
        XCTAssertEqual(user.identityId, "external_1", "the waiter must see the completed identity")

        // Order: user created first, then identity, and only then waiters were released.
        XCTAssertEqual(service.callLog.first, "createUser")
        XCTAssertTrue(service.callLog.contains("createIdentity"))
        XCTAssertEqual(service.createUserCallsCount, 1)
    }

    func testPendingIdentityFailureFailsIdentifyButReleasesWaitersWithUser() async throws {
        service.createUserResult = try makeUser(id: anonUid)
        service.createIdentityError = MockError.stubbed

        let gate = TestGate()
        service.onCreateIdentity = { await gate.wait() }
        async let identified: Qonversion.User? = try? manager.identify("external_1")
        try await requireCheckpoint(gate.entered)

        // The data-sender still gets the created user even though identity failed.
        let entered = XCTestExpectation(description: "Waiter joined the pipeline")
        async let waiter = obtainUser(manager, entered: entered)
        try await requireCheckpoint(entered)
        await gate.open()

        let user = try await waiter
        let identifyResult = await identified

        XCTAssertNil(identifyResult, "identify must rethrow the identity error")
        XCTAssertEqual(user.id, anonUid)
    }

    // MARK: - Identity on the returned user

    func testIdentifyCarriesTheLinkedIdentityOnTheUserItReturns() async throws {
        // The uid does not move on a first identify: the link is created on the
        // user the SDK already has, whose record was fetched before it existed.
        service.createUserResult = try makeUser(id: anonUid)
        _ = try await manager.obtainUser()

        let user = try await manager.identify("external_1")

        XCTAssertEqual(user.identityId, "external_1")
    }

    func testTheLinkedIdentityIsServedToEveryLaterReader() async throws {
        service.createUserResult = try makeUser(id: anonUid)
        _ = try await manager.obtainUser()
        _ = try await manager.identify("external_1")

        let repeated = try await manager.identify("external_1")

        XCTAssertEqual(repeated.identityId, "external_1", "the local short-circuit must answer with the linked user")
        let persisted = try XCTUnwrap(try storage.object(forKey: userStorageKey, dataType: Qonversion.User.self))
        XCTAssertEqual(persisted.identityId, "external_1", "the next launch reads the identity from the persisted record")
    }

    // MARK: - Logout

    func testLogoutAfterAnIdentifyThatKeptTheUidTearsTheIdentityDown() async throws {
        // The most common shape of the very first identify: createIdentity
        // answers with the same uid, so nothing moves — but the user IS linked,
        // and logout is documented to undo exactly that.
        service.createUserResult = try makeUser(id: anonUid)
        _ = try await manager.obtainUser()
        _ = try await manager.identify("external_1")

        await manager.logout()

        XCTAssertEqual(config.userId, anonUid, "the uid never moved, so there is nothing to restore")
        XCTAssertNil(storage.string(forKey: identityStorageKey))
        XCTAssertEqual(observer.userDidChangeCallsCount, 1, "the identified session's caches belong to the user who logged out")
        let persisted = try XCTUnwrap(try storage.object(forKey: userStorageKey, dataType: Qonversion.User.self))
        XCTAssertNil(persisted.identityId, "the host was told the user is anonymous again")
    }

    func testLogoutWithoutAnyIdentityLeavesTheCachesAlone() async throws {
        // The counterpart of the test above: notifying here would wipe the
        // caches of a user who was never identified in the first place.
        service.createUserResult = try makeUser(id: anonUid)
        _ = try await manager.obtainUser()

        await manager.logout()

        XCTAssertEqual(observer.userDidChangeCallsCount, 0)
        XCTAssertNotNil(try storage.object(forKey: userStorageKey, dataType: Qonversion.User.self))
    }

    func testExplicitIdentifySupersedesAnInterruptedLegacyAdoption() async throws {
        config.pendingLegacyAccount = (anonUid, anonUid, nil)
        service.createUserResult = try makeUser(id: anonUid)
        _ = try await manager.obtainUser()
        _ = try await manager.identify("new-account")
        XCTAssertTrue(storage.bool(forKey: LegacyDefaults.migrationCompleteKey))
        XCTAssertEqual(storage.string(forKey: identityStorageKey), "new-account")
        XCTAssertEqual(storage.string(forKey: UserServiceStorageKeys.userIdKey.rawValue), anonUid)
    }

    func testLogoutSupersedesAnInterruptedLegacyAdoption() async {
        storage.removeObject(forKey: UserServiceStorageKeys.originalUserIdKey.rawValue)
        config.pendingLegacyAccount = (identifiedUid, anonUid, "prior")
        config.userId = identifiedUid
        storage.set(string: identifiedUid, forKey: LegacyDefaults.userIdKey)
        storage.set(string: "prior", forKey: "com.qonversion.keys.identityUserID")
        await manager.logout()
        XCTAssertEqual(config.userId, anonUid)
        XCTAssertTrue(storage.bool(forKey: LegacyDefaults.migrationCompleteKey))
        let next = InternalConfig(userId: "")
        _ = UserService(requestProcessor: MockRequestProcessor(), localStorage: storage, internalConfig: next, legacyDefaults: nil)
        XCTAssertEqual(next.userId, anonUid)
        XCTAssertNil(storage.string(forKey: identityStorageKey))
    }

    func testLogoutReturnsToTheOriginalAnonymousUser() async throws {
        // Production semantics: the original anonymous user owns the
        // pre-identify purchases — logout must come back to it, not mint
        // a fresh uid that orphans them.
        service.createUserResult = try makeUser(id: anonUid)
        _ = try await manager.obtainUser()
        service.identityLinkedUid = "QON_other_uid"
        service.userResult = try makeUser(id: "QON_other_uid")
        _ = try await manager.identify("external_1")
        XCTAssertEqual(config.userId, "QON_other_uid")

        await manager.logout()

        XCTAssertEqual(config.userId, anonUid, "logout returns to the install's original anonymous uid")

        // Next demand recreates/upserts the original backend user.
        service.createUserResult = try makeUser(id: anonUid)
        let user = try await manager.obtainUser()
        XCTAssertEqual(user.id, anonUid)
    }

    func testLogoutOnTheOriginalAnonymousUserIsANoOp() async throws {
        service.createUserResult = try makeUser(id: anonUid)
        _ = try await manager.obtainUser()

        await manager.logout()

        XCTAssertEqual(config.userId, anonUid)
        XCTAssertEqual(observer.userDidChangeCallsCount, 0, "nothing changed — caches must survive")
    }

    func testIdentifyAfterLogoutRunsTheFullFlowAgain() async throws {
        service.createUserResult = try makeUser(id: anonUid)
        _ = try await manager.obtainUser()
        service.identityLinkedUid = "QON_other_uid"
        service.userResult = try makeUser(id: "QON_other_uid")
        _ = try await manager.identify("external_1")
        let identityCallsAfterFirst: Int = service.identityCalls.count

        await manager.logout()
        service.createUserResult = try makeUser(id: anonUid)
        _ = try await manager.identify("external_1")

        XCTAssertGreaterThan(service.identityCalls.count, identityCallsAfterFirst,
                             "logout cleared the link — the next identify must hit the backend, not the local short-circuit")
    }

    func testLogoutCancelsIdentifyQueuedBehindAnotherIdentity() async throws {
        service.createUserResult = try makeUser(id: anonUid)
        _ = try await manager.obtainUser()
        let gate = TestGate()
        service.onIdentity = { await gate.wait() }
        service.identityLinkedUid = identifiedUid
        service.userResult = try makeUser(id: identifiedUid)
        async let first = manager.identify("external_1")
        try await requireCheckpoint(gate.entered)
        let entered = XCTestExpectation(description: "Second identify queued behind the first")
        async let queued = identify(manager, "external_2", entered: entered)
        try await requireCheckpoint(entered)

        await manager.logout()
        await gate.open()
        _ = try? await first
        do {
            _ = try await queued
            XCTFail("An identify queued before logout must not restart afterwards")
        } catch let error as QonversionError {
            XCTAssertEqual(error.type, .canceled)
        }
        XCTAssertEqual(service.identityCalls, ["external_1"])
        XCTAssertEqual(config.userId, anonUid)
        XCTAssertNil(storage.string(forKey: identityStorageKey))
    }

    func testLogoutDuringTheVeryFirstIdentifyPreventsLateIdentification() async throws {
        // The uid has not moved yet (first identify in flight) — logout must
        // still cancel it; the stale continuation must not identify the user
        // after logout returned.
        service.createUserResult = try makeUser(id: anonUid)
        _ = try await manager.obtainUser()
        let gate = TestGate()
        service.onIdentity = { await gate.wait() }
        service.identityLinkedUid = "QON_other_uid"
        service.userResult = try makeUser(id: "QON_other_uid")

        async let raced = manager.identify("external_1")
        try await requireCheckpoint(gate.entered)
        await manager.logout()
        await gate.open()

        let result = try? await raced
        XCTAssertNil(result, "the identify the host logged out from must not settle successfully")
        XCTAssertEqual(config.userId, anonUid)
        XCTAssertNil(storage.string(forKey: "qonversion.keys.identityExternalId"))
    }

    func testLogoutCancelsAnInFlightIdentify() async throws {
        service.createUserResult = try makeUser(id: anonUid)
        _ = try await manager.obtainUser()
        service.identityLinkedUid = "QON_other_uid"
        service.userResult = try makeUser(id: "QON_other_uid")
        _ = try await manager.identify("external_1")

        // A second identify hangs on the identity request; logout lands mid-flight.
        let gate = TestGate()
        service.onIdentity = { await gate.wait() }
        service.identityLinkedUid = "QON_third_uid"
        async let racedIdentify = manager.identify("external_2")
        try await requireCheckpoint(gate.entered)

        await manager.logout()
        await gate.open()

        let raced = try? await racedIdentify
        XCTAssertNil(raced, "the identify the host logged out from must not settle successfully")
        XCTAssertEqual(config.userId, anonUid, "the logged-out state must not be re-identified by the stale continuation")
    }

    // MARK: - identity coherence

    func testAFailingUserFetchAfterTheSwitchStillPersistsTheIdentity() async throws {
        // The uid moved and was persisted; leaving the identity behind would
        // make the next launch believe the new uid is anonymous.
        service.createUserResult = try makeUser(id: anonUid)
        _ = try await manager.obtainUser()
        service.identityLinkedUid = "QON_other_uid"
        service.error = MockError.stubbed                                       // the user fetch fails

        do {
            _ = try await manager.identify("external_1")
            XCTFail("Expected the failing user fetch to surface")
        } catch { }

        XCTAssertEqual(storage.string(forKey: UserServiceStorageKeys.userIdKey.rawValue), "QON_other_uid")
        XCTAssertEqual(storage.string(forKey: "qonversion.keys.identityExternalId"), "external_1",
                       "the uid and the identity that caused the switch must be persisted together")
    }

    func testAUidSwitchWithoutAnIdentityClearsTheStoredIdentity() async throws {
        // The switch was not caused by an external id, so the user it lands on
        // is not linked to the one the previous user carried.
        service.createUserResult = try makeUser(id: anonUid)
        _ = try await manager.obtainUser()
        _ = try await manager.identify("external_1")
        service.userResult = try makeUser(id: ownerUid)

        try await manager.switchToUser(with: ownerUid, from: manager.identitySnapshot)

        XCTAssertNil(storage.string(forKey: identityStorageKey),
                     "the previous user's identity must not survive a switch that did not carry one")
    }

    func testARestoreOwnerSwitchLetsTheNextIdentifyWithTheSameIdRelink() async throws {
        // Restore hands the SDK the transactions' owner: the uid moves without
        // an external id. A stale identity left behind would make the host's
        // next identify with that very id a silent no-op on the new user.
        service.createUserResult = try makeUser(id: anonUid)
        _ = try await manager.obtainUser()
        _ = try await manager.identify("external_1")
        service.userResult = try makeUser(id: ownerUid)
        try await manager.switchToUser(with: ownerUid, from: manager.identitySnapshot)

        _ = try await manager.identify("external_1")

        XCTAssertEqual(service.identityCalls.count, 2, "the identify must reach the backend, not answer from the previous user's identity")
        XCTAssertEqual(service.createIdentityCalls.last?.userId, ownerUid, "the external id must be linked to the user the switch landed on")
        XCTAssertEqual(storage.string(forKey: identityStorageKey), "external_1")
    }

    func testReturningToTheOriginalOwnerDoesNotReviveAnOldRestoreSession() async throws {
        service.createUserResult = try makeUser(id: anonUid)
        _ = try await manager.obtainUser()
        let original = await manager.identitySnapshot
        service.userResult = try makeUser(id: ownerUid)
        try await manager.switchToUser(with: ownerUid, from: original)
        service.userResult = try makeUser(id: anonUid)
        try await manager.switchToUser(with: anonUid, from: manager.identitySnapshot)

        do {
            try await manager.switchToUser(with: ownerUid, from: original)
            XCTFail("Returning to the initial UID must not make an old report current")
        } catch let error as QonversionError {
            XCTAssertEqual(error.type, .canceled)
        }
        XCTAssertEqual(config.userId, anonUid)
    }

    func testRestoreOwnerCannotReplaceAnIdentityLinkedWhileItsReportWasInFlight() async throws {
        service.createUserResult = try makeUser(id: anonUid)
        _ = try await manager.obtainUser()
        let reportedUnder = await manager.identitySnapshot
        _ = try await manager.identify("host-account")

        do {
            try await manager.switchToUser(with: ownerUid, from: reportedUnder)
            XCTFail("The owner was resolved for a session that the host has since identified")
        } catch let error as QonversionError {
            XCTAssertEqual(error.type, .canceled)
        }
        XCTAssertEqual(config.userId, anonUid)
        XCTAssertEqual(storage.string(forKey: identityStorageKey), "host-account")
    }

    func testIdentityLinkedDuringOwnerSwitchHandoffKeepsTheHostAccount() async throws {
        service.createUserResult = try makeUser(id: anonUid)
        _ = try await manager.obtainUser()
        let reportedUnder = await manager.identitySnapshot
        let gate = TestGate()
        let handoff = SuspendingUserChangeObserver(gate: gate)
        notifier.add(observer: handoff)
        defer { withExtendedLifetime(handoff) {} }

        async let ownerSwitch: Void = manager.switchToUser(with: ownerUid, from: reportedUnder)
        try await requireCheckpoint(gate.entered)
        _ = try await manager.identify("host-account")
        await gate.open()

        do {
            try await ownerSwitch
            XCTFail("An older owner switch must not undo the host's identify")
        } catch let error as QonversionError {
            XCTAssertEqual(error.type, .canceled)
        }
        XCTAssertEqual(config.userId, anonUid)
        XCTAssertEqual(storage.string(forKey: identityStorageKey), "host-account")
    }

    func testOwnerSnapshotTakenDuringLogoutCannotSwitchTheUser() async throws {
        service.createUserResult = try makeUser(id: anonUid)
        _ = try await manager.obtainUser()
        _ = try await manager.identify("host-account")
        let gate = TestGate()
        let handoff = FirstHandoffObserver(gate: gate)
        notifier.add(observer: handoff)
        defer { withExtendedLifetime(handoff) {} }
        async let logout: Void = manager.logout()
        try await requireCheckpoint(gate.entered)
        let snapshot = await manager.identitySnapshot
        service.userResult = try makeUser(id: ownerUid)
        do {
            try await manager.switchToUser(with: ownerUid, from: snapshot)
            XCTFail("A restore switched the UID during logout")
        } catch let error as QonversionError {
            XCTAssertEqual(error.type, .canceled)
        }
        await gate.open()
        await logout
        do {
            try await manager.switchToUser(with: ownerUid, from: snapshot)
            XCTFail("A restore acquired during logout remained valid")
        } catch let error as QonversionError {
            XCTAssertEqual(error.type, .canceled)
        }
        XCTAssertEqual(config.userId, anonUid)
    }

    func testRestoreCapturedDuringSameUIDIdentifyCannotReplaceCommittedIdentity() async throws {
        service.createUserResult = try makeUser(id: anonUid)
        _ = try await manager.obtainUser()
        let gate = TestGate()
        service.onCreateIdentity = { await gate.wait() }
        async let identity = manager.identify("host-account")
        try await requireCheckpoint(gate.entered)
        let snapshot = await manager.identitySnapshot
        await gate.open()
        _ = try await identity
        service.userResult = try makeUser(id: ownerUid)
        do {
            try await manager.switchToUser(with: ownerUid, from: snapshot)
            XCTFail("The host identity committed after this restore started")
        } catch let error as QonversionError {
            XCTAssertEqual(error.type, .canceled)
        }
        XCTAssertEqual(storage.string(forKey: identityStorageKey), "host-account")
    }

    func testOwnerSwitchFailureCarriesOnlyItsOwnCommittedSnapshot() async throws {
        service.userError = MockError.stubbed
        do {
            try await manager.switchToUser(with: ownerUid, from: manager.identitySnapshot)
            XCTFail("The owner's user fetch failed")
        } catch let error as OwnerSwitchCommittedError {
            let current = await manager.identitySnapshot
            XCTAssertEqual(error.session, current)
            XCTAssertEqual(current.userId, ownerUid)
        }
    }

    func testOwnerFetchFinishingAfterIdentifyPreservesTheNewIdentityRecord() async throws {
        service.createUserResult = try makeUser(id: anonUid)
        _ = try await manager.obtainUser()
        let reportedUnder = await manager.identitySnapshot
        let gate = TestGate()
        service.userResult = try makeUser(id: ownerUid)
        service.onUser = { await gate.wait() }

        async let ownerSwitch: Void = manager.switchToUser(with: ownerUid, from: reportedUnder)
        try await requireCheckpoint(gate.entered)
        service.createUserResult = try makeUser(id: ownerUid)
        let identified = try await manager.identify("host-account")
        XCTAssertEqual(identified.identityId, "host-account")
        await gate.open()

        do {
            try await ownerSwitch
            XCTFail("The older user response must not overwrite the new identity")
        } catch let error as QonversionError {
            XCTAssertEqual(error.type, .canceled)
        }
        let persisted = try storage.object(forKey: userStorageKey, dataType: Qonversion.User.self)
        XCTAssertEqual(persisted?.identityId, "host-account")
    }

    func testUserInfoRacingLogoutDoesNotAnswerWithThePreviousIdentitysUser() async throws {
        // The fetch was built for the identified uid; a logout landing while it
        // is in flight makes its answer belong to a session that is over — and
        // persisting it would file that user under the restored uid's storage.
        service.createUserResult = try makeUser(id: anonUid)
        _ = try await manager.obtainUser()
        service.identityLinkedUid = identifiedUid
        service.userResult = try makeUser(id: identifiedUid)
        _ = try await manager.identify("external_1")
        let gate = TestGate()
        service.onUser = { await gate.wait() }

        async let raced: Qonversion.User = manager.userInfo()
        try await requireCheckpoint(gate.entered)
        await manager.logout()
        await gate.open()

        do {
            _ = try await raced
            XCTFail("Expected the abandoned fetch to fail")
        } catch let error as QonversionError {
            XCTAssertEqual(error.type, .canceled)
        } catch {
            XCTFail("A raw \(type(of: error)) must never reach the host")
        }

        XCTAssertEqual(config.userId, anonUid)
        let persisted: Qonversion.User? = try? storage.object(forKey: userStorageKey, dataType: Qonversion.User.self)
        XCTAssertNil(persisted, "the previous identity's user must not be persisted under the new uid")
    }

    func testAnIdentityResumingAfterLogoutIsNotWrittenForTheRestoredUser() async throws {
        // logout bumps the generation BEFORE the uid reverts, so an identify
        // starting inside that window captures the already-bumped generation:
        // the generation alone no longer proves the identity still applies.
        service.createUserResult = try makeUser(id: anonUid)
        _ = try await manager.obtainUser()
        service.identityLinkedUid = identifiedUid
        service.userResult = try makeUser(id: identifiedUid)
        _ = try await manager.identify("external_1")

        let willChangeGate = TestGate()
        let willChangeObserver = SuspendingUserChangeObserver(gate: willChangeGate)
        notifier.add(observer: willChangeObserver)
        defer { withExtendedLifetime(willChangeObserver) {} }
        let identityGate = TestGate()

        async let loggedOut: Void = manager.logout()
        try await requireCheckpoint(willChangeGate.entered)
        service.onIdentity = { await identityGate.wait() }

        async let raced: Qonversion.User = manager.identify("external_2")
        try await requireCheckpoint(identityGate.entered)
        await willChangeGate.open()
        await loggedOut
        XCTAssertEqual(config.userId, anonUid)
        await identityGate.open()

        do {
            _ = try await raced
            XCTFail("Expected the abandoned identify to fail")
        } catch let error as QonversionError {
            XCTAssertEqual(error.type, .canceled)
        } catch {
            XCTFail("A raw \(type(of: error)) must never reach the host")
        }

        XCTAssertNil(storage.string(forKey: identityStorageKey),
                     "the logged out session's identity must not land on the restored user")
    }

    func testIdentifyFailurePropagatesToTheCaller() async throws {
        // The public path must always tell the caller the outcome — no branch
        // may answer with a user while the linking failed.
        service.createUserResult = try makeUser(id: anonUid)
        _ = try await manager.obtainUser()
        service.createIdentityError = MockError.stubbed

        do {
            _ = try await manager.identify("external_1")
            XCTFail("Expected identify to throw")
        } catch {
            XCTAssertEqual(error as? MockError, .stubbed)
        }
    }

    func testLogoutDuringTheUserFetchOfASwitchDoesNotCacheTheUser() async throws {
        // The switch is in flight when the host logs out: caching its user
        // would resurrect the session that was just ended.
        service.createUserResult = try makeUser(id: anonUid)
        _ = try await manager.obtainUser()
        service.identityLinkedUid = "QON_other_uid"
        service.userResult = try makeUser(id: "QON_other_uid")
        let gate = TestGate()
        service.onUser = { await gate.wait() }

        async let raced: Qonversion.User = manager.identify("external_1")
        try await requireCheckpoint(gate.entered)
        await manager.logout()
        await gate.open()
        _ = try? await raced

        XCTAssertEqual(config.userId, anonUid)
        XCTAssertNil(try storage.object(forKey: userStorageKey, dataType: Qonversion.User.self))
    }

    // MARK: - user stability gate

    func testAwaitUserStabilityRethrowsTheIdentifyFailure() async throws {
        // Production fails the queued remote config completions with the
        // identify error instead of answering for the previous user.
        service.createUserResult = try makeUser(id: anonUid)
        _ = try await manager.obtainUser()
        let gate = TestGate()
        service.onIdentity = { await gate.wait() }
        service.identityError = MockError.stubbed

        async let failing: Qonversion.User = manager.identify("external_1")
        try await requireCheckpoint(gate.entered)
        let entered = XCTestExpectation(description: "Waiting for identify to settle")
        async let stability: Void = awaitStability(manager, entered: entered)
        try await requireCheckpoint(entered)
        await gate.open()
        _ = try? await failing

        do {
            try await stability
            XCTFail("Expected the identify failure to reach the stability gate")
        } catch {
            XCTAssertEqual(error as? MockError, .stubbed)
        }
    }

    func testACanceledIdentifyLeavesTheStabilityGateSilent() async throws {
        // A task canceled while suspended in URLSession reports
        // URLError(.cancelled), wrapped by the failing layer. That is a
        // teardown, not an identify failure the remote config caller must see.
        service.createUserResult = try makeUser(id: anonUid)
        _ = try await manager.obtainUser()
        let gate = TestGate()
        service.onIdentity = { await gate.wait() }
        service.identityError = QonversionError(type: .identityLoadingFailed, message: nil, error: URLError(.cancelled))

        async let raced: Qonversion.User = manager.identify("external_1")
        try await requireCheckpoint(gate.entered)
        let entered = XCTestExpectation(description: "Waiting for identify to settle")
        async let stability: Void = awaitStability(manager, entered: entered)
        try await requireCheckpoint(entered)
        await gate.open()
        _ = try? await raced

        do {
            try await stability
        } catch {
            XCTFail("A canceled identify is a teardown, not a failure: \(error)")
        }
    }

    // MARK: - identify single-flight

    func testConcurrentIdentifyWithSameIdSharesOneRequest() async throws {
        service.createUserResult = try makeUser(id: anonUid)
        _ = try await manager.obtainUser()

        let gate = TestGate()
        service.onCreateIdentity = { await gate.wait() }

        async let first = manager.identify("external_1")
        try await requireCheckpoint(gate.entered)
        let entered = XCTestExpectation(description: "Same-id identify joined")
        async let second = identify(manager, "external_1", entered: entered)
        try await requireCheckpoint(entered)
        await gate.open()

        _ = try await [first, second]

        XCTAssertEqual(service.createIdentityCalls.count, 1, "the same external id must join the in-flight identify")
    }

    func testConcurrentIdentifyWithDifferentIdsRunSequentially() async throws {
        service.createUserResult = try makeUser(id: anonUid)
        _ = try await manager.obtainUser()

        let gate = TestGate()
        service.onCreateIdentity = { await gate.wait() }

        async let first = manager.identify("external_1")
        try await requireCheckpoint(gate.entered)
        let entered = XCTestExpectation(description: "Second identify entered")
        async let second = identify(manager, "external_2", entered: entered)

        // The second identify must wait for the first one to settle.
        try await requireCheckpoint(entered)
        XCTAssertEqual(service.createIdentityCalls.count, 1)

        await gate.open()
        _ = try await [first, second]

        XCTAssertEqual(service.createIdentityCalls.map(\.externalId), ["external_1", "external_2"])
    }

    // MARK: - User change notifications

    func testLogoutNotifiesUserChangeObservers() async throws {
        service.createUserResult = try makeUser(id: anonUid)
        _ = try await manager.obtainUser()
        service.identityLinkedUid = "QON_other_uid"
        service.userResult = try makeUser(id: "QON_other_uid")
        _ = try await manager.identify("external_1")
        let notificationsAfterSwitch: Int = observer.userDidChangeCallsCount

        await manager.logout()

        XCTAssertEqual(observer.userDidChangeCallsCount, notificationsAfterSwitch + 1)
    }

    func testRepeatedIdentifyWithTheSameIdAnswersLocally() async throws {
        service.createUserResult = try makeUser(id: anonUid)
        _ = try await manager.obtainUser()
        _ = try await manager.identify("external_1")
        let identityCallsAfterFirst: Int = service.identityCalls.count
        let createIdentityCallsAfterFirst: Int = service.createIdentityCalls.count

        let user = try await manager.identify("external_1")

        XCTAssertEqual(user.id, config.userId)
        XCTAssertEqual(service.identityCalls.count, identityCallsAfterFirst, "an identify on every launch must not cost extra requests")
        XCTAssertEqual(service.createIdentityCalls.count, createIdentityCallsAfterFirst)
    }

    func testIdentifySwitchToLinkedUserNotifiesUserChangeObservers() async throws {
        service.createUserResult = try makeUser(id: anonUid)
        _ = try await manager.obtainUser()

        service.identityLinkedUid = "QON_other_uid"
        service.userResult = try makeUser(id: "QON_other_uid")

        _ = try await manager.identify("external_1")

        XCTAssertEqual(observer.userDidChangeCallsCount, 1)
    }

    func testIdentitySwitchNotifiesEvenWhenNewUserFetchFails() async throws {
        service.createUserResult = try makeUser(id: anonUid)
        _ = try await manager.obtainUser()

        // The uid switches, but fetching the new user fails: the old user's
        // caches must still be invalidated — they belong to the previous uid.
        service.identityLinkedUid = "QON_other_uid"
        service.userResult = nil

        _ = try? await manager.identify("external_1")

        XCTAssertEqual(config.getUserId(), "QON_other_uid")
        XCTAssertEqual(observer.userDidChangeCallsCount, 1)
    }

    func testIdentifyKeepingSameUserDoesNotNotifyUserChangeObservers() async throws {
        service.createUserResult = try makeUser(id: anonUid)
        _ = try await manager.obtainUser()

        _ = try await manager.identify("external_1")

        XCTAssertEqual(observer.userDidChangeCallsCount, 0)
    }

    // MARK: - Same-uid identity change (remote config refresh, 6.x DEV-1236 parity)

    func testIdentifyKeepingSameUserNotifiesAnIdentityChange() async throws {
        service.createUserResult = try makeUser(id: anonUid)
        _ = try await manager.obtainUser()

        _ = try await manager.identify("external_1")

        XCTAssertEqual(observer.userIdentityDidChangeCallsCount, 1)
        XCTAssertEqual(observer.userDidChangeCallsCount, 0)
    }

    func testFirstIdentifyBeforeCreationKeepingTheUidNotifiesAnIdentityChange() async throws {
        service.createUserResult = try makeUser(id: anonUid)

        _ = try await manager.identify("external_1")

        XCTAssertEqual(observer.userIdentityDidChangeCallsCount, 1)
    }

    func testIdentifySwitchingToAnotherUserNotifiesAUserChangeOnly() async throws {
        service.createUserResult = try makeUser(id: anonUid)
        _ = try await manager.obtainUser()
        service.identityLinkedUid = "QON_other_uid"
        service.userResult = try makeUser(id: "QON_other_uid")

        _ = try await manager.identify("external_1")

        XCTAssertEqual(observer.userDidChangeCallsCount, 1)
        XCTAssertEqual(observer.userIdentityDidChangeCallsCount, 0)
    }

    func testAFailedIdentifyDoesNotNotifyAnIdentityChange() async throws {
        service.createUserResult = try makeUser(id: anonUid)
        _ = try await manager.obtainUser()
        service.createIdentityError = MockError.stubbed

        _ = try? await manager.identify("external_1")

        XCTAssertEqual(observer.userIdentityDidChangeCallsCount, 0)
    }

    func testRepeatedIdentifyWithTheSameIdAnsweredLocallyDoesNotNotifyAgain() async throws {
        service.createUserResult = try makeUser(id: anonUid)
        _ = try await manager.obtainUser()
        _ = try await manager.identify("external_1")

        _ = try await manager.identify("external_1")

        XCTAssertEqual(observer.userIdentityDidChangeCallsCount, 1)
    }

    func testPurchaseWaitsForAnExistingAccountSwitch() async throws {
        try await assertPurchaseWaitsForIdentity(queued: false)
    }

    func testPurchaseWaitsForIdentityQueuedBehindAnEarlierLink() async throws {
        try await assertPurchaseWaitsForIdentity(queued: true)
    }

    private func assertPurchaseWaitsForIdentity(queued: Bool) async throws {
        service.createUserResult = try makeUser(id: anonUid)
        let userManager = try XCTUnwrap(manager)
        _ = try await userManager.obtainUser()
        let gate = TestGate()
        let next = TestGate("second identity")
        service.onIdentity = { [weak service] in
            if service?.identityCalls.last == "first" {
                await gate.wait()
            } else {
                await next.wait()
            }
        }
        service.identityLinkedUid = queued ? anonUid : identifiedUid
        service.userResult = try makeUser(id: identifiedUid)

        let entered = XCTestExpectation(description: "Purchase entered the identity stability gate")
        let users = MockUserManager()
        users.onAwaitUserStability = { try await awaitStability(userManager, entered: entered) }
        users.onObtainUser = { try await userManager.obtainUser() }
        users.identityUserId = { [config = self.config!] in config.userId }
        let store = MockStoreKitFacade()
        let payment = MockPurchasesService()
        config.launchMode = .subscriptionManagement
        store.purchaseResult = Qonversion.Transaction(id: "tx", productId: "com.app.pro", purchaseDate: Date(), jws: "signed")
        let purchases = PurchasesManager(
            purchasesService: payment, storeKitFacade: store, userManager: users,
            entitlementsManager: MockEntitlementsManager(), userIdProvider: config, launchModeProvider: config,
            purchaseAssociationsStorage: PurchaseAssociationsStorage(localStorage: storage),
            localStorage: storage, reportsGate: TransactionReportsGate(), logger: LoggerWrapper()
        )
        async let link = userManager.identify("first")
        try await requireCheckpoint(gate.entered)
        let secondEntered = XCTestExpectation(description: "Another identify entered")
        let second: Task<Qonversion.User, Error>? = queued ? Task {
            try await identify(userManager, "second", entered: secondEntered)
        } : nil
        if queued { try await requireCheckpoint(secondEntered) }
        async let purchase = purchases.purchase(Qonversion.Product(qonversionId: "pro", storeId: "com.app.pro"))
        try await requireCheckpoint(entered)
        XCTAssertTrue(payment.sentTransactions.isEmpty)
        await gate.open()
        if queued {
            try await requireCheckpoint(next.entered)
            XCTAssertTrue(payment.sentTransactions.isEmpty)
            service.identityLinkedUid = identifiedUid
            await next.open()
            _ = try await second?.value
        }
        _ = try await link
        _ = try await purchase

        XCTAssertEqual(config.userId, identifiedUid)
        XCTAssertEqual(payment.sentTransactions.first?.userId, identifiedUid)
    }

    /// The bug surface: a remoteConfig call parked on the stability gate while
    /// a same-uid identify runs must be answered with a fresh evaluation, not
    /// the pre-identify cache.
    func testARemoteConfigCallParkedDuringASameUidIdentifyGetsAFreshEvaluation() async throws {
        service.createUserResult = try makeUser(id: anonUid)
        let userManager = try XCTUnwrap(manager)
        _ = try await userManager.obtainUser()

        let configUserManager = MockUserManager()
        configUserManager.onObtainUser = { try await userManager.obtainUser() }
        let remoteConfigService = MockRemoteConfigService()
        let remoteConfigManager = RemoteConfigManager(
            remoteConfigService: remoteConfigService,
            userManager: configUserManager,
            userPropertiesManager: MockUserPropertiesManager(),
            fallbackService: MockFallbackService(),
            logger: LoggerWrapper()
        )
        notifier.add(observer: remoteConfigManager)

        remoteConfigService.remoteConfigResult = makeRemoteConfig(identifier: "pre-identify")
        let before: Qonversion.RemoteConfig = try await remoteConfigManager.loadRemoteConfig(contextKey: "main")
        XCTAssertEqual(before.source?.identifier, "pre-identify")

        let identityGate = TestGate()
        service.onCreateIdentity = { await identityGate.wait() }
        async let identified: Qonversion.User = manager.identify("external_1")
        try await requireCheckpoint(identityGate.entered)

        let entered = XCTestExpectation(description: "Remote config entered the stability gate")
        configUserManager.onAwaitUserStability = {
            try await awaitStability(userManager, entered: entered)
        }
        remoteConfigService.remoteConfigResult = makeRemoteConfig(identifier: "post-identify")
        async let parked: Qonversion.RemoteConfig = remoteConfigManager.loadRemoteConfig(contextKey: "main")
        try await requireCheckpoint(entered)
        await identityGate.open()

        let user: Qonversion.User = try await identified
        let after: Qonversion.RemoteConfig = try await parked

        XCTAssertEqual(user.id, anonUid, "the uid did not move")
        XCTAssertEqual(after.source?.identifier, "post-identify")
        XCTAssertEqual(remoteConfigService.loadRemoteConfigContextKeys.count, 2)
    }

    private func makeRemoteConfig(identifier: String) -> Qonversion.RemoteConfig {
        let source = Qonversion.RemoteConfig.Source(
            identifier: identifier,
            name: "source-name",
            type: .remoteConfiguration,
            assignmentType: .auto,
            contextKey: "main"
        )
        return Qonversion.RemoteConfig(payload: ["flag": "on"], experiment: nil, source: source)
    }

    // MARK: - User info

    func testUserInfoFinishingAfterSameUidIdentifyPreservesLinkedUser() async throws {
        try await checkDelayedUserInfoAfterIdentify(version: nil)
    }

    func testUserInfoFinishingAfterSameUidIdentifyKeepsTheStoreVersion() async throws {
        try await checkDelayedUserInfoAfterIdentify(version: "1.0.3")
    }

    private func checkDelayedUserInfoAfterIdentify(version: String?) async throws {
        appTransactionReader.originalAppVersionResult = version
        service.createUserResult = try makeUser(id: anonUid)
        _ = try await manager.obtainUser()
        let gate = TestGate()
        service.userResult = try makeUser(id: anonUid)
        service.onUser = { await gate.wait() }

        async let pending = manager.userInfo()
        try await requireCheckpoint(gate.entered)
        let linked = try await manager.identify("external_1")
        XCTAssertEqual(linked.id, anonUid)
        XCTAssertEqual(linked.identityId, "external_1")
        await gate.open()

        let result = try await pending
        let persisted = try storage.object(forKey: userStorageKey, dataType: Qonversion.User.self)
        let repeated = try await manager.identify("external_1")
        XCTAssertEqual(result.identityId, "external_1")
        XCTAssertEqual(result.originalAppVersion, version)
        XCTAssertEqual(persisted?.identityId, "external_1")
        XCTAssertEqual(persisted?.originalAppVersion, version)
        XCTAssertEqual(repeated.identityId, "external_1")
        XCTAssertEqual(service.userCallsCount, 1)
    }

    func testUserInfoFetchesUserAfterGate() async throws {
        service.createUserResult = try makeUser(id: anonUid)
        service.userResult = try makeUser(id: anonUid)

        let user = try await manager.userInfo()

        XCTAssertEqual(user.id, anonUid)
        XCTAssertEqual(service.createUserCallsCount, 1, "userInfo must pass the creation gate first")
        XCTAssertEqual(service.userCallsCount, 1)
    }

    func testUserInfoAnswersFromTheCacheWhenTheFetchFails() async throws {
        // The ObjC SDK always had an answer here — the user record is
        // persisted locally. Throwing on a network hiccup makes a call that
        // needs no network at all fail.
        service.createUserResult = try makeUser(id: anonUid)
        service.userResult = try makeUser(id: anonUid)
        _ = try await manager.userInfo()
        service.userError = QonversionError(type: .internal)

        let user = try await manager.userInfo()

        XCTAssertEqual(user.id, anonUid, "the persisted user answers offline")
    }

    // MARK: - originalAppVersion

    func testUserInfoStampsTheOriginalAppVersionFromTheStore() async throws {
        // The backend never serves this field — the SDK resolves it on the
        // device and stamps it onto the user it hands back.
        appTransactionReader.originalAppVersionResult = "1.0.3"
        service.createUserResult = try makeUser(id: anonUid)
        service.userResult = try makeUser(id: anonUid)

        let user = try await manager.userInfo()

        XCTAssertEqual(user.originalAppVersion, "1.0.3")
    }

    func testUserInfoLeavesTheOriginalAppVersionNilWhenTheStoreCannotAnswer() async throws {
        appTransactionReader.originalAppVersionResult = nil
        service.createUserResult = try makeUser(id: anonUid)
        service.userResult = try makeUser(id: anonUid)

        let user = try await manager.userInfo()

        XCTAssertNil(user.originalAppVersion)
    }

    func testUserInfoStampsThePersistedUserWhenTheFetchFails() async throws {
        appTransactionReader.originalAppVersionResult = "1.0.3"
        service.createUserResult = try makeUser(id: anonUid)
        service.userResult = try makeUser(id: anonUid)
        _ = try await manager.userInfo()
        service.userError = QonversionError(type: .internal)

        let user = try await manager.userInfo()

        XCTAssertEqual(user.originalAppVersion, "1.0.3", "the cached user carries the version too")
    }

    func testTheStampedOriginalAppVersionIsPersisted() async throws {
        appTransactionReader.originalAppVersionResult = "1.0.3"
        service.createUserResult = try makeUser(id: anonUid)
        service.userResult = try makeUser(id: anonUid)

        _ = try await manager.userInfo()

        let persisted = try XCTUnwrap(try storage.object(forKey: "qonversion.keys.user", dataType: Qonversion.User.self))
        XCTAssertEqual(persisted.originalAppVersion, "1.0.3")
    }

    func testAStoreThatCannotAnswerKeepsThePersistedOriginalAppVersion() async throws {
        // The backend never serves this field, so a user fetched from it
        // carries none. Persisting that over an earlier successful read means
        // one offline launch erases the version for good.
        appTransactionReader.originalAppVersionResult = "1.0.3"
        service.createUserResult = try makeUser(id: anonUid)
        service.userResult = try makeUser(id: anonUid)
        _ = try await manager.userInfo()
        appTransactionReader.originalAppVersionResult = nil

        let user = try await manager.userInfo()

        XCTAssertEqual(user.originalAppVersion, "1.0.3")
        let persisted = try XCTUnwrap(try storage.object(forKey: userStorageKey, dataType: Qonversion.User.self))
        XCTAssertEqual(persisted.originalAppVersion, "1.0.3")
    }

    // MARK: - cancellation never escapes unclassified

    func testObtainUserCanceledByLogoutThrowsAQonversionError() async throws {
        // The pipeline's generation guards throw CancellationError, a Swift
        // runtime type: no `catch let error as QonversionError` can classify
        // it, so it must never leave a public entry point.
        let gate = TestGate()
        service.onCreateUser = { await gate.wait() }
        service.createUserResult = try makeUser(id: anonUid)

        async let raced: Qonversion.User = manager.obtainUser()
        try await requireCheckpoint(gate.entered)
        await manager.logout()
        await gate.open()

        do {
            _ = try await raced
            XCTFail("Expected the abandoned pipeline to fail")
        } catch let error as QonversionError {
            XCTAssertEqual(error.type, .canceled)
        } catch {
            XCTFail("A raw \(type(of: error)) must never reach the host")
        }
    }

    func testUserInfoCanceledByLogoutThrowsAQonversionError() async throws {
        let gate = TestGate()
        service.onCreateUser = { await gate.wait() }
        service.createUserResult = try makeUser(id: anonUid)
        service.userResult = try makeUser(id: anonUid)

        async let raced: Qonversion.User = manager.userInfo()
        try await requireCheckpoint(gate.entered)
        await manager.logout()
        await gate.open()

        do {
            _ = try await raced
            XCTFail("Expected the abandoned call to fail")
        } catch let error as QonversionError {
            XCTAssertEqual(error.type, .canceled)
        } catch {
            XCTFail("A raw \(type(of: error)) must never reach the host")
        }
    }

    func testIdentifyCanceledByLogoutThrowsAQonversionError() async throws {
        service.createUserResult = try makeUser(id: anonUid)
        _ = try await manager.obtainUser()
        let gate = TestGate()
        service.onIdentity = { await gate.wait() }
        service.identityLinkedUid = "QON_other_uid"
        service.userResult = try makeUser(id: "QON_other_uid")

        async let raced: Qonversion.User = manager.identify("external_1")
        try await requireCheckpoint(gate.entered)
        await manager.logout()
        await gate.open()

        do {
            _ = try await raced
            XCTFail("Expected the abandoned identify to fail")
        } catch let error as QonversionError {
            XCTAssertEqual(error.type, .canceled)
        } catch {
            XCTFail("A raw \(type(of: error)) must never reach the host")
        }
    }

    func testACanceledUserFetchIsNotAnsweredFromTheStaleCache() async throws {
        // The offline answer exists for outages. A canceled fetch is a user
        // switch, and the persisted record belongs to the PREVIOUS user.
        service.createUserResult = try makeUser(id: anonUid)
        service.userResult = try makeUser(id: anonUid)
        _ = try await manager.userInfo()
        service.userError = CancellationError()

        do {
            _ = try await manager.userInfo()
            XCTFail("Expected the canceled fetch to fail")
        } catch let error as QonversionError {
            XCTAssertEqual(error.type, .canceled)
        } catch {
            XCTFail("A raw \(type(of: error)) must never reach the host")
        }
    }

    func testAJoinedIdentifyCanceledByLogoutThrowsAQonversionError() async throws {
        // A second caller with the same external id joins the in-flight
        // identify — it leaves through the public API too.
        service.createUserResult = try makeUser(id: anonUid)
        _ = try await manager.obtainUser()
        let gate = TestGate()
        service.onIdentity = { await gate.wait() }
        service.identityLinkedUid = "QON_other_uid"
        service.userResult = try makeUser(id: "QON_other_uid")

        async let owner: Qonversion.User = manager.identify("external_1")
        try await requireCheckpoint(gate.entered)
        let entered = XCTestExpectation(description: "Same-id identify joined")
        async let joiner = identify(manager, "external_1", entered: entered)
        try await requireCheckpoint(entered)

        await manager.logout()
        await gate.open()
        _ = try? await owner

        do {
            _ = try await joiner
            XCTFail("Expected the abandoned identify to fail")
        } catch let error as QonversionError {
            XCTAssertEqual(error.type, .canceled)
        } catch {
            XCTFail("A raw \(type(of: error)) must never reach the host")
        }
    }

    // MARK: - pending identity

    func testAFailedCreationInsideIdentifyDropsThePendingIdentity() async throws {
        // The host has already been told the identify failed. Completing it
        // later, by itself, identifies a user the host believes is anonymous.
        service.error = QonversionError(type: .internal)

        do {
            _ = try await manager.identify("external_1")
            XCTFail("Expected the creation failure to surface")
        } catch { }

        service.error = nil
        service.createUserResult = try makeUser(id: anonUid)
        _ = try await manager.obtainUser()

        XCTAssertEqual(service.identityCalls, [], "the abandoned identify must not run itself later")
        XCTAssertTrue(service.createIdentityCalls.isEmpty)
        XCTAssertNil(storage.string(forKey: identityStorageKey))
    }

    func testAFailedCreationInsideIdentifyStillAllowsAnExplicitRetry() async throws {
        service.error = QonversionError(type: .internal)
        _ = try? await manager.identify("external_1")
        service.error = nil
        service.createUserResult = try makeUser(id: anonUid)

        let user = try await manager.identify("external_1")

        XCTAssertEqual(user.identityId, "external_1")
    }

    func testUserInfoThrowsWhenThereIsNoUserAtAll() async throws {
        // "Nothing local" and "the gate failed" are the same situation: the
        // gate is what puts a user on the device, so once it has passed there
        // is always something to answer with. A gate failure must still
        // surface — the caller has no user.
        service.error = QonversionError(type: .internal)

        do {
            _ = try await manager.userInfo()
            XCTFail("Expected the failure to surface")
        } catch let error as QonversionError {
            XCTAssertEqual(error.type, .internal)
        }
    }
}

// MARK: - Async helpers

// Signal from the manager's actor turn, so a competing operation cannot
// run on the actor between the signal and the call reaching its first suspension.
private func obtainUser(_ manager: isolated UserManager, entered: XCTestExpectation) async throws -> Qonversion.User {
    entered.fulfill()
    return try await manager.obtainUser()
}

private func identify(_ manager: isolated UserManager, _ id: String, entered: XCTestExpectation) async throws -> Qonversion.User {
    entered.fulfill()
    return try await manager.identify(id)
}

private func awaitStability(_ manager: isolated UserManager, entered: XCTestExpectation) async throws {
    entered.fulfill()
    try await manager.awaitUserStability()
}

/// Holds the will-change step open, so a test can park logout inside the window
/// it opens between the generation bump and the uid revert.
private final class SuspendingUserChangeObserver: UserChangedObserver, Sendable {

    private let gate: TestGate

    init(gate: TestGate) {
        self.gate = gate
    }

    func userWillChange() async {
        await gate.wait()
    }

    func userDidChange() {}
}

private actor FirstHandoffObserver: UserChangedObserver {
    private var gate: TestGate?
    init(gate: TestGate) { self.gate = gate }
    func userWillChange() async {
        let first = gate
        gate = nil
        await first?.wait()
    }
    nonisolated func userDidChange() {}
}
