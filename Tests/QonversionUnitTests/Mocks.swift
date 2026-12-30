//
//  Mocks.swift
//  QonversionUnitTests
//
//  Shared mocks for all unit tests. One mock per SDK interface.
//  Keep this the single place where interface conformances live —
//  test files must not redeclare mocks.
//

import Foundation
import StoreKit
import XCTest
@testable import Qonversion

enum MockError: Error, Equatable {
    case noStub
    case typeMismatch
    case stubbed
}

// MARK: - Async checkpoints

func requireCheckpoint(_ expectation: XCTestExpectation, file: StaticString = #filePath, line: UInt = #line) async throws {
    let result = await XCTWaiter.fulfillment(of: [expectation], timeout: 3)
    guard result == .completed else {
        XCTFail("Missed checkpoint: \(expectation.expectationDescription)", file: file, line: line)
        throw CheckpointError.missed
    }
}

/// A queue row can disappear before its StoreKit callback finishes.
func requireReplayCompletion(_ task: Task<Void, Never>?, file: StaticString = #filePath, line: UInt = #line) async throws {
    let replay = try XCTUnwrap(task, "Expected a replay task", file: file, line: line)
    let completed = XCTestExpectation(description: "legacy staging and replay callbacks finished")
    Task {
        await replay.value
        completed.fulfill()
    }
    do {
        try await requireCheckpoint(completed, file: file, line: line)
    } catch {
        replay.cancel()
        throw error
    }
}

private enum CheckpointError: Error {
    case missed
}

/// All callers share one release. Bound both sides so a failed checkpoint
/// cannot strand a child task when the test exits.
actor TestGate {
    nonisolated let entered: XCTestExpectation
    private let released: XCTestExpectation
    private var waiting: Task<Void, Never>?

    init(_ name: String = #function) {
        entered = XCTestExpectation(description: "Entered \(name)")
        released = XCTestExpectation(description: "Released \(name)")
    }

    func wait() async {
        if let waiting {
            return await waiting.value
        }
        entered.fulfill()
        let task = Task {
            let result = await XCTWaiter.fulfillment(of: [released], timeout: 8)
            XCTAssertEqual(result, .completed, released.expectationDescription)
        }
        waiting = task
        await task.value
    }

    func open() {
        released.fulfill()
    }
}

// MARK: - Test UserDefaults

enum TestDefaults {
    /// Creates an isolated, pre-cleaned UserDefaults suite for a test.
    static func makeIsolated(_ name: String = #function) -> UserDefaults {
        let suiteName = "io.qonversion.tests." + name + "." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return defaults
    }
}

extension JSONEncoder {
    /// The strategy the SDK actually installs, mirroring `MiscAssembly.encoder()`.
    static var qonversionTest: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601

        return encoder
    }
}

// MARK: - Test file container

enum TestFileDirectory {
    /// Stands in for the SDK's persist directory, per test, so nothing lands in
    /// the real application-support container.
    static func makeIsolated(_ name: String = #function) -> URL {
        let url: URL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("io.qonversion.tests")
            .appendingPathComponent(name + "." + UUID().uuidString)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)

        return url
    }

    static func remove(_ url: URL?) {
        guard let url else { return }

        try? FileManager.default.removeItem(at: url)
    }
}

// MARK: - NetworkLayer

final class MockRequestProcessor: RequestProcessorInterface {

    /// Stubbed results returned in order. Put decoded values of the expected
    /// response type here; an Error entry is thrown when its turn comes, which
    /// lets a test fail one request of a sequence and answer the next.
    var results: [Any] = []
    var error: Error?
    var onProcess: (() async -> Void)?
    private(set) var processedRequests: [Request] = []
    private(set) var processedTriggers: [RequestTrigger?] = []

    func process<T>(request: Request, responseType: T.Type, trigger: RequestTrigger?) async throws -> T where T: Decodable {
        processedRequests.append(request)
        processedTriggers.append(trigger)
        await onProcess?()
        if let error { throw error }
        guard !results.isEmpty else { throw MockError.noStub }
        let next = results.removeFirst()
        if let stubbedError = next as? Error { throw stubbedError }
        guard let typed = next as? T else { throw MockError.typeMismatch }
        return typed
    }

    private(set) var pendingPurchases: [Request] = []

    func enqueueRestore(_ request: Request) -> Bool {
        pendingPurchases.append(request)
        return true
    }

    func enqueueForUserCreation(_ request: Request, trigger: RequestTrigger, legacyReportOnly: Bool) {
        pendingPurchases.append(request)
    }

    private(set) var processStoredRequestsCallsCount = 0
    @discardableResult
    func processStoredRequests() -> Task<Void, Never>? {
        processStoredRequestsCallsCount += 1
        return nil
    }
}

final class MockNetworkProvider: NetworkProviderInterface {

    var responseData: Data = Data()
    var response: URLResponse = HTTPURLResponse(url: URL(string: "https://api.qonversion.io")!, statusCode: 200, httpVersion: nil, headerFields: nil)!
    var error: Error?
    var onSend: (() async -> Void)?
    private let providerStateLock = NSLock()
    private var _sentRequests: [URLRequest] = []
    var sentRequests: [URLRequest] {
        providerStateLock.lock()
        defer { providerStateLock.unlock() }
        return _sentRequests
    }

    private func record(_ request: URLRequest) {
        providerStateLock.lock()
        defer { providerStateLock.unlock() }
        _sentRequests.append(request)
    }

    /// Errors handed out one per send, before `error`: lets a test make the
    /// transport fail and then recover.
    var errorSequence: [Error?] = []

