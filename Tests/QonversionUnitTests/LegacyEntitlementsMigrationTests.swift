//
//  LegacyEntitlementsMigrationTests.swift
//  QonversionUnitTests
//
//  The fixtures here are written in the GENUINE legacy format: NSKeyedArchiver
//  in its non-secure form, under the Objective-C class names (QONEntitlement,
//  QONTransaction) and with the archive keys the ObjC coders used
//  (NSStringFromSelector of each property). A hand-rolled JSON fixture would
//  prove nothing about reading what is actually on users' devices.
//

import XCTest
@testable import Qonversion

/// Exercise LocalStorage's real Codable and scalar paths when defaults silently drops a write.
final class MigrationDefaults: UserDefaults {
    var droppedKey: String?

    override func set(_ value: Any?, forKey key: String) {
        guard key != droppedKey else { return }
        super.set(value, forKey: key)
    }

    override func set(_ value: Double, forKey key: String) {
        guard key != droppedKey else { return }
        super.set(value, forKey: key)
    }

    override func set(_ value: Bool, forKey key: String) {
        guard key != droppedKey else { return }
        super.set(value, forKey: key)
    }
}

final class LegacyEntitlementsMigrationTests: XCTestCase {

    private let suiteName = "qonversion.localstorage.main"
    private var legacyDefaults: UserDefaults!
    private var storage: LocalStorage!
    private var targetDefaults: MigrationDefaults!

    private let entitlementsKey = "qonversion.keys.entitlements"
    private let entitlementsTimestampKey = "qonversion.keys.entitlementsTimestamp"
    private let backendTimestampKey = "qonversion.keys.entitlementsBackendTimestamp"
    private let productPermissionsKey = "qonversion.keys.productsPermissions"

    private let legacyEntitlementsKey = "com.qonversion.keys.entitlements"
    private let legacyTimestampKey = "com.qonversion.keys.permissions.timestamp"
    private let legacyRelationKey = "com.qonversion.keys.products.permissions.relation"
    private let legacyTransferredKey = "com.qonversion.keys.entitlements.transfered"

    override func setUp() {
        super.setUp()
        legacyDefaults = UserDefaults(suiteName: suiteName)
        legacyDefaults.removePersistentDomain(forName: suiteName)
        targetDefaults = MigrationDefaults(suiteName: UUID().uuidString)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .qonversionTolerant
        storage = LocalStorage(userDefaults: targetDefaults, encoder: encoder, decoder: decoder)
    }

    override func tearDown() {
        legacyDefaults.removePersistentDomain(forName: suiteName)
        legacyDefaults = nil
        targetDefaults = nil
        storage = nil
        super.tearDown()
    }

    private func makeMigration(hostDefaults: UserDefaults? = nil) -> LegacyEntitlementsMigration {
        let logger = LoggerWrapper()

        return LegacyEntitlementsMigration(localStorage: storage, logger: logger, legacyDefaults: legacyDefaults, hostDefaults: hostDefaults)
    }

    /// Exactly what `NSKeyedArchiver.archivedDataWithRootObject:` produced:
    /// non-secure, and with the shims mapped back onto the ObjC class names.
    private func legacyArchive(of root: Any) throws -> Data {
        let archiver = NSKeyedArchiver(requiringSecureCoding: false)
        archiver.setClassName("QONEntitlement", for: LegacyArchivedEntitlement.self)
        archiver.setClassName("QONTransaction", for: LegacyArchivedTransaction.self)
        archiver.encode(root, forKey: NSKeyedArchiveRootObjectKey)
        archiver.finishEncoding()

        return archiver.encodedData
    }

    // MARK: - product -> entitlements relation

    func testTheProductMappingIsMigrated() throws {
        // The mapping is what makes OFFLINE local entitlement calculation
        // possible: without it an upgrading user opening the app with no
        // network has no access at all until the first successful request.
        let relations: NSDictionary = ["pro": ["premium", "no_ads"], "consumable": []]
        legacyDefaults.set(try legacyArchive(of: relations), forKey: legacyRelationKey)

        let outcome = makeMigration().run()

        XCTAssertEqual(outcome.migratedRelations, 2)
        let migrated: [String: [String]]? = try storage.object(forKey: productPermissionsKey, dataType: [String: [String]].self)
        XCTAssertEqual(migrated, ["pro": ["premium", "no_ads"], "consumable": []])
    }

    func testTheProductMappingIsNotMigratedOverAnExistingOne() throws {
        try storage.set(["already": ["here"]], forKey: productPermissionsKey)
        let relations: NSDictionary = ["pro": ["premium"]]
        legacyDefaults.set(try legacyArchive(of: relations), forKey: legacyRelationKey)

        _ = makeMigration().run()

        let migrated: [String: [String]]? = try storage.object(forKey: productPermissionsKey, dataType: [String: [String]].self)
        XCTAssertEqual(migrated, ["already": ["here"]], "this SDK's own data always wins")
    }

