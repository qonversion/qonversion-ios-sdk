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
#import "QNLocalStorage.h"
#import "QONFallbackService.h"
#import "QONRemoteConfigManager.h"
#import "QONRemoteConfigService.h"
#import "QONRemoteConfig.h"
#import "QNUserPropertiesManager.h"
#import "QNStoreKitService.h"
#import "QONUser.h"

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
@property (nonatomic, strong) QNStoreKitService *storeKitService;

- (void)processIdentity:(NSString *)identityId remoteConfigAttempt:(NSUInteger)attempt completions:(NSArray<QONUserInfoCompletionHandler> *)completions;
- (void)handleRestoreCompletedTransactionsFailed:(NSError *)error;

@end

@interface QNProductCenterManagerIdentifyRemoteConfigTests : XCTestCase

@property (nonatomic, strong) id mockClient;
@property (nonatomic, strong) id mockUserInfoService;
@property (nonatomic, strong) id mockIdentityManager;
@property (nonatomic, strong) id mockRemoteConfigManager;
@property (nonatomic, strong) QNProductCenterManager *manager;
@property (nonatomic, copy) QONRemoteConfigCompletionHandler loadReply;

@end

@implementation QNProductCenterManagerIdentifyRemoteConfigTests

- (void)setUp {
  [super setUp];

  _mockClient = OCMClassMock([QNAPIClient class]);
  OCMStub([_mockClient shared]).andReturn(_mockClient);

  _mockUserInfoService = OCMProtocolMock(@protocol(QNUserInfoServiceInterface));
  _mockIdentityManager = OCMClassMock([QNIdentityManager class]);
  id mockLocalStorage = OCMProtocolMock(@protocol(QNLocalStorage));
  id mockFallbackService = OCMClassMock([QONFallbackService class]);

  _manager = [[QNProductCenterManager alloc] initWithUserInfoService:_mockUserInfoService
                                                     identityManager:_mockIdentityManager
                                                        localStorage:mockLocalStorage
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
  _manager.remoteConfigManager = [QONRemoteConfigManager new];
  _manager = nil;

  [super tearDown];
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
  [_manager processIdentity:identityId remoteConfigAttempt:1 completions:@[]];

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
  [_manager processIdentity:identityId remoteConfigAttempt:1 completions:@[]];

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
  [_manager processIdentity:identityId remoteConfigAttempt:1 completions:@[]];

  // Then - the error is propagated to the RC manager without cache changes
  OCMVerify([_mockRemoteConfigManager userChangingRequestFailedWithError:identityError attempt:1]);
  OCMVerifyAll(_mockRemoteConfigManager);
}

// Use the real replay queues. No properties flush or RC transport should run
// while identify is pending or after its failure.
- (QONRemoteConfigManager *)prepareIdentityAttempts:(NSMutableArray<QNIdentityCompletionHandler> *)attempts {
  [_mockRemoteConfigManager stopMocking];
  _mockRemoteConfigManager = nil;
  QONRemoteConfigManager *configs = [QONRemoteConfigManager new];
  configs.productCenterManager = _manager;
  _manager.remoteConfigManager = configs;
  _manager.launchingFinished = YES;
  OCMStub([_mockUserInfoService obtainUserID]).andReturn(@"local");
  OCMStub([_mockIdentityManager identify:[OCMArg any] completion:[OCMArg any]]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained QNIdentityCompletionHandler reply;
    [invocation getArgument:&reply atIndex:3];
    [attempts addObject:[reply copy]];
  });
  return configs;
}

- (void)testFailedIdentifyFinishesQueuedAndFollowingRemoteConfigReads {
  NSMutableArray<QNIdentityCompletionHandler> *attempts = [NSMutableArray new];
  QONRemoteConfigManager *configs = [self prepareIdentityAttempts:attempts];
  NSError *failure = [NSError errorWithDomain:@"test" code:17 userInfo:nil];
  __block NSUInteger singles = 0, selected = 0, all = 0;
  QONRemoteConfigListCompletionHandler list = ^(QONRemoteConfigList *result, NSError *error) {
    XCTAssertNil(result);
    XCTAssertEqual(error, failure);
    selected++;
  };
  QONRemoteConfigListCompletionHandler unfiltered = ^(QONRemoteConfigList *result, NSError *error) {
    XCTAssertNil(result);
    XCTAssertEqual(error, failure);
    all++;
  };
  [_manager identify:@"external" completion:nil];
  [configs obtainRemoteConfigListWithContextKeys:@[@"first"] includeEmptyContextKey:YES completion:list];
  [configs obtainRemoteConfigList:unfiltered];
  [configs obtainRemoteConfigWithContextKey:nil completion:^(QONRemoteConfig *result, NSError *error) {
    XCTAssertNil(result);
    XCTAssertEqual(error, failure);
    singles++;
    // A caller can start its next read directly from the first callback.
    [configs obtainRemoteConfigListWithContextKeys:@[@"second"] includeEmptyContextKey:NO completion:list];
  }];
  XCTAssertEqual(singles + selected + all, 0u);
  XCTAssertEqual(attempts.count, 1u);
  attempts.firstObject(nil, failure);
  XCTAssertEqual(singles, 1u);
  XCTAssertEqual(selected, 2u);
  XCTAssertEqual(all, 1u);
  XCTAssertFalse([_manager isUserStable]);
  [configs obtainRemoteConfigList:unfiltered];
  [configs obtainRemoteConfigWithContextKey:@"later" completion:^(QONRemoteConfig *result, NSError *error) {
    XCTAssertNil(result);
    XCTAssertEqual(error, failure);
    singles++;
  }];
  XCTAssertEqual(singles, 2u);
  XCTAssertEqual(all, 2u);
  XCTAssertEqual(attempts.count, 1u);
}

- (void)testReentrantRetryKeepsItsOwnRemoteConfigWaiters {
  NSMutableArray<QNIdentityCompletionHandler> *attempts = [NSMutableArray new];
  QONRemoteConfigManager *configs = [self prepareIdentityAttempts:attempts];
  NSError *first = [NSError errorWithDomain:@"test" code:1 userInfo:nil];
  NSError *second = [NSError errorWithDomain:@"test" code:2 userInfo:nil];
  NSMutableArray *results = [NSMutableArray new];
  QONRemoteConfigListCompletionHandler list = ^(QONRemoteConfigList *result, NSError *error) {
    XCTAssertNil(result);
    [results addObject:error];
  };
  [_manager identify:@"external" completion:nil];
  [configs obtainRemoteConfigList:list];
  [configs obtainRemoteConfigWithContextKey:@"first" completion:^(QONRemoteConfig *result, NSError *error) {
    XCTAssertEqual(error, first);
    [self.manager identify:@"external" completion:nil];
    [configs obtainRemoteConfigList:list];
  }];
  attempts.firstObject(nil, first);
  XCTAssertEqualObjects(results, (@[first]));
  XCTAssertEqual(attempts.count, 2u);
  attempts.lastObject(nil, second);
  XCTAssertEqualObjects(results, (@[first, second]));
}

- (void)testLateIdentityFailureDoesNotDrainNewerAttempt {
  NSMutableArray<QNIdentityCompletionHandler> *attempts = [NSMutableArray new];
  QONRemoteConfigManager *configs = [self prepareIdentityAttempts:attempts];
  [_manager identify:@"old" completion:nil];
  [_manager identify:@"new" completion:nil];
  NSError *first = [NSError errorWithDomain:@"test" code:1 userInfo:nil];
  NSError *second = [NSError errorWithDomain:@"test" code:2 userInfo:nil];
  NSMutableArray *results = [NSMutableArray new];
  [configs obtainRemoteConfigWithContextKey:@"first" completion:^(QONRemoteConfig *result, NSError *error) {
    [results addObject:error];
  }];
  XCTAssertEqual(attempts.count, 2u);
  attempts.firstObject(nil, first);
  XCTAssertEqual(results.count, 0u);
  attempts.lastObject(nil, second);
  XCTAssertEqualObjects(results, (@[second]));
}

- (void)testFailedRelaunchBeforeIdentifyFinishesList {
  NSMutableArray<QNIdentityCompletionHandler> *attempts = [NSMutableArray new];
  QONRemoteConfigManager *configs = [self prepareIdentityAttempts:attempts];
  NSError *failure = [NSError errorWithDomain:@"test" code:17 userInfo:nil];
  _manager.launchError = failure;
  id partial = OCMPartialMock(_manager);
  __block void (^reply)(QONLaunchResult *, NSError *);
  OCMStub([partial launch:QONRequestTriggerIdentify completion:[OCMArg any]]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained void (^completion)(QONLaunchResult *, NSError *);
    [invocation getArgument:&completion atIndex:3];
    reply = [completion copy];
  });
  NSMutableArray *identityErrors = [NSMutableArray new];
  [_manager identify:@"external" completion:^(QONUser *user, NSError *error) {
    [identityErrors addObject:error];
  }];
  NSMutableArray *results = [NSMutableArray new];
  [configs obtainRemoteConfigList:^(QONRemoteConfigList *result, NSError *error) {
    XCTAssertNil(result);
    [results addObject:error];
  }];
  XCTAssertEqual(results.count, 0u);
  XCTAssertNotNil(reply);
  if (reply) {
    reply(nil, failure);
  }
  XCTAssertEqualObjects(results, (@[failure]));
  XCTAssertEqualObjects(identityErrors, (@[failure]));
  XCTAssertEqual(attempts.count, 0u);
  [partial stopMocking];
}

