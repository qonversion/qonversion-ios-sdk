import XCTest
@testable import Qonversion

final class DefaultSuiteMigrationTests: XCTestCase {

    private var source: UserDefaults!
    private var destination: UserDefaults!

    override func setUp() {
        super.setUp()
        source = TestDefaults.makeIsolated("migration-source")
        destination = TestDefaults.makeIsolated("migration-destination")
    }

    private final class ObservedDefaults: UserDefaults, @unchecked Sendable {
        var beforeFirstRemoval: (() -> Void)?
        var droppedWriteKey: String?

        override func set(_ value: Any?, forKey defaultName: String) {
            guard defaultName != droppedWriteKey else { return }
            super.set(value, forKey: defaultName)
        }

        override func removeObject(forKey defaultName: String) {
            let observer = beforeFirstRemoval
            beforeFirstRemoval = nil
            observer?()
            super.removeObject(forKey: defaultName)
        }
    }

    func testAllCopiesExistBeforeAnInterruptionCanEraseTheSourceIdentity() throws {
        let suite = "migration-interruption-" + UUID().uuidString
        let observed = try XCTUnwrap(ObservedDefaults(suiteName: suite))
        defer { observed.removePersistentDomain(forName: suite) }
        let uid = "qonversion.keys.userId"
        let queue = SDKStorageKeys.requests(forApiKey: "project")
        observed.set("buyer", forKey: uid)
        observed.set("project", forKey: SDKStorageKeys.apiKey)
        observed.set(Data("paid".utf8), forKey: queue)
        observed.beforeFirstRemoval = {
            XCTAssertEqual(self.destination.string(forKey: uid), "buyer")
            XCTAssertEqual(self.destination.string(forKey: SDKStorageKeys.apiKey), "project")
            XCTAssertEqual(self.destination.data(forKey: queue), Data("paid".utf8))
        }

        DefaultSuiteMigration(source: observed, destination: destination).move(keys: [uid, queue, SDKStorageKeys.apiKey])
        XCTAssertNil(observed.beforeFirstRemoval)
        XCTAssertNil(observed.object(forKey: queue))
    }

    func testDroppedOrdinaryWriteRetainsCompleteSourceUntilRetry() throws {
        let suite = "migration-refused-" + UUID().uuidString
        let observed = try XCTUnwrap(ObservedDefaults(suiteName: suite))
        defer { observed.removePersistentDomain(forName: suite) }
        let uid = UserServiceStorageKeys.userIdKey.rawValue
        let cache = "qonversion.keys.entitlements"
        let queue = SDKStorageKeys.requests(forApiKey: "project")
        let keys = [cache, uid, SDKStorageKeys.apiKey, queue]
        source.set("project", forKey: SDKStorageKeys.apiKey)
        source.set("buyer", forKey: uid)
        source.set(Data("grants".utf8), forKey: cache)
        source.set(try JSONEncoder().encode([report("paid")]), forKey: queue)
        let snapshot = source.dictionaryWithValues(forKeys: keys)
        let migration = DefaultSuiteMigration(source: source, destination: observed)
        observed.droppedWriteKey = cache
        migration.move(keys: keys)
        XCTAssertEqual(source.dictionaryWithValues(forKeys: keys) as NSDictionary, snapshot as NSDictionary)

        observed.droppedWriteKey = nil
        migration.move(keys: keys)
        XCTAssertEqual(observed.dictionaryWithValues(forKeys: keys) as NSDictionary, snapshot as NSDictionary)
        for key in keys { XCTAssertNil(source.object(forKey: key)) }
    }

    func testFailedStandardIdentityCopyKeepsTheOriginalBuyerUntilRelaunch() throws {
        let suite = "migration-before-adoption-" + UUID().uuidString
        let destination = try XCTUnwrap(ObservedDefaults(suiteName: suite))
        defer { destination.removePersistentDomain(forName: suite) }
        let source = TestDefaults.makeIsolated()
        source.set("buyer", forKey: LegacyDefaults.userIdKey)
        source.set("anonymous", forKey: "com.qonversion.keys.originalUserID")
        source.set("account", forKey: "com.qonversion.keys.identityUserID")
        let storage = LocalStorage(userDefaults: destination, encoder: JSONEncoder(), decoder: JSONDecoder())
        func launch() -> InternalConfig {
            let config = InternalConfig(userId: "")
            let keys = SDKStorageKeys.defaultSuiteMigrationKeys(currentApiKey: "project", standardDefaults: source)
            DefaultSuiteMigration(source: source, destination: destination)
                .move(keys: keys, legacyProject: "project", internalConfig: config)
            let misc = MiscAssembly(apiKey: "project", userDefaults: destination, internalConfig: config)
            _ = ApiKeyChangeCleaner(localStorage: storage, logger: misc.loggerWrapper()).run(apiKey: "project")
            _ = UserService(requestProcessor: MockRequestProcessor(), localStorage: storage, internalConfig: config, legacyDefaults: nil)
            return config
        }
        destination.droppedWriteKey = LegacyDefaults.userIdKey
        let first = launch()
        XCTAssertEqual(first.userId, "buyer")
        XCTAssertEqual(first.pendingLegacyAccount?.original, "anonymous")
        XCTAssertEqual(first.pendingLegacyAccount?.external, "account")
        XCTAssertEqual(source.string(forKey: LegacyDefaults.userIdKey), "buyer")
        XCTAssertFalse(destination.bool(forKey: LegacyDefaults.migrationCompleteKey))
        XCTAssertNil(destination.string(forKey: UserServiceStorageKeys.userIdKey.rawValue))
        destination.droppedWriteKey = nil
        XCTAssertEqual(launch().userId, "buyer")
        XCTAssertTrue(destination.bool(forKey: LegacyDefaults.migrationCompleteKey))
        XCTAssertEqual(destination.string(forKey: UserServiceStorageKeys.originalUserIdKey.rawValue), "anonymous")
        XCTAssertEqual(destination.string(forKey: UserServiceStorageKeys.externalIdentityKey.rawValue), "account")
    }

