#import <XCTest/XCTest.h>
#import <OCMock/OCMock.h>
#import "QNProductCenterManager.h"
#import "QNAPIClient.h"
#import "QNUserDefaultsStorage.h"
#import "QNStoreKitService.h"
#import "QNTestConstants.h"
#import "QONLaunchResult.h"
#import "QNUserInfoService.h"
#import "QNIdentityManager.h"
#import "QNLocalStorage.h"
#import "QONFallbackService.h"
#import "Helpers/XCTestCase+TestJSON.h"
#import "QONRequestTrigger.h"
#import "QONUser.h"
#import "QNUserPropertiesManager.h"
#import "QONRemoteConfigService.h"
#import "QONRemoteConfig.h"
#import "QONRemoteConfigList+Protected.h"
#import "QONRemoteConfigurationSource.h"
#import "QONFallbackObject.h"
#import "QONEntitlement.h"
#import "QONErrors.h"

@interface QNProductCenterManager (Private)

@property (nonatomic) QNStoreKitService *storeKitService;
@property (nonatomic) QNUserDefaultsStorage *persistentStorage;

@property (nonatomic) QONPurchaseCompletionHandler purchasingBlock;

@property (nonatomic, copy) NSMutableArray *entitlementsBlocks;
@property (nonatomic, copy) NSMutableArray *productsBlocks;
@property (nonatomic) QNAPIClient *apiClient;

@property (nonatomic) QONLaunchResult *launchResult;
@property (nonatomic) NSError *launchError;

@property (nonatomic, assign) BOOL launchingFinished;
@property (nonatomic, assign) BOOL productsLoaded;

@property (nonatomic, copy) NSString *pendingIdentityUserID;
@property (nonatomic, strong) QONUser *user;
@property (nonatomic, assign) BOOL unhandledLogoutAvailable;
@property (nonatomic, copy) NSDictionary<NSString *, QONEntitlement *> *entitlements;

- (void)checkEntitlements:(QONEntitlementsCompletionHandler)result;
- (void)actualizeEntitlements:(QONEntitlementsCompletionHandler)completion;
- (void)launch:(QONRequestTrigger)requestTrigger
     isCurrent:(BOOL (^)(void))isCurrent
    completion:(void (^)(QONLaunchResult * _Nullable result, NSError * _Nullable error))completion;
- (void)processIdentity:(NSString *)identityId logoutCounter:(NSUInteger)logoutCounter;

@end

@interface ProductCenterManagerTests : XCTestCase

@property (nonatomic) id mockClient;
@property (nonatomic) id mockUserInfoService;
@property (nonatomic) id mockIdentityManager;
@property (nonatomic) id mockLocalStorage;
@property (nonatomic) QNProductCenterManager *manager;

@end

@implementation ProductCenterManagerTests

- (void)setUp {
  _mockClient = OCMClassMock([QNAPIClient class]);
  _mockUserInfoService = OCMClassMock([QNUserInfoService class]);
  _mockIdentityManager = OCMClassMock([QNIdentityManager class]);
  _mockLocalStorage = OCMProtocolMock(@protocol(QNLocalStorage));
  id mockFallbackService = OCMClassMock([QONFallbackService class]);
  _manager = [[QNProductCenterManager alloc] initWithUserInfoService:_mockUserInfoService identityManager:_mockIdentityManager localStorage:_mockLocalStorage fallbackService:mockFallbackService];
  [_manager setApiClient:_mockClient];
}

- (void)tearDown {
  [_mockClient stopMocking];
  _manager = nil;
}

- (void)testThatProductCenterGetLaunchModel {
  XCTestExpectation *expectation = [self expectationWithDescription:@""];
  
  OCMStub([_mockClient launchRequest:QONRequestTriggerInit completion:([OCMArg invokeBlockWithArgs:[self JSONObjectFromContentsOfFile:keyQNInitFullSuccessJSON], [NSNull null], nil])]);
  
  [_manager launch:QONRequestTriggerInit completion:^(QONLaunchResult * _Nullable result, NSError * _Nullable error) {
    XCTAssertNotNil(result);
    XCTAssertNil(error);
    XCTAssertEqual(result.entitlements.count, 2);
    XCTAssertEqual(result.products.count, 1);
    XCTAssertEqualObjects(result.uid, @"qonversion_user_id");
    
    [expectation fulfill];
  }];

  [self waitForExpectationsWithTimeout:keyQNTestTimeout handler:nil];
}

- (void)testThatCheckPermissionStoreBlocksWhenLaunchingIsActive {
  // Given
  
  // When
  [_manager checkEntitlements:^(NSDictionary<NSString *,QONEntitlement *> * _Nonnull result, NSError * _Nullable error) {
    
  }];
  
  // Then
  XCTAssertEqual(_manager.entitlementsBlocks.count, 1);
}

- (void)testThatCheckPermissionCallBlockWhenLaunchingFinished {
  // Given
  _manager.launchingFinished = YES;
  XCTestExpectation *expectation = [self expectationWithDescription:@""];

  // When
  [_manager checkEntitlements:^(NSDictionary<NSString *,QONEntitlement *> * _Nonnull result, NSError * _Nullable error) {
    XCTAssertEqual(result, [NSDictionary new]);
    XCTAssertNil(error);
    XCTAssertEqual([NSThread mainThread], [NSThread currentThread]);

    [expectation fulfill];
  }];

  // Then
  [self waitForExpectationsWithTimeout:keyQNTestTimeout handler:nil];
}

// MARK: - SUP3-30: actualizeEntitlements must preserve backend entitlements on error

- (void)testActualizeEntitlements_backendReturnsEntitlementsWithError_preservesEntitlements {
  // Given: Backend returns entitlements (Stripe) AND error (empty Apple receipt)
  // This simulates a Stripe user on iOS where backend returns valid entitlements
  // but StoreKit throws SKError.paymentInvalid due to missing Apple receipt.
  XCTestExpectation *expectation = [self expectationWithDescription:@"entitlements preserved"];

  NSError *skError = [NSError errorWithDomain:@"SKErrorDomain"
                                         code:4 // SKErrorPaymentInvalid
                                     userInfo:@{NSLocalizedDescriptionKey: @"Purchase identifier was invalid"}];

  OCMStub([_mockClient launchRequest:QONRequestTriggerActualizePermissions
                          completion:([OCMArg invokeBlockWithArgs:[self JSONObjectFromContentsOfFile:keyQNInitFullSuccessJSON], skError, nil])]);

  // When
  [_manager actualizeEntitlements:^(NSDictionary<NSString *, QONEntitlement *> * _Nonnull result, NSError * _Nullable error) {
    // Then: Backend entitlements should be returned, error should be nil
    XCTAssertNotNil(result, @"Backend entitlements should not be discarded");
    XCTAssertGreaterThan(result.count, 0, @"Should have at least one entitlement from backend");
    XCTAssertNil(error, @"Error should be nil when backend returned valid entitlements");

    [expectation fulfill];
  }];

  [self waitForExpectationsWithTimeout:keyQNTestTimeout handler:nil];
}

- (void)testActualizeEntitlements_backendReturnsNoEntitlementsWithError_returnsError {
  // Given: Backend returns empty entitlements AND error
  XCTestExpectation *expectation = [self expectationWithDescription:@"error returned"];

  NSError *skError = [NSError errorWithDomain:@"SKErrorDomain"
                                         code:4
                                     userInfo:nil];

  // init_failed_state.json has no permissions/entitlements
  OCMStub([_mockClient launchRequest:QONRequestTriggerActualizePermissions
                          completion:([OCMArg invokeBlockWithArgs:[self JSONObjectFromContentsOfFile:keyQNInitFailedJSON], skError, nil])]);

  // When
  [_manager actualizeEntitlements:^(NSDictionary<NSString *, QONEntitlement *> * _Nonnull result, NSError * _Nullable error) {
    // Then: Error should be returned since no entitlements available
    XCTAssertNotNil(error, @"Error should be returned when no entitlements available");
    XCTAssertEqual(error.code, 4, @"Error code should be preserved");

    [expectation fulfill];
  }];

  [self waitForExpectationsWithTimeout:keyQNTestTimeout handler:nil];
}

- (void)testActualizeEntitlements_backendReturnsEntitlementsNoError_returnsEntitlements {
  // Given: Normal case - backend returns entitlements without error
  XCTestExpectation *expectation = [self expectationWithDescription:@"normal case"];

  OCMStub([_mockClient launchRequest:QONRequestTriggerActualizePermissions
                          completion:([OCMArg invokeBlockWithArgs:[self JSONObjectFromContentsOfFile:keyQNInitFullSuccessJSON], [NSNull null], nil])]);

  // When
  [_manager actualizeEntitlements:^(NSDictionary<NSString *, QONEntitlement *> * _Nonnull result, NSError * _Nullable error) {
    // Then
    XCTAssertNotNil(result);
    XCTAssertEqual(result.count, 2);
    XCTAssertNil(error);

    [expectation fulfill];
  }];

  [self waitForExpectationsWithTimeout:keyQNTestTimeout handler:nil];
}

// MARK: - SUP3-239: stranded identity on the install-time uid

- (void)testIdentify_storedIdentityOnInstallUid_sendsIdentifyRequest {
  // Given: the stranded state — the identity is cached but the device still uses its
  // install-time uid, so no identify was ever applied on the backend.
  _manager.launchingFinished = YES;
  OCMStub([_mockUserInfoService obtainCustomIdentityUserID]).andReturn(@"user_1");
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"QON_install");
  OCMStub([_mockUserInfoService obtainOriginalUserID]).andReturn(@"QON_install");
  OCMExpect([_mockIdentityManager identify:@"user_1" anonUserID:[OCMArg any] completion:[OCMArg any]]);

  // When
  [_manager identify:@"user_1" completion:nil];

  // Then: POST /v2/identities is sent instead of returning the cached user
  OCMVerifyAll(_mockIdentityManager);
}