    func send(request: URLRequest) async throws -> (Data, URLResponse) {
        record(request)
        await onSend?()

        providerStateLock.lock()
        var scripted: Error?? = Error??.none
        if !errorSequence.isEmpty {
            scripted = Error??.some(errorSequence.removeFirst())
        }
        providerStateLock.unlock()

        if let scriptedOutcome: Error? = scripted {
            if let scriptedError: Error = scriptedOutcome { throw scriptedError }

            return (responseData, response)
        }

        if let error { throw error }
        return (responseData, response)
    }
}

final class MockIntegrationsInfoCollector: IntegrationsInfoCollectorInterface {

    var adjustUserIdResult: String?
    var appsFlyerUserIdResult: String?
    var facebookAnonymousIdResult: String?

    func adjustUserId(completion: @escaping @Sendable (String?) -> Void) {
        completion(adjustUserIdResult)
    }

    func appsFlyerUserId() -> String? { appsFlyerUserIdResult }

    func facebookAnonymousId() -> String? { facebookAnonymousIdResult }
}


final class MockUserPropertiesManager: UserPropertiesManagerInterface {

    var userPropertiesResult: Qonversion.UserProperties?
    var error: Error?
    private let callsLock = NSLock()
    private var forceFlags: [Bool] = []
    var sendPropertiesCallsCount: Int { callsLock.withLock { forceFlags.count } }
    var sendPropertiesForceFlags: [Bool] { callsLock.withLock { forceFlags } }
    var onSendProperties: (() async -> Void)?

    func userProperties() async throws -> Qonversion.UserProperties {
        if let error { throw error }
        guard let userPropertiesResult else { throw MockError.noStub }
        return userPropertiesResult
    }

    private var propertyWrites: [String: String] = [:]
    var writtenProperties: [String: String] { callsLock.withLock { propertyWrites } }

    func setUserProperty(key: Qonversion.UserPropertyKey, value: String) {
        callsLock.withLock { propertyWrites[key.rawValue] = value }
    }

    func setCustomUserProperty(key: String, value: String) { }

    func sendProperties(force: Bool) async throws {
        callsLock.withLock { forceFlags.append(force) }
        await onSendProperties?()
        if let error { throw error }
    }

    func clearDelayedProperties() { }

    func collectAppleSearchAdsAttribution() { }

    private(set) var collectIntegrationsDataCallsCount = 0

    func collectIntegrationsData() {
        collectIntegrationsDataCallsCount += 1
    }
}

final class MockHeadersBuilder: HeadersBuilderInterface {

    private(set) var callsCount = 0

    func addHeaders(to request: inout URLRequest) {
        callsCount += 1
        request.setValue("test", forHTTPHeaderField: "X-Test-Header")
    }
}

final class MockNetworkErrorHandler: NetworkErrorHandlerInterface {

    var errorToReturn: QonversionError?
    private(set) var callsCount = 0

    func extractError(from response: URLResponse, body: Data) -> QonversionError? {
        callsCount += 1
        return errorToReturn
    }
}

final class MockResponseDecoder: ResponseDecoderInterface {

    /// When set, returned instead of real decoding (must match T).
    var stub: Any?
    var error: Error?
    private let realDecoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return decoder
    }()

    func decode<T>(_ type: T.Type, from data: Data) throws -> T where T: Decodable {
        if let error { throw error }
        if let stub {
            guard let typed = stub as? T else { throw MockError.typeMismatch }
            return typed
        }
        return try realDecoder.decode(type, from: data)
    }
}

final class MockRateLimiter: RateLimiterInterface {

    var errorToReturn: QonversionError?
    private(set) var validatedRequests: [Request] = []

    func validateRateLimit(for request: Request) -> QonversionError? {
        validatedRequests.append(request)
        return errorToReturn
    }
}

final class MockRequestsStorage: RequestsStorageInterface {

    private let lock = NSLock()
    private var requests: [StoredRequest] = []
    private var generation = 0

    var storedRequests: [StoredRequest] { lock.withLock { requests } }
    var cleanGeneration: Int { lock.withLock { generation } }
    var cleanCallsCount: Int { cleanGeneration }

    func append(_ request: StoredRequest, ifGenerationIs generation: Int) {
        lock.withLock {
            guard request.isPurchaseReport || self.generation == generation else { return }
            if let dedupKey = request.dedupKey, requests.contains(where: { $0.dedupKey == dedupKey }) {
                return
            }
            requests.append(request)
        }
    }

    func remove(_ request: StoredRequest) {
        lock.withLock {
            if let index = requests.firstIndex(of: request) {
                requests.remove(at: index)
            }
        }
    }

    func replace(_ request: StoredRequest, with replacement: StoredRequest, ifGenerationIs generation: Int) {
        lock.withLock {
            guard request.isPurchaseReport || self.generation == generation,
                  let index = requests.firstIndex(of: request) else { return }

            requests[index] = replacement
        }
    }

    func removeAll(ifGenerationIs generation: Int, where shouldRemove: @Sendable (StoredRequest) -> Bool) {
        lock.withLock {
            guard self.generation == generation else { return }

            requests.removeAll(where: shouldRemove)
        }
    }

    func fetchRequests() -> [StoredRequest] {
        return storedRequests
    }

    func clean() {
        lock.withLock {
            generation += 1
            requests.removeAll { !$0.isPurchaseReport }
        }
    }
}

// MARK: - Storage

/// In-memory LocalStorageInterface. Typed set/object mirror the real
/// LocalStorage (JSON round-trip). Prefer the REAL LocalStorage over
/// TestDefaults.makeIsolated() when the storage behavior itself matters.
final class MockLocalStorage: LocalStorageInterface {

    private let lock = NSLock()
    private var values: [String: Any] = [:]
    var storage: [String: Any] { lock.withLock { values } }
    var setError: Error?
    var objectError: Error?
    var onDoubleRead: ((String) -> Void)?

