//
//  QONRemoteConfigManagerInvalidationTests.m
//  QonversionTests
//
//  Copyright © 2026 Qonversion Inc. All rights reserved.
//

#import <XCTest/XCTest.h>
#import <OCMock/OCMock.h>
#import "QONRemoteConfigManager.h"
#import "QONRemoteConfigService.h"
#import "QONRemoteConfigLoadingState.h"
#import "QNProductCenterManager.h"
#import "QNUserPropertiesManager.h"
#import "QONRemoteConfig.h"
#import "QONRemoteConfigList+Protected.h"
#import "QONRemoteConfigurationSource.h"
#import "QONFallbackService.h"
#import "QONFallbackObject.h"
#import "QONErrors.h"
#import "Qonversion.h"

/*
 * Contract tests for the cache invalidation seams (DEV-1231 + DEV-1236 B4).
 *
 * An attach/detach is addressed by experiment/configuration id, and the SDK
 * cannot know which context key that entity serves — so EVERY cached config
 * must be dropped (named keys included) and loading states must survive with
 * their pending completions. The public invalidateRemoteConfigsCache shares
 * the same semantics. A superseded in-flight load (generation moved while the
 * request was flying) is re-issued once per generation instead of delivering
 * the stale evaluation, and bundled fallback configs are delivered without
 * being cached.
 */

@interface QONRemoteConfigManager (InvalidationContractPrivate)

@property (nonatomic, strong) NSMutableDictionary<NSString *, QONRemoteConfigLoadingState *> *loadingStates;
@property (atomic, assign) NSUInteger cacheGeneration;

@end

@interface QONRemoteConfigManagerInvalidationTests : XCTestCase

@property (nonatomic, strong) id mockService;
@property (nonatomic, strong) id mockProductCenterManager;
@property (nonatomic, strong) id mockUserPropertiesManager;
@property (nonatomic, strong) id mockFallbackService;
@property (nonatomic, strong) QONRemoteConfigManager *manager;

@end

@implementation QONRemoteConfigManagerInvalidationTests

- (void)setUp {
  [super setUp];

  self.manager = [QONRemoteConfigManager new];

  self.mockService = OCMClassMock([QONRemoteConfigService class]);
  self.mockProductCenterManager = OCMClassMock([QNProductCenterManager class]);
  self.mockUserPropertiesManager = OCMClassMock([QNUserPropertiesManager class]);
  self.mockFallbackService = OCMClassMock([QONFallbackService class]);

  self.manager.remoteConfigService = self.mockService;
  self.manager.productCenterManager = self.mockProductCenterManager;
  self.manager.userPropertiesManager = self.mockUserPropertiesManager;
  self.manager.fallbackService = self.mockFallbackService;
}

- (void)tearDown {
  [self.mockService stopMocking];
  [self.mockProductCenterManager stopMocking];
  [self.mockUserPropertiesManager stopMocking];
  [self.mockFallbackService stopMocking];
  self.manager = nil;

  [super tearDown];
}

- (void)stubUserStableAndImmediatePropertiesFlush {
  OCMStub([self.mockProductCenterManager isUserStable]).andReturn(YES);
  OCMStub([self.mockUserPropertiesManager forceSendProperties:[OCMArg any]]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained QONUserPropertiesEmptyCompletionHandler flushCompletion = nil;
    [invocation getArgument:&flushCompletion atIndex:2];
    if (flushCompletion) {
      flushCompletion();
    }
  });
}

- (void)waitForTargetingDelivery {
  XCTestExpectation *checkpoint = [self expectationWithDescription:@"The main queue processed the targeting continuation"];
  dispatch_async(dispatch_get_main_queue(), ^{ [checkpoint fulfill]; });
  [self waitForExpectationsWithTimeout:1 handler:nil];
}

- (void)seedCachedConfigs {
  QONRemoteConfigLoadingState *emptyKeyState = [QONRemoteConfigLoadingState new];
  emptyKeyState.loadedConfig = OCMClassMock([QONRemoteConfig class]);

  QONRemoteConfigLoadingState *namedKeyState = [QONRemoteConfigLoadingState new];
  namedKeyState.loadedConfig = OCMClassMock([QONRemoteConfig class]);
  [namedKeyState.completions addObject:^(QONRemoteConfig * _Nullable config, NSError * _Nullable error) {}];

  self.manager.loadingStates[@""] = emptyKeyState;
  self.manager.loadingStates[@"ctx"] = namedKeyState;
}

- (void)assertInvalidatedForEntryPoint:(NSString *)entryPoint {
  XCTAssertNil(self.manager.loadingStates[@""].loadedConfig,
               @"%@ must drop the empty-key config", entryPoint);
  XCTAssertNil(self.manager.loadingStates[@"ctx"].loadedConfig,
               @"%@ must drop the named-key config", entryPoint);
  XCTAssertNotNil(self.manager.loadingStates[@"ctx"],
                  @"%@ must preserve the loading state", entryPoint);
  XCTAssertEqual(self.manager.loadingStates[@"ctx"].completions.count, 1,
                 @"%@ must preserve pending completions", entryPoint);
}

- (void)testEveryInvalidationEntryPointInvalidatesNamedKeyCachedConfigs {
  // attach to remote configuration
  [self seedCachedConfigs];
  [self.manager attachUserToRemoteConfiguration:@"config_id"
                                     completion:^(BOOL success, NSError * _Nullable error) {}];
  [self assertInvalidatedForEntryPoint:@"attachUserToRemoteConfiguration"];

  // detach from remote configuration
  [self seedCachedConfigs];
  [self.manager detachUserFromRemoteConfiguration:@"config_id"
                                       completion:^(BOOL success, NSError * _Nullable error) {}];
  [self assertInvalidatedForEntryPoint:@"detachUserFromRemoteConfiguration"];

  // attach to experiment
  [self seedCachedConfigs];
  [self.manager attachUserToExperiment:@"experiment_id"
                               groupId:@"group_id"
                            completion:^(BOOL success, NSError * _Nullable error) {}];
  [self assertInvalidatedForEntryPoint:@"attachUserToExperiment"];

  // detach from experiment
  [self seedCachedConfigs];
  [self.manager detachUserFromExperiment:@"experiment_id"
                              completion:^(BOOL success, NSError * _Nullable error) {}];
  [self assertInvalidatedForEntryPoint:@"detachUserFromExperiment"];

  // public cache invalidation (DEV-1236 B4: the same-uid identify path and
  // the public API both route here)
  [self seedCachedConfigs];
  [self.manager invalidateRemoteConfigsCache];
  [self assertInvalidatedForEntryPoint:@"invalidateRemoteConfigsCache"];
}

- (void)testInvalidateMidFlightReissuesLoadAndDeliversFreshEvaluation {
  // given - the user is stable and a single-key load is in flight
  [self stubUserStableAndImmediatePropertiesFlush];

  __block NSUInteger serviceCallCount = 0;
  __block QONRemoteConfigCompletionHandler serviceCompletion = nil;
  OCMStub([self.mockService loadRemoteConfig:[OCMArg any] completion:[OCMArg any]]).andDo(^(NSInvocation *invocation) {
    serviceCallCount += 1;
    __unsafe_unretained QONRemoteConfigCompletionHandler completion = nil;
    [invocation getArgument:&completion atIndex:3];
    serviceCompletion = [completion copy];
  });

  __block NSUInteger deliveryCount = 0;
  __block QONRemoteConfig *deliveredConfig = nil;
  [self.manager obtainRemoteConfigWithContextKey:@"ctx"
                                      completion:^(QONRemoteConfig * _Nullable remoteConfig, NSError * _Nullable error) {
    deliveryCount += 1;
    deliveredConfig = remoteConfig;
  }];
  XCTAssertEqual(serviceCallCount, 1, @"the load must reach the service");

  // when - the cache is invalidated mid-flight, then the superseded response
  // lands
  [self.manager invalidateRemoteConfigsCache];
  QONRemoteConfig *staleConfig = OCMClassMock([QONRemoteConfig class]);
  QONRemoteConfigCompletionHandler firstServiceCompletion = serviceCompletion;
  firstServiceCompletion(staleConfig, nil);

  // then - the stale evaluation is neither delivered nor cached; the load is
  // re-issued exactly once for the awaiting completion
  XCTAssertEqual(deliveryCount, 0);
  XCTAssertEqual(serviceCallCount, 2);
  XCTAssertNil(self.manager.loadingStates[@"ctx"].loadedConfig);

  // and the fresh response is delivered, cached, and the state settled
  QONRemoteConfig *freshConfig = OCMClassMock([QONRemoteConfig class]);
  serviceCompletion(freshConfig, nil);
  XCTAssertEqual(deliveryCount, 1);
  XCTAssertEqual(deliveredConfig, freshConfig);
  XCTAssertEqual(self.manager.loadingStates[@"ctx"].loadedConfig, freshConfig);
  XCTAssertFalse(self.manager.loadingStates[@"ctx"].isInProgress);
  XCTAssertEqual(serviceCallCount, 2, @"no runaway retries after the fresh delivery");
}