- (void)testIdentify_storedIdentityWithoutOriginalUid_sendsIdentifyRequest {
  // Given: the uid exists but the install-time uid was never stored, so nothing
  // proves that an identify moved the uid
  _manager.launchingFinished = YES;
  OCMStub([_mockUserInfoService obtainCustomIdentityUserID]).andReturn(@"user_1");
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"QON_current");
  OCMStub([_mockUserInfoService obtainOriginalUserID]).andReturn(nil);
  OCMExpect([_mockIdentityManager identify:@"user_1" anonUserID:[OCMArg any] completion:[OCMArg any]]);

  // When
  [_manager identify:@"user_1" completion:nil];

  // Then: the cached shortcut is not taken
  OCMVerifyAll(_mockIdentityManager);
}

- (void)testIdentify_storedIdentityOnSwitchedUid_usesCachedUser {
  // Given: a healthy identified device — the identity moved the uid off the install uid
  _manager.launchingFinished = YES;
  OCMStub([_mockUserInfoService obtainCustomIdentityUserID]).andReturn(@"user_1");
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"QON_identified");
  OCMStub([_mockUserInfoService obtainOriginalUserID]).andReturn(@"QON_install");
  OCMReject([_mockIdentityManager identify:[OCMArg any] anonUserID:[OCMArg any] completion:[OCMArg any]]);
  XCTestExpectation *expectation = [self expectationWithDescription:@"cached user returned"];

  // When
  [_manager identify:@"user_1" completion:^(QONUser * _Nullable user, NSError * _Nullable error) {
    // Then: the cached shortcut answers without a network call
    XCTAssertEqualObjects(user.qonversionId, @"QON_identified");
    XCTAssertEqualObjects(user.identityId, @"user_1");
    XCTAssertNil(error);
    [expectation fulfill];
  }];

  [self waitForExpectationsWithTimeout:keyQNTestTimeout handler:nil];
  OCMVerifyAll(_mockIdentityManager);
}

- (void)testIdentify_success_storesReturnedUidAndIdentity {
  // Given
  _manager.launchingFinished = YES;
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"QON_install");
  OCMStub(([_mockIdentityManager identify:@"user_1" anonUserID:[OCMArg any]
                               completion:[OCMArg invokeBlockWithArgs:@"QON_install", [NSNull null], nil]]));

  // When
  [_manager identify:@"user_1" completion:nil];

  // Then: the manager, not QNIdentityManager, persists the result
  OCMVerify([_mockUserInfoService storeIdentity:@"QON_install"]);
  OCMVerify([_mockUserInfoService storeCustomIdentityUserID:@"user_1"]);
}

- (void)stubUnprovenStoredIdentity:(NSString *)identityId {
  // The binding-repair case: the external id is stored, but the uid is still the install uid
  OCMStub([_mockUserInfoService obtainCustomIdentityUserID]).andReturn(identityId);
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"QON_install");
  OCMStub([_mockUserInfoService obtainOriginalUserID]).andReturn(@"QON_install");
}

- (void)testIdentify_preliminaryLaunchFails_completesWithLaunchError {
  // Given: a binding repair, and an earlier launch failed, so identify runs a launch
  // first, and it fails again
  NSError *launchError = [NSError errorWithDomain:@"QonversionTests" code:42 userInfo:nil];
  [self stubUnprovenStoredIdentity:@"user_1"];
  _manager.launchingFinished = YES;
  _manager.launchError = launchError;
  id partialManager = OCMPartialMock(_manager);
  OCMStub([partialManager launch:QONRequestTriggerIdentify
                       isCurrent:[OCMArg any]
                      completion:([OCMArg invokeBlockWithArgs:[NSNull null], launchError, nil])]);
  OCMReject([_mockIdentityManager identify:[OCMArg any] anonUserID:[OCMArg any] completion:[OCMArg any]]);
  XCTestExpectation *expectation = [self expectationWithDescription:@"identify completed"];

  // When
  [_manager identify:@"user_1" completion:^(QONUser * _Nullable user, NSError * _Nullable error) {
    // Then: the attempt finishes with the launch error instead of staying pending
    XCTAssertNil(user);
    XCTAssertEqual(error, launchError);
    [expectation fulfill];
  }];

  [self waitForExpectationsWithTimeout:keyQNTestTimeout handler:nil];
  // The failed attempt released its pending identity, so the user is stable again
  XCTAssertTrue([_manager isUserStable]);
  [partialManager stopMocking];
}

- (void)testIdentify_bindingRepairFails_completesWithErrorAndReleasesPendingIdentity {
  // Given: a binding repair
  NSError *requestError = [NSError errorWithDomain:@"QonversionTests" code:422 userInfo:nil];
  [self stubUnprovenStoredIdentity:@"user_1"];
  _manager.launchingFinished = YES;
  OCMStub(([_mockIdentityManager identify:@"user_1" anonUserID:[OCMArg any]
                               completion:[OCMArg invokeBlockWithArgs:[NSNull null], requestError, nil]]));
  __block NSError *resultError;

  // When
  [_manager identify:@"user_1" completion:^(QONUser * _Nullable user, NSError * _Nullable error) {
    resultError = error;
  }];

  // Then: the exact error is returned and the user is no longer stuck as unstable
  XCTAssertEqual(resultError, requestError);
  XCTAssertTrue([_manager isUserStable]);
}

- (void)testIdentify_ordinaryIdentifyFails_keepsPendingIdentityForReplay {
  // Given: an ordinary identify, no stored external identity
  NSError *requestError = [NSError errorWithDomain:@"QonversionTests" code:422 userInfo:nil];
  _manager.launchingFinished = YES;
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"QON_install");
  OCMStub(([_mockIdentityManager identify:@"user_1" anonUserID:[OCMArg any]
                               completion:[OCMArg invokeBlockWithArgs:[NSNull null], requestError, nil]]));
  __block NSError *resultError;

  // When
  [_manager identify:@"user_1" completion:^(QONUser * _Nullable user, NSError * _Nullable error) {
    resultError = error;
  }];

  // Then: the exact error is returned and, as before this change, the pending identity
  // stays for the replay in handlePendingRequests
  XCTAssertEqual(resultError, requestError);
  XCTAssertEqualObjects(_manager.pendingIdentityUserID, @"user_1");
}

- (void)testIdentify_olderRepairFails_keepsNewerPendingIdentity {
  // Given: a binding repair for user_1 is in flight when identify(user_2) starts
  [self stubUnprovenStoredIdentity:@"user_1"];
  _manager.launchingFinished = YES;
  __block void (^firstCompletion)(NSString *result, NSError *error);
  OCMStub([_mockIdentityManager identify:@"user_1" anonUserID:[OCMArg any] completion:[OCMArg any]]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained void (^block)(NSString *result, NSError *error) = nil;
    [invocation getArgument:&block atIndex:4];
    firstCompletion = [block copy];
  });
  OCMStub([_mockIdentityManager identify:@"user_2" anonUserID:[OCMArg any] completion:[OCMArg any]]);
  [_manager identify:@"user_1" completion:nil];
  [_manager identify:@"user_2" completion:nil];

  XCTAssertNotNil(firstCompletion);

  // When: the older attempt fails
  firstCompletion(nil, [NSError errorWithDomain:@"QonversionTests" code:422 userInfo:nil]);

  // Then: user_2 still owns the pending identity
  XCTAssertEqualObjects(_manager.pendingIdentityUserID, @"user_2");
}

- (void)testIdentify_logoutThenSameIdentify_oldReplyDoesNotTouchNewAttempt {
  // Given: identify(user_1) is in flight
  _manager.launchingFinished = YES;
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"QON_install");
  NSMutableArray *identityCompletions = [NSMutableArray new];
  OCMStub([_mockIdentityManager identify:@"user_1" anonUserID:[OCMArg any] completion:[OCMArg any]]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained void (^block)(NSString *result, NSError *error) = nil;
    [invocation getArgument:&block atIndex:4];
    [identityCompletions addObject:[block copy]];
  });
  __block NSUInteger firstCalls = 0;
  __block NSError *firstError;
  [_manager identify:@"user_1" completion:^(QONUser * _Nullable user, NSError * _Nullable error) {
    firstCalls += 1;
    firstError = error;
  }];

  // When: logout, then identify with the same id again
  [_manager logout];
  __block NSUInteger secondCalls = 0;
  __block QONUser *secondUser;
  __block NSError *secondError;
  [_manager identify:@"user_1" completion:^(QONUser * _Nullable user, NSError * _Nullable error) {
    secondCalls += 1;
    secondUser = user;
    secondError = error;
  }];
  XCTAssertEqual(identityCompletions.count, 2);

  // Then: logout finished the first attempt
  XCTAssertEqual(firstCalls, 1);
  XCTAssertNotNil(firstError);

  // When: the old reply arrives
  void (^oldReply)(NSString *, NSError *) = identityCompletions[0];
  oldReply(@"QON_install", nil);

  // Then: it neither finishes the new call nor marks it as done
  XCTAssertEqual(secondCalls, 0);
  XCTAssertFalse([_manager isUserStable]);

  // When: the new reply arrives
  void (^newReply)(NSString *, NSError *) = identityCompletions[1];
  newReply(@"QON_install", nil);

  // Then: the new call completes successfully, once, and the first one is not called again
  XCTAssertEqual(secondCalls, 1);
  XCTAssertNil(secondError);
  XCTAssertEqualObjects(secondUser.qonversionId, @"QON_install");
  XCTAssertEqual(firstCalls, 1);
}

