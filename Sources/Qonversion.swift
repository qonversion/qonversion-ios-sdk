//
//  Qonversion.swift
//  Qonversion
//
//  Created by Suren Sarkisyan on 13.03.2024.
//

import Foundation
import StoreKit

// A completed Task retains its result. Detach it on cancellation even if
// the host keeps the wrapper stream alive without ever reading its source.
private final class PendingSubscription<Element: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<AsyncStream<Element>, Never>?

    init(_ task: Task<AsyncStream<Element>, Never>) {
        self.task = task
    }

    var source: AsyncStream<Element>? {
        get async {
            let current = lock.withLock { task }
            return await current?.value
        }
    }

    func cancel() {
        let current = lock.withLock {
            defer { task = nil }
            return task
        }
        current?.cancel()
    }
}

/// A stream that stays open until its source exists, then forwards it whole.
///
/// A host that starts iterating before ``Qonversion/Qonversion/initialize(with:)``
/// would otherwise be handed an already finished stream: its `for await` exits
/// immediately and never runs again, so everything the SDK later produces is
/// lost with no way for the host to notice. Internal so the behavior is
/// asserted without initializing the process-wide singleton.
func awaitingStream<Element: Sendable>(_ source: @escaping @Sendable () async -> AsyncStream<Element>) -> AsyncStream<Element> {
    // Subscribe as soon as initialization finishes, but never prefetch an
    // account-scoped value into a second buffer outside the manager.
    // A caller can cancel before initialization. Awaiting just Task.value
    // would leave that caller suspended until initialization eventually ran.
    let (ready, signal) = AsyncStream<Void>.makeStream()
    let subscription = PendingSubscription(Task {
        defer { signal.finish() }
        return await source()
    })
    return AsyncStream(unfolding: {
        var readiness = ready.makeAsyncIterator()
        _ = await readiness.next()
        guard !Task.isCancelled, let stream = await subscription.source else { return nil }
        var iterator = stream.makeAsyncIterator()
        return await iterator.next()
    }, onCancel: { subscription.cancel() })
}

/// An entry point to use Qonversion SDK.
// @unchecked: the manager graph is the only mutable state and every read and
// write of it goes through stateLock.
public final class Qonversion: @unchecked Sendable {
    
    // MARK: - Public
    
    /// Use this variable to get the current initialized instance of the Qonversion SDK.
    /// Please, use the variable only after initializing the SDK.
    /// - Returns: the current initialized instance of the ``Qonversion/Qonversion`` SDK
    public static let shared = Qonversion()
    