    func testSameBuyerAfterFailedIdentityTransferCanResumeMatchingArchives() throws {
        let suite = "migration-pending-" + UUID().uuidString
        let target = try XCTUnwrap(ObservedDefaults(suiteName: suite))
        defer { target.removePersistentDomain(forName: suite) }
        let mapping = "com.qonversion.keys.products.permissions.relation"
        let data = try NSKeyedArchiver.archivedData(withRootObject: ["pro": ["vip"]], requiringSecureCoding: false)
        source.set("buyer", forKey: LegacyDefaults.userIdKey)
        source.set(data, forKey: mapping)
        let archive = try NSKeyedArchiver.archivedData(withRootObject: [NSURLRequest](), requiringSecureCoding: false)
        source.set(archive, forKey: LegacyPurchaseReportMigration.keyed)
        let keys = SDKStorageKeys.defaultSuiteMigrationKeys(currentApiKey: "project", standardDefaults: source)
        let migration = DefaultSuiteMigration(source: source, destination: target)
        target.droppedWriteKey = LegacyDefaults.userIdKey
        migration.move(keys: keys, legacyProject: "project", internalConfig: InternalConfig(userId: ""))
        XCTAssertEqual(source.data(forKey: LegacyPurchaseReportMigration.keyed), archive)
        target.droppedWriteKey = nil
        target.set("project", forKey: SDKStorageKeys.apiKey)
        target.set("buyer", forKey: UserServiceStorageKeys.userIdKey.rawValue)
        target.set("buyer", forKey: UserServiceStorageKeys.originalUserIdKey.rawValue)
        target.set(true, forKey: LegacyDefaults.migrationCompleteKey)
        migration.move(keys: keys, legacyProject: "project")
        XCTAssertEqual(target.data(forKey: mapping), data)
        XCTAssertNil(target.dictionary(forKey: "qonversion.keys.legacyArchiveRetry"))
    }

    func testInterruptedCacheCopyBeforeAccountAdoption() throws {
        let grants = "com.qonversion.keys.entitlements"
        let mapping = "com.qonversion.keys.products.permissions.relation"
        let clock = "com.qonversion.keys.permissions.timestamp"
        let archiver = NSKeyedArchiver(requiringSecureCoding: false)
        archiver.setClassName("QONEntitlement", for: LegacyArchivedEntitlement.self)
        archiver.encode(["vip": LegacyArchivedEntitlement(entitlementID: "vip")], forKey: NSKeyedArchiveRootObjectKey)
        archiver.finishEncoding()
        for failed in [grants, clock, mapping] {
            let suite = "migration-cache-" + UUID().uuidString
            let observed = try XCTUnwrap(ObservedDefaults(suiteName: suite))
            defer { observed.removePersistentDomain(forName: suite) }
            let source = TestDefaults.makeIsolated()
            source.set("buyer", forKey: LegacyDefaults.userIdKey)
            source.set(archiver.encodedData, forKey: grants)
            source.set(123.5, forKey: clock)
            source.set(try NSKeyedArchiver.archivedData(withRootObject: ["coins": ["vip"]], requiringSecureCoding: false), forKey: mapping)
            let keys = SDKStorageKeys.defaultSuiteMigrationKeys(currentApiKey: "project", standardDefaults: source)
            let migration = DefaultSuiteMigration(source: source, destination: observed)
            func launch() -> LocalStorage {
                migration.move(keys: keys, legacyProject: "project")
                let misc = MiscAssembly(apiKey: "project", userDefaults: observed, internalConfig: InternalConfig(userId: ""))
                let services = ServicesAssembly(apiKey: "project", miscAssembly: misc, legacyDefaults: nil)
                misc.servicesAssembly = services
                _ = ApiKeyChangeCleaner(localStorage: misc.localStorage(), logger: misc.loggerWrapper()).run(apiKey: "project")
                LegacyEntitlementsMigration(localStorage: misc.localStorage(), logger: misc.loggerWrapper(),
                                            legacyDefaults: nil, hostDefaults: observed).run(apiKey: "project")
                _ = services.userService()
                return misc.localStorage()
            }
            observed.droppedWriteKey = failed
            migration.move(keys: keys, legacyProject: "project")
            observed.droppedWriteKey = nil
            let archive = failed == mapping ? mapping : grants
            let restored = launch()
            XCTAssertNil(source.object(forKey: archive))
            XCTAssertNil(observed.object(forKey: archive))
            let cache = try restored.object(forKey: "qonversion.keys.entitlements", dataType: [String: Qonversion.Entitlement].self)
            XCTAssertEqual(cache?["vip"]?.active, true)
            XCTAssertEqual(restored.double(forKey: "qonversion.keys.entitlementsBackendTimestamp"), 123.5)
            let relations = try restored.object(forKey: "qonversion.keys.productsPermissions", dataType: [String: [String]].self)
            XCTAssertEqual(relations, ["coins": ["vip"]])
        }
    }

