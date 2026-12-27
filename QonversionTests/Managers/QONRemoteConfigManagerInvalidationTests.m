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
#import "QNAPIClient.h"
#import "QONFallbackMapper.h"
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

- (void)testNullPayloadIsNilInMixedListAndCachedSingleRead {
  [self stubUserStableAndImmediatePropertiesFlush];
  id api = OCMStrictClassMock([QNAPIClient class]);
  QONRemoteConfigService *service = [QONRemoteConfigService new];
  service.apiClient = api;
  self.manager.remoteConfigService = service;
  NSArray *keys = @[@"hero", @"keep"];
  NSDictionary *control = @{
    @"source": @{@"context_key": @"hero", @"type": @"experiment_control_group", @"uid": @"exp", @"assignment_type": @"auto"},
    @"payload": NSNull.null
  };
  NSDictionary *neighbor = @{
    @"source": @{@"context_key": @"keep", @"type": @"remote_configuration", @"uid": @"other", @"assignment_type": @"auto"},
    @"payload": @{@"nested": NSNull.null, @"enabled": @NO}
  };
  id respond = [OCMArg invokeBlockWithArgs:@[control, neighbor], NSNull.null, nil];
  OCMStub([api loadRemoteConfigListForContextKeys:keys includeEmptyContextKey:NO completion:respond]);

  __block QONRemoteConfigList *list = nil;
  [self.manager obtainRemoteConfigListWithContextKeys:keys includeEmptyContextKey:NO
                                           completion:^(QONRemoteConfigList *value, NSError *error) {
    XCTAssertNil(error);
    list = value;
  }];
  XCTAssertEqual(list.remoteConfigs.count, 2u);
  QONRemoteConfig *hero = [list remoteConfigForContextKey:@"hero"];
  XCTAssertNotNil(hero);
  XCTAssertEqual(hero.source.type, QONRemoteConfigurationSourceTypeExperimentControlGroup);
  XCTAssertNil(hero.payload);
  XCTAssertEqualObjects([list remoteConfigForContextKey:@"keep"].payload, neighbor[@"payload"]);

  __block QONRemoteConfig *cached = nil;
  [self.manager obtainRemoteConfigWithContextKey:@"hero" completion:^(QONRemoteConfig *value, NSError *error) {
    XCTAssertNil(error);
    cached = value;
  }];
  XCTAssertNotNil(cached);
  XCTAssertNil(cached.payload);
  XCTAssertNoThrow((void)cached.payload[@"enabled"]);
  [api stopMocking];
}

- (void)testSingleReadDoesNotExposeNonDictionaryPayloads {
  QONRemoteConfigService *service = [QONRemoteConfigService new];
  for (id payload in @[NSNull.null, @[], @NO, @"unexpected"]) {
    id api = OCMStrictClassMock([QNAPIClient class]);
    service.apiClient = api;
    NSDictionary *row = @{
      @"source": @{@"type": @"remote_configuration", @"uid": @"rc", @"assignment_type": @"auto"},
      @"payload": payload
    };
    id respond = [OCMArg invokeBlockWithArgs:row, NSNull.null, nil];
    OCMStub([api loadRemoteConfig:nil completion:respond]);
    __block QONRemoteConfig *result = nil;
    [service loadRemoteConfig:nil completion:^(QONRemoteConfig *value, NSError *error) {
      XCTAssertNil(error);
      result = value;
    }];
    XCTAssertNotNil(result);
    XCTAssertNil(result.payload);
    [api stopMocking];
  }
}

