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

// Bumped on every cache invalidation (attach/detach, user change). Loads
// capture it when they start and skip the cache write if it moved — an
// in-flight response evaluated before the invalidating event must not be
// re-cached as fresh. Completions are still delivered either way.
@property (atomic, assign) NSUInteger cacheGeneration;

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
  NSArray<NSString *> *keys;
  @synchronized (self) {
    keys = self.loadingStates.allKeys;
  }
  for (NSString *contextKey in keys) {
    QONRemoteConfigLoadingState *loadingState = [self loadingStateForContextKey:contextKey];
    if (loadingState && loadingState.completions.count > 0) {
      [self obtainRemoteConfigWithContextKey:contextKey
                                  completion:^(QONRemoteConfig * _Nullable remoteConfig, NSError * _Nullable error) {}];
    }
  }

  NSArray<QONRemoteConfigListRequestData *> *requestsToSend;
  NSMutableDictionary<NSString *, QONRemoteConfigLoadingState *> *states;
  @synchronized (self) {
    requestsToSend = [self.listRequests copy];
    [self.listRequests removeAllObjects];
    states = self.loadingStates;
  }

  for (QONRemoteConfigListRequestData *listRequest in requestsToSend) {
    [self loadRemoteConfigList:listRequest states:states];
  }
}

- (void)userChangingRequestFailedWithError:(NSError *)error {
  for (NSString *contextKey in self.loadingStates) {
    QONRemoteConfigLoadingState *loadingState = [self loadingStateForContextKey:contextKey];
    if (loadingState) {
      // The only drain that bypasses fireRemoteConfig — consume the retry
      // stash here too, or a leftover masks a later unrelated failure as a
      // stale success. Cleared before the drain so a re-entrant path cannot
      // re-read it.
      loadingState.retryBaseline = nil;
      [self executeRemoteConfigCompletionsWithLoadingState:loadingState remoteConfig:nil error:error];
    }
  }
}

// Public cache invalidation seam (DEV-1236 B4). Deliberately synchronous on
// the caller thread: handlePendingRequests is synchronous too, and the
// same-uid identify path relies on the invalidate-then-replay order — hopping
// only this call to the main queue would let the replay hit a still-warm
// cache and orphan queued completions. The generation bump is taken under the
// lock; the loadingStates sweep shares the manager's pre-existing
// unsynchronized access pattern (same as handlePendingRequests).
- (void)invalidateRemoteConfigsCache {
  [self invalidateLoadedConfigs];
}

