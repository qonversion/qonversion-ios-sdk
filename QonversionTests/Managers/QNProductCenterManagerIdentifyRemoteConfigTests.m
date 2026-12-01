//
//  QNProductCenterManagerIdentifyRemoteConfigTests.m
//  QonversionTests
//
//  Copyright © 2026 Qonversion Inc. All rights reserved.
//

#import <XCTest/XCTest.h>
#import <OCMock/OCMock.h>
#import "QNProductCenterManager.h"
#import "QNAPIClient.h"
#import "QNUserInfoService.h"
#import "QNIdentityManager.h"
#import "QNIdentityServiceInterface.h"
#import "QNLocalStorage.h"
#import "QONFallbackService.h"
#import "QONRemoteConfigManager.h"
#import "QNMapper.h"
#import "QNStoreKitService.h"
#import "QONEntitlement.h"
#import "QONProduct.h"
#import "QONPurchaseResult.h"
#import "QNInternalConstants.h"

/*
 * Contract tests for the same-uid identify -> remote config cache
 * invalidation seam (DEV-1236 B4).
 *
 * The first identify for a user does not change the Qonversion uid (the
 * backend attaches the external identity to the existing client row), so the
 * destructive user-switch path never runs. Without an explicit invalidation
 * the host keeps the pre-login targeting evaluation for the rest of the
 * process lifetime. These tests pin:
 *   1. processIdentity resolving to the SAME uid invalidates the remote
 *      configs cache (and does NOT fire the destructive userHasBeenChanged);
 *   2. the invalidation runs BEFORE the pending-request replay — swapping the
 *      two lets the replay hit the still-warm cache, which serves the
 *      pre-identify evaluation and orphans queued completions;
 *   3. an identity error leaves the cache untouched.
 */

@interface QNProductCenterManager (IdentifyRemoteConfigTestPrivate)

@property (nonatomic, assign) BOOL launchingFinished;
@property (nonatomic, strong) NSError *launchError;
@property (nonatomic, strong) QNAPIClient *apiClient;
@property (nonatomic, strong) QONLaunchResult *launchResult;

- (void)processIdentity:(NSString *)identityId;
- (void)handleUserSwitchIfNeededWithResult:(QONLaunchResult *)result;
- (void)handleRestoreCompletedTransactionsFinished;
- (void)handleRestoreCompletedTransactionsFailed:(NSError *)error;
- (void)handlePurchasedTransaction:(SKPaymentTransaction *)transaction forProduct:(SKProduct *)product;
- (void)handleProducts:(NSArray<SKProduct *> *)products;

@end

@interface QNProductCenterManagerIdentifyRemoteConfigTests : XCTestCase

@property (nonatomic, strong) id mockClient;
@property (nonatomic, strong) id mockUserInfoService;
@property (nonatomic, strong) id mockIdentityManager;
@property (nonatomic, strong) id mockRemoteConfigManager;
@property (nonatomic, strong) id mockLocalStorage;
@property (nonatomic, strong) QNProductCenterManager *manager;

@end

@implementation QNProductCenterManagerIdentifyRemoteConfigTests

- (void)setUp {
  [super setUp];

  _mockClient = OCMClassMock([QNAPIClient class]);
  OCMStub([_mockClient shared]).andReturn(_mockClient);

  _mockUserInfoService = OCMProtocolMock(@protocol(QNUserInfoServiceInterface));
  _mockIdentityManager = OCMClassMock([QNIdentityManager class]);
  _mockLocalStorage = OCMProtocolMock(@protocol(QNLocalStorage));
  id mockFallbackService = OCMClassMock([QONFallbackService class]);

  _manager = [[QNProductCenterManager alloc] initWithUserInfoService:_mockUserInfoService
                                                     identityManager:_mockIdentityManager
                                                        localStorage:_mockLocalStorage
                                                     fallbackService:mockFallbackService];

  _mockRemoteConfigManager = OCMClassMock([QONRemoteConfigManager class]);
  _manager.remoteConfigManager = _mockRemoteConfigManager;
}

- (void)tearDown {
  [_mockClient stopMocking];
  // Class mocks swizzle the class for as long as they live — stop them
  // explicitly so tests exercising the real classes in the same process
  // cannot be poisoned by ordering.
  [_mockIdentityManager stopMocking];
  [_mockRemoteConfigManager stopMocking];
  _manager = nil;

  [super tearDown];
}

- (void)testCachedExternalIDOnOriginalUserRetriesIdentify {
  NSString *identityId = @"login";
  OCMStub([_mockUserInfoService obtainCustomIdentityUserID]).andReturn(identityId);
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"installation_uid");
  _manager.launchingFinished = YES;

  [_manager identify:identityId completion:nil];

  OCMVerify([_mockIdentityManager identify:identityId completion:OCMOCK_ANY]);
}

- (void)testIdentifyWaitsUntilReceiptRestoreAdoptsItsUid {
  id store = OCMClassMock([QNStoreKitService class]);
  [_manager setValue:store forKey:@"storeKitService"];
  [_manager setApiClient:_mockClient];
  _manager.launchingFinished = YES;
  __block NSString *uid = @"installation_uid";
  OCMStub([_mockUserInfoService obtainUserID]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSString *value = uid;
    [invocation setReturnValue:&value];
  });
  OCMStub([_mockUserInfoService storeIdentity:@"restored_uid"]).andDo(^(NSInvocation *invocation) {
    uid = @"restored_uid";
  });
  OCMStub(([store receipt:[OCMArg invokeBlockWithArgs:@"synthetic-receipt", nil]]));
  __block QNAPIClientDictCompletionHandler restoreReply;
  OCMStub([_mockClient launchRequest:QONRequestTriggerRestore completion:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained QNAPIClientDictCompletionHandler block;
    [invocation getArgument:&block atIndex:3];
    restoreReply = [block copy];
  });
  __block NSString *identifyUid;
  OCMStub([_mockIdentityManager identify:@"login" completion:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    identifyUid = uid;
  });

  [_manager restoreReceipt:nil];
  [_manager identify:@"login" completion:nil];
  [self waitForIdentityCallbacks];
  XCTAssertNil(identifyUid);
  XCTAssertNotNil(restoreReply);
  if (restoreReply) {
    restoreReply(@{@"success": @YES, @"data": @{@"uid": @"restored_uid"}}, nil);
  }
  [self waitForIdentityCallbacks];
  XCTAssertEqualObjects(identifyUid, @"restored_uid");
  [store stopMocking];
}

