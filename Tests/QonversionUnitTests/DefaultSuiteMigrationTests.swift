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