- (void)testAttachInvalidationMidFlightAlsoReissuesLoad {
  // given - attach shares the invalidation seam with the public API
  [self stubUserStableAndImmediatePropertiesFlush];

  __block NSUInteger serviceCallCount = 0;
  __block QONRemoteConfigCompletionHandler serviceCompletion = nil;
  OCMStub([self.mockService loadRemoteConfig:[OCMArg any] completion:[OCMArg any]]).andDo(^(NSInvocation *invocation) {
    serviceCallCount += 1;
    __unsafe_unretained QONRemoteConfigCompletionHandler completion = nil;
    [invocation getArgument:&completion atIndex:3];
    serviceCompletion = [completion copy];
  });

  __block NSUInteger deliveryCount = 0;
  [self.manager obtainRemoteConfigWithContextKey:@"ctx"
                                      completion:^(QONRemoteConfig * _Nullable remoteConfig, NSError * _Nullable error) {
    deliveryCount += 1;
  }];
  XCTAssertEqual(serviceCallCount, 1);

  // when - the attach invalidates mid-flight, then the pre-attach response
  // lands
  [self.manager attachUserToRemoteConfiguration:@"config_id"
                                     completion:^(BOOL success, NSError * _Nullable error) {}];
  serviceCompletion(OCMClassMock([QONRemoteConfig class]), nil);

  // then - the pre-attach evaluation is dropped and the load re-issued
  XCTAssertEqual(deliveryCount, 0);
  XCTAssertEqual(serviceCallCount, 2);
  XCTAssertNil(self.manager.loadingStates[@"ctx"].loadedConfig);
}

- (void)testCallerWaitingForIdentityDoesNotJoinThePreviousUsersLoad {
  __block BOOL stable = YES;
  OCMStub([self.mockProductCenterManager isUserStable]).andDo(^(NSInvocation *invocation) {
    [invocation setReturnValue:&stable];
  });
  OCMStub([self.mockProductCenterManager isTargetingIdentityChanging]).andDo(^(NSInvocation *invocation) {
    BOOL changing = !stable;
    [invocation setReturnValue:&changing];
  });
  OCMStub([self.mockUserPropertiesManager forceSendProperties:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained QONUserPropertiesEmptyCompletionHandler completion;
    [invocation getArgument:&completion atIndex:2];
    if (completion) {
      completion();
    }
  });
  __block QONRemoteConfigCompletionHandler serviceReply;
  OCMStub([self.mockService loadRemoteConfig:@"paywall" completion:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained QONRemoteConfigCompletionHandler completion;
    [invocation getArgument:&completion atIndex:3];
    serviceReply = [completion copy];
  });
  QONRemoteConfig *previous = OCMClassMock([QONRemoteConfig class]);
  QONRemoteConfig *fresh = OCMClassMock([QONRemoteConfig class]);
  __block NSUInteger deliveries = 0;
  [self.manager obtainRemoteConfigWithContextKey:@"paywall" completion:^(QONRemoteConfig *config, NSError *error) {
    XCTAssertNil(config);
    XCTAssertEqualObjects(error.domain, NSURLErrorDomain);
    XCTAssertEqual(error.code, NSURLErrorCancelled);
    deliveries++;
  }];
  XCTAssertNotNil(serviceReply);
  stable = NO;
  [self.manager obtainRemoteConfigWithContextKey:@"paywall" completion:^(QONRemoteConfig *config, NSError *error) {
    XCTAssertEqual(config, fresh);
    XCTAssertNil(error);
    deliveries++;
  }];
  if (serviceReply) {
    serviceReply(previous, nil);
  }
  XCTAssertEqual(deliveries, 1u);
  serviceReply = nil;
  [self.manager invalidateRemoteConfigsCache];
  stable = YES;
  [self.manager handlePendingRequests];
  XCTAssertNotNil(serviceReply);
  if (serviceReply) {
    serviceReply(fresh, nil);
  }
  XCTAssertEqual(deliveries, 2u);
}

- (void)testCacheHitDrainsQueuedCompletions {
  // given - a warm state that still carries a queued completion (e.g. a list
  // load cached into a state whose own load never fired it, or a completion
  // queued while the user was unstable meets a warm cache on replay)
  [self stubUserStableAndImmediatePropertiesFlush];
  QONRemoteConfig *cachedConfig = OCMClassMock([QONRemoteConfig class]);
  QONRemoteConfigLoadingState *state = [QONRemoteConfigLoadingState new];
  state.loadedConfig = cachedConfig;
  __block QONRemoteConfig *queuedDelivered = nil;
  [state.completions addObject:^(QONRemoteConfig * _Nullable remoteConfig, NSError * _Nullable error) {
    queuedDelivered = remoteConfig;
  }];
  self.manager.loadingStates[@"ctx"] = state;

  // when - a direct caller hits the warm cache
  __block QONRemoteConfig *directDelivered = nil;
  [self.manager obtainRemoteConfigWithContextKey:@"ctx"
                                      completion:^(QONRemoteConfig * _Nullable remoteConfig, NSError * _Nullable error) {
    directDelivered = remoteConfig;
  }];

  // then - both the direct caller and the stranded waiter are served
  XCTAssertEqual(directDelivered, cachedConfig);
  XCTAssertEqual(queuedDelivered, cachedConfig);
  XCTAssertEqual(state.completions.count, 0);
}

- (void)testReissueOntoWarmCacheServesQueuedWaiters {
  // given - a single-key load is in flight with a second caller queued
  [self stubUserStableAndImmediatePropertiesFlush];
  __block NSUInteger singleCalls = 0;
  __block QONRemoteConfigCompletionHandler serviceCompletion = nil;
  OCMStub([self.mockService loadRemoteConfig:[OCMArg any] completion:[OCMArg any]]).andDo(^(NSInvocation *invocation) {
    singleCalls += 1;
    __unsafe_unretained QONRemoteConfigCompletionHandler completion = nil;
    [invocation getArgument:&completion atIndex:3];
    serviceCompletion = [completion copy];
  });
  __block QONRemoteConfigListCompletionHandler listServiceCompletion = nil;
  OCMStub([self.mockService loadRemoteConfigList:[OCMArg any] includeEmptyContextKey:NO completion:[OCMArg any]]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained QONRemoteConfigListCompletionHandler completion = nil;
    [invocation getArgument:&completion atIndex:4];
    listServiceCompletion = [completion copy];
  });

  __block QONRemoteConfig *deliveredA = nil;
  __block QONRemoteConfig *deliveredB = nil;
  [self.manager obtainRemoteConfigWithContextKey:@"ctx"
                                      completion:^(QONRemoteConfig * _Nullable remoteConfig, NSError * _Nullable error) {
    deliveredA = remoteConfig;
  }];
  [self.manager obtainRemoteConfigWithContextKey:@"ctx"
                                      completion:^(QONRemoteConfig * _Nullable remoteConfig, NSError * _Nullable error) {
    deliveredB = remoteConfig;
  }];
  XCTAssertEqual(singleCalls, 1);

  // when - an invalidation lands, a list load started AFTER it caches the
  // same key, and only then the superseded single-key response arrives, so
  // its re-issue hits the warm cache
  [self.manager invalidateRemoteConfigsCache];
  [self.manager obtainRemoteConfigListWithContextKeys:@[@"ctx"]
                               includeEmptyContextKey:NO
                                           completion:^(QONRemoteConfigList * _Nullable remoteConfigList, NSError * _Nullable error) {}];
  QONRemoteConfig *warmConfig = OCMClassMock([QONRemoteConfig class]);
  QONRemoteConfigurationSource *warmSource = OCMClassMock([QONRemoteConfigurationSource class]);
  OCMStub([warmConfig source]).andReturn(warmSource);
  OCMStub([warmSource contextKey]).andReturn(@"ctx");
  listServiceCompletion([[QONRemoteConfigList alloc] initWithRemoteConfigs:@[warmConfig]], nil);
  serviceCompletion(OCMClassMock([QONRemoteConfig class]), nil);

  // then - BOTH the direct caller and the queued waiter are served with the
  // warm (current generation) config instead of hanging forever, and no
  // second single-key request was needed
  XCTAssertEqual(deliveredA, warmConfig);
  XCTAssertEqual(deliveredB, warmConfig);
  XCTAssertEqual(singleCalls, 1);
  XCTAssertEqual(self.manager.loadingStates[@"ctx"].completions.count, 0);
}

- (void)testFailedReissueDeliversSupersededEvaluation {
  // given - a load is in flight
  [self stubUserStableAndImmediatePropertiesFlush];
  __block NSUInteger singleCalls = 0;
  __block QONRemoteConfigCompletionHandler serviceCompletion = nil;
  OCMStub([self.mockService loadRemoteConfig:[OCMArg any] completion:[OCMArg any]]).andDo(^(NSInvocation *invocation) {
    singleCalls += 1;
    __unsafe_unretained QONRemoteConfigCompletionHandler completion = nil;
    [invocation getArgument:&completion atIndex:3];
    serviceCompletion = [completion copy];
  });

  __block QONRemoteConfig *deliveredConfig = nil;
  __block NSError *deliveredError = nil;
  __block NSUInteger deliveryCount = 0;
  [self.manager obtainRemoteConfigWithContextKey:@"ctx"
                                      completion:^(QONRemoteConfig * _Nullable remoteConfig, NSError * _Nullable error) {
    deliveryCount += 1;
    deliveredConfig = remoteConfig;
    deliveredError = error;
  }];

  // when - invalidation mid-flight, the superseded (valid) response triggers
  // a re-issue, and the retry fails without a fallback (no bundled data)
  [self.manager invalidateRemoteConfigsCache];
  QONRemoteConfig *supersededConfig = OCMClassMock([QONRemoteConfig class]);
  QONRemoteConfigCompletionHandler firstServiceCompletion = serviceCompletion;
  firstServiceCompletion(supersededConfig, nil);
  XCTAssertEqual(singleCalls, 2);
  serviceCompletion(nil, [NSError errorWithDomain:@"test" code:400 userInfo:nil]);

  // then - never worse than before: the superseded evaluation is delivered
  // as a success instead of surfacing the retry error, and nothing is cached
  XCTAssertEqual(deliveryCount, 1);
  XCTAssertEqual(deliveredConfig, supersededConfig);
  XCTAssertNil(deliveredError);
  XCTAssertNil(self.manager.loadingStates[@"ctx"].loadedConfig);
}