- (void)testNewReceiptRestoreDoesNotJoinTheLoggedOutAccountsRestore {
  id store = OCMClassMock([QNStoreKitService class]);
  [_manager setValue:store forKey:@"storeKitService"];
  [_manager setApiClient:_mockClient];
  NSMutableArray<QNStoreKitServiceReceiptFetchWithReceiptCompletionHandler> *receipts = [NSMutableArray new];
  OCMStub([store receipt:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained QNStoreKitServiceReceiptFetchWithReceiptCompletionHandler block;
    [invocation getArgument:&block atIndex:2];
    [receipts addObject:[block copy]];
  });
  __block QNAPIClientDictCompletionHandler launch;
  OCMStub([_mockClient launchRequest:QONRequestTriggerRestore completion:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained QNAPIClientDictCompletionHandler block;
    [invocation getArgument:&block atIndex:3];
    launch = [block copy];
  });
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"installation_uid");
  __block NSUInteger oldCallbacks = 0;
  __block NSUInteger newCallbacks = 0;
  [_manager restoreReceipt:^(NSDictionary *result, NSError *error) {
    oldCallbacks++;
    XCTAssertEqual(error.code, NSURLErrorCancelled);
  }];
  [_manager logout];
  [_manager restoreReceipt:^(NSDictionary *result, NSError *error) {
    newCallbacks++;
    XCTAssertNil(error);
  }];
  XCTAssertEqual(oldCallbacks, 1u);
  XCTAssertEqual(receipts.count, 2u);
  if (receipts.count != 2u) return;

  receipts[0](@"old-receipt");
  [self waitForIdentityCallbacks];
  XCTAssertNil(launch);
  XCTAssertEqual(newCallbacks, 0u);
  receipts[1](@"new-receipt");
  [self waitForIdentityCallbacks];
  XCTAssertNotNil(launch);
  if (launch) {
    launch(@{@"success": @YES, @"data": @{@"uid": @"installation_uid"}}, nil);
    [self waitForIdentityCallbacks];
  }
  XCTAssertEqual(oldCallbacks, 1u);
  XCTAssertEqual(newCallbacks, 1u);
  [store stopMocking];
}

- (void)testEntitlementWaiterReceivesAccessFromTheRestoredUid {
  id store = OCMClassMock([QNStoreKitService class]);
  [_manager setValue:store forKey:@"storeKitService"];
  [_manager setApiClient:_mockClient];
  _manager.launchingFinished = YES;
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"installation_uid");
  OCMStub(([store receipt:[OCMArg invokeBlockWithArgs:@"synthetic-receipt", nil]]));
  NSDictionary *permission = @{@"id": @"premium", @"active": @YES, @"source": @"appstore"};
  NSDictionary *response = @{@"success": @YES, @"data": @{
    @"uid": @"restored_uid", @"timestamp": @1, @"permissions": @[permission]
  }};
  OCMStub(([_mockClient launchRequest:QONRequestTriggerRestore completion:[OCMArg invokeBlockWithArgs:response, [NSNull null], nil]]));

  [_manager restoreReceipt:nil];
  XCTestExpectation *checked = [self expectationWithDescription:@"Entitlements after the UID switch"];
  [_manager checkEntitlements:^(NSDictionary<NSString *, QONEntitlement *> *entitlements, NSError *error) {
    XCTAssertNil(error);
    XCTAssertTrue(entitlements[@"premium"].isActive);
    [checked fulfill];
  }];
  [self waitForExpectationsWithTimeout:1 handler:nil];
  OCMVerify([_mockUserInfoService storeIdentity:@"restored_uid"]);
  [self waitForIdentityCallbacks];
  [store stopMocking];
}

- (void)testFailedReceiptRestoreKeepsTheLastVerifiedEntitlements {
  id store = OCMClassMock([QNStoreKitService class]);
  [_manager setValue:store forKey:@"storeKitService"];
  [_manager setApiClient:_mockClient];
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"installation_uid");
  OCMStub(([store receipt:[OCMArg invokeBlockWithArgs:@"synthetic-receipt", nil]]));
  __block QNAPIClientDictCompletionHandler restoreReply;
  OCMStub([_mockClient launchRequest:QONRequestTriggerRestore completion:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained QNAPIClientDictCompletionHandler block;
    [invocation getArgument:&block atIndex:3];
    restoreReply = [block copy];
  });
  QONLaunchResult *verified = [QONLaunchResult new];
  _manager.launchResult = verified;
  NSDictionary *cached = @{@"premium": [QONEntitlement new]};
  [_manager setValue:cached forKey:@"entitlements"];

  NSError *offline = [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorNotConnectedToInternet userInfo:nil];
  __block BOOL called = NO;
  [_manager restoreReceipt:^(NSDictionary *entitlements, NSError *error) {
    XCTAssertEqualObjects(error, offline);
    called = YES;
  }];
  [self waitForIdentityCallbacks];
  XCTAssertNotNil(restoreReply);
  if (restoreReply) {
    restoreReply(@{@"success": @YES, @"data": @{@"uid": @"installation_uid", @"timestamp": @1}}, offline);
  }
  [self waitForIdentityCallbacks];
  XCTAssertTrue(called);
  XCTAssertEqual(_manager.launchResult, verified);
  XCTAssertEqualObjects([_manager valueForKey:@"entitlements"], cached);
  [store stopMocking];
}

