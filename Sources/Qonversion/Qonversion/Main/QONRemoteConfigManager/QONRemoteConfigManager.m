//
//  QONRemoteConfigManager.m
//  Qonversion
//
//  Created by Suren Sarkisyan on 21.03.2023.
//  Copyright © 2023 Qonversion Inc. All rights reserved.
//

#import "QONRemoteConfigManager.h"
#import "QONRemoteConfigService.h"
#import "QONRemoteConfig.h"
#import "QONRemoteConfigList+Protected.h"
#import "QONExperiment.h"
#import "QNProductCenterManager.h"
#import "QONRemoteConfigLoadingState.h"
#import "QONRemoteConfigListRequestData.h"
#import "QNUserPropertiesManager.h"
#import "QONFallbackService.h"
#import "NSError+Sugare.h"
#import "QONFallbackObject.h"
#import "QNUtils.h"

static NSString *const kEmptyContextKey = @"";
typedef void (^QONRemoteConfigCancellationHandler)(NSError *error);

@interface QONRemoteConfigManager ()

@property (nonatomic, strong) NSMutableDictionary<NSString *, QONRemoteConfigLoadingState *> *loadingStates;
@property (nonatomic, strong) NSMutableArray<QONRemoteConfigListRequestData *> *listRequests;
@property (nonatomic, strong) NSMutableDictionary<NSUUID *, QONRemoteConfigCancellationHandler> *activeRequests;
@property (nonatomic, strong) QONFallbackObject *fallbackData;
@property (nonatomic, assign) NSUInteger identityFailureGeneration;
@property (nonatomic, strong) NSError *latestIdentityFailure;

// Bumped on every cache invalidation (attach/detach, user change). Loads
// capture it when they start and skip the cache write if it moved — an
// in-flight response evaluated before the invalidating event must not be
// re-cached as fresh. Completions are still delivered either way.
@property (atomic, assign) NSUInteger cacheGeneration;
@property (atomic, assign) NSUInteger targetingMutationGeneration;

@end

@implementation QONRemoteConfigManager

- (instancetype)init {
  self = [super init];
  
  if (self) {
    _remoteConfigService = [QONRemoteConfigService new];
    _loadingStates = [NSMutableDictionary new];
    _listRequests = [NSMutableArray new];
    _activeRequests = [NSMutableDictionary new];
    _fallbackService = [QONFallbackService new];
  }
  
  return self;
}

- (void)handlePendingRequests {
  NSMutableDictionary<NSString *, QONRemoteConfigLoadingState *> *statesWithWaiters = [NSMutableDictionary new];
  @synchronized (self) {
    [self.loadingStates enumerateKeysAndObjectsUsingBlock:^(NSString *key, QONRemoteConfigLoadingState *state, BOOL *stop) {
      if (state.completionsAwaitingStableUser.count > 0) {
        statesWithWaiters[key] = state;
      }
    }];
  }
  for (NSString *contextKey in statesWithWaiters) {
    [self obtainRemoteConfigWithContextKey:contextKey expectedState:statesWithWaiters[contextKey]
                                completion:^(QONRemoteConfig *remoteConfig, NSError *error) {}];
  }

  NSArray<QONRemoteConfigListRequestData *> *requestsToSend;
  @synchronized (self) {
    requestsToSend = [self.listRequests copy];
  }

  for (QONRemoteConfigListRequestData *listRequest in requestsToSend) {
    [self loadRemoteConfigList:listRequest states:nil identityFailureGeneration:0];
  }
}

- (void)userChangingRequestFailedWithError:(NSError *)error {
  NSMutableArray<QONRemoteConfigCompletionHandler> *completions = [NSMutableArray new];
  NSMutableArray<QONRemoteConfigCancellationHandler> *waitingFailures = [NSMutableArray new];
  NSArray<QONRemoteConfigListRequestData *> *lists;
  @synchronized (self) {
    self.identityFailureGeneration++;
    self.latestIdentityFailure = error;
    for (QONRemoteConfigLoadingState *state in self.loadingStates.allValues) {
      state.retryBaseline = nil;
      [completions addObjectsFromArray:state.completions];
      for (NSUUID *requestID in state.requestIDsAwaitingStableUser) {
        QONRemoteConfigCancellationHandler handler = [self takeActiveRequest:requestID];
        if (handler) {
          [waitingFailures addObject:handler];
        }
      }
      [state.completions removeAllObjects];
      [state.completionsAwaitingStableUser removeAllObjects];
      [state.requestIDsAwaitingStableUser removeAllObjects];
    }
    lists = [self.listRequests copy];
    [self.listRequests removeAllObjects];
  }
  if (completions.count + waitingFailures.count + lists.count > 0) {
    dispatch_async(dispatch_get_main_queue(), ^{
      for (QONRemoteConfigCompletionHandler completion in completions) {
        completion(nil, error);
      }
      for (QONRemoteConfigCancellationHandler failure in waitingFailures) {
        failure(error);
      }
      for (QONRemoteConfigListRequestData *request in lists) {
        request.completion(nil, error);
      }
    });
  }
}