- (void)testFailedReissuePrefersBaselineOverBundledFallback {
  // given - a bundled fallback EXISTS for the key, and a load is in flight
  [self stubUserStableAndImmediatePropertiesFlush];
  QONRemoteConfig *bundledConfig = OCMClassMock([QONRemoteConfig class]);
  QONRemoteConfigurationSource *bundledSource = OCMClassMock([QONRemoteConfigurationSource class]);
  OCMStub([bundledConfig source]).andReturn(bundledSource);
  OCMStub([bundledSource contextKey]).andReturn(@"ctx");
  QONFallbackObject *fallbackObject = [QONFallbackObject new];
  fallbackObject.remoteConfigList = [[QONRemoteConfigList alloc] initWithRemoteConfigs:@[bundledConfig]];
  OCMStub([self.mockFallbackService obtainFallbackData]).andReturn(fallbackObject);

  __block NSUInteger singleCalls = 0;
  __block QONRemoteConfigCompletionHandler serviceCompletion = nil;
  OCMStub([self.mockService loadRemoteConfig:[OCMArg any] completion:[OCMArg any]]).andDo(^(NSInvocation *invocation) {
    singleCalls += 1;
    __unsafe_unretained QONRemoteConfigCompletionHandler completion = nil;
    [invocation getArgument:&completion atIndex:3];
    serviceCompletion = [completion copy];
  });

  __block QONRemoteConfig *deliveredConfig = nil;
  __block NSError *deliveredError = nil;
  [self.manager obtainRemoteConfigWithContextKey:@"ctx"
                                      completion:^(QONRemoteConfig * _Nullable remoteConfig, NSError * _Nullable error) {
    deliveredConfig = remoteConfig;
    deliveredError = error;
  }];

  // when - invalidation mid-flight, the superseded response triggers a
  // re-issue, and the retry fails in a FALLBACK-ELIGIBLE way
  [self.manager invalidateRemoteConfigsCache];
  QONRemoteConfig *supersededConfig = OCMClassMock([QONRemoteConfig class]);
  QONRemoteConfigCompletionHandler firstServiceCompletion = serviceCompletion;
  firstServiceCompletion(supersededConfig, nil);
  XCTAssertEqual(singleCalls, 2);
  serviceCompletion(nil, [NSError errorWithDomain:NSURLErrorDomain
                                             code:NSURLErrorNotConnectedToInternet
                                         userInfo:nil]);

  // then - the real user-specific evaluation seconds old outranks the static
  // bundled payload
  XCTAssertEqual(deliveredConfig, supersededConfig);
  XCTAssertNil(deliveredError);
  XCTAssertNil(self.manager.loadingStates[@"ctx"].loadedConfig);
}

- (void)testFailedReissueAfterAnAcceptedAttachReturnsTheError {
  [self assertAfterAcceptedAttachAnObsoleteLoadRetriesWithBundledFallback:NO];
}

- (void)testObsoleteLoadAfterAnAcceptedAttachRetriesBeforeUsingTheBundle {
  [self assertAfterAcceptedAttachAnObsoleteLoadRetriesWithBundledFallback:YES];
}

- (void)assertAfterAcceptedAttachAnObsoleteLoadRetriesWithBundledFallback:(BOOL)hasFallback {
  [self stubUserStableAndImmediatePropertiesFlush];
  QONRemoteConfig *bundle = nil;
  if (hasFallback) {
    bundle = OCMClassMock([QONRemoteConfig class]);
    QONRemoteConfigurationSource *source = OCMClassMock([QONRemoteConfigurationSource class]);
    OCMStub([source contextKey]).andReturn(@"ctx");
    OCMStub([bundle source]).andReturn(source);
    QONFallbackObject *fallback = [QONFallbackObject new];
    fallback.remoteConfigList = [[QONRemoteConfigList alloc] initWithRemoteConfigs:@[bundle]];
    OCMStub([self.mockFallbackService obtainFallbackData]).andReturn(fallback);
  }
  __block QONRemoteConfigCompletionHandler serviceCompletion;
  __block NSUInteger sends = 0;
  OCMStub([self.mockService loadRemoteConfig:@"ctx" completion:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained QONRemoteConfigCompletionHandler completion;
    [invocation getArgument:&completion atIndex:3];
    serviceCompletion = [completion copy];
    sends++;
  });
  OCMStub(([self.mockService attachUserToRemoteConfiguration:@"config"
    completion:[OCMArg invokeBlockWithArgs:@YES, [NSNull null], nil]]));
  NSError *offline = [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorNotConnectedToInternet userInfo:nil];
  XCTestExpectation *completed = [[XCTestExpectation alloc] initWithDescription:@"The replacement load completes"];
  __block NSUInteger callbacks = 0;
  NSError *expectedError = hasFallback ? nil : offline;
  [self.manager obtainRemoteConfigWithContextKey:@"ctx" completion:^(QONRemoteConfig *config, NSError *error) {
    XCTAssertEqual(config, bundle);
    XCTAssertEqualObjects(error, expectedError);
    callbacks++;
    [completed fulfill];
  }];
  XCTestExpectation *attached = [[XCTestExpectation alloc] initWithDescription:@"The attach was accepted"];
  [self.manager attachUserToRemoteConfiguration:@"config" completion:^(BOOL success, NSError *error) {
    XCTAssertTrue(success);
    XCTAssertNil(error);
    [attached fulfill];
  }];
  XCTAssertEqual([XCTWaiter waitForExpectations:@[attached] timeout:1], XCTWaiterResultCompleted);
  XCTestExpectation *joined = [[XCTestExpectation alloc] initWithDescription:@"The post-mutation caller receives the replacement outcome"];
  [self.manager obtainRemoteConfigWithContextKey:@"ctx" completion:^(QONRemoteConfig *config, NSError *error) {
    XCTAssertEqual(config, bundle);
    XCTAssertEqualObjects(error, expectedError);
    callbacks++;
    [joined fulfill];
  }];
  QONRemoteConfigCompletionHandler initial = serviceCompletion;
  XCTAssertNotNil(initial);
  if (initial) {
    initial(hasFallback ? nil : [QONRemoteConfig new], hasFallback ? offline : nil);
  }
  XCTAssertEqual(sends, 2u);
  XCTAssertEqual(callbacks, 0u);
  if (sends == 2) {
    serviceCompletion(nil, offline);
  }
  XCTAssertEqual(([XCTWaiter waitForExpectations:@[completed, joined] timeout:1]), XCTWaiterResultCompleted);
  XCTAssertNil(self.manager.loadingStates[@"ctx"].loadedConfig);
}

- (void)testLateJoinerDuringRetryReceivesBaseline {
  // given - a load is in flight
  [self stubUserStableAndImmediatePropertiesFlush];
  __block QONRemoteConfigCompletionHandler serviceCompletion = nil;
  OCMStub([self.mockService loadRemoteConfig:[OCMArg any] completion:[OCMArg any]]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained QONRemoteConfigCompletionHandler completion = nil;
    [invocation getArgument:&completion atIndex:3];
    serviceCompletion = [completion copy];
  });

  __block QONRemoteConfig *deliveredA = nil;
  __block NSError *errorA = nil;
  [self.manager obtainRemoteConfigWithContextKey:@"ctx"
                                      completion:^(QONRemoteConfig * _Nullable remoteConfig, NSError * _Nullable error) {
    deliveredA = remoteConfig;
    errorA = error;
  }];

  // when - invalidation mid-flight, the superseded response triggers a
  // re-issue, a SECOND caller joins while the retry is flying, and the
  // retry fails without a fallback (no bundled data)
  [self.manager invalidateRemoteConfigsCache];
  QONRemoteConfig *supersededConfig = OCMClassMock([QONRemoteConfig class]);
  QONRemoteConfigCompletionHandler firstServiceCompletion = serviceCompletion;
  firstServiceCompletion(supersededConfig, nil);
  __block QONRemoteConfig *deliveredB = nil;
  __block NSError *errorB = nil;
  [self.manager obtainRemoteConfigWithContextKey:@"ctx"
                                      completion:^(QONRemoteConfig * _Nullable remoteConfig, NSError * _Nullable error) {
    deliveredB = remoteConfig;
    errorB = error;
  }];
  serviceCompletion(nil, [NSError errorWithDomain:@"test" code:400 userInfo:nil]);

  // then - the never-worse guarantee is uniform: the late joiner gets the
  // baseline too, not the retry error
  XCTAssertEqual(deliveredA, supersededConfig);
  XCTAssertEqual(deliveredB, supersededConfig);
  XCTAssertNil(errorA);
  XCTAssertNil(errorB);
}