    // MARK: - entitlements

    func testAnArchivedEntitlementIsMigratedWithEveryField() throws {
        let started = Date(timeIntervalSince1970: 1_700_000_000)
        let expires = Date(timeIntervalSince1970: 1_702_600_000)
        let transaction = LegacyArchivedTransaction(
            originalTransactionId: "orig-1",
            transactionId: "tx-1",
            offerCode: "CODE",
            transactionDate: started,
            expirationDate: expires,
            transactionRevocationDate: nil,
            promoOfferId: "promo-1",
            environment: 0,        // QONTransactionEnvironmentSandbox
            ownershipType: 1,      // QONTransactionOwnershipTypeFamilySharing
            type: 3                // QONTransactionTypeTrialStarted
        )
        let entitlement = LegacyArchivedEntitlement(
            entitlementID: "premium",
            productID: "pro",
            isActive: true,
            renewState: 2,         // QONEntitlementRenewStateCancelled
            source: 3,             // QONEntitlementSourceStripe
            startedDate: started,
            expirationDate: expires,
            renewsCount: 18,
            trialStartDate: started,
            firstPurchaseDate: started,
            lastPurchaseDate: started,
            autoRenewDisableDate: expires,
            lastActivatedOfferCode: "CODE",
            grantType: 2,          // QONEntitlementGrantTypeOfferCode
            transactions: [transaction]
        )
        let root: NSDictionary = ["premium": entitlement]
        legacyDefaults.set(try legacyArchive(of: root), forKey: legacyEntitlementsKey)
        legacyDefaults.set(1_700_000_500.0, forKey: legacyTimestampKey)

        let outcome = makeMigration().run()

        XCTAssertEqual(outcome.migratedEntitlements, 1)
        let migrated: [String: Qonversion.Entitlement]? = try storage.object(forKey: entitlementsKey, dataType: [String: Qonversion.Entitlement].self)
        let premium = try XCTUnwrap(migrated?["premium"])
        XCTAssertEqual(premium.id, "premium")
        XCTAssertTrue(premium.active)
        XCTAssertEqual(premium.source, .stripe)
        XCTAssertEqual(premium.renewState, .canceled)
        XCTAssertEqual(premium.grantType, .offerCode)
        XCTAssertEqual(premium.productId, "pro")
        XCTAssertEqual(premium.renewsCount, 18)
        XCTAssertEqual(premium.startedDate, started)
        XCTAssertEqual(premium.expirationDate, expires)
        XCTAssertEqual(premium.trialStartDate, started)
        XCTAssertEqual(premium.firstPurchaseDate, started)
        XCTAssertEqual(premium.lastPurchaseDate, started)
        XCTAssertEqual(premium.autoRenewDisableDate, expires)
        XCTAssertEqual(premium.lastActivatedOfferCode, "CODE")

        let migratedTransaction = try XCTUnwrap(premium.transactions.first)
        XCTAssertEqual(migratedTransaction.transactionId, "tx-1")
        XCTAssertEqual(migratedTransaction.originalTransactionId, "orig-1")
        XCTAssertEqual(migratedTransaction.offerCode, "CODE")
        XCTAssertEqual(migratedTransaction.promoOfferId, "promo-1")
        XCTAssertEqual(migratedTransaction.environment, .sandbox)
        XCTAssertEqual(migratedTransaction.ownershipType, .familyShared)
        XCTAssertEqual(migratedTransaction.type, .trialStarted)
    }

    func testTheLegacyTimestampSeedsBothClocks() throws {
        let root: NSDictionary = ["premium": LegacyArchivedEntitlement(entitlementID: "premium")]
        legacyDefaults.set(try legacyArchive(of: root), forKey: legacyEntitlementsKey)
        legacyDefaults.set(1_700_000_500.0, forKey: legacyTimestampKey)

        _ = makeMigration().run()

        // The legacy cache only ever held backend answers, so it seeds the
        // backend clock too — otherwise the configured cache lifetime would
        // measure from the wrong moment.
        XCTAssertEqual(storage.double(forKey: entitlementsTimestampKey), 1_700_000_500.0)
        XCTAssertEqual(storage.double(forKey: backendTimestampKey), 1_700_000_500.0)
    }

