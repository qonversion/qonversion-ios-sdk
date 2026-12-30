import CryptoKit
import Foundation

/// Persistence selection for the SDK.
enum QonversionDefaults {

    /// Per-app on purpose. A non-sandboxed macOS process maps a suite to a file
    /// in the user's own preferences folder, so a fixed name would be one store
    /// shared by every Qonversion app the user has installed.
    static let suiteName = suiteName(bundleIdentifier: Bundle.main.bundleIdentifier, executableURL: Bundle.main.executableURL)

    private static let suiteNamePrefix = "io.qonversion.sdk."
    private static let processSuite = suiteNamePrefix + "_process." + UUID().uuidString

    static func suiteName(bundleIdentifier: String?, executableURL: URL?) -> String {
        if let bundleIdentifier, !bundleIdentifier.isEmpty { return suiteNamePrefix + bundleIdentifier }

        // Two unbundled hosts may share a filename. Hash the entire resolved
        // path to keep the preferences domain bounded and independent of cwd.
        guard let url = executableURL, url.isFileURL, url.path.hasPrefix("/") else { return processSuite }
        let path = url.resolvingSymlinksInPath().standardizedFileURL.path
        let digest = SHA256.hash(data: Data(path.utf8)).map { String(format: "%02x", $0) }.joined()
        return suiteNamePrefix + "_executable." + digest
    }

    // Unbundled executables with the same filename share .standard.
    // The old fixed 6.x mirror has no reliable owner either.
    static func migrationSources(hasCustomDefaults: Bool, bundleIdentifier: String?) -> (standard: Bool, mirror: UserDefaults?) {
        let standard = !hasCustomDefaults && bundleIdentifier?.isEmpty == false
        let mirror = standard || hasCustomDefaults ? UserDefaults(suiteName: LegacyDefaults.suiteName) : nil
        return (standard, mirror)
    }

    static let sourceOverrideKeys = [
        "com.qonversion.keys.source",
        "com.qonversion.keys.sourceVersion"
    ]

    static func resolve(_ customDefaults: UserDefaults?) -> UserDefaults {
        if let customDefaults {
            return customDefaults
        }

        // A fixed, valid suite name is expected to be constructible on every
        // supported Foundation platform. Falling back to .standard would
        // silently change the storage domain, so fail loudly instead.
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            preconditionFailure("Unable to create Qonversion UserDefaults suite")
        }

        return defaults
    }

    static func moveStandardValues(from source: UserDefaults, to destination: UserDefaults, apiKey: String, internalConfig: InternalConfig) {
        let keys = SDKStorageKeys.defaultSuiteMigrationKeys(currentApiKey: apiKey, standardDefaults: source)
        DefaultSuiteMigration(source: source, destination: destination).move(keys: keys, legacyProject: apiKey, internalConfig: internalConfig)
    }

    static func synchronizeStandardValues(
        from source: UserDefaults = .standard,
        to destination: UserDefaults,
        keys: [String]
    ) {
        DefaultSuiteMigration(
            source: source,
            destination: destination
        ).synchronize(keys: keys)
    }
}
