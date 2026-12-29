//
//  ProductDetailView.swift
//  Sample
//
//  Copyright © 2026 Qonversion Inc. All rights reserved.
//

import SwiftUI
import StoreKit
import Qonversion

struct ProductDetailView: View {

    @EnvironmentObject var appState: AppState
    let product: Qonversion.Product
    private let analytics = ConfigurationManager.isAnalytics
    private enum Offer { case standard, promo, winBack }
    @State private var quantity = 1
    @State private var contextKeys = ""
    @State private var screenUid = ""
    @State private var token = ""
    @State private var offer = Offer.standard
    @State private var discountId = ""
    private struct SignedOffer {
        let value: Qonversion.PromotionalOffer
        let token: UUID?
        let buyer: String
    }
    @State private var signedOffer: SignedOffer?
    @State private var winBackId = ""
    @State private var useCurrentScene = true

    var body: some View {
        ScrollView {
            VStack(spacing: 20) {
                header

                DetailSection(title: "Basic Information") {
                    DetailRow(label: "Qonversion ID", value: product.qonversionId)
                    DetailRow(label: "Store ID", value: product.storeId)
                    DetailRow(label: "Category", value: categoryName)
                    DetailRow(label: "Type", value: productTypeString(product.type))
                    DetailRow(label: "Store product linked", value: product.isStoreProductLinked ? "Yes" : "No")
                }

                // Everything below comes from StoreKit, so it is empty until
                // the store product is linked — which is exactly what a
                // misconfigured product in the dashboard looks like.
                if product.isStoreProductLinked {
                    DetailSection(title: "Pricing") {
                        DetailRow(label: "Currency", value: product.priceFormatStyle?.currencyCode ?? "N/A")
                        DetailRow(label: "Display Price", value: product.displayPrice ?? "N/A")
                        DetailRow(label: "Price", value: product.price.map { "\($0)" } ?? "N/A")
                    }

                    DetailSection(title: "Store Information") {
                        DetailRow(label: "Title", value: product.displayName ?? "N/A")
                        DetailRow(label: "Description", value: product.description ?? "N/A")
                        DetailRow(label: "Family Shareable", value: product.isFamilyShareable.map { $0 ? "Yes" : "No" } ?? "N/A")
                    }

                    subscriptionSection
                    purchaseOptions
                } else {
                    Text("This product is not linked to a store product. Prices, titles and subscription details come from StoreKit and stay empty until it is.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal)
                }

                purchaseButton

                Spacer()
            }
        }
        .navigationTitle("Product Details")
        .navigationBarTitleDisplayMode(.inline)
        .overlay {
            if appState.isLoading {
                LoadingOverlay()
            }
        }
        .onChange(of: appState.userInfo?.id) { _ in signedOffer = nil }
        .messageAlerts()
    }

    private var header: some View {
        VStack(spacing: 8) {
            Text(product.displayName ?? product.qonversionId)
                .font(.title)
                .fontWeight(.bold)
                .multilineTextAlignment(.center)

            Text(product.displayPrice ?? "—")
                .font(.title2)
                .foregroundColor(.green)
        }
        .padding()
    }

    @ViewBuilder
    private var subscriptionSection: some View {
        if let subscription: Qonversion.Product.SubscriptionInfo = product.subscription {
            DetailSection(title: "Subscription Details") {
                DetailRow(label: "Duration", value: formatSubscriptionPeriod(subscription.subscriptionPeriod))
                DetailRow(label: "Free Trial", value: product.hasTrialOffer ? "Yes" : "No")
                if let trial = product.trialPeriod {
                    DetailRow(label: "Trial Period", value: formatSubscriptionPeriod(trial))
                }
                DetailRow(label: "Paid Intro Offer", value: product.hasIntroOffer ? "Yes" : "No")
                DetailRow(label: "Subscription Group", value: subscription.subscriptionGroupId)
                DetailRow(label: "Promotional Offers", value: "\(subscription.promotionalOffers.count)")
                DetailRow(label: "Win-back Offers", value: "\(subscription.winBackOffers.count)")
            }

            if let intro: Qonversion.Product.SubscriptionOffer = subscription.introductoryOffer {
                DetailSection(title: "Introductory Offer") {
                    DetailRow(label: "Duration", value: formatSubscriptionPeriod(intro.period))
                    DetailRow(label: "Periods", value: "\(intro.periodCount)")
                    DetailRow(label: "Price", value: intro.displayPrice)
                }
            }
        }
    }

    @ViewBuilder
    private var purchaseOptions: some View {
        DetailSection(title: "Purchase Options") {
            VStack(alignment: .leading, spacing: 12) {
                if product.type == .consumable {
                    Stepper("Quantity: \(quantity)", value: $quantity, in: 1...10)
                }
                TextField("App Account Token (optional UUID)", text: $token)
                    .onChange(of: token) { _ in signedOffer = nil }
                if analytics {
                    if #available(iOS 17, *) {
                        Toggle("Confirm in This Window", isOn: $useCurrentScene)
                    }
                    Text("The app buys through StoreKit and reports verified transactions to Qonversion. Context keys and Screen UID require an SDK purchase.")
                        .font(.caption)
                } else {
                    TextField("Context Keys (comma-separated)", text: $contextKeys)
                    TextField("Screen UID (optional)", text: $screenUid)
                }
                if let subscription = product.subscription {
                    offerControls(subscription)
                }
            }
            .padding()
            .textInputAutocapitalization(.never)
            .disableAutocorrection(true)
            .textFieldStyle(.roundedBorder)
        }
    }