- (void)invalidateRemoteConfigsCache {
  [self invalidateLoadedConfigs];
}

- (void)userHasBeenChanged {
  [self resetTargetingPreservingWaitingRequests:NO];
}

- (void)bindFirstExternalIdentity {
  // Requests already waiting for identify have not evaluated the anonymous user's targeting.
  [self resetTargetingPreservingWaitingRequests:YES];
}

- (void)resetTargetingPreservingWaitingRequests:(BOOL)preserveWaiters {
  NSArray<QONRemoteConfigCancellationHandler> *cancelled;
  NSArray<QONRemoteConfigListRequestData *> *cancelledLists;
  @synchronized (self) {
    self.cacheGeneration++;
    NSMutableDictionary<NSString *, QONRemoteConfigLoadingState *> *nextStates = [NSMutableDictionary new];
    NSMutableDictionary<NSUUID *, QONRemoteConfigCancellationHandler> *nextActive = [NSMutableDictionary new];
    [self.loadingStates enumerateKeysAndObjectsUsingBlock:^(NSString *key, QONRemoteConfigLoadingState *state, BOOL *stop) {
      if (preserveWaiters && state.completionsAwaitingStableUser.count > 0) {
        QONRemoteConfigLoadingState *next = [QONRemoteConfigLoadingState new];
        [next.completionsAwaitingStableUser addObjectsFromArray:state.completionsAwaitingStableUser];
        [next.requestIDsAwaitingStableUser unionSet:state.requestIDsAwaitingStableUser];
        for (NSUUID *requestID in next.requestIDsAwaitingStableUser) {
          QONRemoteConfigCancellationHandler handler = self.activeRequests[requestID];
          if (handler) {
            nextActive[requestID] = handler;
            [self.activeRequests removeObjectForKey:requestID];
          }
        }
        nextStates[key] = next;
      }
      [state.completions removeAllObjects];
      [state.completionsAwaitingStableUser removeAllObjects];
      [state.requestIDsAwaitingStableUser removeAllObjects];
    }];
    cancelled = self.activeRequests.allValues;
    self.activeRequests = nextActive;
    self.loadingStates = nextStates;
    if (!preserveWaiters) {
      cancelledLists = [self.listRequests copy];
      [self.listRequests removeAllObjects];
    }
  }
  if (cancelled.count > 0 || cancelledLists.count > 0) {
    dispatch_async(dispatch_get_main_queue(), ^{
      NSError *error = [self targetingCancellationError];
      for (QONRemoteConfigCancellationHandler cancellation in cancelled) {
        cancellation(error);
      }
      for (QONRemoteConfigListRequestData *request in cancelledLists) {
        request.completion(nil, error);
      }
    });
  }
}

- (NSError *)targetingCancellationError {
  return [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorCancelled userInfo:nil];
}

- (QONRemoteConfigCancellationHandler)takeActiveRequest:(NSUUID *)requestID {
  @synchronized (self) {
    QONRemoteConfigCancellationHandler handler = self.activeRequests[requestID];
    [self.activeRequests removeObjectForKey:requestID];
    return handler;
  }
}

- (BOOL)beginDeliveryOfActiveRequest:(NSUUID *)requestID error:(NSError **)error
                       productCenter:(QNProductCenterManager *)productCenter {
  @synchronized (productCenter) {
    if (![self takeActiveRequest:requestID]) {
      return NO;
    }
    if (!*error && [productCenter isTargetingIdentityChanging]) {
      *error = [self targetingCancellationError];
    }
    [productCenter beginIdentityBoundDelivery];
    return YES;
  }
}

- (void)completeClaimedDelivery:(dispatch_block_t)delivery productCenter:(QNProductCenterManager *)productCenter {
  @try {
    delivery();
  } @finally {
    [productCenter endIdentityBoundDelivery];
  }
}

- (void)deliverActiveRequest:(NSUUID *)requestID error:(NSError *)error using:(void (^)(NSError *))deliver {
  QNProductCenterManager *productCenter = self.productCenterManager;
  if ([self beginDeliveryOfActiveRequest:requestID error:&error productCenter:productCenter]) {
    [self completeClaimedDelivery:^{ deliver(error); } productCenter:productCenter];
  }
}

- (void)obtainRemoteConfigWithContextKey:(NSString * _Nullable)contextKey completion:(QONRemoteConfigCompletionHandler)callback {
  [self obtainRemoteConfigWithContextKey:contextKey expectedState:nil completion:callback];
}

