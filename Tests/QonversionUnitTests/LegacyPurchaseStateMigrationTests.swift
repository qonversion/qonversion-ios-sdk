//
//  LegacyPurchaseStateMigrationTests.swift
//  QonversionUnitTests
//
//  The fixtures are written in the GENUINE legacy format: NSKeyedArchiver in
//  its non-secure form, under the Objective-C class name (QONPurchaseOptions)
//  and with the archive keys the ObjC coder used (NSStringFromSelector of each
//  property). A hand-rolled fixture would prove nothing about reading what is
//  actually on users' devices.
//

import XCTest
@testable import Qonversion

final class LegacyPurchaseStateMigrationTests: XCTestCase {

    private var legacyDefaults: UserDefaults!
    private var hostDefaults: UserDefaults!
    private var targetDefaults: MigrationDefaults!
    private var storage: LocalStorage!

    private let legacyOptionsKey = "com.qonversion.keys.purchases.options"
    private let legacyHistoricalKey = "isHistoricalDataSynced"

    private let associationsKey = "qonversion.keys.purchaseAssociations"
    private let historicalKey = "qonversion.keys.historicalDataSynced"

    override func setUp() {
        super.setUp()
        legacyDefaults = TestDefaults.makeIsolated("legacy")
        hostDefaults = TestDefaults.makeIsolated("host")
        targetDefaults = MigrationDefaults(suiteName: UUID().uuidString)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .qonversionTolerant
        storage = LocalStorage(userDefaults: targetDefaults, encoder: encoder, decoder: decoder)
    }

    override func tearDown() {
        legacyDefaults = nil
        hostDefaults = nil
        targetDefaults = nil
        storage = nil
        super.tearDown()
    }

    private func makeMigration() -> LegacyPurchaseStateMigration {
        let logger = LoggerWrapper()

        return LegacyPurchaseStateMigration(
            localStorage: storage,
            logger: logger,
            legacyDefaults: legacyDefaults,
            hostDefaults: hostDefaults
        )
    }

    /// Exactly what `NSKeyedArchiver.archivedDataWithRootObject:` produced.
    private func legacyArchive(of root: Any) throws -> Data {
        let archiver = NSKeyedArchiver(requiringSecureCoding: false)
        archiver.setClassName("QONPurchaseOptions", for: LegacyArchivedPurchaseOptions.self)
        archiver.encode(root, forKey: NSKeyedArchiveRootObjectKey)
        archiver.finishEncoding()

        return archiver.encodedData
    }

    private func storedAssociations() throws -> [String: PurchaseAssociations] {
        return (try storage.object(forKey: associationsKey, dataType: [String: PurchaseAssociations].self)) ?? [:]
    }

    // MARK: - the purchase context

    func testThrowingOptionsWriteKeepsTheArchiveForRetry() throws {
        let options = LegacyArchivedPurchaseOptions(quantity: 1, contextKeys: ["a"], screenUid: nil)
        let archive = try legacyArchive(of: ["pro": options])
        legacyDefaults.set(archive, forKey: legacyOptionsKey)
        let failing = MockLocalStorage()
        failing.setError = MockError.stubbed
        let migration = LegacyPurchaseStateMigration(localStorage: failing, logger: LoggerWrapper(), legacyDefaults: legacyDefaults)

        XCTAssertEqual(migration.run().migratedAssociations, 0)
        XCTAssertEqual(legacyDefaults.data(forKey: legacyOptionsKey), archive)

        failing.setError = nil
        XCTAssertEqual(migration.run().migratedAssociations, 1)
        XCTAssertNil(legacyDefaults.object(forKey: legacyOptionsKey))
    }

    func testDroppedMergeKeepsBothCopiesAndConsumesOnlyTheSyncedFlag() throws {
        let options = LegacyArchivedPurchaseOptions(quantity: 1, contextKeys: ["a"], screenUid: "old")
        let archive = try legacyArchive(of: ["pro": options, "plus": options])
        let sources: [UserDefaults] = [hostDefaults, legacyDefaults]
        for source in sources {
            source.set(archive, forKey: legacyOptionsKey)
            source.set(true, forKey: legacyHistoricalKey)
        }
        try storage.set(["pro": PurchaseAssociations(contextKeys: nil, screenUid: "current")], forKey: associationsKey)
        targetDefaults.droppedKey = associationsKey

        let outcome = makeMigration().run()
        XCTAssertEqual(outcome.migratedAssociations, 0)
        XCTAssertTrue(outcome.migratedHistoricalFlag)
        XCTAssertNil(try storedAssociations()["plus"])
        for source in sources {
            XCTAssertEqual(source.data(forKey: legacyOptionsKey), archive)
            XCTAssertNil(source.object(forKey: legacyHistoricalKey))
        }

        targetDefaults.droppedKey = nil
        XCTAssertEqual(makeMigration().run().migratedAssociations, 1)
        XCTAssertEqual(try storedAssociations()["pro"]?.screenUid, "current")
        XCTAssertEqual(try storedAssociations()["plus"]?.contextKeys, ["a"])
        XCTAssertNil(hostDefaults.object(forKey: legacyOptionsKey))
        XCTAssertNil(legacyDefaults.object(forKey: legacyOptionsKey))
    }

    func testDroppedFlagDoesNotHoldBackOptionsAndRetriesIndependently() throws {
        let options = LegacyArchivedPurchaseOptions(quantity: 1, contextKeys: ["a"], screenUid: nil)
        legacyDefaults.set(try legacyArchive(of: ["pro": options]), forKey: legacyOptionsKey)
        hostDefaults.set(true, forKey: legacyHistoricalKey)
        legacyDefaults.set(true, forKey: legacyHistoricalKey)
        targetDefaults.droppedKey = historicalKey

        let outcome = makeMigration().run()
        XCTAssertFalse(outcome.migratedHistoricalFlag)
        XCTAssertEqual(outcome.migratedAssociations, 1)
        XCTAssertNil(legacyDefaults.object(forKey: legacyOptionsKey))
        XCTAssertTrue(hostDefaults.bool(forKey: legacyHistoricalKey))
        XCTAssertTrue(legacyDefaults.bool(forKey: legacyHistoricalKey))

        targetDefaults.droppedKey = nil
        XCTAssertTrue(makeMigration().run().migratedHistoricalFlag)
        XCTAssertTrue(storage.bool(forKey: historicalKey))
        XCTAssertNil(hostDefaults.object(forKey: legacyHistoricalKey))
        XCTAssertNil(legacyDefaults.object(forKey: legacyHistoricalKey))
    }