- (void)testNoOpLogoutDoesNotOrphanWaitersOnAnOutstandingIdentify {
  NSMutableArray<QNIdentityCompletionHandler> *attempts = [NSMutableArray new];
  QONRemoteConfigManager *configs = [self prepareIdentityAttempts:attempts];
  OCMStub([_mockIdentityManager logoutIfNeeded]).andReturn(NO);
  [_manager identify:@"external" completion:nil];
  NSMutableArray *results = [NSMutableArray new];
  [configs obtainRemoteConfigWithContextKey:nil completion:^(QONRemoteConfig *result, NSError *error) {
    [results addObject:error];
  }];
  [_manager logout];
  NSError *failure = [NSError errorWithDomain:@"test" code:17 userInfo:nil];
  attempts.firstObject(nil, failure);
  XCTAssertEqualObjects(results, (@[failure]));
}

- (void)testDeferredIdentifyDoesNotSuppressTheOnlyRelaunchFailure {
  NSMutableArray<QNIdentityCompletionHandler> *attempts = [NSMutableArray new];
  QONRemoteConfigManager *configs = [self prepareIdentityAttempts:attempts];
  NSError *failure = [NSError errorWithDomain:@"test" code:17 userInfo:nil];
  _manager.launchError = failure;
  id partial = OCMPartialMock(_manager);
  __block void (^reply)(QONLaunchResult *, NSError *);
  OCMStub([partial launch:QONRequestTriggerIdentify completion:[OCMArg any]]).andDo(^(NSInvocation *invocation) {
    self.manager.launchingFinished = NO;
    __unsafe_unretained void (^completion)(QONLaunchResult *, NSError *);
    [invocation getArgument:&completion atIndex:3];
    reply = [completion copy];
  });
  [_manager identify:@"first" completion:nil];
  [_manager identify:@"deferred" completion:nil];
  NSMutableArray *results = [NSMutableArray new];
  [configs obtainRemoteConfigWithContextKey:nil completion:^(QONRemoteConfig *result, NSError *error) {
    [results addObject:error];
  }];
  QONRemoteConfigListCompletionHandler list = ^(QONRemoteConfigList *result, NSError *error) {
    [results addObject:error];
  };
  [configs obtainRemoteConfigList:list];
  [configs obtainRemoteConfigListWithContextKeys:@[@"selected"] includeEmptyContextKey:NO completion:list];
  XCTAssertEqual(results.count, 0u);
  XCTAssertNotNil(reply);
  _manager.launchingFinished = YES;
  if (reply) {
    reply(nil, failure);
  }
  XCTAssertEqualObjects(results, (@[failure, failure, failure]));
  [configs obtainRemoteConfigList:list];
  XCTAssertEqual(results.count, 4u);
  XCTAssertEqual(attempts.count, 0u);
  [partial stopMocking];
}

- (void)testDeferredIdentifyDuringAnotherLaunchStillDeliversActiveFailure {
  NSMutableArray<QNIdentityCompletionHandler> *attempts = [NSMutableArray new];
  QONRemoteConfigManager *configs = [self prepareIdentityAttempts:attempts];
  [_manager identify:@"first" completion:nil];
  _manager.launchingFinished = NO;
  [_manager identify:@"deferred" completion:nil];
  _manager.launchingFinished = YES;
  XCTAssertEqual(attempts.count, 1u);
  NSMutableArray *results = [NSMutableArray new];
  [configs obtainRemoteConfigList:^(QONRemoteConfigList *result, NSError *error) {
    [results addObject:error];
  }];
  NSError *failure = [NSError errorWithDomain:@"test" code:17 userInfo:nil];
  attempts.firstObject(nil, failure);
  XCTAssertEqualObjects(results, (@[failure]));
}

- (void)testLogoutDoesNotKeepThePriorIdentifyErrorForNewReads {
  NSMutableArray<QNIdentityCompletionHandler> *attempts = [NSMutableArray new];
  QONRemoteConfigManager *configs = [self prepareIdentityAttempts:attempts];
  OCMStub([_mockIdentityManager logoutIfNeeded]).andReturn(YES);
  [_manager identify:@"external" completion:nil];
  [_manager logout];
  NSError *failure = [NSError errorWithDomain:@"test" code:17 userInfo:nil];
  attempts.firstObject(nil, failure);
  XCTAssertFalse([_manager isUserStable]);
  NSMutableArray *results = [NSMutableArray new];
  [configs obtainRemoteConfigList:^(QONRemoteConfigList *result, NSError *error) {
    [results addObject:error];
  }];
  XCTAssertEqual(results.count, 0u);
  [_manager identify:@"new" completion:nil];
  NSError *next = [NSError errorWithDomain:@"test" code:18 userInfo:nil];
  attempts.lastObject(nil, next);
  XCTAssertEqualObjects(results, (@[next]));
}

- (void)testSuccessAfterNewerFailureDoesNotLeakErrorIntoUnrelatedLaunch {
  NSMutableArray<QNIdentityCompletionHandler> *attempts = [NSMutableArray new];
  QONRemoteConfigManager *configs = [self prepareIdentityAttempts:attempts];
  [_manager identify:@"first" completion:nil];
  [_manager identify:@"second" completion:nil];
  XCTAssertEqual(attempts.count, 2u);
  NSError *failure = [NSError errorWithDomain:@"test" code:17 userInfo:nil];
  attempts.lastObject(nil, failure);
  NSMutableArray *results = [NSMutableArray new];
  QONRemoteConfigListCompletionHandler list = ^(QONRemoteConfigList *result, NSError *error) {
    XCTAssertNil(result);
    [results addObject:error];
  };
  [configs obtainRemoteConfigList:list];
  XCTAssertEqualObjects(results, (@[failure]));
  attempts.firstObject(@"local", nil);
  XCTAssertTrue([_manager isUserStable]);
  _manager.launchingFinished = NO;
  [configs obtainRemoteConfigWithContextKey:@"single" completion:^(QONRemoteConfig *result, NSError *error) {
    XCTAssertNil(result);
    [results addObject:error];
  }];
  [configs obtainRemoteConfigListWithContextKeys:@[@"selected"] includeEmptyContextKey:NO completion:list];
  [configs obtainRemoteConfigList:list];
  XCTAssertEqualObjects(results, (@[failure]));
  // The requests are actually queued, not discarded. Only the next
  // identify failure may complete them with an error.
  _manager.launchingFinished = YES;
  [_manager identify:@"next" completion:nil];
  XCTAssertEqual(attempts.count, 3u);
  NSError *next = [NSError errorWithDomain:@"test" code:18 userInfo:nil];
  attempts.lastObject(nil, next);
  XCTAssertEqualObjects(results, (@[failure, next, next, next]));
}

- (void)testListCallbackRetryOfSameIdentityKeepsItsOwnCompletion {
  NSMutableArray<QNIdentityCompletionHandler> *attempts = [NSMutableArray new];
  QONRemoteConfigManager *configs = [self prepareIdentityAttempts:attempts];
  NSError *first = [NSError errorWithDomain:@"test" code:1 userInfo:nil];
  NSError *second = [NSError errorWithDomain:@"test" code:2 userInfo:nil];
  NSMutableArray *original = [NSMutableArray new];
  NSMutableArray *retry = [NSMutableArray new];
  [_manager identify:@"same" completion:^(QONUser *user, NSError *error) {
    XCTAssertNil(user);
    [original addObject:error];
  }];
  [configs obtainRemoteConfigList:^(QONRemoteConfigList *result, NSError *error) {
    XCTAssertEqual(error, first);
    [self.manager identify:@"same" completion:^(QONUser *user, NSError *retryError) {
      XCTAssertNil(user);
      [retry addObject:retryError];
    }];
  }];
  attempts.firstObject(nil, first);
  XCTAssertEqualObjects(original, (@[first]));
  XCTAssertEqual(attempts.count, 2u);
  XCTAssertEqual(retry.count, 0u);
  attempts.lastObject(nil, second);
  XCTAssertEqualObjects(original, (@[first]));
  XCTAssertEqualObjects(retry, (@[second]));
}

- (void)testOverlappingSameIdentityAttemptsCompleteIndependently {
  NSMutableArray<QNIdentityCompletionHandler> *attempts = [NSMutableArray new];
  [self prepareIdentityAttempts:attempts];
  NSMutableArray *errors = [NSMutableArray new];
  for (NSUInteger i = 0; i < 2; i++) {
    [_manager identify:@"same" completion:^(QONUser *user, NSError *error) {
      XCTAssertEqual(error.code, (NSInteger)i);
      [errors addObject:@(error.code)];
    }];
  }
  XCTAssertEqual(attempts.count, 2u);
  attempts.lastObject(nil, [NSError errorWithDomain:@"test" code:1 userInfo:nil]);
  XCTAssertEqualObjects(errors, (@[@1]));
  attempts.firstObject(nil, [NSError errorWithDomain:@"test" code:0 userInfo:nil]);
  XCTAssertEqualObjects(errors, (@[@1, @0]));
}

- (void)testEarlierSameIdentityFailureCannotCloseNewerAdmission {
  NSMutableArray<QNIdentityCompletionHandler> *attempts = [NSMutableArray new];
  [self prepareIdentityAttempts:attempts];
  NSError *first = [NSError errorWithDomain:@"first" code:1 userInfo:nil];
  NSError *next = [NSError errorWithDomain:@"next" code:2 userInfo:nil];
  __block NSUInteger original = 0, newer = 0, deferred = 0;
  [_manager identify:@"same" completion:^(QONUser *user, NSError *error) {
    XCTAssertNil(user);
    XCTAssertEqual(error, first);
    original++;
  }];
  [_manager identify:@"same" completion:^(QONUser *user, NSError *error) {
    XCTAssertNil(user);
    XCTAssertEqual(error, next);
    newer++;
  }];
  XCTAssertEqual(attempts.count, 2u);
  attempts.firstObject(nil, first);
  _manager.launchingFinished = NO;
  [_manager identify:@"same" completion:^(QONUser *user, NSError *error) {
    XCTAssertNil(user);
    XCTAssertEqual(error, next);
    deferred++;
  }];
  XCTAssertEqual(original, 1u);
  XCTAssertEqual(newer + deferred, 0u);
  XCTAssertEqual(attempts.count, 2u);
  attempts.lastObject(nil, next);
  XCTAssertEqual(original, 1u);
  XCTAssertEqual(newer, 1u);
  XCTAssertEqual(deferred, 1u);
  XCTAssertEqual([[_manager valueForKey:@"pendingIdentityBlocks"] count], 0u);
  XCTAssertEqual([[_manager valueForKey:@"joinableIdentityCallbacks"] count], 0u);
}

