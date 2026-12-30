import StoreKit
import XCTest
@testable import Qonversion

final class LegacyPurchaseReplayTests: XCTestCase {
    private let defaults = TestDefaults.makeIsolated("legacy-replay")
    private let archiveKey = "com.qonversion.keys.requests.stored.purchases"
    private let path = "/v4/users/buyer/purchases"

    private func archive(_ ids: [String]) throws -> Data {
        var requests: [String: NSURLRequest] = [:]
        for id in ids {
            var request = URLRequest(url: try XCTUnwrap(URL(string: "https://old.invalid/v1/user/purchase")))
            request.httpMethod = "POST"
            request.setValue("Bearer project", forHTTPHeaderField: "Authorization")
            request.httpBody = try JSONSerialization.data(withJSONObject: [
                "access_token": "project", "debug_mode": false, "q_uid": "buyer", "client_uid": "buyer",
                "purchase": ["transaction_id": id, "original_transaction_id": id, "product": "coins"]
            ])
            requests[id] = request as NSURLRequest
        }
        let inner = try NSKeyedArchiver.archivedData(withRootObject: requests, requiringSecureCoding: false)
        return try NSKeyedArchiver.archivedData(withRootObject: inner, requiringSecureCoding: false)
    }

    private func launch(store: StoreKitWrapperInterface, network: StubNetworkProvider) -> QonversionAssembly {
        let assembly = QonversionAssembly(apiKey: "project", userDefaults: defaults)
        assembly.servicesAssembly.storeKitWrapperOverride = store
        assembly.servicesAssembly.networkProviderOverride = network
        assembly.registerUserChangeObservers()
        return assembly
    }