    private let jsonEncoder = JSONEncoder()
    private let jsonDecoder = JSONDecoder()

    func object<T>(forKey key: String, dataType: T.Type) throws -> T? where T: Decodable {
        if let objectError { throw objectError }
        guard let data = storage[key] as? Data else { return nil }
        return try jsonDecoder.decode(dataType, from: data)
    }

    func set(_ value: Encodable?, forKey key: String) throws {
        if let setError { throw setError }
        let data = try value.map { try jsonEncoder.encode($0) }
        store(data, forKey: key)
    }

    private func store(_ value: Any?, forKey key: String) {
        lock.withLock { values[key] = value }
    }

    func removeObject(forKey key: String) { store(nil, forKey: key) }
    func string(forKey key: String) -> String? { storage[key] as? String }
    func array(forKey key: String) -> [Any]? { storage[key] as? [Any] }
    func dictionary(forKey key: String) -> [String: Any]? { storage[key] as? [String: Any] }
    func set(rawData: Data, forKey key: String) { store(rawData, forKey: key) }
    func data(forKey key: String) -> Data? { storage[key] as? Data }
    func integer(forKey key: String) -> Int { storage[key] as? Int ?? 0 }
    func float(forKey key: String) -> Float { storage[key] as? Float ?? 0 }
    func double(forKey key: String) -> Double {
        let value = storage[key] as? Double ?? 0
        onDoubleRead?(key)
        return value
    }
    func bool(forKey key: String) -> Bool { storage[key] as? Bool ?? false }
    func url(forKey key: String) -> URL? { storage[key] as? URL }
    func set(string: String, forKey key: String) { store(string, forKey: key) }
    func set(integer: Int, forKey key: String) { store(integer, forKey: key) }
    func set(float: Float, forKey key: String) { store(float, forKey: key) }
    func set(double: Double, forKey key: String) { store(double, forKey: key) }
    func set(bool: Bool, forKey key: String) { store(bool, forKey: key) }
}

// MARK: - StoreKit

final class MockStoreKitFacade: StoreKitFacadeInterface {

    var productsResult: [StoreProductWrapper] = []
    var productsError: Error?
    private var _requestedProductIds: [[String]] = []
    var requestedProductIds: [[String]] { facadeStateLock.withLock { _requestedProductIds } }

    var currentEntitlementsResult: [Qonversion.Transaction] = []
    var restoreResult: [Qonversion.Transaction] = []
    var restoreError: Error?
    var historyHadUnverifiedTransactions = false
    var historicalDataResult: [Qonversion.Transaction] = []
    var historicalDataError: Error?
    var unverifiedTransactionsCount: Int = 0
    var onHistoricalData: (() async -> Void)?
    private var _historicalDataCallsCount = 0
    var historicalDataCallsCount: Int {
        facadeStateLock.lock()
        defer { facadeStateLock.unlock() }
        return _historicalDataCallsCount
    }
    var unfinishedTransactionsResult: [Qonversion.Transaction] = []
    private(set) var unfinishedTransactionsCallsCount = 0
    var purchaseResult: Qonversion.Transaction?
    var purchaseError: Error?
    private var _purchasedStoreIds: [String] = []
    var purchasedStoreIds: [String] { facadeStateLock.withLock { _purchasedStoreIds } }
    private var _purchasedOptions: [Qonversion.PurchaseOptions] = []
    var purchasedOptions: [Qonversion.PurchaseOptions] { facadeStateLock.withLock { _purchasedOptions } }
    private let facadeStateLock = NSLock()
    private var _finishedTransactions: [Qonversion.Transaction] = []
    var finishedTransactions: [Qonversion.Transaction] {
        facadeStateLock.lock()
        defer { facadeStateLock.unlock() }
        return _finishedTransactions
    }
    private(set) var startObservingCallsCount = 0
    private(set) var stopObservingCallsCount = 0

    var onPurchase: (() async -> Void)?

    func purchase(storeId: String, options: Qonversion.PurchaseOptions) async throws -> Qonversion.Transaction {
        facadeStateLock.withLock {
            _purchasedStoreIds.append(storeId)
            _purchasedOptions.append(options)
        }
        await onPurchase?()
        if let purchaseError { throw purchaseError }
        guard let purchaseResult else { throw MockError.noStub }
        return purchaseResult
    }

    func products(for ids: [String]) async throws -> [StoreProductWrapper] {
        facadeStateLock.withLock { _requestedProductIds.append(ids) }
        if let productsError { throw productsError }
        return productsResult
    }

    var introOfferEligibilityResults: [String: Bool] = [:]
    private var _eligibilityRequestedStoreIds: [String] = []
    /// Recorded under the lock: the SDK asks about the products concurrently.
    var eligibilityRequestedStoreIds: [String] {
        facadeStateLock.lock()
        defer { facadeStateLock.unlock() }
        return _eligibilityRequestedStoreIds
    }

    func isEligibleForIntroOffer(storeId: String) async -> Bool? {
        facadeStateLock.lock()
        _eligibilityRequestedStoreIds.append(storeId)
        facadeStateLock.unlock()

        return introOfferEligibilityResults[storeId]
    }

    func currentEntitlements() async -> [Qonversion.Transaction] { currentEntitlementsResult }

    var revokedTransactionsResult: [Qonversion.Transaction] = []
    private(set) var revokedTransactionsCallsCount = 0

    func revokedTransactions() async -> [Qonversion.Transaction] {
        facadeStateLock.lock()
        revokedTransactionsCallsCount += 1
        facadeStateLock.unlock()

        return revokedTransactionsResult
    }

