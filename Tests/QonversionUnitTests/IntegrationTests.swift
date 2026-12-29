//
//  IntegrationTests.swift
//  QonversionUnitTests
//
//  Object-graph integration: the REAL assembly, managers, services and
//  network layer run together; only the two process boundaries are stubbed —
//  HTTP (StubNetworkProvider answers by URL pattern and records the real
//  URLRequests the production code built) and the thin StoreKit wrapper.
//
//  The unit suite proves each unit against its contract; this layer proves
//  the contracts compose — exactly where the review found the real bugs.
//

import XCTest
import StoreKit
@testable import Qonversion

// MARK: - HTTP boundary stub

/// Canned responses by URL substring + method; records every real request.
/// Shared with the StoreKitTest layer, which stubs the same HTTP boundary
/// while running the REAL StoreKit over an SKTestSession.
final class StubNetworkProvider: NetworkProviderInterface, @unchecked Sendable {

    struct Rule {
        let method: String
        let pathPattern: String
        var status: Int
        var body: String
        var transportError: Error?
        let beforeResponse: ((URLRequest) async -> Void)?
    }

    /// Segment-exact path matching: "*" matches one segment, counts must be
    /// equal — "/v4/users" can never swallow "/v4/users/uid/purchases".
    static func matches(pattern: String, path: String) -> Bool {
        let patternSegments: [Substring] = pattern.split(separator: "/")
        let pathSegments: [Substring] = path.split(separator: "/")
        guard patternSegments.count == pathSegments.count else { return false }
        return zip(patternSegments, pathSegments).allSatisfy { $0 == "*" || $0 == $1 }
    }

    private let lock = NSLock()
    private var rules: [Rule] = []
    private(set) var requests: [URLRequest] = []

    func stub(_ method: String, _ pathPattern: String, status: Int = 200, body: String = "{}", transportError: Error? = nil, beforeResponse: ((URLRequest) async -> Void)? = nil) {
        lock.lock()
        defer { lock.unlock() }
        // Re-stubbing a route replaces the previous rule.
        rules.removeAll { $0.method == method && $0.pathPattern == pathPattern }
        rules.append(Rule(method: method, pathPattern: pathPattern, status: status, body: body, transportError: transportError, beforeResponse: beforeResponse))
    }

    func recordedRequests(_ method: String, _ pathPattern: String) -> [URLRequest] {
        lock.lock()
        defer { lock.unlock() }
        return requests.filter { $0.httpMethod == method && Self.matches(pattern: pathPattern, path: $0.url?.path ?? "") }
    }

    func allRequests() -> [URLRequest] {
        lock.lock()
        defer { lock.unlock() }
        return requests
    }

    func send(request: URLRequest) async throws -> (Data, URLResponse) {
        lock.lock()
        requests.append(request)
        let rule: Rule? = rules.last { rule in
            request.httpMethod == rule.method && Self.matches(pattern: rule.pathPattern, path: request.url?.path ?? "")
        }
        lock.unlock()

        guard let rule else {
            throw URLError(.unsupportedURL)
        }
        await rule.beforeResponse?(request)
        if let transportError = rule.transportError {
            throw transportError
        }

        let response = HTTPURLResponse(url: request.url!, statusCode: rule.status, httpVersion: nil, headerFields: nil)!
        return (Data(rule.body.utf8), response)
    }
}

// MARK: - The world under test

/// The full real object graph over stubbed boundaries — built the same way
/// Qonversion.initialize wires it, without touching the shared singleton.
private struct SdkWorld {
    let assembly: QonversionAssembly
    let network: StubNetworkProvider
    let storeKit: MockStoreKit2Wrapper
    let userDefaults: UserDefaults

    let userManager: UserManagerInterface
    let productsManager: ProductsManagerInterface
    let purchasesManager: PurchasesManagerInterface
    let entitlementsManager: EntitlementsManagerInterface
    let remoteConfigManager: RemoteConfigManagerInterface
    let userPropertiesManager: UserPropertiesManagerInterface

    init(userDefaults: UserDefaults, launchMode: Qonversion.LaunchMode = .analytics) {
        self.userDefaults = userDefaults
        network = StubNetworkProvider()
        storeKit = MockStoreKit2Wrapper()

        assembly = QonversionAssembly(apiKey: "integration-key", userDefaults: userDefaults, launchMode: launchMode)
        assembly.servicesAssembly.networkProviderOverride = network
        assembly.servicesAssembly.storeKitWrapperOverride = storeKit

        userManager = assembly.userManager()
        userPropertiesManager = assembly.userPropertiesManager()
        productsManager = assembly.productsManager()
        remoteConfigManager = assembly.remoteConfigManager()
        purchasesManager = assembly.purchasesManager()
        entitlementsManager = assembly.entitlementsManager()
    }

    var uid: String { userDefaults.string(forKey: "qonversion.keys.userId") ?? "" }

