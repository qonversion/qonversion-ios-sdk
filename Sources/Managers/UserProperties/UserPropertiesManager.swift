//
//  UserPropertiesManager.swift
//  Qonversion
//
//  Created by Kamo Spertsyan on 23.02.2024.
//

import Foundation
#if canImport(AdServices)
import AdServices
#endif

fileprivate enum StringConstants: String {
    // The provider name the backend expects for AdServices tokens.
    case appleAdServicesProvider = "apple_adservices_token"
}

fileprivate enum Constants: Int {
    case sendPropertiesMinDelaySec = 5
    // After this many failed attempts the batch stays in the storage but the
    // scheduling stops; the next setProperty call re-triggers sending.
    case sendPropertiesMaxRetries = 10
    // A forced send drains what was pending when it was called; the cap is what
    // bounds it when the storage keeps handing the same property back.
    case forceSendMaxRounds = 3
    // The production limits, in bytes: a property over them is refused by the
    // backend, and the refusal costs extra requests to isolate it.
    case maxPropertyKeyBytes = 80
    case maxPropertyValueBytes = 120
    // Mirrors the gateway's v4MaxPropertiesCount: a request carrying more is
    // refused as invalid_data, and a refusal is terminal.
    case maxPropertiesPerBatch = 100
    // One bad property in 100 costs at most 14 extra requests. Bound the
    // scheduled work per chunk and leave unresolved properties for retry.
    case maxRejectionSplitRequests = 32
}

// @unchecked: mutable state is guarded by stateLock; deps are thread-safe.
final class UserPropertiesManager : UserPropertiesManagerInterface, @unchecked Sendable {
    
    private let requestProcessor: RequestProcessorInterface
    private let propertiesStorage: PropertiesStorage
    private let delayCalculator: IncrementalDelayCalculator
    private let userIdProvider: UserIdProvider
    private let userManager: UserManagerInterface
    private let integrationsInfoCollector: IntegrationsInfoCollectorInterface
    private let logger: LoggerWrapper
    private let notificationCenter: NotificationCenter

    private let backgroundNotificationName: Notification.Name

    /// Nil means this platform has no attribution token.
    typealias AttributionTokenReader = @Sendable () throws -> String?
    typealias HandoffScheduler = @Sendable (@escaping @Sendable () async -> Void) -> Void
    typealias PropertyScheduler = @Sendable (TimeInterval, @escaping @Sendable () async -> Void) -> Task<Void, Error>
    typealias AttributionScheduler = @Sendable (TimeInterval, @escaping @Sendable () async -> Void) -> Void

    private static let attributionAttemptDelays: [TimeInterval] = [5, 30, 120, 600]
    private static let unconditionalAttributionDelay: TimeInterval = 360

    /// The characters the production value contract refuses.
    private static let forbiddenValueCharacters = CharacterSet(charactersIn: "\n\r\"'")

    private let attributionTokenReader: AttributionTokenReader
    private let scheduleAttribution: AttributionScheduler
    private let onForceSendJoined: (@Sendable () -> Void)?
    private let scheduleHandoff: HandoffScheduler
    private let scheduleProperties: PropertyScheduler
    private let now: @Sendable () -> Date
    private var unconditionalAttributionScheduled = false

    /// Bumped by every user switch and teardown. A scheduled pass owns the
    /// storage only while the generation it started in is still current: a
    /// bisection spans many round trips, and a switch landing between them
    /// hands the storage to the incoming user.
    private var identityGeneration: Int = 0

    // A prepared transition can still be rejected by the user gate. Only a
    // committed switch removes these values from normal retryable storage.
    private struct PreparedHandoff {
        let userId: String
        // The UID is published before didChange clears the outgoing storage.
        let incoming = UserPropertiesStorage()
    }
    private var preparedHandoff: PreparedHandoff?
    private struct Handoff {
        let properties: [Qonversion.UserProperty]
        let inFlight: Task<Bool, Never>?
    }
    private var committedHandoffs: [String: [Handoff]] = [:]
    // Only the single in-flight sender can be waiting for an earlier visit to this UID.
    private var handoffWaiter: (userId: String, continuation: CheckedContinuation<Bool, Never>)?