    var gracePeriodExpirationsResult: [String: Date] = [:]
    private(set) var gracePeriodRequestedStoreIds: [[String]] = []

    func gracePeriodExpirations(for storeIds: [String]) async -> [String: Date] {
        facadeStateLock.lock()
        gracePeriodRequestedStoreIds.append(storeIds)
        facadeStateLock.unlock()

        return gracePeriodExpirationsResult.filter { storeIds.contains($0.key) }
    }

    private var _storefrontContinuation: AsyncStream<Void>.Continuation?

    /// True once the SDK's observation task has actually subscribed — the
    /// subscription happens on another task, so tests wait for it instead of
    /// sleeping.
    var hasStorefrontSubscriber: Bool {
        facadeStateLock.lock()
        defer { facadeStateLock.unlock() }
        return _storefrontContinuation != nil
    }

    func emitStorefrontChange() {
        facadeStateLock.lock()
        let continuation = _storefrontContinuation
        facadeStateLock.unlock()
        continuation?.yield(())
    }

    func storefrontUpdates() -> AsyncStream<Void> {
        return AsyncStream { continuation in
            self.facadeStateLock.lock()
            self._storefrontContinuation = continuation
            self.facadeStateLock.unlock()
        }
    }

    private var _facadeRestoreCallsCount: Int = 0
    var facadeRestoreCallsCount: Int { facadeStateLock.withLock { _facadeRestoreCallsCount } }
    var onRestore: (() async -> Void)?

    func restore() async throws -> [Qonversion.Transaction] {
        facadeStateLock.withLock { _facadeRestoreCallsCount += 1 }
        await onRestore?()
        if let restoreError { throw restoreError }
        return restoreResult
    }

    func historicalData() async throws -> StoreTransactionBatch {
        facadeStateLock.lock()
        _historicalDataCallsCount += 1
        facadeStateLock.unlock()
        await onHistoricalData?()
        if let historicalDataError { throw historicalDataError }
        return StoreTransactionBatch(verified: historicalDataResult, hadUnverifiedTransactions: historyHadUnverifiedTransactions)
    }

    func unfinishedTransactions() async -> [Qonversion.Transaction] {
        unfinishedTransactionsCallsCount += 1
        return unfinishedTransactionsResult
    }

    func map(_ verificationResult: VerificationResult<StoreKit.Transaction>) -> Qonversion.Transaction? {
        guard case .verified(let transaction) = verificationResult else { return nil }
        return StoreKitMapper().map(transaction, jws: verificationResult.jwsRepresentation)
    }

    func finish(_ transaction: Qonversion.Transaction) async {
        facadeStateLock.lock()
        _finishedTransactions.append(transaction)
        facadeStateLock.unlock()
    }

    func startObservingTransactionUpdates() {
        startObservingCallsCount += 1
    }

    func stopObservingTransactionUpdates() {
        stopObservingCallsCount += 1
    }

    #if os(iOS) || os(visionOS)
    @available(iOS 16.0, *)
    func presentOfferCodeRedeemSheet(in scene: UIWindowScene) async throws {}

    @available(iOS 14.0, *)
    func presentCodeRedemptionSheet() {}
    #endif
}

/// Mock of the StoreKit 2 wrapper — domain-typed, so the facade logic is fully
/// unit-testable without real StoreKit objects. The updates stream is driven
/// by the test through `emitUpdate`/`finishUpdates`.
final class MockStoreKit2Wrapper: StoreKitWrapperInterface {

    weak var delegate: StoreKitWrapperDelegate?

    // The SDK's detached tasks mutate this mock while the test thread polls
    // it — the hot members are lock-guarded.
    private let stateLock = NSLock()
    var currentEntitlementsResult: [Qonversion.Transaction] = []
    var restoreResult: [Qonversion.Transaction] = []
    var restoreError: Error?
    var fetchAllHadUnverifiedTransactions = false
    var fetchAllResult: [Qonversion.Transaction] = []
    var fetchUnfinishedResult: [Qonversion.Transaction] = []

    private var _finishedTransactions: [Qonversion.Transaction] = []
    var finishedTransactions: [Qonversion.Transaction] {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _finishedTransactions
    }
    private(set) var restoreCallsCount = 0
    private var _transactionUpdatesCallsCount = 0
    // The facade subscribes to the transaction and storefront streams from two
    // concurrent tasks — every shared field here is lock-guarded.
    var transactionUpdatesCallsCount: Int {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _transactionUpdatesCallsCount
    }

    private var _updatesContinuation: AsyncStream<Qonversion.Transaction>.Continuation?
    private var _storefrontContinuation: AsyncStream<Void>.Continuation?

    func emitUpdate(_ transaction: Qonversion.Transaction) {
        stateLock.lock()
        let continuation = _updatesContinuation
        stateLock.unlock()
        continuation?.yield(transaction)
    }