    @ViewBuilder
    private func offerControls(_ subscription: Qonversion.Product.SubscriptionInfo) -> some View {
        Picker("Offer", selection: $offer) {
            Text("Standard").tag(Offer.standard)
            Text("Promotional").tag(Offer.promo)
            if #available(iOS 18, *), !subscription.winBackOffers.isEmpty {
                Text("Win-back").tag(Offer.winBack)
            }
        }
        .pickerStyle(.segmented)
        .onChange(of: offer) { _ in signedOffer = nil }

        if offer == .promo {
            if !subscription.promotionalOffers.isEmpty {
                Menu("Select Promotional Offer") {
                    ForEach(subscription.promotionalOffers.compactMap(\.id), id: \.self) { id in
                        Button(id) { discountId = id }
                    }
                }
            }
            TextField("Discount ID", text: $discountId)
                .onChange(of: discountId) { _ in signedOffer = nil }
            Button("Get Promotional Offer") {
                Task { await runPurchaseAction { try await signOffer() } }
            }
            .disabled(trimmedDiscountId.isEmpty)
            if let signedOffer {
                Text("Signed offer: \(signedOffer.value.offerId)").font(.caption)
            }
        } else if offer == .winBack {
            Picker("Win-back Offer", selection: $winBackId) {
                Text("Select an offer").tag("")
                ForEach(subscription.winBackOffers.indices, id: \.self) { index in
                    let item = subscription.winBackOffers[index]
                    if let id = item.id {
                        Text("\(id) · \(item.displayPrice)").tag(id)
                    }
                }
            }
        }
    }

    private var trimmedDiscountId: String {
        discountId.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func accountToken() throws -> UUID? {
        let value = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }
        guard let id = UUID(uuidString: value) else {
            throw PurchaseInputError("Enter a valid UUID for App Account Token.")
        }
        return id
    }

    private func signOffer() async throws {
        signedOffer = nil
        let id = trimmedDiscountId
        let uuid = try accountToken()
        await appState.loadUserInfo()
        guard let buyer = appState.userInfo?.id else {
            throw PurchaseInputError("Refresh the current user before requesting a discount.")
        }
        let signed = try await Qonversion.shared.getPromotionalOffer(
            for: product, discountId: id, appAccountToken: uuid
        )
        guard buyer == appState.userInfo?.id, offer == .promo, id == trimmedDiscountId,
              signed.offerId == id, try accountToken() == uuid else {
            throw PurchaseInputError("The buyer or offer changed. Request a new signature.")
        }
        signedOffer = SignedOffer(value: signed, token: uuid, buyer: buyer)
    }

    private func options() throws -> Qonversion.PurchaseOptions {
        let keys = contextKeys.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let screen = screenUid.trimmingCharacters(in: .whitespacesAndNewlines)
        var winBack: Qonversion.Product.SubscriptionOffer?
        if offer == .winBack {
            guard #available(iOS 18, *), !winBackId.isEmpty,
                  let selected = product.subscription?.winBackOffers.first(where: { $0.id == winBackId }) else {
                throw PurchaseInputError("Select an available win-back offer.")
            }
            winBack = selected
        }
        let uuid = try accountToken()
        if offer == .promo {
            guard let signedOffer, signedOffer.value.offerId == trimmedDiscountId,
                  signedOffer.token == uuid, signedOffer.buyer == appState.userInfo?.id else {
                throw PurchaseInputError("Request a signed promotional offer first.")
            }
        }
        return Qonversion.PurchaseOptions(
            quantity: quantity,
            contextKeys: analytics || keys.isEmpty ? nil : keys,
            screenUid: analytics || screen.isEmpty ? nil : screen,
            promoOffer: offer == .promo ? signedOffer?.value : nil,
            winBackOffer: winBack,
            appAccountToken: uuid
        )
    }

    @ViewBuilder
    private var purchaseButton: some View {
        VStack(spacing: 16) {
            if analytics {
                Group {
                    if #available(iOS 17, *), useCurrentScene {
                        WindowPurchaseButton { purchase in
                            Task { await runPurchaseAction { try await buyWithStoreKit(using: purchase) } }
                        }
                    } else {
                        ActionButton(title: "Purchase with StoreKit", color: .blue) {
                            Task { await runPurchaseAction { try await buyWithStoreKit() } }
                        }
                    }
                }
                .disabled(!product.isStoreProductLinked)
                Button("Retry Unfinished Purchases") {
                    Task { await runPurchaseAction { try await retryUnfinishedPurchases() } }
                }
                Text("Sign in as the original buyer before retrying this product. A final response may be a refusal. Check Entitlements for access.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            } else {
                ActionButton(title: "Purchase Product", color: product.isStoreProductLinked ? .blue : .gray) {
                    Task {
                        await runPurchaseAction {
                            let request = try options()
                            signedOffer = nil
                            await appState.purchase(product, options: request)
                        }
                    }
                }
                .disabled(!product.isStoreProductLinked)
            }
        }
        .disabled(appState.isLoading)
        .padding(.horizontal)
    }

    @MainActor
    private func runPurchaseAction(_ action: () async throws -> Void) async {
        guard !appState.isLoading else { return }
        appState.isLoading = true
        appState.clearMessages()
        defer { appState.isLoading = false }
        do {
            try await action()
        } catch {
            appState.errorMessage = error.localizedDescription
        }
    }

    private var categoryName: String {
        switch product.category {
        case .subscription: return "Subscription"
        case .inApp: return "In-App Purchase"
        case .unknown: return "Unknown"
        }
    }

    private func formatSubscriptionPeriod(_ period: Qonversion.Product.SubscriptionPeriod?) -> String {
        guard let period: Qonversion.Product.SubscriptionPeriod = period else { return "N/A" }

        let unitString: String
        switch period.unit {
        case .day:
            unitString = period.value == 1 ? "day" : "days"
        case .week:
            unitString = period.value == 1 ? "week" : "weeks"
        case .month:
            unitString = period.value == 1 ? "month" : "months"
        case .year:
            unitString = period.value == 1 ? "year" : "years"
        case .unknown:
            unitString = "period"
        }

        return "\(period.value) \(unitString)"
    }
}