    func testEveryEntitlementSourceAndStateIsMapped() throws {
        let root: NSDictionary = [
            "a": LegacyArchivedEntitlement(entitlementID: "a", isActive: true, renewState: -1, source: -1),
            "b": LegacyArchivedEntitlement(entitlementID: "b", isActive: true, renewState: 0, source: 1),
            "c": LegacyArchivedEntitlement(entitlementID: "c", isActive: true, renewState: 1, source: 2),
            "d": LegacyArchivedEntitlement(entitlementID: "d", isActive: false, renewState: 3, source: 4),
            "e": LegacyArchivedEntitlement(entitlementID: "e", isActive: true, source: 5)
        ]
        legacyDefaults.set(try legacyArchive(of: root), forKey: legacyEntitlementsKey)

        _ = makeMigration().run()

        let migrated: [String: Qonversion.Entitlement] = try XCTUnwrap(
            storage.object(forKey: entitlementsKey, dataType: [String: Qonversion.Entitlement].self)
        )
        XCTAssertEqual(migrated["a"]?.source, .unknown)
        XCTAssertEqual(migrated["a"]?.renewState, .nonRenewable)
        XCTAssertEqual(migrated["b"]?.source, .appStore)
        XCTAssertEqual(migrated["b"]?.renewState, .unknown)
        XCTAssertEqual(migrated["c"]?.source, .playStore)
        XCTAssertEqual(migrated["c"]?.renewState, .willRenew)
        XCTAssertEqual(migrated["d"]?.source, .manual)
        XCTAssertEqual(migrated["d"]?.renewState, .billingIssue)
        XCTAssertEqual(migrated["d"]?.active, false)
        XCTAssertEqual(migrated["e"]?.source, .paddle)
    }

    func testAnEntitlementWithoutItsOwnIdTakesTheDictionaryKey() throws {
        let root: NSDictionary = ["premium": LegacyArchivedEntitlement(entitlementID: nil)]
        legacyDefaults.set(try legacyArchive(of: root), forKey: legacyEntitlementsKey)

        _ = makeMigration().run()

        let migrated: [String: Qonversion.Entitlement]? = try storage.object(forKey: entitlementsKey, dataType: [String: Qonversion.Entitlement].self)
        XCTAssertNotNil(migrated?["premium"])
    }

    func testEntitlementsAreNotMigratedOverExistingOnes() throws {
        let existing: [String: Qonversion.Entitlement] = ["mine": Qonversion.Entitlement(id: "mine", active: true, source: .appStore)]
        try storage.set(existing, forKey: entitlementsKey)
        let root: NSDictionary = ["premium": LegacyArchivedEntitlement(entitlementID: "premium")]
        legacyDefaults.set(try legacyArchive(of: root), forKey: legacyEntitlementsKey)

        _ = makeMigration().run()

        let migrated: [String: Qonversion.Entitlement]? = try storage.object(forKey: entitlementsKey, dataType: [String: Qonversion.Entitlement].self)
        XCTAssertNil(migrated?["premium"])
        XCTAssertNotNil(migrated?["mine"], "this SDK's own data always wins")
    }

    // MARK: - consuming the keys

    func testThrowingWritesKeepBothArchivesForRetry() throws {
        let entitlements = try legacyArchive(of: ["premium": LegacyArchivedEntitlement(entitlementID: "premium")])
        let relations = try legacyArchive(of: ["pro": ["premium"]])
        legacyDefaults.set(entitlements, forKey: legacyEntitlementsKey)
        legacyDefaults.set(relations, forKey: legacyRelationKey)
        legacyDefaults.set(123.5, forKey: legacyTimestampKey)
        let failing = MockLocalStorage()
        failing.set(double: 41, forKey: entitlementsTimestampKey)
        failing.set(double: 42, forKey: backendTimestampKey)
        failing.setError = MockError.stubbed
        let migration = LegacyEntitlementsMigration(localStorage: failing, logger: LoggerWrapper(), legacyDefaults: legacyDefaults)

        XCTAssertEqual(migration.run(), LegacyEntitlementsMigration.Outcome())
        XCTAssertEqual(legacyDefaults.data(forKey: legacyEntitlementsKey), entitlements)
        XCTAssertEqual(legacyDefaults.data(forKey: legacyRelationKey), relations)
        XCTAssertEqual(legacyDefaults.double(forKey: legacyTimestampKey), 123.5)
        XCTAssertEqual(failing.double(forKey: entitlementsTimestampKey), 41)
        XCTAssertEqual(failing.double(forKey: backendTimestampKey), 42)

        failing.setError = nil
        let retry = migration.run()
        XCTAssertEqual(retry.migratedEntitlements, 1)
        XCTAssertEqual(retry.migratedRelations, 1)
        XCTAssertEqual(failing.double(forKey: entitlementsTimestampKey), 123.5)
        XCTAssertEqual(failing.double(forKey: backendTimestampKey), 123.5)
        XCTAssertNil(legacyDefaults.object(forKey: legacyEntitlementsKey))
        XCTAssertNil(legacyDefaults.object(forKey: legacyRelationKey))
    }