    func testRefusedLegacyCacheCopyRetriesAfterAccountAdoptionWithoutAMirror() throws {
        let grants = "com.qonversion.keys.entitlements"
        let mapping = "com.qonversion.keys.products.permissions.relation"
        let clock = "com.qonversion.keys.permissions.timestamp"
        let archiver = NSKeyedArchiver(requiringSecureCoding: false)
        archiver.setClassName("QONEntitlement", for: LegacyArchivedEntitlement.self)
        archiver.encode(["vip": LegacyArchivedEntitlement(entitlementID: "vip")], forKey: NSKeyedArchiveRootObjectKey)
        archiver.finishEncoding()
        for failed in [grants, clock, mapping] {
            let suite = "migration-cache-" + UUID().uuidString
            let observed = try XCTUnwrap(ObservedDefaults(suiteName: suite))
            defer { observed.removePersistentDomain(forName: suite) }
            let source = TestDefaults.makeIsolated()
            source.set("buyer", forKey: LegacyDefaults.userIdKey)
            source.set(archiver.encodedData, forKey: grants)
            source.set(123.5, forKey: clock)
            source.set(try NSKeyedArchiver.archivedData(withRootObject: ["coins": ["vip"]], requiringSecureCoding: false), forKey: mapping)
            let keys = SDKStorageKeys.defaultSuiteMigrationKeys(currentApiKey: "project", standardDefaults: source)
            let migration = DefaultSuiteMigration(source: source, destination: observed)
            func launch() -> LocalStorage {
                migration.move(keys: keys, legacyProject: "project")
                let misc = MiscAssembly(apiKey: "project", userDefaults: observed, internalConfig: InternalConfig(userId: ""))
                let services = ServicesAssembly(apiKey: "project", miscAssembly: misc, legacyDefaults: nil)
                misc.servicesAssembly = services
                _ = ApiKeyChangeCleaner(localStorage: misc.localStorage(), logger: misc.loggerWrapper()).run(apiKey: "project")
                LegacyEntitlementsMigration(localStorage: misc.localStorage(), logger: misc.loggerWrapper(),
                                            legacyDefaults: nil, hostDefaults: observed).run(apiKey: "project")
                _ = services.userService()
                return misc.localStorage()
            }
            observed.droppedWriteKey = failed
            _ = launch()
            XCTAssertTrue(observed.bool(forKey: LegacyDefaults.migrationCompleteKey))
            let archive = failed == mapping ? mapping : grants
            let saved = try XCTUnwrap(source.data(forKey: archive))
            observed.droppedWriteKey = nil
            observed.set("different", forKey: UserServiceStorageKeys.userIdKey.rawValue)
            migration.move(keys: keys, legacyProject: "project")
            XCTAssertNil(observed.data(forKey: archive))
            observed.set("buyer", forKey: UserServiceStorageKeys.userIdKey.rawValue)
            observed.set("different", forKey: SDKStorageKeys.apiKey)
            migration.move(keys: keys, legacyProject: "different")
            XCTAssertNil(observed.data(forKey: archive))
            observed.set("project", forKey: SDKStorageKeys.apiKey)
            source.set(Data([1, 2, 3]), forKey: archive)
            migration.move(keys: keys, legacyProject: "project")
            XCTAssertNil(observed.data(forKey: archive))
            source.set(saved, forKey: archive)
            let restored = launch()
            XCTAssertNil(source.object(forKey: archive))
            XCTAssertNil(observed.object(forKey: archive))
            let cache = try restored.object(forKey: "qonversion.keys.entitlements", dataType: [String: Qonversion.Entitlement].self)
            XCTAssertEqual(cache?["vip"]?.active, true)
            XCTAssertEqual(restored.double(forKey: "qonversion.keys.entitlementsBackendTimestamp"), 123.5)
            let relations = try restored.object(forKey: "qonversion.keys.productsPermissions", dataType: [String: [String]].self)
            XCTAssertEqual(relations, ["coins": ["vip"]])
        }
    }