    func testRelaunchRetriesPurchaseContextOnlyForTheOriginalProjectAndUid() throws {
        let suite = try XCTUnwrap(UserDefaults(suiteName: LegacyDefaults.suiteName))
        suite.removePersistentDomain(forName: LegacyDefaults.suiteName)
        defer { suite.removePersistentDomain(forName: LegacyDefaults.suiteName) }
        let uidKey = UserServiceStorageKeys.userIdKey.rawValue
        let options = LegacyArchivedPurchaseOptions(quantity: 1, contextKeys: ["offer"], screenUid: "paywall")
        let archive = try legacyArchive(of: ["pro": options])
        targetDefaults.set("buyer", forKey: LegacyDefaults.userIdKey)
        targetDefaults.set(archive, forKey: legacyOptionsKey)
        targetDefaults.droppedKey = associationsKey
        _ = QonversionAssembly(apiKey: "project", userDefaults: targetDefaults)
        XCTAssertEqual(targetDefaults.string(forKey: uidKey), "buyer")
        XCTAssertNil(targetDefaults.string(forKey: LegacyDefaults.userIdKey))
        XCTAssertTrue(try storedAssociations().isEmpty)
        XCTAssertEqual(targetDefaults.data(forKey: legacyOptionsKey), archive)

        targetDefaults.droppedKey = nil
        _ = QonversionAssembly(apiKey: "other", userDefaults: targetDefaults)
        XCTAssertNotEqual(targetDefaults.string(forKey: uidKey), "buyer")
        targetDefaults.set("buyer", forKey: uidKey)
        _ = QonversionAssembly(apiKey: "other", userDefaults: targetDefaults)
        XCTAssertTrue(try storedAssociations().isEmpty)
        XCTAssertEqual(targetDefaults.data(forKey: legacyOptionsKey), archive)

        _ = QonversionAssembly(apiKey: "project", userDefaults: targetDefaults)
        XCTAssertTrue(try storedAssociations().isEmpty)
        targetDefaults.set("buyer", forKey: uidKey)
        _ = QonversionAssembly(apiKey: "project", userDefaults: targetDefaults)
        XCTAssertEqual(try storedAssociations()["pro"]?.contextKeys, ["offer"])
        XCTAssertEqual(try storedAssociations()["pro"]?.screenUid, "paywall")
        XCTAssertNil(targetDefaults.data(forKey: legacyOptionsKey))
    }

    func testLegacyPurchaseOptionsBecomePurchaseAssociations() throws {
        // The ObjC SDK removed the entry only after a SUCCESSFUL report, so
        // whatever is left belongs to a transaction it never finished — the one
        // the unfinished sweep re-reports on this very launch. Without the
        // context, it is re-reported with no attribution at all.
        let options = LegacyArchivedPurchaseOptions(quantity: 1, contextKeys: ["paywall_a"], screenUid: "scr_1")
        legacyDefaults.set(try legacyArchive(of: ["com.app.pro": options]), forKey: legacyOptionsKey)

        makeMigration().run()

        let migrated: PurchaseAssociations = try XCTUnwrap(try storedAssociations()["com.app.pro"])
        XCTAssertEqual(migrated.contextKeys, ["paywall_a"])
        XCTAssertEqual(migrated.screenUid, "scr_1")
    }

    func testEveryPendingProductIsCarriedOver() throws {
        let first = LegacyArchivedPurchaseOptions(quantity: 1, contextKeys: ["a"], screenUid: nil)
        let second = LegacyArchivedPurchaseOptions(quantity: 2, contextKeys: nil, screenUid: "scr_2")
        legacyDefaults.set(try legacyArchive(of: ["com.app.pro": first, "com.app.plus": second]), forKey: legacyOptionsKey)

        makeMigration().run()

        let migrated: [String: PurchaseAssociations] = try storedAssociations()
        XCTAssertEqual(Set(migrated.keys), ["com.app.pro", "com.app.plus"])
        XCTAssertEqual(migrated["com.app.plus"]?.screenUid, "scr_2")
        XCTAssertNil(migrated["com.app.plus"]?.contextKeys)
    }

    func testTheLegacyPurchaseOptionsKeyIsConsumed() throws {
        let options = LegacyArchivedPurchaseOptions(quantity: 1, contextKeys: ["a"], screenUid: nil)
        legacyDefaults.set(try legacyArchive(of: ["com.app.pro": options]), forKey: legacyOptionsKey)

        makeMigration().run()

        XCTAssertNil(legacyDefaults.object(forKey: legacyOptionsKey), "a consumed key must not be re-migrated on every launch forever")
    }

    func testAnAssociationThisSdkAlreadyHasIsNotOverwritten() throws {
        let current = PurchaseAssociations(contextKeys: ["current"], screenUid: "scr_now")
        try storage.set(["com.app.pro": current], forKey: associationsKey)
        let options = LegacyArchivedPurchaseOptions(quantity: 1, contextKeys: ["stale"], screenUid: "scr_old")
        legacyDefaults.set(try legacyArchive(of: ["com.app.pro": options]), forKey: legacyOptionsKey)

        makeMigration().run()

        XCTAssertEqual(try storedAssociations()["com.app.pro"]?.contextKeys, ["current"], "this SDK's own answer always wins")
    }

    func testUndecodableOptionsAreDroppedRatherThanRetriedForever() {
        legacyDefaults.set(Data("not an archive".utf8), forKey: legacyOptionsKey)

        makeMigration().run()

        XCTAssertNil(legacyDefaults.object(forKey: legacyOptionsKey))
    }

    func testNothingIsWrittenWhenThereIsNoLegacyData() throws {
        makeMigration().run()

        XCTAssertNil(try storage.object(forKey: associationsKey, dataType: [String: PurchaseAssociations].self))
    }

    // MARK: - the historical sync flag

    func testTheHistoricalSyncFlagIsMigrated() {
        // Hosts are documented to call syncHistoricalData() on every start. On
        // the ObjC SDK the flag made that a no-op; without the flag, the first
        // Swift launch re-sends the entire purchase history.
        legacyDefaults.set(true, forKey: legacyHistoricalKey)

        makeMigration().run()

        XCTAssertTrue(storage.bool(forKey: historicalKey))
        XCTAssertNil(legacyDefaults.object(forKey: legacyHistoricalKey))
    }

    func testAnUnsyncedInstallIsNotMarkedSynced() {
        legacyDefaults.set(false, forKey: legacyHistoricalKey)

        makeMigration().run()

        XCTAssertFalse(storage.bool(forKey: historicalKey), "an install that never synced must still sync")
    }

    func testAFlagThisSdkAlreadySetIsNotClearedByTheMigration() {
        storage.set(bool: true, forKey: historicalKey)

        makeMigration().run()

        XCTAssertTrue(storage.bool(forKey: historicalKey))
    }

    // MARK: - the host-provided defaults (the ObjC dual write)

