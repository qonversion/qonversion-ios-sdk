//
//  RemoteConfigManager.swift
//  Qonversion
//
//  Created by Kamo Spertsyan on 11.04.2024.
//

import Foundation

fileprivate enum Constants: String {
    case emptyContextKey = ""
}

// @unchecked: the cache, the generations and the load registry are lock-guarded.
final class RemoteConfigManager: RemoteConfigManagerInterface, @unchecked Sendable {

    private let remoteConfigService: RemoteConfigServiceInterface
    private let userManager: UserManagerInterface
    private let userPropertiesManager: UserPropertiesManagerInterface
    private let fallbackService: FallbackServiceInterface
    private let logger: LoggerWrapper
    // Optional synchronization points for race tests. Both run outside the lock.
    private let beforeCacheLookup: (@Sendable () async -> Void)?
    private let onLoadJoined: (@Sendable () -> Void)?

    private let lock = NSLock()
    private var loadedConfigs: [String: Qonversion.RemoteConfig] = [:]

    /// Bumped by every invalidation (user switch, identity change, attach/detach,
    /// ``invalidateRemoteConfigsCache()``): a response whose request was sent
    /// before the bump is never cached.
    private var cacheGeneration = 0

    /// Bumped by a user switch only. Every answer — a response, a re-issue
    /// baseline or the bundled fallback — is checked against the generation
    /// its caller started at, so nothing computed for (or failing on behalf of)
    /// the previous user ever reaches the host.
    private var userGeneration = 0

    /// The joinable load per context key: concurrent callers share one request.
    private var loadTasks: [String: LoadEntry] = [:]

    /// Every unfinished load, joinable or not. An invalidation can deregister a
    /// load that is still running; a user switch must cancel it all the same.
    private var liveLoads: [ObjectIdentifier: LoadEntry] = [:]

    /// One single-config load. Mutable fields are guarded by `lock`.
    private final class LoadEntry: @unchecked Sendable {
        let userGeneration: Int
        var task: Task<Qonversion.RemoteConfig, Error>?
        /// The cache generation of the request on the wire; nil while none is
        /// (before the first request, or between the response and the re-issue).
        var requestGeneration: Int?
        var isReissued = false

        init(userGeneration: Int) {
            self.userGeneration = userGeneration
        }
    }

    init(
        remoteConfigService: RemoteConfigServiceInterface,
        userManager: UserManagerInterface,
        userPropertiesManager: UserPropertiesManagerInterface,
        fallbackService: FallbackServiceInterface,
        logger: LoggerWrapper,
        beforeCacheLookup: (@Sendable () async -> Void)? = nil,
        onLoadJoined: (@Sendable () -> Void)? = nil
    ) {
        self.remoteConfigService = remoteConfigService
        self.userManager = userManager
        self.userPropertiesManager = userPropertiesManager
        self.fallbackService = fallbackService
        self.logger = logger
        self.beforeCacheLookup = beforeCacheLookup
        self.onLoadJoined = onLoadJoined
    }

    /// A config requested while an identify is switching the uid would belong
    /// to the previous user, so the gate runs before anything is served — the
    /// cache included.
    private func awaitUserStability() async throws {
        try await userManager.awaitUserStability()
    }

    /// Pending properties must reach the backend before the config is computed.
    /// A flush failure is not fatal — properties retry on their own schedule.
    private func prepareUserForRemoteConfig() async throws {
        _ = try await userManager.obtainUser()
        try? await userPropertiesManager.sendProperties(force: true)
    }

    // MARK: - Single config

    func loadRemoteConfig(contextKey: String?) async throws -> Qonversion.RemoteConfig {
        let finalKey: String = contextKey ?? Constants.emptyContextKey.rawValue
        var userGeneration: Int?

        do {
            try await awaitUserStability()
            let generation = currentUserGeneration()
            userGeneration = generation

            await beforeCacheLookup?()
            if let cached: Qonversion.RemoteConfig = try cachedConfig(for: finalKey, user: generation) {
                return cached
            }

            let config: Qonversion.RemoteConfig = try await joinedLoadTask(for: finalKey, contextKey: contextKey, user: generation).value
            try ensureCurrentUser(userGeneration)
            return config
        } catch {
            // Checked before the fallback: URLError(.cancelled) and a network
            // error that outlived its user both satisfy the fallback rule, but
            // neither may be answered once the user is no longer current.
            if error.isCancellation || !isCurrentUser(userGeneration) { throw abandoned(error) }
            guard error.allowsBundledRemoteConfigFallback else { throw error }
            let fallback = fallbackRemoteConfig(for: finalKey)
            guard isCurrentUser(userGeneration) else { throw abandoned(error) }
            guard let fallback else { throw error }

            logger.warning("Remote config request failed, using the bundled fallback file: " + error.message)
            return fallback
        }
    }