- (void)obtainRemoteConfigWithContextKey:(NSString *)contextKey
                          expectedState:(QONRemoteConfigLoadingState *)expectedState
                             completion:(QONRemoteConfigCompletionHandler)callback {
  NSUUID *requestID = [NSUUID UUID];
  NSDictionary<NSString *, QONRemoteConfigLoadingState *> *states;
  NSUInteger identityFailureGeneration;
  @synchronized (self) {
    states = self.loadingStates;
    identityFailureGeneration = self.identityFailureGeneration;
  }

  __weak QONRemoteConfigManager *weakSelf = self;
  QONRemoteConfigCompletionHandler completion = ^(QONRemoteConfig *config, NSError *error) {
    dispatch_block_t deliver = ^{
      [weakSelf deliverActiveRequest:requestID error:error using:^(NSError *deliveryError) {
        callback(deliveryError ? nil : config, deliveryError);
      }];
    };
    run_block_on_main(deliver);
  };
  QONRemoteConfigLoadingState *loadingState;
  BOOL registered = NO;
  BOOL queued = NO;
  BOOL recheckStability = NO;
  NSError *identityError;
  QONRemoteConfig *cachedConfig;
  NSArray<QONRemoteConfigCompletionHandler> *cachedWaiters;
  NSUInteger generationAtStart = 0;
  QNProductCenterManager *productCenter = self.productCenterManager;
  // The product center also takes this lock before changing targeting state.
  @synchronized (productCenter) {
    BOOL isUserStable = [productCenter isUserStable];
    @synchronized (self) {
      if (self.identityFailureGeneration != identityFailureGeneration) {
        identityError = self.latestIdentityFailure;
      } else {
        loadingState = [self loadingStateForContextKey:contextKey];
        registered = self.loadingStates == states && (!expectedState || loadingState == expectedState);
      }
      if (registered) {
        if (!loadingState) {
          loadingState = [QONRemoteConfigLoadingState new];
          self.loadingStates[contextKey ?: kEmptyContextKey] = loadingState;
        }
        self.activeRequests[requestID] = [^(NSError *error) { callback(nil, error); } copy];
        generationAtStart = self.cacheGeneration;
        queued = !isUserStable || loadingState.isInProgress;
        if (!isUserStable) {
          recheckStability = YES;
          [loadingState.completionsAwaitingStableUser addObject:completion];
          [loadingState.requestIDsAwaitingStableUser addObject:requestID];
        } else {
          [loadingState.completions addObjectsFromArray:loadingState.completionsAwaitingStableUser];
          [loadingState.completionsAwaitingStableUser removeAllObjects];
          [loadingState.requestIDsAwaitingStableUser removeAllObjects];
          if (queued) {
            [loadingState.completions addObject:completion];
          } else {
            cachedConfig = loadingState.loadedConfig;
            if (cachedConfig) {
              cachedWaiters = [loadingState.completions copy];
              [loadingState.completions removeAllObjects];
              loadingState.retryBaseline = nil;
            } else {
              loadingState.isInProgress = YES;
            }
          }
        }
      }
    }
  }
  if (!registered) {
    run_block_on_main(callback, nil, identityError ?: [self targetingCancellationError]);
    return;
  }
  if (queued) {
    if (recheckStability && [productCenter isUserStable]) {
      [self handlePendingRequests];
    }
    return;
  }

  if (cachedConfig) {
    dispatch_block_t deliverCached = ^{
      NSError *error;
      BOOL refetch;
      BOOL claimed = NO;
      @synchronized (productCenter) {
        BOOL canUseCache = ![productCenter isTargetingIdentityChanging] && [self loadingStateForContextKey:contextKey] == loadingState;
        refetch = canUseCache && ![self flushPropertiesForCacheGeneration:generationAtStart];
        error = canUseCache ? nil : [self targetingCancellationError];
        if (!refetch) {
          claimed = [self beginDeliveryOfActiveRequest:requestID error:&error productCenter:productCenter];
        }
      }
      if (refetch) {
        [self obtainRemoteConfigWithContextKey:contextKey expectedState:loadingState
                                    completion:^(QONRemoteConfig *fresh, NSError *error) {
          [self completeRemoteConfigWaiters:cachedWaiters remoteConfig:fresh error:error];
          completion(fresh, error);
        }];
        return;
      }
      QONRemoteConfig *result = error ? nil : cachedConfig;
      if (claimed) {
        [self completeClaimedDelivery:^{ callback(result, error); } productCenter:productCenter];
      }
      for (QONRemoteConfigCompletionHandler waiter in cachedWaiters) {
        NSError *waiterError;
        @synchronized (productCenter) {
          waiterError = error ?: (self.cacheGeneration == generationAtStart ? nil : [self targetingCancellationError]);
          [productCenter beginIdentityBoundDelivery];
        }
        [self completeClaimedDelivery:^{ waiter(waiterError ? nil : cachedConfig, waiterError); } productCenter:productCenter];
      }
    };
    run_block_on_main(deliverCached);
    return;
  }

  [self fetchRemoteConfigWithContextKey:contextKey loadingState:loadingState generation:generationAtStart completion:completion];
}