    func stubHappyUser() {
        network.stub("POST", "/v4/users", body: #"{"id": "\#(uid)", "created_at": "2026-07-27T10:00:00Z", "environment": "prod"}"#)
        network.stub("GET", "/v4/users/*", body: #"{"id": "\#(uid)", "created_at": "2026-07-27T10:00:00Z", "environment": "prod"}"#)
    }
}

final class IntegrationTests: XCTestCase {

    private var world: SdkWorld!

    override func setUp() {
        super.setUp()
        world = SdkWorld(userDefaults: TestDefaults.makeIsolated())
    }

    override func tearDown() {
        world = nil
        super.tearDown()
    }

    // MARK: - 1. user creation end to end

    func testUserCreationSendsTheRealV4RequestWithHeadersAndBody() async throws {
        world.stubHappyUser()

        let user = try await world.userManager.obtainUser()

        XCTAssertEqual(user.id, world.uid)
        let request = try XCTUnwrap(world.network.recordedRequests("POST", "/v4/users").first)
        XCTAssertEqual(request.url?.absoluteString, "https://api2.qonversion.io/v4/users")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer integration-key")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Attempt"), "1")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Trigger"), "Init")
        let body = try XCTUnwrap(request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] })
        XCTAssertEqual(body["id"] as? String, world.uid)
        XCTAssertNil(body["environment"], "the SDK no longer signals a store environment")

        // The second demand answers from the cache — no extra request.
        _ = try await world.userManager.obtainUser()
        XCTAssertEqual(world.network.recordedRequests("POST", "/v4/users").count, 1)
    }

    // MARK: - 2. out-of-band transaction end to end (subscription management)

    func testObservedTransactionIsReportedFinishedAndEmitted() async throws {
        let subMgmt = SdkWorld(userDefaults: TestDefaults.makeIsolated(), launchMode: .subscriptionManagement)
        subMgmt.stubHappyUser()
        subMgmt.network.stub("POST", "/v4/users/*/purchases", body: #"{"user_id":"\#(subMgmt.uid)"}"#)
        subMgmt.network.stub("GET", "/v4/users/*/entitlements", body: #"{"object": "list", "data": [{"id": "premium", "is_active": true}]}"#)
        guard let concreteManager = subMgmt.purchasesManager as? PurchasesManager else {
            return XCTFail("Unexpected manager type")
        }

        let transaction = Qonversion.Transaction(id: "tx-1", originalId: "tx-1", productId: "com.app.pro", jws: "signed-jws")
        concreteManager.transactionUpdated(transaction)

        let deadline = Date().addingTimeInterval(3)
        while subMgmt.storeKit.finishedTransactions.isEmpty && Date() < deadline {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }

        let report = try XCTUnwrap(subMgmt.network.recordedRequests("POST", "/v4/users/*/purchases").first)
        XCTAssertEqual(report.value(forHTTPHeaderField: "Trigger"), "Purchase")
        let body = try XCTUnwrap(report.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] })
        let storeData = body["store_data"] as? [String: Any]
        XCTAssertEqual(storeData?["receipt"] as? String, "signed-jws")
        XCTAssertEqual(storeData?["transaction_id"] as? String, "tx-1")

        XCTAssertEqual(subMgmt.storeKit.finishedTransactions.map(\.id), ["tx-1"])

        // The refreshed entitlements are emitted into the stream (buffered,
        // so subscribing after the fact still receives them).
        var received: [String: Qonversion.Entitlement]?
        for await update in subMgmt.purchasesManager.entitlementsUpdates() {
            received = update
            break
        }
        XCTAssertEqual(received?.keys.sorted(), ["premium"])
    }

    // MARK: - 3. offline report, replayed on the next launch

    func testRetryQueueRetainsEveryHandedPurchaseDuringOutage() async {
        world.stubHappyUser()
        world.network.stub("POST", "/v4/users/*/purchases", status: 503,
                           body: #"{"error":{"code":"purchase_data_unavailable","message":"retry"}}"#)
        let transactions = (1...51).map { index in
            Qonversion.Transaction(id: "paid-\(index)", originalId: "paid-\(index)", productId: "coins", jws: "signed-\(index)")
        }
        let delivered = await world.purchasesManager.handle(transactions: transactions)
        XCTAssertFalse(delivered)
        let records = world.assembly.servicesAssembly.miscAssembly.requestsStorage().fetchRequests()
        let received = world.network.recordedRequests("POST", "/v4/users/*/purchases").count
        XCTAssertEqual(received, 51)
        let missing = transactions.compactMap(\.id).filter { id in !records.contains { $0.transactionId == id } }
        XCTAssertEqual(missing, [], "Every purchase that awaits delivery needs an independently recoverable report")
    }

    func testColdUserPurchaseSurvivesFailedReplayAndResumesAfterUserConflict() async throws {
        world.network.stub("POST", "/v4/users", status: 503, body: #"{"error":{"code":"service_unavailable"}}"#)
        let transaction = Qonversion.Transaction(id: "cold-1", originalId: "cold-1", productId: "coins", jws: "signed-cold-1")
        let delivered = await world.purchasesManager.handle(transactions: [transaction])
        XCTAssertFalse(delivered)
        let records = world.assembly.servicesAssembly.miscAssembly.requestsStorage().fetchRequests()
        let cold = try XCTUnwrap(records.first { $0.transactionId == "cold-1" })
        XCTAssertEqual(cold.purchaseUserId, world.uid)
        XCTAssertTrue(cold.requiresUserCreation)
        XCTAssertEqual(cold.attempt, 0)
        XCTAssertTrue(world.network.recordedRequests("POST", "/v4/users/*/purchases").isEmpty)

        let outage = SdkWorld(userDefaults: world.userDefaults)
        let queue = outage.assembly.servicesAssembly.miscAssembly.requestsStorage()
        // An independent request after the purchase anchors the async replay.
        let auxiliary = StoredRequest(url: "https://api/v4/devices", method: "POST", body: nil, dedupKey: "createDevice-test")
        queue.append(auxiliary)
        outage.network.stub("POST", "/v4/users", status: 503)
        outage.network.stub("POST", "/v4/devices")
        outage.assembly.replayStoredRequests()
        let deadline = Date().addingTimeInterval(3)
        while queue.fetchRequests().contains(auxiliary) && Date() < deadline {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertFalse(queue.fetchRequests().contains(auxiliary))
        XCTAssertEqual(outage.network.recordedRequests("POST", "/v4/users").count, 1)
        XCTAssertTrue(outage.network.recordedRequests("POST", "/v4/users/*/purchases").isEmpty)
        XCTAssertTrue(queue.fetchRequests().contains(cold))

        // Even if the auxiliary user retry no longer exists, the payment
        // itself remembers to create the original backend user first.
        queue.clean()
        let healthy = SdkWorld(userDefaults: world.userDefaults)
        healthy.network.stub("POST", "/v4/users", status: 422, body: #"{"error":{"code":"already_exists","message":"known"}}"#)
        healthy.network.stub("POST", "/v4/users/*/purchases", body: #"{"user_id":"\#(healthy.uid)"}"#)
        try await replayPurchases(in: healthy)
        XCTAssertEqual(healthy.network.allRequests().compactMap { $0.url?.path }, ["/v4/users", "/v4/users/\(world.uid)/purchases"])
        let report = try XCTUnwrap(healthy.network.recordedRequests("POST", "/v4/users/*/purchases").first)
        XCTAssertEqual(report.value(forHTTPHeaderField: "Attempt"), "1")
        XCTAssertEqual(report.value(forHTTPHeaderField: "Trigger"), "HandleStoreKit2Transactions")
        XCTAssertEqual(report.httpBody, cold.body)
        let body = try JSONSerialization.jsonObject(with: XCTUnwrap(report.httpBody)) as? [String: Any]
        XCTAssertEqual((body?["store_data"] as? [String: Any])?["receipt"] as? String, "signed-cold-1")
    }

    func testIdentitySwitchAndRelaunchResendTheOriginalUsersPayment() async throws {
        world.stubHappyUser()
        world.network.stub("POST", "/v4/users/*/purchases", status: 503)
        let transaction = Qonversion.Transaction(id: "paid-consumable", productId: "consumable", jws: "verified")
        let sent = await world.purchasesManager.handle(transactions: [transaction])
        XCTAssertFalse(sent)
        let original = world.uid
        let config = world.assembly.servicesAssembly.miscAssembly
        let access = TransactionAccess(localStorage: config.localStorage())
        XCTAssertEqual(access.owner(of: "paid-consumable"), original)
        world.network.stub("GET", "/v4/identities/*", status: 404, body: #"{"error":{"code":"not_found"}}"#)
        world.network.stub("POST", "/v4/identities", body: #"{"id":"ext","user_id":"QON_account_b"}"#)
        world.network.stub("GET", "/v4/users/QON_account_b", body: #"{"id":"QON_account_b","created_at":"2026-07-27T10:00:00Z","environment":"prod"}"#)
        _ = try await world.userManager.identify("ext")
        XCTAssertEqual(world.uid, "QON_account_b")

        let relaunched = SdkWorld(userDefaults: world.userDefaults)
        let pending = relaunched.assembly.servicesAssembly.miscAssembly.requestsStorage().fetchRequests()
        XCTAssertEqual(pending.compactMap(\.transactionId), ["paid-consumable"])
        XCTAssertEqual(pending.compactMap(\.purchaseUserId), [original])
        relaunched.network.stub("POST", "/v4/users/*/purchases", body: #"{"user_id":"\#(original)"}"#)
        try await replayPurchases(in: relaunched)
        XCTAssertEqual(relaunched.network.recordedRequests("POST", "/v4/users/*/purchases").compactMap { $0.url?.path },
                       ["/v4/users/\(original)/purchases"])
        XCTAssertEqual(relaunched.uid, "QON_account_b")
    }

    private func replayPurchases(in launch: SdkWorld) async throws {
        let queue = launch.assembly.servicesAssembly.miscAssembly.requestsStorage()
        launch.assembly.replayStoredRequests()
        let deadline = Date().addingTimeInterval(3)
        while queue.fetchRequests().contains(where: \.isPurchaseReport) && Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertFalse(queue.fetchRequests().contains(where: \.isPurchaseReport))
    }

    func testOfflineReportIsReplayedByTheNextLaunch() async throws {
        world.stubHappyUser()
        world.network.stub("POST", "/v4/users/*/purchases", transportError: URLError(.notConnectedToInternet))
        let transaction = Qonversion.Transaction(id: "tx-off", originalId: "tx-off", productId: "com.app.pro", jws: "jws-off")

        await world.purchasesManager.handle(transactions: [transaction])
        XCTAssertEqual(world.assembly.servicesAssembly.miscAssembly.requestsStorage().fetchRequests().count, 1,
                       "the failed report must be queued for the offline replay")

        // "Next launch": a fresh assembly over the SAME UserDefaults with a
        // healthy network — the queued report must be delivered exactly once.
        let nextLaunch = SdkWorld(userDefaults: world.userDefaults)
        nextLaunch.network.stub("POST", "/v4/users/*/purchases", body: #"{"user_id":"\#(nextLaunch.uid)"}"#)
        nextLaunch.assembly.replayStoredRequests()

        let deadline = Date().addingTimeInterval(3)
        while nextLaunch.network.recordedRequests("POST", "/v4/users/*/purchases").isEmpty && Date() < deadline {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }

        // Delivered exactly once, and the queue is drained.
        try? await Task.sleep(nanoseconds: 200_000_000)
        let replayedRequests = nextLaunch.network.recordedRequests("POST", "/v4/users/*/purchases")
        XCTAssertEqual(replayedRequests.count, 1, "the queued report must be delivered exactly once")
        let replayed = try XCTUnwrap(replayedRequests.first)
        // The first session sent this request maxTransportRetries + 1 times
        // before giving up on the transport; the replay is the one after that.
        // A hardcoded "2" would have been the count only if the in-session
        // retries were pretended away.
        let sendsInTheFirstSession: Int = RequestProcessor.maxTransportRetries + 1
        XCTAssertEqual(replayed.value(forHTTPHeaderField: "Attempt"), "\(sendsInTheFirstSession + 1)",
                       "the replay continues the true attempt sequence")
        XCTAssertEqual(replayed.value(forHTTPHeaderField: "Trigger"), "HandleStoreKit2Transactions", "the original flow's trigger survives the queue")
        XCTAssertTrue(nextLaunch.assembly.servicesAssembly.miscAssembly.requestsStorage().fetchRequests().isEmpty, "the delivered request leaves the queue")
    }

    // MARK: - 4. identity switch cascades through the graph

    func testIdentitySwitchMovesTheUidAndInvalidatesUserScopedCaches() async throws {
        world.stubHappyUser()
        _ = try await world.userManager.obtainUser()
        let originalUid: String = world.uid

        // Warm a user-scoped cache.
        world.network.stub("GET", "/v4/products", body: #"{"object": "list", "data": [{"id": "pro", "apple_product_id": "com.app.pro"}]}"#)
        _ = try await world.productsManager.products()

        world.network.stub("GET", "/v4/identities/*", status: 404, body: #"{"error": {"code": "not_found", "message": "no identity", "type": "invalid_request"}}"#)
        world.network.stub("POST", "/v4/identities", body: #"{"object": "identity", "id": "ext-1", "user_id": "QON_linked_uid"}"#)
        world.network.stub("GET", "/v4/users/QON_linked_uid", body: #"{"id": "QON_linked_uid", "created_at": "2026-07-27T10:00:00Z", "environment": "prod"}"#)

        let user = try await world.userManager.identify("ext-1")

        XCTAssertEqual(user.id, "QON_linked_uid")
        XCTAssertEqual(world.uid, "QON_linked_uid")
        XCTAssertNotEqual(world.uid, originalUid)

        // The products cache belonged to the previous user — the next call refetches.
        _ = try await world.productsManager.products()
        XCTAssertEqual(world.network.recordedRequests("GET", "/v4/products").count, 2)
    }

    // MARK: - 5. logout returns to the original anonymous user

    func testLogoutRestoresTheOriginalUidForTheNextRequests() async throws {
        world.stubHappyUser()
        _ = try await world.userManager.obtainUser()
        let originalUid: String = world.uid

        world.network.stub("GET", "/v4/identities/*", status: 404, body: #"{"error": {"code": "not_found", "message": "no identity", "type": "invalid_request"}}"#)
        world.network.stub("POST", "/v4/identities", body: #"{"object": "identity", "id": "ext-1", "user_id": "QON_linked_uid"}"#)
        world.network.stub("GET", "/v4/users/QON_linked_uid", body: #"{"id": "QON_linked_uid", "created_at": "2026-07-27T10:00:00Z", "environment": "prod"}"#)
        _ = try await world.userManager.identify("ext-1")
        XCTAssertEqual(world.uid, "QON_linked_uid")

        await world.userManager.logout()

        XCTAssertEqual(world.uid, originalUid, "logout returns to the install's original anonymous user")

        // The next demand upserts exactly the original uid.
        world.network.stub("POST", "/v4/users", body: #"{"id": "\#(originalUid)", "created_at": "2026-07-27T10:00:00Z", "environment": "prod"}"#)
        let user = try await world.userManager.obtainUser()
        XCTAssertEqual(user.id, originalUid)
    }

    // MARK: - 6. properties flush strictly before remote config

    func testPendingPropertiesReachTheBackendBeforeTheRemoteConfig() async throws {
        world.stubHappyUser()
        world.network.stub("POST", "/v4/users/*/properties", body: #"{"object": "list", "saved_properties": [], "property_errors": []}"#)
        world.network.stub("GET", "/v3/remote-config", body: #"{"payload": {"k": "v"}, "source": {"uid": "s1", "name": "main", "type": "remote_configuration", "assignment_type": "auto", "context_key": null}}"#)

        world.userPropertiesManager.setUserProperty(key: .email, value: "a@b.com")
        _ = try await world.remoteConfigManager.loadRemoteConfig(contextKey: nil)

        let all = world.network.allRequests()
        let propertiesIndex = all.firstIndex { $0.httpMethod == "POST" && ($0.url?.path.hasSuffix("/properties") ?? false) }
        let configIndex = all.firstIndex { $0.httpMethod == "GET" && ($0.url?.path.hasSuffix("/remote-config") ?? false) }
        let propertiesAt = try XCTUnwrap(propertiesIndex, "the pending batch must be flushed for fresh segmentation")
        let configAt = try XCTUnwrap(configIndex)
        XCTAssertLessThan(propertiesAt, configAt, "segmentation data must reach the backend before the config is computed")
    }

    // MARK: - 7. the critical latch shared over the per-service processors

    func testACriticalErrorLatchesEveryService() async throws {
        world.stubHappyUser()
        world.network.stub("GET", "/v4/users/*/entitlements", status: 401, body: #"{"error": {"code": "unauthorized", "message": "revoked", "type": "auth"}}"#)
        world.network.stub("GET", "/v4/products", body: #"{"object": "list", "data": []}"#)

        _ = try? await world.entitlementsManager.entitlements()
        _ = try? await world.entitlementsManager.entitlements()

        XCTAssertEqual(world.network.recordedRequests("GET", "/v4/users/*/entitlements").count, 1, "the latched processor must not hammer the backend")

        // The processors stay per service, the latch does not: a 401 means the
        // project key itself is revoked, so every other service is dead too —
        // exactly what the single QNAPIClient of the ObjC SDK did.
        do {
            _ = try await world.productsManager.products()
            XCTFail("Expected the revoked key to stop the products service as well")
        } catch {
            // Products wraps the failure in its own type; the latched critical
            // error is the cause underneath.
            let underlying = (error as? QonversionError)?.error as? QonversionError
            XCTAssertEqual(underlying?.type, .critical)
        }
        XCTAssertTrue(world.network.recordedRequests("GET", "/v4/products").isEmpty, "a revoked key must stop every service before the network")
    }

    // MARK: - 7b. launch replay vs the unfinished-transaction sweep

    func testInvalidPurchaseAcknowledgementCannotConfirmTheOwnerOrFinishTheTransaction() async throws {
        let sdk = SdkWorld(userDefaults: TestDefaults.makeIsolated(), launchMode: .subscriptionManagement)
        sdk.stubHappyUser()
        let misc = sdk.assembly.servicesAssembly.miscAssembly
        let queue = misc.requestsStorage()
        let access = TransactionAccess(localStorage: misc.localStorage())
        let transaction = Qonversion.Transaction(id: "unconfirmed", productId: "paid", jws: "verified")
        sdk.network.stub("POST", "/v4/users/*/purchases", body: "<html>Proxy</html>")
        let reported = await sdk.purchasesManager.handle(transactions: [transaction])
        XCTAssertFalse(reported)
        let queued = try XCTUnwrap(queue.fetchRequests().first)

        sdk.assembly.replayStoredRequests()
        for _ in 0..<200 where queue.fetchRequests().first?.attempt == queued.attempt {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(queue.fetchRequests().first?.attempt, queued.attempt + 1)
        XCTAssertTrue(access.snapshot().queued.contains("unconfirmed"))
        XCTAssertFalse(misc.transactionReportsGate().wasReported("unconfirmed"))
        XCTAssertTrue(sdk.storeKit.finishedTransactions.isEmpty)

        sdk.network.stub("POST", "/v4/users/*/purchases", body: #"{"user_id":"\#(sdk.uid)"}"#)
        sdk.assembly.replayStoredRequests()
        for _ in 0..<200 where !queue.fetchRequests().isEmpty {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(queue.fetchRequests().isEmpty)
        XCTAssertEqual(access.owner(of: "unconfirmed"), sdk.uid)
        XCTAssertFalse(access.snapshot().queued.contains("unconfirmed"))
    }

    func testLegacyFraudStaysQueuedUntilTheCorrectUIDIsConfirmed() async throws {
        let sdk = SdkWorld(userDefaults: TestDefaults.makeIsolated(), launchMode: .subscriptionManagement)
        sdk.stubHappyUser()
        let misc = sdk.assembly.servicesAssembly.miscAssembly
        let queue = misc.requestsStorage()
        let path = "/v4/users/*/purchases"
        let tx = Qonversion.Transaction(id: "refused", productId: "paid", jws: "verified")
        sdk.storeKit.fetchUnfinishedResult = [tx]
        sdk.network.stub("POST", path, status: 422, body: #"{"error":{"code":"purchase_fraud","type":"logical","message":"pending"}}"#)
        await sdk.purchasesManager.processUnfinishedTransactions()
        XCTAssertEqual(queue.fetchRequests().compactMap(\.transactionId), ["refused"])
        let processor = sdk.assembly.servicesAssembly.requestProcessor()
        await processor.processStoredRequests()?.value
        XCTAssertEqual(queue.fetchRequests().first?.attempt, 2)
        XCTAssertFalse(misc.transactionReportsGate().wasReported("refused"))
        XCTAssertTrue(sdk.storeKit.finishedTransactions.isEmpty)
        let manager = try XCTUnwrap(sdk.purchasesManager as? PurchasesManager)
        XCTAssertTrue(manager.deferredPurchasesMulticast.clearBacklog().isEmpty)
        sdk.network.stub("POST", path, body: #"{"user_id":"\#(sdk.uid)"}"#)
        sdk.network.stub("GET", "/v4/users/*/entitlements", body: #"{"data":[]}"#)
        await processor.processStoredRequests()?.value
        await sdk.purchasesManager.processUnfinishedTransactions()
        XCTAssertTrue(queue.fetchRequests().isEmpty)
        XCTAssertEqual(sdk.storeKit.finishedTransactions.compactMap(\.id), ["refused"])
    }

    func testColdReportSkipsARejectionOrTransferDuringUserCreation() async {
        for rejected in [false, true] {
            let sdk = SdkWorld(userDefaults: TestDefaults.makeIsolated())
            let services = sdk.assembly.servicesAssembly
            let access = TransactionAccess(localStorage: services.miscAssembly.localStorage())
            let queue = services.miscAssembly.requestsStorage()
            let id = "tx-cold"
            queue.append(StoredRequest(url: "https://api/v4/users/\(sdk.uid)/purchases", method: "POST", body: Data("proof".utf8),
                                      dedupKey: "createPurchase-\(sdk.uid)-\(id)", transactionId: id, requiresUserCreation: true))
            sdk.network.stub("POST", "/v4/users", body: #"{"id":"\#(sdk.uid)","created_at":"2026-07-27T10:00:00Z","environment":"prod"}"#) { _ in
                if rejected {
                    access.reject(id)
                } else {
                    access.confirm(id, ownerId: "another-user")
                }
            }

            await services.requestProcessor().processStoredRequests()?.value

            XCTAssertEqual(sdk.network.recordedRequests("POST", "/v4/users").count, 1)
            XCTAssertTrue(sdk.network.recordedRequests("POST", "/v4/users/*/purchases").isEmpty)
            XCTAssertEqual(queue.fetchRequests().compactMap(\.transactionId), rejected ? [] : [id])
        }
    }

    /// The replay is still holding the HTTP response. A sweep must park its
    /// callback and return without waiting for the response that it blocks.
    private static func requireParkedSweep(_ manager: PurchasesManagerInterface) async throws {
        let parked = XCTestExpectation(description: "unfinished sweep returned while replay was in flight")
        let sweep = Task {
            await manager.processUnfinishedTransactions()
            parked.fulfill()
        }
        defer { sweep.cancel() }
        try await requireCheckpoint(parked)
    }

    func testTransientReplayHandsOffOnceToAnAlreadyWaitingStoreKitSweep() async {
        for (replayStatus, retryStatus) in [(200, 200), (503, 503)] {
            let sdk = SdkWorld(userDefaults: TestDefaults.makeIsolated(), launchMode: .subscriptionManagement)
            sdk.stubHappyUser()
            let network = sdk.network
            let route = "/v4/users/*/purchases"
            let tx = Qonversion.Transaction(id: "tx-held", originalId: "tx-held", productId: "paid", jws: "verified")
            sdk.storeKit.fetchUnfinishedResult = [tx]
            let queue = sdk.assembly.servicesAssembly.miscAssembly.requestsStorage()
            queue.append(StoredRequest(url: "https://api/v4/users/\(sdk.uid)/purchases", method: "POST", body: Data("proof".utf8),
                                      dedupKey: "createPurchase-\(sdk.uid)-tx-held", transactionId: "tx-held"))
            network.stub("GET", "/v4/users/*/entitlements", body: #"{"data":[]}"#)
            let manager = sdk.purchasesManager
            let outage = replayStatus == 200 ? URLError(.networkConnectionLost) : nil
            network.stub("POST", route, status: replayStatus, transportError: outage) { _ in
                network.stub("POST", route, status: retryStatus, body: #"{"user_id":"\#(sdk.uid)"}"#)
                // The checkpoint records a test failure on timeout. Return
                // the held response in either case to avoid a circular wait.
                try? await Self.requireParkedSweep(manager)
            }

            await sdk.assembly.servicesAssembly.requestProcessor().processStoredRequests()?.value

            XCTAssertEqual(network.recordedRequests("POST", route).count, replayStatus == 503 ? 1 : 2)
            XCTAssertEqual(sdk.storeKit.finishedTransactions.compactMap(\.id), retryStatus == 200 ? ["tx-held"] : [])
            XCTAssertEqual(queue.fetchRequests().compactMap(\.transactionId), retryStatus == 200 ? [] : ["tx-held"])
        }
    }

    func testAQueuedReportAndTheSameUnfinishedTransactionArePostedOnce() async throws {
        // What initialize() does: the offline replay and the unfinished sweep
        // start concurrently. Both hold the same purchase — the backend must
        // see exactly one POST for it.
        let subMgmt = SdkWorld(userDefaults: TestDefaults.makeIsolated(), launchMode: .subscriptionManagement)
        subMgmt.stubHappyUser()
        let barrier = AsyncStream<Void>.makeStream()
        subMgmt.network.stub("POST", "/v4/users/*/purchases", body: #"{"user_id":"\#(subMgmt.uid)"}"#) { _ in
            var events = barrier.stream.makeAsyncIterator()
            _ = await events.next()
        }
        subMgmt.network.stub("GET", "/v4/users/*/entitlements", body: #"{"object": "list", "data": []}"#)
        let transaction = Qonversion.Transaction(id: "tx-dup", originalId: "tx-dup", productId: "com.app.pro", jws: "signed-jws")
        subMgmt.storeKit.fetchUnfinishedResult = [transaction]
        subMgmt.assembly.servicesAssembly.miscAssembly.requestsStorage().append(StoredRequest(
            url: "https://api2.qonversion.io/v4/users/" + subMgmt.uid + "/purchases",
            method: "POST",
            body: Data(#"{"store_data": {"transaction_id": "tx-dup"}}"#.utf8),
            dedupKey: "createPurchase-" + subMgmt.uid + "-tx-dup",
            transactionId: "tx-dup"
        ))

        let replay = subMgmt.assembly.replayStoredRequests()
        defer { barrier.continuation.finish() }
        for _ in 0..<200 where subMgmt.network.recordedRequests("POST", "/v4/users/*/purchases").isEmpty {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        _ = try XCTUnwrap(subMgmt.network.recordedRequests("POST", "/v4/users/*/purchases").first)
        try await Self.requireParkedSweep(subMgmt.purchasesManager)
        XCTAssertTrue(subMgmt.storeKit.finishedTransactions.isEmpty)
        barrier.continuation.finish()
        try await requireReplayCompletion(replay)
        let storage = subMgmt.assembly.servicesAssembly.miscAssembly.requestsStorage()
        XCTAssertTrue(storage.fetchRequests().isEmpty)
        XCTAssertEqual(subMgmt.storeKit.finishedTransactions.compactMap(\.id), ["tx-dup"])
        let access = TransactionAccess(localStorage: subMgmt.assembly.servicesAssembly.miscAssembly.localStorage())
        XCTAssertEqual(access.owner(of: "tx-dup"), subMgmt.uid)
        let manager = try XCTUnwrap(subMgmt.purchasesManager as? PurchasesManager)
        XCTAssertEqual(manager.deferredPurchasesMulticast.clearBacklog().map(\.value.transaction.id), ["tx-dup"])
        XCTAssertEqual(subMgmt.network.recordedRequests("POST", "/v4/users/*/purchases").count, 1,
                       "the replay and the sweep must not both report the same transaction")
    }

    func testRelaunchRedeliversOnlyUnreadDeferredPurchases() async throws {
        let defaults = world.userDefaults

        func launch() -> SdkWorld {
            let sdk = SdkWorld(userDefaults: defaults, launchMode: .analytics)
            sdk.stubHappyUser()
            sdk.network.stub("POST", "/v4/users/*/purchases", body: #"{"user_id":"\#(sdk.uid)"}"#)
            sdk.network.stub("GET", "/v4/users/*/entitlements", body: #"{"object":"list","data":[]}"#)
            return sdk
        }

        func sweep(_ sdk: SdkWorld, _ ids: [String]) async {
            sdk.storeKit.fetchUnfinishedResult = ids.map {
                Qonversion.Transaction(id: $0, productId: "paid", jws: "verified")
            }
            await sdk.purchasesManager.processUnfinishedTransactions()
            XCTAssertTrue(sdk.storeKit.finishedTransactions.isEmpty)
        }

        func read(_ stream: AsyncStream<Qonversion.DeferredPurchase>, through marker: String? = nil) async throws -> [String] {
            let done = XCTestExpectation(description: "read through \(marker ?? "the first purchase")")
            let reader = Task {
                var ids: [String] = []
                for await purchase in stream {
                    if let id = purchase.transaction.id { ids.append(id) }
                    if marker == nil || purchase.transaction.id == marker { break }
                }
                done.fulfill()
                return ids
            }
            defer { reader.cancel() }
            try await requireCheckpoint(done)
            return await reader.value
        }

        // The first stream takes the backlog and a live value but never iterates.
        do {
            let first = launch()
            await sweep(first, ["waiting"])
            let parked = first.purchasesManager.deferredPurchases()
            await sweep(first, ["waiting", "live"])
            withExtendedLifetime(parked) {}
        }

        // A fresh marker makes a missing or unexpected replay observable without
        // waiting for an empty stream. Read just one event before exiting again.
        do {
            let second = launch()
            let parked = second.purchasesManager.deferredPurchases()
            let active = second.purchasesManager.deferredPurchases()
            await sweep(second, ["waiting", "live", "marker"])
            let ids = try await read(active)
            XCTAssertEqual(ids, ["waiting"])
            withExtendedLifetime(parked) {}
        }

        let third = launch()
        let stream = third.purchasesManager.deferredPurchases()
        await sweep(third, ["waiting", "live", "marker", "end"])
        let ids = try await read(stream, through: "end")
        XCTAssertEqual(ids, ["live", "marker", "end"])
    }

    // MARK: - 9. restore owner switch cascades through the graph (A6 cluster #7)

    func testExistingStreamsRefreshBufferedApprovalsAndSkipOldAccessAfterIdentify() async throws {
        let sdk = SdkWorld(userDefaults: TestDefaults.makeIsolated(), launchMode: .subscriptionManagement)
        sdk.stubHappyUser()
        _ = try await sdk.userManager.obtainUser()
        let purchases = sdk.purchasesManager.deferredPurchases()
        let updates = sdk.purchasesManager.entitlementsUpdates()
        let manager = try XCTUnwrap(sdk.purchasesManager as? PurchasesManager)
        let registered = XCTestExpectation(description: "wrapped subscriber registered before the first payment")
        let early = awaitingStream {
            let stream = manager.deferredPurchases()
            registered.fulfill()
            return stream
        }
        try await requireCheckpoint(registered)

        let oldAccess = "/v4/users/" + sdk.uid + "/entitlements"
        sdk.network.stub("POST", "/v4/users/*/purchases", body: #"{"user_id":"\#(sdk.uid)"}"#)
        sdk.network.stub("GET", oldAccess, body: #"{"object":"list","data":[{"id":"previous","is_active":true}]}"#)
        sdk.storeKit.fetchUnfinishedResult = [Qonversion.Transaction(id: "first", productId: "paid", jws: "verified")]
        await sdk.purchasesManager.processUnfinishedTransactions()
        XCTAssertEqual(sdk.network.recordedRequests("GET", oldAccess).count, 1)
        XCTAssertEqual(sdk.storeKit.finishedTransactions.map(\.id), ["first"])

        sdk.network.stub("GET", "/v4/identities/*", status: 404, body: #"{"error":{"code":"not_found"}}"#)
        sdk.network.stub("POST", "/v4/identities", body: #"{"id":"ext","user_id":"QON_account_b"}"#)
        sdk.network.stub("GET", "/v4/users/QON_account_b", body: #"{"id":"QON_account_b","created_at":"2026-07-27T10:00:00Z","environment":"prod"}"#)
        sdk.network.stub("GET", "/v4/users/QON_account_b/entitlements", body: #"{"object":"list","data":[{"id":"current","is_active":true}]}"#)
        _ = try await sdk.userManager.identify("ext")
        XCTAssertEqual(sdk.uid, "QON_account_b")
        sdk.network.stub("POST", "/v4/users/*/purchases", body: #"{"user_id":"QON_account_b"}"#)
        sdk.storeKit.fetchUnfinishedResult = [Qonversion.Transaction(id: "second", productId: "next", jws: "verified")]
        await sdk.purchasesManager.processUnfinishedTransactions()

        let checked = XCTestExpectation(description: "both subscriptions continue after identify")
        let consumer = Task {
            for stream in [purchases, early] {
                var iterator = stream.makeAsyncIterator()
                for expected in ["first", "second"] {
                    let approval = await iterator.next()
                    XCTAssertEqual(approval?.transaction.id, expected)
                    XCTAssertEqual(approval?.entitlements.keys.sorted(), ["current"])
                }
            }
            var iterator = updates.makeAsyncIterator()
            let snapshot = await iterator.next()
            XCTAssertEqual(snapshot?.keys.sorted(), ["current"])
            checked.fulfill()
        }
        defer { consumer.cancel() }
        try await requireCheckpoint(checked)
        XCTAssertEqual(sdk.network.recordedRequests("POST", "/v4/users/*/purchases").count, 2)
        XCTAssertEqual(sdk.storeKit.finishedTransactions.map(\.id), ["first", "second"])
    }

    func testRestoreRejectsForeignUIDAndSubsequentRequestsUseOriginalUID() async throws {
        world.stubHappyUser()
        _ = try await world.userManager.obtainUser()
        let originalUid: String = world.uid

        // Warm a user-scoped cache under the original (anonymous) uid.
        world.network.stub("GET", "/v4/users/" + originalUid + "/entitlements", body: #"{"object": "list", "data": [{"id": "old_premium", "is_active": true}]}"#)
        let before = try await world.entitlementsManager.entitlements()
        XCTAssertEqual(before.keys.sorted(), ["old_premium"])

        world.storeKit.restoreResult = [Qonversion.Transaction(id: "tx-owner", originalId: "tx-owner", productId: "com.app.pro", jws: "jws-owner")]
        world.network.stub("POST", "/v4/users/*/purchases", body: #"{"object": "purchase", "user_id": "QON_owner"}"#)
        do {
            _ = try await world.purchasesManager.restore()
            XCTFail("Foreign UID must not confirm restore")
        } catch let error as QonversionError {
            XCTAssertEqual(error.type, .restoreFailed)
        }
        XCTAssertEqual(world.uid, originalUid)
        let userInfo = try await world.userManager.userInfo()
        XCTAssertEqual(userInfo.id, originalUid)
        XCTAssertTrue(world.network.recordedRequests("GET", "/v4/users/QON_owner").isEmpty)
        XCTAssertEqual(world.assembly.servicesAssembly.miscAssembly.requestsStorage().fetchRequests().first?.purchaseUserId, originalUid)
    }

    func testRestoreResendsUnderOriginalUIDAfterListenerReportedSameTransaction() async throws {
        world.stubHappyUser()
        world.network.stub("POST", "/v4/users/*/purchases", body: #"{"object": "purchase", "user_id": "\#(world.uid)"}"#)
        world.network.stub("GET", "/v4/users/QON_owner", body: #"{"id": "QON_owner", "created_at": "2026-07-27T10:00:00Z", "environment": "prod"}"#)
        world.network.stub("GET", "/v4/users/*/entitlements", body: #"{"object": "list", "data": []}"#)
        guard let concreteManager = world.purchasesManager as? PurchasesManager else {
            return XCTFail("Unexpected manager type")
        }
        let transaction = Qonversion.Transaction(id: "tx-shared", originalId: "tx-shared", productId: "com.app.pro", jws: "jws-shared")
        let originalUid: String = world.uid

        // The automatic path (StoreKit updates listener) sees it first.
        concreteManager.transactionUpdated(transaction)
        let listenerDeadline = Date().addingTimeInterval(3)
        while world.network.recordedRequests("POST", "/v4/users/*/purchases").isEmpty && Date() < listenerDeadline {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(world.uid, originalUid, "the automatic path alone must not switch the uid")

        // The host explicitly restores the same purchase afterwards.
        world.storeKit.restoreResult = [transaction]
        _ = try await world.purchasesManager.restore()

        XCTAssertEqual(world.network.recordedRequests("POST", "/v4/users/*/purchases").count, 2,
                       "the host-initiated restore must reach the backend even though the listener already reported this transaction")
        XCTAssertEqual(world.uid, originalUid)
    }

    // MARK: - 8. intro eligibility over the real facade and manager

    func testTheEligibilityCallLoadsTheCatalogAndAnswersForEveryRequestedId() async throws {
        // Scope, honestly: StoreKit.Product cannot be constructed outside a
        // real StoreKit session, so no id can resolve past .unknown here. The
        // resolution itself is pinned in ProductsManagerTests (over the
        // injectable check seam) and in the StoreKitTest layer over an
        // SKTestSession. What IS reachable here is that the real manager loads
        // the real backend catalog once and answers for every requested id,
        // including one that is not in the catalog at all.
        world.stubHappyUser()
        world.network.stub("GET", "/v4/products", body: #"{"object": "list", "data": [{"id": "pro", "apple_product_id": "com.app.pro"}]}"#)

        let result = try await world.productsManager.checkTrialIntroEligibility(productIds: ["pro", "missing"])

        XCTAssertEqual(world.network.recordedRequests("GET", "/v4/products").count, 1)
        XCTAssertEqual(Set(result.keys), ["pro", "missing"], "an id the catalog does not know may not be dropped from the answer")
        XCTAssertNil(result["never_requested"])
    }
}

// MARK: - StoreKit access across users and launches

extension IntegrationTests {

    private func loadLifetimeCatalog() async throws {
        world.network.stub("GET", "/v4/products", body: #"{"object":"list","data":[{"id":"lifetime","apple_product_id":"com.example.lifetime"}]}"#)
        world.network.stub("GET", "/v4/entitlements", body: #"{"object":"list","data":[{"id":"premium","product_ids":["lifetime"]}]}"#)
        _ = try await world.productsManager.products()
        await world.productsManager.loadProductPermissions()
    }

    private func identifySecondAccount() async throws {
        world.network.stub("GET", "/v4/identities/*", status: 404, body: #"{"error":{"code":"not_found"}}"#)
        world.network.stub("POST", "/v4/identities", body: #"{"id":"ext","user_id":"QON_account_b"}"#)
        world.network.stub("GET", "/v4/users/QON_account_b", body: #"{"id":"QON_account_b","created_at":"2026-07-27T10:00:00Z","environment":"prod"}"#)
        let user = try await world.userManager.identify("ext")
        XCTAssertEqual(user.id, "QON_account_b")
    }

    func testPreviousUserReplayResolvesOfflineAccessOnlyForTheReturningAccount() async throws {
        world.stubHappyUser()
        let original = world.uid
        let accepted = Qonversion.Transaction(id: "paid-A", productId: "com.example.lifetime", purchaseDate: Date(), jws: "verified")
        let rejected = Qonversion.Transaction(id: "refused-A", productId: "com.example.lifetime", purchaseDate: Date(), jws: "verified")
        let route = "/v4/users/*/purchases"
        world.network.stub("POST", route, status: 503)
        let sent = await world.purchasesManager.handle(transactions: [accepted, rejected])
        XCTAssertFalse(sent)
        try await identifySecondAccount()

        let relaunched = SdkWorld(userDefaults: world.userDefaults)
        let network = relaunched.network
        network.stub("POST", route, body: #"{"user_id":"\#(original)"}"#) { _ in
            network.stub("POST", route, status: 422, body: #"{"error":{"code":"conflicting_purchase_found","type":"logical"}}"#)
        }
        try await replayPurchases(in: relaunched)

        let misc = relaunched.assembly.servicesAssembly.miscAssembly
        let journal = TransactionAccess(localStorage: misc.localStorage()).snapshot()
        XCTAssertEqual(journal.owners["paid-A"], original)
        XCTAssertEqual(journal.owners["refused-A"], original)
        XCTAssertTrue(journal.queued.isEmpty)
        XCTAssertTrue(journal.denials.contains("refused-A"))
        XCTAssertFalse(journal.allows(accepted, userId: relaunched.uid))
        XCTAssertFalse(journal.allows(rejected, userId: relaunched.uid))
        XCTAssertFalse(misc.transactionReportsGate().wasReported("paid-A"))
        XCTAssertTrue(relaunched.storeKit.finishedTransactions.isEmpty)
        let manager = try XCTUnwrap(relaunched.purchasesManager as? PurchasesManager)
        XCTAssertTrue(manager.deferredPurchasesMulticast.clearBacklog().isEmpty)

        await relaunched.userManager.logout()
        XCTAssertEqual(relaunched.uid, original)
        world = SdkWorld(userDefaults: relaunched.userDefaults)
        try await loadLifetimeCatalog()
        let refused = await world.entitlementsManager.localFallbackEntitlements(for: [rejected])
        XCTAssertNil(refused["premium"])
        let granted = await world.entitlementsManager.localFallbackEntitlements(for: [accepted])
        XCTAssertTrue(granted["premium"]?.active == true)
    }

    func testAccountChangeWhileReplayIsInFlightPersistsTheOriginalVerdictWithoutPublishing() async throws {
        world.stubHappyUser()
        let original = world.uid
        let tx = Qonversion.Transaction(id: "pending-A", productId: "com.example.lifetime", purchaseDate: Date(), jws: "verified")
        let route = "/v4/users/*/purchases"
        world.network.stub("POST", route, status: 503)
        let sent = await world.purchasesManager.handle(transactions: [tx])
        XCTAssertFalse(sent)

        let misc = world.assembly.servicesAssembly.miscAssembly
        let queue = misc.requestsStorage()
        let gate = misc.transactionReportsGate()
        let barrier = AsyncStream<Void>.makeStream()
        defer { barrier.continuation.finish() }
        world.network.stub("POST", route, body: #"{"user_id":"\#(original)"}"#) { _ in
            var events = barrier.stream.makeAsyncIterator()
            _ = await events.next()
        }
        let replay = world.assembly.replayStoredRequests()
        for _ in 0..<200 where world.network.recordedRequests("POST", route).count < 2 {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(world.network.recordedRequests("POST", route).count, 2)
        world.storeKit.fetchUnfinishedResult = [tx]
        try await Self.requireParkedSweep(world.purchasesManager)
        try await identifySecondAccount()
        barrier.continuation.finish()
        try await requireReplayCompletion(replay)

        XCTAssertTrue(queue.fetchRequests().isEmpty)
        let journal = TransactionAccess(localStorage: misc.localStorage()).snapshot()
        XCTAssertFalse(journal.queued.contains("pending-A"))
        XCTAssertTrue(journal.allows(tx, userId: original))
        XCTAssertFalse(journal.allows(tx, userId: world.uid))
        XCTAssertFalse(gate.wasReported("pending-A"))
        XCTAssertTrue(world.storeKit.finishedTransactions.isEmpty)
        let manager = try XCTUnwrap(world.purchasesManager as? PurchasesManager)
        XCTAssertTrue(manager.deferredPurchasesMulticast.clearBacklog().isEmpty)
    }

    func testRestoreConflictDoesNotRevokeTheOriginalBuyersOfflineAccess() async throws {
        try await checkForeignRestoreRefusal(code: "conflicting_purchase_found", retry: false)
    }

    func testRestoreFraudRemainsRetriableWithoutRevokingTheOriginalBuyersOfflineAccess() async throws {
        try await checkForeignRestoreRefusal(code: "purchase_fraud", retry: true)
    }

    private func checkForeignRestoreRefusal(code: String, retry: Bool) async throws {
        world.stubHappyUser()
        let buyer = world.uid
        let tx = Qonversion.Transaction(id: "paid-A", productId: "com.example.lifetime", purchaseDate: Date(), jws: "verified")
        world.network.stub("POST", "/v4/users/\(buyer)/purchases", body: #"{"user_id":"\#(buyer)"}"#)
        let accepted = await world.purchasesManager.handle(transactions: [tx])
        XCTAssertTrue(accepted)
        let misc = world.assembly.servicesAssembly.miscAssembly
        let access = TransactionAccess(localStorage: misc.localStorage())
        XCTAssertTrue(access.snapshot().isConfirmed("paid-A", userId: buyer))

        try await identifySecondAccount()
        let route = "/v4/users/\(world.uid)/purchases"
        world.network.stub("POST", route, status: 422, body: #"{"error":{"code":"\#(code)","type":"logical","message":"Refused"}}"#)
        world.network.stub("GET", "/v4/users/*/entitlements", body: #"{"data":[]}"#)
        world.storeKit.restoreResult = [tx]
        let result = try await world.purchasesManager.restoreWithResult()
        XCTAssertEqual(world.network.recordedRequests("POST", route).first?.value(forHTTPHeaderField: "Trigger"), "Restore")
        XCTAssertEqual(result.failures.first?.error.apiCode, code)
        XCTAssertNil(result.entitlements["premium"])
        XCTAssertFalse(access.snapshot().allows(tx, userId: world.uid))
        XCTAssertEqual(misc.requestsStorage().fetchRequests().filter { $0.transactionId == "paid-A" }.count, retry ? 1 : 0)
        XCTAssertFalse(misc.transactionReportsGate().wasReported("paid-A"))
        XCTAssertTrue(world.storeKit.finishedTransactions.isEmpty)

        await world.userManager.logout()
        XCTAssertEqual(world.uid, buyer)
        try await loadLifetimeCatalog()
        world.network.stub("GET", "/v4/users/*/entitlements", status: 503)
        world.storeKit.currentEntitlementsResult = [tx]
        let offline = try await world.entitlementsManager.resolvedEntitlements()
        XCTAssertEqual(offline.source, .localCalculation)
        XCTAssertEqual(offline.entitlements["premium"]?.active, true)
    }

    func testRefusedRestoreCannotReinstateALocalGrant() async throws {
        world.stubHappyUser()
        try await loadLifetimeCatalog()
        world.network.stub("POST", "/v4/users/*/purchases", status: 422, body: #"{"error":{"code":"conflicting_purchase_found","type":"logical","message":"Refused"}}"#)
        world.network.stub("GET", "/v4/users/*/entitlements", status: 503)
        let tx = Qonversion.Transaction(id: "refused", productId: "com.example.lifetime", purchaseDate: Date(), jws: "verified")
        world.storeKit.restoreResult = [tx]
        world.storeKit.currentEntitlementsResult = [tx]
        let previous = try await world.entitlementsManager.entitlements()
        XCTAssertEqual(previous["premium"]?.active, true)

        let grants = try await world.purchasesManager.restore()
        XCTAssertEqual(world.network.recordedRequests("POST", "/v4/users/*/purchases").count, 1)
        XCTAssertNil(grants["premium"])

        let relaunched = SdkWorld(userDefaults: world.userDefaults)
        relaunched.network.stub("GET", "/v4/users/*/entitlements", status: 503)
        relaunched.storeKit.currentEntitlementsResult = [tx]
        let next = await relaunched.entitlementsManager.localFallbackEntitlements(for: [tx])
        XCTAssertNil(next["premium"])
    }

    func testOfflineCheckAfterIdentifyExcludesPurchasesOwnedByPreviousAccountAndUnknownPurchases() async throws {
        world.stubHappyUser()
        let tx = Qonversion.Transaction(id: "owned-by-A", productId: "com.example.lifetime", purchaseDate: Date(), jws: "verified")
        world.storeKit.restoreResult = [tx]
        world.network.stub("POST", "/v4/users/*/purchases", body: #"{"user_id":"\#(world.uid)"}"#)
        world.network.stub("GET", "/v4/users/*/entitlements", body: #"{"object":"list","data":[{"id":"premium","is_active":true}]}"#)
        let first = try await world.purchasesManager.restore()
        XCTAssertEqual(first["premium"]?.active, true)
        try await identifySecondAccount()
        try await loadLifetimeCatalog()
        world.network.stub("GET", "/v4/users/*/entitlements", status: 503)
        world.storeKit.currentEntitlementsResult = [tx]
        let second = try await world.entitlementsManager.resolvedEntitlements()
        XCTAssertEqual(second.source, .localCalculation)
        XCTAssertNil(second.entitlements["premium"])

        let unknown = Qonversion.Transaction(id: "unknown", productId: tx.productId, purchaseDate: Date(), jws: "verified")
        let unassigned = await world.entitlementsManager.localFallbackEntitlements(for: [unknown])
        XCTAssertNil(unassigned["premium"])
    }

    func testForeignRestoreFallbackDoesNotGrantUnownedSecondProduct() async throws {
        world.stubHappyUser()
        let catalog = #"{"object":"list","data":[{"id":"one","apple_product_id":"store.one"},{"id":"two","apple_product_id":"store.two"}]}"#
        world.network.stub("GET", "/v4/products", body: catalog)
        world.network.stub("GET", "/v4/entitlements", body: #"{"object":"list","data":[{"id":"one","product_ids":["one"]},{"id":"two","product_ids":["two"]}]}"#)
        let first = Qonversion.Transaction(id: "t1", productId: "store.one", purchaseDate: Date(timeIntervalSince1970: 2), jws: "one")
        let second = Qonversion.Transaction(id: "t2", productId: "store.two", purchaseDate: Date(timeIntervalSince1970: 1), jws: "two")
        world.storeKit.restoreResult = [first, second]
        world.storeKit.currentEntitlementsResult = [first, second]
        _ = try await world.productsManager.products()
        await world.productsManager.loadProductPermissions()
        let network = world.network
        let post = "/v4/users/*/purchases"
        let outgoing = world.uid
        network.stub("POST", post, body: #"{"user_id":"QON_owner"}"#) { _ in
            network.stub("POST", post, body: #"{"user_id":"\#(outgoing)"}"#)
        }
        network.stub("GET", "/v4/users/*/entitlements", body: #"{"data":[{"id":"two","is_active":true}]}"#)
        let restored = try await world.purchasesManager.restoreWithResult()
        XCTAssertEqual(world.uid, outgoing)
        XCTAssertEqual(world.network.recordedRequests("POST", post).count, 2)
        XCTAssertEqual(restored.failures.map(\.transactionId), ["t1"])
        XCTAssertEqual(Set(restored.entitlements.keys), ["two"])
        XCTAssertTrue(network.recordedRequests("GET", "/v4/users/QON_owner/entitlements").isEmpty)
    }
}

// Simulate a UserDefaults implementation that returns normally but keeps the
// previous journal. All other storage and serialization use the real SDK.
private final class DroppedJournalDefaults: UserDefaults, @unchecked Sendable {
    override func set(_ value: Any?, forKey key: String) {
        if value is Data, key == TransactionAccess.storageKey || key == "qonversion.keys.rejectedTransactions" { return }
        super.set(value, forKey: key)
    }
}

extension IntegrationTests {
    func testSweepRequiresReadableConfirmationBeforeFinishAndRetriesWhenStorageRecovers() async throws {
        let suite = "journal." + UUID().uuidString
        let store = try XCTUnwrap(DroppedJournalDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        let tx = Qonversion.Transaction(id: "paid", productId: "com.example.lifetime", purchaseDate: Date(), jws: "verified")
        for (index, defaults) in [store, try XCTUnwrap(UserDefaults(suiteName: suite))].enumerated() {
            world = SdkWorld(userDefaults: defaults, launchMode: .subscriptionManagement)
            world.stubHappyUser()
            world.network.stub("POST", "/v4/users/*/purchases", body: #"{"user_id":"\#(world.uid)"}"#)
            world.network.stub("GET", "/v4/users/*/entitlements", body: #"{"object":"list","data":[]}"#)
            world.storeKit.fetchUnfinishedResult = [tx]
            await world.purchasesManager.processUnfinishedTransactions()
            let journal = TransactionAccess(localStorage: world.assembly.servicesAssembly.miscAssembly.localStorage())
            XCTAssertEqual(world.network.recordedRequests("POST", "/v4/users/*/purchases").count, 1)
            XCTAssertEqual(journal.snapshot().isConfirmed("paid", userId: world.uid), index == 1)
            XCTAssertEqual(world.storeKit.finishedTransactions.count, index)
        }
    }

    func testFailedSwitchWriteCannotGrantUnknownPurchasesToTheReplacementAccount() async throws {
        let suite = "journal." + UUID().uuidString
        let store = try XCTUnwrap(DroppedJournalDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        world = SdkWorld(userDefaults: store)
        world.stubHappyUser()
        _ = try await world.userManager.obtainUser()
        try await identifySecondAccount()
        try await loadLifetimeCatalog()
        let tx = Qonversion.Transaction(id: "unknown", productId: "com.example.lifetime", purchaseDate: Date(), jws: "verified")
        let current = await world.entitlementsManager.localFallbackEntitlements(for: [tx])
        XCTAssertNil(current["premium"])
        let next = SdkWorld(userDefaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        XCTAssertEqual(next.uid, "QON_account_b")
        let relaunched = await next.entitlementsManager.localFallbackEntitlements(for: [tx])
        XCTAssertNil(relaunched["premium"])
    }

    func testFailedRefusalWritesCannotRestoreOfflineAccessOnRelaunch() async throws {
        let suite = "journal." + UUID().uuidString
        let store = try XCTUnwrap(DroppedJournalDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        world = SdkWorld(userDefaults: store)
        world.stubHappyUser()
        try await loadLifetimeCatalog()
        world.network.stub("POST", "/v4/users/*/purchases", status: 422, body: #"{"error":{"code":"conflicting_purchase_found","type":"logical","message":"Refused"}}"#)
        let tx = Qonversion.Transaction(id: "refused", productId: "com.example.lifetime", purchaseDate: Date(), jws: "verified")
        world.storeKit.restoreResult = [tx]
        _ = try? await world.purchasesManager.restore()
        XCTAssertEqual(world.network.recordedRequests("POST", "/v4/users/*/purchases").count, 1)
        let next = SdkWorld(userDefaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        let relaunched = await next.entitlementsManager.localFallbackEntitlements(for: [tx])
        XCTAssertNil(relaunched["premium"])
        let journal = TransactionAccess(localStorage: next.assembly.servicesAssembly.miscAssembly.localStorage())
        XCTAssertTrue(journal.snapshot().denials.contains("refused"))
        XCTAssertTrue(journal.confirm("refused", ownerId: next.uid))
        XCTAssertTrue(journal.snapshot().allows(tx, userId: next.uid))
        XCTAssertNil(store.data(forKey: TransactionAccess.restrictionsKey))
    }
}
