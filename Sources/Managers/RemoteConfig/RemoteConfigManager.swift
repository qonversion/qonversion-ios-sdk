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

// @unchecked: the cache and generation are lock-guarded.
final class RemoteConfigManager: RemoteConfigManagerInterface, @unchecked Sendable {

    private let remoteConfigService: RemoteConfigServiceInterface
    private let userManager: UserManagerInterface
    private let userPropertiesManager: UserPropertiesManagerInterface
    private let fallbackService: FallbackServiceInterface
    private let logger: LoggerWrapper

    // The cache is read/written from concurrent loads and cleared from the
    // user-change notification thread.
    private let lock = NSLock()
    private var loadedConfigs: [String: Qonversion.RemoteConfig] = [:]

    /// Bumped on every invalidation (user switch, attach/detach and
    /// ``invalidateRemoteConfigsCache()``): a load whose request started before
    /// the bump must not cache its (superseded) response.
    private var cacheGeneration = 0

    /// Bumped only by the invalidations whose in-flight LIST responses must be
    /// discarded rather than delivered: a user switch, and attach/detach as
    /// before. ``invalidateRemoteConfigsCache()`` leaves it alone — an in-flight
    /// list load completes with the evaluation it started with (6.x parity).
    private var listDiscardGeneration = 0

    /// One in-flight load per context key: N concurrent callers share a single
    /// request instead of racing each other into the rate limiter.
    private var loadTasks: [String: LoadEntry] = [:]

    /// The registry record of one in-flight single-config load. Every field is
    /// read and written under `lock`.
    private final class LoadEntry: @unchecked Sendable {
        var task: Task<Qonversion.RemoteConfig, Error>?
        /// The cache generation the current request was sent at; nil while no
        /// request is on the wire yet (the user gate or the properties flush is
        /// still running), so an invalidation in that window needs no re-issue.
        var requestGeneration: Int?
        /// ``invalidateRemoteConfigsCache()`` landed while the request was on
        /// the wire: its response is superseded and the load re-issues once.
        var isSuperseded = false
        /// The single re-issue already happened.
        var isReissued = false
        /// The load decided its final answer: a later invalidation must not
        /// hand that answer to a new caller.
        var isSettled = false
    }

    init(remoteConfigService: RemoteConfigServiceInterface, userManager: UserManagerInterface, userPropertiesManager: UserPropertiesManagerInterface, fallbackService: FallbackServiceInterface, logger: LoggerWrapper) {
        self.remoteConfigService = remoteConfigService
        self.userManager = userManager
        self.userPropertiesManager = userPropertiesManager
        self.fallbackService = fallbackService
        self.logger = logger
    }

    /// Production's "user stability" rule: a config requested while an
    /// identify is switching the uid would belong to the previous user, so the
    /// gate runs before anything is served — the cache included.
    private func awaitUserStability() async throws {
        try await userManager.awaitUserStability()
    }

    /// Remote configs are computed per user from fresh segmentation data: the
    /// pending properties batch must reach the backend before the config is
    /// computed. A flush failure is not fatal — properties retry on their own
    /// schedule.
    private func prepareUserForRemoteConfig() async throws {
        _ = try await userManager.obtainUser()
        try? await userPropertiesManager.sendProperties(force: true)
    }

    func loadRemoteConfig(contextKey: String?) async throws -> Qonversion.RemoteConfig {
        let finalKey: String = contextKey ?? Constants.emptyContextKey.rawValue

        do {
            try await awaitUserStability()

            if let cached: Qonversion.RemoteConfig = cachedConfig(for: finalKey) {
                return cached
            }

            let entry: LoadEntry = joinedLoadEntry(for: finalKey, contextKey: contextKey)
            defer { clearLoadEntry(entry, for: finalKey) }

            do {
                guard let task: Task<Qonversion.RemoteConfig, Error> = entry.task else { throw QonversionError.initializationError() }
                return try await task.value
            } catch {
                // userDidChange cancels the loads of the previous user. A bare
                // CancellationError is a Swift runtime type: it must never
                // reach the host through a public API that documents
                // QonversionError.
                throw error.classifiedForPublicAPI
            }
        } catch {
            // Cancellation is checked FIRST: a load the SDK abandoned because
            // the user switched has no answer, and serving the bundled
            // fallback instead would hand the caller a config for a user that
            // is no longer current. URLError(.cancelled) satisfies
            // allowsLocalEntitlementsFallback, so the order matters here.
            guard !error.isCancellation else { throw error.classifiedForPublicAPI }
            guard error.allowsLocalEntitlementsFallback, let fallback: Qonversion.RemoteConfig = fallbackRemoteConfig(for: finalKey) else { throw error.classifiedForPublicAPI }

            logger.warning("Remote config request failed, using the bundled fallback file: " + error.message)
            return fallback
        }
    }