- (void)fetchRemoteConfigWithContextKey:(NSString *)contextKey loadingState:(QONRemoteConfigLoadingState *)loadingState
                            generation:(NSUInteger)generationAtStart completion:(QONRemoteConfigCompletionHandler)completion {
  __weak QONRemoteConfigManager *weakSelf = self;
  [self.userPropertiesManager forceSendProperties:^{
    if ([weakSelf.productCenterManager isTargetingIdentityChanging] || [weakSelf loadingStateForContextKey:contextKey] != loadingState) {
      [weakSelf fireRemoteConfig:nil contextKey:contextKey loadingState:loadingState error:[weakSelf targetingCancellationError]
                     generation:generationAtStart isFallback:NO completion:completion];
      return;
    }
    [weakSelf.remoteConfigService loadRemoteConfig:contextKey completion:^(QONRemoteConfig * _Nullable remoteConfig, NSError * _Nullable error) {
      if (error) {
        BOOL cancelled = [error.domain isEqualToString:NSURLErrorDomain] && error.code == NSURLErrorCancelled;
        if (!cancelled && error.shouldFireFallback) {
          [weakSelf actualizeFallbackData];
          QONRemoteConfig *remoteConfig;
          if (contextKey.length == 0) {
            remoteConfig = [weakSelf.fallbackData.remoteConfigList remoteConfigForEmptyContextKey];
          } else {
            remoteConfig = [weakSelf.fallbackData.remoteConfigList remoteConfigForContextKey:contextKey];
          }

          if (remoteConfig) {
            // The only signal a developer gets that this is not a fresh
            // targeting evaluation — a silently served bundle would let a
            // stale-config loop ship unnoticed.
            QONVERSION_LOG(@"⚠️ Serving the bundled fallback remote config (error code %ld)", (long)error.code);
            [weakSelf fireRemoteConfig:remoteConfig contextKey:contextKey loadingState:loadingState error:nil generation:generationAtStart isFallback:YES completion:completion];
          } else {
            [weakSelf fireRemoteConfig:nil contextKey:contextKey loadingState:loadingState error:error generation:generationAtStart isFallback:NO completion:completion];
          }
        } else {
          [weakSelf fireRemoteConfig:nil contextKey:contextKey loadingState:loadingState error:error generation:generationAtStart isFallback:NO completion:completion];
        }
      } else {
        [weakSelf fireRemoteConfig:remoteConfig contextKey:contextKey loadingState:loadingState error:nil generation:generationAtStart isFallback:NO completion:completion];
      }
    }];
  }];
}