- (void)testNewReceiptRestoreDrainsEntitlementsBeforeAnObsoleteLaunchReplies {
  id store = OCMClassMock([QNStoreKitService class]);
  [_manager setValue:store forKey:@"storeKitService"];
  [_manager setApiClient:_mockClient];
  _manager.launchingFinished = YES;
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"installation_uid");
  OCMStub(([store receipt:[OCMArg invokeBlockWithArgs:@"synthetic-receipt", nil]]));
  NSMutableArray<QNAPIClientDictCompletionHandler> *replies = [NSMutableArray new];
  OCMStub([_mockClient launchRequest:QONRequestTriggerRestore completion:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained QNAPIClientDictCompletionHandler block;
    [invocation getArgument:&block atIndex:3];
    [replies addObject:[block copy]];
  });

  [_manager restoreReceipt:nil];
  [self waitForIdentityCallbacks];
  [_manager logout];
  [_manager restoreReceipt:nil];
  [self waitForIdentityCallbacks];
  XCTAssertEqual(replies.count, 2u);
  if (replies.count != 2u) return;

  __block BOOL checked = NO;
  [_manager checkEntitlements:^(NSDictionary<NSString *, QONEntitlement *> *entitlements, NSError *error) {
    XCTAssertNil(error);
    XCTAssertTrue(entitlements[@"premium"].isActive);
    checked = YES;
  }];
  replies[1](@{@"success": @YES, @"data": @{
    @"uid": @"installation_uid", @"timestamp": @1, @"permissions": @[@{@"id": @"premium", @"active": @YES}]
  }}, nil);
  [self waitForIdentityCallbacks];
  XCTAssertTrue(checked);
  replies[0](@{@"success": @YES, @"data": @{@"uid": @"earlier_uid"}}, nil);
  [self waitForIdentityCallbacks];
  OCMVerify(never(), [_mockUserInfoService storeIdentity:@"earlier_uid"]);
  [store stopMocking];
}

- (void)testEntitlementDrainWaitsIfIdentifyStartsBeforeItTakesTheQueue {
  _manager.launchingFinished = YES;
  [_manager setValue:@{@"old-access": [QONEntitlement new]} forKey:@"entitlements"];
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"installation_uid");
  __block BOOL identityStarted = NO;
  OCMStub([_mockRemoteConfigManager handlePendingRequests]).andDo(^(NSInvocation *invocation) {
    if (!identityStarted) {
      identityStarted = YES;
      [_manager identify:@"login" completion:nil];
    }
  });
  __block BOOL entitlementsDelivered = NO;
  [_manager checkEntitlements:^(NSDictionary *entitlements, NSError *error) {
    entitlementsDelivered = YES;
  }];
  XCTAssertTrue(identityStarted);
  XCTAssertFalse(entitlementsDelivered);
  OCMVerify([_mockIdentityManager identify:@"login" completion:OCMOCK_ANY]);
}

- (void)testInitReplyFromBeforeLogoutCannotReplaceTheLaunchCache {
  __block QNAPIClientDictCompletionHandler reply;
  OCMStub([_mockClient launchRequest:QONRequestTriggerInit completion:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained QNAPIClientDictCompletionHandler block;
    [invocation getArgument:&block atIndex:3];
    reply = [block copy];
  });
  [_manager setApiClient:_mockClient];
  __block BOOL cancelled = NO;
  [_manager launchWithTrigger:QONRequestTriggerInit completion:^(QONLaunchResult *result, NSError *error) {
    cancelled = error.code == NSURLErrorCancelled;
  }];
  [_manager logout];
  QONLaunchResult *current = [QONLaunchResult new];
  [_manager setValue:current forKey:@"launchResult"];
  XCTAssertNotNil(reply);
  if (reply) {
    reply(@{@"success": @YES, @"data": @{@"uid": @"previous_uid", @"timestamp": @1}}, nil);
  }
  XCTAssertTrue(cancelled);
  XCTAssertEqual([_manager valueForKey:@"launchResult"], current);
}

- (void)testProductsStartsANewLaunchAfterLogoutInterruptsInitialization {
  id store = OCMClassMock([QNStoreKitService class]);
  [_manager setValue:store forKey:@"storeKitService"];
  [_manager setApiClient:_mockClient];
  __block QNAPIClientDictCompletionHandler initReply;
  __block QNAPIClientDictCompletionHandler productsReply;
  OCMStub([_mockClient launchRequest:QONRequestTriggerInit completion:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained QNAPIClientDictCompletionHandler block;
    [invocation getArgument:&block atIndex:3];
    initReply = [block copy];
  });
  OCMStub([_mockClient launchRequest:QONRequestTriggerProducts completion:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained QNAPIClientDictCompletionHandler block;
    [invocation getArgument:&block atIndex:3];
    productsReply = [block copy];
  });
  OCMStub([store getLoadedProducts]).andReturn(@[@"loaded"]);
  [_manager launchWithTrigger:QONRequestTriggerInit completion:nil];
  [_manager logout];
  __block NSUInteger callbacks = 0;
  [_manager products:^(NSDictionary *products, NSError *error) {
    XCTAssertNil(error);
    callbacks++;
  }];
  XCTAssertNotNil(productsReply);
  if (initReply) {
    initReply(@{@"success": @YES, @"data": @{@"uid": @"previous_uid"}}, nil);
  }
  XCTAssertEqual(callbacks, 0u);
  if (productsReply) {
    productsReply(@{@"success": @YES, @"data": @{@"uid": @"current_uid"}}, nil);
  }
  XCTAssertEqual(callbacks, 1u);
  [store stopMocking];
}

