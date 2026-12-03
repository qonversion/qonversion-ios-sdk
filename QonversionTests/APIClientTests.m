#import <XCTest/XCTest.h>
#import <OCMock/OCMock.h>
#import "QNTestConstants.h"
#import "QNAPIClient.h"
#import "QNAPIConstants.h"
#import "QNInternalConstants.h"
#import "QNKeyedArchiver.h"
#import "QNLocalStorage.h"
#import "QNRequestSerializer.h"
#import "QONErrors.h"
#import "QONStoreKit2PurchaseModel.h"

#import "Helpers/XCTestCase+TestJSON.h"

NSString *const kTestAPIKey = @"QNAPIClient_test_api_key";

@interface QNAPIClient (Private)
- (NSDictionary *)enrichParameters:(NSDictionary *)parameters;
- (void)storeRequestIfNeeded:(NSURLRequest *)request;
- (void)processDictRequest:(NSURLRequest *)request completion:(QNAPIClientDictCompletionHandler)completion;
- (void)schedulePurchaseRetry:(dispatch_block_t)retry afterDelay:(NSTimeInterval)delay;
- (void)scheduleStoredPurchaseRetry:(dispatch_block_t)retry afterDelay:(NSTimeInterval)delay;
- (NSDate *)purchaseRetryDate;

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

- (void)testStoredAttributionRemainsQueuedUntilReplayBegins {
  NSURLRequest *queued = [NSURLRequest requestWithURL:[NSURL URLWithString:@"https://example.test/attribution"]];
  NSMutableURLRequest *next = [queued mutableCopy];
  [next setValue:@"new-attribution" forHTTPHeaderField:@"test-request"];
  __block NSData *archive = [QNKeyedArchiver archivedDataWithObject:@[queued]];
  id storage = OCMProtocolMock(@protocol(QNLocalStorage));
  _client.localStorage = storage;
  OCMStub([storage loadObjectForKey:kStoredRequestsKey]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSData *value = archive;
    [invocation setReturnValue:&value];
  });
  OCMStub([storage storeObject:OCMOCK_ANY forKey:kStoredRequestsKey]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSData *value;
    [invocation getArgument:&value atIndex:2];
    archive = value;
  });

  id transport = OCMPartialMock(_client);
  OCMExpect([transport dataTaskWithRequest:queued completion:nil]).andDo(^(NSInvocation *invocation) {
    XCTAssertEqualObjects([QNKeyedArchiver unarchiveObjectWithData:archive], (@[queued]));
    [self.client storeRequestIfNeeded:next];
  });

  [_client processStoredRequests];
  OCMVerifyAll(transport);
  XCTAssertEqualObjects([QNKeyedArchiver unarchiveObjectWithData:archive], (@[next]));
  [transport stopMocking];
}

- (void)testAnEmptyReceiptCannotReplaceAValidPurchaseRetry {
  [self assertEmptyReceiptDoesNotReplacePersistedReceiptInLegacyQueue:NO];
}

- (void)testAnEmptyReceiptCannotReplaceALegacyPurchaseRetry {
  [self assertEmptyReceiptDoesNotReplacePersistedReceiptInLegacyQueue:YES];
}

- (void)testReplacingAStoredReceiptRetainsThePreviousReceiptUntilAcknowledgment {
  [self assertReplacingAStoredReceiptRetainsThePreviousReceiptOnTerminalError:NO];
}

- (void)testLiveStoreKitPurchaseKeepsItsAlternateAfterATerminalResponse {
  [self assertReplacingAStoredReceiptRetainsThePreviousReceiptOnTerminalError:YES];
}