    func testDefaultLaunchKeepsTheOriginalAccountWhenAnInterruptedQueueCopyCannotDecode() throws {
        let standard = UserDefaults.standard
        let sdk = QonversionDefaults.resolve(nil)
        let uid = UserServiceStorageKeys.userIdKey.rawValue
        let original = UserServiceStorageKeys.originalUserIdKey.rawValue
        let queue = SDKStorageKeys.requests(forApiKey: "project")
        let keys = SDKStorageKeys.defaultSuiteMigrationKeys(currentApiKey: "project", standardDefaults: standard)
        let saved = keys.map { standard.object(forKey: $0) }
        let savedSuite = sdk.persistentDomain(forName: QonversionDefaults.suiteName)
        sdk.removePersistentDomain(forName: QonversionDefaults.suiteName)
        defer {
            sdk.removePersistentDomain(forName: QonversionDefaults.suiteName)
            if let savedSuite { sdk.setPersistentDomain(savedSuite, forName: QonversionDefaults.suiteName) }
            for (key, value) in zip(keys, saved) { standard.set(value, forKey: key) }
        }
        for key in keys { standard.removeObject(forKey: key) }
        standard.set("project", forKey: SDKStorageKeys.apiKey)
        standard.set("buyer", forKey: uid)
        standard.set("anonymous", forKey: original)
        let unknown = Data("unknown-queue-format".utf8)
        standard.set(unknown, forKey: queue)
        // A previous migration stopped after copying the queue but before the UID.
        sdk.set(unknown, forKey: queue)

        let launch = QonversionAssembly(apiKey: "project", userDefaults: nil)
        XCTAssertEqual(launch.servicesAssembly.miscAssembly.internalConfig.userId, "buyer")
        XCTAssertEqual(sdk.string(forKey: original), "anonymous")
        XCTAssertEqual(sdk.data(forKey: queue), unknown)
        XCTAssertEqual(standard.data(forKey: queue), unknown)
        XCTAssertEqual(standard.string(forKey: uid), "buyer")

        let valid = try JSONEncoder().encode([report("paid")])
        standard.set(valid, forKey: queue)
        sdk.removeObject(forKey: queue)
        _ = QonversionAssembly(apiKey: "project", userDefaults: nil)
        XCTAssertEqual(sdk.data(forKey: queue), valid)
        XCTAssertNil(standard.object(forKey: queue))
    }

    private func prepareQueues() -> (String, [String]) {
        for defaults in [source!, destination!] {
            defaults.set("project", forKey: SDKStorageKeys.apiKey)
            defaults.set("buyer", forKey: "qonversion.keys.userId")
        }
        let keys = SDKStorageKeys.defaultSuiteMigrationKeys(currentApiKey: "project", standardDefaults: source)
        return (SDKStorageKeys.requests(forApiKey: "project"), keys)
    }

    private func report(_ id: String, user: String = "buyer", attempt: Int = 1, legacy: Bool = false,
                        trigger: RequestTrigger = .purchase) -> StoredRequest {
        StoredRequest(url: "https://api/v4/users/\(user)/purchases", method: "POST",
                      body: Data("proof-\(id)-\(attempt)".utf8), dedupKey: "createPurchase-\(user)-\(id)",
                      trigger: trigger.rawValue, attempt: attempt, transactionId: legacy ? nil : id, requiresUserCreation: true)
    }

    func testQueueMergePreservesLaterRetryAndItsStatusWithoutReplacingTheProof() {
        let (key, keys) = prepareQueues()
        let old = RequestsStorage(userDefaults: source, storeKey: key)
        let current = RequestsStorage(userDefaults: destination, storeKey: key)
        let early = StoredRequest.Retry(after: Date(timeIntervalSinceReferenceDate: 900_000_000), status: 503)
        let late = StoredRequest.Retry(after: early.after.addingTimeInterval(60), status: 429)
        var expected: [StoredRequest] = []
        for id in ["source-later", "destination-later", "new-retry"] {
            var a = report(id)
            var b = report(id, attempt: 3)
            a.retry = id == "destination-later" ? early : late
            if id != "new-retry" { b.retry = id == "destination-later" ? late : early }
            old.append(a)
            current.append(b)
            b.retry = late
            expected.append(b)
        }
        // The same UID and transaction can have a separate restore deadline.
        var restore = report("source-later", trigger: .restore)
        restore.retry = early
        old.append(restore)
        expected.append(restore)

        DefaultSuiteMigration(source: source, destination: destination).move(keys: keys)

        XCTAssertEqual(current.fetchRequests(), expected)
        XCTAssertNil(source.object(forKey: key))
    }

    func testOverlappingQueuesRetainDistinctPaymentsAndDoNotReplayDuplicatesAfterInterruption() throws {
        let (key, keys) = prepareQueues()
        let old = RequestsStorage(userDefaults: source, storeKey: key)
        let current = RequestsStorage(userDefaults: destination, storeKey: key)
        old.append(report("only-source"))
        old.append(report("both", legacy: true))
        old.append(report("both", user: "previous"))
        current.append(report("only-destination"))
        current.append(report("both", attempt: 3))
        let original = try XCTUnwrap(source.data(forKey: key))
        let migration = DefaultSuiteMigration(source: source, destination: destination)
        let expected = [report("only-destination"), report("both", attempt: 3), report("only-source"), report("both", user: "previous")]

        migration.move(keys: keys)
        XCTAssertEqual(current.fetchRequests(), expected)
        XCTAssertNil(source.object(forKey: key))

        // A crash between the copy and removal leaves both copies on disk.
        _ = prepareQueues()
        source.set(original, forKey: key)
        migration.move(keys: keys)
        XCTAssertEqual(current.fetchRequests(), expected)
        XCTAssertNil(source.object(forKey: key))
    }