- (void)testObsoleteProductRetryDoesNotCompleteNewProductsRequests {
  id store = OCMClassMock([QNStoreKitService class]);
  [_manager setValue:store forKey:@"storeKitService"];
  [_manager setApiClient:_mockClient];
  _manager.launchError = [NSError errorWithDomain:@"test" code:42 userInfo:nil];
  OCMStub([store getLoadedProducts]).andReturn(@[@"loaded"]);
  NSMutableArray<QNAPIClientDictCompletionHandler> *replies = [NSMutableArray new];
  OCMStub([_mockClient launchRequest:QONRequestTriggerProducts completion:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained QNAPIClientDictCompletionHandler block;
    [invocation getArgument:&block atIndex:3];
    [replies addObject:[block copy]];
  });
  [_manager products:^(NSDictionary *products, NSError *error) {}];
  [_manager logout];
  __block NSUInteger callbacks = 0;
  [_manager products:^(NSDictionary *products, NSError *error) {
    XCTAssertNil(error);
    callbacks++;
  }];
  XCTAssertEqual(replies.count, 2u);
  if (replies.count == 2u) {
    replies[0](@{@"success": @YES, @"data": @{@"uid": @"previous_uid"}}, nil);
    XCTAssertEqual(callbacks, 0u);
    replies[1](@{@"success": @YES, @"data": @{@"uid": @"current_uid"}}, nil);
  }
  XCTAssertEqual(callbacks, 1u);
  [self waitForIdentityCallbacks];
  [store stopMocking];
}

- (void)testIdentityRefreshCompletesProductsWaitingOnAnObsoleteLaunch {
  id store = OCMClassMock([QNStoreKitService class]);
  [_manager setValue:store forKey:@"storeKitService"];
  [_manager setApiClient:_mockClient];
  _manager.launchingFinished = YES;
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"installation_uid");
  __block NSArray *loadedProducts = @[];
  OCMStub([store getLoadedProducts]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSArray *value = loadedProducts;
    [invocation setReturnValue:&value];
  });
  __block QNIdentityCompletionHandler identityReply;
  OCMStub([_mockIdentityManager identify:@"login" completion:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained QNIdentityCompletionHandler block;
    [invocation getArgument:&block atIndex:3];
    identityReply = [block copy];
  });
  __block QNAPIClientDictCompletionHandler refreshReply;
  OCMStub([_mockClient launchRequest:QONRequestTriggerIdentify completion:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained QNAPIClientDictCompletionHandler block;
    [invocation getArgument:&block atIndex:3];
    refreshReply = [block copy];
  });

  [_manager identify:@"login" completion:nil];
  [_manager launchWithTrigger:QONRequestTriggerInit completion:nil];
  __block NSUInteger callbacks = 0;
  [_manager products:^(NSDictionary *products, NSError *error) {
    XCTAssertNil(error);
    callbacks++;
  }];
  XCTAssertEqual(callbacks, 0u);
  loadedProducts = @[@"loaded"];
  XCTAssertNotNil(identityReply);
  if (identityReply) {
    identityReply(@"linked_uid", nil);
  }
  [self waitForIdentityCallbacks];
  XCTAssertNotNil(refreshReply);
  XCTAssertEqual(callbacks, 0u);
  if (refreshReply) {
    refreshReply(@{@"success": @YES, @"data": @{@"uid": @"linked_uid"}}, nil);
  }
  [self waitForIdentityCallbacks];
  XCTAssertEqual(callbacks, 1u);
  [store stopMocking];
}

- (void)testHistoricalRestoreReplyCannotSwitchTheUidAfterLogout {
  id store = OCMClassMock([QNStoreKitService class]);
  [_manager setValue:store forKey:@"storeKitService"];
  [_manager setApiClient:_mockClient];
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"installation_uid");
  __block QNAPIClientDictCompletionHandler reply;
  OCMStub([_mockClient launchRequest:QONRequestTriggerSyncHistoricalData completion:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained QNAPIClientDictCompletionHandler block;
    [invocation getArgument:&block atIndex:3];
    reply = [block copy];
  });
  __block BOOL cancelled = NO;
  [_manager restoreTransactions:^(NSDictionary *entitlements, NSError *error) {
    cancelled = error.code == NSURLErrorCancelled;
  }];
  [self waitForIdentityCallbacks];
  [_manager handleRestoreCompletedTransactionsFinished];
  [_manager logout];
  XCTAssertNotNil(reply);
  if (reply) {
    reply(@{@"success": @YES, @"data": @{@"uid": @"earlier_uid"}}, nil);
  }
  [self waitForIdentityCallbacks];
  OCMVerify(never(), [_mockUserInfoService storeIdentity:@"earlier_uid"]);
  XCTAssertTrue(cancelled);
  [store stopMocking];
}

- (void)testNewAccountCanRestoreBeforeAnAbandonedStoreKitCallStarts {
  id store = OCMClassMock([QNStoreKitService class]);
  [_manager setValue:store forKey:@"storeKitService"];
  __block NSUInteger restoreCalls = 0;
  OCMStub([store restore]).andDo(^(NSInvocation *invocation) {
    restoreCalls++;
  });
  __block NSUInteger oldCallbacks = 0;
  __block NSUInteger newCallbacks = 0;
  [_manager restoreTransactions:^(NSDictionary *result, NSError *error) {
    XCTAssertEqual(error.code, NSURLErrorCancelled);
    oldCallbacks++;
  }];
  [_manager logout];
  [_manager restoreTransactions:^(NSDictionary *result, NSError *error) {
    XCTAssertEqual(error.code, 42);
    newCallbacks++;
  }];
  XCTAssertEqual(restoreCalls, 0u);
  [self waitForIdentityCallbacks];
  XCTAssertEqual(restoreCalls, 1u);
  XCTAssertEqual(oldCallbacks, 1u);
  XCTAssertEqual(newCallbacks, 0u);
  [_manager handleRestoreCompletedTransactionsFailed:[NSError errorWithDomain:@"test" code:42 userInfo:nil]];
  XCTAssertEqual(newCallbacks, 1u);
  [store stopMocking];
}

