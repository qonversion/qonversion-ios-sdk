//
//  UserService.swift
//  Qonversion
//
//  Created by Suren Sarkisyan on 10.03.2024.
//

import Foundation

/// Storage keys shared between UserService and the user gate (UserManager).
enum UserServiceStorageKeys: String {
    case userIdKey = "qonversion.keys.userId"
    case externalIdentityKey = "qonversion.keys.identityExternalId"
    // The install's first anonymous uid — logout returns to it.
    case originalUserIdKey = "qonversion.keys.originalUserId"
}

fileprivate enum Constants: String {
    case userIdPrefix = "QON_"
    // The uid keys of the previous production SDK generation.
    case legacyOriginalUserIdKey = "com.qonversion.keys.originalUserID"
    case legacyIdentityKey = "com.qonversion.keys.identityUserID"
    // The backend's answer (422) to a create carrying a uid it already knows.
    case alreadyExistsApiCode = "already_exists"
}

// @unchecked: stateless — every dependency is thread-safe on its own.
final class UserService: UserServiceInterface, @unchecked Sendable {
    
    private let requestProcessor: RequestProcessorInterface
    private let localStorage: LocalStorageInterface
    private let internalConfig: InternalConfig
    
    init(requestProcessor: RequestProcessorInterface, localStorage: LocalStorageInterface, internalConfig: InternalConfig,
         legacyDefaults: UserDefaults? = UserDefaults(suiteName: LegacyDefaults.suiteName)) {
        self.requestProcessor = requestProcessor
        self.localStorage = localStorage
        self.internalConfig = internalConfig
        
        prepareUserId(legacyDefaults: legacyDefaults)
    }
    
    func generateUserId() -> String {
        let uuidString: String = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let userId: String = Constants.userIdPrefix.rawValue + uuidString.lowercased()
        localStorage.set(string: userId, forKey: UserServiceStorageKeys.userIdKey.rawValue)
        internalConfig.userId = userId
        
        return userId
    }
    
    func createUser() async throws -> Qonversion.User {
        let userId: String = internalConfig.userId.isEmpty ? generateUserId() : internalConfig.userId
        do {
            let request = Request.createUser(body: ["id": userId])
            let user: Qonversion.User = try await requestProcessor.process(request: request, responseType: Qonversion.User.self, trigger: RequestTrigger.initialization)

            return user
        } catch {
            // The uid is already taken — which is the normal state of an
            // install upgraded from the previous SDK generation, since it
            // adopts the uid that generation created. The user exists, so the
            // pipeline continues with it instead of failing.
            guard isAlreadyExists(error) else {
                throw QonversionError(type: .userCreationFailed, message: nil, error: error)
            }

            return try await user()
        }
    }
    
    func identity(for externalId: String) async throws -> String? {
        let request = Request.getIdentity(externalId: externalId)
        do {
            let identity: Qonversion.Identity = try await requestProcessor.process(request: request, responseType: Qonversion.Identity.self)

            return identity.userId
        } catch {
            if let qonversionError = error as? QonversionError,
               qonversionError.additionalInfo?[ErrorConstants.statusCodeKey.rawValue] as? Int == 404 {
                return nil
            }
            throw QonversionError(type: .identityLoadingFailed, message: nil, error: error)
        }
    }

    func createIdentity(externalId: String, userId: String?) async throws -> String {
        var body = ["identity_id": externalId]
        body["user_id"] = userId
        let request = Request.createIdentity(body: body)
        do {
            let identity: Qonversion.Identity = try await requestProcessor.process(request: request, responseType: Qonversion.Identity.self)

            if let userId { return identity.userId ?? userId }
            guard identity.id == externalId, let uid = identity.userId, !uid.isEmpty else {
                throw QonversionError(type: .identityCreationFailed)
            }
            return uid
        } catch {
            throw QonversionError(type: .identityCreationFailed, message: nil, error: error)
        }
    }

    func user() async throws -> Qonversion.User {
        let request = Request.getUser(id: internalConfig.userId)
        do {
            let user: Qonversion.User = try await requestProcessor.process(request: request, responseType: Qonversion.User.self, trigger: RequestTrigger.initialization)
            
            return user
        } catch {
            throw QonversionError(type: .userLoadingFailed, message: nil, error: error)
        }
    }
}