    /// Kept so the observer can be removed: a token-less registration lives
    /// as long as the process does, even after the manager is gone.
    private var backgroundObserver: NSObjectProtocol?

    // Mutated from the caller's thread (setProperty) and from the scheduled
    // sending task concurrently.
    private let stateLock = NSLock()
    private var sendingTask: Task<Void, Error>? = nil
    private var sendPropertiesRetryDelay: Int = Constants.sendPropertiesMinDelaySec.rawValue
    private var sendPropertiesRetryCount: Int = 0
    /// The batch round trip currently in flight. Kept as a handle (not a
    /// flag), so a forced send can await it instead of returning early.
    private var sendingInFlight: Task<Bool, Never>? = nil
    
    init(
        requestProcessor: RequestProcessorInterface,
        propertiesStorage: PropertiesStorage,
        delayCalculator: IncrementalDelayCalculator,
        userIdProvider: UserIdProvider,
        userManager: UserManagerInterface,
        integrationsInfoCollector: IntegrationsInfoCollectorInterface,
        logger: LoggerWrapper,
        notificationCenter: NotificationCenter = .default,
        backgroundNotificationName: Notification.Name = UserPropertiesManager.backgroundNotificationName,
        attributionTokenReader: @escaping AttributionTokenReader = UserPropertiesManager.adServicesAttributionToken,
        scheduleAttribution: @escaping AttributionScheduler = UserPropertiesManager.scheduleAttributionAfterDelay,
        scheduleHandoff: @escaping HandoffScheduler = { action in Task { await action() } },
        onForceSendJoined: (@Sendable () -> Void)? = nil,
        scheduleProperties: @escaping PropertyScheduler = { delay, action in
            Task<Void, Error>.delayed(byTimeInterval: delay, operation: action)
        },
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.attributionTokenReader = attributionTokenReader
        self.scheduleAttribution = scheduleAttribution
        self.now = now
        self.onForceSendJoined = onForceSendJoined
        self.scheduleHandoff = scheduleHandoff
        self.scheduleProperties = scheduleProperties
        self.requestProcessor = requestProcessor
        self.propertiesStorage = propertiesStorage
        self.delayCalculator = delayCalculator
        self.userIdProvider = userIdProvider
        self.userManager = userManager
        self.integrationsInfoCollector = integrationsInfoCollector
        self.logger = logger
        self.notificationCenter = notificationCenter
        self.backgroundNotificationName = backgroundNotificationName

        subscribeToBackgroundFlush()
    }

    deinit {
        if let backgroundObserver {
            notificationCenter.removeObserver(backgroundObserver)
        }
    }

    /// Which app host the SDK is compiled into.
    enum BackgroundFlushHost {
        /// The watch app runs as an app extension: there is no UIApplication.
        case watchExtension
        /// iOS, tvOS, visionOS and Mac Catalyst.
        case uiKitApplication
        /// A Mac app never enters the background.
        case appKitApplication
        /// Anything else: nothing posts it, the batch waits for its delay timer.
        case none
    }

    /// Raw strings on purpose: the typed constants only exist on the platform
    /// that declares them, and every mapping has to exist in every build.
    static func backgroundFlushNotificationName(for host: BackgroundFlushHost) -> Notification.Name {
        switch host {
        case .watchExtension:
            return Notification.Name("NSExtensionHostDidEnterBackgroundNotification")
        case .uiKitApplication:
            return Notification.Name("UIApplicationDidEnterBackgroundNotification")
        case .appKitApplication:
            // Legacy ObjC parity: a Mac app has no background transition to hook.
            return Notification.Name("NSApplicationDidResignActiveNotification")
        case .none:
            return Notification.Name("qonversion.notifications.appDidEnterBackground")
        }
    }

    static var currentBackgroundFlushHost: BackgroundFlushHost {
        // watchOS imports UIKit but has no UIApplication: match it first.
        #if os(watchOS)
        return .watchExtension
        #elseif canImport(UIKit)
        return .uiKitApplication
        #elseif canImport(AppKit)
        return .appKitApplication
        #else
        return .none
        #endif
    }