- (void)testRestoredTransactionReplyDoesNotCompleteAnotherAccountsRestore {
  id store = OCMClassMock([QNStoreKitService class]);
  [_manager setValue:store forKey:@"storeKitService"];
  [_manager setApiClient:_mockClient];
  OCMStub(([store receipt:[OCMArg invokeBlockWithArgs:@"synthetic-receipt", nil]]));
  SKPaymentTransaction *transaction = OCMClassMock([SKPaymentTransaction class]);
  OCMStub([transaction transactionState]).andReturn(SKPaymentTransactionStateRestored);
  SKProduct *product = OCMClassMock([SKProduct class]);
  OCMStub([product productIdentifier]).andReturn(@"example");
  __block QNAPIClientDictCompletionHandler transactionReply;
  OCMStub([_mockClient purchaseRequestWith:product transaction:transaction receipt:@"synthetic-receipt"
                         purchaseOptions:OCMOCK_ANY requestTrigger:QONRequestTriggerSyncHistoricalData completion:OCMOCK_ANY])
    .andDo(^(NSInvocation *invocation) {
      __unsafe_unretained QNAPIClientDictCompletionHandler block;
      [invocation getArgument:&block atIndex:7];
      transactionReply = [block copy];
    });

  [_manager restoreTransactions:nil];
  [self waitForIdentityCallbacks];
  [_manager handlePurchasedTransaction:transaction forProduct:product];
  [self waitForIdentityCallbacks];
  XCTAssertNotNil(transactionReply);
  [_manager handleRestoreCompletedTransactionsFinished];
  [_manager logout];
  QONLaunchResult *current = [QONLaunchResult new];
  _manager.launchResult = current;
  __block NSUInteger callbacks = 0;
  [_manager restoreTransactions:^(NSDictionary *entitlements, NSError *error) {
    XCTAssertEqual(error.code, 42);
    callbacks++;
  }];
  [self waitForIdentityCallbacks];
  if (transactionReply) {
    transactionReply(@{@"success": @YES, @"data": @{
      @"uid": @"previous_uid", @"timestamp": @1, @"permissions": @[@{@"id": @"premium", @"active": @YES}]
    }}, nil);
  }
  [self waitForIdentityCallbacks];
  XCTAssertEqual(callbacks, 0u);
  XCTAssertEqual(_manager.launchResult, current);
  [_manager handleRestoreCompletedTransactionsFailed:[NSError errorWithDomain:@"test" code:42 userInfo:nil]];
  XCTAssertEqual(callbacks, 1u);
  [store stopMocking];
}

- (void)testQueuedPurchaseDoesNotStartAfterLogout {
  id store = OCMClassMock([QNStoreKitService class]);
  [_manager setValue:store forKey:@"storeKitService"];
  QONProduct *product = [QONProduct new];
  product.storeID = @"example";
  OCMReject([store purchase:@"example" options:OCMOCK_ANY identityId:OCMOCK_ANY]);
  __block NSUInteger callbacks = 0;
  [_manager purchaseWithResult:product options:nil completion:^(QONPurchaseResult *result) {
    XCTAssertEqual(result.error.code, NSURLErrorCancelled);
    callbacks++;
  }];
  XCTAssertEqual(callbacks, 0u);
  [_manager logout];
  [_manager handleProducts:@[]];
  XCTAssertEqual(callbacks, 1u);
  OCMVerifyAll(store);
  [store stopMocking];
}

- (void)testNewAccountCanRestoreWhilePreviousHistoricalRequestIsStillPending {
  id store = OCMClassMock([QNStoreKitService class]);
  [_manager setValue:store forKey:@"storeKitService"];
  [_manager setApiClient:_mockClient];
  NSMutableArray<QNAPIClientDictCompletionHandler> *replies = [NSMutableArray new];
  OCMStub([_mockClient launchRequest:QONRequestTriggerSyncHistoricalData completion:OCMOCK_ANY])
    .andDo(^(NSInvocation *invocation) {
      __unsafe_unretained QNAPIClientDictCompletionHandler block;
      [invocation getArgument:&block atIndex:3];
      [replies addObject:[block copy]];
    });

  __block NSUInteger oldCallbacks = 0;
  __block NSUInteger newCallbacks = 0;
  [_manager restoreTransactions:^(NSDictionary *result, NSError *error) {
    XCTAssertEqual(error.code, NSURLErrorCancelled);
    oldCallbacks++;
  }];
  [self waitForIdentityCallbacks];
  [_manager handleRestoreCompletedTransactionsFinished];
  [_manager logout];
  [self waitForIdentityCallbacks];
  XCTAssertEqual(oldCallbacks, 1u);

  [_manager restoreTransactions:^(NSDictionary *result, NSError *error) {
    XCTAssertEqual(error.code, 42);
    newCallbacks++;
  }];
  [self waitForIdentityCallbacks];
  OCMVerify(times(2), [store restore]);
  XCTAssertEqual(newCallbacks, 0u);
  XCTAssertEqual(replies.count, 1u);
  if (replies.count == 1) {
    replies[0](@{@"success": @YES, @"data": @{@"uid": @"old-account"}}, nil);
    [self waitForIdentityCallbacks];
  }
  XCTAssertEqual(newCallbacks, 0u);
  [_manager handleRestoreCompletedTransactionsFailed:[NSError errorWithDomain:@"test" code:42 userInfo:nil]];
  XCTAssertEqual(oldCallbacks, 1u);
  XCTAssertEqual(newCallbacks, 1u);
  [store stopMocking];
}

- (void)testLegacyCachedExternalIDOnAnUnverifiedSwitchedUserRetriesIdentify {
  NSString *identityId = @"login";
  OCMStub([_mockUserInfoService obtainCustomIdentityUserID]).andReturn(identityId);
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"restored_uid");
  _manager.launchingFinished = YES;
  [_manager identify:identityId completion:nil];
  OCMVerify([_mockIdentityManager identify:identityId completion:OCMOCK_ANY]);
}

- (void)testCachedExternalIDOnSwitchedUserSkipsNetwork {
  NSString *identityId = @"login";
  OCMStub([_mockUserInfoService obtainCustomIdentityUserID]).andReturn(identityId);
  OCMStub([_mockUserInfoService hasVerifiedIdentityOnSwitchedUser]).andReturn(YES);
  _manager.launchingFinished = YES;
  OCMReject([_mockIdentityManager identify:OCMOCK_ANY completion:OCMOCK_ANY]);

  [_manager identify:identityId completion:nil];

  OCMVerifyAll(_mockIdentityManager);
}