- (void)testLogout_callbackStartsNewIdentify_newAttemptSurvivesLogout {
  // Given: identify(user_1) is in flight, and its callback starts identify(user_2)
  _manager.launchingFinished = YES;
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"QON_install");
  OCMStub([_mockIdentityManager identify:@"user_1" anonUserID:[OCMArg any] completion:[OCMArg any]]);
  OCMExpect([_mockIdentityManager identify:@"user_2" anonUserID:[OCMArg any] completion:[OCMArg any]]);
  __block NSUInteger firstCalls = 0;
  __weak QNProductCenterManager *weakManager = _manager;
  [_manager identify:@"user_1" completion:^(QONUser * _Nullable user, NSError * _Nullable error) {
    firstCalls += 1;
    [weakManager identify:@"user_2" completion:nil];
  }];

  // When
  [_manager logout];

  // Then: the cancelled callback ran once, after logout's state changes, so the new
  // identify it started is still pending and in progress
  XCTAssertEqual(firstCalls, 1);
  OCMVerifyAll(_mockIdentityManager);
  XCTAssertEqualObjects(_manager.pendingIdentityUserID, @"user_2");
  XCTAssertFalse([_manager isUserStable]);
}

- (void)testIdentify_responseAfterLogout_isNotStored {
  // Given: an identify request is in flight
  _manager.launchingFinished = YES;
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"QON_install");
  __block void (^identityCompletion)(NSString *result, NSError *error);
  OCMStub([_mockIdentityManager identify:@"user_1" anonUserID:[OCMArg any] completion:[OCMArg any]]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained void (^block)(NSString *result, NSError *error) = nil;
    [invocation getArgument:&block atIndex:4];
    identityCompletion = [block copy];
  });
  __block NSError *resultError;
  __block NSUInteger completionCalls = 0;
  [_manager identify:@"user_1" completion:^(QONUser * _Nullable user, NSError * _Nullable error) {
    completionCalls += 1;
    resultError = error;
  }];
  XCTAssertNotNil(identityCompletion);

  // When: the user logs out
  [_manager logout];

  // Then: logout finishes the attempt with an error and the user is stable
  XCTAssertEqual(completionCalls, 1);
  XCTAssertNotNil(resultError);
  XCTAssertTrue([_manager isUserStable]);

  // When: the identify response arrives afterwards
  OCMReject([_mockUserInfoService storeIdentity:[OCMArg any]]);
  OCMReject([_mockUserInfoService storeCustomIdentityUserID:@"user_1"]);
  identityCompletion(@"QON_identified", nil);

  // Then: nothing is written and the callback is not called again
  XCTAssertEqual(completionCalls, 1);
  OCMVerifyAll(_mockUserInfoService);
}

- (void)testIdentify_logoutDuringPreliminaryLaunch_doesNotSendIdentify {
  // Given: identify waits for a preliminary launch
  _manager.launchingFinished = YES;
  _manager.launchError = [NSError errorWithDomain:@"QonversionTests" code:42 userInfo:nil];
  id partialManager = OCMPartialMock(_manager);
  __block void (^launchCompletion)(QONLaunchResult *result, NSError *error);
  OCMStub([partialManager launch:QONRequestTriggerIdentify isCurrent:[OCMArg any] completion:[OCMArg any]]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained void (^block)(QONLaunchResult *result, NSError *error) = nil;
    [invocation getArgument:&block atIndex:4];
    launchCompletion = [block copy];
  });
  OCMReject([_mockIdentityManager identify:[OCMArg any] anonUserID:[OCMArg any] completion:[OCMArg any]]);
  __block NSError *resultError;
  [_manager identify:@"user_1" completion:^(QONUser * _Nullable user, NSError * _Nullable error) {
    resultError = error;
  }];
  XCTAssertNotNil(launchCompletion);

  // When: the user logs out before the launch finishes
  [_manager logout];
  launchCompletion(nil, nil);

  // Then: no identify request is sent and the attempt finishes with an error
  XCTAssertNotNil(resultError);
  OCMVerifyAll(_mockIdentityManager);
  [partialManager stopMocking];
}

// MARK: - SUP3-239: launches started by identify, cancelled by logout

- (NSMutableArray *)captureLaunchRequests:(QONRequestTrigger)trigger {
  NSMutableArray *completions = [NSMutableArray new];
  OCMStub([_mockClient launchRequest:trigger completion:[OCMArg any]]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained void (^block)(NSDictionary *dict, NSError *error) = nil;
    [invocation getArgument:&block atIndex:3];
    [completions addObject:[block copy]];
  });
  return completions;
}

- (void)testIdentify_logoutDuringPostSwitchLaunch_publishesNothingAndResumesQueuedWork {
  // Given: identify switched the uid and started its launch
  _manager.launchingFinished = YES;
  OCMStub([_mockClient shared]).andReturn(_mockClient);
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"QON_install");
  OCMStub(([_mockIdentityManager identify:@"user_1" anonUserID:[OCMArg any]
                               completion:[OCMArg invokeBlockWithArgs:@"QON_identified", [NSNull null], nil]]));
  NSMutableArray *launchCompletions = [self captureLaunchRequests:QONRequestTriggerIdentify];
  __block NSUInteger identifyCalls = 0;
  [_manager identify:@"user_1" completion:^(QONUser * _Nullable user, NSError * _Nullable error) {
    identifyCalls += 1;
  }];
  XCTAssertEqual(launchCompletions.count, 1);

  // When: the user logs out, an entitlements check queues behind the running launch,
  // and then the launch returns the previous account
  [_manager logout];
  __block BOOL entitlementsDelivered = NO;
  [_manager checkEntitlements:^(NSDictionary<NSString *, QONEntitlement *> * _Nonnull result, NSError * _Nullable error) {
    entitlementsDelivered = YES;
  }];
  XCTAssertFalse(entitlementsDelivered);
  OCMReject([_mockLocalStorage storeObject:[OCMArg any] forKey:@"qonversion.launch.result"]);
  OCMReject([_mockLocalStorage storeObject:[OCMArg any] forKey:@"com.qonversion.keys.products.permissions.relation"]);
  void (^launchCompletion)(NSDictionary *, NSError *) = launchCompletions[0];
  launchCompletion([self JSONObjectFromContentsOfFile:keyQNInitFullSuccessJSON], nil);

  // Then: no user, launch result or relation of the previous account is published, the
  // identify callback is not called again, and the queued work is delivered
  XCTAssertNil(_manager.user);
  XCTAssertNil(_manager.launchResult);
  XCTAssertEqual(identifyCalls, 1);
  XCTAssertTrue(_manager.launchingFinished);
  XCTAssertTrue(entitlementsDelivered);
  OCMVerifyAll(_mockLocalStorage);
}

- (void)testIdentify_logoutDuringPreliminaryLaunch_resumesQueuedWork {
  // Given: identify waits for its preliminary launch, and an entitlements check is queued
  NSError *launchError = [NSError errorWithDomain:@"QonversionTests" code:42 userInfo:nil];
  _manager.launchingFinished = YES;
  _manager.launchError = launchError;
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"QON_install");
  NSMutableArray *launchCompletions = [self captureLaunchRequests:QONRequestTriggerIdentify];
  OCMStub([_mockClient launchRequest:QONRequestTriggerActualizePermissions
                          completion:([OCMArg invokeBlockWithArgs:[self JSONObjectFromContentsOfFile:keyQNInitFullSuccessJSON], [NSNull null], nil])]);
  OCMReject([_mockIdentityManager identify:[OCMArg any] anonUserID:[OCMArg any] completion:[OCMArg any]]);
  [_manager identify:@"user_1" completion:nil];
  __block BOOL entitlementsDelivered = NO;
  [_manager checkEntitlements:^(NSDictionary<NSString *, QONEntitlement *> * _Nonnull result, NSError * _Nullable error) {
    entitlementsDelivered = YES;
  }];

  // When: the user logs out while the launch runs (logout cannot drain the queue yet)
  [_manager logout];
  XCTAssertFalse(entitlementsDelivered);
  void (^launchCompletion)(NSDictionary *, NSError *) = launchCompletions[0];
  launchCompletion(nil, launchError);

  // Then: the cancelled launch finishes launching and the queued work is delivered,
  // without sending the identify request
  XCTAssertTrue(_manager.launchingFinished);
  XCTAssertTrue(entitlementsDelivered);
  OCMVerifyAll(_mockIdentityManager);
}

- (void)testIdentify_cancelledPreliminaryLaunch_doesNotFinishNewerLaunch {
  // Given: identify's preliminary launch is cancelled by logout, and a newer launch starts
  NSError *launchError = [NSError errorWithDomain:@"QonversionTests" code:42 userInfo:nil];
  _manager.launchingFinished = YES;
  _manager.launchError = launchError;
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"QON_install");
  NSMutableArray *launchCompletions = [self captureLaunchRequests:QONRequestTriggerIdentify];
  [_manager identify:@"user_1" completion:nil];
  [_manager logout];
  [_manager launch:QONRequestTriggerInit completion:nil];
  __block BOOL entitlementsDelivered = NO;
  [_manager checkEntitlements:^(NSDictionary<NSString *, QONEntitlement *> * _Nonnull result, NSError * _Nullable error) {
    entitlementsDelivered = YES;
  }];

  // When: the older, cancelled launch returns
  void (^launchCompletion)(NSDictionary *, NSError *) = launchCompletions[0];
  launchCompletion(nil, launchError);

  // Then: the newer launch still owns the launching state and the queued work
  XCTAssertFalse(_manager.launchingFinished);
  XCTAssertFalse(entitlementsDelivered);
}