    func testDroppedMappingDoesNotHoldBackEntitlements() throws {
        let relations = try legacyArchive(of: ["pro": ["premium"]])
        legacyDefaults.set(relations, forKey: legacyRelationKey)
        legacyDefaults.set(try legacyArchive(of: ["premium": LegacyArchivedEntitlement(entitlementID: "premium")]), forKey: legacyEntitlementsKey)
        targetDefaults.droppedKey = productPermissionsKey

        let outcome = makeMigration().run()
        XCTAssertEqual(outcome.migratedRelations, 0)
        XCTAssertEqual(outcome.migratedEntitlements, 1)
        XCTAssertEqual(legacyDefaults.data(forKey: legacyRelationKey), relations)
        XCTAssertNil(legacyDefaults.object(forKey: legacyEntitlementsKey))

        targetDefaults.droppedKey = nil
        XCTAssertEqual(makeMigration().run().migratedRelations, 1)
        XCTAssertNil(legacyDefaults.object(forKey: legacyRelationKey))
    }

    func testDroppedCacheOrEitherClockKeepsTheWholeGroupUntilRetry() throws {
        let archive = try legacyArchive(of: ["premium": LegacyArchivedEntitlement(entitlementID: "premium")])
        let sources: [UserDefaults] = [targetDefaults, legacyDefaults]
        for key in [entitlementsKey, entitlementsTimestampKey, backendTimestampKey] {
            for source in sources {
                source.set(archive, forKey: legacyEntitlementsKey)
                source.set(123.5, forKey: legacyTimestampKey)
                source.set(true, forKey: legacyTransferredKey)
            }
            legacyDefaults.set(try legacyArchive(of: ["pro": ["premium"]]), forKey: legacyRelationKey)
            targetDefaults.droppedKey = key

            let outcome = makeMigration(hostDefaults: targetDefaults).run()
            XCTAssertEqual(outcome.migratedEntitlements, 0, key)
            XCTAssertEqual(outcome.migratedRelations, 1, key)
            XCTAssertNil(legacyDefaults.object(forKey: legacyRelationKey))
            for source in sources {
                XCTAssertEqual(source.data(forKey: legacyEntitlementsKey), archive, key)
                XCTAssertEqual(source.double(forKey: legacyTimestampKey), 123.5, key)
                XCTAssertTrue(source.bool(forKey: legacyTransferredKey), key)
            }
            XCTAssertNil(targetDefaults.object(forKey: entitlementsKey), key)
            XCTAssertNil(targetDefaults.object(forKey: entitlementsTimestampKey), key)
            XCTAssertNil(targetDefaults.object(forKey: backendTimestampKey), key)

            targetDefaults.droppedKey = nil
            XCTAssertEqual(makeMigration(hostDefaults: targetDefaults).run().migratedEntitlements, 1, key)
            let stored = try storage.object(forKey: entitlementsKey, dataType: [String: Qonversion.Entitlement].self)
            XCTAssertEqual(stored?["premium"]?.active, true, key)
            XCTAssertEqual(storage.double(forKey: entitlementsTimestampKey), 123.5)
            XCTAssertEqual(storage.double(forKey: backendTimestampKey), 123.5)
            for source in sources {
                XCTAssertNil(source.object(forKey: legacyEntitlementsKey))
                XCTAssertNil(source.object(forKey: legacyTimestampKey))
                XCTAssertNil(source.object(forKey: legacyTransferredKey))
            }
            for target in [entitlementsKey, entitlementsTimestampKey, backendTimestampKey, productPermissionsKey] {
                storage.removeObject(forKey: target)
            }
        }
    }

    func testRetryDoesNotSeedClocksForAnIndependentCacheEvenWithIdenticalGrants() throws {
        let grant = LegacyArchivedEntitlement(entitlementID: "premium")
        legacyDefaults.set(try legacyArchive(of: ["premium": grant]), forKey: legacyEntitlementsKey)
        legacyDefaults.set(123.5, forKey: legacyTimestampKey)
        targetDefaults.droppedKey = backendTimestampKey
        makeMigration().run()
        XCTAssertNotNil(legacyDefaults.data(forKey: legacyEntitlementsKey))

        targetDefaults.droppedKey = nil
        try storage.set(["premium": XCTUnwrap(grant.entitlement(fallbackId: "premium"))], forKey: entitlementsKey)
        storage.set(double: 42, forKey: entitlementsTimestampKey)
        XCTAssertEqual(makeMigration().run().migratedEntitlements, 0)
        XCTAssertEqual(storage.double(forKey: entitlementsTimestampKey), 42)
        XCTAssertNil(targetDefaults.object(forKey: backendTimestampKey))
        XCTAssertNil(legacyDefaults.object(forKey: legacyEntitlementsKey))
        XCTAssertNil(legacyDefaults.object(forKey: legacyTimestampKey))
    }