    static var backgroundNotificationName: Notification.Name {
        return backgroundFlushNotificationName(for: currentBackgroundFlushHost)
    }

    /// The pending batch waits on a delay timer that never fires once the
    /// process is suspended — flush it when the app goes to background.
    private func subscribeToBackgroundFlush() {
        backgroundObserver = notificationCenter.addObserver(forName: backgroundNotificationName, object: nil, queue: nil) { [weak self] _ in
            guard let self else { return }
            Task {
                try? await self.sendProperties()
            }
        }
    }

    func collectIntegrationsData() {
        // Adjust/AppsFlyer do not ship on watch and vision — same platform
        // gate as production; the Facebook anonymous id is collected everywhere.
        #if !os(watchOS) && !os(visionOS)
        integrationsInfoCollector.adjustUserId { [weak self] adjustUserId in
            guard let self, let adjustUserId, !adjustUserId.isEmpty else { return }
            self.setUserProperty(key: .adjustAdId, value: adjustUserId)
        }
        if let appsFlyerUserId: String = integrationsInfoCollector.appsFlyerUserId(), !appsFlyerUserId.isEmpty {
            setUserProperty(key: .appsFlyerUserId, value: appsFlyerUserId)
        }
        #endif
        if let facebookAnonymousId: String = integrationsInfoCollector.facebookAnonymousId(), !facebookAnonymousId.isEmpty {
            // The key is intentionally not part of the public UserPropertyKey
            // enum — mirrors the production contract.
            setCustomUserProperty(key: "_q_fb_anon_id", value: facebookAnonymousId)
        }
    }
    
    /// The AdServices token of this install, or nil where the framework is not
    /// available. It is a blocking call that goes to the network.
    @Sendable
    static func adServicesAttributionToken() throws -> String? {
        #if canImport(AdServices)
        guard #available(iOS 14.3, macOS 11.1, visionOS 1.0, *) else { return nil }

        return try AAAttribution.attributionToken()
        #else
        return nil
        #endif
    }

    func collectAppleSearchAdsAttribution() {
        scheduleAttributionAttempt(index: 0)

        stateLock.lock()
        let needsUnconditionalAttempt = !unconditionalAttributionScheduled
        unconditionalAttributionScheduled = true
        stateLock.unlock()

        if needsUnconditionalAttempt {
            scheduleAttribution(Self.unconditionalAttributionDelay) { [weak self] in
                _ = await self?.attributionAttemptNeedsRetry()
            }
        }
    }

