import Foundation

final class AdvertisingIdReader: Sendable {
    typealias RawIdentifierReader = @Sendable () -> String?

    private let readRawIdentifier: RawIdentifierReader

    init(rawIdentifierReader: @escaping RawIdentifierReader = AdvertisingIdReader.runtimeIdentifier) {
        self.readRawIdentifier = rawIdentifierReader
    }

    func advertisingId() -> String? {
        guard let identifier = readRawIdentifier(),
              identifier != "00000000-0000-0000-0000-000000000000" else { return nil }

        return identifier
    }

    @Sendable
    private static func runtimeIdentifier() -> String? {
        // Only the default SPM product includes our provider class.
        guard let provider = NSClassFromString("QONAdvertisingIdProvider") as? NSObject.Type else { return nil }
        let selector = NSSelectorFromString("readIdentifier")
        guard provider.responds(to: selector) else { return nil }
        return provider.perform(selector)?.takeUnretainedValue() as? String
    }
}