    func testEveryLegacyKeyIsConsumed() throws {
        let root: NSDictionary = ["premium": LegacyArchivedEntitlement(entitlementID: "premium")]
        legacyDefaults.set(try legacyArchive(of: root), forKey: legacyEntitlementsKey)
        legacyDefaults.set(try legacyArchive(of: ["pro": ["premium"]] as NSDictionary), forKey: legacyRelationKey)
        legacyDefaults.set(1_700_000_500.0, forKey: legacyTimestampKey)
        legacyDefaults.set(true, forKey: legacyTransferredKey)

        _ = makeMigration().run()

        XCTAssertNil(legacyDefaults.object(forKey: legacyEntitlementsKey))
        XCTAssertNil(legacyDefaults.object(forKey: legacyRelationKey))
        XCTAssertNil(legacyDefaults.object(forKey: legacyTimestampKey))
        XCTAssertNil(legacyDefaults.object(forKey: legacyTransferredKey))
    }

    func testCorruptHostRecoversMatchingMirrorGrantsClocksAndMapping() throws {
        for defaults in [targetDefaults!, legacyDefaults!] {
            defaults.set("buyer", forKey: LegacyDefaults.userIdKey)
        }
        targetDefaults.set(Data([0x01]), forKey: legacyEntitlementsKey)
        targetDefaults.set(999.0, forKey: legacyTimestampKey)
        targetDefaults.set(try legacyArchive(of: ["wrong": "shape"]), forKey: legacyRelationKey)
        let grant = LegacyArchivedEntitlement(entitlementID: "vip")
        legacyDefaults.set(try legacyArchive(of: ["vip": grant]), forKey: legacyEntitlementsKey)
        legacyDefaults.set(123.5, forKey: legacyTimestampKey)
        legacyDefaults.set(try legacyArchive(of: ["pro": ["vip"]]), forKey: legacyRelationKey)

        let outcome = makeMigration(hostDefaults: targetDefaults).run(apiKey: "project")

        XCTAssertEqual(outcome, .init(migratedRelations: 1, migratedEntitlements: 1))
        let grants = try storage.object(forKey: entitlementsKey, dataType: [String: Qonversion.Entitlement].self)
        XCTAssertEqual(grants?["vip"]?.active, true)
        XCTAssertEqual(storage.double(forKey: entitlementsTimestampKey), 123.5)
        XCTAssertEqual(storage.double(forKey: backendTimestampKey), 123.5)
        let mapping = try storage.object(forKey: productPermissionsKey, dataType: [String: [String]].self)
        XCTAssertEqual(mapping, ["pro": ["vip"]])
        for defaults in [targetDefaults!, legacyDefaults!] {
            for key in [legacyEntitlementsKey, legacyTimestampKey, legacyRelationKey] {
                XCTAssertNil(defaults.object(forKey: key))
            }
        }
    }

    func testCorruptHostLeavesMirrorsForOtherUsersOrProjectsUntouched() throws {
        let archive = try legacyArchive(of: ["pro": ["vip"]])
        targetDefaults.set("buyer", forKey: LegacyDefaults.userIdKey)
        for (project, user) in [("project", "someone-else"), ("other", "buyer")] {
            targetDefaults.set(Data([0x01]), forKey: legacyRelationKey)
            legacyDefaults.set(user, forKey: LegacyDefaults.userIdKey)
            legacyDefaults.set(project, forKey: SDKStorageKeys.apiKey)
            legacyDefaults.set(archive, forKey: legacyRelationKey)

            let outcome = makeMigration(hostDefaults: targetDefaults).run(apiKey: "project")

            XCTAssertTrue(outcome.relationDecodeFailed)
            XCTAssertNil(targetDefaults.object(forKey: productPermissionsKey))
            XCTAssertEqual(legacyDefaults.data(forKey: legacyRelationKey), archive)
        }
    }

    func testUndecodableDataIsConsumedAndReported() {
        // Not retried on every launch forever, and not silently either.
        legacyDefaults.set(Data([0x01, 0x02, 0x03]), forKey: legacyEntitlementsKey)
        legacyDefaults.set(Data([0x04, 0x05]), forKey: legacyRelationKey)

        targetDefaults.set(Data([0x06]), forKey: legacyEntitlementsKey)
        targetDefaults.set(Data([0x07]), forKey: legacyRelationKey)
        let outcome = makeMigration(hostDefaults: targetDefaults).run()

        XCTAssertTrue(outcome.entitlementsDecodeFailed)
        XCTAssertTrue(outcome.relationDecodeFailed)
        XCTAssertEqual(outcome.migratedEntitlements, 0)
        XCTAssertNil(targetDefaults.object(forKey: legacyEntitlementsKey))
        XCTAssertNil(targetDefaults.object(forKey: legacyRelationKey))
        XCTAssertNil(legacyDefaults.object(forKey: legacyEntitlementsKey))
        XCTAssertNil(legacyDefaults.object(forKey: legacyRelationKey))
    }

    func testAnEmptySuiteIsHarmless() {
        let outcome = makeMigration().run()

        XCTAssertEqual(outcome, LegacyEntitlementsMigration.Outcome())
    }