    private func joinedLoadTask(for key: String, contextKey: String?, user: Int) throws -> Task<Qonversion.RemoteConfig, Error> {
        lock.lock()
        guard user == userGeneration else {
            lock.unlock()
            throw CancellationError()
        }
        if let task = loadTasks[key]?.task {
            lock.unlock()
            onLoadJoined?()
            return task
        }
        defer { lock.unlock() }

        let entry = LoadEntry(userGeneration: userGeneration)
        let task = Task { [weak self] () throws -> Qonversion.RemoteConfig in
            guard let self else { throw QonversionError.initializationError() }
            defer { self.finishLoad(entry, for: key) }

            try await self.prepareUserForRemoteConfig()
            let first: Qonversion.RemoteConfig
            do {
                first = try await self.sendRequest(of: entry, contextKey: contextKey)
            } catch {
                guard !error.isCancellation, self.settle(entry, with: nil, for: key) else { throw error }
                return try await self.reissue(entry, baseline: nil, for: key, contextKey: contextKey)
            }
            guard self.settle(entry, with: first, for: key) else { return first }

            return try await self.reissue(entry, baseline: first, for: key, contextKey: contextKey)
        }
        entry.task = task
        loadTasks[key] = entry
        liveLoads[ObjectIdentifier(entry)] = entry

        return task
    }

    /// The single re-issue of a load superseded by an invalidation (6.18
    /// parity): every awaiter — the starter and every joiner, before or after
    /// the invalidation — receives the fresh evaluation. A failed re-issue
    /// uses the superseded evaluation if available. Otherwise the fresh error
    /// determines fallback eligibility. A user switch outranks both.
    private func reissue(_ entry: LoadEntry, baseline: Qonversion.RemoteConfig?, for key: String, contextKey: String?) async throws -> Qonversion.RemoteConfig {
        do {
            try await awaitUserStability()
            try await prepareUserForRemoteConfig()
            let fresh: Qonversion.RemoteConfig = try await sendRequest(of: entry, contextKey: contextKey)
            _ = settle(entry, with: fresh, for: key)
            return fresh
        } catch {
            try ensureCurrentUser(entry.userGeneration)
            guard !error.isCancellation, let baseline else { throw error }

            logger.warning("Remote config re-issue after the cache invalidation failed, using the superseded evaluation: " + error.message)
            return baseline
        }
    }

    /// Never sends a request, nor returns a response, for a user other than
    /// the load's own.
    private func sendRequest(of entry: LoadEntry, contextKey: String?) async throws -> Qonversion.RemoteConfig {
        lock.lock()
        let isSameUser: Bool = entry.userGeneration == userGeneration
        if isSameUser { entry.requestGeneration = cacheGeneration }
        lock.unlock()
        guard isSameUser else { throw CancellationError() }

        let config: Qonversion.RemoteConfig = try await remoteConfigService.loadRemoteConfig(contextKey: contextKey)
        try ensureCurrentUser(entry.userGeneration)
        return config
    }

    /// Returns true when the response was superseded by an invalidation and
    /// the load still has its one re-issue (it must also still be joinable: a
    /// user switch deregisters it). Otherwise the load settles: a still-current
    /// response is cached and the load leaves the registry in the same step,
    /// so a later caller hits the cache instead of joining a decided load.
    private func settle(_ entry: LoadEntry, with config: Qonversion.RemoteConfig?, for key: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }

        let isCurrent: Bool = entry.requestGeneration == cacheGeneration
        entry.requestGeneration = nil

        if !isCurrent, !entry.isReissued, loadTasks[key] === entry {
            entry.isReissued = true
            return true
        }