- (void)assertReplacingAStoredReceiptRetainsThePreviousReceiptOnTerminalError:(BOOL)terminalResponse {
  NSMutableURLRequest *first = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:@"https://example.test/v1/user/purchase"]];
  first.HTTPBody = [NSJSONSerialization dataWithJSONObject:@{
    @"q_uid": @"original_uid", @"receipt": @"first", @"purchase": @{@"transaction_id": @"transaction"}
  } options:0 error:nil];
  NSMutableURLRequest *second = [first mutableCopy];
  second.HTTPBody = [NSJSONSerialization dataWithJSONObject:@{
    @"q_uid": @"original_uid", @"receipt": @"second", @"purchase": @{@"transaction_id": @"transaction"}
  } options:0 error:nil];
  __block NSData *keyed = [QNKeyedArchiver archivedDataWithObject:@{@"transaction": first}];
  __block NSData *legacy;
  id storage = OCMProtocolMock(@protocol(QNLocalStorage));
  _client.localStorage = storage;
  OCMStub([storage loadObjectForKey:kKeyQUserDefaultsStoredPurchasesRequests]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSData *value = keyed;
    [invocation setReturnValue:&value];
  });
  OCMStub([storage storeObject:OCMOCK_ANY forKey:kKeyQUserDefaultsStoredPurchasesRequests]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSData *value;
    [invocation getArgument:&value atIndex:2];
    keyed = value;
  });
  OCMStub([storage loadObjectForKey:kStoredRequestsKey]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSData *value = legacy;
    [invocation setReturnValue:&value];
  });
  OCMStub([storage storeObject:OCMOCK_ANY forKey:kStoredRequestsKey]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSData *value;
    [invocation getArgument:&value atIndex:2];
    legacy = value;
  });
  __block void (^networkReply)(NSData *, NSURLResponse *, NSError *);
  __block NSError *outcome;
  NSURLRequest *submitted;
  if (terminalResponse) {
    [_client setBaseURL:@"https://example.test/"];
    [_client setUserID:@"original_uid"];
    OCMStub([_mockRequestSerializer addTryCountToHeader:OCMOCK_ANY request:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
      __unsafe_unretained NSURLRequest *request;
      [invocation getArgument:&request atIndex:3];
      [invocation setReturnValue:&request];
    });
    OCMStub([_mockSession dataTaskWithRequest:OCMOCK_ANY completionHandler:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
      __unsafe_unretained void (^reply)(NSData *, NSURLResponse *, NSError *);
      [invocation getArgument:&reply atIndex:3];
      networkReply = [reply copy];
    });
    submitted = [_client purchaseRequestWith:@{@"receipt": @"second", @"purchase": @{@"transaction_id": @"transaction"}}
                               requestTrigger:QONRequestTriggerPurchase
                                   completion:^(NSDictionary *response, NSError *error) { outcome = error; }];
  } else {
    [_client storeRequestForRetry:second transactionId:@"transaction"];
    submitted = second;
  }
  NSURLRequest *current = [QNKeyedArchiver unarchiveObjectWithData:keyed][@"transaction"];
  NSArray<NSURLRequest *> *alternates = [QNKeyedArchiver unarchiveObjectWithData:legacy];
  XCTAssertEqualObjects(current.HTTPBody, submitted.HTTPBody);
  XCTAssertEqual(alternates.count, 1u);
  XCTAssertEqualObjects(alternates.firstObject.HTTPBody, first.HTTPBody);
  if (terminalResponse) {
    NSArray *mixedLegacy = [alternates arrayByAddingObject:@"invalid-legacy-entry"];
    legacy = [QNKeyedArchiver archivedDataWithObject:mixedLegacy];
    XCTAssertNotNil(networkReply);
    if (networkReply) {
      NSHTTPURLResponse *forbidden = [[NSHTTPURLResponse alloc] initWithURL:submitted.URL statusCode:403
                                                               HTTPVersion:@"HTTP/1.1" headerFields:nil];
      networkReply(nil, forbidden, nil);
    }
    XCTAssertEqual(outcome.code, 403);
    XCTAssertTrue([outcome.userInfo[kPurchaseRetryRetainedErrorKey] boolValue]);
    NSURLRequest *promoted = [QNKeyedArchiver unarchiveObjectWithData:keyed][@"transaction"];
    XCTAssertEqualObjects(promoted.HTTPBody, first.HTTPBody);
    [_client processStoredRequests];
    OCMVerify(times(1), [_mockSession dataTaskWithRequest:OCMOCK_ANY completionHandler:OCMOCK_ANY]);
    NSURLRequest *stillPending = [QNKeyedArchiver unarchiveObjectWithData:keyed][@"transaction"];
    XCTAssertEqualObjects(stillPending.HTTPBody, first.HTTPBody);
    return;
  }
  [_client removeStoredPurchaseRequest:second transactionId:@"transaction"];
  XCTAssertNil([QNKeyedArchiver unarchiveObjectWithData:keyed][@"transaction"]);
  XCTAssertNil(legacy);
}

- (void)testLegacyMigrationRecoversAUsableReceiptForTheFirstOwner {
  [self assertLegacyMigrationPreservesTheReceiptWithFirstReceipt:nil terminalFallback:NO];
}

- (void)testLegacyMigrationRetriesWithADistinctReceiptOfTheFirstOwner {
  [self assertLegacyMigrationPreservesTheReceiptWithFirstReceipt:@"stale-receipt" terminalFallback:NO];
}

- (void)testTerminalFallbackDoesNotClearAPrimaryReceiptThatFailedTemporarily {
  [self assertLegacyMigrationPreservesTheReceiptWithFirstReceipt:@"initial-receipt" terminalFallback:YES];
}