    func testCorruptHostOptionsRetryOnlyWithTheOriginalMirrorProjectAndUser() throws {
        let options = LegacyArchivedPurchaseOptions(quantity: 1, contextKeys: ["offer"], screenUid: "paywall")
        let archive = try legacyArchive(of: ["pro": options])
        hostDefaults.set("buyer", forKey: LegacyDefaults.userIdKey)
        hostDefaults.set(Data([0x01]), forKey: legacyOptionsKey)
        legacyDefaults.set("buyer", forKey: LegacyDefaults.userIdKey)
        legacyDefaults.set(archive, forKey: legacyOptionsKey)
        targetDefaults.droppedKey = associationsKey
        let migration = makeMigration()
        migration.run(apiKey: "project")
        XCTAssertEqual(legacyDefaults.data(forKey: legacyOptionsKey), archive)

        // Account adoption consumes the old IDs even when the cache write failed.
        hostDefaults.set(true, forKey: LegacyDefaults.migrationCompleteKey)
        hostDefaults.removeObject(forKey: LegacyDefaults.userIdKey)
        hostDefaults.set("buyer", forKey: UserServiceStorageKeys.userIdKey.rawValue)
        legacyDefaults.removeObject(forKey: LegacyDefaults.userIdKey)
        targetDefaults.droppedKey = nil
        migration.run(apiKey: "other")
        XCTAssertTrue(try storedAssociations().isEmpty)
        legacyDefaults.set("another-user", forKey: LegacyDefaults.userIdKey)
        migration.run(apiKey: "project")
        XCTAssertTrue(try storedAssociations().isEmpty)
        XCTAssertEqual(legacyDefaults.data(forKey: legacyOptionsKey), archive)

        legacyDefaults.removeObject(forKey: LegacyDefaults.userIdKey)
        XCTAssertEqual(migration.run(apiKey: "project"), .init(migratedAssociations: 1))
        XCTAssertEqual(try storedAssociations()["pro"]?.screenUid, "paywall")
        XCTAssertNil(hostDefaults.object(forKey: legacyOptionsKey))
        XCTAssertNil(legacyDefaults.object(forKey: legacyOptionsKey))
    }

    func testTheHostProvidedDefaultsAreThePreferredSource() throws {
        // QNUserDefaultsStorage wrote every blob to BOTH the suite and the
        // host's customUserDefaults, and read the custom one first.
        let hostOptions = LegacyArchivedPurchaseOptions(quantity: 1, contextKeys: ["from_host"], screenUid: nil)
        let suiteOptions = LegacyArchivedPurchaseOptions(quantity: 1, contextKeys: ["from_suite"], screenUid: nil)
        hostDefaults.set(try legacyArchive(of: ["com.app.pro": hostOptions]), forKey: legacyOptionsKey)
        legacyDefaults.set(try legacyArchive(of: ["com.app.pro": suiteOptions]), forKey: legacyOptionsKey)

        makeMigration().run()

        XCTAssertEqual(try storedAssociations()["com.app.pro"]?.contextKeys, ["from_host"])
    }

    func testTheHostProvidedDefaultsAreReadWhenTheSuiteIsEmpty() throws {
        let options = LegacyArchivedPurchaseOptions(quantity: 1, contextKeys: ["from_host"], screenUid: nil)
        hostDefaults.set(try legacyArchive(of: ["com.app.pro": options]), forKey: legacyOptionsKey)

        makeMigration().run()

        XCTAssertEqual(try storedAssociations()["com.app.pro"]?.contextKeys, ["from_host"])
    }

    func testTheHostProvidedDefaultsAreCleanedToo() throws {
        let options = LegacyArchivedPurchaseOptions(quantity: 1, contextKeys: ["a"], screenUid: nil)
        hostDefaults.set(try legacyArchive(of: ["com.app.pro": options]), forKey: legacyOptionsKey)
        hostDefaults.set(true, forKey: legacyHistoricalKey)

        makeMigration().run()

        XCTAssertNil(hostDefaults.object(forKey: legacyOptionsKey), "with an app-group suite the blob would otherwise survive forever")
        XCTAssertNil(hostDefaults.object(forKey: legacyHistoricalKey))
    }

    func testTheHistoricalFlagIsReadFromTheHostDefaultsToo() {
        hostDefaults.set(true, forKey: legacyHistoricalKey)

        makeMigration().run()

        XCTAssertTrue(storage.bool(forKey: historicalKey))
    }
}

// MARK: - the other migrations reach the host defaults as well

final class LegacyMigrationHostDefaultsTests: XCTestCase {

    private var legacyDefaults: UserDefaults!
    private var hostDefaults: UserDefaults!
    private var targetDefaults: UserDefaults!
    private var storage: LocalStorage!

    private let legacyQueueKey = "com.qonversion.keys.requests.stored.purchases"
    private let legacyRelationKey = "com.qonversion.keys.products.permissions.relation"
    private let legacyEntitlementsKey = "com.qonversion.keys.entitlements"
    private let legacyTimestampKey = "com.qonversion.keys.permissions.timestamp"
    private let legacyTransferredKey = "com.qonversion.keys.entitlements.transfered"
    private let productPermissionsKey = "qonversion.keys.productsPermissions"

    override func setUp() {
        super.setUp()
        legacyDefaults = TestDefaults.makeIsolated("legacy")
        hostDefaults = TestDefaults.makeIsolated("host")
        targetDefaults = TestDefaults.makeIsolated("target")
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .qonversionTolerant
        storage = LocalStorage(userDefaults: targetDefaults, encoder: encoder, decoder: decoder)
    }

    override func tearDown() {
        legacyDefaults = nil
        hostDefaults = nil
        targetDefaults = nil
        storage = nil
        super.tearDown()
    }

    func testRepeatedSDKLaunchesPreserveBothLegacyRequestQueuesInEachDefaultsSuite() async throws {
        let suite = try XCTUnwrap(UserDefaults(suiteName: "qonversion.localstorage.main"))
        let suiteArchives = try legacyRequestArchives(transactionId: "123")
        let hostArchives = try legacyRequestArchives(transactionId: "456")
        let previous = suiteArchives.keys.map { ($0, suite.object(forKey: $0)) }
        defer {
            for (key, value) in previous { suite.set(value, forKey: key) }
        }
        for (key, archive) in suiteArchives { suite.set(archive, forKey: key) }
        for (key, archive) in hostArchives { hostDefaults.set(archive, forKey: key) }

        for _ in 0..<2 {
            let assembly = QonversionAssembly(apiKey: "test-key", userDefaults: hostDefaults, launchMode: .analytics)
            try await requireReplayCompletion(assembly.replayStoredRequests())
            for (key, archive) in suiteArchives {
                XCTAssertEqual(suite.data(forKey: key), archive, "6.x SDK suite: \(key)")
            }
            for (key, archive) in hostArchives {
                XCTAssertEqual(hostDefaults.data(forKey: key), archive, "Host suite: \(key)")
            }
        }
    }

    private func legacyRequestArchives(transactionId: String) throws -> [String: Data] {
        let baseURL = try XCTUnwrap(URL(string: "https://example.invalid"))
        func post(_ path: String, _ body: [String: Any]) throws -> NSURLRequest {
            var request = URLRequest(url: baseURL.appendingPathComponent(path))
            request.httpMethod = "POST"
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            return request as NSURLRequest
        }

        // QNAPIClient archived each collection, then QNUserDefaultsStorage archived the NSData.
        func archive(_ requests: Any) throws -> Data {
            let inner = try NSKeyedArchiver.archivedData(withRootObject: requests, requiringSecureCoding: false)
            return try NSKeyedArchiver.archivedData(withRootObject: inner, requiringSecureCoding: false)
        }

        let purchase = try post("v1/user/purchase", [
            "q_uid": "original-user", "client_uid": "original-user",
            "purchase": ["product": "coins", "transaction_id": transactionId]
        ])
        let mixedRequests = [try post("v1/user/init", [:]), purchase, try post("attribution", [:])]
        return [
            legacyQueueKey: try archive([transactionId: purchase]),
            "storedRequests": try archive(mixedRequests)
        ]
    }

