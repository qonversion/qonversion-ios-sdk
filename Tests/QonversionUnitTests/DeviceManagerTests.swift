//
//  DeviceManagerTests.swift
//  QonversionUnitTests
//
//  Fixation tests for DeviceManager: lock in the current behavior as-is.
//

import XCTest
@testable import Qonversion

final class DeviceManagerTests: XCTestCase {

    private var deviceInfoCollector: MockDeviceInfoCollector!
    private var deviceService: MockDeviceService!
    private var manager: DeviceManager!
    private let properties = MockUserPropertiesManager()

    override func setUp() {
        super.setUp()
        deviceInfoCollector = MockDeviceInfoCollector()
        deviceService = MockDeviceService()
        manager = DeviceManager(
            deviceInfoCollector: deviceInfoCollector,
            deviceService: deviceService,
            logger: LoggerWrapper()
        )
    }

    override func tearDown() {
        manager = nil
        deviceService = nil
        deviceInfoCollector = nil
        super.tearDown()
    }

    func testUserChangeDropsTheStoredDeviceRecord() {
        deviceService.current = Device(
            osName: "iOS", osVersion: "17.0", model: "iPhone15,2",
            appVersion: "1.0", country: "US", language: "en",
            advertisingId: nil, vendorId: "v", installDate: 1
        )

        manager.userDidChange()

        XCTAssertEqual(deviceService.removeStoredDeviceCallsCount, 1, "the new user needs its own device row on the backend")
    }

    // A pass started for the previous user must still reach the backend, but
    // its snapshot must not land in storage after a switch already cleared
    // the record — or the new user's own create() would be overwritten right
    // back to the departing user's device.
    func testAPassInFlightWhenTheUserSwitchesDoesNotOverwriteTheNewUsersRecord() async throws {
        let previous = makeTestDevice(osVersion: "17.0")
        let current = makeTestDevice(osVersion: "18.0")
        deviceInfoCollector.device = previous
        let previousCreate = TestGate("previous user's create")
        let currentCreate = TestGate("new user's create")
        deviceService.onCreate = { device in
            await (device == previous ? previousCreate : currentCreate).wait()
        }
        let saved = XCTestExpectation(description: "New device saved")
        deviceService.onSave = { device in
            if device == current { saved.fulfill() }
        }

        async let firstPass: Void = manager.collectDeviceInfo()
        try await requireCheckpoint(previousCreate.entered)
        manager.userDidChange()
        deviceInfoCollector.device = current
        await previousCreate.open()
        await firstPass

        try await requireCheckpoint(currentCreate.entered)
        XCTAssertEqual(deviceService.savedDevices, [], "the previous user's snapshot must not be persisted after the switch cleared the record")
        await currentCreate.open()
        try await requireCheckpoint(saved)
    }

    func testTheUserSwitchsOwnPassStillPersistsAfterAStalePassCompletes() async throws {
        let previous = makeTestDevice(osVersion: "17.0")
        let current = makeTestDevice(osVersion: "18.0")
        deviceInfoCollector.device = previous
        let previousCreate = TestGate("previous user's create")
        deviceService.onCreate = { device in
            if device == previous { await previousCreate.wait() }
        }
        let saved = XCTestExpectation(description: "New device saved")
        deviceService.onSave = { device in
            if device == current { saved.fulfill() }
        }

        async let firstPass: Void = manager.collectDeviceInfo()
        try await requireCheckpoint(previousCreate.entered)
        manager.userDidChange()
        deviceInfoCollector.device = current
        await previousCreate.open()
        await firstPass
        try await requireCheckpoint(saved)

        XCTAssertEqual(deviceService.savedDevices, [current], "the new user still gets its own device row persisted")
    }

    // MARK: - Helpers

    private func makeTestDevice(osVersion: String = "17.0", advertisingId: String? = nil) -> Device {
        return Device(
            osName: "iOS",
            osVersion: osVersion,
            model: "iPhone15,2",
            appVersion: "1.2.3",
            country: "US",
            language: "en",
            advertisingId: advertisingId,
            vendorId: "vendor-id",
            installDate: 1_700_000_000
        )
    }

