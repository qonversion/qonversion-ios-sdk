import XCTest
@testable import Qonversion

final class UserPropertyRejectionTests: XCTestCase {
    private let processor = MockRequestProcessor()
    private let storage = UserPropertiesStorage()
    private let saved = SendUserPropertiesResult(savedProperties: [], propertyErrors: [])

    private func makeManager(userId: String = "user-1") -> UserPropertiesManager {
        let user = MockUserManager()
        user.user = Qonversion.User(id: userId)
        return UserPropertiesManager(
            requestProcessor: processor, propertiesStorage: storage,
            delayCalculator: IncrementalDelayCalculator(), userIdProvider: InternalConfig(userId: userId),
            userManager: user, integrationsInfoCollector: MockIntegrationsInfoCollector(),
            logger: LoggerWrapper(), scheduleProperties: { _, _ in Task {} }
        )
    }

    private func rejection(_ body: String, status: Int = 400) throws -> QonversionError {
        let handler = NetworkErrorHandler(criticalErrorCodes: [], decoder: ResponseDecoder(decoder: JSONDecoder()))
        let response = try XCTUnwrap(HTTPURLResponse(
            url: URL(string: "https://api.qonversion.io/v4/users/user-1/properties")!,
            statusCode: status, httpVersion: nil, headerFields: nil
        ))
        return try XCTUnwrap(handler.extractError(from: response, body: Data(body.utf8)))
    }

    func testRequestFailuresKeepSingletonAndBatchForRetryWithoutSplitting() async throws {
        let manager = makeManager()
        let invalidRequest = #"{"error":{"type":"request","code":"invalid_request","message":"Invalid JSON in request body"}}"#
        let failures = [
            try rejection(invalidRequest),
            try rejection(invalidRequest, status: 422),
            try rejection(#"{"error":{"type":"request","code":"invalid_data","message":"Validation failed","details":[{"field":"user_id","message":"is required"}]}}"#),
            try rejection(#"{"error":{"type":"request","code":"invalid_data"}}"#),
            try rejection(#"{"error":{"type":"request","code":"validation_error"}}"#, status: 422),
            try rejection(""),
        ]
        for failure in failures {
            for count in 1...2 {
                let pending = (1...count).map { Qonversion.UserProperty(key: "key_\($0)", value: "valid") }
                pending.forEach(storage.save)
                let before = processor.processedRequests.count
                processor.error = failure
                try await manager.sendProperties(force: true)
                XCTAssertEqual(processor.processedRequests.count, before + 1, failure.message)
                XCTAssertEqual(storage.all(), pending, failure.message)

                processor.error = nil
                processor.results = [saved]
                try await manager.sendProperties(force: true)
                XCTAssertEqual(processor.processedRequests.count, before + 2, failure.message)
                XCTAssertTrue(storage.all().isEmpty)
            }
        }
    }

    func testInvalidUserIdTakesPrecedenceOverInvalidStoredInput() async throws {
        let manager = makeManager(userId: String(repeating: "x", count: 257))
        let legacy = Qonversion.UserProperty(key: "legacy", value: String(repeating: "x", count: 1025))
        storage.save(legacy)
        processor.error = try rejection(#"{"error":{"type":"request","code":"invalid_data","message":"Validation failed","details":[{"field":"user_id","message":"is required and must be under 256 characters"}]}}"#)
        try await manager.sendProperties(force: true)
        XCTAssertEqual(storage.all(), [legacy])
    }

    func testAllInvalidKeysFromGatewayFixtureAreIsolatedAndDropped() async throws {
        let manager = makeManager()
        storage.save(.init(key: "!!!", value: "x"))
        storage.save(.init(key: "@@@", value: "y"))
        // v4sdk TestUserPropertiesReportDetailsWhenAllKeysAreInvalid
        processor.results = [
            try rejection(#"{"error":{"type":"request","code":"invalid_data","message":"Validation failed","details":[{"field":"!!!","message":"invalid key format"},{"field":"@@@","message":"invalid key format"}]}}"#),
            try rejection(#"{"error":{"type":"request","code":"invalid_data","message":"Validation failed","details":[{"field":"!!!","message":"invalid key format"}]}}"#),
            try rejection(#"{"error":{"type":"request","code":"invalid_data","message":"Validation failed","details":[{"field":"@@@","message":"invalid key format"}]}}"#),
        ]
        try await manager.sendProperties(force: true)
        XCTAssertEqual(processor.processedRequests.count, 3)
        XCTAssertTrue(storage.all().isEmpty)
    }

    func testRequestFailureDuringBisectionKeepsValidSiblingForRetry() async throws {
        let manager = makeManager()
        let valid = Qonversion.UserProperty(key: "plan", value: "plus")
        storage.save(.init(key: "legacy", value: String(repeating: "x", count: 1025)))
        storage.save(valid)
        let oversized = try rejection(#"{"error":{"type":"request","code":"invalid_data","message":"Each property 'value' must be at most 1024 characters"}}"#)
        let malformed = try rejection(#"{"error":{"type":"request","code":"invalid_request","message":"Validation error"}}"#)
        processor.results = [oversized, oversized, malformed]

        try await manager.sendProperties(force: true)
        XCTAssertEqual(processor.processedRequests.count, 3)
        XCTAssertEqual(storage.all(), [valid])

        processor.results = [saved]
        try await manager.sendProperties(force: true)
        XCTAssertEqual(processor.processedRequests.count, 4)
        XCTAssertTrue(storage.all().isEmpty)
    }
}
