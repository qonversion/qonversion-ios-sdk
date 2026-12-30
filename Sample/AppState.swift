//
//  AppState.swift
//  Sample
//
//  Copyright © 2026 Qonversion Inc. All rights reserved.
//

import AdSupport
import AppTrackingTransparency
import SwiftUI
import Qonversion

@MainActor
final class AppState: ObservableObject {

    /// Products are managed via Remote Configs — see the migration guide:
    /// https://documentation.qonversion.io/docs/migrate-offerings-to-remote-configs
    ///
    /// An array, not a dictionary: the new SDK returns the catalog in the
    /// order the backend defines it, and that order is worth keeping.
    @Published var products: [Qonversion.Product] = []
    @Published var entitlements: [String: Qonversion.Entitlement] = [:]
    /// Flattened out of RemoteConfigList: the single-config call answers with
    /// one RemoteConfig and the list call with a wrapper, and the wrapper
    /// cannot be built by hand outside the SDK.
    @Published var remoteConfigList: Qonversion.RemoteConfigList?
    @Published var remoteConfigs: [Qonversion.RemoteConfig] = []
    @Published var userInfo: Qonversion.User?
    private var identityGeneration = 0
    private var switchingUser = false
    private var entitlementUpdates = 0
    private var revocations: [String: (productId: String, revision: Int)] = [:]
    @Published var userProperties: Qonversion.UserProperties?
    @Published var introEligibility: [String: Qonversion.IntroEligibilityStatus] = [:]

    @Published var isLoading: Bool = false
    @Published var errorMessage: String?
    @Published var successMessage: String?

    @Published var sdkEvents: [String] = []

    init() {
        Task { await loadUserInfo() }
    }

    // MARK: - SDK streams

