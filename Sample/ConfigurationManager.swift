//
//  ConfigurationManager.swift
//  Sample
//
//  Copyright © 2026 Qonversion Inc. All rights reserved.
//

import Foundation
import Qonversion

/// Settings selected on Home are applied on the next launch.
enum ConfigurationManager {

    private static let projectKeyKey = "project_key"
    private static let apiUrlKey = "api_url"

    static let defaultProjectKey = "PV77YHL7qnGvsdmpTs7gimsxUvY-Znl2"

    private static var userDefaults: UserDefaults { .standard }

    struct Options: Codable {
        var analytics = false
        // Older saved options have no sandbox setting.
        var sandbox: Bool?
        var cache = "Month"
        var logLevel = Qonversion.LogLevel.verbose.rawValue
        var collectIDFA = true
        var separateStorage = false

        static let lifetimes: [(String, Qonversion.EntitlementsCacheLifetime)] = [
            ("Week", .week), ("Two weeks", .twoWeeks), ("Month", .month),
            ("Two months", .twoMonths), ("Three months", .threeMonths),
            ("Six months", .sixMonths), ("Year", .year), ("Unlimited", .unlimited)
        ]

        var lifetime: Qonversion.EntitlementsCacheLifetime {
            Self.lifetimes.first { $0.0 == cache }?.1 ?? .month
        }
    }

    private static let optionsKey = "sample.launchOptions"
    static let options: Options = {
        guard let data = userDefaults.data(forKey: optionsKey),
              let stored = try? JSONDecoder().decode(Options.self, from: data) else { return Options() }
        return stored
    }()

    static var isSandbox: Bool { options.sandbox == true || getProjectKey().hasPrefix("test_") }
    static var isAnalytics: Bool { options.analytics }

    static func getProjectKey() -> String {
        guard let stored: String = userDefaults.string(forKey: projectKeyKey), !stored.isEmpty else {
            return defaultProjectKey
        }

        return stored
    }

    /// nil means production — the SDK's own default host.
    static func getApiUrl() -> String? {
        return userDefaults.string(forKey: apiUrlKey)
    }

    static func storeConfiguration(projectKey: String, apiUrl: String?, options: Options) {
        userDefaults.set(try? JSONEncoder().encode(options), forKey: optionsKey)
        if projectKey.isEmpty {
            userDefaults.removeObject(forKey: projectKeyKey)
        } else {
            userDefaults.set(projectKey, forKey: projectKeyKey)
        }

        if let apiUrl: String = apiUrl, !apiUrl.isEmpty {
            userDefaults.set(apiUrl, forKey: apiUrlKey)
        } else {
            userDefaults.removeObject(forKey: apiUrlKey)
        }
    }

    static func resetConfiguration() {
        userDefaults.removeObject(forKey: optionsKey)
        userDefaults.removeObject(forKey: projectKeyKey)
        userDefaults.removeObject(forKey: apiUrlKey)
    }

    static var hasCustomConfiguration: Bool {
        return getApiUrl() != nil || userDefaults.string(forKey: projectKeyKey)?.isEmpty == false
    }
}
