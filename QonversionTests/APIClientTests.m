#import <XCTest/XCTest.h>
#import <OCMock/OCMock.h>
#import "QNTestConstants.h"
#import "QNAPIClient.h"
#import "QNRequestSerializer.h"
#import "QONErrors.h"

#import "Helpers/XCTestCase+TestJSON.h"

NSString *const kTestAPIKey = @"QNAPIClient_test_api_key";

@interface QNAPIClient (Private)
- (NSDictionary *)enrichParameters:(NSDictionary *)parameters;

- (void)dataTaskWithRequest:(NSURLRequest *)request
                 completion:(void (^)(NSDictionary * _Nullable dict, NSError * _Nullable error))completion;
@end

@interface APIClientTests : XCTestCase

@property (nonatomic) id mockSession;
@property (nonatomic) id request;
@property (nonatomic) id mockRequestSerializer;

@property (nonatomic) QNAPIClient *client;
@end

@implementation APIClientTests

- (void)setUp {
  [super setUp];
  
  _mockSession = OCMClassMock([NSURLSession class]);
  _mockRequestSerializer = OCMClassMock([QNRequestSerializer class]);
  _request = OCMClassMock([NSURLRequest class]);
  
  _client = [[QNAPIClient alloc] init];
  
  [_client setRequestSerializer:_mockRequestSerializer];
  [_client setSession:_mockSession];
  [_client setApiKey:kTestAPIKey];
  [_client setSDKVersion:@"10.11.12"];
}

- (void)tearDown {
  [super tearDown];
  
  _request = nil;
  _mockSession = nil;
  _client = nil;
  _mockRequestSerializer = nil;
  
  [_mockSession stopMocking];
  [_request stopMocking];
  [_mockRequestSerializer stopMocking];
}

- (void)testThatEnrichingAddWaitingFields {
  NSDictionary *result = [_client enrichParameters:@{}];
  XCTAssertNotNil(result);
  XCTAssertEqual(result.count, 5);
  XCTAssertNotNil(result[@"access_token"]);
  XCTAssertNotNil(result[@"q_uid"]);
  XCTAssertNotNil(result[@"client_uid"]);
  XCTAssertNotNil(result[@"version"]);
}

- (void)testThatClientSendsRequest {
  OCMStub([self.mockRequestSerializer addTryCountToHeader:OCMOCK_ANY request:self.request]).andReturn(self.request);
  [_client dataTaskWithRequest:self.request completion:nil];
  OCMVerify([self.mockSession dataTaskWithRequest:self.request
                                completionHandler:OCMOCK_ANY]);
}

- (void)testThatClientCallsCompletionHandler {
  OCMStub([self.mockRequestSerializer addTryCountToHeader:OCMOCK_ANY request:self.request]).andReturn(self.request);
  XCTestExpectation *expectation = [self expectationWithDescription:@""];
  OCMStub([_mockSession dataTaskWithRequest:self.request completionHandler:[OCMArg invokeBlock]]);
  
  [_client dataTaskWithRequest:_request completion:^(NSDictionary * _Nullable dict, NSError * _Nullable error) {
    [expectation fulfill];
  }];
  
  [self waitForExpectationsWithTimeout:keyQNTestTimeout handler:nil];
}

- (void)testThatClientParseNullData {
  OCMStub([self.mockRequestSerializer addTryCountToHeader:OCMOCK_ANY request:self.request]).andReturn(self.request);
  XCTestExpectation *expectation = [self expectationWithDescription:@""];
  
  NSError *networkError = [NSError errorWithDomain:NSURLErrorDomain code:404 userInfo:nil];
  
  OCMStub([_mockSession dataTaskWithRequest:self.request
                          completionHandler:([OCMArg invokeBlockWithArgs:[NSNull null], [NSNull null], networkError, nil])]);
  
  [_client dataTaskWithRequest:_request completion:^(NSDictionary * _Nullable dict, NSError * _Nullable error) {
    XCTAssertNotNil(error);
    XCTAssertEqual(error.code, 404);
    XCTAssertNil(dict);
    [expectation fulfill];
  }];
  
  [self waitForExpectationsWithTimeout:keyQNTestTimeout handler:nil];
}

- (void)testThatClientParseCorrectData {
  OCMStub([self.mockRequestSerializer addTryCountToHeader:OCMOCK_ANY request:self.request]).andReturn(self.request);
  XCTestExpectation *expectation = [self expectationWithDescription:@""];
  
  OCMStub([_mockSession dataTaskWithRequest:self.request
                          completionHandler:([OCMArg invokeBlockWithArgs:[self fileDataFromContentsOfFile:keyQNInitFailedJSON], [NSNull null], [NSNull null], nil])]);
  
  [_client dataTaskWithRequest:_request completion:^(NSDictionary * _Nullable dict, NSError * _Nullable error) {
    XCTAssertNil(dict);
    XCTAssertNotNil(error);
    [expectation fulfill];
  }];
  
  [self waitForExpectationsWithTimeout:keyQNTestTimeout handler:nil];
}