- (void)testLogoutClearsCachedExternalIDEvenWhenUserIDDoesNotChange {
  OCMStub([_mockUserInfoService obtainCustomIdentityUserID]).andReturn(@"login");
  OCMStub([_mockIdentityManager logoutIfNeeded]).andReturn(NO);
  OCMReject([_mockRemoteConfigManager invalidateRemoteConfigsCache]);

  [_manager logout];

  OCMVerify([_mockUserInfoService storeCustomIdentityUserID:nil]);
  OCMVerify([_mockRemoteConfigManager userHasBeenChanged]);
  OCMVerifyAll(_mockRemoteConfigManager);
}

- (void)testCachedExternalIDCompletesWhenThePreliminaryLaunchFails {
  NSString *identityId = @"login";
  NSError *launchError = [NSError errorWithDomain:@"test" code:42 userInfo:nil];
  OCMStub([_mockUserInfoService obtainCustomIdentityUserID]).andReturn(identityId);
  OCMStub(([_mockClient launchRequest:QONRequestTriggerIdentify
                          completion:[OCMArg invokeBlockWithArgs:[NSNull null], launchError, nil]]));
  [_manager setApiClient:_mockClient];
  _manager.launchingFinished = YES;
  _manager.launchError = launchError;

  __block NSError *reportedError;
  [_manager identify:identityId completion:^(QONUser *user, NSError *error) {
    XCTAssertNil(user);
    reportedError = error;
  }];
  [self waitForIdentityCallbacks];

  XCTAssertEqualObjects(reportedError, launchError);
  OCMVerify([_mockRemoteConfigManager userChangingRequestFailedWithError:launchError]);
}

- (void)testIdentityReplyAfterLogoutDoesNotRestoreEitherID {
  NSString *identityId = @"login";
  NSString *installationUID = @"installation_uid";
  NSString *linkedUID = @"linked_uid";
  id identityService = OCMProtocolMock(@protocol(QNIdentityServiceInterface));
  QNIdentityManager *identityManager = [QNIdentityManager new];
  identityManager.userInfoService = _mockUserInfoService;
  identityManager.identityService = identityService;
  QNProductCenterManager *manager = [[QNProductCenterManager alloc]
    initWithUserInfoService:_mockUserInfoService
    identityManager:identityManager
    localStorage:OCMProtocolMock(@protocol(QNLocalStorage))
    fallbackService:OCMClassMock([QONFallbackService class])];
  [manager setApiClient:_mockClient];
  manager.launchingFinished = YES;

  __block QNIdentityServiceCompletionHandler reply;
  OCMStub([identityService identify:identityId anonUserID:installationUID completion:OCMOCK_ANY])
    .andDo(^(NSInvocation *invocation) {
      __unsafe_unretained QNIdentityServiceCompletionHandler block;
      [invocation getArgument:&block atIndex:4];
      reply = [block copy];
    });
  OCMStub([_mockUserInfoService obtainCustomIdentityUserID]).andReturn(identityId);
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(installationUID);
  OCMReject([_mockUserInfoService storeIdentity:linkedUID]);
  OCMReject([_mockUserInfoService storeCustomIdentityUserID:identityId]);

  __block NSUInteger callbacks = 0;
  __block NSError *reportedError;
  [manager identify:identityId completion:^(QONUser *user, NSError *error) {
    XCTAssertNil(user);
    callbacks++;
    reportedError = error;
  }];
  XCTAssertNotNil(reply);
  if (!reply) return;

  [manager logout];
  reply(linkedUID, nil);
  [self waitForIdentityCallbacks];

  XCTAssertEqual(callbacks, 1u);
  XCTAssertEqualObjects(reportedError.domain, NSURLErrorDomain);
  XCTAssertEqual(reportedError.code, NSURLErrorCancelled);
  OCMVerifyAll(_mockUserInfoService);
}

- (void)testLateIdentityLaunchDoesNotChangeStateAfterLogout {
  NSString *identityId = @"login";
  NSString *linkedUID = @"linked_uid";
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"installation_uid");
  OCMStub(([_mockIdentityManager identify:identityId
                               completion:[OCMArg invokeBlockWithArgs:linkedUID, [NSNull null], nil]]));

  __block QNAPIClientDictCompletionHandler reply;
  OCMStub([_mockClient launchRequest:QONRequestTriggerIdentify completion:OCMOCK_ANY])
    .andDo(^(NSInvocation *invocation) {
      __unsafe_unretained QNAPIClientDictCompletionHandler block;
      [invocation getArgument:&block atIndex:3];
      reply = [block copy];
    });
  [_manager setApiClient:_mockClient];
  _manager.launchingFinished = YES;

  [_manager identify:identityId completion:nil];
  [self waitForIdentityCallbacks];
  XCTAssertNotNil(reply);
  if (!reply) return;
  OCMVerify([_mockUserInfoService storeIdentity:linkedUID]);
  OCMVerify([_mockUserInfoService storeCustomIdentityUserID:identityId]);
  OCMStub([_mockUserInfoService obtainCustomIdentityUserID]).andReturn(identityId);
  OCMStub([_mockUserInfoService hasVerifiedIdentityOnSwitchedUser]).andReturn(YES);
  __block NSError *reportedError;
  [_manager identify:identityId completion:^(QONUser *user, NSError *error) {
    XCTAssertNil(user);
    reportedError = error;
  }];
  [_manager logout];
  OCMReject([_mockLocalStorage storeObject:OCMOCK_ANY forKey:kKeyQUserDefaultsProductsPermissionsRelation]);
  OCMReject([_mockLocalStorage storeObject:OCMOCK_ANY forKey:kKeyQUserDefaultsPermissions]);
  reply(@{
    @"success": @YES,
    @"data": @{
      @"uid": linkedUID,
      @"timestamp": @123,
      @"products_permissions": @{@"product": @[@"entitlement"]},
    },
  }, nil);
  [self waitForIdentityCallbacks];

  XCTAssertNil(_manager.launchError);
  XCTAssertNil(_manager.launchResult);
  XCTAssertTrue(_manager.launchingFinished);
  XCTAssertEqualObjects(reportedError.domain, NSURLErrorDomain);
  XCTAssertEqual(reportedError.code, NSURLErrorCancelled);
  OCMVerifyAll(_mockLocalStorage);
}