    func testRunningTwiceIsHarmless() throws {
        let root: NSDictionary = ["premium": LegacyArchivedEntitlement(entitlementID: "premium")]
        legacyDefaults.set(try legacyArchive(of: root), forKey: legacyEntitlementsKey)
        let migration = makeMigration()

        _ = migration.run()
        let second = migration.run()

        XCTAssertEqual(second, LegacyEntitlementsMigration.Outcome())
        let migrated: [String: Qonversion.Entitlement]? = try storage.object(forKey: entitlementsKey, dataType: [String: Qonversion.Entitlement].self)
        XCTAssertNotNil(migrated?["premium"], "the first run's result survives the second")
    }

    // MARK: - the migrated data is actually usable

    func testSameUidRelaunchRecoversDroppedEntitlementsAndRetiresBothCopies() throws {
        let archive = try legacyArchive(of: ["vip": LegacyArchivedEntitlement(entitlementID: "vip")])
        let sources: [UserDefaults] = [targetDefaults, legacyDefaults]
        for source in sources {
            source.set("buyer", forKey: LegacyDefaults.userIdKey)
            source.set(archive, forKey: legacyEntitlementsKey)
            source.set(123.5, forKey: legacyTimestampKey)
        }
        targetDefaults.droppedKey = entitlementsKey
        _ = QonversionAssembly(apiKey: "project", userDefaults: targetDefaults)
        XCTAssertNil(targetDefaults.data(forKey: entitlementsKey))
        for source in sources {
            XCTAssertNil(source.string(forKey: LegacyDefaults.userIdKey))
            XCTAssertEqual(source.data(forKey: legacyEntitlementsKey), archive)
        }

        targetDefaults.droppedKey = nil
        _ = QonversionAssembly(apiKey: "project", userDefaults: targetDefaults)
        XCTAssertEqual(targetDefaults.string(forKey: UserServiceStorageKeys.userIdKey.rawValue), "buyer")
        let grants = try storage.object(forKey: entitlementsKey, dataType: [String: Qonversion.Entitlement].self)
        XCTAssertEqual(grants?["vip"]?.active, true)
        XCTAssertEqual(storage.double(forKey: backendTimestampKey), 123.5)
        for source in sources {
            XCTAssertNil(source.data(forKey: legacyEntitlementsKey))
            XCTAssertNil(source.object(forKey: legacyTimestampKey))
        }
    }

    func testRelaunchRetriesOnlyTheFailedHostCacheForItsIdentifiedUser() async throws {
        let uidKey = UserServiceStorageKeys.userIdKey.rawValue
        let archive = try legacyArchive(of: ["vip": LegacyArchivedEntitlement(entitlementID: "vip")])
        targetDefaults.set("buyer", forKey: LegacyDefaults.userIdKey)
        targetDefaults.set("anonymous", forKey: "com.qonversion.keys.originalUserID")
        targetDefaults.set("linked", forKey: "com.qonversion.keys.identityUserID")
        targetDefaults.set(archive, forKey: legacyEntitlementsKey)
        targetDefaults.set(123.5, forKey: legacyTimestampKey)
        legacyDefaults.set("anonymous", forKey: LegacyDefaults.userIdKey)
        legacyDefaults.set("stale", forKey: "com.qonversion.keys.identityUserID")
        legacyDefaults.set(try legacyArchive(of: ["other": ["stale"]]), forKey: legacyRelationKey)
        targetDefaults.droppedKey = backendTimestampKey

        let first = QonversionAssembly(apiKey: "project", userDefaults: targetDefaults)
        XCTAssertEqual(targetDefaults.string(forKey: uidKey), "buyer")
        XCTAssertNil(targetDefaults.string(forKey: LegacyDefaults.userIdKey))
        XCTAssertTrue(targetDefaults.bool(forKey: LegacyDefaults.migrationCompleteKey))
        XCTAssertNil(targetDefaults.data(forKey: entitlementsKey))
        XCTAssertEqual(targetDefaults.data(forKey: legacyEntitlementsKey), archive)

        await first.userManager().logout()
        targetDefaults.droppedKey = nil
        _ = QonversionAssembly(apiKey: "project", userDefaults: targetDefaults)
        XCTAssertEqual(targetDefaults.string(forKey: uidKey), "anonymous")
        XCTAssertNil(targetDefaults.string(forKey: UserServiceStorageKeys.externalIdentityKey.rawValue))
        XCTAssertNil(targetDefaults.data(forKey: entitlementsKey))
        XCTAssertNil(targetDefaults.data(forKey: productPermissionsKey))
        XCTAssertEqual(targetDefaults.data(forKey: legacyEntitlementsKey), archive)

        // A later identify has restored the buyer before the next launch.
        targetDefaults.set("buyer", forKey: uidKey)
        targetDefaults.set(try legacyArchive(of: ["new": ["unrelated"]]), forKey: legacyRelationKey)
        _ = QonversionAssembly(apiKey: "project", userDefaults: targetDefaults)
        let grants = try storage.object(forKey: entitlementsKey, dataType: [String: Qonversion.Entitlement].self)
        XCTAssertEqual(grants?["vip"]?.active, true)
        XCTAssertEqual(storage.double(forKey: backendTimestampKey), 123.5)
        XCTAssertEqual(storage.double(forKey: entitlementsTimestampKey), 123.5)
        XCTAssertNil(targetDefaults.data(forKey: legacyEntitlementsKey))
        XCTAssertNil(targetDefaults.object(forKey: legacyTimestampKey))
        XCTAssertNil(targetDefaults.data(forKey: productPermissionsKey))
        XCTAssertNotNil(legacyDefaults.data(forKey: legacyRelationKey))

        targetDefaults.removeObject(forKey: entitlementsKey)
        targetDefaults.set(archive, forKey: legacyEntitlementsKey)
        _ = QonversionAssembly(apiKey: "project", userDefaults: targetDefaults)
        XCTAssertNil(targetDefaults.data(forKey: entitlementsKey))
    }