- (void)testThatClientDetectBrokenData {
  OCMStub([self.mockRequestSerializer addTryCountToHeader:OCMOCK_ANY request:self.request]).andReturn(self.request);
  XCTestExpectation *expectation = [self expectationWithDescription:@""];
  NSData *brokenJson = [self fileDataFromContentsOfFile:keyQNBrokenJSON];
  
  OCMStub([_mockSession dataTaskWithRequest:self.request
                          completionHandler:([OCMArg invokeBlockWithArgs:brokenJson, [NSNull null], [NSNull null], nil])]);
  
  [_client dataTaskWithRequest:_request completion:^(NSDictionary * _Nullable dict, NSError * _Nullable error) {
    XCTAssertNil(dict);
    XCTAssertNotNil(error);
    XCTAssertEqual(error.code, 17);
    XCTAssertEqualObjects(error.domain, keyQONErrorDomain);
    [expectation fulfill];
  }];
  
  [self waitForExpectationsWithTimeout:keyQNTestTimeout handler:nil];
}

// MARK: - SUP3-239: identity responses need a 2xx status

- (void)assertResponseWithStatus:(NSInteger)statusCode
                        endpoint:(NSString *)endpoint
                    expectsError:(BOOL)expectsError {
  NSURL *url = [NSURL URLWithString:[@"https://api2.qonversion.io/" stringByAppendingString:endpoint]];
  NSURLRequest *request = [NSURLRequest requestWithURL:url];
  NSHTTPURLResponse *response = [[NSHTTPURLResponse alloc] initWithURL:url statusCode:statusCode HTTPVersion:@"HTTP/1.1" headerFields:nil];
  NSData *body = [NSJSONSerialization dataWithJSONObject:@{@"success": @YES, @"data": @{@"anon_id": @"QON_echo"}} options:0 error:nil];

  OCMStub([self.mockRequestSerializer addTryCountToHeader:OCMOCK_ANY request:request]).andReturn(request);
  OCMStub([_mockSession dataTaskWithRequest:request
                          completionHandler:([OCMArg invokeBlockWithArgs:body, response, [NSNull null], nil])]);
  XCTestExpectation *expectation = [self expectationWithDescription:@""];

  [_client dataTaskWithRequest:request completion:^(NSDictionary * _Nullable dict, NSError * _Nullable error) {
    if (expectsError) {
      XCTAssertNil(dict);
      XCTAssertEqual(error.code, statusCode);
    } else {
      XCTAssertNil(error);
      XCTAssertEqualObjects(dict[@"data"][@"anon_id"], @"QON_echo");
    }
    [expectation fulfill];
  }];

  [self waitForExpectationsWithTimeout:keyQNTestTimeout handler:nil];
}

- (void)testThatIdentityResponseWithNon2xxStatusFails {
  [self assertResponseWithStatus:422 endpoint:@"v2/identities" expectsError:YES];
}

- (void)testThatIdentityResponseWith201StatusSucceeds {
  [self assertResponseWithStatus:201 endpoint:@"v2/identities" expectsError:NO];
}

- (void)testThatOtherEndpointKeepsNon2xxSuccessBody {
  [self assertResponseWithStatus:422 endpoint:@"v2/users/QON_echo" expectsError:NO];
}

- (NSError *)errorForStatus:(NSInteger)statusCode endpoint:(NSString *)endpoint body:(NSData *)body {
  NSURL *url = [NSURL URLWithString:[@"https://api2.qonversion.io/" stringByAppendingString:endpoint]];
  NSURLRequest *request = [NSURLRequest requestWithURL:url];
  NSHTTPURLResponse *response = [[NSHTTPURLResponse alloc] initWithURL:url statusCode:statusCode HTTPVersion:@"HTTP/1.1" headerFields:nil];
  OCMStub([self.mockRequestSerializer addTryCountToHeader:OCMOCK_ANY request:request]).andReturn(request);
  OCMStub([_mockSession dataTaskWithRequest:request
                          completionHandler:([OCMArg invokeBlockWithArgs:body ?: [NSNull null], response, [NSNull null], nil])]);
  __block NSError *resultError;
  [_client dataTaskWithRequest:request completion:^(NSDictionary * _Nullable dict, NSError * _Nullable error) {
    XCTAssertNil(dict);
    resultError = error;
  }];
  return resultError;
}

- (NSData *)jsonData:(id)object {
  return [NSJSONSerialization dataWithJSONObject:object options:0 error:nil];
}

- (void)testThatIdentityNon2xxWithoutBodyKeepsHTTPStatus {
  XCTAssertEqual([self errorForStatus:422 endpoint:@"v2/identities" body:nil].code, 422);
}