- (void)testDeferredCallForTheSameIdentityStillJoinsTheActiveResult {
  NSMutableArray<QNIdentityCompletionHandler> *attempts = [NSMutableArray new];
  [self prepareIdentityAttempts:attempts];
  NSMutableArray *results = [NSMutableArray new];
  [_manager identify:@"same" completion:nil];
  _manager.launchingFinished = NO;
  [_manager identify:@"same" completion:^(QONUser *user, NSError *error) {
    [results addObject:error];
  }];
  _manager.launchingFinished = YES;
  XCTAssertEqual(attempts.count, 1u);
  NSError *failure = [NSError errorWithDomain:@"test" code:1 userInfo:nil];
  attempts.firstObject(nil, failure);
  XCTAssertEqualObjects(results, (@[failure]));
  [_manager identify:@"same" completion:nil];
  attempts.lastObject(nil, [NSError errorWithDomain:@"test" code:2 userInfo:nil]);
  XCTAssertEqualObjects(results, (@[failure]));
}

- (id)stubStoreKitForRestore {
  id storeKit = OCMClassMock([QNStoreKitService class]);
  _manager.storeKitService = storeKit;
  return storeKit;
}

// Exercise identify -> restore -> deferred identify at the public seam. Both
// dispatched requests remain pending until the chosen deterministic reply order.
- (void)checkDeferredRepeatOfIdentity:(NSString *)identity
                      aFinishesFirst:(BOOL)aFirst
                            aSucceeds:(BOOL)aSuccess
                            bSucceeds:(BOOL)bSuccess {
  NSMutableArray<QNIdentityCompletionHandler> *attempts = [NSMutableArray new];
  [self prepareIdentityAttempts:attempts];
  id storeKit = [self stubStoreKitForRestore];
  __block NSString *storedIdentity = @"previous";
  __block QONUser *aUser = nil, *bUser = nil;
  __block NSUInteger aCalls = 0, bCalls = 0, repeatedCalls = 0, restores = 0, writes = 0;
  NSError *aError = [NSError errorWithDomain:@"identify-A" code:1 userInfo:nil];
  NSError *bError = [NSError errorWithDomain:@"identify-B" code:2 userInfo:nil];
  OCMStub([_mockUserInfoService obtainCustomIdentityUserID]).andDo(^(NSInvocation *invocation) {
    NSString *value = storedIdentity;
    [invocation setReturnValue:&value];
  });
  OCMStub([_mockUserInfoService storeCustomIdentityUserID:[OCMArg any]]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSString *value;
    [invocation getArgument:&value atIndex:2];
    storedIdentity = [value copy];
    writes++;
  });
  [_manager identify:@"A" completion:^(QONUser *user, NSError *error) {
    if (aSuccess) {
      XCTAssertNil(error);
      XCTAssertEqualObjects(user.identityId, @"A");
      XCTAssertEqualObjects(user.qonversionId, @"local");
      aUser = user;
    } else {
      XCTAssertNil(user);
      XCTAssertEqual(error, aError);
    }
    aCalls++;
  }];
  [_manager identify:@"B" completion:^(QONUser *user, NSError *error) {
    if (bSuccess) {
      XCTAssertNil(error);
      XCTAssertEqualObjects(user.identityId, @"B");
      XCTAssertEqualObjects(user.qonversionId, @"local");
      bUser = user;
    } else {
      XCTAssertNil(user);
      XCTAssertEqual(error, bError);
    }
    bCalls++;
  }];
  NSError *restoreError = [NSError errorWithDomain:@"restore" code:3 userInfo:nil];
  [_manager restoreTransactions:^(NSDictionary *result, NSError *error) {
    XCTAssertEqual(error, restoreError);
    restores++;
  }];
  BOOL repeatA = [identity isEqualToString:@"A"];
  [_manager identify:identity completion:^(QONUser *user, NSError *error) {
    if (repeatA ? aSuccess : bSuccess) {
      XCTAssertNil(error);
      XCTAssertNotNil(user);
      XCTAssertEqual(user, repeatA ? aUser : bUser);
      XCTAssertEqualObjects(user.identityId, identity);
    } else {
      XCTAssertNil(user);
      XCTAssertEqual(error, repeatA ? aError : bError);
    }
    repeatedCalls++;
  }];
  XCTAssertEqual(attempts.count, 2u);
  XCTAssertEqual(aCalls + bCalls + repeatedCalls + restores, 0u);
  QNIdentityCompletionHandler replyA = attempts[0];
  QNIdentityCompletionHandler replyB = attempts[1];
  if (aFirst) {
    replyA(aSuccess ? @"local" : nil, aSuccess ? nil : aError);
  } else {
    replyB(bSuccess ? @"local" : nil, bSuccess ? nil : bError);
  }
  XCTAssertEqual(aCalls, aFirst ? 1u : 0u);
  XCTAssertEqual(bCalls, aFirst ? 0u : 1u);
  XCTAssertEqual(repeatedCalls, repeatA == aFirst ? 1u : 0u);
  if (aFirst) {
    replyB(bSuccess ? @"local" : nil, bSuccess ? nil : bError);
  } else {
    replyA(aSuccess ? @"local" : nil, aSuccess ? nil : aError);
  }
  XCTAssertEqual(aCalls, 1u);
  XCTAssertEqual(bCalls, 1u);
  XCTAssertEqual(repeatedCalls, 1u);
  XCTAssertEqual(writes, (NSUInteger)aSuccess + (NSUInteger)bSuccess);
  XCTAssertEqual(attempts.count, 2u);
  XCTAssertEqual(restores, 0u);
  XCTAssertEqual([[_manager valueForKey:@"pendingIdentityBlocks"] count], 0u);
  XCTAssertEqual([[_manager valueForKey:@"joinableIdentityCallbacks"] count], 0u);

  [_manager handleRestoreCompletedTransactionsFailed:restoreError];
  XCTAssertEqual(restores, 1u);
  // Preserve the existing retry policy: ff replays the pending ID, but the
  // repeated completion must already have received the original result.
  XCTAssertEqual(attempts.count, aSuccess || bSuccess ? 2u : 3u);
  if (!aSuccess && !bSuccess) {
    attempts.lastObject(nil, [NSError errorWithDomain:@"replay" code:4 userInfo:nil]);
  }
  XCTAssertEqual(repeatedCalls, 1u);
  XCTAssertEqual([[_manager valueForKey:@"pendingIdentityBlocks"] count], 0u);
  storedIdentity = @"previous";
  NSUInteger beforeFollowing = attempts.count;
  [_manager identify:identity completion:nil];
  XCTAssertEqual(attempts.count, beforeFollowing + 1);
  attempts.lastObject(nil, [NSError errorWithDomain:@"following" code:5 userInfo:nil]);
  XCTAssertEqual(aCalls, 1u);
  XCTAssertEqual(bCalls, 1u);
  XCTAssertEqual(repeatedCalls, 1u);
  XCTAssertEqual(restores, 1u);
  XCTAssertEqual([[_manager valueForKey:@"pendingIdentityBlocks"] count], 0u);
  XCTAssertEqual([[_manager valueForKey:@"joinableIdentityCallbacks"] count], 0u);
  OCMVerify(times(1), [storeKit restore]);
  [storeKit stopMocking];
}

- (void)testDeferredRepeatA_ReplyAFirst_SS {
  [self checkDeferredRepeatOfIdentity:@"A" aFinishesFirst:YES aSucceeds:YES bSucceeds:YES];
}

- (void)testDeferredRepeatA_ReplyAFirst_SF {
  [self checkDeferredRepeatOfIdentity:@"A" aFinishesFirst:YES aSucceeds:YES bSucceeds:NO];
}

- (void)testDeferredRepeatA_ReplyAFirst_FS {
  [self checkDeferredRepeatOfIdentity:@"A" aFinishesFirst:YES aSucceeds:NO bSucceeds:YES];
}

- (void)testDeferredRepeatA_ReplyAFirst_FF {
  [self checkDeferredRepeatOfIdentity:@"A" aFinishesFirst:YES aSucceeds:NO bSucceeds:NO];
}

- (void)testDeferredRepeatA_ReplyBFirst_SS {
  [self checkDeferredRepeatOfIdentity:@"A" aFinishesFirst:NO aSucceeds:YES bSucceeds:YES];
}

- (void)testDeferredRepeatA_ReplyBFirst_SF {
  [self checkDeferredRepeatOfIdentity:@"A" aFinishesFirst:NO aSucceeds:YES bSucceeds:NO];
}

- (void)testDeferredRepeatA_ReplyBFirst_FS {
  [self checkDeferredRepeatOfIdentity:@"A" aFinishesFirst:NO aSucceeds:NO bSucceeds:YES];
}

- (void)testDeferredRepeatA_ReplyBFirst_FF {
  [self checkDeferredRepeatOfIdentity:@"A" aFinishesFirst:NO aSucceeds:NO bSucceeds:NO];
}

- (void)testDeferredRepeatB_ReplyAFirst_SS {
  [self checkDeferredRepeatOfIdentity:@"B" aFinishesFirst:YES aSucceeds:YES bSucceeds:YES];
}

- (void)testDeferredRepeatB_ReplyAFirst_SF {
  [self checkDeferredRepeatOfIdentity:@"B" aFinishesFirst:YES aSucceeds:YES bSucceeds:NO];
}

