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

// Identify the SDK's own cancellation by instance. A transport cancellation
// during an ordinary retry still permits the original evaluation.
static NSError *LogoutCancellationError(void) {
  static NSError *error;
  static dispatch_once_t onceToken;
  dispatch_once(&onceToken, ^{
    error = [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorCancelled userInfo:nil];
  });
  return error;
}

@interface QONRemoteConfigManager ()

@property (nonatomic, strong) NSMutableDictionary<NSString *, QONRemoteConfigLoadingState *> *loadingStates;
// A read waiting for identity must not join an existing load for the old
// user, even when both requests use the same context key.
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSMutableArray<QONRemoteConfigCompletionHandler> *> *pendingSingles;
@property (nonatomic, strong) NSMutableArray<QONRemoteConfigListRequestData *> *listRequests;
@property (nonatomic, strong) QONFallbackObject *fallbackData;

// Bumped on every cache invalidation (attach/detach, user change). Loads
// capture it when they start and skip the cache write if it moved — an
// in-flight response evaluated before the invalidating event must not be
// re-cached as fresh. Completions are still delivered either way.
@property (atomic, assign) NSUInteger cacheGeneration;
@property (nonatomic, assign) NSUInteger requestSequence;
@property (nonatomic, assign) NSUInteger userChangeAttempt;
@property (nonatomic, strong, nullable) NSError *userChangeError;

@end

@implementation QONRemoteConfigManager

- (instancetype)init {
  self = [super init];
  
  if (self) {
    _remoteConfigService = [QONRemoteConfigService new];
    _loadingStates = [NSMutableDictionary new];
    _pendingSingles = [NSMutableDictionary new];
    _listRequests = [NSMutableArray new];
    _fallbackService = [QONFallbackService new];
  }
  
  return self;
}

- (void)handlePendingRequests {
  NSArray<QONRemoteConfigListRequestData *> *requestsToSend;
  NSDictionary<NSString *, NSArray<QONRemoteConfigCompletionHandler> *> *singles;
  @synchronized (self) {
    singles = self.pendingSingles;
    self.pendingSingles = [NSMutableDictionary new];
    requestsToSend = [self.listRequests copy];
    [self.listRequests removeAllObjects];
  }

  for (NSString *key in singles) {
    NSArray *callbacks = singles[key];
    [self obtainRemoteConfigWithContextKey:key completion:^(QONRemoteConfig *config, NSError *error) {
      for (QONRemoteConfigCompletionHandler callback in callbacks) {
        callback(config, error);
      }
    }];
  }
  for (QONRemoteConfigListRequestData *listRequest in requestsToSend) {
    if (listRequest.contextKeys) {
      [self obtainRemoteConfigListWithContextKeys:listRequest.contextKeys includeEmptyContextKey:listRequest.includeEmptyContextKey completion:listRequest.completion];
    } else {
      [self obtainRemoteConfigList:listRequest.completion];
    }
  }
}

- (void)clearUserChangeError {
  @synchronized (self) {
    self.userChangeError = nil;
  }
}

// Read under the queue lock. An unrelated launch can also make the
// user unstable, but it must never replay a previous identify error.
- (NSError *)pendingUserChangeError {
  return [self.productCenterManager hasPendingIdentity] ? self.userChangeError : nil;
}

- (NSUInteger)beginUserChange {
  @synchronized (self) {
    return ++_userChangeAttempt;
  }
}

// Called under the queue lock. The returned delivery owns both snapshots
// and must run outside the lock, after the transition is complete.
- (dispatch_block_t)takePendingReadsWithError:(NSError *)error {
  NSMutableArray<QONRemoteConfigCompletionHandler> *singles = [NSMutableArray new];
  for (NSArray *callbacks in self.pendingSingles.allValues) {
    [singles addObjectsFromArray:callbacks];
  }
  [self.pendingSingles removeAllObjects];
  for (QONRemoteConfigLoadingState *state in self.loadingStates.allValues) {
    state.retryBaseline = nil;
    [singles addObjectsFromArray:state.completions];
    [state.completions removeAllObjects];
  }
  NSArray<QONRemoteConfigListRequestData *> *lists = [self.listRequests copy];
  [self.listRequests removeAllObjects];
  return ^{
    for (QONRemoteConfigCompletionHandler completion in singles) {
      completion(nil, error);
    }
    for (QONRemoteConfigListRequestData *request in lists) {
      request.completion(nil, error);
    }
  };
}

