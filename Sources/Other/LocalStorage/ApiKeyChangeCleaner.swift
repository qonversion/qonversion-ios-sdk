//
//  ApiKeyChangeCleaner.swift
//  Qonversion
//

import Foundation

/// Drops the previous project's cached state when the SDK is initialized with
/// a different project key.
struct ApiKeyChangeCleaner {

    private let localStorage: LocalStorageInterface
    private let logger: LoggerWrapper

    init(localStorage: LocalStorageInterface, logger: LoggerWrapper) {
        self.localStorage = localStorage
        self.logger = logger
    }

    @discardableResult
    func run(apiKey: String) -> Bool {
        // No stored key means a fresh install OR an install upgrading from the
        // Objective-C SDK, which never wrote one — neither may be wiped.
        guard let storedApiKey: String = localStorage.string(forKey: SDKStorageKeys.apiKey) else {
            localStorage.set(string: apiKey, forKey: SDKStorageKeys.apiKey)
            return false
        }
        guard storedApiKey != apiKey else { return false }

        for key in SDKStorageKeys.unscoped {
            localStorage.removeObject(forKey: key)
        }
        localStorage.removeObject(forKey: SDKStorageKeys.products(forApiKey: storedApiKey))
        // Preserve signed purchases in the old project's partition. Only a
        // launch with the original project key may resume delivery.
        let requestsKey = SDKStorageKeys.requests(forApiKey: storedApiKey)
        let requests = try? localStorage.object(forKey: requestsKey, dataType: [StoredRequest].self)
        if let purchases = requests?.filter(\.isPurchaseReport), !purchases.isEmpty {
            try? localStorage.set(purchases, forKey: requestsKey)
        } else {
            localStorage.removeObject(forKey: requestsKey)
        }

        localStorage.set(string: apiKey, forKey: SDKStorageKeys.apiKey)
        logger.info("The project key changed — the previous project's cached data was dropped.")

        return true
    }
}