    /// An entry point to use Qonversion SDK. Call to initialize Qonversion SDK with required and extra configs.
    /// The function is the best way to set additional configs you need to use Qonversion SDK.
    ///
    /// The first call wins. A repeated one is ignored in full — the SDK keeps
    /// running with the `projectKey`, `environment`, `launchMode`, `userDefaults`, `proxyURL` and
    /// `entitlementsCacheLifetime` of the first call, and returns that same
    /// instance. Switching to another project requires restarting the process.
    /// - Parameter configuration: a config that contains key SDK settings.
    /// - Returns: Initialized instance of the ``Qonversion`` SDK.
    @discardableResult
    public static func initialize(with configuration: Configuration) -> Qonversion {
        // Re-initializing would rebuild the manager graph under the feet of
        // the background tasks the first call spawned. The same lock guards
        // every read of the graph — no suspension point is crossed while it
        // is held (the tasks below are spawned, never awaited).
        shared.stateLock.lock()
        guard shared.managers == nil else {
            let logger: LoggerWrapper? = shared.logger
            let active: ActiveConfiguration? = shared.activeConfiguration
            shared.stateLock.unlock()
            if let active, active.apiKey != configuration.apiKey || active.launchMode != configuration.launchMode {
                logger?.error("Qonversion.initialize ignored: the active project or launch mode differs. Restart the process to change configurations.")
            } else {
                logger?.warning("Qonversion.initialize called more than once — the repeated call is ignored.")
            }
            return shared
        }

        let assembly: QonversionAssembly = QonversionAssembly(apiKey: configuration.apiKey, userDefaults: configuration.userDefaults, launchMode: configuration.launchMode, baseURL: configuration.baseURL, entitlementsCacheLifetime: configuration.entitlementsCacheLifetime, logLevel: configuration.logLevel)
        // Deterministic teardown order for a user switch, independent of the
        // order the managers happen to be built in.
        assembly.registerUserChangeObservers()
        // Replay requests that failed on transport in previous sessions.
        assembly.replayStoredRequests()
        let managers = Managers(
            assembly: assembly,
            userManager: assembly.userManager(),
            purchasesManager: assembly.purchasesManager(),
            entitlementsManager: assembly.entitlementsManager(),
            userPropertiesManager: assembly.userPropertiesManager(),
            deviceManager: assembly.deviceManager(),
            productsManager: assembly.productsManager(),
            remoteConfigManager: assembly.remoteConfigManager()
        )
        shared.logger = assembly.servicesAssembly.miscAssemblyLogger()
        shared.activeConfiguration = ActiveConfiguration(apiKey: configuration.apiKey, launchMode: configuration.launchMode)
        shared.managers = managers
        // Streams handed out before this point are waiting for the graph; they
        // start delivering from here on. Resumed outside the lock.
        let waiters: [CheckedContinuation<Managers, Never>] = shared.managersWaiters
        shared.managersWaiters = []
        shared.stateLock.unlock()
        waiters.forEach { $0.resume(returning: managers) }

        // Capture uncaught exceptions raised inside the SDK from here on, and
        // ship whatever the previous launch left behind. Chained: the host's
        // own crash reporter keeps working.
        assembly.startCrashReporting()
        Task {
            await assembly.sendStoredCrashReports()
        }

        // Start consuming out-of-band transaction updates (renewals, refunds,
        // Ask to Buy approvals, purchases on other devices).
        managers.purchasesManager.startObservingTransactions()

        // Re-report transactions left unfinished by previous sessions
        // (reported in both modes; finished only in subscription management).
        Task {
            await managers.purchasesManager.processUnfinishedTransactions()
        }

        // Prices and offers are per-storefront; a change must invalidate the
        // enriched catalog.
        managers.productsManager.startObservingStorefrontChanges()

        // The product → permissions mapping powers the offline entitlements
        // calculation, which answers in BOTH launch modes — Analytics reaches
        // it through every deferred purchase. Refreshed on every launch, and
        // reloaded on demand should this one fail.
        Task {
            await managers.productsManager.loadProductPermissions()
        }

        // Attribution ids of integrated SDKs (Adjust, AppsFlyer, Facebook)
        // become available after those SDKs initialize — collect with the
        // same delay production uses.
        Task {
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            managers.userPropertiesManager.collectIntegrationsData()
        }

        // Warm up the user gate first, then create/refresh the backend
        // device record — the device row belongs to a user the backend has
        // seen. Failures are fine: the gate retries on the next demand.
        Task {
            _ = try? await managers.userManager.obtainUser()
            await managers.deviceManager.collectDeviceInfo()
        }

        return Qonversion.shared
    }
    
    /// Links the current Qonversion user to your unique user id and shares purchase data.
    /// If the given id is already linked to another Qonversion user, the SDK switches to that user.
    /// You can switch accounts directly. If the current profile already belongs to
    /// another account, a new external ID gets a separate profile.
    /// - Parameter userId: your unique user id.
    /// - Returns: the current ``Qonversion/Qonversion/User``.
    @discardableResult
    public func identify(_ userId: String) async throws -> Qonversion.User {
        let managers: Managers = try requireManagers()

        return try await managers.userManager.identify(userId)
    }

    /// Clears the local identity and returns to the original anonymous user ID.
    /// The ID can stay the same if identify linked a new account to that user.
    /// A later userInfo() can return the server-side link. If signing out, await this call before the next identify.
    public func logout() async {
        guard let managers: Managers = currentManagers() else {
            currentLogger().warning("Qonversion.logout called before Qonversion.initialize — there is no user to reset yet.")
            return
        }

        await managers.userManager.logout()
    }

    /// Returns information about the current Qonversion user.
    public func userInfo() async throws -> Qonversion.User {
        let managers: Managers = try requireManagers()

        return try await managers.userManager.userInfo()
    }

    /// Returns Qonversion products in association with App Store products.
    /// - Throws: Possible error during the products request or Qonversion initialization error.
    public func products() async throws -> [Qonversion.Product] {
        let managers: Managers = try requireManagers()

        return try await managers.productsManager.products()
    }

    /// Resolves the user's eligibility for the introductory offers of the
    /// given Qonversion products. The check runs on the device via StoreKit 2.
    /// - Parameter productIds: Qonversion product identifiers.
    public func checkTrialIntroEligibility(_ productIds: [String]) async throws -> [String: Qonversion.IntroEligibilityStatus] {
        let managers: Managers = try requireManagers()

        return try await managers.productsManager.checkTrialIntroEligibility(productIds: productIds)
    }

    /// Buys the product through the App Store and validates the purchase with
    /// the Qonversion backend. The transaction is finished only after the
    /// backend confirms the purchase. When the backend is unreachable, the
    /// purchase still succeeds with locally calculated entitlements.
    /// - Parameter product: the product to purchase.
    /// - Returns: ``Qonversion/Qonversion/PurchaseResult`` with the verified
    ///   transaction and the user's entitlements.
    @discardableResult
    public func purchase(_ product: Qonversion.Product, options: Qonversion.PurchaseOptions? = nil) async throws -> Qonversion.PurchaseResult {
        let managers: Managers = try requireManagers()

        return try await managers.purchasesManager.purchase(product, options: options)
    }