    // MARK: - collectDeviceInfo

    func testVersionOnlyChangeRetriesUntilSuccessfulAndThenSkipsIdenticalSnapshots() async throws {
        let processor = MockRequestProcessor()
        let service = DeviceService(requestProcessor: processor, localStorage: MockLocalStorage(),
                                    userIdProvider: InternalConfig(userId: "user"), encoder: JSONEncoder())
        let collector = MockDeviceInfoCollector()
        let manager = DeviceManager(deviceInfoCollector: collector, deviceService: service, logger: LoggerWrapper())
        var device = makeTestDevice()
        try service.save(device: device) // Pre-version cache
        for versions in [Device.Versions(sdk: "7.0", source: "1.0"),
                         Device.Versions(sdk: "7.1", source: "1.0"),
                         Device.Versions(sdk: "7.1", source: "1.1")] {
            let previous = device
            device.versions = versions
            collector.device = device
            processor.results = [MockError.stubbed, previous]
            let count = processor.processedRequests.count
            await manager.collectDeviceInfo()
            XCTAssertEqual(try service.currentDevice(), previous)
            await manager.collectDeviceInfo()
            XCTAssertEqual(try service.currentDevice(), device)
            await manager.collectDeviceInfo()
            XCTAssertEqual(processor.processedRequests.count, count + 2)
        }
        for request in processor.processedRequests {
            guard case .updateDevice(_, _, let body, _) = request else { return XCTFail("Expected PUT") }
            XCTAssertNil(body["versions"])
        }
    }