    var hasStorefrontSubscriber: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _storefrontContinuation != nil
    }

    func emitStorefrontChange() {
        stateLock.lock()
        let continuation = _storefrontContinuation
        stateLock.unlock()
        continuation?.yield(())
    }

    func storefrontUpdates() -> AsyncStream<Void> {
        return AsyncStream { continuation in
            self.stateLock.lock()
            self._storefrontContinuation = continuation
            self.stateLock.unlock()
        }
    }

    func finishUpdates() {
        stateLock.lock()
        let continuation = _updatesContinuation
        stateLock.unlock()
        continuation?.finish()
    }

    func purchase(product: StoreKit.Product, options: Qonversion.PurchaseOptions) async throws -> Qonversion.Transaction {
        throw MockError.noStub
    }

    var productsError: Error?

    var onProducts: (() async -> Void)?

    func products(for ids: [String]) async throws -> [StoreKit.Product] {
        await onProducts?()
        if let productsError { throw productsError }
        return []
    }

    func currentEntitlements() async -> [Qonversion.Transaction] { currentEntitlementsResult }

    func restore() async throws -> [Qonversion.Transaction] {
        restoreCallsCount += 1
        if let restoreError { throw restoreError }
        return restoreResult
    }

    func fetchAll() async -> StoreTransactionBatch {
        StoreTransactionBatch(verified: fetchAllResult, hadUnverifiedTransactions: fetchAllHadUnverifiedTransactions)
    }

    func fetchUnfinished() async -> [Qonversion.Transaction] { fetchUnfinishedResult }

    private(set) var subscribeToPromoPurchasesCallsCount = 0
    func unsubscribeFromPromoPurchases() { }

    func subscribeToPromoPurchases() {
        subscribeToPromoPurchasesCallsCount += 1
    }

    func finish(_ transaction: Qonversion.Transaction) async {
        stateLock.lock()
        _finishedTransactions.append(transaction)
        stateLock.unlock()
    }

    func transactionUpdates() -> AsyncStream<Qonversion.Transaction> {
        return AsyncStream { continuation in
            self.stateLock.lock()
            self._updatesContinuation = continuation
            self._transactionUpdatesCallsCount += 1
            self.stateLock.unlock()
        }
    }

    #if os(iOS) || os(visionOS)
    @available(iOS 16.0, visionOS 1.0, *)
    func presentOfferCodeRedeemSheet(in scene: UIWindowScene) async throws {}
    #endif
}

/// Mock of the legacy StoreKit 1 wrapper. Captures completions so tests can
/// fire them at a controlled moment (e.g. after the facade is deallocated).

// MARK: - Services

final class MockProductsService: ProductsServiceInterface {

    var productsResult: [Qonversion.Product] = []
    var error: Error?
    var productPermissionsResult: [String: [String]] = [:]
    var productPermissionsError: Error?
    private let lock = NSLock()
    private var _productsCallsCount = 0
    private var _productPermissionsCallsCount = 0
    var productsCallsCount: Int { lock.withLock { _productsCallsCount } }
    var productPermissionsCallsCount: Int { lock.withLock { _productPermissionsCallsCount } }

    var onProducts: (() async -> Void)?

    func products() async throws -> [Qonversion.Product] {
        lock.withLock { _productsCallsCount += 1 }
        await onProducts?()
        if let error { throw error }
        return productsResult
    }

    var onProductPermissions: (() async -> Void)?

    func productPermissions() async throws -> [String: [String]] {
        lock.withLock { _productPermissionsCallsCount += 1 }
        await onProductPermissions?()
        if let productPermissionsError { throw productPermissionsError }
        return productPermissionsResult
    }
}

final class MockRemoteConfigService: RemoteConfigServiceInterface {

    var remoteConfigResult: Qonversion.RemoteConfig?
    var remoteConfigListResult: Qonversion.RemoteConfigList?
    var error: Error?

    // Concurrent callers share one request, so the recording is lock-guarded.
    private let serviceStateLock = NSLock()
    private var _loadRemoteConfigContextKeys: [String?] = []
    var loadRemoteConfigContextKeys: [String?] {
        serviceStateLock.lock()
        defer { serviceStateLock.unlock() }
        return _loadRemoteConfigContextKeys
    }
    private var _loadListCallsCount = 0
    private var _loadListContextKeysArgs: [(contextKeys: [String], includeEmpty: Bool)] = []
    var loadListCallsCount: Int { serviceStateLock.withLock { _loadListCallsCount } }
    var loadListContextKeysArgs: [(contextKeys: [String], includeEmpty: Bool)] {
        serviceStateLock.withLock { _loadListContextKeysArgs }
    }
    private(set) var attachedRemoteConfigIds: [String] = []
    private(set) var detachedRemoteConfigIds: [String] = []
    private(set) var attachedExperiments: [(id: String, groupId: String)] = []
    private(set) var detachedExperimentIds: [String] = []

    var onLoadRemoteConfig: (() async -> Void)?
    var onLoadRemoteConfigList: (() async -> Void)?

    /// Answers consumed one per loadRemoteConfig call, in order, before
    /// falling back to `error` / `remoteConfigResult`. Picked when the call
    /// STARTS, so a request held open by the hook keeps its own answer.
    var remoteConfigResponses: [Result<Qonversion.RemoteConfig, Error>] {
        get {
            serviceStateLock.lock()
            defer { serviceStateLock.unlock() }
            return _remoteConfigResponses
        }
        set {
            serviceStateLock.lock()
            _remoteConfigResponses = newValue
            serviceStateLock.unlock()
        }
    }
    private var _remoteConfigResponses: [Result<Qonversion.RemoteConfig, Error>] = []

    func loadRemoteConfig(contextKey: String?) async throws -> Qonversion.RemoteConfig {
        serviceStateLock.lock()
        _loadRemoteConfigContextKeys.append(contextKey)
        let queued: Result<Qonversion.RemoteConfig, Error>? = _remoteConfigResponses.isEmpty ? nil : _remoteConfigResponses.removeFirst()
        serviceStateLock.unlock()
        await onLoadRemoteConfig?()
        if let queued { return try queued.get() }
        if let error { throw error }
        guard let remoteConfigResult else { throw MockError.noStub }
        return remoteConfigResult
    }

    func loadRemoteConfigList() async throws -> Qonversion.RemoteConfigList {
        serviceStateLock.withLock { _loadListCallsCount += 1 }
        await onLoadRemoteConfigList?()
        if let error { throw error }
        guard let remoteConfigListResult else { throw MockError.noStub }
        return remoteConfigListResult
    }

