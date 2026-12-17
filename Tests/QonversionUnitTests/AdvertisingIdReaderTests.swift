import XCTest
@testable import Qonversion

final class AdvertisingIdReaderTests: XCTestCase {
    func testAdvertisingIdIsNilForTheAllZeroesIdentifier() {
        let rawIdentifierReader: AdvertisingIdReader.RawIdentifierReader = { "00000000-0000-0000-0000-000000000000" }
        let reader = AdvertisingIdReader(rawIdentifierReader: rawIdentifierReader)

        XCTAssertNil(reader.advertisingId())
    }

    func testAdvertisingIdIsReturnedWhenTheIdentifierIsGranted() {
        let grantedIdentifier = "8264F4B7-3A0C-4D18-9A2E-5C1A9D0B7E33"
        let rawIdentifierReader: AdvertisingIdReader.RawIdentifierReader = { grantedIdentifier }
        let reader = AdvertisingIdReader(rawIdentifierReader: rawIdentifierReader)

        XCTAssertEqual(reader.advertisingId(), grantedIdentifier)
    }

    func testAdvertisingIdIsNilWhenTheRawReaderYieldsNothing() {
        let rawIdentifierReader: AdvertisingIdReader.RawIdentifierReader = { nil }
        let reader = AdvertisingIdReader(rawIdentifierReader: rawIdentifierReader)

        XCTAssertNil(reader.advertisingId())
    }

    // MARK: - The collector keeps its wire behaviour

    func testDeviceInfoCollectorReportsNoAdvertisingIdWithoutTheProvider() async {
        let collector = DeviceInfoCollector()

        XCTAssertNil(collector.advertisingId())
        let device = await collector.deviceInfo()
        XCTAssertNil(device.advertisingId)
    }
}