- (void)testDeferredRepeatB_ReplyAFirst_FS {
  [self checkDeferredRepeatOfIdentity:@"B" aFinishesFirst:YES aSucceeds:NO bSucceeds:YES];
}

- (void)testDeferredRepeatB_ReplyAFirst_FF {
  [self checkDeferredRepeatOfIdentity:@"B" aFinishesFirst:YES aSucceeds:NO bSucceeds:NO];
}

- (void)testDeferredRepeatB_ReplyBFirst_SS {
  [self checkDeferredRepeatOfIdentity:@"B" aFinishesFirst:NO aSucceeds:YES bSucceeds:YES];
}

- (void)testDeferredRepeatB_ReplyBFirst_SF {
  [self checkDeferredRepeatOfIdentity:@"B" aFinishesFirst:NO aSucceeds:YES bSucceeds:NO];
}

- (void)testDeferredRepeatB_ReplyBFirst_FS {
  [self checkDeferredRepeatOfIdentity:@"B" aFinishesFirst:NO aSucceeds:NO bSucceeds:YES];
}

- (void)testDeferredRepeatB_ReplyBFirst_FF {
  [self checkDeferredRepeatOfIdentity:@"B" aFinishesFirst:NO aSucceeds:NO bSucceeds:NO];
}

- (void)testBareManagerLazilyCreatesAdmissionForBothIdentities {
  _manager = [QNProductCenterManager new];
  [_manager setValue:_mockUserInfoService forKey:@"userInfoService"];
  [_manager setValue:_mockIdentityManager forKey:@"identityManager"];
  NSMutableArray<QNIdentityCompletionHandler> *attempts = [NSMutableArray new];
  [self prepareIdentityAttempts:attempts];
  __block NSUInteger originals = 0, repeated = 0;
  NSError *failure = [NSError errorWithDomain:@"test" code:1 userInfo:nil];
  for (NSString *identity in @[@"A", @"B"]) {
    [_manager identify:identity completion:^(QONUser *user, NSError *error) {
      XCTAssertNil(user);
      XCTAssertEqual(error, failure);
      originals++;
    }];
  }
  _manager.launchingFinished = NO;
  for (NSString *identity in @[@"A", @"B"]) {
    [_manager identify:identity completion:^(QONUser *user, NSError *error) {
      XCTAssertNil(user);
      XCTAssertEqual(error, failure);
      repeated++;
    }];
  }
  XCTAssertEqual(attempts.count, 2u);
  attempts.firstObject(nil, failure);
  XCTAssertEqual(originals, 1u);
  XCTAssertEqual(repeated, 1u);
  attempts.lastObject(nil, failure);
  XCTAssertEqual(originals, 2u);
  XCTAssertEqual(repeated, 2u);
  XCTAssertEqual([[_manager valueForKey:@"pendingIdentityBlocks"] count], 0u);
  XCTAssertEqual([[_manager valueForKey:@"joinableIdentityCallbacks"] count], 0u);
}

- (void)checkSameIdentityDuringStorageWithPublishedID:(BOOL)published {
  NSMutableArray<QNIdentityCompletionHandler> *attempts = [NSMutableArray new];
  [self prepareIdentityAttempts:attempts];
  id storeKit = [self stubStoreKitForRestore];
  __block NSString *storedIdentity = @"previous";
  __block BOOL storing = NO;
  __block NSUInteger writes = 0, original = 0, deferred = 0, restores = 0;
  OCMStub([_mockUserInfoService obtainCustomIdentityUserID]).andDo(^(NSInvocation *invocation) {
    NSString *value = storedIdentity;
    [invocation setReturnValue:&value];
  });
  OCMStub([_mockUserInfoService storeCustomIdentityUserID:@"same"]).andDo(^(NSInvocation *invocation) {
    writes++;
    storing = YES;
    if (published) {
      storedIdentity = @"same";
    }
    // Admission must stay open both before and after the write publishes
    // its value, until the storage call itself returns.
    [self.manager identify:@"same" completion:^(QONUser *user, NSError *error) {
      XCTAssertFalse(storing);
      XCTAssertNil(error);
      XCTAssertEqualObjects(user.identityId, @"same");
      deferred++;
    }];
    XCTAssertEqual(original, 0u);
    XCTAssertEqual(deferred, 0u);
    storedIdentity = @"same";
    storing = NO;
  });
  [_manager identify:@"same" completion:^(QONUser *user, NSError *error) {
    XCTAssertFalse(storing);
    XCTAssertNil(error);
    XCTAssertEqualObjects(user.identityId, @"same");
    original++;
  }];
  NSError *restoreError = [NSError errorWithDomain:@"restore" code:1 userInfo:nil];
  [_manager restoreTransactions:^(NSDictionary *result, NSError *error) {
    XCTAssertEqual(error, restoreError);
    restores++;
  }];
  XCTAssertEqual(attempts.count, 1u);
  XCTAssertEqual(original + deferred + restores, 0u);
  attempts.firstObject(@"local", nil);
  XCTAssertEqual(writes, 1u);
  XCTAssertEqual(original, 1u);
  XCTAssertEqual(deferred, 1u);
  XCTAssertFalse([_manager hasPendingIdentity]);
  [_manager handleRestoreCompletedTransactionsFailed:restoreError];
  XCTAssertEqual(restores, 1u);
  XCTAssertEqual(attempts.count, 1u);
  XCTAssertFalse([_manager hasPendingIdentity]);
  XCTAssertTrue([_manager isUserStable]);

  // A later real attempt for this ID must not discover any unreplayed
  // completion left behind by the restore-time call.
  storedIdentity = @"previous";
  [_manager identify:@"same" completion:nil];
  XCTAssertEqual(attempts.count, 2u);
  attempts.lastObject(nil, [NSError errorWithDomain:@"test" code:2 userInfo:nil]);
  XCTAssertEqual(original, 1u);
  XCTAssertEqual(deferred, 1u);
  XCTAssertEqual(writes, 1u);
  XCTAssertEqual(restores, 1u);
  OCMVerify(times(2), [_mockIdentityManager identify:@"same" completion:[OCMArg any]]);
  OCMVerify(times(1), [storeKit restore]);
  [storeKit stopMocking];
}

- (void)testSameIdentityDuringRestoreJoinsBeforeStoragePublishes {
  [self checkSameIdentityDuringStorageWithPublishedID:NO];
}

- (void)testSameIdentityDuringRestoreJoinsBeforeStorageReturns {
  [self checkSameIdentityDuringStorageWithPublishedID:YES];
}

- (void)testStaleIdentityReadAfterSuccessDuringRestoreIsReevaluated {
  NSMutableArray<QNIdentityCompletionHandler> *attempts = [NSMutableArray new];
  [self prepareIdentityAttempts:attempts];
  id storeKit = [self stubStoreKitForRestore];
  __block NSString *storedIdentity = @"previous";
  __block BOOL finishDuringRead = NO;
  __block NSUInteger staleReads = 0, writes = 0, original = 0, following = 0, restores = 0;
  OCMStub([_mockUserInfoService obtainCustomIdentityUserID]).andDo(^(NSInvocation *invocation) {
    // Model a reader suspended after loading the old value, before it
    // reaches admission. The response closes its batch before we resume.
    NSString *value = storedIdentity;
    if (finishDuringRead) {
      finishDuringRead = NO;
      staleReads++;
      attempts.firstObject(@"local", nil);
      XCTAssertEqual(original, 1u);
      XCTAssertEqual(following, 0u);
    }
    [invocation setReturnValue:&value];
  });
  OCMStub([_mockUserInfoService storeCustomIdentityUserID:@"same"]).andDo(^(NSInvocation *invocation) {
    writes++;
    storedIdentity = @"same";
  });
  [_manager identify:@"same" completion:^(QONUser *user, NSError *error) {
    XCTAssertNil(error);
    XCTAssertEqualObjects(user.identityId, @"same");
    original++;
  }];
  NSError *restoreError = [NSError errorWithDomain:@"restore" code:1 userInfo:nil];
  [_manager restoreTransactions:^(NSDictionary *result, NSError *error) {
    XCTAssertEqual(error, restoreError);
    restores++;
  }];
  XCTAssertEqual(attempts.count, 1u);
  finishDuringRead = YES;
  [_manager identify:@"same" completion:^(QONUser *user, NSError *error) {
    XCTAssertNil(error);
    XCTAssertEqualObjects(user.identityId, @"same");
    following++;
  }];
  XCTAssertEqual(staleReads, 1u);
  XCTAssertEqual(writes, 1u);
  XCTAssertEqual(original, 1u);
  XCTAssertEqual(following, 1u);
  XCTAssertFalse([_manager hasPendingIdentity]);
  [_manager handleRestoreCompletedTransactionsFailed:restoreError];
  XCTAssertEqual(restores, 1u);
  XCTAssertEqual(attempts.count, 1u);
  XCTAssertFalse([_manager hasPendingIdentity]);
  XCTAssertTrue([_manager isUserStable]);
  storedIdentity = @"previous";
  [_manager identify:@"same" completion:nil];
  XCTAssertEqual(attempts.count, 2u);
  attempts.lastObject(nil, [NSError errorWithDomain:@"test" code:2 userInfo:nil]);
  XCTAssertEqual(original, 1u);
  XCTAssertEqual(following, 1u);
  XCTAssertEqual(writes, 1u);
  XCTAssertEqual(staleReads, 1u);
  XCTAssertEqual(restores, 1u);
  OCMVerify(times(2), [_mockIdentityManager identify:@"same" completion:[OCMArg any]]);
  OCMVerify(times(1), [storeKit restore]);
  [storeKit stopMocking];
}