    func loadRemoteConfigList(contextKeys: [String], includeEmptyContextKey: Bool) async throws -> Qonversion.RemoteConfigList {
        serviceStateLock.withLock { _loadListContextKeysArgs.append((contextKeys, includeEmptyContextKey)) }
        await onLoadRemoteConfigList?()
        if let error { throw error }
        guard let remoteConfigListResult else { throw MockError.noStub }
        return remoteConfigListResult
    }

    func attachUserToRemoteConfig(id: String) async throws {
        attachedRemoteConfigIds.append(id)
        if let error { throw error }
    }

    func detachUserFromRemoteConfig(id: String) async throws {
        detachedRemoteConfigIds.append(id)
        if let error { throw error }
    }

    func attachUserToExperiment(id: String, groupId: String) async throws {
        attachedExperiments.append((id, groupId))
        if let error { throw error }
    }

    func detachUserFromExperiment(id: String) async throws {
        detachedExperimentIds.append(id)
        if let error { throw error }
    }
}

final class MockUserService: UserServiceInterface {

    var userResult: Qonversion.User?
    var createUserResult: Qonversion.User?
    var error: Error?
    /// Fails user() only, leaving the creation gate healthy.
    var userError: Error?
    var generatedUserId = "QON_test_generated"

    // Identity stubs
    /// Linked uid returned by identity(for:); nil models "not linked yet" (404).
    var identityLinkedUid: String?
    var identityError: Error?
    var createIdentityError: Error?
    /// Uid returned by createIdentity; defaults to the passed userId.
    var createIdentityResultUid: String?

    // Async hooks — let tests hold a call open to assert sequencing.
    var onCreateUser: (() async -> Void)?
    var onIdentity: (() async -> Void)?
    var onCreateIdentity: (() async -> Void)?
    var onUser: (() async -> Void)?

    private let callsLock = NSLock()
    private var _identityCalls: [String] = []
    private var _createIdentityCalls: [(externalId: String, userId: String?)] = []
    private var _callLog: [String] = []

    var userCallsCount: Int { callLog.filter { $0 == "user" }.count }
    var createUserCallsCount: Int { callLog.filter { $0 == "createUser" }.count }
    var identityCalls: [String] { callsLock.withLock { _identityCalls } }
    var createIdentityCalls: [(externalId: String, userId: String?)] { callsLock.withLock { _createIdentityCalls } }
    var callLog: [String] { callsLock.withLock { _callLog } }

    func user() async throws -> Qonversion.User {
        callsLock.withLock { _callLog.append("user") }
        await onUser?()
        if let userError { throw userError }
        if let error { throw error }
        guard let userResult else { throw MockError.noStub }
        return userResult
    }

    func createUser() async throws -> Qonversion.User {
        callsLock.withLock { _callLog.append("createUser") }
        await onCreateUser?()
        if let error { throw error }
        guard let createUserResult else { throw MockError.noStub }
        return createUserResult
    }

    func generateUserId() -> String {
        return generatedUserId
    }

    func identity(for externalId: String) async throws -> String? {
        callsLock.withLock {
            _identityCalls.append(externalId)
            _callLog.append("identity")
        }
        await onIdentity?()
        if let identityError { throw identityError }
        return identityLinkedUid
    }

    func createIdentity(externalId: String, userId: String?) async throws -> String {
        callsLock.withLock {
            _createIdentityCalls.append((externalId, userId))
            _callLog.append("createIdentity")
        }
        await onCreateIdentity?()
        if let createIdentityError { throw createIdentityError }
        return createIdentityResultUid ?? userId ?? ""
    }
}

final class UserChangeObserverSpy: UserChangedObserver {
    private(set) var userDidChangeCallsCount = 0
    func userDidChange() { userDidChangeCallsCount += 1 }
    private(set) var userIdentityDidChangeCallsCount = 0
    func userIdentityDidChange() { userIdentityDidChangeCallsCount += 1 }
}

final class MockUserManager: UserManagerInterface {

    var user: Qonversion.User?
    var error: Error?
    private let callsLock = NSLock()
    var onObtainUser: (() async throws -> Qonversion.User)?
    private var _obtainUserCallsCount = 0
    var obtainUserCallsCount: Int { callsLock.withLock { _obtainUserCallsCount } }
    private(set) var identifyCalls: [String] = []
    private(set) var logoutCallsCount = 0
    private(set) var userInfoCallsCount = 0

    @discardableResult
    func obtainUser() async throws -> Qonversion.User {
        callsLock.withLock { _obtainUserCallsCount += 1 }
        if let onObtainUser { return try await onObtainUser() }
        if let error { throw error }
        guard let user else { throw MockError.noStub }
        return user
    }

    @discardableResult
    func identify(_ externalId: String) async throws -> Qonversion.User {
        identifyCalls.append(externalId)
        if let error { throw error }
        guard let user else { throw MockError.noStub }
        return user
    }

    func logout() async {
        logoutCallsCount += 1
    }

    private var _awaitUserStabilityCallsCount = 0
    var awaitUserStabilityCallsCount: Int { callsLock.withLock { _awaitUserStabilityCallsCount } }
    var awaitUserStabilityError: Error?
    var onAwaitUserStability: (() async throws -> Void)?

    func awaitUserStability() async throws {
        callsLock.withLock { _awaitUserStabilityCallsCount += 1 }
        try await onAwaitUserStability?()
        if let awaitUserStabilityError { throw awaitUserStabilityError }
    }

    private(set) var switchedToUserIds: [String] = []
    var onSwitchToUser: ((String) -> Void)?
    var switchAfterCommitError: Error?

    var identityUserId: (() -> String)?
    private var identityRevision = 0
    var identitySnapshot: UserIdentitySnapshot {
        UserIdentitySnapshot(userId: identityUserId?() ?? user?.id ?? "", revision: identityRevision)
    }