    func testQueueMergePreservesAllOperationsForOnePaymentEvenAfterInterruption() throws {
        let (key, keys) = prepareQueues()
        let current = RequestsStorage(userDefaults: destination, storeKey: key)
        let payment = report("tx", attempt: 4)
        let restore = report("tx", trigger: .restore)
        let history = report("tx", legacy: true, trigger: .syncHistoricalData)
        let original = try JSONEncoder().encode([restore, history])
        current.append(payment)

        let migration = DefaultSuiteMigration(source: source, destination: destination)
        for _ in 0..<2 {
            _ = prepareQueues()
            source.set(original, forKey: key)
            migration.move(keys: keys)
            XCTAssertEqual(current.fetchRequests(), [payment, restore, history])
            XCTAssertNil(source.object(forKey: key))
        }
    }

    func testQueueMergeRecognizesDifferentPaymentTriggersAsOneOperation() throws {
        let (key, keys) = prepareQueues()
        let current = RequestsStorage(userDefaults: destination, storeKey: key)
        let payment = report("tx", attempt: 3, trigger: .handleStoreKit2Transactions)
        current.append(payment)
        let launch = report("tx", legacy: true, trigger: .initialization)
        source.set(try JSONEncoder().encode([launch]), forKey: key)

        DefaultSuiteMigration(source: source, destination: destination).move(keys: keys)
        XCTAssertEqual(current.fetchRequests(), [payment])
        XCTAssertNil(source.object(forKey: key))
    }

    func testDuplicateReportCarriesUserCreationIntoAnOtherwiseUnchangedDestination() {
        let (key, keys) = prepareQueues()
        let old = RequestsStorage(userDefaults: source, storeKey: key)
        let current = RequestsStorage(userDefaults: destination, storeKey: key)
        old.append(report("tx"))
        let expected = report("tx", attempt: 4)
        current.append(StoredRequest(url: expected.url, method: expected.method, body: expected.body,
                                     dedupKey: expected.dedupKey, trigger: expected.trigger, attempt: 4, transactionId: "tx"))
        DefaultSuiteMigration(source: source, destination: destination).move(keys: keys)
        XCTAssertEqual(current.fetchRequests(), [expected])
        XCTAssertNil(source.object(forKey: key))
    }

    private func auxiliary(_ key: String?, _ payload: String, attempt: Int = 1) -> StoredRequest {
        let endpoint = key?.hasPrefix("appleSearchAds-") == true ? "attribution" : "device"
        return StoredRequest(url: "https://api/v4/users/buyer/\(endpoint)", method: "POST",
                             body: Data(payload.utf8), dedupKey: key, trigger: "Initialization", attempt: attempt)
    }

    func testAuxiliaryMergeRetainsSourceOnlyRequestsAndDestinationUpdatesAfterInterruption() throws {
        let (key, keys) = prepareQueues()
        let old = RequestsStorage(userDefaults: source, storeKey: key)
        let current = RequestsStorage(userDefaults: destination, storeKey: key)
        let device = auxiliary("createDevice-buyer", "device")
        let attribution = auxiliary("appleSearchAds-buyer", "attribution", attempt: 2)
        let updated = auxiliary("updateDevice-buyer", "updated", attempt: 4)
        old.append(device)
        old.append(auxiliary("updateDevice-buyer", "old"))
        old.append(attribution)
        old.append(report("payment"))
        current.append(updated)
        let original = try XCTUnwrap(source.data(forKey: key))
        let migration = DefaultSuiteMigration(source: source, destination: destination)
        for _ in 0..<2 {
            _ = prepareQueues()
            source.set(original, forKey: key)
            migration.move(keys: keys)
            XCTAssertEqual(current.fetchRequests(), [updated, device, attribution, report("payment")])
            XCTAssertNil(source.object(forKey: key))
        }
    }

    func testUnkeyedAuxiliaryRequestsKeepTheirMultiplicityWhenResumingACopy() throws {
        let (key, keys) = prepareQueues()
        let row = auxiliary(nil, "one")
        let other = auxiliary(nil, "two")
        let current = RequestsStorage(userDefaults: destination, storeKey: key)
        current.append(row)
        let migration = DefaultSuiteMigration(source: source, destination: destination)
        for _ in 0..<2 {
            _ = prepareQueues()
            source.set(try JSONEncoder().encode([row, row, other]), forKey: key)
            migration.move(keys: keys)
            XCTAssertEqual(current.fetchRequests(), [row, row, other])
            XCTAssertNil(source.object(forKey: key))
        }
    }

