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

- (void)processIdentity:(NSString *)identityId remoteConfigAttempt:(NSUInteger)attempt completions:(NSArray<QONUserInfoCompletionHandler> *)completions;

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
    XCTAssertEqual(error, next);
    [results addObject:@"following"];
  }];
  XCTAssertEqual(results.count, 0u);
  attempts.firstObject(nil, first);
  XCTAssertEqualObjects(results, (@[@"sent", @"deferred"]));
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