- (void)testIdentify_logoutBeforePostSwitchLaunchStarts_launchIsNotStarted {
  // Given: identify switches the uid; the logout lands after the reply was applied and
  // before the follow-up launch starts (injected at the Remote Config notification that
  // sits between the two)
  _manager.launchingFinished = YES;
  OCMStub([_mockClient shared]).andReturn(_mockClient);
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"QON_install");
  OCMStub(([_mockIdentityManager identify:@"user_1" anonUserID:[OCMArg any]
                               completion:[OCMArg invokeBlockWithArgs:@"QON_identified", [NSNull null], nil]]));
  id mockRemoteConfigManager = OCMClassMock([QONRemoteConfigManager class]);
  _manager.remoteConfigManager = mockRemoteConfigManager;
  __weak QNProductCenterManager *weakManager = _manager;
  OCMStub([mockRemoteConfigManager userHasBeenChanged]).andDo(^(NSInvocation *invocation) {
    [weakManager logout];
  });
  OCMReject([_mockClient launchRequest:QONRequestTriggerIdentify completion:[OCMArg any]]);
  __block NSUInteger identifyCalls = 0;
  __block NSError *identifyError;

  // When
  [_manager identify:@"user_1" completion:^(QONUser * _Nullable user, NSError * _Nullable error) {
    identifyCalls += 1;
    identifyError = error;
  }];

  // Then: the invalidated launch is not started, launching stays finished, the attempt
  // ended once with the interruption error, and new work is served right away
  OCMVerifyAll(_mockClient);
  XCTAssertTrue(_manager.launchingFinished);
  XCTAssertEqual(identifyCalls, 1);
  XCTAssertNotNil(identifyError);
  __block BOOL entitlementsDelivered = NO;
  [_manager checkEntitlements:^(NSDictionary<NSString *, QONEntitlement *> * _Nonnull result, NSError * _Nullable error) {
    entitlementsDelivered = YES;
  }];
  XCTAssertTrue(entitlementsDelivered);
  [mockRemoteConfigManager stopMocking];
}

- (void)testIdentify_logoutBeforeAsyncSuccessDelivery_deliversInterruptionError {
  // Given: the identity reply arrives on a background queue, so the success callback is
  // delivered later on the main queue
  _manager.launchingFinished = YES;
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"QON_install");
  __block void (^identityReply)(NSString *result, NSError *error);
  OCMStub([_mockIdentityManager identify:@"user_1" anonUserID:[OCMArg any] completion:[OCMArg any]]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained void (^block)(NSString *result, NSError *error) = nil;
    [invocation getArgument:&block atIndex:4];
    identityReply = [block copy];
  });
  XCTestExpectation *expectation = [self expectationWithDescription:@"identify completed"];
  __block NSUInteger identifyCalls = 0;
  __block QONUser *identifyUser;
  __block NSError *identifyError;
  [_manager identify:@"user_1" completion:^(QONUser * _Nullable user, NSError * _Nullable error) {
    identifyCalls += 1;
    identifyUser = user;
    identifyError = error;
    [expectation fulfill];
  }];
  XCTAssertNotNil(identityReply);
  // dispatch_async plus a semaphore wait that does not pump the main run loop: the reply
  // runs on a worker thread, and the success it queues on the main queue cannot run
  // until the main thread returns to the run loop below.
  dispatch_semaphore_t replyFinished = dispatch_semaphore_create(0);
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
    XCTAssertFalse([NSThread isMainThread]);
    identityReply(@"QON_install", nil);
    dispatch_semaphore_signal(replyFinished);
  });
  long waitResult = dispatch_semaphore_wait(replyFinished, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5 * NSEC_PER_SEC)));
  XCTAssertEqual(waitResult, 0);
  // The success is queued on the main queue but not delivered yet
  XCTAssertEqual(identifyCalls, 0);

  // When: the user logs out before the main queue delivers the success
  [_manager logout];

  // Then: the app gets the interruption error, once, and no user
  [self waitForExpectationsWithTimeout:keyQNTestTimeout handler:nil];
  XCTAssertEqual(identifyCalls, 1);
  XCTAssertNil(identifyUser);
  XCTAssertNotNil(identifyError);
}

- (void)testIdentify_currentAttempt_sendsUidCapturedWithValidityCheck {
  // Given
  _manager.launchingFinished = YES;
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"QON_install");
  OCMExpect([_mockIdentityManager identify:@"user_1" anonUserID:@"QON_install" completion:[OCMArg any]]);

  // When
  [_manager identify:@"user_1" completion:nil];

  // Then: the request carries the uid read by the manager, not one read later
  OCMVerifyAll(_mockIdentityManager);
}

- (void)testIdentify_attemptInvalidatedBeforeRequest_sendsNoRequest {
  // Given: an attempt started before a logout (logout counter 0) reaches its request
  // only after the logout
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"QON_install");
  OCMReject([_mockIdentityManager identify:[OCMArg any] anonUserID:[OCMArg any] completion:[OCMArg any]]);
  [_manager logout];

  // When
  [_manager processIdentity:@"user_1" logoutCounter:0];

  // Then: no identity request is sent with the uid restored by logout
  OCMVerifyAll(_mockIdentityManager);
}

// MARK: - SUP3-239: a binding repair superseded by a newer identify

- (NSMutableArray *)captureIdentityReplies:(NSString *)identityId {
  NSMutableArray *replies = [NSMutableArray new];
  OCMStub([_mockIdentityManager identify:identityId anonUserID:[OCMArg any] completion:[OCMArg any]]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained void (^block)(NSString *result, NSError *error) = nil;
    [invocation getArgument:&block atIndex:4];
    [replies addObject:[block copy]];
  });
  return replies;
}

- (void)testRepair_replyAfterNewerIdentifyStarted_changesNothing {
  // Given: a repair of user_1 is in flight when identify(user_2) starts
  [self stubUnprovenStoredIdentity:@"user_1"];
  _manager.launchingFinished = YES;
  NSMutableArray *repairReplies = [self captureIdentityReplies:@"user_1"];
  NSMutableArray *newerReplies = [self captureIdentityReplies:@"user_2"];
  __block NSUInteger repairCalls = 0;
  __block NSError *repairError;
  [_manager identify:@"user_1" completion:^(QONUser * _Nullable user, NSError * _Nullable error) {
    repairCalls += 1;
    repairError = error;
  }];
  __block NSUInteger newerCalls = 0;
  [_manager identify:@"user_2" completion:^(QONUser * _Nullable user, NSError * _Nullable error) {
    newerCalls += 1;
  }];

  // Then: the superseded repair finished once with an error
  XCTAssertEqual(repairCalls, 1);
  XCTAssertNotNil(repairError);

  // When: the repair's reply arrives while identify(user_2) is still running
  OCMReject([_mockUserInfoService storeIdentity:[OCMArg any]]);
  OCMReject([_mockUserInfoService storeCustomIdentityUserID:@"user_1"]);
  void (^repairReply)(NSString *, NSError *) = repairReplies[0];
  repairReply(@"QON_install", nil);

  // Then: nothing is written, and the newer identify keeps its pending state and callbacks
  XCTAssertEqual(repairCalls, 1);
  XCTAssertEqual(newerCalls, 0);
  XCTAssertEqualObjects(_manager.pendingIdentityUserID, @"user_2");
  XCTAssertFalse([_manager isUserStable]);
  XCTAssertEqual(newerReplies.count, 1);
  OCMVerifyAll(_mockUserInfoService);
}

- (void)testRepair_supersededCallbackLogsOut_laterCallbackGetsInterruption {
  // Given: a repair of user_1 with two callbacks (the second joined it); the first one
  // logs out when it is told the repair was superseded
  [self stubUnprovenStoredIdentity:@"user_1"];
  _manager.launchingFinished = YES;
  [self captureIdentityReplies:@"user_1"];
  NSMutableArray *newerReplies = [self captureIdentityReplies:@"user_2"];
  __weak QNProductCenterManager *weakManager = _manager;
  __block NSError *firstError;
  [_manager identify:@"user_1" completion:^(QONUser * _Nullable user, NSError * _Nullable error) {
    firstError = error;
    [weakManager logout];
  }];
  __block NSUInteger secondCalls = 0;
  __block NSError *secondError;
  [_manager identify:@"user_1" completion:^(QONUser * _Nullable user, NSError * _Nullable error) {
    secondCalls += 1;
    secondError = error;
  }];

  // When: a distinct identify supersedes the repair
  [_manager identify:@"user_2" completion:nil];

  // Then: the first callback gets the superseded error; after its logout the second gets
  // the interruption error, once; the superseding identify sends no request after logout
  XCTAssertEqualObjects(firstError.localizedDescription, @"Identify was superseded by a newer identify");
  XCTAssertEqual(secondCalls, 1);
  XCTAssertEqualObjects(secondError.localizedDescription, @"Identify was interrupted by logout");
  XCTAssertEqual(newerReplies.count, 0);
}