- (void)assertLegacyMigrationPreservesTheReceiptWithFirstReceipt:(NSString *)firstReceipt terminalFallback:(BOOL)terminalFallback {
  NSURL *url = [NSURL URLWithString:@"https://example.test/v1/user/purchase"];
  NSDictionary *purchase = @{@"transaction_id": @"transaction"};
  NSMutableURLRequest *empty = [NSMutableURLRequest requestWithURL:url];
  NSMutableDictionary *firstBody = [@{@"q_uid": @"first_uid", @"purchase": purchase} mutableCopy];
  if (firstReceipt) {
    firstBody[@"receipt"] = firstReceipt;
  }
  empty.HTTPBody = [NSJSONSerialization dataWithJSONObject:firstBody options:0 error:nil];
  NSMutableURLRequest *other = [empty mutableCopy];
  other.HTTPBody = [NSJSONSerialization dataWithJSONObject:@{@"q_uid": @"other_uid", @"purchase": purchase,
    @"receipt": @"different-owner-receipt"} options:0 error:nil];
  NSMutableURLRequest *usable = [empty mutableCopy];
  usable.HTTPBody = [NSJSONSerialization dataWithJSONObject:@{@"q_uid": @"first_uid", @"purchase": purchase,
    @"receipt": @"first-owner-receipt"} options:0 error:nil];
  NSMutableURLRequest *newer = [empty mutableCopy];
  newer.HTTPBody = [NSJSONSerialization dataWithJSONObject:@{@"q_uid": @"first_uid", @"purchase": purchase,
    @"receipt": @"newer-unconfirmed-receipt"} options:0 error:nil];
  __block NSData *legacy = [QNKeyedArchiver archivedDataWithObject:firstReceipt ? @[empty, other, usable, newer] : @[empty, other, usable]];
  __block NSData *keyed = [QNKeyedArchiver archivedDataWithObject:@{@"transaction": empty}];
  id storage = OCMProtocolMock(@protocol(QNLocalStorage));
  _client.localStorage = storage;
  OCMStub([storage loadObjectForKey:kStoredRequestsKey]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSData *value = legacy;
    [invocation setReturnValue:&value];
  });
  OCMStub([storage storeObject:OCMOCK_ANY forKey:kStoredRequestsKey]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSData *value;
    [invocation getArgument:&value atIndex:2];
    legacy = value;
  });
  OCMStub([storage loadObjectForKey:kKeyQUserDefaultsStoredPurchasesRequests]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSData *value = keyed;
    [invocation setReturnValue:&value];
  });
  OCMStub([storage storeObject:OCMOCK_ANY forKey:kKeyQUserDefaultsStoredPurchasesRequests]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSData *value;
    [invocation getArgument:&value atIndex:2];
    keyed = value;
  });
  id transport = OCMPartialMock(_client);
  NSMutableArray<NSURLRequest *> *sent = [NSMutableArray new];
  NSMutableArray<QNAPIClientDictCompletionHandler> *replies = [NSMutableArray new];
  OCMStub([transport dataTaskWithRequest:OCMOCK_ANY completion:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSURLRequest *request;
    [invocation getArgument:&request atIndex:2];
    [sent addObject:request];
    __unsafe_unretained QNAPIClientDictCompletionHandler reply;
    [invocation getArgument:&reply atIndex:3];
    [replies addObject:[reply copy]];
  });
  [_client processStoredRequests];
  XCTAssertEqual(sent.count, 1u);
  XCTAssertEqualObjects(sent.firstObject.HTTPBody, firstReceipt ? empty.HTTPBody : usable.HTTPBody);
  if (firstReceipt) {
    NSArray<NSURLRequest *> *fallbacks = [QNKeyedArchiver unarchiveObjectWithData:legacy];
    XCTAssertEqual(fallbacks.count, 2u);
    XCTAssertEqualObjects(fallbacks.firstObject.HTTPBody, usable.HTTPBody);
    XCTAssertEqualObjects(fallbacks.lastObject.HTTPBody, newer.HTTPBody);
    NSError *unconfirmed = terminalFallback ? [NSError errorWithDomain:QonversionErrorDomain code:500 userInfo:nil] :
      [QONErrors errorWithQONErrorCode:QONErrorCodeResponseParsingFailed];
    if (replies.count > 0) {
      replies[0](nil, unconfirmed);
    }
    XCTAssertEqual(sent.count, 2u);
    XCTAssertEqualObjects(sent.lastObject.HTTPBody, newer.HTTPBody);
    if (terminalFallback) {
      if (replies.count > 1) {
        replies[1](nil, [NSError errorWithDomain:QonversionErrorDomain code:403 userInfo:nil]);
      }
      XCTAssertEqual(sent.count, 2u);
      NSURLRequest *pending = [QNKeyedArchiver unarchiveObjectWithData:keyed][@"transaction"];
      NSArray *otherPending = [QNKeyedArchiver unarchiveObjectWithData:legacy];
      NSMutableArray *retainedBodies = [NSMutableArray new];
      for (NSURLRequest *retained in otherPending) {
        [retainedBodies addObject:retained.HTTPBody];
      }
      if (pending.HTTPBody) {
        [retainedBodies addObject:pending.HTTPBody];
      }
      XCTAssertTrue([retainedBodies containsObject:empty.HTTPBody]);
      XCTAssertFalse([retainedBodies containsObject:newer.HTTPBody]);
      [transport stopMocking];
      return;
    }
    if (replies.count > 1) {
      replies[1](nil, unconfirmed);
    }
    XCTAssertEqual(sent.count, 3u);
    XCTAssertEqualObjects(sent.lastObject.HTTPBody, usable.HTTPBody);
  } else {
    XCTAssertNil(legacy);
  }
  NSURLRequest *migrated = [QNKeyedArchiver unarchiveObjectWithData:keyed][@"transaction"];
  XCTAssertEqualObjects(migrated.HTTPBody, usable.HTTPBody);
  QNAPIClientDictCompletionHandler accepted = replies.lastObject;
  if (accepted) {
    accepted(@{@"success": @YES, @"data": @{@"uid": @"first_uid"}}, nil);
  }
  XCTAssertNil(legacy);
  XCTAssertNil([QNKeyedArchiver unarchiveObjectWithData:keyed][@"transaction"]);
  [transport stopMocking];
}

- (void)assertEmptyReceiptDoesNotReplacePersistedReceiptInLegacyQueue:(BOOL)legacy {
  NSURL *url = [NSURL URLWithString:@"https://example.test/v1/user/purchase"];
  NSMutableURLRequest *original = [NSMutableURLRequest requestWithURL:url];
  original.HTTPBody = [NSJSONSerialization dataWithJSONObject:@{
    @"q_uid": @"original_uid", @"receipt": @"valid-receipt", @"purchase": @{@"transaction_id": @"transaction"}
  } options:0 error:nil];
  NSMutableURLRequest *empty = [original mutableCopy];
  empty.HTTPBody = [NSJSONSerialization dataWithJSONObject:@{
    @"q_uid": @"original_uid", @"receipt": @"", @"purchase": @{@"transaction_id": @"transaction"}
  } options:0 error:nil];
  __block NSData *archive = legacy ? nil : [QNKeyedArchiver archivedDataWithObject:@{@"transaction": original}];
  id storage = OCMProtocolMock(@protocol(QNLocalStorage));
  _client.localStorage = storage;
  if (legacy) {
    NSData *legacyArchive = [QNKeyedArchiver archivedDataWithObject:@[original]];
    OCMStub([storage loadObjectForKey:kStoredRequestsKey]).andReturn(legacyArchive);
  }
  OCMStub([storage loadObjectForKey:kKeyQUserDefaultsStoredPurchasesRequests]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSData *value = archive;
    [invocation setReturnValue:&value];
  });
  OCMStub([storage storeObject:OCMOCK_ANY forKey:kKeyQUserDefaultsStoredPurchasesRequests]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSData *value;
    [invocation getArgument:&value atIndex:2];
    archive = value;
  });

  [_client storeRequestForRetry:empty transactionId:@"transaction"];

  NSURLRequest *pending = [QNKeyedArchiver unarchiveObjectWithData:archive][@"transaction"];
  XCTAssertEqualObjects(pending.HTTPBody, original.HTTPBody);
}

