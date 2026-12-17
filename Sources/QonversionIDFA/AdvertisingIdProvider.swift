import Foundation

#if canImport(AdSupport) && !os(visionOS) && !os(watchOS)
import AdSupport

@objc(QONAdvertisingIdProvider)
final class AdvertisingIdProvider: NSObject {
    @objc static func readIdentifier() -> String {
        ASIdentifierManager.shared().advertisingIdentifier.uuidString
    }
}
#endif
