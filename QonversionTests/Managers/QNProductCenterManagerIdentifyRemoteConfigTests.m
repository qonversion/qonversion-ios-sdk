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
#import "QNInternalConstants.h"
#import "QNMapper.h"
#import "QNStoreKitService.h"
#import "QONEntitlement.h"
#import "QONProduct.h"
#import "QONPurchaseResult.h"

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
@property (nonatomic, assign) BOOL awaitingRestoreResult;
@property (nonatomic, assign) BOOL restoreInProgress;
@property (nonatomic, strong) NSError *launchError;
@property (nonatomic, strong) QNAPIClient *apiClient;
@property (nonatomic, strong) QONLaunchResult *launchResult;
@property (nonatomic, strong) QNStoreKitService *storeKitService;
@property (nonatomic, copy) NSDictionary<NSString *, QONEntitlement *> *entitlements;
@property (nonatomic, copy) NSArray<SKPaymentTransaction *> *restoredTransactions;

- (void)processIdentity:(NSString *)identityId;
- (void)launchTrackingAccount:(QONRequestTrigger)requestTrigger completion:(id)completion;
- (void)handleRestoreCompletedTransactionsFinished;
- (void)handleRestoreCompletedTransactionsFailed:(NSError *)error;
- (void)handleRestoredTransactions:(NSArray<SKPaymentTransaction *> *)transactions;
- (void)handlePurchasedTransaction:(SKPaymentTransaction *)transaction forProduct:(SKProduct *)product;
- (void)handleUserSwitchIfNeededWithResult:(QONLaunchResult *)result;
- (void)actualizeEntitlements:(QONEntitlementsCompletionHandler)completion;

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

