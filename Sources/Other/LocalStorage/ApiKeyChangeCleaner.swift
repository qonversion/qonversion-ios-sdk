//
//  ApiKeyChangeCleaner.swift
//  Qonversion
//

import CryptoKit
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
        let unreadable = RequestsStorage.persistenceLock.withLock {
            cleanQueue(for: storedApiKey)
        }
        if unreadable {
            logger.warning("The previous project's unreadable request queue was preserved outside active replay.")
        }

        localStorage.set(string: apiKey, forKey: SDKStorageKeys.apiKey)
        logger.info("The project key changed — the previous project's cached data was dropped.")

        return true
    }

    /// An unreadable row can hide otherwise valid payments. Keep the entire
    /// original data under a non-replay key scoped to the project and content.
    /// If that copy cannot be verified, leave the original partition intact.
    private func cleanQueue(for apiKey: String) -> Bool {
        let key = SDKStorageKeys.requests(forApiKey: apiKey)
        guard let raw = localStorage.data(forKey: key) else { return false }
        guard let requests = try? JSONDecoder().decode([StoredRequest].self, from: raw) else {
            let digest = Data(SHA256.hash(data: raw)).base64EncodedString()
            let quarantine = InternalConstants.storagePrefix.rawValue + "quarantinedRequests." + digest + "." + apiKey
            do {
                try localStorage.set(raw, forKey: quarantine)
                if try localStorage.object(forKey: quarantine, dataType: Data.self) == raw {
                    localStorage.removeObject(forKey: key)
                }
            } catch {
                // Still in the old project's partition, invisible to the new one.
            }
            return true
        }

        let purchases = requests.filter(\.isPurchaseReport)
        if purchases.isEmpty {
            localStorage.removeObject(forKey: key)
        } else if purchases.count != requests.count, let data = try? JSONEncoder().encode(purchases) {
            // RequestsStorage uses numeric dates. LocalStorage's ISO 8601
            // encoder would make a retained Retry-After unreadable on return.
            localStorage.set(rawData: data, forKey: key)
        }
        return false
    }
}