    func testSnapshotUsesTheSameVersionOverrideRulesAsHeaders() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("6.18", forKey: "com.qonversion.keys.sourceVersion")
        let collector = DeviceInfoCollector(userDefaults: defaults)
        let native = await collector.deviceInfo()
        XCTAssertEqual(native.versions, Device.Versions(sdk: SDKVersion.current, source: SDKVersion.current))
        defaults.set("flutter", forKey: "com.qonversion.keys.source")
        defaults.set("1.2", forKey: "com.qonversion.keys.sourceVersion")
        let wrapped = await collector.deviceInfo()
        XCTAssertEqual(wrapped.versions, Device.Versions(sdk: SDKVersion.current, source: "1.2"))
    }

    func testSwitchDuringCollectionKeepsTheOriginalRequestOwnerAndCreatesOnceForTheNewUser() async throws {
        for hasStoredDevice in [false, true] {
            let config = InternalConfig(userId: "old")
            let processor = MockRequestProcessor()
            let service = DeviceService(requestProcessor: processor, localStorage: MockLocalStorage(),
                                        userIdProvider: config, encoder: JSONEncoder())
            let collector = MockDeviceInfoCollector()
            let manager = DeviceManager(deviceInfoCollector: collector, deviceService: service, logger: LoggerWrapper())
            if hasStoredDevice { try service.save(device: makeTestDevice(osVersion: "16.0")) }
            processor.results = [collector.device, collector.device]
            collector.onFirstDeviceInfo = { [weak manager] in
                config.userId = "new"
                manager?.userDidChange()
            }

            await manager.collectDeviceInfo()
            // Drain the chain. An identical snapshot must cost no extra request.
            await manager.collectDeviceInfo()

            let requests = processor.processedRequests.map { request -> String in
                switch request {
                case .createDevice(let uid, _, _, _): return "create " + uid
                case .updateDevice(let uid, _, _, _): return "update " + uid
                default: return "unexpected"
                }
            }
            XCTAssertEqual(requests, [hasStoredDevice ? "update old" : "create old", "create new"])
            XCTAssertEqual(try service.currentDevice(), collector.device)
        }
    }

    func testCollectDeviceInfoCreatesDeviceWhenNoCurrentDevice() async {
        deviceInfoCollector.device = makeTestDevice()
        deviceService.current = nil
        let backendDevice = makeTestDevice(osVersion: "17.1")
        deviceService.createResult = backendDevice

        await manager.collectDeviceInfo()

        XCTAssertEqual(deviceService.createdDevices, [deviceInfoCollector.device])
        XCTAssertEqual(deviceService.updatedDevices, [])
        // The snapshot that was SENT is what the next diff is judged against —
        // an echo that differs would make every launch send an update.
        XCTAssertEqual(deviceService.savedDevices, [deviceInfoCollector.device])
        XCTAssertNotEqual(backendDevice, deviceInfoCollector.device)
    }

    func testASecondPassAfterASuccessfulCreateSendsNothing() async {
        deviceInfoCollector.device = makeTestDevice()
        deviceService.current = nil
        // The backend enriches the record it echoes back.
        deviceService.createResult = makeTestDevice(advertisingId: "server-side-idfa")

        await manager.collectDeviceInfo()
        await manager.collectDeviceInfo()

        XCTAssertEqual(deviceService.createdDevices.count, 1)
        XCTAssertEqual(deviceService.updatedDevices, [], "an unchanged device must not cost a request on every launch")
    }

    func testASecondPassAfterASuccessfulUpdateSendsNothing() async {
        deviceInfoCollector.device = makeTestDevice(osVersion: "18.0")
        deviceService.current = makeTestDevice(osVersion: "17.0")
        deviceService.updateResult = makeTestDevice(osVersion: "18.0", advertisingId: "server-side-idfa")

        await manager.collectDeviceInfo()
        await manager.collectDeviceInfo()

        XCTAssertEqual(deviceService.updatedDevices.count, 1)
        XCTAssertEqual(deviceService.createdDevices, [])
    }

    func testConcurrentPassesCreateTheDeviceOnlyOnce() async throws {
        // README-recommended sequence: launch starts a collect pass and the ATT
        // callback starts another one while the first is still in flight.
        deviceInfoCollector.device = makeTestDevice()
        deviceService.current = nil
        let create = TestGate()
        deviceService.onCreate = { _ in await create.wait() }

        async let first: Void = manager.collectDeviceInfo()
        async let second: Void = manager.collectDeviceInfo()
        try await requireCheckpoint(create.entered)
        await create.open()
        _ = await (first, second)

        XCTAssertEqual(deviceService.createdDevices.count, 1, "two device rows for one device is a duplicate the backend cannot merge")
    }

    func testCollectDeviceInfoDoesNothingWhenDeviceUnchanged() async {
        deviceInfoCollector.device = makeTestDevice()
        deviceService.current = makeTestDevice()

        await manager.collectDeviceInfo()

        XCTAssertEqual(deviceService.createdDevices, [])
        XCTAssertEqual(deviceService.updatedDevices, [])
        XCTAssertEqual(deviceService.savedDevices, [])
    }

    func testCollectDeviceInfoUpdatesDeviceWhenChanged() async {
        deviceInfoCollector.device = makeTestDevice(osVersion: "18.0")
        deviceService.current = makeTestDevice(osVersion: "17.0")
        let backendDevice = makeTestDevice(osVersion: "18.0", advertisingId: "server-side-idfa")
        deviceService.updateResult = backendDevice

        await manager.collectDeviceInfo()

        XCTAssertEqual(deviceService.createdDevices, [])
        XCTAssertEqual(deviceService.updatedDevices, [deviceInfoCollector.device])
        XCTAssertEqual(deviceService.savedDevices, [deviceInfoCollector.device])
        XCTAssertNotEqual(backendDevice, deviceInfoCollector.device)
    }

    // Fixates current behavior: create/update errors are swallowed (only logged) and
    // nothing is saved locally.
    func testCollectDeviceInfoCreateErrorIsSwallowedAndNothingSaved() async {
        deviceService.current = nil
        deviceService.error = MockError.stubbed

        await manager.collectDeviceInfo()

        XCTAssertEqual(deviceService.createdDevices.count, 1)
        XCTAssertEqual(deviceService.savedDevices, [])
    }

    // MARK: - collectAdvertisingId

    func testCollectAdvertisingIdWithoutIdfaDoesNothing() {
        deviceInfoCollector.advertisingIdValue = nil

        manager.collectAdvertisingId(userPropertiesManager: properties)
        XCTAssertTrue(properties.writtenProperties.isEmpty)

        // Early return is synchronous — no Task is spawned, safe to assert immediately.
        XCTAssertEqual(deviceService.createdDevices, [])
        XCTAssertEqual(deviceService.updatedDevices, [])
        XCTAssertEqual(deviceService.savedDevices, [])
    }

    func testCollectAdvertisingIdWritesPropertyEvenWhenDeviceAlreadyHasIdfa() {
        deviceService.current = makeTestDevice(advertisingId: "idfa-value")
        deviceInfoCollector.advertisingIdValue = "idfa-value"

        manager.collectAdvertisingId(userPropertiesManager: properties)
        XCTAssertEqual(properties.writtenProperties, ["_q_advertising_id": "idfa-value"])

        XCTAssertEqual(deviceService.createdDevices, [])
        XCTAssertEqual(deviceService.updatedDevices, [])
        XCTAssertEqual(deviceService.savedDevices, [])
    }

    func testCollectAdvertisingIdTriggersDeviceCreationWhenNoCurrentDevice() async throws {
        deviceService.current = nil
        deviceInfoCollector.advertisingIdValue = "idfa-value"
        deviceInfoCollector.device = makeTestDevice(advertisingId: "idfa-value")

        let saved = XCTestExpectation(description: "Device saved")
        deviceService.onSave = { _ in saved.fulfill() }
        manager.collectAdvertisingId(userPropertiesManager: properties)
        XCTAssertEqual(properties.writtenProperties, ["_q_advertising_id": "idfa-value"])

        try await requireCheckpoint(saved)
        XCTAssertEqual(deviceService.createdDevices, [deviceInfoCollector.device])
    }

    func testCollectAdvertisingIdTriggersUpdateWhenDeviceInfoDiffers() async throws {
        deviceService.current = makeTestDevice(advertisingId: nil)
        deviceInfoCollector.advertisingIdValue = "idfa-value"
        deviceInfoCollector.device = makeTestDevice(advertisingId: "idfa-value")

        let saved = XCTestExpectation(description: "Device saved")
        deviceService.onSave = { _ in saved.fulfill() }
        manager.collectAdvertisingId(userPropertiesManager: properties)
        XCTAssertEqual(properties.writtenProperties, ["_q_advertising_id": "idfa-value"])

        try await requireCheckpoint(saved)
        XCTAssertEqual(deviceService.updatedDevices, [deviceInfoCollector.device])
        XCTAssertEqual(deviceService.createdDevices, [])
    }

    func testCollectAdvertisingIdWritesPropertyEvenWhenDeviceSnapshotIsUnchanged() async throws {
        deviceService.current = makeTestDevice(advertisingId: nil)
        deviceInfoCollector.device = makeTestDevice(advertisingId: nil)
        deviceInfoCollector.advertisingIdValue = "idfa-value"

        let collecting = XCTestExpectation(description: "Advertising ID triggered device collection")
        deviceInfoCollector.onFirstDeviceInfo = { collecting.fulfill() }
        manager.collectAdvertisingId(userPropertiesManager: properties)
        XCTAssertEqual(properties.writtenProperties, ["_q_advertising_id": "idfa-value"])

        try await requireCheckpoint(collecting)
        // A pass enqueued after collection starts waits for the IDFA pass to finish.
        await manager.collectDeviceInfo()
        XCTAssertEqual(deviceService.createdDevices, [])
        XCTAssertEqual(deviceService.updatedDevices, [])
        XCTAssertEqual(deviceService.savedDevices, [])
    }
}