- (void)testRepairFailure_callbackStartsDistinctIdentify_repairKeepsItsError {
  // Given: a failing repair of user_1, and an entitlements check queued behind it that
  // starts identify(user_2) when the failure delivers it
  [self stubUnprovenStoredIdentity:@"user_1"];
  _manager.launchingFinished = YES;
  NSMutableArray *replies = [self captureIdentityReplies:@"user_1"];
  [self captureIdentityReplies:@"user_2"];
  __block NSError *repairError;
  [_manager identify:@"user_1" completion:^(QONUser * _Nullable user, NSError * _Nullable error) {
    repairError = error;
  }];
  __weak QNProductCenterManager *weakManager = _manager;
  [_manager checkEntitlements:^(NSDictionary<NSString *, QONEntitlement *> * _Nonnull result, NSError * _Nullable error) {
    [weakManager identify:@"user_2" completion:nil];
  }];

  // When
  NSError *requestError = [NSError errorWithDomain:@"QonversionTests" code:422 userInfo:nil];
  void (^reply)(NSString *, NSError *) = replies[0];
  reply(nil, requestError);

  // Then: the repair's callback gets its real error, not the superseded error
  XCTAssertEqual(repairError, requestError);
}

- (void)testRepair_replyAfterNewerIdentifyCompleted_changesNothing {
  // Given: a repair of user_1 is superseded by identify(user_2), which completes
  [self stubUnprovenStoredIdentity:@"user_1"];
  _manager.launchingFinished = YES;
  NSMutableArray *repairReplies = [self captureIdentityReplies:@"user_1"];
  NSMutableArray *newerReplies = [self captureIdentityReplies:@"user_2"];
  __block NSUInteger repairCalls = 0;
  [_manager identify:@"user_1" completion:^(QONUser * _Nullable user, NSError * _Nullable error) {
    repairCalls += 1;
  }];
  __block NSUInteger newerCalls = 0;
  __block NSError *newerError;
  [_manager identify:@"user_2" completion:^(QONUser * _Nullable user, NSError * _Nullable error) {
    newerCalls += 1;
    newerError = error;
  }];
  void (^newerReply)(NSString *, NSError *) = newerReplies[0];
  newerReply(@"QON_install", nil);
  XCTAssertEqual(newerCalls, 1);
  XCTAssertNil(newerError);
  OCMVerify([_mockUserInfoService storeCustomIdentityUserID:@"user_2"]);

  // When: the repair's reply arrives late
  OCMReject([_mockUserInfoService storeIdentity:[OCMArg any]]);
  OCMReject([_mockUserInfoService storeCustomIdentityUserID:@"user_1"]);
  void (^repairReply)(NSString *, NSError *) = repairReplies[0];
  repairReply(@"QON_install", nil);

  // Then: it does not overwrite the newer result or call anyone again
  XCTAssertEqual(repairCalls, 1);
  XCTAssertEqual(newerCalls, 1);
  XCTAssertTrue([_manager isUserStable]);
  OCMVerifyAll(_mockUserInfoService);
}

- (void)testRepair_AThenBThenA_eachCallbackCompletesOnce {
  // Given: repair(user_1), identify(user_2), then identify(user_1) again
  [self stubUnprovenStoredIdentity:@"user_1"];
  _manager.launchingFinished = YES;
  NSMutableArray *firstIdReplies = [self captureIdentityReplies:@"user_1"];
  NSMutableArray *secondIdReplies = [self captureIdentityReplies:@"user_2"];
  __block NSUInteger firstCalls = 0;
  __block NSError *firstError;
  [_manager identify:@"user_1" completion:^(QONUser * _Nullable user, NSError * _Nullable error) {
    firstCalls += 1;
    firstError = error;
  }];
  __block NSUInteger secondCalls = 0;
  [_manager identify:@"user_2" completion:^(QONUser * _Nullable user, NSError * _Nullable error) {
    secondCalls += 1;
  }];
  __block NSUInteger thirdCalls = 0;
  __block NSError *thirdError;
  [_manager identify:@"user_1" completion:^(QONUser * _Nullable user, NSError * _Nullable error) {
    thirdCalls += 1;
    thirdError = error;
  }];
  XCTAssertEqual(firstIdReplies.count, 2);

  // When: the first repair's reply arrives late, then user_2 and the second user_1 reply
  void (^firstReply)(NSString *, NSError *) = firstIdReplies[0];
  firstReply(@"QON_install", nil);
  XCTAssertEqual(thirdCalls, 0);
  void (^secondReply)(NSString *, NSError *) = secondIdReplies[0];
  secondReply(@"QON_install", nil);
  void (^thirdReply)(NSString *, NSError *) = firstIdReplies[1];
  thirdReply(@"QON_install", nil);

  // Then: every callback completed exactly once, the superseded one with an error
  XCTAssertEqual(firstCalls, 1);
  XCTAssertNotNil(firstError);
  XCTAssertEqual(secondCalls, 1);
  XCTAssertEqual(thirdCalls, 1);
  XCTAssertNil(thirdError);
}

- (void)testRepair_duplicateSameId_joinsInFlightRepair {
  // Given: the same repair is requested twice while the first is in flight
  [self stubUnprovenStoredIdentity:@"user_1"];
  _manager.launchingFinished = YES;
  NSMutableArray *replies = [self captureIdentityReplies:@"user_1"];
  __block NSUInteger firstCalls = 0;
  __block NSUInteger secondCalls = 0;
  __block NSError *secondError;
  [_manager identify:@"user_1" completion:^(QONUser * _Nullable user, NSError * _Nullable error) {
    firstCalls += 1;
  }];
  [_manager identify:@"user_1" completion:^(QONUser * _Nullable user, NSError * _Nullable error) {
    secondCalls += 1;
    secondError = error;
  }];

  // Then: one request only, so one result cannot race another
  XCTAssertEqual(replies.count, 1);

  // When: its reply fails
  void (^reply)(NSString *, NSError *) = replies[0];
  NSError *requestError = [NSError errorWithDomain:@"QonversionTests" code:422 userInfo:nil];
  reply(nil, requestError);

  // Then: both callbacks get that result once
  XCTAssertEqual(firstCalls, 1);
  XCTAssertEqual(secondCalls, 1);
  XCTAssertEqual(secondError, requestError);
}

- (void)testRepair_simultaneousRepeats_sendOneRequestAndCompleteEveryCaller {
  // Given: the same repair is requested from many threads at once
  [self stubUnprovenStoredIdentity:@"user_1"];
  _manager.launchingFinished = YES;
  NSMutableArray *replies = [self captureIdentityReplies:@"user_1"];
  const size_t callCount = 16;
  NSObject *counterLock = [NSObject new];
  __block NSUInteger completionCalls = 0;
  QNProductCenterManager *manager = _manager;
  dispatch_apply(callCount, dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^(size_t index) {
    [manager identify:@"user_1" completion:^(QONUser * _Nullable user, NSError * _Nullable error) {
      @synchronized (counterLock) {
        completionCalls += 1;
      }
    }];
  });

  // Then: one identity request; every other call joined it
  XCTAssertEqual(replies.count, 1);

  // When: its reply arrives
  void (^reply)(NSString *, NSError *) = replies[0];
  reply(@"QON_install", nil);

  // Then: every caller completes exactly once
  XCTAssertEqual(completionCalls, callCount);
}

- (void)testRepair_repeatDuringFollowUpLaunch_staysAttachedAndLogoutCancelsIt {
  // Given: a repair's reply switched the uid and its follow-up launch is running
  [self stubUnprovenStoredIdentity:@"user_1"];
  _manager.launchingFinished = YES;
  OCMStub([_mockClient shared]).andReturn(_mockClient);
  NSMutableArray *replies = [self captureIdentityReplies:@"user_1"];
  NSMutableArray *launchCompletions = [self captureLaunchRequests:QONRequestTriggerIdentify];
  __block NSError *firstError;
  [_manager identify:@"user_1" completion:^(QONUser * _Nullable user, NSError * _Nullable error) {
    firstError = error;
  }];
  void (^reply)(NSString *, NSError *) = replies[0];
  reply(@"QON_identified", nil);
  XCTAssertEqual(launchCompletions.count, 1);

  // When: the same id is identified again, then the user logs out
  __block NSUInteger repeatCalls = 0;
  __block NSError *repeatError;
  [_manager identify:@"user_1" completion:^(QONUser * _Nullable user, NSError * _Nullable error) {
    repeatCalls += 1;
    repeatError = error;
  }];
  XCTAssertEqual(repeatCalls, 0);
  XCTAssertEqual(replies.count, 1);
  [_manager logout];

  // Then: the repeat was attached to the repair and is cancelled with it
  XCTAssertEqual(repeatCalls, 1);
  XCTAssertNotNil(repeatError);
  XCTAssertNotNil(firstError);
}

- (void)testRepair_supersededBeforeAsyncSuccessDelivery_getsSupersededError {
  // Given: a repair's same-uid reply arrives on a worker thread, so its success is queued
  // on the main queue
  [self stubUnprovenStoredIdentity:@"user_1"];
  _manager.launchingFinished = YES;
  NSMutableArray *replies = [self captureIdentityReplies:@"user_1"];
  [self captureIdentityReplies:@"user_2"];
  XCTestExpectation *expectation = [self expectationWithDescription:@"repair completed"];
  __block QONUser *repairUser;
  __block NSError *repairError;
  [_manager identify:@"user_1" completion:^(QONUser * _Nullable user, NSError * _Nullable error) {
    repairUser = user;
    repairError = error;
    [expectation fulfill];
  }];
  void (^reply)(NSString *, NSError *) = replies[0];
  dispatch_semaphore_t replyFinished = dispatch_semaphore_create(0);
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
    reply(@"QON_install", nil);
    dispatch_semaphore_signal(replyFinished);
  });
  XCTAssertEqual(dispatch_semaphore_wait(replyFinished, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5 * NSEC_PER_SEC))), 0);

  // When: a different identify supersedes the repair before the success is delivered
  [_manager identify:@"user_2" completion:nil];

  // Then: the repair gets the superseded error, not a user
  [self waitForExpectationsWithTimeout:keyQNTestTimeout handler:nil];
  XCTAssertNil(repairUser);
  XCTAssertEqualObjects(repairError.localizedDescription, @"Identify was superseded by a newer identify");
}