- (void)testStashLeftByUserChangeFailureCannotResurfaceLater {
  // given - the superseded response arrives while the user is unstable, so
  // the re-issue can only queue, and the identity change then fails - the
  // one drain path that bypasses fireRemoteConfig
  __block BOOL userStable = YES;
  OCMStub([self.mockProductCenterManager isUserStable]).andDo(^(NSInvocation *invocation) {
    [invocation setReturnValue:&userStable];
  });
  OCMStub([self.mockUserPropertiesManager forceSendProperties:[OCMArg any]]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained QONUserPropertiesEmptyCompletionHandler flushCompletion = nil;
    [invocation getArgument:&flushCompletion atIndex:2];
    if (flushCompletion) {
      flushCompletion();
    }
  });
  __block QONRemoteConfigCompletionHandler serviceCompletion = nil;
  OCMStub([self.mockService loadRemoteConfig:[OCMArg any] completion:[OCMArg any]]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained QONRemoteConfigCompletionHandler completion = nil;
    [invocation getArgument:&completion atIndex:3];
    serviceCompletion = [completion copy];
  });

  XCTestExpectation *delivered = [self expectationWithDescription:@"The queued callback completed"];
  __block QONRemoteConfig *deliveredA = nil;
  __block NSError *deliveredError = nil;
  [self.manager obtainRemoteConfigWithContextKey:@"ctx"
                                      completion:^(QONRemoteConfig * _Nullable remoteConfig, NSError * _Nullable error) {
    deliveredA = remoteConfig;
    deliveredError = error;
    [delivered fulfill];
  }];
  [self.manager invalidateRemoteConfigsCache];
  userStable = NO;
  QONRemoteConfig *supersededConfig = OCMClassMock([QONRemoteConfig class]);
  serviceCompletion(supersededConfig, nil);
  NSError *identityError = [NSError errorWithDomain:@"test" code:1 userInfo:nil];
  [self.manager userChangingRequestFailedWithError:identityError];

  [self waitForExpectationsWithTimeout:1 handler:nil];

  XCTAssertNil(deliveredA);
  XCTAssertEqual(deliveredError, identityError);

  // when - the user stabilises and a later load for the same key fails
  userStable = YES;
  __block QONRemoteConfig *lateConfig = nil;
  __block NSError *lateError = nil;
  [self.manager obtainRemoteConfigWithContextKey:@"ctx"
                                      completion:^(QONRemoteConfig * _Nullable remoteConfig, NSError * _Nullable error) {
    lateConfig = remoteConfig;
    lateError = error;
  }];
  serviceCompletion(nil, [NSError errorWithDomain:@"test" code:400 userInfo:nil]);

  // then - the error surfaces; a leftover stash must not deliver a
  // long-superseded evaluation as a success
  XCTAssertNil(lateConfig);
  XCTAssertNotNil(lateError);
}

- (void)testUserSwitchMidFlightDoesNotReissue {
  // given - a load is in flight
  [self stubUserStableAndImmediatePropertiesFlush];
  __block NSUInteger singleCalls = 0;
  __block QONRemoteConfigCompletionHandler serviceCompletion = nil;
  OCMStub([self.mockService loadRemoteConfig:[OCMArg any] completion:[OCMArg any]]).andDo(^(NSInvocation *invocation) {
    singleCalls += 1;
    __unsafe_unretained QONRemoteConfigCompletionHandler completion = nil;
    [invocation getArgument:&completion atIndex:3];
    serviceCompletion = [completion copy];
  });
  XCTestExpectation *firstCancelled = [self expectationWithDescription:@"First caller was cancelled"];
  XCTestExpectation *secondCancelled = [self expectationWithDescription:@"Second caller was cancelled"];
  [self.manager obtainRemoteConfigWithContextKey:@"ctx" completion:^(QONRemoteConfig *config, NSError *error) {
    XCTAssertNil(config);
    XCTAssertEqual(error.code, NSURLErrorCancelled);
    [firstCancelled fulfill];
  }];
  [self.manager obtainRemoteConfigWithContextKey:@"ctx" completion:^(QONRemoteConfig *config, NSError *error) {
    XCTAssertNil(config);
    XCTAssertEqual(error.code, NSURLErrorCancelled);
    [secondCancelled fulfill];
  }];
  XCTAssertEqual(singleCalls, 1);

  // when - the user switches (states map replaced), then the response lands
  // on the now-orphaned state
  [self.manager userHasBeenChanged];
  [self waitForExpectationsWithTimeout:1 handler:nil];
  serviceCompletion(OCMClassMock([QONRemoteConfig class]), nil);

  // then - the orphaned state must not fire a request nobody awaits
  XCTAssertEqual(singleCalls, 1);
}

- (void)testConfigQueuedWhenUserBecomesStableReplaysImmediately {
  __block NSUInteger stabilityChecks = 0;
  OCMStub([self.mockProductCenterManager isUserStable]).andDo(^(NSInvocation *invocation) {
    BOOL stable = ++stabilityChecks > 1;
    [invocation setReturnValue:&stable];
  });
  OCMStub([self.mockUserPropertiesManager forceSendProperties:OCMOCK_ANY])
    .andDo(^(NSInvocation *invocation) {
      __unsafe_unretained dispatch_block_t block;
      [invocation getArgument:&block atIndex:2];
      if (block) {
        block();
      }
    });
  QONRemoteConfig *networkConfig = OCMClassMock([QONRemoteConfig class]);
  OCMStub(([self.mockService loadRemoteConfig:@"paywall"
                                  completion:[OCMArg invokeBlockWithArgs:networkConfig, [NSNull null], nil]]));
  __block NSUInteger callbacks = 0;
  [self.manager obtainRemoteConfigWithContextKey:@"paywall" completion:^(QONRemoteConfig *config, NSError *error) {
    XCTAssertEqual(config, networkConfig);
    XCTAssertNil(error);
    callbacks++;
  }];
  XCTAssertEqual(callbacks, 1u);
}

- (void)testFirstExternalIdentityRetiresAnonymousTargetingAndReplaysWaitingRequests {
  __block BOOL stable = YES;
  OCMStub([self.mockProductCenterManager isUserStable]).andDo(^(NSInvocation *invocation) {
    [invocation setReturnValue:&stable];
  });
  OCMStub([self.mockUserPropertiesManager forceSendProperties:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained dispatch_block_t block;
    [invocation getArgument:&block atIndex:2];
    if (block) {
      block();
    }
  });
  NSMutableArray<QONRemoteConfigCompletionHandler> *replies = [NSMutableArray new];
  OCMStub([self.mockService loadRemoteConfig:@"paywall" completion:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained QONRemoteConfigCompletionHandler block;
    [invocation getArgument:&block atIndex:3];
    [replies addObject:[block copy]];
  });
  XCTestExpectation *cancelled = [[XCTestExpectation alloc] initWithDescription:@"Anonymous request retired"];
  [self.manager obtainRemoteConfigWithContextKey:@"paywall" completion:^(QONRemoteConfig *config, NSError *error) {
    XCTAssertNil(config);
    XCTAssertEqual(error.code, NSURLErrorCancelled);
    [cancelled fulfill];
  }];
  stable = NO;
  QONRemoteConfig *identifiedConfig = OCMClassMock([QONRemoteConfig class]);
  XCTestExpectation *replayed = [self expectationWithDescription:@"Waiting request evaluated after binding"];
  [self.manager obtainRemoteConfigWithContextKey:@"paywall" completion:^(QONRemoteConfig *config, NSError *error) {
    XCTAssertNil(error);
    XCTAssertEqual(config, identifiedConfig);
    [replayed fulfill];
  }];

  [self.manager bindFirstExternalIdentity];
  XCTAssertEqual([XCTWaiter waitForExpectations:@[cancelled] timeout:1], XCTWaiterResultCompleted);
  XCTAssertEqual(replies.count, 1u);
  if (replies.count == 1) {
    replies[0](OCMClassMock([QONRemoteConfig class]), nil);
  }
  stable = YES;
  [self.manager handlePendingRequests];
  XCTAssertEqual(replies.count, 2u);
  if (replies.count == 2) {
    replies[1](identifiedConfig, nil);
  }
  [self waitForExpectationsWithTimeout:1 handler:nil];
}

- (void)testFirstIdentityBindingWhileDrainingKeepsAnUnstartedRemoteConfigList {
  __block BOOL stable = NO;
  __block BOOL bindOnNextCheck = NO;
  OCMStub([self.mockProductCenterManager isUserStable]).andDo(^(NSInvocation *invocation) {
    if (bindOnNextCheck) {
      bindOnNextCheck = NO;
      [self.manager bindFirstExternalIdentity];
    }
    [invocation setReturnValue:&stable];
  });
  OCMStub(([self.mockUserPropertiesManager forceSendProperties:[OCMArg invokeBlock]]));
  QONRemoteConfigList *identifiedList = [[QONRemoteConfigList alloc] initWithRemoteConfigs:@[]];
  OCMExpect(([self.mockService loadRemoteConfigList:[OCMArg invokeBlockWithArgs:identifiedList, [NSNull null], nil]]));
  XCTestExpectation *completed = [self expectationWithDescription:@"Unstarted list uses the first bound identity"];
  [self.manager obtainRemoteConfigList:^(QONRemoteConfigList *configs, NSError *error) {
    XCTAssertNil(error);
    XCTAssertEqual(configs, identifiedList);
    [completed fulfill];
  }];

  stable = YES;
  bindOnNextCheck = YES;
  [self.manager handlePendingRequests];
  [self waitForExpectationsWithTimeout:1 handler:nil];
  OCMVerifyAll(self.mockService);
}