- (void)testQueuedCachedIdentityCompletesAfterTheActiveIdentityFails {
  NSError *identityError = [NSError errorWithDomain:@"test" code:42 userInfo:nil];
  OCMStub([_mockUserInfoService obtainCustomIdentityUserID]).andReturn(@"cached");
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"linked_uid");
  OCMStub([_mockUserInfoService hasVerifiedIdentityOnSwitchedUser]).andReturn(YES);
  OCMStub(([_mockIdentityManager identify:@"active"
                               completion:[OCMArg invokeBlockWithArgs:[NSNull null], identityError, nil]]));
  OCMReject([_mockIdentityManager identify:@"cached" completion:OCMOCK_ANY]);
  OCMReject([_mockRemoteConfigManager userChangingRequestFailedWithError:identityError]);
  _manager.launchingFinished = YES;
  XCTestExpectation *active = [self expectationWithDescription:@"Active callback fails"];
  XCTestExpectation *queued = [self expectationWithDescription:@"Queued cached callback succeeds"];
  XCTestExpectation *entitlements = [self expectationWithDescription:@"Entitlements follow the queued identity"];

  [_manager identify:@"active" completion:^(QONUser *user, NSError *error) {
    XCTAssertEqualObjects(error, identityError);
    [active fulfill];
  }];
  [_manager identify:@"cached" completion:^(QONUser *user, NSError *error) {
    XCTAssertNotNil(user);
    XCTAssertNil(error);
    [queued fulfill];
  }];
  [_manager checkEntitlements:^(NSDictionary *result, NSError *error) {
    XCTAssertNotNil(result);
    XCTAssertNil(error);
    [entitlements fulfill];
  }];

  [self waitForExpectationsWithTimeout:1 handler:nil];
  OCMVerifyAll(_mockIdentityManager);
  OCMVerify([_mockRemoteConfigManager handlePendingRequests]);
  OCMVerifyAll(_mockRemoteConfigManager);
}

- (void)testLogoutCancelsIdentityLaunchWhileAnotherLaunchCanFinish {
  __block QNAPIClientDictCompletionHandler identityLaunch;
  __block QNAPIClientDictCompletionHandler ordinaryLaunch;
  OCMStub([_mockClient launchRequest:QONRequestTriggerIdentify completion:OCMOCK_ANY])
    .andDo(^(NSInvocation *invocation) {
      __unsafe_unretained QNAPIClientDictCompletionHandler block;
      [invocation getArgument:&block atIndex:3];
      identityLaunch = [block copy];
    });
  OCMStub([_mockClient launchRequest:QONRequestTriggerInit completion:OCMOCK_ANY])
    .andDo(^(NSInvocation *invocation) {
      __unsafe_unretained QNAPIClientDictCompletionHandler block;
      [invocation getArgument:&block atIndex:3];
      ordinaryLaunch = [block copy];
    });
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"original");
  OCMStub(([_mockIdentityManager identify:@"login"
                               completion:[OCMArg invokeBlockWithArgs:@"linked", [NSNull null], nil]]));
  [_manager setApiClient:_mockClient];
  _manager.launchingFinished = YES;
  [_manager identify:@"login" completion:nil];
  [self waitForIdentityCallbacks];
  [_manager launchWithTrigger:QONRequestTriggerInit completion:nil];
  XCTAssertNotNil(identityLaunch);
  XCTAssertNotNil(ordinaryLaunch);
  if (!identityLaunch || !ordinaryLaunch) return;

  __block NSUInteger userInfoCalls = 0;
  [_manager userInfo:^(QONUser *user, NSError *error) {
    userInfoCalls++;
    XCTAssertNil(user);
    XCTAssertEqual(error.code, NSURLErrorCancelled);
  }];
  ordinaryLaunch(@{@"success": @YES, @"data": @{@"uid": @"original"}}, nil);
  XCTAssertEqual(userInfoCalls, 0u);

  [_manager logout];
  XCTAssertEqual(userInfoCalls, 1u);
  identityLaunch(@{@"success": @YES, @"data": @{@"uid": @"linked"}}, nil);
  [self waitForIdentityCallbacks];
  XCTAssertTrue(_manager.launchingFinished);
  XCTAssertEqual(userInfoCalls, 1u);
}

- (void)testCachedLinkedUserRetriesAndCompletesWhenThePreliminaryLaunchFails {
  NSString *identityId = @"login";
  NSError *launchError = [NSError errorWithDomain:@"test" code:42 userInfo:nil];
  OCMStub([_mockUserInfoService obtainCustomIdentityUserID]).andReturn(identityId);
  OCMStub([_mockUserInfoService hasVerifiedIdentityOnSwitchedUser]).andReturn(YES);
  OCMStub(([_mockClient launchRequest:QONRequestTriggerIdentify
                          completion:[OCMArg invokeBlockWithArgs:[NSNull null], launchError, nil]]));
  [_manager setApiClient:_mockClient];
  _manager.launchingFinished = YES;
  _manager.launchError = launchError;

  __block NSError *reportedError;
  [_manager identify:identityId completion:^(QONUser *user, NSError *error) {
    XCTAssertNil(user);
    reportedError = error;
  }];
  [self waitForIdentityCallbacks];

  XCTAssertEqualObjects(reportedError, launchError);
  OCMVerify([_mockClient launchRequest:QONRequestTriggerIdentify completion:OCMOCK_ANY]);
  OCMVerify([_mockRemoteConfigManager userChangingRequestFailedWithError:launchError]);
}