// Runs a logout on a worker thread from inside a Remote Config call and reports whether
// that logout was still blocked, i.e. whether the manager lock was held during the call.
- (BOOL)isManagerLockHeldDuringRemoteConfigCall:(SEL)selector {
  id mockRemoteConfigManager = OCMClassMock([QONRemoteConfigManager class]);
  _manager.remoteConfigManager = mockRemoteConfigManager;
  __weak QNProductCenterManager *weakManager = _manager;
  __block BOOL isLogoutBlocked = NO;
  dispatch_semaphore_t logoutFinished = dispatch_semaphore_create(0);
  void (^probe)(NSInvocation *) = ^(NSInvocation *invocation) {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
      [weakManager logout];
      dispatch_semaphore_signal(logoutFinished);
    });
    isLogoutBlocked = dispatch_semaphore_wait(logoutFinished, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.2 * NSEC_PER_SEC))) != 0;
  };
  if (selector == @selector(userHasBeenChanged)) {
    OCMStub([mockRemoteConfigManager userHasBeenChanged]).andDo(probe);
  } else {
    OCMStub([mockRemoteConfigManager invalidateRemoteConfigsCache]).andDo(probe);
  }
  NSMutableArray *replies = [self captureIdentityReplies:@"user_1"];
  [_manager identify:@"user_1" completion:nil];
  void (^reply)(NSString *, NSError *) = replies[0];
  reply(selector == @selector(userHasBeenChanged) ? @"QON_identified" : @"QON_install", nil);
  if (isLogoutBlocked) {
    dispatch_semaphore_wait(logoutFinished, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5 * NSEC_PER_SEC)));
  }
  [mockRemoteConfigManager stopMocking];
  return isLogoutBlocked;
}

- (void)testIdentifyReply_switchedUid_resetsRemoteConfigInsideGuardedSection {
  _manager.launchingFinished = YES;
  OCMStub([_mockClient shared]).andReturn(_mockClient);
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"QON_install");

  XCTAssertTrue([self isManagerLockHeldDuringRemoteConfigCall:@selector(userHasBeenChanged)]);
}

- (void)testIdentifyReply_sameUid_invalidatesRemoteConfigInsideGuardedSection {
  _manager.launchingFinished = YES;
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"QON_install");

  XCTAssertTrue([self isManagerLockHeldDuringRemoteConfigCall:@selector(invalidateRemoteConfigsCache)]);
}

- (void)testIdentifyFailure_oldErrorDoesNotFailNewerRemoteConfigCalls {
  // Given: a real Remote Config manager that queues calls while identify runs
  _manager.launchingFinished = YES;
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"QON_install");
  QONRemoteConfigManager *remoteConfigManager = [QONRemoteConfigManager new];
  id mockRemoteConfigService = OCMClassMock([QONRemoteConfigService class]);
  id mockUserPropertiesManager = OCMClassMock([QNUserPropertiesManager class]);
  remoteConfigManager.remoteConfigService = mockRemoteConfigService;
  remoteConfigManager.userPropertiesManager = mockUserPropertiesManager;
  remoteConfigManager.productCenterManager = _manager;
  _manager.remoteConfigManager = remoteConfigManager;
  NSMutableArray *oldReplies = [self captureIdentityReplies:@"user_1"];
  [self captureIdentityReplies:@"user_2"];
  [_manager identify:@"user_1" completion:nil];

  // A Remote Config call queued behind the old identify
  __block NSUInteger oldConfigCalls = 0;
  __block NSError *oldConfigError;
  [remoteConfigManager obtainRemoteConfigWithContextKey:@"old" completion:^(QONRemoteConfig * _Nullable remoteConfig, NSError * _Nullable error) {
    oldConfigCalls += 1;
    oldConfigError = error;
  }];

  // An entitlements check queued behind it too; when the old failure delivers it (after
  // the old attempt's guarded section), the user logs out, identifies again and the newer
  // identify queues its own Remote Config call
  __weak QNProductCenterManager *weakManager = _manager;
  __block NSUInteger newConfigCalls = 0;
  [_manager checkEntitlements:^(NSDictionary<NSString *, QONEntitlement *> * _Nonnull result, NSError * _Nullable error) {
    [weakManager logout];
    [weakManager identify:@"user_2" completion:nil];
    [remoteConfigManager obtainRemoteConfigWithContextKey:@"new" completion:^(QONRemoteConfig * _Nullable remoteConfig, NSError * _Nullable error) {
      newConfigCalls += 1;
    }];
  }];

  // When: the old identify fails
  NSError *oldError = [NSError errorWithDomain:@"QonversionTests" code:500 userInfo:nil];
  void (^oldReply)(NSString *, NSError *) = oldReplies[0];
  oldReply(nil, oldError);

  // Then: the old error reaches only the old call; the newer call stays queued
  XCTAssertEqual(oldConfigCalls, 1);
  XCTAssertEqual(oldConfigError, oldError);
  XCTAssertEqual(newConfigCalls, 0);
  XCTAssertFalse([_manager isUserStable]);

  remoteConfigManager.productCenterManager = nil;
  [mockRemoteConfigService stopMocking];
  [mockUserPropertiesManager stopMocking];
}

- (void)testLogout_remoteConfigResetRunsBeforeNewerIdentifyCanRegister {
  // Given: a real logout (the uid is restored); from inside its Remote Config reset a
  // newer identify is started on a worker thread
  _manager.launchingFinished = YES;
  OCMStub([_mockClient shared]).andReturn(_mockClient);
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"QON_install");
  OCMStub([_mockIdentityManager logoutIfNeeded]).andReturn(YES);
  id mockRemoteConfigManager = OCMClassMock([QONRemoteConfigManager class]);
  _manager.remoteConfigManager = mockRemoteConfigManager;
  QNProductCenterManager *manager = _manager;
  __block BOOL isIdentifyBlocked = NO;
  dispatch_semaphore_t identifyFinished = dispatch_semaphore_create(0);
  OCMStub([mockRemoteConfigManager userHasBeenChanged]).andDo(^(NSInvocation *invocation) {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
      [manager identify:@"user_2" completion:nil];
      dispatch_semaphore_signal(identifyFinished);
    });
    isIdentifyBlocked = dispatch_semaphore_wait(identifyFinished, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.2 * NSEC_PER_SEC))) != 0;
  });

  // When
  [_manager logout];
  if (isIdentifyBlocked) {
    dispatch_semaphore_wait(identifyFinished, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5 * NSEC_PER_SEC)));
  }

  // Then: the newer identify could not register (and queue Remote Config work) until
  // the reset was done, because the reset runs inside logout's lock section
  XCTAssertTrue(isIdentifyBlocked);
  [mockRemoteConfigManager stopMocking];
}

- (void)testIdentify_logoutBeforeAsyncErrorDelivery_deliversInterruptionError {
  // Given: the identity reply fails on a worker thread, so the error is queued on the
  // main queue
  _manager.launchingFinished = YES;
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"QON_install");
  NSMutableArray *replies = [self captureIdentityReplies:@"user_1"];
  XCTestExpectation *expectation = [self expectationWithDescription:@"identify completed"];
  __block NSUInteger identifyCalls = 0;
  __block NSError *identifyError;
  [_manager identify:@"user_1" completion:^(QONUser * _Nullable user, NSError * _Nullable error) {
    identifyCalls += 1;
    identifyError = error;
    [expectation fulfill];
  }];
  void (^reply)(NSString *, NSError *) = replies[0];
  NSError *requestError = [NSError errorWithDomain:@"QonversionTests" code:422 userInfo:nil];
  dispatch_semaphore_t replyFinished = dispatch_semaphore_create(0);
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
    XCTAssertFalse([NSThread isMainThread]);
    reply(nil, requestError);
    dispatch_semaphore_signal(replyFinished);
  });
  XCTAssertEqual(dispatch_semaphore_wait(replyFinished, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5 * NSEC_PER_SEC))), 0);
  XCTAssertEqual(identifyCalls, 0);

  // When: the user logs out before the main queue delivers the error
  [_manager logout];

  // Then: the app gets the interruption error once, not the old request error
  [self waitForExpectationsWithTimeout:keyQNTestTimeout handler:nil];
  XCTAssertEqual(identifyCalls, 1);
  XCTAssertEqualObjects(identifyError.localizedDescription, @"Identify was interrupted by logout");
}

- (void)testIdentifyError_callbackLogsOut_laterCallbackGetsInterruption {
  // Given: two callbacks wait for the same identify; the first one logs out
  _manager.launchingFinished = YES;
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"QON_install");
  NSMutableArray *replies = [self captureIdentityReplies:@"user_1"];
  __weak QNProductCenterManager *weakManager = _manager;
  NSError *requestError = [NSError errorWithDomain:@"QonversionTests" code:422 userInfo:nil];
  __block NSError *firstError;
  [_manager identify:@"user_1" completion:^(QONUser * _Nullable user, NSError * _Nullable error) {
    firstError = error;
    [weakManager logout];
  }];
  __block NSError *secondError;
  [_manager identify:@"user_1" completion:^(QONUser * _Nullable user, NSError * _Nullable error) {
    secondError = error;
  }];

  // When: the request fails on the main thread
  void (^reply)(NSString *, NSError *) = replies[0];
  reply(nil, requestError);

  // Then: the first callback gets the request error, the second the interruption error
  XCTAssertEqual(firstError, requestError);
  XCTAssertEqualObjects(secondError.localizedDescription, @"Identify was interrupted by logout");
}

