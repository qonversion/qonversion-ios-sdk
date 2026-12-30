import StoreKit
import XCTest
@testable import Qonversion

final class LegacyPurchaseReplayTests: XCTestCase {
    private let defaults = TestDefaults.makeIsolated("legacy-replay")
    private let archiveKey = "com.qonversion.keys.requests.stored.purchases"
    private let path = "/v4/users/buyer/purchases"

    private func archive(_ ids: [String], uid: String = "buyer", mixed: Bool = false) throws -> Data {
        var requests: [String: NSURLRequest] = [:]
        for id in ids {
            var request = URLRequest(url: try XCTUnwrap(URL(string: "https://old.invalid/v1/user/purchase")))
            request.httpMethod = "POST"
            request.setValue("Bearer project", forHTTPHeaderField: "Authorization")
            request.httpBody = try JSONSerialization.data(withJSONObject: [
                "access_token": "project", "debug_mode": false, "q_uid": uid, "client_uid": uid,
                "purchase": ["transaction_id": id, "original_transaction_id": id, "product": "coins"]
            ])
            requests[id] = request as NSURLRequest
        }
        let payload: Any = mixed ? Array(requests.values) as Any : requests
        let inner = try NSKeyedArchiver.archivedData(withRootObject: payload, requiringSecureCoding: false)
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

    private func seedSharedArchive() throws -> StubNetworkProvider {
        defaults.set("identified", forKey: LegacyDefaults.userIdKey)
        defaults.set("buyer", forKey: "com.qonversion.keys.originalUserID")
        defaults.set(try archive(["shared"], uid: "identified", mixed: true), forKey: "storedRequests")
        defaults.set(try archive(["shared"]), forKey: archiveKey)
        let network = StubNetworkProvider()
        network.stub("POST", "/v4/users", body: #"{"id":"identified","created_at":"2026-07-27T10:00:00Z","environment":"prod"}"#)
        network.stub("POST", path, body: #"{"user_id":"buyer"}"#)
        network.stub("POST", "/v4/users/identified/purchases", body: #"{"user_id":"identified"}"#)
        network.stub("GET", "/v4/users/identified/entitlements", body: #"{"object":"list","data":[]}"#)
        return network
    }

    func testSingleOwnerSurvivesIdentifyAndRelaunchBeforeVerifiedHistoryArrives() async throws {
        let network = try seedSharedArchive()
        defaults.set(try archive(["keyed"], uid: "identified"), forKey: archiveKey)
        network.stub("GET", "/v4/identities/*", status: 404, body: #"{"error":{"code":"not_found"}}"#)
        network.stub("POST", "/v4/identities", body: #"{"id":"ext","user_id":"third"}"#)
        network.stub("GET", "/v4/users/third", body: #"{"id":"third","created_at":"2026-07-27T10:00:00Z","environment":"prod"}"#)
        let store = MockStoreKit2Wrapper()
        let first = launch(store: store, network: network)
        try await requireReplayCompletion(first.replayStoredRequests())
        XCTAssertTrue(network.recordedRequests("POST", "/v4/users/*/purchases").isEmpty)
        _ = try await first.userManager().identify("ext")
        XCTAssertEqual(first.servicesAssembly.miscAssembly.internalConfig.userId, "third")

        store.fetchAllResult = ["shared", "keyed"].map(verifiedPurchase)
        for _ in 0..<2 {
            let next = launch(store: store, network: network)
            try await requireReplayCompletion(next.replayStoredRequests())
            XCTAssertEqual(next.servicesAssembly.miscAssembly.internalConfig.userId, "third")
        }
        let reports = network.recordedRequests("POST", "/v4/users/identified/purchases")
        let receipts: [String] = try reports.map {
            let body = try JSONSerialization.jsonObject(with: XCTUnwrap($0.httpBody)) as? [String: Any]
            return try XCTUnwrap((body?["store_data"] as? [String: Any])?["receipt"] as? String)
        }
        XCTAssertEqual(receipts.sorted(), ["verified-keyed", "verified-shared"])
        XCTAssertEqual(network.recordedRequests("POST", "/v4/users/*/purchases").count, 2)
    }

    func testSavedSingleOwnerDoesNotMaskASecondArchiveAvailableOnRelaunch() async throws {
        let network = try seedSharedArchive()
        let keyed = try XCTUnwrap(defaults.data(forKey: archiveKey))
        defaults.removeObject(forKey: archiveKey)
        let store = MockStoreKit2Wrapper()
        try await requireReplayCompletion(launch(store: store, network: network).replayStoredRequests())
        defaults.set(keyed, forKey: archiveKey)
        store.fetchAllResult = [verifiedPurchase("shared")]
        let next = launch(store: store, network: network)
        try await requireReplayCompletion(next.replayStoredRequests())
        XCTAssertEqual(network.recordedRequests("POST", "/v4/users/identified/purchases").count, 1)
        XCTAssertEqual(try receipts(network), ["verified-shared"])
        XCTAssertNil(TransactionAccess(localStorage: next.servicesAssembly.miscAssembly.localStorage()).owner(of: "shared"))
    }

    func testDualArchiveRemembersBothUIDsWhenHistoryArrivesAfterAccountChange() async throws {
        let network = try seedSharedArchive()
        let store = MockStoreKit2Wrapper()
        await launch(store: store, network: network).replayStoredRequests()?.value
        defaults.set("third", forKey: UserServiceStorageKeys.userIdKey.rawValue)
        store.fetchAllResult = [verifiedPurchase("shared")]
        let next = launch(store: store, network: network)
        await next.replayStoredRequests()?.value
        XCTAssertEqual(next.servicesAssembly.miscAssembly.internalConfig.userId, "third")
        store.fetchUnfinishedResult = store.fetchAllResult
        await next.purchasesManager().processUnfinishedTransactions()
        let later = launch(store: store, network: network)
        await later.replayStoredRequests()?.value
        await later.purchasesManager().processUnfinishedTransactions()
        let handed = await later.purchasesManager().handle(transactions: store.fetchAllResult)
        XCTAssertFalse(handed)
        XCTAssertTrue(network.recordedRequests("POST", "/v4/users/third/purchases").isEmpty)
        XCTAssertEqual(network.recordedRequests("POST", "/v4/users/identified/purchases").count, 1)
        XCTAssertEqual(try receipts(network), ["verified-shared"])
        XCTAssertNil(TransactionAccess(localStorage: next.servicesAssembly.miscAssembly.localStorage()).owner(of: "shared"))
    }

    func testDualArchiveRestoreRequiredBlocksSubsequentSweepOnlyForThatUID() async throws {
        let network = try seedSharedArchive()
        network.stub("POST", "/v4/users/identified/purchases", status: 422,
                     body: #"{"error":{"code":"restore_required","type":"logical","message":"Explicit restore required"}}"#)
        let store = MockStoreKit2Wrapper()
        store.fetchAllResult = [verifiedPurchase("shared")]
        store.fetchUnfinishedResult = store.fetchAllResult
        let assembly = launch(store: store, network: network)
        await assembly.replayStoredRequests()?.value
        let state = TransactionAccess(localStorage: assembly.servicesAssembly.miscAssembly.localStorage()).snapshot()
        XCTAssertTrue(state.blocksReport("shared", userId: "identified"))
        XCTAssertFalse(state.excludes("shared", userId: "buyer"))
        await assembly.purchasesManager().processUnfinishedTransactions()
        XCTAssertEqual(network.recordedRequests("POST", "/v4/users/identified/purchases").count, 1)
        XCTAssertEqual(try receipts(network), ["verified-shared"])
    }

    func testDualArchiveAfterTerminalLiveFailure() async throws {
        try await checkEarlySweep(status: 422, code: "conflicting_purchase_found")
    }

    func testDualArchiveAndUnfinishedSweepShareOneActiveReport() async throws {
        let network = try seedSharedArchive()
        let store = MockStoreKit2Wrapper()
        store.fetchAllResult = [verifiedPurchase("shared")]
        store.fetchUnfinishedResult = store.fetchAllResult
        let assembly = launch(store: store, network: network)
        await assembly.replayStoredRequests()?.value
        await assembly.purchasesManager().processUnfinishedTransactions()
        XCTAssertEqual(network.recordedRequests("POST", "/v4/users/identified/purchases").count, 1)
        XCTAssertEqual(try receipts(network), ["verified-shared"])
    }

    func testPendingIdentityKeepsMirrorContextAndBothOwnersBeforeTheSweep() async throws {
        final class RefusingDestination: UserDefaults, @unchecked Sendable {
            override func set(_ value: Any?, forKey key: String) {
                if key != LegacyDefaults.userIdKey { super.set(value, forKey: key) }
            }
        }
        let name = "pending-legacy-" + UUID().uuidString
        let destination = try XCTUnwrap(RefusingDestination(suiteName: name))
        defer { destination.removePersistentDomain(forName: name) }
        let source = TestDefaults.makeIsolated()
        let network = try seedSharedArchive()
        source.set("identified", forKey: LegacyDefaults.userIdKey)
        source.set("buyer", forKey: "com.qonversion.keys.originalUserID")
        let options = LegacyArchivedPurchaseOptions(quantity: 1, contextKeys: ["screen"], screenUid: "pending")
        let archiver = NSKeyedArchiver(requiringSecureCoding: false)
        archiver.setClassName("QONPurchaseOptions", for: LegacyArchivedPurchaseOptions.self)
        archiver.encode(["coins": options], forKey: NSKeyedArchiveRootObjectKey)
        archiver.finishEncoding()
        for suite in [source, defaults] {
            suite.set(archiver.encodedData, forKey: "com.qonversion.keys.purchases.options")
        }
        let assembly = QonversionAssembly(apiKey: "project", userDefaults: destination, standard: source, mirror: defaults)
        let store = ParkedHistory()
        store.allowFinish = true
        assembly.servicesAssembly.storeKitWrapperOverride = store
        assembly.servicesAssembly.networkProviderOverride = network
        assembly.registerUserChangeObservers()
        let replay = assembly.replayStoredRequests()
        defer { store.history.open() }
        try await store.history.requireArrivals()
        await assembly.purchasesManager().processUnfinishedTransactions()
        store.history.open()
        try await requireReplayCompletion(replay)
        let reports = network.recordedRequests("POST", "/v4/users/identified/purchases")
        XCTAssertEqual(reports.count, 1)
        XCTAssertEqual(try receipts(network), ["verified-shared"])
        let body = try XCTUnwrap(reports.first?.httpBody)
        XCTAssertTrue(String(decoding: body, as: UTF8.self).contains("pending"))
        XCTAssertNil(source.data(forKey: "com.qonversion.keys.purchases.options"))
        XCTAssertNil(defaults.data(forKey: "com.qonversion.keys.purchases.options"))
    }

    func testDualArchiveWhenUnfinishedSweepBeatsHistory() async throws {
        try await checkEarlySweep(status: 200)
    }

    func testDualArchiveAfterRetryableLiveFailure() async throws {
        try await checkEarlySweep(status: 503)
    }

    func testDualArchiveAfterRestoreRequiredForActiveUID() async throws {
        try await checkEarlySweep(status: 422)
    }

    private func checkEarlySweep(status: Int, code: String = "restore_required") async throws {
        let network = try seedSharedArchive()
        let body = status == 422
            ? #"{"error":{"code":"\#(code)","type":"logical","message":"Explicit restore required"}}"#
            : #"{"user_id":"identified"}"#
        network.stub("POST", "/v4/users/identified/purchases", status: status, body: body)
        let store = ParkedHistory()
        store.allowFinish = true
        let assembly = launch(store: store, network: network)
        let replay = assembly.replayStoredRequests()
        defer { store.history.open() }
        try await store.history.requireArrivals()
        await assembly.purchasesManager().processUnfinishedTransactions()
        store.history.open()
        try await requireReplayCompletion(replay)
        XCTAssertEqual(network.recordedRequests("POST", "/v4/users/identified/purchases").count, 1)
        XCTAssertEqual(try receipts(network), ["verified-shared"])
    }

    func testDualArchiveReportsOriginalMixedAndActiveKeyedPaymentsOnce() async throws {
        try await checkDualArchiveReplay(mixedOwner: "buyer", keyedOwner: "identified", retry: false)
    }

    func testDualArchiveRetriesOnlyFailedOriginalKeyedPaymentAfterActiveMixedSuccess() async throws {
        try await checkDualArchiveReplay(mixedOwner: "identified", keyedOwner: "buyer", retry: true)
    }

    private func checkDualArchiveReplay(mixedOwner: String, keyedOwner: String, retry: Bool) async throws {
        defaults.set("identified", forKey: LegacyDefaults.userIdKey)
        defaults.set("buyer", forKey: "com.qonversion.keys.originalUserID")
        defaults.set(try archive(["shared"], uid: mixedOwner, mixed: true), forKey: "storedRequests")
        defaults.set(try archive(["shared"], uid: keyedOwner), forKey: archiveKey)
        let store = MockStoreKit2Wrapper()
        store.fetchAllResult = [verifiedPurchase("shared")]
        let active = "/v4/users/identified/purchases"
        let network = StubNetworkProvider()
        network.stub("POST", active, body: #"{"user_id":"identified"}"#)
        network.stub("POST", path, status: retry ? 503 : 200, body: #"{"user_id":"buyer"}"#)

        func replay() async throws -> MiscAssembly {
            let assembly = launch(store: store, network: network)
            try await requireReplayCompletion(assembly.replayStoredRequests())
            let misc = assembly.servicesAssembly.miscAssembly
            XCTAssertEqual(misc.internalConfig.userId, "identified")
            XCTAssertNil(TransactionAccess(localStorage: misc.localStorage()).owner(of: "shared"))
            return misc
        }

        if retry {
            network.stub("POST", "/v4/users", status: 503)
            let pending = try await replay()
            XCTAssertEqual(pending.requestsStorage().fetchRequests().compactMap(\.purchaseUserId).sorted(), ["buyer", "identified"])
            XCTAssertTrue(network.recordedRequests("POST", "/v4/users/*/purchases").isEmpty)
            XCTAssertNil(TransactionAccess(localStorage: pending.localStorage()).owner(of: "shared"))
            XCTAssertNil(pending.transactionReportsGate().legacyOwner(of: verifiedPurchase("shared")))
        }

        network.stub("POST", "/v4/users", body: #"{"id":"identified","created_at":"2026-07-27T10:00:00Z","environment":"prod"}"#)
        let first = try await replay()
        XCTAssertEqual(network.recordedRequests("POST", active).count, 1)
        XCTAssertEqual(try receipts(network), ["verified-shared"])
        XCTAssertEqual(first.requestsStorage().fetchRequests().compactMap(\.purchaseUserId), retry ? ["buyer"] : [])
        if retry {
            network.stub("POST", path, body: #"{"user_id":"buyer"}"#)
            let recovered = try await replay()
            XCTAssertTrue(recovered.requestsStorage().fetchRequests().isEmpty)
            XCTAssertEqual(try receipts(network), ["verified-shared", "verified-shared"])
        }
        let relaunched = try await replay()
        XCTAssertTrue(relaunched.requestsStorage().fetchRequests().isEmpty)
        XCTAssertEqual(network.recordedRequests("POST", active).count, 1)
        let reports = network.recordedRequests("POST", "/v4/users/*/purchases")
        XCTAssertEqual(reports.count, retry ? 3 : 2)
        for report in reports {
            XCTAssertEqual(report.value(forHTTPHeaderField: "Trigger"), RequestTrigger.handleStoreKit2Transactions.rawValue)
            let body = try JSONSerialization.jsonObject(with: XCTUnwrap(report.httpBody)) as? [String: Any]
            let data = body?["store_data"] as? [String: Any]
            XCTAssertEqual(data?["transaction_id"] as? String, "shared")
            XCTAssertEqual(data?["receipt"] as? String, "verified-shared")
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

    func testOlderQueuedPaymentProtectsOriginalOwnerBeforeAndAfterReplay() async throws {
        for status in [200, 503, 422] {
            let storage = TestDefaults.makeIsolated()
            storage.set("identified", forKey: LegacyDefaults.userIdKey)
            storage.set("buyer", forKey: "com.qonversion.keys.originalUserID")
            storage.set(try archive(["shared"]), forKey: archiveKey)
            let store = ParkedHistory()
            let response = CacheTestGate()
            defer { response.open(); store.history.open() }
            let network = StubNetworkProvider()
            let active = "/v4/users/identified/purchases"
            network.stub("POST", "/v4/users", body: #"{"id":"identified","created_at":"2026-07-27T10:00:00Z","environment":"prod"}"#)
            let body = status == 422
                ? #"{"error":{"code":"restore_required","type":"logical","message":"Explicit restore required"}}"#
                : #"{"user_id":"buyer"}"#
            network.stub("POST", path, status: status, body: body) { _ in await response.wait() }
            network.stub("POST", active, body: #"{"user_id":"identified"}"#)
            let assembly = QonversionAssembly(apiKey: "project", userDefaults: storage, launchMode: .analytics)
            assembly.servicesAssembly.storeKitWrapperOverride = store
            assembly.servicesAssembly.networkProviderOverride = network
            let misc = assembly.servicesAssembly.miscAssembly
            let queue = misc.requestsStorage()
            queue.append(StoredRequest(url: "https://api.invalid" + path, method: "POST",
                                       body: Data(#"{"store_data":{"transaction_id":"shared","receipt":"queued"}}"#.utf8),
                                       dedupKey: "createPurchase-buyer-shared"))
            let replay = assembly.replayStoredRequests()
            try await response.requireArrivals()
            await assembly.purchasesManager().processUnfinishedTransactions()
            response.open()
            try await requireReplayCompletion(replay)
            await assembly.purchasesManager().processUnfinishedTransactions()
            XCTAssertTrue(network.recordedRequests("POST", active).isEmpty, "status \(status)")
            XCTAssertEqual(network.recordedRequests("POST", path).count, 1)
            XCTAssertEqual(queue.fetchRequests().compactMap(\.purchaseUserId), status == 503 ? ["buyer"] : [])
            let state = TransactionAccess(localStorage: misc.localStorage()).snapshot()
            XCTAssertTrue(state.excludes("shared", userId: "identified"))
            XCTAssertEqual(state.blocksReport("shared", userId: "buyer"), status == 422)
        }
    }

    func testOlderQueuedPaymentCannotReplayForOriginalUserEvenWhenHistoryArrivesLater() async throws {
        defaults.set("identified", forKey: LegacyDefaults.userIdKey)
        defaults.set("buyer", forKey: "com.qonversion.keys.originalUserID")
        defaults.set(try archive(["shared", "delayed", "other"]), forKey: archiveKey)
        let store = MockStoreKit2Wrapper()
        store.fetchAllResult = [verifiedPurchase("shared")]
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
        let journal = TransactionAccess(localStorage: first.servicesAssembly.miscAssembly.localStorage())
        XCTAssertEqual(journal.owner(of: "shared"), "identified")
        XCTAssertEqual(journal.owner(of: "delayed"), "identified")
        // Simulate losing the archive transfer marker after the old Swift
        // queue was acknowledged. The recorded owner must still protect it.
        let marker = "qonversion.keys.legacyPurchaseReports.7.project.buyer"
        XCTAssertEqual(defaults.stringArray(forKey: marker), ["delayed", "shared"])
        defaults.removeObject(forKey: marker)
        store.fetchAllResult = ["shared", "delayed", "other"].map(verifiedPurchase)
        await launch(store: store, network: network).replayStoredRequests()?.value
        XCTAssertEqual(network.recordedRequests("POST", activePath).count, 3)
        XCTAssertEqual(try receipts(network), ["verified-other"])
    }

    func testOlderPaymentQueuedWhileHistoryIsParkedKeepsItsOwnEndpoint() async throws {
        defaults.set("identified", forKey: LegacyDefaults.userIdKey)
        defaults.set("buyer", forKey: "com.qonversion.keys.originalUserID")
        defaults.set(try archive(["shared", "new"]), forKey: archiveKey)
        let store = ParkedHistory()
        let network = StubNetworkProvider()
        let active = "/v4/users/identified/purchases"
        network.stub("POST", active, body: #"{"user_id":"identified"}"#)
        network.stub("POST", path, body: #"{"user_id":"buyer"}"#)
        network.stub("POST", "/v4/users", body: #"{"id":"buyer","created_at":"2026-07-27T10:00:00Z","environment":"prod"}"#)
        let assembly = launch(store: store, network: network)
        let queue = assembly.servicesAssembly.miscAssembly.requestsStorage()
        let replay = assembly.replayStoredRequests()
        defer { store.history.open() }
        try await store.history.requireArrivals()
        let legacy = StoredRequest(url: "https://api.invalid" + active, method: "POST", body: nil,
                                   dedupKey: "createPurchase-identified-shared")
        queue.append(legacy)
        store.history.open()
        try await requireReplayCompletion(replay)
        XCTAssertEqual(try receipts(network), ["verified-new"])
        XCTAssertEqual(queue.fetchRequests(), [legacy])
        await launch(store: store, network: network).replayStoredRequests()?.value
        XCTAssertEqual(network.recordedRequests("POST", active).count, 1)
        XCTAssertEqual(try receipts(network), ["verified-new"])
        XCTAssertTrue(queue.fetchRequests().isEmpty)
    }

    func testOriginalArchiveKeepsOwnershipAcrossUnfinishedSweep() async throws {
        try await checkOverlappingSweep(status: 200)
    }

    func testOriginalArchiveKeepsOwnershipAcrossUnfinishedSweepAndRetryableFailure() async throws {
        try await checkOverlappingSweep(status: 503)
    }

    func testOriginalArchiveProtectsOnlyExactProofWhenUserCreationFails() async throws {
        defaults.set("identified", forKey: LegacyDefaults.userIdKey)
        defaults.set("buyer", forKey: "com.qonversion.keys.originalUserID")
        defaults.set(try archive(["shared"]), forKey: archiveKey)
        let store = ParkedHistory()
        let network = StubNetworkProvider()
        network.stub("POST", "/v4/users", status: 503)
        let assembly = launch(store: store, network: network)
        let misc = assembly.servicesAssembly.miscAssembly
        let replay = assembly.replayStoredRequests()
        defer { store.history.open() }
        try await store.history.requireArrivals()
        let gate = misc.transactionReportsGate()
        XCTAssertEqual(gate.legacyOwner(of: verifiedPurchase("shared")), "buyer")
        XCTAssertNil(gate.legacyOwner(of: verifiedPurchase("other")))
        XCTAssertNil(gate.legacyOwner(of: .init(id: "shared", originalId: "other", productId: "coins", jws: "verified")))
        XCTAssertNil(gate.legacyOwner(of: .init(id: "shared", originalId: "shared", productId: "other", jws: "verified")))
        XCTAssertNil(gate.legacyOwner(of: .init(id: "shared", originalId: "shared", productId: "coins", jws: "")))
        await assembly.purchasesManager().processUnfinishedTransactions()
        XCTAssertTrue(misc.requestsStorage().fetchRequests().compactMap(\.purchaseUserId).isEmpty)
        store.history.open()
        try await requireReplayCompletion(replay)
        XCTAssertEqual(misc.requestsStorage().fetchRequests().compactMap(\.purchaseUserId), ["buyer"])
    }

    private func checkOverlappingSweep(status: Int) async throws {
        defaults.set("identified", forKey: LegacyDefaults.userIdKey)
        defaults.set("buyer", forKey: "com.qonversion.keys.originalUserID")
        defaults.set(try archive(["shared"]), forKey: archiveKey)
        let store = ParkedHistory()
        let response = CacheTestGate()
        let network = StubNetworkProvider()
        let active = "/v4/users/identified/purchases"
        network.stub("POST", "/v4/users", body: #"{"id":"identified","created_at":"2026-07-27T10:00:00Z","environment":"prod"}"#)
        network.stub("POST", path, status: status, body: #"{"user_id":"buyer"}"#) { _ in await response.wait() }
        network.stub("POST", active, body: #"{"user_id":"identified"}"#)
        network.stub("GET", "/v4/users/identified/entitlements", body: #"{"object":"list","data":[]}"#)
        let assembly = launch(store: store, network: network)
        let misc = assembly.servicesAssembly.miscAssembly
        let replay = assembly.replayStoredRequests()
        defer { store.history.open(); response.open() }
        try await store.history.requireArrivals()
        await assembly.purchasesManager().processUnfinishedTransactions()
        let handed = await assembly.purchasesManager().handle(transactions: [verifiedPurchase("shared")])
        XCTAssertFalse(handed)
        XCTAssertTrue(network.recordedRequests("POST", active).isEmpty)
        store.history.open()
        try await response.requireArrivals()
        await assembly.purchasesManager().processUnfinishedTransactions()
        response.open()
        try await requireReplayCompletion(replay)
        XCTAssertEqual(misc.requestsStorage().fetchRequests().compactMap(\.purchaseUserId), status == 503 ? ["buyer"] : [])
        XCTAssertEqual(TransactionAccess(localStorage: misc.localStorage()).owner(of: "shared"), "buyer")
        network.stub("POST", path, body: #"{"user_id":"buyer"}"#)
        await launch(store: store, network: network).replayStoredRequests()?.value
        XCTAssertTrue(network.recordedRequests("POST", active).isEmpty)
        XCTAssertEqual(try receipts(network), Array(repeating: "verified-shared", count: status == 503 ? 2 : 1))
        XCTAssertTrue(misc.requestsStorage().fetchRequests().isEmpty)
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
    var allowFinish = false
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
    func finish(_ transaction: Qonversion.Transaction) async { if !allowFinish { XCTFail("HTTP replay must not finish purchases") } }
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