- (void)testIdentityFailureCompletesListsWaitingForAStableUser {
  __block BOOL stable = NO;
  OCMStub([self.mockProductCenterManager isUserStable]).andDo(^(NSInvocation *invocation) {
    [invocation setReturnValue:&stable];
  });
  OCMStub(([self.mockUserPropertiesManager forceSendProperties:[OCMArg invokeBlock]]));
  OCMReject([self.mockService loadRemoteConfigList:OCMOCK_ANY]);
  NSError *identityError = [NSError errorWithDomain:@"test-identity" code:45 userInfo:nil];
  XCTestExpectation *completed = [self expectationWithDescription:@"Waiting list gets identity error"];
  [self.manager obtainRemoteConfigList:^(QONRemoteConfigList *configs, NSError *error) {
    XCTAssertNil(configs);
    XCTAssertEqualObjects(error, identityError);
    [completed fulfill];
  }];
  [self.manager userChangingRequestFailedWithError:identityError];
  stable = YES;
  [self.manager handlePendingRequests];
  [self waitForExpectationsWithTimeout:1 handler:nil];
  OCMVerifyAll(self.mockService);
}

- (void)testIdentityFailureKeepsTheOriginalErrorIfLogoutResetsTargetingBeforeDelivery {
  OCMStub([self.mockProductCenterManager isUserStable]).andReturn(NO);
  OCMReject([self.mockService loadRemoteConfig:OCMOCK_ANY completion:OCMOCK_ANY]);
  NSError *identityError = [NSError errorWithDomain:@"test-identity" code:46 userInfo:nil];
  XCTestExpectation *failed = [self expectationWithDescription:@"The queued request gets the original identity error"];
  [self.manager obtainRemoteConfigWithContextKey:@"ctx" completion:^(QONRemoteConfig *config, NSError *error) {
    XCTAssertNil(config);
    XCTAssertEqualObjects(error, identityError);
    [failed fulfill];
  }];
  [self.manager userChangingRequestFailedWithError:identityError];
  [self.manager userHasBeenChanged];
  [self waitForExpectationsWithTimeout:1 handler:nil];
  OCMVerifyAll(self.mockService);
}

- (void)testSingleConfigGetsAnIdentityErrorReportedDuringItsStabilityCheck {
  [self assertConfigGetsAnIdentityErrorReportedDuringItsStabilityCheckForList:NO becomesStable:NO resetsTargeting:NO];
}

- (void)testConfigListGetsAnIdentityErrorReportedDuringItsStabilityCheck {
  [self assertConfigGetsAnIdentityErrorReportedDuringItsStabilityCheckForList:YES becomesStable:NO resetsTargeting:NO];
}

- (void)testSingleConfigGetsAnIdentityErrorIfItBecomesStableBeforeRegistration {
  [self assertConfigGetsAnIdentityErrorReportedDuringItsStabilityCheckForList:NO becomesStable:YES resetsTargeting:NO];
}

- (void)testConfigListGetsAnIdentityErrorIfItBecomesStableBeforeRegistration {
  [self assertConfigGetsAnIdentityErrorReportedDuringItsStabilityCheckForList:YES becomesStable:YES resetsTargeting:NO];
}

- (void)testSingleConfigGetsTheIdentityErrorWhenLogoutAlsoRunsBeforeRegistration {
  [self assertConfigGetsAnIdentityErrorReportedDuringItsStabilityCheckForList:NO becomesStable:YES resetsTargeting:YES];
}

- (void)testConfigListGetsTheIdentityErrorWhenLogoutAlsoRunsBeforeRegistration {
  [self assertConfigGetsAnIdentityErrorReportedDuringItsStabilityCheckForList:YES becomesStable:YES resetsTargeting:YES];
}

- (void)assertConfigGetsAnIdentityErrorReportedDuringItsStabilityCheckForList:(BOOL)list
                                                               becomesStable:(BOOL)becomesStable
                                                             resetsTargeting:(BOOL)resetsTargeting {
  NSError *identityError = [NSError errorWithDomain:@"test-identity" code:46 userInfo:nil];
  __block BOOL firstCheck = YES;
  OCMStub([self.mockProductCenterManager isUserStable]).andDo(^(NSInvocation *invocation) {
    BOOL stable = !firstCheck || becomesStable;
    if (firstCheck) {
      firstCheck = NO;
      [self.manager userChangingRequestFailedWithError:identityError];
      if (resetsTargeting) {
        [self.manager userHasBeenChanged];
      }
    }
    [invocation setReturnValue:&stable];
  });
  OCMStub(([self.mockUserPropertiesManager forceSendProperties:[OCMArg invokeBlock]]));
  OCMReject([self.mockService loadRemoteConfig:OCMOCK_ANY completion:OCMOCK_ANY]);
  OCMReject([self.mockService loadRemoteConfigList:OCMOCK_ANY]);
  XCTestExpectation *completed = [self expectationWithDescription:@"The request receives the identity error"];
  void (^check)(id, NSError *) = ^(id result, NSError *error) {
    XCTAssertNil(result);
    XCTAssertEqualObjects(error, identityError);
    [completed fulfill];
  };
  if (list) {
    [self.manager obtainRemoteConfigList:^(QONRemoteConfigList *configs, NSError *error) { check(configs, error); }];
  } else {
    [self.manager obtainRemoteConfigWithContextKey:@"ctx"
                                       completion:^(QONRemoteConfig *config, NSError *error) { check(config, error); }];
  }
  [self.manager handlePendingRequests];
  [self waitForExpectationsWithTimeout:1 handler:nil];
  OCMVerifyAll(self.mockService);
}

- (void)testJoinedConfigRequestsKeepTheIdentityErrorWhenLogoutRunsBeforeDelivery {
  [self stubUserStableAndImmediatePropertiesFlush];
  __block QONRemoteConfigCompletionHandler response;
  OCMStub([self.mockService loadRemoteConfig:@"ctx" completion:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained QONRemoteConfigCompletionHandler reply;
    [invocation getArgument:&reply atIndex:3];
    response = [reply copy];
  });
  NSError *identityError = [NSError errorWithDomain:@"test-identity" code:46 userInfo:nil];
  XCTestExpectation *original = [self expectationWithDescription:@"The original request receives the identity failure"];
  XCTestExpectation *joined = [self expectationWithDescription:@"The joined request receives the same failure"];
  original.assertForOverFulfill = YES;
  joined.assertForOverFulfill = YES;
  [self.manager obtainRemoteConfigWithContextKey:@"ctx" completion:^(QONRemoteConfig *config, NSError *error) {
    XCTAssertNil(config);
    XCTAssertEqualObjects(error, identityError);
    [original fulfill];
  }];
  [self.manager obtainRemoteConfigWithContextKey:@"ctx" completion:^(QONRemoteConfig *config, NSError *error) {
    XCTAssertNil(config);
    XCTAssertEqualObjects(error, identityError);
    [joined fulfill];
  }];
  XCTAssertNotNil(response);
  [self.manager userChangingRequestFailedWithError:identityError];
  [self.manager userHasBeenChanged];
  if (response) {
    response([QONRemoteConfig new], nil);
  }
  [self waitForExpectationsWithTimeout:1 handler:nil];
  OCMVerify(times(1), [self.mockService loadRemoteConfig:@"ctx" completion:OCMOCK_ANY]);
  XCTAssertNil(self.manager.loadingStates[@"ctx"].loadedConfig);
}

- (void)testConfigListKeepsTheIdentityErrorBetweenSnapshotAndRegistration {
  [self stubUserStableAndImmediatePropertiesFlush];
  NSError *identityError = [NSError errorWithDomain:@"test-identity" code:46 userInfo:nil];
  id keys = OCMPartialMock([NSMutableArray arrayWithObject:@"ctx"]);
  OCMStub([keys copy]).andDo(^(NSInvocation *invocation) {
    [self.manager userChangingRequestFailedWithError:identityError];
  }).andReturn(@[@"ctx"]);
  OCMReject([self.mockService loadRemoteConfigList:OCMOCK_ANY includeEmptyContextKey:NO completion:OCMOCK_ANY]);

  XCTestExpectation *failed = [self expectationWithDescription:@"The list receives the identity error"];
  [self.manager obtainRemoteConfigListWithContextKeys:keys includeEmptyContextKey:NO
                                           completion:^(QONRemoteConfigList *configs, NSError *error) {
    XCTAssertNil(configs);
    XCTAssertEqualObjects(error, identityError);
    [failed fulfill];
  }];
  [self waitForExpectationsWithTimeout:1 handler:nil];
  OCMVerifyAll(self.mockService);
  [keys stopMocking];
}

- (void)testNetworkConfigListCancelsWhileIdentifyIsUnstable {
  [self assertNetworkConfigListDuringRefreshChangesIdentity:YES];
}

- (void)testNetworkConfigListDeliversDuringASameUserAccessRefresh {
  [self assertNetworkConfigListDuringRefreshChangesIdentity:NO];
}

- (void)assertNetworkConfigListDuringRefreshChangesIdentity:(BOOL)identityChanges {
  __block BOOL stable = YES;
  OCMStub([self.mockProductCenterManager isUserStable]).andDo(^(NSInvocation *invocation) {
    BOOL current = stable;
    [invocation setReturnValue:&current];
  });
  OCMStub([self.mockProductCenterManager isTargetingIdentityChanging]).andDo(^(NSInvocation *invocation) {
    BOOL changing = !stable && identityChanges;
    [invocation setReturnValue:&changing];
  });
  OCMStub(([self.mockUserPropertiesManager forceSendProperties:[OCMArg invokeBlock]]));
  __block QONRemoteConfigListCompletionHandler reply;
  OCMStub([self.mockService loadRemoteConfigList:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained QONRemoteConfigListCompletionHandler callback;
    [invocation getArgument:&callback atIndex:2];
    reply = [callback copy];
  });
  XCTestExpectation *completed = [self expectationWithDescription:@"The network reply matches the targeting identity"];
  [self.manager obtainRemoteConfigList:^(QONRemoteConfigList *configs, NSError *error) {
    if (identityChanges) {
      XCTAssertNil(configs);
      XCTAssertEqualObjects(error.domain, NSURLErrorDomain);
      XCTAssertEqual(error.code, NSURLErrorCancelled);
    } else {
      XCTAssertEqual(configs.remoteConfigs.count, 1u);
      XCTAssertNil(error);
    }
    [completed fulfill];
  }];

  stable = NO;
  XCTAssertNotNil(reply);
  if (reply) {
    QONRemoteConfig *config = OCMClassMock([QONRemoteConfig class]);
    reply([[QONRemoteConfigList alloc] initWithRemoteConfigs:@[config]], nil);
  }
  [self waitForExpectationsWithTimeout:1 handler:nil];
}

