//
//  Configuration.swift
//  Qonversion
//
//  Created by Suren Sarkisyan on 28.03.2024.
//

import Foundation

extension Qonversion {
    
    /// Controls how Qonversion classifies new users, even before a purchase.
    /// StoreKit still determines the environment of each transaction.
    public enum Environment: Sendable {
        /// Use the project key as supplied.
        case production
        /// Use the sandbox credential for test builds.
        case sandbox
    }

    /// Struct used to set the SDK main and additional configurations.
    // @unchecked: UserDefaults is thread-safe; everything else is immutable.
    public struct Configuration: @unchecked Sendable {
        
        /// Effective credential shared by authorization, migration and cache partitioning.
        let apiKey: String
        
        /// Launch mode of the Qonversion SDK.
        let launchMode: LaunchMode
        
        var userDefaults: UserDefaults? = nil

        /// Base API url: the normalized proxy url when set, nil otherwise.
        let baseURL: String?

        /// How long cached entitlements stay eligible for the local fallback.
        let entitlementsCacheLifetime: EntitlementsCacheLifetime

        /// Minimal severity the SDK writes to the unified log.
        let logLevel: LogLevel

        /// Initializer of Configuration.
        /// 
        /// Launch with ``Qonversion/LaunchMode/analytics`` mode to use Qonversion with your existing in-app subscription flow to get comprehensive subscription analytics and user engagement tools, and send the data to the leading marketing, analytics, and engagement platforms.
        /// - Important: Using ``Qonversion/LaunchMode/analytics`` you should process purchases by yourself. Qonversion SDK will only track revenue, but not finish transactions.
        /// - Parameters:
        ///   - projectKey: Your project key from the Qonversion dashboard.
        ///   - launchMode: launch mode of the Qonversion SDK.
        ///   - environment: use `.sandbox` for test builds. The default `.production` leaves
        ///     the key unchanged, including any existing `test_` prefix. Switching credentials
        ///     between launches resets the local user and caches like a project change.
        ///   - proxyURL: URL of your proxy server which redirects all the requests from the app to our API. Please, check the documentation and contact us before using this feature.
        ///   - entitlementsCacheLifetime: how long cached entitlements stay eligible for the local fallback when the backend is unreachable. The default value is `.month`.
        ///   - logLevel: minimal severity the SDK writes to the unified log. The default value is `.verbose`.
        ///   - userDefaults: a custom UserDefaults (e.g. an app-group suite) to
        ///     share the SDK state with app extensions. When nil, the
        ///     Qonversion-owned internal suite is used. Decide once, before the
        ///     first release: the SDK state does not move between the two
        ///     domains, so adding this later starts the install over as a new
        ///     anonymous user with no entitlements cache.
        public init(projectKey: String, launchMode: LaunchMode, environment: Environment = .production, proxyURL: String? = nil, entitlementsCacheLifetime: EntitlementsCacheLifetime = .month, logLevel: LogLevel = .verbose, userDefaults: UserDefaults? = nil) {
            self.apiKey = environment == .sandbox && !projectKey.hasPrefix("test_") ? "test_" + projectKey : projectKey
            self.launchMode = launchMode
            self.baseURL = proxyURL.map(Configuration.normalizedBaseURL)
            self.entitlementsCacheLifetime = entitlementsCacheLifetime
            self.logLevel = logLevel
            self.userDefaults = userDefaults
        }

        private static func normalizedBaseURL(_ url: String) -> String {
            var result: String = url
            if !result.hasPrefix("http://") && !result.hasPrefix("https://") {
                result = "https://" + result
            }
            if !result.hasSuffix("/") {
                result += "/"
            }
            return result
        }
        
    }
}