- (void)fireRemoteConfig:(QONRemoteConfig *)remoteConfig contextKey:(NSString *)contextKey loadingState:(QONRemoteConfigLoadingState *)loadingState error:(NSError *)error generation:(NSUInteger)generation isFallback:(BOOL)isFallback completion:(QONRemoteConfigCompletionHandler)completion {
  if (!NSThread.isMainThread) {
    dispatch_async(dispatch_get_main_queue(), ^{
      [self fireRemoteConfig:remoteConfig contextKey:contextKey loadingState:loadingState error:error
                   generation:generation isFallback:isFallback completion:completion];
    });
    return;
  }
  NSArray<QONRemoteConfigCompletionHandler> *waiters;
  QONRemoteConfig *baseline;
  BOOL current;
  BOOL supersededTargeting;
  BOOL reissue = NO;
  BOOL reservedRetry = NO;
  NSUInteger retryGeneration = 0;
  QNProductCenterManager *productCenter = self.productCenterManager;
  @synchronized (productCenter) {
    @synchronized (self) {
      current = [self loadingStateForContextKey:contextKey] == loadingState;
      supersededTargeting = generation < self.targetingMutationGeneration;
      waiters = [loadingState.completions copy];
      [loadingState.completions removeAllObjects];
      baseline = supersededTargeting ? nil : loadingState.retryBaseline;
      loadingState.retryBaseline = nil;
      loadingState.isInProgress = NO;
      if (current && ((!error && !isFallback) || supersededTargeting)) {
        NSUInteger currentGeneration = self.cacheGeneration;
        if (generation == currentGeneration) {
          loadingState.loadedConfig = remoteConfig;
        } else if (loadingState.reissuedForGeneration != currentGeneration) {
          loadingState.reissuedForGeneration = currentGeneration;
          loadingState.retryBaseline = supersededTargeting ? nil : remoteConfig;
          reservedRetry = !loadingState.loadedConfig && [productCenter isUserStable];
          if (reservedRetry) {
            loadingState.isInProgress = YES;
            [loadingState.completions addObjectsFromArray:waiters];
            retryGeneration = currentGeneration;
          }
          reissue = YES;
        }
      }
    }
  }
  if (!current) {
    completion(nil, [self targetingCancellationError]);
    return;
  }
  if (reservedRetry) {
    [self fetchRemoteConfigWithContextKey:contextKey loadingState:loadingState generation:retryGeneration completion:completion];
    return;
  }
  if (reissue) {
    [self obtainRemoteConfigWithContextKey:contextKey expectedState:loadingState
                                completion:^(QONRemoteConfig *freshConfig, NSError *retryError) {
      [self completeRemoteConfigWaiters:waiters remoteConfig:freshConfig error:retryError];
      completion(freshConfig, retryError);
    }];
    return;
  }
  if (supersededTargeting) {
    NSError *cancellation = [self targetingCancellationError];
    [self completeRemoteConfigWaiters:waiters remoteConfig:nil error:cancellation];
    completion(nil, cancellation);
    return;
  }
  if (error) {
    BOOL cancelled = [error.domain isEqualToString:NSURLErrorDomain] && error.code == NSURLErrorCancelled;
    if (baseline && !cancelled) {
      // A failed retry of a superseded load degrades to the baseline — a
      // real user-specific evaluation seconds old — for everyone, including
      // callers who joined during the retry window.
      [self completeRemoteConfigWaiters:waiters remoteConfig:baseline error:nil];
      completion(baseline, nil);
      return;
    }
    [self completeRemoteConfigWaiters:waiters remoteConfig:nil error:error];
    completion(nil, error);
    return;
  }

  if (isFallback) {
    // The bundled fallback is a local last-resort payload, not a fresh
    // targeting evaluation — deliver it without caching so the next call
    // retries the network instead of pinning the fallback until the next
    // invalidation. No re-issue either: the network just failed. A stashed
    // retry baseline outranks the bundle: a real user-specific evaluation
    // seconds old beats shipped-in-binary defaults.
    QONRemoteConfig *result = baseline ?: remoteConfig;
    [self completeRemoteConfigWaiters:waiters remoteConfig:result error:nil];
    completion(result, nil);
    return;
  }

  [self completeRemoteConfigWaiters:waiters remoteConfig:remoteConfig error:nil];
  completion(remoteConfig, nil);
}

- (void)obtainRemoteConfigListWithContextKeys:(NSArray<NSString *> *)contextKeys includeEmptyContextKey:(BOOL)includeEmptyContextKey completion:(QONRemoteConfigListCompletionHandler)completion {
  NSMutableDictionary<NSString *, QONRemoteConfigLoadingState *> *states;
  NSUInteger identityFailureGeneration;
  @synchronized (self) {
    states = self.loadingStates;
    identityFailureGeneration = self.identityFailureGeneration;
  }
  QONRemoteConfigListRequestData *request = [[QONRemoteConfigListRequestData alloc] initWithContextKeys:contextKeys includeEmptyContextKey:includeEmptyContextKey completion:completion];
  [self loadRemoteConfigList:request states:states identityFailureGeneration:identityFailureGeneration];
}

- (void)obtainRemoteConfigList:(QONRemoteConfigListCompletionHandler)completion {
  NSMutableDictionary<NSString *, QONRemoteConfigLoadingState *> *states;
  NSUInteger identityFailureGeneration;
  @synchronized (self) {
    states = self.loadingStates;
    identityFailureGeneration = self.identityFailureGeneration;
  }
  QONRemoteConfigListRequestData *request = [[QONRemoteConfigListRequestData alloc] initWithCompletion:completion];
  [self loadRemoteConfigList:request states:states identityFailureGeneration:identityFailureGeneration];
}