- (void)testCachedExternalIDOnSwitchedUserSkipsNetwork {
  NSString *identityId = @"login";
  OCMStub([_mockUserInfoService obtainCustomIdentityUserID]).andReturn(identityId);
  OCMStub([_mockUserInfoService hasSwitchedFromOriginalUser]).andReturn(YES);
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

- (void)testCachedLinkedUserRetriesAndCompletesWhenThePreliminaryLaunchFails {
  NSString *identityId = @"login";
  NSError *launchError = [NSError errorWithDomain:@"test" code:42 userInfo:nil];
  OCMStub([_mockUserInfoService obtainCustomIdentityUserID]).andReturn(identityId);
  OCMStub([_mockUserInfoService hasSwitchedFromOriginalUser]).andReturn(YES);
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
  OCMStub([_mockUserInfoService hasSwitchedFromOriginalUser]).andReturn(YES);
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
  OCMStub([_mockUserInfoService hasSwitchedFromOriginalUser]).andReturn(YES);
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

- (void)testLastHistoricalRestoreLaunchCompletesQueuedUserInfo {
  __block QNAPIClientDictCompletionHandler ordinaryLaunch;
  __block QNAPIClientDictCompletionHandler historicalLaunch;
  OCMStub([_mockClient launchRequest:QONRequestTriggerInit completion:OCMOCK_ANY])
    .andDo(^(NSInvocation *invocation) {
      __unsafe_unretained QNAPIClientDictCompletionHandler block;
      [invocation getArgument:&block atIndex:3];
      ordinaryLaunch = [block copy];
    });
  OCMStub([_mockClient launchRequest:QONRequestTriggerSyncHistoricalData completion:OCMOCK_ANY])
    .andDo(^(NSInvocation *invocation) {
      __unsafe_unretained QNAPIClientDictCompletionHandler block;
      [invocation getArgument:&block atIndex:3];
      historicalLaunch = [block copy];
    });
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"installation_uid");
  [_manager setApiClient:_mockClient];
  [_manager launchWithTrigger:QONRequestTriggerInit completion:nil];
  _manager.awaitingRestoreResult = YES;
  _manager.restoreInProgress = YES;
  [_manager handleRestoreCompletedTransactionsFinished];
  XCTAssertNotNil(ordinaryLaunch);
  XCTAssertNotNil(historicalLaunch);
  if (!ordinaryLaunch || !historicalLaunch) return;

  __block NSUInteger callbacks = 0;
  [_manager userInfo:^(QONUser *user, NSError *error) {
    XCTAssertNotNil(user);
    XCTAssertNil(error);
    callbacks++;
  }];
  NSDictionary *result = @{@"success": @YES, @"data": @{@"uid": @"installation_uid"}};
  NSError *earlierError = [NSError errorWithDomain:@"test" code:42 userInfo:nil];
  ordinaryLaunch(nil, earlierError);
  XCTAssertEqual(callbacks, 0u);
  historicalLaunch(result, nil);
  [self waitForIdentityCallbacks];
  XCTAssertEqual(callbacks, 1u);
}

- (void)testActualizeCancelledByLogoutDoesNotReturnCachedEntitlements {
  __block QNAPIClientDictCompletionHandler reply;
  OCMStub([_mockClient launchRequest:QONRequestTriggerActualizePermissions completion:OCMOCK_ANY])
    .andDo(^(NSInvocation *invocation) {
      __unsafe_unretained QNAPIClientDictCompletionHandler block;
      [invocation getArgument:&block atIndex:3];
      reply = [block copy];
    });
  [_manager setApiClient:_mockClient];
  _manager.entitlements = @{@"previous_access": [QONEntitlement new]};

  XCTestExpectation *cancelled = [self expectationWithDescription:@"No fallback for obsolete account"];
  [_manager actualizeEntitlements:^(NSDictionary *result, NSError *error) {
    XCTAssertEqual(result.count, 0u);
    XCTAssertEqualObjects(error.domain, NSURLErrorDomain);
    XCTAssertEqual(error.code, NSURLErrorCancelled);
    [cancelled fulfill];
  }];
  XCTAssertNotNil(reply);
  [_manager logout];
  if (reply) {
    reply(@{@"success": @YES, @"data": @{@"uid": @"previous_user"}}, nil);
  }
  [self waitForExpectationsWithTimeout:1 handler:nil];
}

- (void)testReceiptDeliveredAfterLogoutCancelsRestoreBeforeNetworkLaunch {
  id store = OCMClassMock([QNStoreKitService class]);
  _manager.storeKitService = store;
  [_manager setApiClient:_mockClient];
  __block QNStoreKitServiceReceiptFetchWithReceiptCompletionHandler receipt;
  OCMStub([store receipt:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained QNStoreKitServiceReceiptFetchWithReceiptCompletionHandler block;
    [invocation getArgument:&block atIndex:2];
    receipt = [block copy];
  });
  OCMReject([_mockClient launchRequest:QONRequestTriggerRestore completion:OCMOCK_ANY]);
  XCTestExpectation *cancelled = [self expectationWithDescription:@"Receipt restore cancelled"];
  [_manager restoreReceipt:^(NSDictionary *result, NSError *error) {
    XCTAssertEqual(error.code, NSURLErrorCancelled);
    [cancelled fulfill];
  }];
  XCTAssertNotNil(receipt);
  [_manager logout];
  if (receipt) {
    receipt(@"synthetic-receipt");
  }
  [self waitForExpectationsWithTimeout:1 handler:nil];
  OCMVerifyAll(_mockClient);
  [store stopMocking];
}

- (void)testHistoricalRestoreFinishedAfterLogoutDoesNotStartANewAccountLaunch {
  id store = OCMClassMock([QNStoreKitService class]);
  _manager.storeKitService = store;
  [_manager setApiClient:_mockClient];
  OCMReject([_mockClient launchRequest:QONRequestTriggerSyncHistoricalData completion:OCMOCK_ANY]);
  XCTestExpectation *cancelled = [self expectationWithDescription:@"Old historical restore cancelled"];
  [_manager restoreTransactions:^(NSDictionary *result, NSError *error) {
    XCTAssertEqual(error.code, NSURLErrorCancelled);
    [cancelled fulfill];
  }];
  [self waitForIdentityCallbacks];
  OCMVerify([store restore]);
  [_manager logout];
  [_manager handleRestoreCompletedTransactionsFinished];
  [self waitForExpectationsWithTimeout:1 handler:nil];
  OCMVerifyAll(_mockClient);
  [store stopMocking];
}

- (void)testNewReceiptRestoreDoesNotJoinTheLoggedOutAccountsRestore {
  id store = OCMClassMock([QNStoreKitService class]);
  _manager.storeKitService = store;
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
  XCTAssertEqual(oldCallbacks, 1u);
  [_manager restoreReceipt:^(NSDictionary *result, NSError *error) {
    newCallbacks++;
    XCTAssertNil(error);
  }];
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

- (void)testNewHistoricalRestoreDoesNotWaitOnThePreviousAccountsCallbacks {
  id store = OCMClassMock([QNStoreKitService class]);
  _manager.storeKitService = store;
  __block NSUInteger oldCallbacks = 0;
  __block NSUInteger newCallbacks = 0;
  [_manager restoreTransactions:^(NSDictionary *result, NSError *error) {
    oldCallbacks++;
    XCTAssertEqual(error.code, NSURLErrorCancelled);
  }];
  [self waitForIdentityCallbacks];
  OCMVerify([store restore]);
  [_manager logout];
  XCTAssertEqual(oldCallbacks, 1u);
  [_manager restoreTransactions:^(NSDictionary *result, NSError *error) {
    newCallbacks++;
    XCTAssertTrue([error.localizedDescription containsString:@"still finishing"]);
    XCTAssertEqualObjects(error.domain, NSURLErrorDomain);
    XCTAssertEqual(error.code, NSURLErrorResourceUnavailable);
  }];
  XCTAssertEqual(newCallbacks, 1u);

  [_manager handleRestoreCompletedTransactionsFinished];
  XCTAssertEqual(oldCallbacks, 1u);
  XCTAssertEqual(newCallbacks, 1u);
  [store stopMocking];
}

- (void)testReceiptRestoreAdoptsTheReturnedUIDBeforeCompletingQueuedUserInfo {
  id store = OCMClassMock([QNStoreKitService class]);
  _manager.storeKitService = store;
  [_manager setApiClient:_mockClient];
  __block NSString *currentUID = @"installation_uid";
  OCMStub([_mockUserInfoService obtainUserID]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSString *value = currentUID;
    [invocation setReturnValue:&value];
  });
  OCMStub([_mockUserInfoService storeIdentity:@"restored_uid"]).andDo(^(NSInvocation *invocation) {
    currentUID = @"restored_uid";
  });
  OCMStub(([store receipt:[OCMArg invokeBlockWithArgs:@"synthetic-receipt", nil]]));
  __block QNAPIClientDictCompletionHandler launch;
  OCMStub([_mockClient launchRequest:QONRequestTriggerRestore completion:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained QNAPIClientDictCompletionHandler block;
    [invocation getArgument:&block atIndex:3];
    launch = [block copy];
  });

  __block BOOL restoreCompleted = NO;
  [_manager restoreReceipt:^(NSDictionary *result, NSError *error) {
    XCTAssertNil(error);
    restoreCompleted = YES;
  }];
  [self waitForIdentityCallbacks];
  XCTAssertNotNil(launch);

  XCTestExpectation *resolved = [self expectationWithDescription:@"User info for restored account"];
  [_manager userInfo:^(QONUser *user, NSError *error) {
    XCTAssertNil(error);
    XCTAssertEqualObjects(user.qonversionId, @"restored_uid");
    [resolved fulfill];
  }];
  if (launch) {
    launch(@{@"success": @YES, @"data": @{@"uid": @"restored_uid"}}, nil);
  }
  [self waitForExpectationsWithTimeout:1 handler:nil];
  XCTAssertTrue(restoreCompleted);
  [store stopMocking];
}

- (void)testReceiptRestoreRejectsResponseWithoutUID {
  [self assertRestoreRejectsResponseWithoutUID:YES];
}

- (void)testHistoricalRestoreRejectsResponseWithoutUID {
  [self assertRestoreRejectsResponseWithoutUID:NO];
}

- (void)assertRestoreRejectsResponseWithoutUID:(BOOL)receiptRestore {
  id store = OCMClassMock([QNStoreKitService class]);
  _manager.storeKitService = store;
  [_manager setApiClient:_mockClient];
  OCMStub(([store receipt:[OCMArg invokeBlockWithArgs:@"synthetic-receipt", nil]]));
  QONRequestTrigger trigger = receiptRestore ? QONRequestTriggerRestore : QONRequestTriggerSyncHistoricalData;
  NSDictionary *response = @{@"success": @YES, @"data": @{@"timestamp": @1}};
  OCMStub(([_mockClient launchRequest:trigger completion:[OCMArg invokeBlockWithArgs:response, [NSNull null], nil]]));
  XCTestExpectation *failed = [self expectationWithDescription:@"Restore validates response ownership"];
  QNRestoreCompletionHandler completion = ^(NSDictionary *entitlements, NSError *error) {
    XCTAssertEqual(entitlements.count, 0u);
    XCTAssertEqual(error.code, QONErrorCodeResponseParsingFailed);
    [failed fulfill];
  };
  if (receiptRestore) {
    [_manager restoreReceipt:completion];
  } else {
    [_manager restoreTransactions:completion];
    [self waitForIdentityCallbacks];
    [_manager handleRestoreCompletedTransactionsFinished];
  }
  [self waitForExpectationsWithTimeout:1 handler:nil];
  [store stopMocking];
}

- (void)testFailedHistoricalRestoreCannotCarryTransactionsAcrossLogout {
  id store = OCMClassMock([QNStoreKitService class]);
  _manager.storeKitService = store;
  [_manager restoreTransactions:nil];
  [self waitForIdentityCallbacks];
  [_manager handleRestoredTransactions:@[OCMClassMock([SKPaymentTransaction class])]];
  XCTAssertEqual(_manager.restoredTransactions.count, 1u);

  [_manager logout];
  [_manager handleRestoreCompletedTransactionsFailed:[NSError errorWithDomain:@"test" code:42 userInfo:nil]];
  XCTAssertEqual(_manager.restoredTransactions.count, 0u);

  [_manager restoreTransactions:nil];
  [self waitForIdentityCallbacks];
  XCTAssertEqual(_manager.restoredTransactions.count, 0u);
  [_manager handleRestoreCompletedTransactionsFailed:[NSError errorWithDomain:@"test" code:42 userInfo:nil]];
  [store stopMocking];
}

- (void)testRestoredPurchaseReplyAfterLogoutCannotReplaceLaunchState {
  id store = OCMClassMock([QNStoreKitService class]);
  _manager.storeKitService = store;
  [_manager setApiClient:_mockClient];
  id product = OCMClassMock([SKProduct class]);
  OCMStub([product productIdentifier]).andReturn(@"restored-product");
  id transaction = OCMClassMock([SKPaymentTransaction class]);
  OCMStub([transaction transactionState]).andReturn(SKPaymentTransactionStateRestored);
  OCMStub([transaction transactionIdentifier]).andReturn(@"store-transaction-id");
  OCMReject([_mockClient removeStoredRequestForTransactionId:@"store-transaction-id"]);
  OCMStub(([store receipt:[OCMArg invokeBlockWithArgs:@"synthetic-receipt", nil]]));
  __block QNAPIClientDictCompletionHandler purchaseReply;
  OCMStub([_mockClient purchaseRequestWith:product transaction:transaction receipt:OCMOCK_ANY purchaseOptions:OCMOCK_ANY requestTrigger:QONRequestTriggerSyncHistoricalData completion:OCMOCK_ANY])
    .andDo(^(NSInvocation *invocation) {
      __unsafe_unretained QNAPIClientDictCompletionHandler block;
      [invocation getArgument:&block atIndex:7];
      purchaseReply = [block copy];
    });

  [_manager handlePurchasedTransaction:transaction forProduct:product];
  [self waitForIdentityCallbacks];
  XCTAssertNotNil(purchaseReply);
  [_manager logout];
  QONLaunchResult *currentLaunch = [QONLaunchResult new];
  _manager.launchResult = currentLaunch;
  if (purchaseReply) {
    purchaseReply(@{@"success": @YES, @"data": @{@"uid": @"previous-account", @"timestamp": @1}}, nil);
  }
  [self waitForIdentityCallbacks];
  XCTAssertEqual(_manager.launchResult, currentLaunch);
  OCMVerifyAll(_mockClient);
  [store stopMocking];
}

- (void)testOlderStoreKitTransactionWithDelayedProductLookupStartsNoRequestAfterLogout {
  id store = OCMClassMock([QNStoreKitService class]);
  _manager.storeKitService = store;
  [_manager setApiClient:_mockClient];
  id product = OCMClassMock([SKProduct class]);
  OCMStub([product productIdentifier]).andReturn(@"restored-product");
  id transaction = OCMClassMock([SKPaymentTransaction class]);
  OCMStub([transaction transactionState]).andReturn(SKPaymentTransactionStateRestored);
  OCMStub(([store receipt:[OCMArg invokeBlockWithArgs:@"synthetic-receipt", nil]]));
  OCMReject([_mockClient purchaseRequestWith:product transaction:transaction receipt:OCMOCK_ANY purchaseOptions:OCMOCK_ANY requestTrigger:QONRequestTriggerSyncHistoricalData completion:OCMOCK_ANY]);

  [_manager restoreTransactions:nil];
  [self waitForIdentityCallbacks];
  [_manager logout];
  [_manager handleRestoredTransactions:@[transaction]];
  [_manager handleRestoreCompletedTransactionsFinished];

  // StoreKit can deliver the product lookup after its restore has terminated.
  [_manager handlePurchasedTransaction:transaction forProduct:product];
  [self waitForIdentityCallbacks];
  OCMVerifyAll(_mockClient);
  [store stopMocking];
}

- (void)testStoreKitRestoreStaysBusyUntilTerminalCallbackDespiteEarlySuccess {
  id store = OCMClassMock([QNStoreKitService class]);
  _manager.storeKitService = store;
  [_manager setApiClient:_mockClient];
  id product = OCMClassMock([SKProduct class]);
  OCMStub([product productIdentifier]).andReturn(@"restored-product");
  id transaction = OCMClassMock([SKPaymentTransaction class]);
  OCMStub([transaction transactionState]).andReturn(SKPaymentTransactionStateRestored);
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"current-account");
  OCMStub(([store receipt:[OCMArg invokeBlockWithArgs:@"synthetic-receipt", nil]]));
  NSDictionary *response = @{@"success": @YES, @"data": @{@"uid": @"current-account"}};
  OCMStub(([_mockClient purchaseRequestWith:product transaction:transaction receipt:OCMOCK_ANY purchaseOptions:OCMOCK_ANY requestTrigger:QONRequestTriggerSyncHistoricalData completion:[OCMArg invokeBlockWithArgs:response, [NSNull null], nil]]));
  OCMReject([_mockClient launchRequest:QONRequestTriggerSyncHistoricalData completion:OCMOCK_ANY]);

  __block BOOL firstRestoreSucceeded = NO;
  [_manager restoreTransactions:^(NSDictionary *result, NSError *error) {
    XCTAssertNil(error);
    firstRestoreSucceeded = YES;
  }];
  [self waitForIdentityCallbacks];
  [_manager handlePurchasedTransaction:transaction forProduct:product];
  [self waitForIdentityCallbacks];
  [self waitForIdentityCallbacks];
  XCTAssertTrue(firstRestoreSucceeded);
  [_manager logout];

  __block BOOL nextRestoreRejected = NO;
  [_manager restoreTransactions:^(NSDictionary *result, NSError *error) {
    nextRestoreRejected = [error.localizedDescription containsString:@"still finishing"];
  }];
  XCTAssertTrue(nextRestoreRejected);
  [_manager handleRestoreCompletedTransactionsFinished];
  OCMVerifyAll(_mockClient);
  [store stopMocking];
}