    @Sendable
    private static func scheduleAttributionAfterDelay(_ delay: TimeInterval, action: @escaping @Sendable () async -> Void) {
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay) {
            Task { await action() }
        }
    }

    private func scheduleAttributionAttempt(index: Int) {
        guard Self.attributionAttemptDelays.indices.contains(index) else { return }
        scheduleAttribution(Self.attributionAttemptDelays[index]) { [weak self] in
            guard let self, await self.attributionAttemptNeedsRetry() else { return }
            self.scheduleAttributionAttempt(index: index + 1)
        }
    }

    func userProperties() async throws -> Qonversion.UserProperties {
        try await userManager.obtainUser()

        let request = Request.getProperties(userId: userIdProvider.getUserId())
        let list: ListEnvelope<Qonversion.UserProperty> = try await requestProcessor.process(request: request, responseType: ListEnvelope<Qonversion.UserProperty>.self)
        let result = Qonversion.UserProperties(list.data)
        return result
    }

    func setUserProperty(key: Qonversion.UserPropertyKey, value: String) {
        guard key != .custom else {
            logger.warning("Can not set user property with the key `.custom`. " +
                    "To set custom user property, use the `setCustomUserProperty` method.")
            return
        }
        
        setCustomUserProperty(key: key.rawValue, value: value)
    }

    func setCustomUserProperty(key: String, value: String) {
        guard !value.isEmpty else { return }
        // The production key contract: latin letters required, plus digits
        // and -_.: — anything else is refused before it reaches the batch.
        guard key.range(of: "(?=.*[a-zA-Z])^[-a-zA-Z0-9_.:]+$", options: .regularExpression) != nil else {
            logger.warning("Invalid user property key \"" + key + "\" — the property is ignored.")
            return
        }
        guard key.utf8.count <= Constants.maxPropertyKeyBytes.rawValue else {
            logger.warning("User property key \"" + key + "\" is longer than \(Constants.maxPropertyKeyBytes.rawValue) bytes — the property is ignored.")
            return
        }
        guard value.utf8.count <= Constants.maxPropertyValueBytes.rawValue else {
            logger.warning("The value of the user property \"" + key + "\" is longer than \(Constants.maxPropertyValueBytes.rawValue) bytes — the property is ignored.")
            return
        }
        guard value.rangeOfCharacter(from: Self.forbiddenValueCharacters) == nil else {
            logger.warning("The value of the user property \"" + key + "\" contains a line break or a quote — the property is ignored.")
            return
        }

        let userProperty = Qonversion.UserProperty(key: key, value: value)
        stateLock.withLock {
            if let preparedHandoff, preparedHandoff.userId != userIdProvider.getUserId() {
                preparedHandoff.incoming.save(userProperty)
                return
            }
            propertiesStorage.save(userProperty)
            if sendingTask == nil {
                scheduleSendingPropertiesLocked(withDelay: sendPropertiesRetryDelay)
            }
        }
    }

    func sendProperties(force: Bool) async throws {
        guard force else {
            // Single-flight: a batch already in flight covers the current
            // storage snapshot; properties added meanwhile are picked up by
            // the trailing reschedule in performSend.
            guard let task: Task<Bool, Never> = startSendingIfIdle() else { return }

            _ = await task.value
            return
        }

        // Only the exact properties pending on entry are owned by this call:
        // a key alone is not enough, because a host rewriting its value on a
        // timer would then keep the loop alive forever.
        let ownedProperties: Set<Qonversion.UserProperty> = Set(propertiesStorage.all())
        var round: Int = 0
        while round < Constants.forceSendMaxRounds.rawValue {
            if let inFlight: Task<Bool, Never> = currentSendingTask() {
                onForceSendJoined?()
                _ = await inFlight.value
            }

            let remaining: [Qonversion.UserProperty] = propertiesStorage.all().filter { ownedProperties.contains($0) }
            guard !remaining.isEmpty else { return }
            guard let task: Task<Bool, Never> = startSendingIfIdle() else {
                // Another sender took the slot between the two calls. Yield so
                // this branch can never spin without suspending.
                await Task.yield()
                continue
            }

            round += 1
            let succeeded: Bool = await task.value
            guard succeeded else { return }
        }
    }

    private func performSend(generation: Int) async -> Bool {
        let batch = stateLock.withLock { () -> (String, [Qonversion.UserProperty])? in
            let userId = userIdProvider.getUserId()
            guard generation == identityGeneration,
                  preparedHandoff == nil || preparedHandoff?.userId == userId else { return nil }
            return (userId, propertiesStorage.all())
        }
        guard let (userId, properties) = batch else { return false }
        guard !properties.isEmpty else { return true }

        do {
            try await userManager.obtainUser()
        } catch {
            logger.warning("Failed to obtain user before sending properties: " + error.message)
            retrySendingProperties(generation: generation)
            return false
        }

        guard userIdProvider.getUserId() == userId,
              await waitForHandoffs(userId: userId, generation: generation) else { return false }
        return await postBatch(properties, userId: userId, generation: generation)
    }

    private func waitForHandoffs(userId: String, generation: Int) async -> Bool {
        await withCheckedContinuation { continuation in
            stateLock.withLock {
                // A switch can have put this very send in the outgoing batch.
                // Waiting on that drain would make the two tasks wait for each other.
                guard generation == identityGeneration else { return continuation.resume(returning: false) }
                guard committedHandoffs[userId] != nil else { return continuation.resume(returning: true) }
                handoffWaiter = (userId, continuation)
            }
        }
    }

    // V4 also returns invalid_data for a bad user_id, before inspecting
    // properties. ApiError discards details[].field, so require independent
    // evidence in the submitted chunk before splitting or dropping a singleton.
    private func isPropertyRejection(_ error: Error, chunk: ArraySlice<Qonversion.UserProperty>, userId: String) -> Bool {
        guard let error = error as? QonversionError,
              error.type == .invalidRequest, error.backendStatusCode == 400,
              error.apiType == "request", error.apiCode == "invalid_data",
              (1...256).contains(userId.utf8.count),
              !userId.utf8.contains(where: { $0 < 32 || $0 == 127 }) else { return false }

        // Legacy stored values can predate the setter's key and value checks.
        // Recheck each half, since a valid sibling can fail for a different reason.
        return chunk.contains { property in
            property.key.utf8.count > Constants.maxPropertyKeyBytes.rawValue ||
            property.value.utf8.count > Constants.maxPropertyValueBytes.rawValue ||
            property.key.range(of: "(?=.*[a-zA-Z])^[-a-zA-Z0-9_.:]+$", options: .regularExpression) == nil ||
            property.value.rangeOfCharacter(from: Self.forbiddenValueCharacters) != nil
        }
    }

    /// A nil generation denotes the outgoing user's detached snapshot. Only
    /// the scheduled sender may clear storage or schedule a retry.
    private func postBatch(_ properties: [Qonversion.UserProperty], userId: String, generation: Int?) async -> Bool {
        let size = Constants.maxPropertiesPerBatch.rawValue
        var needsRetry = false
        var delivered = true

        for start in stride(from: 0, to: properties.count, by: size) {
            let end = min(start + size, properties.count)
            var pending = [properties[start..<end]]
            var attemptsLeft = 1 + Constants.maxRejectionSplitRequests.rawValue

            while let chunk = pending.popLast() {
                if let generation {
                    guard stateLock.withLock({ generation == identityGeneration }) else { return false }
                    if attemptsLeft == 0 {
                        needsRetry = true
                        break
                    }
                    attemptsLeft -= 1
                }

                do {
                    try await postChunk(chunk, userId: userId)
                } catch {
                    guard isPropertyRejection(error, chunk: chunk, userId: userId) else {
                        if let generation {
                            retrySendingProperties(generation: generation)
                            return false
                        }
                        // A handoff has no retry. Still try every remaining
                        // half and chunk unless the processor latched auth.
                        logger.error("Failed to send previous user's properties: " + chunk.map(\.key).joined(separator: ", "))
                        if (error as? QonversionError)?.type == .critical { return false }
                        delivered = false
                        continue
                    }

                    // Depth-first splitting makes progress even within the
                    // retry budget. A handoff can visit at most 2n-1 nodes.
                    if chunk.count > 1 {
                        let middle = chunk.startIndex + chunk.count / 2
                        pending.append(chunk[middle...])
                        pending.append(chunk[..<middle])
                        continue
                    }
                    delivered = false
                    logger.error("Qonversion rejected user property " + chunk[chunk.startIndex].key + ", it is dropped.")
                }

                // A switch can land during any post. Check and clear in one
                // critical section so an identical incoming value survives.
                if let generation {
                    stateLock.withLock {
                        if generation == identityGeneration {
                            propertiesStorage.clear(properties: Array(chunk))
                        }
                    }
                }
            }
        }

        guard let generation else { return delivered }
        if needsRetry {
            retrySendingProperties(generation: generation)
            return false
        }

        return stateLock.withLock {
            guard generation == identityGeneration else { return false }
            sendPropertiesRetryCount = 0
            sendPropertiesRetryDelay = Constants.sendPropertiesMinDelaySec.rawValue
            if !propertiesStorage.all().isEmpty {
                scheduleSendingPropertiesLocked(withDelay: sendPropertiesRetryDelay)
            }
            return delivered
        }
    }

    private func postChunk(_ chunk: ArraySlice<Qonversion.UserProperty>, userId: String) async throws {
        let items: RequestBodyArray = chunk.map { ["key": $0.key, "value": $0.value] as RequestBodyDict }
        let request = Request.sendProperties(userId: userId, body: ["properties": items])
        let result = try await requestProcessor.process(request: request, responseType: SendUserPropertiesResult.self)
        for propertyError in result.propertyErrors {
            logger.error("Failed to save property " + propertyError.key + ": " + propertyError.error)
        }
    }

    func clearDelayedProperties() {
        stateLock.withLock { clearDelayedPropertiesLocked() }
    }

    private func clearDelayedPropertiesLocked() {
        preparedHandoff = nil
        // Invalidate even a post that completes despite cancellation.
        identityGeneration += 1
        sendingTask?.cancel()
        sendingTask = nil
        sendingInFlight?.cancel()
        handoffWaiter?.continuation.resume(returning: false)
        handoffWaiter = nil
        sendPropertiesRetryCount = 0
        sendPropertiesRetryDelay = Constants.sendPropertiesMinDelaySec.rawValue
        propertiesStorage.clear()
    }

}