- (void)testCachedConfigCancelsIfIdentityBecomesUnstableBeforeDelivery {
  [self assertCachedConfigCancelledWhenInstabilityStartsForList:NO];
}

- (void)testCachedListCancelsIfIdentityBecomesUnstableBeforeDelivery {
  [self assertCachedConfigCancelledWhenInstabilityStartsForList:YES];
}

- (void)assertCachedConfigCancelledWhenInstabilityStartsForList:(BOOL)list {
  QONRemoteConfigLoadingState *state = [QONRemoteConfigLoadingState new];
  state.loadedConfig = OCMClassMock([QONRemoteConfig class]);
  self.manager.loadingStates[@"paywall"] = state;
  __block NSUInteger checks = 0;
  OCMStub([self.mockProductCenterManager isUserStable]).andReturn(YES);
  OCMStub([self.mockProductCenterManager isTargetingIdentityChanging]).andDo(^(NSInvocation *invocation) {
    checks++;
    BOOL changing = YES;
    [invocation setReturnValue:&changing];
  });
  XCTestExpectation *cancelled = [self expectationWithDescription:@"Old targeting snapshot is cancelled"];
  void (^check)(id, NSError *) = ^(id result, NSError *error) {
    XCTAssertNil(result);
    XCTAssertEqual(error.code, NSURLErrorCancelled);
    [cancelled fulfill];
  };
  if (list) {
    [self.manager obtainRemoteConfigListWithContextKeys:@[@"paywall"] includeEmptyContextKey:NO
                                             completion:^(QONRemoteConfigList *configs, NSError *error) { check(configs, error); }];
  } else {
    [self.manager obtainRemoteConfigWithContextKey:@"paywall"
                                      completion:^(QONRemoteConfig *config, NSError *error) { check(config, error); }];
  }
  [self waitForExpectationsWithTimeout:1 handler:nil];
  XCTAssertEqual(checks, 1u);
}

- (void)testInvalidatedSingleCacheHitReissuesBeforeDelivery {
  [self assertCacheHitReissuesAfterInvalidationForList:NO duringPropertyFlush:NO];
}

- (void)testInvalidatedListCacheHitReissuesBeforeDelivery {
  [self assertCacheHitReissuesAfterInvalidationForList:YES duringPropertyFlush:NO];
}

- (void)testInvalidatedSingleCacheHitReissuesAfterFlushingProperties {
  [self assertCacheHitReissuesAfterInvalidationForList:NO duringPropertyFlush:YES];
}

- (void)testSuccessfulAttachClearsEvaluationsLoadedWhileTheMutationWasInFlight {
  [self assertSuccessfulAttachClearsEvaluationsAfterSameUserBinding:NO];
}

- (void)testSuccessfulAttachClearsTheSameUsersCacheAfterIdentityGenerationChanges {
  [self assertSuccessfulAttachClearsEvaluationsAfterSameUserBinding:YES];
}

- (void)assertSuccessfulAttachClearsEvaluationsAfterSameUserBinding:(BOOL)identityChanges {
  [self stubUserStableAndImmediatePropertiesFlush];
  __block NSUInteger generation = 0;
  OCMStub([self.mockProductCenterManager identityGeneration]).andDo(^(NSInvocation *invocation) {
    [invocation setReturnValue:&generation];
  });
  OCMStub([self.mockProductCenterManager currentTargetingUserID]).andReturn(@"installation_uid");
  __block QONRemoteConfigurationAttachCompletionHandler attachReply;
  OCMStub([self.mockService attachUserToRemoteConfiguration:@"config" completion:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained QONRemoteConfigurationAttachCompletionHandler reply;
    [invocation getArgument:&reply atIndex:3];
    attachReply = [reply copy];
  });
  QONRemoteConfig *beforeAttach = OCMClassMock([QONRemoteConfig class]);
  OCMStub(([self.mockService loadRemoteConfig:@"paywall"
     completion:[OCMArg invokeBlockWithArgs:beforeAttach, [NSNull null], nil]]));
  XCTestExpectation *attached = [self expectationWithDescription:@"Attach invalidates intervening evaluations before completion"];
  [self.manager attachUserToRemoteConfiguration:@"config" completion:^(BOOL success, NSError *error) {
    if (identityChanges) {
      XCTAssertFalse(success);
      XCTAssertEqual(error.code, NSURLErrorCancelled);
    } else {
      XCTAssertTrue(success);
      XCTAssertNil(error);
    }
    XCTAssertNil(self.manager.loadingStates[@"paywall"].loadedConfig);
    [attached fulfill];
  }];
  if (identityChanges) {
    generation++;
  }
  [self.manager obtainRemoteConfigWithContextKey:@"paywall" completion:^(QONRemoteConfig *config, NSError *error) {
    XCTAssertEqual(config, beforeAttach);
    XCTAssertNil(error);
  }];
  XCTAssertEqual(self.manager.loadingStates[@"paywall"].loadedConfig, beforeAttach);
  XCTAssertNotNil(attachReply);
  if (attachReply) {
    attachReply(YES, nil);
  }
  [self waitForExpectationsWithTimeout:1 handler:nil];
}

- (void)testInvalidatedListCacheHitReissuesAfterFlushingProperties {
  [self assertCacheHitReissuesAfterInvalidationForList:YES duringPropertyFlush:YES];
}

- (void)testCachedConfigCompletionCanWaitForAWorkerInvalidatingTheCache {
  [self stubUserStableAndImmediatePropertiesFlush];
  QONRemoteConfigLoadingState *state = [QONRemoteConfigLoadingState new];
  state.loadedConfig = OCMClassMock([QONRemoteConfig class]);
  self.manager.loadingStates[@"paywall"] = state;
  XCTestExpectation *completed = [self expectationWithDescription:@"The cache callback and worker both complete"];
  [self.manager obtainRemoteConfigWithContextKey:@"paywall" completion:^(QONRemoteConfig *config, NSError *error) {
    XCTAssertNotNil(config);
    XCTAssertNil(error);
    dispatch_semaphore_t invalidated = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
      [self.manager invalidateRemoteConfigsCache];
      dispatch_semaphore_signal(invalidated);
    });
    XCTAssertEqual(dispatch_semaphore_wait(invalidated, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)), 0);
    [completed fulfill];
  }];
  [self waitForExpectationsWithTimeout:2 handler:nil];
  XCTAssertNil(state.loadedConfig);
}

- (void)assertCacheHitReissuesAfterInvalidationForList:(BOOL)list duringPropertyFlush:(BOOL)duringPropertyFlush {
  QONRemoteConfigLoadingState *state = [QONRemoteConfigLoadingState new];
  state.loadedConfig = OCMClassMock([QONRemoteConfig class]);
  self.manager.loadingStates[@"paywall"] = state;
  __block NSUInteger stabilityChecks = 0;
  OCMStub([self.mockProductCenterManager isUserStable]).andReturn(YES);
  OCMStub([self.mockProductCenterManager isTargetingIdentityChanging]).andDo(^(NSInvocation *invocation) {
    if (++stabilityChecks == 1 && !duringPropertyFlush) {
      [self.manager invalidateRemoteConfigsCache];
    }
    BOOL changing = NO;
    [invocation setReturnValue:&changing];
  });
  OCMStub([self.mockUserPropertiesManager forceSendProperties:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained dispatch_block_t callback;
    [invocation getArgument:&callback atIndex:2];
    if (callback) {
      callback();
    } else if (duringPropertyFlush) {
      [self.manager invalidateRemoteConfigsCache];
    }
  });
  QONRemoteConfig *fresh = OCMClassMock([QONRemoteConfig class]);
  QONRemoteConfigList *freshList = [[QONRemoteConfigList alloc] initWithRemoteConfigs:@[fresh]];
  OCMStub(([self.mockService loadRemoteConfig:@"paywall" completion:[OCMArg invokeBlockWithArgs:fresh, [NSNull null], nil]]));
  OCMStub(([self.mockService loadRemoteConfigList:@[@"paywall"] includeEmptyContextKey:NO
                    completion:[OCMArg invokeBlockWithArgs:freshList, [NSNull null], nil]]));
  XCTestExpectation *completed = [self expectationWithDescription:@"Invalidated cached response is replaced"];
  if (list) {
    [self.manager obtainRemoteConfigListWithContextKeys:@[@"paywall"] includeEmptyContextKey:NO
                                             completion:^(QONRemoteConfigList *configs, NSError *error) {
      XCTAssertEqual(configs, freshList);
      XCTAssertNil(error);
      [completed fulfill];
    }];
  } else {
    [self.manager obtainRemoteConfigWithContextKey:@"paywall"
                                      completion:^(QONRemoteConfig *config, NSError *error) {
      XCTAssertEqual(config, fresh);
      XCTAssertNil(error);
      [completed fulfill];
    }];
  }
  [self waitForExpectationsWithTimeout:1 handler:nil];
}