- (void)testPurchaseReplayWaitsForRetryAfterAndResendsInTheSameSession {
  [self assertPurchaseReplayWithStatus:429 retainsRequest:YES includesBody:YES];
}

- (void)testStartupReplayWaitsForThePersistedPurchaseDeadline {
  NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:@"https://example.test/v1/user/purchase"]];
  request.HTTPMethod = @"POST";
  request.HTTPBody = [NSJSONSerialization dataWithJSONObject:@{
    @"q_uid": @"original_uid", @"purchase": @{@"transaction_id": @"transaction"}
  } options:0 error:nil];
  id storage = OCMProtocolMock(@protocol(QNLocalStorage));
  _client.localStorage = storage;
  NSData *archive = [QNKeyedArchiver archivedDataWithObject:@{@"transaction": request}];
  OCMStub([storage loadObjectForKey:kKeyQUserDefaultsStoredPurchasesRequests]).andReturn(archive);
  NSString *retryDeadlineKey = @"com.qonversion.keys.purchaseRetryDeadlines";
  __block NSDate *clock = [NSDate dateWithTimeIntervalSince1970:1000];
  NSDate *retryDate = [clock dateByAddingTimeInterval:120];
  OCMStub([storage loadObjectForKey:retryDeadlineKey]).andReturn(@{@"transaction": retryDate});
  OCMExpect([storage storeObject:nil forKey:retryDeadlineKey]);
  id client = OCMPartialMock(_client);
  OCMStub([client purchaseRetryDate]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSDate *value = clock;
    [invocation setReturnValue:&value];
  });
  __block dispatch_block_t scheduledReplay;
  __block NSUInteger schedules = 0;
  OCMStub([client schedulePurchaseRetry:OCMOCK_ANY afterDelay:0]).ignoringNonObjectArgs().andDo(^(NSInvocation *invocation) {
    __unsafe_unretained dispatch_block_t retry;
    [invocation getArgument:&retry atIndex:2];
    scheduledReplay = [retry copy];
    NSTimeInterval delay;
    [invocation getArgument:&delay atIndex:3];
    XCTAssertEqual(delay, 120);
    schedules++;
  });
  OCMStub([_mockRequestSerializer addTryCountToHeader:OCMOCK_ANY request:request]).andReturn(request);
  [_client processStoredRequests];
  [_client processStoredRequests];
  OCMVerify(never(), [_mockSession dataTaskWithRequest:OCMOCK_ANY completionHandler:OCMOCK_ANY]);
  XCTAssertEqual(schedules, 1u);
  XCTAssertNotNil(scheduledReplay);
  clock = retryDate;
  if (scheduledReplay) {
    scheduledReplay();
  }
  OCMVerify(times(1), [_mockSession dataTaskWithRequest:request completionHandler:OCMOCK_ANY]);
  OCMVerifyAll(storage);
  [client stopMocking];
}

- (void)testLivePurchaseUsesItsSavedReceiptWhenTheCurrentReceiptIsEmpty {
  [_client setBaseURL:@"https://example.test/"];
  [_client setUserID:@"original_uid"];
  NSDictionary *purchase = @{@"transaction_id": @"transaction"};
  NSMutableURLRequest *archived = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:@"https://example.test/v1/user/purchase"]];
  archived.HTTPMethod = @"POST";
  archived.HTTPBody = [NSJSONSerialization dataWithJSONObject:@{
    @"q_uid": @"original_uid", @"client_uid": @"original_uid", @"purchase": purchase, @"receipt": @"stored-receipt"
  } options:0 error:nil];
  id storage = OCMProtocolMock(@protocol(QNLocalStorage));
  _client.localStorage = storage;
  NSData *archive = [QNKeyedArchiver archivedDataWithObject:@{@"transaction": archived}];
  OCMStub([storage loadObjectForKey:kKeyQUserDefaultsStoredPurchasesRequests]).andReturn(archive);
  OCMStub([_mockRequestSerializer addTryCountToHeader:OCMOCK_ANY request:archived]).andReturn(archived);
  OCMExpect([_mockSession dataTaskWithRequest:archived completionHandler:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSURLRequest *sent;
    [invocation getArgument:&sent atIndex:2];
    XCTAssertEqualObjects(sent.HTTPBody, archived.HTTPBody);
  });
  NSURLRequest *submitted = [_client purchaseRequestWith:@{@"purchase": purchase, @"receipt": @""}
                                          requestTrigger:QONRequestTriggerPurchase
                                              completion:^(NSDictionary *response, NSError *error) {}];
  XCTAssertEqualObjects(submitted.HTTPBody, archived.HTTPBody);
  OCMVerifyAll(_mockSession);
}

- (void)testLegacyMigrationKeepsTheIndexedOwnerAndRetiresConflictsAfterAcknowledgement {
  [self assertLegacyMigrationSeparatesConflictingReceiptsWithConfirmedIndexedOwner:YES accepted:YES];
}

- (void)testRejectedLegacyPurchaseDoesNotReplayAConflictingIndexedOwner {
  [self assertLegacyMigrationSeparatesConflictingReceiptsWithConfirmedIndexedOwner:NO accepted:NO];
}