    /// Reports purchases made by your own StoreKit 2 code so Qonversion can
    /// track them (Analytics mode). Pass the verification results you receive
    /// from `Product.PurchaseResult` or `Transaction.updates`. The SDK never
    /// finishes these transactions — your app owns their lifecycle.
    /// - Returns: false for pending or unconfirmed reports, including
    ///   `restore_required`, `invalid_transaction` and legacy `purchase_fraud`.
    ///   Avoid immediate retry loops. A legacy validation rejection can return
    ///   true. Check entitlements separately before granting access.
    @discardableResult
    public func handlePurchases(_ verificationResults: [VerificationResult<StoreKit.Transaction>]) async -> Bool {
        guard let managers: Managers = currentManagers() else {
            currentLogger().warning("Qonversion.handlePurchases called before Qonversion.initialize — \(verificationResults.count) purchase(s) were NOT reported. Initialize the SDK first, then hand them over.")
            return false
        }

        return await managers.purchasesManager.handle(purchasedTransactions: verificationResults)
    }

    /// Requests a signed promotional offer for the product's subscription
    /// discount. Pass the result to ``purchase(_:options:)`` via
    /// ``PurchaseOptions/promoOffer``.
    ///
    /// Eligibility is decided by Qonversion from the purchase history it
    /// already holds, and "not eligible" is a normal answer, not a failure:
    /// it arrives as a ``QonversionError`` of type
    /// ``QonversionErrorType/promoOfferNotEligible`` and means the paywall
    /// should show the full price. Every other failure is
    /// ``QonversionErrorType/promoOfferSigningFailed``.
    ///
    /// The call neither uploads the App Store purchase history nor changes the
    /// current Qonversion user. If a subscriber's earlier purchases are not
    /// known to Qonversion yet, call ``syncHistoricalData()`` or
    /// ``restore()``. Both keep the current SDK user ID.
    ///
    /// - Parameter appAccountToken: The token the purchase will be made with.
    /// The App Store checks the signed offer against the purchase's
    /// `appAccountToken`, so pass here the very value that goes into
    /// ``PurchaseOptions/appAccountToken``, or the store refuses the offer.
    public func getPromotionalOffer(for product: Qonversion.Product, discountId: String, appAccountToken: UUID? = nil) async throws -> Qonversion.PromotionalOffer {
        let managers: Managers = try requireManagers()

        return try await managers.purchasesManager.promotionalOffer(for: product, discountId: discountId, appAccountToken: appAccountToken)
    }

    /// On iOS, promoted purchase intents require iOS 16.4 or later.
    /// A stream of purchases promoted in the App Store. Call purchase() on a
    /// received intent to proceed — right away or whenever the app is ready;
    /// dropping the intent defers the purchase. An intent arriving before the
    /// first subscription is buffered and handed to it exactly once, never
    /// repeated to a stream created later:
    ///
    ///     for await intent in Qonversion.shared.promoPurchaseIntents {
    ///         do {
    ///             let result = try await intent.purchase()
    ///             refreshUI(with: result.entitlements)
    ///         } catch {
    ///             // Handle cancellation or failure and keep listening.
    ///         }
    ///     }
    public var promoPurchaseIntents: AsyncStream<PromoPurchaseIntent> {
        guard let managers: Managers = currentManagers() else {
            currentLogger().warning("Qonversion.promoPurchaseIntents was read before Qonversion.initialize — the stream starts delivering once the SDK is initialized.")

            return pendingStream { $0.purchasesManager.promoPurchaseIntents() }
        }

        return managers.purchasesManager.promoPurchaseIntents()
    }

