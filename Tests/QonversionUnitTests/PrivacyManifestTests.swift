//
//  PrivacyManifestTests.swift
//  QonversionUnitTests
//
//  The privacy manifest is what App Review reads, and a Required Reason API
//  used without its category declared is a rejection of every app that embeds
//  the SDK. One file ships as a resource of BOTH targets, so the manifest
//  itself and both build systems' references to it are pinned here.
//

import XCTest
@testable import Qonversion

final class PrivacyManifestTests: XCTestCase {

    // MARK: - locating the manifest that actually ships

    private static func bundledManifestURL() -> URL? {
        #if SWIFT_PACKAGE
        let testBundle = Bundle(for: PrivacyManifestTests.self)
        // Xcode embeds package resources in the test bundle. SwiftPM can
        // also place the resource bundle beside the test product.
        let bundleName = "Qonversion_Qonversion"
        let resourceBundleURL = testBundle.url(forResource: bundleName, withExtension: "bundle")
            ?? testBundle.bundleURL.deletingLastPathComponent().appendingPathComponent(bundleName + ".bundle")
        guard let productBundle = Bundle(url: resourceBundleURL) else { return nil }
        #else
        let productBundle = Bundle(for: Qonversion.self)
        #endif

        return productBundle.url(forResource: "PrivacyInfo", withExtension: "xcprivacy")
    }

    private static func repositoryRoot() -> URL {
        return URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private func manifest() throws -> [String: Any] {
        let url: URL = try XCTUnwrap(Self.bundledManifestURL(), "no privacy manifest was found in the SDK product")
        let data = try Data(contentsOf: url)
        let plist: Any = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)

        return try XCTUnwrap(plist as? [String: Any], "the manifest is not a plist dictionary")
    }

    private func accessedAPITypes() throws -> [[String: Any]] {
        return try XCTUnwrap(manifest()["NSPrivacyAccessedAPITypes"] as? [[String: Any]])
    }

    private func reasons(forCategory category: String) throws -> [String] {
        let entry: [String: Any]? = try accessedAPITypes().first { $0["NSPrivacyAccessedAPIType"] as? String == category }
        let reasons: [String] = (entry?["NSPrivacyAccessedAPITypeReasons"] as? [String]) ?? []

        return reasons
    }

    private func collectedDataTypes() throws -> [[String: Any]] {
        return try XCTUnwrap(manifest()["NSPrivacyCollectedDataTypes"] as? [[String: Any]])
    }

    private func collectedEntry(_ type: String) throws -> [String: Any]? {
        return try collectedDataTypes().first { $0["NSPrivacyCollectedDataType"] as? String == type }
    }

    func testTheManifestShipsInsideTheBuiltProduct() {
        XCTAssertNotNil(Self.bundledManifestURL(), "the manifest is not among the built resources — nothing would reach App Review")
    }

    // MARK: - Required Reason APIs

    func testFileTimestampAccessIsDeclared() throws {
        // DeviceInfoCollector.installDate() reads FileAttributeKey.creationDate
        // through FileManager.attributesOfItem(atPath:) on every device
        // collection. Undeclared, that
        // is an App Store rejection for the host app.
        let reasons: [String] = try reasons(forCategory: "NSPrivacyAccessedAPICategoryFileTimestamp")

        XCTAssertFalse(reasons.isEmpty, "the SDK reads file timestamps but declares no reason for it")
        XCTAssertTrue(reasons.contains("C617.1"), "the timestamps read are of files inside the app container, which is exactly C617.1")
    }

    func testUserDefaultsAccessKeepsItsExistingReason() throws {
        let reasons: [String] = try reasons(forCategory: "NSPrivacyAccessedAPICategoryUserDefaults")

        XCTAssertTrue(reasons.contains("CA92.1"))
    }

    func testEveryDeclaredReasonIsOneApplePermitsForItsCategory() throws {
        // A typo here is invisible until App Review rejects the host app.
        let permitted: [String: Set<String>] = [
            "NSPrivacyAccessedAPICategoryFileTimestamp": ["DDA9.1", "C617.1", "3B52.1", "0A2A.1"],
            "NSPrivacyAccessedAPICategoryUserDefaults": ["CA92.1", "1C8F.1", "C56D.1", "AC6B.1"],
            "NSPrivacyAccessedAPICategorySystemBootTime": ["35F9.1", "8FFB.1", "3D61.1"],
            "NSPrivacyAccessedAPICategoryDiskSpace": ["85F4.1", "E174.1", "7D9E.1", "B728.1"],
            "NSPrivacyAccessedAPICategoryActiveKeyboards": ["3EC4.1", "54BD.1"]
        ]

        for entry in try accessedAPITypes() {
            let category: String = try XCTUnwrap(entry["NSPrivacyAccessedAPIType"] as? String)
            let allowed: Set<String> = try XCTUnwrap(permitted[category], "unknown API category \(category)")
            let declared: [String] = try XCTUnwrap(entry["NSPrivacyAccessedAPITypeReasons"] as? [String])

            XCTAssertFalse(declared.isEmpty, "\(category) declares no reason at all")
            for reason in declared {
                XCTAssertTrue(allowed.contains(reason), "\(reason) is not a permitted reason for \(category)")
            }
        }
    }

