//
//  ConfigurationTests.swift
//  QonversionUnitTests
//
//  proxyURL redirects all SDK requests to the given server. Normalization
//  matches the production SDK: https scheme is prepended when missing, a
//  trailing slash is appended (TDD — written before the implementation).
//

import XCTest
@testable import Qonversion

final class ConfigurationTests: XCTestCase {

    func testEnvironmentDeterminesTheCredentialBeforeTheFirstPurchase() throws {
        for (key, environment, expected) in [
            ("project", Qonversion.Environment.production, "project"),
            ("project", .sandbox, "test_project"),
            ("test_project", .sandbox, "test_project"),
            ("test_project", .production, "test_project")
        ] {
            let config = Qonversion.Configuration(projectKey: key, launchMode: .analytics, environment: environment)
            let defaults = TestDefaults.makeIsolated()
            let assembly = QonversionAssembly(apiKey: config.apiKey, userDefaults: defaults)
            var request = URLRequest(url: try XCTUnwrap(URL(string: "https://api2.qonversion.io/v4/users")))
            assembly.servicesAssembly.miscAssembly.headersBuilder().addHeaders(to: &request)
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer " + expected)
            XCTAssertEqual(defaults.string(forKey: SDKStorageKeys.apiKey), expected)
        }
    }

    func testSandboxUpgradeKeepsLegacyUserButSwitchingToProductionStartsFresh() {
        let defaults = TestDefaults.makeIsolated()
        let legacyId = "QON_" + UUID().uuidString
        defaults.set(legacyId, forKey: LegacyDefaults.userIdKey)
        let sandbox = Qonversion.Configuration(projectKey: "project", launchMode: .analytics, environment: .sandbox)
        let production = Qonversion.Configuration(projectKey: "project", launchMode: .analytics)
        func launch(_ configuration: Qonversion.Configuration) -> String {
            let assembly = QonversionAssembly(apiKey: configuration.apiKey, userDefaults: defaults)
            return assembly.servicesAssembly.miscAssembly.userIdProvider().getUserId()
        }
        XCTAssertEqual(launch(sandbox), legacyId)
        XCTAssertEqual(launch(sandbox), legacyId)
        let productionId = launch(production)
        XCTAssertFalse(productionId.isEmpty)
        XCTAssertNotEqual(productionId, legacyId)
        XCTAssertEqual(launch(production), productionId)
    }

    func testConfigurationKeepsTheCustomDefaultsInstance() {
        let defaults = TestDefaults.makeIsolated()
        let configuration = Qonversion.Configuration(
            projectKey: "key",
            launchMode: .analytics,
            userDefaults: defaults
        )

        XCTAssertTrue(configuration.userDefaults === defaults)
    }

    // A fixed suite name maps to one file in a non-sandboxed macOS process's own
    // preferences folder — shared by every Qonversion app the user has installed.
    func testSuiteNameIsScopedToTheHostBundleIdentifier() {
        XCTAssertEqual(QonversionDefaults.suiteName(bundleIdentifier: "com.example.host", executableURL: nil),
                       "io.qonversion.sdk.com.example.host")
        XCTAssertNotEqual(QonversionDefaults.suiteName, "io.qonversion.sdk.default")
    }