    /// A stream of purchases that completed outside of ``purchase(_:options:)``:
    /// Ask to Buy and SCA approvals, renewals and purchases made on other devices.
    /// Observe entitlement changes after revocation via ``entitlementsUpdates``.
    /// Delivered in both launch modes. When the backend was
    /// unreachable the entitlements are calculated locally and
    /// ``Qonversion/Qonversion/DeferredPurchase/entitlementsSource`` says so.
    /// Like StoreKit's `Transaction.updates`, every access returns an
    /// independent stream. Deduplicate delivery by transaction ID across
    /// listeners and launches before granting consumable content.
    ///
    /// * a purchase produced while one or more streams are being iterated
    ///   reaches all of them at that moment;
    /// * within the same account, a purchase produced while nobody is
    ///   listening waits for the next stream and is handed to that one alone;
    /// * a purchase that has already reached a stream is never repeated to a
    ///   stream created later, so a screen that re-appears and subscribes
    ///   again does not grant the content twice;
    /// * a purchase nobody received before the app was terminated comes back
    ///   on a later launch, as long as its transaction is still unfinished.
    ///
    /// In Analytics mode, switching to a different Qonversion user ID
    /// discards unread purchase events even on an open stream. StoreKit can
    /// redeliver unfinished transactions when the original user returns.
    /// Your app remains responsible for finishing the transaction.
    ///
    /// For transactions already finished by the SDK, queued events are
    /// rebuilt with current entitlements. If the account changes while
    /// processing an event, check entitlements again before applying it.
    ///
    /// A stream you create and drop without iterating counts as having
    /// received what was waiting, so build the stream where you consume it —
    /// and prefer one long-lived subscription for granting content:
    ///
    ///     for await purchase in Qonversion.shared.deferredPurchases {
    ///         grantAccess(with: purchase.entitlements, for: purchase.transaction)
    ///     }
    public var deferredPurchases: AsyncStream<Qonversion.DeferredPurchase> {
        guard let managers: Managers = currentManagers() else {
            currentLogger().warning("Qonversion.deferredPurchases was read before Qonversion.initialize — the stream starts delivering once the SDK is initialized.")

            return pendingStream { $0.purchasesManager.deferredPurchases() }
        }

        return managers.purchasesManager.deferredPurchases()
    }

    /// The entitlements-only projection of ``deferredPurchases``, for hosts
    /// that only refresh their access state. It also carries the changes no
    /// purchase describes — a refund or a family-sharing revocation — so it is
    /// the one stream to follow to keep access in sync. Each value is the
    /// complete access state. A new subscription on the same account receives
    /// the latest snapshot if it is less than five minutes old. Use
    /// ``checkEntitlements()`` to request the current state at any time.
    /// Queued snapshots from previous accounts are skipped.
    /// After switching accounts, check entitlements again before
    /// applying a snapshot your loop already received.
    ///
    ///     for await entitlements in Qonversion.shared.entitlementsUpdates { ... }
    public var entitlementsUpdates: AsyncStream<[String: Qonversion.Entitlement]> {
        guard let managers: Managers = currentManagers() else {
            currentLogger().warning("Qonversion.entitlementsUpdates was read before Qonversion.initialize — the stream starts delivering once the SDK is initialized.")

            return pendingStream { $0.purchasesManager.entitlementsUpdates() }
        }

        return managers.purchasesManager.entitlementsUpdates()
    }

    #if os(iOS) || os(visionOS)
    /// Presents the system sheet for redeeming App Store offer codes.
    public func presentCodeRedemptionSheet() {
        guard let managers: Managers = currentManagers() else {
            currentLogger().warning("Qonversion.presentCodeRedemptionSheet called before Qonversion.initialize — no sheet was presented. Call it after initializing the SDK.")
            return
        }

        managers.purchasesManager.presentCodeRedemptionSheet()
    }

    /// Presents the App Store offer code redemption sheet in the given scene.
    @available(iOS 16.0, *)
    public func presentOfferCodeRedeemSheet(in scene: UIWindowScene) async throws {
        let managers: Managers = try requireManagers()

        try await managers.purchasesManager.presentOfferCodeRedeemSheet(in: scene)
    }
    #endif

    #if os(visionOS)
    /// Names the scene the App Store purchase sheet is confirmed in.
    ///
    /// visionOS has no scene-less purchase call — StoreKit needs to know which
    /// of the app's scenes the sheet belongs to, and only the app can answer
    /// that. Call it after ``initialize(with:)`` and before the first
    /// ``purchase(_:options:)``, and update it whenever the scene the paywall
    /// lives in changes:
    ///
    ///     Qonversion.initialize(with: configuration)
    ///     Qonversion.shared.setPurchaseConfirmationScene(windowScene)
    ///
    /// The scene is held weakly, so a discarded scene is not kept alive.
    /// Purchasing without one throws a ``QonversionError`` of type
    /// ``QonversionErrorType/purchaseSceneMissing``.
    ///
    /// Every other platform ignores the concept: this method does not exist
    /// there, and ``purchase(_:options:)`` needs no scene.
    @MainActor
    public func setPurchaseConfirmationScene(_ scene: UIScene?) {
        guard let managers: Managers = currentManagers() else {
            // Dropping the scene silently would surface much later as a
            // .purchaseSceneMissing on the first purchase, with nothing
            // pointing back at the ordering mistake that caused it.
            currentLogger().warning("Qonversion.setPurchaseConfirmationScene called before Qonversion.initialize — the scene is ignored. Call it after initializing the SDK, otherwise purchases fail with .purchaseSceneMissing.")
            return
        }

        managers.purchasesManager.setPurchaseConfirmationScene(scene)
    }
    #endif