    private func receipts(_ network: StubNetworkProvider) throws -> [String] {
        try network.recordedRequests("POST", path).map { request in
            let body = try JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any]
            return try XCTUnwrap((body?["store_data"] as? [String: Any])?["receipt"] as? String)
        }
    }

    func testQueuedHistoryDoesNotRetireLegacyPaymentOnUpgrade() async throws {
        defaults.set("buyer", forKey: LegacyDefaults.userIdKey)
        let archived = try archive(["shared"])
        defaults.set(archived, forKey: archiveKey)
        let store = MockStoreKit2Wrapper()
        let network = StubNetworkProvider()
        network.stub("POST", "/v4/users", body: #"{"id":"buyer","created_at":"2026-07-27T10:00:00Z","environment":"prod"}"#)
        network.stub("POST", path, status: 500)
        let first = launch(store: store, network: network)
        // The first legacy scan has no verified purchase. A later manual import finds it.
        store.fetchAllResult = []
        await first.replayStoredRequests()?.value
        XCTAssertTrue(try receipts(network).isEmpty)
        store.fetchAllResult = [verifiedPurchase("shared")]
        let synced = await first.purchasesManager().syncHistoricalData()
        XCTAssertFalse(synced)
        XCTAssertEqual(try receipts(network), ["verified-shared"])
        XCTAssertEqual(first.servicesAssembly.miscAssembly.requestsStorage().fetchRequests().map(\.operation), [.history])

        network.stub("POST", path, body: #"{"user_id":"buyer"}"#)
        let second = launch(store: store, network: network)
        await second.replayStoredRequests()?.value
        XCTAssertTrue(second.servicesAssembly.miscAssembly.requestsStorage().fetchRequests().isEmpty)
        let third = launch(store: store, network: network)
        await third.replayStoredRequests()?.value
        let triggers = network.recordedRequests("POST", path).map { $0.value(forHTTPHeaderField: "Trigger") }
        XCTAssertEqual(triggers.filter { $0 == RequestTrigger.syncHistoricalData.rawValue }.count, 2)
        XCTAssertEqual(triggers.filter { $0 == RequestTrigger.handleStoreKit2Transactions.rawValue }.count, 1)
        XCTAssertEqual(defaults.data(forKey: archiveKey), archived)
    }

    func testUpgradeDrainsCurrentQueueWhileHistoryIsParkedAndOnlyReplaysNewProofs() async throws {
        let archived = try archive(["shared", "new", "pending"])
        defaults.set(archived, forKey: archiveKey)
        defaults.set("buyer", forKey: LegacyDefaults.userIdKey)
        let queue = RequestsStorage(userDefaults: defaults, storeKey: SDKStorageKeys.requests(forApiKey: "project"))
        queue.append(StoredRequest(url: "https://api.invalid" + path, method: "POST",
                                   body: Data(#"{"store_data":{"transaction_id":"shared","receipt":"current"}}"#.utf8),
                                   dedupKey: "createPurchase-buyer-shared", transactionId: "shared"))
        let previous = "/v4/users/previous/purchases"
        queue.append(StoredRequest(url: "https://api.invalid" + previous, method: "POST", body: nil,
                                   dedupKey: "createPurchase-previous-retry", transactionId: "retry"))

        let network = StubNetworkProvider()
        network.stub("POST", path, body: #"{"user_id":"buyer"}"#)
        network.stub("POST", previous, status: 503)
        network.stub("POST", "/v4/users", body: #"{"id":"buyer","created_at":"2026-07-27T10:00:00Z","environment":"prod"}"#)
        let store = ParkedHistory()
        let assembly = launch(store: store, network: network)
        let replay = assembly.replayStoredRequests()
        defer { store.history.open() }
        try await store.history.requireArrivals()
        try await requireCacheCheckpoint { queue.fetchRequests().map(\.attempt) == [2] }
        XCTAssertEqual(try receipts(network), ["current"])
        XCTAssertEqual(network.recordedRequests("POST", previous).count, 1)

        store.history.open()
        await replay?.value
        XCTAssertEqual(try receipts(network), ["current", "verified-new"])
        XCTAssertEqual(network.recordedRequests("POST", previous).count, 1)
        XCTAssertEqual(queue.fetchRequests().map(\.attempt), [2])
        XCTAssertEqual(defaults.data(forKey: archiveKey), archived)

        // A fresh gate cannot hide a missed transfer marker.
        let next = MockStoreKit2Wrapper()
        next.fetchAllResult = ["shared", "new", "pending"].map(verifiedPurchase)
        network.stub("POST", previous, body: #"{"user_id":"previous"}"#)
        await launch(store: next, network: network).replayStoredRequests()?.value
        XCTAssertEqual(try receipts(network), ["current", "verified-new", "verified-pending"])
        XCTAssertEqual(network.recordedRequests("POST", previous).count, 2)
        XCTAssertTrue(queue.fetchRequests().isEmpty)
        XCTAssertEqual(defaults.data(forKey: archiveKey), archived)
    }

    func testLogoutDuringHistoryDoesNotRetargetOrDuplicateTheBuyersReports() async throws {
        defaults.set("buyer", forKey: LegacyDefaults.userIdKey)
        defaults.set("anonymous", forKey: "com.qonversion.keys.originalUserID")
        defaults.set(try archive(["shared", "new"]), forKey: archiveKey)
        let store = ParkedHistory()
        let network = StubNetworkProvider()
        network.stub("POST", path, body: #"{"user_id":"buyer"}"#)
        network.stub("POST", "/v4/users", body: #"{"id":"buyer","created_at":"2026-07-27T10:00:00Z","environment":"prod"}"#)
        let assembly = launch(store: store, network: network)
        assembly.servicesAssembly.purchasesService().enqueueForUserCreation(
            verifiedPurchase("shared"), userId: "buyer", options: nil, trigger: .initialization
        )
        let queue = assembly.servicesAssembly.miscAssembly.requestsStorage()
        let replay = assembly.replayStoredRequests()
        defer { store.history.open() }
        try await store.history.requireArrivals()
        try await requireCacheCheckpoint { queue.fetchRequests().isEmpty }
        await assembly.userManager().logout()
        XCTAssertEqual(assembly.servicesAssembly.miscAssembly.internalConfig.userId, "anonymous")
        store.history.open()
        await replay?.value
        XCTAssertEqual(try receipts(network), ["verified-shared", "verified-new"])
        XCTAssertEqual(network.recordedRequests("POST", "/v4/users/*/purchases").count, 2)
        XCTAssertTrue(queue.fetchRequests().isEmpty)
    }

    func testOlderQueuedPaymentCannotReplayForOriginalUserEvenWhenHistoryArrivesLater() async throws {
        defaults.set("identified", forKey: LegacyDefaults.userIdKey)
        defaults.set("buyer", forKey: "com.qonversion.keys.originalUserID")
        defaults.set(try archive(["shared", "delayed", "other"]), forKey: archiveKey)
        let store = MockStoreKit2Wrapper()
        store.fetchAllResult = [verifiedPurchase("shared"), verifiedPurchase("other")]
        let network = StubNetworkProvider()
        let activePath = "/v4/users/identified/purchases"
        network.stub("POST", activePath, body: #"{"user_id":"identified"}"#)
        network.stub("POST", path, body: #"{"user_id":"buyer"}"#)
        network.stub("POST", "/v4/users", body: #"{"id":"buyer","created_at":"2026-07-27T10:00:00Z","environment":"prod"}"#)
        let first = launch(store: store, network: network)
        let queue = first.servicesAssembly.miscAssembly.requestsStorage()
        for id in ["shared", "delayed", "prefix-other"] {
            let body = try JSONSerialization.data(withJSONObject: ["store_data": ["transaction_id": id, "receipt": "queued"]])
            queue.append(StoredRequest(url: "https://api.invalid" + activePath, method: "POST",
                                       body: body, dedupKey: "createPurchase-identified-" + id))
        }
        await first.replayStoredRequests()?.value
        store.fetchAllResult = ["shared", "delayed", "other"].map(verifiedPurchase)
        await launch(store: store, network: network).replayStoredRequests()?.value
        XCTAssertEqual(network.recordedRequests("POST", activePath).count, 3)
        XCTAssertEqual(try receipts(network), ["verified-other"])
    }

    func testOriginalUsersQueuedAndLivePaymentsAreNotRepeatedAcrossLogoutDuringHistory() async throws {
        defaults.set("identified", forKey: LegacyDefaults.userIdKey)
        defaults.set("buyer", forKey: "com.qonversion.keys.originalUserID")
        defaults.set(try archive(["shared", "new"]), forKey: archiveKey)
        let store = ParkedHistory()
        let network = StubNetworkProvider()
        network.stub("POST", path, body: #"{"user_id":"buyer"}"#)
        network.stub("POST", "/v4/users", body: #"{"id":"buyer","created_at":"2026-07-27T10:00:00Z","environment":"prod"}"#)
        let assembly = launch(store: store, network: network)
        let misc = assembly.servicesAssembly.miscAssembly
        assembly.servicesAssembly.purchasesService().enqueueForUserCreation(
            verifiedPurchase("new"), userId: "buyer", options: nil, trigger: .initialization
        )
        let replay = assembly.replayStoredRequests()
        defer { store.history.open() }
        try await store.history.requireArrivals()
        try await requireCacheCheckpoint { misc.requestsStorage().fetchRequests().isEmpty }
        await assembly.userManager().logout()
        XCTAssertEqual(misc.internalConfig.userId, "buyer")
        let gate = misc.transactionReportsGate()
        let claim = try XCTUnwrap(gate.tryTake("shared"))
        _ = try await assembly.servicesAssembly.purchasesService().send(verifiedPurchase("shared"), userId: "buyer")
        gate.markDelivered(claim)
        store.history.open()
        await replay?.value
        await launch(store: store, network: network).replayStoredRequests()?.value
        XCTAssertEqual(try receipts(network), ["verified-new", "verified-shared"])
        XCTAssertTrue(misc.requestsStorage().fetchRequests().isEmpty)
    }

    func testFirstUpgradeSweepDeliveredWhileHistoryIsParkedLeavesNoDuplicateForNextLaunch() async throws {
        defaults.set("buyer", forKey: LegacyDefaults.userIdKey)
        defaults.set(try archive(["shared"]), forKey: archiveKey)
        let network = StubNetworkProvider()
        network.stub("POST", path, body: #"{"user_id":"buyer"}"#)
        network.stub("POST", "/v4/users", body: #"{"id":"buyer","created_at":"2026-07-27T10:00:00Z","environment":"prod"}"#)
        network.stub("GET", "/v4/users/buyer/entitlements", body: #"{"object":"list","data":[]}"#)
        let store = ParkedHistory()
        let assembly = launch(store: store, network: network)
        let replay = assembly.replayStoredRequests()
        defer { store.history.open() }
        try await store.history.requireArrivals()
        await assembly.purchasesManager().processUnfinishedTransactions()
        XCTAssertEqual(try receipts(network), ["verified-shared"])
        store.history.open()
        await replay?.value
        XCTAssertTrue(assembly.servicesAssembly.miscAssembly.requestsStorage().fetchRequests().isEmpty)
        await launch(store: store, network: network).replayStoredRequests()?.value
        XCTAssertEqual(try receipts(network), ["verified-shared"])
    }
}

private func verifiedPurchase(_ id: String) -> Qonversion.Transaction {
    .init(id: id, originalId: id, productId: "coins", jws: "verified-" + id)
}

private final class ParkedHistory: StoreKitWrapperInterface, @unchecked Sendable {
    let history = CacheTestGate()

    func fetchAll() async -> StoreTransactionBatch {
        await history.wait()
        return StoreTransactionBatch(verified: ["shared", "new", "new"].map(verifiedPurchase), hadUnverifiedTransactions: false)
    }

    func fetchUnfinished() async -> [Qonversion.Transaction] { [verifiedPurchase("shared")] }
    func currentEntitlements() async -> [Qonversion.Transaction] { [] }
    func restore() async throws -> [Qonversion.Transaction] { throw MockError.noStub }
    func products(for ids: [String]) async throws -> [StoreKit.Product] { [] }
    func purchase(product: StoreKit.Product, options: Qonversion.PurchaseOptions) async throws -> Qonversion.Transaction {
        throw MockError.noStub
    }
    func finish(_ transaction: Qonversion.Transaction) async { XCTFail("HTTP replay must not finish purchases") }
    func transactionUpdates() -> AsyncStream<Qonversion.Transaction> { AsyncStream { $0.finish() } }
    func storefrontUpdates() -> AsyncStream<Void> { AsyncStream { $0.finish() } }

    #if !os(watchOS) && !os(tvOS) && !os(visionOS)
    weak var delegate: StoreKitWrapperDelegate?
    func subscribeToPromoPurchases() {}
    func unsubscribeFromPromoPurchases() {}
    #endif
    #if os(iOS) || os(visionOS)
    @available(iOS 16.0, visionOS 1.0, *)
    func presentOfferCodeRedeemSheet(in scene: UIWindowScene) async throws {}
    #endif
    #if os(visionOS)
    @MainActor func setPurchaseConfirmationScene(_ scene: UIScene?) {}
    #endif
}
