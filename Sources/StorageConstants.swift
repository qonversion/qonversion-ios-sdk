//
//  StorageConstants.swift
//  Qonversion
//
//  Created by Suren Sarkisyan on 08.02.2024.
//

import Foundation

enum StorageConstants: String {
    case prefix = "storage.qonversion.io."
    case unprocessedRequests
}

/// Every key this SDK persists into the host-configured UserDefaults suite.
/// The owning types keep their own file-private copies of these strings —
/// both sides have to move together, or a project switch silently stops
/// dropping a cache.
enum SDKStorageKeys {

    // Written regardless of the project key, which is what makes a project
    // switch undetectable without an explicit stored key to compare against.
    static let unscoped: [String] = [
        "qonversion.keys.entitlements",
        "qonversion.keys.entitlementsTimestamp",
        "qonversion.keys.entitlementsBackendTimestamp",
        "qonversion.keys.productsPermissions",
        "qonversion.keys.user",
        "qonversion.keys.identityExternalId",
        "qonversion.keys.userId",
        "qonversion.keys.originalUserId",
        "qonversion.keys.purchaseAssociations",
        "qonversion.keys.surfacedTransactions",
        "qonversion.keys.rejectedTransactions",
        TransactionAccess.storageKey,
        TransactionAccess.restrictionsKey,
        TransactionAccess.localGrantsKey,
        "qonversion.keys.historicalDataSynced",
        "qonversion.keys.crashReports",
        InternalConstants.storagePrefix.rawValue + "device"
    ]

    // The project key this install last ran with.
    static var apiKey: String { "qonversion.keys.apiKey" }

    static func products(forApiKey apiKey: String) -> String {
        return "qonversion.keys.products." + apiKey
    }

    static func requests(forApiKey apiKey: String) -> String {
        return InternalConstants.storagePrefix.rawValue + "requests." + apiKey
    }

    static func defaultSuiteMigrationKeys(
        currentApiKey: String,
        standardDefaults: UserDefaults = .standard
    ) -> [String] {
        var keys = unscoped + [
            apiKey,
            products(forApiKey: currentApiKey),
            requests(forApiKey: currentApiKey),
            VendorIdResolver.storageKey
        ]

        // A 6.x app may have used .standard as its custom store. Only move
        // namespaced values tied to that account, never generic host keys.
        if let uid = standardDefaults.string(forKey: LegacyDefaults.userIdKey), !uid.isEmpty,
           standardDefaults.object(forKey: UserServiceStorageKeys.userIdKey.rawValue) == nil,
           !standardDefaults.bool(forKey: LegacyDefaults.migrationCompleteKey),
           (standardDefaults.string(forKey: apiKey) ?? currentApiKey) == currentApiKey {
            keys += [
                LegacyDefaults.userIdKey,
                "com.qonversion.keys.originalUserID",
                "com.qonversion.keys.identityUserID",
                "com.qonversion.keys.entitlements",
                "com.qonversion.keys.permissions.timestamp",
                "com.qonversion.keys.products.permissions.relation",
                "com.qonversion.keys.entitlements.transfered",
                "com.qonversion.keys.purchases.options",
                "com.qonversion.keys.requests.stored.purchases"
            ]
        }

        if let previousApiKey = standardDefaults.string(forKey: apiKey),
           !previousApiKey.isEmpty,
           previousApiKey != currentApiKey {
            keys.append(products(forApiKey: previousApiKey))
            keys.append(requests(forApiKey: previousApiKey))
        }

        return keys
    }
}