    private func joinedLoadEntry(for key: String, contextKey: String?) -> LoadEntry {
        lock.lock()
        defer { lock.unlock() }

        if let inFlight: LoadEntry = loadTasks[key] {
            return inFlight
        }

        let entry = LoadEntry()
        entry.task = Task { [weak self] () throws -> Qonversion.RemoteConfig in
            guard let self else { throw QonversionError.initializationError() }

            try await self.prepareUserForRemoteConfig()

            // Snapshotted right before the request, like every other loader.
            let generation: Int = self.beginRequest(of: entry)
            let remoteConfig: Qonversion.RemoteConfig = try await self.remoteConfigService.loadRemoteConfig(contextKey: contextKey)
            // Abandoned by a user switch while the request was in flight: this
            // config was computed for the previous user, so it is neither
            // cached nor returned. The awaiter gets a classified
            // QonversionError, never a bare CancellationError.
            try Task.checkCancellation()
            guard self.settleOrReissue(entry, config: remoteConfig, for: key, requestGeneration: generation) else {
                return remoteConfig
            }

            return try await self.reissueSupersededLoad(entry, baseline: remoteConfig, for: key, contextKey: contextKey)
        }
        loadTasks[key] = entry

        return entry
    }

    /// The single re-issue of a load superseded by
    /// ``invalidateRemoteConfigsCache()`` (6.x parity): its awaiters — the
    /// caller that started it and everyone who joined, before or after the
    /// invalidation — receive a fresh evaluation. A failed re-issue degrades to
    /// the superseded but valid evaluation, which also outranks the bundled
    /// fallback: a real user-specific evaluation seconds old beats
    /// shipped-in-binary defaults. A user switch still wins over both.
    private func reissueSupersededLoad(_ entry: LoadEntry, baseline: Qonversion.RemoteConfig, for key: String, contextKey: String?) async throws -> Qonversion.RemoteConfig {
        do {
            // The re-issue goes through the same gate and properties flush as
            // any load: properties set before the invalidation reach the
            // backend before the fresh evaluation is computed.
            try await awaitUserStability()
            try await prepareUserForRemoteConfig()

            let generation: Int = beginRequest(of: entry)
            let remoteConfig: Qonversion.RemoteConfig = try await remoteConfigService.loadRemoteConfig(contextKey: contextKey)
            try Task.checkCancellation()
            settle(entry, config: remoteConfig, for: key, requestGeneration: generation)

            return remoteConfig
        } catch {
            if Task.isCancelled || error.isCancellation { throw error }

            markSettled(entry)
            logger.warning("Remote config re-issue after the cache invalidation failed, using the superseded evaluation: " + error.message)

            return baseline
        }
    }

    private func beginRequest(of entry: LoadEntry) -> Int {
        lock.lock()
        defer { lock.unlock() }
        entry.requestGeneration = cacheGeneration
        return cacheGeneration
    }

    /// Returns true when the response was superseded by
    /// ``invalidateRemoteConfigsCache()`` and the load must re-issue; otherwise
    /// caches the response (if no invalidation moved the generation) and
    /// settles the load. A deregistered load (user switch, attach/detach) never
    /// re-issues: nobody new can join it.
    private func settleOrReissue(_ entry: LoadEntry, config: Qonversion.RemoteConfig, for key: String, requestGeneration: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }

        if entry.isSuperseded, !entry.isReissued, loadTasks[key] === entry {
            entry.isSuperseded = false
            entry.isReissued = true
            entry.requestGeneration = nil
            return true
        }