- (void)testRepairFailure_callbackRetryingSameId_sendsNewRequest {
  // Given: a repair of user_1 is in flight and an entitlements check is queued behind it;
  // when the failure delivers that check, it identifies user_1 again
  [self stubUnprovenStoredIdentity:@"user_1"];
  _manager.launchingFinished = YES;
  NSMutableArray *replies = [self captureIdentityReplies:@"user_1"];
  __block NSUInteger firstCalls = 0;
  __block NSError *firstError;
  [_manager identify:@"user_1" completion:^(QONUser * _Nullable user, NSError * _Nullable error) {
    firstCalls += 1;
    firstError = error;
  }];
  __weak QNProductCenterManager *weakManager = _manager;
  __block NSUInteger retryCalls = 0;
  __block NSError *retryError;
  [_manager checkEntitlements:^(NSDictionary<NSString *, QONEntitlement *> * _Nonnull result, NSError * _Nullable error) {
    [weakManager identify:@"user_1" completion:^(QONUser * _Nullable user, NSError * _Nullable error) {
      retryCalls += 1;
      retryError = error;
    }];
  }];

  // When: the repair fails
  NSError *requestError = [NSError errorWithDomain:@"QonversionTests" code:422 userInfo:nil];
  void (^firstReply)(NSString *, NSError *) = replies[0];
  firstReply(nil, requestError);

  // Then: the retry sent its own request instead of joining the failed repair, and only
  // the failed repair's callback got the error
  XCTAssertEqual(replies.count, 2);
  XCTAssertEqual(firstCalls, 1);
  XCTAssertEqual(firstError, requestError);
  XCTAssertEqual(retryCalls, 0);

  // When: the retry succeeds
  void (^retryReply)(NSString *, NSError *) = replies[1];
  retryReply(@"QON_install", nil);

  // Then
  XCTAssertEqual(retryCalls, 1);
  XCTAssertNil(retryError);
}

- (void)testIdentify_cachedResultQueuedThenLogout_deliversInterruptionError {
  // Given: a proven identity, identified again from a worker thread, so the cached
  // result is queued on the main queue
  _manager.launchingFinished = YES;
  OCMStub([_mockUserInfoService obtainCustomIdentityUserID]).andReturn(@"user_1");
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"QON_identified");
  OCMStub([_mockUserInfoService obtainOriginalUserID]).andReturn(@"QON_install");
  OCMReject([_mockIdentityManager identify:[OCMArg any] anonUserID:[OCMArg any] completion:[OCMArg any]]);
  XCTestExpectation *expectation = [self expectationWithDescription:@"identify completed"];
  __block NSUInteger identifyCalls = 0;
  __block QONUser *identifyUser;
  __block NSError *identifyError;
  QNProductCenterManager *manager = _manager;
  dispatch_semaphore_t identifyReturned = dispatch_semaphore_create(0);
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
    [manager identify:@"user_1" completion:^(QONUser * _Nullable user, NSError * _Nullable error) {
      identifyCalls += 1;
      identifyUser = user;
      identifyError = error;
      [expectation fulfill];
    }];
    dispatch_semaphore_signal(identifyReturned);
  });
  XCTAssertEqual(dispatch_semaphore_wait(identifyReturned, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5 * NSEC_PER_SEC))), 0);
  XCTAssertEqual(identifyCalls, 0);

  // When: the user logs out before the main queue delivers the cached result
  [_manager logout];

  // Then: no request was sent, and the app gets the interruption error, not the old user
  [self waitForExpectationsWithTimeout:keyQNTestTimeout handler:nil];
  XCTAssertEqual(identifyCalls, 1);
  XCTAssertNil(identifyUser);
  XCTAssertEqualObjects(identifyError.localizedDescription, @"Identify was interrupted by logout");
  OCMVerifyAll(_mockIdentityManager);
}

- (void)testIdentify_logoutBeforeRegistration_leavesNoStaleLogoutLaunch {
  // Given: a logout lands after identify started but before it registers (injected
  // where identify reads the stored identity, inside its first lock section)
  _manager.launchingFinished = YES;
  OCMStub([_mockClient shared]).andReturn(_mockClient);
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"QON_install");
  OCMStub([_mockIdentityManager logoutIfNeeded]).andReturn(YES);
  [self captureIdentityReplies:@"user_1"];
  __weak QNProductCenterManager *weakManager = _manager;
  __block BOOL didLogout = NO;
  OCMStub([_mockUserInfoService obtainCustomIdentityUserID]).andDo(^(NSInvocation *invocation) {
    if (!didLogout) {
      didLogout = YES;
      [weakManager logout];
    }
  });

  // When
  [_manager identify:@"user_1" completion:nil];

  // Then: the logout ran first, and the identify registered after it clears its launch
  XCTAssertTrue(didLogout);
  XCTAssertFalse(_manager.unhandledLogoutAvailable);
}

// A real Remote Config manager whose loads are rate limited, so a replayed load serves the
// bundled fallback config for "ctx" (the same setup as the Remote Config fallback tests).
- (QONRemoteConfig *)attachRemoteConfigManagerServingFallback {
  QONRemoteConfig *fallbackConfig = OCMClassMock([QONRemoteConfig class]);
  QONRemoteConfigurationSource *fallbackSource = OCMClassMock([QONRemoteConfigurationSource class]);
  OCMStub([fallbackConfig source]).andReturn(fallbackSource);
  OCMStub([fallbackSource contextKey]).andReturn(@"ctx");
  QONFallbackObject *fallbackObject = [QONFallbackObject new];
  fallbackObject.remoteConfigList = [[QONRemoteConfigList alloc] initWithRemoteConfigs:@[fallbackConfig]];
  id mockFallbackService = OCMClassMock([QONFallbackService class]);
  OCMStub([mockFallbackService obtainFallbackData]).andReturn(fallbackObject);
  id mockUserPropertiesManager = OCMClassMock([QNUserPropertiesManager class]);
  OCMStub([mockUserPropertiesManager forceSendProperties:[OCMArg any]]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained QONUserPropertiesEmptyCompletionHandler flushCompletion = nil;
    [invocation getArgument:&flushCompletion atIndex:2];
    if (flushCompletion) {
      flushCompletion();
    }
  });
  NSError *rateLimitError = [NSError errorWithDomain:QonversionErrorDomain code:QONErrorCodeApiRateLimitExceeded userInfo:nil];
  id mockRemoteConfigService = OCMClassMock([QONRemoteConfigService class]);
  OCMStub([mockRemoteConfigService loadRemoteConfig:[OCMArg any]
                                         completion:([OCMArg invokeBlockWithArgs:[NSNull null], rateLimitError, nil])]);

  QONRemoteConfigManager *remoteConfigManager = [QONRemoteConfigManager new];
  remoteConfigManager.remoteConfigService = mockRemoteConfigService;
  remoteConfigManager.fallbackService = mockFallbackService;
  remoteConfigManager.userPropertiesManager = mockUserPropertiesManager;
  remoteConfigManager.productCenterManager = _manager;
  _manager.remoteConfigManager = remoteConfigManager;
  return fallbackConfig;
}

- (void)assertFailedIdentifyDelivers:(BOOL)isRepair {
  // Given: cached entitlements for the current uid; an entitlements check and a Remote
  // Config call queued behind identify(user_1)
  if (isRepair) {
    [self stubUnprovenStoredIdentity:@"user_1"];
  } else {
    OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"QON_install");
  }
  _manager.launchingFinished = YES;
  QONRemoteConfig *fallbackConfig = [self attachRemoteConfigManagerServingFallback];
  QONEntitlement *premium = OCMClassMock([QONEntitlement class]);
  _manager.entitlements = @{@"premium": premium};
  NSMutableArray *replies = [self captureIdentityReplies:@"user_1"];
  __block NSError *identifyError;
  [_manager identify:@"user_1" completion:^(QONUser * _Nullable user, NSError * _Nullable error) {
    identifyError = error;
  }];
  __block NSDictionary *entitlementsResult;
  __block NSError *entitlementsError;
  [_manager checkEntitlements:^(NSDictionary<NSString *, QONEntitlement *> * _Nonnull result, NSError * _Nullable error) {
    entitlementsResult = result;
    entitlementsError = error;
  }];
  __block NSUInteger configCalls = 0;
  __block QONRemoteConfig *configResult;
  __block NSError *configError;
  [_manager.remoteConfigManager obtainRemoteConfigWithContextKey:@"ctx" completion:^(QONRemoteConfig * _Nullable remoteConfig, NSError * _Nullable error) {
    configCalls += 1;
    configResult = remoteConfig;
    configError = error;
  }];
  XCTAssertEqual(configCalls, 0);

  // When: the identity request fails offline
  NSError *offlineError = [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorNotConnectedToInternet userInfo:nil];
  void (^reply)(NSString *, NSError *) = replies[0];
  reply(nil, offlineError);

  // Then: the identify callback gets the original error either way
  XCTAssertEqual(identifyError, offlineError);
  XCTAssertEqual(entitlementsError, offlineError);
  XCTAssertEqual(configCalls, 1);
  if (isRepair) {
    // A failed repair keeps the account: cached entitlements and the replayed Remote
    // Config load (bundled fallback)
    XCTAssertEqual(entitlementsResult.count, 1);
    XCTAssertEqual(entitlementsResult[@"premium"], premium);
    XCTAssertEqual(configResult, fallbackConfig);
    XCTAssertNil(configError);
  } else {
    // An ordinary failure keeps its established result
    XCTAssertNotNil(entitlementsResult);
    XCTAssertEqual(entitlementsResult.count, 0);
    XCTAssertNil(configResult);
    XCTAssertEqual(configError, offlineError);
  }
  _manager.remoteConfigManager.productCenterManager = nil;
}