- (void)testRestoredPurchaseDoesNotPublishAccessForAnotherUID {
  [self assertRestoredPurchaseRequiresBoundUID:@"another-account"];
}

- (void)testRestoredPurchaseWithoutUIDWaitsForRestoreLaunch {
  [self assertRestoredPurchaseRequiresBoundUID:nil];
}

- (void)assertRestoredPurchaseRequiresBoundUID:(NSString *)responseUID {
  id store = OCMClassMock([QNStoreKitService class]);
  _manager.storeKitService = store;
  [_manager setApiClient:_mockClient];
  id product = OCMClassMock([SKProduct class]);
  OCMStub([product productIdentifier]).andReturn(@"restored-product");
  id transaction = OCMClassMock([SKPaymentTransaction class]);
  OCMStub([transaction transactionState]).andReturn(SKPaymentTransactionStateRestored);
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"current-account");
  OCMStub(([store receipt:[OCMArg invokeBlockWithArgs:@"synthetic-receipt", nil]]));
  NSDictionary *responseData = responseUID ? @{@"uid": responseUID} : @{};
  NSDictionary *response = @{@"success": @YES, @"data": responseData};
  NSDictionary *restoreResponse = @{@"success": @YES, @"data": @{@"uid": @"another-account"}};
  OCMStub(([_mockClient purchaseRequestWith:product transaction:transaction receipt:OCMOCK_ANY purchaseOptions:OCMOCK_ANY requestTrigger:QONRequestTriggerSyncHistoricalData completion:[OCMArg invokeBlockWithArgs:response, [NSNull null], nil]]));
  OCMStub(([_mockClient launchRequest:QONRequestTriggerSyncHistoricalData completion:[OCMArg invokeBlockWithArgs:restoreResponse, [NSNull null], nil]]));
  QONLaunchResult *currentLaunch = [QONLaunchResult new];
  _manager.launchResult = currentLaunch;

  __block NSUInteger callbacks = 0;
  [_manager restoreTransactions:^(NSDictionary *result, NSError *error) {
    XCTAssertNil(error);
    callbacks++;
  }];
  [self waitForIdentityCallbacks];
  [_manager handlePurchasedTransaction:transaction forProduct:product];
  [self waitForIdentityCallbacks];
  [self waitForIdentityCallbacks];
  XCTAssertEqual(_manager.launchResult, currentLaunch);
  XCTAssertEqual(callbacks, 0u);
  [_manager handleRestoreCompletedTransactionsFinished];
  [self waitForIdentityCallbacks];
  OCMVerify([_mockUserInfoService storeIdentity:@"another-account"]);
  XCTAssertEqual(callbacks, 1u);
  [store stopMocking];
}