- (void)assertLegacyMigrationSeparatesConflictingReceiptsWithConfirmedIndexedOwner:(BOOL)confirmedIndexedOwner
                                                                         accepted:(BOOL)accepted {
  NSMutableURLRequest *indexedRequest = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:@"https://example.test/v1/user/purchase"]];
  indexedRequest.HTTPBody = [NSJSONSerialization dataWithJSONObject:@{
    @"q_uid": @"indexed_uid", @"receipt": @"indexed-receipt", @"purchase": @{@"transaction_id": @"transaction"}
  } options:0 error:nil];
  NSMutableURLRequest *legacyRequest = [indexedRequest mutableCopy];
  legacyRequest.HTTPBody = [NSJSONSerialization dataWithJSONObject:@{
    @"q_uid": @"legacy_uid", @"receipt": @"legacy-receipt", @"purchase": @{@"transaction_id": @"transaction"}
  } options:0 error:nil];
  NSString *conflictsKey = @"com.qonversion.keys.conflictingPurchaseRequests";
  NSMutableDictionary<NSString *, id> *storageValues = [@{
    kKeyQUserDefaultsStoredPurchasesRequests: [QNKeyedArchiver archivedDataWithObject:@{@"transaction": indexedRequest}],
    kStoredRequestsKey: [QNKeyedArchiver archivedDataWithObject:@[legacyRequest]]
  } mutableCopy];
  if (confirmedIndexedOwner) {
    storageValues[@"com.qonversion.keys.acknowledgedPurchaseOwners"] = @{@"transaction": @"indexed_uid"};
  }
  NSURLRequest *selectedRequest = confirmedIndexedOwner ? indexedRequest : legacyRequest;
  NSURLRequest *conflictingRequest = confirmedIndexedOwner ? legacyRequest : indexedRequest;
  NSString *selectedOwner = confirmedIndexedOwner ? @"indexed_uid" : @"legacy_uid";
  id storage = OCMProtocolMock(@protocol(QNLocalStorage));
  _client.localStorage = storage;
  OCMStub([storage loadObjectForKey:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSString *key;
    [invocation getArgument:&key atIndex:2];
    __unsafe_unretained id value = storageValues[key];
    [invocation setReturnValue:&value];
  });
  OCMStub([storage storeObject:OCMOCK_ANY forKey:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained id value;
    __unsafe_unretained NSString *key;
    [invocation getArgument:&value atIndex:2];
    [invocation getArgument:&key atIndex:3];
    storageValues[key] = value;
  });
  id transport = OCMPartialMock(_client);
  __block QNAPIClientDictCompletionHandler respond;
  __block NSUInteger sends = 0;
  OCMStub([transport dataTaskWithRequest:OCMOCK_ANY completion:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSURLRequest *request;
    __unsafe_unretained QNAPIClientDictCompletionHandler callback;
    [invocation getArgument:&request atIndex:2];
    [invocation getArgument:&callback atIndex:3];
    XCTAssertEqualObjects(request.HTTPBody, selectedRequest.HTTPBody);
    respond = [callback copy];
    sends++;
  });

  XCTAssertEqualObjects([_client storedPurchaseOwnerForTransactionId:@"transaction"], selectedOwner);
  [_client processStoredRequests];
  XCTAssertEqual(sends, 1u);
  XCTAssertNil(storageValues[kStoredRequestsKey]);
  NSArray<NSURLRequest *> *conflicts = [QNKeyedArchiver unarchiveObjectWithData:storageValues[conflictsKey]][@"transaction"];
  XCTAssertEqual(conflicts.count, 1u);
  XCTAssertEqualObjects(conflicts.firstObject.HTTPBody, conflictingRequest.HTTPBody);
  XCTAssertNotNil(respond);
  if (respond) {
    if (accepted) {
      respond(@{@"success": @YES, @"data": @{@"uid": selectedOwner}}, nil);
    } else {
      respond(nil, [NSError errorWithDomain:QonversionErrorDomain code:403 userInfo:nil]);
    }
  }

  [_client processStoredRequests];
  XCTAssertEqual(sends, 1u);
  XCTAssertNil([QNKeyedArchiver unarchiveObjectWithData:storageValues[kKeyQUserDefaultsStoredPurchasesRequests]][@"transaction"]);
  if (accepted) {
    XCTAssertEqualObjects([_client acknowledgedPurchaseOwnerForTransactionID:@"transaction"], selectedOwner);
    XCTAssertNil(storageValues[conflictsKey]);
  } else {
    XCTAssertNotNil(storageValues[conflictsKey]);
  }
  [transport stopMocking];
}