    // MARK: - collected data types

    func testDeviceIdCollectionIsDeclared() throws {
        // Device.advertisingId / Device.vendorId ride the device record to
        // POST /v4/users/{uid}/device on every launch that changes it.
        let entry: [String: Any] = try XCTUnwrap(collectedEntry("NSPrivacyCollectedDataTypeDeviceID"),
                                                 "the SDK ships advertising_id and vendor_id but declares no Device ID collection")

        XCTAssertEqual(entry["NSPrivacyCollectedDataTypeLinked"] as? Bool, true, "the device record is stored under the user's uid")
        XCTAssertEqual(entry["NSPrivacyCollectedDataTypeTracking"] as? Bool, false)
        XCTAssertFalse((entry["NSPrivacyCollectedDataTypePurposes"] as? [String] ?? []).isEmpty)
    }

    func testUserIdCollectionIsDeclared() throws {
        // The SDK's own uid rides every request, and identify(userId:) ships
        // the host's identifier as well.
        let entry: [String: Any] = try XCTUnwrap(collectedEntry("NSPrivacyCollectedDataTypeUserID"))

        XCTAssertEqual(entry["NSPrivacyCollectedDataTypeLinked"] as? Bool, true)
        XCTAssertEqual(entry["NSPrivacyCollectedDataTypeTracking"] as? Bool, false)
    }

    func testCrashDataCollectionIsDeclared() throws {
        // CrashReportsTransport posts exception name, reason and stack trace
        // to the sdk-logs service on the launch after an SDK crash.
        let entry: [String: Any] = try XCTUnwrap(collectedEntry("NSPrivacyCollectedDataTypeCrashData"))

        XCTAssertEqual(entry["NSPrivacyCollectedDataTypeTracking"] as? Bool, false)
        XCTAssertTrue((entry["NSPrivacyCollectedDataTypePurposes"] as? [String] ?? []).contains("NSPrivacyCollectedDataTypePurposeAppFunctionality"))
    }

    func testPurchaseHistoryCollectionSurvives() throws {
        XCTAssertNotNil(try collectedEntry("NSPrivacyCollectedDataTypePurchaseHistory"))
    }

    func testTheManifestDoesNotClaimTracking() throws {
        XCTAssertEqual(try manifest()["NSPrivacyTracking"] as? Bool, false)
    }

    // MARK: - both build systems ship it

    func testPackageCopiesTheManifest() throws {
        let package = try String(contentsOf: Self.repositoryRoot().appendingPathComponent("Package.swift"), encoding: .utf8)

        XCTAssertTrue(package.contains(#".copy("PrivacyInfo.xcprivacy")"#), "the Qonversion target must copy the manifest")
    }

    func testXcodeFrameworkCopiesTheManifest() throws {
        let data = try Data(contentsOf: Self.repositoryRoot().appendingPathComponent("Qonversion.xcodeproj/project.pbxproj"))
        let project = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        let objects = try XCTUnwrap(project?["objects"] as? [String: [String: Any]])
        let target = try XCTUnwrap(objects.values.first {
            $0["isa"] as? String == "PBXNativeTarget" && $0["name"] as? String == "Qonversion"
        })
        let phases = try XCTUnwrap(target["buildPhases"] as? [String])
        let resources = try XCTUnwrap(phases.compactMap { objects[$0] }.first {
            $0["isa"] as? String == "PBXResourcesBuildPhase"
        })
        let files = try XCTUnwrap(resources["files"] as? [String])
        let paths = files.compactMap { objects[$0]?["fileRef"] as? String }
            .compactMap { objects[$0]?["path"] as? String }

        XCTAssertEqual(paths.filter { $0 == "PrivacyInfo.xcprivacy" }.count, 1,
                       "the Qonversion framework resources must contain the privacy manifest")
    }
}