    func testAuxiliaryOverflowMovesPaymentsImmediatelyAndRetriesOnlyAuxiliaryRequests() throws {
        let (key, keys) = prepareQueues()
        destination.removeObject(forKey: SDKStorageKeys.apiKey)
        destination.removeObject(forKey: UserServiceStorageKeys.userIdKey.rawValue)
        let old = RequestsStorage(userDefaults: source, storeKey: key)
        let current = RequestsStorage(userDefaults: destination, storeKey: key)
        let full = (0..<RequestsStorage.maxStoredRequests).map { auxiliary("createDevice-\($0)", "device") }
        let attribution = auxiliary("appleSearchAds-buyer", "attribution")
        old.append(attribution)
        old.append(report("payment"))
        destination.set(try JSONEncoder().encode(full), forKey: key)
        let migration = DefaultSuiteMigration(source: source, destination: destination)
        migration.move(keys: keys)
        XCTAssertEqual(old.fetchRequests(), [attribution])
        XCTAssertEqual(source.string(forKey: "qonversion.keys.userId"), "buyer")
        XCTAssertEqual(destination.string(forKey: SDKStorageKeys.apiKey), "project")
        XCTAssertEqual(destination.string(forKey: UserServiceStorageKeys.userIdKey.rawValue), "buyer")
        XCTAssertEqual(current.fetchRequests(), full + [report("payment")])

        current.remove(report("payment"))
        current.remove(full[0])
        migration.move(keys: keys)
        XCTAssertEqual(current.fetchRequests(), Array(full.dropFirst()) + [attribution])
        XCTAssertNil(source.object(forKey: key))
    }

    func testUndecodableOverlapRetainsBothOriginalQueuesAndSourceIdentity() throws {
        let (key, keys) = prepareQueues()
        let valid = try JSONEncoder().encode([report("valid")])
        let unknown = Data("unknown-queue-format".utf8)
        for (old, current) in [(valid, unknown), (unknown, valid)] {
            _ = prepareQueues()
            source.set(old, forKey: key)
            destination.set(current, forKey: key)
            DefaultSuiteMigration(source: source, destination: destination).move(keys: keys)
            XCTAssertEqual(source.data(forKey: key), old)
            XCTAssertEqual(destination.data(forKey: key), current)
            XCTAssertEqual(source.string(forKey: SDKStorageKeys.apiKey), "project")
            XCTAssertEqual(source.string(forKey: "qonversion.keys.userId"), "buyer")
        }
    }

    func testRejectedQueueWriteKeepsTheOriginalAndAllowsAnotherMigration() throws {
        let suite = "migration-refused-" + UUID().uuidString
        let observed = try XCTUnwrap(ObservedDefaults(suiteName: suite))
        defer { observed.removePersistentDomain(forName: suite) }
        destination = observed
        let (key, keys) = prepareQueues()
        let old = RequestsStorage(userDefaults: source, storeKey: key)
        let current = RequestsStorage(userDefaults: destination, storeKey: key)
        old.append(report("source"))
        current.append(report("destination"))
        let migration = DefaultSuiteMigration(source: source, destination: destination)
        observed.droppedWriteKey = key
        migration.move(keys: keys)
        XCTAssertEqual(old.fetchRequests(), [report("source")])
        XCTAssertEqual(current.fetchRequests(), [report("destination")])
        XCTAssertEqual(source.string(forKey: "qonversion.keys.userId"), "buyer")

        observed.droppedWriteKey = nil
        migration.move(keys: keys)
        XCTAssertEqual(current.fetchRequests(), [report("destination"), report("source")])
        XCTAssertNil(source.object(forKey: key))
    }

    func testMigratingWhileOtherQueueInstancesAppendKeepsEveryPayment() {
        let (key, keys) = prepareQueues()
        let old = RequestsStorage(userDefaults: source, storeKey: key)
        old.append(report("source"))
        let current = RequestsStorage(userDefaults: destination, storeKey: key)
        current.append(report("destination"))
        let reports = (0..<24).map { report("writer-\($0)") }

        DispatchQueue.concurrentPerform(iterations: reports.count + 1) { index in
            if index == reports.count {
                DefaultSuiteMigration(source: old.userDefaults, destination: current.userDefaults).move(keys: keys)
            } else {
                RequestsStorage(userDefaults: current.userDefaults, storeKey: key).append(reports[index])
            }
        }

        let expected = [report("source"), report("destination")] + reports
        XCTAssertEqual(current.fetchRequests().compactMap(\.transactionId).sorted(), expected.compactMap(\.transactionId).sorted())
        XCTAssertNil(source.object(forKey: key))
    }

    func testStandardLegacyMigrationKeepsAnAccountTogetherAndLeavesGenericHostKeysAlone() {
        let migration = DefaultSuiteMigration(source: source, destination: destination)
        let archive = "com.qonversion.keys.requests.stored.purchases"
        source.set("old", forKey: LegacyDefaults.userIdKey)
        source.set(Data([1, 2]), forKey: archive)
        source.set("host", forKey: "storedRequests")
        let keys = SDKStorageKeys.defaultSuiteMigrationKeys(currentApiKey: "app", standardDefaults: source)
        destination.set("other", forKey: LegacyDefaults.userIdKey)
        migration.move(keys: keys)
        XCTAssertNil(destination.data(forKey: archive))
        destination.removeObject(forKey: LegacyDefaults.userIdKey)
        destination.set(true, forKey: LegacyDefaults.migrationCompleteKey)
        migration.move(keys: keys)
        XCTAssertNil(destination.data(forKey: archive))
        destination.removeObject(forKey: LegacyDefaults.migrationCompleteKey)
        migration.move(keys: keys)
        XCTAssertEqual(destination.string(forKey: LegacyDefaults.userIdKey), "old")
        XCTAssertEqual(destination.data(forKey: archive), Data([1, 2]))
        XCTAssertEqual(source.string(forKey: "storedRequests"), "host")
        XCTAssertNil(source.object(forKey: LegacyDefaults.userIdKey))
    }