        settleLocked(entry, config: config, for: key, requestGeneration: requestGeneration)
        return false
    }

    private func settle(_ entry: LoadEntry, config: Qonversion.RemoteConfig, for key: String, requestGeneration: Int) {
        lock.lock()
        defer { lock.unlock() }
        settleLocked(entry, config: config, for: key, requestGeneration: requestGeneration)
    }

    private func settleLocked(_ entry: LoadEntry, config: Qonversion.RemoteConfig, for key: String, requestGeneration: Int) {
        entry.isSettled = true
        entry.requestGeneration = nil
        guard requestGeneration == cacheGeneration else { return }
        loadedConfigs[key] = config
    }

    private func markSettled(_ entry: LoadEntry) {
        lock.lock()
        defer { lock.unlock() }
        entry.isSettled = true
        entry.requestGeneration = nil
    }

    private func clearLoadEntry(_ entry: LoadEntry, for key: String) {
        lock.lock()
        defer { lock.unlock() }
        if loadTasks[key] === entry {
            loadTasks[key] = nil
        }
    }

    private func cachedConfig(for key: String) -> Qonversion.RemoteConfig? {
        lock.lock()
        defer { lock.unlock() }
        return loadedConfigs[key]
    }

    func loadRemoteConfigList() async throws -> Qonversion.RemoteConfigList {
        do {
            try await awaitUserStability()
            try await prepareUserForRemoteConfig()

            let generation: (cache: Int, discard: Int) = currentListGenerations()
            let remoteConfigList: Qonversion.RemoteConfigList = try await remoteConfigService.loadRemoteConfigList()
            try checkListNotDiscarded(generation.discard)
            handleLoadedRemoteConfigList(remoteConfigList, generation: generation.cache)
            return remoteConfigList
        } catch {
            guard !error.isCancellation else { throw error.classifiedForPublicAPI }
            guard error.allowsLocalEntitlementsFallback, let configs: [Qonversion.RemoteConfig] = fallbackService.obtainFallbackData()?.remoteConfigs else { throw error.classifiedForPublicAPI }

            logger.warning("Remote config list request failed, using the bundled fallback file: " + error.message)
            return Qonversion.RemoteConfigList(remoteConfigs: configs)
        }
    }

    func loadRemoteConfigList(contextKeys: [String], includeEmptyContextKey: Bool) async throws -> Qonversion.RemoteConfigList {
        // The empty-context config participates in the cache check when
        // requested; duplicate keys must not fake a full hit.
        var requestedKeys: [String] = []
        for key in contextKeys where !requestedKeys.contains(key) {
            requestedKeys.append(key)
        }
        if includeEmptyContextKey && !requestedKeys.contains(Constants.emptyContextKey.rawValue) {
            requestedKeys.append(Constants.emptyContextKey.rawValue)
        }

        do {
            try await awaitUserStability()

            let cachedConfigs: [Qonversion.RemoteConfig] = cachedConfigs(for: requestedKeys)
            if (cachedConfigs.count == requestedKeys.count) {
                return Qonversion.RemoteConfigList(remoteConfigs: cachedConfigs)
            }

            try await prepareUserForRemoteConfig()

            let generation: (cache: Int, discard: Int) = currentListGenerations()
            let remoteConfigList: Qonversion.RemoteConfigList = try await remoteConfigService.loadRemoteConfigList(contextKeys: contextKeys, includeEmptyContextKey: includeEmptyContextKey)
            try checkListNotDiscarded(generation.discard)
            handleLoadedRemoteConfigList(remoteConfigList, generation: generation.cache)
            return remoteConfigList
        } catch {
            guard !error.isCancellation else { throw error.classifiedForPublicAPI }
            guard error.allowsLocalEntitlementsFallback, let allConfigs: [Qonversion.RemoteConfig] = fallbackService.obtainFallbackData()?.remoteConfigs else { throw error.classifiedForPublicAPI }

            logger.warning("Remote config list request failed, using the bundled fallback file: " + error.message)
            let matching: [Qonversion.RemoteConfig] = allConfigs.filter { config in
                if let contextKey: String = config.source?.contextKey {
                    return contextKeys.contains(contextKey)
                }
                return includeEmptyContextKey
            }
            return Qonversion.RemoteConfigList(remoteConfigs: matching)
        }
    }

    /// The stability gate matters as much here as on the loading paths: an
    /// attach issued while an identify is switching the uid would bind the
    /// pre-identify user.
    func attachUserToRemoteConfig(id: String) async throws {
        try await awaitUserStability()
        _ = try await userManager.obtainUser()
        try await remoteConfigService.attachUserToRemoteConfig(id: id)
        invalidateCache()
    }

    func detachUserFromRemoteConfig(id: String) async throws {
        try await awaitUserStability()
        _ = try await userManager.obtainUser()
        try await remoteConfigService.detachUserFromRemoteConfig(id: id)
        invalidateCache()
    }

    func attachUserToExperiment(id: String, groupId: String) async throws {
        try await awaitUserStability()
        _ = try await userManager.obtainUser()
        try await remoteConfigService.attachUserToExperiment(id: id, groupId: groupId)
        invalidateCache()
    }

    func detachUserFromExperiment(id: String) async throws {
        try await awaitUserStability()
        _ = try await userManager.obtainUser()
        try await remoteConfigService.detachUserFromExperiment(id: id)
        invalidateCache()
    }

    /// Attach/detach exist to CHANGE the user's configs — serving the cached
    /// ones afterwards would defeat the call.
    private func invalidateCache() {
        lock.lock()
        // The generation bump keeps an in-flight pre-attach response from
        // repopulating the cache it just cleared.
        cacheGeneration += 1
        listDiscardGeneration += 1
        loadedConfigs = [:]
        // Deregistering the in-flight loads stops a post-attach caller from
        // joining a request that was computed before the attach. Unlike
        // userDidChange they are not cancelled: the response still belongs to
        // the SAME user, so the caller that started it keeps its answer.
        loadTasks = [:]
        lock.unlock()
    }
    
    /// Public invalidation (6.x `invalidateRemoteConfigsCache` parity). No
    /// request of its own: the cache is dropped, so the next load fetches a
    /// fresh evaluation. Synchronous, so a same-uid identify can invalidate
    /// before it releases the callers waiting on the stability gate.
    /// - A single-config load whose request is on the wire stays joinable and
    ///   re-issues once (see ``reissueSupersededLoad``).
    /// - A load (or re-issue) still before its request needs nothing: its
    ///   request is sent after this call.
    /// - A settled load, or a re-issue whose request is on the wire, is
    ///   deregistered, so a new caller is never handed a superseded answer;
    ///   the re-issue's own awaiters get its result uncached (one re-issue
    ///   per load).
    /// - An in-flight list load is delivered as is, without being cached.
    func invalidateRemoteConfigsCache() {
        lock.lock()
        defer { lock.unlock() }

        cacheGeneration += 1
        loadedConfigs = [:]
        for (key, entry) in loadTasks {
            // No request on the wire yet (a first load or a re-issue still in
            // the gate or the flush): it is sent after this call — fresh.
            guard entry.isSettled || entry.requestGeneration != nil else { continue }

            if entry.isSettled || entry.isReissued {
                loadTasks[key] = nil
            } else {
                entry.isSuperseded = true
            }
        }
    }

    // MARK: - Private

    /// The bundled config for the context key ("" is the empty-key config).
    private func fallbackRemoteConfig(for key: String) -> Qonversion.RemoteConfig? {
        guard let configs: [Qonversion.RemoteConfig] = fallbackService.obtainFallbackData()?.remoteConfigs else { return nil }

        return configs.first { ($0.source?.contextKey ?? Constants.emptyContextKey.rawValue) == key }
    }

    private func currentListGenerations() -> (cache: Int, discard: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (cacheGeneration, listDiscardGeneration)
    }

    /// A list that came back after a user switch was computed for the previous
    /// user: it is neither cached nor returned. Throwing cancellation puts it
    /// on the same path as an abandoned single-config load — the caller gets a
    /// classified QonversionError and never the bundled fallback.
    private func checkListNotDiscarded(_ generation: Int) throws {
        lock.lock()
        defer { lock.unlock() }
        guard generation == listDiscardGeneration else { throw CancellationError() }
    }

    private func cachedConfigs(for contextKeys: [String]) -> [Qonversion.RemoteConfig] {
        lock.lock()
        defer { lock.unlock() }
        return contextKeys.compactMap { loadedConfigs[$0] }
    }

    private func handleLoadedRemoteConfigList(_ remoteConfigList: Qonversion.RemoteConfigList, generation: Int) {
        lock.lock()
        defer { lock.unlock() }

        guard generation == cacheGeneration else { return }

        remoteConfigList.remoteConfigs.forEach { remoteConfig in
            // A config the backend reports no source for is assigned to no
            // context key at all: caching it under "" would let it shadow the
            // empty-context-key config that loadRemoteConfig(nil) asks for.
            guard let source: Qonversion.RemoteConfig.Source = remoteConfig.source else { return }

            let contextKey: String = source.contextKey ?? Constants.emptyContextKey.rawValue
            loadedConfigs[contextKey] = remoteConfig
        }
    }
}

// MARK: - UserChangedObserver

extension RemoteConfigManager: UserChangedObserver {

    func userDidChange() {
        lock.lock()
        cacheGeneration += 1
        listDiscardGeneration += 1
        loadedConfigs = [:]
        // The in-flight loads belong to the previous user: the generation guard
        // stops them from CACHING their answer, but a caller joining after the
        // switch would still be handed it.
        let abandoned: [Task<Qonversion.RemoteConfig, Error>] = loadTasks.values.compactMap { $0.task }
        loadTasks = [:]
        lock.unlock()

        abandoned.forEach { $0.cancel() }
    }

    /// The uid stayed but the identity changed (same-uid identify): the
    /// targeting inputs moved, so the cached evaluations are stale — but they
    /// still belong to this user, so in-flight loads re-issue rather than
    /// being cancelled (6.x DEV-1236 B4 parity).
    func userIdentityDidChange() {
        invalidateRemoteConfigsCache()
    }
}