- (void)assertReceiptRestoreCancelsHistoricalRestoreWithLaunchStarted:(BOOL)historicalLaunchStarted {
  id store = OCMClassMock([QNStoreKitService class]);
  _manager.storeKitService = store;
  [_manager setApiClient:_mockClient];
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"previous-account");
  OCMStub(([store receipt:[OCMArg invokeBlockWithArgs:@"synthetic-receipt", nil]]));
  NSDictionary *restoreResponse = @{@"success": @YES, @"data": @{@"uid": @"restored-account"}};
  OCMStub(([_mockClient launchRequest:QONRequestTriggerRestore completion:[OCMArg invokeBlockWithArgs:restoreResponse, [NSNull null], nil]]));
  __block QNAPIClientDictCompletionHandler historicalReply;
  OCMStub([_mockClient launchRequest:QONRequestTriggerSyncHistoricalData completion:OCMOCK_ANY])
    .andDo(^(NSInvocation *invocation) {
      __unsafe_unretained QNAPIClientDictCompletionHandler block;
      [invocation getArgument:&block atIndex:3];
      historicalReply = [block copy];
    });

  __block NSUInteger historicalCallbacks = 0;
  [_manager restoreTransactions:^(NSDictionary *result, NSError *error) {
    XCTAssertEqual(error.code, NSURLErrorCancelled);
    historicalCallbacks++;
  }];
  [self waitForIdentityCallbacks];
  if (historicalLaunchStarted) {
    [_manager handleRestoreCompletedTransactionsFinished];
    XCTAssertNotNil(historicalReply);
  }
  __block NSUInteger receiptCallbacks = 0;
  [_manager restoreReceipt:^(NSDictionary *result, NSError *error) {
    XCTAssertNil(error);
    receiptCallbacks++;
  }];
  [self waitForIdentityCallbacks];
  [self waitForIdentityCallbacks];
  [self waitForIdentityCallbacks];
  XCTAssertEqual(receiptCallbacks, 1u);
  XCTAssertEqual(historicalCallbacks, 1u);
  if (historicalLaunchStarted) {
    if (historicalReply) {
      historicalReply(@{@"success": @YES, @"data": @{@"uid": @"previous-account"}}, nil);
    }
  } else {
    [_manager handleRestoreCompletedTransactionsFinished];
    XCTAssertNil(historicalReply);
  }
  [self waitForIdentityCallbacks];
  XCTAssertEqual(historicalCallbacks, 1u);
  [store stopMocking];
}