- (void)userHasBeenChanged {
  NSArray<QONRemoteConfigCancellationHandler> *cancelled;
  NSArray<QONRemoteConfigListRequestData *> *cancelledLists = nil;
  @synchronized (self) {
    self.cacheGeneration++;
    cancelled = self.activeRequests.allValues;
    [self.activeRequests removeAllObjects];
    for (QONRemoteConfigLoadingState *state in self.loadingStates.allValues) {
      [state.completions removeAllObjects];
    }
    self.loadingStates = [NSMutableDictionary new];
    cancelledLists = [self.listRequests copy];
    [self.listRequests removeAllObjects];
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

- (BOOL)takeActiveRequest:(NSUUID *)requestID {
  @synchronized (self) {
    BOOL active = self.activeRequests[requestID] != nil;
    [self.activeRequests removeObjectForKey:requestID];
    return active;
  }
}

// The increment is a read-modify-write: user changes fire from network
// callback threads while attach/detach invalidations run on the caller
// thread, so it is taken under the lock to avoid losing a bump.
- (void)bumpCacheGeneration {
  @synchronized (self) {
    self.cacheGeneration += 1;
  }
}

- (void)obtainRemoteConfigWithContextKey:(NSString * _Nullable)contextKey completion:(QONRemoteConfigCompletionHandler)callback {
  QONRemoteConfigLoadingState *loadingState;
  NSUUID *requestID = [NSUUID UUID];
  @synchronized (self) {
    loadingState = [self loadingStateForContextKey:contextKey];
    if (!loadingState) {
      loadingState = [QONRemoteConfigLoadingState new];
      self.loadingStates[contextKey ?: kEmptyContextKey] = loadingState;
    }
    self.activeRequests[requestID] = [^(NSError *error) { callback(nil, error); } copy];
  }

  __weak QONRemoteConfigManager *weakSelf = self;
  __weak QONRemoteConfigLoadingState *weakState = loadingState;
  QONRemoteConfigCompletionHandler completion = ^(QONRemoteConfig *config, NSError *error) {
    if (![weakSelf takeActiveRequest:requestID]) {
      return;
    }
    QONRemoteConfigLoadingState *state = weakState;
    if (state && [weakSelf loadingStateForContextKey:contextKey] == state) {
      callback(config, error);
    } else {
      callback(nil, [weakSelf targetingCancellationError]);
    }
  };
  BOOL isUserStable = [self.productCenterManager isUserStable];
  BOOL current;
  BOOL queued = NO;
  BOOL recheckStability = NO;
  QONRemoteConfig *cachedConfig;
  NSUInteger generationAtStart;
  @synchronized (self) {
    generationAtStart = self.cacheGeneration;
    current = [self loadingStateForContextKey:contextKey] == loadingState;
    if (current) {
      queued = !isUserStable || loadingState.isInProgress;
      if (queued) {
        recheckStability = !isUserStable && !loadingState.isInProgress;
        [loadingState.completions addObject:completion];
      } else {
        cachedConfig = loadingState.loadedConfig;
        if (!cachedConfig) {
          loadingState.isInProgress = YES;
        }
      }
    }
  }
  if (queued) {
    if (recheckStability && [self.productCenterManager isUserStable]) {
      [self handlePendingRequests];
    }
    return;
  }
  if (!current) {
    completion(nil, [self targetingCancellationError]);
    return;
  }

  if (cachedConfig) {
    // The cached config is served as is, but properties set right before this
    // call must still reach the server — otherwise a cache hit swallows both
    // the property flush and the request.
    [self.userPropertiesManager forceSendProperties:nil];
    // A retry resolved by a warm cache consumes its stashed baseline — a
    // leftover stash must not resurface on a later, unrelated failure.
    loadingState.retryBaseline = nil;
    // Queued completions can be stranded on a warm state (e.g. a list load
    // re-caches a key whose superseded single-key load was re-issued, or a
    // completion queued while the user was unstable meets a warm cache on
    // replay) — drain them together with the direct caller, or they never
    // fire at all.
    [self executeRemoteConfigCompletionsWithLoadingState:loadingState remoteConfig:cachedConfig error:nil];
    return completion(cachedConfig, nil);
  }
  
  [self.userPropertiesManager forceSendProperties:^{
    if ([weakSelf loadingStateForContextKey:contextKey] != loadingState) {
      completion(nil, [weakSelf targetingCancellationError]);
      return;
    }
    [weakSelf.remoteConfigService loadRemoteConfig:contextKey completion:^(QONRemoteConfig * _Nullable remoteConfig, NSError * _Nullable error) {
      @synchronized (weakSelf) {
        loadingState.isInProgress = NO;
      }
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
            QONVERSION_LOG(@"⚠️ Serving the bundled fallback remote config for context key '%@' — not a fresh targeting evaluation (%@)", contextKey ?: @"", error.localizedDescription);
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
  if ([self loadingStateForContextKey:contextKey] != loadingState) {
    completion(nil, [self targetingCancellationError]);
    return;
  }
  if (error) {
    QONRemoteConfig *baseline = loadingState.retryBaseline;
    loadingState.retryBaseline = nil;
    BOOL cancelled = [error.domain isEqualToString:NSURLErrorDomain] && error.code == NSURLErrorCancelled;
    if (baseline && !cancelled) {
      // A failed retry of a superseded load degrades to the baseline — a
      // real user-specific evaluation seconds old — for everyone, including
      // callers who joined during the retry window.
      [self executeRemoteConfigCompletionsWithLoadingState:loadingState remoteConfig:baseline error:nil];
      completion(baseline, nil);
      return;
    }
    [self executeRemoteConfigCompletionsWithLoadingState:loadingState remoteConfig:nil error:error];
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
    QONRemoteConfig *baseline = loadingState.retryBaseline;
    loadingState.retryBaseline = nil;
    QONRemoteConfig *result = baseline ?: remoteConfig;
    [self executeRemoteConfigCompletionsWithLoadingState:loadingState remoteConfig:result error:nil];
    completion(result, nil);
    return;
  }

  // A successful (or delivered-as-is) response supersedes any stashed baseline.
  loadingState.retryBaseline = nil;
  NSUInteger currentGeneration = self.cacheGeneration;
  if (generation == currentGeneration) {
    // Cache only when no invalidation happened while the load was in flight —
    // a superseded evaluation must not be re-cached as fresh.
    loadingState.loadedConfig = remoteConfig;
  } else if ([self loadingStateForContextKey:contextKey] == loadingState &&
             loadingState.reissuedForGeneration != currentGeneration) {
    // The cache was invalidated while this load was in flight, so this
    // evaluation is already superseded. Re-issue the load once so the waiters
    // receive a fresh evaluation instead of the stale one. The state must
    // still be live: a user switch replaces the map, and an orphaned state
    // must not fire a request nobody awaits. Unlike Android, the initiating
    // caller's completion is NOT queued in loadingState.completions — it is
    // the `completion` argument here — so the re-issue is not gated on
    // completions.count. The queued waiters are snapshotted and carried
    // through the retry together with the direct completion, keeping the
    // superseded (but valid) evaluation as a baseline: a failed retry
    // degrades to the baseline instead of surfacing an error where the
    // caller previously received a success. The generation cap guards a
    // concurrent re-entry; the retry count is bounded structurally — one
    // load, hence one superseded response, per invalidation.
    loadingState.reissuedForGeneration = currentGeneration;
    // The stash makes the never-worse guarantee uniform: the retry's failure
    // handlers prefer it over both the error and the bundled fallback,
    // reaching late joiners queued during the retry window too.
    loadingState.retryBaseline = remoteConfig;
    NSArray<QONRemoteConfigCompletionHandler> *waiters;
    @synchronized (self) {
      waiters = [loadingState.completions copy];
      [loadingState.completions removeAllObjects];
    }
    QONRemoteConfig *baseline = remoteConfig;
    QONRemoteConfigCompletionHandler deliverToAll = ^(QONRemoteConfig * _Nullable freshConfig, NSError * _Nullable retryError) {
      if ([retryError.domain isEqualToString:NSURLErrorDomain] && retryError.code == NSURLErrorCancelled) {
        for (QONRemoteConfigCompletionHandler waiter in waiters) {
          waiter(nil, retryError);
        }
        completion(nil, retryError);
        return;
      }
      QONRemoteConfig *result = freshConfig ?: baseline;
      for (QONRemoteConfigCompletionHandler waiter in waiters) {
        waiter(result, nil);
      }
      completion(result, nil);
    };
    [self obtainRemoteConfigWithContextKey:contextKey completion:deliverToAll];
    return;
  }
  [self executeRemoteConfigCompletionsWithLoadingState:loadingState remoteConfig:remoteConfig error:nil];
  completion(remoteConfig, nil);
}

- (void)obtainRemoteConfigListWithContextKeys:(NSArray<NSString *> *)contextKeys includeEmptyContextKey:(BOOL)includeEmptyContextKey completion:(QONRemoteConfigListCompletionHandler)completion {
  NSMutableDictionary<NSString *, QONRemoteConfigLoadingState *> *states;
  @synchronized (self) {
    states = self.loadingStates;
  }
  QONRemoteConfigListRequestData *request = [[QONRemoteConfigListRequestData alloc] initWithContextKeys:contextKeys includeEmptyContextKey:includeEmptyContextKey completion:completion];
  [self loadRemoteConfigList:request states:states];
}

- (void)obtainRemoteConfigList:(QONRemoteConfigListCompletionHandler)completion {
  NSMutableDictionary<NSString *, QONRemoteConfigLoadingState *> *states;
  @synchronized (self) {
    states = self.loadingStates;
  }
  QONRemoteConfigListRequestData *request = [[QONRemoteConfigListRequestData alloc] initWithCompletion:completion];
  [self loadRemoteConfigList:request states:states];
}

- (void)loadRemoteConfigList:(QONRemoteConfigListRequestData *)request states:(NSMutableDictionary<NSString *, QONRemoteConfigLoadingState *> *)states {
  if (![self usesLoadingStates:states]) {
    request.completion(nil, [self targetingCancellationError]);
    return;
  }
  if (request.contextKeys) {
    NSMutableArray<NSString *> *keys = [request.contextKeys mutableCopy];
    if (request.includeEmptyContextKey) {
      [keys addObject:kEmptyContextKey];
    }
    NSMutableArray<QONRemoteConfig *> *configs = [NSMutableArray new];
    @synchronized (self) {
      if (self.loadingStates == states) {
        for (NSString *key in keys) {
          QONRemoteConfig *config = states[key].loadedConfig;
          if (!config) {
            break;
          }
          [configs addObject:config];
        }
      }
    }

    if (configs.count == keys.count) {
      if ([self.productCenterManager isUserStable]) {
        [self.userPropertiesManager forceSendProperties:nil];
      }
      if ([self usesLoadingStates:states]) {
        request.completion([[QONRemoteConfigList alloc] initWithRemoteConfigs:configs], nil);
      } else {
        request.completion(nil, [self targetingCancellationError]);
      }
      return;
    }
  }
  if (![self.productCenterManager isUserStable]) {
    BOOL queued;
    @synchronized (self) {
      queued = self.loadingStates == states;
      if (queued) {
        [self.listRequests addObject:request];
      }
    }
    if (!queued) {
      request.completion(nil, [self targetingCancellationError]);
    } else if ([self.productCenterManager isUserStable]) {
      [self handlePendingRequests];
    }
    return;
  }

  __weak QONRemoteConfigManager *weakSelf = self;
  NSUUID *requestID = [NSUUID UUID];
  BOOL registered;
  @synchronized (self) {
    registered = self.loadingStates == states;
    if (registered) {
      self.activeRequests[requestID] = [^(NSError *error) { request.completion(nil, error); } copy];
    }
  }
  if (!registered) {
    request.completion(nil, [self targetingCancellationError]);
    return;
  }
  QONRemoteConfigListCompletionHandler callback = ^(QONRemoteConfigList *configs, NSError *error) {
    if ([weakSelf takeActiveRequest:requestID]) {
      request.completion(configs, error);
    }
  };
  QONRemoteConfigListCompletionHandler completion = [self remoteConfigListCompletionWrapper:callback contextKeys:request.contextKeys includeEmptyContextKey:request.includeEmptyContextKey states:states];
  [self.userPropertiesManager forceSendProperties:^{
    if (![weakSelf usesLoadingStates:states]) {
      callback(nil, [weakSelf targetingCancellationError]);
      return;
    }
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

- (void)attachUserToExperiment:(NSString *)experimentId groupId:(NSString *)groupId completion:(QONExperimentAttachCompletionHandler)completion {
  [self invalidateLoadedConfigs];
  [self.remoteConfigService attachUserToExperiment:experimentId groupId:groupId completion:completion];
}

- (void)detachUserFromExperiment:(NSString *)experimentId completion:(QONExperimentAttachCompletionHandler)completion {
  [self invalidateLoadedConfigs];
  [self.remoteConfigService detachUserFromExperiment:experimentId completion:completion];
}

- (void)attachUserToRemoteConfiguration:(NSString *)remoteConfigurationId completion:(QONRemoteConfigurationAttachCompletionHandler)completion {
  [self invalidateLoadedConfigs];
  [self.remoteConfigService attachUserToRemoteConfiguration:remoteConfigurationId completion:completion];
}

- (void)detachUserFromRemoteConfiguration:(NSString *)remoteConfigurationId completion:(QONRemoteConfigurationAttachCompletionHandler)completion {
  [self invalidateLoadedConfigs];
  [self.remoteConfigService detachUserFromRemoteConfiguration:remoteConfigurationId completion:completion];
}

// An attach/detach is addressed by experiment/configuration id, and the SDK
// does not know which context key that entity serves — drop every cached
// config, not just the empty-key one, or configs under named context keys stay
// stale until the process restarts. Loading states themselves are kept so
// pending completions survive. The generation bump also stops in-flight loads
// from re-caching a pre-attach response.
- (void)invalidateLoadedConfigs {
  [self bumpCacheGeneration];
  for (QONRemoteConfigLoadingState *loadingState in self.loadingStates.allValues) {
    loadingState.loadedConfig = nil;
  }
}

- (void)executeRemoteConfigCompletionsWithLoadingState:(QONRemoteConfigLoadingState *)loadingState remoteConfig:(QONRemoteConfig *)remoteConfig error:(NSError *)error {
  NSArray<QONRemoteConfigCompletionHandler> *completions;
  @synchronized (self) {
    completions = [loadingState.completions copy];
    [loadingState.completions removeAllObjects];
  }
  for (QONRemoteConfigCompletionHandler completion in completions) {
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
    if ([weakSelf usesLoadingStates:localLoadingStates]) {
      completion(configs, error);
    } else {
      completion(nil, [weakSelf targetingCancellationError]);
    }
  };

  return ^(QONRemoteConfigList * _Nullable remoteConfigList, NSError * _Nullable error) {
    if (error) {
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
        QONVERSION_LOG(@"⚠️ Serving the bundled fallback remote config list — not a fresh targeting evaluation (%@)", error.localizedDescription);
        deliver(remoteConfigList, nil);
      } else {
        deliver(nil, error);
      }
      return;
    }

    @synchronized (weakSelf) {
      // Cache only when no invalidation happened while the list load was in
      // flight — pre-attach evaluations must not be re-cached as fresh. The
      // list is still delivered below either way.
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