    func testStandardLegacyKeysAreIgnoredWhenAnotherProjectOrModernIdentityExists() {
        source.set("old", forKey: LegacyDefaults.userIdKey)
        source.set("other", forKey: SDKStorageKeys.apiKey)
        XCTAssertFalse(SDKStorageKeys.defaultSuiteMigrationKeys(currentApiKey: "app", standardDefaults: source).contains(LegacyDefaults.userIdKey))
        source.removeObject(forKey: SDKStorageKeys.apiKey)
        source.set("new", forKey: UserServiceStorageKeys.userIdKey.rawValue)
        XCTAssertFalse(SDKStorageKeys.defaultSuiteMigrationKeys(currentApiKey: "app", standardDefaults: source).contains(LegacyDefaults.userIdKey))
    }

    func testMigrationMovesOnlyAllowlistedKeys() {
        source.set("owned-value", forKey: "owned")
        source.set("host-value", forKey: "host")

        DefaultSuiteMigration(
            source: source,
            destination: destination
        ).move(keys: ["owned"])

        XCTAssertEqual(destination.string(forKey: "owned"), "owned-value")
        XCTAssertNil(source.object(forKey: "owned"))
        XCTAssertNil(destination.object(forKey: "host"))
        XCTAssertEqual(source.string(forKey: "host"), "host-value")
    }

    func testExistingDestinationValueWinsAndTheStaleSourceIsConsumed() {
        source.set("stale", forKey: "owned")
        destination.set("current", forKey: "owned")

        DefaultSuiteMigration(
            source: source,
            destination: destination
        ).move(keys: ["owned"])

        XCTAssertEqual(destination.string(forKey: "owned"), "current")
        XCTAssertNil(source.object(forKey: "owned"))
    }

    func testMigrationDoesNotCombineAccountsOrProjects() {
        let uid = "qonversion.keys.userId"
        let access = "qonversion.keys.entitlements"
        for (project, user) in [("A", "other"), ("B", "user"), ("A", nil)] {
            source.set(project, forKey: SDKStorageKeys.apiKey)
            source.set(user, forKey: uid)
            source.set("old-access", forKey: access)
            destination.set("A", forKey: SDKStorageKeys.apiKey)
            destination.set("user", forKey: uid)

            DefaultSuiteMigration(source: source, destination: destination)
                .move(keys: [uid, access, SDKStorageKeys.apiKey])

            XCTAssertNil(destination.object(forKey: access))
            XCTAssertEqual(destination.string(forKey: uid), "user")
            XCTAssertEqual(source.string(forKey: access), "old-access")
        }
    }

    func testMatchingAccountCanFillMissingValues() {
        let uid = "qonversion.keys.userId"
        for defaults in [source!, destination!] {
            defaults.set("user", forKey: uid)
            defaults.set("project", forKey: SDKStorageKeys.apiKey)
        }
        let access = "qonversion.keys.entitlements"
        source.set("matching-access", forKey: access)

        DefaultSuiteMigration(source: source, destination: destination).move(keys: [uid, access])

        XCTAssertEqual(destination.string(forKey: access), "matching-access")
        XCTAssertNil(source.object(forKey: access))
    }

    func testRunningMigrationTwiceIsHarmless() {
        source.set(["first", "second"], forKey: "owned")
        let migration = DefaultSuiteMigration(
            source: source,
            destination: destination
        )

        migration.move(keys: ["owned"])
        migration.move(keys: ["owned"])

        XCTAssertEqual(destination.stringArray(forKey: "owned"), ["first", "second"])
        XCTAssertNil(source.object(forKey: "owned"))
    }

    func testSourceOverrideSyncUsesTheLatestSourceValueWithoutConsumingIt() {
        destination.set("old", forKey: "source")
        source.set("new", forKey: "source")
        let migration = DefaultSuiteMigration(
            source: source,
            destination: destination
        )

        migration.synchronize(keys: ["source"])

        XCTAssertEqual(destination.string(forKey: "source"), "new")
        XCTAssertEqual(source.string(forKey: "source"), "new")
    }

    func testSourceOverrideSyncRemovesAStaleDestinationValueWhenSourceWasCleared() {
        destination.set("stale", forKey: "sourceVersion")
        let migration = DefaultSuiteMigration(
            source: source,
            destination: destination
        )

        migration.synchronize(keys: ["sourceVersion"])

        XCTAssertNil(destination.object(forKey: "sourceVersion"))
    }
}