- (void)testReceiptRestoreUIDSwitchCancelsHistoricalStoreKitWork {
  [self assertReceiptRestoreCancelsHistoricalRestoreWithLaunchStarted:NO];
}

- (void)testReceiptRestoreUIDSwitchCancelsAnInFlightHistoricalLaunch {
  [self assertReceiptRestoreCancelsHistoricalRestoreWithLaunchStarted:YES];
}

- (void)testNewAccountCanRestoreWhilePreviousHistoricalRequestIsStillPending {
  id store = OCMClassMock([QNStoreKitService class]);
  _manager.storeKitService = store;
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
  XCTAssertEqual(oldCallbacks, 1u);

  [_manager restoreTransactions:^(NSDictionary *result, NSError *error) {
    XCTAssertEqual(error.code, 42);
    newCallbacks++;
  }];
  [self waitForIdentityCallbacks];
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

- (void)testIdentifyUIDSwitchCancelsEarlierHistoricalRestore {
  id store = OCMClassMock([QNStoreKitService class]);
  _manager.storeKitService = store;
  [_manager setApiClient:_mockClient];
  _manager.launchingFinished = YES;
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"previous-account");
  __block QNIdentityCompletionHandler identifyReply;
  OCMStub([_mockIdentityManager identify:@"login" completion:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained QNIdentityCompletionHandler block;
    [invocation getArgument:&block atIndex:3];
    identifyReply = [block copy];
  });
  __block QNAPIClientDictCompletionHandler historicalReply;
  OCMStub([_mockClient launchRequest:QONRequestTriggerSyncHistoricalData completion:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained QNAPIClientDictCompletionHandler block;
    [invocation getArgument:&block atIndex:3];
    historicalReply = [block copy];
  });
  [_manager identify:@"login" completion:nil];
  __block NSUInteger callbacks = 0;
  [_manager restoreTransactions:^(NSDictionary *result, NSError *error) {
    XCTAssertEqual(error.code, NSURLErrorCancelled);
    callbacks++;
  }];
  [self waitForIdentityCallbacks];
  [_manager handleRestoreCompletedTransactionsFinished];
  XCTAssertNotNil(historicalReply);
  XCTAssertNotNil(identifyReply);
  if (identifyReply) {
    identifyReply(@"new-account", nil);
  }
  [self waitForIdentityCallbacks];
  [self waitForIdentityCallbacks];
  XCTAssertEqual(callbacks, 1u);
  if (historicalReply) {
    historicalReply(@{@"success": @YES, @"data": @{@"uid": @"previous-account"}}, nil);
  }
  [self waitForIdentityCallbacks];
  XCTAssertEqual(callbacks, 1u);
  [store stopMocking];
}

- (void)testOrdinaryLaunchAfterLogoutCannotPublishTheOldUserCache {
  __block QNAPIClientDictCompletionHandler reply;
  OCMStub([_mockClient launchRequest:QONRequestTriggerActualizePermissions completion:OCMOCK_ANY])
    .andDo(^(NSInvocation *invocation) {
      __unsafe_unretained QNAPIClientDictCompletionHandler block;
      [invocation getArgument:&block atIndex:3];
      reply = [block copy];
    });
  [_manager setApiClient:_mockClient];
  __block NSError *reportedError;
  [_manager launchWithTrigger:QONRequestTriggerActualizePermissions completion:^(QONLaunchResult *result, NSError *error) {
    reportedError = error;
    XCTAssertEqual(result.timestamp, 0u);
  }];
  XCTAssertNotNil(reply);
  if (!reply) return;
  [_manager logout];
  OCMReject([_mockLocalStorage storeObject:OCMOCK_ANY forKey:kKeyQUserDefaultsProductsPermissionsRelation]);
  OCMReject([_mockLocalStorage storeObject:OCMOCK_ANY forKey:kKeyQUserDefaultsPermissions]);
  reply(@{
    @"success": @YES,
    @"data": @{
      @"uid": @"previous_user",
      @"timestamp": @123,
      @"products_permissions": @{@"product": @[@"entitlement"]},
    },
  }, nil);
  [self waitForIdentityCallbacks];

  XCTAssertNil(_manager.launchResult);
  XCTAssertTrue(_manager.launchingFinished);
  XCTAssertEqualObjects(reportedError.domain, NSURLErrorDomain);
  XCTAssertEqual(reportedError.code, NSURLErrorCancelled);
  OCMVerifyAll(_mockLocalStorage);
}

