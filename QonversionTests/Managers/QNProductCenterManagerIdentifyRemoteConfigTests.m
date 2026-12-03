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
#import "QONRemoteConfigLoadingState.h"
#import "QONRemoteConfig.h"
#import "QONRemoteConfigService.h"
#import "QNMapper.h"
#import "QNStoreKitService.h"
#import "QONEntitlement.h"
#import "QONPurchaseResult.h"
#import "QONPurchaseOptions.h"
#import "QONPromotionalOffer.h"
#import "QONPromoPurchasesDelegate.h"
#import "QONDeferredPurchasesListener.h"
#import "QONOfferings.h"
#import "QONOffering.h"
#import "QONStoreKit2PurchaseModel.h"
#import "QONProduct.h"
#import "QNInternalConstants.h"
#import "QNAPIConstants.h"
#import "QONErrors.h"
#import "QNKeyedArchiver.h"
#import "QONRateLimiter.h"

@interface QNProductCenterManager (IdentifyRemoteConfigTestPrivate)

@property (nonatomic, assign) BOOL launchingFinished;
@property (nonatomic, strong) NSError *launchError;
@property (nonatomic, strong) QNAPIClient *apiClient;
@property (nonatomic, strong) QONLaunchResult *launchResult;

- (void)processIdentity:(NSString *)identityId;
- (void)handleUserSwitchIfNeededWithResult:(QONLaunchResult *)result;
- (void)handleRestoreCompletedTransactionsFinished;
- (void)handleProducts:(NSArray<SKProduct *> *)products;
- (void)handleProductsRequestFailed:(NSError *)error;
- (void)handleRestoreCompletedTransactionsFailed:(NSError *)error;
- (void)scheduleHistoricalRestoreDeadline:(dispatch_block_t)deadline;
- (void)scheduleSettlementAccessRetry:(dispatch_block_t)retry afterDelay:(NSTimeInterval)delay;
- (void)handleRestoredTransactions:(NSArray<SKPaymentTransaction *> *)transactions;
- (void)handleTransactionsWithUnavailableProducts:(NSArray<SKPaymentTransaction *> *)transactions;
- (void)handlePurchasedTransaction:(SKPaymentTransaction *)transaction forProduct:(SKProduct *)product;
- (void)handleStoredPurchaseAcknowledgment:(NSString *)transactionID owner:(NSString *)owner;
- (void)handleDeferredTransaction:(SKPaymentTransaction *)transaction forProduct:(SKProduct *)product;
- (void)handleRemovedTransactions:(NSArray<SKPaymentTransaction *> *)transactions;
- (void)actualizeEntitlements:(QONEntitlementsCompletionHandler)completion;
- (BOOL)startSettlementAccessRefreshIfStable;

@end

@interface QNAPIClient (SettlementTestPrivate)
- (void)processDictRequest:(NSURLRequest *)request completion:(QNAPIClientDictCompletionHandler)completion;
- (void)schedulePurchaseRetry:(dispatch_block_t)retry afterDelay:(NSTimeInterval)delay;
- (void)scheduleStoredPurchaseRetry:(dispatch_block_t)retry afterDelay:(NSTimeInterval)delay;
- (NSDate *)purchaseRetryDate;
- (void)processStorePurchasesRequests;
- (void)storeRequestIfNeeded:(NSURLRequest *)request;
- (void)dataTaskWithRequest:(NSURLRequest *)request completion:(QNAPIClientCommonCompletionHandler)completion;
@end

@interface QNProductCenterManagerIdentifyRemoteConfigTests : XCTestCase

@property (nonatomic, strong) id mockClient;
@property (nonatomic, strong) id mockUserInfoService;
@property (nonatomic, strong) id mockIdentityManager;
@property (nonatomic, strong) id mockRemoteConfigManager;
@property (nonatomic, strong) id mockLocalStorage;
@property (nonatomic, strong) id mockPaymentQueue;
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
  _mockPaymentQueue = OCMClassMock([SKPaymentQueue class]);
  OCMStub([_mockPaymentQueue defaultQueue]).andReturn(_mockPaymentQueue);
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
  [_mockPaymentQueue stopMocking];

  [super tearDown];
}

- (void)logoutWithPendingIdentity {
  [_manager setValue:@"pending_login" forKey:@"pendingIdentityUserID"];
  [_manager logout];
}

- (void)testCachedExternalIDOnTheInstallationUidRefreshesEntitlements {
  _manager.launchingFinished = YES;
  [_manager setApiClient:_mockClient];
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"installation_uid");
  OCMStub([_mockUserInfoService obtainCustomIdentityUserID]).andReturn(@"login");
  __block BOOL bindingVerified = NO;
  OCMStub([_mockUserInfoService hasVerifiedIdentityBinding]).andDo(^(NSInvocation *invocation) {
    BOOL value = bindingVerified;
    [invocation setReturnValue:&value];
  });
  OCMExpect([_mockUserInfoService markCurrentIdentityBindingVerified]).andDo(^(NSInvocation *invocation) {
    bindingVerified = YES;
  });
  OCMStub(([_mockIdentityManager identify:@"login"
                               completion:[OCMArg invokeBlockWithArgs:@"installation_uid", [NSNull null], nil]]));
  __block QNAPIClientDictCompletionHandler refreshReply;
  OCMStub([_mockClient launchRequest:QONRequestTriggerIdentify completion:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained QNAPIClientDictCompletionHandler block;
    [invocation getArgument:&block atIndex:3];
    refreshReply = [block copy];
  });
  [_manager setValue:@{@"old-access": [QONEntitlement new]} forKey:@"entitlements"];
  OCMExpect([_mockLocalStorage removeObjectForKey:kKeyQUserDefaultsPermissions]);
  OCMExpect([_mockLocalStorage removeObjectForKey:kKeyQUserDefaultsPermissionsTimestamp]);

  [_manager identify:@"login" completion:nil];
  __block NSUInteger callbacks = 0;
  [_manager checkEntitlements:^(NSDictionary<NSString *, QONEntitlement *> *entitlements, NSError *error) {
    XCTAssertNil(error);
    XCTAssertTrue(entitlements[@"premium"].isActive);
    XCTAssertNil(entitlements[@"old-access"]);
    callbacks++;
  }];
  [self waitForIdentityCallbacks];
  XCTAssertEqual(callbacks, 0u);
  XCTAssertNotNil(refreshReply);
  OCMVerify([_mockRemoteConfigManager bindFirstExternalIdentity]);
  OCMVerifyAll(_mockLocalStorage);
  if (refreshReply) {
    refreshReply(@{@"success": @YES, @"data": @{
      @"uid": @"installation_uid", @"timestamp": @1, @"permissions": @[@{@"id": @"premium", @"active": @YES}]
    }}, nil);
  }
  [self waitForIdentityCallbacks];
  [self waitForIdentityCallbacks];
  XCTAssertEqual(callbacks, 1u);
  XCTAssertTrue(bindingVerified);
  XCTestExpectation *repeated = [self expectationWithDescription:@"The verified same-UID identity reuses access"];
  [_manager identify:@"login" completion:^(QONUser *user, NSError *error) {
    XCTAssertNil(error);
    XCTAssertTrue(self.manager.launchResult.entitlements[@"premium"].isActive);
    [repeated fulfill];
  }];
  [self waitForExpectationsWithTimeout:1 handler:nil];
  OCMVerify(times(1), [_mockIdentityManager identify:@"login" completion:OCMOCK_ANY]);
}

- (void)testLogoutOnTheInstallationUidRefreshesCachedEntitlements {
  _manager.launchingFinished = YES;
  [_manager setApiClient:_mockClient];
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"installation_uid");
  OCMStub([_mockUserInfoService obtainCustomIdentityUserID]).andReturn(@"login");
  OCMStub([_mockIdentityManager logoutIfNeeded]).andReturn(NO);
  __block QNAPIClientDictCompletionHandler logoutReply;
  OCMStub([_mockClient launchRequest:QONRequestTriggerLogout completion:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained QNAPIClientDictCompletionHandler block;
    [invocation getArgument:&block atIndex:3];
    logoutReply = [block copy];
  });
  [_manager setValue:@{@"logged-in-access": [QONEntitlement new]} forKey:@"entitlements"];

  [_manager logout];
  [self waitForIdentityCallbacks];
  XCTAssertNotNil(logoutReply);
  __block NSUInteger callbacks = 0;
  [_manager checkEntitlements:^(NSDictionary *entitlements, NSError *error) {
    XCTAssertNil(error);
    XCTAssertNil(entitlements[@"logged-in-access"]);
    callbacks++;
  }];
  XCTAssertEqual(callbacks, 0u);
  XCTAssertNotNil(logoutReply);
  if (logoutReply) {
    logoutReply(@{@"success": @YES, @"data": @{@"uid": @"installation_uid", @"timestamp": @1, @"permissions": @[]}}, nil);
  }
  [self waitForIdentityCallbacks];
  XCTAssertEqual(callbacks, 1u);
}

- (void)testIdentifySucceedsWhenANewerPurchasePublishesAccessForTheSameGeneration {
  [self assertIdentifyUsesCurrentAccessAfterPurchaseRequiringVerification:NO];
}

- (void)testIdentifyRepeatsAccessReadWhenAnOverlappingPurchaseRequiresVerification {
  [self assertIdentifyUsesCurrentAccessAfterPurchaseRequiringVerification:YES];
}

- (void)assertIdentifyUsesCurrentAccessAfterPurchaseRequiringVerification:(BOOL)requiresVerification {
  _manager.launchingFinished = YES;
  [_manager setApiClient:_mockClient];
  id store = OCMClassMock([QNStoreKitService class]);
  [_manager setValue:store forKey:@"storeKitService"];
  [_manager setValue:@(QONLaunchModeSubscriptionManagement) forKey:@"launchMode"];
  __block NSString *activeUID = @"installation_uid";
  OCMStub([_mockUserInfoService obtainUserID]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSString *value = activeUID;
    [invocation setReturnValue:&value];
  });
  OCMStub([_mockUserInfoService storeIdentity:@"linked_uid"]).andDo(^(NSInvocation *invocation) {
    activeUID = @"linked_uid";
  });
  OCMStub(([_mockIdentityManager identify:@"login"
                               completion:[OCMArg invokeBlockWithArgs:@"linked_uid", [NSNull null], nil]]));
  __block QNAPIClientDictCompletionHandler identifyAccessReply;
  __block NSUInteger accessReads = 0;
  __block NSUInteger identityCallbacks = 0;
  OCMStub([_mockClient launchRequest:QONRequestTriggerIdentify completion:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained QNAPIClientDictCompletionHandler reply;
    [invocation getArgument:&reply atIndex:3];
    identifyAccessReply = [reply copy];
    accessReads++;
  });
  OCMReject([_mockRemoteConfigManager userChangingRequestFailedWithError:OCMOCK_ANY]);
  XCTestExpectation *identified = [[XCTestExpectation alloc] initWithDescription:@"Identify completes using current access"];
  [_manager identify:@"login" completion:^(QONUser *user, NSError *error) {
    XCTAssertNil(error);
    XCTAssertEqualObjects(user.qonversionId, @"linked_uid");
    identityCallbacks++;
    [identified fulfill];
  }];
  [self waitForIdentityCallbacks];
  XCTAssertNotNil(identifyAccessReply);
  XCTAssertEqual(accessReads, 1u);

  OCMStub(([store receipt:[OCMArg invokeBlockWithArgs:@"synthetic-receipt", nil]]));
  SKPaymentTransaction *transaction = OCMClassMock([SKPaymentTransaction class]);
  OCMStub([transaction transactionState]).andReturn(SKPaymentTransactionStatePurchased);
  OCMStub([transaction transactionIdentifier]).andReturn(@"new-purchase");
  SKProduct *product = OCMClassMock([SKProduct class]);
  OCMStub([product productIdentifier]).andReturn(@"example");
  NSDictionary *currentAccess = @{@"success": @YES, @"data": @{
    @"uid": @"linked_uid", @"timestamp": @2, @"permissions": @[@{@"id": @"current", @"active": @YES}]
  }};
  NSDictionary *accepted = requiresVerification ? @{@"success": @YES, @"data": @{@"uid": @"linked_uid"}} : currentAccess;
  OCMExpect(([_mockClient purchaseRequestWith:product transaction:transaction receipt:@"synthetic-receipt" purchaseOptions:nil
                         userID:@"linked_uid" requestTrigger:QONRequestTriggerPurchase
                     completion:[OCMArg invokeBlockWithArgs:accepted, [NSNull null], nil]]));
  XCTestExpectation *finished = [[XCTestExpectation alloc] initWithDescription:@"StoreKit transaction finishes"];
  OCMExpect([store finishTransaction:transaction]).andDo(^(NSInvocation *invocation) {
    [finished fulfill];
  });
  [_manager handlePurchasedTransaction:transaction forProduct:product];
  [self waitForIdentityCallbacks];
  [self waitForIdentityCallbacks];
  if (requiresVerification) {
    OCMVerify(never(), [store finishTransaction:transaction]);
  } else {
    XCTAssertTrue(_manager.launchResult.entitlements[@"current"].isActive);
  }
  if (identifyAccessReply) {
    identifyAccessReply(@{@"success": @YES, @"data": @{
      @"uid": @"linked_uid", @"timestamp": @1, @"permissions": @[@{@"id": @"stale", @"active": @YES}]
    }}, nil);
  }
  if (requiresVerification) {
    [self waitForIdentityCallbacks];
    XCTAssertEqual(identityCallbacks, 0u);
    XCTAssertEqual(accessReads, 2u);
    if (accessReads == 2) {
      identifyAccessReply(currentAccess, nil);
    }
  } else {
    XCTAssertEqual(accessReads, 1u);
  }
  XCTAssertEqual(([XCTWaiter waitForExpectations:@[identified, finished] timeout:1]), XCTWaiterResultCompleted);
  XCTAssertTrue(_manager.launchResult.entitlements[@"current"].isActive);
  XCTAssertEqual(identityCallbacks, 1u);
  XCTAssertNil(_manager.launchResult.entitlements[@"stale"]);
  XCTAssertFalse([[_manager valueForKey:@"needsEntitlementRefresh"] boolValue]);
  OCMVerify(times(1), [store finishTransaction:transaction]);
  OCMVerifyAll(_mockRemoteConfigManager);
  OCMVerifyAll(_mockClient);
  OCMVerifyAll(store);
  [store stopMocking];
}

- (void)testIdentityRefreshRejectsAReplyWithoutItsUid {
  _manager.launchingFinished = YES;
  [_manager setApiClient:_mockClient];
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"installation_uid");
  OCMStub([_mockUserInfoService obtainCustomIdentityUserID]).andReturn(@"login");
  OCMStub(([_mockIdentityManager identify:@"login"
                               completion:[OCMArg invokeBlockWithArgs:@"installation_uid", [NSNull null], nil]]));
  NSDictionary *partial = @{@"success": @YES, @"data": @{@"timestamp": @123, @"permissions": @[]}};
  OCMStub(([_mockClient launchRequest:QONRequestTriggerIdentify
                          completion:[OCMArg invokeBlockWithArgs:partial, [NSNull null], nil]]));
  XCTestExpectation *completed = [self expectationWithDescription:@"Malformed refresh errors"];
  OCMReject([_mockLocalStorage storeObject:OCMOCK_ANY forKey:kKeyQUserDefaultsPermissions]);
  [_manager identify:@"login" completion:^(QONUser *user, NSError *error) {
    XCTAssertNil(user);
    XCTAssertEqual(error.code, QONErrorCodeResponseParsingFailed);
    [completed fulfill];
  }];
  [self waitForExpectationsWithTimeout:1 handler:nil];
  OCMVerifyAll(_mockLocalStorage);
}

- (void)testEntitlementWaiterReceivesAccessFromTheRestoredUid {
  id store = OCMClassMock([QNStoreKitService class]);
  [_manager setValue:store forKey:@"storeKitService"];
  [_manager setApiClient:_mockClient];
  _manager.launchingFinished = YES;
  __block NSString *activeUID = @"installation_uid";
  OCMStub([_mockUserInfoService obtainUserID]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSString *value = activeUID;
    [invocation setReturnValue:&value];
  });
  OCMStub([_mockUserInfoService storeIdentity:@"restored_uid"]).andDo(^(NSInvocation *invocation) {
    activeUID = @"restored_uid";
  });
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
    XCTAssertEqualObjects(activeUID, @"restored_uid");
    [checked fulfill];
  }];
  [self waitForExpectationsWithTimeout:1 handler:nil];
  OCMVerify([_mockUserInfoService storeIdentity:@"restored_uid"]);
  [self waitForIdentityCallbacks];
  [store stopMocking];
}

- (void)testActualizePermissionsReplyAfterLogoutDoesNotRestoreAccess {
  _manager.launchingFinished = YES;
  [_manager setApiClient:_mockClient];
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"installation_uid");
  OCMStub([_mockUserInfoService obtainCustomIdentityUserID]).andReturn(@"login");
  OCMStub([_mockIdentityManager logoutIfNeeded]).andReturn(NO);
  __block QNAPIClientDictCompletionHandler refreshReply;
  OCMStub([_mockClient launchRequest:QONRequestTriggerActualizePermissions completion:OCMOCK_ANY])
    .andDo(^(NSInvocation *invocation) {
      __unsafe_unretained QNAPIClientDictCompletionHandler block;
      [invocation getArgument:&block atIndex:3];
      refreshReply = [block copy];
    });
  __block NSUInteger callbacks = 0;
  [_manager launchWithTrigger:QONRequestTriggerActualizePermissions completion:^(QONLaunchResult *result, NSError *error) {
    XCTAssertEqual(error.code, NSURLErrorCancelled);
    callbacks++;
  }];
  [self logoutWithPendingIdentity];
  OCMReject([_mockLocalStorage storeObject:OCMOCK_ANY forKey:kKeyQUserDefaultsPermissions]);
  XCTAssertNotNil(refreshReply);
  if (refreshReply) {
    refreshReply(@{@"success": @YES, @"data": @{
      @"uid": @"installation_uid", @"timestamp": @1, @"permissions": @[@{@"id": @"previous-account", @"active": @YES}]
    }}, nil);
  }
  XCTAssertEqual(callbacks, 1u);
  XCTAssertNil(_manager.launchResult);
  XCTAssertNil([_manager valueForKey:@"entitlements"]);
  OCMVerifyAll(_mockLocalStorage);
}

- (void)testInitReplyFromBeforeLogoutCannotReplaceTheLaunchCache {
  OCMStub([_mockUserInfoService obtainCustomIdentityUserID]).andReturn(@"login");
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

- (void)testAnonymousLogoutAllowsTheCurrentInitializationToComplete {
  [_manager setApiClient:_mockClient];
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"installation_uid");
  __block QNAPIClientDictCompletionHandler initReply;
  OCMStub([_mockClient launchRequest:QONRequestTriggerInit completion:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained QNAPIClientDictCompletionHandler block;
    [invocation getArgument:&block atIndex:3];
    initReply = [block copy];
  });
  [_manager launchWithTrigger:QONRequestTriggerInit completion:nil];
  [_manager logout];
  XCTAssertFalse(_manager.launchingFinished);
  __block BOOL called = NO;
  [_manager userInfo:^(QONUser *user, NSError *error) {
    XCTAssertNil(error);
    XCTAssertNotNil(user);
    called = YES;
  }];
  XCTAssertFalse(called);
  XCTAssertNotNil(initReply);
  if (initReply) {
    initReply(@{@"success": @YES, @"data": @{
      @"uid": @"installation_uid", @"timestamp": @1, @"permissions": @[]
    }}, nil);
  }
  XCTAssertTrue(called);
}

- (void)testSynchronousSettlementRefreshFailureDeliversAfterReleasingTheLock {
  _manager.launchingFinished = YES;
  [_manager setApiClient:_mockClient];
  [_manager setValue:@YES forKey:@"settlementAccessRefreshPending"];
  NSError *rateLimit = [QONErrors errorWithQONErrorCode:QONErrorCodeApiRateLimitExceeded];
  OCMStub(([_mockClient launchRequest:QONRequestTriggerActualizePermissions
                          completion:[OCMArg invokeBlockWithArgs:[NSNull null], rateLimit, nil]]));
  XCTestExpectation *completed = [self expectationWithDescription:@"The entitlement callback follows the locked refresh"];
  __block BOOL refreshReturned = NO;
  QONEntitlementsCompletionHandler waiting = ^(NSDictionary *entitlements, NSError *error) {
    XCTAssertTrue(refreshReturned);
    XCTAssertEqual(entitlements.count, 0u);
    XCTAssertEqualObjects(error, rateLimit);
    dispatch_semaphore_t acquired = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
      @synchronized (self.manager) {
        dispatch_semaphore_signal(acquired);
      }
    });
    XCTAssertEqual(dispatch_semaphore_wait(acquired, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)), 0);
    [completed fulfill];
  };
  NSMutableArray *entitlements = [_manager valueForKey:@"entitlementsBlocks"];
  [entitlements addObject:[waiting copy]];
  XCTAssertTrue([_manager startSettlementAccessRefreshIfStable]);
  refreshReturned = YES;
  [self waitForExpectationsWithTimeout:1 handler:nil];
}

- (void)testLogoutCancelsUncommittedIdentifyAndPreservesCurrentOfferings {
  _manager.launchingFinished = YES;
  _manager.launchResult = [QNMapper fillLaunchResult:@{@"uid": @"installation_uid", @"timestamp": @1}];
  QONOfferings *original = [QONOfferings new];
  _manager.launchResult.offerings = original;
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"installation_uid");
  __block QNIdentityCompletionHandler identityReply;
  OCMStub([_mockIdentityManager identify:@"login" completion:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained QNIdentityCompletionHandler reply;
    [invocation getArgument:&reply atIndex:3];
    identityReply = [reply copy];
  });
  XCTestExpectation *cancelled = [self expectationWithDescription:@"The identify never applies"];
  [_manager identify:@"login" completion:^(QONUser *user, NSError *error) {
    XCTAssertNil(user);
    XCTAssertEqual(error.code, NSURLErrorCancelled);
    [cancelled fulfill];
  }];
  [_manager logout];
  OCMReject([_mockUserInfoService storeIdentity:@"linked_uid"]);
  XCTAssertNotNil(identityReply);
  if (identityReply) {
    identityReply(@"linked_uid", nil);
  }
  XCTestExpectation *unchanged = [self expectationWithDescription:@"The anonymous offerings remain available"];
  [_manager offerings:^(QONOfferings *offerings, NSError *error) {
    XCTAssertEqual(offerings, original);
    XCTAssertNil(error);
    [unchanged fulfill];
  }];
  [self waitForExpectationsWithTimeout:1 handler:nil];
  OCMVerifyAll(_mockUserInfoService);
}

- (void)testInlineProductsRateLimitReleasesTheLockBeforeResumingTargeting {
  _manager.launchingFinished = YES;
  [_manager setApiClient:_mockClient];
  NSError *rateLimit = [QONErrors errorWithQONErrorCode:QONErrorCodeApiRateLimitExceeded];
  _manager.launchError = rateLimit;
  OCMStub(([_mockClient launchRequest:QONRequestTriggerProducts
                          completion:[OCMArg invokeBlockWithArgs:[NSNull null], rateLimit, nil]]));
  XCTestExpectation *targetingResumed = [self expectationWithDescription:@"Targeting resumes after the product request returns"];
  __block BOOL productsReturned = NO;
  OCMExpect([_mockRemoteConfigManager handlePendingRequests]).andDo(^(NSInvocation *invocation) {
    XCTAssertTrue(productsReturned);
    [targetingResumed fulfill];
  });
  XCTestExpectation *catalogCompleted = [self expectationWithDescription:@"The product error reaches the caller"];
  [_manager products:^(NSDictionary *products, NSError *error) {
    XCTAssertEqualObjects(error, rateLimit);
    [catalogCompleted fulfill];
  }];
  productsReturned = YES;
  [self waitForExpectationsWithTimeout:1 handler:nil];
  OCMVerifyAll(_mockRemoteConfigManager);
}

- (void)testAnonymousLogoutAllowsAnInFlightAccessRefreshToComplete {
  _manager.launchingFinished = YES;
  [_manager setApiClient:_mockClient];
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"installation_uid");
  __block QNAPIClientDictCompletionHandler reply;
  OCMStub([_mockClient launchRequest:QONRequestTriggerActualizePermissions completion:OCMOCK_ANY])
    .andDo(^(NSInvocation *invocation) {
      __unsafe_unretained QNAPIClientDictCompletionHandler block;
      [invocation getArgument:&block atIndex:3];
      reply = [block copy];
    });
  __block BOOL completed = NO;
  [_manager actualizeEntitlements:^(NSDictionary *entitlements, NSError *error) {
    XCTAssertNil(error);
    XCTAssertTrue([entitlements[@"refreshed"] isActive]);
    completed = YES;
  }];
  [_manager logout];
  XCTAssertFalse(completed);
  XCTAssertNotNil(reply);
  if (reply) {
    reply(@{@"success": @YES, @"data": @{
      @"uid": @"installation_uid", @"timestamp": @1, @"permissions": @[@{@"id": @"refreshed", @"active": @YES}]
    }}, nil);
  }
  XCTAssertTrue(completed);
}

- (void)testUserInfoDropsOriginalAppVersionFromThePreviousUid {
  _manager.launchingFinished = YES;
  __block NSString *activeUID = @"previous_uid";
  OCMStub([_mockUserInfoService obtainUserID]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSString *value = activeUID;
    [invocation setReturnValue:&value];
  });
  QONUser *previousUser = OCMClassMock([QONUser class]);
  OCMStub([previousUser qonversionId]).andReturn(@"previous_uid");
  OCMStub([previousUser originalAppVersion]).andReturn(@"1.2.3");
  [_manager setValue:previousUser forKey:@"user"];
  XCTestExpectation *previousCallback = [self expectationWithDescription:@"Current UID preserves its metadata"];
  [_manager userInfo:^(QONUser *user, NSError *error) {
    XCTAssertNil(error);
    XCTAssertEqualObjects(user.originalAppVersion, @"1.2.3");
    [previousCallback fulfill];
  }];
  activeUID = @"next_uid";
  XCTestExpectation *nextCallback = [self expectationWithDescription:@"New UID does not reuse metadata"];
  [_manager userInfo:^(QONUser *user, NSError *error) {
    XCTAssertNil(error);
    XCTAssertEqualObjects(user.qonversionId, @"next_uid");
    XCTAssertNil(user.originalAppVersion);
    [nextCallback fulfill];
  }];
  [self waitForExpectationsWithTimeout:1 handler:nil];
}

- (void)testBackgroundUserInfoDeliveryIsCancelledIfLogoutWinsTheMainQueue {
  _manager.launchingFinished = YES;
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"installation_uid");
  XCTestExpectation *completed = [self expectationWithDescription:@"User info callback cancelled"];
  dispatch_queue_t queue = dispatch_queue_create("io.qonversion.tests.user-info", DISPATCH_QUEUE_SERIAL);
  dispatch_semaphore_t returned = dispatch_semaphore_create(0);
  dispatch_async(queue, ^{
    [self.manager userInfo:^(QONUser *user, NSError *error) {
      XCTAssertNil(user);
      XCTAssertEqual(error.code, NSURLErrorCancelled);
      [completed fulfill];
    }];
    dispatch_semaphore_signal(returned);
  });
  XCTAssertEqual(dispatch_semaphore_wait(returned, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)), 0);
  [self logoutWithPendingIdentity];
  [self waitForExpectationsWithTimeout:1 handler:nil];
}

- (void)testLogoutCancelsQueuedIdentifyWithoutRetiringAnonymousInitialization {
  id store = OCMClassMock([QNStoreKitService class]);
  [_manager setValue:store forKey:@"storeKitService"];
  [_manager setApiClient:_mockClient];
  __block QNAPIClientDictCompletionHandler initReply;
  OCMStub([_mockClient launchRequest:QONRequestTriggerInit completion:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained QNAPIClientDictCompletionHandler block;
    [invocation getArgument:&block atIndex:3];
    initReply = [block copy];
  });
  OCMReject([_mockClient launchRequest:QONRequestTriggerProducts completion:OCMOCK_ANY]);
  OCMReject([_mockIdentityManager identify:@"pending_login" completion:OCMOCK_ANY]);
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"installation_uid");
  OCMStub([store getLoadedProducts]).andReturn(@[@"loaded"]);
  [_manager launchWithTrigger:QONRequestTriggerInit completion:nil];
  XCTestExpectation *cancelled = [self expectationWithDescription:@"The queued identify is cancelled"];
  [_manager identify:@"pending_login" completion:^(QONUser *user, NSError *error) {
    XCTAssertNil(user);
    XCTAssertEqual(error.code, NSURLErrorCancelled);
    [cancelled fulfill];
  }];
  [_manager logout];
  __block NSUInteger callbacks = 0;
  XCTestExpectation *catalogReady = [self expectationWithDescription:@"The original init publishes its catalog"];
  [_manager products:^(NSDictionary *products, NSError *error) {
    XCTAssertNil(error);
    callbacks++;
    [catalogReady fulfill];
  }];
  XCTAssertEqual(callbacks, 0u);
  XCTAssertNotNil(initReply);
  if (initReply) {
    initReply(@{@"success": @YES, @"data": @{@"uid": @"installation_uid", @"timestamp": @1, @"permissions": @[]}}, nil);
  }
  [self waitForExpectationsWithTimeout:1 handler:nil];
  XCTAssertEqual(callbacks, 1u);
  [store stopMocking];
}

- (void)testPurchaseLoadsAnUnattemptedStoreProductWhileAnotherSkuIsAlreadyLoaded {
  _manager.launchingFinished = YES;
  id store = OCMClassMock([QNStoreKitService class]);
  [_manager setValue:store forKey:@"storeKitService"];
  SKProduct *existing = OCMClassMock([SKProduct class]);
  OCMStub([existing productIdentifier]).andReturn(@"already_loaded");
  OCMStub([store getLoadedProducts]).andReturn(@[existing]);
  QONProduct *product = [QONProduct new];
  product.qonversionID = @"new-product";
  product.storeID = @"new_store_id";
  _manager.launchResult = [QONLaunchResult new];
  _manager.launchResult.products = @{product.qonversionID: product};
  OCMExpect([store loadProducts:[NSSet setWithObject:product.storeID]]);
  __block BOOL replied = NO;
  [_manager purchaseWithResult:product options:nil completion:^(QONPurchaseResult *result) { replied = YES; }];
  XCTAssertFalse(replied);
  OCMVerifyAll(store);
  SKProduct *loaded = OCMClassMock([SKProduct class]);
  OCMStub([store productAt:product.storeID]).andReturn(loaded);
  OCMExpect([store purchase:product.storeID options:nil identityId:OCMOCK_ANY]).andReturn(loaded);
  [_manager handleProducts:@[loaded]];
  [self waitForIdentityCallbacks];
  OCMVerifyAll(store);
  [store stopMocking];
}

- (void)testNewPurchaseRetriesItsMissingSkuAfterAnUnrelatedStoreKitLoad {
  _manager.launchingFinished = YES;
  id store = OCMClassMock([QNStoreKitService class]);
  [_manager setValue:store forKey:@"storeKitService"];
  QONProduct *wanted = [QONProduct new];
  wanted.qonversionID = @"wanted";
  wanted.storeID = @"wanted_sku";
  QONProduct *catalogAddition = [QONProduct new];
  catalogAddition.qonversionID = @"other";
  catalogAddition.storeID = @"other_sku";
  _manager.launchResult = [QONLaunchResult new];
  _manager.launchResult.products = @{@"wanted": wanted};
  OCMExpect([store loadProducts:[NSSet setWithObject:@"wanted_sku"]]);
  [_manager products:^(NSDictionary *products, NSError *error) {}];
  [_manager handleProducts:@[]];
  OCMVerifyAll(store);
  _manager.launchResult.products = @{@"wanted": wanted, @"other": catalogAddition};
  OCMExpect([store loadProducts:[NSSet setWithObject:@"other_sku"]]);
  [_manager handleProducts:@[]];
  OCMVerifyAll(store);
  __block BOOL replied = NO;
  [_manager purchaseWithResult:wanted options:nil completion:^(QONPurchaseResult *result) { replied = YES; }];
  XCTAssertFalse(replied);

  SKProduct *other = OCMClassMock([SKProduct class]);
  OCMStub([store productAt:@"other_sku"]).andReturn(other);
  OCMExpect([store loadProducts:[NSSet setWithObject:@"wanted_sku"]]);
  [_manager handleProducts:@[other]];
  XCTAssertFalse(replied);
  OCMVerifyAll(store);
  SKProduct *loaded = OCMClassMock([SKProduct class]);
  OCMStub([store productAt:@"wanted_sku"]).andReturn(loaded);
  OCMExpect([store purchase:@"wanted_sku" options:nil identityId:OCMOCK_ANY]).andReturn(loaded);
  [_manager handleProducts:@[loaded]];
  [self waitForIdentityCallbacks];
  OCMVerifyAll(store);
  [store stopMocking];
}

- (void)testNewPurchaseRetriesAMissingSkuAndStopsWhenStoreKitOmitsItAgain {
  _manager.launchingFinished = YES;
  id store = OCMClassMock([QNStoreKitService class]);
  [_manager setValue:store forKey:@"storeKitService"];
  QONProduct *product = [QONProduct new];
  product.storeID = @"unavailable_sku";
  product.qonversionID = @"unavailable";
  _manager.launchResult = [QONLaunchResult new];
  _manager.launchResult.products = @{@"unavailable": product};
  __block NSUInteger attempts = 0;
  OCMStub([store loadProducts:[NSSet setWithObject:@"unavailable_sku"]]).andDo(^(NSInvocation *invocation) {
    attempts++;
  });
  [_manager products:^(NSDictionary *products, NSError *error) {}];
  [_manager handleProducts:@[]];
  SKProduct *unrelated = OCMClassMock([SKProduct class]);
  OCMStub([unrelated productIdentifier]).andReturn(@"another_sku");
  OCMStub([store getLoadedProducts]).andReturn(@[unrelated]);
  __block BOOL called = NO;
  [_manager purchaseWithResult:product options:nil completion:^(QONPurchaseResult *result) {
    XCTAssertEqual(result.error.code, QONErrorCodeProductNotFound);
    called = YES;
  }];
  XCTAssertFalse(called);
  XCTAssertEqual(attempts, 2u);
  [_manager handleProducts:@[]];
  [self waitForIdentityCallbacks];
  [self waitForIdentityCallbacks];
  XCTAssertTrue(called);
  XCTAssertEqual(attempts, 2u);

  __block BOOL productAvailable = NO;
  [_manager products:^(NSDictionary<NSString *, QONProduct *> *products, NSError *error) {
    XCTAssertNil(error);
    XCTAssertNotNil(products[@"unavailable"].skProduct);
    productAvailable = YES;
  }];
  XCTAssertEqual(attempts, 3u);
  XCTAssertFalse(productAvailable);
  SKProduct *available = OCMClassMock([SKProduct class]);
  OCMStub([store productAt:@"unavailable_sku"]).andReturn(available);
  [_manager handleProducts:@[available]];
  [self waitForIdentityCallbacks];
  XCTAssertTrue(productAvailable);
  [store stopMocking];
}

- (void)testQueuedProductDeliveryCancelsAfterAccountTransition {
  _manager.launchingFinished = YES;
  _manager.launchResult = [QONLaunchResult new];
  XCTestExpectation *completed = [self expectationWithDescription:@"Old product callback cancelled"];
  dispatch_queue_t queue = dispatch_queue_create("io.qonversion.tests.products", DISPATCH_QUEUE_SERIAL);
  dispatch_semaphore_t returned = dispatch_semaphore_create(0);
  dispatch_async(queue, ^{
    [self.manager products:^(NSDictionary *products, NSError *error) {
      XCTAssertEqualObjects(products, @{});
      XCTAssertEqual(error.code, NSURLErrorCancelled);
      [completed fulfill];
    }];
    dispatch_semaphore_signal(returned);
  });
  XCTAssertEqual(dispatch_semaphore_wait(returned, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)), 0);
  [self logoutWithPendingIdentity];
  [self waitForExpectationsWithTimeout:1 handler:nil];
}

- (void)testAccountTransitionWaitsForScheduledCatalogDelivery {
  _manager.launchingFinished = YES;
  _manager.launchResult = [QONLaunchResult new];
  XCTestExpectation *completed = [self expectationWithDescription:@"Logout completes after catalog delivery"];
  dispatch_queue_t requestQueue = dispatch_queue_create("io.qonversion.tests.products", DISPATCH_QUEUE_SERIAL);
  dispatch_queue_t logoutQueue = dispatch_queue_create("io.qonversion.tests.logout", DISPATCH_QUEUE_SERIAL);
  dispatch_semaphore_t logoutReturned = dispatch_semaphore_create(0);
  dispatch_async(requestQueue, ^{
    [self.manager products:^(NSDictionary *products, NSError *error) {
      XCTAssertNil(error);
      [self.manager setValue:@"pending_login" forKey:@"pendingIdentityUserID"];
      NSNumber *generation = [self.manager valueForKey:@"identityGeneration"];
      dispatch_async(logoutQueue, ^{
        [self.manager logout];
        dispatch_semaphore_signal(logoutReturned);
        dispatch_async(dispatch_get_main_queue(), ^{
          dispatch_async(dispatch_get_main_queue(), ^{
            XCTAssertNotEqualObjects([self.manager valueForKey:@"identityGeneration"], generation);
            [completed fulfill];
          });
        });
      });
      XCTAssertEqual(dispatch_semaphore_wait(logoutReturned, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)), 0);
      XCTAssertEqualObjects([self.manager valueForKey:@"identityGeneration"], generation);
    }];
  });
  [self waitForExpectationsWithTimeout:2 handler:nil];
}

- (void)testRemoteConfigCallbackCanWaitForAWorkerQueuingIdentityChanges {
  _manager.launchingFinished = YES;
  [_manager setApiClient:_mockClient];
  QONRemoteConfigManager *remoteConfig = [QONRemoteConfigManager new];
  remoteConfig.productCenterManager = _manager;
  _manager.remoteConfigManager = remoteConfig;
  id targetingService = OCMClassMock([QONRemoteConfigService class]);
  remoteConfig.remoteConfigService = targetingService;
  OCMReject([targetingService attachUserToExperiment:@"experiment" groupId:@"group" completion:OCMOCK_ANY]);
  QONRemoteConfig *cached = [QONRemoteConfig new];
  QONRemoteConfigLoadingState *state = [QONRemoteConfigLoadingState new];
  state.loadedConfig = cached;
  NSMutableDictionary *states = [remoteConfig valueForKey:@"loadingStates"];
  states[@"paywall"] = state;
  XCTestExpectation *changed = [self expectationWithDescription:@"The queued identity change is applied"];
  XCTestExpectation *cancelled = [self expectationWithDescription:@"The previous account's attach is cancelled"];
  dispatch_semaphore_t workerReturned = dispatch_semaphore_create(0);
  [remoteConfig obtainRemoteConfigWithContextKey:@"paywall" completion:^(QONRemoteConfig *config, NSError *error) {
    XCTAssertEqual(config, cached);
    XCTAssertNil(error);
    [self.manager setValue:@"pending_login" forKey:@"pendingIdentityUserID"];
    NSNumber *generation = [self.manager valueForKey:@"identityGeneration"];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
      [remoteConfig invalidateRemoteConfigsCache];
      [self.manager logout];
      [remoteConfig attachUserToExperiment:@"experiment" groupId:@"group" completion:^(BOOL success, NSError *error) {
        XCTAssertFalse(success);
        XCTAssertEqual(error.code, NSURLErrorCancelled);
        [cancelled fulfill];
      }];
      dispatch_semaphore_signal(workerReturned);
      dispatch_async(dispatch_get_main_queue(), ^{
        dispatch_async(dispatch_get_main_queue(), ^{
          XCTAssertNotEqualObjects([self.manager valueForKey:@"identityGeneration"], generation);
          XCTAssertNil(state.loadedConfig);
          [changed fulfill];
        });
      });
    });
    XCTAssertEqual(dispatch_semaphore_wait(workerReturned, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)), 0);
    XCTAssertEqualObjects([self.manager valueForKey:@"identityGeneration"], generation);
    XCTAssertEqual(state.loadedConfig, cached);
  }];
  [self waitForExpectationsWithTimeout:2 handler:nil];
  OCMVerifyAll(targetingService);
  [targetingService stopMocking];
  _manager.remoteConfigManager = _mockRemoteConfigManager;
}

- (void)testWarmOfferingsWaitForANativeRestoreOnTheSameAccount {
  [self assertWarmOfferingsWaitForNativeRestoreWithUid:@"installation_uid"];
}

- (void)testWarmOfferingsAreCancelledAfterNativeRestoreSwitchesTheAccount {
  [self assertWarmOfferingsWaitForNativeRestoreWithUid:@"restored_uid"];
}

- (void)assertWarmOfferingsWaitForNativeRestoreWithUid:(NSString *)restoredUID {
  id store = OCMClassMock([QNStoreKitService class]);
  [_manager setValue:store forKey:@"storeKitService"];
  [_manager setApiClient:_mockClient];
  _manager.launchingFinished = YES;
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"installation_uid");
  QONOfferings *previousOfferings = OCMClassMock([QONOfferings class]);
  _manager.launchResult = [QNMapper fillLaunchResult:@{@"uid": @"installation_uid", @"timestamp": @1}];
  _manager.launchResult.offerings = previousOfferings;
  QONProduct *catalogProduct = [QONProduct new];
  catalogProduct.storeID = @"warm_sku";
  catalogProduct.qonversionID = @"warm";
  _manager.launchResult.products = @{@"warm": catalogProduct};
  SKProduct *product = OCMClassMock([SKProduct class]);
  OCMStub([store productAt:@"warm_sku"]).andReturn(product);
  __block QNAPIClientDictCompletionHandler restoreReply;
  OCMStub([_mockClient launchRequest:QONRequestTriggerSyncHistoricalData completion:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained QNAPIClientDictCompletionHandler reply;
    [invocation getArgument:&reply atIndex:3];
    restoreReply = [reply copy];
  });
  [_manager restoreTransactions:nil];
  XCTestExpectation *completed = [[XCTestExpectation alloc] initWithDescription:@"Offerings resolve after StoreKit restore"];
  __block BOOL resolved = NO;
  [_manager offerings:^(QONOfferings *offerings, NSError *error) {
    if ([restoredUID isEqualToString:@"installation_uid"]) {
      XCTAssertEqual(offerings, previousOfferings);
      XCTAssertNil(error);
    } else {
      XCTAssertNil(offerings);
      XCTAssertEqual(error.code, NSURLErrorCancelled);
    }
    resolved = YES;
    [completed fulfill];
  }];
  [self waitForIdentityCallbacks];
  XCTAssertFalse(resolved);
  [_manager handleRestoreCompletedTransactionsFinished];
  XCTAssertNotNil(restoreReply);
  XCTAssertFalse(resolved);
  if (restoreReply) {
    restoreReply(@{@"success": @YES, @"data": @{@"uid": restoredUID, @"timestamp": @2, @"permissions": @[]}}, nil);
  }
  XCTAssertEqual([XCTWaiter waitForExpectations:@[completed] timeout:1], XCTWaiterResultCompleted);
  [store stopMocking];
}

- (void)testProductWaiterResumesWhenNativeRestoreFails {
  _manager.launchingFinished = YES;
  id store = OCMClassMock([QNStoreKitService class]);
  [_manager setValue:store forKey:@"storeKitService"];
  QONProduct *qonProduct = [QONProduct new];
  qonProduct.storeID = @"example";
  qonProduct.qonversionID = @"example_product";
  _manager.launchResult = [QONLaunchResult new];
  _manager.launchResult.products = @{@"example_product": qonProduct};
  OCMExpect([store loadProducts:[NSSet setWithObject:@"example"]]);
  __block BOOL called = NO;
  [_manager products:^(NSDictionary<NSString *, QONProduct *> *products, NSError *error) {
    XCTAssertNil(error);
    XCTAssertNotNil(products[@"example_product"].skProduct);
    called = YES;
  }];
  [_manager restoreTransactions:nil];
  [self waitForIdentityCallbacks];
  SKProduct *product = OCMClassMock([SKProduct class]);
  OCMStub([store productAt:@"example"]).andReturn(product);
  [_manager handleProducts:@[product]];
  XCTAssertFalse(called);

  [_manager handleRestoreCompletedTransactionsFailed:[NSError errorWithDomain:@"test-storekit" code:42 userInfo:nil]];
  [self waitForIdentityCallbacks];
  XCTAssertTrue(called);
  OCMVerifyAll(store);
  [store stopMocking];
}

- (void)testProductsWaitForTheCurrentCatalogWhenStoreMetadataIsAlreadyLoading {
  [self assertProductsWaitForTheCurrentCatalogWithOldLoadFailure:NO];
}

- (void)testOldStoreMetadataFailureDoesNotFailTheNewAccountsProducts {
  [self assertProductsWaitForTheCurrentCatalogWithOldLoadFailure:YES];
}

- (void)assertProductsWaitForTheCurrentCatalogWithOldLoadFailure:(BOOL)oldLoadFails {
  _manager.launchingFinished = YES;
  id store = OCMClassMock([QNStoreKitService class]);
  [_manager setValue:store forKey:@"storeKitService"];
  QONProduct *initial = [QONProduct new];
  initial.storeID = @"old_sku";
  initial.qonversionID = @"old";
  QONProduct *next = [QONProduct new];
  next.storeID = @"new_sku";
  next.qonversionID = @"new";
  _manager.launchResult = [QONLaunchResult new];
  _manager.launchResult.products = @{@"old": initial};
  OCMExpect([store loadProducts:[NSSet setWithObject:@"old_sku"]]);
  [_manager products:^(NSDictionary *products, NSError *error) {}];

  if (oldLoadFails) {
    QONLaunchResult *switchResult = [QNMapper fillLaunchResult:@{@"uid": @"new_uid"}];
    [_manager handleUserSwitchIfNeededWithResult:switchResult];
  }
  _manager.launchResult.products = @{@"new": next};
  __block BOOL called = NO;
  [_manager products:^(NSDictionary<NSString *, QONProduct *> *products, NSError *error) {
    XCTAssertNil(error);
    XCTAssertNotNil(products[@"new"].skProduct);
    called = YES;
  }];
  OCMExpect([store loadProducts:[NSSet setWithObject:@"new_sku"]]);
  if (oldLoadFails) {
    [_manager handleProductsRequestFailed:[NSError errorWithDomain:@"store-test" code:42 userInfo:nil]];
  } else {
    [_manager handleProducts:@[]];
  }
  XCTAssertFalse(called);

  SKProduct *product = OCMClassMock([SKProduct class]);
  OCMStub([store productAt:@"new_sku"]).andReturn(product);
  [_manager handleProducts:@[product]];
  [self waitForIdentityCallbacks];
  XCTAssertTrue(called);
  OCMVerifyAll(store);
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
  __block NSUInteger cancelledCallbacks = 0;
  [_manager products:^(NSDictionary *products, NSError *error) {
    XCTAssertEqualObjects(error.domain, NSURLErrorDomain);
    XCTAssertEqual(error.code, NSURLErrorCancelled);
    cancelledCallbacks++;
  }];
  [self logoutWithPendingIdentity];
  __block NSUInteger callbacks = 0;
  [_manager products:^(NSDictionary *products, NSError *error) {
    XCTAssertNil(error);
    callbacks++;
  }];
  XCTAssertEqual(replies.count, 2u);
  if (replies.count == 2u) {
    replies[0](@{@"success": @YES, @"data": @{@"uid": @"previous_uid", @"timestamp": @1, @"permissions": @[]}}, nil);
    [self waitForIdentityCallbacks];
    XCTAssertEqual(callbacks, 0u);
    replies[1](@{@"success": @YES, @"data": @{@"uid": @"current_uid", @"timestamp": @1, @"permissions": @[]}}, nil);
  }
  [self waitForIdentityCallbacks];
  XCTAssertEqual(callbacks, 1u);
  XCTAssertEqual(cancelledCallbacks, 1u);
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
  [self logoutWithPendingIdentity];
  [_manager restoreReceipt:^(NSDictionary *result, NSError *error) {
    newCallbacks++;
    XCTAssertNil(error);
  }];
  [self waitForIdentityCallbacks];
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
    launch(@{@"success": @YES, @"data": @{@"uid": @"installation_uid", @"timestamp": @1, @"permissions": @[]}}, nil);
    [self waitForIdentityCallbacks];
  }
  XCTAssertEqual(oldCallbacks, 1u);
  XCTAssertEqual(newCallbacks, 1u);
  [store stopMocking];
}

- (void)testIdentityRefreshRejectsAReplyWithPartialPermissions {
  _manager.launchingFinished = YES;
  [_manager setApiClient:_mockClient];
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"installation_uid");
  OCMStub([_mockUserInfoService obtainCustomIdentityUserID]).andReturn(@"login");
  OCMStub(([_mockIdentityManager identify:@"login"
                               completion:[OCMArg invokeBlockWithArgs:@"installation_uid", [NSNull null], nil]]));
  NSDictionary *partial = @{@"success": @YES, @"data": @{@"uid": @"installation_uid", @"timestamp": @123}};
  OCMStub(([_mockClient launchRequest:QONRequestTriggerIdentify
                          completion:[OCMArg invokeBlockWithArgs:partial, [NSNull null], nil]]));
  XCTestExpectation *completed = [self expectationWithDescription:@"Malformed refresh errors"];
  OCMReject([_mockLocalStorage storeObject:OCMOCK_ANY forKey:kKeyQUserDefaultsPermissions]);
  [_manager identify:@"login" completion:^(QONUser *user, NSError *error) {
    XCTAssertNil(user);
    XCTAssertEqual(error.code, QONErrorCodeResponseParsingFailed);
    [completed fulfill];
  }];
  [self waitForExpectationsWithTimeout:1 handler:nil];
  OCMVerifyAll(_mockLocalStorage);
}

- (void)testFailedSameUidIdentifyDoesNotReusePersistedOfferingsFromThePreviousIdentity {
  _manager.launchingFinished = YES;
  [_manager setApiClient:_mockClient];
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"installation_uid");
  OCMStub([_mockUserInfoService obtainCustomIdentityUserID]).andReturn(@"previous-login");
  OCMStub(([_mockIdentityManager identify:@"next-login"
                                    completion:[OCMArg invokeBlockWithArgs:@"installation_uid", [NSNull null], nil]]));
  NSDictionary *previousCatalog = @{
    @"uid": @"installation_uid", @"timestamp": @1, @"products": @[@{@"id": @"project-product"}],
    @"offerings": @[@{@"id": @"previous-offering", @"tag": @1, @"products": @[]}]
  };
  _manager.launchResult = [QNMapper fillLaunchResult:previousCatalog];
  __block QONLaunchResult *persisted = [QNMapper fillLaunchResult:previousCatalog];
  OCMStub([_mockLocalStorage loadObjectForKey:@"qonversion.launch.result"]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained QONLaunchResult *value = persisted;
    [invocation setReturnValue:&value];
  });
  OCMExpect([_mockLocalStorage storeObject:OCMOCK_ANY forKey:@"qonversion.launch.result"]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained QONLaunchResult *value;
    [invocation getArgument:&value atIndex:2];
    persisted = value;
  });
  NSError *offline = [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorNotConnectedToInternet userInfo:nil];
  OCMStub(([_mockClient launchRequest:QONRequestTriggerIdentify
                          completion:[OCMArg invokeBlockWithArgs:[NSNull null], offline, nil]]));
  OCMStub(([_mockClient launchRequest:QONRequestTriggerProducts
                          completion:[OCMArg invokeBlockWithArgs:[NSNull null], offline, nil]]));
  [_manager identify:@"next-login" completion:nil];
  [self waitForIdentityCallbacks];
  [self waitForIdentityCallbacks];
  XCTAssertNil(persisted.offerings);
  XCTAssertNotNil(persisted.products[@"project-product"]);
  XCTestExpectation *completed = [self expectationWithDescription:@"The previous cached offerings are excluded"];
  [_manager offerings:^(QONOfferings *offerings, NSError *error) {
    XCTAssertNil(offerings);
    XCTAssertEqualObjects(error, offline);
    [completed fulfill];
  }];
  [self waitForExpectationsWithTimeout:1 handler:nil];
  OCMVerifyAll(_mockLocalStorage);
}

- (void)testFailedSameUidBindingDoesNotReportAnonymousAccessAsSuccess {
  _manager.launchingFinished = YES;
  [_manager setApiClient:_mockClient];
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"installation_uid");
  _manager.launchResult = [QNMapper fillLaunchResult:@{
    @"uid": @"installation_uid", @"timestamp": @1, @"permissions": @[@{@"id": @"anonymous", @"active": @YES}]
  }];
  [_manager setValue:_manager.launchResult.entitlements forKey:@"entitlements"];
  OCMStub(([_mockIdentityManager identify:@"login"
                               completion:[OCMArg invokeBlockWithArgs:@"installation_uid", [NSNull null], nil]]));
  NSError *offline = [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorNotConnectedToInternet userInfo:nil];
  OCMStub(([_mockClient launchRequest:QONRequestTriggerIdentify
                          completion:[OCMArg invokeBlockWithArgs:[NSNull null], offline, nil]]));
  OCMStub(([_mockClient launchRequest:QONRequestTriggerActualizePermissions
                          completion:[OCMArg invokeBlockWithArgs:[NSNull null], offline, nil]]));
  XCTestExpectation *failedBinding = [self expectationWithDescription:@"Binding refresh failed"];
  [_manager identify:@"login" completion:^(QONUser *user, NSError *error) {
    XCTAssertEqualObjects(error, offline);
    [failedBinding fulfill];
  }];
  [self waitForExpectationsWithTimeout:1 handler:nil];

  __block BOOL checked = NO;
  [_manager checkEntitlements:^(NSDictionary *entitlements, NSError *error) {
    XCTAssertEqualObjects(error, offline);
    XCTAssertNil(entitlements[@"anonymous"]);
    checked = YES;
  }];
  [self waitForIdentityCallbacks];
  [self waitForIdentityCallbacks];
  XCTAssertTrue(checked);
}

- (void)testObsoleteAccessRefreshStillDeliversUserInfoWhenItFinishesTheLaunch {
  _manager.launchingFinished = YES;
  [_manager setApiClient:_mockClient];
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"installation_uid");
  id store = OCMClassMock([QNStoreKitService class]);
  [_manager setValue:store forKey:@"storeKitService"];
  OCMStub(([store receipt:[OCMArg invokeBlockWithArgs:@"synthetic-receipt", nil]]));
  SKPaymentTransaction *transaction = OCMClassMock([SKPaymentTransaction class]);
  OCMStub([transaction transactionState]).andReturn(SKPaymentTransactionStatePurchased);
  SKProduct *product = OCMClassMock([SKProduct class]);
  OCMStub([product productIdentifier]).andReturn(@"example");
  __block QNAPIClientDictCompletionHandler olderReply;
  OCMStub([_mockClient launchRequest:QONRequestTriggerActualizePermissions completion:OCMOCK_ANY])
    .andDo(^(NSInvocation *invocation) {
      __unsafe_unretained QNAPIClientDictCompletionHandler block;
      [invocation getArgument:&block atIndex:3];
      olderReply = [block copy];
    });
  NSDictionary *settled = @{@"success": @YES, @"data": @{
    @"uid": @"installation_uid", @"timestamp": @2, @"permissions": @[@{@"id": @"purchased", @"active": @YES}]
  }};
  OCMStub(([_mockClient purchaseRequestWith:product transaction:transaction receipt:@"synthetic-receipt"
                         purchaseOptions:nil userID:@"installation_uid" requestTrigger:QONRequestTriggerPurchase
                             completion:[OCMArg invokeBlockWithArgs:settled, [NSNull null], nil]]));

  __block BOOL returnedCurrentAccess = NO;
  [_manager actualizeEntitlements:^(NSDictionary *entitlements, NSError *error) {
    XCTAssertNil(error);
    XCTAssertTrue([entitlements[@"purchased"] isActive]);
    returnedCurrentAccess = YES;
  }];
  __block BOOL called = NO;
  [_manager userInfo:^(QONUser *user, NSError *error) {
    XCTAssertNil(error);
    XCTAssertNotNil(user);
    called = YES;
  }];
  [_manager handlePurchasedTransaction:transaction forProduct:product];
  [self waitForIdentityCallbacks];
  [self waitForIdentityCallbacks];
  XCTAssertFalse(called);
  XCTAssertTrue(_manager.launchResult.entitlements[@"purchased"].isActive);
  XCTAssertNotNil(olderReply);
  if (olderReply) {
    olderReply(@{@"success": @YES, @"data": @{
      @"uid": @"installation_uid", @"timestamp": @1, @"permissions": @[]
    }}, nil);
  }
  XCTAssertTrue(called);
  XCTAssertTrue(returnedCurrentAccess);
  XCTAssertTrue(_manager.launchResult.entitlements[@"purchased"].isActive);
  [store stopMocking];
}

- (void)testAccessRefreshRejectsAnInvalidNumericActiveFlag {
  [_manager setApiClient:_mockClient];
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"installation_uid");
  NSDictionary *valid = @{@"success": @YES, @"data": @{
    @"uid": @"installation_uid", @"timestamp": @1, @"permissions": @[@{@"id": @"valid", @"active": @1}]
  }};
  NSDictionary *invalid = @{@"success": @YES, @"data": @{
    @"uid": @"installation_uid", @"timestamp": @2, @"permissions": @[@{@"id": @"unexpected", @"active": @2}]
  }};
  OCMStub(([_mockClient launchRequest:QONRequestTriggerInit
                          completion:[OCMArg invokeBlockWithArgs:valid, [NSNull null], nil]]));
  OCMStub(([_mockClient launchRequest:QONRequestTriggerActualizePermissions
                          completion:[OCMArg invokeBlockWithArgs:invalid, [NSNull null], nil]]));
  [_manager launchWithTrigger:QONRequestTriggerInit completion:nil];
  XCTAssertTrue(_manager.launchResult.entitlements[@"valid"].isActive);
  __block BOOL called = NO;
  [_manager launchWithTrigger:QONRequestTriggerActualizePermissions completion:^(QONLaunchResult *result, NSError *error) {
    XCTAssertEqual(error.code, QONErrorCodeResponseParsingFailed);
    called = YES;
  }];
  XCTAssertTrue(called);
  XCTAssertTrue(_manager.launchResult.entitlements[@"valid"].isActive);
  XCTAssertNil(_manager.launchResult.entitlements[@"unexpected"]);
}

- (void)testInitialLaunchAcceptsCatalogWithoutSavingPermissions {
  [_manager setApiClient:_mockClient];
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"installation_uid");
  NSDictionary *partial = @{@"success": @YES, @"data": @{@"uid": @"installation_uid", @"timestamp": @123}};
  OCMStub(([_mockClient launchRequest:QONRequestTriggerInit
                          completion:[OCMArg invokeBlockWithArgs:partial, [NSNull null], nil]]));
  OCMReject([_mockLocalStorage storeObject:OCMOCK_ANY forKey:kKeyQUserDefaultsPermissions]);
  __block BOOL completed = NO;
  [_manager launchWithTrigger:QONRequestTriggerInit completion:^(QONLaunchResult *result, NSError *error) {
    XCTAssertNil(error);
    completed = YES;
  }];
  XCTAssertTrue(completed);
  NSError *offline = [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorNotConnectedToInternet userInfo:nil];
  OCMExpect(([_mockClient launchRequest:QONRequestTriggerActualizePermissions
                          completion:[OCMArg invokeBlockWithArgs:[NSNull null], offline, nil]]));
  __block BOOL checked = NO;
  [_manager checkEntitlements:^(NSDictionary *entitlements, NSError *error) {
    XCTAssertEqualObjects(error, offline);
    checked = YES;
  }];
  [self waitForIdentityCallbacks];
  [self waitForIdentityCallbacks];
  XCTAssertTrue(checked);
  OCMVerifyAll(_mockClient);
  OCMVerifyAll(_mockLocalStorage);
}

- (void)testProductsRetryAfterFailedInitStillRequiresVerifiedAccess {
  [_manager setApiClient:_mockClient];
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"installation_uid");
  NSError *offline = [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorNotConnectedToInternet userInfo:nil];
  OCMStub(([_mockClient launchRequest:QONRequestTriggerInit
                          completion:[OCMArg invokeBlockWithArgs:[NSNull null], offline, nil]]));
  NSDictionary *catalog = @{@"success": @YES, @"data": @{
    @"uid": @"installation_uid", @"timestamp": @1, @"products": @[@{@"id": @"example"}]
  }};
  OCMStub(([_mockClient launchRequest:QONRequestTriggerProducts
                          completion:[OCMArg invokeBlockWithArgs:catalog, [NSNull null], nil]]));
  NSDictionary *access = @{@"success": @YES, @"data": @{
    @"uid": @"installation_uid", @"timestamp": @2, @"permissions": @[@{@"id": @"verified", @"active": @YES}]
  }};
  OCMExpect(([_mockClient launchRequest:QONRequestTriggerActualizePermissions
                          completion:[OCMArg invokeBlockWithArgs:access, [NSNull null], nil]]));
  [_manager launchWithTrigger:QONRequestTriggerInit completion:nil];
  [self waitForIdentityCallbacks];
  XCTestExpectation *catalogCompleted = [self expectationWithDescription:@"Retry delivered the products catalog"];
  [_manager products:^(NSDictionary *products, NSError *error) {
    XCTAssertNil(error);
    XCTAssertNotNil(products[@"example"]);
    [catalogCompleted fulfill];
  }];

  __block BOOL called = NO;
  XCTestExpectation *accessReady = [self expectationWithDescription:@"The entitlement refresh completes"];
  [_manager checkEntitlements:^(NSDictionary *entitlements, NSError *error) {
    XCTAssertNil(error);
    XCTAssertTrue([entitlements[@"verified"] isActive]);
    called = YES;
    [accessReady fulfill];
  }];
  [self waitForExpectationsWithTimeout:1 handler:nil];
  XCTAssertTrue(called);
  OCMVerifyAll(_mockClient);
}

- (void)testCatalogOnlyInitKeepsOfflineAccessSeparateFromFreshAccess {
  [_manager setApiClient:_mockClient];
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"installation_uid");
  QONEntitlement *previous = OCMClassMock([QONEntitlement class]);
  OCMStub([previous isActive]).andReturn(YES);
  OCMStub([_mockLocalStorage loadObjectForKey:kKeyQUserDefaultsPermissions]).andReturn(@{@"offline": previous});
  OCMStub([_mockLocalStorage loadDoubleForKey:kKeyQUserDefaultsPermissionsTimestamp])
    .andReturn(NSDate.date.timeIntervalSince1970 - 24 * 60 * 60);
  NSDictionary *catalog = @{@"success": @YES, @"data": @{@"uid": @"installation_uid", @"timestamp": @1}};
  OCMStub(([_mockClient launchRequest:QONRequestTriggerInit
                          completion:[OCMArg invokeBlockWithArgs:catalog, [NSNull null], nil]]));
  [_manager launchWithTrigger:QONRequestTriggerInit completion:nil];
  XCTAssertEqual(_manager.launchResult.entitlements[@"offline"], previous);
  XCTAssertNil([_manager valueForKey:@"entitlements"]);
  NSDictionary *fresh = @{@"success": @YES, @"data": @{
    @"uid": @"installation_uid", @"timestamp": @2, @"permissions": @[@{@"id": @"fresh", @"active": @YES}]
  }};
  OCMExpect(([_mockClient launchRequest:QONRequestTriggerActualizePermissions
                          completion:[OCMArg invokeBlockWithArgs:fresh, [NSNull null], nil]]));
  XCTestExpectation *completed = [self expectationWithDescription:@"Default access is verified again"];
  [_manager checkEntitlements:^(NSDictionary *entitlements, NSError *error) {
    XCTAssertNil(error);
    XCTAssertNil(entitlements[@"offline"]);
    XCTAssertTrue([entitlements[@"fresh"] isActive]);
    [completed fulfill];
  }];
  [self waitForExpectationsWithTimeout:1 handler:nil];
  OCMVerifyAll(_mockClient);
}

- (void)testFirstCatalogReplyKeepsPreviouslyPersistedAccess {
  [_manager setApiClient:_mockClient];
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"installation_uid");
  QONEntitlement *previous = OCMClassMock([QONEntitlement class]);
  OCMStub([_mockLocalStorage loadObjectForKey:kKeyQUserDefaultsPermissions]).andReturn(@{@"previous": previous});
  OCMStub([_mockLocalStorage loadDoubleForKey:kKeyQUserDefaultsPermissionsTimestamp])
    .andReturn([NSDate date].timeIntervalSince1970);
  NSDictionary *catalog = @{@"success": @YES, @"data": @{@"uid": @"installation_uid", @"timestamp": @123}};
  OCMStub(([_mockClient launchRequest:QONRequestTriggerProducts
                          completion:[OCMArg invokeBlockWithArgs:catalog, [NSNull null], nil]]));
  OCMReject([_mockLocalStorage storeObject:OCMOCK_ANY forKey:kKeyQUserDefaultsPermissions]);
  [_manager launchWithTrigger:QONRequestTriggerProducts completion:nil];
  XCTAssertEqual(_manager.launchResult.entitlements[@"previous"], previous);
  OCMVerifyAll(_mockLocalStorage);
}

- (void)testAccessOnlyResponseCannotRetainAnotherUidsOfferings {
  [_manager setApiClient:_mockClient];
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"new_uid");
  QONOfferings *oldOfferings = OCMClassMock([QONOfferings class]);
  QONProduct *catalogProduct = [QONProduct new];
  _manager.launchResult = [QNMapper fillLaunchResult:@{@"uid": @"old_uid", @"timestamp": @1}];
  _manager.launchResult.offerings = oldOfferings;
  _manager.launchResult.products = @{@"project_product": catalogProduct};

  NSDictionary *payload = @{@"success": @YES, @"data": @{
    @"uid": @"new_uid", @"timestamp": @2, @"permissions": @[]
  }};
  OCMStub(([_mockClient launchRequest:QONRequestTriggerActualizePermissions
                          completion:[OCMArg invokeBlockWithArgs:payload, [NSNull null], nil]]));
  [_manager launchWithTrigger:QONRequestTriggerActualizePermissions completion:nil];
  XCTAssertNil(_manager.launchResult.offerings);
  XCTAssertEqual(_manager.launchResult.products[@"project_product"], catalogProduct);
}

- (void)testLateInitSuppliesCatalogAfterAnAccessOnlyRestore {
  [_manager setApiClient:_mockClient];
  id store = OCMClassMock([QNStoreKitService class]);
  [_manager setValue:store forKey:@"storeKitService"];
  OCMStub(([store receipt:[OCMArg invokeBlockWithArgs:@"synthetic-receipt", nil]]));
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"installation_uid");
  __block QNAPIClientDictCompletionHandler initReply;
  OCMStub([_mockClient launchRequest:QONRequestTriggerInit completion:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained QNAPIClientDictCompletionHandler block;
    [invocation getArgument:&block atIndex:3];
    initReply = [block copy];
  });
  NSDictionary *restore = @{@"success": @YES, @"data": @{
    @"uid": @"installation_uid", @"timestamp": @2, @"permissions": @[@{@"id": @"restored", @"active": @YES}]
  }};
  OCMStub(([_mockClient launchRequest:QONRequestTriggerRestore
                          completion:[OCMArg invokeBlockWithArgs:restore, [NSNull null], nil]]));
  [_manager launchWithTrigger:QONRequestTriggerInit completion:nil];
  XCTestExpectation *restored = [[XCTestExpectation alloc] initWithDescription:@"Restore applied"];
  [_manager restoreReceipt:^(NSDictionary *entitlements, NSError *error) {
    XCTAssertNil(error);
    XCTAssertTrue([entitlements[@"restored"] isActive]);
    [restored fulfill];
  }];
  XCTAssertEqual([XCTWaiter waitForExpectations:@[restored] timeout:1], XCTWaiterResultCompleted);
  XCTAssertTrue(_manager.launchResult.entitlements[@"restored"].isActive);
  XCTAssertNotNil(initReply);
  if (initReply) {
    initReply(@{@"success": @YES, @"data": @{
      @"uid": @"installation_uid", @"timestamp": @1, @"permissions": @[],
      @"products": @[@{@"id": @"catalog"}]
    }}, nil);
  }
  XCTAssertNotNil(_manager.launchResult.products[@"catalog"]);
  XCTAssertTrue(_manager.launchResult.entitlements[@"restored"].isActive);
  [store stopMocking];
}

- (void)testEarlierPermissionRefreshCannotOverwriteARestoreOnTheSameUid {
  id store = OCMClassMock([QNStoreKitService class]);
  [_manager setValue:store forKey:@"storeKitService"];
  [_manager setApiClient:_mockClient];
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"installation_uid");
  OCMStub(([store receipt:[OCMArg invokeBlockWithArgs:@"synthetic-receipt", nil]]));
  __block QNAPIClientDictCompletionHandler permissionReply;
  __block QNAPIClientDictCompletionHandler restoreReply;
  OCMStub([_mockClient launchRequest:QONRequestTriggerActualizePermissions completion:OCMOCK_ANY])
    .andDo(^(NSInvocation *invocation) {
      __unsafe_unretained QNAPIClientDictCompletionHandler block;
      [invocation getArgument:&block atIndex:3];
      permissionReply = [block copy];
    });
  OCMStub([_mockClient launchRequest:QONRequestTriggerRestore completion:OCMOCK_ANY])
    .andDo(^(NSInvocation *invocation) {
      __unsafe_unretained QNAPIClientDictCompletionHandler block;
      [invocation getArgument:&block atIndex:3];
      restoreReply = [block copy];
    });

  __block NSUInteger callbacks = 0;
  [_manager launchWithTrigger:QONRequestTriggerActualizePermissions completion:^(QONLaunchResult *result, NSError *error) {
    XCTAssertNil(error);
    XCTAssertTrue([result.entitlements[@"restored"] isActive]);
    XCTAssertNil(result.entitlements[@"earlier"]);
    callbacks++;
  }];
  [_manager restoreReceipt:nil];
  [self waitForIdentityCallbacks];
  XCTAssertNotNil(restoreReply);
  if (restoreReply) {
    restoreReply(@{@"success": @YES, @"data": @{
      @"uid": @"installation_uid", @"timestamp": @2, @"permissions": @[@{@"id": @"restored", @"active": @YES}]
    }}, nil);
  }
  [self waitForIdentityCallbacks];
  XCTAssertNotNil(permissionReply);
  if (permissionReply) {
    permissionReply(@{@"success": @YES, @"data": @{
      @"uid": @"installation_uid", @"timestamp": @1, @"permissions": @[@{@"id": @"earlier", @"active": @YES}]
    }}, nil);
  }
  XCTAssertEqual(callbacks, 1u);
  XCTAssertNotNil(_manager.launchResult.entitlements[@"restored"]);
  XCTAssertNil(_manager.launchResult.entitlements[@"earlier"]);
  [store stopMocking];
}

- (void)testCatalogReplyCannotSupersedeTheIdentityAccessRefresh {
  _manager.launchingFinished = YES;
  [_manager setApiClient:_mockClient];
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"installation_uid");
  OCMStub([_mockUserInfoService obtainCustomIdentityUserID]).andReturn(@"login");
  OCMStub(([_mockIdentityManager identify:@"login"
                                completion:[OCMArg invokeBlockWithArgs:@"installation_uid", [NSNull null], nil]]));
  __block QNAPIClientDictCompletionHandler identityReply;
  OCMStub([_mockClient launchRequest:QONRequestTriggerIdentify completion:OCMOCK_ANY])
    .andDo(^(NSInvocation *invocation) {
      __unsafe_unretained QNAPIClientDictCompletionHandler block;
      [invocation getArgument:&block atIndex:3];
      identityReply = [block copy];
    });
  NSDictionary *catalog = @{@"success": @YES, @"data": @{
    @"uid": @"installation_uid", @"timestamp": @2, @"permissions": @[]
  }};
  OCMStub(([_mockClient launchRequest:QONRequestTriggerProducts
                          completion:[OCMArg invokeBlockWithArgs:catalog, [NSNull null], nil]]));

  XCTestExpectation *completed = [[XCTestExpectation alloc] initWithDescription:@"Identify refreshed access"];
  [_manager identify:@"login" completion:^(QONUser *user, NSError *error) {
    XCTAssertNil(error);
    XCTAssertNotNil(_manager.launchResult.entitlements[@"verified"]);
    [completed fulfill];
  }];
  [self waitForIdentityCallbacks];
  XCTAssertNotNil(identityReply);
  [_manager launchWithTrigger:QONRequestTriggerProducts completion:nil];
  if (identityReply) {
    identityReply(@{@"success": @YES, @"data": @{
      @"uid": @"installation_uid", @"timestamp": @1, @"permissions": @[@{@"id": @"verified", @"active": @YES}]
    }}, nil);
  }
  XCTAssertEqual([XCTWaiter waitForExpectations:@[completed] timeout:1], XCTWaiterResultCompleted);
}

- (void)testEarlierReceiptRestoreCannotEraseANewerPermissionRefresh {
  id store = OCMClassMock([QNStoreKitService class]);
  [_manager setValue:store forKey:@"storeKitService"];
  [_manager setApiClient:_mockClient];
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"installation_uid");
  OCMStub(([store receipt:[OCMArg invokeBlockWithArgs:@"synthetic-receipt", nil]]));
  __block QNAPIClientDictCompletionHandler restoreReply;
  OCMStub([_mockClient launchRequest:QONRequestTriggerRestore completion:OCMOCK_ANY])
    .andDo(^(NSInvocation *invocation) {
      __unsafe_unretained QNAPIClientDictCompletionHandler block;
      [invocation getArgument:&block atIndex:3];
      restoreReply = [block copy];
    });
  NSDictionary *access = @{@"success": @YES, @"data": @{
    @"uid": @"installation_uid", @"timestamp": @2, @"permissions": @[@{@"id": @"newer", @"active": @YES}]
  }};
  OCMStub(([_mockClient launchRequest:QONRequestTriggerActualizePermissions
                          completion:[OCMArg invokeBlockWithArgs:access, [NSNull null], nil]]));

  XCTestExpectation *completed = [[XCTestExpectation alloc] initWithDescription:@"Obsolete restore completed with cancellation"];
  [_manager restoreReceipt:^(NSDictionary *entitlements, NSError *error) {
    XCTAssertEqual(error.code, NSURLErrorCancelled);
    [completed fulfill];
  }];
  [self waitForIdentityCallbacks];
  [_manager launchWithTrigger:QONRequestTriggerActualizePermissions completion:nil];
  XCTAssertNotNil(restoreReply);
  if (restoreReply) {
    restoreReply(@{@"success": @YES, @"data": @{@"uid": @"installation_uid", @"timestamp": @1, @"permissions": @[]}}, nil);
  }
  XCTAssertEqual([XCTWaiter waitForExpectations:@[completed] timeout:1], XCTWaiterResultCompleted);
  XCTAssertNotNil(_manager.launchResult.entitlements[@"newer"]);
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
  [self logoutWithPendingIdentity];
  XCTAssertNotNil(reply);
  if (reply) {
    reply(@{@"success": @YES, @"data": @{@"uid": @"earlier_uid", @"timestamp": @1, @"permissions": @[]}}, nil);
  }
  [self waitForIdentityCallbacks];
  OCMVerify(never(), [_mockUserInfoService storeIdentity:@"earlier_uid"]);
  XCTAssertTrue(cancelled);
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
  [self logoutWithPendingIdentity];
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
    replies[0](@{@"success": @YES, @"data": @{@"uid": @"old-account", @"timestamp": @1, @"permissions": @[]}}, nil);
    [self waitForIdentityCallbacks];
  }
  XCTAssertEqual(newCallbacks, 0u);
  [_manager handleRestoreCompletedTransactionsFailed:[NSError errorWithDomain:@"test" code:42 userInfo:nil]];
  XCTAssertEqual(oldCallbacks, 1u);
  XCTAssertEqual(newCallbacks, 1u);
  [store stopMocking];
}

- (void)testRestoredTransactionReplyDoesNotCompleteAnotherAccountsRestore {
  id store = OCMClassMock([QNStoreKitService class]);
  [_manager setValue:store forKey:@"storeKitService"];
  [_manager setApiClient:_mockClient];
  [_manager setValue:@(QONLaunchModeSubscriptionManagement) forKey:@"launchMode"];
  __block NSString *activeUID = @"previous_uid";
  OCMStub([_mockUserInfoService obtainUserID]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSString *value = activeUID;
    [invocation setReturnValue:&value];
  });
  __block QNStoreKitServiceReceiptFetchWithReceiptCompletionHandler receipt;
  OCMStub([store receipt:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained QNStoreKitServiceReceiptFetchWithReceiptCompletionHandler block;
    [invocation getArgument:&block atIndex:2];
    receipt = [block copy];
  });
  SKPaymentTransaction *transaction = OCMClassMock([SKPaymentTransaction class]);
  OCMStub([transaction transactionState]).andReturn(SKPaymentTransactionStateRestored);
  OCMExpect([store finishTransaction:transaction]);
  SKProduct *product = OCMClassMock([SKProduct class]);
  OCMStub([product productIdentifier]).andReturn(@"example");
  __block QNAPIClientDictCompletionHandler transactionReply;
  OCMStub([_mockClient purchaseRequestWith:product transaction:transaction receipt:@"synthetic-receipt"
                         purchaseOptions:OCMOCK_ANY userID:@"previous_uid" requestTrigger:QONRequestTriggerSyncHistoricalData completion:OCMOCK_ANY])
    .andDo(^(NSInvocation *invocation) {
      __unsafe_unretained QNAPIClientDictCompletionHandler block;
      [invocation getArgument:&block atIndex:8];
      transactionReply = [block copy];
    });

  [_manager restoreTransactions:nil];
  [self waitForIdentityCallbacks];
  [_manager handlePurchasedTransaction:transaction forProduct:product];
  XCTAssertNotNil(receipt);
  [_manager handleRestoreCompletedTransactionsFinished];
  [self logoutWithPendingIdentity];
  activeUID = @"replacement_uid";
  QONLaunchResult *current = [QONLaunchResult new];
  _manager.launchResult = current;
  __block NSUInteger callbacks = 0;
  [_manager restoreTransactions:^(NSDictionary *entitlements, NSError *error) {
    XCTAssertEqual(error.code, 42);
    callbacks++;
  }];
  [self waitForIdentityCallbacks];
  if (receipt) {
    receipt(@"synthetic-receipt");
  }
  [self waitForIdentityCallbacks];
  XCTAssertNotNil(transactionReply);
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
  OCMVerifyAll(store);
  [store stopMocking];
}

- (void)testNewAccountRestoresItsReceiptWhileTheOldStoreKitEnumerationIsStillActive {
  id store = OCMClassMock([QNStoreKitService class]);
  [_manager setValue:store forKey:@"storeKitService"];
  [_manager setValue:@(QONLaunchModeSubscriptionManagement) forKey:@"launchMode"];
  [_manager setApiClient:_mockClient];
  __block NSString *activeUID = @"previous_uid";
  OCMStub([_mockUserInfoService obtainUserID]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSString *value = activeUID;
    [invocation setReturnValue:&value];
  });
  __block NSUInteger nativeRestores = 0;
  OCMStub([store restore]).andDo(^(NSInvocation *invocation) { nativeRestores++; });
  OCMStub(([store receipt:[OCMArg invokeBlockWithArgs:@"synthetic-receipt", nil]]));
  XCTestExpectation *oldCancelled = [[XCTestExpectation alloc] initWithDescription:@"Previous account restore is cancelled"];
  [_manager restoreTransactions:^(NSDictionary *entitlements, NSError *error) {
    XCTAssertEqual(error.code, NSURLErrorCancelled);
    [oldCancelled fulfill];
  }];
  [self waitForIdentityCallbacks];
  XCTAssertEqual(nativeRestores, 1u);

  [self logoutWithPendingIdentity];
  activeUID = @"replacement_uid";
  NSDictionary *currentAccess = @{@"success": @YES, @"data": @{
    @"uid": @"replacement_uid", @"timestamp": @2, @"permissions": @[@{@"id": @"current", @"active": @YES}]
  }};
  OCMExpect(([_mockClient launchRequest:QONRequestTriggerRestore
                          completion:[OCMArg invokeBlockWithArgs:currentAccess, [NSNull null], nil]]));
  XCTestExpectation *currentCompleted = [[XCTestExpectation alloc] initWithDescription:@"Replacement account restores before the old callback"];
  [_manager restoreTransactions:^(NSDictionary *entitlements, NSError *error) {
    XCTAssertNil(error);
    XCTAssertTrue([entitlements[@"current"] isActive]);
    [currentCompleted fulfill];
  }];
  NSArray<XCTestExpectation *> *restores = @[oldCancelled, currentCompleted];
  XCTAssertEqual([XCTWaiter waitForExpectations:restores timeout:1], XCTWaiterResultCompleted);
  XCTAssertEqual(nativeRestores, 1u);

  SKPaymentTransaction *late = OCMClassMock([SKPaymentTransaction class]);
  OCMStub([late transactionState]).andReturn(SKPaymentTransactionStateRestored);
  OCMStub([late transactionIdentifier]).andReturn(@"old-restored-transaction");
  SKProduct *product = OCMClassMock([SKProduct class]);
  OCMStub([product productIdentifier]).andReturn(@"example");
  NSDictionary *oldAccess = @{@"success": @YES, @"data": @{
    @"uid": @"previous_uid", @"timestamp": @3, @"permissions": @[@{@"id": @"old", @"active": @YES}]
  }};
  OCMExpect(([_mockClient purchaseRequestWith:product transaction:late receipt:@"synthetic-receipt" purchaseOptions:nil
                                      userID:@"previous_uid" requestTrigger:QONRequestTriggerSyncHistoricalData
                                  completion:[OCMArg invokeBlockWithArgs:oldAccess, [NSNull null], nil]]));
  OCMExpect([store finishTransaction:late]);
  OCMReject([_mockClient launchRequest:QONRequestTriggerSyncHistoricalData completion:OCMOCK_ANY]);
  [_manager handleRestoredTransactions:@[late]];
  [_manager handlePurchasedTransaction:late forProduct:product];
  [_manager handleRestoreCompletedTransactionsFinished];
  [self waitForIdentityCallbacks];
  [self waitForIdentityCallbacks];
  XCTAssertTrue(_manager.launchResult.entitlements[@"current"].isActive);
  XCTAssertNil(_manager.launchResult.entitlements[@"old"]);
  OCMVerifyAll(_mockClient);
  OCMVerifyAll(store);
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
  [self logoutWithPendingIdentity];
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


- (void)testValidStripeAccessIsCachedDespiteAStoreReceiptError {
  [_manager setApiClient:_mockClient];
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"installation_uid");
  NSDictionary *response = @{@"success": @YES, @"data": @{
    @"uid": @"installation_uid", @"timestamp": @1, @"permissions": @[@{@"id": @"stripe-access", @"active": @YES}]
  }};
  NSError *storeError = [NSError errorWithDomain:@"store-test" code:42 userInfo:nil];
  OCMStub(([_mockClient launchRequest:QONRequestTriggerActualizePermissions
                          completion:[OCMArg invokeBlockWithArgs:response, storeError, nil]]));
  OCMExpect([_mockLocalStorage storeObject:OCMOCK_ANY forKey:kKeyQUserDefaultsPermissions]);
  __block NSUInteger callbacks = 0;
  [_manager actualizeEntitlements:^(NSDictionary<NSString *, QONEntitlement *> *entitlements, NSError *error) {
    XCTAssertNil(error);
    XCTAssertTrue(entitlements[@"stripe-access"].isActive);
    callbacks++;
  }];
  [self waitForIdentityCallbacks];
  XCTAssertEqual(callbacks, 1u);
  NSDictionary<NSString *, QONEntitlement *> *cached = [_manager valueForKey:@"entitlements"];
  XCTAssertTrue(cached[@"stripe-access"].isActive);
  OCMVerifyAll(_mockLocalStorage);
}

- (void)testEarlierPermissionRefreshCannotOverwriteASameUidIdentify {
  _manager.launchingFinished = YES;
  [_manager setApiClient:_mockClient];
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"installation_uid");
  OCMStub([_mockUserInfoService obtainCustomIdentityUserID]).andReturn(@"login");
  OCMStub(([_mockIdentityManager identify:@"login"
                               completion:[OCMArg invokeBlockWithArgs:@"installation_uid", [NSNull null], nil]]));
  NSMutableArray<QNAPIClientDictCompletionHandler> *replies = [NSMutableArray new];
  OCMStub([_mockClient launchRequest:QONRequestTriggerActualizePermissions completion:OCMOCK_ANY])
    .andDo(^(NSInvocation *invocation) {
      __unsafe_unretained QNAPIClientDictCompletionHandler block;
      [invocation getArgument:&block atIndex:3];
      [replies addObject:[block copy]];
    });
  OCMStub([_mockClient launchRequest:QONRequestTriggerIdentify completion:OCMOCK_ANY])
    .andDo(^(NSInvocation *invocation) {
      __unsafe_unretained QNAPIClientDictCompletionHandler block;
      [invocation getArgument:&block atIndex:3];
      [replies addObject:[block copy]];
    });

  [_manager identify:@"login" completion:nil];
  __block NSUInteger callbacks = 0;
  [_manager launchWithTrigger:QONRequestTriggerActualizePermissions completion:^(QONLaunchResult *result, NSError *error) {
    XCTAssertEqual(error.code, NSURLErrorCancelled);
    callbacks++;
  }];
  [self waitForIdentityCallbacks];
  XCTAssertEqual(replies.count, 2u);
  if (replies.count == 2u) {
    replies[1](@{@"success": @YES, @"data": @{
      @"uid": @"installation_uid", @"timestamp": @2, @"permissions": @[@{@"id": @"verified", @"active": @YES}]
    }}, nil);
    [self waitForIdentityCallbacks];
    replies[0](@{@"success": @YES, @"data": @{
      @"uid": @"installation_uid", @"timestamp": @1, @"permissions": @[@{@"id": @"earlier", @"active": @YES}]
    }}, nil);
  }
  XCTAssertEqual(callbacks, 1u);
  XCTAssertNotNil(_manager.launchResult.entitlements[@"verified"]);
  XCTAssertNil(_manager.launchResult.entitlements[@"earlier"]);
}

- (void)assertIdentityRefreshRejectsTimestamp:(id)timestamp {
  _manager.launchingFinished = YES;
  [_manager setApiClient:_mockClient];
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"installation_uid");
  OCMStub([_mockUserInfoService obtainCustomIdentityUserID]).andReturn(@"login");
  OCMStub(([_mockIdentityManager identify:@"login"
                               completion:[OCMArg invokeBlockWithArgs:@"installation_uid", [NSNull null], nil]]));
  NSMutableDictionary *data = [@{@"uid": @"installation_uid", @"permissions": @[]} mutableCopy];
  if (timestamp) {
    data[@"timestamp"] = timestamp;
  }
  NSDictionary *payload = @{@"success": @YES, @"data": data};
  OCMStub(([_mockClient launchRequest:QONRequestTriggerIdentify
                          completion:[OCMArg invokeBlockWithArgs:payload, [NSNull null], nil]]));
  NSDictionary *cached = @{@"verified": [QONEntitlement new]};
  [_manager setValue:cached forKey:@"entitlements"];
  XCTestExpectation *completed = [self expectationWithDescription:@"Invalid timestamp errors"];
  [_manager identify:@"login" completion:^(QONUser *user, NSError *error) {
    XCTAssertNil(user);
    XCTAssertEqual(error.code, QONErrorCodeResponseParsingFailed);
    [completed fulfill];
  }];
  [self waitForExpectationsWithTimeout:1 handler:nil];
  XCTAssertNil([_manager valueForKey:@"entitlements"]);
}

- (void)testIdentityRefreshRejectsBooleanTimestamp {
  [self assertIdentityRefreshRejectsTimestamp:@YES];
}

- (void)testIdentityRefreshRejectsFractionalTimestamp {
  [self assertIdentityRefreshRejectsTimestamp:@1.5];
}

- (void)testIdentityRefreshRejectsMissingTimestamp {
  [self assertIdentityRefreshRejectsTimestamp:nil];
}

- (void)testIdentityRefreshRejectsNullTimestamp {
  [self assertIdentityRefreshRejectsTimestamp:[NSNull null]];
}

- (void)testNewIdentifyOnTheSameUidCompletesTheLogoutRefresh {
  _manager.launchingFinished = YES;
  [_manager setApiClient:_mockClient];
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"installation_uid");
  OCMStub([_mockUserInfoService obtainCustomIdentityUserID]).andReturn(@"previous");
  OCMStub([_mockIdentityManager logoutIfNeeded]).andReturn(NO);
  OCMStub(([_mockIdentityManager identify:@"replacement"
                               completion:[OCMArg invokeBlockWithArgs:@"installation_uid", [NSNull null], nil]]));
  OCMReject([_mockClient launchRequest:QONRequestTriggerLogout completion:OCMOCK_ANY]);
  __block QNAPIClientDictCompletionHandler refreshReply;
  OCMStub([_mockClient launchRequest:QONRequestTriggerIdentify completion:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained QNAPIClientDictCompletionHandler block;
    [invocation getArgument:&block atIndex:3];
    refreshReply = [block copy];
  });
  [_manager logout];
  [_manager identify:@"replacement" completion:nil];
  __block NSUInteger callbacks = 0;
  [_manager checkEntitlements:^(NSDictionary *entitlements, NSError *error) {
    XCTAssertNil(error);
    XCTAssertNotNil(entitlements[@"replacement-access"]);
    callbacks++;
  }];
  [self waitForIdentityCallbacks];
  XCTAssertEqual(callbacks, 0u);
  XCTAssertNotNil(refreshReply);
  if (refreshReply) {
    refreshReply(@{@"success": @YES, @"data": @{
      @"uid": @"installation_uid", @"timestamp": @1, @"permissions": @[@{@"id": @"replacement-access", @"active": @YES}]
    }}, nil);
  }
  [self waitForIdentityCallbacks];
  [self waitForIdentityCallbacks];
  XCTAssertEqual(callbacks, 1u);
  OCMVerifyAll(_mockClient);
}

- (void)testProductsResponseDoesNotSupersedeAnActiveReceiptRestore {
  id store = OCMClassMock([QNStoreKitService class]);
  [_manager setValue:store forKey:@"storeKitService"];
  [_manager setApiClient:_mockClient];
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"installation_uid");
  OCMStub(([store receipt:[OCMArg invokeBlockWithArgs:@"synthetic-receipt", nil]]));
  __block QNAPIClientDictCompletionHandler restoreReply;
  OCMStub([_mockClient launchRequest:QONRequestTriggerRestore completion:OCMOCK_ANY])
    .andDo(^(NSInvocation *invocation) {
      __unsafe_unretained QNAPIClientDictCompletionHandler block;
      [invocation getArgument:&block atIndex:3];
      restoreReply = [block copy];
    });
  NSDictionary *productsPayload = @{@"success": @YES, @"data": @{
    @"uid": @"installation_uid", @"timestamp": @1, @"permissions": @[]
  }};
  OCMStub(([_mockClient launchRequest:QONRequestTriggerProducts
                         completion:[OCMArg invokeBlockWithArgs:productsPayload, [NSNull null], nil]]));

  __block NSUInteger callbacks = 0;
  [_manager restoreReceipt:^(NSDictionary *entitlements, NSError *error) {
    XCTAssertNil(error);
    XCTAssertNotNil(entitlements[@"restored"]);
    callbacks++;
  }];
  [self waitForIdentityCallbacks];
  [_manager launchWithTrigger:QONRequestTriggerProducts completion:nil];
  XCTAssertNotNil(restoreReply);
  if (restoreReply) {
    restoreReply(@{@"success": @YES, @"data": @{
      @"uid": @"installation_uid", @"timestamp": @2, @"permissions": @[@{@"id": @"restored", @"active": @YES}]
    }}, nil);
  }
  [self waitForIdentityCallbacks];
  XCTAssertEqual(callbacks, 1u);
  XCTAssertNotNil(_manager.launchResult.entitlements[@"restored"]);
  [store stopMocking];
}

- (void)testLatePurchaseReplyStillSettlesWithoutPublishingOldAccess {
  [self assertOldPurchaseSettlesAfterLogoutWithReturningOwner:NO olderRefreshInFlight:NO];
}

- (void)testPurchaseThatSettlesAfterItsOwnerReturnsRefreshesAccess {
  [self assertOldPurchaseSettlesAfterLogoutWithReturningOwner:YES olderRefreshInFlight:NO];
}

- (void)testReturningPurchaseOwnerRetainsARefreshAfterAnOlderAccessReply {
  [self assertOldPurchaseSettlesAfterLogoutWithReturningOwner:YES olderRefreshInFlight:YES];
}

- (void)assertOldPurchaseSettlesAfterLogoutWithReturningOwner:(BOOL)returns olderRefreshInFlight:(BOOL)olderRefreshInFlight {
  _manager.launchingFinished = YES;
  id store = OCMClassMock([QNStoreKitService class]);
  [_manager setValue:store forKey:@"storeKitService"];
  [_manager setValue:@(QONLaunchModeSubscriptionManagement) forKey:@"launchMode"];
  [_manager setApiClient:_mockClient];
  __block NSString *activeUID = @"installation_uid";
  OCMStub([_mockUserInfoService obtainUserID]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSString *value = activeUID;
    [invocation setReturnValue:&value];
  });
  OCMStub(([store receipt:[OCMArg invokeBlockWithArgs:@"synthetic-receipt", nil]]));
  SKPaymentTransaction *transaction = OCMClassMock([SKPaymentTransaction class]);
  OCMStub([transaction transactionState]).andReturn(SKPaymentTransactionStatePurchased);
  SKProduct *product = OCMClassMock([SKProduct class]);
  OCMStub([product productIdentifier]).andReturn(@"example");
  __block QNAPIClientDictCompletionHandler purchaseReply;
  OCMStub([_mockClient purchaseRequestWith:product transaction:transaction receipt:@"synthetic-receipt"
                         purchaseOptions:OCMOCK_ANY userID:OCMOCK_ANY requestTrigger:QONRequestTriggerPurchase completion:OCMOCK_ANY])
    .andDo(^(NSInvocation *invocation) {
      __unsafe_unretained QNAPIClientDictCompletionHandler block;
      [invocation getArgument:&block atIndex:8];
      purchaseReply = [block copy];
    });
  __block NSUInteger callbacks = 0;
  NSMutableDictionary *purchasing = [_manager valueForKey:@"purchasingBlocks"];
  purchasing[@"example"] = [^(QONPurchaseResult *result) {
    XCTAssertEqual(result.error.code, NSURLErrorCancelled);
    callbacks++;
  } copy];

  [_manager handlePurchasedTransaction:transaction forProduct:product];
  [self waitForIdentityCallbacks];
  XCTAssertNotNil(purchaseReply);
  [self logoutWithPendingIdentity];
  activeUID = @"replacement_uid";
  __block QNAPIClientDictCompletionHandler olderReply;
  if (returns) {
    activeUID = @"installation_uid";
    NSDictionary *updated = @{@"success": @YES, @"data": @{
      @"uid": @"installation_uid", @"timestamp": @2, @"permissions": @[@{@"id": @"refreshed", @"active": @YES}]
    }};
    __block NSUInteger refreshes = 0;
    OCMStub([_mockClient launchRequest:QONRequestTriggerActualizePermissions completion:OCMOCK_ANY])
      .andDo(^(NSInvocation *invocation) {
        __unsafe_unretained QNAPIClientDictCompletionHandler block;
        [invocation getArgument:&block atIndex:3];
        if (++refreshes == 1 && olderRefreshInFlight) {
          olderReply = [block copy];
        } else {
          block(updated, nil);
        }
      });
    if (olderRefreshInFlight) {
      [_manager actualizeEntitlements:^(NSDictionary *entitlements, NSError *error) {}];
    }
  }
  QONLaunchResult *current = [QONLaunchResult new];
  _manager.launchResult = current;
  if (purchaseReply) {
    purchaseReply(@{@"success": @YES, @"data": @{
      @"uid": @"installation_uid", @"timestamp": @1, @"permissions": @[@{@"id": @"previous", @"active": @YES}]
    }}, nil);
  }
  [self waitForIdentityCallbacks];
  if (returns) {
    if (olderRefreshInFlight) {
      XCTAssertNotNil(olderReply);
      if (olderReply) {
        olderReply(@{@"success": @YES, @"data": @{
          @"uid": @"installation_uid", @"timestamp": @1, @"permissions": @[]
        }}, nil);
      }
      XCTAssertTrue(_manager.launchResult.entitlements[@"refreshed"].isActive);
      XCTestExpectation *refreshed = [[XCTestExpectation alloc] initWithDescription:@"Updated access delivered"];
      [_manager checkEntitlements:^(NSDictionary *entitlements, NSError *error) {
        XCTAssertNil(error);
        XCTAssertTrue([entitlements[@"refreshed"] isActive]);
        [refreshed fulfill];
      }];
      XCTAssertEqual([XCTWaiter waitForExpectations:@[refreshed] timeout:1], XCTWaiterResultCompleted);
    }
    XCTAssertTrue(_manager.launchResult.entitlements[@"refreshed"].isActive);
    XCTAssertNil(_manager.launchResult.entitlements[@"previous"]);
    OCMVerifyAll(_mockClient);
  } else {
    XCTAssertEqual(_manager.launchResult, current);
  }
  XCTAssertEqual(callbacks, 1u);
  OCMVerify([store finishTransaction:transaction]);
  [store stopMocking];
}

- (void)testUnrelatedLaunchErrorDoesNotCancelTheIdentityRefresh {
  _manager.launchingFinished = YES;
  [_manager setApiClient:_mockClient];
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"installation_uid");
  OCMStub([_mockUserInfoService obtainCustomIdentityUserID]).andReturn(@"login");
  OCMStub(([_mockIdentityManager identify:@"login"
                               completion:[OCMArg invokeBlockWithArgs:@"installation_uid", [NSNull null], nil]]));
  __block QNAPIClientDictCompletionHandler refreshReply;
  OCMStub([_mockClient launchRequest:QONRequestTriggerIdentify completion:OCMOCK_ANY])
    .andDo(^(NSInvocation *invocation) {
      __unsafe_unretained QNAPIClientDictCompletionHandler block;
      [invocation getArgument:&block atIndex:3];
      refreshReply = [block copy];
    });
  NSError *laterError = [NSError errorWithDomain:@"test" code:42 userInfo:nil];
  OCMStub(([_mockClient launchRequest:QONRequestTriggerProducts
                         completion:[OCMArg invokeBlockWithArgs:[NSNull null], laterError, nil]]));

  __block NSUInteger callbacks = 0;
  [_manager identify:@"login" completion:^(QONUser *user, NSError *error) {
    XCTAssertNotNil(user);
    XCTAssertNil(error);
    callbacks++;
  }];
  [self waitForIdentityCallbacks];
  [_manager launchWithTrigger:QONRequestTriggerProducts completion:nil];
  XCTAssertNotNil(refreshReply);
  if (refreshReply) {
    refreshReply(@{@"success": @YES, @"data": @{
      @"uid": @"installation_uid", @"timestamp": @1, @"permissions": @[@{@"id": @"verified", @"active": @YES}]
    }}, nil);
  }
  [self waitForIdentityCallbacks];
  XCTAssertEqual(callbacks, 1u);
  XCTAssertNotNil(_manager.launchResult.entitlements[@"verified"]);
}

- (void)testProductsShareOneLaunchRetry {
  id store = OCMClassMock([QNStoreKitService class]);
  [_manager setValue:store forKey:@"storeKitService"];
  [_manager setApiClient:_mockClient];
  _manager.launchingFinished = YES;
  _manager.launchError = [NSError errorWithDomain:@"test" code:42 userInfo:nil];
  OCMStub([store getLoadedProducts]).andReturn(@[@"loaded"]);
  NSMutableArray<QNAPIClientDictCompletionHandler> *replies = [NSMutableArray new];
  OCMStub([_mockClient launchRequest:QONRequestTriggerProducts completion:OCMOCK_ANY])
    .andDo(^(NSInvocation *invocation) {
      __unsafe_unretained QNAPIClientDictCompletionHandler block;
      [invocation getArgument:&block atIndex:3];
      [replies addObject:[block copy]];
    });
  __block NSUInteger callbacks = 0;
  QONProductsCompletionHandler completion = ^(NSDictionary *products, NSError *error) {
    XCTAssertNil(error);
    callbacks++;
  };
  [_manager products:completion];
  [_manager products:completion];
  XCTAssertEqual(replies.count, 1u);
  if (replies.count > 0) {
    replies[0](@{@"success": @YES, @"data": @{@"uid": @"installation_uid", @"timestamp": @1}}, nil);
  }
  [self waitForIdentityCallbacks];
  XCTAssertEqual(callbacks, 2u);
  [store stopMocking];
}

- (void)testProductsRetrySuppliesCatalogAfterANewerAccessReply {
  id store = OCMClassMock([QNStoreKitService class]);
  [_manager setValue:store forKey:@"storeKitService"];
  [_manager setApiClient:_mockClient];
  _manager.launchingFinished = YES;
  _manager.launchError = [NSError errorWithDomain:@"test" code:42 userInfo:nil];
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"installation_uid");
  __block QNAPIClientDictCompletionHandler catalogReply;
  OCMStub([_mockClient launchRequest:QONRequestTriggerProducts completion:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained QNAPIClientDictCompletionHandler block;
    [invocation getArgument:&block atIndex:3];
    catalogReply = [block copy];
  });
  NSDictionary *currentAccess = @{@"success": @YES, @"data": @{
    @"uid": @"installation_uid", @"timestamp": @2, @"permissions": @[@{@"id": @"verified", @"active": @YES}]
  }};
  OCMStub(([_mockClient launchRequest:QONRequestTriggerActualizePermissions
                           completion:[OCMArg invokeBlockWithArgs:currentAccess, [NSNull null], nil]]));
  __block BOOL productsDelivered = NO;
  XCTestExpectation *completed = [[XCTestExpectation alloc] initWithDescription:@"The product retry publishes its catalog"];
  [_manager products:^(NSDictionary *products, NSError *error) {
    XCTAssertNil(error);
    XCTAssertNotNil(products[@"catalog"]);
    productsDelivered = YES;
    [completed fulfill];
  }];
  [_manager actualizeEntitlements:^(NSDictionary *entitlements, NSError *error) {
    XCTAssertNil(error);
    XCTAssertTrue([entitlements[@"verified"] isActive]);
  }];
  [self waitForIdentityCallbacks];
  XCTAssertFalse(productsDelivered);
  QONOfferings *currentOfferings = [QONOfferings new];
  _manager.launchResult.offerings = currentOfferings;
  XCTAssertNotNil(catalogReply);
  if (catalogReply) {
    catalogReply(@{@"success": @YES, @"data": @{
      @"timestamp": @1, @"products": @[@{@"id": @"catalog"}]
    }}, nil);
  }
  XCTAssertEqual([XCTWaiter waitForExpectations:@[completed] timeout:1], XCTWaiterResultCompleted);
  XCTAssertTrue(_manager.launchResult.entitlements[@"verified"].isActive);
  XCTAssertEqual(_manager.launchResult.offerings, currentOfferings);
  XCTAssertEqualObjects(_manager.launchResult.uid, @"installation_uid");
  [store stopMocking];
}

- (void)testNativeRestoreWaitsForDeferredProductLookupAndTransactionReply {
  [self assertNativeRestoreWaitsForTransactionBeforeHistoricalSyncWithFailure:NO];
}

- (void)testAcceptedRestoredTransactionRefreshesAccessAfterHistoricalSyncFails {
  [self assertNativeRestoreWaitsForTransactionBeforeHistoricalSyncWithFailure:YES];
}

- (void)assertNativeRestoreWaitsForTransactionBeforeHistoricalSyncWithFailure:(BOOL)failsHistoricalSync {
  id store = OCMClassMock([QNStoreKitService class]);
  [_manager setValue:store forKey:@"storeKitService"];
  [_manager setValue:@(QONLaunchModeSubscriptionManagement) forKey:@"launchMode"];
  [_manager setApiClient:_mockClient];
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"installation_uid");
  _manager.launchResult = [QNMapper fillLaunchResult:@{
    @"uid": @"installation_uid", @"timestamp": @1, @"permissions": @[@{@"id": @"pre-restore", @"active": @YES}]
  }];
  [_manager setValue:_manager.launchResult.entitlements forKey:@"entitlements"];
  __block QNStoreKitServiceReceiptFetchWithReceiptCompletionHandler receipt;
  OCMStub([store receipt:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained QNStoreKitServiceReceiptFetchWithReceiptCompletionHandler block;
    [invocation getArgument:&block atIndex:2];
    receipt = [block copy];
  });
  SKPaymentTransaction *transaction = OCMClassMock([SKPaymentTransaction class]);
  OCMStub([transaction transactionState]).andReturn(SKPaymentTransactionStateRestored);
  OCMStub([transaction transactionIdentifier]).andReturn(@"restored-before-history");
  SKProduct *product = OCMClassMock([SKProduct class]);
  OCMStub([product productIdentifier]).andReturn(@"example");
  NSDictionary *partial = failsHistoricalSync ? @{@"success": @YES, @"data": @{@"uid": @"installation_uid"}} : @{@"success": @YES, @"data": @{
    @"uid": @"installation_uid", @"timestamp": @1, @"permissions": @[@{@"id": @"partial", @"active": @YES}]
  }};
  __block QNAPIClientDictCompletionHandler transactionReply;
  OCMStub([_mockClient purchaseRequestWith:product transaction:transaction receipt:@"synthetic-receipt"
                         purchaseOptions:OCMOCK_ANY userID:OCMOCK_ANY requestTrigger:QONRequestTriggerSyncHistoricalData completion:OCMOCK_ANY])
    .andDo(^(NSInvocation *invocation) {
      __unsafe_unretained QNAPIClientDictCompletionHandler block;
      [invocation getArgument:&block atIndex:8];
      transactionReply = [block copy];
    });
  NSDictionary *full = @{@"success": @YES, @"data": @{
    @"uid": @"installation_uid", @"timestamp": @2,
    @"permissions": @[@{@"id": @"partial", @"active": @YES}, @{@"id": @"other", @"active": @YES}]
  }};
  NSError *syncError = [QONErrors errorWithQONErrorCode:QONErrorCodeResponseParsingFailed];
  if (failsHistoricalSync) {
    OCMExpect(([_mockClient launchRequest:QONRequestTriggerActualizePermissions
                             completion:[OCMArg invokeBlockWithArgs:full, [NSNull null], nil]]));
  } else {
    OCMReject([_mockClient launchRequest:QONRequestTriggerActualizePermissions completion:OCMOCK_ANY]);
  }
  __block NSUInteger historicalSyncRequests = 0;
  OCMStub([_mockClient launchRequest:QONRequestTriggerSyncHistoricalData completion:OCMOCK_ANY])
    .andDo(^(NSInvocation *invocation) {
      historicalSyncRequests++;
      __unsafe_unretained QNAPIClientDictCompletionHandler completion;
      [invocation getArgument:&completion atIndex:3];
      completion(failsHistoricalSync ? nil : full, failsHistoricalSync ? syncError : nil);
    });

  __block NSUInteger callbacks = 0;
  XCTestExpectation *completed = [[XCTestExpectation alloc] initWithDescription:@"Historical restore completed"];
  XCTestExpectation *checked = [[XCTestExpectation alloc] initWithDescription:@"A new request verifies the accepted restore"];
  [_manager restoreTransactions:^(NSDictionary *entitlements, NSError *error) {
    if (failsHistoricalSync) {
      XCTAssertEqualObjects(error, syncError);
      OCMVerify(never(), [store finishTransaction:transaction]);
      [_manager checkEntitlements:^(NSDictionary *access, NSError *accessError) {
        XCTAssertNil(accessError);
        XCTAssertTrue([access[@"partial"] isActive]);
        XCTAssertNil(access[@"pre-restore"]);
        [checked fulfill];
      }];
    } else {
      XCTAssertNil(error);
      XCTAssertNotNil(entitlements[@"partial"]);
      XCTAssertNotNil(entitlements[@"other"]);
    }
    callbacks++;
    [completed fulfill];
  }];
  [self waitForIdentityCallbacks];
  [_manager handleRestoredTransactions:@[transaction]];
  [_manager handleRestoreCompletedTransactionsFinished];
  [self waitForIdentityCallbacks];
  XCTAssertEqual(callbacks, 0u);
  XCTAssertEqual(historicalSyncRequests, 0u);
  XCTAssertNil(receipt);
  [_manager handlePurchasedTransaction:transaction forProduct:product];
  XCTAssertNotNil(receipt);
  if (receipt) {
    receipt(@"synthetic-receipt");
  }
  [self waitForIdentityCallbacks];
  XCTAssertEqual(callbacks, 0u);
  XCTAssertEqual(historicalSyncRequests, 0u);
  XCTAssertNotNil(transactionReply);
  if (transactionReply) {
    transactionReply(partial, nil);
  }
  XCTAssertEqual([XCTWaiter waitForExpectations:@[completed] timeout:1], XCTWaiterResultCompleted);
  XCTAssertEqual(callbacks, 1u);
  XCTAssertEqual(historicalSyncRequests, 1u);
  if (failsHistoricalSync) {
    XCTAssertEqual([XCTWaiter waitForExpectations:@[checked] timeout:1], XCTWaiterResultCompleted);
    OCMVerifyAll(_mockClient);
  }
  [self waitForIdentityCallbacks];
  OCMVerify(times(1), [store finishTransaction:transaction]);
  [store stopMocking];
}

- (void)testHistoricalRestoreUsesTheReceiptWhenStoreKitSendsNoCompletion {
  _manager.launchingFinished = YES;
  [_manager setApiClient:_mockClient];
  id store = OCMClassMock([QNStoreKitService class]);
  [_manager setValue:store forKey:@"storeKitService"];
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"installation_uid");
  NSDictionary *payload = @{@"success": @YES, @"data": @{
    @"uid": @"installation_uid", @"timestamp": @1, @"permissions": @[]
  }};
  OCMExpect(([_mockClient launchRequest:QONRequestTriggerSyncHistoricalData
                          completion:[OCMArg invokeBlockWithArgs:payload, [NSNull null], nil]]));

  id manager = OCMPartialMock(_manager);
  __block dispatch_block_t deadline;
  OCMExpect([manager scheduleHistoricalRestoreDeadline:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained dispatch_block_t action;
    [invocation getArgument:&action atIndex:2];
    deadline = [action copy];
  });
  XCTestExpectation *completed = [[XCTestExpectation alloc] initWithDescription:@"The timed-out native restore uses the receipt"];
  [_manager restoreTransactions:^(NSDictionary *entitlements, NSError *error) {
    XCTAssertNil(error);
    [completed fulfill];
  }];
  [self waitForIdentityCallbacks];
  XCTAssertFalse([_manager isUserStable]);
  XCTAssertNotNil(deadline);
  if (deadline) {
    deadline();
  }
  XCTAssertEqual([XCTWaiter waitForExpectations:@[completed] timeout:1], XCTWaiterResultCompleted);
  XCTAssertTrue([_manager isUserStable]);
  [_manager handleRestoreCompletedTransactionsFinished];
  OCMVerify(times(1), [_mockClient launchRequest:QONRequestTriggerSyncHistoricalData completion:OCMOCK_ANY]);
  OCMVerifyAll(manager);
  [manager stopMocking];
  [store stopMocking];
}

- (void)testHistoricalRestoreDoesNotWaitIndefinitelyForATransactionReceipt {
  id store = OCMClassMock([QNStoreKitService class]);
  [_manager setValue:store forKey:@"storeKitService"];
  [_manager setApiClient:_mockClient];
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"installation_uid");
  __block QNStoreKitServiceReceiptFetchWithReceiptCompletionHandler receipt;
  OCMStub([store receipt:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained QNStoreKitServiceReceiptFetchWithReceiptCompletionHandler block;
    [invocation getArgument:&block atIndex:2];
    receipt = [block copy];
  });
  SKPaymentTransaction *transaction = OCMClassMock([SKPaymentTransaction class]);
  OCMStub([transaction transactionState]).andReturn(SKPaymentTransactionStateRestored);
  SKProduct *product = OCMClassMock([SKProduct class]);
  OCMStub([product productIdentifier]).andReturn(@"example");
  NSDictionary *payload = @{@"success": @YES, @"data": @{
    @"uid": @"installation_uid", @"timestamp": @1, @"permissions": @[]
  }};
  OCMExpect(([_mockClient launchRequest:QONRequestTriggerSyncHistoricalData
                          completion:[OCMArg invokeBlockWithArgs:payload, [NSNull null], nil]]));

  id manager = OCMPartialMock(_manager);
  __block dispatch_block_t scheduledDeadline;
  OCMExpect([manager scheduleHistoricalRestoreDeadline:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained dispatch_block_t deadline;
    [invocation getArgument:&deadline atIndex:2];
    scheduledDeadline = [deadline copy];
  });

  XCTestExpectation *completed = [[XCTestExpectation alloc] initWithDescription:@"Full receipt completed after deadline"];
  [_manager restoreTransactions:^(NSDictionary *entitlements, NSError *error) {
    XCTAssertNil(error);
    [completed fulfill];
  }];
  [self waitForIdentityCallbacks];
  [_manager handleRestoredTransactions:@[transaction]];
  [_manager handlePurchasedTransaction:transaction forProduct:product];
  [_manager handleRestoreCompletedTransactionsFinished];
  OCMVerifyAll(manager);
  XCTAssertNotNil(scheduledDeadline);
  if (scheduledDeadline) {
    scheduledDeadline();
  }
  [manager stopMocking];
  XCTAssertEqual([XCTWaiter waitForExpectations:@[completed] timeout:1], XCTWaiterResultCompleted);
  NSDictionary *settled = @{@"success": @YES, @"data": @{
    @"uid": @"installation_uid", @"timestamp": @2, @"permissions": @[@{@"id": @"restored", @"active": @YES}]
  }};
  OCMExpect(([_mockClient purchaseRequestWith:product transaction:transaction receipt:@"late-receipt"
                 purchaseOptions:nil userID:@"installation_uid" requestTrigger:QONRequestTriggerSyncHistoricalData
                     completion:[OCMArg invokeBlockWithArgs:settled, [NSNull null], nil]]));
  OCMExpect(([_mockClient launchRequest:QONRequestTriggerActualizePermissions
                          completion:[OCMArg invokeBlockWithArgs:settled, [NSNull null], nil]]));
  XCTAssertNotNil(receipt);
  if (receipt) {
    receipt(@"late-receipt");
  }
  [self waitForIdentityCallbacks];
  [self waitForIdentityCallbacks];
  XCTAssertTrue(_manager.launchResult.entitlements[@"restored"].isActive);
  OCMVerifyAll(_mockClient);
  [store stopMocking];
}

- (void)testNativeRestoreSyncsTheReceiptWhenProductLookupFails {
  id store = OCMClassMock([QNStoreKitService class]);
  [_manager setValue:store forKey:@"storeKitService"];
  [_manager setApiClient:_mockClient];
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"installation_uid");
  SKPaymentTransaction *transaction = OCMClassMock([SKPaymentTransaction class]);
  NSDictionary *payload = @{@"success": @YES, @"data": @{
    @"uid": @"installation_uid", @"timestamp": @1, @"permissions": @[]
  }};
  OCMExpect(([_mockClient launchRequest:QONRequestTriggerSyncHistoricalData
                            completion:[OCMArg invokeBlockWithArgs:payload, [NSNull null], nil]]));

  XCTestExpectation *completed = [[XCTestExpectation alloc] initWithDescription:@"Restore joined terminal sync"];
  [_manager restoreTransactions:^(NSDictionary *entitlements, NSError *error) {
    XCTAssertNil(error);
    [completed fulfill];
  }];
  [self waitForIdentityCallbacks];
  [_manager handleRestoredTransactions:@[transaction]];
  [_manager handleRestoreCompletedTransactionsFinished];
  [self waitForIdentityCallbacks];
  XCTAssertNil(_manager.launchResult);
  [_manager handleTransactionsWithUnavailableProducts:@[transaction]];
  XCTAssertEqual([XCTWaiter waitForExpectations:@[completed] timeout:1], XCTWaiterResultCompleted);
  OCMVerifyAll(_mockClient);
  [store stopMocking];
}

- (void)testPaidPurchaseReportsMissingMetadataAndCanStillSettle {
  [self assertPaidPurchaseWithUnavailableMetadataIsRemoved:NO];
}

- (void)testPaidStoreKitQueueBlocksASecondPurchaseAfterIdentityChangeWithoutALocalScope {
  [self assertUnfinishedStoreKitQueueBlocksASecondPurchaseWithState:SKPaymentTransactionStatePurchased];
}

- (void)testRetryAfterARejectedPaymentCompletesItsOriginalTransaction {
  [self assertRetryAfterFailedSettlementCompletesOriginalTransaction:[NSError errorWithDomain:@"test" code:422 userInfo:nil]
                                                       ownerReturns:NO redeliveryInFlight:NO];
}

- (void)testRetryAfterAnUnconfirmedReplyCompletesItsOriginalTransaction {
  [self assertRetryAfterFailedSettlementCompletesOriginalTransaction:[QONErrors errorWithQONErrorCode:QONErrorCodeResponseParsingFailed]
                                                       ownerReturns:NO redeliveryInFlight:NO];
}

- (void)testReturningOwnerCheckoutResumesThePreviouslyRejectedPayment {
  [self assertRetryAfterFailedSettlementCompletesOriginalTransaction:[QONErrors errorWithQONErrorCode:QONErrorCodeResponseParsingFailed]
                                                       ownerReturns:YES redeliveryInFlight:NO];
}

- (void)testReturningOwnerCheckoutVerifiesAccessAfterJoiningAnOlderRedelivery {
  [self assertRetryAfterFailedSettlementCompletesOriginalTransaction:[QONErrors errorWithQONErrorCode:QONErrorCodeResponseParsingFailed]
                                                       ownerReturns:YES redeliveryInFlight:YES];
}

- (void)assertRetryAfterFailedSettlementCompletesOriginalTransaction:(NSError *)rejected
                                                        ownerReturns:(BOOL)ownerReturns redeliveryInFlight:(BOOL)redeliveryInFlight {
  _manager.launchingFinished = YES;
  [_manager setApiClient:_mockClient];
  [_manager setValue:@(QONLaunchModeSubscriptionManagement) forKey:@"launchMode"];
  __block NSString *activeUID = @"installation_uid";
  OCMStub([_mockUserInfoService obtainUserID]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSString *value = activeUID;
    [invocation setReturnValue:&value];
  });
  id store = OCMClassMock([QNStoreKitService class]);
  [_manager setValue:store forKey:@"storeKitService"];
  SKPaymentTransaction *transaction = OCMClassMock([SKPaymentTransaction class]);
  OCMStub([transaction transactionIdentifier]).andReturn(@"paid");
  OCMStub([transaction transactionState]).andReturn(SKPaymentTransactionStatePurchased);
  SKProduct *product = OCMClassMock([SKProduct class]);
  OCMStub([product productIdentifier]).andReturn(@"example");
  OCMStub(([store receipt:[OCMArg invokeBlockWithArgs:@"synthetic-receipt", nil]]));
  OCMStub([store productAt:@"example"]).andReturn(product);
  __block BOOL queued = YES;
  OCMStub([store unfinishedPaymentForProduct:@"example"]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained SKPaymentTransaction *value = queued ? transaction : nil;
    [invocation setReturnValue:&value];
  });
  if (redeliveryInFlight) {
    OCMReject([store resumeUnfinishedTransaction:transaction]);
  } else {
    OCMExpect([store resumeUnfinishedTransaction:transaction]).andDo(^(NSInvocation *invocation) {
      [self.manager handlePurchasedTransaction:transaction forProduct:product];
    });
  }
  NSMutableArray<QNAPIClientDictCompletionHandler> *replies = [NSMutableArray new];
  OCMStub([_mockClient purchaseRequestWith:product transaction:transaction receipt:@"synthetic-receipt"
                         purchaseOptions:nil userID:@"installation_uid" requestTrigger:QONRequestTriggerPurchase
                             completion:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained QNAPIClientDictCompletionHandler reply;
    [invocation getArgument:&reply atIndex:8];
    [replies addObject:[reply copy]];
  });

  __block NSUInteger callbacks = 0;
  NSMutableDictionary *buyers = [_manager valueForKey:@"purchasingBlocks"];
  buyers[@"example"] = [^(QONPurchaseResult *result) {
    XCTAssertEqualObjects(result.error, rejected);
    callbacks++;
  } copy];
  [_manager handlePurchasedTransaction:transaction forProduct:product];
  [self waitForIdentityCallbacks];
  XCTAssertEqual(replies.count, 1u);
  if (replies.count == 1) {
    replies[0](nil, rejected);
  }
  [self waitForIdentityCallbacks];
  XCTAssertEqual(callbacks, 1u);
  OCMVerify(never(), [store finishTransaction:transaction]);

  if (ownerReturns) {
    [self logoutWithPendingIdentity];
    activeUID = @"replacement_uid";
    [self waitForIdentityCallbacks];
    if (redeliveryInFlight) {
      [_manager handlePurchasedTransaction:transaction forProduct:product];
      [self waitForIdentityCallbacks];
      XCTAssertEqual(replies.count, 2u);
    }
    OCMStub([_mockUserInfoService storeIdentity:@"installation_uid"]).andDo(^(NSInvocation *invocation) {
      activeUID = @"installation_uid";
    });
    OCMStub(([_mockIdentityManager identify:@"original" completion:[OCMArg invokeBlockWithArgs:@"installation_uid", [NSNull null], nil]]));
    NSDictionary *identified = @{@"success": @YES, @"data": @{
      @"uid": @"installation_uid", @"timestamp": @1, @"permissions": @[@{@"id": @"current-access", @"active": @YES}]
    }};
    OCMExpect(([_mockClient launchRequest:QONRequestTriggerIdentify
                            completion:[OCMArg invokeBlockWithArgs:identified, [NSNull null], nil]]));
    XCTestExpectation *returned = [[XCTestExpectation alloc] initWithDescription:@"The original owner is active again"];
    [_manager identify:@"original" completion:^(QONUser *user, NSError *error) {
      XCTAssertNil(error);
      XCTAssertEqualObjects(user.qonversionId, @"installation_uid");
      [returned fulfill];
    }];
    XCTAssertEqual([XCTWaiter waitForExpectations:@[returned] timeout:1], XCTWaiterResultCompleted);
  }
  __block QNAPIClientDictCompletionHandler accessReply;
  if (redeliveryInFlight) {
    OCMExpect([_mockClient launchRequest:QONRequestTriggerActualizePermissions completion:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
      __unsafe_unretained QNAPIClientDictCompletionHandler reply;
      [invocation getArgument:&reply atIndex:3];
      accessReply = [reply copy];
    });
  }

  QONProduct *qonProduct = [QONProduct new];
  qonProduct.storeID = @"example";
  XCTestExpectation *completed = [[XCTestExpectation alloc] initWithDescription:@"The retry reports original payment settlement"];
  [_manager purchaseWithResult:qonProduct options:nil completion:^(QONPurchaseResult *result) {
    XCTAssertTrue(result.isSuccessful);
    XCTAssertEqual(result.transaction, transaction);
    XCTAssertTrue(result.entitlements[redeliveryInFlight ? @"verified-access" : @"receipt-access"].isActive);
    callbacks++;
    [completed fulfill];
  }];
  [self waitForIdentityCallbacks];
  XCTAssertEqual(callbacks, 1u);
  XCTAssertEqual(replies.count, 2u);
  OCMVerify(never(), [store purchase:@"example" options:OCMOCK_ANY identityId:OCMOCK_ANY]);
  OCMExpect([store finishTransaction:transaction]).andDo(^(NSInvocation *invocation) {
    queued = NO;
  });
  if (replies.count == 2) {
    replies[1](@{@"success": @YES, @"data": @{
      @"uid": @"installation_uid", @"timestamp": @2, @"permissions": @[@{@"id": @"receipt-access", @"active": @YES}]
    }}, nil);
  }
  if (redeliveryInFlight) {
    [self waitForIdentityCallbacks];
    XCTAssertEqual(callbacks, 1u);
    XCTAssertTrue(_manager.launchResult.entitlements[@"current-access"].isActive);
    XCTAssertNil(_manager.launchResult.entitlements[@"receipt-access"]);
    OCMVerify(never(), [store finishTransaction:transaction]);
    XCTAssertNotNil(accessReply);
    if (accessReply) {
      accessReply(@{@"success": @YES, @"data": @{
        @"uid": @"installation_uid", @"timestamp": @3, @"permissions": @[@{@"id": @"verified-access", @"active": @YES}]
      }}, nil);
    }
  }
  XCTAssertEqual([XCTWaiter waitForExpectations:@[completed] timeout:1], XCTWaiterResultCompleted);
  XCTAssertEqual(callbacks, 2u);
  OCMVerify(times(1), [store finishTransaction:transaction]);
  OCMExpect([store purchase:@"example" options:nil identityId:OCMOCK_ANY]).andReturn(product);
  [_manager purchaseWithResult:qonProduct options:nil completion:^(QONPurchaseResult *result) {}];
  OCMVerifyAll(store);
  [store stopMocking];
}

- (void)testSameOwnerCheckoutResumesThePaidTransactionAfterRestart {
  [self assertSameOwnerCheckoutAfterRestartJoinsSettlementAlreadyInFlight:NO acknowledged:NO beforeFirstDelivery:NO];
}

- (void)testSameOwnerCheckoutJoinsAnInFlightPaidTransactionAfterRestart {
  [self assertSameOwnerCheckoutAfterRestartJoinsSettlementAlreadyInFlight:YES acknowledged:NO beforeFirstDelivery:NO];
}

- (void)testSameOwnerCheckoutResumesAnAcknowledgedPaymentWithoutResendingTheReceipt {
  [self assertSameOwnerCheckoutAfterRestartJoinsSettlementAlreadyInFlight:NO acknowledged:YES beforeFirstDelivery:NO];
}

- (void)testSameOwnerCheckoutJoinsThePaymentBeforeItsFirstStoreKitDeliveryAfterRestart {
  [self assertSameOwnerCheckoutAfterRestartJoinsSettlementAlreadyInFlight:NO acknowledged:NO beforeFirstDelivery:YES];
}

- (void)assertSameOwnerCheckoutAfterRestartJoinsSettlementAlreadyInFlight:(BOOL)inFlight acknowledged:(BOOL)acknowledged
                                                      beforeFirstDelivery:(BOOL)beforeFirstDelivery {
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"installation_uid");
  NSString *token;
  if (beforeFirstDelivery) {
    token = NSUUID.UUID.UUIDString;
    NSString *key = [token stringByAppendingString:@":example"];
    OCMStub([_mockLocalStorage loadObjectForKey:@"qonversion.storekit.payment.owners"])
      .andReturn((@{key: @{@"uid": @"installation_uid", @"keys": @[key]}}));
  } else {
    OCMStub([_mockLocalStorage loadObjectForKey:@"qonversion.storekit.transaction.owners"])
      .andReturn(@{@"restarted-payment": @"installation_uid"});
  }
  QNProductCenterManager *manager = [[QNProductCenterManager alloc] initWithUserInfoService:_mockUserInfoService
                             identityManager:_mockIdentityManager localStorage:_mockLocalStorage fallbackService:nil];
  manager.launchingFinished = YES;
  [manager setApiClient:_mockClient];
  [manager setValue:@(QONLaunchModeSubscriptionManagement) forKey:@"launchMode"];
  id store = OCMClassMock([QNStoreKitService class]);
  [manager setValue:store forKey:@"storeKitService"];
  SKPaymentTransaction *transaction = OCMClassMock([SKPaymentTransaction class]);
  OCMStub([transaction transactionIdentifier]).andReturn(@"restarted-payment");
  OCMStub([transaction transactionState]).andReturn(SKPaymentTransactionStatePurchased);
  if (beforeFirstDelivery) {
    SKPayment *payment = OCMClassMock([SKPayment class]);
    OCMStub([payment applicationUsername]).andReturn(token.lowercaseString);
    OCMStub([payment productIdentifier]).andReturn(@"example");
    OCMStub([transaction payment]).andReturn(payment);
    XCTAssertNil([manager valueForKey:@"transactionOwnerUIDs"][@"restarted-payment"]);
  }
  SKProduct *product = OCMClassMock([SKProduct class]);
  OCMStub([product productIdentifier]).andReturn(@"example");
  OCMStub([store unfinishedPaymentForProduct:@"example"]).andReturn(transaction);
  OCMReject([store purchase:@"example" options:OCMOCK_ANY identityId:OCMOCK_ANY]);
  __block QNAPIClientDictCompletionHandler purchaseReply;
  if (acknowledged) {
    OCMStub([_mockClient acknowledgedPurchaseOwnerForTransactionID:@"restarted-payment"]).andReturn(@"installation_uid");
    OCMReject([store receipt:OCMOCK_ANY]);
    OCMExpect([_mockClient launchRequest:QONRequestTriggerActualizePermissions completion:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
      __unsafe_unretained QNAPIClientDictCompletionHandler reply;
      [invocation getArgument:&reply atIndex:3];
      purchaseReply = [reply copy];
    });
  } else {
    OCMStub(([store receipt:[OCMArg invokeBlockWithArgs:@"synthetic-receipt", nil]]));
    OCMExpect([_mockClient purchaseRequestWith:product transaction:transaction receipt:@"synthetic-receipt"
                           purchaseOptions:nil userID:@"installation_uid" requestTrigger:QONRequestTriggerPurchase
                               completion:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
      __unsafe_unretained QNAPIClientDictCompletionHandler reply;
      [invocation getArgument:&reply atIndex:8];
      purchaseReply = [reply copy];
    });
  }
  if (inFlight) {
    OCMReject([store resumeUnfinishedTransaction:transaction]);
    [manager handlePurchasedTransaction:transaction forProduct:product];
    [self waitForIdentityCallbacks];
    XCTAssertNotNil(purchaseReply);
  } else {
    OCMExpect([store resumeUnfinishedTransaction:transaction]).andDo(^(NSInvocation *invocation) {
      [manager handlePurchasedTransaction:transaction forProduct:product];
    });
  }
  QONProduct *qonProduct = [QONProduct new];
  qonProduct.storeID = @"example";
  __block NSUInteger callbacks = 0;
  XCTestExpectation *completed = [[XCTestExpectation alloc] initWithDescription:@"The checkout receives the original payment result"];
  [manager purchaseWithResult:qonProduct options:nil completion:^(QONPurchaseResult *result) {
    XCTAssertTrue(result.isSuccessful);
    XCTAssertEqual(result.transaction, transaction);
    callbacks++;
    [completed fulfill];
  }];
  [self waitForIdentityCallbacks];
  XCTAssertEqual(callbacks, 0u);
  XCTAssertNotNil(purchaseReply);
  OCMExpect([store finishTransaction:transaction]);
  if (purchaseReply) {
    purchaseReply(@{@"success": @YES, @"data": @{
      @"uid": @"installation_uid", @"timestamp": @1, @"permissions": @[]
    }}, nil);
  }
  XCTAssertEqual([XCTWaiter waitForExpectations:@[completed] timeout:1], XCTWaiterResultCompleted);
  XCTAssertEqual(callbacks, 1u);
  OCMVerifyAll(_mockClient);
  OCMVerifyAll(store);
  [store stopMocking];
}

- (void)testDeferredStoreKitQueueBlocksASecondPurchaseWithoutALocalScope {
  [self assertUnfinishedStoreKitQueueBlocksASecondPurchaseWithState:SKPaymentTransactionStateDeferred];
}

- (void)assertUnfinishedStoreKitQueueBlocksASecondPurchaseWithState:(SKPaymentTransactionState)state {
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"installation_uid");
  [self logoutWithPendingIdentity];
  [self waitForIdentityCallbacks];
  SKPayment *payment = OCMClassMock([SKPayment class]);
  OCMStub([payment productIdentifier]).andReturn(@"example");
  SKPaymentTransaction *paid = OCMClassMock([SKPaymentTransaction class]);
  OCMStub([paid payment]).andReturn(payment);
  OCMStub([paid transactionState]).andReturn(state);
  OCMStub([paid transactionIdentifier]).andReturn(@"paid-before-restart");
  OCMStub([_mockPaymentQueue transactions]).andReturn(@[paid]);
  OCMReject([_mockPaymentQueue addPayment:OCMOCK_ANY]);
  id store = OCMPartialMock([_manager valueForKey:@"storeKitService"]);
  if (state == SKPaymentTransactionStatePurchased) {
    OCMExpect([store resumeUnfinishedTransaction:paid]);
  } else {
    OCMReject([store resumeUnfinishedTransaction:paid]);
  }
  [_manager handleTransactionsWithUnavailableProducts:@[paid]];
  XCTAssertNil([[_manager valueForKey:@"pendingPurchaseScopes"] objectForKey:@"example"]);
  QONProduct *product = [QONProduct new];
  product.storeID = @"example";
  XCTestExpectation *pending = [[XCTestExpectation alloc] initWithDescription:@"The paid SKU remains pending"];
  [_manager purchaseWithResult:product options:nil completion:^(QONPurchaseResult *result) {
    XCTAssertTrue(result.isPending);
    [pending fulfill];
  }];
  XCTAssertEqual([XCTWaiter waitForExpectations:@[pending] timeout:1], XCTWaiterResultCompleted);
  OCMVerifyAll(store);
  [store stopMocking];
  OCMVerifyAll(_mockPaymentQueue);
}

- (void)testRemovingAPurchaseWaitingForMetadataReleasesTheSku {
  [self assertPaidPurchaseWithUnavailableMetadataIsRemoved:YES];
}

- (void)assertPaidPurchaseWithUnavailableMetadataIsRemoved:(BOOL)removed {
  id store = OCMClassMock([QNStoreKitService class]);
  [_manager setValue:store forKey:@"storeKitService"];
  [_manager setValue:@(QONLaunchModeSubscriptionManagement) forKey:@"launchMode"];
  [_manager setApiClient:_mockClient];
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"installation_uid");
  SKProduct *product = OCMClassMock([SKProduct class]);
  OCMStub([product productIdentifier]).andReturn(@"example");
  OCMStub([store productAt:@"example"]).andReturn(product);
  __block NSString *token;
  OCMStub([store purchase:@"example" options:nil identityId:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSString *value;
    [invocation getArgument:&value atIndex:4];
    token = [value copy];
    __unsafe_unretained SKProduct *loaded = product;
    [invocation setReturnValue:&loaded];
  });
  QONProduct *qonProduct = [QONProduct new];
  qonProduct.storeID = @"example";
  XCTestExpectation *completed = [[XCTestExpectation alloc] initWithDescription:@"The original buyer is notified"];
  completed.assertForOverFulfill = YES;
  [_manager purchaseWithResult:qonProduct options:nil completion:^(QONPurchaseResult *result) {
    if (removed) {
      XCTAssertEqual(result.error.code, QONErrorCodeProductNotFound);
    } else {
      XCTAssertTrue(result.isPending);
      XCTAssertNil(result.error);
    }
    [completed fulfill];
  }];
  XCTAssertNotNil(token);

  SKPayment *payment = OCMClassMock([SKPayment class]);
  OCMStub([payment applicationUsername]).andReturn(token);
  OCMStub([payment productIdentifier]).andReturn(@"example");
  SKPaymentTransaction *transaction = OCMClassMock([SKPaymentTransaction class]);
  OCMStub([transaction payment]).andReturn(payment);
  OCMStub([transaction transactionIdentifier]).andReturn(@"paid-before-metadata-failure");
  OCMStub([transaction transactionState]).andReturn(SKPaymentTransactionStatePurchased);
  NSString *firstToken = token;
  if (removed) {
    [_manager handleRemovedTransactions:@[transaction]];
  }
  [_manager handleTransactionsWithUnavailableProducts:@[transaction]];
  XCTAssertEqual([XCTWaiter waitForExpectations:@[completed] timeout:1], XCTWaiterResultCompleted);
  NSDictionary *owners = [_manager valueForKey:@"paymentOwners"];
  OCMVerify(never(), [store finishTransaction:transaction]);
  if (removed) {
    XCTAssertNil(owners[[firstToken stringByAppendingString:@":example"]]);
    NSDictionary *recorded = [_manager valueForKey:@"transactionOwnerUIDs"];
    XCTAssertEqualObjects(recorded[@"paid-before-metadata-failure"], @"installation_uid");
    [_manager purchaseWithResult:qonProduct options:nil completion:^(QONPurchaseResult *result) {}];
    XCTAssertNotEqualObjects(token, firstToken);
    [store stopMocking];
    return;
  }
  XCTAssertEqualObjects(owners[[firstToken stringByAppendingString:@":example"]][@"uid"], @"installation_uid");
  XCTestExpectation *stillPending = [[XCTestExpectation alloc] initWithDescription:@"The paid transaction still reserves the product"];
  [_manager purchaseWithResult:qonProduct options:nil completion:^(QONPurchaseResult *result) {
    XCTAssertTrue(result.isPending);
    [stillPending fulfill];
  }];
  XCTAssertEqual([XCTWaiter waitForExpectations:@[stillPending] timeout:1], XCTWaiterResultCompleted);
  XCTAssertEqualObjects(token, firstToken);

  OCMStub(([store receipt:[OCMArg invokeBlockWithArgs:@"synthetic-receipt", nil]]));
  NSDictionary *accepted = @{@"success": @YES, @"data": @{@"uid": @"installation_uid", @"timestamp": @1, @"permissions": @[]}};
  OCMExpect(([_mockClient purchaseRequestWith:product transaction:transaction receipt:@"synthetic-receipt"
              purchaseOptions:nil userID:@"installation_uid" requestTrigger:QONRequestTriggerPurchase
                  completion:[OCMArg invokeBlockWithArgs:accepted, [NSNull null], nil]]));
  OCMExpect([store finishTransaction:transaction]);
  [_manager handlePurchasedTransaction:transaction forProduct:product];
  [self waitForIdentityCallbacks];
  [self waitForIdentityCallbacks];
  OCMVerifyAll(_mockClient);
  OCMVerifyAll(store);
  [store stopMocking];
}

- (void)testAcceptedPurchaseCallbackCanWaitForAWorkerLoggingOut {
  _manager.launchingFinished = YES;
  [_manager setApiClient:_mockClient];
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"installation_uid");
  id store = OCMClassMock([QNStoreKitService class]);
  [_manager setValue:store forKey:@"storeKitService"];
  SKProduct *product = OCMClassMock([SKProduct class]);
  OCMStub([product productIdentifier]).andReturn(@"example");
  OCMStub([store productAt:@"example"]).andReturn(product);
  __block NSString *token;
  OCMStub([store purchase:@"example" options:nil identityId:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSString *value;
    [invocation getArgument:&value atIndex:4];
    token = [value copy];
    __unsafe_unretained SKProduct *loaded = product;
    [invocation setReturnValue:&loaded];
  });
  QONProduct *qonProduct = [QONProduct new];
  qonProduct.storeID = @"example";
  XCTestExpectation *changed = [self expectationWithDescription:@"The SDK runs the logout after the purchase callback"];
  [_manager purchaseWithResult:qonProduct options:nil completion:^(QONPurchaseResult *result) {
    XCTAssertTrue(result.isSuccessful);
    [self.manager setValue:@"pending_login" forKey:@"pendingIdentityUserID"];
    NSNumber *generation = [self.manager valueForKey:@"identityGeneration"];
    dispatch_semaphore_t workerReturned = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
      [self.manager logout];
      dispatch_semaphore_signal(workerReturned);
      dispatch_async(dispatch_get_main_queue(), ^{
        dispatch_async(dispatch_get_main_queue(), ^{
          XCTAssertNotEqualObjects([self.manager valueForKey:@"identityGeneration"], generation);
          [changed fulfill];
        });
      });
    });
    XCTAssertEqual(dispatch_semaphore_wait(workerReturned, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)), 0);
    XCTAssertEqualObjects([self.manager valueForKey:@"identityGeneration"], generation);
  }];
  XCTAssertNotNil(token);

  SKPayment *payment = OCMClassMock([SKPayment class]);
  OCMStub([payment applicationUsername]).andReturn(token);
  SKPaymentTransaction *transaction = OCMClassMock([SKPaymentTransaction class]);
  OCMStub([transaction payment]).andReturn(payment);
  OCMStub([transaction transactionIdentifier]).andReturn(@"accepted-before-logout");
  OCMStub([transaction transactionState]).andReturn(SKPaymentTransactionStatePurchased);
  OCMStub(([store receipt:[OCMArg invokeBlockWithArgs:@"synthetic-receipt", nil]]));
  NSDictionary *accepted = @{@"success": @YES, @"data": @{@"uid": @"installation_uid", @"timestamp": @1, @"permissions": @[]}};
  OCMExpect(([_mockClient purchaseRequestWith:product transaction:transaction receipt:@"synthetic-receipt"
              purchaseOptions:nil userID:@"installation_uid" requestTrigger:QONRequestTriggerPurchase
                  completion:[OCMArg invokeBlockWithArgs:accepted, [NSNull null], nil]]));
  [_manager handlePurchasedTransaction:transaction forProduct:product];
  [self waitForExpectationsWithTimeout:2 handler:nil];
  OCMVerifyAll(_mockClient);
  [store stopMocking];
}

- (void)testOlderReceiptCannotOverwriteANewerNativeRestore {
  [self assertLaterNativeRestoreWinsWhenReceiptRepliesFirst:NO];
}

- (void)testNewerNativeRestoreStillAppliesAfterAnEarlierReceiptReply {
  [self assertLaterNativeRestoreWinsWhenReceiptRepliesFirst:YES];
}

- (void)testSameAccountReceiptRestoreWaitsForAccessAfterPurchase {
  [self assertOverlappingRestoreWaitsForAccessAfterPurchaseWithTrigger:QONRequestTriggerRestore
                                                  includesPermissions:YES restoreFirst:NO newerAccess:NO changesIdentity:NO];
}

- (void)testSameAccountNativeRestoreWaitsForAccessAfterPurchase {
  [self assertOverlappingRestoreWaitsForAccessAfterPurchaseWithTrigger:QONRequestTriggerSyncHistoricalData
                                                  includesPermissions:YES restoreFirst:NO newerAccess:NO changesIdentity:NO];
}

- (void)testRestoreWaitsForAccessWhenPurchaseReplyOmitsPermissions {
  [self assertOverlappingRestoreWaitsForAccessAfterPurchaseWithTrigger:QONRequestTriggerRestore
                                                  includesPermissions:NO restoreFirst:NO newerAccess:NO changesIdentity:NO];
}

- (void)testEarlierReceiptRestoreWaitsForAccessAfterPurchase {
  [self assertOverlappingRestoreWaitsForAccessAfterPurchaseWithTrigger:QONRequestTriggerRestore
                                                  includesPermissions:YES restoreFirst:YES newerAccess:NO changesIdentity:NO];
}

- (void)testEarlierNativeRestoreWaitsForAccessAfterPurchase {
  [self assertOverlappingRestoreWaitsForAccessAfterPurchaseWithTrigger:QONRequestTriggerSyncHistoricalData
                                                  includesPermissions:YES restoreFirst:YES newerAccess:NO changesIdentity:NO];
}

- (void)testRestoreWaitsWhenAnOlderPurchaseDisagreesWithPublishedAccess {
  [self assertOverlappingRestoreWaitsForAccessAfterPurchaseWithTrigger:QONRequestTriggerRestore
                                                  includesPermissions:YES restoreFirst:NO newerAccess:YES changesIdentity:NO];
}

- (void)testDeferredRestoreCannotReturnAnotherAccountsAccessAfterIdentify {
  [self assertOverlappingRestoreWaitsForAccessAfterPurchaseWithTrigger:QONRequestTriggerRestore
                                                  includesPermissions:YES restoreFirst:NO newerAccess:NO changesIdentity:YES];
}

- (void)assertOverlappingRestoreWaitsForAccessAfterPurchaseWithTrigger:(QONRequestTrigger)restoreTrigger
                                                  includesPermissions:(BOOL)includesPermissions
                                                          restoreFirst:(BOOL)restoreFirst newerAccess:(BOOL)newerAccess
                                                       changesIdentity:(BOOL)changesIdentity {
  _manager.launchingFinished = YES;
  [_manager setValue:@(QONLaunchModeSubscriptionManagement) forKey:@"launchMode"];
  [_manager setApiClient:_mockClient];
  id store = OCMClassMock([QNStoreKitService class]);
  [_manager setValue:store forKey:@"storeKitService"];
  __block NSString *activeUID = @"installation_uid";
  OCMStub([_mockUserInfoService obtainUserID]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSString *value = activeUID;
    [invocation setReturnValue:&value];
  });
  OCMStub(([store receipt:[OCMArg invokeBlockWithArgs:@"synthetic-receipt", nil]]));
  SKPaymentTransaction *transaction = OCMClassMock([SKPaymentTransaction class]);
  OCMStub([transaction transactionState]).andReturn(SKPaymentTransactionStatePurchased);
  SKProduct *product = OCMClassMock([SKProduct class]);
  OCMStub([product productIdentifier]).andReturn(@"example");
  __block QNAPIClientDictCompletionHandler purchaseReply;
  OCMStub([_mockClient purchaseRequestWith:product transaction:transaction receipt:@"synthetic-receipt"
                         purchaseOptions:nil userID:@"installation_uid" requestTrigger:QONRequestTriggerPurchase
                              completion:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained QNAPIClientDictCompletionHandler block;
    [invocation getArgument:&block atIndex:8];
    purchaseReply = [block copy];
  });
  __block QNAPIClientDictCompletionHandler restoreReply;
  OCMStub([_mockClient launchRequest:restoreTrigger completion:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained QNAPIClientDictCompletionHandler block;
    [invocation getArgument:&block atIndex:3];
    restoreReply = [block copy];
  });
  __block QNAPIClientDictCompletionHandler refreshReply;
  OCMStub([_mockClient launchRequest:QONRequestTriggerActualizePermissions completion:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained QNAPIClientDictCompletionHandler block;
    [invocation getArgument:&block atIndex:3];
    refreshReply = [block copy];
  });
  if (!restoreFirst) {
    [_manager handlePurchasedTransaction:transaction forProduct:product];
    [self waitForIdentityCallbacks];
  }
  if (newerAccess) {
    [_manager actualizeEntitlements:^(NSDictionary *entitlements, NSError *error) {
      XCTAssertNil(error);
      XCTAssertEqual(entitlements.count, 0u);
    }];
    XCTAssertNotNil(refreshReply);
    if (refreshReply) {
      refreshReply(@{@"success": @YES, @"data": @{
        @"uid": @"installation_uid", @"timestamp": @1, @"permissions": @[]
      }}, nil);
      refreshReply = nil;
    }
  }
  __block BOOL restoreCompleted = NO;
  XCTestExpectation *restored = [[XCTestExpectation alloc] initWithDescription:@"Restore returns confirmed current access"];
  QNRestoreCompletionHandler completion = ^(NSDictionary *entitlements, NSError *error) {
    if (changesIdentity) {
      XCTAssertEqual(error.code, NSURLErrorCancelled);
      XCTAssertEqual(entitlements.count, 0u);
    } else {
      XCTAssertNil(error);
      XCTAssertTrue([entitlements[@"confirmed"] isActive]);
    }
    restoreCompleted = YES;
    [restored fulfill];
  };
  if (restoreTrigger == QONRequestTriggerRestore) {
    [_manager restoreReceipt:completion];
  } else {
    [_manager restoreTransactions:completion];
    [self waitForIdentityCallbacks];
    [_manager handleRestoreCompletedTransactionsFinished];
  }
  [self waitForIdentityCallbacks];
  if (restoreFirst) {
    XCTAssertNotNil(restoreReply);
    [_manager handlePurchasedTransaction:transaction forProduct:product];
    [self waitForIdentityCallbacks];
  }
  XCTAssertNotNil(purchaseReply);
  XCTAssertNotNil(restoreReply);
  if (purchaseReply && restoreReply) {
    NSMutableDictionary *purchaseData = [@{@"uid": @"installation_uid", @"timestamp": @1} mutableCopy];
    if (includesPermissions) {
      purchaseData[@"permissions"] = @[@{@"id": @"purchased", @"active": @YES}];
    }
    purchaseReply(@{@"success": @YES, @"data": purchaseData}, nil);
    [self waitForIdentityCallbacks];
    restoreReply(@{@"success": @YES, @"data": @{
      @"uid": @"installation_uid", @"timestamp": @2, @"permissions": @[]
    }}, nil);
  }
  [self waitForIdentityCallbacks];
  if (includesPermissions && !newerAccess) {
    OCMVerify(times(1), [store finishTransaction:transaction]);
    XCTAssertTrue(_manager.launchResult.entitlements[@"purchased"].isActive);
  } else {
    OCMVerify(never(), [store finishTransaction:transaction]);
    XCTAssertFalse(_manager.launchResult.entitlements[@"purchased"].isActive);
  }
  XCTAssertFalse(restoreCompleted);
  if (changesIdentity) {
    OCMStub([_mockUserInfoService storeIdentity:@"replacement_uid"]).andDo(^(NSInvocation *invocation) {
      activeUID = @"replacement_uid";
    });
    OCMStub(([_mockIdentityManager identify:@"replacement"
                               completion:[OCMArg invokeBlockWithArgs:@"replacement_uid", [NSNull null], nil]]));
    NSDictionary *replacement = @{@"success": @YES, @"data": @{
      @"uid": @"replacement_uid", @"timestamp": @4, @"permissions": @[@{@"id": @"replacement-only", @"active": @YES}]
    }};
    OCMExpect(([_mockClient launchRequest:QONRequestTriggerIdentify
                            completion:[OCMArg invokeBlockWithArgs:replacement, [NSNull null], nil]]));
    [_manager identify:@"replacement" completion:nil];
  }
  XCTAssertNotNil(refreshReply);
  if (refreshReply) {
    refreshReply(@{@"success": @YES, @"data": @{
      @"uid": @"installation_uid", @"timestamp": @3, @"permissions": @[@{@"id": @"confirmed", @"active": @YES}]
    }}, nil);
  }
  XCTAssertEqual([XCTWaiter waitForExpectations:@[restored] timeout:1], XCTWaiterResultCompleted);
  [self waitForIdentityCallbacks];
  OCMVerify([store finishTransaction:transaction]);
  OCMVerifyAll(_mockClient);
  [store stopMocking];
}

- (void)assertLaterNativeRestoreWinsWhenReceiptRepliesFirst:(BOOL)receiptRepliesFirst {
  id store = OCMClassMock([QNStoreKitService class]);
  [_manager setValue:store forKey:@"storeKitService"];
  [_manager setApiClient:_mockClient];
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"installation_uid");
  OCMStub(([store receipt:[OCMArg invokeBlockWithArgs:@"synthetic-receipt", nil]]));
  __block QNAPIClientDictCompletionHandler receiptReply;
  OCMStub([_mockClient launchRequest:QONRequestTriggerRestore completion:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained QNAPIClientDictCompletionHandler block;
    [invocation getArgument:&block atIndex:3];
    receiptReply = [block copy];
  });
  NSDictionary *native = @{@"success": @YES, @"data": @{
    @"uid": @"installation_uid", @"timestamp": @2, @"permissions": @[@{@"id": @"native", @"active": @YES}]
  }};
  __block QNAPIClientDictCompletionHandler nativeReply;
  OCMStub([_mockClient launchRequest:QONRequestTriggerSyncHistoricalData completion:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained QNAPIClientDictCompletionHandler block;
    [invocation getArgument:&block atIndex:3];
    nativeReply = [block copy];
  });

  __block NSUInteger receiptCallbacks = 0;
  __block NSUInteger nativeCallbacks = 0;
  [_manager restoreReceipt:^(NSDictionary *entitlements, NSError *error) {
    if (receiptRepliesFirst) {
      XCTAssertNil(error);
      XCTAssertNotNil(entitlements[@"earlier"]);
    } else {
      XCTAssertEqual(error.code, NSURLErrorCancelled);
    }
    receiptCallbacks++;
  }];
  [self waitForIdentityCallbacks];
  [_manager restoreTransactions:^(NSDictionary *entitlements, NSError *error) {
    XCTAssertNil(error);
    XCTAssertNotNil(entitlements[@"native"]);
    nativeCallbacks++;
  }];
  [self waitForIdentityCallbacks];
  [_manager handleRestoreCompletedTransactionsFinished];
  [self waitForIdentityCallbacks];
  XCTAssertNotNil(receiptReply);
  XCTAssertNotNil(nativeReply);
  NSDictionary *receiptResult = @{@"success": @YES, @"data": @{
    @"uid": @"installation_uid", @"timestamp": @1, @"permissions": @[@{@"id": @"earlier", @"active": @YES}]
  }};
  if (receiptReply && nativeReply) {
    if (receiptRepliesFirst) {
      receiptReply(receiptResult, nil);
      [self waitForIdentityCallbacks];
      nativeReply(native, nil);
    } else {
      nativeReply(native, nil);
      [self waitForIdentityCallbacks];
      receiptReply(receiptResult, nil);
    }
  }
  [self waitForIdentityCallbacks];
  XCTAssertEqual(nativeCallbacks, 1u);
  XCTAssertEqual(receiptCallbacks, 1u);
  XCTAssertNotNil(_manager.launchResult.entitlements[@"native"]);
  XCTAssertNil(_manager.launchResult.entitlements[@"earlier"]);
  [store stopMocking];
}

- (void)testNewOfflinePurchaseIsStoredInAnEmptyTransactionRetryQueue {
  QNAPIClient *client = [QNAPIClient new];
  client.localStorage = _mockLocalStorage;
  NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:@"https://example.test/v1/user/purchase"]];
  request.HTTPBody = [NSJSONSerialization dataWithJSONObject:@{
    @"q_uid": @"original_uid", @"purchase": @{@"transaction_id": @"transaction"}
  } options:0 error:nil];
  OCMReject([_mockLocalStorage storeObject:OCMOCK_ANY forKey:kStoredRequestsKey]);
  __block NSData *storedRequests;
  OCMExpect([_mockLocalStorage storeObject:OCMOCK_ANY forKey:kKeyQUserDefaultsStoredPurchasesRequests])
    .andDo(^(NSInvocation *invocation) {
      __unsafe_unretained NSData *value;
      [invocation getArgument:&value atIndex:2];
      storedRequests = value;
    });

  [client storeRequestIfNeeded:request];

  NSDictionary *stored = [QNKeyedArchiver unarchiveObjectWithData:storedRequests];
  XCTAssertEqual(stored.count, 1u);
  NSURLRequest *pending = stored[@"transaction"];
  XCTAssertEqualObjects(pending.HTTPBody, request.HTTPBody);
  NSDictionary *payload = [NSJSONSerialization JSONObjectWithData:pending.HTTPBody ?: [NSData data] options:0 error:nil];
  XCTAssertEqualObjects(payload[@"q_uid"], @"original_uid");
  OCMVerifyAll(_mockLocalStorage);
}

- (void)testOfflineNativePurchaseUsesOnlyTheTransactionRetryQueue {
  QNAPIClient *client = [QNAPIClient new];
  client.localStorage = _mockLocalStorage;
  NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:@"https://example.test/v1/user/purchase"]];
  request.HTTPBody = [NSJSONSerialization dataWithJSONObject:@{
    @"q_uid": @"original_uid", @"purchase": @{@"transaction_id": @"transaction"}
  } options:0 error:nil];
  __block NSData *storedRequests;
  __block NSData *legacy = [QNKeyedArchiver archivedDataWithObject:@[request]];
  OCMStub([_mockLocalStorage loadObjectForKey:kStoredRequestsKey]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSData *value = legacy;
    [invocation setReturnValue:&value];
  });
  OCMReject([_mockLocalStorage storeObject:[OCMArg isNotNil] forKey:kStoredRequestsKey]);
  OCMStub([_mockLocalStorage storeObject:nil forKey:kStoredRequestsKey]).andDo(^(NSInvocation *invocation) {
    legacy = nil;
  });
  OCMStub([_mockLocalStorage loadObjectForKey:kKeyQUserDefaultsStoredPurchasesRequests]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSData *value = storedRequests;
    [invocation setReturnValue:&value];
  });
  OCMStub([_mockLocalStorage storeObject:OCMOCK_ANY forKey:kKeyQUserDefaultsStoredPurchasesRequests]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSData *value;
    [invocation getArgument:&value atIndex:2];
    storedRequests = value;
  });
  XCTAssertEqualObjects([client storedPurchaseOwnerForTransactionId:@"transaction"], @"original_uid");
  NSMutableURLRequest *foreign = [request mutableCopy];
  foreign.HTTPBody = [NSJSONSerialization dataWithJSONObject:@{
    @"q_uid": @"different_uid", @"purchase": @{@"transaction_id": @"transaction"}
  } options:0 error:nil];
  [client storeRequestIfNeeded:foreign];
  XCTAssertNil(storedRequests);
  storedRequests = [QNKeyedArchiver archivedDataWithObject:@{@"transaction": foreign}];
  XCTAssertEqualObjects([client storedPurchaseOwnerForTransactionId:@"transaction"], @"original_uid");

  id transport = OCMPartialMock(client);
  __block NSUInteger requests = 0;
  NSError *offline = [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorNotConnectedToInternet userInfo:nil];
  OCMStub([transport dataTaskWithRequest:OCMOCK_ANY completion:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    requests++;
    __unsafe_unretained NSURLRequest *sent;
    [invocation getArgument:&sent atIndex:2];
    NSDictionary *wireBody = [NSJSONSerialization JSONObjectWithData:sent.HTTPBody options:0 error:nil];
    XCTAssertEqualObjects(wireBody[@"q_uid"], @"original_uid");
    XCTAssertEqualObjects(wireBody[@"purchase"][@"transaction_id"], @"transaction");
    __unsafe_unretained QNAPIClientCommonCompletionHandler completion;
    [invocation getArgument:&completion atIndex:3];
    XCTAssertNotNil(completion);
    if (completion) {
      completion(nil, offline);
    }
  });
  [client processStoredRequests];
  XCTAssertEqual(requests, 1u);
  XCTAssertNil(legacy);
  XCTAssertEqualObjects([client storedPurchaseOwnerForTransactionId:@"transaction"], @"original_uid");
  [client storeRequestForRetry:foreign transactionId:@"transaction"];
  XCTAssertEqualObjects([QNKeyedArchiver unarchiveObjectWithData:storedRequests][@"transaction"], request);
  [transport stopMocking];
}

- (void)testPurchaseReceiptFromBeforeLogoutCannotSubmitUnderTheNewAccount {
  id store = OCMClassMock([QNStoreKitService class]);
  [_manager setValue:store forKey:@"storeKitService"];
  [_manager setValue:@(QONLaunchModeSubscriptionManagement) forKey:@"launchMode"];
  [_manager setApiClient:_mockClient];
  __block NSString *activeUID = @"installation_uid";
  OCMStub([_mockUserInfoService obtainUserID]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSString *value = activeUID;
    [invocation setReturnValue:&value];
  });
  SKPaymentTransaction *transaction = OCMClassMock([SKPaymentTransaction class]);
  OCMStub([transaction transactionState]).andReturn(SKPaymentTransactionStatePurchased);
  SKProduct *product = OCMClassMock([SKProduct class]);
  OCMStub([product productIdentifier]).andReturn(@"example");
  __block QNStoreKitServiceReceiptFetchWithReceiptCompletionHandler receipt;
  OCMStub([store receipt:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained QNStoreKitServiceReceiptFetchWithReceiptCompletionHandler block;
    [invocation getArgument:&block atIndex:2];
    receipt = [block copy];
  });
  NSDictionary *accepted = @{@"success": @YES, @"data": @{
    @"uid": @"installation_uid", @"timestamp": @1, @"permissions": @[]
  }};
  OCMExpect(([_mockClient purchaseRequestWith:product transaction:transaction receipt:@"synthetic-receipt"
                         purchaseOptions:OCMOCK_ANY userID:@"installation_uid" requestTrigger:QONRequestTriggerPurchase
                             completion:[OCMArg invokeBlockWithArgs:accepted, [NSNull null], nil]]));
  OCMExpect([store finishTransaction:transaction]);
  __block NSUInteger callbacks = 0;
  NSMutableDictionary *purchasing = [_manager valueForKey:@"purchasingBlocks"];
  purchasing[@"example"] = [^(QONPurchaseResult *result) {
    XCTAssertEqual(result.error.code, NSURLErrorCancelled);
    callbacks++;
  } copy];

  [_manager handlePurchasedTransaction:transaction forProduct:product];
  XCTAssertNotNil(receipt);
  [self logoutWithPendingIdentity];
  activeUID = @"replacement_uid";
  if (receipt) {
    receipt(@"synthetic-receipt");
  }
  [self waitForIdentityCallbacks];
  [self waitForIdentityCallbacks];
  XCTAssertEqual(callbacks, 1u);
  OCMVerifyAll(_mockClient);
  OCMVerifyAll(store);
  [store stopMocking];
}

- (void)testPurchaseResponseWithAnotherUidRemainsAvailableForRetry {
  [self assertUnconfirmedPurchaseRemainsAvailableForRetry:@{@"success": @YES, @"data": @{
    @"uid": @"another_uid", @"timestamp": @1, @"permissions": @[]
  }} requestError:nil];
}

- (void)testSuccessEnvelopeWithoutPurchaseDataRemainsAvailableForRetry {
  [self assertUnconfirmedPurchaseRemainsAvailableForRetry:@{@"success": @YES} requestError:nil];
}

- (void)testLocallyRateLimitedStoreKit1RequestRetainsTheNewestSameOwnerReceipt {
  [self assertLocallyRateLimitedRequestRetainsNewestReceiptForStoreKit2:NO];
}

- (void)testLocallyRateLimitedStoreKit2RequestRetainsTheNewestSameOwnerReceipt {
  [self assertLocallyRateLimitedRequestRetainsNewestReceiptForStoreKit2:YES];
}

- (void)assertLocallyRateLimitedRequestRetainsNewestReceiptForStoreKit2:(BOOL)storeKit2 {
  QNAPIClient *client = [QNAPIClient new];
  client.localStorage = _mockLocalStorage;
  [client setBaseURL:@"https://example.test/"];
  [client setUserID:@"original_uid"];
  NSMutableURLRequest *original = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:@"https://example.test/v1/user/purchase"]];
  original.HTTPBody = [NSJSONSerialization dataWithJSONObject:@{
    @"q_uid": @"original_uid", @"receipt": @"original-receipt", @"purchase": @{@"transaction_id": @"transaction"}
  } options:0 error:nil];
  __block NSData *archived = [QNKeyedArchiver archivedDataWithObject:@{@"transaction": [original copy]}];
  OCMStub([_mockLocalStorage loadObjectForKey:kKeyQUserDefaultsStoredPurchasesRequests]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSData *value = archived;
    [invocation setReturnValue:&value];
  });
  OCMStub([_mockLocalStorage storeObject:OCMOCK_ANY forKey:kKeyQUserDefaultsStoredPurchasesRequests]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSData *value;
    [invocation getArgument:&value atIndex:2];
    archived = value;
  });
  __block NSData *alternates;
  OCMStub([_mockLocalStorage loadObjectForKey:kStoredRequestsKey]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSData *value = alternates;
    [invocation setReturnValue:&value];
  });
  OCMStub([_mockLocalStorage storeObject:OCMOCK_ANY forKey:kStoredRequestsKey]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSData *value;
    [invocation getArgument:&value atIndex:2];
    alternates = value;
  });
  NSError *rateLimit = [QONErrors errorWithQONErrorCode:QONErrorCodeApiRateLimitExceeded];
  id limiter = OCMClassMock([QONRateLimiter class]);
  OCMExpect(([limiter validateRateLimit:QONRateLimitedRequestTypePurchase params:OCMOCK_ANY
                           completion:[OCMArg invokeBlockWithArgs:rateLimit, nil]]));
  [client setValue:limiter forKey:@"rateLimiter"];
  id transport = OCMPartialMock(client);
  OCMReject([transport processDictRequest:OCMOCK_ANY completion:OCMOCK_ANY]);
  __block dispatch_block_t scheduledReplay;
  OCMExpect([transport scheduleStoredPurchaseRetry:OCMOCK_ANY afterDelay:1]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained dispatch_block_t retry;
    [invocation getArgument:&retry atIndex:2];
    scheduledReplay = [retry copy];
  });
  __block NSUInteger callbacks = 0;
  QNAPIClientDictCompletionHandler completion = ^(NSDictionary *response, NSError *error) {
    XCTAssertNil(response);
    XCTAssertEqualObjects(error, rateLimit);
    callbacks++;
  };
  if (storeKit2) {
    QONStoreKit2PurchaseModel *model = [QONStoreKit2PurchaseModel new];
    model.transactionId = @"transaction";
    model.productId = @"example";
    [client handlePurchase:model receipt:@"later-receipt" userID:@"original_uid"
            requestTrigger:QONRequestTriggerHandleStoreKit2Transactions completion:completion];
  } else {
    [client purchaseRequestWith:@{@"purchase": @{@"transaction_id": @"transaction"}, @"receipt": @"later-receipt"}
                 requestTrigger:QONRequestTriggerPurchase completion:completion];
  }
  XCTAssertEqual(callbacks, 1u);
  XCTAssertEqualObjects([client storedPurchaseOwnerForTransactionId:@"transaction"], @"original_uid");
  NSURLRequest *latest = [QNKeyedArchiver unarchiveObjectWithData:archived][@"transaction"];
  NSDictionary *payload = [NSJSONSerialization JSONObjectWithData:latest.HTTPBody ?: [NSData data] options:0 error:nil];
  XCTAssertEqualObjects(payload[@"receipt"], @"later-receipt");
  NSArray<NSURLRequest *> *older = [QNKeyedArchiver unarchiveObjectWithData:alternates];
  XCTAssertEqual(older.count, 1u);
  XCTAssertEqualObjects(older.firstObject.HTTPBody, original.HTTPBody);
  XCTAssertNotNil(scheduledReplay);
  NSDictionary *accepted = @{@"success": @YES, @"data": @{@"uid": @"original_uid"}};
  OCMExpect(([transport dataTaskWithRequest:[OCMArg checkWithBlock:^BOOL(NSURLRequest *request) {
    return [request.HTTPBody isEqualToData:latest.HTTPBody];
  }] completion:[OCMArg invokeBlockWithArgs:accepted, [NSNull null], nil]]));
  if (scheduledReplay) {
    scheduledReplay();
  }
  XCTAssertEqual(callbacks, 1u);
  XCTAssertNil([client storedPurchaseOwnerForTransactionId:@"transaction"]);
  XCTAssertNil(alternates);
  OCMVerifyAll(limiter);
  OCMVerifyAll(transport);
  OCMVerifyAll(_mockLocalStorage);
  [transport stopMocking];
  [limiter stopMocking];
}

- (void)testLocallyRateLimitedRedeliveryKeepsTheOriginalPurchaseRetry {
  NSError *rateLimit = [QONErrors errorWithQONErrorCode:QONErrorCodeApiRateLimitExceeded];
  OCMStub([_mockClient storedPurchaseOwnerForTransactionId:@"transaction"]).andReturn(@"installation_uid");
  [self assertUnconfirmedPurchaseRemainsAvailableForRetry:nil requestError:rateLimit];
}

- (void)assertUnconfirmedPurchaseRemainsAvailableForRetry:(NSDictionary *)payload requestError:(NSError *)requestError {
  id store = OCMClassMock([QNStoreKitService class]);
  [_manager setValue:store forKey:@"storeKitService"];
  [_manager setValue:@(QONLaunchModeSubscriptionManagement) forKey:@"launchMode"];
  [_manager setApiClient:_mockClient];
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"installation_uid");
  OCMStub(([store receipt:[OCMArg invokeBlockWithArgs:@"synthetic-receipt", nil]]));
  SKPaymentTransaction *transaction = OCMClassMock([SKPaymentTransaction class]);
  OCMStub([transaction transactionState]).andReturn(SKPaymentTransactionStatePurchased);
  OCMStub([transaction transactionIdentifier]).andReturn(@"transaction");
  SKProduct *product = OCMClassMock([SKProduct class]);
  OCMStub([product productIdentifier]).andReturn(@"example");
  NSURLRequest *request = [NSURLRequest requestWithURL:[NSURL URLWithString:@"https://example.test"]];
  __block QNAPIClientDictCompletionHandler purchaseReply;
  OCMStub([_mockClient purchaseRequestWith:product transaction:transaction receipt:@"synthetic-receipt"
                           purchaseOptions:OCMOCK_ANY userID:OCMOCK_ANY requestTrigger:QONRequestTriggerPurchase completion:OCMOCK_ANY])
    .andDo(^(NSInvocation *invocation) {
      __unsafe_unretained QNAPIClientDictCompletionHandler block;
      [invocation getArgument:&block atIndex:8];
      purchaseReply = [block copy];
      __unsafe_unretained NSURLRequest *returnValue = request;
      [invocation setReturnValue:&returnValue];
    });
  OCMReject([store finishTransaction:transaction]);
  OCMReject([_mockClient removeStoredPurchaseRequest:OCMOCK_ANY transactionId:@"transaction"]);
  OCMExpect([_mockClient keepPurchaseRequestIfNotStored:request transactionID:@"transaction"]);
  __block NSUInteger callbacks = 0;
  NSMutableDictionary *purchasing = [_manager valueForKey:@"purchasingBlocks"];
  purchasing[@"example"] = [^(QONPurchaseResult *result) {
    XCTAssertEqual(result.error.code, requestError ? requestError.code : QONErrorCodeResponseParsingFailed);
    callbacks++;
  } copy];

  [_manager handlePurchasedTransaction:transaction forProduct:product];
  [self waitForIdentityCallbacks];
  XCTAssertNotNil(purchaseReply);
  if (purchaseReply) {
    purchaseReply(payload, requestError);
  }
  [self waitForIdentityCallbacks];
  XCTAssertEqual(callbacks, 1u);
  OCMVerifyAll(_mockClient);
  OCMVerifyAll(store);
  [store stopMocking];
}

- (void)testProductRetryWaitsForAnActiveIdentityRefresh {
  id store = OCMClassMock([QNStoreKitService class]);
  [_manager setValue:store forKey:@"storeKitService"];
  [_manager setApiClient:_mockClient];
  _manager.launchingFinished = YES;
  OCMStub([store getLoadedProducts]).andReturn(@[@"loaded"]);
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"installation_uid");
  OCMStub([_mockUserInfoService obtainCustomIdentityUserID]).andReturn(@"login");
  OCMStub(([_mockIdentityManager identify:@"login"
                               completion:[OCMArg invokeBlockWithArgs:@"installation_uid", [NSNull null], nil]]));
  __block QNAPIClientDictCompletionHandler refreshReply;
  OCMStub([_mockClient launchRequest:QONRequestTriggerIdentify completion:OCMOCK_ANY])
    .andDo(^(NSInvocation *invocation) {
      __unsafe_unretained QNAPIClientDictCompletionHandler block;
      [invocation getArgument:&block atIndex:3];
      refreshReply = [block copy];
    });
  OCMReject([_mockClient launchRequest:QONRequestTriggerProducts completion:OCMOCK_ANY]);
  [_manager identify:@"login" completion:nil];
  [self waitForIdentityCallbacks];
  _manager.launchError = [NSError errorWithDomain:@"test" code:42 userInfo:nil];
  __block NSUInteger callbacks = 0;
  [_manager products:^(NSDictionary *products, NSError *error) {
    XCTAssertNil(error);
    callbacks++;
  }];
  [_manager handleProducts:@[]];
  XCTAssertEqual(callbacks, 0u);
  XCTAssertNotNil(refreshReply);
  if (refreshReply) {
    refreshReply(@{@"success": @YES, @"data": @{@"uid": @"installation_uid", @"timestamp": @1, @"permissions": @[]}}, nil);
  }
  [self waitForIdentityCallbacks];
  [self waitForIdentityCallbacks];
  XCTAssertEqual(callbacks, 1u);
  OCMVerifyAll(_mockClient);
  [store stopMocking];
}

- (void)testPurchaseRequestedDuringIdentifyEnqueuesForTheNewAccount {
  [self assertPurchaseRequestedDuringIdentifyUsesProductIdentifier:NO replacementIdentify:NO];
}

- (void)testPurchaseByIdentifierWaitsForTheIdentifiedAccountsProduct {
  [self assertPurchaseRequestedDuringIdentifyUsesProductIdentifier:YES replacementIdentify:NO];
}

- (void)testPurchaseWaitingForIdentifyDoesNotMoveToALaterIdentity {
  [self assertPurchaseRequestedDuringIdentifyUsesProductIdentifier:YES replacementIdentify:YES];
}

- (void)testTrialEligibilityReceivesTheIdentifyErrorBeforeCatalogLookup {
  _manager.launchingFinished = YES;
  [_manager setApiClient:_mockClient];
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"installation_uid");
  NSError *identityError = [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorNotConnectedToInternet userInfo:nil];
  OCMStub(([_mockIdentityManager identify:@"login"
                               completion:[OCMArg invokeBlockWithArgs:[NSNull null], identityError, nil]]));
  OCMReject([_mockClient checkTrialIntroEligibilityParamsForProducts:OCMOCK_ANY completion:OCMOCK_ANY]);
  [_manager identify:@"login" completion:nil];
  XCTestExpectation *completed = [self expectationWithDescription:@"The identify error reaches the eligibility caller"];
  [_manager checkTrialIntroEligibilityForProductIds:@[@"example"] completion:^(NSDictionary *result, NSError *error) {
    XCTAssertEqual(result.count, 0u);
    XCTAssertEqualObjects(error, identityError);
    [completed fulfill];
  }];
  [self waitForExpectationsWithTimeout:1 handler:nil];
  OCMVerifyAll(_mockClient);
}

- (void)testTrialEligibilityReplyIsCancelledAfterTheAccountChanges {
  _manager.launchingFinished = YES;
  [_manager setApiClient:_mockClient];
  id store = OCMClassMock([QNStoreKitService class]);
  [_manager setValue:store forKey:@"storeKitService"];
  SKProduct *loaded = OCMClassMock([SKProduct class]);
  OCMStub([store productAt:@"sku"]).andReturn(loaded);
  QONProduct *product = [QONProduct new];
  product.qonversionID = @"example";
  product.storeID = @"sku";
  _manager.launchResult = [QONLaunchResult new];
  _manager.launchResult.products = @{@"example": product};
  __block QNAPIClientDictCompletionHandler eligibilityReply;
  XCTestExpectation *submitted = [[XCTestExpectation alloc] initWithDescription:@"The eligibility request starts"];
  OCMStub([_mockClient checkTrialIntroEligibilityParamsForProducts:@[product] completion:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained QNAPIClientDictCompletionHandler reply;
    [invocation getArgument:&reply atIndex:3];
    eligibilityReply = [reply copy];
    [submitted fulfill];
  });
  XCTestExpectation *completed = [self expectationWithDescription:@"The previous account's eligibility is cancelled"];
  [_manager checkTrialIntroEligibilityForProductIds:@[@"example"] completion:^(NSDictionary *result, NSError *error) {
    XCTAssertEqual(result.count, 0u);
    XCTAssertEqual(error.code, NSURLErrorCancelled);
    [completed fulfill];
  }];
  XCTAssertEqual([XCTWaiter waitForExpectations:@[submitted] timeout:1], XCTWaiterResultCompleted);
  [self logoutWithPendingIdentity];
  XCTAssertNotNil(eligibilityReply);
  if (eligibilityReply) {
    eligibilityReply(@{@"success": @YES, @"data": @{}}, nil);
  }
  [self waitForExpectationsWithTimeout:1 handler:nil];
  [store stopMocking];
}

- (void)assertPurchaseRequestedDuringIdentifyUsesProductIdentifier:(BOOL)byIdentifier replacementIdentify:(BOOL)replacementIdentify {
  _manager.launchingFinished = YES;
  [_manager setApiClient:_mockClient];
  __block NSString *activeUID = @"previous_uid";
  OCMStub([_mockUserInfoService obtainUserID]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSString *value = activeUID;
    [invocation setReturnValue:&value];
  });
  OCMStub([_mockUserInfoService storeIdentity:@"linked_uid"]).andDo(^(NSInvocation *invocation) {
    activeUID = @"linked_uid";
  });
  OCMStub(([_mockIdentityManager identify:@"login"
                               completion:[OCMArg invokeBlockWithArgs:@"linked_uid", [NSNull null], nil]]));
  __block QNAPIClientDictCompletionHandler identifyReply;
  OCMStub([_mockClient launchRequest:QONRequestTriggerIdentify completion:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained QNAPIClientDictCompletionHandler reply;
    [invocation getArgument:&reply atIndex:3];
    identifyReply = [reply copy];
  });
  id store = OCMClassMock([QNStoreKitService class]);
  [_manager setValue:store forKey:@"storeKitService"];
  SKProduct *loaded = OCMClassMock([SKProduct class]);
  OCMStub([store productAt:@"example"]).andReturn(loaded);
  QONProduct *product = [QONProduct new];
  product.qonversionID = @"only-on-new-account";
  product.storeID = @"previous-sku";
  __block NSUInteger enqueued = 0;
  OCMStub([store purchase:@"example" options:nil identityId:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSString *username;
    [invocation getArgument:&username atIndex:4];
    NSString *key = [username stringByAppendingString:@":example"];
    NSDictionary *owners = [self.manager valueForKey:@"paymentOwners"];
    XCTAssertEqualObjects(owners[key][@"uid"], @"linked_uid");
    __unsafe_unretained SKProduct *value = loaded;
    [invocation setReturnValue:&value];
    enqueued++;
  });
  [_manager identify:@"login" completion:nil];
  XCTestExpectation *stalePurchase = [[XCTestExpectation alloc] initWithDescription:@"The purchase stays with its original identity request"];
  if (byIdentifier) {
    [_manager purchase:@"only-on-new-account" purchaseOptions:nil
              completion:^(NSDictionary *entitlements, NSError *error, BOOL cancelled) {
      if (replacementIdentify) {
        XCTAssertEqual(error.code, NSURLErrorCancelled);
        [stalePurchase fulfill];
      } else {
        XCTFail(@"The identifier must not be resolved before identify finishes: %@", error);
      }
    }];
  } else {
    [_manager purchaseWithResult:product options:nil completion:^(QONPurchaseResult *result) {}];
  }
  if (replacementIdentify) {
    OCMExpect([_mockIdentityManager identify:@"replacement" completion:OCMOCK_ANY]);
    [_manager identify:@"replacement" completion:nil];
  }
  [self waitForIdentityCallbacks];
  XCTAssertEqual(enqueued, 0u);
  XCTAssertNotNil(identifyReply);
  if (identifyReply) {
    identifyReply(@{@"success": @YES, @"data": @{
      @"uid": @"linked_uid", @"timestamp": @2, @"permissions": @[],
      @"products": @[@{@"id": @"only-on-new-account", @"store_id": @"example"}]
    }}, nil);
  }
  [self waitForIdentityCallbacks];
  if (replacementIdentify) {
    XCTAssertEqual([XCTWaiter waitForExpectations:@[stalePurchase] timeout:1], XCTWaiterResultCompleted);
    OCMVerifyAll(_mockIdentityManager);
  }
  XCTAssertEqual(enqueued, replacementIdentify ? 0u : 1u);
  [store stopMocking];
}

- (void)testCheckoutUsesTheRecoveredProductsStoreIdentifier {
  _manager.launchingFinished = YES;
  [_manager setApiClient:_mockClient];
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"installation_uid");
  _manager.launchResult = [QNMapper fillLaunchResult:@{
    @"uid": @"installation_uid", @"products": @[@{@"id": @"premium", @"store_id": @"old-sku"}]
  }];
  NSError *offline = [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorNotConnectedToInternet userInfo:nil];
  [_manager setValue:offline forKey:@"launchError"];
  id store = OCMClassMock([QNStoreKitService class]);
  [_manager setValue:store forKey:@"storeKitService"];
  SKProduct *oldProduct = OCMClassMock([SKProduct class]);
  OCMStub([oldProduct productIdentifier]).andReturn(@"old-sku");
  SKProduct *newProduct = OCMClassMock([SKProduct class]);
  OCMStub([newProduct productIdentifier]).andReturn(@"new-sku");
  OCMStub([store productAt:@"old-sku"]).andReturn(oldProduct);
  OCMStub([store productAt:@"new-sku"]).andReturn(newProduct);
  OCMReject([store purchase:@"old-sku" options:nil identityId:OCMOCK_ANY]);
  NSDictionary *recovered = @{@"success": @YES, @"data": @{
    @"uid": @"installation_uid", @"timestamp": @1, @"permissions": @[],
    @"products": @[@{@"id": @"premium", @"store_id": @"new-sku"}]
  }};
  OCMExpect(([_mockClient launchRequest:QONRequestTriggerPurchase
                          completion:[OCMArg invokeBlockWithArgs:recovered, [NSNull null], nil]]));
  XCTestExpectation *enqueued = [[XCTestExpectation alloc] initWithDescription:@"Checkout uses the current StoreKit SKU"];
  OCMExpect([store purchase:@"new-sku" options:nil identityId:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained SKProduct *value = newProduct;
    [invocation setReturnValue:&value];
    [enqueued fulfill];
  });
  [_manager purchaseWithResult:_manager.launchResult.products[@"premium"] options:nil completion:^(QONPurchaseResult *result) {}];
  XCTAssertEqual([XCTWaiter waitForExpectations:@[enqueued] timeout:1], XCTWaiterResultCompleted);
  OCMVerifyAll(_mockClient);
  OCMVerifyAll(store);
  [store stopMocking];
}

- (void)testLogoutWithoutOfferingsLoadsTheAnonymousCatalog {
  _manager.launchingFinished = YES;
  [_manager setApiClient:_mockClient];
  __block NSString *activeUID = @"linked_uid";
  OCMStub([_mockUserInfoService obtainCustomIdentityUserID]).andReturn(@"login");
  OCMStub([_mockUserInfoService obtainUserID]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSString *value = activeUID;
    [invocation setReturnValue:&value];
  });
  OCMStub([_mockIdentityManager logoutIfNeeded]).andDo(^(NSInvocation *invocation) {
    activeUID = @"installation_uid";
    BOOL changed = YES;
    [invocation setReturnValue:&changed];
  });
  _manager.launchResult = [QNMapper fillLaunchResult:@{
    @"uid": @"linked_uid",
    @"products": @[@{@"id": @"premium"}],
    @"offerings": @[@{@"id": @"linked-offering", @"tag": @1, @"products": @[]}]
  }];
  NSDictionary *anonymous = @{@"success": @YES, @"data": @{
    @"uid": @"installation_uid", @"timestamp": @1, @"permissions": @[]
  }};
  NSDictionary *catalog = @{@"success": @YES, @"data": @{
    @"uid": @"installation_uid",
    @"offerings": @[@{@"id": @"anonymous-offering", @"tag": @1, @"products": @[]}]
  }};
  OCMExpect(([_mockClient launchRequest:QONRequestTriggerLogout
                          completion:[OCMArg invokeBlockWithArgs:anonymous, [NSNull null], nil]]));
  OCMExpect(([_mockClient launchRequest:QONRequestTriggerProducts
                          completion:[OCMArg invokeBlockWithArgs:catalog, [NSNull null], nil]]));
  [_manager logout];
  [self waitForIdentityCallbacks];
  XCTestExpectation *completed = [[XCTestExpectation alloc] initWithDescription:@"Logout loads the current catalog"];
  [_manager offerings:^(QONOfferings *offerings, NSError *error) {
    XCTAssertNil(error);
    XCTAssertEqualObjects(offerings.main.identifier, @"anonymous-offering");
    [completed fulfill];
  }];
  XCTAssertEqual([XCTWaiter waitForExpectations:@[completed] timeout:1], XCTWaiterResultCompleted);
  OCMVerifyAll(_mockClient);
}

- (void)testCatalogRequestsMadeDuringIdentifyUseTheNewAccountsOfferings {
  [self assertIdentifyLoadsTheNewAccountsOfferingsWithSeparateCatalog:NO superseded:NO];
}

- (void)testMissingOfferingsAfterIdentifyLoadWhenProductsAreAlreadyAvailable {
  [self assertIdentifyLoadsTheNewAccountsOfferingsWithSeparateCatalog:YES superseded:NO];
}

- (void)testSupersededOfferingsRetryStillCompletesItsWaiters {
  [self assertIdentifyLoadsTheNewAccountsOfferingsWithSeparateCatalog:YES superseded:YES];
}

- (void)assertIdentifyLoadsTheNewAccountsOfferingsWithSeparateCatalog:(BOOL)separateCatalog superseded:(BOOL)superseded {
  [_manager setApiClient:_mockClient];
  _manager.launchingFinished = YES;
  __block NSString *activeUID = @"installation_uid";
  OCMStub([_mockUserInfoService obtainUserID]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSString *value = activeUID;
    [invocation setReturnValue:&value];
  });
  OCMStub([_mockUserInfoService storeIdentity:@"linked_uid"]).andDo(^(NSInvocation *invocation) {
    activeUID = @"linked_uid";
  });
  OCMStub(([_mockIdentityManager identify:@"login"
                               completion:[OCMArg invokeBlockWithArgs:@"linked_uid", [NSNull null], nil]]));
  __block QNAPIClientDictCompletionHandler identifyReply;
  OCMStub([_mockClient launchRequest:QONRequestTriggerIdentify completion:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained QNAPIClientDictCompletionHandler reply;
    [invocation getArgument:&reply atIndex:3];
    identifyReply = [reply copy];
  });
  XCTestExpectation *catalogRequested = [[XCTestExpectation alloc] initWithDescription:@"Catalog request for missing offerings"];
  __block QNAPIClientDictCompletionHandler catalogReply;
  OCMStub([_mockClient launchRequest:QONRequestTriggerProducts completion:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained QNAPIClientDictCompletionHandler reply;
    [invocation getArgument:&reply atIndex:3];
    catalogReply = [reply copy];
    [catalogRequested fulfill];
  });
  [_manager identify:@"login" completion:nil];
  XCTestExpectation *productsFinished = [[XCTestExpectation alloc] initWithDescription:@"Products returned after identify"];
  XCTestExpectation *offeringsFinished = [[XCTestExpectation alloc] initWithDescription:@"Offerings returned after identify"];
  __block NSUInteger callbacks = 0;
  [_manager products:^(NSDictionary *products, NSError *error) {
    XCTAssertNil(error);
    XCTAssertNotNil(products[@"linked-product"]);
    callbacks++;
    [productsFinished fulfill];
  }];
  [_manager offerings:^(QONOfferings *offerings, NSError *error) {
    if (superseded) {
      XCTAssertNil(offerings);
      XCTAssertEqual(error.code, QONErrorCodeOfferingsNotAvailable);
    } else {
      XCTAssertNil(error);
      XCTAssertEqualObjects(offerings.main.identifier, @"linked-offering");
    }
    callbacks++;
    [offeringsFinished fulfill];
  }];
  [self waitForIdentityCallbacks];
  XCTAssertEqual(callbacks, 0u);
  XCTAssertNotNil(identifyReply);
  NSArray *offerings = @[@{@"id": @"linked-offering", @"tag": @1, @"products": @[]}];
  NSMutableDictionary *identifyData = [@{
    @"uid": @"linked_uid", @"timestamp": @2, @"permissions": @[], @"products": @[@{@"id": @"linked-product"}]
  } mutableCopy];
  if (!separateCatalog) {
    identifyData[@"offerings"] = offerings;
  }
  if (identifyReply) {
    identifyReply(@{@"success": @YES, @"data": identifyData}, nil);
  }
  if (separateCatalog) {
    XCTAssertEqual([XCTWaiter waitForExpectations:@[catalogRequested] timeout:1], XCTWaiterResultCompleted);
    XCTAssertEqual(callbacks, 1u);
    XCTAssertNotNil(catalogReply);
    if (superseded) {
      NSDictionary *freshAccess = @{@"success": @YES, @"data": @{
        @"uid": @"linked_uid", @"timestamp": @3, @"permissions": @[]
      }};
      OCMExpect(([_mockClient launchRequest:QONRequestTriggerActualizePermissions
                              completion:[OCMArg invokeBlockWithArgs:freshAccess, [NSNull null], nil]]));
      XCTestExpectation *refreshed = [[XCTestExpectation alloc] initWithDescription:@"Newer access supersedes the catalog outcome"];
      [_manager launchWithTrigger:QONRequestTriggerActualizePermissions completion:^(QONLaunchResult *result, NSError *error) {
        XCTAssertNil(error);
        [refreshed fulfill];
      }];
      XCTAssertEqual([XCTWaiter waitForExpectations:@[refreshed] timeout:1], XCTWaiterResultCompleted);
      if (catalogReply) {
        catalogReply(nil, [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorNotConnectedToInternet userInfo:nil]);
      }
    } else if (catalogReply) {
      catalogReply(@{@"success": @YES, @"data": @{@"uid": @"linked_uid", @"offerings": offerings}}, nil);
    }
  }
  NSArray<XCTestExpectation *> *catalog = @[productsFinished, offeringsFinished];
  XCTAssertEqual([XCTWaiter waitForExpectations:catalog timeout:1], XCTWaiterResultCompleted);
  XCTAssertEqual(callbacks, 2u);
}

- (void)testProductsRetryCompletionDoesNotDeliverOfferingsWhileQueuedIdentifyRuns {
  id store = OCMClassMock([QNStoreKitService class]);
  OCMStub([store getLoadedProducts]).andReturn(@[@"loaded"]);
  [_manager setValue:store forKey:@"storeKitService"];
  [_manager setApiClient:_mockClient];
  _manager.launchError = [NSError errorWithDomain:@"test" code:42 userInfo:nil];
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"installation_uid");
  __block QNAPIClientDictCompletionHandler productsReply;
  OCMStub([_mockClient launchRequest:QONRequestTriggerProducts completion:OCMOCK_ANY])
    .andDo(^(NSInvocation *invocation) {
      __unsafe_unretained QNAPIClientDictCompletionHandler block;
      [invocation getArgument:&block atIndex:3];
      productsReply = [block copy];
    });
  __block void (^identityReply)(NSString *, NSError *);
  OCMStub([_mockIdentityManager identify:@"login" completion:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained void (^block)(NSString *, NSError *);
    [invocation getArgument:&block atIndex:3];
    identityReply = [block copy];
  });
  __block NSUInteger productCallbacks = 0;
  __block NSUInteger offeringsCallbacks = 0;
  [_manager products:^(NSDictionary *products, NSError *error) { productCallbacks++; }];
  [_manager identify:@"login" completion:nil];
  [_manager offerings:^(QONOfferings *offerings, NSError *error) { offeringsCallbacks++; }];
  XCTAssertNil(identityReply);
  XCTAssertNotNil(productsReply);
  if (productsReply) {
    productsReply(@{@"success": @YES, @"data": @{@"uid": @"installation_uid", @"timestamp": @1, @"permissions": @[]}}, nil);
  }
  [self waitForIdentityCallbacks];
  XCTAssertNotNil(identityReply);
  XCTAssertEqual(productCallbacks, 0u);
  XCTAssertEqual(offeringsCallbacks, 0u);
  if (identityReply) {
    identityReply(nil, [NSError errorWithDomain:@"test-identity" code:42 userInfo:nil]);
  }
  [self waitForIdentityCallbacks];
  [self waitForIdentityCallbacks];
  XCTAssertEqual(productCallbacks, 1u);
  XCTAssertEqual(offeringsCallbacks, 1u);
  [store stopMocking];
}

- (void)testSuccessfulPermissionRefreshCannotPublishAnotherUid {
  [_manager setApiClient:_mockClient];
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"installation_uid");
  NSDictionary *payload = @{@"success": @YES, @"data": @{
    @"uid": @"another_uid", @"timestamp": @1, @"permissions": @[@{@"id": @"another", @"active": @YES}]
  }};
  OCMStub(([_mockClient launchRequest:QONRequestTriggerActualizePermissions
                          completion:[OCMArg invokeBlockWithArgs:payload, [NSNull null], nil]]));
  OCMReject([_mockLocalStorage storeObject:OCMOCK_ANY forKey:kKeyQUserDefaultsPermissions]);
  __block NSUInteger callbacks = 0;
  [_manager launchWithTrigger:QONRequestTriggerActualizePermissions completion:^(QONLaunchResult *result, NSError *error) {
    XCTAssertEqual(error.code, QONErrorCodeResponseParsingFailed);
    XCTAssertNil(result.entitlements[@"another"]);
    callbacks++;
  }];
  XCTAssertEqual(callbacks, 1u);
  OCMVerifyAll(_mockLocalStorage);
}

- (void)testValidPurchaseUpdatesAccessAfterAnUnrelatedCatalogReply {
  id store = OCMClassMock([QNStoreKitService class]);
  [_manager setValue:store forKey:@"storeKitService"];
  [_manager setApiClient:_mockClient];
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"installation_uid");
  OCMStub(([store receipt:[OCMArg invokeBlockWithArgs:@"synthetic-receipt", nil]]));
  SKPaymentTransaction *transaction = OCMClassMock([SKPaymentTransaction class]);
  OCMStub([transaction transactionState]).andReturn(SKPaymentTransactionStatePurchased);
  SKProduct *product = OCMClassMock([SKProduct class]);
  OCMStub([product productIdentifier]).andReturn(@"example");
  __block QNAPIClientDictCompletionHandler purchaseReply;
  OCMStub([_mockClient purchaseRequestWith:product transaction:transaction receipt:@"synthetic-receipt"
                         purchaseOptions:OCMOCK_ANY userID:OCMOCK_ANY requestTrigger:QONRequestTriggerPurchase completion:OCMOCK_ANY])
    .andDo(^(NSInvocation *invocation) {
      __unsafe_unretained QNAPIClientDictCompletionHandler block;
      [invocation getArgument:&block atIndex:8];
      purchaseReply = [block copy];
    });
  NSDictionary *catalog = @{@"success": @YES, @"data": @{
    @"uid": @"installation_uid", @"timestamp": @1, @"permissions": @[]
  }};
  OCMStub(([_mockClient launchRequest:QONRequestTriggerProducts
                         completion:[OCMArg invokeBlockWithArgs:catalog, [NSNull null], nil]]));

  NSMutableDictionary *purchasing = [_manager valueForKey:@"purchasingBlocks"];
  __block NSUInteger callbacks = 0;
  purchasing[@"example"] = [^(QONPurchaseResult *result) {
    XCTAssertNil(result.error);
    XCTAssertNotNil(result.entitlements[@"purchased"]);
    callbacks++;
  } copy];
  [_manager handlePurchasedTransaction:transaction forProduct:product];
  [self waitForIdentityCallbacks];
  [_manager launchWithTrigger:QONRequestTriggerProducts completion:nil];
  XCTAssertNotNil(purchaseReply);
  if (purchaseReply) {
    purchaseReply(@{@"success": @YES, @"data": @{
      @"uid": @"installation_uid", @"timestamp": @2, @"permissions": @[@{@"id": @"purchased", @"active": @YES}]
    }}, nil);
  }
  [self waitForIdentityCallbacks];
  XCTAssertEqual(callbacks, 1u);
  XCTAssertNotNil(_manager.launchResult.entitlements[@"purchased"]);
  [store stopMocking];
}

- (void)testOlderPurchaseReplyReturnsTheNewerVerifiedAccessToTheBuyer {
  [self assertPurchaseAndOverlappingAccessReadWithAccessReplyFirst:YES matchingAccess:NO];
}

- (void)testAccessReadStartedBeforeSettlementDoesNotEraseThePurchaseGrant {
  [self assertPurchaseAndOverlappingAccessReadWithAccessReplyFirst:NO matchingAccess:NO];
}

- (void)testPurchaseReplyWithMatchingVerifiedAccessCompletesWithoutAnotherRefresh {
  [self assertPurchaseAndOverlappingAccessReadWithAccessReplyFirst:YES matchingAccess:YES];
}

- (void)testOverlappingPurchasesCannotPublishAnEarlierServerSnapshot {
  _manager.launchingFinished = YES;
  [_manager setValue:@(QONLaunchModeSubscriptionManagement) forKey:@"launchMode"];
  [_manager setApiClient:_mockClient];
  id store = OCMClassMock([QNStoreKitService class]);
  [_manager setValue:store forKey:@"storeKitService"];
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"installation_uid");
  OCMStub(([store receipt:[OCMArg invokeBlockWithArgs:@"synthetic-receipt", nil]]));
  SKPaymentTransaction *a = OCMClassMock([SKPaymentTransaction class]);
  SKPaymentTransaction *b = OCMClassMock([SKPaymentTransaction class]);
  OCMStub([a transactionState]).andReturn(SKPaymentTransactionStatePurchased);
  OCMStub([b transactionState]).andReturn(SKPaymentTransactionStatePurchased);
  OCMStub([a transactionIdentifier]).andReturn(@"a");
  OCMStub([b transactionIdentifier]).andReturn(@"b");
  SKProduct *productA = OCMClassMock([SKProduct class]);
  SKProduct *productB = OCMClassMock([SKProduct class]);
  OCMStub([productA productIdentifier]).andReturn(@"product-a");
  OCMStub([productB productIdentifier]).andReturn(@"product-b");
  NSMutableDictionary<NSString *, QNAPIClientDictCompletionHandler> *replies = [NSMutableDictionary new];
  OCMStub([_mockClient purchaseRequestWith:OCMOCK_ANY transaction:OCMOCK_ANY receipt:@"synthetic-receipt"
                         purchaseOptions:nil userID:@"installation_uid" requestTrigger:QONRequestTriggerPurchase
                              completion:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained SKPaymentTransaction *transaction;
    __unsafe_unretained QNAPIClientDictCompletionHandler block;
    [invocation getArgument:&transaction atIndex:3];
    [invocation getArgument:&block atIndex:8];
    replies[transaction.transactionIdentifier] = [block copy];
  });
  __block QNAPIClientDictCompletionHandler refresh;
  OCMStub([_mockClient launchRequest:QONRequestTriggerActualizePermissions completion:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained QNAPIClientDictCompletionHandler block;
    [invocation getArgument:&block atIndex:3];
    refresh = [block copy];
  });
  [_manager handlePurchasedTransaction:a forProduct:productA];
  [_manager handlePurchasedTransaction:b forProduct:productB];
  [self waitForIdentityCallbacks];
  NSDictionary *grantA = @{@"id": @"a", @"active": @YES};
  NSDictionary *grantB = @{@"id": @"b", @"active": @YES};
  NSDictionary *both = @{@"success": @YES, @"data": @{
    @"uid": @"installation_uid", @"timestamp": @2, @"permissions": @[grantA, grantB]
  }};
  XCTAssertEqual(replies.count, 2u);
  if (replies.count == 2) {
    replies[@"a"](both, nil);
    [self waitForIdentityCallbacks];
    replies[@"b"](@{@"success": @YES, @"data": @{
      @"uid": @"installation_uid", @"timestamp": @1, @"permissions": @[grantB]
    }}, nil);
  }
  [self waitForIdentityCallbacks];
  OCMVerify(times(1), [store finishTransaction:a]);
  OCMVerify(never(), [store finishTransaction:b]);
  XCTAssertTrue(_manager.launchResult.entitlements[@"a"].isActive);
  XCTAssertTrue(_manager.launchResult.entitlements[@"b"].isActive);
  XCTAssertNotNil(refresh);
  if (refresh) {
    refresh(both, nil);
  }
  [self waitForIdentityCallbacks];
  [self waitForIdentityCallbacks];
  OCMVerify(times(1), [store finishTransaction:b]);
  XCTAssertTrue(_manager.launchResult.entitlements[@"a"].isActive);
  [store stopMocking];
}

- (void)testEntitlementCheckOverlappingIncompletePurchaseWaitsForVerifiedAccess {
  _manager.launchingFinished = YES;
  [_manager setValue:@YES forKey:@"needsEntitlementRefresh"];
  [_manager setValue:@(QONLaunchModeSubscriptionManagement) forKey:@"launchMode"];
  [_manager setApiClient:_mockClient];
  id store = OCMClassMock([QNStoreKitService class]);
  [_manager setValue:store forKey:@"storeKitService"];
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"installation_uid");
  OCMStub(([store receipt:[OCMArg invokeBlockWithArgs:@"synthetic-receipt", nil]]));
  SKPaymentTransaction *transaction = OCMClassMock([SKPaymentTransaction class]);
  OCMStub([transaction transactionState]).andReturn(SKPaymentTransactionStatePurchased);
  SKProduct *product = OCMClassMock([SKProduct class]);
  OCMStub([product productIdentifier]).andReturn(@"example");
  __block QNAPIClientDictCompletionHandler purchaseReply;
  OCMStub([_mockClient purchaseRequestWith:product transaction:transaction receipt:@"synthetic-receipt"
                         purchaseOptions:nil userID:@"installation_uid" requestTrigger:QONRequestTriggerPurchase
                              completion:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained QNAPIClientDictCompletionHandler block;
    [invocation getArgument:&block atIndex:8];
    purchaseReply = [block copy];
  });
  NSMutableArray<QNAPIClientDictCompletionHandler> *accessReplies = [NSMutableArray new];
  OCMStub([_mockClient launchRequest:QONRequestTriggerActualizePermissions completion:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained QNAPIClientDictCompletionHandler block;
    [invocation getArgument:&block atIndex:3];
    [accessReplies addObject:[block copy]];
  });
  NSDictionary *beforePurchase = @{@"uid": @"installation_uid", @"timestamp": @1,
    @"permissions": @[@{@"id": @"expired", @"active": @YES}]};
  _manager.launchResult = [QNMapper fillLaunchResult:beforePurchase];
  [_manager handlePurchasedTransaction:transaction forProduct:product];
  [self waitForIdentityCallbacks];
  __block BOOL delivered = NO;
  XCTestExpectation *completed = [[XCTestExpectation alloc] initWithDescription:@"The entitlement check waits for verified access"];
  [_manager checkEntitlements:^(NSDictionary *entitlements, NSError *error) {
    XCTAssertNil(error);
    XCTAssertNil(entitlements[@"expired"]);
    XCTAssertTrue([entitlements[@"confirmed"] isActive]);
    delivered = YES;
    [completed fulfill];
  }];
  XCTAssertEqual(accessReplies.count, 1u);
  XCTAssertNotNil(purchaseReply);
  if (purchaseReply && accessReplies.count == 1) {
    purchaseReply(@{@"success": @YES, @"data": @{@"uid": @"installation_uid"}}, nil);
    [self waitForIdentityCallbacks];
    accessReplies[0](@{@"success": @YES, @"data": beforePurchase}, nil);
  }
  [self waitForIdentityCallbacks];
  XCTAssertFalse(delivered);
  XCTAssertEqual(accessReplies.count, 2u);
  if (accessReplies.count == 2) {
    accessReplies[1](@{@"success": @YES, @"data": @{
      @"uid": @"installation_uid", @"timestamp": @2, @"permissions": @[@{@"id": @"confirmed", @"active": @YES}]
    }}, nil);
  }
  XCTAssertEqual([XCTWaiter waitForExpectations:@[completed] timeout:1], XCTWaiterResultCompleted);
  OCMVerify(times(1), [store finishTransaction:transaction]);
  [store stopMocking];
}

- (void)assertPurchaseAndOverlappingAccessReadWithAccessReplyFirst:(BOOL)accessReplyFirst matchingAccess:(BOOL)matchingAccess {
  _manager.launchingFinished = YES;
  id store = OCMClassMock([QNStoreKitService class]);
  [_manager setValue:store forKey:@"storeKitService"];
  [_manager setValue:@(QONLaunchModeSubscriptionManagement) forKey:@"launchMode"];
  [_manager setApiClient:_mockClient];
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"installation_uid");
  OCMStub(([store receipt:[OCMArg invokeBlockWithArgs:@"synthetic-receipt", nil]]));
  SKPaymentTransaction *transaction = OCMClassMock([SKPaymentTransaction class]);
  OCMStub([transaction transactionState]).andReturn(SKPaymentTransactionStatePurchased);
  OCMStub([transaction transactionIdentifier]).andReturn(@"overlapping-payment");
  SKProduct *product = OCMClassMock([SKProduct class]);
  OCMStub([product productIdentifier]).andReturn(@"example");
  __block QNAPIClientDictCompletionHandler purchaseReply;
  OCMStub([_mockClient purchaseRequestWith:product transaction:transaction receipt:@"synthetic-receipt"
                         purchaseOptions:nil userID:@"installation_uid" requestTrigger:QONRequestTriggerPurchase completion:OCMOCK_ANY])
    .andDo(^(NSInvocation *invocation) {
      __unsafe_unretained QNAPIClientDictCompletionHandler block;
      [invocation getArgument:&block atIndex:8];
      purchaseReply = [block copy];
    });
  NSDictionary *revoked = @{@"success": @YES, @"data": @{
    @"uid": @"installation_uid", @"timestamp": @2, @"permissions": @[]
  }};
  NSArray *premium = @[@{@"id": @"premium", @"active": @YES}];
  NSDictionary *firstAccessReply = matchingAccess ? @{@"success": @YES, @"data": @{
    @"uid": @"installation_uid", @"timestamp": @2, @"permissions": premium
  }} : revoked;
  NSMutableArray<QNAPIClientDictCompletionHandler> *accessReplies = [NSMutableArray new];
  OCMStub([_mockClient launchRequest:QONRequestTriggerActualizePermissions completion:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained QNAPIClientDictCompletionHandler reply;
    [invocation getArgument:&reply atIndex:3];
    [accessReplies addObject:[reply copy]];
  });

  XCTestExpectation *completed = [[XCTestExpectation alloc] initWithDescription:@"Purchase settled"];
  XCTestExpectation *readCompleted = [[XCTestExpectation alloc] initWithDescription:@"Overlapping access read completed"];
  BOOL premiumActive = !accessReplyFirst || matchingAccess;
  __block BOOL purchaseCompleted = NO;
  NSMutableDictionary *purchasing = [_manager valueForKey:@"purchasingBlocks"];
  purchasing[@"example"] = [^(QONPurchaseResult *result) {
    XCTAssertTrue(result.isSuccessful);
    XCTAssertEqual(result.entitlements[@"premium"].isActive, premiumActive);
    purchaseCompleted = YES;
    [completed fulfill];
  } copy];
  [_manager handlePurchasedTransaction:transaction forProduct:product];
  [self waitForIdentityCallbacks];
  [_manager actualizeEntitlements:^(NSDictionary *entitlements, NSError *error) {
    XCTAssertNil(error);
    XCTAssertEqual([entitlements[@"premium"] isActive], premiumActive);
    [readCompleted fulfill];
  }];
  XCTAssertEqual(accessReplies.count, 1u);
  if (accessReplyFirst && accessReplies.count > 0) {
    accessReplies[0](firstAccessReply, nil);
  }
  XCTAssertNotNil(purchaseReply);
  if (purchaseReply) {
    purchaseReply(@{@"success": @YES, @"data": @{
      @"uid": @"installation_uid", @"timestamp": @1, @"permissions": premium
    }}, nil);
  }
  if (accessReplyFirst && !matchingAccess) {
    [self waitForIdentityCallbacks];
    XCTAssertFalse(purchaseCompleted);
  } else {
    XCTAssertEqual([XCTWaiter waitForExpectations:@[completed] timeout:1], XCTWaiterResultCompleted);
    if (!accessReplyFirst && accessReplies.count > 0) {
      accessReplies[0](revoked, nil);
    }
  }
  if (accessReplyFirst && !matchingAccess) {
    OCMVerify(never(), [store finishTransaction:transaction]);
  } else {
    OCMVerify(times(1), [store finishTransaction:transaction]);
  }
  XCTAssertEqual([XCTWaiter waitForExpectations:@[readCompleted] timeout:1], XCTWaiterResultCompleted);
  XCTAssertEqual(_manager.launchResult.entitlements[@"premium"].isActive, premiumActive);
  if (matchingAccess) {
    XCTAssertEqual(accessReplies.count, 1u);
    [store stopMocking];
    return;
  }
  XCTAssertEqual(accessReplies.count, 2u);
  if (accessReplies.count == 2) {
    accessReplies[1](revoked, nil);
  }
  if (accessReplyFirst) {
    XCTAssertEqual([XCTWaiter waitForExpectations:@[completed] timeout:1], XCTWaiterResultCompleted);
  }
  OCMVerify(times(1), [store finishTransaction:transaction]);
  XCTAssertNil(_manager.launchResult.entitlements[@"premium"]);
  [store stopMocking];
}

- (void)testPurchaseCalculatedOfflineAfterBindingCanBeReadWhileAccessRefreshStillFails {
  [self assertOfflinePurchaseAfterBindingWithMappedEntitlement:YES];
}

- (void)testOfflinePurchaseWithoutAnEntitlementMappingRemainsUnconfirmed {
  [self assertOfflinePurchaseAfterBindingWithMappedEntitlement:NO];
}

- (void)assertOfflinePurchaseAfterBindingWithMappedEntitlement:(BOOL)mapped {
  _manager.launchingFinished = YES;
  [_manager setApiClient:_mockClient];
  id store = OCMClassMock([QNStoreKitService class]);
  [_manager setValue:store forKey:@"storeKitService"];
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"installation_uid");
  OCMStub(([_mockIdentityManager identify:@"login"
                               completion:[OCMArg invokeBlockWithArgs:@"installation_uid", [NSNull null], nil]]));
  NSError *offline = [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorNotConnectedToInternet userInfo:nil];
  OCMStub(([_mockClient launchRequest:QONRequestTriggerIdentify
                          completion:[OCMArg invokeBlockWithArgs:[NSNull null], offline, nil]]));
  _manager.launchResult = [QNMapper fillLaunchResult:@{@"uid": @"installation_uid", @"timestamp": @1}];
  QONProduct *catalogProduct = [QONProduct new];
  catalogProduct.qonversionID = @"example-product";
  catalogProduct.storeID = @"example";
  _manager.launchResult.products = @{catalogProduct.qonversionID: catalogProduct};
  if (mapped) {
    [_manager setValue:@{@"example-product": @[@"local"]} forKey:@"productsEntitlementsRelation"];
  }
  [_manager identify:@"login" completion:nil];
  [self waitForIdentityCallbacks];
  [self waitForIdentityCallbacks];

  OCMStub(([store receipt:[OCMArg invokeBlockWithArgs:@"synthetic-receipt", nil]]));
  SKPayment *payment = OCMClassMock([SKPayment class]);
  OCMStub([payment productIdentifier]).andReturn(@"example");
  SKPaymentTransaction *transaction = OCMClassMock([SKPaymentTransaction class]);
  OCMStub([transaction payment]).andReturn(payment);
  OCMStub([transaction transactionDate]).andReturn([NSDate date]);
  OCMStub([transaction transactionState]).andReturn(SKPaymentTransactionStatePurchased);
  SKProduct *product = OCMClassMock([SKProduct class]);
  OCMStub([product productIdentifier]).andReturn(@"example");
  OCMExpect(([_mockClient purchaseRequestWith:product transaction:transaction receipt:@"synthetic-receipt" purchaseOptions:nil
                         userID:@"installation_uid" requestTrigger:QONRequestTriggerPurchase
                     completion:[OCMArg invokeBlockWithArgs:[NSNull null], offline, nil]]));
  XCTestExpectation *purchased = [self expectationWithDescription:@"The purchase calculates local access"];
  NSMutableDictionary *buyers = [_manager valueForKey:@"purchasingBlocks"];
  buyers[@"example"] = [^(QONPurchaseResult *result) {
    if (mapped) {
      XCTAssertTrue(result.isSuccessful);
      XCTAssertTrue([result.entitlements[@"local"] isActive]);
    } else {
      XCTAssertFalse(result.isSuccessful);
      XCTAssertEqualObjects(result.error, offline);
    }
    [purchased fulfill];
  } copy];
  NSMutableArray<QNAPIClientDictCompletionHandler> *accessReplies = [NSMutableArray new];
  OCMStub([_mockClient launchRequest:QONRequestTriggerActualizePermissions completion:OCMOCK_ANY])
    .andDo(^(NSInvocation *invocation) {
      __unsafe_unretained QNAPIClientDictCompletionHandler callback;
      [invocation getArgument:&callback atIndex:3];
      [accessReplies addObject:[callback copy]];
    });
  __block BOOL olderRefreshCompleted = NO;
  if (mapped) {
    [_manager actualizeEntitlements:^(NSDictionary *entitlements, NSError *error) {
      XCTAssertNil(error);
      XCTAssertTrue([entitlements[@"local"] isActive]);
      olderRefreshCompleted = YES;
    }];
    XCTAssertEqual(accessReplies.count, 1u);
  }
  [_manager handlePurchasedTransaction:transaction forProduct:product];
  [self waitForExpectationsWithTimeout:1 handler:nil];
  if (mapped && accessReplies.count == 1) {
    accessReplies.firstObject(@{@"success": @YES, @"data": @{
      @"uid": @"installation_uid", @"timestamp": @2, @"permissions": @[]
    }}, nil);
    [self waitForIdentityCallbacks];
    XCTAssertTrue(olderRefreshCompleted);
  }
  XCTestExpectation *checked = [self expectationWithDescription:@"The current local access is still readable"];
  [_manager checkEntitlements:^(NSDictionary *entitlements, NSError *error) {
    if (mapped) {
      XCTAssertNil(error);
      XCTAssertTrue([entitlements[@"local"] isActive]);
    } else {
      XCTAssertEqualObjects(error, offline);
      XCTAssertNil(entitlements[@"local"]);
    }
    [checked fulfill];
  }];
  XCTAssertEqual(accessReplies.count, mapped ? 2u : 1u);
  if (accessReplies.count == (mapped ? 2u : 1u)) {
    accessReplies.lastObject(nil, offline);
  }
  [self waitForExpectationsWithTimeout:1 handler:nil];
  XCTAssertTrue([[_manager valueForKey:@"needsEntitlementRefresh"] boolValue]);
  if (mapped) {
    XCTestExpectation *verified = [self expectationWithDescription:@"A later verified refresh updates access"];
    [_manager actualizeEntitlements:^(NSDictionary *entitlements, NSError *error) {
      XCTAssertNil(error);
      XCTAssertNil(entitlements[@"local"]);
      [verified fulfill];
    }];
    XCTAssertEqual(accessReplies.count, 3u);
    if (accessReplies.count == 3) {
      accessReplies.lastObject(@{@"success": @YES, @"data": @{
        @"uid": @"installation_uid", @"timestamp": @3, @"permissions": @[]
      }}, nil);
    }
    [self waitForExpectationsWithTimeout:1 handler:nil];
    XCTAssertFalse([[_manager valueForKey:@"needsEntitlementRefresh"] boolValue]);
  }
  OCMVerifyAll(_mockClient);
  [store stopMocking];
}

- (void)testAcceptedPurchaseDuringFirstSameUidBindingDoesNotReturnAnonymousAccess {
  [_manager setApiClient:_mockClient];
  _manager.launchingFinished = YES;
  [_manager setValue:@(QONLaunchModeSubscriptionManagement) forKey:@"launchMode"];
  id store = OCMClassMock([QNStoreKitService class]);
  [_manager setValue:store forKey:@"storeKitService"];
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"installation_uid");
  OCMStub(([_mockIdentityManager identify:@"login"
                               completion:[OCMArg invokeBlockWithArgs:@"installation_uid", [NSNull null], nil]]));
  _manager.launchResult = [QNMapper fillLaunchResult:@{
    @"uid": @"installation_uid", @"timestamp": @1, @"permissions": @[@{@"id": @"anonymous", @"active": @YES}]
  }];
  _manager.launchResult.offerings = OCMClassMock([QONOfferings class]);
  [_manager setValue:_manager.launchResult.entitlements forKey:@"entitlements"];
  OCMExpect([_mockLocalStorage removeObjectForKey:kKeyQUserDefaultsPermissions]);
  __block QNAPIClientDictCompletionHandler identifyReply;
  OCMStub([_mockClient launchRequest:QONRequestTriggerIdentify completion:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained QNAPIClientDictCompletionHandler reply;
    [invocation getArgument:&reply atIndex:3];
    identifyReply = [reply copy];
  });
  [_manager identify:@"login" completion:nil];
  [self waitForIdentityCallbacks];
  XCTAssertNotNil(identifyReply);
  XCTAssertNil(_manager.launchResult.offerings);

  OCMStub(([store receipt:[OCMArg invokeBlockWithArgs:@"synthetic-receipt", nil]]));
  SKPaymentTransaction *transaction = OCMClassMock([SKPaymentTransaction class]);
  OCMStub([transaction transactionState]).andReturn(SKPaymentTransactionStatePurchased);
  OCMStub([transaction transactionIdentifier]).andReturn(@"new-transaction");
  SKProduct *product = OCMClassMock([SKProduct class]);
  OCMStub([product productIdentifier]).andReturn(@"example");
  NSDictionary *accepted = @{@"success": @YES, @"data": @{@"uid": @"installation_uid"}};
  OCMExpect(([_mockClient purchaseRequestWith:product transaction:transaction receipt:@"synthetic-receipt" purchaseOptions:nil
                         userID:@"installation_uid" requestTrigger:QONRequestTriggerPurchase
                     completion:[OCMArg invokeBlockWithArgs:accepted, [NSNull null], nil]]));
  OCMExpect([store finishTransaction:transaction]);
  XCTestExpectation *purchased = [[XCTestExpectation alloc] initWithDescription:@"The purchase waits for its verified access"];
  __block NSUInteger purchaseCallbacks = 0;
  NSMutableDictionary *buyers = [_manager valueForKey:@"purchasingBlocks"];
  buyers[@"example"] = [^(QONPurchaseResult *result) {
    XCTAssertTrue(result.isSuccessful);
    XCTAssertTrue(result.entitlements[@"linked"].isActive);
    XCTAssertNil(result.entitlements[@"anonymous"]);
    purchaseCallbacks++;
    [purchased fulfill];
  } copy];
  [_manager handlePurchasedTransaction:transaction forProduct:product];
  [self waitForIdentityCallbacks];
  [self waitForIdentityCallbacks];
  OCMVerify(never(), [store finishTransaction:transaction]);
  XCTAssertEqual(purchaseCallbacks, 0u);

  NSDictionary *fresh = @{@"success": @YES, @"data": @{
    @"uid": @"installation_uid", @"timestamp": @3, @"permissions": @[@{@"id": @"linked", @"active": @YES}]
  }};
  QNAPIClientDictCompletionHandler firstIdentifyReply = identifyReply;
  identifyReply = nil;
  if (firstIdentifyReply) {
    firstIdentifyReply(@{@"success": @YES, @"data": @{@"uid": @"installation_uid", @"timestamp": @2, @"permissions": @[]}}, nil);
  }
  [self waitForIdentityCallbacks];
  XCTAssertNotNil(identifyReply);
  XCTAssertEqual(purchaseCallbacks, 0u);
  if (identifyReply) {
    identifyReply(fresh, nil);
  }
  XCTAssertEqual([XCTWaiter waitForExpectations:@[purchased] timeout:1], XCTWaiterResultCompleted);
  XCTAssertTrue(_manager.launchResult.entitlements[@"linked"].isActive);
  OCMVerifyAll(_mockClient);
  OCMVerifyAll(_mockLocalStorage);
  OCMVerifyAll(store);
  [store stopMocking];
}

- (void)testAcceptedPurchaseWithoutPermissionsKeepsAccessAndRequestsARefresh {
  [self assertAcceptedPurchaseWithoutPermissionsRecoversAfterRefreshFailure:NO ownerReturns:NO checksEntitlements:NO retriesPurchase:NO];
}

- (void)testAcceptedPurchaseCanBeRedeliveredAfterAccessVerificationFails {
  [self assertAcceptedPurchaseWithoutPermissionsRecoversAfterRefreshFailure:YES ownerReturns:NO checksEntitlements:NO retriesPurchase:NO];
}

- (void)testRedeliveredPurchaseCanFinishAfterItsOwnerReturnsInANewIdentityGeneration {
  [self assertAcceptedPurchaseWithoutPermissionsRecoversAfterRefreshFailure:YES ownerReturns:YES checksEntitlements:NO retriesPurchase:NO];
}

- (void)testAcceptedPurchaseFinishesWhenALaterAccessCheckSucceedsWithoutRedelivery {
  [self assertAcceptedPurchaseWithoutPermissionsRecoversAfterRefreshFailure:YES ownerReturns:NO checksEntitlements:YES retriesPurchase:NO];
}

- (void)testStoreKitRemovalReleasesTheProductWhileAcceptedPurchaseAccessIsPending {
  _manager.launchingFinished = YES;
  [_manager setApiClient:_mockClient];
  [_manager setValue:@(QONLaunchModeSubscriptionManagement) forKey:@"launchMode"];
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"installation_uid");
  id store = OCMClassMock([QNStoreKitService class]);
  [_manager setValue:store forKey:@"storeKitService"];
  SKProduct *product = OCMClassMock([SKProduct class]);
  OCMStub([product productIdentifier]).andReturn(@"example");
  OCMStub([store productAt:@"example"]).andReturn(product);
  __block NSString *paymentToken;
  OCMStub([store purchase:@"example" options:nil identityId:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSString *token;
    [invocation getArgument:&token atIndex:4];
    paymentToken = [token copy];
    __unsafe_unretained SKProduct *value = product;
    [invocation setReturnValue:&value];
  });
  QONProduct *qonProduct = [QONProduct new];
  qonProduct.storeID = @"example";
  __block NSUInteger callbacks = 0;
  [_manager purchaseWithResult:qonProduct options:nil completion:^(QONPurchaseResult *result) {
    XCTAssertEqual(result.error.code, NSURLErrorNotConnectedToInternet);
    callbacks++;
  }];
  XCTAssertNotNil(paymentToken);
  SKPayment *payment = OCMClassMock([SKPayment class]);
  OCMStub([payment applicationUsername]).andReturn(paymentToken);
  OCMStub([payment productIdentifier]).andReturn(@"example");
  SKPaymentTransaction *transaction = OCMClassMock([SKPaymentTransaction class]);
  OCMStub([transaction payment]).andReturn(payment);
  OCMStub([transaction transactionState]).andReturn(SKPaymentTransactionStatePurchased);
  OCMStub([transaction transactionIdentifier]).andReturn(@"removed-payment");
  OCMStub(([store receipt:[OCMArg invokeBlockWithArgs:@"synthetic-receipt", nil]]));
  NSDictionary *accepted = @{@"success": @YES, @"data": @{@"uid": @"installation_uid"}};
  OCMExpect(([_mockClient purchaseRequestWith:product transaction:transaction receipt:@"synthetic-receipt"
                         purchaseOptions:nil userID:@"installation_uid" requestTrigger:QONRequestTriggerPurchase
                             completion:[OCMArg invokeBlockWithArgs:accepted, [NSNull null], nil]]));
  __block QNAPIClientDictCompletionHandler accessReply;
  OCMStub([_mockClient launchRequest:QONRequestTriggerActualizePermissions completion:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained QNAPIClientDictCompletionHandler reply;
    [invocation getArgument:&reply atIndex:3];
    accessReply = [reply copy];
  });
  [_manager handlePurchasedTransaction:transaction forProduct:product];
  [self waitForIdentityCallbacks];
  [self waitForIdentityCallbacks];
  XCTAssertNotNil(accessReply);
  XCTAssertEqual(callbacks, 0u);
  XCTAssertNotNil([_manager valueForKey:@"pendingPurchaseScopes"][@"example"]);

  [_manager handleRemovedTransactions:@[transaction]];
  XCTAssertNil([_manager valueForKey:@"pendingPurchaseScopes"][@"example"]);
  if (accessReply) {
    accessReply(nil, [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorNotConnectedToInternet userInfo:nil]);
  }
  [self waitForIdentityCallbacks];
  XCTAssertEqual(callbacks, 1u);
  XCTAssertNil([_manager valueForKey:@"purchasesAwaitingAccess"][@"removed-payment"]);
  OCMVerify(never(), [store finishTransaction:transaction]);

  accessReply = nil;
  [_manager checkEntitlements:^(NSDictionary *entitlements, NSError *error) { XCTAssertNil(error); }];
  XCTAssertNotNil(accessReply);
  if (accessReply) {
    accessReply(@{@"success": @YES, @"data": @{
      @"uid": @"installation_uid", @"timestamp": @1, @"permissions": @[]
    }}, nil);
  }
  [self waitForIdentityCallbacks];
  [_manager purchaseWithResult:qonProduct options:nil completion:^(QONPurchaseResult *result) {}];
  OCMVerify(times(2), [store purchase:@"example" options:nil identityId:OCMOCK_ANY]);
  OCMVerifyAll(_mockClient);
  [store stopMocking];
}

- (void)testDeferredPurchaseNotifiesItsListenerAfterAutomaticAccessRetry {
  [self assertDeferredPurchaseAutomaticallyRetriesAccessAfterOwnerReturns:NO];
}

- (void)testDeferredPurchaseRestartsItsAccessRetryWhenTheOwnerReturns {
  [self assertDeferredPurchaseAutomaticallyRetriesAccessAfterOwnerReturns:YES];
}

- (void)assertDeferredPurchaseAutomaticallyRetriesAccessAfterOwnerReturns:(BOOL)ownerReturns {
  id manager = OCMPartialMock(_manager);
  __block dispatch_block_t retry;
  NSMutableArray<NSNumber *> *delays = [NSMutableArray new];
  OCMStub([manager scheduleSettlementAccessRetry:OCMOCK_ANY afterDelay:0]).ignoringNonObjectArgs().andDo(^(NSInvocation *invocation) {
    __unsafe_unretained dispatch_block_t action;
    NSTimeInterval delay;
    [invocation getArgument:&action atIndex:2];
    [invocation getArgument:&delay atIndex:3];
    retry = [action copy];
    [delays addObject:@(delay)];
  });
  _manager.launchingFinished = YES;
  [_manager setValue:@(QONLaunchModeSubscriptionManagement) forKey:@"launchMode"];
  [_manager setApiClient:_mockClient];
  id store = OCMClassMock([QNStoreKitService class]);
  [_manager setValue:store forKey:@"storeKitService"];
  __block NSString *activeUID = @"installation_uid";
  OCMStub([_mockUserInfoService obtainUserID]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSString *value = activeUID;
    [invocation setReturnValue:&value];
  });
  OCMStub(([store receipt:[OCMArg invokeBlockWithArgs:@"synthetic-receipt", nil]]));
  SKPaymentTransaction *transaction = OCMClassMock([SKPaymentTransaction class]);
  OCMStub([transaction transactionState]).andReturn(SKPaymentTransactionStatePurchased);
  OCMStub([transaction transactionIdentifier]).andReturn(@"deferred-purchase");
  SKProduct *product = OCMClassMock([SKProduct class]);
  OCMStub([product productIdentifier]).andReturn(@"example");
  NSDictionary *accepted = @{@"success": @YES, @"data": @{@"uid": @"installation_uid"}};
  OCMStub(([_mockClient purchaseRequestWith:product transaction:transaction receipt:@"synthetic-receipt"
                         purchaseOptions:nil userID:@"installation_uid" requestTrigger:QONRequestTriggerPurchase
                             completion:[OCMArg invokeBlockWithArgs:accepted, [NSNull null], nil]]));
  __block QNAPIClientDictCompletionHandler accessReply;
  OCMStub([_mockClient launchRequest:QONRequestTriggerActualizePermissions completion:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained QNAPIClientDictCompletionHandler reply;
    [invocation getArgument:&reply atIndex:3];
    accessReply = [reply copy];
  });
  id listener = OCMProtocolMock(@protocol(QONDeferredPurchasesListener));
  [_manager setValue:listener forKey:@"deferredPurchasesListener"];
  XCTestExpectation *notified = [[XCTestExpectation alloc] initWithDescription:@"The deferred listener sees the verified access"];
  OCMExpect([listener deferredPurchaseCompleted:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained QONPurchaseResult *result;
    [invocation getArgument:&result atIndex:2];
    XCTAssertTrue(result.isSuccessful);
    XCTAssertTrue(result.entitlements[@"approved"].isActive);
    [notified fulfill];
  });
  [_manager handlePurchasedTransaction:transaction forProduct:product];
  [self waitForIdentityCallbacks];
  [self waitForIdentityCallbacks];
  XCTAssertNotNil(accessReply);
  NSError *offline = [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorNotConnectedToInternet userInfo:nil];
  if (accessReply) {
    accessReply(nil, offline);
  }
  [self waitForIdentityCallbacks];
  OCMVerify(never(), [store finishTransaction:transaction]);
  OCMVerify(never(), [listener deferredPurchaseCompleted:OCMOCK_ANY]);
  accessReply = nil;
  XCTAssertEqualObjects(delays, (@[@5]));
  if (ownerReturns) {
    [self logoutWithPendingIdentity];
    activeUID = @"replacement_uid";
    [self waitForIdentityCallbacks];
    accessReply = nil;
    dispatch_block_t awayRetry = retry;
    retry = nil;
    if (awayRetry) {
      awayRetry();
    }
    XCTAssertNil(retry);
    XCTAssertNil(accessReply);

    OCMStub([_mockUserInfoService storeIdentity:@"installation_uid"]).andDo(^(NSInvocation *invocation) {
      activeUID = @"installation_uid";
    });
    OCMStub(([_mockIdentityManager identify:@"original" completion:[OCMArg invokeBlockWithArgs:@"installation_uid", [NSNull null], nil]]));
    OCMStub([_mockClient launchRequest:QONRequestTriggerIdentify completion:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
      __unsafe_unretained QNAPIClientDictCompletionHandler reply;
      [invocation getArgument:&reply atIndex:3];
      if ([activeUID isEqualToString:@"replacement_uid"]) {
        reply(@{@"success": @YES, @"data": @{
          @"uid": @"replacement_uid", @"timestamp": @1, @"permissions": @[]
        }}, nil);
      } else {
        reply(nil, offline);
      }
    });
    XCTestExpectation *identified = [[XCTestExpectation alloc] initWithDescription:@"The original owner returned with access still unverified"];
    [_manager identify:@"original" completion:^(QONUser *user, NSError *error) {
      XCTAssertEqualObjects(error, offline);
      [identified fulfill];
    }];
    XCTAssertEqual([XCTWaiter waitForExpectations:@[identified] timeout:1], XCTWaiterResultCompleted);
    XCTAssertEqualObjects(activeUID, @"installation_uid");
    XCTAssertEqualObjects(delays, (@[@5, @5]));
    XCTAssertNotNil(retry);
    [delays removeObjectAtIndex:0];
  }
  dispatch_block_t firstRetry = retry;
  retry = nil;
  if (firstRetry) {
    firstRetry();
  }
  XCTAssertNotNil(accessReply);
  if (accessReply) {
    accessReply(nil, offline);
  }
  [self waitForIdentityCallbacks];
  XCTAssertEqualObjects(delays, (@[@5, @10]));
  OCMVerify(never(), [store finishTransaction:transaction]);
  accessReply = nil;
  dispatch_block_t secondRetry = retry;
  retry = nil;
  if (secondRetry) {
    secondRetry();
  }
  XCTAssertNotNil(accessReply);
  if (accessReply) {
    accessReply(@{@"success": @YES, @"data": @{
      @"uid": @"installation_uid", @"timestamp": @1, @"permissions": @[@{@"id": @"approved", @"active": @YES}]
    }}, nil);
  }
  XCTAssertEqual([XCTWaiter waitForExpectations:@[notified] timeout:1], XCTWaiterResultCompleted);
  OCMVerify(times(1), [store finishTransaction:transaction]);
  OCMVerify(times(1), [listener deferredPurchaseCompleted:OCMOCK_ANY]);
  [listener stopMocking];
  XCTAssertEqualObjects(delays, (@[@5, @10]));
  [manager stopMocking];
  [store stopMocking];
}

- (void)testRetryingTheSameProductVerifiesTheAcceptedPurchaseWithoutAnotherPayment {
  [self assertAcceptedPurchaseWithoutPermissionsRecoversAfterRefreshFailure:YES ownerReturns:NO checksEntitlements:NO retriesPurchase:YES];
}

- (void)assertAcceptedPurchaseWithoutPermissionsRecoversAfterRefreshFailure:(BOOL)refreshFails
                                                               ownerReturns:(BOOL)ownerReturns
                                                         checksEntitlements:(BOOL)checksEntitlements retriesPurchase:(BOOL)retriesPurchase {
  _manager.launchingFinished = YES;
  id store = OCMClassMock([QNStoreKitService class]);
  [_manager setValue:store forKey:@"storeKitService"];
  [_manager setValue:@(QONLaunchModeSubscriptionManagement) forKey:@"launchMode"];
  [_manager setApiClient:_mockClient];
  __block NSString *activeUID = @"installation_uid";
  OCMStub([_mockUserInfoService obtainUserID]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSString *value = activeUID;
    [invocation setReturnValue:&value];
  });
  _manager.launchResult = [QNMapper fillLaunchResult:@{
    @"uid": @"installation_uid", @"timestamp": @1, @"permissions": @[@{@"id": @"verified", @"active": @YES}]
  }];
  [_manager setValue:_manager.launchResult.entitlements forKey:@"entitlements"];
  SKPaymentTransaction *transaction = OCMClassMock([SKPaymentTransaction class]);
  OCMStub([transaction transactionState]).andReturn(SKPaymentTransactionStatePurchased);
  OCMStub([transaction transactionIdentifier]).andReturn(@"accepted-purchase");
  SKProduct *product = OCMClassMock([SKProduct class]);
  OCMStub([product productIdentifier]).andReturn(@"example");
  OCMStub(([store receipt:[OCMArg invokeBlockWithArgs:@"synthetic-receipt", nil]]));
  NSDictionary *accepted = @{@"success": @YES, @"data": @{@"uid": @"installation_uid", @"timestamp": @2}};
  OCMStub(([_mockClient purchaseRequestWith:product transaction:transaction receipt:@"synthetic-receipt"
                         purchaseOptions:nil userID:@"installation_uid" requestTrigger:QONRequestTriggerPurchase
                             completion:[OCMArg invokeBlockWithArgs:accepted, [NSNull null], nil]]));
  OCMExpect([store finishTransaction:transaction]);
  __block QNAPIClientDictCompletionHandler accessReply;
  OCMStub([_mockClient launchRequest:QONRequestTriggerActualizePermissions completion:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained QNAPIClientDictCompletionHandler reply;
    [invocation getArgument:&reply atIndex:3];
    accessReply = [reply copy];
  });
  NSError *offline = [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorNotConnectedToInternet userInfo:nil];
  __block NSUInteger callbacks = 0;
  NSMutableDictionary *purchasing = [_manager valueForKey:@"purchasingBlocks"];
  purchasing[@"example"] = [^(QONPurchaseResult *result) {
    if (refreshFails) {
      XCTAssertEqualObjects(result.error, offline);
    } else {
      XCTAssertTrue(result.isSuccessful);
      XCTAssertTrue(result.entitlements[@"new-access"].isActive);
      XCTAssertNil(result.entitlements[@"verified"]);
    }
    callbacks++;
  } copy];
  [_manager handlePurchasedTransaction:transaction forProduct:product];
  [self waitForIdentityCallbacks];
  [self waitForIdentityCallbacks];
  XCTAssertEqual(callbacks, 0u);
  XCTAssertNotNil(accessReply);
  OCMVerify(never(), [store finishTransaction:transaction]);
  XCTAssertNotNil(_manager.launchResult.entitlements[@"verified"]);
  XCTAssertTrue([[_manager valueForKey:@"needsEntitlementRefresh"] boolValue]);

  SKPaymentTransaction *nextPurchase = OCMClassMock([SKPaymentTransaction class]);
  OCMStub([nextPurchase transactionState]).andReturn(SKPaymentTransactionStatePurchased);
  NSDictionary *verified = @{@"success": @YES, @"data": @{
    @"uid": @"installation_uid", @"timestamp": @3, @"permissions": @[@{@"id": @"new-access", @"active": @YES}]
  }};
  if (refreshFails) {
    if (accessReply) {
      accessReply(nil, offline);
    }
    [self waitForIdentityCallbacks];
    XCTAssertEqual(callbacks, 1u);
    OCMVerify(never(), [store finishTransaction:transaction]);
    if (ownerReturns) {
      NSUInteger originalGeneration = [[_manager valueForKey:@"identityGeneration"] unsignedIntegerValue];
      [self logoutWithPendingIdentity];
      activeUID = @"replacement_uid";
      [self waitForIdentityCallbacks];
      activeUID = @"installation_uid";
      XCTAssertGreaterThan([[_manager valueForKey:@"identityGeneration"] unsignedIntegerValue], originalGeneration);
    }
    accessReply = nil;
    XCTestExpectation *checked = [[XCTestExpectation alloc] initWithDescription:@"The app receives confirmed access"];
    XCTestExpectation *pending = [[XCTestExpectation alloc] initWithDescription:@"The original payment remains pending"];
    if (checksEntitlements) {
      [_manager checkEntitlements:^(NSDictionary *entitlements, NSError *error) {
        XCTAssertNil(error);
        XCTAssertTrue([entitlements[@"new-access"] isActive]);
        [checked fulfill];
      }];
    } else if (retriesPurchase) {
      QONProduct *qonProduct = [QONProduct new];
      qonProduct.storeID = @"example";
      OCMReject([store purchase:@"example" options:nil identityId:OCMOCK_ANY]);
      [_manager purchaseWithResult:qonProduct options:nil completion:^(QONPurchaseResult *result) {
        XCTAssertTrue(result.isPending);
        [pending fulfill];
      }];
    } else {
      [_manager handlePurchasedTransaction:transaction forProduct:product];
    }
    [self waitForIdentityCallbacks];
    [self waitForIdentityCallbacks];
    XCTAssertNotNil(accessReply);
    if (accessReply) {
      accessReply(verified, nil);
    }
    if (checksEntitlements || retriesPurchase) {
      XCTAssertEqual([XCTWaiter waitForExpectations:@[checksEntitlements ? checked : pending] timeout:1], XCTWaiterResultCompleted);
    }
    [self waitForIdentityCallbacks];
    OCMVerify(times(1), [store finishTransaction:transaction]);
    OCMVerify(times(1), [_mockClient purchaseRequestWith:product transaction:transaction receipt:@"synthetic-receipt"
                                      purchaseOptions:nil userID:@"installation_uid" requestTrigger:QONRequestTriggerPurchase
                                           completion:OCMOCK_ANY]);
    XCTAssertTrue(_manager.launchResult.entitlements[@"new-access"].isActive);
    XCTAssertEqual(callbacks, 1u);
    [store stopMocking];
    return;
  }
  OCMExpect(([_mockClient purchaseRequestWith:product transaction:nextPurchase receipt:@"synthetic-receipt"
                         purchaseOptions:nil userID:@"installation_uid" requestTrigger:QONRequestTriggerPurchase
                             completion:[OCMArg invokeBlockWithArgs:verified, [NSNull null], nil]]));
  OCMExpect([store finishTransaction:nextPurchase]);
  [_manager handlePurchasedTransaction:nextPurchase forProduct:product];
  [self waitForIdentityCallbacks];
  [self waitForIdentityCallbacks];
  XCTAssertTrue(_manager.launchResult.entitlements[@"new-access"].isActive);
  XCTAssertFalse([[_manager valueForKey:@"needsEntitlementRefresh"] boolValue]);
  if (accessReply) {
    accessReply(@{@"success": @YES, @"data": @{@"uid": @"installation_uid", @"timestamp": @2, @"permissions": @[]}}, nil);
  }
  [self waitForIdentityCallbacks];
  XCTAssertEqual(callbacks, 1u);
  OCMVerifyAll(_mockClient);
  OCMVerifyAll(store);
  [store stopMocking];
}

- (void)testCompletingAnOlderPurchaseRequestDoesNotRemoveANewerRetry {
  QNAPIClient *client = [QNAPIClient new];
  client.localStorage = _mockLocalStorage;
  NSMutableURLRequest *first = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:@"https://example.test/v1/user/purchase"]];
  first.HTTPBody = [NSJSONSerialization dataWithJSONObject:@{
    @"q_uid": @"owner", @"receipt": @"first", @"purchase": @{@"transaction_id": @"transaction"}
  } options:0 error:nil];
  NSMutableURLRequest *newer = [first mutableCopy];
  newer.HTTPBody = [NSJSONSerialization dataWithJSONObject:@{
    @"q_uid": @"owner", @"receipt": @"newer", @"purchase": @{@"transaction_id": @"transaction"}
  } options:0 error:nil];
  __block NSData *storedRequests = [QNKeyedArchiver archivedDataWithObject:@{@"transaction": [newer copy]}];
  OCMStub([_mockLocalStorage loadObjectForKey:kKeyQUserDefaultsStoredPurchasesRequests]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSData *value = storedRequests;
    [invocation setReturnValue:&value];
  });
  OCMStub([_mockLocalStorage storeObject:OCMOCK_ANY forKey:kKeyQUserDefaultsStoredPurchasesRequests]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSData *value;
    [invocation getArgument:&value atIndex:2];
    storedRequests = value;
  });

  [client removeStoredPurchaseRequest:first transactionId:@"transaction"];
  NSURLRequest *pending = [QNKeyedArchiver unarchiveObjectWithData:storedRequests][@"transaction"];
  XCTAssertEqualObjects(pending.HTTPBody, newer.HTTPBody);
  [client removeStoredPurchaseRequest:newer transactionId:@"transaction"];
  XCTAssertNil([QNKeyedArchiver unarchiveObjectWithData:storedRequests][@"transaction"]);
}

- (void)testRetryKeepsSuccessfulResponseFromAnotherAccountUntilTheOwnerAcknowledges {
  QNAPIClient *client = [QNAPIClient new];
  client.localStorage = _mockLocalStorage;
  NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:@"https://example.test"]];
  request.HTTPBody = [NSJSONSerialization dataWithJSONObject:@{@"q_uid": @"original_uid"} options:0 error:nil];
  __block NSData *storedRequests = [QNKeyedArchiver archivedDataWithObject:@{@"transaction": [request copy]}];
  OCMStub([_mockLocalStorage loadObjectForKey:kKeyQUserDefaultsStoredPurchasesRequests]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSData *value = storedRequests;
    [invocation setReturnValue:&value];
  });
  OCMStub([_mockLocalStorage storeObject:OCMOCK_ANY forKey:kKeyQUserDefaultsStoredPurchasesRequests]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSData *value;
    [invocation getArgument:&value atIndex:2];
    storedRequests = value;
  });
  id transport = OCMPartialMock(client);
  __block NSString *responseUID = @"replacement_uid";
  __block BOOL cannotDecode = YES;
  OCMStub([transport dataTaskWithRequest:OCMOCK_ANY completion:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained QNAPIClientCommonCompletionHandler completion;
    [invocation getArgument:&completion atIndex:3];
    if (cannotDecode) {
      completion(nil, [QONErrors internalErrorWithCode:QONErrorCodeResponseParsingFailed]);
    } else {
      completion(@{@"success": @YES, @"data": @{@"uid": responseUID}}, nil);
    }
  });

  [client processStorePurchasesRequests];
  XCTAssertNotNil([QNKeyedArchiver unarchiveObjectWithData:storedRequests][@"transaction"]);
  cannotDecode = NO;
  [client processStorePurchasesRequests];
  XCTAssertNotNil([QNKeyedArchiver unarchiveObjectWithData:storedRequests][@"transaction"]);
  responseUID = @"original_uid";
  [client processStorePurchasesRequests];
  XCTAssertNil([QNKeyedArchiver unarchiveObjectWithData:storedRequests][@"transaction"]);
  [transport stopMocking];
}

- (void)testRestorePropagatesSyncErrorWhenEntitlementRelationIsMissing {
  [self assertOfflineRestoreWithTransaction:YES savedRelation:NO otherOwner:NO afterRemoval:NO timedOut:NO];
}

- (void)testOfflineRestoreWithoutStoreKitTransactionsReturnsSyncError {
  [self assertOfflineRestoreWithTransaction:NO savedRelation:NO otherOwner:NO afterRemoval:NO timedOut:NO];
}

- (void)testOfflineRestoreUsesAProductLoadedByTheTransactionLookup {
  [self assertOfflineRestoreWithTransaction:YES savedRelation:YES otherOwner:NO afterRemoval:NO timedOut:NO];
}

- (void)testOfflineRestoreRejectsEntitlementsFromATransactionOwnedByAnotherAccount {
  [self assertOfflineRestoreWithTransaction:YES savedRelation:YES otherOwner:YES afterRemoval:NO timedOut:NO];
}

- (void)testOfflineRestoreRecognizesAnotherAccountsOwnerAfterStoreKitRemovedTheOriginalPurchase {
  [self assertOfflineRestoreWithTransaction:YES savedRelation:YES otherOwner:YES afterRemoval:YES timedOut:NO];
}

- (void)testOfflineRestoreRejectsPartialStoreKitEnumerationAfterTheDeadline {
  [self assertOfflineRestoreWithTransaction:YES savedRelation:YES otherOwner:NO afterRemoval:NO timedOut:YES];
}

- (void)assertOfflineRestoreWithTransaction:(BOOL)containsTransaction savedRelation:(BOOL)hasRelation
                                otherOwner:(BOOL)otherOwner afterRemoval:(BOOL)afterRemoval timedOut:(BOOL)timedOut {
  id store = OCMClassMock([QNStoreKitService class]);
  [_manager setValue:store forKey:@"storeKitService"];
  [_manager setApiClient:_mockClient];
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"installation_uid");
  SKPayment *payment = OCMClassMock([SKPayment class]);
  OCMStub([payment productIdentifier]).andReturn(@"example");
  SKPaymentTransaction *transaction = OCMClassMock([SKPaymentTransaction class]);
  OCMStub([transaction payment]).andReturn(payment);
  OCMStub([transaction transactionIdentifier]).andReturn(@"restored-id");
  if (otherOwner) {
    if (afterRemoval) {
      SKPaymentTransaction *original = OCMClassMock([SKPaymentTransaction class]);
      OCMStub([original transactionIdentifier]).andReturn(@"original-id");
      OCMStub([transaction originalTransaction]).andReturn(original);
      [_manager setValue:[@{@"original-id": @"different_uid"} mutableCopy] forKey:@"transactionOwnerUIDs"];
      [_manager handleRemovedTransactions:@[original]];
    } else {
      OCMStub([_mockClient storedPurchaseOwnerForTransactionId:@"restored-id"]).andReturn(@"different_uid");
    }
    OCMReject([_mockLocalStorage storeObject:OCMOCK_ANY forKey:kKeyQUserDefaultsPermissions]);
  }
  SKProduct *product = OCMClassMock([SKProduct class]);
  OCMStub([product productIdentifier]).andReturn(@"example");
  OCMStub([store getLoadedProducts]).andReturn(@[]);
  OCMStub([store productAt:@"example"]).andReturn(product);
  OCMStub([transaction transactionDate]).andReturn([NSDate date]);
  QONProduct *qonversionProduct = [QONProduct new];
  qonversionProduct.storeID = @"example";
  qonversionProduct.qonversionID = @"example-product";
  _manager.launchResult = [QNMapper fillLaunchResult:@{@"uid": @"installation_uid"}];
  _manager.launchResult.products = @{@"example-product": qonversionProduct};
  if (hasRelation) {
    [_manager setValue:@{@"example-product": @[@"premium"]} forKey:@"productsEntitlementsRelation"];
  }
  NSError *offline = [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorNotConnectedToInternet userInfo:nil];
  OCMStub(([_mockClient launchRequest:QONRequestTriggerSyncHistoricalData
                          completion:[OCMArg invokeBlockWithArgs:[NSNull null], offline, nil]]));

  __block dispatch_block_t deadline;
  id manager;
  if (timedOut) {
    manager = OCMPartialMock(_manager);
    OCMExpect([manager scheduleHistoricalRestoreDeadline:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
      __unsafe_unretained dispatch_block_t action;
      [invocation getArgument:&action atIndex:2];
      deadline = [action copy];
    });
    OCMReject([_mockLocalStorage storeObject:OCMOCK_ANY forKey:kKeyQUserDefaultsPermissions]);
  }
  XCTestExpectation *completed = [[XCTestExpectation alloc] initWithDescription:@"Restore uses access only from complete evidence"];
  [_manager restoreTransactions:^(NSDictionary *entitlements, NSError *error) {
    if (hasRelation && !otherOwner && !timedOut) {
      XCTAssertNil(error);
      XCTAssertTrue([entitlements[@"premium"] isActive]);
    } else {
      XCTAssertEqualObjects(error, offline);
      XCTAssertEqual(entitlements.count, 0u);
    }
    [completed fulfill];
  }];
  [self waitForIdentityCallbacks];
  if (containsTransaction) {
    [_manager handleRestoredTransactions:@[transaction]];
    [_manager handleTransactionsWithUnavailableProducts:@[transaction]];
  }
  if (timedOut) {
    XCTAssertNotNil(deadline);
    if (deadline) {
      deadline();
    }
  } else {
    [_manager handleRestoreCompletedTransactionsFinished];
  }
  XCTAssertEqual([XCTWaiter waitForExpectations:@[completed] timeout:1], XCTWaiterResultCompleted);
  OCMVerifyAll(_mockLocalStorage);
  if (timedOut) {
    OCMVerifyAll(manager);
    [manager stopMocking];
  }
  [store stopMocking];
}

- (void)testCompleteEmptyPermissionsReplaceCachedAccessDespiteAnAppleReceiptError {
  [_manager setApiClient:_mockClient];
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"installation_uid");
  _manager.launchResult = [QNMapper fillLaunchResult:@{
    @"uid": @"installation_uid", @"timestamp": @1, @"permissions": @[@{@"id": @"cached", @"active": @YES}]
  }];
  [_manager setValue:_manager.launchResult.entitlements forKey:@"entitlements"];
  QONProduct *catalogProduct = [QONProduct new];
  _manager.launchResult.products = @{@"product": catalogProduct};
  NSDictionary *payload = @{@"success": @YES, @"data": @{
    @"uid": @"installation_uid", @"timestamp": @2, @"permissions": @[]
  }};
  NSError *receiptError = [NSError errorWithDomain:@"test-receipt" code:42 userInfo:nil];
  OCMStub(([_mockClient launchRequest:QONRequestTriggerActualizePermissions
                  completion:[OCMArg invokeBlockWithArgs:payload, receiptError, nil]]));
  __block BOOL called = NO;
  [_manager actualizeEntitlements:^(NSDictionary *entitlements, NSError *error) {
    XCTAssertNil(error);
    XCTAssertEqualObjects(entitlements, @{});
    called = YES;
  }];
  [self waitForIdentityCallbacks];
  XCTAssertTrue(called);
  XCTAssertNil(_manager.launchResult.entitlements[@"cached"]);
  XCTAssertEqual(_manager.launchResult.products[@"product"], catalogProduct);
}

- (void)testSpontaneousRestoredTransactionRefreshesTheActiveOwnerAfterSettlement {
  _manager.launchingFinished = YES;
  id store = OCMClassMock([QNStoreKitService class]);
  [_manager setValue:store forKey:@"storeKitService"];
  [_manager setValue:@(QONLaunchModeSubscriptionManagement) forKey:@"launchMode"];
  [_manager setApiClient:_mockClient];
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"installation_uid");
  OCMStub(([store receipt:[OCMArg invokeBlockWithArgs:@"synthetic-receipt", nil]]));
  SKPaymentTransaction *transaction = OCMClassMock([SKPaymentTransaction class]);
  OCMStub([transaction transactionState]).andReturn(SKPaymentTransactionStateRestored);
  SKProduct *product = OCMClassMock([SKProduct class]);
  OCMStub([product productIdentifier]).andReturn(@"example");
  NSDictionary *reply = @{@"success": @YES, @"data": @{
    @"uid": @"installation_uid", @"timestamp": @1, @"permissions": @[@{@"id": @"restored", @"active": @YES}]
  }};
  OCMExpect(([_mockClient purchaseRequestWith:product transaction:transaction receipt:@"synthetic-receipt"
                         purchaseOptions:nil userID:@"installation_uid" requestTrigger:QONRequestTriggerSyncHistoricalData
                             completion:[OCMArg invokeBlockWithArgs:reply, [NSNull null], nil]]));
  OCMExpect(([_mockClient launchRequest:QONRequestTriggerActualizePermissions
                          completion:[OCMArg invokeBlockWithArgs:reply, [NSNull null], nil]]));
  OCMExpect([store finishTransaction:transaction]);
  [_manager handleRestoredTransactions:@[transaction]];
  [_manager handlePurchasedTransaction:transaction forProduct:product];
  [self waitForIdentityCallbacks];
  [self waitForIdentityCallbacks];
  XCTAssertTrue(_manager.launchResult.entitlements[@"restored"].isActive);
  OCMVerifyAll(_mockClient);
  OCMVerifyAll(store);
  [store stopMocking];
}

- (void)testRestoredTransactionUsesThePersistedPaymentUsernameAfterRestart {
  [self assertRestoredTransactionUsesItsPersistedPaymentOwnerWithOriginalDiscount:NO originalStillOpen:NO];
}

- (void)testRestoredTransactionUsesTheOriginalPaymentsPersistedDiscountOwnerAfterRestart {
  [self assertRestoredTransactionUsesItsPersistedPaymentOwnerWithOriginalDiscount:YES originalStillOpen:NO];
}

- (void)testRemovedRestoreKeepsThePaymentAliasWhileTheOriginalIsStillOpen {
  [self assertRestoredTransactionUsesItsPersistedPaymentOwnerWithOriginalDiscount:YES originalStillOpen:YES];
}

- (void)assertRestoredTransactionUsesItsPersistedPaymentOwnerWithOriginalDiscount:(BOOL)usesOriginalDiscount
                                                               originalStillOpen:(BOOL)originalStillOpen {
  NSUUID *token = NSUUID.UUID;
  NSString *key = [token.UUIDString stringByAppendingString:@":example"];
  NSDictionary *paymentOwners = @{key: @{@"uid": @"original_uid", @"keys": @[key]}};
  OCMStub([_mockLocalStorage loadObjectForKey:@"qonversion.storekit.payment.owners"]).andReturn(paymentOwners);
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"replacement_uid");
  QNProductCenterManager *manager = [[QNProductCenterManager alloc] initWithUserInfoService:_mockUserInfoService
                             identityManager:_mockIdentityManager localStorage:_mockLocalStorage fallbackService:nil];
  manager.launchingFinished = YES;
  [manager setApiClient:_mockClient];
  [manager setValue:@(QONLaunchModeSubscriptionManagement) forKey:@"launchMode"];
  id store = OCMClassMock([QNStoreKitService class]);
  [manager setValue:store forKey:@"storeKitService"];
  OCMStub(([store receipt:[OCMArg invokeBlockWithArgs:@"synthetic-receipt", nil]]));

  SKPaymentTransaction *transaction = OCMClassMock([SKPaymentTransaction class]);
  OCMStub([transaction transactionState]).andReturn(SKPaymentTransactionStateRestored);
  OCMStub([transaction transactionIdentifier]).andReturn(@"restored-id");
  SKPayment *payment = OCMClassMock([SKPayment class]);
  OCMStub([payment productIdentifier]).andReturn(@"example");
  if (usesOriginalDiscount) {
    if (@available(iOS 12.2, *)) {
      SKPaymentDiscount *discount = [[SKPaymentDiscount alloc] initWithIdentifier:@"promo" keyIdentifier:@"key" nonce:token
                                                                        signature:@"signature" timestamp:@1];
      OCMStub([payment paymentDiscount]).andReturn(discount);
    }
    SKPaymentTransaction *original = OCMClassMock([SKPaymentTransaction class]);
    OCMStub([original transactionIdentifier]).andReturn(@"original-id");
    OCMStub([original payment]).andReturn(payment);
    OCMStub([transaction originalTransaction]).andReturn(original);
    if (originalStillOpen) {
      OCMStub([store unfinishedTransactionWithID:@"original-id"]).andReturn(original);
    }
  } else {
    OCMStub([payment applicationUsername]).andReturn(token.UUIDString.lowercaseString);
    OCMStub([transaction payment]).andReturn(payment);
  }
  SKProduct *product = OCMClassMock([SKProduct class]);
  OCMStub([product productIdentifier]).andReturn(@"example");
  NSDictionary *accepted = @{@"success": @YES, @"data": @{
    @"uid": @"original_uid", @"timestamp": @1, @"permissions": @[@{@"id": @"original-access", @"active": @YES}]
  }};
  OCMExpect(([_mockClient purchaseRequestWith:product transaction:transaction receipt:@"synthetic-receipt"
                         purchaseOptions:nil userID:@"original_uid" requestTrigger:QONRequestTriggerSyncHistoricalData
                             completion:[OCMArg invokeBlockWithArgs:accepted, [NSNull null], nil]]));
  OCMExpect([store finishTransaction:transaction]);
  OCMReject([_mockClient launchRequest:QONRequestTriggerActualizePermissions completion:OCMOCK_ANY]);
  [manager handlePurchasedTransaction:transaction forProduct:product];
  [self waitForIdentityCallbacks];
  [self waitForIdentityCallbacks];

  XCTAssertEqualObjects([manager valueForKey:@"transactionOwnerUIDs"][@"restored-id"], @"original_uid");
  XCTAssertNil(manager.launchResult);
  [manager handleRemovedTransactions:@[transaction]];
  XCTAssertEqualObjects([manager valueForKey:@"transactionOwnerUIDs"][@"restored-id"], @"original_uid");
  if (usesOriginalDiscount) {
    XCTAssertEqualObjects([manager valueForKey:@"transactionOwnerUIDs"][@"original-id"], @"original_uid");
  }
  if (originalStillOpen) {
    XCTAssertNotNil([manager valueForKey:@"paymentOwners"][key]);
  } else {
    XCTAssertNil([manager valueForKey:@"paymentOwners"][key]);
    SKPayment *nextPayment = OCMClassMock([SKPayment class]);
    OCMStub([nextPayment productIdentifier]).andReturn(@"example");
    SKPaymentTransaction *next = OCMClassMock([SKPaymentTransaction class]);
    OCMStub([next payment]).andReturn(nextPayment);
    OCMStub([next transactionIdentifier]).andReturn(@"later-purchase");
    OCMStub([next transactionState]).andReturn(SKPaymentTransactionStatePurchased);
    NSDictionary *paid = @{@"success": @YES, @"data": @{
      @"uid": @"replacement_uid", @"timestamp": @2, @"permissions": @[]
    }};
    OCMExpect(([_mockClient purchaseRequestWith:product transaction:next receipt:@"synthetic-receipt"
                           purchaseOptions:nil userID:@"replacement_uid" requestTrigger:QONRequestTriggerPurchase
                               completion:[OCMArg invokeBlockWithArgs:paid, [NSNull null], nil]]));
    XCTestExpectation *finished = [[XCTestExpectation alloc] initWithDescription:@"The next account's payment reaches StoreKit finish"];
    OCMExpect([store finishTransaction:next]).andDo(^(NSInvocation *invocation) { [finished fulfill]; });
    [manager handlePurchasedTransaction:next forProduct:product];
    XCTAssertEqual([XCTWaiter waitForExpectations:@[finished] timeout:1], XCTWaiterResultCompleted);
    XCTAssertEqualObjects([manager valueForKey:@"transactionOwnerUIDs"][@"later-purchase"], @"replacement_uid");
  }
  OCMVerifyAll(_mockClient);
  OCMVerifyAll(store);
  [store stopMocking];
}

- (void)testRemovedRestoreDoesNotRecreateAClaimOnUidOnlyAcknowledgment {
  [self assertRemovedRestoreIgnoresNativeFinishWithVerifiedAccess:NO];
}

- (void)testRemovedRestoreDoesNotFinishAgainOnVerifiedAcknowledgment {
  [self assertRemovedRestoreIgnoresNativeFinishWithVerifiedAccess:YES];
}

- (void)assertRemovedRestoreIgnoresNativeFinishWithVerifiedAccess:(BOOL)verifiedAccess {
  _manager.launchingFinished = YES;
  [_manager setApiClient:_mockClient];
  [_manager setValue:@(QONLaunchModeSubscriptionManagement) forKey:@"launchMode"];
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"installation_uid");
  id store = OCMClassMock([QNStoreKitService class]);
  [_manager setValue:store forKey:@"storeKitService"];
  OCMStub(([store receipt:[OCMArg invokeBlockWithArgs:@"synthetic-receipt", nil]]));
  SKPayment *payment = OCMClassMock([SKPayment class]);
  OCMStub([payment productIdentifier]).andReturn(@"example");
  SKPaymentTransaction *transaction = OCMClassMock([SKPaymentTransaction class]);
  OCMStub([transaction payment]).andReturn(payment);
  OCMStub([transaction transactionIdentifier]).andReturn(@"removed-restore");
  OCMStub([transaction transactionState]).andReturn(SKPaymentTransactionStateRestored);
  SKProduct *product = OCMClassMock([SKProduct class]);
  OCMStub([product productIdentifier]).andReturn(@"example");
  OCMStub([store productAt:@"example"]).andReturn(product);
  __block QNAPIClientDictCompletionHandler restoreReply;
  OCMStub([_mockClient purchaseRequestWith:product transaction:transaction receipt:@"synthetic-receipt"
                         purchaseOptions:nil userID:@"installation_uid" requestTrigger:QONRequestTriggerSyncHistoricalData
                             completion:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained QNAPIClientDictCompletionHandler reply;
    [invocation getArgument:&reply atIndex:8];
    restoreReply = [reply copy];
  });
  [_manager handlePurchasedTransaction:transaction forProduct:product];
  [self waitForIdentityCallbacks];
  XCTAssertNotNil(restoreReply);
  [_manager handleRemovedTransactions:@[transaction]];
  NSDictionary *result = verifiedAccess ?
    @{@"uid": @"installation_uid", @"timestamp": @1, @"permissions": @[]} : @{@"uid": @"installation_uid"};
  if (restoreReply) {
    restoreReply(@{@"success": @YES, @"data": result}, nil);
  }
  [self waitForIdentityCallbacks];
  OCMVerify(never(), [store finishTransaction:transaction]);
  XCTAssertNil([_manager valueForKey:@"transactionPurchaseScopes"][@"removed-restore"]);
  XCTAssertNil([_manager valueForKey:@"purchasesAwaitingAccess"][@"removed-restore"]);

  QONProduct *qonProduct = [QONProduct new];
  qonProduct.storeID = @"example";
  OCMExpect([store purchase:@"example" options:nil identityId:OCMOCK_ANY]).andReturn(product);
  [_manager purchaseWithResult:qonProduct options:nil completion:^(QONPurchaseResult *result) {}];
  OCMVerifyAll(store);
  [store stopMocking];
}

- (void)testRestoredTransactionWithAnotherUidRemainsAvailableForRetry {
  [self assertUnconfirmedRestoreRemainsAvailableForRetry:@{@"success": @YES, @"data": @{@"uid": @"another_uid"}}];
}

- (void)testSuccessEnvelopeWithoutRestoredTransactionDataRemainsAvailableForRetry {
  [self assertUnconfirmedRestoreRemainsAvailableForRetry:@{@"success": @YES}];
}

- (void)assertUnconfirmedRestoreRemainsAvailableForRetry:(NSDictionary *)reply {
  id store = OCMClassMock([QNStoreKitService class]);
  [_manager setValue:store forKey:@"storeKitService"];
  [_manager setValue:@(QONLaunchModeSubscriptionManagement) forKey:@"launchMode"];
  [_manager setApiClient:_mockClient];
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"installation_uid");
  OCMStub(([store receipt:[OCMArg invokeBlockWithArgs:@"synthetic-receipt", nil]]));
  SKPaymentTransaction *transaction = OCMClassMock([SKPaymentTransaction class]);
  OCMStub([transaction transactionState]).andReturn(SKPaymentTransactionStateRestored);
  OCMStub([transaction transactionIdentifier]).andReturn(@"restored-transaction");
  SKProduct *product = OCMClassMock([SKProduct class]);
  OCMStub([product productIdentifier]).andReturn(@"example");
  NSURLRequest *request = [NSURLRequest requestWithURL:[NSURL URLWithString:@"https://example.test"]];
  OCMExpect(([_mockClient purchaseRequestWith:product transaction:transaction receipt:@"synthetic-receipt"
                         purchaseOptions:nil userID:@"installation_uid" requestTrigger:QONRequestTriggerSyncHistoricalData
                             completion:[OCMArg invokeBlockWithArgs:reply, [NSNull null], nil]])).andReturn(request);
  OCMReject([store finishTransaction:transaction]);
  OCMReject([_mockClient removeStoredPurchaseRequest:OCMOCK_ANY transactionId:@"restored-transaction"]);
  OCMExpect([_mockClient keepPurchaseRequestIfNotStored:request transactionID:@"restored-transaction"]);
  [_manager handlePurchasedTransaction:transaction forProduct:product];
  [self waitForIdentityCallbacks];
  [self waitForIdentityCallbacks];
  OCMVerifyAll(_mockClient);
  OCMVerifyAll(store);
  [store stopMocking];
}

- (void)testEarlierReceiptRestoreCannotEraseANewerPurchase {
  id store = OCMClassMock([QNStoreKitService class]);
  [_manager setValue:store forKey:@"storeKitService"];
  [_manager setApiClient:_mockClient];
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"installation_uid");
  OCMStub(([store receipt:[OCMArg invokeBlockWithArgs:@"synthetic-receipt", nil]]));
  SKPaymentTransaction *transaction = OCMClassMock([SKPaymentTransaction class]);
  OCMStub([transaction transactionState]).andReturn(SKPaymentTransactionStatePurchased);
  SKProduct *product = OCMClassMock([SKProduct class]);
  OCMStub([product productIdentifier]).andReturn(@"example");
  NSDictionary *purchase = @{@"success": @YES, @"data": @{
    @"uid": @"installation_uid", @"timestamp": @2, @"permissions": @[@{@"id": @"purchased", @"active": @YES}]
  }};
  OCMStub(([_mockClient purchaseRequestWith:product transaction:transaction receipt:@"synthetic-receipt"
                         purchaseOptions:OCMOCK_ANY userID:OCMOCK_ANY requestTrigger:QONRequestTriggerPurchase
                             completion:[OCMArg invokeBlockWithArgs:purchase, [NSNull null], nil]]));
  __block QNAPIClientDictCompletionHandler restoreReply;
  OCMStub([_mockClient launchRequest:QONRequestTriggerRestore completion:OCMOCK_ANY])
    .andDo(^(NSInvocation *invocation) {
      __unsafe_unretained QNAPIClientDictCompletionHandler block;
      [invocation getArgument:&block atIndex:3];
      restoreReply = [block copy];
    });

  __block NSUInteger callbacks = 0;
  OCMStub(([_mockClient launchRequest:QONRequestTriggerActualizePermissions
                           completion:[OCMArg invokeBlockWithArgs:purchase, [NSNull null], nil]]));
  XCTestExpectation *restored = [[XCTestExpectation alloc] initWithDescription:@"Restore returns verified access"];
  [_manager restoreReceipt:^(NSDictionary *entitlements, NSError *error) {
    XCTAssertNil(error);
    XCTAssertTrue([entitlements[@"purchased"] isActive]);
    callbacks++;
    [restored fulfill];
  }];
  [self waitForIdentityCallbacks];
  XCTestExpectation *purchased = [[XCTestExpectation alloc] initWithDescription:@"Purchase published"];
  NSMutableDictionary *purchasing = [_manager valueForKey:@"purchasingBlocks"];
  purchasing[@"example"] = [^(QONPurchaseResult *result) {
    XCTAssertNil(result.error);
    [purchased fulfill];
  } copy];
  [_manager handlePurchasedTransaction:transaction forProduct:product];
  XCTAssertEqual([XCTWaiter waitForExpectations:@[purchased] timeout:1], XCTWaiterResultCompleted);
  XCTAssertNotNil(_manager.launchResult.entitlements[@"purchased"]);
  XCTAssertNotNil(restoreReply);
  if (restoreReply) {
    restoreReply(@{@"success": @YES, @"data": @{@"uid": @"installation_uid", @"timestamp": @1, @"permissions": @[]}}, nil);
  }
  XCTAssertEqual([XCTWaiter waitForExpectations:@[restored] timeout:1], XCTWaiterResultCompleted);
  XCTAssertEqual(callbacks, 1u);
  XCTAssertNotNil(_manager.launchResult.entitlements[@"purchased"]);
  [store stopMocking];
}

- (void)testPurchaseAcceptedBeforeLogoutKeepsItsStartingAccountAcrossStoreKitDelivery {
  [self assertPurchaseSettlesAfterLogoutWithDeferredApproval:NO mode:QONLaunchModeSubscriptionManagement];
}

- (void)testDeferredPurchaseSettlesForItsStartingAccountAfterLogout {
  [self assertPurchaseSettlesAfterLogoutWithDeferredApproval:YES mode:QONLaunchModeSubscriptionManagement];
}

- (void)testAnalyticsPurchaseRetainsItsOwnerForHostSettlement {
  [self assertPurchaseSettlesAfterLogoutWithDeferredApproval:NO mode:QONLaunchModeAnalytics];
}

- (void)assertPurchaseSettlesAfterLogoutWithDeferredApproval:(BOOL)deferred mode:(QONLaunchMode)mode {
  _manager.launchingFinished = YES;
  id store = OCMClassMock([QNStoreKitService class]);
  [_manager setValue:store forKey:@"storeKitService"];
  [_manager setValue:@(mode) forKey:@"launchMode"];
  [_manager setApiClient:_mockClient];
  __block NSString *activeUID = @"original_uid";
  OCMStub([_mockUserInfoService obtainUserID]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSString *value = activeUID;
    [invocation setReturnValue:&value];
  });
  OCMStub(([store receipt:[OCMArg invokeBlockWithArgs:@"synthetic-receipt", nil]]));
  SKPaymentTransaction *transaction = OCMClassMock([SKPaymentTransaction class]);
  __block SKPaymentTransactionState state = deferred ? SKPaymentTransactionStateDeferred : SKPaymentTransactionStatePurchased;
  OCMStub([transaction transactionState]).andDo(^(NSInvocation *invocation) { [invocation setReturnValue:&state]; });
  OCMStub([transaction transactionIdentifier]).andReturn(@"original-transaction");
  SKProduct *storeProduct = OCMClassMock([SKProduct class]);
  OCMStub([storeProduct productIdentifier]).andReturn(@"example");
  OCMStub([store getLoadedProducts]).andReturn(@[storeProduct]);
  OCMStub([store productAt:@"example"]).andReturn(storeProduct);
  SKPayment *payment = OCMClassMock([SKPayment class]);
  OCMStub([transaction payment]).andReturn(payment);
  __block NSUInteger enqueuedPayments = 0;
  OCMStub([store purchase:@"example" options:OCMOCK_ANY identityId:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSString *token;
    [invocation getArgument:&token atIndex:4];
    if (++enqueuedPayments == 1) {
      OCMStub([payment applicationUsername]).andReturn(token);
    }
    __unsafe_unretained SKProduct *returnValue = storeProduct;
    [invocation setReturnValue:&returnValue];
  });
  OCMReject([_mockClient purchaseRequestWith:storeProduct transaction:transaction receipt:OCMOCK_ANY
                  purchaseOptions:OCMOCK_ANY userID:@"replacement_uid" requestTrigger:QONRequestTriggerPurchase completion:OCMOCK_ANY]);
  __block QNAPIClientDictCompletionHandler purchaseReply;
  __block NSUInteger purchaseRequests = 0;
  OCMStub([_mockClient purchaseRequestWith:storeProduct transaction:transaction receipt:@"synthetic-receipt"
                  purchaseOptions:OCMOCK_ANY userID:@"original_uid" requestTrigger:QONRequestTriggerPurchase completion:OCMOCK_ANY])
    .andDo(^(NSInvocation *invocation) {
      __unsafe_unretained QNAPIClientDictCompletionHandler block;
      [invocation getArgument:&block atIndex:8];
      purchaseReply = [block copy];
      purchaseRequests++;
    });
  if (mode == QONLaunchModeSubscriptionManagement) {
    OCMExpect([store finishTransaction:transaction]);
  } else {
    OCMReject([store finishTransaction:transaction]);
  }
  NSString *ownerKey = @"qonversion.storekit.transaction.owners";
  OCMExpect([_mockLocalStorage storeObject:@{@"original-transaction": @"original_uid"} forKey:ownerKey]);
  QONProduct *product = [QONProduct new];
  product.storeID = @"example";
  __block NSUInteger callbacks = 0;
  [_manager purchaseWithResult:product options:nil completion:^(QONPurchaseResult *result) {
    if (deferred) {
      XCTAssertTrue(result.isPending);
    } else {
      XCTAssertEqual(result.error.code, NSURLErrorCancelled);
    }
    callbacks++;
  }];
  OCMVerify([store purchase:@"example" options:OCMOCK_ANY identityId:OCMOCK_ANY]);
  if (deferred) {
    [_manager handleDeferredTransaction:transaction forProduct:storeProduct];
  }
  [self logoutWithPendingIdentity];
  activeUID = @"replacement_uid";
  if (deferred) {
    XCTestExpectation *restricted = [[XCTestExpectation alloc] initWithDescription:@"The prior deferred payment still reserves the SKU"];
    [_manager purchaseWithResult:product options:nil completion:^(QONPurchaseResult *result) {
      XCTAssertTrue(result.isPending);
      [restricted fulfill];
    }];
    XCTAssertEqual([XCTWaiter waitForExpectations:@[restricted] timeout:1], XCTWaiterResultCompleted);
    XCTAssertEqual(enqueuedPayments, 1u);
  }
  state = SKPaymentTransactionStatePurchased;
  [_manager handlePurchasedTransaction:transaction forProduct:storeProduct];
  [_manager handlePurchasedTransaction:transaction forProduct:storeProduct];
  [self waitForIdentityCallbacks];
  XCTAssertEqual(purchaseRequests, 1u);
  XCTAssertNotNil(purchaseReply);
  if (purchaseReply) {
    purchaseReply(@{@"success": @YES, @"data": @{
      @"uid": @"original_uid", @"timestamp": @1, @"permissions": @[@{@"id": @"purchased", @"active": @YES}]
    }}, nil);
  }
  [self waitForIdentityCallbacks];
  XCTAssertEqual(callbacks, 1u);
  XCTAssertNil(_manager.launchResult.entitlements[@"purchased"]);
  if (mode == QONLaunchModeAnalytics) {
    [_manager handleRemovedTransactions:@[transaction]];
    NSDictionary *owners = [_manager valueForKey:@"transactionOwnerUIDs"];
    XCTAssertEqualObjects(owners[@"original-transaction"], @"original_uid");
  }
  OCMVerifyAll(_mockLocalStorage);
  OCMVerifyAll(_mockClient);
  OCMVerifyAll(store);
  [store stopMocking];
}

- (void)testPurchaseRequestUsesTheSuppliedUidWithoutChangingTheClientAccount {
  QNAPIClient *client = [QNAPIClient new];
  client.userID = @"replacement_uid";
  [client setBaseURL:@"https://example.test"];
  id transport = OCMPartialMock(client);
  OCMStub([transport processDictRequest:OCMOCK_ANY completion:OCMOCK_ANY]);
  SKPaymentTransaction *transaction = OCMClassMock([SKPaymentTransaction class]);
  OCMStub([transaction transactionIdentifier]).andReturn(@"example-transaction");
  SKProduct *product = OCMClassMock([SKProduct class]);
  OCMStub([product productIdentifier]).andReturn(@"example");

  NSURLRequest *request = [client purchaseRequestWith:product transaction:transaction receipt:@"synthetic-receipt"
                                      purchaseOptions:nil userID:@"original_uid" requestTrigger:QONRequestTriggerPurchase
                                           completion:^(NSDictionary *response, NSError *error) {}];
  NSDictionary *payload = [NSJSONSerialization JSONObjectWithData:request.HTTPBody options:0 error:nil];
  XCTAssertEqualObjects(payload[@"q_uid"], @"original_uid");
  XCTAssertEqualObjects(payload[@"client_uid"], @"original_uid");
  XCTAssertEqualObjects(client.userID, @"replacement_uid");
  OCMVerify([transport processDictRequest:request completion:OCMOCK_ANY]);
  [transport stopMocking];
}

- (void)testStoreKitRedeliveryKeepsTheOwnerAndSharesAnActiveReplay {
  [self assertStoreKitRedeliveryWithFailedStoredReplay:NO delayRateLimit:NO];
}

- (void)testFreshStoreKitReceiptIsSentAfterTheFirstStoredReplayFails {
  [self assertStoreKitRedeliveryWithFailedStoredReplay:YES delayRateLimit:NO];
}

- (void)testLateRateLimitCompletionKeepsAJoinedStoreKitReceipt {
  [self assertStoreKitRedeliveryWithFailedStoredReplay:NO delayRateLimit:YES];
}

- (void)assertStoreKitRedeliveryWithFailedStoredReplay:(BOOL)storedReplayFails delayRateLimit:(BOOL)delayRateLimit {
  QNAPIClient *client = [QNAPIClient new];
  client.localStorage = _mockLocalStorage;
  [client setBaseURL:@"https://example.test/"];
  [client setUserID:@"original_uid"];
  id limiter;
  __block QONRateLimiterCompletionHandler rateReply;
  if (delayRateLimit) {
    limiter = OCMClassMock([QONRateLimiter class]);
    [client setValue:limiter forKey:@"rateLimiter"];
    OCMStub([limiter validateRateLimit:QONRateLimitedRequestTypePurchase params:OCMOCK_ANY completion:OCMOCK_ANY])
      .andDo(^(NSInvocation *invocation) {
        __unsafe_unretained QONRateLimiterCompletionHandler reply;
        [invocation getArgument:&reply atIndex:4];
        rateReply = [reply copy];
      });
  }
  NSMutableURLRequest *legacyRequest = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:@"https://example.test/v1/user/purchase"]];
  legacyRequest.HTTPBody = [NSJSONSerialization dataWithJSONObject:@{
    @"q_uid": @"original_uid", @"purchase": @{@"transaction_id": @"storekit2-transaction"}
  } options:0 error:nil];
  NSMutableURLRequest *conflictingLegacy = [legacyRequest mutableCopy];
  conflictingLegacy.HTTPBody = [NSJSONSerialization dataWithJSONObject:@{
    @"q_uid": @"replacement_uid", @"purchase": @{@"transaction_id": @"storekit2-transaction"}
  } options:0 error:nil];
  __block NSData *legacy = [QNKeyedArchiver archivedDataWithObject:@[legacyRequest, conflictingLegacy]];
  OCMStub([_mockLocalStorage loadObjectForKey:kStoredRequestsKey]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSData *value = legacy;
    [invocation setReturnValue:&value];
  });
  OCMStub([_mockLocalStorage storeObject:nil forKey:kStoredRequestsKey]).andDo(^(NSInvocation *invocation) {
    legacy = nil;
  });
  NSString *acknowledgedKey = @"com.qonversion.keys.acknowledgedPurchaseOwners";
  __block NSDictionary *acknowledgedOwners;
  OCMStub([_mockLocalStorage loadObjectForKey:acknowledgedKey]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSDictionary *value = acknowledgedOwners;
    [invocation setReturnValue:&value];
  });
  OCMStub([_mockLocalStorage storeObject:OCMOCK_ANY forKey:acknowledgedKey]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSDictionary *value;
    [invocation getArgument:&value atIndex:2];
    acknowledgedOwners = [value copy];
  });
  __block NSUInteger nativeAcknowledgements = 0;
  client.storedPurchaseAcknowledged = ^(NSString *transactionID, NSString *owner) {
    XCTAssertEqualObjects(transactionID, @"storekit2-transaction");
    XCTAssertEqualObjects(owner, @"original_uid");
    nativeAcknowledgements++;
  };
  __block NSData *storedRequests;
  OCMStub([_mockLocalStorage loadObjectForKey:kKeyQUserDefaultsStoredPurchasesRequests]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSData *value = storedRequests;
    [invocation setReturnValue:&value];
  });
  OCMStub([_mockLocalStorage storeObject:OCMOCK_ANY forKey:kKeyQUserDefaultsStoredPurchasesRequests]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSData *value;
    [invocation getArgument:&value atIndex:2];
    if (!value) {
      XCTAssertEqualObjects(acknowledgedOwners[@"storekit2-transaction"], @"original_uid");
    }
    storedRequests = value;
  });
  id transport = OCMPartialMock(client);
  NSMutableArray<QNAPIClientDictCompletionHandler> *liveReplies = [NSMutableArray new];
  OCMStub([transport processDictRequest:OCMOCK_ANY completion:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained QNAPIClientDictCompletionHandler completion;
    [invocation getArgument:&completion atIndex:3];
    [liveReplies addObject:[completion copy]];
  });
  __block NSUInteger replayCount = 0;
  __block QNAPIClientCommonCompletionHandler replayReply;
  __block NSURLRequest *replayedRequest;
  OCMStub([transport dataTaskWithRequest:OCMOCK_ANY completion:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    replayCount++;
    __unsafe_unretained NSURLRequest *sent;
    [invocation getArgument:&sent atIndex:2];
    replayedRequest = sent;
    __unsafe_unretained QNAPIClientCommonCompletionHandler completion;
    [invocation getArgument:&completion atIndex:3];
    replayReply = [completion copy];
  });
  QONStoreKit2PurchaseModel *model = [QONStoreKit2PurchaseModel new];
  model.transactionId = @"storekit2-transaction";
  model.originalTransactionId = @"storekit2-original";
  model.productId = @"example";
  NSError *offline = [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorNotConnectedToInternet userInfo:nil];
  __block NSUInteger liveCallbacks = 0;
  QNAPIClientDictCompletionHandler offlineCompletion = ^(NSDictionary *response, NSError *error) {
    XCTAssertEqualObjects(error, offline);
    liveCallbacks++;
  };
  [client handlePurchase:model receipt:delayRateLimit ? @"older-receipt" : nil userID:@"original_uid"
          requestTrigger:QONRequestTriggerHandleStoreKit2Transactions completion:offlineCompletion];
  XCTAssertEqualObjects([client storedPurchaseOwnerForTransactionId:model.transactionId], @"original_uid");
  NSURLRequest *redelivery = [client handlePurchase:model receipt:@"updated-receipt" userID:@"replacement_uid"
                                     requestTrigger:QONRequestTriggerHandleStoreKit2Transactions completion:offlineCompletion];
  NSDictionary *payload = [NSJSONSerialization JSONObjectWithData:redelivery.HTTPBody options:0 error:nil];
  XCTAssertEqualObjects(payload[@"q_uid"], @"original_uid");
  XCTAssertEqualObjects(payload[@"client_uid"], @"original_uid");
  if (delayRateLimit) {
    XCTAssertEqual(liveReplies.count, 0u);
    XCTAssertNotNil(rateReply);
    if (rateReply) {
      rateReply(nil);
    }
  }
  XCTAssertEqual(liveReplies.count, 1u);
  NSURLRequest *savedLive = [QNKeyedArchiver unarchiveObjectWithData:storedRequests][model.transactionId];
  NSDictionary *savedLiveBody = [NSJSONSerialization JSONObjectWithData:savedLive.HTTPBody ?: [NSData data]
                                                                 options:0 error:nil];
  XCTAssertEqualObjects(savedLiveBody[@"receipt"], @"updated-receipt");
  [client processStorePurchasesRequests];
  XCTAssertEqual(replayCount, 0u);
  XCTAssertEqual(liveCallbacks, 0u);
  if (liveReplies.count == 1) {
    liveReplies[0](nil, [QONErrors errorWithQONErrorCode:QONErrorCodeResponseParsingFailed]);
  }
  XCTAssertEqual(replayCount, 1u);
  XCTAssertEqual(liveCallbacks, 0u);
  NSDictionary *liveFollowUpBody = [NSJSONSerialization JSONObjectWithData:replayedRequest.HTTPBody ?: [NSData data]
                                                                     options:0 error:nil];
  XCTAssertEqualObjects(liveFollowUpBody[@"receipt"], @"updated-receipt");
  XCTAssertEqualObjects(liveFollowUpBody[@"q_uid"], @"original_uid");
  if (replayReply) {
    replayReply(nil, offline);
  }
  XCTAssertEqual(liveCallbacks, 2u);
  [client processStorePurchasesRequests];
  XCTAssertEqual(replayCount, 2u);
  NSDictionary *firstReplayBody = [NSJSONSerialization JSONObjectWithData:replayedRequest.HTTPBody ?: [NSData data]
                                                                    options:0 error:nil];
  XCTAssertEqualObjects(firstReplayBody[@"receipt"], @"updated-receipt");
  __block NSUInteger joined = 0;
  QNAPIClientDictCompletionHandler completion = ^(NSDictionary *response, NSError *error) {
    XCTAssertNil(error);
    XCTAssertEqualObjects(response[@"data"], (@{@"uid": @"original_uid"}));
    joined++;
  };
  [client handlePurchase:model receipt:@"latest-receipt" userID:@"replacement_uid"
          requestTrigger:QONRequestTriggerHandleStoreKit2Transactions completion:completion];
  NSURLRequest *pending = [QNKeyedArchiver unarchiveObjectWithData:storedRequests][model.transactionId];
  NSDictionary *pendingBody = [NSJSONSerialization JSONObjectWithData:pending.HTTPBody ?: [NSData data] options:0 error:nil];
  XCTAssertEqualObjects(pendingBody[@"receipt"], @"latest-receipt");
  XCTAssertEqualObjects(pendingBody[@"q_uid"], @"original_uid");
  [client purchaseRequestWith:@{@"purchase": @{@"transaction_id": model.transactionId}}
               requestTrigger:QONRequestTriggerPurchase completion:completion];
  XCTAssertEqual(liveReplies.count, 1u);
  XCTAssertEqual(joined, 0u);
  XCTAssertNotNil(replayReply);
  if (storedReplayFails && replayReply) {
    replayReply(nil, offline);
    XCTAssertEqual(replayCount, 3u);
    XCTAssertEqual(joined, 0u);
    NSDictionary *wire = [NSJSONSerialization JSONObjectWithData:replayedRequest.HTTPBody ?: [NSData data]
                                                           options:0 error:nil];
    XCTAssertEqualObjects(wire[@"receipt"], @"latest-receipt");
    XCTAssertEqualObjects(wire[@"q_uid"], @"original_uid");
  }
  if (replayReply && (!storedReplayFails || replayCount == 3)) {
    replayReply(@{@"success": @YES, @"data": @{
      @"uid": @"original_uid", @"timestamp": @1, @"permissions": @[@{@"id": @"older-access", @"active": @YES}]
    }}, nil);
  }
  XCTAssertEqual(joined, 2u);
  XCTAssertNil(legacy);
  XCTAssertNil([client storedPurchaseOwnerForTransactionId:model.transactionId]);
  XCTAssertEqual(nativeAcknowledgements, 1u);
  QNAPIClient *restartedClient = [QNAPIClient new];
  restartedClient.localStorage = _mockLocalStorage;
  XCTAssertEqualObjects([restartedClient acknowledgedPurchaseOwnerForTransactionID:model.transactionId], @"original_uid");
  [restartedClient removeAcknowledgedPurchaseOwnerForTransactionID:model.transactionId];
  XCTAssertNil([restartedClient acknowledgedPurchaseOwnerForTransactionID:model.transactionId]);
  [limiter stopMocking];
  [transport stopMocking];
}

- (void)testLiveStoreKitPurchaseSettlesAfterRetryAfterWithoutRedelivery {
  [self assertLiveStoreKitPurchaseAfterRetryAfter:@"5" retryIsThrottled:NO restored:NO];
}

- (void)testOversizedRetryAfterDoesNotHoldTheLiveStoreKitCallback {
  [self assertLiveStoreKitPurchaseAfterRetryAfter:@"999999999999" retryIsThrottled:NO restored:NO];
}

- (void)testRepeatedHttpThrottlingReturnsTheLiveStoreKitError {
  [self assertLiveStoreKitPurchaseAfterRetryAfter:@"5" retryIsThrottled:YES restored:NO];
}

- (void)testDeferredPurchaseReplayFinishesWithoutAnAdditionalStoreKitUpdate {
  [self assertLiveStoreKitPurchaseAfterRetryAfter:@"120" retryIsThrottled:NO restored:NO];
}

- (void)testAcceptedReplayRestartsMetadataLookupBeforeSettling {
  _manager.launchingFinished = YES;
  [_manager setApiClient:_mockClient];
  [_manager setValue:@(QONLaunchModeSubscriptionManagement) forKey:@"launchMode"];
  id store = OCMClassMock([QNStoreKitService class]);
  [_manager setValue:store forKey:@"storeKitService"];
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"installation_uid");
  SKPayment *payment = OCMClassMock([SKPayment class]);
  OCMStub([payment productIdentifier]).andReturn(@"example");
  SKPaymentTransaction *transaction = OCMClassMock([SKPaymentTransaction class]);
  OCMStub([transaction payment]).andReturn(payment);
  OCMStub([transaction transactionIdentifier]).andReturn(@"paid");
  OCMStub([transaction transactionState]).andReturn(SKPaymentTransactionStatePurchased);
  OCMStub([store unfinishedTransactionWithID:@"paid"]).andReturn(transaction);
  OCMStub([store productAt:@"example"]).andReturn(nil);
  OCMExpect([store resumeUnfinishedTransaction:transaction]);
  OCMReject([store receipt:OCMOCK_ANY]);
  [_manager handleStoredPurchaseAcknowledgment:@"paid" owner:@"installation_uid"];
  OCMVerify(never(), [store finishTransaction:transaction]);

  SKProduct *product = OCMClassMock([SKProduct class]);
  OCMStub([product productIdentifier]).andReturn(@"example");
  NSDictionary *access = @{@"success": @YES, @"data": @{
    @"uid": @"installation_uid", @"timestamp": @1, @"permissions": @[]
  }};
  OCMExpect(([_mockClient launchRequest:QONRequestTriggerActualizePermissions
                          completion:[OCMArg invokeBlockWithArgs:access, [NSNull null], nil]]));
  XCTestExpectation *finished = [[XCTestExpectation alloc] initWithDescription:@"The acknowledged payment is finished"];
  OCMExpect([store finishTransaction:transaction]).andDo(^(NSInvocation *invocation) {
    XCTAssertTrue([[self.manager valueForKey:@"settlingPurchaseIDs"] containsObject:@"paid"]);
    [self.manager handlePurchasedTransaction:transaction forProduct:product];
    [finished fulfill];
  });
  [_manager handlePurchasedTransaction:transaction forProduct:product];
  XCTAssertEqual([XCTWaiter waitForExpectations:@[finished] timeout:1], XCTWaiterResultCompleted);
  OCMVerifyAll(_mockClient);
  OCMVerifyAll(store);
  [_manager handleRemovedTransactions:@[transaction]];
  XCTAssertFalse([[_manager valueForKey:@"settlingPurchaseIDs"] containsObject:@"paid"]);
  [store stopMocking];
}

- (void)testStoreKitRedeliveryAfterAcknowledgedReplayKeepsTheOriginalOwnerAcrossRestart {
  __block NSString *activeUID = @"replacement_uid";
  OCMStub([_mockUserInfoService obtainUserID]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSString *value = activeUID;
    [invocation setReturnValue:&value];
  });
  OCMStub([_mockClient acknowledgedPurchaseOwnerForTransactionID:@"paid"]).andReturn(@"installation_uid");
  QNProductCenterManager *manager = [[QNProductCenterManager alloc] initWithUserInfoService:_mockUserInfoService
                             identityManager:_mockIdentityManager localStorage:_mockLocalStorage fallbackService:nil];
  manager.launchingFinished = YES;
  [manager setApiClient:_mockClient];
  [manager setValue:@(QONLaunchModeSubscriptionManagement) forKey:@"launchMode"];
  id store = OCMClassMock([QNStoreKitService class]);
  [manager setValue:store forKey:@"storeKitService"];
  OCMReject([store receipt:OCMOCK_ANY]);
  SKPaymentTransaction *transaction = OCMClassMock([SKPaymentTransaction class]);
  OCMStub([transaction transactionIdentifier]).andReturn(@"paid");
  OCMStub([transaction transactionState]).andReturn(SKPaymentTransactionStatePurchased);
  SKProduct *product = OCMClassMock([SKProduct class]);
  OCMStub([product productIdentifier]).andReturn(@"example");
  [manager handlePurchasedTransaction:transaction forProduct:product];
  [self waitForIdentityCallbacks];
  [self waitForIdentityCallbacks];
  XCTAssertEqualObjects([manager valueForKey:@"transactionOwnerUIDs"][@"paid"], @"installation_uid");
  OCMVerify(never(), [store finishTransaction:transaction]);
  OCMVerify(never(), [_mockClient launchRequest:QONRequestTriggerActualizePermissions completion:OCMOCK_ANY]);

  activeUID = @"installation_uid";
  NSDictionary *access = @{@"success": @YES, @"data": @{
    @"uid": @"installation_uid", @"timestamp": @1, @"permissions": @[]
  }};
  OCMExpect(([_mockClient launchRequest:QONRequestTriggerActualizePermissions
                          completion:[OCMArg invokeBlockWithArgs:access, [NSNull null], nil]]));
  XCTestExpectation *finished = [[XCTestExpectation alloc] initWithDescription:@"The original owner's verified access finishes the transaction"];
  OCMExpect([store finishTransaction:transaction]).andDo(^(NSInvocation *invocation) {
    [finished fulfill];
  });
  [manager handlePurchasedTransaction:transaction forProduct:product];
  XCTAssertEqual([XCTWaiter waitForExpectations:@[finished] timeout:1], XCTWaiterResultCompleted);
  OCMVerifyAll(_mockClient);
  OCMVerifyAll(store);
  [store stopMocking];
}

- (void)testDeferredRestoreReplayFinishesWithoutAnAdditionalStoreKitUpdate {
  [self assertLiveStoreKitPurchaseAfterRetryAfter:@"120" retryIsThrottled:NO restored:YES];
}

- (void)assertLiveStoreKitPurchaseAfterRetryAfter:(NSString *)retryAfter retryIsThrottled:(BOOL)retryIsThrottled
                                        restored:(BOOL)restored {
  id store = OCMClassMock([QNStoreKitService class]);
  [_manager setValue:store forKey:@"storeKitService"];
  [_manager setValue:@(QONLaunchModeSubscriptionManagement) forKey:@"launchMode"];
  _manager.launchingFinished = YES;
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"installation_uid");
  OCMStub(([store receipt:[OCMArg invokeBlockWithArgs:@"synthetic-receipt", nil]]));
  QNAPIClient *client = [QNAPIClient new];
  client.localStorage = _mockLocalStorage;
  [client setBaseURL:@"https://example.test/"];
  [client setUserID:@"installation_uid"];
  id session = OCMClassMock([NSURLSession class]);
  client.session = session;
  [_manager setApiClient:client];
  __block NSData *archive;
  OCMStub([_mockLocalStorage loadObjectForKey:kKeyQUserDefaultsStoredPurchasesRequests]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSData *value = archive;
    [invocation setReturnValue:&value];
  });
  OCMStub([_mockLocalStorage storeObject:OCMOCK_ANY forKey:kKeyQUserDefaultsStoredPurchasesRequests]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSData *value;
    [invocation getArgument:&value atIndex:2];
    archive = value;
  });
  id transport = OCMPartialMock(client);
  NSString *retryDeadlineKey = @"com.qonversion.keys.purchaseRetryDeadlines";
  __block NSDictionary *retryDeadlines;
  OCMStub([_mockLocalStorage loadObjectForKey:retryDeadlineKey]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSDictionary *value = retryDeadlines;
    [invocation setReturnValue:&value];
  });
  OCMStub([_mockLocalStorage storeObject:OCMOCK_ANY forKey:retryDeadlineKey]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSDictionary *value;
    [invocation getArgument:&value atIndex:2];
    retryDeadlines = value;
  });
  __block NSDate *clock = [NSDate dateWithTimeIntervalSince1970:1000];
  OCMStub([transport purchaseRetryDate]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSDate *value = clock;
    [invocation setReturnValue:&value];
  });
  __block dispatch_block_t scheduledRetry;
  __block NSTimeInterval scheduledDelay;
  OCMStub([transport schedulePurchaseRetry:OCMOCK_ANY afterDelay:0]).ignoringNonObjectArgs().andDo(^(NSInvocation *invocation) {
    __unsafe_unretained dispatch_block_t retry;
    [invocation getArgument:&retry atIndex:2];
    scheduledRetry = [retry copy];
    [invocation getArgument:&scheduledDelay atIndex:3];
  });
  __block NSUInteger sends = 0;
  __block NSURL *purchaseURL;
  __block void (^networkReply)(NSData *, NSURLResponse *, NSError *);
  OCMStub([session dataTaskWithRequest:OCMOCK_ANY completionHandler:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSURLRequest *request;
    [invocation getArgument:&request atIndex:2];
    purchaseURL = request.URL;
    NSDictionary *wire = [NSJSONSerialization JSONObjectWithData:request.HTTPBody options:0 error:nil];
    XCTAssertEqualObjects(wire[@"q_uid"], @"installation_uid");
    XCTAssertEqualObjects(wire[@"purchase"][@"transaction_id"], @"paid");
    __unsafe_unretained void (^reply)(NSData *, NSURLResponse *, NSError *);
    [invocation getArgument:&reply atIndex:3];
    networkReply = [reply copy];
    sends++;
  });
  SKPaymentTransaction *transaction = OCMClassMock([SKPaymentTransaction class]);
  SKPayment *payment = OCMClassMock([SKPayment class]);
  OCMStub([payment productIdentifier]).andReturn(@"example");
  OCMStub([transaction payment]).andReturn(payment);
  OCMStub([transaction transactionState]).andReturn(restored ? SKPaymentTransactionStateRestored : SKPaymentTransactionStatePurchased);
  OCMStub([transaction transactionIdentifier]).andReturn(@"paid");
  SKProduct *product = OCMClassMock([SKProduct class]);
  OCMStub([product productIdentifier]).andReturn(@"example");
  OCMStub([store unfinishedTransactionWithID:@"paid"]).andReturn(transaction);
  OCMStub([store productAt:@"example"]).andReturn(product);
  BOOL retriesAutomatically = retryAfter.doubleValue <= 60;
  BOOL shouldFinish = retriesAutomatically && !retryIsThrottled;
  __block NSUInteger callbacks = 0;
  NSMutableDictionary *buyers = [_manager valueForKey:@"purchasingBlocks"];
  buyers[@"example"] = [^(QONPurchaseResult *result) {
    if (shouldFinish) {
      XCTAssertTrue(result.isSuccessful);
    } else {
      XCTAssertEqual(result.error.code, QONErrorCodeApiRateLimitExceeded);
    }
    callbacks++;
  } copy];
  [_manager handlePurchasedTransaction:transaction forProduct:product];
  [self waitForIdentityCallbacks];
  XCTAssertEqual(sends, 1u);
  XCTAssertNotNil(networkReply);
  NSHTTPURLResponse *throttled = [[NSHTTPURLResponse alloc] initWithURL:purchaseURL statusCode:429
    HTTPVersion:@"HTTP/1.1" headerFields:@{@"Retry-After": retryAfter}];
  if (networkReply) {
    networkReply(nil, throttled, nil);
  }
  [client processStorePurchasesRequests];
  [self waitForIdentityCallbacks];
  OCMVerify(never(), [store finishTransaction:transaction]);
  XCTAssertEqual(callbacks, (retriesAutomatically || restored) ? 0u : 1u);
  XCTAssertEqual(sends, 1u);
  NSTimeInterval deadlineDelay = MIN(retryAfter.doubleValue, [NSDate.distantFuture timeIntervalSinceDate:clock]);
  XCTAssertEqualObjects(retryDeadlines[@"paid"], [clock dateByAddingTimeInterval:deadlineDelay]);
  XCTAssertNotNil(scheduledRetry);
  XCTAssertEqual(scheduledDelay, MIN(retryAfter.doubleValue, 24 * 60 * 60));
  NSDictionary *verifiedAccess = @{@"success": @YES, @"data": @{
    @"uid": @"installation_uid", @"timestamp": @1, @"permissions": @[@{@"id": @"confirmed", @"active": @YES}]
  }};
  NSData *accepted = [NSJSONSerialization dataWithJSONObject:verifiedAccess options:0 error:nil];
  NSHTTPURLResponse *ok = [[NSHTTPURLResponse alloc] initWithURL:purchaseURL statusCode:200 HTTPVersion:@"HTTP/1.1" headerFields:nil];
  if (retriesAutomatically && scheduledRetry) {
    dispatch_block_t retry = scheduledRetry;
    scheduledRetry = nil;
    clock = [clock dateByAddingTimeInterval:5];
    retry();
    XCTAssertEqual(sends, 2u);
    if (retryIsThrottled) {
      networkReply(nil, throttled, nil);
      [client processStorePurchasesRequests];
      XCTAssertNotNil(scheduledRetry);
      XCTAssertEqual(scheduledDelay, 5);
      XCTAssertEqual(sends, 2u);
    } else {
      networkReply(accepted, ok, nil);
    }
  }
  [self waitForIdentityCallbacks];
  XCTAssertEqual(callbacks, restored ? 0u : 1u);
  if (shouldFinish) {
    OCMVerify(times(1), [store finishTransaction:transaction]);
    XCTAssertNil([client storedPurchaseOwnerForTransactionId:@"paid"]);
  } else {
    OCMVerify(never(), [store finishTransaction:transaction]);
    XCTAssertEqualObjects([client storedPurchaseOwnerForTransactionId:@"paid"], @"installation_uid");
    if (retryAfter.doubleValue > 120) {
      [_manager handlePurchasedTransaction:transaction forProduct:product];
      [self waitForIdentityCallbacks];
      [self waitForIdentityCallbacks];
    }
    XCTAssertEqual(sends, retriesAutomatically ? 2u : 1u);
    if ((retryIsThrottled || retryAfter.doubleValue == 120) && scheduledRetry) {
      OCMExpect(([transport launchRequest:QONRequestTriggerActualizePermissions
                                completion:[OCMArg invokeBlockWithArgs:verifiedAccess, [NSNull null], nil]]));
      clock = [clock dateByAddingTimeInterval:retryAfter.doubleValue];
      scheduledRetry();
      XCTAssertEqual(sends, retriesAutomatically ? 3u : 2u);
      networkReply(accepted, ok, nil);
      [self waitForIdentityCallbacks];
      [self waitForIdentityCallbacks];
      [self waitForIdentityCallbacks];
      OCMVerify(times(1), [store finishTransaction:transaction]);
      OCMVerifyAll(transport);
      XCTAssertTrue(_manager.launchResult.entitlements[@"confirmed"].isActive);
      XCTAssertNil([client storedPurchaseOwnerForTransactionId:@"paid"]);
      XCTAssertNil(retryDeadlines[@"paid"]);
      XCTAssertEqual(callbacks, restored ? 0u : 1u);
    }
  }
  [transport stopMocking];
  [session stopMocking];
  [store stopMocking];
}

- (void)testStoreKit2RenewalKeepsTheOriginalOwnerAfterTheTemporaryPaymentAliasIsCleared {
  id store = OCMClassMock([QNStoreKitService class]);
  [_manager setValue:store forKey:@"storeKitService"];
  [_manager setValue:@(QONLaunchModeSubscriptionManagement) forKey:@"launchMode"];
  [_manager setApiClient:_mockClient];
  _manager.launchingFinished = YES;
  __block NSString *activeUID = @"purchasing_uid";
  OCMStub([_mockUserInfoService obtainUserID]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSString *value = activeUID;
    [invocation setReturnValue:&value];
  });
  OCMStub(([store receipt:[OCMArg invokeBlockWithArgs:@"synthetic-receipt", nil]]));
  NSUUID *token = NSUUID.UUID;
  NSString *key = [token.UUIDString stringByAppendingString:@":example"];
  [_manager setValue:[@{key: @{ @"uid": @"purchasing_uid", @"keys": @[key] }} mutableCopy] forKey:@"paymentOwners"];
  SKPayment *payment = OCMClassMock([SKPayment class]);
  OCMStub([payment applicationUsername]).andReturn(token.UUIDString);
  SKPaymentTransaction *original = OCMClassMock([SKPaymentTransaction class]);
  OCMStub([original payment]).andReturn(payment);
  OCMStub([original transactionState]).andReturn(SKPaymentTransactionStatePurchased);
  OCMStub([original transactionIdentifier]).andReturn(@"original");
  SKProduct *product = OCMClassMock([SKProduct class]);
  OCMStub([product productIdentifier]).andReturn(@"example");
  NSDictionary *accepted = @{@"success": @YES, @"data": @{@"uid": @"purchasing_uid", @"timestamp": @1, @"permissions": @[]}};
  OCMExpect(([_mockClient purchaseRequestWith:product transaction:original receipt:@"synthetic-receipt" purchaseOptions:nil
                         userID:@"purchasing_uid" requestTrigger:QONRequestTriggerPurchase
                     completion:[OCMArg invokeBlockWithArgs:accepted, [NSNull null], nil]]));
  OCMExpect([store finishTransaction:original]);
  [_manager handlePurchasedTransaction:original forProduct:product];
  [self waitForIdentityCallbacks];
  [self waitForIdentityCallbacks];
  NSDictionary *payments = [_manager valueForKey:@"paymentOwners"];
  XCTAssertNil(payments[key]);
  [_manager handleRemovedTransactions:@[original]];
  [self logoutWithPendingIdentity];
  activeUID = @"replacement_uid";

  QONStoreKit2PurchaseModel *renewal = [QONStoreKit2PurchaseModel new];
  renewal.transactionId = @"renewal";
  renewal.originalTransactionId = @"original";
  renewal.productId = @"example";
  renewal.appAccountToken = token;
  OCMExpect(([_mockClient handlePurchase:renewal receipt:@"synthetic-receipt" userID:@"purchasing_uid"
                           requestTrigger:QONRequestTriggerHandleStoreKit2Transactions
                               completion:[OCMArg invokeBlockWithArgs:accepted, [NSNull null], nil]]));
  XCTestExpectation *completed = [self expectationWithDescription:@"Renewal confirmed for the original owner"];
  [_manager handlePurchases:@[renewal] completion:^(BOOL success, NSError *error) {
    XCTAssertTrue(success);
    XCTAssertNil(error);
    [completed fulfill];
  }];
  [self waitForExpectationsWithTimeout:1 handler:nil];
  NSDictionary *owners = [_manager valueForKey:@"transactionOwnerUIDs"];
  XCTAssertEqualObjects(owners[@"renewal"], @"purchasing_uid");
  OCMVerifyAll(_mockClient);
  OCMVerifyAll(store);
  [store stopMocking];
}

- (void)testStoreKit2UsesTheOwnerSavedForTheOriginalStoreKitPaymentToken {
  id store = OCMClassMock([QNStoreKitService class]);
  [_manager setValue:store forKey:@"storeKitService"];
  [_manager setApiClient:_mockClient];
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"current_uid");
  OCMStub(([store receipt:[OCMArg invokeBlockWithArgs:@"synthetic-receipt", nil]]));
  NSUUID *token = NSUUID.UUID;
  NSString *key = [token.UUIDString stringByAppendingString:@":example"];
  [_manager setValue:[@{key: @{ @"uid": @"purchasing_uid", @"keys": @[key] }} mutableCopy] forKey:@"paymentOwners"];
  QONStoreKit2PurchaseModel *model = [QONStoreKit2PurchaseModel new];
  model.transactionId = @"first-delivery";
  model.productId = @"example";
  model.appAccountToken = token;
  OCMStub([_mockClient storedPurchaseOwnerForTransactionId:model.transactionId]).andReturn(@"current_uid");
  OCMExpect([_mockLocalStorage storeObject:@{model.transactionId: @"purchasing_uid"} forKey:@"qonversion.storekit.transaction.owners"]);
  NSDictionary *accepted = @{@"success": @YES, @"data": @{@"uid": @"purchasing_uid"}};
  OCMExpect(([_mockClient handlePurchase:model receipt:@"synthetic-receipt" userID:@"purchasing_uid"
                           requestTrigger:QONRequestTriggerHandleStoreKit2Transactions
                               completion:[OCMArg invokeBlockWithArgs:accepted, [NSNull null], nil]]));
  XCTestExpectation *completed = [self expectationWithDescription:@"StoreKit 2 confirmed the purchasing owner"];
  [_manager handlePurchases:@[model] completion:^(BOOL success, NSError *error) {
    XCTAssertTrue(success);
    XCTAssertNil(error);
    [completed fulfill];
  }];
  [self waitForExpectationsWithTimeout:1 handler:nil];
  OCMVerifyAll(_mockClient);
  OCMVerifyAll(_mockLocalStorage);
  [store stopMocking];
}

- (void)testStoreKit2KeepsTheFirstSubmissionOwnerWhenReceiptsFinishInReverseOrder {
  id store = OCMClassMock([QNStoreKitService class]);
  [_manager setValue:store forKey:@"storeKitService"];
  [_manager setApiClient:_mockClient];
  __block NSString *activeUID = @"first_uid";
  OCMStub([_mockUserInfoService obtainUserID]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSString *value = activeUID;
    [invocation setReturnValue:&value];
  });
  NSMutableArray<QNStoreKitServiceReceiptFetchWithReceiptCompletionHandler> *receiptReplies = [NSMutableArray new];
  OCMStub([store receipt:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained QNStoreKitServiceReceiptFetchWithReceiptCompletionHandler reply;
    [invocation getArgument:&reply atIndex:2];
    [receiptReplies addObject:[reply copy]];
  });
  QONStoreKit2PurchaseModel *model = [QONStoreKit2PurchaseModel new];
  model.transactionId = @"same-storekit2-transaction";
  NSMutableArray<NSString *> *submittedOwners = [NSMutableArray new];
  NSMutableArray<QNAPIClientDictCompletionHandler> *replies = [NSMutableArray new];
  OCMStub([_mockClient handlePurchase:model receipt:OCMOCK_ANY userID:OCMOCK_ANY
                       requestTrigger:QONRequestTriggerHandleStoreKit2Transactions completion:OCMOCK_ANY])
    .andDo(^(NSInvocation *invocation) {
      __unsafe_unretained NSString *owner;
      [invocation getArgument:&owner atIndex:4];
      __unsafe_unretained QNAPIClientDictCompletionHandler reply;
      [invocation getArgument:&reply atIndex:6];
      [submittedOwners addObject:owner];
      [replies addObject:[reply copy]];
    });
  QONStoreKit2PurchaseSubmission firstSubmission = [_manager beginStoreKit2Submission];
  activeUID = @"later_uid";
  firstSubmission(@[model], nil);
  XCTAssertNil([_manager valueForKey:@"transactionOwnerUIDs"][model.transactionId]);
  [_manager handlePurchases:@[model] completion:nil];
  XCTAssertEqual(receiptReplies.count, 2u);
  if (receiptReplies.count == 2) {
    receiptReplies[1](@"later-receipt");
    receiptReplies[0](@"first-receipt");
  }
  XCTAssertEqualObjects(submittedOwners, (@[@"first_uid", @"first_uid"]));
  XCTAssertNil([_manager valueForKey:@"transactionOwnerUIDs"][model.transactionId]);
  XCTAssertEqual(replies.count, 2u);
  NSError *rejected = [NSError errorWithDomain:QonversionErrorDomain code:403 userInfo:nil];
  for (QNAPIClientDictCompletionHandler reply in [replies copy]) {
    reply(nil, rejected);
  }
  [self waitForIdentityCallbacks];
  XCTAssertNil([_manager valueForKey:@"transactionOwnerUIDs"][model.transactionId]);

  [_manager handlePurchases:@[model] completion:nil];
  XCTAssertEqual(receiptReplies.count, 3u);
  if (receiptReplies.count == 3) {
    receiptReplies[2](@"retry-receipt");
  }
  XCTAssertEqual(submittedOwners.count, 3u);
  XCTAssertEqualObjects(submittedOwners.lastObject, @"later_uid");
  if (replies.count == 3) {
    replies[2](@{@"success": @YES, @"data": @{@"uid": @"later_uid"}}, nil);
  }
  [self waitForIdentityCallbacks];
  XCTAssertEqualObjects([_manager valueForKey:@"transactionOwnerUIDs"][model.transactionId], @"later_uid");
  [store stopMocking];
}

- (void)testStoreKit2RedeliveryAfterRestartKeepsTheProvisionalSubmissionOwner {
  id store = OCMClassMock([QNStoreKitService class]);
  [_manager setValue:store forKey:@"storeKitService"];
  [_manager setApiClient:_mockClient];
  __block NSString *activeUID = @"original_uid";
  OCMStub([_mockUserInfoService obtainUserID]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSString *value = activeUID;
    [invocation setReturnValue:&value];
  });
  NSString *provisionalKey = @"qonversion.storekit2.provisional.owners";
  __block NSDictionary *provisionalOwners;
  OCMStub([_mockLocalStorage loadObjectForKey:provisionalKey]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSDictionary *value = provisionalOwners;
    [invocation setReturnValue:&value];
  });
  OCMStub([_mockLocalStorage storeObject:OCMOCK_ANY forKey:provisionalKey]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSDictionary *value;
    [invocation getArgument:&value atIndex:2];
    provisionalOwners = [value copy];
  });
  __block NSUInteger receiptAttempts = 0;
  OCMStub([store receipt:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    receiptAttempts++;
    if (receiptAttempts == 2) {
      __unsafe_unretained QNStoreKitServiceReceiptFetchWithReceiptCompletionHandler reply;
      [invocation getArgument:&reply atIndex:2];
      reply(@"new-receipt");
    }
  });
  QONStoreKit2PurchaseModel *model = [QONStoreKit2PurchaseModel new];
  model.transactionId = @"restart-before-receipt";
  [_manager handlePurchases:@[model] completion:nil];
  XCTAssertEqual(receiptAttempts, 1u);
  XCTAssertEqualObjects(provisionalOwners[model.transactionId], @"original_uid");
  XCTAssertNil([_manager valueForKey:@"transactionOwnerUIDs"][model.transactionId]);

  activeUID = @"replacement_uid";
  QNProductCenterManager *restarted = [[QNProductCenterManager alloc] initWithUserInfoService:_mockUserInfoService
                             identityManager:_mockIdentityManager localStorage:_mockLocalStorage fallbackService:nil];
  [restarted setApiClient:_mockClient];
  [restarted setValue:store forKey:@"storeKitService"];
  NSDictionary *accepted = @{@"success": @YES, @"data": @{@"uid": @"original_uid"}};
  OCMExpect(([_mockClient handlePurchase:model receipt:@"new-receipt" userID:@"original_uid"
                           requestTrigger:QONRequestTriggerHandleStoreKit2Transactions
                               completion:[OCMArg invokeBlockWithArgs:accepted, [NSNull null], nil]]));
  XCTestExpectation *completed = [[XCTestExpectation alloc] initWithDescription:@"The restarted submission confirms its original owner"];
  [restarted handlePurchases:@[model] completion:^(BOOL success, NSError *error) {
    XCTAssertTrue(success);
    XCTAssertNil(error);
    [completed fulfill];
  }];
  XCTAssertEqual([XCTWaiter waitForExpectations:@[completed] timeout:1], XCTWaiterResultCompleted);
  XCTAssertEqualObjects([restarted valueForKey:@"transactionOwnerUIDs"][model.transactionId], @"original_uid");
  XCTAssertNil(provisionalOwners[model.transactionId]);
  OCMVerifyAll(_mockClient);
  [store stopMocking];
}

- (void)testStoreKit2BatchReportsFailureAfterAllTransactionsComplete {
  id store = OCMClassMock([QNStoreKitService class]);
  [_manager setValue:store forKey:@"storeKitService"];
  [_manager setApiClient:_mockClient];
  __block NSString *activeUID = @"installation_uid";
  OCMStub([_mockUserInfoService obtainUserID]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSString *value = activeUID;
    [invocation setReturnValue:&value];
  });
  OCMStub(([store receipt:[OCMArg invokeBlockWithArgs:@"synthetic-receipt", nil]]));
  QONStoreKit2PurchaseModel *first = [QONStoreKit2PurchaseModel new];
  QONStoreKit2PurchaseModel *second = [QONStoreKit2PurchaseModel new];
  first.transactionId = @"retained-purchase";
  second.transactionId = @"other-transaction";
  __block NSString *archivedOwner;
  OCMStub([_mockClient storedPurchaseOwnerForTransactionId:first.transactionId]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSString *value = archivedOwner;
    [invocation setReturnValue:&value];
  });
  NSMutableArray<NSString *> *submittedOwners = [NSMutableArray new];
  NSMutableArray<QNAPIClientDictCompletionHandler> *replies = [NSMutableArray new];
  OCMStub([_mockClient handlePurchase:OCMOCK_ANY receipt:@"synthetic-receipt" userID:OCMOCK_ANY
                       requestTrigger:QONRequestTriggerHandleStoreKit2Transactions completion:OCMOCK_ANY])
    .andDo(^(NSInvocation *invocation) {
      __unsafe_unretained NSString *owner;
      __unsafe_unretained QNAPIClientDictCompletionHandler block;
      [invocation getArgument:&owner atIndex:4];
      [invocation getArgument:&block atIndex:6];
      [submittedOwners addObject:owner];
      [replies addObject:[block copy]];
    });
  NSError *offline = [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorNotConnectedToInternet userInfo:nil];
  XCTestExpectation *completed = [[XCTestExpectation alloc] initWithDescription:@"Both StoreKit 2 transactions completed"];
  XCTestExpectation *early = [[XCTestExpectation alloc] initWithDescription:@"Batch stays open while a reply is pending"];
  early.inverted = YES;
  __block BOOL secondReplyReleased = NO;
  __block NSUInteger callbacks = 0;
  [_manager handlePurchases:@[first, second] completion:^(BOOL success, NSError *error) {
    XCTAssertFalse(success);
    XCTAssertEqualObjects(error, offline);
    if (!secondReplyReleased) {
      [early fulfill];
    }
    callbacks++;
    [completed fulfill];
  }];
  XCTAssertEqual(replies.count, 2u);
  if (replies.count == 2) {
    archivedOwner = @"installation_uid";
    replies[0](nil, offline);
    XCTAssertEqual([XCTWaiter waitForExpectations:@[early] timeout:0.05], XCTWaiterResultCompleted);
    XCTAssertEqual(callbacks, 0u);
    secondReplyReleased = YES;
    replies[1](@{@"success": @YES, @"data": @{@"uid": @"installation_uid"}}, nil);
  }
  XCTAssertEqual([XCTWaiter waitForExpectations:@[completed] timeout:1], XCTWaiterResultCompleted);
  XCTAssertEqual(callbacks, 1u);
  XCTAssertNil([_manager valueForKey:@"transactionOwnerUIDs"][first.transactionId]);
  XCTAssertEqualObjects([_manager valueForKey:@"transactionOwnerUIDs"][second.transactionId], @"installation_uid");
  activeUID = @"replacement_uid";
  [_manager handlePurchases:@[first] completion:nil];
  XCTAssertEqual(submittedOwners.count, 3u);
  XCTAssertEqualObjects(submittedOwners.lastObject, @"installation_uid");
  [store stopMocking];
}

- (void)testAutomaticAppStorePromotionRecordsOwnershipBeforeEnqueue {
  [self assertAppStorePromotionRecordsOwnershipBeforeEnqueueWithUsername:nil];
}

- (void)testAutomaticPromotionDoesNotEnqueueASecondPaymentForAPendingProduct {
  _manager.launchingFinished = YES;
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"installation_uid");
  id store = OCMClassMock([QNStoreKitService class]);
  [_manager setValue:store forKey:@"storeKitService"];
  SKProduct *storeProduct = OCMClassMock([SKProduct class]);
  OCMStub([storeProduct productIdentifier]).andReturn(@"example");
  OCMStub([store productAt:@"example"]).andReturn(storeProduct);
  OCMExpect([store purchase:@"example" options:nil identityId:OCMOCK_ANY]).andReturn(storeProduct);
  QONProduct *product = [QONProduct new];
  product.storeID = @"example";
  [_manager purchaseWithResult:product options:nil completion:^(QONPurchaseResult *result) {}];
  XCTAssertNotNil([[_manager valueForKey:@"pendingPurchaseScopes"] objectForKey:@"example"]);
  SKPayment *promotion = OCMClassMock([SKPayment class]);
  OCMReject([store enqueuePayment:OCMOCK_ANY forProduct:storeProduct queue:_mockPaymentQueue]);
  XCTAssertFalse([(id<QNStoreKitServiceDelegate>)_manager paymentQueue:_mockPaymentQueue
                                                shouldAddStorePayment:promotion forProduct:storeProduct]);
  OCMVerifyAll(store);
  [store stopMocking];
}

- (void)testAutomaticAppStorePromotionWaitsForIdentifyBeforeRecordingTheOwner {
  _manager.launchingFinished = YES;
  [_manager setApiClient:_mockClient];
  __block NSString *activeUID = @"previous_uid";
  OCMStub([_mockUserInfoService obtainUserID]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSString *value = activeUID;
    [invocation setReturnValue:&value];
  });
  OCMStub([_mockUserInfoService storeIdentity:@"linked_uid"]).andDo(^(NSInvocation *invocation) {
    activeUID = @"linked_uid";
  });
  OCMStub(([_mockIdentityManager identify:@"login"
                               completion:[OCMArg invokeBlockWithArgs:@"linked_uid", [NSNull null], nil]]));
  __block QNAPIClientDictCompletionHandler identifyReply;
  OCMStub([_mockClient launchRequest:QONRequestTriggerIdentify completion:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained QNAPIClientDictCompletionHandler reply;
    [invocation getArgument:&reply atIndex:3];
    identifyReply = [reply copy];
  });
  id store = OCMClassMock([QNStoreKitService class]);
  [_manager setValue:store forKey:@"storeKitService"];
  SKProduct *product = OCMClassMock([SKProduct class]);
  OCMStub([product productIdentifier]).andReturn(@"promo");
  NSUUID *token = NSUUID.UUID;
  SKPayment *original = OCMClassMock([SKPayment class]);
  SKMutablePayment *copy = OCMClassMock([SKMutablePayment class]);
  OCMStub([original mutableCopy]).andReturn(copy);
  OCMStub([copy applicationUsername]).andReturn(token.UUIDString);
  __block NSUInteger enqueued = 0;
  OCMStub([store enqueuePayment:copy forProduct:product queue:_mockPaymentQueue]).andDo(^(NSInvocation *invocation) {
    enqueued++;
    NSString *key = [token.UUIDString stringByAppendingString:@":promo"];
    NSDictionary *owners = [self.manager valueForKey:@"paymentOwners"];
    XCTAssertEqualObjects(owners[key][@"uid"], @"linked_uid");
  });

  [_manager identify:@"login" completion:nil];
  XCTAssertFalse([(id<QNStoreKitServiceDelegate>)_manager paymentQueue:_mockPaymentQueue
                                                 shouldAddStorePayment:original forProduct:product]);
  [self waitForIdentityCallbacks];
  XCTAssertEqual(enqueued, 0u);
  XCTAssertEqual([[_manager valueForKey:@"paymentOwners"] count], 0u);
  XCTAssertNotNil(identifyReply);
  if (identifyReply) {
    identifyReply(@{@"success": @YES, @"data": @{@"uid": @"linked_uid", @"timestamp": @2, @"permissions": @[]}}, nil);
  }
  [self waitForIdentityCallbacks];
  XCTAssertEqual(enqueued, 1u);
  [store stopMocking];
}

- (void)testDelegatedAppStorePromotionReturnsTheIdentifyErrorWithoutEnqueueing {
  _manager.launchingFinished = YES;
  [_manager setApiClient:_mockClient];
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"previous_uid");
  NSError *identityError = [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorNotConnectedToInternet userInfo:nil];
  OCMStub(([_mockIdentityManager identify:@"login"
                               completion:[OCMArg invokeBlockWithArgs:[NSNull null], identityError, nil]]));
  id store = OCMClassMock([QNStoreKitService class]);
  [_manager setValue:store forKey:@"storeKitService"];
  id delegate = OCMProtocolMock(@protocol(QONPromoPurchasesDelegate));
  [_manager setPromoPurchasesDelegate:delegate];
  SKProduct *product = OCMClassMock([SKProduct class]);
  OCMStub([product productIdentifier]).andReturn(@"promo");
  SKPayment *payment = OCMClassMock([SKPayment class]);
  OCMReject([store enqueuePayment:OCMOCK_ANY forProduct:product queue:_mockPaymentQueue]);
  XCTestExpectation *completed = [self expectationWithDescription:@"The purchase callback receives the identity failure"];
  QONPurchaseCompletionHandler completion = ^(NSDictionary *entitlements, NSError *error, BOOL cancelled) {
    XCTAssertEqualObjects(error, identityError);
    XCTAssertFalse(cancelled);
    XCTAssertEqual(entitlements.count, 0u);
    [completed fulfill];
  };
  OCMStub(([delegate shouldPurchasePromoProductWithIdentifier:@"promo"
      executionBlock:[OCMArg invokeBlockWithArgs:completion, nil]]));
  [_manager identify:@"login" completion:nil];
  XCTAssertFalse([(id<QNStoreKitServiceDelegate>)_manager paymentQueue:_mockPaymentQueue
                                                 shouldAddStorePayment:payment forProduct:product]);
  XCTAssertEqual([XCTWaiter waitForExpectations:@[completed] timeout:1], XCTWaiterResultCompleted);
  XCTAssertEqual([[_manager valueForKey:@"paymentOwners"] count], 0u);
  OCMVerifyAll(store);
  [store stopMocking];
}

- (void)testUnsignedAppStorePromotionReplacesANonPersistentUsernameWithAUUID {
  [self assertAppStorePromotionRecordsOwnershipBeforeEnqueueWithUsername:@"legacy-username"];
}

- (void)testUnsignedAppStorePromotionKeepsAReusedTokenWithItsPreviousOwner {
  [self assertAppStorePromotionRecordsOwnershipBeforeEnqueueWithUsername:NSUUID.UUID.UUIDString previousOwner:@"previous_uid"];
}

- (void)assertAppStorePromotionRecordsOwnershipBeforeEnqueueWithUsername:(NSString *)username {
  [self assertAppStorePromotionRecordsOwnershipBeforeEnqueueWithUsername:username previousOwner:nil];
}

- (void)assertAppStorePromotionRecordsOwnershipBeforeEnqueueWithUsername:(NSString *)username previousOwner:(NSString *)previousOwner {
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"installation_uid");
  id store = OCMClassMock([QNStoreKitService class]);
  [_manager setValue:store forKey:@"storeKitService"];
  SKPaymentQueue *queue = _mockPaymentQueue;
  SKProduct *product = OCMClassMock([SKProduct class]);
  OCMStub([product productIdentifier]).andReturn(@"promo");
  SKPayment *original = OCMClassMock([SKPayment class]);
  SKMutablePayment *copy = OCMClassMock([SKMutablePayment class]);
  OCMStub([original mutableCopy]).andReturn(copy);
  __block NSString *token = username;
  OCMStub([copy setApplicationUsername:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSString *value;
    [invocation getArgument:&value atIndex:2];
    token = [value copy];
  });
  OCMStub([copy applicationUsername]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSString *value = token;
    [invocation setReturnValue:&value];
  });
  NSString *previousKey = [username stringByAppendingString:@":promo"];
  if (previousOwner) {
    [_manager setValue:[@{previousKey: @{@"uid": previousOwner, @"keys": @[previousKey]}} mutableCopy]
                forKey:@"paymentOwners"];
  }
  __block NSDictionary *payments;
  OCMStub([_mockLocalStorage storeObject:OCMOCK_ANY forKey:@"qonversion.storekit.payment.owners"]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSDictionary *value;
    [invocation getArgument:&value atIndex:2];
    payments = value;
  });
  OCMExpect([store enqueuePayment:copy forProduct:product queue:queue]).andDo(^(NSInvocation *invocation) {
    XCTAssertNotNil([[NSUUID alloc] initWithUUIDString:token]);
    XCTAssertEqualObjects(payments[[token stringByAppendingString:@":promo"]][@"uid"], @"installation_uid");
    if (previousOwner) {
      XCTAssertNotEqualObjects(token, username);
      XCTAssertEqualObjects(payments[previousKey][@"uid"], previousOwner);
    }
  });
  BOOL automaticallyEnqueued = [(id<QNStoreKitServiceDelegate>)_manager paymentQueue:queue shouldAddStorePayment:original forProduct:product];
  XCTAssertFalse(automaticallyEnqueued);
  OCMVerifyAll(store);
  [store stopMocking];
}

- (void)testSignedAppStorePromotionCannotReplaceAnUnsettledOwnersNonce {
  if (@available(iOS 12.2, *)) {
    OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"installation_uid");
    id store = OCMClassMock([QNStoreKitService class]);
    [_manager setValue:store forKey:@"storeKitService"];
    SKProduct *product = OCMClassMock([SKProduct class]);
    OCMStub([product productIdentifier]).andReturn(@"promo");
    NSUUID *nonce = NSUUID.UUID;
    SKPaymentDiscount *discount = OCMClassMock([SKPaymentDiscount class]);
    OCMStub([discount nonce]).andReturn(nonce);
    SKPayment *original = OCMClassMock([SKPayment class]);
    SKMutablePayment *copy = OCMClassMock([SKMutablePayment class]);
    OCMStub([original mutableCopy]).andReturn(copy);
    OCMStub([copy paymentDiscount]).andReturn(discount);
    NSString *key = [nonce.UUIDString stringByAppendingString:@":promo"];
    [_manager setValue:[@{key: @{@"uid": @"previous_uid", @"keys": @[key]}} mutableCopy] forKey:@"paymentOwners"];
    OCMReject([store enqueuePayment:copy forProduct:product queue:_mockPaymentQueue]);
    XCTAssertFalse([(id<QNStoreKitServiceDelegate>)_manager paymentQueue:_mockPaymentQueue
                                                   shouldAddStorePayment:original forProduct:product]);
    XCTAssertEqualObjects([_manager valueForKey:@"paymentOwners"][key][@"uid"], @"previous_uid");
    OCMVerifyAll(store);
    [store stopMocking];
  }
}

- (void)testReconstructedSdkSignedPromotionUsesTheOriginalSigningUuid {
  [self assertSdkSignedPromotionUsesOriginalTokenAfterRestart:NO changedIdentity:NO];
}

- (void)testSdkSignedPromotionKeepsItsSigningUuidAfterManagerRestart {
  [self assertSdkSignedPromotionUsesOriginalTokenAfterRestart:YES changedIdentity:NO];
}

- (void)testSdkSignedPromotionCannotCrossAnExternalIdentityChangeAfterRestart {
  [self assertSdkSignedPromotionUsesOriginalTokenAfterRestart:YES changedIdentity:YES];
}

- (void)assertSdkSignedPromotionUsesOriginalTokenAfterRestart:(BOOL)restart changedIdentity:(BOOL)changedIdentity {
  if (@available(iOS 12.2, *)) {
    id store = OCMClassMock([QNStoreKitService class]);
    [_manager setValue:store forKey:@"storeKitService"];
    [_manager setApiClient:_mockClient];
    OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"installation_uid");
    __block NSString *externalID = @"login";
    OCMStub([_mockUserInfoService obtainCustomIdentityUserID]).andDo(^(NSInvocation *invocation) {
      __unsafe_unretained NSString *value = externalID;
      [invocation setReturnValue:&value];
    });
    NSString *signedPromoKey = @"qonversion.storekit.signed.promotions";
    __block NSDictionary *savedPromotions;
    OCMStub([_mockLocalStorage loadObjectForKey:signedPromoKey]).andDo(^(NSInvocation *invocation) {
      __unsafe_unretained NSDictionary *value = savedPromotions;
      [invocation setReturnValue:&value];
    });
    OCMStub([_mockLocalStorage storeObject:OCMOCK_ANY forKey:signedPromoKey]).andDo(^(NSInvocation *invocation) {
      __unsafe_unretained NSDictionary *value;
      [invocation getArgument:&value atIndex:2];
      savedPromotions = value;
    });
    OCMStub(([store receipt:[OCMArg invokeBlockWithArgs:@"synthetic-receipt", nil]]));
    SKProductDiscount *discount = OCMClassMock([SKProductDiscount class]);
    OCMStub([discount identifier]).andReturn(@"promo");
    SKProduct *storeProduct = OCMClassMock([SKProduct class]);
    OCMStub([store getLoadedProducts]).andReturn(@[storeProduct]);
    OCMStub([store productAt:@"example"]).andReturn(storeProduct);
    QONProduct *product = [QONProduct new];
    product.storeID = @"example";
    __block NSString *signedToken;
    OCMStub([_mockClient getPromotionalOfferForProduct:product discount:discount userId:@"installation_uid"
                     identityId:OCMOCK_ANY receipt:@"synthetic-receipt" completion:OCMOCK_ANY])
      .andDo(^(NSInvocation *invocation) {
        __unsafe_unretained NSString *token;
        __unsafe_unretained QNAPIClientDictCompletionHandler completion;
        [invocation getArgument:&token atIndex:5];
        [invocation getArgument:&completion atIndex:7];
        signedToken = [token copy];
        NSNumber *milliseconds = @((long long)(NSDate.date.timeIntervalSince1970 * 1000));
        completion(@{
          @"key_identifier": @"key", @"nonce": NSUUID.UUID.UUIDString,
          @"signature": @"example-signature", @"timestamp": milliseconds.stringValue
        }, nil);
      });
    __block QONPromotionalOffer *offer;
    [_manager getPromotionalOfferForProduct:product discount:discount completion:^(QONPromotionalOffer *result, NSError *error) {
      XCTAssertNil(error);
      offer = result;
    }];
    XCTAssertNotNil(offer);
    XCTAssertNotNil([[NSUUID alloc] initWithUUIDString:signedToken]);
    SKPaymentDiscount *signedDiscount = offer.paymentDiscount;
    XCTAssertEqualObjects(savedPromotions[signedDiscount.nonce.UUIDString][@"token"], signedToken);
    SKPaymentDiscount *rebuiltDiscount = [[SKPaymentDiscount alloc] initWithIdentifier:signedDiscount.identifier
                    keyIdentifier:signedDiscount.keyIdentifier nonce:signedDiscount.nonce
                        signature:signedDiscount.signature timestamp:signedDiscount.timestamp];
    QONPromotionalOffer *rebuilt = [[QONPromotionalOffer alloc] initWithProductDiscount:discount paymentDiscount:rebuiltDiscount];
    QONPurchaseOptions *options = [[QONPurchaseOptions alloc] initWithPromoOffer:rebuilt];
    QNProductCenterManager *purchaser = _manager;
    if (restart) {
      if (changedIdentity) {
        externalID = @"replacement";
      }
      purchaser = [[QNProductCenterManager alloc] initWithUserInfoService:_mockUserInfoService
                          identityManager:_mockIdentityManager localStorage:_mockLocalStorage fallbackService:nil];
      [purchaser setApiClient:_mockClient];
      [purchaser setValue:store forKey:@"storeKitService"];
    }
    if (changedIdentity) {
      OCMReject([store purchase:@"example" options:OCMOCK_ANY identityId:OCMOCK_ANY]);
      XCTestExpectation *cancelled = [[XCTestExpectation alloc] initWithDescription:@"The signed offer keeps its original identity"];
      [purchaser purchaseWithResult:product options:options completion:^(QONPurchaseResult *result) {
        XCTAssertEqual(result.error.code, NSURLErrorCancelled);
        [cancelled fulfill];
      }];
      XCTAssertEqual([XCTWaiter waitForExpectations:@[cancelled] timeout:1], XCTWaiterResultCompleted);
    } else {
      OCMExpect([store purchase:@"example" options:options identityId:signedToken]).andReturn(storeProduct);
      [purchaser purchaseWithResult:product options:options completion:^(QONPurchaseResult *result) {}];
    }
    OCMVerifyAll(store);
    [store stopMocking];
  }
}

- (void)testFirstStoreKitDeliveryAfterRestartUsesOwnerSavedAtPaymentCreation {
  [self assertFirstStoreKitDeliveryAfterRestartUsesOwnerWithDiscountNonce:nil];
}

- (void)testThirdPartySignedPurchaseCanRecoverItsOwnerFromTheNonceAlone {
  [self assertFirstStoreKitDeliveryAfterRestartUsesOwnerWithDiscountNonce:NSUUID.UUID];
}

- (void)assertFirstStoreKitDeliveryAfterRestartUsesOwnerWithDiscountNonce:(NSUUID *)discountNonce {
  NSString *key = @"qonversion.storekit.payment.owners";
  __block NSDictionary *payments = nil;
  __block NSDictionary *storedOptions = nil;
  OCMStub([_mockLocalStorage storeObject:OCMOCK_ANY forKey:kKeyQUserDefaultsPurchaseOptions]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSDictionary *value;
    [invocation getArgument:&value atIndex:2];
    storedOptions = [QNKeyedArchiver unarchiveObjectWithData:[QNKeyedArchiver archivedDataWithObject:value]];
  });
  OCMStub([_mockLocalStorage loadObjectForKey:kKeyQUserDefaultsPurchaseOptions]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSDictionary *value = storedOptions;
    [invocation setReturnValue:&value];
  });
  OCMStub([_mockLocalStorage storeObject:OCMOCK_ANY forKey:key]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSDictionary *value;
    [invocation getArgument:&value atIndex:2];
    payments = value;
  });
  OCMStub([_mockLocalStorage loadObjectForKey:key]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSDictionary *value = payments;
    [invocation setReturnValue:&value];
  });
  __block NSString *activeUID = @"original_uid";
  OCMStub([_mockUserInfoService obtainUserID]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSString *value = activeUID;
    [invocation setReturnValue:&value];
  });
  id store = OCMClassMock([QNStoreKitService class]);
  [_manager setValue:store forKey:@"storeKitService"];
  SKProduct *product = OCMClassMock([SKProduct class]);
  OCMStub([product productIdentifier]).andReturn(@"example");
  OCMStub([store getLoadedProducts]).andReturn(@[product]);
  OCMStub([store productAt:@"example"]).andReturn(product);
  id signedDiscount = nil;
  NSString *signingUsername = discountNonce ? NSUUID.UUID.UUIDString : nil;
  QONPurchaseOptions *options = [[QONPurchaseOptions alloc] initWithContextKeys:@[@"checkout"] screenUid:@"screen-1"];
  if (@available(iOS 12.2, *)) {
    if (discountNonce) {
      OCMStub([_mockUserInfoService obtainCustomIdentityUserID]).andReturn(signingUsername);
      signedDiscount = [[SKPaymentDiscount alloc] initWithIdentifier:@"promo" keyIdentifier:@"key" nonce:discountNonce
                                                          signature:@"signature" timestamp:@123];
      id productDiscount = OCMClassMock([SKProductDiscount class]);
      options.promoOffer = [[QONPromotionalOffer alloc] initWithProductDiscount:productDiscount paymentDiscount:signedDiscount];
    }
  }
  __block NSString *token;
  OCMStub([store purchase:@"example" options:options identityId:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSString *value;
    [invocation getArgument:&value atIndex:4];
    token = [value copy];
    XCTAssertNotNil([[NSUUID alloc] initWithUUIDString:token]);
    NSString *usernameKey = [[[NSUUID alloc] initWithUUIDString:token].UUIDString stringByAppendingString:@":example"];
    XCTAssertEqualObjects(payments[usernameKey][@"uid"], @"original_uid");
    if (discountNonce) {
      XCTAssertEqualObjects(token, signingUsername);
      NSString *nonceKey = [discountNonce.UUIDString stringByAppendingString:@":example"];
      XCTAssertEqualObjects(payments[nonceKey], payments[usernameKey]);
    }
    __unsafe_unretained SKProduct *returnValue = product;
    [invocation setReturnValue:&returnValue];
  });
  QONProduct *qonProduct = [QONProduct new];
  qonProduct.storeID = @"example";
  [_manager purchaseWithResult:qonProduct options:options completion:^(QONPurchaseResult *result) {}];
  XCTAssertNotNil(token);

  activeUID = @"replacement_uid";
  QNProductCenterManager *manager = [[QNProductCenterManager alloc] initWithUserInfoService:_mockUserInfoService
                                                 identityManager:_mockIdentityManager localStorage:_mockLocalStorage fallbackService:nil];
  [manager setValue:store forKey:@"storeKitService"];
  [manager setValue:@(QONLaunchModeSubscriptionManagement) forKey:@"launchMode"];
  [manager setApiClient:_mockClient];
  SKPaymentTransaction *transaction = OCMClassMock([SKPaymentTransaction class]);
  OCMStub([transaction transactionState]).andReturn(SKPaymentTransactionStatePurchased);
  OCMStub([transaction transactionIdentifier]).andReturn(@"first-applied-transaction");
  SKPayment *payment = OCMClassMock([SKPayment class]);
  if (discountNonce) {
    if (@available(iOS 12.2, *)) {
      OCMStub([payment paymentDiscount]).andReturn(signedDiscount);
    }
  } else {
    OCMStub([payment applicationUsername]).andReturn(token.lowercaseString);
  }
  OCMStub([transaction payment]).andReturn(payment);
  OCMStub(([store receipt:[OCMArg invokeBlockWithArgs:@"synthetic-receipt", nil]]));
  NSDictionary *accepted = @{@"success": @YES, @"data": @{@"uid": @"original_uid", @"timestamp": @1, @"permissions": @[]}};
  OCMExpect(([_mockClient purchaseRequestWith:product transaction:transaction receipt:@"synthetic-receipt"
                 purchaseOptions:[OCMArg checkWithBlock:^BOOL(QONPurchaseOptions *value) {
                   return [value.contextKeys isEqual:@[@"checkout"]] && [value.screenUid isEqual:@"screen-1"];
                 }] userID:@"original_uid" requestTrigger:QONRequestTriggerPurchase
                     completion:[OCMArg invokeBlockWithArgs:accepted, [NSNull null], nil]]));
  OCMExpect([store finishTransaction:transaction]);
  [manager handlePurchasedTransaction:transaction forProduct:product];
  [self waitForIdentityCallbacks];
  [self waitForIdentityCallbacks];
  OCMVerifyAll(_mockClient);
  OCMVerifyAll(store);
  XCTAssertEqual(payments.count, 0u);
  XCTAssertNil(manager.launchResult);
  [store stopMocking];
}

- (void)testUncorrelatedPaymentRemovalReleasesItsSolePendingScope {
  _manager.launchingFinished = YES;
  [_manager setApiClient:_mockClient];
  [_manager setValue:@(QONLaunchModeSubscriptionManagement) forKey:@"launchMode"];
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"installation_uid");
  id store = OCMClassMock([QNStoreKitService class]);
  [_manager setValue:store forKey:@"storeKitService"];
  SKProduct *product = OCMClassMock([SKProduct class]);
  OCMStub([product productIdentifier]).andReturn(@"example");
  OCMStub([store productAt:@"example"]).andReturn(product);
  OCMStub([store purchase:@"example" options:nil identityId:OCMOCK_ANY]).andReturn(product);
  OCMReject([store receipt:OCMOCK_ANY]);
  QONProduct *qonProduct = [QONProduct new];
  qonProduct.storeID = @"example";
  __block NSUInteger callbacks = 0;
  [_manager purchaseWithResult:qonProduct options:nil completion:^(QONPurchaseResult *result) {
    XCTAssertEqual(result.error.code, NSURLErrorCancelled);
    callbacks++;
  }];
  SKPayment *payment = OCMClassMock([SKPayment class]);
  OCMStub([payment productIdentifier]).andReturn(@"example");
  SKPaymentTransaction *transaction = OCMClassMock([SKPaymentTransaction class]);
  OCMStub([transaction payment]).andReturn(payment);
  OCMStub([transaction transactionIdentifier]).andReturn(@"uncorrelated");
  OCMStub([transaction transactionState]).andReturn(SKPaymentTransactionStatePurchased);
  [_manager handlePurchasedTransaction:transaction forProduct:product];
  XCTAssertEqual(callbacks, 0u);
  XCTAssertNotNil([_manager valueForKey:@"pendingPurchaseScopes"][@"example"]);

  [_manager handleRemovedTransactions:@[transaction]];
  [self waitForIdentityCallbacks];
  XCTAssertEqual(callbacks, 1u);
  XCTAssertNil([_manager valueForKey:@"pendingPurchaseScopes"][@"example"]);
  XCTAssertNil([_manager valueForKey:@"transactionOwnerUIDs"][@"uncorrelated"]);
  XCTAssertEqual([[_manager valueForKey:@"paymentOwners"] count], 0u);
  [_manager purchaseWithResult:qonProduct options:nil completion:^(QONPurchaseResult *result) {}];
  OCMVerify(times(2), [store purchase:@"example" options:nil identityId:OCMOCK_ANY]);
  [store stopMocking];
}

- (void)testRemovedFailedPaymentClearsThePersistedOwnerBeforeMetadataLoads {
  NSString *token = NSUUID.UUID.UUIDString;
  NSString *key = [token stringByAppendingString:@":example"];
  NSDictionary *owners = @{key: @{@"uid": @"original_uid", @"keys": @[key]}};
  OCMStub([_mockLocalStorage loadObjectForKey:@"qonversion.storekit.payment.owners"]).andReturn(owners);
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"replacement_uid");
  QNProductCenterManager *manager = [[QNProductCenterManager alloc] initWithUserInfoService:_mockUserInfoService
                             identityManager:_mockIdentityManager localStorage:_mockLocalStorage fallbackService:nil];
  manager.launchingFinished = YES;
  [manager setApiClient:_mockClient];
  [manager setValue:@(QONLaunchModeSubscriptionManagement) forKey:@"launchMode"];
  id store = OCMClassMock([QNStoreKitService class]);
  [manager setValue:store forKey:@"storeKitService"];
  SKPayment *failedPayment = OCMClassMock([SKPayment class]);
  OCMStub([failedPayment productIdentifier]).andReturn(@"example");
  OCMStub([failedPayment applicationUsername]).andReturn(token.lowercaseString);
  SKPaymentTransaction *failed = OCMClassMock([SKPaymentTransaction class]);
  OCMStub([failed payment]).andReturn(failedPayment);
  OCMStub([failed transactionState]).andReturn(SKPaymentTransactionStateFailed);
  [manager handleRemovedTransactions:@[failed]];
  XCTAssertEqual([[manager valueForKey:@"paymentOwners"] count], 0u);
  OCMVerify(never(), [store productAt:@"example"]);

  SKPaymentTransaction *next = OCMClassMock([SKPaymentTransaction class]);
  OCMStub([next transactionIdentifier]).andReturn(@"next-payment");
  OCMStub([next transactionState]).andReturn(SKPaymentTransactionStatePurchased);
  SKProduct *product = OCMClassMock([SKProduct class]);
  OCMStub([product productIdentifier]).andReturn(@"example");
  OCMStub(([store receipt:[OCMArg invokeBlockWithArgs:@"synthetic-receipt", nil]]));
  NSDictionary *accepted = @{@"success": @YES, @"data": @{
    @"uid": @"replacement_uid", @"timestamp": @1, @"permissions": @[]
  }};
  OCMExpect(([_mockClient purchaseRequestWith:product transaction:next receipt:@"synthetic-receipt"
                         purchaseOptions:nil userID:@"replacement_uid" requestTrigger:QONRequestTriggerPurchase
                             completion:[OCMArg invokeBlockWithArgs:accepted, [NSNull null], nil]]));
  XCTestExpectation *finished = [[XCTestExpectation alloc] initWithDescription:@"The next payment can settle for its current owner"];
  OCMExpect([store finishTransaction:next]).andDo(^(NSInvocation *invocation) {
    [finished fulfill];
  });
  [manager handlePurchasedTransaction:next forProduct:product];
  XCTAssertEqual([XCTWaiter waitForExpectations:@[finished] timeout:1], XCTWaiterResultCompleted);
  OCMVerifyAll(_mockClient);
  OCMVerifyAll(store);
  [store stopMocking];
}

- (void)testUncorrelatedSignedPaymentAfterRestartDoesNotSettleForTheActiveAccount {
  NSString *key = [NSUUID.UUID.UUIDString stringByAppendingString:@":example"];
  NSDictionary *owners = @{key: @{@"uid": @"original_uid", @"keys": @[key]}};
  OCMStub([_mockLocalStorage loadObjectForKey:@"qonversion.storekit.payment.owners"]).andReturn(owners);
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"replacement_uid");
  QNProductCenterManager *manager = [[QNProductCenterManager alloc] initWithUserInfoService:_mockUserInfoService
                             identityManager:_mockIdentityManager localStorage:_mockLocalStorage fallbackService:nil];
  [manager setApiClient:_mockClient];
  id store = OCMClassMock([QNStoreKitService class]);
  [manager setValue:store forKey:@"storeKitService"];
  OCMReject([store receipt:OCMOCK_ANY]);
  SKPaymentTransaction *transaction = OCMClassMock([SKPaymentTransaction class]);
  OCMStub([transaction transactionIdentifier]).andReturn(@"uncorrelated");
  OCMStub([transaction transactionState]).andReturn(SKPaymentTransactionStatePurchased);
  SKProduct *product = OCMClassMock([SKProduct class]);
  OCMStub([product productIdentifier]).andReturn(@"example");
  [manager handlePurchasedTransaction:transaction forProduct:product];
  [self waitForIdentityCallbacks];
  XCTAssertNil([manager valueForKey:@"transactionOwnerUIDs"][@"uncorrelated"]);
  XCTAssertEqualObjects([manager valueForKey:@"paymentOwners"], owners);
  OCMVerify(never(), [store finishTransaction:transaction]);
  OCMVerifyAll(store);
  [store stopMocking];
}

- (void)testRedeliveredPurchaseAfterRestartUsesTheSavedOwnerAndKeepsTheOfflineRetry {
  [self assertRedeliveredPurchaseUsesItsSavedOwnerInMode:QONLaunchModeSubscriptionManagement];
}

- (void)testAnalyticsRedeliveryAfterRestartUsesTheSavedOwnerUntilHostFinishes {
  [self assertRedeliveredPurchaseUsesItsSavedOwnerInMode:QONLaunchModeAnalytics];
}

- (void)assertRedeliveredPurchaseUsesItsSavedOwnerInMode:(QONLaunchMode)mode {
  NSString *ownerKey = @"qonversion.storekit.transaction.owners";
  OCMStub([_mockLocalStorage loadObjectForKey:ownerKey]).andReturn(@{@"existing-transaction": @"original_uid"});
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"replacement_uid");
  QNProductCenterManager *manager = [[QNProductCenterManager alloc] initWithUserInfoService:_mockUserInfoService
                                                 identityManager:_mockIdentityManager localStorage:_mockLocalStorage fallbackService:nil];
  id store = OCMClassMock([QNStoreKitService class]);
  [manager setValue:store forKey:@"storeKitService"];
  [manager setValue:@(mode) forKey:@"launchMode"];
  [manager setApiClient:_mockClient];
  OCMStub(([store receipt:[OCMArg invokeBlockWithArgs:@"synthetic-receipt", nil]]));
  SKPaymentTransaction *transaction = OCMClassMock([SKPaymentTransaction class]);
  OCMStub([transaction transactionState]).andReturn(SKPaymentTransactionStatePurchased);
  OCMStub([transaction transactionIdentifier]).andReturn(@"existing-transaction");
  SKProduct *product = OCMClassMock([SKProduct class]);
  OCMStub([product productIdentifier]).andReturn(@"example");
  NSURLRequest *request = [NSURLRequest requestWithURL:[NSURL URLWithString:@"https://example.test"]];
  NSError *offline = [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorNotConnectedToInternet userInfo:nil];
  __block QNAPIClientDictCompletionHandler reply;
  OCMStub([_mockClient purchaseRequestWith:product transaction:transaction receipt:@"synthetic-receipt"
                      purchaseOptions:nil userID:@"original_uid" requestTrigger:QONRequestTriggerPurchase completion:OCMOCK_ANY])
    .andDo(^(NSInvocation *invocation) {
      __unsafe_unretained QNAPIClientDictCompletionHandler block;
      [invocation getArgument:&block atIndex:8];
      reply = [block copy];
      __unsafe_unretained NSURLRequest *returnValue = request;
      [invocation setReturnValue:&returnValue];
    });
  OCMExpect([_mockClient keepPurchaseRequestIfNotStored:request transactionID:@"existing-transaction"]);
  [manager handlePurchasedTransaction:transaction forProduct:product];
  [self waitForIdentityCallbacks];
  XCTAssertNotNil(reply);
  if (reply) {
    reply(nil, offline);
  }
  [self waitForIdentityCallbacks];
  XCTAssertNil(manager.launchResult);
  OCMVerify(never(), [store finishTransaction:transaction]);
  OCMVerifyAll(_mockClient);

  if (mode == QONLaunchModeSubscriptionManagement) {
    OCMExpect([store finishTransaction:transaction]);
  } else {
    OCMReject([store finishTransaction:transaction]);
  }
  reply = nil;
  [manager handlePurchasedTransaction:transaction forProduct:product];
  [self waitForIdentityCallbacks];
  XCTAssertNotNil(reply);
  if (reply) {
    reply(@{@"success": @YES, @"data": @{@"uid": @"original_uid", @"timestamp": @1, @"permissions": @[]}}, nil);
  }
  [self waitForIdentityCallbacks];
  XCTAssertNil(manager.launchResult);
  [manager handleRemovedTransactions:@[transaction]];
  NSDictionary *retainedOwners = [manager valueForKey:@"transactionOwnerUIDs"];
  XCTAssertEqualObjects(retainedOwners[@"existing-transaction"], @"original_uid");
  OCMVerifyAll(store);
  OCMVerifyAll(_mockLocalStorage);
  [store stopMocking];
}

- (void)testPartialCatalogReplyCannotCompleteALogoutAccessRefresh {
  id store = OCMClassMock([QNStoreKitService class]);
  [_manager setValue:store forKey:@"storeKitService"];
  [_manager setApiClient:_mockClient];
  _manager.launchingFinished = YES;
  OCMStub([store getLoadedProducts]).andReturn(@[@"loaded"]);
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"installation_uid");
  OCMStub([_mockUserInfoService obtainCustomIdentityUserID]).andReturn(@"login");
  OCMStub([_mockIdentityManager logoutIfNeeded]).andReturn(NO);
  NSDictionary *partialLogout = @{@"success": @YES, @"data": @{@"uid": @"installation_uid", @"timestamp": @1}};
  OCMStub(([_mockClient launchRequest:QONRequestTriggerLogout
                          completion:[OCMArg invokeBlockWithArgs:partialLogout, [NSNull null], nil]]));
  NSDictionary *catalog = @{@"success": @YES, @"data": @{@"uid": @"installation_uid", @"timestamp": @1}};
  OCMStub(([_mockClient launchRequest:QONRequestTriggerProducts
                          completion:[OCMArg invokeBlockWithArgs:catalog, [NSNull null], nil]]));
  NSDictionary *fresh = @{@"success": @YES, @"data": @{
    @"uid": @"installation_uid", @"timestamp": @2, @"permissions": @[@{@"id": @"refreshed", @"active": @YES}]
  }};
  OCMStub(([_mockClient launchRequest:QONRequestTriggerActualizePermissions
                          completion:[OCMArg invokeBlockWithArgs:fresh, [NSNull null], nil]]));

  [_manager logout];
  [self waitForIdentityCallbacks];
  XCTAssertEqual(_manager.launchError.code, QONErrorCodeResponseParsingFailed);
  [_manager products:^(NSDictionary *products, NSError *error) {}];
  __block NSUInteger callbacks = 0;
  [_manager checkEntitlements:^(NSDictionary *entitlements, NSError *error) {
    XCTAssertNil(error);
    XCTAssertNotNil(entitlements[@"refreshed"]);
    callbacks++;
  }];
  [self waitForIdentityCallbacks];
  XCTAssertEqual(callbacks, 1u);
  OCMVerify([_mockClient launchRequest:QONRequestTriggerActualizePermissions completion:OCMOCK_ANY]);
  [store stopMocking];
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
  [_mockIdentityManager stopMocking];
  _mockIdentityManager = nil;
  QNIdentityManager *identity = [QNIdentityManager new];
  identity.userInfoService = _mockUserInfoService;
  id service = OCMProtocolMock(@protocol(QNIdentityServiceInterface));
  identity.identityService = service;
  [_manager setValue:identity forKey:@"identityManager"];
  __block NSUInteger identityRequests = 0;
  OCMStub([service identify:@"login" anonUserID:OCMOCK_ANY completion:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSString *requestUID;
    [invocation getArgument:&requestUID atIndex:3];
    XCTAssertEqualObjects(requestUID, @"restored_uid");
    identityRequests++;
  });

  [_manager restoreReceipt:nil];
  [_manager identify:@"login" completion:nil];
  [self waitForIdentityCallbacks];
  XCTAssertEqual(identityRequests, 0u);
  XCTAssertNotNil(restoreReply);
  if (restoreReply) {
    restoreReply(@{@"success": @YES, @"data": @{@"uid": @"restored_uid", @"timestamp": @1, @"permissions": @[]}}, nil);
  }
  [self waitForIdentityCallbacks];
  XCTAssertEqual(identityRequests, 1u);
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
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"switched_uid");
  OCMStub([_mockUserInfoService hasVerifiedIdentityBinding]).andReturn(YES);
  _manager.launchingFinished = YES;
  OCMReject([_mockIdentityManager identify:OCMOCK_ANY completion:OCMOCK_ANY]);

  XCTestExpectation *completed = [self expectationWithDescription:@"The cached identity completes"];
  [_manager identify:identityId completion:^(QONUser *user, NSError *error) {
    XCTAssertNil(error);
    XCTAssertEqualObjects(user.qonversionId, @"switched_uid");
    XCTAssertEqualObjects(user.identityId, identityId);
    [completed fulfill];
  }];
  [self waitForExpectationsWithTimeout:1 handler:nil];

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
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(linkedUID);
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
  OCMStub([_mockUserInfoService hasVerifiedIdentityBinding]).andReturn(YES);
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
      @"permissions": @[@{@"id": @"entitlement", @"active": @YES}],
      @"products_permissions": @{@"product": @[@"entitlement"]},
    },
  }, nil);
  [self waitForIdentityCallbacks];

  XCTAssertNil(_manager.launchError);
  XCTAssertNil(_manager.launchResult);
  XCTAssertFalse(_manager.launchingFinished);
  OCMVerify([_mockClient launchRequest:QONRequestTriggerLogout completion:OCMOCK_ANY]);
  XCTAssertEqualObjects(reportedError.domain, NSURLErrorDomain);
  XCTAssertEqual(reportedError.code, NSURLErrorCancelled);
  OCMVerifyAll(_mockLocalStorage);
}

- (void)testQueuedCachedIdentityCompletesAfterTheActiveIdentityFails {
  NSError *identityError = [NSError errorWithDomain:@"test" code:42 userInfo:nil];
  OCMStub([_mockUserInfoService obtainCustomIdentityUserID]).andReturn(@"cached");
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"linked_uid");
  OCMStub([_mockUserInfoService hasVerifiedIdentityBinding]).andReturn(YES);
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
    XCTAssertEqualObjects(user.qonversionId, @"linked_uid");
    XCTAssertEqualObjects(user.identityId, @"cached");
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

- (void)testCachedLinkedUserRetriesAndCompletesWhenThePreliminaryLaunchFails {
  NSString *identityId = @"login";
  NSError *launchError = [NSError errorWithDomain:@"test" code:42 userInfo:nil];
  OCMStub([_mockUserInfoService obtainCustomIdentityUserID]).andReturn(identityId);
  OCMStub([_mockUserInfoService hasVerifiedIdentityBinding]).andReturn(YES);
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
  __block NSString *uid = @"installation_uid";
  OCMStub([_mockUserInfoService obtainUserID]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSString *value = uid;
    [invocation setReturnValue:&value];
  });
  OCMStub([_mockUserInfoService storeIdentity:@"restored_uid"]).andDo(^(NSInvocation *invocation) {
    uid = @"restored_uid";
  });
  OCMStub([_mockUserInfoService hasVerifiedIdentityBinding]).andReturn(YES);
  OCMStub([_mockUserInfoService obtainCustomIdentityUserID]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSString *value = cachedIdentity;
    [invocation setReturnValue:&value];
  });
  OCMStub([_mockUserInfoService storeCustomIdentityUserID:nil]).andDo(^(NSInvocation *invocation) {
    cachedIdentity = nil;
  });
  [_mockIdentityManager stopMocking];
  _mockIdentityManager = nil;
  QNIdentityManager *identity = [QNIdentityManager new];
  identity.userInfoService = _mockUserInfoService;
  id service = OCMProtocolMock(@protocol(QNIdentityServiceInterface));
  identity.identityService = service;
  [_manager setValue:identity forKey:@"identityManager"];
  OCMExpect([service identify:@"cached" anonUserID:@"restored_uid" completion:OCMOCK_ANY]);
  _manager.launchingFinished = YES;
  [_manager handleUserSwitchIfNeededWithResult:[QNMapper fillLaunchResult:@{@"uid": @"restored_uid"}]];
  [_manager identify:@"cached" completion:nil];

  OCMVerify([_mockUserInfoService storeIdentity:@"restored_uid"]);
  OCMVerifyAll(service);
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

- (void)testFirstExternalIdentityWithSameUidResetsTargeting {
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

  OCMVerify([_mockRemoteConfigManager bindFirstExternalIdentity]);
  OCMVerifyAll(_mockRemoteConfigManager);
}

- (void)testFirstExternalIdentityWithSameUidRefreshesAccessBeforeReplaying {
  NSString *identityId = @"login@example.com";
  NSString *sameUid = @"uid_initial";
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(sameUid);
  OCMStub(([_mockIdentityManager identify:identityId
                               completion:[OCMArg invokeBlockWithArgs:sameUid, [NSNull null], nil]]));

  _manager.launchingFinished = YES;
  NSMutableArray<NSString *> *order = [NSMutableArray new];
  OCMStub([_mockRemoteConfigManager bindFirstExternalIdentity]).andDo(^(NSInvocation *invocation) {
    [order addObject:@"bind"];
  });
  __block QNAPIClientDictCompletionHandler refreshReply;
  OCMStub([_mockClient launchRequest:QONRequestTriggerIdentify completion:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    [order addObject:@"refresh"];
    __unsafe_unretained QNAPIClientDictCompletionHandler completion;
    [invocation getArgument:&completion atIndex:3];
    refreshReply = [completion copy];
  });
  OCMStub([_mockRemoteConfigManager handlePendingRequests]).andDo(^(NSInvocation *invocation) {
    XCTAssertTrue(self.manager.launchResult.entitlements[@"refreshed"].isActive);
    [order addObject:@"replay"];
  });

  [_manager identify:identityId completion:nil];
  [self waitForIdentityCallbacks];
  XCTAssertEqualObjects(order, (@[@"bind", @"refresh"]));
  XCTAssertNotNil(refreshReply);
  if (refreshReply) {
    refreshReply(@{@"success": @YES, @"data": @{
      @"uid": sameUid, @"timestamp": @1, @"permissions": @[@{@"id": @"refreshed", @"active": @YES}]
    }}, nil);
  }
  [self waitForIdentityCallbacks];
  XCTAssertEqualObjects(order, (@[@"bind", @"refresh", @"replay"]));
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
