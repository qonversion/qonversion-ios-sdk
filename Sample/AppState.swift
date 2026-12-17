//
//  AppState.swift
//  Sample
//
//  Copyright © 2026 Qonversion Inc. All rights reserved.
//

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
    @Published var remoteConfigs: [Qonversion.RemoteConfig] = []
    @Published var userInfo: Qonversion.User?
    private var identityGeneration = 0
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
        while !Task.isCancelled {
            let generation = identityGeneration
            for await updated in Qonversion.shared.entitlementsUpdates {
                // A subscription can still buffer the previous user's snapshots.
                // Resubscribe to replay only the current user's updates.
                guard generation == identityGeneration else { break }
                entitlements = updated
                addSDKEvent("Entitlements updated (\(updated.count))")
            }
            if generation == identityGeneration { return }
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
            do {
                let generation = identityGeneration
                let result: Qonversion.PurchaseResult = try await intent.purchase()
                guard generation == identityGeneration else { continue }
                entitlements = result.entitlements
                successMessage = "Promo purchase completed"
            } catch {
                report(error, whenCancelled: "Promo purchase cancelled")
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

    func loadEntitlements() async {
        await run {
            let generation = self.identityGeneration
            let updated = try await Qonversion.shared.checkEntitlements()
            guard generation == self.identityGeneration else { return }
            self.entitlements = updated
        }
    }

    func restore() async {
        await run {
            let generation = self.identityGeneration
            let restored = try await Qonversion.shared.restore()
            guard generation == self.identityGeneration else { return }
            self.entitlements = restored
            self.successMessage = "Purchases restored successfully!"
        }
    }

    func syncHistoricalData() {
        Qonversion.shared.syncHistoricalData()
        successMessage = "Historical data sync started"
    }

    // MARK: - Purchase

    func purchase(_ product: Qonversion.Product) async {
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }

        do {
            let generation = identityGeneration
            let result: Qonversion.PurchaseResult = try await Qonversion.shared.purchase(product)
            guard generation == identityGeneration else { return }
            entitlements = result.entitlements
            successMessage = "Purchase successful!"
        } catch {
            // A cancellation is a normal outcome of a purchase, not a failure
            // to report — the old sample checked result.isCanceledByUser for
            // the same reason.
            report(error, whenCancelled: nil, whenPending: "Purchase is pending…")
        }
    }

    // MARK: - Remote configs

    func loadRemoteConfig(contextKey: String?) async {
        await run {
            let generation = self.identityGeneration
            let config: Qonversion.RemoteConfig = try await Qonversion.shared.remoteConfig(contextKey: contextKey)
            guard generation == self.identityGeneration else { return }
            self.remoteConfigs = [config]
        }
    }

    func loadRemoteConfigList(contextKeys: [String]?) async {
        await run {
            let generation = self.identityGeneration
            let list: Qonversion.RemoteConfigList
            if let keys: [String] = contextKeys, !keys.isEmpty {
                list = try await Qonversion.shared.remoteConfigList(contextKeys: keys, includeEmptyContextKey: true)
            } else {
                list = try await Qonversion.shared.remoteConfigList()
            }
            guard generation == self.identityGeneration else { return }
            self.remoteConfigs = list.remoteConfigs
        }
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
            let user = try await Qonversion.shared.identify(userId)
            self.resetUserData(to: user)
            self.successMessage = "User identified successfully!"
        }
    }

    func logout() async {
        await Qonversion.shared.logout()
        resetUserData(to: nil)
        await loadUserInfo()
        successMessage = "Logged out successfully!"
    }

    private func resetUserData(to user: Qonversion.User?) {
        identityGeneration += 1
        userInfo = user
        userProperties = nil
        entitlements = [:]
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

    func setUserProperty(_ key: Qonversion.UserPropertyKey, value: String) {
        Qonversion.shared.setUserProperty(key: key, value: value)
        successMessage = "Property queued — it is sent within 5 seconds, or right away via Force Send"
    }

    func setCustomUserProperty(_ key: String, value: String) {
        Qonversion.shared.setCustomUserProperty(key: key, value: value)
        successMessage = "Property queued — it is sent within 5 seconds, or right away via Force Send"
    }

    /// Skips the batching delay. Useful when watching the request go out.
    func forceSendProperties() async {
        isLoading = true
        await Qonversion.shared.forceSendProperties()
        isLoading = false
        successMessage = "Properties sent"
    }

    // MARK: - Other

    func checkFallbackFileAccessibility() -> Bool {
        let accessible: Bool = Qonversion.shared.isFallbackFileAccessible()
        successMessage = "Fallback file accessible: \(accessible)"

        return accessible
    }

    func collectAdvertisingId() {
        Qonversion.shared.collectAdvertisingId()
        successMessage = "Advertising ID collected!"
    }

    func collectAppleSearchAdsAttribution() {
        Qonversion.shared.collectAppleSearchAdsAttribution()
        successMessage = "Apple Search Ads attribution collected!"
    }

    func presentCodeRedemptionSheet() {
        Qonversion.shared.presentCodeRedemptionSheet()
        successMessage = "Code redemption sheet presented!"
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
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }

        do {
            try await operation()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Turns a thrown error into the right user-facing message. A cancelled
    /// purchase gets no error alert; `whenCancelled` is the optional note to
    /// show instead.
    func report(_ error: Error, whenCancelled: String?, whenPending: String? = nil) {
        guard let qonversionError = error as? QonversionError else {
            errorMessage = error.localizedDescription
            return
        }

        switch qonversionError.type {
        case .purchaseCancelled:
            successMessage = whenCancelled
        case .purchasePending:
            successMessage = whenPending ?? "Purchase is pending…"
        default:
            errorMessage = qonversionError.message
        }
    }
}