// MARK: - UserChangedObserver

extension UserPropertiesManager: UserChangedObserver {

    func userWillChange() async {
        let generation = stateLock.withLock { identityGeneration }
        let outgoingUserId = userIdProvider.getUserId()
        stateLock.withLock {
            guard generation == identityGeneration, outgoingUserId == userIdProvider.getUserId() else { return }
            if preparedHandoff?.userId != outgoingUserId {
                preparedHandoff = PreparedHandoff(userId: outgoingUserId)
            }
        }
    }

    func userDidChange() {
        let userToDrain = stateLock.withLock { () -> String? in
            let prepared = preparedHandoff
            let batch = propertiesStorage.all()
            clearDelayedPropertiesLocked()
            guard let prepared else { return nil }
            let incoming = prepared.incoming.all()
            if !incoming.isEmpty {
                incoming.forEach(propertiesStorage.save)
                scheduleSendingPropertiesLocked(withDelay: sendPropertiesRetryDelay)
            }
            // Any outgoing writes after preparation are still in the live batch.
            // Values acknowledged before the switch have already been removed.
            guard !batch.isEmpty else { return nil }
            let startDrain = committedHandoffs[prepared.userId] == nil
            committedHandoffs[prepared.userId, default: []].append(Handoff(properties: batch, inFlight: sendingInFlight))
            return startDrain ? prepared.userId : nil
        }
        if let userToDrain {
            scheduleHandoff { await self.drainHandoffs(for: userToDrain) }
        }
    }