- (void)testVerifiedStoreKit2OwnerReplacesADifferentUnconfirmedArchivedOwner {
  [_client setBaseURL:@"https://example.test/"];
  NSMutableURLRequest *old = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:@"https://example.test/v1/user/purchase"]];
  old.HTTPBody = [NSJSONSerialization dataWithJSONObject:@{
    @"q_uid": @"unconfirmed_uid", @"receipt": @"retained-receipt", @"purchase": @{@"transaction_id": @"transaction"}
  } options:0 error:nil];
  NSMutableDictionary<NSString *, id> *storageValues = [@{
    kKeyQUserDefaultsStoredPurchasesRequests: [QNKeyedArchiver archivedDataWithObject:@{@"transaction": old}],
    kStoreKitTransactionOwners: @{@"transaction": @"recorded_uid"}
  } mutableCopy];
  id storage = OCMProtocolMock(@protocol(QNLocalStorage));
  _client.localStorage = storage;
  OCMStub([storage loadObjectForKey:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSString *key;
    [invocation getArgument:&key atIndex:2];
    __unsafe_unretained id value = storageValues[key];
    [invocation setReturnValue:&value];
  });
  OCMStub([storage storeObject:OCMOCK_ANY forKey:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained id value;
    __unsafe_unretained NSString *key;
    [invocation getArgument:&value atIndex:2];
    [invocation getArgument:&key atIndex:3];
    storageValues[key] = value;
  });
  id transport = OCMPartialMock(_client);
  OCMReject([transport dataTaskWithRequest:OCMOCK_ANY completion:OCMOCK_ANY]);
  __block QNAPIClientDictCompletionHandler respond;
  OCMExpect([transport processDictRequest:OCMOCK_ANY completion:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained QNAPIClientDictCompletionHandler reply;
    [invocation getArgument:&reply atIndex:3];
    respond = [reply copy];
  });
  [_client processStoredRequests];
  QONStoreKit2PurchaseModel *model = [QONStoreKit2PurchaseModel new];
  model.transactionId = @"transaction";
  __block NSUInteger callbacks = 0;
  NSURLRequest *submitted = [_client handlePurchase:model receipt:@"current-receipt" userID:@"recorded_uid"
                                    requestTrigger:QONRequestTriggerHandleStoreKit2Transactions
                                        completion:^(NSDictionary *response, NSError *error) {
    XCTAssertNil(error);
    callbacks++;
  }];
  NSDictionary *payload = [NSJSONSerialization JSONObjectWithData:submitted.HTTPBody ?: [NSData data] options:0 error:nil];
  XCTAssertEqualObjects(payload[@"q_uid"], @"recorded_uid");
  XCTAssertEqualObjects(payload[@"client_uid"], @"recorded_uid");
  NSString *conflictsKey = @"com.qonversion.keys.conflictingPurchaseRequests";
  NSArray<NSURLRequest *> *conflicts = [QNKeyedArchiver unarchiveObjectWithData:storageValues[conflictsKey]][@"transaction"];
  XCTAssertEqualObjects(conflicts.firstObject.HTTPBody, old.HTTPBody);
  XCTAssertEqual(callbacks, 0u);
  XCTAssertNotNil(respond);
  if (respond) {
    respond(@{@"success": @YES, @"data": @{@"uid": @"recorded_uid"}}, nil);
  }
  XCTAssertEqual(callbacks, 1u);
  XCTAssertEqualObjects([_client acknowledgedPurchaseOwnerForTransactionID:@"transaction"], @"recorded_uid");
  XCTAssertNil(storageValues[conflictsKey]);
  OCMVerifyAll(transport);
  [transport stopMocking];
}

- (void)testOwnerlessLegacyReceiptSurvivesAnUnconfirmedReplay {
  NSMutableURLRequest *saved = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:@"https://example.test/v1/user/purchase"]];
  saved.HTTPBody = [NSJSONSerialization dataWithJSONObject:@{
    @"receipt": @"retained-receipt", @"purchase": @{@"transaction_id": @"transaction"}
  } options:0 error:nil];
  __block NSData *legacy = [QNKeyedArchiver archivedDataWithObject:@[saved]];
  __block NSData *archive;
  id storage = OCMProtocolMock(@protocol(QNLocalStorage));
  _client.localStorage = storage;
  OCMStub([storage loadObjectForKey:kStoredRequestsKey]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSData *value = legacy;
    [invocation setReturnValue:&value];
  });
  OCMStub([storage storeObject:nil forKey:kStoredRequestsKey]).andDo(^(NSInvocation *invocation) { legacy = nil; });
  OCMStub([storage loadObjectForKey:kKeyQUserDefaultsStoredPurchasesRequests]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSData *value = archive;
    [invocation setReturnValue:&value];
  });
  OCMStub([storage storeObject:OCMOCK_ANY forKey:kKeyQUserDefaultsStoredPurchasesRequests]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSData *value;
    [invocation getArgument:&value atIndex:2];
    archive = value;
  });
  id transport = OCMPartialMock(_client);
  __block QNAPIClientDictCompletionHandler respond;
  OCMStub([transport dataTaskWithRequest:OCMOCK_ANY completion:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained QNAPIClientDictCompletionHandler reply;
    [invocation getArgument:&reply atIndex:3];
    respond = [reply copy];
  });

  [_client processStoredRequests];
  XCTAssertNotNil(respond);
  if (respond) {
    respond(@{}, nil);
  }
  NSURLRequest *pending = [QNKeyedArchiver unarchiveObjectWithData:archive][@"transaction"];
  XCTAssertEqualObjects(pending.HTTPBody, saved.HTTPBody);

  respond = nil;
  [_client processStoredRequests];
  XCTAssertNotNil(respond);
  if (respond) {
    respond(nil, [NSError errorWithDomain:QonversionErrorDomain code:403 userInfo:nil]);
  }
  pending = [QNKeyedArchiver unarchiveObjectWithData:archive][@"transaction"];
  XCTAssertEqualObjects(pending.HTTPBody, saved.HTTPBody);
  XCTAssertNil([_client acknowledgedPurchaseOwnerForTransactionID:@"transaction"]);
  [transport stopMocking];
}

- (void)testArchivedOwnerMismatchCancelsLivePurchaseWithoutSendingAnotherReceipt {
  [_client setBaseURL:@"https://example.test/"];
  [_client setUserID:@"other_uid"];
  NSMutableURLRequest *saved = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:@"https://example.test/v1/user/purchase"]];
  saved.HTTPBody = [NSJSONSerialization dataWithJSONObject:@{
    @"q_uid": @"original_uid", @"receipt": @"confirmed-receipt", @"purchase": @{@"transaction_id": @"transaction"}
  } options:0 error:nil];
  NSData *archive = [QNKeyedArchiver archivedDataWithObject:@{@"transaction": saved}];
  id storage = OCMProtocolMock(@protocol(QNLocalStorage));
  _client.localStorage = storage;
  OCMStub([storage loadObjectForKey:kKeyQUserDefaultsStoredPurchasesRequests]).andReturn(archive);
  OCMReject([storage storeObject:OCMOCK_ANY forKey:kKeyQUserDefaultsStoredPurchasesRequests]);
  id transport = OCMPartialMock(_client);
  OCMReject([transport processDictRequest:OCMOCK_ANY completion:OCMOCK_ANY]);
  XCTestExpectation *cancelled = [self expectationWithDescription:@"The archive owner blocks the mismatched live request"];
  [_client purchaseRequestWith:@{@"purchase": @{@"transaction_id": @"transaction"}, @"receipt": @"different-receipt"}
                 requestTrigger:QONRequestTriggerPurchase
                     completion:^(NSDictionary *response, NSError *error) {
    XCTAssertNil(response);
    XCTAssertEqual(error.code, NSURLErrorCancelled);
    [cancelled fulfill];
  }];
  [self waitForExpectationsWithTimeout:1 handler:nil];
  XCTAssertEqualObjects([_client storedPurchaseOwnerForTransactionId:@"transaction"], @"original_uid");
  OCMVerifyAll(transport);
  [transport stopMocking];
}