- (void)testTargetingChangeCancelsAQueuedConfig {
  OCMStub([self.mockProductCenterManager isUserStable]).andReturn(NO);
  XCTestExpectation *cancelled = [self expectationWithDescription:@"Queued config was cancelled"];
  [self.manager obtainRemoteConfigWithContextKey:@"paywall" completion:^(QONRemoteConfig *config, NSError *error) {
    XCTAssertNil(config);
    XCTAssertEqualObjects(error.domain, NSURLErrorDomain);
    XCTAssertEqual(error.code, NSURLErrorCancelled);
    [cancelled fulfill];
  }];
  [self.manager userHasBeenChanged];
  [self waitForExpectationsWithTimeout:1 handler:nil];
}

- (void)testTargetingChangeDiscardsTheBaselineOfAnInFlightRetry {
  [self stubUserStableAndImmediatePropertiesFlush];
  NSMutableArray<QONRemoteConfigCompletionHandler> *replies = [NSMutableArray new];
  OCMStub([self.mockService loadRemoteConfig:@"paywall" completion:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained QONRemoteConfigCompletionHandler block;
    [invocation getArgument:&block atIndex:3];
    [replies addObject:[block copy]];
  });
  __block NSUInteger callbacks = 0;
  XCTestExpectation *cancelled = [self expectationWithDescription:@"Retry was cancelled"];
  cancelled.assertForOverFulfill = YES;
  [self.manager obtainRemoteConfigWithContextKey:@"paywall" completion:^(QONRemoteConfig *config, NSError *error) {
    XCTAssertNil(config);
    XCTAssertEqual(error.code, NSURLErrorCancelled);
    callbacks++;
    [cancelled fulfill];
  }];
  XCTAssertEqual(replies.count, 1u);
  if (replies.count != 1u) return;
  [self.manager invalidateRemoteConfigsCache];
  replies[0](OCMClassMock([QONRemoteConfig class]), nil);
  XCTAssertEqual(replies.count, 2u);
  if (replies.count != 2u) return;
  [self.manager userHasBeenChanged];
  [self waitForExpectationsWithTimeout:1 handler:nil];
  replies[1](nil, [NSError errorWithDomain:@"test" code:42 userInfo:nil]);
  [self waitForTargetingDelivery];
  XCTAssertEqual(callbacks, 1u);
}

- (void)testCachedKeyedListWaitsForStableIdentity {
  __block BOOL stable = NO;
  OCMStub([self.mockProductCenterManager isUserStable]).andDo(^(NSInvocation *invocation) {
    BOOL value = stable;
    [invocation setReturnValue:&value];
  });
  QONRemoteConfig *cached = OCMClassMock([QONRemoteConfig class]);
  QONRemoteConfigLoadingState *state = [QONRemoteConfigLoadingState new];
  state.loadedConfig = cached;
  self.manager.loadingStates[@"ctx"] = state;
  __block NSUInteger callbacks = 0;
  [self.manager obtainRemoteConfigListWithContextKeys:@[@"ctx"] includeEmptyContextKey:NO
                                          completion:^(QONRemoteConfigList *configs, NSError *error) {
    XCTAssertEqual(configs.remoteConfigs.firstObject, cached);
    XCTAssertNil(error);
    callbacks++;
  }];
  XCTAssertEqual(callbacks, 0u);
  stable = YES;
  [self.manager handlePendingRequests];
  XCTAssertEqual(callbacks, 1u);
}

- (void)testLogoutCancelsAConfigBeforeItsMainQueueDelivery {
  [self stubUserStableAndImmediatePropertiesFlush];
  __block QONRemoteConfigCompletionHandler upstream;
  OCMStub([self.mockService loadRemoteConfig:@"paywall" completion:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained QONRemoteConfigCompletionHandler block;
    [invocation getArgument:&block atIndex:3];
    upstream = [block copy];
  });
  XCTestExpectation *cancelled = [self expectationWithDescription:@"The old evaluation is cancelled"];
  [self.manager obtainRemoteConfigWithContextKey:@"paywall" completion:^(QONRemoteConfig *config, NSError *error) {
    XCTAssertNil(config);
    XCTAssertEqual(error.code, NSURLErrorCancelled);
    [cancelled fulfill];
  }];
  XCTAssertNotNil(upstream);
  QONRemoteConfig *previous = OCMClassMock([QONRemoteConfig class]);
  dispatch_semaphore_t responseReturned = dispatch_semaphore_create(0);
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
    if (upstream) {
      upstream(previous, nil);
    }
    dispatch_semaphore_signal(responseReturned);
  });
  XCTAssertEqual(dispatch_semaphore_wait(responseReturned, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)), 0);
  [self.manager userHasBeenChanged];
  [self waitForExpectationsWithTimeout:1 handler:nil];
}

- (void)testUserSwitchCancelsAQueuedRemoteConfigList {
  OCMStub([self.mockProductCenterManager isUserStable]).andReturn(NO);
  XCTestExpectation *cancelled = [self expectationWithDescription:@"Queued list was cancelled"];
  [self.manager obtainRemoteConfigList:^(QONRemoteConfigList *configs, NSError *error) {
    XCTAssertNil(configs);
    XCTAssertEqual(error.code, NSURLErrorCancelled);
    [cancelled fulfill];
  }];
  [self.manager userHasBeenChanged];
  [self waitForExpectationsWithTimeout:1 handler:nil];
}

- (void)testSingleConfigDoesNotFetchIfIdentifyStartsDuringPropertiesFlush {
  [self assertConfigDoesNotFetchIfIdentifyStartsDuringPropertiesFlushForList:NO];
}

- (void)testConfigListDoesNotFetchIfIdentifyStartsDuringPropertiesFlush {
  [self assertConfigDoesNotFetchIfIdentifyStartsDuringPropertiesFlushForList:YES];
}

- (void)assertConfigDoesNotFetchIfIdentifyStartsDuringPropertiesFlushForList:(BOOL)list {
  __block BOOL stable = YES;
  OCMStub([self.mockProductCenterManager isUserStable]).andDo(^(NSInvocation *invocation) {
    [invocation setReturnValue:&stable];
  });
  OCMStub([self.mockProductCenterManager isTargetingIdentityChanging]).andDo(^(NSInvocation *invocation) {
    BOOL changing = !stable;
    [invocation setReturnValue:&changing];
  });
  __block dispatch_block_t flush;
  OCMStub([self.mockUserPropertiesManager forceSendProperties:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained dispatch_block_t reply;
    [invocation getArgument:&reply atIndex:2];
    flush = [reply copy];
  });
  OCMReject([self.mockService loadRemoteConfig:OCMOCK_ANY completion:OCMOCK_ANY]);
  OCMReject([self.mockService loadRemoteConfigList:OCMOCK_ANY]);
  XCTestExpectation *completed = [self expectationWithDescription:@"Targeting callback cancels during identify"];
  void (^check)(id, NSError *) = ^(id configs, NSError *error) {
    XCTAssertNil(configs);
    XCTAssertEqual(error.code, NSURLErrorCancelled);
    [completed fulfill];
  };
  if (list) {
    [self.manager obtainRemoteConfigList:^(QONRemoteConfigList *configs, NSError *error) { check(configs, error); }];
  } else {
    [self.manager obtainRemoteConfigWithContextKey:@"ctx"
                                       completion:^(QONRemoteConfig *config, NSError *error) { check(config, error); }];
  }
  XCTAssertNotNil(flush);
  stable = NO;
  if (flush) {
    flush();
  }
  [self waitForExpectationsWithTimeout:1 handler:nil];
  OCMVerifyAll(self.mockService);
}

- (void)testUserSwitchDuringPropertiesFlushDoesNotSendOldRemoteConfigList {
  OCMStub([self.mockProductCenterManager isUserStable]).andReturn(YES);
  __block dispatch_block_t flushed;
  OCMStub([self.mockUserPropertiesManager forceSendProperties:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained dispatch_block_t block;
    [invocation getArgument:&block atIndex:2];
    flushed = [block copy];
  });
  OCMReject([self.mockService loadRemoteConfigList:OCMOCK_ANY]);
  __block NSUInteger callbacks = 0;
  XCTestExpectation *cancelled = [self expectationWithDescription:@"List was cancelled while waiting for properties"];
  cancelled.assertForOverFulfill = YES;
  [self.manager obtainRemoteConfigList:^(QONRemoteConfigList *configs, NSError *error) {
    XCTAssertNil(configs);
    XCTAssertEqual(error.code, NSURLErrorCancelled);
    callbacks++;
    [cancelled fulfill];
  }];
  XCTAssertNotNil(flushed);
  [self.manager userHasBeenChanged];
  [self waitForExpectationsWithTimeout:1 handler:nil];
  if (flushed) {
    flushed();
  }
  [self waitForTargetingDelivery];
  XCTAssertEqual(callbacks, 1u);
  OCMVerifyAll(self.mockService);
}

