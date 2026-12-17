import Foundation

/// Moves the SDK's allowlisted values out of the host application's standard
/// defaults and keeps externally-authored compatibility values synchronized.
///
/// One process-wide lock covers migrations so concurrent initialization cannot interleave a
/// destination check with another migration.
final class DefaultSuiteMigration {

    private static let lock = NSLock()

    private let source: UserDefaults
    private let destination: UserDefaults

    init(source: UserDefaults, destination: UserDefaults) {
        self.source = source
        self.destination = destination
    }

    func move(keys: [String]) {
        Self.lock.withLock {
            // The account and project form a single snapshot. Filling individual
            // gaps from a different domain can grant its cached access to this user.
            // Leave a conflicting source intact, including undelivered payments.
            for identityKey in [SDKStorageKeys.apiKey, "qonversion.keys.userId"] {
                if let current = destination.string(forKey: identityKey),
                   current != source.string(forKey: identityKey) {
                    return
                }
            }

            // Keep the entire identity snapshot in the source until every
            // pending write has a destination. An interruption during copy
            // can then resume without failing the account check above.
            var copied: [String] = []
            for key in Set(keys) {
                guard let sourceValue = source.object(forKey: key) else {
                    continue
                }

                if destination.object(forKey: key) == nil {
                    destination.set(sourceValue, forKey: key)
                }
                copied.append(key)
            }
            for key in copied {
                source.removeObject(forKey: key)
            }
        }
    }

    func synchronize(keys: [String]) {
        Self.lock.withLock {
            for key in Set(keys) {
                if let sourceValue = source.object(forKey: key) {
                    destination.set(sourceValue, forKey: key)
                } else {
                    destination.removeObject(forKey: key)
                }
            }
        }
    }
}