- (void)testLivePurchasePersistsAcceptedOwnerBeforeRemovingItsReceipt {
  [_client setBaseURL:@"https://example.test/"];
  [_client setUserID:@"original_uid"];
  id storage = OCMProtocolMock(@protocol(QNLocalStorage));
  _client.localStorage = storage;
  NSString *acknowledgedKey = @"com.qonversion.keys.acknowledgedPurchaseOwners";
  __block NSDictionary *owners;
  __block NSData *archive;
  OCMStub([storage loadObjectForKey:acknowledgedKey]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSDictionary *value = owners;
    [invocation setReturnValue:&value];
  });
  OCMStub([storage storeObject:OCMOCK_ANY forKey:acknowledgedKey]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSDictionary *value;
    [invocation getArgument:&value atIndex:2];
    owners = [value copy];
  });
  OCMStub([storage loadObjectForKey:kKeyQUserDefaultsStoredPurchasesRequests]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSData *value = archive;
    [invocation setReturnValue:&value];
  });
  OCMStub([storage storeObject:OCMOCK_ANY forKey:kKeyQUserDefaultsStoredPurchasesRequests]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSData *value;
    [invocation getArgument:&value atIndex:2];
    if (![QNKeyedArchiver unarchiveObjectWithData:value][@"transaction"]) {
      XCTAssertEqualObjects(owners[@"transaction"], @"original_uid");
    }
    archive = value;
  });
  id transport = OCMPartialMock(_client);
  NSDictionary *accepted = @{@"success": @YES, @"data": @{@"uid": @"original_uid"}};
  __block QNAPIClientDictCompletionHandler respond;
  OCMExpect([transport processDictRequest:OCMOCK_ANY completion:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained QNAPIClientDictCompletionHandler reply;
    [invocation getArgument:&reply atIndex:3];
    respond = [reply copy];
  });
  __block NSUInteger callbacks = 0;
  [_client purchaseRequestWith:@{@"purchase": @{@"transaction_id": @"transaction"}, @"receipt": @"accepted-receipt"}
                requestTrigger:QONRequestTriggerPurchase
                    completion:^(NSDictionary *response, NSError *error) {
    XCTAssertNil(error);
    XCTAssertEqualObjects(response, accepted);
    callbacks++;
  }];
  XCTAssertEqual(callbacks, 0u);
  NSURLRequest *pending = [QNKeyedArchiver unarchiveObjectWithData:archive][@"transaction"];
  NSDictionary *payload = [NSJSONSerialization JSONObjectWithData:pending.HTTPBody ?: [NSData data] options:0 error:nil];
  XCTAssertEqualObjects(payload[@"receipt"], @"accepted-receipt");
  XCTAssertNil(owners[@"transaction"]);
  XCTAssertNotNil(respond);
  if (respond) {
    respond(accepted, nil);
  }
  XCTAssertEqual(callbacks, 1u);
  XCTAssertNil([_client storedPurchaseOwnerForTransactionId:@"transaction"]);
  QNAPIClient *restarted = [QNAPIClient new];
  restarted.localStorage = storage;
  XCTAssertEqualObjects([restarted acknowledgedPurchaseOwnerForTransactionID:@"transaction"], @"original_uid");
  OCMVerifyAll(transport);
  [transport stopMocking];
}

- (void)testPurchaseReplayRemovesTheRequestOnForbiddenResponse {
  [self assertPurchaseReplayWithStatus:403 retainsRequest:NO includesBody:NO];
}

- (void)testPurchaseReplayKeepsTheRequestWhenTheResponseHasNoData {
  [self assertPurchaseReplayWithStatus:200 retainsRequest:YES includesBody:NO];
}

- (void)testPurchaseReplayAutomaticallyRetriesAServiceUnavailableResponse {
  [self assertPurchaseReplayWithStatus:503 retainsRequest:YES includesBody:NO];
}

- (void)testPurchaseReplayKeepsTheRequestWhenItCannotConnectToTheHost {
  [self assertPurchaseReplayWithStatus:0 retainsRequest:YES includesBody:NO];
}