    /// Sends the historical App Store transactions to Qonversion once per
    /// install. Call it right after the first launch of the app version that
    /// integrates the SDK, so the existing subscribers' data reaches the
    /// analytics.
    ///
    /// Sync keeps the current Qonversion user ID and identity. Purchases
    /// that require an explicit transfer must go through ``restore()``.
    public func syncHistoricalData() {
        guard let managers: Managers = currentManagers() else {
            currentLogger().warning("Qonversion.syncHistoricalData called before Qonversion.initialize — nothing was synced. Call it after initializing the SDK.")
            return
        }

        Task {
            await managers.purchasesManager.syncHistoricalData()
        }
    }

    /// Restores the user's purchases and returns the entitlements.
    /// When the backend is unreachable, entitlements are calculated locally.
    ///
    /// Restore keeps the current Qonversion user ID and identity. The
    /// project's settings govern sharing or transferring access. For
    /// individual failures use ``restoreWithResult()``.
    @discardableResult
    public func restore() async throws -> [String: Qonversion.Entitlement] {
        let managers: Managers = try requireManagers()

        return try await managers.purchasesManager.restore()
    }

    /// Restores purchases and reports individual failures alongside available access.
    /// Uses the same account and offline behavior as ``restore()``. A failed report
    /// does not stop subsequent reports. An empty failure list covers attempted reports
    /// only. A store read failure can return existing rights, and an account change
    /// can discard prior failures. A failure of the overall operation can throw.
    public func restoreWithResult() async throws -> Qonversion.RestoreResult {
        let managers: Managers = try requireManagers()
        return try await managers.purchasesManager.restoreWithResult()
    }

    /// Returns the user's entitlements keyed by entitlement id.
    /// When the backend is unreachable (5xx / connection issues), entitlements
    /// are calculated locally from StoreKit data and the cached mapping.
    public func checkEntitlements() async throws -> [String: Qonversion.Entitlement] {
        let managers: Managers = try requireManagers()

        return try await managers.entitlementsManager.entitlements()
    }

    /// Sends all the properties set since the last batch right away, without
    /// waiting for the batching delay. Delivery failures are retried by the
    /// SDK automatically.
    public func forceSendProperties() async {
        guard let managers: Managers = currentManagers() else {
            currentLogger().warning("Qonversion.forceSendProperties called before Qonversion.initialize — there are no properties to send yet.")
            return
        }

        try? await managers.userPropertiesManager.sendProperties(force: true)
    }

    /// Whether the bundled fallback file (`qonversion_ios_fallbacks.json`) is
    /// present in the app bundle and parses. Use in debug builds to verify the
    /// offline fallback setup.
    public func isFallbackFileAccessible() -> Bool {
        guard let managers: Managers = currentManagers() else {
            // false here means "cannot tell", not "no such file" — the two are
            // indistinguishable to the caller without this line.
            currentLogger().warning("Qonversion.isFallbackFileAccessible called before Qonversion.initialize — the bundled file was not checked at all.")
            return false
        }

        return managers.productsManager.isFallbackFileAccessible()
    }

    /// Collects Apple Search Ads Attribution data
    /// Available only for iOS 14.3+
    /// See details in the [Apple official documentation](https://developer.apple.com/documentation/iad/setting-up-apple-search-ads-attribution)
    public func collectAppleSearchAdsAttribution() {
        guard let managers: Managers = currentManagers() else {
            currentLogger().warning("Qonversion.collectAppleSearchAdsAttribution called before Qonversion.initialize — the attribution was not collected. Call it after initializing the SDK.")
            return
        }

        managers.userPropertiesManager.collectAppleSearchAdsAttribution()
    }
    
    /// Updates the device and the `_q_advertising_id` user property when the IDFA is available.
    /// On iOS 14.5+, after requesting the app tracking permission using ATT, you need to notify Qonversion if tracking is allowed and IDFA is available.
    public func collectAdvertisingId() {
        guard let managers: Managers = currentManagers() else {
            currentLogger().warning("Qonversion.collectAdvertisingId called before Qonversion.initialize — the advertising id was not collected. Call it after initializing the SDK.")
            return
        }

        managers.deviceManager.collectAdvertisingId(userPropertiesManager: managers.userPropertiesManager)
    }
    