    func testRelaunchRecoversMirrorMappingWithoutExposingItToAnotherHost() throws {
        let archive = try legacyArchive(of: ["pro": ["vip"]])
        legacyDefaults.set("buyer", forKey: LegacyDefaults.userIdKey)
        legacyDefaults.set(archive, forKey: legacyRelationKey)
        targetDefaults.droppedKey = productPermissionsKey
        _ = QonversionAssembly(apiKey: "project", userDefaults: targetDefaults)
        XCTAssertNil(targetDefaults.data(forKey: productPermissionsKey))
        XCTAssertNil(legacyDefaults.string(forKey: LegacyDefaults.userIdKey))
        XCTAssertEqual(legacyDefaults.data(forKey: legacyRelationKey), archive)

        let otherHost = TestDefaults.makeIsolated()
        _ = QonversionAssembly(apiKey: "other", userDefaults: otherHost)
        XCTAssertNil(otherHost.data(forKey: productPermissionsKey))
        XCTAssertEqual(legacyDefaults.data(forKey: legacyRelationKey), archive)

        targetDefaults.droppedKey = nil
        let replacement = try legacyArchive(of: ["foreign": ["other"]])
        legacyDefaults.set(replacement, forKey: legacyRelationKey)
        _ = QonversionAssembly(apiKey: "project", userDefaults: targetDefaults)
        XCTAssertNil(targetDefaults.data(forKey: productPermissionsKey))
        XCTAssertEqual(legacyDefaults.data(forKey: legacyRelationKey), replacement)

        legacyDefaults.set(archive, forKey: legacyRelationKey)
        _ = QonversionAssembly(apiKey: "project", userDefaults: targetDefaults)
        let mapping = try storage.object(forKey: productPermissionsKey, dataType: [String: [String]].self)
        XCTAssertEqual(mapping, ["pro": ["vip"]])
        XCTAssertNil(legacyDefaults.data(forKey: legacyRelationKey))
    }

    func testUpgradeKeepsTheHostAccountAndSameUidLogoutClearsItsGrants() async throws {
        let uidKey = "com.qonversion.keys.storedUserID"
        let originalKey = "com.qonversion.keys.originalUserID"
        let externalKey = "com.qonversion.keys.identityUserID"
        let now = Date().timeIntervalSince1970
        for (defaults, uid, identity, grant) in [
            (targetDefaults!, "QON_host", "host-account", "host-access"),
            (legacyDefaults!, "QON_mirror", "mirror-account", "mirror-access")
        ] {
            defaults.set(uid, forKey: uidKey)
            defaults.set(uid, forKey: originalKey)
            defaults.set(identity, forKey: externalKey)
            let root: NSDictionary = [grant: LegacyArchivedEntitlement(entitlementID: grant, isActive: true, source: 2)]
            defaults.set(try legacyArchive(of: root), forKey: legacyEntitlementsKey)
            defaults.set(now, forKey: legacyTimestampKey)
        }

        let assembly = QonversionAssembly(apiKey: "test", userDefaults: targetDefaults)
        assembly.registerUserChangeObservers()
        XCTAssertEqual(targetDefaults.string(forKey: UserServiceStorageKeys.userIdKey.rawValue), "QON_host")
        XCTAssertEqual(targetDefaults.string(forKey: UserServiceStorageKeys.externalIdentityKey.rawValue), "host-account")
        let entitlements = try await assembly.entitlementsManager().entitlements()
        XCTAssertEqual(Set(entitlements.keys), ["host-access"])

        await assembly.userManager().logout()

        XCTAssertEqual(targetDefaults.string(forKey: UserServiceStorageKeys.userIdKey.rawValue), "QON_host")
        XCTAssertNil(targetDefaults.string(forKey: UserServiceStorageKeys.externalIdentityKey.rawValue))
        XCTAssertNil(targetDefaults.data(forKey: entitlementsKey))
        XCTAssertEqual(legacyDefaults.string(forKey: externalKey), "mirror-account")
        XCTAssertNil(targetDefaults.string(forKey: externalKey))
    }