    /// The successor to setDeferredPurchasesListener / setPromoPurchasesDelegate.
    /// Each stream yields for as long as the app runs, so all three are consumed
    /// in parallel and never awaited one after another.
    func startObservingSDKStreams() async {
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await self.observeEntitlementsUpdates() }
            group.addTask { await self.observeDeferredPurchases() }
            group.addTask { await self.observePromoPurchaseIntents() }
        }
    }

    private func observeEntitlementsUpdates() async {
        for await updated in Qonversion.shared.entitlementsUpdates {
            guard !switchingUser else { continue }
            entitlementUpdates += 1
            entitlements = excludingRevocations(from: updated, since: entitlementUpdates)
            addSDKEvent("Entitlements updated (\(updated.count))")
        }
    }

    private func observeDeferredPurchases() async {
        for await purchase in Qonversion.shared.deferredPurchases {
            // Only entitlementsUpdates orders purchase snapshots with revocations.
            addSDKEvent("Deferred purchase: \(purchase.transaction.productId)")
        }
    }

    /// An App Store promoted purchase. The intent is the permission to go
    /// ahead: nothing is charged until purchase() is called on it, so an app
    /// can show its own screen first.
    private func observePromoPurchaseIntents() async {
        for await intent in Qonversion.shared.promoPurchaseIntents {
            addSDKEvent("Promo purchase intent: \(intent.productId)")
            guard !ConfigurationManager.isAnalytics else {
                addSDKEvent("Analytics: open this product to purchase through StoreKit")
                continue
            }
            do {
                let generation = identityGeneration
                let revision = entitlementUpdates
                let result: Qonversion.PurchaseResult = try await intent.purchase()
                guard await applyEntitlements(result.entitlements, generation: generation, revision: revision) else { continue }
                successMessage = "Promo purchase completed"
            } catch {
                report(error, whenCanceled: "Promo purchase canceled")
            }
        }
    }

    // MARK: - User info

    func loadUserInfo() async {
        do {
            let generation = identityGeneration
            let user = try await Qonversion.shared.userInfo()
            guard generation == identityGeneration else { return }
            userInfo = user
        } catch {
            print("❌ Failed to load user info: \(error.localizedDescription)")
        }
    }

    // MARK: - Products

    func loadProducts() async {
        await run {
            self.products = try await Qonversion.shared.products()
        }
    }

    /// Only meaningful for products with a trial or an introductory offer; the
    /// answer comes from StoreKit, so it needs the store products loaded.
    func loadIntroEligibility() async {
        let ids: [String] = products.map(\.qonversionId)
        guard !ids.isEmpty else {
            errorMessage = "Load the products first"
            return
        }

        await run {
            self.introEligibility = try await Qonversion.shared.checkTrialIntroEligibility(ids)
        }
    }

    // MARK: - Entitlements

    // A stream event during checkout may predate the purchase. Recheck once
    // and let any later event or account change win over that read.
    private func applyEntitlements(
        _ result: [String: Qonversion.Entitlement], generation: Int, revision: Int
    ) async -> Bool {
        guard generation == identityGeneration else { return false }
        if revision == entitlementUpdates {
            entitlements = excludingRevocations(from: result, since: revision)
        } else {
            let refreshRevision = entitlementUpdates
            let refreshed = try? await Qonversion.shared.checkEntitlements()
            guard generation == identityGeneration else { return false }
            if refreshRevision == entitlementUpdates, let refreshed {
                entitlements = excludingRevocations(from: refreshed, since: revision)
            }
        }
        return true
    }

    func applyRevocation(transactionId: String, productId: String) {
        entitlementUpdates += 1
        revocations[transactionId] = (productId, entitlementUpdates)
        entitlements = excludingRevocations(from: entitlements, since: entitlementUpdates - 1)
    }

    private func excludingRevocations(
        from grants: [String: Qonversion.Entitlement], since revision: Int
    ) -> [String: Qonversion.Entitlement] {
        let now = Date()
        return grants.filter { _, grant in
            guard grant.source == .appStore || grant.source == .unknown else { return true }
            let ids = grant.transactions.compactMap(\.transactionId)
            if ids.isEmpty {
                return !revocations.values.contains { $0.revision > revision && $0.productId == grant.productId }
            }
            guard ids.contains(where: { revocations[$0] != nil }) else { return true }
            return grant.transactions.contains { transaction in
                guard let id = transaction.transactionId, revocations[id] == nil,
                      transaction.revocationDate == nil else { return false }
                return transaction.expirationDate.map { $0 > now } ?? true
            }
        }
    }

    func loadEntitlements() async {
        await run {
            let generation = self.identityGeneration
            let revision = self.entitlementUpdates
            let updated = try await Qonversion.shared.checkEntitlements()
            _ = await self.applyEntitlements(updated, generation: generation, revision: revision)
        }
    }

    func restore() async {
        await run {
            let generation = self.identityGeneration
            let revision = self.entitlementUpdates
            let restored = try await Qonversion.shared.restore()
            guard await self.applyEntitlements(restored, generation: generation, revision: revision) else { return }
            self.successMessage = "Purchases restored successfully!"
        }
    }

    func restoreWithResult() async {
        await run {
            let generation = self.identityGeneration
            let revision = self.entitlementUpdates
            let result = try await Qonversion.shared.restoreWithResult()
            guard await self.applyEntitlements(result.entitlements, generation: generation, revision: revision) else { return }
            if result.failures.isEmpty {
                self.successMessage = "Entitlements: \(result.entitlements.count). No failed transaction reports."
            } else {
                let failures = result.failures.map { failure in
                    "\(failure.productId): \(failure.error.apiCode ?? failure.error.message)"
                }
                self.errorMessage = "Failed reports: \(failures.count). Entitlements: \(result.entitlements.count).\n"
                    + failures.joined(separator: "\n")
            }
        }
    }

    func syncHistoricalData() {
        Qonversion.shared.syncHistoricalData()
        successMessage = "Historical data sync started"
    }

    // MARK: - Purchase

    func purchase(_ product: Qonversion.Product, options: Qonversion.PurchaseOptions? = nil) async {
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }

        do {
            let generation = identityGeneration
            let revision = entitlementUpdates
            let result: Qonversion.PurchaseResult = try await Qonversion.shared.purchase(product, options: options)
            guard await applyEntitlements(result.entitlements, generation: generation, revision: revision) else { return }
            successMessage = "Purchase successful!"
        } catch {
            // A cancellation is a normal outcome of a purchase, not a failure
            // to report — the old sample checked result.isCanceledByUser for
            // the same reason.
            report(error, whenCanceled: nil, whenPending: "Purchase is pending…")
        }
    }

    // MARK: - Remote configs

    func loadRemoteConfig(contextKey: String?) async {
        await run {
            let generation = self.identityGeneration
            let config: Qonversion.RemoteConfig = try await Qonversion.shared.remoteConfig(contextKey: contextKey)
            guard generation == self.identityGeneration else { return }
            self.remoteConfigList = nil
            self.remoteConfigs = [config]
        }
    }

    func loadRemoteConfigList(contextKeys: [String]?, includeEmptyContextKey: Bool = true) async {
        await run {
            let generation = self.identityGeneration
            let list: Qonversion.RemoteConfigList
            if let keys: [String] = contextKeys, !keys.isEmpty {
                list = try await Qonversion.shared.remoteConfigList(
                    contextKeys: keys,
                    includeEmptyContextKey: includeEmptyContextKey
                )
            } else {
                list = try await Qonversion.shared.remoteConfigList()
            }
            guard generation == self.identityGeneration else { return }
            self.remoteConfigList = list
            self.remoteConfigs = list.remoteConfigs
            if list.remoteConfigs.isEmpty {
                self.successMessage = "No remote configs matched this request."
            }
        }
    }

    func invalidateRemoteConfigsCache() {
        Qonversion.shared.invalidateRemoteConfigsCache()
        remoteConfigList = nil
        remoteConfigs = []
        successMessage = "Remote config cache cleared. Request a config or list to refresh the results."
    }

    func attachToExperiment(experimentId: String, groupId: String) async {
        await run {
            try await Qonversion.shared.attachUserToExperiment(id: experimentId, groupId: groupId)
            self.successMessage = "Attached to experiment successfully!"
        }
    }

    func detachFromExperiment(experimentId: String) async {
        await run {
            try await Qonversion.shared.detachUserFromExperiment(id: experimentId)
            self.successMessage = "Detached from experiment successfully!"
        }
    }

    func attachToRemoteConfiguration(id: String) async {
        await run {
            try await Qonversion.shared.attachUserToRemoteConfiguration(id: id)
            self.successMessage = "Attached to remote configuration successfully!"
        }
    }

    func detachFromRemoteConfiguration(id: String) async {
        await run {
            try await Qonversion.shared.detachUserFromRemoteConfiguration(id: id)
            self.successMessage = "Detached from remote configuration successfully!"
        }
    }

    // MARK: - User

    func identify(userId: String) async {
        await run {
            self.switchingUser = true
            defer { self.switchingUser = false }
            self.resetUserData(to: nil)
            do {
                let user = try await Qonversion.shared.identify(userId)
                self.resetUserData(to: user)
                self.successMessage = "User identified successfully!"
            } catch {
                // The SDK may already have switched IDs before the profile fetch failed.
                self.resetUserData(to: nil)
                await self.loadUserInfo()
                throw error
            }
        }
    }

    func logout() async {
        guard !switchingUser else { return }
        switchingUser = true
        defer { switchingUser = false }
        resetUserData(to: nil)
        await Qonversion.shared.logout()
        resetUserData(to: nil)
        await loadUserInfo()
        if let userInfo {
            successMessage = userInfo.identityId == nil
                ? "Logged out. User info shows an anonymous user."
                : "Logout returned, but user info still contains an identity."
        } else {
            successMessage = "Logout returned. User info could not be refreshed."
        }
    }

    private func resetUserData(to user: Qonversion.User?) {
        identityGeneration += 1
        revocations.removeAll()
        clearMessages()
        userInfo = user
        userProperties = nil
        entitlements = [:]
        remoteConfigList = nil
        remoteConfigs = []
    }

    func loadUserProperties() async {
        let generation = identityGeneration
        await run {
            let properties = try await Qonversion.shared.userProperties()
            guard generation == self.identityGeneration else { return }
            self.userProperties = properties
        }
    }

    func setUserProperty(_ key: Qonversion.UserPropertyKey, customKey: String, value: String) {
        clearMessages()
        // The SDK setters return Void even when they reject input.
        guard !value.isEmpty, value.utf8.count <= 120,
              value.rangeOfCharacter(from: CharacterSet(charactersIn: "\n\r\"'")) == nil else {
            errorMessage = "Enter a value of 1–120 UTF-8 bytes without quotes or line breaks."
            return
        }
        if key == .custom {
            guard customKey.utf8.count <= 80,
                  customKey.range(of: "(?=.*[a-zA-Z])^[-a-zA-Z0-9_.:]+$", options: .regularExpression) != nil else {
                errorMessage = "Use up to 80 bytes, including a Latin letter. Digits and -_.: are also allowed."
                return
            }
            Qonversion.shared.setCustomUserProperty(key: customKey, value: value)
        } else {
            Qonversion.shared.setUserProperty(key: key, value: value)
        }
        successMessage = "Property queued — it is sent within 5 seconds, or right away via Force Send"
    }

    /// Skips the batching delay. Useful when watching the request go out.
    func forceSendProperties() async {
        isLoading = true
        await Qonversion.shared.forceSendProperties()
        isLoading = false
        successMessage = "Property flush requested"
    }

    // MARK: - Other

    func checkFallbackFileAccessibility() -> Bool {
        let accessible: Bool = Qonversion.shared.isFallbackFileAccessible()
        successMessage = "Fallback file accessible: \(accessible)"

        return accessible
    }

    func collectAdvertisingId() async {
        guard UIApplication.shared.applicationState == .active else {
            errorMessage = "Return to the app and try again."
            return
        }
        var status = ATTrackingManager.trackingAuthorizationStatus
        if status == .notDetermined {
            status = await ATTrackingManager.requestTrackingAuthorization()
        }
        switch status {
        case .authorized:
            guard ASIdentifierManager.shared().advertisingIdentifier.uuidString != "00000000-0000-0000-0000-000000000000" else {
                errorMessage = "Tracking is allowed, but this device returned an empty advertising ID."
                return
            }
            Qonversion.shared.collectAdvertisingId()
            successMessage = "Advertising ID collection requested."
        case .denied:
            errorMessage = "Tracking is denied. Check Settings → Privacy & Security → Tracking."
        case .restricted:
            errorMessage = "Tracking is restricted on this device."
        case .notDetermined:
            errorMessage = "Tracking permission is still pending. Try again when the app is active."
        @unknown default:
            errorMessage = "Tracking authorization status is unavailable."
        }
    }

    func collectAppleSearchAdsAttribution() {
        Qonversion.shared.collectAppleSearchAdsAttribution()
        successMessage = "Apple Search Ads attribution requested."
    }

    func presentCodeRedemptionSheet() {
        Qonversion.shared.presentCodeRedemptionSheet()
    }

    @available(iOS 16.0, *)
    func presentOfferCodeRedeemSheet(in scene: UIWindowScene) async {
        await run {
            try await Qonversion.shared.presentOfferCodeRedeemSheet(in: scene)
        }
    }

    // MARK: - Messages and events

    func clearMessages() {
        errorMessage = nil
        successMessage = nil
    }

    func addSDKEvent(_ event: String) {
        sdkEvents.append(event)
    }
}

// MARK: - Private

private extension AppState {

    /// The loading flag and the error handling every call shares.
    func run(_ operation: () async throws -> Void) async {
        guard !switchingUser else { return }
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }

        do {
            try await operation()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Turns a thrown error into the right user-facing message. A canceled
    /// purchase gets no error alert; `whenCanceled` is the optional note to
    /// show instead.
    func report(_ error: Error, whenCanceled: String?, whenPending: String? = nil) {
        guard let qonversionError = error as? QonversionError else {
            errorMessage = error.localizedDescription
            return
        }

        switch qonversionError.type {
        case .purchaseCanceled:
            successMessage = whenCanceled
        case .purchasePending:
            successMessage = whenPending ?? "Purchase is pending…"
        default:
            errorMessage = qonversionError.message
        }
    }
}