    func testTheEntitlementsMigrationReadsTheHostProvidedDefaultsFirst() throws {
        let archiver = NSKeyedArchiver(requiringSecureCoding: false)
        archiver.encode(["com.app.pro": ["premium"]], forKey: NSKeyedArchiveRootObjectKey)
        archiver.finishEncoding()
        hostDefaults.set(archiver.encodedData, forKey: legacyRelationKey)

        let logger = LoggerWrapper()
        let migration = LegacyEntitlementsMigration(
            localStorage: storage,
            logger: logger,
            legacyDefaults: legacyDefaults,
            hostDefaults: hostDefaults
        )
        migration.run()

        let relations: [String: [String]] = try XCTUnwrap(try storage.object(forKey: productPermissionsKey, dataType: [String: [String]].self))
        XCTAssertEqual(relations["com.app.pro"], ["premium"])
    }

    func testTheEntitlementsMigrationCleansTheHostProvidedDefaults() {
        for key in [legacyRelationKey, legacyEntitlementsKey, legacyTimestampKey, legacyTransferredKey] {
            hostDefaults.set(Data([0x01]), forKey: key)
        }

        let logger = LoggerWrapper()
        let migration = LegacyEntitlementsMigration(
            localStorage: storage,
            logger: logger,
            legacyDefaults: legacyDefaults,
            hostDefaults: hostDefaults
        )
        migration.run()

        for key in [legacyRelationKey, legacyEntitlementsKey, legacyTimestampKey, legacyTransferredKey] {
            XCTAssertNil(hostDefaults.object(forKey: key), "\(key) survived in the host-provided defaults")
        }
    }
}


final class LegacyPurchaseReportMigrationTests: XCTestCase {
    private let keyed = "com.qonversion.keys.requests.stored.purchases"
    private let mixed = "storedRequests"
    private let host = TestDefaults.makeIsolated("reports-host")
    private let mirror = TestDefaults.makeIsolated("reports-mirror")
    private let store = MockStoreKitFacade()

    private func archive(_ value: Any) throws -> Data {
        let data = try NSKeyedArchiver.archivedData(withRootObject: value, requiringSecureCoding: false)
        return try NSKeyedArchiver.archivedData(withRootObject: data, requiringSecureCoding: false)
    }