- (void)testRateLimitedLoadDeliversBundledFallback {
  // given - a bundled fallback exists and a load is in flight
  [self stubUserStableAndImmediatePropertiesFlush];
  QONRemoteConfig *fallbackConfig = OCMClassMock([QONRemoteConfig class]);
  QONRemoteConfigurationSource *fallbackSource = OCMClassMock([QONRemoteConfigurationSource class]);
  OCMStub([fallbackConfig source]).andReturn(fallbackSource);
  OCMStub([fallbackSource contextKey]).andReturn(@"ctx");
  QONFallbackObject *fallbackObject = [QONFallbackObject new];
  fallbackObject.remoteConfigList = [[QONRemoteConfigList alloc] initWithRemoteConfigs:@[fallbackConfig]];
  OCMStub([self.mockFallbackService obtainFallbackData]).andReturn(fallbackObject);

  __block QONRemoteConfigCompletionHandler serviceCompletion = nil;
  OCMStub([self.mockService loadRemoteConfig:[OCMArg any] completion:[OCMArg any]]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained QONRemoteConfigCompletionHandler completion = nil;
    [invocation getArgument:&completion atIndex:3];
    serviceCompletion = [completion copy];
  });

  __block QONRemoteConfig *deliveredConfig = nil;
  __block NSError *deliveredError = nil;
  [self.manager obtainRemoteConfigWithContextKey:@"ctx"
                                      completion:^(QONRemoteConfig * _Nullable remoteConfig, NSError * _Nullable error) {
    deliveredConfig = remoteConfig;
    deliveredError = error;
  }];
  XCTAssertNotNil(serviceCompletion, @"the load must reach the service");

  // when - the request is short-circuited by the local rate limiter (since
  // fallbacks are no longer cached, offline repeat calls hit the limiter
  // instead of the old cached-fallback fast path)
  // The rate-limit arm of shouldFireFallback is domain-pinned (code 35
  // collides with unrelated domains, e.g. POSIX EAGAIN)
  serviceCompletion(nil, [NSError errorWithDomain:QonversionErrorDomain
                                             code:QONErrorCodeApiRateLimitExceeded
                                         userInfo:nil]);

  // then - the bundled payload is served instead of a hard error, uncached
  XCTAssertEqual(deliveredConfig, fallbackConfig);
  XCTAssertNil(deliveredError);
  XCTAssertNil(self.manager.loadingStates[@"ctx"].loadedConfig);
}

- (void)testFallbackConfigIsDeliveredWithoutBeingCached {
  // given - a bundled fallback exists and a single-key load is in flight
  [self stubUserStableAndImmediatePropertiesFlush];

  QONRemoteConfig *fallbackConfig = OCMClassMock([QONRemoteConfig class]);
  QONRemoteConfigurationSource *fallbackSource = OCMClassMock([QONRemoteConfigurationSource class]);
  OCMStub([fallbackConfig source]).andReturn(fallbackSource);
  OCMStub([fallbackSource contextKey]).andReturn(@"ctx");
  QONFallbackObject *fallbackObject = [QONFallbackObject new];
  fallbackObject.remoteConfigList = [[QONRemoteConfigList alloc] initWithRemoteConfigs:@[fallbackConfig]];
  OCMStub([self.mockFallbackService obtainFallbackData]).andReturn(fallbackObject);

  __block QONRemoteConfigCompletionHandler serviceCompletion = nil;
  OCMStub([self.mockService loadRemoteConfig:[OCMArg any] completion:[OCMArg any]]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained QONRemoteConfigCompletionHandler completion = nil;
    [invocation getArgument:&completion atIndex:3];
    serviceCompletion = [completion copy];
  });

  __block QONRemoteConfig *deliveredConfig = nil;
  [self.manager obtainRemoteConfigWithContextKey:@"ctx"
                                      completion:^(QONRemoteConfig * _Nullable remoteConfig, NSError * _Nullable error) {
    deliveredConfig = remoteConfig;
  }];
  XCTAssertNotNil(serviceCompletion, @"the load must reach the service");

  // when - the network fails in a fallback-eligible way
  NSError *networkError = [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorNotConnectedToInternet userInfo:nil];
  serviceCompletion(nil, networkError);

  // then - the fallback is delivered but NOT pinned into the cache, so the
  // next call retries the network instead of serving the fallback until the
  // next invalidation
  XCTAssertEqual(deliveredConfig, fallbackConfig);
  XCTAssertNil(self.manager.loadingStates[@"ctx"].loadedConfig);
  XCTAssertFalse(self.manager.loadingStates[@"ctx"].isInProgress);
}

- (void)testFallbackListIsBuiltFromBundledDataAndNotCached {
  // given - a bundled fallback exists and a keyed list load is in flight
  [self stubUserStableAndImmediatePropertiesFlush];

  QONRemoteConfig *fallbackConfig = OCMClassMock([QONRemoteConfig class]);
  QONRemoteConfigurationSource *fallbackSource = OCMClassMock([QONRemoteConfigurationSource class]);
  OCMStub([fallbackConfig source]).andReturn(fallbackSource);
  OCMStub([fallbackSource contextKey]).andReturn(@"ctx");
  QONFallbackObject *fallbackObject = [QONFallbackObject new];
  fallbackObject.remoteConfigList = [[QONRemoteConfigList alloc] initWithRemoteConfigs:@[fallbackConfig]];
  OCMStub([self.mockFallbackService obtainFallbackData]).andReturn(fallbackObject);

  __block QONRemoteConfigListCompletionHandler serviceCompletion = nil;
  OCMStub([self.mockService loadRemoteConfigList:[OCMArg any] includeEmptyContextKey:NO completion:[OCMArg any]]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained QONRemoteConfigListCompletionHandler completion = nil;
    [invocation getArgument:&completion atIndex:4];
    serviceCompletion = [completion copy];
  });

  __block QONRemoteConfigList *deliveredList = nil;
  [self.manager obtainRemoteConfigListWithContextKeys:@[@"ctx"]
                               includeEmptyContextKey:NO
                                           completion:^(QONRemoteConfigList * _Nullable remoteConfigList, NSError * _Nullable error) {
    deliveredList = remoteConfigList;
  }];
  XCTAssertNotNil(serviceCompletion, @"the list load must reach the service");

  // when - the network fails in a fallback-eligible way
  NSError *networkError = [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorNotConnectedToInternet userInfo:nil];
  serviceCompletion(nil, networkError);

  // then - the keyed fallback is filtered from the BUNDLED list (previously
  // it was filtered from the nil network list and always came back empty),
  // delivered, and nothing is cached
  XCTAssertEqual(deliveredList.remoteConfigs.count, 1);
  XCTAssertEqual(deliveredList.remoteConfigs.firstObject, fallbackConfig);
  XCTAssertNil(self.manager.loadingStates[@"ctx"]);
}

- (void)testAcceptedAttachCancelsAnInFlightListWithPreMutationEvaluations {
  // given - the user is stable and a list load is in flight (attach does NOT
  // replace the states map, so the generation guard is the only barrier here)
  OCMStub([self.mockProductCenterManager isUserStable]).andReturn(YES);
  OCMStub([self.mockUserPropertiesManager forceSendProperties:[OCMArg any]]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained QONUserPropertiesEmptyCompletionHandler flushCompletion = nil;
    [invocation getArgument:&flushCompletion atIndex:2];
    if (flushCompletion) {
      flushCompletion();
    }
  });

  __block QONRemoteConfigListCompletionHandler serviceCompletion = nil;
  OCMStub([self.mockService loadRemoteConfigList:[OCMArg any] includeEmptyContextKey:NO completion:[OCMArg any]]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained QONRemoteConfigListCompletionHandler completion = nil;
    [invocation getArgument:&completion atIndex:4];
    serviceCompletion = [completion copy];
  });

  XCTestExpectation *cancelled = [[XCTestExpectation alloc] initWithDescription:@"List evaluation is superseded"];
  [self.manager obtainRemoteConfigListWithContextKeys:@[@"ctx"]
                               includeEmptyContextKey:NO
                                           completion:^(QONRemoteConfigList * _Nullable remoteConfigList, NSError * _Nullable error) {
    XCTAssertNil(remoteConfigList);
    XCTAssertEqual(error.code, NSURLErrorCancelled);
    [cancelled fulfill];
  }];
  XCTAssertNotNil(serviceCompletion, @"the list load must reach the service");

  // when - the attach invalidates mid-flight, then the pre-attach list lands
  OCMStub(([self.mockService attachUserToRemoteConfiguration:@"config_id"
    completion:[OCMArg invokeBlockWithArgs:@YES, [NSNull null], nil]]));
  XCTestExpectation *attached = [[XCTestExpectation alloc] initWithDescription:@"Attach completed"];
  [self.manager attachUserToRemoteConfiguration:@"config_id" completion:^(BOOL success, NSError *error) {
    XCTAssertTrue(success);
    XCTAssertNil(error);
    [attached fulfill];
  }];
  XCTAssertEqual([XCTWaiter waitForExpectations:@[attached] timeout:1], XCTWaiterResultCompleted);

  // Typed receivers: with plain id the compiler cannot disambiguate the many
  // -source selectors in scope and fails the build.
  QONRemoteConfig *staleConfig = OCMClassMock([QONRemoteConfig class]);
  QONRemoteConfigurationSource *staleSource = OCMClassMock([QONRemoteConfigurationSource class]);
  OCMStub([staleConfig source]).andReturn(staleSource);
  OCMStub([staleSource contextKey]).andReturn(@"ctx");
  QONRemoteConfigList *staleList = [[QONRemoteConfigList alloc] initWithRemoteConfigs:@[staleConfig]];
  serviceCompletion(staleList, nil);

  XCTAssertEqual([XCTWaiter waitForExpectations:@[cancelled] timeout:1], XCTWaiterResultCompleted);
  XCTAssertNil(self.manager.loadingStates[@"ctx"].loadedConfig);
}

@end