- (void)testLaunchUsesAccountAtTheTimeItsRequestStarts {
  id manager = OCMPartialMock(_manager);
  [_manager setApiClient:_mockClient];
  OCMStub([manager launchTrackingAccount:QONRequestTriggerInit completion:OCMOCK_ANY])
    .andDo(^(NSInvocation *invocation) {
      [_manager logout];
    })
    .andForwardToRealObject();
  NSDictionary *response = @{@"success": @YES, @"data": @{@"uid": @"current-account"}};
  OCMStub(([_mockClient launchRequest:QONRequestTriggerInit completion:[OCMArg invokeBlockWithArgs:response, [NSNull null], nil]]));

  __block BOOL called = NO;
  [_manager launchWithTrigger:QONRequestTriggerInit completion:^(QONLaunchResult *result, NSError *error) {
    XCTAssertNil(error);
    XCTAssertEqualObjects(result.uid, @"current-account");
    called = YES;
  }];
  XCTAssertTrue(called);
  [manager stopMocking];
}

- (void)testQueuedAccountLookupsCannotDeliverAnOldSnapshotAfterLogout {
  __block QNAPIClientDictCompletionHandler launch;
  OCMStub([_mockClient launchRequest:QONRequestTriggerInit completion:OCMOCK_ANY])
    .andDo(^(NSInvocation *invocation) {
      __unsafe_unretained QNAPIClientDictCompletionHandler block;
      [invocation getArgument:&block atIndex:3];
      launch = [block copy];
    });
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"previous-account");
  [_manager setApiClient:_mockClient];
  [_manager launchWithTrigger:QONRequestTriggerInit completion:nil];
  [_manager userInfo:^(QONUser *user, NSError *error) {
    XCTAssertEqualObjects(user.qonversionId, @"previous-account");
    [_manager logout];
  }];
  __block BOOL secondCancelled = NO;
  [_manager userInfo:^(QONUser *user, NSError *error) {
    XCTAssertNil(user);
    secondCancelled = error.code == NSURLErrorCancelled;
  }];
  XCTAssertNotNil(launch);
  if (launch) {
    launch(@{@"success": @YES, @"data": @{@"uid": @"previous-account"}}, nil);
  }
  XCTAssertTrue(secondCancelled);
}

- (void)testQueuedEntitlementsCannotDeliverAnOldSnapshotAfterLogout {
  __block QNAPIClientDictCompletionHandler launch;
  OCMStub([_mockClient launchRequest:QONRequestTriggerInit completion:OCMOCK_ANY])
    .andDo(^(NSInvocation *invocation) {
      __unsafe_unretained QNAPIClientDictCompletionHandler block;
      [invocation getArgument:&block atIndex:3];
      launch = [block copy];
    });
  [_manager setApiClient:_mockClient];
  _manager.entitlements = @{@"old-access": [QONEntitlement new]};
  [_manager launchWithTrigger:QONRequestTriggerInit completion:nil];
  [_manager checkEntitlements:^(NSDictionary *entitlements, NSError *error) {
    XCTAssertNotNil(entitlements[@"old-access"]);
    [_manager logout];
  }];
  __block BOOL secondCancelled = NO;
  [_manager checkEntitlements:^(NSDictionary *entitlements, NSError *error) {
    XCTAssertEqual(entitlements.count, 0u);
    secondCancelled = error.code == NSURLErrorCancelled;
  }];
  XCTAssertNotNil(launch);
  if (launch) {
    launch(nil, [NSError errorWithDomain:@"test" code:42 userInfo:nil]);
  }
  XCTAssertTrue(secondCancelled);
}

- (void)testCancelledPurchaseLaunchDoesNotUseCachedProducts {
  id store = OCMClassMock([QNStoreKitService class]);
  _manager.storeKitService = store;
  [_manager setApiClient:_mockClient];
  QONProduct *product = [QONProduct new];
  product.storeID = @"cached-store-product";
  QONLaunchResult *cached = [QONLaunchResult new];
  cached.products = @{@"product": product};
  _manager.launchResult = cached;
  _manager.launchError = [NSError errorWithDomain:@"test" code:42 userInfo:nil];
  __block QNAPIClientDictCompletionHandler launch;
  OCMStub([_mockClient launchRequest:QONRequestTriggerPurchase completion:OCMOCK_ANY])
    .andDo(^(NSInvocation *invocation) {
      __unsafe_unretained QNAPIClientDictCompletionHandler block;
      [invocation getArgument:&block atIndex:3];
      launch = [block copy];
    });

  __block BOOL cancelled = NO;
  [_manager purchaseWithResult:product options:nil completion:^(QONPurchaseResult *result) {
    cancelled = result.error.code == NSURLErrorCancelled;
  }];
  XCTAssertNotNil(launch);
  [_manager logout];
  if (launch) {
    launch(@{@"success": @YES, @"data": @{@"uid": @"previous-account"}}, nil);
  }
  XCTAssertTrue(cancelled);
  [store stopMocking];
}