// The second dispatch still owns both callbacks. A failed repeat must
// not make a successfully stored identity pending again (DEV-2129).
- (void)checkStoredIdentityAfterFailedRepeatWithOlderMarker:(BOOL)olderMarker {
  NSMutableArray<QNIdentityCompletionHandler> *attempts = [NSMutableArray new];
  QONRemoteConfigManager *configs = [self prepareIdentityAttempts:attempts];
  id service = [self stubLoadForConfigs:configs];
  id storeKit = [self stubStoreKitForRestore];
  __block NSString *storedIdentity = @"previous";
  OCMStub([_mockUserInfoService obtainCustomIdentityUserID]).andDo(^(NSInvocation *invocation) {
    NSString *value = storedIdentity;
    [invocation setReturnValue:&value];
  });
  OCMStub([_mockUserInfoService storeCustomIdentityUserID:@"same"]).andDo(^(NSInvocation *invocation) {
    storedIdentity = @"same";
  });
  NSError *failure = [NSError errorWithDomain:@"identify" code:7 userInfo:nil];
  NSError *restoreError = [NSError errorWithDomain:@"restore" code:8 userInfo:nil];
  __block NSUInteger first = 0, second = 0, joined = 0, restored = 0, entitlements = 0, reads = 0;
  [_manager identify:@"same" completion:^(QONUser *user, NSError *error) {
    XCTAssertEqualObjects(user.identityId, @"same");
    XCTAssertNil(error);
    first++;
  }];
  [_manager identify:@"same" completion:^(QONUser *user, NSError *error) {
    XCTAssertNil(user);
    XCTAssertEqual(error, failure);
    second++;
  }];
  XCTAssertEqual(attempts.count, 2u);
  attempts.firstObject(@"local", nil);
  XCTAssertEqual(first, 1u);
  [_manager restoreTransactions:^(NSDictionary *result, NSError *error) {
    XCTAssertEqual(error, restoreError);
    restored++;
  }];
  if (olderMarker) {
    [_manager identify:@"other" completion:nil];
    XCTAssertTrue([_manager hasPendingIdentity]);
  }
  [_manager identify:@"same" completion:^(QONUser *user, NSError *error) {
    XCTAssertNil(user);
    XCTAssertEqual(error, failure);
    joined++;
  }];
  XCTAssertEqual(second + joined, 0u);
  XCTAssertFalse([_manager hasPendingIdentity]);
  attempts[1](nil, failure);
  XCTAssertEqual(second, 1u);
  XCTAssertEqual(joined, 1u);
  [_manager checkEntitlements:^(NSDictionary *result, NSError *error) {
    XCTAssertEqual(error, restoreError);
    entitlements++;
  }];
  XCTAssertEqual(entitlements, 0u);
  [_manager handleRestoreCompletedTransactionsFailed:restoreError];
  XCTAssertEqual(restored, 1u);
  XCTAssertEqual(entitlements, 1u);
  XCTAssertTrue([_manager isUserStable]);
  QONRemoteConfig *fresh = [QONRemoteConfig new];
  [configs obtainRemoteConfigWithContextKey:@"key" completion:^(QONRemoteConfig *config, NSError *error) {
    XCTAssertNil(error);
    XCTAssertEqual(config, fresh);
    reads++;
  }];
  XCTAssertEqual(reads, 0u);
  XCTAssertNotNil(self.loadReply);
  if (self.loadReply) {
    self.loadReply(fresh, nil);
  }
  XCTAssertEqual(reads, 1u);
  XCTAssertEqual(first + second + joined, 3u);
  XCTAssertEqual(attempts.count, 2u);
  OCMVerify(times(1), [service loadRemoteConfig:@"key" completion:[OCMArg any]]);
  [(id)configs.userPropertiesManager stopMocking];
  [service stopMocking];
  [storeKit stopMocking];
}

- (void)testFailedRepeatOfStoredIdentityDoesNotStrandEntitlementsOrFailReads {
  [self checkStoredIdentityAfterFailedRepeatWithOlderMarker:NO];
}

- (void)testJoiningStoredIdentityClearsEarlierDeferredMarker {
  [self checkStoredIdentityAfterFailedRepeatWithOlderMarker:YES];
}

- (void)checkDispatchDuringStorageWithJoin:(BOOL)join logout:(BOOL)logout {
  NSMutableArray<QNIdentityCompletionHandler> *attempts = [NSMutableArray new];
  [self prepareIdentityAttempts:attempts];
  id storeKit = [self stubStoreKitForRestore];
  __block NSString *storedIdentity = @"previous";
  __block NSUInteger replies = 0, restored = 0;
  NSError *failure = [NSError errorWithDomain:@"identify" code:7 userInfo:nil];
  NSError *restoreError = [NSError errorWithDomain:@"restore" code:8 userInfo:nil];
  OCMStub([_mockIdentityManager logoutIfNeeded]).andReturn(YES);
  OCMStub([_mockUserInfoService obtainCustomIdentityUserID]).andDo(^(NSInvocation *invocation) {
    NSString *value = storedIdentity;
    [invocation setReturnValue:&value];
  });
  __block BOOL firstStore = YES;
  OCMStub([_mockUserInfoService storeCustomIdentityUserID:@"same"]).andDo(^(NSInvocation *invocation) {
    if (!firstStore) {
      storedIdentity = @"same";
      return;
    }
    firstStore = NO;
    QONUserInfoCompletionHandler repeat = ^(QONUser *user, NSError *error) {
      if (join) {
        XCTAssertNil(user);
        XCTAssertEqual(error, failure);
      } else {
        XCTAssertEqualObjects(user.identityId, @"same");
        XCTAssertNil(error);
      }
      replies++;
    };
    if (logout) {
      // The write became visible, then logout removed it before it returned.
      storedIdentity = @"same";
      [self.manager logout];
      storedIdentity = nil;
    }
    [self.manager identify:@"same" completion:repeat];
    [self.manager restoreTransactions:^(NSDictionary *result, NSError *error) {
      XCTAssertEqual(error, restoreError);
      restored++;
    }];
    if (join) {
      [self.manager identify:@"same" completion:repeat];
    }
    XCTAssertTrue([self.manager hasPendingIdentity]);
    if (!logout) {
      storedIdentity = @"same";
    }
  });
  [_manager identify:@"same" completion:nil];
  attempts.firstObject(@"local", nil);
  XCTAssertEqual(attempts.count, 2u);
  XCTAssertEqual(replies, 0u);
  XCTAssertEqual([_manager hasPendingIdentity], !join || logout);
  // A new dispatch owns its marker until it finishes. A join that belongs
  // to a new login must also survive the previous login's store.
  attempts.lastObject(join ? nil : @"local", join ? failure : nil);
  [_manager handleRestoreCompletedTransactionsFailed:restoreError];
  XCTAssertEqual(attempts.count, logout ? 3u : 2u);
  if (logout && attempts.count == 3) {
    attempts.lastObject(nil, failure);
  }
  XCTAssertEqual([_manager isUserStable], !logout);
  XCTAssertEqual(replies, join ? 2u : 1u);
  XCTAssertEqual(restored, 1u);
  [storeKit stopMocking];
}

- (void)testDeferredJoinOfDispatchStartedDuringStorageDoesNotLatchItsFailure {
  [self checkDispatchDuringStorageWithJoin:YES logout:NO];
}

- (void)testIndependentDispatchDuringStorageKeepsItsMarker {
  [self checkDispatchDuringStorageWithJoin:NO logout:NO];
}

- (void)testJoinAfterLogoutIsNotSatisfiedByPreLogoutStore {
  [self checkDispatchDuringStorageWithJoin:YES logout:YES];
}

// An independent repeat owns its pending marker until its own reply.
// Once both the store and the failure have arrived, neither order should
// strand reads or cause a third dispatch for the identity already stored.
- (void)checkIndependentFailureDuringStore:(BOOL)failFirst logout:(BOOL)logout {
  NSMutableArray<QNIdentityCompletionHandler> *attempts = [NSMutableArray new];
  QONRemoteConfigManager *configs = [self prepareIdentityAttempts:attempts];
  id service = [self stubLoadForConfigs:configs];
  id storeKit = [self stubStoreKitForRestore];
  __block NSString *storedIdentity = @"previous";
  __block NSUInteger repeats = 0, entitlements = 0, reads = 0;
  NSError *failure = [NSError errorWithDomain:@"identify" code:7 userInfo:nil];
  NSError *restoreError = [NSError errorWithDomain:@"restore" code:8 userInfo:nil];
  OCMStub([_mockIdentityManager logoutIfNeeded]).andReturn(YES);
  OCMStub([_mockUserInfoService obtainCustomIdentityUserID]).andDo(^(NSInvocation *invocation) {
    NSString *value = storedIdentity;
    [invocation setReturnValue:&value];
  });
  OCMStub([_mockUserInfoService storeCustomIdentityUserID:@"same"]).andDo(^(NSInvocation *invocation) {
    if (logout) {
      storedIdentity = @"same";
      [self.manager logout];
      storedIdentity = nil;
    }
    [self.manager identify:@"same" completion:^(QONUser *user, NSError *error) {
      XCTAssertNil(user);
      XCTAssertEqual(error, failure);
      repeats++;
    }];
    [self.manager restoreTransactions:^(NSDictionary *result, NSError *error) {
      XCTAssertEqual(error, restoreError);
    }];
    if (failFirst) {
      attempts.lastObject(nil, failure);
      XCTAssertTrue([self.manager hasPendingIdentity]);
    }
    if (!logout) {
      storedIdentity = @"same";
    }
  });
  [_manager identify:@"same" completion:nil];
  attempts.firstObject(@"local", nil);
  XCTAssertEqual(attempts.count, 2u);
  if (!failFirst) {
    XCTAssertTrue([_manager hasPendingIdentity]);
    attempts.lastObject(nil, failure);
  }
  XCTAssertEqual(repeats, 1u);
  XCTAssertEqual([_manager hasPendingIdentity], logout);
  [_manager checkEntitlements:^(NSDictionary *result, NSError *error) {
    XCTAssertEqual(error, logout ? failure : restoreError);
    entitlements++;
  }];
  XCTAssertEqual(entitlements, 0u);
  [_manager handleRestoreCompletedTransactionsFailed:restoreError];
  XCTAssertEqual(attempts.count, logout ? 3u : 2u);
  if (logout && attempts.count == 3) {
    attempts.lastObject(nil, failure);
  }
  XCTAssertEqual(entitlements, 1u);
  XCTAssertEqual([_manager isUserStable], !logout);
  QONRemoteConfig *fresh = [QONRemoteConfig new];
  [configs obtainRemoteConfigWithContextKey:@"key" completion:^(QONRemoteConfig *config, NSError *error) {
    XCTAssertEqual(error, logout ? failure : nil);
    XCTAssertEqual(config, logout ? nil : fresh);
    reads++;
  }];
  XCTAssertEqual(self.loadReply != nil, !logout);
  if (self.loadReply) {
    self.loadReply(fresh, nil);
  }
  XCTAssertEqual(reads, 1u);
  XCTAssertEqual(repeats, 1u);
  [(id)configs.userPropertiesManager stopMocking];
  [service stopMocking];
  [storeKit stopMocking];
}