// MARK: - Host purchases in Analytics mode

private struct PurchaseInputError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

private typealias HostPurchase = @MainActor (
    StoreKit.Product, Set<StoreKit.Product.PurchaseOption>
) async throws -> StoreKit.Product.PurchaseResult

@available(iOS 17, *)
private struct WindowPurchaseButton: View {
    // SwiftUI supplies the scene that actually hosts this button.
    @Environment(\.purchase) private var purchase
    let perform: (@escaping HostPurchase) -> Void

    var body: some View {
        ActionButton(title: "Purchase with StoreKit", color: .blue) {
            perform { product, options in try await purchase(product, options: options) }
        }
    }
}

private extension ProductDetailView {
    func buyWithStoreKit(using purchase: HostPurchase = { try await $0.purchase(options: $1) }) async throws {
        guard let storeProduct = product.storeProduct else {
            throw PurchaseInputError("Load a linked StoreKit product first.")
        }
        let request = try options()
        let storeOptions = try request.storeOptions(for: storeProduct)
        let buyer = try await Qonversion.shared.userInfo().id
        if request.promoOffer != nil, signedOffer?.buyer != buyer {
            self.signedOffer = nil
            throw PurchaseInputError("The buyer changed. Request a new signature.")
        }
        signedOffer = nil
        switch try await purchase(storeProduct, storeOptions) {
        case .success(let result):
            guard try await report(result, buyer: buyer) else {
                throw PurchaseInputError("Report not confirmed. Retry unfinished purchases for this product.")
            }
            if case .verified(let transaction) = result, transaction.revocationDate != nil {
                appState.successMessage = "The purchase was revoked."
            } else {
                appState.successMessage = "Reporting complete. Check Entitlements for access."
            }
        case .pending:
            appState.successMessage = "Awaiting approval. Retry unfinished purchases after approval."
        case .userCancelled:
            break
        @unknown default:
            throw PurchaseInputError("StoreKit returned an unknown purchase result.")
        }
    }