- (void)testObsoletePurchasedTransactionDoesNotReplaceNewAccountState {
  id store = OCMClassMock([QNStoreKitService class]);
  _manager.storeKitService = store;
  _manager.launchMode = QONLaunchModeSubscriptionManagement;
  [_manager setApiClient:_mockClient];
  id product = OCMClassMock([SKProduct class]);
  OCMStub([product productIdentifier]).andReturn(@"purchase-product");
  id transaction = OCMClassMock([SKPaymentTransaction class]);
  OCMStub([transaction transactionState]).andReturn(SKPaymentTransactionStatePurchased);
  OCMStub(([store receipt:[OCMArg invokeBlockWithArgs:@"synthetic-receipt", nil]]));
  __block QNAPIClientDictCompletionHandler purchaseReply;
  OCMStub([_mockClient purchaseRequestWith:product transaction:transaction receipt:OCMOCK_ANY purchaseOptions:OCMOCK_ANY requestTrigger:QONRequestTriggerPurchase completion:OCMOCK_ANY])
    .andDo(^(NSInvocation *invocation) {
      __unsafe_unretained QNAPIClientDictCompletionHandler block;
      [invocation getArgument:&block atIndex:7];
      purchaseReply = [block copy];
    });

  [_manager handlePurchasedTransaction:transaction forProduct:product];
  [self waitForIdentityCallbacks];
  XCTAssertNotNil(purchaseReply);
  [_manager logout];
  QONLaunchResult *currentLaunch = [QONLaunchResult new];
  _manager.launchResult = currentLaunch;
  if (purchaseReply) {
    purchaseReply(@{@"success": @YES, @"data": @{@"uid": @"previous-account", @"timestamp": @1}}, nil);
  }
  [self waitForIdentityCallbacks];
  XCTAssertEqual(_manager.launchResult, currentLaunch);
  OCMVerify([store finishTransaction:transaction]);
  [store stopMocking];
}

- (void)testPurchaseOpenedBeforeLogoutCannotSubmitForTheNextAccount {
  id store = OCMClassMock([QNStoreKitService class]);
  _manager.storeKitService = store;
  [_manager setApiClient:_mockClient];
  id storeProduct = OCMClassMock([SKProduct class]);
  OCMStub([storeProduct productIdentifier]).andReturn(@"purchase-product");
  OCMStub([store getLoadedProducts]).andReturn(@[storeProduct]);
  OCMStub([store purchase:@"purchase-product" options:nil identityId:nil]).andReturn(storeProduct);
  OCMStub(([store receipt:[OCMArg invokeBlockWithArgs:@"synthetic-receipt", nil]]));
  id transaction = OCMClassMock([SKPaymentTransaction class]);
  OCMStub([transaction transactionState]).andReturn(SKPaymentTransactionStatePurchased);
  OCMStub([transaction transactionIdentifier]).andReturn(@"abandoned-store-transaction");
  __block NSUInteger submitted = 0;
  OCMStub([_mockClient purchaseRequestWith:storeProduct transaction:transaction receipt:OCMOCK_ANY purchaseOptions:OCMOCK_ANY requestTrigger:QONRequestTriggerPurchase completion:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    submitted++;
  });
  QONProduct *product = [QONProduct new];
  product.storeID = @"purchase-product";
  __block NSUInteger oldCallbacks = 0;
  [_manager purchaseWithResult:product options:nil completion:^(QONPurchaseResult *result) {
    XCTAssertEqual(result.error.code, NSURLErrorCancelled);
    oldCallbacks++;
  }];
  [_manager logout];
  [self waitForIdentityCallbacks];
  XCTAssertEqual(oldCallbacks, 1u);

  __block BOOL nextWasBusy = NO;
  [_manager purchaseWithResult:product options:nil completion:^(QONPurchaseResult *result) {
    nextWasBusy = result.error.code == NSURLErrorResourceUnavailable;
  }];
  [self waitForIdentityCallbacks];
  XCTAssertTrue(nextWasBusy);
  [_manager handlePurchasedTransaction:transaction forProduct:storeProduct];
  [self waitForIdentityCallbacks];
  [_manager handlePurchasedTransaction:transaction forProduct:storeProduct];
  [self waitForIdentityCallbacks];
  XCTAssertEqual(submitted, 0u);
  XCTAssertEqual(oldCallbacks, 1u);
  [store stopMocking];
}

- (void)testLogoutCancelsUserAndEntitlementRequestsWaitingOnAnOrdinaryLaunch {
  __block QNAPIClientDictCompletionHandler launch;
  OCMStub([_mockClient launchRequest:QONRequestTriggerInit completion:OCMOCK_ANY])
    .andDo(^(NSInvocation *invocation) {
      __unsafe_unretained QNAPIClientDictCompletionHandler block;
      [invocation getArgument:&block atIndex:3];
      launch = [block copy];
    });
  [_manager setApiClient:_mockClient];
  [_manager launchWithTrigger:QONRequestTriggerInit completion:nil];
  __block NSUInteger cancelled = 0;
  [_manager userInfo:^(QONUser *user, NSError *error) {
    XCTAssertNil(user);
    XCTAssertEqual(error.code, NSURLErrorCancelled);
    cancelled++;
  }];
  [_manager checkEntitlements:^(NSDictionary *entitlements, NSError *error) {
    XCTAssertEqual(entitlements.count, 0u);
    XCTAssertEqual(error.code, NSURLErrorCancelled);
    cancelled++;
  }];
  [_manager logout];
  XCTAssertEqual(cancelled, 2u);
  XCTAssertNotNil(launch);
  if (launch) {
    launch(@{@"success": @YES, @"data": @{@"uid": @"previous-account"}}, nil);
  }
  XCTAssertEqual(cancelled, 2u);
}

- (void)testObsoleteProductsLaunchReturnsCancellationInsteadOfCachedSuccess {
  [_manager setApiClient:_mockClient];
  QONProduct *product = [QONProduct new];
  product.qonversionID = @"cached-product";
  product.storeID = @"cached-store-product";
  QONLaunchResult *cached = [QONLaunchResult new];
  cached.products = @{product.qonversionID: product};
  _manager.launchResult = cached;
  _manager.launchError = [NSError errorWithDomain:@"test" code:42 userInfo:nil];
  __block QNAPIClientDictCompletionHandler launch;
  OCMStub([_mockClient launchRequest:QONRequestTriggerProducts completion:OCMOCK_ANY])
    .andDo(^(NSInvocation *invocation) {
      __unsafe_unretained QNAPIClientDictCompletionHandler block;
      [invocation getArgument:&block atIndex:3];
      launch = [block copy];
    });

  __block BOOL cancelled = NO;
  [_manager products:^(NSDictionary *products, NSError *error) {
    XCTAssertEqual(products.count, 0u);
    cancelled = error.code == NSURLErrorCancelled;
  }];
  XCTAssertNotNil(launch);
  [_manager logout];
  if (launch) {
    launch(@{@"success": @YES, @"data": @{@"uid": @"previous-account"}}, nil);
  }
  XCTAssertTrue(cancelled);
}