    /// Sets Qonversion defined user properties, like email or appsFlyer user ID.
    /// - Note that using ``Qonversion/Qonversion/UserPropertyKey/custom`` here will do nothing.
    /// - To set custom user property, use ``Qonversion/Qonversion/setCustomUserProperty(key:value:)``  instead.
    /// - Parameters:
    ///   - key: Defined enum key
    ///   - value: Property value
    /// - SeeAlso: ``invalidateRemoteConfigsCache()`` if your remote config targeting
    ///   depends on this property and you need the updated evaluation immediately.
    public func setUserProperty(key: UserPropertyKey, value: String) {
        guard let managers: Managers = currentManagers() else {
            currentLogger().warning("Qonversion.setUserProperty called before Qonversion.initialize — the property was dropped. Call it after initializing the SDK.")
            return
        }

        managers.userPropertiesManager.setUserProperty(key: key, value: value)
    }
    
    /// Sets custom user property
    /// - Parameters:
    ///   - key: Custom property key
    ///   - value: Property value
    /// - SeeAlso: ``invalidateRemoteConfigsCache()`` if your remote config targeting
    ///   depends on this property and you need the updated evaluation immediately.
    public func setCustomUserProperty(key: String, value: String) {
        guard let managers: Managers = currentManagers() else {
            currentLogger().warning("Qonversion.setCustomUserProperty called before Qonversion.initialize — the property was dropped. Call it after initializing the SDK.")
            return
        }

        managers.userPropertiesManager.setCustomUserProperty(key: key, value: value)
    }
    
    /// This method returns all the properties, set for the current Qonversion user.
    /// All set properties are sent to the server with delay, so if you call
    /// this function right after setting some property, it may not be included in the result.
    /// - Returns: ``Qonversion/Qonversion/UserProperties`` that contains all the properties, set for the current Qonversion user.
    /// - Throws: Possible error during the properties request or Qonversion initialization error if the method is called before initialization.
    public func userProperties() async throws -> UserProperties {
        let managers: Managers = try requireManagers()

        return try await managers.userPropertiesManager.userProperties()
    }
    
    /// Returns Qonversion default remote config object or one defined by the context key.
    /// Use this function to get the remote config with specific payload and experiment info.
    /// - Parameters:
    ///   - contextKey: Context key to get remote config for
    /// - Returns: ``Qonversion/Qonversion/RemoteConfig`` for the specified context key or default one if no key provided.
    /// - Throws: Possible error during the remote config request or Qonversion initialization error if the method is called before initialization.
    ///   ``QonversionErrorType/remoteConfigurationNotAvailable`` covers two
    ///   situations the backend answers identically and the SDK cannot tell
    ///   apart: no configuration is published for this user or context key, and
    ///   the user itself is unknown to the backend. Treat it as "there is
    ///   nothing to apply" and fall back to the app's own defaults.
    public func remoteConfig(contextKey: String? = nil) async throws -> Qonversion.RemoteConfig {
        let managers: Managers = try requireManagers()

        return try await managers.remoteConfigManager.loadRemoteConfig(contextKey: contextKey)
    }
    
    /// Returns Qonversion remote config objects for all existing context key (including empty one).
    /// Use this function to get the remote configs with specific payload and experiment info.
    /// - Returns: ``Qonversion/Qonversion/RemoteConfigList`` with all the remote configs for the current user.
    /// - Throws: Possible error during the remote config request or Qonversion initialization error if the method is called before initialization.
    ///   ``QonversionErrorType/remoteConfigurationNotAvailable`` covers two
    ///   situations the backend answers identically and the SDK cannot tell
    ///   apart: no configuration is published for this user, and the user itself
    ///   is unknown to the backend. Treat it as "there is nothing to apply" and
    ///   fall back to the app's own defaults.
    public func remoteConfigList() async throws -> Qonversion.RemoteConfigList {
        let managers: Managers = try requireManagers()

        return try await managers.remoteConfigManager.loadRemoteConfigList()
    }

    /// Returns Qonversion remote config objects by a list of context keys.
    /// Use this function to get the remote configs with specific payload and experiment info.
    /// - Parameters:
    ///   - contextKeys:list of context keys to get remote configs for.
    ///   - includeEmptyContextKey: set to true if you want to include remote config with empty context key to the result.
    /// - Returns: ``Qonversion/Qonversion/RemoteConfigList`` with the requested remote configs for the current user.
    /// - Throws: Possible error during the remote config list request or Qonversion initialization error if the method is called before initialization.
    ///   ``QonversionErrorType/remoteConfigurationNotAvailable`` covers two
    ///   situations the backend answers identically and the SDK cannot tell
    ///   apart: no configuration is published for the requested context keys,
    ///   and the user itself is unknown to the backend. Treat it as "there is
    ///   nothing to apply" and fall back to the app's own defaults.
    public func remoteConfigList(contextKeys: [String], includeEmptyContextKey: Bool) async throws -> Qonversion.RemoteConfigList {
        let managers: Managers = try requireManagers()

        return try await managers.remoteConfigManager.loadRemoteConfigList(contextKeys: contextKeys, includeEmptyContextKey: includeEmptyContextKey)
    }