    func testAnUpgradeDoesNotFillAnEmptyHostAccountWithAnotherAccountsGrantsOrIdentity() throws {
        targetDefaults.set("QON_host", forKey: "com.qonversion.keys.storedUserID")
        legacyDefaults.set("QON_mirror", forKey: "com.qonversion.keys.storedUserID")
        legacyDefaults.set("QON_mirror_original", forKey: "com.qonversion.keys.originalUserID")
        legacyDefaults.set("mirror-account", forKey: "com.qonversion.keys.identityUserID")
        let root: NSDictionary = ["vip": LegacyArchivedEntitlement(entitlementID: "vip", isActive: true, source: 2)]
        legacyDefaults.set(try legacyArchive(of: root), forKey: legacyEntitlementsKey)
        legacyDefaults.set(Date().timeIntervalSince1970, forKey: legacyTimestampKey)

        // Exercise the first launch and the already-migrated installation.
        for _ in 0..<2 {
            _ = QonversionAssembly(apiKey: "test", userDefaults: targetDefaults)
            XCTAssertEqual(targetDefaults.string(forKey: UserServiceStorageKeys.userIdKey.rawValue), "QON_host")
            XCTAssertEqual(targetDefaults.string(forKey: UserServiceStorageKeys.originalUserIdKey.rawValue), "QON_host")
            XCTAssertNil(targetDefaults.string(forKey: UserServiceStorageKeys.externalIdentityKey.rawValue))
            XCTAssertNil(targetDefaults.data(forKey: entitlementsKey))
        }

        // The project switch clears the host UID. Only the completed migration
        // prevents this now-empty account from adopting the remaining mirror.
        _ = QonversionAssembly(apiKey: "another-project", userDefaults: targetDefaults)
        let newUid = try XCTUnwrap(targetDefaults.string(forKey: UserServiceStorageKeys.userIdKey.rawValue))
        XCTAssertNotEqual(newUid, "QON_host")
        XCTAssertNotEqual(newUid, "QON_mirror")
        XCTAssertEqual(targetDefaults.string(forKey: UserServiceStorageKeys.originalUserIdKey.rawValue), newUid)
        XCTAssertNil(targetDefaults.string(forKey: UserServiceStorageKeys.externalIdentityKey.rawValue))
        XCTAssertNil(targetDefaults.data(forKey: entitlementsKey))

        let otherHost = TestDefaults.makeIsolated()
        _ = QonversionAssembly(apiKey: "test", userDefaults: otherHost)
        XCTAssertEqual(otherHost.string(forKey: UserServiceStorageKeys.userIdKey.rawValue), "QON_mirror")
        XCTAssertEqual(otherHost.string(forKey: UserServiceStorageKeys.externalIdentityKey.rawValue), "mirror-account")
        XCTAssertNotNil(otherHost.data(forKey: entitlementsKey))
    }

    func testTheMigratedCacheIsServedByTheEntitlementsManager() async throws {
        let expires = Date().addingTimeInterval(3600)
        let root: NSDictionary = [
            "premium": LegacyArchivedEntitlement(entitlementID: "premium", productID: "pro", isActive: true, source: 1, expirationDate: expires)
        ]
        legacyDefaults.set(try legacyArchive(of: root), forKey: legacyEntitlementsKey)
        legacyDefaults.set(Date().timeIntervalSince1970, forKey: legacyTimestampKey)
        _ = makeMigration().run()

        let service = MockEntitlementsService()
        service.error = QonversionError(type: .internal)
        let userManager = MockUserManager()
        userManager.user = try? JSONDecoder.qonversionTest.decode(
            Qonversion.User.self,
            from: Data(#"{"id": "QON_upgraded", "created_at": "2023-11-14T22:13:20Z", "environment": "prod"}"#.utf8))
        let storeKitFacade = MockStoreKitFacade()
        let productsDataSource = MockProductsManager()
        let userIdProvider = InternalConfig(userId: "QON_upgraded")
        let logger = LoggerWrapper()
        let manager = EntitlementsManager(
            entitlementsService: service,
            storeKitFacade: storeKitFacade,
            productsDataSource: productsDataSource,
            userManager: userManager,
            userIdProvider: userIdProvider,
            localStorage: storage,
            cacheLifetime: Qonversion.EntitlementsCacheLifetime.month.seconds,
            logger: logger
        )

        let entitlements = try await manager.entitlements()

        XCTAssertEqual(entitlements["premium"]?.active, true,
                       "an upgrading user opening the app offline must keep their access")
    }
}