- (void)testRestoreUidSwitchForcesIdentifyToRevalidateTheExternalID {
  __block NSString *cachedIdentity = @"cached";
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"installation_uid");
  OCMStub([_mockUserInfoService hasVerifiedIdentityOnSwitchedUser]).andReturn(YES);
  OCMStub([_mockUserInfoService obtainCustomIdentityUserID]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSString *value = cachedIdentity;
    [invocation setReturnValue:&value];
  });
  OCMStub([_mockUserInfoService storeCustomIdentityUserID:nil]).andDo(^(NSInvocation *invocation) {
    cachedIdentity = nil;
  });
  _manager.launchingFinished = YES;
  [_manager handleUserSwitchIfNeededWithResult:[QNMapper fillLaunchResult:@{@"uid": @"restored_uid"}]];
  [_manager identify:@"cached" completion:nil];

  OCMVerify([_mockUserInfoService storeIdentity:@"restored_uid"]);
  OCMVerify([_mockIdentityManager identify:@"cached" completion:OCMOCK_ANY]);
}

- (void)testRestoreUidSwitchCancelsAnIdentifyAlreadySentForTheOldAccount {
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"installation_uid");
  OCMReject([_mockUserInfoService storeIdentity:@"old_identity_uid"]);
  __block QNIdentityCompletionHandler reply;
  OCMStub([_mockIdentityManager identify:@"login" completion:OCMOCK_ANY])
    .andDo(^(NSInvocation *invocation) {
      __unsafe_unretained QNIdentityCompletionHandler block;
      [invocation getArgument:&block atIndex:3];
      reply = [block copy];
    });
  _manager.launchingFinished = YES;
  XCTestExpectation *cancelled = [self expectationWithDescription:@"Already-issued identity cancelled"];
  [_manager identify:@"login" completion:^(QONUser *user, NSError *error) {
    XCTAssertNil(user);
    XCTAssertEqual(error.code, NSURLErrorCancelled);
    [cancelled fulfill];
  }];
  XCTAssertNotNil(reply);
  [_manager handleUserSwitchIfNeededWithResult:[QNMapper fillLaunchResult:@{@"uid": @"restored_uid"}]];
  if (reply) {
    reply(@"old_identity_uid", nil);
  }
  [self waitForExpectationsWithTimeout:1 handler:nil];
  [self waitForIdentityCallbacks];
  OCMVerify([_mockUserInfoService storeIdentity:@"restored_uid"]);
  OCMVerifyAll(_mockUserInfoService);
}

- (void)waitForIdentityCallbacks {
  XCTestExpectation *queueDrained = [self expectationWithDescription:@"Identity callback dispatched to main"];
  dispatch_async(dispatch_get_main_queue(), ^{
    [queueDrained fulfill];
  });
  [self waitForExpectationsWithTimeout:1 handler:nil];
}

- (void)testProcessIdentity_SameUid_InvalidatesRemoteConfigsCache {
  // Given - the backend resolves the identity to the CURRENT uid
  NSString *identityId = @"login@example.com";
  NSString *sameUid = @"uid_initial";
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(sameUid);
  // Extra parens are required: without them the commas inside
  // invokeBlockWithArgs are parsed as extra OCMStub macro arguments.
  OCMStub(([_mockIdentityManager identify:identityId
                               completion:[OCMArg invokeBlockWithArgs:sameUid, [NSNull null], nil]]));

  // The destructive user-switch path must NOT fire on same-uid
  OCMReject([_mockRemoteConfigManager userHasBeenChanged]);

  // When - launchingFinished stays NO, so handlePendingRequests: returns
  // early and fireIdentitySuccess no-ops on the empty pending blocks
  [_manager processIdentity:identityId];
  [self waitForIdentityCallbacks];

  // Then - deleting the invalidation call in the same-uid branch fails here
  OCMVerify([_mockRemoteConfigManager invalidateRemoteConfigsCache]);
  OCMVerifyAll(_mockRemoteConfigManager);
}

- (void)testProcessIdentity_SameUid_InvalidatesBeforePendingRequestReplay {
  // Given
  NSString *identityId = @"login@example.com";
  NSString *sameUid = @"uid_initial";
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(sameUid);
  OCMStub(([_mockIdentityManager identify:identityId
                               completion:[OCMArg invokeBlockWithArgs:sameUid, [NSNull null], nil]]));

  // launchingFinished so PCM's handlePendingRequests: reaches the RC manager
  // (executeEntitlementsBlocksWithError: no-ops on zero queued blocks)
  _manager.launchingFinished = YES;

  NSMutableArray<NSString *> *order = [NSMutableArray new];
  OCMStub([_mockRemoteConfigManager invalidateRemoteConfigsCache]).andDo(^(NSInvocation *invocation) {
    [order addObject:@"invalidate"];
  });
  OCMStub([_mockRemoteConfigManager handlePendingRequests]).andDo(^(NSInvocation *invocation) {
    [order addObject:@"replay"];
  });

  // When
  [_manager processIdentity:identityId];
  [self waitForIdentityCallbacks];

  // Then - the replay must observe an already-invalidated cache; the reversed
  // order serves queued completions the pre-identify evaluation and orphans
  // them on the cache-hit path
  XCTAssertEqualObjects(order, (@[@"invalidate", @"replay"]));
}

- (void)testProcessIdentity_IdentityError_DoesNotInvalidateRemoteConfigsCache {
  // Given - identify fails
  NSString *identityId = @"login@example.com";
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"uid_initial");
  NSError *identityError = [NSError errorWithDomain:@"test" code:1 userInfo:nil];
  OCMStub(([_mockIdentityManager identify:identityId
                               completion:[OCMArg invokeBlockWithArgs:[NSNull null], identityError, nil]]));

  OCMReject([_mockRemoteConfigManager invalidateRemoteConfigsCache]);
  OCMReject([_mockRemoteConfigManager userHasBeenChanged]);

  // When
  [_manager processIdentity:identityId];
  [self waitForIdentityCallbacks];

  // Then - the error is propagated to the RC manager without cache changes
  OCMVerify([_mockRemoteConfigManager userChangingRequestFailedWithError:identityError]);
  OCMVerifyAll(_mockRemoteConfigManager);
}

@end