extension DefaultSuiteMigrationTests {
    func testInterruptedQueueMergeResumesAfterLegacyAccountAdoption() throws {
        let suite = "migration-legacy-" + UUID().uuidString
        let observed = try XCTUnwrap(ObservedDefaults(suiteName: suite))
        defer { observed.removePersistentDomain(forName: suite) }
        destination = observed
        let key = SDKStorageKeys.requests(forApiKey: "project")
        source.set("project", forKey: SDKStorageKeys.apiKey)
        source.set("buyer", forKey: LegacyDefaults.userIdKey)
        let old = RequestsStorage(userDefaults: source, storeKey: key)
        let current = RequestsStorage(userDefaults: destination, storeKey: key)
        old.append(report("source"))
        current.append(report("destination"))
        func launch() {
            let keys = SDKStorageKeys.defaultSuiteMigrationKeys(currentApiKey: "project", standardDefaults: source)
            DefaultSuiteMigration(source: source, destination: destination).move(keys: keys, legacyProject: "project")
        }
        observed.droppedWriteKey = key
        launch()
        XCTAssertEqual(destination.string(forKey: LegacyDefaults.userIdKey), "buyer")
        XCTAssertEqual(old.fetchRequests(), [report("source")])
        observed.droppedWriteKey = nil
        destination.set(true, forKey: LegacyDefaults.migrationCompleteKey)
        destination.set("buyer", forKey: UserServiceStorageKeys.userIdKey.rawValue)
        destination.set("another", forKey: SDKStorageKeys.apiKey)
        launch()
        XCTAssertEqual(current.fetchRequests(), [report("destination")])
        destination.set("project", forKey: SDKStorageKeys.apiKey)
        launch()
        launch()
        XCTAssertEqual(current.fetchRequests(), [report("destination"), report("source")])
        XCTAssertNil(source.object(forKey: key))
    }

    func testInterruptedPaymentCopyResumesAfterAccountSwitchWithoutImportingAnotherUsersState() throws {
        let suite = "migration-switch-" + UUID().uuidString
        let observed = try XCTUnwrap(ObservedDefaults(suiteName: suite))
        defer { observed.removePersistentDomain(forName: suite) }
        destination = observed
        let (key, keys) = prepareQueues()
        let old = RequestsStorage(userDefaults: source, storeKey: key)
        let current = RequestsStorage(userDefaults: destination, storeKey: key)
        let attribution = auxiliary("appleSearchAds-buyer", "attribution")
        old.append(attribution)
        old.append(report("payment"))
        let migration = DefaultSuiteMigration(source: source, destination: destination)
        observed.droppedWriteKey = key
        migration.move(keys: keys)
        XCTAssertEqual(old.fetchRequests(), [attribution, report("payment")])
        current.clean()
        destination.set("other", forKey: UserServiceStorageKeys.userIdKey.rawValue)
        source.set("old-access", forKey: "qonversion.keys.entitlements")
        migration.move(keys: keys)
        XCTAssertEqual(old.fetchRequests(), [attribution, report("payment")])
        observed.droppedWriteKey = nil
        let full = (0..<RequestsStorage.maxStoredRequests).map { auxiliary("createDevice-\($0)", "device") }
        destination.set(try JSONEncoder().encode(full), forKey: key)
        migration.move(keys: keys)
        XCTAssertEqual(current.fetchRequests(), full + [report("payment")])
        XCTAssertEqual(old.fetchRequests(), [attribution])
        XCTAssertNil(destination.object(forKey: "qonversion.keys.entitlements"))
        XCTAssertEqual(destination.string(forKey: UserServiceStorageKeys.userIdKey.rawValue), "other")
        XCTAssertEqual(source.string(forKey: UserServiceStorageKeys.userIdKey.rawValue), "buyer")
    }

    func testAccountConflictMovesOnlyMatchingProjectPaymentsAndReplaysToOriginalEndpoint() async throws {
        let (key, keys) = prepareQueues()
        let old = RequestsStorage(userDefaults: source, storeKey: key)
        let current = RequestsStorage(userDefaults: destination, storeKey: key)
        let payment = StoredRequest(url: "https://api/v4/users/buyer/purchases", method: "POST",
                                    body: Data("proof".utf8), dedupKey: "createPurchase-buyer-42",
                                    transactionId: "42", retry: .init(after: .distantPast, status: 429))
        old.append(payment)
        let migration = DefaultSuiteMigration(source: source, destination: destination)
        destination.set("other", forKey: UserServiceStorageKeys.userIdKey.rawValue)
        destination.set("other-project", forKey: SDKStorageKeys.apiKey)
        migration.move(keys: keys)
        XCTAssertEqual(old.fetchRequests(), [payment])
        XCTAssertTrue(current.fetchRequests().isEmpty)

        destination.set("project", forKey: SDKStorageKeys.apiKey)
        migration.move(keys: keys)
        XCTAssertEqual(current.fetchRequests(), [payment])
        XCTAssertNil(source.object(forKey: key))
        let network = MockNetworkProvider()
        network.responseData = Data(#"{"user_id":"buyer"}"#.utf8)
        let processor = RequestProcessor(
            baseURL: "https://api.qonversion.io/", networkProvider: network, headersBuilder: MockHeadersBuilder(),
            errorHandler: MockNetworkErrorHandler(), decoder: MockResponseDecoder(), retriableRequestKinds: [.createPurchase],
            requestsStorage: current, rateLimiter: MockRateLimiter(), userIdProvider: InternalConfig(userId: "other")
        )
        try await requireReplayCompletion(processor.processStoredRequests())
        XCTAssertEqual(network.sentRequests.map { $0.url?.path }, ["/v4/users/buyer/purchases"])
        XCTAssertTrue(current.fetchRequests().isEmpty)
    }
}