- (void)assertPurchaseReplayWithStatus:(NSInteger)statusCode retainsRequest:(BOOL)retainsRequest includesBody:(BOOL)includesBody {
  NSURL *url = [NSURL URLWithString:@"https://example.test/v1/user/purchase"];
  NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
  request.HTTPMethod = @"POST";
  request.HTTPBody = [NSJSONSerialization dataWithJSONObject:@{
    @"q_uid": @"original_uid", @"purchase": @{@"transaction_id": @"transaction"}
  } options:0 error:nil];
  __block NSData *archive = [QNKeyedArchiver archivedDataWithObject:@{@"transaction": request}];
  id storage = OCMProtocolMock(@protocol(QNLocalStorage));
  _client.localStorage = storage;
  OCMStub([storage loadObjectForKey:kKeyQUserDefaultsStoredPurchasesRequests]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSData *value = archive;
    [invocation setReturnValue:&value];
  });
  OCMStub([storage storeObject:OCMOCK_ANY forKey:kKeyQUserDefaultsStoredPurchasesRequests]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSData *value;
    [invocation getArgument:&value atIndex:2];
    archive = value;
  });
  id mockClient = OCMPartialMock(_client);
  __block NSDate *now = [NSDate dateWithTimeIntervalSince1970:1000];
  OCMStub([mockClient purchaseRetryDate]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSDate *value = now;
    [invocation setReturnValue:&value];
  });
  __block dispatch_block_t scheduledConnectionRetry;
  OCMStub([mockClient scheduleStoredPurchaseRetry:OCMOCK_ANY afterDelay:5]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained dispatch_block_t retry;
    [invocation getArgument:&retry atIndex:2];
    XCTAssertNil([self.client valueForKey:@"purchaseRequestWaiters"][@"transaction"]);
    scheduledConnectionRetry = [retry copy];
  });
  __block dispatch_block_t scheduledRetry;
  OCMStub([mockClient schedulePurchaseRetry:OCMOCK_ANY afterDelay:5]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained dispatch_block_t retry;
    [invocation getArgument:&retry atIndex:2];
    scheduledRetry = [retry copy];
  });
  NSHTTPURLResponse *response = statusCode ? [[NSHTTPURLResponse alloc] initWithURL:url statusCode:statusCode
    HTTPVersion:@"HTTP/1.1" headerFields:@{@"retry-after": @"5"}] : nil;
  NSData *body = [NSJSONSerialization dataWithJSONObject:@{
    @"error": @{@"message": @"Request did not complete", @"code": @"test"},
    @"success": @NO
  } options:0 error:nil];
  OCMStub([_mockRequestSerializer addTryCountToHeader:OCMOCK_ANY request:request]).andReturn(request);
  __block void (^reply)(NSData *, NSURLResponse *, NSError *);
  __block NSUInteger sends = 0;
  OCMStub([_mockSession dataTaskWithRequest:request completionHandler:OCMOCK_ANY])
    .andDo(^(NSInvocation *invocation) {
      __unsafe_unretained NSURLRequest *sent;
      [invocation getArgument:&sent atIndex:2];
      XCTAssertEqualObjects(sent.HTTPBody, request.HTTPBody);
      __unsafe_unretained void (^completion)(NSData *, NSURLResponse *, NSError *);
      [invocation getArgument:&completion atIndex:3];
      reply = [completion copy];
      sends++;
    });

  [_client processStoredRequests];

  XCTAssertEqual(sends, 1u);
  XCTAssertEqualObjects([QNKeyedArchiver unarchiveObjectWithData:archive][@"transaction"], request);
  XCTAssertNotNil(reply);
  if (statusCode == 0) {
    NSError *offline = [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorCannotConnectToHost userInfo:nil];
    for (NSUInteger attempt = 0; attempt < 4; attempt++) {
      void (^attemptReply)(NSData *, NSURLResponse *, NSError *) = reply;
      XCTAssertNotNil(attemptReply);
      if (!attemptReply) {
        break;
      }
      reply = nil;
      attemptReply(nil, nil, offline);
      XCTAssertEqual(sends, MIN(attempt + 2, 4));
    }
    XCTAssertEqual(sends, 4u);
  } else if (reply) {
    reply(includesBody ? body : nil, response, nil);
  }
  NSDictionary *remaining = [QNKeyedArchiver unarchiveObjectWithData:archive];
  if (retainsRequest) {
    XCTAssertEqualObjects(remaining[@"transaction"], request);
    XCTAssertEqualObjects([_client storedPurchaseOwnerForTransactionId:@"transaction"], @"original_uid");
  } else {
    XCTAssertNil(remaining[@"transaction"]);
  }
  if (statusCode == 429) {
    XCTAssertNotNil(scheduledRetry);
    [_client processStoredRequests];
    XCTAssertEqual(sends, 1u);
    if (scheduledRetry) {
      now = [now dateByAddingTimeInterval:5];
      reply = nil;
      scheduledRetry();
      XCTAssertEqual(sends, 2u);
      NSData *accepted = [NSJSONSerialization dataWithJSONObject:@{
        @"success": @YES, @"data": @{@"uid": @"original_uid"}
      } options:0 error:nil];
      NSHTTPURLResponse *ok = [[NSHTTPURLResponse alloc] initWithURL:url statusCode:200 HTTPVersion:@"HTTP/1.1" headerFields:nil];
      XCTAssertNotNil(reply);
      if (reply) {
        reply(accepted, ok, nil);
      }
      XCTAssertNil([QNKeyedArchiver unarchiveObjectWithData:archive][@"transaction"]);
    }
  }
  if (statusCode == 0 || statusCode == 503) {
    XCTAssertNotNil(scheduledConnectionRetry);
    if (scheduledConnectionRetry) {
      reply = nil;
      scheduledConnectionRetry();
      XCTAssertEqual(sends, statusCode == 0 ? 5u : 2u);
      NSData *accepted = [NSJSONSerialization dataWithJSONObject:@{
        @"success": @YES, @"data": @{@"uid": @"original_uid"}
      } options:0 error:nil];
      NSHTTPURLResponse *ok = [[NSHTTPURLResponse alloc] initWithURL:url statusCode:200 HTTPVersion:@"HTTP/1.1" headerFields:nil];
      XCTAssertNotNil(reply);
      if (reply) {
        reply(accepted, ok, nil);
      }
      XCTAssertNil([QNKeyedArchiver unarchiveObjectWithData:archive][@"transaction"]);
    }
  }
  [mockClient stopMocking];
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