- (void)loadRemoteConfigList:(QONRemoteConfigListRequestData *)request
                     states:(NSMutableDictionary<NSString *, QONRemoteConfigLoadingState *> *)states
  identityFailureGeneration:(NSUInteger)identityFailureGeneration {
  BOOL queuedRequest = states == nil;
  NSUInteger registeredFailureGeneration = 0;
  QNProductCenterManager *productCenter = self.productCenterManager;
  NSUUID *requestID = [NSUUID UUID];
  BOOL stable;
  BOOL queued = NO;
  BOOL registered = NO;
  NSError *identityError;
  NSMutableDictionary<NSString *, QONRemoteConfigLoadingState *> *requestStates;
  @synchronized (productCenter) {
    stable = [productCenter isUserStable];
    @synchronized (self) {
      if (!queuedRequest && self.identityFailureGeneration != identityFailureGeneration) {
        identityError = self.latestIdentityFailure;
      } else if (!stable) {
        if (queuedRequest) {
          return;
        }
        queued = self.loadingStates == states;
        if (queued) {
          [self.listRequests addObject:request];
        }
      } else {
        if (queuedRequest) {
          if (![self.listRequests containsObject:request]) {
            return;
          }
          [self.listRequests removeObject:request];
          requestStates = self.loadingStates;
        } else {
          requestStates = states;
        }
        registered = self.loadingStates == requestStates;
        if (registered) {
          registeredFailureGeneration = self.identityFailureGeneration;
          self.activeRequests[requestID] = [^(NSError *error) { request.completion(nil, error); } copy];
        }
      }
    }
  }
  if (identityError) {
    run_block_on_main(request.completion, nil, identityError);
    return;
  }
  if (!stable) {
    if (!queued) {
      run_block_on_main(request.completion, nil, [self targetingCancellationError]);
    } else if ([productCenter isUserStable]) {
      [self handlePendingRequests];
    }
    return;
  }

  __weak QONRemoteConfigManager *weakSelf = self;
  if (!registered) {
    run_block_on_main(request.completion, nil, [self targetingCancellationError]);
    return;
  }
  QONRemoteConfigListCompletionHandler callback = ^(QONRemoteConfigList *configs, NSError *error) {
    dispatch_block_t deliver = ^{
      [weakSelf deliverActiveRequest:requestID error:error using:^(NSError *deliveryError) {
        request.completion(deliveryError ? nil : configs, deliveryError);
      }];
    };
    run_block_on_main(deliver);
  };
  if (request.contextKeys) {
    NSMutableArray<NSString *> *keys = [request.contextKeys mutableCopy];
    if (request.includeEmptyContextKey) {
      [keys addObject:kEmptyContextKey];
    }
    NSMutableArray<QONRemoteConfig *> *configs = [NSMutableArray new];
    NSUInteger generation;
    @synchronized (self) {
      generation = self.cacheGeneration;
      if (self.loadingStates == requestStates) {
        for (NSString *key in keys) {
          QONRemoteConfig *config = requestStates[key].loadedConfig;
          if (!config) {
            break;
          }
          [configs addObject:config];
        }
      }
    }

    if (configs.count == keys.count) {
      dispatch_block_t deliverCached = ^{
        NSError *error = nil;
        BOOL refetch = NO;
        BOOL claimed = NO;
        @synchronized (productCenter) {
          if ([productCenter isTargetingIdentityChanging] || ![self usesLoadingStates:requestStates]) {
            error = [self targetingCancellationError];
          } else if (![self flushPropertiesForCacheGeneration:generation]) {
            refetch = YES;
          }
          claimed = refetch ? [self takeActiveRequest:requestID] != nil :
            [self beginDeliveryOfActiveRequest:requestID error:&error productCenter:productCenter];
        }
        if (!claimed) {
          return;
        }
        if (refetch) {
          [self loadRemoteConfigList:request states:requestStates identityFailureGeneration:registeredFailureGeneration];
        } else {
          QONRemoteConfigList *result = error ? nil : [[QONRemoteConfigList alloc] initWithRemoteConfigs:configs];
          [self completeClaimedDelivery:^{ request.completion(result, error); } productCenter:productCenter];
        }
      };
      run_block_on_main(deliverCached);
      return;
    }
  }

  [self.userPropertiesManager forceSendProperties:^{
    if ([weakSelf.productCenterManager isTargetingIdentityChanging] || ![weakSelf usesLoadingStates:requestStates]) {
      callback(nil, [weakSelf targetingCancellationError]);
      return;
    }
    QONRemoteConfigListCompletionHandler completion = [weakSelf remoteConfigListCompletionWrapper:callback contextKeys:request.contextKeys
                                                                               includeEmptyContextKey:request.includeEmptyContextKey states:requestStates];
    if (request.contextKeys) {
      [weakSelf.remoteConfigService loadRemoteConfigList:request.contextKeys includeEmptyContextKey:request.includeEmptyContextKey completion:completion];
    } else {
      [weakSelf.remoteConfigService loadRemoteConfigList:completion];
    }
  }];
}

- (BOOL)usesLoadingStates:(NSDictionary *)states {
  @synchronized (self) {
    return self.loadingStates == states;
  }
}

- (BOOL)flushPropertiesForCacheGeneration:(NSUInteger)generation {
  if (self.cacheGeneration != generation) {
    return NO;
  }
  // The flush can synchronously reenter cache invalidation before delivery.
  [self.userPropertiesManager forceSendProperties:nil];
  return self.cacheGeneration == generation;
}