- (dispatch_block_t)prepareForLogout {
  @synchronized (self) {
    ++_userChangeAttempt;
    self.userChangeError = nil;
    dispatch_block_t cancel = [self takePendingReadsWithError:LogoutCancellationError()];
    [self userHasBeenChanged];
    return cancel;
  }
}

- (void)userChangingRequestFailedWithError:(NSError *)error {
  NSUInteger attempt;
  @synchronized (self) {
    attempt = self.userChangeAttempt;
  }
  [self userChangingRequestFailedWithError:error attempt:attempt];
}

- (void)userChangingRequestFailedWithError:(NSError *)error attempt:(NSUInteger)attempt {
  dispatch_block_t deliver;
  @synchronized (self) {
    if (attempt != self.userChangeAttempt) {
      return;
    }
    // A failed identify leaves the identity pending for retry. A subsequent
    // read has no outstanding request to wait for until the next attempt.
    self.userChangeError = [self.productCenterManager hasPendingIdentity] ? error : nil;
    deliver = [self takePendingReadsWithError:error];
  }
  deliver();
}

// Public cache invalidation seam (DEV-1236 B4). Deliberately synchronous on
// the caller thread: handlePendingRequests is synchronous too, and the
// same-uid identify path relies on the invalidate-then-replay order — hopping
// only this call to the main queue would let the replay hit a still-warm
// cache and orphan queued completions.
- (void)invalidateRemoteConfigsCache {
  [self invalidateLoadedConfigs];
}