    func switchToUser(with uid: String, from session: UserIdentitySnapshot) async throws {
        guard identitySnapshot == session else { throw CancellationError() }
        switchedToUserIds.append(uid)
        if let error { throw error }
        identityRevision = session.followingOwner(uid).revision
        onSwitchToUser?(uid)
        if let switchAfterCommitError { throw switchAfterCommitError }
    }

    func userInfo() async throws -> Qonversion.User {
        userInfoCallsCount += 1
        if let error { throw error }
        guard let user else { throw MockError.noStub }
        return user
    }
}

final class MockFallbackService: FallbackServiceInterface {

    var fallbackData: FallbackData?
    private(set) var obtainCallsCount = 0

    func obtainFallbackData() -> FallbackData? {
        obtainCallsCount += 1
        return fallbackData
    }
}

final class MockPurchasesService: PurchasesServiceInterface {

    private let serviceStateLock = NSLock()
    private var _error: Error?
    var error: Error? {
        get { serviceStateLock.withLock { _error } }
        set { serviceStateLock.withLock { _error = newValue } }
    }
    var onSend: (() async -> Void)?
    private var _sentTransactions: [(transaction: Qonversion.Transaction, userId: String, options: Qonversion.PurchaseOptions?)] = []
    var sentTransactions: [(transaction: Qonversion.Transaction, userId: String, options: Qonversion.PurchaseOptions?)] {
        serviceStateLock.lock()
        defer { serviceStateLock.unlock() }
        return _sentTransactions
    }
    private var _sentTriggers: [RequestTrigger] = []
    var sentTriggers: [RequestTrigger] {
        serviceStateLock.lock()
        defer { serviceStateLock.unlock() }
        return _sentTriggers
    }

    var promotionalOfferResult: Qonversion.PromotionalOffer?
    private(set) var promotionalOfferCalls: [(userId: String, offerId: String, productStoreId: String, appAccountToken: UUID?)] = []

    var onEnqueueForUserCreation: ((String?) -> Void)?
    private var _pendingPurchases: [(transaction: Qonversion.Transaction, userId: String, trigger: RequestTrigger)] = []
    var pendingPurchases: [(transaction: Qonversion.Transaction, userId: String, trigger: RequestTrigger)] {
        serviceStateLock.withLock { _pendingPurchases }
    }

    func enqueueRestore(_ transaction: Qonversion.Transaction, userId: String, options: Qonversion.PurchaseOptions?) -> Bool {
        guard let id = transaction.id, !id.isEmpty else { return false }
        serviceStateLock.withLock {
            _pendingPurchases.append((transaction, userId, .restore))
        }
        return true
    }

    func enqueueForUserCreation(_ transaction: Qonversion.Transaction, userId: String, options: Qonversion.PurchaseOptions?, trigger: RequestTrigger, legacyReportOnly: Bool) {
        serviceStateLock.withLock {
            _pendingPurchases.append((transaction, userId, trigger))
        }
        onEnqueueForUserCreation?(transaction.id)
    }

    var reportedOwnerUserId: String?

    @discardableResult
    func send(_ transaction: Qonversion.Transaction, userId: String, options: Qonversion.PurchaseOptions?, trigger: RequestTrigger) async throws -> String? {
        serviceStateLock.lock()
        _sentTransactions.append((transaction, userId, options))
        _sentTriggers.append(trigger)
        serviceStateLock.unlock()
        await onSend?()
        if let error { throw error }
        return reportedOwnerUserId
    }

    func promotionalOffer(userId: String, offerId: String, productStoreId: String, appAccountToken: UUID?) async throws -> Qonversion.PromotionalOffer {
        promotionalOfferCalls.append((userId, offerId, productStoreId, appAccountToken))
        if let error { throw error }
        guard let promotionalOfferResult else { throw MockError.noStub }
        return promotionalOfferResult
    }
}

final class MockEntitlementsService: EntitlementsServiceInterface {

    var entitlementsResult: [Qonversion.Entitlement] = []
    var error: Error?
    var onEntitlements: (() async -> Void)?
    private let lock = NSLock()
    private var _entitlementsCalls: [String] = []
    var entitlementsCalls: [String] { lock.withLock { _entitlementsCalls } }

    func entitlements(userId: String) async throws -> [Qonversion.Entitlement] {
        lock.withLock { _entitlementsCalls.append(userId) }
        // A suspended request keeps its original user's answer.
        let result = entitlementsResult
        let failure = error
        await onEntitlements?()
        if let failure { throw failure }
        return result
    }
}

final class MockProductsManager: ProductsManagerInterface, ProductsDataSource {

    var productsResult: [Qonversion.Product] = []
    var productsError: Error?
    var cachedProductsResult: [Qonversion.Product] = []
    var cachedMapping: [String: [String]]?
    private(set) var loadPermissionsCallsCount = 0

    func products() async throws -> [Qonversion.Product] {
        if let productsError { throw productsError }
        return productsResult
    }

    /// What a successful on-demand load puts in the cache.
    var mappingAfterLoad: [String: [String]]?

    func loadProductPermissions() async {
        loadPermissionsCallsCount += 1
        if let mappingAfterLoad {
            cachedMapping = mappingAfterLoad
        }
    }

    func productPermissions() async -> [String: [String]] {
        if let cached: [String: [String]] = cachedMapping, !cached.isEmpty {
            return cached
        }
        await loadProductPermissions()

        return cachedMapping ?? [:]
    }

    private(set) var startObservingStorefrontChangesCallsCount = 0

    func startObservingStorefrontChanges() {
        startObservingStorefrontChangesCallsCount += 1
    }