    func retryUnfinishedPurchases() async throws {
        let buyer = try await Qonversion.shared.userInfo().id
        var completed = 0
        var unresolved = 0
        for await result in StoreKit.Transaction.unfinished {
            switch result {
            case .verified(let transaction), .unverified(let transaction, _):
                guard transaction.productID == product.storeId else { continue }
                if try await report(result, buyer: buyer) {
                    completed += 1
                } else {
                    unresolved += 1
                }
            }
        }
        appState.successMessage = "Finished \(completed) transaction(s) for this product. Unresolved: \(unresolved)."
    }

    func report(_ result: VerificationResult<StoreKit.Transaction>, buyer: String) async throws -> Bool {
        guard case .verified(let transaction) = result else { return false }
        guard try await Qonversion.shared.userInfo().id == buyer else {
            throw PurchaseInputError("The account changed. Retry from the original account.")
        }
        if transaction.revocationDate != nil {
            // In Analytics the host finishes revocations, too. Never report a refund as a sale.
            appState.applyRevocation(transactionId: String(transaction.id), productId: product.qonversionId)
            await transaction.finish()
            appState.addSDKEvent("StoreKit revocation finished: \(transaction.productID) · \(transaction.id)")
            return true
        }
        // True also covers definitive refusals. It settles the report only.
        guard await Qonversion.shared.handlePurchases([result]) else { return false }
        await transaction.finish()
        appState.addSDKEvent("StoreKit finished: \(transaction.productID) · \(transaction.id)")
        return true
    }
}

private extension Qonversion.PurchaseOptions {
    func storeOptions(for product: StoreKit.Product) throws -> Set<StoreKit.Product.PurchaseOption> {
        var result: Set<StoreKit.Product.PurchaseOption> = []
        if quantity > 1 { result.insert(.quantity(quantity)) }
        if let appAccountToken { result.insert(.appAccountToken(appAccountToken)) }
        if let promoOffer {
            result.insert(.promotionalOffer(
                offerID: promoOffer.offerId, keyID: promoOffer.keyId, nonce: promoOffer.nonce,
                signature: promoOffer.signature, timestamp: promoOffer.timestamp
            ))
        }
        if let winBackOffer {
            guard #available(iOS 18, *), let id = winBackOffer.id,
                  let matched = product.subscription?.winBackOffers.first(where: { $0.id == id }) else {
                throw PurchaseInputError("The selected StoreKit win-back offer is unavailable.")
            }
            result.insert(.winBackOffer(matched))
        }
        return result
    }
}

#Preview {
    Text("Product detail requires a loaded product")
}