    private func request(_ id: String, product: String, uid: String = "buyer", key: String = "project",
                         debug: Bool = false, bearer: String = "project", route: String = "purchase") throws -> NSURLRequest {
        var request = URLRequest(url: try XCTUnwrap(URL(string: "https://old.invalid/v1/user/" + route)))
        request.httpMethod = "POST"
        request.setValue("Bearer " + bearer, forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "access_token": key, "debug_mode": debug, "q_uid": uid, "client_uid": uid, "receipt": "old-app-receipt",
            "purchase": ["product": product, "transaction_id": id, "original_transaction_id": id]
        ])
        return request as NSURLRequest
    }

    private func stage(apiKey: String = "project") async -> RequestsStorageInterface {
        let migration = LegacyPurchaseReportMigration(host: host, mirror: mirror, apiKey: apiKey, userId: "buyer")
        let misc = MiscAssembly(apiKey: apiKey, userDefaults: host, internalConfig: InternalConfig(userId: "buyer"))
        let services = ServicesAssembly(apiKey: apiKey, miscAssembly: misc)
        misc.servicesAssembly = services
        let queue = misc.requestsStorage()
        await migration.stage(store: store, service: services.purchasesService(), queue: queue,
                              access: TransactionAccess(localStorage: misc.localStorage()), gate: misc.transactionReportsGate())
        return queue
    }

    private func attributedRequest(_ id: String, contexts: Any, screen: Any) throws -> NSURLRequest {
        var row = try request(id, product: "coins") as URLRequest
        var body = try XCTUnwrap(try JSONSerialization.jsonObject(with: XCTUnwrap(row.httpBody)) as? [String: Any])
        var purchase = try XCTUnwrap(body["purchase"] as? [String: Any])
        purchase["context_keys"] = contexts
        purchase["screen_uid"] = screen
        purchase["country"] = "unused"
        body["purchase"] = purchase
        row.httpBody = try JSONSerialization.data(withJSONObject: body)
        return row as NSURLRequest
    }

    func testLaterArchiveForSameBuyerAddsAttributionBeforeHistoryArrives() async throws {
        host.set(try archive([request("paid", product: "coins")]), forKey: mixed)
        let empty = await stage()
        XCTAssertTrue(empty.fetchRequests().isEmpty)
        host.set(try archive(["paid": attributedRequest("paid", contexts: ["spring"], screen: "offer")]), forKey: keyed)
        store.historicalDataResult = [.init(id: "paid", originalId: "paid", productId: "coins", jws: "proof")]
        let queue = await stage()
        XCTAssertEqual(queue.fetchRequests().count, 1)
        let data = try XCTUnwrap(queue.fetchRequests().first?.body)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(body["context_keys"] as? [String], ["spring"])
        XCTAssertEqual(body["screen_uid"] as? String, "offer")
    }

    func testQueuedRestoreDoesNotConsumeArchivedPaymentAttribution() async throws {
        host.set("buyer", forKey: LegacyDefaults.userIdKey)
        host.set(try archive(["paid": attributedRequest("paid", contexts: ["spring"], screen: "offer")]), forKey: keyed)
        let transaction = Qonversion.Transaction(id: "paid", originalId: "paid", productId: "coins", jws: "proof")
        let wrapper = MockStoreKit2Wrapper()
        let network = StubNetworkProvider()
        let path = "/v4/users/buyer/purchases"
        network.stub("POST", "/v4/users", body: #"{"id":"buyer","created_at":"2026-07-27T10:00:00Z","environment":"prod"}"#)
        network.stub("POST", path, body: #"{"user_id":"buyer"}"#)
        let assembly = QonversionAssembly(apiKey: "project", userDefaults: host)
        let services = assembly.servicesAssembly
        services.storeKitWrapperOverride = wrapper
        services.networkProviderOverride = network
        assembly.registerUserChangeObservers()
        XCTAssertTrue(services.purchasesService().enqueueRestore(transaction, userId: "buyer", options: nil))
        // Restore finishes before StoreKit returns the archived purchase.
        await services.requestProcessor().processStoredRequests()?.value
        XCTAssertEqual(network.recordedRequests("POST", path).count, 1)
        wrapper.fetchAllResult = [transaction]
        await assembly.replayStoredRequests()?.value
        await assembly.replayStoredRequests()?.value
        let reports = network.recordedRequests("POST", path)
        XCTAssertEqual(reports.count, 2)
        XCTAssertEqual(reports.last?.value(forHTTPHeaderField: "Trigger"), RequestTrigger.handleStoreKit2Transactions.rawValue)
        let data = try XCTUnwrap(reports.last?.httpBody)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(body["context_keys"] as? [String], ["spring"])
        XCTAssertEqual(body["screen_uid"] as? String, "offer")
        XCTAssertTrue(services.miscAssembly.requestsStorage().fetchRequests().isEmpty)
    }

    func testArchivedAttributionBelongsToTheExactTransactionAndConflictsDoNotDropPayment() async throws {
        let ids = ["attributed", "plain", "conflict", "malformed"]
        host.set(try archive([
            "attributed": attributedRequest("attributed", contexts: ["source"], screen: "wall"),
            "plain": request("plain", product: "coins"),
            "conflict": attributedRequest("conflict", contexts: ["one"], screen: "a"),
            "malformed": attributedRequest("malformed", contexts: 42, screen: "valid")
        ]), forKey: keyed)
        mirror.set(try archive([
            request("attributed", product: "coins"),
            attributedRequest("conflict", contexts: ["two"], screen: "b"),
            attributedRequest("malformed", contexts: true, screen: ["wrong"]),
            attributedRequest("malformed", contexts: [""], screen: String(repeating: "a", count: 256))
        ]), forKey: mixed)
        store.historicalDataResult = ids.map { .init(id: $0, originalId: $0, productId: "coins", jws: "verified") }
        let queue = await stage()
        XCTAssertEqual(queue.fetchRequests().compactMap(\.transactionId), ids)
        for row in queue.fetchRequests() {
            let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: XCTUnwrap(row.body)) as? [String: Any])
            XCTAssertEqual(body["context_keys"] as? [String], row.transactionId == "attributed" ? ["source"] : nil)
            let screens = ["attributed": "wall", "malformed": "valid"]
            XCTAssertEqual(body["screen_uid"] as? String, row.transactionId.flatMap { screens[$0] })
            queue.remove(row)
        }
        let repeatQueue = await stage()
        XCTAssertTrue(repeatQueue.fetchRequests().isEmpty)
    }

    func testMixedAttributionSurvivesHistoryOptInWithoutCopyingOtherFields() async throws {
        let source = TestDefaults.makeIsolated()
        source.set("buyer", forKey: LegacyDefaults.userIdKey)
        let raw = try archive([attributedRequest("paid", contexts: ["spring"], screen: "offer")])
        source.set(raw, forKey: mixed)
        let keys = SDKStorageKeys.defaultSuiteMigrationKeys(currentApiKey: "project", standardDefaults: source)
        DefaultSuiteMigration(source: source, destination: host).move(keys: keys, legacyProject: "project")
        let data = try XCTUnwrap(host.data(forKey: "qonversion.keys.legacyMixedPurchases.7.project.buyer"))
        let saved = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        XCTAssertEqual(saved.count, 1)
        XCTAssertEqual(Set(try XCTUnwrap(saved.first).keys), ["transaction_id", "original_transaction_id", "product", "context_keys", "screen_uid"])
        let before = await stage()
        XCTAssertTrue(before.fetchRequests().isEmpty)
        store.historicalDataResult = [.init(id: "paid", originalId: "paid", productId: "coins", jws: "proof")]
        let queue = await stage()
        let row = try XCTUnwrap(queue.fetchRequests().first)
        let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: XCTUnwrap(row.body)) as? [String: Any])
        XCTAssertEqual(body["context_keys"] as? [String], ["spring"])
        XCTAssertEqual(body["screen_uid"] as? String, "offer")
        XCTAssertEqual(source.data(forKey: mixed), raw)
    }

    private final class DropOnce: UserDefaults {
        var droppedKey: String?
        override func set(_ value: Any?, forKey key: String) {
            if droppedKey == key { droppedKey = nil; return }
            super.set(value, forKey: key)
        }
    }

    func testFailedStandardArchiveWritesResumeOnlyTheRecordedPurchasesAfterAdoption() async throws {
        for failed in [keyed, "qonversion.keys.legacyMixedPurchases.7.project.buyer"] {
            let source = TestDefaults.makeIsolated()
            let suite = UUID().uuidString
            let defaults = try XCTUnwrap(DropOnce(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let raw = try archive([
                request("paid", product: "coins"), request("other", product: "coins", uid: "other"),
                request("before", product: "coins", uid: "anonymous")
            ])
            let dedicated = try archive([
                "owned": request("owned", product: "life"),
                "first": request("first", product: "coins", uid: "anonymous")
            ])
            source.set("buyer", forKey: LegacyDefaults.userIdKey)
            source.set("anonymous", forKey: "com.qonversion.keys.originalUserID")
            source.set("external-B", forKey: "com.qonversion.keys.identityUserID")
            source.set(raw, forKey: mixed)
            source.set(dedicated, forKey: keyed)
            func move(_ project: String = "project") {
                let keys = SDKStorageKeys.defaultSuiteMigrationKeys(currentApiKey: project, standardDefaults: source)
                DefaultSuiteMigration(source: source, destination: defaults).move(keys: keys, legacyProject: project)
            }
            defaults.droppedKey = failed
            move()
            XCTAssertNil(defaults.droppedKey)
            let misc = MiscAssembly(apiKey: "project", userDefaults: defaults, internalConfig: InternalConfig(userId: ""))
            let services = ServicesAssembly(apiKey: "project", miscAssembly: misc, legacyDefaults: nil)
            misc.servicesAssembly = services
            _ = ApiKeyChangeCleaner(localStorage: misc.localStorage(), logger: misc.loggerWrapper()).run(apiKey: "project")
            _ = services.userService()
            XCTAssertEqual(misc.internalConfig.userId, "buyer")
            XCTAssertEqual(defaults.string(forKey: UserServiceStorageKeys.originalUserIdKey.rawValue), "anonymous")
            XCTAssertEqual(defaults.string(forKey: UserServiceStorageKeys.externalIdentityKey.rawValue), "external-B")
            XCTAssertTrue(defaults.bool(forKey: LegacyDefaults.migrationCompleteKey))

            source.set("stale", forKey: "com.qonversion.keys.identityUserID")
            source.set(Data([1]), forKey: "com.qonversion.keys.entitlements")
            move("foreign")
            defaults.set("other", forKey: UserServiceStorageKeys.userIdKey.rawValue)
            move()
            defaults.set("buyer", forKey: UserServiceStorageKeys.userIdKey.rawValue)
            source.set("other", forKey: LegacyDefaults.userIdKey)
            move()
            source.set("buyer", forKey: LegacyDefaults.userIdKey)
            source.set(try archive(["changed": request("changed", product: "life")]), forKey: keyed)
            source.set(try archive([request("changed", product: "life")]), forKey: mixed)
            move()
            XCTAssertNil(defaults.object(forKey: failed))
            let retry = "qonversion.keys.legacyArchiveRetry"
            source.set(dedicated, forKey: keyed)
            source.set("other", forKey: "com.qonversion.keys.originalUserID")
            move()
            XCTAssertNotNil(defaults.dictionary(forKey: retry)?[keyed])
            source.set("anonymous", forKey: "com.qonversion.keys.originalUserID")
            if failed == keyed {
                // Older retry markers predate the optional original owner.
                var previous = try XCTUnwrap(defaults.dictionary(forKey: retry))
                previous.removeValue(forKey: "original")
                defaults.set(previous, forKey: retry)
            }
            defaults.droppedKey = "qonversion.keys.legacyMixedPurchases.7.project.buyer"
            move()
            XCTAssertNil(defaults.droppedKey)
            XCTAssertNotNil(defaults.dictionary(forKey: retry)?[keyed])
            move()
            XCTAssertNil(defaults.dictionary(forKey: retry)?[keyed])
            source.set(raw, forKey: mixed)
            move()
            XCTAssertNil(defaults.object(forKey: retry))
            move()
            XCTAssertNil(defaults.object(forKey: "com.qonversion.keys.identityUserID"))
            XCTAssertNil(defaults.object(forKey: "com.qonversion.keys.entitlements"))
            XCTAssertNil(defaults.object(forKey: mixed))
            XCTAssertEqual(source.data(forKey: mixed), raw)
            store.historicalDataResult = ["paid", "owned", "other", "changed", "before", "first"].map {
                .init(id: $0, originalId: $0, productId: $0 == "owned" || $0 == "changed" ? "life" : "coins", jws: "verified-" + $0)
            }
            let migration = LegacyPurchaseReportMigration(host: defaults, mirror: nil, apiKey: "project",
                                                          userId: "buyer", originalUserId: "anonymous")
            let queue = misc.requestsStorage()
            let added = await migration.stage(store: store, service: services.purchasesService(), queue: queue,
                                              access: TransactionAccess(localStorage: misc.localStorage()), gate: misc.transactionReportsGate())
            XCTAssertEqual(added, ["paid": ["buyer"], "owned": ["buyer"], "before": ["anonymous"], "first": ["anonymous"]])
        }
    }

    func testOnlyOriginalUsersMixedArchiveSurvivesStandardMigrationWithoutAMirror() async throws {
        let source = TestDefaults.makeIsolated()
        source.set("buyer", forKey: LegacyDefaults.userIdKey)
        source.set("original", forKey: "com.qonversion.keys.originalUserID")
        let raw = try archive([request("before", product: "coins", uid: "original")])
        source.set(raw, forKey: mixed)
        let keys = SDKStorageKeys.defaultSuiteMigrationKeys(currentApiKey: "project", standardDefaults: source)
        DefaultSuiteMigration(source: source, destination: host).move(keys: keys, legacyProject: "project")
        XCTAssertEqual(source.data(forKey: mixed), raw)
        XCTAssertNil(host.data(forKey: mixed))
        let wrapper = MockStoreKit2Wrapper()
        let network = StubNetworkProvider()
        network.stub("POST", "/v4/users", body: #"{"id":"original","created_at":"2026-07-27T10:00:00Z","environment":"prod"}"#)
        network.stub("POST", "/v4/users/original/purchases", body: #"{"user_id":"original"}"#)
        for start in 0...2 {
            if start == 1 {
                wrapper.fetchAllResult = [.init(id: "before", originalId: "before", productId: "coins", jws: "verified")]
            }
            let assembly = QonversionAssembly(apiKey: "project", userDefaults: host)
            assembly.servicesAssembly.storeKitWrapperOverride = wrapper
            assembly.servicesAssembly.networkProviderOverride = network
            try await requireReplayCompletion(assembly.replayStoredRequests())
            XCTAssertEqual(network.recordedRequests("POST", "/v4/users/original/purchases").count, start == 0 ? 0 : 1)
            XCTAssertTrue(network.recordedRequests("POST", "/v4/users/buyer/purchases").isEmpty)
            XCTAssertEqual(assembly.servicesAssembly.miscAssembly.internalConfig.userId, "buyer")
        }
    }

    func testStandardMixedArchiveSurvivesMissingMirrorAndLaterConsumableOptIn() async throws {
        let source = TestDefaults.makeIsolated()
        source.set("buyer", forKey: LegacyDefaults.userIdKey)
        let raw = try archive([
            request("paid", product: "coins"),
            request("other-user", product: "coins", uid: "other"),
            request("other-project", product: "coins", key: "foreign", bearer: "foreign"),
            request("other-route", product: "coins", route: "init")
        ])
        source.set(raw, forKey: mixed)
        func migrate() {
            let keys = SDKStorageKeys.defaultSuiteMigrationKeys(currentApiKey: "project", standardDefaults: source)
            DefaultSuiteMigration(source: source, destination: host).move(keys: keys, legacyProject: "project")
        }
        let reports = LegacyPurchaseReportMigration(host: host, mirror: nil, apiKey: "project", userId: "buyer")
        host.set("different", forKey: LegacyDefaults.userIdKey)
        migrate()
        XCTAssertFalse(reports.hasArchives)
        host.removeObject(forKey: LegacyDefaults.userIdKey)
        migrate()
        XCTAssertEqual(host.string(forKey: LegacyDefaults.userIdKey), "buyer")
        XCTAssertNil(source.object(forKey: LegacyDefaults.userIdKey))
        XCTAssertNil(host.object(forKey: mixed))
        XCTAssertTrue(reports.hasArchives)
        XCTAssertFalse(LegacyPurchaseReportMigration(host: host, mirror: nil, apiKey: "foreign", userId: "buyer").hasArchives)
        XCTAssertFalse(LegacyPurchaseReportMigration(host: host, mirror: nil, apiKey: "project", userId: "other").hasArchives)

        let saved = try XCTUnwrap(host.data(forKey: "qonversion.keys.legacyMixedPurchases.7.project.buyer"))
        let rows = try JSONSerialization.jsonObject(with: saved) as? [[String: String]]
        XCTAssertEqual(rows, [["transaction_id": "paid", "original_transaction_id": "paid", "product": "coins"]])
        let beforeOptIn = await stage()
        XCTAssertTrue(beforeOptIn.fetchRequests().isEmpty)
        store.historicalDataResult = [.init(id: "paid", originalId: "wrong", productId: "coins", jws: "wrong")]
        let mismatched = await stage()
        XCTAssertTrue(mismatched.fetchRequests().isEmpty)
        store.historicalDataResult = ["paid", "other-user", "other-project", "other-route"].map {
            .init(id: $0, originalId: $0, productId: "coins", jws: "verified-" + $0)
        }
        migrate()
        let afterOptIn = await stage()
        XCTAssertEqual(afterOptIn.fetchRequests().compactMap(\.transactionId), ["paid"])
        afterOptIn.remove(try XCTUnwrap(afterOptIn.fetchRequests().first))
        let nextLaunch = await stage()
        XCTAssertTrue(nextLaunch.fetchRequests().isEmpty)
        XCTAssertEqual(source.data(forKey: mixed), raw)
    }

    func testReal618QueueShapesTransferExactVerifiedTransactionsOnlyOnce() async throws {
        let coins = try request("0", product: "test.consumable")
        let lifetime = try request("1", product: "test.lifetime")
        let failed = try archive(["1": lifetime])
        let offline = try archive([try request("2", product: "other", route: "init"), coins, lifetime])
        for defaults in [host, mirror] {
            defaults.set(failed, forKey: keyed)
            defaults.set(offline, forKey: mixed)
        }

        // Finished consumables may be absent from Transaction.all.
        store.historicalDataResult = [
            .init(id: "1", originalId: "1", productId: "test.lifetime", jws: "verified-1"),
            .init(id: "2", originalId: "2", productId: "other", jws: "verified-2")
        ]
        let first = await stage()
        XCTAssertEqual(first.fetchRequests().compactMap(\.transactionId), ["1"])
        let report = try XCTUnwrap(first.fetchRequests().first)
        XCTAssertEqual(report.purchaseUserId, "buyer")
        XCTAssertTrue(report.url.hasSuffix("/v4/users/buyer/purchases"))
        let body = try JSONSerialization.jsonObject(with: XCTUnwrap(report.body)) as? [String: Any]
        XCTAssertEqual((body?["store_data"] as? [String: Any])?["receipt"] as? String, "verified-1")
        XCTAssertNil(body?["access_token"])
        XCTAssertNil(body?["receipt"])
        first.remove(report)

        store.historicalDataResult.append(.init(id: "0", originalId: "0", productId: "test.consumable", jws: "verified-0"))
        let second = await stage()
        XCTAssertEqual(second.fetchRequests().compactMap(\.transactionId), ["0"])
        second.remove(try XCTUnwrap(second.fetchRequests().first))
        let third = await stage()
        XCTAssertTrue(third.fetchRequests().isEmpty)
        XCTAssertEqual(store.historicalDataCallsCount, 2)
        for defaults in [host, mirror] {
            XCTAssertEqual(defaults.data(forKey: keyed), failed)
            XCTAssertEqual(defaults.data(forKey: mixed), offline)
        }
    }

    func testStagingRechecksDenialsAndOwnershipAsEachCandidateIsReached() async throws {
        let ids = ["first", "denied", "transferred"]
        host.set(try archive(ids.map { try request($0, product: "coins") }), forKey: mixed)
        store.historicalDataResult = ids.map { .init(id: $0, originalId: $0, productId: "coins", jws: "verified") }
        let migration = LegacyPurchaseReportMigration(host: host, mirror: mirror, apiKey: "project", userId: "buyer")
        let access = TransactionAccess(localStorage: MockLocalStorage())
        let service = MockPurchasesService()
        service.onEnqueueForUserCreation = { id in
            guard id == "first" else { return }
            access.reject("denied")
            access.confirm("transferred", ownerId: "other")
        }

        await migration.stage(store: store, service: service, queue: MockRequestsStorage(), access: access, gate: TransactionReportsGate())
        XCTAssertEqual(service.pendingPurchases.compactMap(\.transaction.id), ["first"])
    }

    func testLivePaymentAcceptedBetweenLegacyEnqueueAndReadDoesNotRepeatOnRelaunch() async throws {
        host.set("buyer", forKey: LegacyDefaults.userIdKey)
        host.set(try archive(["1": request("1", product: "coins")]), forKey: keyed)
        let transaction = Qonversion.Transaction(id: "1", originalId: "1", productId: "coins", jws: "proof")
        store.historicalDataResult = [transaction]
        let network = StubNetworkProvider()
        network.stub("POST", "/v4/users/buyer/purchases", body: #"{"user_id":"buyer"}"#)
        network.stub("POST", "/v4/users", body: #"{"id":"buyer","created_at":"2026-07-27T10:00:00Z","environment":"prod"}"#)
        let assembly = QonversionAssembly(apiKey: "project", userDefaults: host)
        assembly.servicesAssembly.networkProviderOverride = network
        let misc = assembly.servicesAssembly.miscAssembly
        let gate = misc.transactionReportsGate()
        let access = TransactionAccess(localStorage: misc.localStorage())
        let queue = misc.requestsStorage()
        let live = assembly.servicesAssembly.purchasesService()
        let migration = LegacyPurchaseReportMigration(host: host, mirror: mirror, apiKey: "project", userId: "buyer")
        let interleaved = MockPurchasesService()
        let claim = try XCTUnwrap(gate.tryTake("1"))
        let enqueued = XCTestExpectation(description: "Legacy row persisted")
        let accepted = DispatchSemaphore(value: 0)
        interleaved.onEnqueueForUserCreation = { _ in
            live.enqueueForUserCreation(transaction, userId: "buyer", options: nil, trigger: .handleStoreKit2Transactions)
            XCTAssertEqual(queue.fetchRequests().compactMap(\.transactionId), ["1"])
            enqueued.fulfill()
            XCTAssertEqual(accepted.wait(timeout: .now() + 5), .success)
        }
        let staging = Task.detached {
            await migration.stage(store: self.store, service: interleaved, queue: queue, access: access, gate: gate) { _, id in gate.wasReported(id) }
        }
        try await requireCheckpoint(enqueued)
        _ = try await live.send(transaction, userId: "buyer")
        XCTAssertTrue(queue.fetchRequests().isEmpty)
        accepted.signal()
        _ = await staging.value
        access.confirm("1", ownerId: "buyer")
        gate.markDelivered(claim)

        let next = QonversionAssembly(apiKey: "project", userDefaults: host)
        let wrapper = MockStoreKit2Wrapper()
        wrapper.fetchAllResult = [transaction]
        next.servicesAssembly.storeKitWrapperOverride = wrapper
        next.servicesAssembly.networkProviderOverride = network
        try await requireReplayCompletion(next.replayStoredRequests())
        XCTAssertEqual(network.recordedRequests("POST", "/v4/users/buyer/purchases").count, 1)
    }

    func testMissingLegacyRowWithoutMatchingPaymentAcknowledgmentRetriesOnRelaunch() async throws {
        host.set(try archive(["1": request("1", product: "coins")]), forKey: keyed)
        store.historicalDataResult = [.init(id: "1", originalId: "1", productId: "coins", jws: "proof")]
        let migration = LegacyPurchaseReportMigration(host: host, mirror: mirror, apiKey: "project", userId: "buyer")
        let gate = TransactionReportsGate()
        let service = MockPurchasesService()
        service.onEnqueueForUserCreation = { _ in
            gate.acknowledgeLivePayment("1", userId: "other")
            gate.acknowledgeLivePayment("2", userId: "buyer")
        }
        let access = TransactionAccess(localStorage: MockLocalStorage())
        let added = await migration.stage(store: store, service: service, queue: MockRequestsStorage(), access: access, gate: gate)
        XCTAssertTrue(added.isEmpty)
        let retry = await stage()
        XCTAssertEqual(retry.fetchRequests().compactMap(\.transactionId), ["1"])
    }

    func testOriginalPaymentUsesTheActiveAccountsMirrorAndPreservesBothUIDsForSharedTransactions() async throws {
        mirror.set("buyer", forKey: LegacyDefaults.userIdKey)
        mirror.set(try archive([
            request("owned", product: "coins", uid: "original"),
            request("ambiguous", product: "coins", uid: "original")
        ]), forKey: mixed)
        host.set(try archive(["ambiguous": request("ambiguous", product: "coins")]), forKey: keyed)
        store.historicalDataResult = ["owned", "ambiguous"].map {
            .init(id: $0, originalId: $0, productId: "coins", jws: "verified-" + $0)
        }
        let migration = LegacyPurchaseReportMigration(host: host, mirror: mirror, apiKey: "project",
                                                      userId: "buyer", originalUserId: "original")
        let misc = MiscAssembly(apiKey: "project", userDefaults: host, internalConfig: InternalConfig(userId: "buyer"))
        let services = ServicesAssembly(apiKey: "project", miscAssembly: misc)
        misc.servicesAssembly = services
        let queue = misc.requestsStorage()
        let added = await migration.stage(store: store, service: services.purchasesService(), queue: queue,
                                          access: TransactionAccess(localStorage: misc.localStorage()), gate: misc.transactionReportsGate())
        XCTAssertEqual(added, ["owned": ["original"], "ambiguous": ["original", "buyer"]])
        XCTAssertEqual(queue.fetchRequests().filter(\.legacyReportOnly).compactMap(\.purchaseUserId).sorted(), ["buyer", "original"])
    }

    func testLaunchReplaysEachLegacyPaymentForItsArchivedOwnerAfterAUserCreationOutage() async throws {
        try await checkReplayAfterOutage(switched: true)
    }

    func testLaunchReplaysBothQueuesAsV4AfterAUserCreationOutage() async throws {
        try await checkReplayAfterOutage(switched: false)
    }

    private func checkReplayAfterOutage(switched: Bool) async throws {
        let owner = switched ? "original" : "buyer"
        if switched { host.set(owner, forKey: "com.qonversion.keys.originalUserID") }
        host.set("buyer", forKey: LegacyDefaults.userIdKey)
        host.set(try archive(["1": request("1", product: "test.lifetime", uid: owner)]), forKey: keyed)
        host.set(try archive([
            request("0", product: "test.consumable", uid: owner),
            request("2", product: "test.lifetime"),
            request("3", product: "test.lifetime", uid: "foreign"),
            request("4", product: "test.lifetime", uid: "original", key: "foreign", bearer: "foreign")
        ]), forKey: mixed)
        let wrapper = MockStoreKit2Wrapper()
        wrapper.fetchAllResult = [
            .init(id: "2", originalId: "2", productId: "test.lifetime", jws: "verified-2"),
            .init(id: "3", originalId: "3", productId: "test.lifetime", jws: "verified-3"),
            .init(id: "4", originalId: "4", productId: "test.lifetime", jws: "verified-4"),
            .init(id: "1", originalId: "1", productId: "test.lifetime", jws: "verified-1"),
            .init(id: "0", originalId: "0", productId: "test.consumable", jws: "verified-0")
        ]

        func launch(offline: Bool) async throws -> StubNetworkProvider {
            let network = StubNetworkProvider()
            network.stub("POST", "/v4/users", status: offline ? 503 : 200,
                         body: #"{"id":"buyer","created_at":"2026-07-27T10:00:00Z","environment":"prod"}"#)
            network.stub("POST", "/v4/users/buyer/purchases", body: #"{"user_id":"buyer"}"#)
            network.stub("POST", "/v4/users/original/purchases", body: #"{"user_id":"original"}"#)
            network.stub("POST", "/v4/devices")
            let assembly = QonversionAssembly(apiKey: "project", userDefaults: host)
            assembly.servicesAssembly.storeKitWrapperOverride = wrapper
            assembly.servicesAssembly.networkProviderOverride = network
            let queue = assembly.servicesAssembly.miscAssembly.requestsStorage()
            let auxiliary = StoredRequest(url: "https://api/v4/devices", method: "POST", body: nil, dedupKey: "createDevice-test")
            queue.append(auxiliary)
            try await requireReplayCompletion(assembly.replayStoredRequests())
            XCTAssertFalse(queue.fetchRequests().contains(auxiliary))
            XCTAssertEqual(queue.fetchRequests().compactMap(\.transactionId).sorted(), offline ? ["0", "1", "2"] : [])
            XCTAssertTrue(network.recordedRequests("POST", "/v1/user/purchase").isEmpty)
            return network
        }

        let outage = try await launch(offline: true)
        XCTAssertEqual(outage.recordedRequests("POST", "/v4/users").count, switched ? 2 : 1)
        XCTAssertEqual(outage.recordedRequests("POST", "/v4/devices").count, 1)
        XCTAssertTrue(outage.recordedRequests("POST", "/v4/users/*/purchases").isEmpty)
        let recovered = try await launch(offline: false)
        func ids(_ uid: String) throws -> [String] {
            try recovered.recordedRequests("POST", "/v4/users/\(uid)/purchases").map {
                let body = try JSONSerialization.jsonObject(with: XCTUnwrap($0.httpBody)) as? [String: Any]
                let data = body?["store_data"] as? [String: Any]
                return try XCTUnwrap(data?["transaction_id"] as? String)
            }.sorted()
        }
        XCTAssertEqual(try ids("buyer"), switched ? ["2"] : ["0", "1", "2"])
        XCTAssertEqual(try ids("original"), switched ? ["0", "1"] : [])
        XCTAssertEqual(host.string(forKey: UserServiceStorageKeys.userIdKey.rawValue), "buyer")
        let again = try await launch(offline: false)
        XCTAssertTrue(again.recordedRequests("POST", "/v4/users/*/purchases").isEmpty)
    }

    func testConflictsForeignDataAndMissingProofStayArchived() async throws {
        let archived = try archive([
            request("1", product: "coins", uid: "other"), request("2", product: "coins", key: "another"),
            request("3", product: "coins", debug: true), request("4", product: "coins", bearer: "another"),
            request("5", product: "other"), request("6", product: "coins"), request("7", product: "coins"),
            request("8", product: "coins"), request("9", product: "coins"), request("9", product: "conflict")
        ])
        host.set(archived, forKey: mixed)
        mirror.set("other", forKey: LegacyDefaults.userIdKey)
        mirror.set(try archive(["10": request("10", product: "coins")]), forKey: keyed)
        host.set(try archive(["mismatch": request("11", product: "coins")]), forKey: keyed)
        for number in 1...11 {
            let id = String(number)
            let originalId = number == 6 ? "foreign" : id
            let transaction = Qonversion.Transaction(id: id, originalId: originalId, productId: "coins",
                                                     jws: number == 7 ? nil : "proof", revocationDate: number == 8 ? Date() : nil)
            store.historicalDataResult.append(transaction)
        }
        let queue = await stage()
        XCTAssertTrue(queue.fetchRequests().isEmpty)
        XCTAssertEqual(host.data(forKey: mixed), archived)
    }

    func testLegacyDebugKeyRequiresTheEffectiveProjectInTheHeaderAndConfiguration() async throws {
        mirror.set(try archive([request("1", product: "coins", debug: true, bearer: "test_project")]), forKey: mixed)
        store.historicalDataResult = [.init(id: "1", originalId: "1", productId: "coins", jws: "proof")]
        let production = await stage()
        XCTAssertTrue(production.fetchRequests().isEmpty)
        let sandbox = Qonversion.Configuration(projectKey: "project", launchMode: .analytics, environment: .sandbox)
        let debug = await stage(apiKey: sandbox.apiKey)
        XCTAssertEqual(debug.fetchRequests().compactMap(\.transactionId), ["1"])
    }
}