- (void)testRepairFailure_deliversCachedEntitlementsAndRemoteConfigFallback {
  [self assertFailedIdentifyDelivers:YES];
}

- (void)testOrdinaryFailure_keepsEmptyEntitlementsAndRemoteConfigError {
  [self assertFailedIdentifyDelivers:NO];
}

- (void)assertLateOrdinaryReplyLeavesSameIdRepair:(BOOL)isLateReplySuccess {
  // Given: a stored identity that changes when identify succeeds, on the install uid
  _manager.launchingFinished = YES;
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"QON_install");
  OCMStub([_mockUserInfoService obtainOriginalUserID]).andReturn(@"QON_install");
  __block NSString *storedIdentityId = nil;
  OCMStub([_mockUserInfoService storeCustomIdentityUserID:[OCMArg any]]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSString *value = nil;
    [invocation getArgument:&value atIndex:2];
    storedIdentityId = value;
  });
  OCMStub([_mockUserInfoService obtainCustomIdentityUserID]).andDo(^(NSInvocation *invocation) {
    NSString *value = storedIdentityId;
    [invocation setReturnValue:&value];
  });
  NSMutableArray *replies = [self captureIdentityReplies:@"user_1"];

  // Two ordinary identify(user_1) calls before either replies
  __block NSUInteger ordinaryCalls = 0;
  for (NSUInteger index = 0; index < 2; index++) {
    [_manager identify:@"user_1" completion:^(QONUser * _Nullable user, NSError * _Nullable error) {
      ordinaryCalls += 1;
    }];
  }
  XCTAssertEqual(replies.count, 2);

  // The first succeeds on the install uid and stores user_1 (both ordinary callbacks done)
  void (^firstReply)(NSString *, NSError *) = replies[0];
  firstReply(@"QON_install", nil);
  XCTAssertEqualObjects(storedIdentityId, @"user_1");
  XCTAssertEqual(ordinaryCalls, 2);

  // A later identify(user_1) is a binding repair
  __block NSUInteger repairCalls = 0;
  __block NSError *repairError;
  [_manager identify:@"user_1" completion:^(QONUser * _Nullable user, NSError * _Nullable error) {
    repairCalls += 1;
    repairError = error;
  }];
  XCTAssertEqual(replies.count, 3);

  // When: the second, older ordinary request replies late
  void (^lateReply)(NSString *, NSError *) = replies[1];
  if (isLateReplySuccess) {
    lateReply(@"QON_install", nil);
  } else {
    lateReply(nil, [NSError errorWithDomain:@"QonversionTests" code:500 userInfo:nil]);
  }

  // Then: it does not take the repair's callback, and the repair is still running
  XCTAssertEqual(repairCalls, 0);
  XCTAssertFalse([_manager isUserStable]);

  // When: the repair's own reply arrives
  void (^repairReply)(NSString *, NSError *) = replies[2];
  repairReply(@"QON_install", nil);

  // Then: the repair's callback gets that result exactly once
  XCTAssertEqual(repairCalls, 1);
  XCTAssertNil(repairError);
  XCTAssertEqual(ordinaryCalls, 2);
}

- (void)testRepair_lateOlderOrdinaryErrorDoesNotTakeRepairCallback {
  [self assertLateOrdinaryReplyLeavesSameIdRepair:NO];
}

- (void)testRepair_lateOlderOrdinarySuccessDoesNotTakeRepairCallback {
  [self assertLateOrdinaryReplyLeavesSameIdRepair:YES];
}

- (void)testIdentifyFailure_staleReplyDoesNotFailNewerQueuedEntitlements {
  // Given: identify(user_1) is in flight; after a logout, identify(user_2) runs and an
  // entitlements check queues behind it
  _manager.launchingFinished = YES;
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"QON_install");
  NSMutableArray *oldReplies = [self captureIdentityReplies:@"user_1"];
  [self captureIdentityReplies:@"user_2"];
  [_manager identify:@"user_1" completion:nil];
  [_manager logout];
  [_manager identify:@"user_2" completion:nil];
  __block NSUInteger entitlementsCalls = 0;
  [_manager checkEntitlements:^(NSDictionary<NSString *, QONEntitlement *> * _Nonnull result, NSError * _Nullable error) {
    entitlementsCalls += 1;
  }];

  // When: the old attempt's failure arrives
  void (^oldReply)(NSString *, NSError *) = oldReplies[0];
  oldReply(nil, [NSError errorWithDomain:@"QonversionTests" code:500 userInfo:nil]);

  // Then: the newer identify's queued work is untouched
  XCTAssertEqual(entitlementsCalls, 0);
  XCTAssertEqual(_manager.entitlementsBlocks.count, 1);
}

- (void)testIdentifySuccess_callbackLogsOut_laterCallbackGetsInterruption {
  // Given: two callbacks wait for the same identify; the first one logs out
  _manager.launchingFinished = YES;
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"QON_install");
  NSMutableArray *replies = [self captureIdentityReplies:@"user_1"];
  __weak QNProductCenterManager *weakManager = _manager;
  [_manager identify:@"user_1" completion:^(QONUser * _Nullable user, NSError * _Nullable error) {
    [weakManager logout];
  }];
  __block NSUInteger secondCalls = 0;
  __block QONUser *secondUser;
  __block NSError *secondError;
  [_manager identify:@"user_1" completion:^(QONUser * _Nullable user, NSError * _Nullable error) {
    secondCalls += 1;
    secondUser = user;
    secondError = error;
  }];

  // When
  void (^reply)(NSString *, NSError *) = replies[0];
  reply(@"QON_install", nil);

  // Then: the second callback is rechecked after the first one logged out
  XCTAssertEqual(secondCalls, 1);
  XCTAssertNil(secondUser);
  XCTAssertNotNil(secondError);
}

- (void)testIdentify_followUpLaunchCancelledBeforeStart_replaysQueuedWork {
  // Given: an entitlements check queued behind identify, and a logout injected between
  // the reply (which clears identityInProgress) and the follow-up launch start, so
  // logout itself does not replay the queue
  _manager.launchingFinished = YES;
  OCMStub([_mockClient shared]).andReturn(_mockClient);
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"QON_install");
  NSMutableArray *replies = [self captureIdentityReplies:@"user_1"];
  id mockRemoteConfigManager = OCMClassMock([QONRemoteConfigManager class]);
  _manager.remoteConfigManager = mockRemoteConfigManager;
  __weak QNProductCenterManager *weakManager = _manager;
  OCMStub([mockRemoteConfigManager userHasBeenChanged]).andDo(^(NSInvocation *invocation) {
    [weakManager logout];
  });
  OCMReject([_mockClient launchRequest:QONRequestTriggerIdentify completion:[OCMArg any]]);
  [_manager identify:@"user_1" completion:nil];
  __block BOOL entitlementsDelivered = NO;
  [_manager checkEntitlements:^(NSDictionary<NSString *, QONEntitlement *> * _Nonnull result, NSError * _Nullable error) {
    entitlementsDelivered = YES;
  }];
  XCTAssertFalse(entitlementsDelivered);

  // When: the reply switches the uid; the follow-up launch is cancelled before it starts
  void (^reply)(NSString *, NSError *) = replies[0];
  reply(@"QON_identified", nil);

  // Then: the queued work is replayed
  XCTAssertTrue(entitlementsDelivered);
  OCMVerifyAll(_mockClient);
  [mockRemoteConfigManager stopMocking];
}

- (void)testLogout_deliversCancelledCallbacksAfterLogoutStateChanges {
  // Given: identify(user_1) is in flight on a switched uid
  _manager.launchingFinished = YES;
  OCMStub([_mockClient shared]).andReturn(_mockClient);
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"QON_install");
  OCMStub([_mockIdentityManager identify:@"user_1" anonUserID:[OCMArg any] completion:[OCMArg any]]);
  OCMStub([_mockIdentityManager logoutIfNeeded]).andReturn(YES);
  NSMutableArray<NSString *> *events = [NSMutableArray new];
  OCMStub([_mockUserInfoService storeCustomIdentityUserID:nil]).andDo(^(NSInvocation *invocation) {
    [events addObject:@"clearIdentity"];
  });
  OCMStub([_mockClient setUserID:@"QON_install"]).andDo(^(NSInvocation *invocation) {
    [events addObject:@"restoreUid"];
  });
  [_manager identify:@"user_1" completion:^(QONUser * _Nullable user, NSError * _Nullable error) {
    [events addObject:@"callback"];
  }];

  // When
  [_manager logout];

  // Then: the cancelled callback runs once, after the identity is cleared and the uid restored
  XCTAssertEqualObjects(events, (@[@"clearIdentity", @"restoreUid", @"callback"]));
}

- (void)testLogout_onInstallUid_clearsStoredIdentity {
  // Given: logoutIfNeeded has nothing to switch back (uid is the install uid)
  OCMStub([_mockIdentityManager logoutIfNeeded]).andReturn(NO);

  // When
  [_manager logout];

  // Then: the stale identity is still cleared, so the next identify goes to the network
  OCMVerify([_mockUserInfoService storeCustomIdentityUserID:nil]);
}

- (void)testLogout_onSwitchedUid_clearsStoredIdentityAndRestoresUid {
  // Given
  OCMStub([_mockClient shared]).andReturn(_mockClient);
  OCMStub([_mockIdentityManager logoutIfNeeded]).andReturn(YES);
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"QON_install");

  // When
  [_manager logout];

  // Then
  OCMVerify([_mockUserInfoService storeCustomIdentityUserID:nil]);
  OCMVerify([_mockClient setUserID:@"QON_install"]);
}

@end