- (void)testFallbackKeepsNullMissingAndEmptyPayloadRows {
  NSDictionary *source = @{@"type": @"remote_configuration", @"uid": @"rc", @"assignment_type": @"auto"};
  NSArray *rows = @[
    @{@"source": source, @"payload": NSNull.null},
    @{@"source": source},
    @{@"source": source, @"payload": @{}}
  ];
  QONFallbackObject *fallback = [[QONFallbackMapper new] mapFallbackData:@{@"remote_config_list": rows}];
  NSArray<QONRemoteConfig *> *configs = fallback.remoteConfigList.remoteConfigs;
  XCTAssertEqual(configs.count, 3u);
  if (configs.count != 3) return;
  XCTAssertNil(configs[0].payload);
  XCTAssertNil(configs[1].payload);
  XCTAssertEqualObjects(configs[2].payload, @{});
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

- (void)testLegacyUserChangeFailureNotifiesCurrentAttemptWithoutIncrementingIt {
  OCMStub([self.mockProductCenterManager isUserStable]).andReturn(NO);
  OCMStub([self.mockProductCenterManager hasPendingIdentity]).andReturn(YES);
  [self.manager beginUserChange];
  NSUInteger attempt = [self.manager beginUserChange];
  XCTAssertGreaterThan(attempt, 0u);

  __block NSUInteger deliveryCount = 0;
  __block NSError *deliveredError = nil;
  [self.manager obtainRemoteConfigWithContextKey:@"ctx"
                                      completion:^(QONRemoteConfig * _Nullable remoteConfig, NSError * _Nullable error) {
    deliveryCount += 1;
    XCTAssertNil(remoteConfig);
    deliveredError = error;
  }];
  XCTAssertEqual(deliveryCount, 0u);

  NSError *failure = [NSError errorWithDomain:@"test" code:1 userInfo:nil];
  [self.manager userChangingRequestFailedWithError:failure];
  XCTAssertEqual(deliveryCount, 1u);
  XCTAssertEqual(deliveredError, failure);

  [self.manager userChangingRequestFailedWithError:failure];
  [self.manager handlePendingRequests];
  XCTAssertEqual(deliveryCount, 1u);
  XCTAssertEqual([self.manager beginUserChange], attempt + 1);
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

  __block QONRemoteConfig *deliveredA = nil;
  [self.manager obtainRemoteConfigWithContextKey:@"ctx"
                                      completion:^(QONRemoteConfig * _Nullable remoteConfig, NSError * _Nullable error) {
    deliveredA = remoteConfig;
  }];
  [self.manager invalidateRemoteConfigsCache];
  userStable = NO;
  QONRemoteConfig *supersededConfig = OCMClassMock([QONRemoteConfig class]);
  serviceCompletion(supersededConfig, nil);
  [self.manager userChangingRequestFailedWithError:[NSError errorWithDomain:@"test" code:1 userInfo:nil]
                                          attempt:[self.manager beginUserChange]];

  // the snapshot belt still serves the original caller with the baseline
  XCTAssertEqual(deliveredA, supersededConfig);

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
  [self.manager obtainRemoteConfigWithContextKey:@"ctx"
                                      completion:^(QONRemoteConfig * _Nullable remoteConfig, NSError * _Nullable error) {}];
  XCTAssertEqual(singleCalls, 1);

  // when - the user switches (states map replaced), then the response lands
  // on the now-orphaned state
  [self.manager userHasBeenChanged];
  serviceCompletion(OCMClassMock([QONRemoteConfig class]), nil);

  // then - the orphaned state must not fire a request nobody awaits
  XCTAssertEqual(singleCalls, 1);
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

- (void)testAttachInvalidationPreventsInFlightListLoadFromReCachingStaleConfigs {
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

  __block QONRemoteConfigList *deliveredList = nil;
  [self.manager obtainRemoteConfigListWithContextKeys:@[@"ctx"]
                               includeEmptyContextKey:NO
                                           completion:^(QONRemoteConfigList * _Nullable remoteConfigList, NSError * _Nullable error) {
    deliveredList = remoteConfigList;
  }];
  XCTAssertNotNil(serviceCompletion, @"the list load must reach the service");

  // when - the attach invalidates mid-flight, then the pre-attach list lands
  [self.manager attachUserToRemoteConfiguration:@"config_id"
                                     completion:^(BOOL success, NSError * _Nullable error) {}];

  // Typed receivers: with plain id the compiler cannot disambiguate the many
  // -source selectors in scope and fails the build.
  QONRemoteConfig *staleConfig = OCMClassMock([QONRemoteConfig class]);
  QONRemoteConfigurationSource *staleSource = OCMClassMock([QONRemoteConfigurationSource class]);
  OCMStub([staleConfig source]).andReturn(staleSource);
  OCMStub([staleSource contextKey]).andReturn(@"ctx");
  QONRemoteConfigList *staleList = [[QONRemoteConfigList alloc] initWithRemoteConfigs:@[staleConfig]];
  serviceCompletion(staleList, nil);

  // then - the list is delivered but nothing from it is cached
  XCTAssertEqual(deliveredList, staleList);
  XCTAssertNil(self.manager.loadingStates[@"ctx"].loadedConfig);
}

- (QONRemoteConfig *)evaluationForKey:(NSString *)key {
  QONRemoteConfig *config = OCMClassMock([QONRemoteConfig class]);
  QONRemoteConfigurationSource *source = OCMClassMock([QONRemoteConfigurationSource class]);
  OCMStub([config source]).andReturn(source);
  OCMStub([source contextKey]).andReturn(key);
  return config;
}

- (NSMutableArray<QONRemoteConfigListCompletionHandler> *)captureListRequests {
  NSMutableArray<QONRemoteConfigListCompletionHandler> *loads = [NSMutableArray new];
  OCMStub([self.mockService loadRemoteConfigList:[OCMArg any]]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained QONRemoteConfigListCompletionHandler reply = nil;
    [invocation getArgument:&reply atIndex:2];
    [loads addObject:[reply copy]];
  });
  return loads;
}

- (void)assertCacheHitForKey:(NSString *)key expected:(QONRemoteConfig *)expected {
  __block NSInteger calls = 0;
  [self.manager obtainRemoteConfigWithContextKey:key completion:^(QONRemoteConfig *config, NSError *error) {
    calls++;
    XCTAssertNil(error);
    XCTAssertEqual(config, expected);
  }];
  XCTAssertEqual(calls, 1);
}

- (void)testLateListKeepsSuccessorAndStillCachesOtherKeys {
  [self stubUserStableAndImmediatePropertiesFlush];
  NSArray<QONRemoteConfigListCompletionHandler> *loads = [self captureListRequests];
  NSMutableArray *delivered = [NSMutableArray new];
  QONRemoteConfigListCompletionHandler receive = ^(QONRemoteConfigList *list, NSError *error) {
    XCTAssertNil(error);
    [delivered addObject:list];
  };
  [self.manager obtainRemoteConfigList:receive];
  [self.manager obtainRemoteConfigList:receive];
  XCTAssertEqual(loads.count, 2);
  QONRemoteConfig *next = [self evaluationForKey:@"ctx"];
  QONRemoteConfig *neighbor = [self evaluationForKey:nil];
  QONRemoteConfigList *first = [[QONRemoteConfigList alloc] initWithRemoteConfigs:@[[self evaluationForKey:@"ctx"], neighbor]];
  QONRemoteConfigList *second = [[QONRemoteConfigList alloc] initWithRemoteConfigs:@[next]];
  loads[1](second, nil);
  loads[0](first, nil);

  XCTAssertEqualObjects(delivered, (@[second, first]));
  [self assertCacheHitForKey:@"ctx" expected:next];
  [self assertCacheHitForKey:nil expected:neighbor];
}

- (void)testLateSingleDeliversItsOwnEvaluationAndKeepsNewerListValue {
  [self stubUserStableAndImmediatePropertiesFlush];
  NSArray<QONRemoteConfigListCompletionHandler> *loads = [self captureListRequests];
  __block QONRemoteConfigCompletionHandler reply = nil;
  OCMStub([self.mockService loadRemoteConfig:[OCMArg any] completion:[OCMArg any]]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained QONRemoteConfigCompletionHandler completion = nil;
    [invocation getArgument:&completion atIndex:3];
    reply = [completion copy];
  });
  QONRemoteConfig *old = [self evaluationForKey:@"ctx"];
  QONRemoteConfig *next = [self evaluationForKey:@"ctx"];
  __block NSInteger calls = 0;
  [self.manager obtainRemoteConfigWithContextKey:@"ctx" completion:^(QONRemoteConfig *config, NSError *error) {
    calls++;
    XCTAssertNil(error);
    XCTAssertEqual(config, old);
  }];
  [self.manager obtainRemoteConfigList:^(QONRemoteConfigList *list, NSError *error) {}];
  loads[0]([[QONRemoteConfigList alloc] initWithRemoteConfigs:@[next]], nil);
  reply(old, nil);

  XCTAssertEqual(calls, 1);
  [self assertCacheHitForKey:@"ctx" expected:next];
}