        if isCurrent, let config { loadedConfigs[key] = config }
        if loadTasks[key] === entry { loadTasks[key] = nil }
        return false
    }

    private func finishLoad(_ entry: LoadEntry, for key: String) {
        lock.lock()
        defer { lock.unlock() }
        if loadTasks[key] === entry { loadTasks[key] = nil }
        liveLoads[ObjectIdentifier(entry)] = nil
    }

    private func cachedConfig(for key: String, user: Int) throws -> Qonversion.RemoteConfig? {
        lock.lock()
        defer { lock.unlock() }
        guard user == userGeneration else { throw CancellationError() }
        return loadedConfigs[key]
    }

    // MARK: - Lists

    func loadRemoteConfigList() async throws -> Qonversion.RemoteConfigList {
        try await loadList(fallback: { $0 }) {
            try await self.remoteConfigService.loadRemoteConfigList()
        }
    }

    func loadRemoteConfigList(contextKeys: [String], includeEmptyContextKey: Bool) async throws -> Qonversion.RemoteConfigList {
        // Duplicate keys must not fake a full cache hit.
        var requestedKeys: [String] = []
        for key in contextKeys where !requestedKeys.contains(key) {
            requestedKeys.append(key)
        }
        if includeEmptyContextKey && !requestedKeys.contains(Constants.emptyContextKey.rawValue) {
            requestedKeys.append(Constants.emptyContextKey.rawValue)
        }

        let fallback: ([Qonversion.RemoteConfig]) -> [Qonversion.RemoteConfig] = { configs in
            configs.filter { config in
                if let contextKey: String = config.source?.contextKey {
                    return contextKeys.contains(contextKey)
                }
                return includeEmptyContextKey
            }
        }

        return try await loadList(cachedKeys: requestedKeys, fallback: fallback) {
            try await self.remoteConfigService.loadRemoteConfigList(contextKeys: contextKeys, includeEmptyContextKey: includeEmptyContextKey)
        }
    }

    /// Lists are not shared nor re-issued: an invalidation mid-flight delivers
    /// the list uncached (6.18 parity); a user switch fails it as cancelled.
    private func loadList(cachedKeys: [String]? = nil, fallback: ([Qonversion.RemoteConfig]) -> [Qonversion.RemoteConfig], request: () async throws -> Qonversion.RemoteConfigList) async throws -> Qonversion.RemoteConfigList {
        var userGeneration: Int?

        do {
            try await awaitUserStability()
            let generation = currentUserGeneration()
            userGeneration = generation

            if let cachedKeys {
                await beforeCacheLookup?()
                let cached: [Qonversion.RemoteConfig] = try cachedConfigs(for: cachedKeys, user: generation)
                if cached.count == cachedKeys.count {
                    return Qonversion.RemoteConfigList(remoteConfigs: cached)
                }
            }

            try await prepareUserForRemoteConfig()

            let cacheGeneration: Int = currentCacheGeneration()
            let remoteConfigList: Qonversion.RemoteConfigList = try await request()
            try cacheLoadedList(remoteConfigList, cacheGeneration: cacheGeneration, userGeneration: userGeneration)
            return remoteConfigList
        } catch {
            if error.isCancellation || !isCurrentUser(userGeneration) { throw abandoned(error) }
            guard error.allowsBundledRemoteConfigFallback else { throw error }
            let configs = fallbackService.obtainFallbackData()?.remoteConfigs.map(fallback)
            guard isCurrentUser(userGeneration) else { throw abandoned(error) }
            guard let configs else { throw error }

            logger.warning("Remote config list request failed, using the bundled fallback file: " + error.message)
            return Qonversion.RemoteConfigList(remoteConfigs: configs)
        }
    }

    private func cachedConfigs(for contextKeys: [String], user: Int) throws -> [Qonversion.RemoteConfig] {
        lock.lock()
        defer { lock.unlock() }
        guard user == userGeneration else { throw CancellationError() }
        return contextKeys.compactMap { loadedConfigs[$0] }
    }

    private func cacheLoadedList(_ remoteConfigList: Qonversion.RemoteConfigList, cacheGeneration generation: Int, userGeneration requestUser: Int?) throws {
        lock.lock()
        defer { lock.unlock() }

        guard requestUser == nil || requestUser == userGeneration else { throw CancellationError() }
        guard generation == cacheGeneration else { return }

        remoteConfigList.remoteConfigs.forEach { remoteConfig in
            // A config without a source serves no context key: caching it under
            // "" would shadow the empty-context-key config.
            guard let source: Qonversion.RemoteConfig.Source = remoteConfig.source else { return }

            loadedConfigs[source.contextKey ?? Constants.emptyContextKey.rawValue] = remoteConfig
        }
    }

    // MARK: - Attach / detach

    func attachUserToRemoteConfig(id: String) async throws {
        try await changeAssignment { try await $0.attachUserToRemoteConfig(id: id) }
    }

    func detachUserFromRemoteConfig(id: String) async throws {
        try await changeAssignment { try await $0.detachUserFromRemoteConfig(id: id) }
    }

    func attachUserToExperiment(id: String, groupId: String) async throws {
        try await changeAssignment { try await $0.attachUserToExperiment(id: id, groupId: groupId) }
    }

    func detachUserFromExperiment(id: String) async throws {
        try await changeAssignment { try await $0.detachUserFromExperiment(id: id) }
    }

    /// Gated on user stability (an attach mid-identify would bind the
    /// pre-identify user). A successful change invalidates exactly like
    /// ``invalidateRemoteConfigsCache()`` (6.18 parity): in-flight loads
    /// re-issue and deliver the post-change evaluation. The invalidation runs
    /// after the backend confirmed the change, so the re-issue cannot race it.
    private func changeAssignment(_ change: (RemoteConfigServiceInterface) async throws -> Void) async throws {
        try await awaitUserStability()
        let generation = currentUserGeneration()
        let user = try await userManager.obtainUser()
        guard isCurrentUser(generation) else { throw abandoned(CancellationError()) }
        // A switch after this check must not redirect the write to a user
        // whose cache this completion cannot invalidate.
        try await change(remoteConfigService.forAssignments(userId: user.id))
        invalidateRemoteConfigsCache(ifUserIs: generation)
    }

    // MARK: - Invalidation

    /// No request of its own; synchronous, so a same-uid identify invalidates
    /// before it releases the callers parked on the stability gate.
    /// - A load whose request is not on the wire yet needs nothing: it sends
    ///   after this call.
    /// - A first request on the wire stays joinable and re-issues once.
    /// - A re-issue on the wire is deregistered: its own awaiters get it
    ///   uncached, new callers start a fresh load.
    /// - An in-flight list is delivered uncached.
    func invalidateRemoteConfigsCache() {
        invalidateRemoteConfigsCache(ifUserIs: nil)
    }

    private func invalidateRemoteConfigsCache(ifUserIs generation: Int?) {
        lock.lock()
        defer { lock.unlock() }
        guard generation == nil || generation == userGeneration else { return }

        cacheGeneration += 1
        loadedConfigs = [:]
        for (key, entry) in loadTasks where entry.isReissued && entry.requestGeneration != nil {
            loadTasks[key] = nil
        }
    }

    // MARK: - Private

    private func fallbackRemoteConfig(for key: String) -> Qonversion.RemoteConfig? {
        guard let configs: [Qonversion.RemoteConfig] = fallbackService.obtainFallbackData()?.remoteConfigs else { return nil }

        return configs.first { ($0.source?.contextKey ?? Constants.emptyContextKey.rawValue) == key }
    }

    private func currentCacheGeneration() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return cacheGeneration
    }

    private func currentUserGeneration() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return userGeneration
    }

    /// nil: the caller failed before it was bound to a user (the gate itself).
    private func isCurrentUser(_ generation: Int?) -> Bool {
        guard let generation else { return true }
        return generation == currentUserGeneration()
    }

    private func ensureCurrentUser(_ generation: Int?) throws {
        guard isCurrentUser(generation) else { throw CancellationError() }
    }

    /// The public face of a load abandoned by a user switch: always a
    /// QonversionError of type `.cancelled`, never a bare CancellationError
    /// nor the previous user's own failure.
    private func abandoned(_ error: Error) -> Error {
        error.isCancellation ? error.classifiedForPublicAPI : QonversionError(type: .cancelled, message: nil, error: error)
    }
}