    func testUnbundledHostsUseTheResolvedExecutablePath() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        let host = root.appendingPathComponent("Host")
        try Data().write(to: host)
        let alias = root.appendingPathComponent("Alias")
        try files.createSymbolicLink(at: alias, withDestinationURL: host)
        let name = QonversionDefaults.suiteName(bundleIdentifier: nil, executableURL: host)
        XCTAssertEqual(name, QonversionDefaults.suiteName(bundleIdentifier: "", executableURL: alias))
        XCTAssertNotEqual(name, QonversionDefaults.suiteName(bundleIdentifier: nil, executableURL: root.appendingPathComponent("other/Host")))
        XCTAssertLessThan(name.utf8.count, 128)
        XCTAssertFalse(name.contains(host.path))
    }

    func testMissingExecutableUsesOneProcessSpecificDomain() {
        let first = QonversionDefaults.suiteName(bundleIdentifier: nil, executableURL: nil)
        XCTAssertEqual(first, QonversionDefaults.suiteName(bundleIdentifier: "", executableURL: nil))
        XCTAssertTrue(first.hasPrefix("io.qonversion.sdk._process."))
        XCTAssertNotNil(UUID(uuidString: String(first.split(separator: ".").last ?? "")))
    }

    func testOnlyUnbundledAutomaticStorageExcludesBothAmbiguousDomains() {
        for id: String? in [nil, "", "com.example.host"] {
            let automatic = QonversionDefaults.migrationSources(hasCustomDefaults: false, bundleIdentifier: id)
            XCTAssertEqual(automatic.standard, id == "com.example.host")
            XCTAssertEqual(automatic.mirror != nil, id == "com.example.host")
            let explicit = QonversionDefaults.migrationSources(hasCustomDefaults: true, bundleIdentifier: id)
            XCTAssertFalse(explicit.standard)
            XCTAssertNotNil(explicit.mirror)
        }
    }

    func testAssemblyWithoutCustomDefaultsUsesTheSdkSuite() {
        let suiteName = QonversionDefaults.suiteName
        let sdkDefaults = UserDefaults(suiteName: suiteName)!
        sdkDefaults.removePersistentDomain(forName: suiteName)
        defer { sdkDefaults.removePersistentDomain(forName: suiteName) }

        let assembly = QonversionAssembly(apiKey: "key", userDefaults: nil)
        assembly.servicesAssembly.miscAssembly.userDefaults.set("value", forKey: "test.internal-suite")

        XCTAssertEqual(sdkDefaults.string(forKey: "test.internal-suite"), "value")
    }

    func testAssemblyAdoptsAnAccountStoredOnlyInStandardDefaultsBySix() throws {
        let suiteName = QonversionDefaults.suiteName
        let destination = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let standard = UserDefaults.standard
        let keys = [LegacyDefaults.userIdKey, "com.qonversion.keys.originalUserID", "com.qonversion.keys.identityUserID"]
        let previous = keys.map { standard.object(forKey: $0) }
        destination.removePersistentDomain(forName: suiteName)
        defer {
            destination.removePersistentDomain(forName: suiteName)
            for (key, value) in zip(keys, previous) { standard.set(value, forKey: key) }
        }
        let uid = "QON_" + UUID().uuidString
        standard.set(uid, forKey: keys[0])
        standard.set("QON_anonymous", forKey: keys[1])
        standard.set("existing-account", forKey: keys[2])
        for _ in 0..<2 {
            let assembly = QonversionAssembly(apiKey: "key", userDefaults: nil)
            XCTAssertEqual(assembly.servicesAssembly.miscAssembly.userIdProvider().getUserId(), uid)
            XCTAssertEqual(destination.string(forKey: UserServiceStorageKeys.originalUserIdKey.rawValue), "QON_anonymous")
            XCTAssertEqual(destination.string(forKey: UserServiceStorageKeys.externalIdentityKey.rawValue), "existing-account")
        }
    }

    func testAssemblyMovesSdkOwnedStandardValuesIntoTheInternalSuite() {
        let suiteName = QonversionDefaults.suiteName
        let sdkDefaults = UserDefaults(suiteName: suiteName)!
        let fallbackKey = "io.qonversion.sdk.storage.fallbackVendorId"
        let unrelatedKey = "test.host-setting"
        sdkDefaults.removePersistentDomain(forName: suiteName)
        UserDefaults.standard.removeObject(forKey: fallbackKey)
        UserDefaults.standard.removeObject(forKey: unrelatedKey)
        defer {
            sdkDefaults.removePersistentDomain(forName: suiteName)
            UserDefaults.standard.removeObject(forKey: fallbackKey)
            UserDefaults.standard.removeObject(forKey: unrelatedKey)
        }
        UserDefaults.standard.set("existing-fallback", forKey: fallbackKey)
        UserDefaults.standard.set("host-value", forKey: unrelatedKey)

        _ = QonversionAssembly(apiKey: "key", userDefaults: nil)

        XCTAssertEqual(sdkDefaults.string(forKey: fallbackKey), "existing-fallback")
        XCTAssertNil(UserDefaults.standard.object(forKey: fallbackKey))
        XCTAssertEqual(UserDefaults.standard.string(forKey: unrelatedKey), "host-value")
        XCTAssertNil(sdkDefaults.object(forKey: unrelatedKey))
    }

    func testAssemblyDoesNotMigrateStandardValuesIntoCustomDefaults() {
        let customDefaults = TestDefaults.makeIsolated()
        let fallbackKey = "io.qonversion.sdk.storage.fallbackVendorId"
        UserDefaults.standard.removeObject(forKey: fallbackKey)
        defer { UserDefaults.standard.removeObject(forKey: fallbackKey) }
        UserDefaults.standard.set("standard-fallback", forKey: fallbackKey)

        _ = QonversionAssembly(apiKey: "key", userDefaults: customDefaults)

        XCTAssertNil(customDefaults.object(forKey: fallbackKey))
        XCTAssertEqual(UserDefaults.standard.string(forKey: fallbackKey), "standard-fallback")
    }

    func testDefaultConfigurationHasNoCustomBaseURL() {
        let configuration = Qonversion.Configuration(projectKey: "key", launchMode: .analytics)

        XCTAssertNil(configuration.baseURL)
    }

    func testProxyURLWithoutSchemeGetsHttpsAndTrailingSlash() {
        let configuration = Qonversion.Configuration(projectKey: "key", launchMode: .analytics, proxyURL: "proxy.example.com")

        XCTAssertEqual(configuration.baseURL, "https://proxy.example.com/")
    }

    func testProxyURLWithHttpSchemeIsKept() {
        let configuration = Qonversion.Configuration(projectKey: "key", launchMode: .analytics, proxyURL: "http://proxy.example.com")

        XCTAssertEqual(configuration.baseURL, "http://proxy.example.com/")
    }

    func testProxyURLWithSchemeAndTrailingSlashIsUnchanged() {
        let configuration = Qonversion.Configuration(projectKey: "key", launchMode: .analytics, proxyURL: "https://proxy.example.com/")

        XCTAssertEqual(configuration.baseURL, "https://proxy.example.com/")
    }

    // MARK: - plumbing to the request processor

    func testServicesAssemblyUsesCustomBaseURL() {
        let miscAssembly = MiscAssembly(apiKey: "key", userDefaults: TestDefaults.makeIsolated(), internalConfig: InternalConfig(userId: ""))
        let servicesAssembly = ServicesAssembly(apiKey: "key", miscAssembly: miscAssembly, baseURL: "https://proxy.example.com/")
        miscAssembly.servicesAssembly = servicesAssembly

        let processor = servicesAssembly.requestProcessor() as? RequestProcessor

        XCTAssertEqual(processor?.baseURL, "https://proxy.example.com/")
    }

    func testServicesAssemblyDefaultsToProductionBaseURL() {
        let miscAssembly = MiscAssembly(apiKey: "key", userDefaults: TestDefaults.makeIsolated(), internalConfig: InternalConfig(userId: ""))
        let servicesAssembly = ServicesAssembly(apiKey: "key", miscAssembly: miscAssembly)
        miscAssembly.servicesAssembly = servicesAssembly

        let processor = servicesAssembly.requestProcessor() as? RequestProcessor

        XCTAssertEqual(processor?.baseURL, "https://api2.qonversion.io/")
    }
}