- (void)userHasBeenChanged {
  @synchronized (self) {
    [self bumpCacheGeneration];
    self.loadingStates = [NSMutableDictionary new];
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

// Number network loads after the properties flush, immediately before dispatch.
// A late response can still populate keys the newer request did not return.
- (NSUInteger)nextRequest {
  @synchronized (self) {
    return ++_requestSequence;
  }
}

// Called under the manager lock. Never suppress the request's own completion.
- (void)cacheConfig:(QONRemoteConfig *)config inState:(QONRemoteConfigLoadingState *)state request:(NSUInteger)request {
  if (request >= state.lastCachedRequest) {
    state.loadedConfig = config;
    state.lastCachedRequest = request;
  }
}

- (void)obtainRemoteConfigWithContextKey:(NSString * _Nullable)contextKey completion:(QONRemoteConfigCompletionHandler)completion {
  QONRemoteConfigLoadingState *loadingState = nil;
  NSError *identityError = nil;
  @synchronized (self) {
    NSString *key = contextKey ?: kEmptyContextKey;
    if (![self.productCenterManager isUserStable]) {
      identityError = [self pendingUserChangeError];
      if (!identityError) {
        if (!self.pendingSingles[key]) {
          self.pendingSingles[key] = [NSMutableArray new];
        }
        [self.pendingSingles[key] addObject:completion];
        return;
      }
    } else {
      loadingState = self.loadingStates[key];
      if (!loadingState) {
        loadingState = [QONRemoteConfigLoadingState new];
        self.loadingStates[key] = loadingState;
      }
      if (loadingState.isInProgress) {
        [loadingState.completions addObject:completion];
        return;
      }
    }
  }
  if (identityError) {
    completion(nil, identityError);
    return;
  }

  if (loadingState.loadedConfig) {
    // The cached config is served as is, but properties set right before this
    // call must still reach the server — otherwise a cache hit swallows both
    // the property flush and the request.
    [self.userPropertiesManager forceSendProperties:nil];
    QONRemoteConfig *cachedConfig = loadingState.loadedConfig;
    // A retry resolved by a warm cache consumes its stashed baseline — a
    // leftover stash must not resurface on a later, unrelated failure.
    loadingState.retryBaseline = nil;
    // Queued completions can be stranded on a warm state (e.g. a list load
    // re-caches a key whose superseded single-key load was re-issued, or a
    // completion queued while the user was unstable meets a warm cache on
    // replay) — drain them together with the direct caller, or they never
    // fire at all.
    [self executeRemoteConfigCompletionsForState:loadingState remoteConfig:cachedConfig error:nil];
    return completion(cachedConfig, nil);
  }
  
  loadingState.isInProgress = YES;
  NSUInteger generationAtStart = self.cacheGeneration;

  __block __weak QONRemoteConfigManager *weakSelf = self;

  [self.userPropertiesManager forceSendProperties:^{
    NSUInteger request = [weakSelf nextRequest];
    [weakSelf.remoteConfigService loadRemoteConfig:contextKey completion:^(QONRemoteConfig * _Nullable remoteConfig, NSError * _Nullable error) {
      loadingState.isInProgress = NO;
      if (error) {
        if (error.shouldFireFallback) {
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
            [weakSelf fireRemoteConfig:remoteConfig contextKey:contextKey loadingState:loadingState error:nil generation:generationAtStart request:request isFallback:YES completion:completion];
          } else {
            [weakSelf fireRemoteConfig:nil contextKey:contextKey loadingState:loadingState error:error generation:generationAtStart request:request isFallback:NO completion:completion];
          }
        } else {
          [weakSelf fireRemoteConfig:nil contextKey:contextKey loadingState:loadingState error:error generation:generationAtStart request:request isFallback:NO completion:completion];
        }
      } else {
        [weakSelf fireRemoteConfig:remoteConfig contextKey:contextKey loadingState:loadingState error:nil generation:generationAtStart request:request isFallback:NO completion:completion];
      }
    }];
  }];
}

- (void)fireRemoteConfig:(QONRemoteConfig *)remoteConfig contextKey:(NSString *)contextKey loadingState:(QONRemoteConfigLoadingState *)loadingState error:(NSError *)error generation:(NSUInteger)generation request:(NSUInteger)request isFallback:(BOOL)isFallback completion:(QONRemoteConfigCompletionHandler)completion {
  if (error) {
    QONRemoteConfig *baseline = loadingState.retryBaseline;
    loadingState.retryBaseline = nil;
    if (baseline) {
      // A failed retry of a superseded load degrades to the baseline — a
      // real user-specific evaluation seconds old — for everyone, including
      // callers who joined during the retry window.
      [self executeRemoteConfigCompletionsForState:loadingState remoteConfig:baseline error:nil];
      completion(baseline, nil);
      return;
    }
    [self executeRemoteConfigCompletionsForState:loadingState remoteConfig:nil error:error];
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
    [self executeRemoteConfigCompletionsForState:loadingState remoteConfig:result error:nil];
    completion(result, nil);
    return;
  }

  // A successful (or delivered-as-is) response supersedes any stashed baseline.
  loadingState.retryBaseline = nil;
  NSUInteger currentGeneration;
  @synchronized (self) {
    currentGeneration = self.cacheGeneration;
    if (generation == currentGeneration) {
      [self cacheConfig:remoteConfig inState:loadingState request:request];
    }
  }
  if (generation != currentGeneration &&
      [self loadingStateForContextKey:contextKey] == loadingState &&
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
    NSArray<QONRemoteConfigCompletionHandler> *waiters = [self takeCompletions:loadingState];
    QONRemoteConfig *baseline = remoteConfig;
    QONRemoteConfigCompletionHandler deliverToAll = ^(QONRemoteConfig * _Nullable freshConfig, NSError * _Nullable retryError) {
      // A retry queued across logout must not revive the old user's baseline.
      BOOL cancelled = retryError && retryError == LogoutCancellationError();
      QONRemoteConfig *result = cancelled ? nil : (freshConfig ?: baseline);
      NSError *errorToDeliver = cancelled ? retryError : nil;
      for (QONRemoteConfigCompletionHandler waiter in waiters) {
        waiter(result, errorToDeliver);
      }
      completion(result, errorToDeliver);
    };
    [self obtainRemoteConfigWithContextKey:contextKey completion:deliverToAll];
    return;
  }
  [self executeRemoteConfigCompletionsForState:loadingState remoteConfig:remoteConfig error:nil];
  completion(remoteConfig, nil);
}

- (BOOL)deferListIfNeeded:(QONRemoteConfigListRequestData *)request {
  NSError *error;
  @synchronized (self) {
    if ([self.productCenterManager isUserStable]) {
      return NO;
    }
    error = [self pendingUserChangeError];
    if (!error) {
      [self.listRequests addObject:request];
      return YES;
    }
  }
  request.completion(nil, error);
  return YES;
}

- (void)obtainRemoteConfigListWithContextKeys:(NSArray<NSString *> *)contextKeys includeEmptyContextKey:(BOOL)includeEmptyContextKey completion:(QONRemoteConfigListCompletionHandler)completion {
  NSMutableArray *allKeys = [contextKeys mutableCopy];
  if (includeEmptyContextKey) {
    [allKeys addObject:kEmptyContextKey];
  }
  NSMutableArray<QONRemoteConfig *> *configs = [NSMutableArray new];
  for (NSString *contextKey in allKeys) {
    QONRemoteConfigLoadingState *loadingState = [self loadingStateForContextKey:contextKey];
    if (loadingState && loadingState.loadedConfig) {
      [configs addObject:loadingState.loadedConfig];
    } else {
      break;
    }
  }

  if (configs.count == allKeys.count) {
    // Same as the single-key cache hit: serve the cached list, but flush
    // pending properties so they are not swallowed by the hit. Gated on user
    // stability (parity with the single-key path, which checks stability before
    // its cache hit) so the flush cannot POST mid-identify to a switching uid.
    if ([self.productCenterManager isUserStable]) {
      [self.userPropertiesManager forceSendProperties:nil];
    }
    QONRemoteConfigList *remoteConfigList = [[QONRemoteConfigList alloc] initWithRemoteConfigs:configs];
    return completion(remoteConfigList, nil);
  }

  QONRemoteConfigListRequestData *requestData = [[QONRemoteConfigListRequestData alloc] initWithContextKeys:contextKeys includeEmptyContextKey:includeEmptyContextKey completion:completion];
  if ([self deferListIfNeeded:requestData]) {
    return;
  }

  __block __weak QONRemoteConfigManager *weakSelf = self;
  
  [self.userPropertiesManager forceSendProperties:^{
    QONRemoteConfigListCompletionHandler completionWrapper = [weakSelf remoteConfigListCompletionWrapper:completion contextKeys:contextKeys includeEmptyContextKey:includeEmptyContextKey];
    [weakSelf.remoteConfigService loadRemoteConfigList:contextKeys includeEmptyContextKey:includeEmptyContextKey completion:completionWrapper];
  }];
}

- (void)obtainRemoteConfigList:(QONRemoteConfigListCompletionHandler)completion {
  QONRemoteConfigListRequestData *requestData = [[QONRemoteConfigListRequestData alloc] initWithCompletion:completion];
  if ([self deferListIfNeeded:requestData]) {
    return;
  }

  __block __weak QONRemoteConfigManager *weakSelf = self;
  
  [self.userPropertiesManager forceSendProperties:^{
    QONRemoteConfigListCompletionHandler completionWrapper = [weakSelf remoteConfigListCompletionWrapper:completion contextKeys:nil includeEmptyContextKey:YES];
    [weakSelf.remoteConfigService loadRemoteConfigList:completionWrapper];
  }];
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
  @synchronized (self) {
    [self bumpCacheGeneration];
    for (QONRemoteConfigLoadingState *loadingState in self.loadingStates.allValues) {
      loadingState.loadedConfig = nil;
    }
  }
}

- (NSArray<QONRemoteConfigCompletionHandler> *)takeCompletions:(QONRemoteConfigLoadingState *)state {
  @synchronized (self) {
    NSArray *completions = [state.completions copy];
    [state.completions removeAllObjects];
    return completions;
  }
}

// A late load may only drain its own state. The same key can already
// belong to a different user in the current map.
- (void)executeRemoteConfigCompletionsForState:(QONRemoteConfigLoadingState *)state remoteConfig:(QONRemoteConfig *)remoteConfig error:(NSError *)error {
  NSArray *completions = [self takeCompletions:state];
  for (QONRemoteConfigCompletionHandler completion in completions) {
    completion(remoteConfig, error);
  }
}

- (QONRemoteConfigLoadingState *)loadingStateForContextKey:(NSString *)contextKey {
  NSString *key = contextKey ?: kEmptyContextKey;
  @synchronized (self) {
    return self.loadingStates[key];
  }
}

- (QONRemoteConfigListCompletionHandler)remoteConfigListCompletionWrapper:(QONRemoteConfigListCompletionHandler)completion contextKeys:(NSArray *)contextKeys includeEmptyContextKey:(BOOL)includeEmptyContextKey {
  NSUInteger request = [self nextRequest];
  NSMutableDictionary<NSString *, QONRemoteConfigLoadingState *> *localLoadingStates = self.loadingStates;
  NSUInteger generationAtStart = self.cacheGeneration;

  __block __weak QONRemoteConfigManager *weakSelf = self;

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
        completion(remoteConfigList, nil);
      } else {
        completion(nil, error);
      }
      return;
    }

    QONRemoteConfigManager *manager = weakSelf;
    @synchronized (manager) {
      if (remoteConfigList && manager && generationAtStart == manager.cacheGeneration) {
        for (QONRemoteConfig *remoteConfig in remoteConfigList.remoteConfigs) {
          NSString *contextKey = remoteConfig.source.contextKey ?: kEmptyContextKey;
          QONRemoteConfigLoadingState *state = localLoadingStates[contextKey] ?: [QONRemoteConfigLoadingState new];
          [manager cacheConfig:remoteConfig inState:state request:request];
          localLoadingStates[contextKey] = state;
        }
      }
    }

    completion(remoteConfigList, nil);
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