- (void)testThatIdentityNon2xxWithEmptyBodyKeepsHTTPStatus {
  XCTAssertEqual([self errorForStatus:409 endpoint:@"v2/identities" body:[NSData data]].code, 409);
}

- (void)testThatIdentityNon2xxWithUnparsableBodyKeepsHTTPStatus {
  NSData *body = [@"<html>bad gateway</html>" dataUsingEncoding:NSUTF8StringEncoding];
  XCTAssertEqual([self errorForStatus:422 endpoint:@"v2/identities" body:body].code, 422);
}

- (void)testThatIdentityNon2xxWithMalformedEnvelopeKeepsHTTPStatus {
  // A code of the wrong type would break the errors mapper
  NSData *body = [self jsonData:@{@"data": @{@"code": @{@"nested": @1}}}];
  XCTAssertEqual([self errorForStatus:400 endpoint:@"v2/identities" body:body].code, 400);
}

- (void)testThatIdentityNon2xxWithStructuredErrorKeepsBackendError {
  NSData *body = [self jsonData:@{@"error": @{@"message": @"Identity is already bound"}}];
  NSError *error = [self errorForStatus:422 endpoint:@"v2/identities" body:body];
  XCTAssertEqual(error.code, QONErrorCodeBackendError);
  XCTAssertEqualObjects(error.localizedDescription, @"Identity is already bound");
}

- (void)testThatIdentityNon2xxWithEmptyDataKeepsHTTPStatus {
  NSData *body = [self jsonData:@{@"data": @{}}];
  XCTAssertEqual([self errorForStatus:422 endpoint:@"v2/identities" body:body].code, 422);
}

- (void)testThatIdentityNon2xxWithEmptyErrorKeepsHTTPStatus {
  NSData *body = [self jsonData:@{@"error": @{}}];
  XCTAssertEqual([self errorForStatus:422 endpoint:@"v2/identities" body:body].code, 422);
}

- (void)testThatIdentityNon2xxWithEmptyDataKeepsTopLevelErrorMessage {
  NSData *body = [self jsonData:@{@"data": @{}, @"error": @{@"message": @"Identity is already bound"}}];
  NSError *error = [self errorForStatus:422 endpoint:@"v2/identities" body:body];
  XCTAssertEqual(error.code, QONErrorCodeBackendError);
  XCTAssertEqualObjects(error.localizedDescription, @"Identity is already bound");
}

- (void)testThatIdentityNon2xxWithSuccessTrueDataKeepsTopLevelErrorMessage {
  NSData *body = [self jsonData:@{@"success": @YES, @"data": @{@"code": @123}, @"error": @{@"message": @"Identity is already bound"}}];
  NSError *error = [self errorForStatus:422 endpoint:@"v2/identities" body:body];
  XCTAssertEqual(error.code, QONErrorCodeBackendError);
  XCTAssertEqualObjects(error.localizedDescription, @"Identity is already bound");
}

- (void)testThatIdentityNon2xxWithBooleanCodeKeepsHTTPStatus {
  NSData *body = [self jsonData:@{@"data": @{@"code": @YES}}];
  XCTAssertEqual([self errorForStatus:429 endpoint:@"v2/identities" body:body].code, 429);
}

- (void)testThatIdentityNon2xxWithBackendErrorCodeKeepsMappedError {
  NSData *body = [self jsonData:@{@"data": @{@"code": @10003, @"message": @"Invalid access token"}}];
  NSError *error = [self errorForStatus:422 endpoint:@"v2/identities" body:body];
  XCTAssertEqual(error.code, QONErrorCodeInvalidCredentials);
  XCTAssertEqualObjects(error.localizedDescription, @"Invalid access token");
}

- (void)testThatOtherEndpointNon2xxWithoutBodyKeepsExistingError {
  // Unchanged generic error (internal error; the HTTP status is not used for this endpoint)
  XCTAssertEqual([self errorForStatus:422 endpoint:@"v2/users/QON_echo" body:nil].code, QONErrorCodeInternalError);
}

- (void)testThatSessionPerformsSystemServerTrustValidation {
  // A session created without a delegate cannot answer a server-trust challenge itself,
  // so URLSession applies the system trust evaluation. Guards DEV-1837: the SDK shipped
  // 6.9.0 through 6.17.1 with a delegate that accepted any server certificate.
  QNAPIClient *client = [[QNAPIClient alloc] init]; // not _client: setUp installs a mock session
  XCTAssertNil(client.session.delegate);
  XCTAssertFalse([client conformsToProtocol:@protocol(NSURLSessionDelegate)]);
  XCTAssertFalse([client respondsToSelector:@selector(URLSession:didReceiveChallenge:completionHandler:)]);
}

@end