- (void)attachUserToExperiment:(NSString *)experimentId groupId:(NSString *)groupId completion:(QONExperimentAttachCompletionHandler)completion {
  [self performTargetingMutation:^(QONExperimentAttachCompletionHandler reply) {
    [self.remoteConfigService attachUserToExperiment:experimentId groupId:groupId completion:reply];
  } completion:completion];
}

- (void)detachUserFromExperiment:(NSString *)experimentId completion:(QONExperimentAttachCompletionHandler)completion {
  [self performTargetingMutation:^(QONExperimentAttachCompletionHandler reply) {
    [self.remoteConfigService detachUserFromExperiment:experimentId completion:reply];
  } completion:completion];
}

- (void)attachUserToRemoteConfiguration:(NSString *)remoteConfigurationId completion:(QONRemoteConfigurationAttachCompletionHandler)completion {
  [self performTargetingMutation:^(QONExperimentAttachCompletionHandler reply) {
    [self.remoteConfigService attachUserToRemoteConfiguration:remoteConfigurationId completion:reply];
  } completion:completion];
}

- (void)detachUserFromRemoteConfiguration:(NSString *)remoteConfigurationId completion:(QONRemoteConfigurationAttachCompletionHandler)completion {
  [self performTargetingMutation:^(QONExperimentAttachCompletionHandler reply) {
    [self.remoteConfigService detachUserFromRemoteConfiguration:remoteConfigurationId completion:reply];
  } completion:completion];
}

- (void)performTargetingMutation:(void (^)(QONExperimentAttachCompletionHandler))mutation
                     completion:(QONExperimentAttachCompletionHandler)completion {
  NSUInteger generation;
  QNProductCenterManager *productCenter = self.productCenterManager;
  @synchronized (productCenter) {
    generation = productCenter.identityGeneration;
  }
  [self performTargetingMutation:mutation generation:generation completion:completion];
}

- (void)performTargetingMutation:(void (^)(QONExperimentAttachCompletionHandler))mutation
                     generation:(NSUInteger)generation completion:(QONExperimentAttachCompletionHandler)completion {
  QNProductCenterManager *productCenter = self.productCenterManager;
  @synchronized (productCenter) {
    if (generation != productCenter.identityGeneration) {
      dispatch_async(dispatch_get_main_queue(), ^{ run_block(completion, NO, [self targetingCancellationError]); });
      return;
    }
    if ([productCenter deferTargetingMutationDuringDelivery:^{
      [self performTargetingMutation:mutation generation:generation completion:completion];
    }]) {
      return;
    }
    [self invalidateLoadedConfigs];
    NSString *userID = [productCenter currentTargetingUserID];
    // The transport snapshots its UID before the identity lock is released.
    mutation(^(BOOL success, NSError *error) {
      dispatch_async(dispatch_get_main_queue(), ^{
        BOOL current;
        @synchronized (productCenter) {
          current = generation == productCenter.identityGeneration;
          BOOL sameUser = userID ? [userID isEqualToString:[productCenter currentTargetingUserID]] : current;
          if (success && sameUser) {
            [self invalidateLoadedConfigsAfterTargetingMutation:YES];
          }
          [productCenter beginIdentityBoundDelivery];
        }
        [self completeClaimedDelivery:^{
          run_block(completion, current && success, current ? error : [self targetingCancellationError]);
        } productCenter:productCenter];
      });
    });
  }
}

// An attach/detach is addressed by experiment/configuration id, and the SDK
// does not know which context key that entity serves — drop every cached
// config, not just the empty-key one, or configs under named context keys stay
// stale until the process restarts. Loading states themselves are kept so
// pending completions survive. The generation bump also stops in-flight loads
// from re-caching a pre-attach response.
- (void)invalidateLoadedConfigs {
  [self invalidateLoadedConfigsAfterTargetingMutation:NO];
}

- (void)invalidateLoadedConfigsAfterTargetingMutation:(BOOL)targetingMutation {
  QNProductCenterManager *productCenter = self.productCenterManager;
  // Use the same lock as cached delivery. Always take it before the state lock.
  @synchronized (productCenter) {
    if ([productCenter deferTargetingMutationDuringDelivery:^{
      [self invalidateLoadedConfigsAfterTargetingMutation:targetingMutation];
    }]) {
      return;
    }
    @synchronized (self) {
      self.cacheGeneration++;
      if (targetingMutation) {
        self.targetingMutationGeneration = self.cacheGeneration;
      }
      for (QONRemoteConfigLoadingState *loadingState in self.loadingStates.allValues) {
        loadingState.loadedConfig = nil;
        if (targetingMutation) {
          loadingState.retryBaseline = nil;
        }
      }
    }
  }
}