// MARK: - Private

extension UserService {

    /// The conflict arrives wrapped by whichever layer failed, so the whole
    /// error chain is inspected, not only its outermost link.
    private func isAlreadyExists(_ error: Error) -> Bool {
        guard let qonversionError = error as? QonversionError else { return false }
        if qonversionError.apiCode == Constants.alreadyExistsApiCode.rawValue { return true }
        guard let underlying: Error = qonversionError.error else { return false }

        return isAlreadyExists(underlying)
    }

    private func prepareUserId(legacyDefaults: UserDefaults?) {
        if let pending = internalConfig.pendingLegacyAccount {
            internalConfig.userId = pending.uid
            return
        }
        if !localStorage.bool(forKey: LegacyDefaults.migrationCompleteKey) {
            if let pendingUid = migrateLegacyUser(from: legacyDefaults) {
                internalConfig.userId = pendingUid
                return
            }
            // Account adoption stays closed even when a cache write failed.
            // The assembly retries those entries only for their recorded owner.
            localStorage.set(bool: true, forKey: LegacyDefaults.migrationCompleteKey)
        }
        let userId: String = localStorage.string(forKey: UserServiceStorageKeys.userIdKey.rawValue) ?? generateUserId()
        internalConfig.userId = userId
        rememberOriginalUserIdIfNeeded(userId)
    }

    // A non-nil UID means the copy is incomplete. Keep the legacy sources
    // for the next launch and never generate a replacement for this buyer.
    private func migrateLegacyUser(from suite: UserDefaults?) -> String? {
        let hostUid = localStorage.string(forKey: LegacyDefaults.userIdKey) ?? localStorage.string(forKey: UserServiceStorageKeys.userIdKey.rawValue)
        let mirror = LegacyDefaults.matchingMirror(for: hostUid, suite: suite)
        func legacyString(_ key: String) -> String? {
            if let value = localStorage.string(forKey: key), !value.isEmpty { return value }
            guard let value = mirror?.string(forKey: key), !value.isEmpty else { return nil }
            return value
        }

        guard let legacyUserId = legacyString(LegacyDefaults.userIdKey) else { return nil }
        localStorage.set(string: legacyUserId, forKey: UserServiceStorageKeys.userIdKey.rawValue)
        let original = legacyString(Constants.legacyOriginalUserIdKey.rawValue)
        let logoutTarget = localStorage.string(forKey: UserServiceStorageKeys.originalUserIdKey.rawValue) ?? original ?? legacyUserId
        rememberOriginalUserIdIfNeeded(logoutTarget)
        if let original, original != legacyUserId {
            // The account switch happened before the Swift ownership journal existed.
            // Unknown StoreKit transactions may still belong to the original UID.
            TransactionAccess(localStorage: localStorage).userDidChange()
        }
        let identity = legacyString(Constants.legacyIdentityKey.rawValue)
        if let identity {
            localStorage.set(string: identity, forKey: UserServiceStorageKeys.externalIdentityKey.rawValue)
        }
        guard localStorage.string(forKey: UserServiceStorageKeys.userIdKey.rawValue) == legacyUserId,
              localStorage.string(forKey: UserServiceStorageKeys.originalUserIdKey.rawValue) == logoutTarget,
              identity == nil || localStorage.string(forKey: UserServiceStorageKeys.externalIdentityKey.rawValue) == identity else {
            internalConfig.pendingLegacyAccount = (legacyUserId, logoutTarget, identity)
            return legacyUserId
        }
        // Drop the mirror before the preferred copy. An interrupted migration
        // can still resume from the preferred account until all values are stored.
        for key in [Constants.legacyOriginalUserIdKey.rawValue, Constants.legacyIdentityKey.rawValue, LegacyDefaults.userIdKey] {
            mirror?.removeObject(forKey: key)
            localStorage.removeObject(forKey: key)
        }
        return nil
    }

    /// The anonymous user this install started with: identity switches move
    /// the uid away, logout must come back — it owns the pre-identify purchases.
    private func rememberOriginalUserIdIfNeeded(_ userId: String) {
        guard localStorage.string(forKey: UserServiceStorageKeys.originalUserIdKey.rawValue) == nil else { return }

        localStorage.set(string: userId, forKey: UserServiceStorageKeys.originalUserIdKey.rawValue)
    }
}