- (void)testIndependentFailureBeforeStoreDoesNotPoisonReads {
  [self checkIndependentFailureDuringStore:YES logout:NO];
}

- (void)testIndependentFailureAfterStoreDoesNotPoisonReads {
  [self checkIndependentFailureDuringStore:NO logout:NO];
}

- (void)testIndependentFailureBeforePreLogoutStoreReturnsStillNeedsReplay {
  [self checkIndependentFailureDuringStore:YES logout:YES];
}

- (void)testIndependentFailureAfterPreLogoutStoreReturnsStillNeedsReplay {
  [self checkIndependentFailureDuringStore:NO logout:YES];
}

// A failed dispatch closes its joinable batch before calling the app.
// A retry from that callback can therefore be genuinely unsent when
// the older store publishes. Its own callback still needs a result.
- (void)checkRetryAfterBatchClosedDuringStore:(BOOL)logout {
  NSMutableArray<QNIdentityCompletionHandler> *attempts = [NSMutableArray new];
  QONRemoteConfigManager *configs = [self prepareIdentityAttempts:attempts];
  id service = [self stubLoadForConfigs:configs];
  id storeKit = [self stubStoreKitForRestore];
  __block NSString *storedIdentity = @"previous";
  __block NSUInteger originals = 0, failures = 0, retries = 0, reads = 0, entitlements = 0;
  NSError *failure = [NSError errorWithDomain:@"identify" code:7 userInfo:nil];
  NSError *restoreError = [NSError errorWithDomain:@"restore" code:8 userInfo:nil];
  NSError *replayError = [NSError errorWithDomain:@"replay" code:9 userInfo:nil];
  OCMStub([_mockIdentityManager logoutIfNeeded]).andReturn(YES);
  OCMStub([_mockUserInfoService obtainCustomIdentityUserID]).andDo(^(NSInvocation *invocation) {
    NSString *value = storedIdentity;
    [invocation setReturnValue:&value];
  });
  QONRemoteConfig *fresh = [QONRemoteConfig new];
  OCMStub([_mockUserInfoService storeCustomIdentityUserID:@"same"]).andDo(^(NSInvocation *invocation) {
    [self.manager identify:@"same" completion:^(QONUser *user, NSError *error) {
      XCTAssertEqual(error, failure);
      failures++;
      if (logout) {
        storedIdentity = @"same";
        [self.manager logout];
        storedIdentity = nil;
      }
      [self.manager identify:@"same" completion:^(QONUser *retryUser, NSError *retryError) {
        XCTAssertEqual(retryError, logout ? replayError : nil);
        XCTAssertEqualObjects(retryUser.identityId, logout ? nil : @"same");
        retries++;
      }];
      [configs obtainRemoteConfigWithContextKey:@"key" completion:^(QONRemoteConfig *config, NSError *readError) {
        XCTAssertEqual(readError, logout ? replayError : nil);
        XCTAssertEqual(config, logout ? nil : fresh);
        reads++;
      }];
      [self.manager checkEntitlements:^(NSDictionary *result, NSError *entitlementError) {
        XCTAssertEqual(entitlementError, logout ? replayError : restoreError);
        entitlements++;
      }];
    }];
    [self.manager restoreTransactions:^(NSDictionary *result, NSError *error) {
      XCTAssertEqual(error, restoreError);
    }];
    attempts.lastObject(nil, failure);
    XCTAssertEqual(failures, 1u);
    XCTAssertEqual(retries + reads + entitlements, 0u);
    XCTAssertTrue([self.manager hasPendingIdentity]);
    if (!logout) {
      storedIdentity = @"same";
    }
  });
  [_manager identify:@"same" completion:^(QONUser *user, NSError *error) {
    XCTAssertNil(error);
    originals++;
  }];
  attempts.firstObject(@"local", nil);
  XCTAssertEqual(originals, 1u);
  XCTAssertEqual(attempts.count, 2u);
  XCTAssertEqual([_manager hasPendingIdentity], logout);
  XCTAssertEqual(retries, logout ? 0u : 1u);
  XCTAssertEqual(reads + entitlements, 0u);
  [_manager handleRestoreCompletedTransactionsFailed:restoreError];
  XCTAssertEqual(attempts.count, logout ? 3u : 2u);
  if (logout && attempts.count == 3) {
    attempts.lastObject(nil, replayError);
  }
  XCTAssertEqual(self.loadReply != nil, !logout);
  if (self.loadReply) {
    self.loadReply(fresh, nil);
  }
  XCTAssertEqual(reads, 1u);
  XCTAssertEqual(entitlements, 1u);
  XCTAssertEqual([_manager isUserStable], !logout);
  XCTAssertEqual(retries, 1u);
  // A later failure must not find any of the original callbacks.
  storedIdentity = @"previous";
  [_manager identify:@"same" completion:nil];
  attempts.lastObject(nil, replayError);
  XCTAssertEqual(retries, 1u);
  XCTAssertEqual(failures, 1u);
  XCTAssertEqual(originals, 1u);
  XCTAssertEqual(reads + entitlements, 2u);
  [(id)configs.userPropertiesManager stopMocking];
  [service stopMocking];
  [storeKit stopMocking];
}

- (void)testUnsentRetryFromFailureCallbackCompletesWithOverlappingStore {
  [self checkRetryAfterBatchClosedDuringStore:NO];
}

- (void)testUnsentRetryAfterLogoutWaitsForItsOwnDispatch {
  [self checkRetryAfterBatchClosedDuringStore:YES];
}

- (void)checkUnsentRetryBeforeOlderSuccessWithLogout:(BOOL)logout {
  NSMutableArray<QNIdentityCompletionHandler> *attempts = [NSMutableArray new];
  [self prepareIdentityAttempts:attempts];
  id storeKit = [self stubStoreKitForRestore];
  __block NSString *storedIdentity = @"previous";
  __block NSUInteger originals = 0, failures = 0, retries = 0;
  NSError *failure = [NSError errorWithDomain:@"identify" code:7 userInfo:nil];
  NSError *next = [NSError errorWithDomain:@"later" code:8 userInfo:nil];
  OCMStub([_mockIdentityManager logoutIfNeeded]).andReturn(YES);
  OCMStub([_mockUserInfoService obtainCustomIdentityUserID]).andDo(^(NSInvocation *invocation) {
    NSString *value = storedIdentity;
    [invocation setReturnValue:&value];
  });
  OCMStub([_mockUserInfoService storeCustomIdentityUserID:@"same"]).andDo(^(NSInvocation *invocation) {
    XCTAssertEqual(retries, 0u);
    storedIdentity = @"same";
  });
  [_manager identify:@"same" completion:^(QONUser *user, NSError *error) {
    XCTAssertNil(error);
    originals++;
  }];
  [_manager identify:@"same" completion:^(QONUser *user, NSError *error) {
    XCTAssertEqual(error, failure);
    failures++;
    if (logout) {
      [self.manager logout];
      storedIdentity = nil;
    }
    for (NSUInteger i = 0; i < 2; i++) {
      [self.manager identify:@"same" completion:^(QONUser *retryUser, NSError *retryError) {
        XCTAssertEqual(retryError, logout ? next : nil);
        XCTAssertEqualObjects(retryUser.identityId, logout ? nil : @"same");
        retries++;
      }];
    }
  }];
  [_manager restoreTransactions:^(NSDictionary *result, NSError *error) {
    XCTAssertEqual(error, next);
  }];
  XCTAssertEqual(attempts.count, 2u);
  attempts.lastObject(nil, failure);
  XCTAssertEqual(failures, 1u);
  XCTAssertEqual(retries, 0u);
  XCTAssertTrue([_manager hasPendingIdentity]);
  attempts.firstObject(@"local", nil);
  XCTAssertEqual(originals, 1u);
  XCTAssertEqual(retries, logout ? 0u : 2u);
  if (logout) {
    // The older success must not consume the next login's callbacks.
    // Model the next login no longer seeing the late store.
    storedIdentity = nil;
  }
  [_manager handleRestoreCompletedTransactionsFailed:next];
  if (!logout) {
    XCTAssertEqual(attempts.count, 2u);
    XCTAssertTrue([_manager isUserStable]);
    storedIdentity = @"previous";
  }
  if (attempts.count == 2) {
    [_manager identify:@"same" completion:nil];
  }
  XCTAssertEqual(attempts.count, 3u);
  attempts.lastObject(nil, next);
  XCTAssertEqual(retries, 2u);
  XCTAssertEqual(failures, 1u);
  XCTAssertEqual(originals, 1u);
  [storeKit stopMocking];
}

- (void)testUnsentRetryBeforeStoreReceivesOlderSuccessExactlyOnce {
  [self checkUnsentRetryBeforeOlderSuccessWithLogout:NO];
}