- (void)completeRemoteConfigWaiters:(NSArray<QONRemoteConfigCompletionHandler> *)waiters
                       remoteConfig:(QONRemoteConfig *)remoteConfig error:(NSError *)error {
  for (QONRemoteConfigCompletionHandler completion in waiters) {
    completion(remoteConfig, error);
  }
}

- (QONRemoteConfigLoadingState *)loadingStateForContextKey:(NSString *)contextKey {
  @synchronized (self) {
    return self.loadingStates[contextKey ?: kEmptyContextKey];
  }
}

- (QONRemoteConfigListCompletionHandler)remoteConfigListCompletionWrapper:(QONRemoteConfigListCompletionHandler)completion contextKeys:(NSArray *)contextKeys includeEmptyContextKey:(BOOL)includeEmptyContextKey states:(NSMutableDictionary<NSString *, QONRemoteConfigLoadingState *> *)localLoadingStates {
  NSUInteger generationAtStart = self.cacheGeneration;

  __block __weak QONRemoteConfigManager *weakSelf = self;
  QONRemoteConfigListCompletionHandler deliver = ^(QONRemoteConfigList *configs, NSError *error) {
    dispatch_block_t deliverOnMain = ^{
      QONRemoteConfigManager *manager = weakSelf;
      if ([manager usesLoadingStates:localLoadingStates] && generationAtStart >= manager.targetingMutationGeneration) {
        completion(configs, error);
      } else {
        completion(nil, [manager targetingCancellationError]);
      }
    };
    run_block_on_main(deliverOnMain);
  };

  return ^(QONRemoteConfigList * _Nullable remoteConfigList, NSError * _Nullable error) {
    if (error) {
      if ([error.domain isEqualToString:NSURLErrorDomain] && error.code == NSURLErrorCancelled) {
        deliver(nil, error);
        return;
      }
      [weakSelf actualizeFallbackData];
      if (weakSelf.fallbackData.remoteConfigList) {
        if (contextKeys) {
          // Filter the BUNDLED fallback list — the network list is nil here.
          NSArray<QONRemoteConfig *> *remoteConfigs = [weakSelf remoteConfigsForContextKeys:contextKeys remoteConfigList:weakSelf.fallbackData.remoteConfigList includeEmptyContextKey:includeEmptyContextKey];
          remoteConfigList = [[QONRemoteConfigList alloc] initWithRemoteConfigs:remoteConfigs];
        } else {
          remoteConfigList = [[QONRemoteConfigList alloc] initWithRemoteConfigs:weakSelf.fallbackData.remoteConfigList.remoteConfigs];
        }
        // The bundled fallback is a local last-resort payload, not a fresh
        // targeting evaluation — deliver it without caching (see the
        // single-key path), so the next call retries the network.
        QONVERSION_LOG(@"⚠️ Serving the bundled fallback remote config list (error code %ld)", (long)error.code);
        deliver(remoteConfigList, nil);
      } else {
        deliver(nil, error);
      }
      return;
    }

    @synchronized (weakSelf) {
      // Cache only when no invalidation happened while the list load was in
      // flight. The delivery check also rejects a superseded mutation result.
      if (remoteConfigList && weakSelf.loadingStates == localLoadingStates && generationAtStart == weakSelf.cacheGeneration) {
        for (QONRemoteConfig *remoteConfig in remoteConfigList.remoteConfigs) {
          NSString *contextKey = remoteConfig.source.contextKey ?: kEmptyContextKey;
          QONRemoteConfigLoadingState *loadingState = localLoadingStates[contextKey] ?: [QONRemoteConfigLoadingState new];
          loadingState.loadedConfig = remoteConfig;
          localLoadingStates[contextKey] = loadingState;
        }
      }
    }

    deliver(remoteConfigList, nil);
  };
}

- (NSArray<QONRemoteConfig *> *_Nullable)remoteConfigsForContextKeys:(NSArray *)contextKeys remoteConfigList:(QONRemoteConfigList *)remoteConfigList includeEmptyContextKey:(BOOL)includeEmptyContextKey {
  if (contextKeys.count == 0 && !includeEmptyContextKey) {
    return @[];
  }
  
  NSMutableArray *remoteConfigs = [NSMutableArray new];
  for (QONRemoteConfig *remoteConfig in remoteConfigList.remoteConfigs) {
    BOOL shouldAddCurrentRemoteConfigWithEmptyContextKey = includeEmptyContextKey && remoteConfig.source.contextKey.length == 0;
    if (shouldAddCurrentRemoteConfigWithEmptyContextKey || [contextKeys containsObject:remoteConfig.source.contextKey]) {
      [remoteConfigs addObject:remoteConfig];
    }
  }
  
  return [remoteConfigs copy];
}

- (void)actualizeFallbackData {
  self.fallbackData = self.fallbackData ?: [self.fallbackService obtainFallbackData];
}

@end