- (void)testLateListCannotReplaceNewerSingleForDefaultKey {
  [self stubUserStableAndImmediatePropertiesFlush];
  NSArray<QONRemoteConfigListCompletionHandler> *loads = [self captureListRequests];
  QONRemoteConfig *next = [self evaluationForKey:nil];
  OCMStub([self.mockService loadRemoteConfig:nil completion:([OCMArg invokeBlockWithArgs:next, NSNull.null, nil])]);
  [self.manager obtainRemoteConfigList:^(QONRemoteConfigList *list, NSError *error) {}];
  [self.manager obtainRemoteConfigWithContextKey:nil completion:^(QONRemoteConfig *config, NSError *error) {
    XCTAssertEqual(config, next);
  }];
  loads[0]([[QONRemoteConfigList alloc] initWithRemoteConfigs:@[[self evaluationForKey:nil]]], nil);
  [self assertCacheHitForKey:nil expected:next];
  OCMVerify(times(1), [self.mockService loadRemoteConfig:nil completion:[OCMArg any]]);
}

- (void)testFilteredListUsesDispatchOrderWhenPropertyFlushesFinishInReverse {
  OCMStub([self.mockProductCenterManager isUserStable]).andReturn(YES);
  NSMutableArray<QONUserPropertiesEmptyCompletionHandler> *flushes = [NSMutableArray new];
  OCMStub([self.mockUserPropertiesManager forceSendProperties:[OCMArg any]]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained QONUserPropertiesEmptyCompletionHandler flush = nil;
    [invocation getArgument:&flush atIndex:2];
    if (flush) {
      [flushes addObject:[flush copy]];
    }
  });

  NSArray<QONRemoteConfigListCompletionHandler> *full = [self captureListRequests];
  __block QONRemoteConfigListCompletionHandler filtered = nil;
  OCMStub([self.mockService loadRemoteConfigList:@[@"ctx"] includeEmptyContextKey:YES completion:[OCMArg any]]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained QONRemoteConfigListCompletionHandler reply = nil;
    [invocation getArgument:&reply atIndex:4];
    filtered = [reply copy];
  });
  NSMutableArray<QONRemoteConfigList *> *delivered = [NSMutableArray new];
  QONRemoteConfigListCompletionHandler collect = ^(QONRemoteConfigList *list, NSError *error) {
    XCTAssertNil(error);
    [delivered addObject:list];
  };
  [self.manager obtainRemoteConfigListWithContextKeys:@[@"ctx"] includeEmptyContextKey:YES completion:collect];
  [self.manager obtainRemoteConfigList:collect];
  XCTAssertEqual(flushes.count, 2);
  XCTAssertEqual(full.count, 0);
  XCTAssertNil(filtered);

  // The full list dispatches first even though it was requested second.
  flushes[1]();
  XCTAssertEqual(full.count, 1);
  XCTAssertNil(filtered);
  flushes[0]();
  XCTAssertNotNil(filtered);

  QONRemoteConfig *named = [self evaluationForKey:@"ctx"];
  QONRemoteConfig *defaultConfig = [self evaluationForKey:nil];
  QONRemoteConfigList *newer = [[QONRemoteConfigList alloc] initWithRemoteConfigs:@[named, defaultConfig]];
  QONRemoteConfigList *older = [[QONRemoteConfigList alloc] initWithRemoteConfigs:@[[self evaluationForKey:@"ctx"], [self evaluationForKey:nil]]];
  filtered(newer, nil);
  full[0](older, nil);

  XCTAssertEqualObjects(delivered, (@[newer, older]));
  [self assertCacheHitForKey:@"ctx" expected:named];
  [self assertCacheHitForKey:nil expected:defaultConfig];
  OCMVerify(never(), [self.mockService loadRemoteConfig:[OCMArg any] completion:[OCMArg any]]);
}

- (void)testFailedNewerListDoesNotSuppressOlderSuccess {
  [self stubUserStableAndImmediatePropertiesFlush];
  NSArray<QONRemoteConfigListCompletionHandler> *loads = [self captureListRequests];
  [self.manager obtainRemoteConfigList:^(QONRemoteConfigList *list, NSError *error) {}];
  [self.manager obtainRemoteConfigList:^(QONRemoteConfigList *list, NSError *error) {}];
  QONRemoteConfig *only = [self evaluationForKey:@"ctx"];
  loads[1](nil, [NSError errorWithDomain:@"test" code:1 userInfo:nil]);
  loads[0]([[QONRemoteConfigList alloc] initWithRemoteConfigs:@[only]], nil);
  [self assertCacheHitForKey:@"ctx" expected:only];
}

@end