- (void)testOldAccountLaunchCannotOverwriteTheResultOfIdentify {
  __block QNAPIClientDictCompletionHandler ordinaryLaunch;
  __block QNAPIClientDictCompletionHandler identifiedLaunch;
  OCMStub([_mockClient launchRequest:QONRequestTriggerActualizePermissions completion:OCMOCK_ANY])
    .andDo(^(NSInvocation *invocation) {
      __unsafe_unretained QNAPIClientDictCompletionHandler block;
      [invocation getArgument:&block atIndex:3];
      ordinaryLaunch = [block copy];
    });
  OCMStub([_mockClient launchRequest:QONRequestTriggerIdentify completion:OCMOCK_ANY])
    .andDo(^(NSInvocation *invocation) {
      __unsafe_unretained QNAPIClientDictCompletionHandler block;
      [invocation getArgument:&block atIndex:3];
      identifiedLaunch = [block copy];
    });
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"installation_uid");
  OCMStub(([_mockIdentityManager identify:@"login"
                               completion:[OCMArg invokeBlockWithArgs:@"linked_uid", [NSNull null], nil]]));
  [_manager setApiClient:_mockClient];
  _manager.launchingFinished = YES;
  [_manager identify:@"login" completion:nil];
  __block NSError *reportedError;
  [_manager launchWithTrigger:QONRequestTriggerActualizePermissions completion:^(QONLaunchResult *result, NSError *error) {
    reportedError = error;
  }];
  [self waitForIdentityCallbacks];
  XCTAssertNotNil(ordinaryLaunch);
  XCTAssertNotNil(identifiedLaunch);
  if (!ordinaryLaunch || !identifiedLaunch) return;

  identifiedLaunch(@{@"success": @YES, @"data": @{@"uid": @"linked_uid", @"timestamp": @123}}, nil);
  [self waitForIdentityCallbacks];
  XCTAssertEqualObjects(_manager.launchResult.uid, @"linked_uid");
  ordinaryLaunch(@{@"success": @YES, @"data": @{@"uid": @"installation_uid", @"timestamp": @124}}, nil);
  XCTAssertEqualObjects(_manager.launchResult.uid, @"linked_uid");
  XCTAssertEqual(reportedError.code, NSURLErrorCancelled);
}

- (void)testLatestCachedIdentitySupersedesAnOlderRestoreWaiter {
  OCMStub([_mockUserInfoService obtainCustomIdentityUserID]).andReturn(@"cached");
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"linked");
  OCMStub([_mockUserInfoService hasSwitchedFromOriginalUser]).andReturn(YES);
  OCMReject([_mockIdentityManager identify:OCMOCK_ANY completion:OCMOCK_ANY]);
  _manager.launchingFinished = YES;
  _manager.restoreInProgress = YES;
  XCTestExpectation *older = [self expectationWithDescription:@"Older identity is cancelled"];
  XCTestExpectation *latest = [self expectationWithDescription:@"Newest cached identity succeeds"];
  [_manager identify:@"older" completion:^(QONUser *user, NSError *error) {
    XCTAssertNil(user);
    XCTAssertEqual(error.code, NSURLErrorCancelled);
    [older fulfill];
  }];
  [_manager identify:@"cached" completion:^(QONUser *user, NSError *error) {
    XCTAssertNotNil(user);
    XCTAssertNil(error);
    [latest fulfill];
  }];
  _manager.restoreInProgress = NO;
  [_manager checkEntitlements:^(NSDictionary *result, NSError *error) {}];
  [self waitForExpectationsWithTimeout:1 handler:nil];
  OCMVerifyAll(_mockIdentityManager);
}

- (void)testRestoreUidSwitchForcesIdentifyToRevalidateTheExternalID {
  __block NSString *cachedIdentity = @"cached";
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"installation_uid");
  OCMStub([_mockUserInfoService hasSwitchedFromOriginalUser]).andReturn(YES);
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

- (void)testCoalescedIdentifyCallbackCanLogoutBeforeTheNextCallback {
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"installation_uid");
  OCMStub(([_mockIdentityManager identify:@"login"
                               completion:[OCMArg invokeBlockWithArgs:@"installation_uid", [NSNull null], nil]]));
  _manager.launchingFinished = YES;
  XCTestExpectation *first = [self expectationWithDescription:@"First completion logs out"];
  XCTestExpectation *second = [self expectationWithDescription:@"Next completion is cancelled"];
  [_manager identify:@"login" completion:^(QONUser *user, NSError *error) {
    XCTAssertNotNil(user);
    XCTAssertNil(error);
    [self.manager logout];
    [first fulfill];
  }];
  [_manager identify:@"login" completion:^(QONUser *user, NSError *error) {
    XCTAssertNil(user);
    XCTAssertEqual(error.code, NSURLErrorCancelled);
    [second fulfill];
  }];
  [self waitForExpectationsWithTimeout:1 handler:nil];
}

- (void)waitForIdentityCallbacks {
  XCTestExpectation *queueDrained = [[XCTestExpectation alloc] initWithDescription:@"Identity callback dispatched to main"];
  dispatch_async(dispatch_get_main_queue(), ^{
    [queueDrained fulfill];
  });
  XCTAssertEqual([XCTWaiter waitForExpectations:@[queueDrained] timeout:1], XCTWaiterResultCompleted);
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