    var fallbackFileAccessible = false

    func isFallbackFileAccessible() -> Bool { fallbackFileAccessible }

    var eligibilityResult: [String: Qonversion.IntroEligibilityStatus] = [:]
    private(set) var eligibilityRequestedProductIds: [[String]] = []

    func checkTrialIntroEligibility(productIds: [String]) async throws -> [String: Qonversion.IntroEligibilityStatus] {
        eligibilityRequestedProductIds.append(productIds)
        return eligibilityResult
    }

    func cachedProductPermissions() -> [String: [String]]? { cachedMapping }

    func cachedProducts() -> [Qonversion.Product] { cachedProductsResult }
}

final class MockEntitlementsManager: EntitlementsManagerInterface {

    /// Recorded in order, so a test can assert that the fresh window was
    /// invalidated BEFORE the entitlements of the result were resolved.
    enum Call: Equatable {
        case resolvedEntitlements
        case localFallback
        case invalidateFreshBackendCache
    }

    var entitlementsResult: [String: Qonversion.Entitlement] = [:]
    var entitlementsError: Error?
    var onResolve: (() async -> Void)?
    var localFallbackResult: [String: Qonversion.Entitlement] = [:]
    /// The provenance resolvedEntitlements() reports on success.
    var entitlementsSource: Qonversion.DeferredPurchase.EntitlementsSource = .backend
    private let lock = NSLock()
    private var _localFallbackTransactions: [[Qonversion.Transaction]] = []
    private var _calls: [Call] = []
    var localFallbackTransactions: [[Qonversion.Transaction]] { lock.withLock { _localFallbackTransactions } }
    var calls: [Call] { lock.withLock { _calls } }
    var entitlementsCallsCount: Int { calls.filter { $0 == .resolvedEntitlements }.count }

    var invalidationCallsCount: Int { calls.filter { $0 == .invalidateFreshBackendCache }.count }

    func entitlements() async throws -> [String: Qonversion.Entitlement] {
        return try await resolvedEntitlements().entitlements
    }

    func resolvedEntitlements() async throws -> ResolvedEntitlements {
        lock.withLock { _calls.append(.resolvedEntitlements) }
        if let entitlementsError { throw entitlementsError }
        let result = ResolvedEntitlements(entitlements: entitlementsResult, source: entitlementsSource)
        await onResolve?()
        return result
    }

    func localFallbackEntitlements(for transactions: [Qonversion.Transaction]) async -> [String: Qonversion.Entitlement] {
        lock.withLock {
            _localFallbackTransactions.append(transactions)
            _calls.append(.localFallback)
        }
        return localFallbackResult
    }

    var storeEntitlementsResult: [String: Qonversion.Entitlement] = [:]
    func storeEntitlements(for transactions: [Qonversion.Transaction]) async -> [String: Qonversion.Entitlement] {
        return storeEntitlementsResult
    }

    func invalidateFreshBackendCache() {
        lock.withLock { _calls.append(.invalidateFreshBackendCache) }
    }
}

// MARK: - Device

final class MockDeviceInfoCollector: DeviceInfoCollectorInterface {

    var device = Device(
        osName: "iOS",
        osVersion: "17.0",
        model: "iPhone15,2",
        appVersion: "1.2.3",
        country: "US",
        language: "en",
        advertisingId: nil,
        vendorId: "vendor-id",
        installDate: 1_700_000_000
    )
    var advertisingIdValue: String?

    var onFirstDeviceInfo: (() -> Void)?
    private(set) var deviceInfoCallsCount = 0
    private(set) var headerDeviceInfoCallsCount = 0

    func deviceInfo() -> Device {
        deviceInfoCallsCount += 1
        if deviceInfoCallsCount == 1 { onFirstDeviceInfo?() }
        return device
    }

    func advertisingId() -> String? { advertisingIdValue }

    func headerDeviceInfo() -> HeaderDeviceInfo {
        headerDeviceInfoCallsCount += 1
        return HeaderDeviceInfo(
            appVersion: device.appVersion,
            country: device.country,
            language: device.language,
            osName: device.osName,
            osVersion: device.osVersion
        )
    }
}

final class MockDeviceService: DeviceServiceInterface {

    var current: Device?
    var createResult: Device?
    var updateResult: Device?
    var error: Error?
    var saveError: Error?
    var currentDeviceError: Error?

    var onCreate: ((Device) async -> Void)?
    var onUpdate: (() async -> Void)?
    var onSave: ((Device) -> Void)?

    private(set) var savedDevices: [Device] = []
    private(set) var removeStoredDeviceCallsCount = 0

    func removeStoredDevice() {
        removeStoredDeviceCallsCount += 1
        current = nil
    }
    private(set) var createdDevices: [Device] = []
    private(set) var updatedDevices: [Device] = []

    func save(device: Device) throws {
        if let saveError { throw saveError }
        savedDevices.append(device)
        // Models the real storage: what was saved is what currentDevice reads.
        current = device
        onSave?(device)
    }

    func currentDevice() throws -> Device? {
        if let currentDeviceError { throw currentDeviceError }
        return current
    }

    func create(device: Device) async throws -> Device {
        createdDevices.append(device)
        await onCreate?(device)
        if let error { throw error }
        return createResult ?? device
    }

    func update(device: Device) async throws -> Device {
        updatedDevices.append(device)
        await onUpdate?()
        if let error { throw error }
        return updateResult ?? device
    }
}

// MARK: - App transaction

final class MockAppTransactionReader: AppTransactionReaderInterface, @unchecked Sendable {

    var originalAppVersionResult: String?
    private(set) var callsCount = 0

    func originalAppVersion() async -> String? {
        callsCount += 1
        return originalAppVersionResult
    }
}