    private func drainHandoffs(for userId: String) async {
        // Keep the entry while posting, even when the queue is empty: another
        // handoff for this UID must join this drain, never start a second one.
        while let batch = stateLock.withLock({ () -> Handoff? in
            guard committedHandoffs[userId]?.isEmpty == false else {
                committedHandoffs.removeValue(forKey: userId)
                if handoffWaiter?.userId == userId {
                    handoffWaiter?.continuation.resume(returning: true)
                    handoffWaiter = nil
                }
                return nil
            }
            return committedHandoffs[userId]?.removeFirst()
        }) {
            _ = await batch.inFlight?.value
            _ = await postBatch(batch.properties, userId: userId, generation: nil)
        }
    }
}

// MARK: - Private

extension UserPropertiesManager {

    private func attributionAttemptNeedsRetry() async -> Bool {
        let token: String
        let requestedAt: TimeInterval
        do {
            guard let value = try await readAttributionToken(attributionTokenReader) else {
                logger.warning(LoggerInfoMessages.unableToCollectAppleSearchAdsAttribution.rawValue)
                return false
            }
            guard !value.isEmpty else { return true }
            token = value
            // Exclude the time spent waiting for AdServices to return a token.
            requestedAt = now().timeIntervalSince1970
        } catch {
            logger.error("\(LoggerInfoMessages.failedToCollectAppleSearchAdsAttribution.rawValue) \(error)")
            // AAAttribution's networkError and internalError are transient.
            let code = (error as NSError).code
            return code == 1 || code == 2
        }

        do {
            try await sendAppleSearchAdsToken(token, requestedAt: requestedAt)
            logger.info(LoggerInfoMessages.appleSearchAdsAttributionRequestSucceeded.rawValue)
            return false
        } catch {
            logger.error("\(LoggerInfoMessages.appleSearchAdsAttributionRequestFailed.rawValue) \(error)")
            guard let requestError = error as? QonversionError,
                  requestError.type == .networkConnectionFailed,
                  let transportError = requestError.error as? URLError else { return false }
            switch transportError.code {
            case .notConnectedToInternet, .callIsActive, .networkConnectionLost, .dataNotAllowed, .timedOut:
                return true
            default:
                return false
            }
        }
    }