- (void)testUnsentRetryAfterLogoutCannotReceiveOlderSuccess {
  [self checkUnsentRetryBeforeOlderSuccessWithLogout:YES];
}

- (void)checkDeferredArrivalDuringStorageForIdentity:(NSString *)identity independentlyDispatched:(BOOL)independent {
  NSMutableArray<QNIdentityCompletionHandler> *attempts = [NSMutableArray new];
  [self prepareIdentityAttempts:attempts];
  id storeKit = [self stubStoreKitForRestore];
  __block NSString *storedIdentity = @"previous";
  __block NSUInteger writes = 0, original = 0, dispatched = 0, deferred = 0, restores = 0;
  NSError *next = [NSError errorWithDomain:@"test" code:2 userInfo:nil];
  OCMStub([_mockUserInfoService obtainCustomIdentityUserID]).andDo(^(NSInvocation *invocation) {
    NSString *value = storedIdentity;
    [invocation setReturnValue:&value];
  });
  OCMStub([_mockUserInfoService storeCustomIdentityUserID:@"same"]).andDo(^(NSInvocation *invocation) {
    writes++;
    // The arrival sees the previous ID. A different ID must be replayed;
    // the same ID belongs to a newer independently dispatched batch.
    [self.manager identify:identity completion:^(QONUser *user, NSError *error) {
      XCTAssertNil(user);
      XCTAssertEqual(error, next);
      deferred++;
    }];
    storedIdentity = @"same";
  });
  [_manager identify:@"same" completion:^(QONUser *user, NSError *error) {
    XCTAssertNil(error);
    XCTAssertEqualObjects(user.identityId, @"same");
    original++;
  }];
  if (independent) {
    [_manager identify:identity completion:^(QONUser *user, NSError *error) {
      XCTAssertNil(user);
      XCTAssertEqual(error, next);
      dispatched++;
    }];
  }
  NSError *restoreError = [NSError errorWithDomain:@"restore" code:1 userInfo:nil];
  [_manager restoreTransactions:^(NSDictionary *result, NSError *error) {
    XCTAssertEqual(error, restoreError);
    restores++;
  }];
  XCTAssertEqual(attempts.count, independent ? 2u : 1u);
  attempts.firstObject(@"local", nil);
  XCTAssertEqual(original, 1u);
  XCTAssertEqual(dispatched + deferred, 0u);
  BOOL same = [identity isEqualToString:@"same"];
  XCTAssertEqual([_manager hasPendingIdentity], !same);
  [_manager handleRestoreCompletedTransactionsFailed:restoreError];
  XCTAssertEqual(restores, 1u);
  NSUInteger afterRestore = independent && ![identity isEqualToString:@"same"] ? 3u : 2u;
  XCTAssertEqual(attempts.count, afterRestore);
  XCTAssertEqual(dispatched + deferred, 0u);
  attempts[1](nil, next);
  if (afterRestore == 3u) {
    attempts.lastObject(nil, [NSError errorWithDomain:@"replay" code:4 userInfo:nil]);
  }
  XCTAssertEqual(original, 1u);
  XCTAssertEqual(dispatched, independent ? 1u : 0u);
  XCTAssertEqual(deferred, 1u);

  if (same) {
    XCTAssertTrue([_manager isUserStable]);
  }

  // Neither completion may remain in the replay dictionary for this ID.
  storedIdentity = @"previous";
  [_manager identify:identity completion:nil];
  XCTAssertEqual(attempts.count, afterRestore + 1);
  attempts.lastObject(nil, [NSError errorWithDomain:@"test" code:3 userInfo:nil]);
  XCTAssertEqual(original, 1u);
  XCTAssertEqual(dispatched, independent ? 1u : 0u);
  XCTAssertEqual(deferred, 1u);
  XCTAssertEqual(writes, 1u);
  XCTAssertEqual(restores, 1u);
  OCMVerify(times(independent ? 3 : 2), [_mockIdentityManager identify:identity completion:[OCMArg any]]);
  OCMVerify(times(1), [storeKit restore]);
  [storeKit stopMocking];
}

- (void)testDifferentIdentityDuringStorageKeepsItsCompletionForRestoreReplay {
  [self checkDeferredArrivalDuringStorageForIdentity:@"other" independentlyDispatched:NO];
}

- (void)testDifferentIdentityDuringStorageJoinsItsDispatchedAttempt {
  [self checkDeferredArrivalDuringStorageForIdentity:@"other" independentlyDispatched:YES];
}

- (void)testSameIdentityDuringStorageJoinsOnlyTheNewerDispatchedAttempt {
  [self checkDeferredArrivalDuringStorageForIdentity:@"same" independentlyDispatched:YES];
}

- (void)checkDeferredCompletionBeforeSwitchWithLogout:(BOOL)logout {
  NSMutableArray<QNIdentityCompletionHandler> *attempts = [NSMutableArray new];
  [self prepareIdentityAttempts:attempts];
  NSMutableArray *results = [NSMutableArray new];
  NSError *first = [NSError errorWithDomain:@"test" code:1 userInfo:nil];
  NSError *next = [NSError errorWithDomain:@"test" code:2 userInfo:nil];
  [_manager identify:@"same" completion:^(QONUser *user, NSError *error) {
    XCTAssertEqual(error, first);
    [results addObject:@"sent"];
  }];
  _manager.launchingFinished = NO;
  [_manager identify:@"same" completion:^(QONUser *user, NSError *error) {
    XCTAssertEqual(error, first);
    [results addObject:@"deferred"];
  }];
  XCTAssertEqual(attempts.count, 1u);
  if (logout) {
    OCMStub([_mockIdentityManager logoutIfNeeded]).andReturn(YES);
    [_manager logout];
  } else {
    _manager.launchingFinished = YES;
    [_manager identify:@"other" completion:nil];
  }
  _manager.launchingFinished = NO;
  [_manager identify:@"same" completion:^(QONUser *user, NSError *error) {
    XCTAssertEqual(error, logout ? next : first);
    [results addObject:@"following"];
  }];
  XCTAssertEqual(results.count, 0u);
  attempts.firstObject(nil, first);
  // A different-ID dispatch keeps admission to the original batch open.
  NSArray *afterFirst = logout ? @[@"sent", @"deferred"] : @[@"sent", @"deferred", @"following"];
  XCTAssertEqualObjects(results, afterFirst);
  if (!logout) {
    attempts.lastObject(nil, [NSError errorWithDomain:@"test" code:3 userInfo:nil]);
  }
  _manager.launchingFinished = YES;
  [_manager identify:@"same" completion:nil];
  attempts.lastObject(nil, next);
  XCTAssertEqualObjects(results, (@[@"sent", @"deferred", @"following"]));
}

- (void)testDeferredCompletionBeforeRealLogoutStaysWithItsAttempt {
  [self checkDeferredCompletionBeforeSwitchWithLogout:YES];
}

- (void)testDeferredCompletionBeforeDifferentIdentifyStaysWithItsAttempt {
  [self checkDeferredCompletionBeforeSwitchWithLogout:NO];
}

- (void)testAbandonedIdentityCannotTakeDeferredCompletionAfterLogout {
  NSMutableArray<QNIdentityCompletionHandler> *attempts = [NSMutableArray new];
  [self prepareIdentityAttempts:attempts];
  OCMStub([_mockIdentityManager logoutIfNeeded]).andReturn(YES);
  [_manager identify:@"same" completion:nil];
  [_manager logout];
  _manager.launchingFinished = NO;
  NSMutableArray *results = [NSMutableArray new];
  [_manager identify:@"same" completion:^(QONUser *user, NSError *error) {
    [results addObject:error];
  }];
  attempts.firstObject(nil, [NSError errorWithDomain:@"test" code:1 userInfo:nil]);
  XCTAssertEqual(results.count, 0u);
  _manager.launchingFinished = YES;
  [_manager identify:@"same" completion:nil];
  NSError *next = [NSError errorWithDomain:@"test" code:2 userInfo:nil];
  attempts.lastObject(nil, next);
  XCTAssertEqualObjects(results, (@[next]));
}

- (void)checkLogoutAdmissionForBothIdentities:(BOOL)realLogout {
  NSMutableArray<QNIdentityCompletionHandler> *attempts = [NSMutableArray new];
  [self prepareIdentityAttempts:attempts];
  OCMStub([_mockIdentityManager logoutIfNeeded]).andReturn(realLogout);
  __block NSUInteger originals = 0, beforeLogout = 0, afterLogout = 0;
  NSError *originalError = [NSError errorWithDomain:@"original" code:1 userInfo:nil];
  NSError *followingError = [NSError errorWithDomain:@"following" code:2 userInfo:nil];
  for (NSString *identity in @[@"A", @"B"]) {
    [_manager identify:identity completion:^(QONUser *user, NSError *error) {
      XCTAssertNil(user);
      XCTAssertEqual(error, originalError);
      originals++;
    }];
  }
  _manager.launchingFinished = NO;
  for (NSString *identity in @[@"A", @"B"]) {
    [_manager identify:identity completion:^(QONUser *user, NSError *error) {
      XCTAssertNil(user);
      XCTAssertEqual(error, originalError);
      beforeLogout++;
    }];
  }
  [_manager logout];
  for (NSString *identity in @[@"A", @"B"]) {
    [_manager identify:identity completion:^(QONUser *user, NSError *error) {
      XCTAssertNil(user);
      XCTAssertEqual(error, realLogout ? followingError : originalError);
      afterLogout++;
    }];
  }
  XCTAssertEqual(attempts.count, 2u);
  XCTAssertEqual(originals + beforeLogout + afterLogout, 0u);
  attempts.firstObject(nil, originalError);
  XCTAssertEqual(originals, 1u);
  XCTAssertEqual(beforeLogout, 1u);
  XCTAssertEqual(afterLogout, realLogout ? 0u : 1u);
  attempts[1](nil, originalError);
  XCTAssertEqual(originals, 2u);
  XCTAssertEqual(beforeLogout, 2u);
  XCTAssertEqual(afterLogout, realLogout ? 0u : 2u);
  _manager.launchingFinished = YES;
  // Dispatch each ID explicitly, preserving the existing single pending-ID
  // replay policy for never-dispatched completions after real logout.
  for (NSString *identity in @[@"A", @"B"]) {
    [_manager identify:identity completion:nil];
    attempts.lastObject(nil, followingError);
  }
  XCTAssertEqual(attempts.count, 4u);
  XCTAssertEqual(originals, 2u);
  XCTAssertEqual(beforeLogout, 2u);
  XCTAssertEqual(afterLogout, 2u);
  XCTAssertEqual([[_manager valueForKey:@"pendingIdentityBlocks"] count], 0u);
  XCTAssertEqual([[_manager valueForKey:@"joinableIdentityCallbacks"] count], 0u);
}