// MARK: - UserChangedObserver

extension RemoteConfigManager: UserChangedObserver {

    func userDidChange() {
        lock.lock()
        cacheGeneration += 1
        userGeneration += 1
        loadedConfigs = [:]
        loadTasks = [:]
        // Deregistered loads included: an invalidation may have taken a load
        // out of `loadTasks` while it was still running for this user.
        let previousUserLoads: [Task<Qonversion.RemoteConfig, Error>] = liveLoads.values.compactMap { $0.task }
        liveLoads = [:]
        lock.unlock()

        previousUserLoads.forEach { $0.cancel() }
    }

    /// Same uid, new identity: the targeting inputs moved, but the in-flight
    /// loads still belong to this user, so they re-issue instead of being
    /// cancelled (6.18 DEV-1236 B4 parity).
    func userIdentityDidChange() {
        invalidateRemoteConfigsCache()
    }
}

fileprivate extension Error {

    /// 6.18 `shouldFireFallback` parity: server (5xx) and connection errors,
    /// plus a request the SDK's own rate limiter short-circuited — no network
    /// attempt was made, which is exactly what the bundled payload is for. A
    /// server 429 carries its status code and is not covered.
    var allowsBundledRemoteConfigFallback: Bool {
        allowsLocalEntitlementsFallback || isLocallyRateLimited
    }

    private var isLocallyRateLimited: Bool {
        guard let qonversionError = self as? QonversionError else { return false }
        if qonversionError.type == .rateLimitExceeded && backendStatusCode == nil { return true }
        return qonversionError.error?.isLocallyRateLimited ?? false
    }
}