    /// Invalidates the in-memory cache of remote configs so the next
    /// ``remoteConfig(contextKey:)`` or ``remoteConfigList(contextKeys:includeEmptyContextKey:)``
    /// call fetches a fresh targeting evaluation from the server instead of
    /// returning the cached copy.
    ///
    /// This method performs no network request itself — it only marks the
    /// cached values as stale. A ``remoteConfig(contextKey:)`` load that is
    /// already in flight when this method is called is re-issued once, so its
    /// callers receive a fresh evaluation rather than the superseded one (if the
    /// re-issued request fails, the superseded evaluation is delivered instead);
    /// an in-flight remote config list load completes with the evaluation it
    /// started with, and any subsequent call fetches fresh values.
    ///
    /// Call it when the targeting inputs changed and you need the change
    /// reflected immediately, for example:
    /// - after setting a batch of user properties via ``setUserProperty(key:value:)`` /
    ///   ``setCustomUserProperty(key:value:)`` that your remote config targeting depends on —
    ///   pending properties are sent before the fresh evaluation is requested;
    /// - on returning to the foreground in long-living sessions, if the
    ///   targeting could have changed server-side.
    ///
    /// You do NOT need to call it after ``identify(_:)`` or ``logout()`` — the
    /// SDK invalidates the cache on identity changes automatically. You also do
    /// not need it to recover from a locally bundled fallback config —
    /// fallbacks are never cached, so the next call retries the network.
    public func invalidateRemoteConfigsCache() {
        guard let managers: Managers = currentManagers() else {
            currentLogger().warning("Qonversion.invalidateRemoteConfigsCache called before Qonversion.initialize — there is no cache to invalidate yet.")
            return
        }

        managers.remoteConfigManager.invalidateRemoteConfigsCache()
    }

    /// This function should be used for the test purposes only. Do not forget to delete the usage of this function before the release.
    /// Use this function to attach the user to the remote configuration.
    /// - Parameters:
    ///   - id: identifier of the remote configuration.
    /// - Throws: Possible error during the attaching process or Qonversion initialization error if the method is called before initialization.
    public func attachUserToRemoteConfiguration(id: String) async throws {
        let managers: Managers = try requireManagers()

        try await managers.remoteConfigManager.attachUserToRemoteConfig(id: id)
    }

    /// This function should be used for the test purposes only. Do not forget to delete the usage of this function before the release.
    /// Use this function to detach the user from the remote configuration.
    /// - Parameters:
    ///   - id: identifier of the remote configuration.
    /// - Throws: Possible error during the detaching process or Qonversion initialization error if the method is called before initialization.
    public func detachUserFromRemoteConfiguration(id: String) async throws {
        let managers: Managers = try requireManagers()

        try await managers.remoteConfigManager.detachUserFromRemoteConfig(id: id)
    }

    /// This function should be used for the test purposes only. Do not forget to delete the usage of this function before the release.
    /// Use this function to attach the user to the experiment.
    /// - Parameters:
    ///   - id: identifier of the experiment
    ///   - groupId: identifier of the experiment group
    /// - Throws: Possible error during the attaching process or Qonversion initialization error if the method is called before initialization.
    public func attachUserToExperiment(id: String, groupId: String) async throws {
        let managers: Managers = try requireManagers()

        try await managers.remoteConfigManager.attachUserToExperiment(id: id, groupId: groupId)
    }

    /// This function should be used for the test purposes only. Do not forget to delete the usage of this function before the release.
    /// Use this function to detach the user to the experiment.
    /// - Parameters:
    ///   - id: identifier of the experiment
    /// - Throws: Possible error during the detaching process or Qonversion initialization error if the method is called before initialization.
    public func detachUserFromExperiment(id: String) async throws {
        let managers: Managers = try requireManagers()

        try await managers.remoteConfigManager.detachUserFromExperiment(id: id)
    }

    // MARK: - Private

    /// The whole manager graph, written once by initialize() and read as one
    /// value: a public call either sees the complete graph or none of it.
    /// The facade owns the assembly: managers hold their dependencies, but
    /// cross-cutting pieces (user-change observers, the weak assembly
    /// back-references) live only as long as the assemblies do.
    // @unchecked: every manager is thread-safe on its own — an actor or a
    // lock-guarded @unchecked Sendable type.
    private struct Managers: @unchecked Sendable {
        let assembly: QonversionAssembly
        let userManager: UserManagerInterface
        let purchasesManager: PurchasesManagerInterface
        let entitlementsManager: EntitlementsManagerInterface
        let userPropertiesManager: UserPropertiesManagerInterface
        let deviceManager: DeviceManagerInterface
        let productsManager: ProductsManagerInterface
        let remoteConfigManager: RemoteConfigManagerInterface
    }