    /// The read blocks for as long as the AdServices request takes, so it runs
    /// on a background queue instead of a cooperative pool thread.
    private func readAttributionToken(_ read: @escaping AttributionTokenReader) async throws -> String? {
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                do {
                    continuation.resume(returning: try read())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// `requested_at` must be the moment the token was obtained: the backend
    /// matches it against the attribution window.
    func sendAppleSearchAdsToken(_ token: String, requestedAt: TimeInterval = Date().timeIntervalSince1970) async throws {
        let body: RequestBodyDict = [
            "token": token,
            "requested_at": Int(requestedAt),
            "provider": StringConstants.appleAdServicesProvider.rawValue
        ]

        do {
            try await userManager.obtainUser()
        } catch {
            // The attribution request can still be submitted for the persisted
            // uid and queued for replay if the transport remains unavailable.
            logger.warning("Failed to obtain user before sending the Apple Search Ads token: " + error.message)
        }

        let request = Request.appleSearchAds(userId: userIdProvider.getUserId(), body: body)
        let _: EmptyApiResponse = try await requestProcessor.process(request: request, responseType: EmptyApiResponse.self)
    }
    
    private func scheduleSendingPropertiesLocked(withDelay delaySec: Int) {
        // A retry supersedes a schedule left over from setProperty.
        sendingTask?.cancel()

        sendingTask = scheduleProperties(TimeInterval(delaySec)) {
            self.clearScheduledTask()
            do {
                try await self.sendProperties()
            } catch {
                // sendProperties handles its own retries; anything reaching
                // here is unexpected and must not crash the schedule chain.
                self.logger.error("Failed to send user properties: \(error)")
            }
        }
    }

    private func clearScheduledTask() {
        stateLock.lock()
        defer { stateLock.unlock() }
        sendingTask = nil
    }

    /// Starts a batch round trip when none is in flight and cancels the
    /// pending schedule; nil means another one is already running.
    private func startSendingIfIdle() -> Task<Bool, Never>? {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard sendingInFlight == nil else { return nil }

        sendingTask?.cancel()
        sendingTask = nil

        let generation = identityGeneration
        let task = Task<Bool, Never> { [weak self] () -> Bool in
            guard let self else { return false }
            // Cleared before the value reaches the awaiters, so a forced send
            // resuming right after can start the next round.
            defer { self.clearSendingInFlight(generation: generation) }

            return await self.performSend(generation: generation)
        }
        sendingInFlight = task

        return task
    }

    private func currentSendingTask() -> Task<Bool, Never>? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return sendingInFlight
    }

    private func clearSendingInFlight(generation: Int) {
        stateLock.lock()
        defer { stateLock.unlock() }
        sendingInFlight = nil

        // The incoming user's timer may have fired while this canceled post
        // still held the slot. Same-user posts own their own retry budget.
        if generation != identityGeneration, sendingTask == nil, !propertiesStorage.all().isEmpty {
            scheduleSendingPropertiesLocked(withDelay: sendPropertiesRetryDelay)
        }
    }

    private func retrySendingProperties(generation: Int) {
        stateLock.lock()
        guard generation == identityGeneration else {
            stateLock.unlock()
            return
        }
        sendPropertiesRetryCount += 1
        guard sendPropertiesRetryCount <= Constants.sendPropertiesMaxRetries.rawValue else {
            sendPropertiesRetryCount = 0
            sendPropertiesRetryDelay = Constants.sendPropertiesMinDelaySec.rawValue
            stateLock.unlock()
            logger.error("Giving up sending user properties after \(Constants.sendPropertiesMaxRetries.rawValue) attempts; kept for the next trigger.")
            return
        }
        sendPropertiesRetryDelay = delayCalculator.countDelay(minDelay: Constants.sendPropertiesMinDelaySec.rawValue, retriesCount: sendPropertiesRetryCount)
        scheduleSendingPropertiesLocked(withDelay: sendPropertiesRetryDelay)
        stateLock.unlock()
    }
}