- (void)testRealLogoutClosesAdmissionForBothDispatchedIdentities {
  [self checkLogoutAdmissionForBothIdentities:YES];
}

- (void)testNoOpLogoutKeepsAdmissionForBothDispatchedIdentities {
  [self checkLogoutAdmissionForBothIdentities:NO];
}

- (void)testRealLogoutSeparatesPendingReadsFromNextUser {
  NSMutableArray<QNIdentityCompletionHandler> *attempts = [NSMutableArray new];
  QONRemoteConfigManager *configs = [self prepareIdentityAttempts:attempts];
  OCMStub([_mockIdentityManager logoutIfNeeded]).andReturn(YES);
  NSMutableArray<NSError *> *before = [NSMutableArray new];
  NSMutableArray<NSError *> *after = [NSMutableArray new];
  void (^enqueue)(NSMutableArray *) = ^(NSMutableArray *errors) {
    [configs obtainRemoteConfigWithContextKey:@"single" completion:^(QONRemoteConfig *result, NSError *error) {
      XCTAssertNil(result);
      [errors addObject:error];
    }];
    QONRemoteConfigListCompletionHandler list = ^(QONRemoteConfigList *result, NSError *error) {
      XCTAssertNil(result);
      [errors addObject:error];
    };
    [configs obtainRemoteConfigListWithContextKeys:@[@"selected"] includeEmptyContextKey:NO completion:list];
    [configs obtainRemoteConfigList:list];
  };
  [_manager identify:@"old" completion:nil];
  enqueue(before);
  XCTAssertEqual(before.count, 0u);
  [_manager logout];
  XCTAssertEqual(before.count, 3u);
  for (NSError *error in before) {
    XCTAssertEqualObjects(error.domain, NSURLErrorDomain);
    XCTAssertEqual(error.code, NSURLErrorCancelled);
  }
  enqueue(after);
  attempts.firstObject(nil, [NSError errorWithDomain:@"test" code:1 userInfo:nil]);
  XCTAssertEqual(after.count, 0u);
  [_manager identify:@"new" completion:nil];
  NSError *next = [NSError errorWithDomain:@"test" code:2 userInfo:nil];
  attempts.lastObject(nil, next);
  XCTAssertEqualObjects(after, (@[next, next, next]));
  XCTAssertEqual(before.count, 3u);
}

- (id)stubLoadForConfigs:(QONRemoteConfigManager *)configs {
  id service = OCMClassMock([QONRemoteConfigService class]);
  id properties = OCMClassMock([QNUserPropertiesManager class]);
  configs.remoteConfigService = service;
  configs.userPropertiesManager = properties;
  OCMStub([properties forceSendProperties:[OCMArg invokeBlock]]);
  __weak typeof(self) weakSelf = self;
  OCMStub([service loadRemoteConfig:@"key" completion:[OCMArg any]]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained QONRemoteConfigCompletionHandler completion;
    [invocation getArgument:&completion atIndex:3];
    weakSelf.loadReply = completion;
  });
  return service;
}

- (void)testLogoutCancelsQueuedRetryWithoutServingPriorEvaluation {
  NSMutableArray<QNIdentityCompletionHandler> *attempts = [NSMutableArray new];
  QONRemoteConfigManager *configs = [self prepareIdentityAttempts:attempts];
  OCMStub([_mockIdentityManager logoutIfNeeded]).andReturn(YES);
  id service = [self stubLoadForConfigs:configs];
  __block NSUInteger calls = 0;
  [configs obtainRemoteConfigWithContextKey:@"key" completion:^(QONRemoteConfig *config, NSError *error) {
    XCTAssertNil(config);
    XCTAssertEqualObjects(error.domain, NSURLErrorDomain);
    XCTAssertEqual(error.code, NSURLErrorCancelled);
    calls++;
  }];
  [configs invalidateRemoteConfigsCache];
  [_manager identify:@"old" completion:nil];
  XCTAssertNotNil(self.loadReply);
  if (self.loadReply) {
    self.loadReply(OCMClassMock([QONRemoteConfig class]), nil);
  }
  XCTAssertEqual(calls, 0u);
  [_manager logout];
  XCTAssertEqual(calls, 1u);
  attempts.firstObject(nil, [NSError errorWithDomain:@"test" code:1 userInfo:nil]);
  XCTAssertEqual(calls, 1u);
  [(id)configs.userPropertiesManager stopMocking];
  [service stopMocking];
}

- (void)testOldLoadCannotDrainTheSameKeyAfterLogout {
  NSMutableArray<QNIdentityCompletionHandler> *attempts = [NSMutableArray new];
  QONRemoteConfigManager *configs = [self prepareIdentityAttempts:attempts];
  OCMStub([_mockIdentityManager logoutIfNeeded]).andReturn(YES);
  id service = [self stubLoadForConfigs:configs];
  NSMutableArray *original = [NSMutableArray new];
  NSMutableArray *following = [NSMutableArray new];
  [configs obtainRemoteConfigWithContextKey:@"key" completion:^(QONRemoteConfig *config, NSError *error) {
    [original addObject:error];
  }];
  [_manager identify:@"old" completion:nil];
  [_manager logout];
  [configs obtainRemoteConfigWithContextKey:@"key" completion:^(QONRemoteConfig *config, NSError *error) {
    [following addObject:error];
  }];
  NSError *loadError = [NSError errorWithDomain:@"test" code:400 userInfo:nil];
  XCTAssertNotNil(self.loadReply);
  if (self.loadReply) {
    self.loadReply(nil, loadError);
  }
  XCTAssertEqualObjects(original, (@[loadError]));
  XCTAssertEqual(following.count, 0u);
  [_manager identify:@"new" completion:nil];
  NSError *next = [NSError errorWithDomain:@"test" code:2 userInfo:nil];
  attempts.lastObject(nil, next);
  XCTAssertEqualObjects(following, (@[next]));
  [(id)configs.userPropertiesManager stopMocking];
  [service stopMocking];
}

- (void)checkSingleReadAcrossUserSwitchWithOldReply:(NSString *)order {
  NSMutableArray<QNIdentityCompletionHandler> *attempts = [NSMutableArray new];
  QONRemoteConfigManager *configs = [self prepareIdentityAttempts:attempts];
  id service = [self stubLoadForConfigs:configs];
  id partial = OCMPartialMock(_manager);
  OCMStub([partial launchWithTrigger:QONRequestTriggerIdentify completion:[OCMArg any]]).andDo(^(NSInvocation *invocation) {
    [configs handlePendingRequests];
  });

  QONRemoteConfig *old = [QONRemoteConfig new];
  QONRemoteConfig *fresh = [QONRemoteConfig new];
  NSMutableArray *original = [NSMutableArray new];
  NSMutableArray *during = [NSMutableArray new];
  NSMutableArray *after = [NSMutableArray new];
  void (^read)(NSMutableArray *) = ^(NSMutableArray *results) {
    [configs obtainRemoteConfigWithContextKey:@"key" completion:^(QONRemoteConfig *config, NSError *error) {
      XCTAssertNil(error);
      [results addObject:config];
    }];
  };
  if (order) {
    read(original);
    read(original);
  }
  QONRemoteConfigCompletionHandler oldReply = self.loadReply;
  self.loadReply = nil;
  [_manager identify:@"other" completion:nil];
  read(during);
  read(during);
  XCTAssertNil(self.loadReply);
  if ([order isEqualToString:@"during"] && oldReply) {
    oldReply(old, nil);
  }
  XCTAssertEqual(during.count, 0u);
  attempts.firstObject(@"new-local", nil);
  XCTAssertNotNil(self.loadReply);
  read(after);
  if ([order isEqualToString:@"oldFirst"] && oldReply) {
    oldReply(old, nil);
  }
  XCTAssertEqual(during.count, 0u);
  XCTAssertEqual(after.count, 0u);
  if (self.loadReply) {
    self.loadReply(fresh, nil);
  }
  if ([order isEqualToString:@"newFirst"] && oldReply) {
    oldReply(old, nil);
  }
  XCTAssertEqualObjects(original, (order ? @[old, old] : @[]));
  XCTAssertEqualObjects(during, (@[fresh, fresh]));
  XCTAssertEqualObjects(after, (@[fresh]));
  [partial stopMocking];
  [(id)configs.userPropertiesManager stopMocking];
  [service stopMocking];
}

- (void)testSwitchReplaysQueuedSingleWithoutAnOldLoad {
  [self checkSingleReadAcrossUserSwitchWithOldReply:nil];
}

- (void)testOldReplyWhileIdentifyingCannotCompleteTransitionReads {
  [self checkSingleReadAcrossUserSwitchWithOldReply:@"during"];
}

- (void)testOldReplyAfterSwitchCannotStealTransitionReads {
  [self checkSingleReadAcrossUserSwitchWithOldReply:@"oldFirst"];
}

- (void)testNewReplyBeforeOldLoadCompletesAllTransitionReads {
  [self checkSingleReadAcrossUserSwitchWithOldReply:@"newFirst"];
}

@end