    /// What the graph was built with, kept so a repeated initialize() can tell
    /// a harmless duplicate call from one that meant to switch projects.
    private struct ActiveConfiguration {
        let apiKey: String
        let launchMode: Qonversion.LaunchMode
    }

    private let stateLock = NSLock()
    private var managers: Managers?
    private var activeConfiguration: ActiveConfiguration?
    private var logger: LoggerWrapper?

    /// Streams created before initialize(), waiting for the graph to exist.
    private var managersWaiters: [CheckedContinuation<Managers, Never>] = []

    /// Suspends until initialize() builds the graph. Never times out: a host
    /// that subscribes early and initializes later is a supported order, and a
    /// deadline would turn it back into the silent loss it exists to prevent.
    private func awaitManagers() async -> Managers {
        return await withCheckedContinuation { (continuation: CheckedContinuation<Managers, Never>) in
            stateLock.lock()
            if let managers {
                stateLock.unlock()
                continuation.resume(returning: managers)
                return
            }
            managersWaiters.append(continuation)
            stateLock.unlock()
        }
    }

    /// The stream to hand a caller that arrived before initialize(): it starts
    /// delivering as soon as the SDK is initialized.
    private func pendingStream<Element: Sendable>(_ source: @escaping @Sendable (Managers) -> AsyncStream<Element>) -> AsyncStream<Element> {
        return awaitingStream { [weak self] in
            guard let self else { return AsyncStream { $0.finish() } }

            let managers = await self.awaitManagers()
            guard !Task.isCancelled else { return AsyncStream { $0.finish() } }
            return source(managers)
        }
    }

    /// A snapshot of the graph taken under the lock. The lock is released
    /// before the caller awaits anything.
    private func currentManagers() -> Managers? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return managers
    }

    /// The configured logger, or the SDK's default one when initialize() has
    /// not run yet: a warning about calling too early is worthless if it only
    /// prints once the call is no longer too early.
    private func currentLogger() -> LoggerWrapper {
        stateLock.lock()
        let configured: LoggerWrapper? = logger
        stateLock.unlock()

        return configured ?? LoggerWrapper.make(logLevel: .verbose)
    }

    private func requireManagers() throws -> Managers {
        guard let managers: Managers = currentManagers() else { throw QonversionError.initializationError() }

        return managers
    }

    private init() { }
}

// MARK: - Migration from SDK 6.x

extension Qonversion {
    // The defaulted Void argument lets the legacy call coexist with the shared property.
    @available(*, unavailable, renamed: "getter:Qonversion.shared()")
    public static func shared(_: Void = ()) -> Qonversion { shared }

    @available(*, unavailable, renamed: "initialize(with:)")
    @discardableResult
    public static func initWithConfig(_ configuration: Configuration) -> Qonversion {
        initialize(with: configuration)
    }

    @available(*, unavailable, message: "Remove this conformance and iterate Qonversion.shared.deferredPurchases with for await.")
    public protocol DeferredPurchasesListener: NSObjectProtocol {}

    @available(*, unavailable, message: "Remove this conformance and iterate Qonversion.shared.entitlementsUpdates with for await.")
    public protocol EntitlementsUpdateListener: NSObjectProtocol {}

    @available(*, unavailable, message: "Remove this conformance and iterate Qonversion.shared.promoPurchaseIntents with for await.")
    public protocol PromoPurchasesDelegate: NSObjectProtocol {}

    @available(*, unavailable, message: "Iterate Qonversion.shared.deferredPurchases with for await.")
    public func setDeferredPurchasesListener(_ listener: DeferredPurchasesListener) {}

    @available(*, unavailable, message: "Iterate Qonversion.shared.entitlementsUpdates with for await.")
    public func setEntitlementsUpdateListener(_ listener: EntitlementsUpdateListener) {}

    @available(*, unavailable, message: "Iterate Qonversion.shared.promoPurchaseIntents with for await.")
    public func setPromoPurchasesDelegate(_ delegate: PromoPurchasesDelegate) {}
}

extension Qonversion.Configuration {
    @available(*, unavailable, message: "After initialization, iterate Qonversion.shared.deferredPurchases with for await.")
    public func setDeferredPurchasesListener(_ listener: Qonversion.DeferredPurchasesListener) {}

    @available(*, unavailable, message: "After initialization, iterate Qonversion.shared.entitlementsUpdates with for await.")
    public func setEntitlementsUpdateListener(_ listener: Qonversion.EntitlementsUpdateListener) {}

    @available(*, unavailable, message: "After initialization, iterate Qonversion.shared.promoPurchaseIntents with for await.")
    public func setPromoPurchasesDelegate(_ delegate: Qonversion.PromoPurchasesDelegate) {}
}
