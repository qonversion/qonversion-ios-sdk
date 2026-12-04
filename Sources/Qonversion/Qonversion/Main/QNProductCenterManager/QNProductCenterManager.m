#import "QNProductCenterManager.h"
#import "QNUserDefaultsStorage.h"
#import "QNStoreKitService.h"
#import "QNAPIClient.h"
#import "QNMapper.h"
#import "QONLaunchResult.h"
#import "QNMapperObject.h"
#import "QONProduct.h"
#import "QONErrors.h"
#import "QONEntitlementsUpdateListener.h"
#import "QONDeferredPurchasesListener.h"
#import "QONEntitlementsUpdateListenerAdapter.h"
#import "QONPromoPurchasesDelegate.h"
#import "QONOfferings.h"
#import "QONOffering.h"
#import "QONIntroEligibility.h"
#import "QNServicesAssembly.h"
#import "QNIdentityManagerInterface.h"
#import "QNUserInfoServiceInterface.h"
#import "QNDevice.h"
#import "QNInternalConstants.h"
#import "QONUser+Protected.h"
#import "QONStoreKit2PurchaseModel.h"
#import "QONFallbackService.h"
#import "QONFallbackObject.h"
#import "QONPromotionalOffer.h"
#import "QONPurchaseOptions.h"
#import "QONPurchaseResult+Protected.h"
#import <StoreKit/StoreKit.h>
#import "QONRequestTrigger.h"



static NSString * const kLaunchResult = @"qonversion.launch.result";
static NSString * const kLaunchResultTimeStamp = @"qonversion.launch.result.timestamp";
static NSString * const kUserDefaultsSuiteName = @"qonversion.product-center.suite";

@interface QNProductCenterManager() <QNStoreKitServiceDelegate>

@property (nonatomic, strong) id<QONDeferredPurchasesListener> deferredPurchasesListener;
@property (nonatomic, weak) id<QONPromoPurchasesDelegate> promoPurchasesDelegate;

@property (nonatomic, strong) QNStoreKitService *storeKitService;
@property (nonatomic, strong) id<QNLocalStorage> persistentStorage;
@property (nonatomic, strong) id<QNIdentityManagerInterface> identityManager;
@property (nonatomic, strong) id<QNUserInfoServiceInterface> userInfoService;
@property (nonatomic, strong) QONFallbackService *fallbackService;
@property (nonatomic, strong) QONFallbackObject *fallbackData;

@property (nonatomic, copy) NSArray<SKPaymentTransaction *> *restoredTransactions;

@property (nonatomic, strong) NSMutableDictionary<NSString *, QONPurchaseResultCompletionHandler> *purchasingBlocks;
@property (nonatomic, strong) NSMutableArray<QNRestoreCompletionHandler> *restorePurchasesBlocks;
@property (nonatomic, strong) NSMutableArray<QNRestoreCompletionHandler> *receiptRestoreBlocks;
@property (nonatomic, strong) NSMutableArray<QONEntitlementsCompletionHandler> *entitlementsBlocks;
@property (nonatomic, strong) NSMutableArray<QONProductsCompletionHandler> *productsBlocks;
@property (nonatomic, strong) NSMutableArray<QONOfferingsCompletionHandler> *offeringsBlocks;
@property (nonatomic, strong) NSMutableArray<QONUserInfoCompletionHandler> *userInfoBlocks;
@property (nonatomic, assign) QONEntitlementsCacheLifetime cacheLifetime;
@property (nonatomic, copy) NSDictionary<NSString *, NSArray *> *productsEntitlementsRelation;
@property (nonatomic, copy) NSDictionary<NSString *, QONEntitlement *> *entitlements;
@property (nonatomic, strong) QNAPIClient *apiClient;

@property (nonatomic, strong) QONLaunchResult *launchResult;
@property (nonatomic, strong) NSError *launchError;
@property (nonatomic, strong) QONUser *user;

@property (nonatomic, copy) NSDictionary<NSString *, QONPurchaseOptions *> *processingPurchaseOptions;

@property (nonatomic, assign) BOOL launchingFinished;
@property (nonatomic, assign) BOOL productsLoading;
@property (nonatomic, assign) BOOL restoreInProgress;
@property (nonatomic, assign) BOOL receiptRestoreInProgress;
@property (nonatomic, assign) BOOL awaitingRestoreResult;
@property (nonatomic, assign) BOOL identityInProgress;
@property (nonatomic, assign) BOOL unhandledLogoutAvailable;
@property (nonatomic, assign) NSUInteger logoutCounter;
@property (nonatomic, assign) NSUInteger launchSequence;
@property (nonatomic, assign) NSUInteger repairSequence;
@property (nonatomic, copy) NSString *activeRepairIdentityId;
@property (nonatomic, assign) BOOL isRepairInFlight;
@property (nonatomic, copy) NSString *pendingIdentityUserID;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSMutableArray<QONUserInfoCompletionHandler> *> *pendingIdentityBlocks;

@end

@implementation QNProductCenterManager

- (instancetype)initWithUserInfoService:(id<QNUserInfoServiceInterface>)userInfoService identityManager:(id<QNIdentityManagerInterface>)identityManager localStorage:(id<QNLocalStorage>)localStorage fallbackService:(QONFallbackService *)fallbackService {
  self = super.init;
  if (self) {
    _launchingFinished = NO;
    _productsLoading = NO;
    _launchError = nil;
    _launchResult = nil;
    _cacheLifetime = QONEntitlementsCacheLifetimeMonth;
    _fallbackService = fallbackService;


    [self supportMigrationFromOldVersions];
    
    _userInfoService = userInfoService;
    _identityManager = identityManager;
    
    _apiClient = [QNAPIClient shared];
    _storeKitService = [[QNStoreKitService alloc] initWithDelegate:self];
    
    _persistentStorage = localStorage;
    [self transferCachedPermissionsIfNeeded];
    _productsEntitlementsRelation = [_persistentStorage loadObjectForKey:kKeyQUserDefaultsProductsPermissionsRelation];
    
    _purchasingBlocks = [NSMutableDictionary new];
    _restorePurchasesBlocks = [NSMutableArray new];
    _receiptRestoreBlocks = [NSMutableArray new];
    _entitlementsBlocks = [NSMutableArray new];
    _productsBlocks = [NSMutableArray new];
    _offeringsBlocks = [NSMutableArray new];
    _userInfoBlocks = [NSMutableArray new];
    _pendingIdentityBlocks = [NSMutableDictionary new];
  }
  
  return self;
}

- (void)updatePurchaseOptions:(QONPurchaseOptions *)purchaseOptions storeProductId:(NSString *)productId {
  NSMutableDictionary<NSString *, QONPurchaseOptions *> *actualPurchaseOptions = [[self actualPurchaseOptions] mutableCopy];
  actualPurchaseOptions[productId] = purchaseOptions;
  
  self.processingPurchaseOptions = [actualPurchaseOptions copy];
  
  [self.persistentStorage storeObject:self.processingPurchaseOptions forKey:kKeyQUserDefaultsPurchaseOptions];
}

- (void)removePurchaseOptionsForStoreProductId:(NSString *)productId {
  [self updatePurchaseOptions:nil storeProductId:productId];
}

- (NSDictionary<NSString *, QONPurchaseOptions *> *)actualPurchaseOptions {
  if (_processingPurchaseOptions) {
    return self.processingPurchaseOptions;
  }
  
  self.processingPurchaseOptions = [_persistentStorage loadObjectForKey:kKeyQUserDefaultsPurchaseOptions];
  
  if (!self.processingPurchaseOptions) {
    self.processingPurchaseOptions = @{};
  }
  
  return self.processingPurchaseOptions;
}

- (void)transferCachedPermissionsIfNeeded {
  BOOL alreadyTransfered = [self.persistentStorage loadBoolforKey:kKeyQPermissionsTransfered];
  if (!alreadyTransfered) {
    NSDictionary<NSString *, QONEntitlement *> *entitlements = [self.persistentStorage loadObjectForKey:kKeyQUserDefaultsPermissions];
    NSTimeInterval cachedPermissionsTimestamp = [self cachedPermissionsTimestamp];
    [self.persistentStorage storeObject:entitlements forKey:kKeyQUserDefaultsPermissions];
    [self.persistentStorage storeDouble:cachedPermissionsTimestamp forKey:kKeyQUserDefaultsPermissionsTimestamp];
    
    [self.persistentStorage storeBool:YES forKey:kKeyQPermissionsTransfered];
  }
}

- (void)supportMigrationFromOldVersions {
  [NSKeyedUnarchiver setClass:[QONLaunchResult class] forClassName:@"QNLaunchResult"];
  [NSKeyedUnarchiver setClass:[QONProduct class] forClassName:@"QNProduct"];
  [NSKeyedUnarchiver setClass:[QONOfferings class] forClassName:@"QNOfferings"];
  [NSKeyedUnarchiver setClass:[QONOffering class] forClassName:@"QNOffering"];
}

- (void)setEntitlementsCacheLifetime:(QONEntitlementsCacheLifetime)cacheLifetime {
  self.cacheLifetime = cacheLifetime;
}

- (void)storeLaunchResultIfNeeded:(QONLaunchResult *)launchResult {
  if (launchResult.timestamp > 0) {
    NSDate *currentDate = [NSDate date];
    [self storeEntitlements:launchResult.entitlements];
    [self.persistentStorage storeDouble:currentDate.timeIntervalSince1970 forKey:kLaunchResultTimeStamp];
    [self.persistentStorage storeObject:launchResult forKey:kLaunchResult];
  }
}

- (QONLaunchResult * _Nullable)cachedLaunchResult {
  QONLaunchResult *result = [self.persistentStorage loadObjectForKey:kLaunchResult];
  
  return result;
}

- (NSTimeInterval)cachedLaunchResultTimeStamp {
  return [self.persistentStorage loadDoubleForKey:kLaunchResultTimeStamp];
}

- (NSDictionary<NSString *, QONProduct *> *)getActualProducts {
  NSDictionary *products = _launchResult.products ?: @{};
  
  if (self.launchError) {
    QONLaunchResult *cachedResult = [self cachedLaunchResult];
    products = cachedResult ? cachedResult.products : products;
    
    if (products.allValues.count == 0) {
      [self actualizeFallbackData];
      products = self.fallbackData.products;
    }
  }
  
  return products;
}

- (void)actualizeFallbackData {
  self.fallbackData = self.fallbackData ?: [self.fallbackService obtainFallbackData];
}

- (QONOfferings * _Nullable)getActualOfferings {
  QONOfferings *offerings = self.launchResult.offerings ?: nil;
  
  if (self.launchError) {
    QONLaunchResult *cachedResult = [self cachedLaunchResult];
    offerings = cachedResult ? cachedResult.offerings : offerings;
    
    if (!offerings) {
      [self actualizeFallbackData];
      offerings = self.fallbackData.offerings;
    }
  }
  
  return offerings;
}

- (BOOL)isUserStable {
  return self.launchingFinished && !self.identityInProgress && self.pendingIdentityUserID.length == 0 && !self.unhandledLogoutAvailable;
}

- (void)launchWithTrigger:(QONRequestTrigger)requestTrigger completion:(nullable QONLaunchCompletionHandler)completion {
  [self launchWithTrigger:requestTrigger isCurrent:nil completion:completion];
}

// isCurrent is set only for launches started by identify (SUP3-239); nil keeps the
// behaviour of every other launch.
- (void)launchWithTrigger:(QONRequestTrigger)requestTrigger
                isCurrent:(nullable BOOL (^)(void))isCurrent
               completion:(nullable QONLaunchCompletionHandler)completion {
  __block __weak QNProductCenterManager *weakSelf = self;
  
  [self launch:requestTrigger isCurrent:isCurrent completion:^(QONLaunchResult * _Nonnull result, NSError * _Nullable error) {
    BOOL isPublished = [weakSelf performIfCurrent:isCurrent writes:^{
      [weakSelf storeLaunchResultIfNeeded:result];

      weakSelf.launchResult = result;
      weakSelf.launchError = error;
    }];
    if (!isPublished) {
      [weakSelf handlePendingRequests:nil];
      return;
    }

    [weakSelf executeUserBlocks];
    
    NSArray *storeProducts = [weakSelf.storeKitService getLoadedProducts];
    if (!weakSelf.productsLoading && storeProducts.count == 0) {
      [weakSelf loadProducts];
    }

    [weakSelf handlePendingRequests:error];
    
    if (completion) {
      run_block_on_main(completion, result, error)
    }
    
    if (error) {
      QONVERSION_LOG(@"❗️ Request failed %@", error.description);
    }
  }];
}

- (void)identify:(NSString *)identityId completion:(nullable QONUserInfoCompletionHandler)completion {
  // A repeat of a binding repair still in flight (including its follow-up launch) joins
  // it: no second request and no cached shortcut, and it shares the repair's result and
  // cancellation (SUP3-239). The cached-shortcut decision is made in the same lock
  // section as the join check, and the registration below checks the join again.
  // unhandledLogoutAvailable is cleared in the lock section whose decision takes effect,
  // so a logout in between keeps its own launch.
  BOOL shouldUseCachedUser;
  NSUInteger cachedLogoutCounter;
  @synchronized (self) {
    if (self.isRepairInFlight && [self.activeRepairIdentityId isEqualToString:identityId]) {
      self.unhandledLogoutAvailable = NO;
      [self addIdentityCompletion:identityId completion:completion];
      return;
    }
    NSString *currentIdentityId = [self.userInfoService obtainCustomIdentityUserID];
    shouldUseCachedUser = [currentIdentityId isEqualToString:identityId] && [self isStoredIdentityApplied];
    cachedLogoutCounter = self.logoutCounter;
    if (shouldUseCachedUser) {
      self.unhandledLogoutAvailable = NO;
    }
  }

  if (shouldUseCachedUser) {
    if (completion) {
      // Delivered like any identify result: a logout before delivery turns it into the
      // interruption error.
      __block __weak QNProductCenterManager *weakSelf = self;
      [self userInfo:^(QONUser * _Nullable user, NSError * _Nullable error) {
        [weakSelf deliverIdentityCompletions:@[completion] user:user error:error logoutCounter:cachedLogoutCounter repairToken:0];
      }];
    }
    return;
  }
  
  // Identify state is shared with logout, which can run on another thread: every check
  // of the logout counter runs under the lock together with the writes it guards, and
  // callbacks and external helpers run outside it (SUP3-239).
  NSUInteger logoutCounter = 0;
  NSUInteger repairToken = 0;
  BOOL shouldStart = NO;
  BOOL shouldLaunchFirst = NO;
  NSArray<QONUserInfoCompletionHandler> *supersededCompletions;
  NSUInteger supersededLogoutCounter = 0;
  @synchronized (self) {
    self.unhandledLogoutAvailable = NO;
    // A simultaneous call may have started the same repair since the check above.
    if (self.isRepairInFlight && [self.activeRepairIdentityId isEqualToString:identityId]) {
      [self addIdentityCompletion:identityId completion:completion];
      return;
    }

    // A distinct identify supersedes a binding repair in flight: the repair's callbacks
    // finish with an error now, and its late phases return without touching the uid,
    // the identity or this newer identify. Identify for any other ids keeps its usual
    // behaviour.
    NSString *repairIdentityId = self.activeRepairIdentityId;
    if (repairIdentityId && ![repairIdentityId isEqualToString:identityId]) {
      supersededCompletions = self.pendingIdentityBlocks[repairIdentityId];
      supersededLogoutCounter = self.logoutCounter;
      self.pendingIdentityBlocks[repairIdentityId] = nil;
      self.activeRepairIdentityId = nil;
      self.isRepairInFlight = NO;
      self.repairSequence += 1;
      self.identityInProgress = NO;
    }
    NSString *storedIdentityId = [self.userInfoService obtainCustomIdentityUserID];
    if ([storedIdentityId isEqualToString:identityId] && ![self isStoredIdentityApplied]) {
      // Repeated repairs of the same id share one token, like their callbacks.
      if (![self.activeRepairIdentityId isEqualToString:identityId]) {
        self.activeRepairIdentityId = identityId;
        self.repairSequence += 1;
      }
      repairToken = self.repairSequence;
    }

    [self addIdentityCompletion:identityId completion:completion];
    self.pendingIdentityUserID = identityId;
    if (self.launchingFinished && !self.restoreInProgress) {
      shouldStart = YES;
      self.identityInProgress = YES;
      self.isRepairInFlight = self.isRepairInFlight || repairToken > 0;
      logoutCounter = self.logoutCounter;
      shouldLaunchFirst = self.launchError != nil;
    }
  }

  if (supersededCompletions) {
    // Rechecked per callback, so a callback that logs out turns the rest into the
    // interruption error.
    [self deliverIdentityCompletions:supersededCompletions user:nil error:[self identifySupersededError] logoutCounter:supersededLogoutCounter repairToken:0];
  }
  if (!shouldStart) {
    return;
  }

  if (shouldLaunchFirst) {
    __block __weak QNProductCenterManager *weakSelf = self;

    [weakSelf launch:QONRequestTriggerIdentify isCurrent:[self isIdentifyCurrent:logoutCounter repairToken:repairToken identityId:identityId] completion:^(QONLaunchResult * _Nullable result, NSError * _Nullable error) {
      __block void (^failEntitlements)(void);
      __block void (^failRemoteConfigs)(void);
      __block NSArray<QONUserInfoCompletionHandler> *failedCompletions;
      BOOL isCurrent = [weakSelf performIfCurrent:[weakSelf isIdentifyCurrent:logoutCounter repairToken:repairToken identityId:identityId] writes:^{
        if (error && repairToken > 0) {
          // A failed repair keeps the account: retired first, so its entitlements get
          // the current uid's cache, and its Remote Config calls are replayed after
          // unlock (cache or bundled fallback) instead of failed (SUP3-239).
          weakSelf.identityInProgress = NO;
          failedCompletions = [weakSelf retireFailedIdentityAttempt:identityId repairToken:repairToken];
          failEntitlements = [weakSelf takeEntitlementsBlocksFailingWithError:error];
        } else if (error) {
          weakSelf.identityInProgress = NO;
          failEntitlements = [weakSelf takeEntitlementsBlocksFailingWithError:error];
          failRemoteConfigs = [weakSelf.remoteConfigManager takeCompletionsFailingUserChangeWithError:error];
          failedCompletions = [weakSelf retireFailedIdentityAttempt:identityId repairToken:repairToken];
        }
      }];
      if (!isCurrent) {
        // Logout or a newer identify already finished this attempt.
        [weakSelf handlePendingRequests:nil];
        return;
      }

      if (error) {
        if (failEntitlements) {
          failEntitlements();
        }
        if (repairToken > 0) {
          [weakSelf.remoteConfigManager handlePendingRequests];
        } else if (failRemoteConfigs) {
          failRemoteConfigs();
        }
        if (failedCompletions) {
          // The terminal error was chosen under the guard; only a logout replaces it.
          [weakSelf deliverIdentityCompletions:failedCompletions user:nil error:error logoutCounter:logoutCounter repairToken:0];
        }
      } else {
        [weakSelf processIdentity:identityId logoutCounter:logoutCounter repairToken:repairToken];
      }
    }];
  } else {
    [self processIdentity:identityId logoutCounter:logoutCounter repairToken:repairToken];
  }
}

- (BOOL (^)(void))isIdentifyCurrent:(NSUInteger)logoutCounter {
  return [self isIdentifyCurrent:logoutCounter repairToken:0];
}

- (BOOL (^)(void))isIdentifyCurrent:(NSUInteger)logoutCounter repairToken:(NSUInteger)repairToken {
  return [self isIdentifyCurrent:logoutCounter repairToken:repairToken identityId:nil];
}

// An attempt is current until a logout; a binding repair (repairToken > 0) also stops
// being current once a distinct identify supersedes it. An ordinary attempt for an id is
// not current while a binding repair of that id is the active repair: once the id is
// stored, every identify of it is that repair (or the cached shortcut), so the ordinary
// attempt is older, and its callbacks were taken by the success that stored the id. Its
// late reply must not take the repair's callbacks, pending state or queued work (SUP3-239).
- (BOOL (^)(void))isIdentifyCurrent:(NSUInteger)logoutCounter repairToken:(NSUInteger)repairToken identityId:(nullable NSString *)identityId {
  __block __weak QNProductCenterManager *weakSelf = self;
  return ^BOOL{
    if (weakSelf.logoutCounter != logoutCounter) {
      return NO;
    }
    if (repairToken > 0) {
      return weakSelf.repairSequence == repairToken;
    }
    return !identityId || ![weakSelf.activeRepairIdentityId isEqualToString:identityId];
  };
}

- (void)processIdentity:(NSString *)identityId {
  [self processIdentity:identityId logoutCounter:self.logoutCounter];
}

- (void)processIdentity:(NSString *)identityId logoutCounter:(NSUInteger)logoutCounter {
  [self processIdentity:identityId logoutCounter:logoutCounter repairToken:0];
}

- (void)processIdentity:(NSString *)identityId logoutCounter:(NSUInteger)logoutCounter repairToken:(NSUInteger)repairToken {
  __block NSString *currentUserID;
  __block __weak QNProductCenterManager *weakSelf = self;
  QNIdentityCompletionHandler handleReply = ^(NSString *result, NSError * _Nullable error) {
    // A logout happened while this identify was in flight: logout already finished
    // the attempt, so its result must not touch the identity, the uid or the state
    // and callbacks of a newer identify (SUP3-239).
    BOOL isUserSwitched = !error && ![currentUserID isEqualToString:result];
    // The callback-free Remote Config reset/invalidation and the taking of the failed
    // attempt's entitlements and Remote Config callbacks happen in the same guarded
    // section as the writes, so a logout or newer identify after it cannot have its own
    // queued work erased or failed by this reply. Callbacks are delivered after the lock
    // is released.
    __block void (^failEntitlements)(void);
    __block void (^failRemoteConfigs)(void);
    __block NSArray<QONUserInfoCompletionHandler> *failedCompletions;
    BOOL isCurrent = [weakSelf performIfCurrent:[weakSelf isIdentifyCurrent:logoutCounter repairToken:repairToken identityId:identityId] writes:^{
      weakSelf.identityInProgress = NO;
      if (error) {
        if (repairToken > 0) {
          // A failed repair keeps the account (see the preliminary-launch failure above).
          failedCompletions = [weakSelf retireFailedIdentityAttempt:identityId repairToken:repairToken];
          failEntitlements = [weakSelf takeEntitlementsBlocksFailingWithError:error];
          return;
        }
        failEntitlements = [weakSelf takeEntitlementsBlocksFailingWithError:error];
        failRemoteConfigs = [weakSelf.remoteConfigManager takeCompletionsFailingUserChangeWithError:error];
        failedCompletions = [weakSelf retireFailedIdentityAttempt:identityId repairToken:repairToken];
        return;
      }

      weakSelf.pendingIdentityUserID = nil;
      [weakSelf.userInfoService storeIdentity:result];
      [weakSelf.userInfoService storeCustomIdentityUserID:identityId];
      if (isUserSwitched) {
        [[QNAPIClient shared] setUserID:result];
        [weakSelf resetActualPermissionsCache];
        [weakSelf.remoteConfigManager userHasBeenChanged];
      } else {
        [weakSelf.remoteConfigManager invalidateRemoteConfigsCache];
      }
    }];
    if (!isCurrent) {
      return;
    }

    if (error) {
      if (failEntitlements) {
        failEntitlements();
      }
      if (repairToken > 0) {
        [weakSelf.remoteConfigManager handlePendingRequests];
      } else if (failRemoteConfigs) {
        failRemoteConfigs();
      }
      if (failedCompletions) {
        // The terminal error was chosen under the guard; only a logout replaces it.
        [weakSelf deliverIdentityCompletions:failedCompletions user:nil error:error logoutCounter:logoutCounter repairToken:0];
      }
      return;
    }

    if (!isUserSwitched) {
      // The uid did not change, but the identity did — user properties and the
      // external identity are now attached, so cached configs may no longer
      // reflect the server-side targeting evaluation. Drop them
      // (non-destructively) so the next remoteConfig call refetches
      // (DEV-1236 B4). Invalidate BEFORE handlePendingRequests: the replay
      // must miss the cache, or queued completions would be served the
      // pre-identify evaluation and orphaned by the cache-hit path. The invalidation
      // runs in the guarded section above, before this replay.
      [weakSelf handlePendingRequests:nil];
      [weakSelf fireIdentitySuccess:identityId logoutCounter:logoutCounter repairToken:repairToken];
    } else {
      // A logout during this launch, or a newer identify superseding a repair, keeps it
      // from publishing the identified user.
      [weakSelf launchWithTrigger:QONRequestTriggerIdentify isCurrent:[weakSelf isIdentifyCurrent:logoutCounter repairToken:repairToken identityId:identityId] completion:^(QONLaunchResult * _Nonnull result, NSError * _Nullable error) {
        if (error) {
          [weakSelf fireIdentityError:error identityId:identityId logoutCounter:logoutCounter repairToken:repairToken];
        } else {
          [weakSelf fireIdentitySuccess:identityId logoutCounter:logoutCounter repairToken:repairToken];
        }
      }];
    }
  };

  // The validity check, the uid sent as anon_id and the submission of the first request
  // share one lock section, so a logout lands either before it (no request) or after the
  // request was enqueued, which can still reach the server (SUP3-239). A reply delivered
  // inline during submission (rate limit, critical error) is buffered and handled after
  // the lock is released; network replies keep their own thread.
  NSObject *submissionLock = [NSObject new];
  __block BOOL isSubmitting = YES;
  __block BOOL hasInlineReply = NO;
  __block NSString *inlineResult;
  __block NSError *inlineError;
  BOOL (^isCurrent)(void) = [self isIdentifyCurrent:logoutCounter repairToken:repairToken identityId:identityId];
  @synchronized (self) {
    if (!isCurrent()) {
      return;
    }
    currentUserID = [self.userInfoService obtainUserID];
    [self.identityManager identify:identityId anonUserID:currentUserID completion:^(NSString *result, NSError * _Nullable error) {
      @synchronized (submissionLock) {
        if (isSubmitting) {
          hasInlineReply = YES;
          inlineResult = result;
          inlineError = error;
          return;
        }
      }
      handleReply(result, error);
    }];
  }
  @synchronized (submissionLock) {
    isSubmitting = NO;
  }
  if (hasInlineReply) {
    handleReply(inlineResult, inlineError);
  }
}

// The stored external identity only proves an applied identify when the uid moved off
// the install-time uid. On the install-time uid it may have been stored from a response
// that bound nothing: during the Jul 31 outage a 201 echoing the caller's own uid looked
// identical to a real same-uid bind (SUP3-239). So it is sent again instead of trusted,
// and no confirmation is persisted. A missing original uid is no evidence of a switch.
- (BOOL)isStoredIdentityApplied {
  NSString *currentUserID = [self.userInfoService obtainUserID];
  NSString *originalUserID = [self.userInfoService obtainOriginalUserID];
  return originalUserID.length > 0 && ![currentUserID isEqualToString:originalUserID];
}

// Retires a failed attempt inside its guarded section (the caller holds the lock), before
// any entitlements or Remote Config callback runs, so such a callback that identifies the
// same id again starts a new attempt instead of joining the failed one (SUP3-239). A
// failed repair of an unproven stored identity (the formerly cached case) releases its
// pending identity while it still owns it, so the user does not stay unstable; other
// identify failures keep the pending identity for the existing replay. Returns the
// attempt's identify callbacks for delivery after the lock is released.
- (NSArray<QONUserInfoCompletionHandler> *)retireFailedIdentityAttempt:(NSString *)identityId repairToken:(NSUInteger)repairToken {
  // Repair ownership was captured when the attempt started (repairToken > 0).
  if (repairToken > 0 && [self.pendingIdentityUserID isEqualToString:identityId]) {
    self.pendingIdentityUserID = nil;
  }
  if (repairToken > 0) {
    self.isRepairInFlight = NO;
  }
  NSArray<QONUserInfoCompletionHandler> *completions = self.pendingIdentityBlocks[identityId];
  self.pendingIdentityBlocks[identityId] = nil;
  return completions;
}

- (void)logout {
  // Invalidate identify attempts started before this logout. Their callbacks are
  // detached now and delivered after the logout state changes, so a callback that
  // starts a new identify is not undone by the rest of logout. Late phases of the
  // invalidated attempts return without side effects (SUP3-239).
  BOOL identityWasInProgress;
  BOOL isLogoutNeeded;
  NSDictionary<NSString *, NSArray<QONUserInfoCompletionHandler> *> *cancelledIdentityBlocks;
  @synchronized (self) {
    self.logoutCounter += 1;
    self.activeRepairIdentityId = nil;
    self.isRepairInFlight = NO;
    identityWasInProgress = self.identityInProgress;
    self.identityInProgress = NO;
    cancelledIdentityBlocks = [self.pendingIdentityBlocks copy];
    [self.pendingIdentityBlocks removeAllObjects];

    self.pendingIdentityUserID = nil;
    // Clear the external identity even when the uid is still the install-time one,
    // otherwise a stale identity survives logout (SUP3-239).
    [self.userInfoService storeCustomIdentityUserID:nil];
    isLogoutNeeded = [self.identityManager logoutIfNeeded];

    if (isLogoutNeeded) {
      self.unhandledLogoutAvailable = YES;
      NSString *userID = [self.userInfoService obtainUserID];
      [[QNAPIClient shared] setUserID:userID];

      [self resetActualPermissionsCache];
      // Callback-free; inside the lock so a newer identify cannot register and queue
      // Remote Config calls before this reset erases them (SUP3-239).
      [self.remoteConfigManager userHasBeenChanged];
    }
  }

  if (identityWasInProgress) {
    // Requests queued behind the cancelled identify would otherwise wait for its reply.
    [self handlePendingRequests:nil];
  }

  NSError *interruptionError = [self identifyInterruptedByLogoutError];
  for (NSArray<QONUserInfoCompletionHandler> *completions in cancelledIdentityBlocks.allValues) {
    for (QONUserInfoCompletionHandler completion in completions) {
      run_block_on_main(completion, nil, interruptionError);
    }
  }
}

- (void)setPromoPurchasesDelegate:(id<QONPromoPurchasesDelegate>)delegate {
  _promoPurchasesDelegate = delegate;
}

- (void)setPurchasesDelegate:(id<QONEntitlementsUpdateListener>)delegate {
  if (delegate) {
    QONEntitlementsUpdateListenerAdapter *adapter = [[QONEntitlementsUpdateListenerAdapter alloc] initWithLegacyListener:delegate];
    _deferredPurchasesListener = adapter;
  } else {
    _deferredPurchasesListener = nil;
  }
}

- (void)setDeferredPurchasesListener:(id<QONDeferredPurchasesListener>)listener {
  _deferredPurchasesListener = listener;
}

- (void)userInfo:(QONUserInfoCompletionHandler)completion {
  if (!self.launchingFinished) {
    [self.userInfoBlocks addObject:completion];
    return;
  }
  
  [self actualizeUserInfo];
  run_block_on_main(completion, self.user, self.launchError);
}

- (void)presentCodeRedemptionSheet {
  [self.storeKitService presentCodeRedemptionSheet];
}

- (void)checkEntitlements:(QONEntitlementsCompletionHandler)completion {
  if (!completion) {
    return;
  }

  @synchronized (self) {
    [self.entitlementsBlocks addObject:completion];
    [self handlePendingRequests:nil];
  }
}

- (void)handleLogout {
  self.unhandledLogoutAvailable = NO;
  [self launchWithTrigger:QONRequestTriggerLogout completion:nil];
}

- (void)purchase:(QONProduct *)product options:(QONPurchaseOptions *)options completion:(QONPurchaseCompletionHandler)completion {
  [self purchase:product.qonversionID purchaseOptions:options completion:completion];
}

- (void)purchase:(NSString *)productID purchaseOptions:(QONPurchaseOptions *)options completion:(QONPurchaseCompletionHandler)completion {
  QONProduct *product = [self QNProduct:productID];
  if (!product) {
    run_block_on_main(completion, @{}, [QONErrors errorWithQONErrorCode:QONErrorCodeProductNotFound], NO);
    return;
  }
  
  // Convert legacy completion to PurchaseResult completion
  QONPurchaseResultCompletionHandler resultCompletion = ^(QONPurchaseResult *result) {
    if (completion) {
      if (result.isSuccessful) {
        run_block_on_main(completion, result.entitlements ?: @{}, nil, NO);
      } else if (result.isCanceledByUser) {
        run_block_on_main(completion, @{}, nil, YES);
      } else if (result.isPending) {
        NSError *pendingError = [QONErrors errorWithQONErrorCode:QONErrorCodePurchasePending];
        run_block_on_main(completion, @{}, pendingError, NO);
      } else {
        NSError *error = result.error ?: [QONErrors errorWithQONErrorCode:QONErrorCodeUnknown];
        run_block_on_main(completion, @{}, error, NO);
      }
    }
  };
  
  [self purchaseWithResult:product 
                   options:options
                completion:resultCompletion];
}

- (void)purchaseWithResult:(QONProduct *)product options:(QONPurchaseOptions *)options completion:(nonnull QONPurchaseResultCompletionHandler)completion {
  if (self.launchMode == QONLaunchModeAnalytics) {
    QONVERSION_LOG(@"⚠️ Making purchases via Qonversion in the Analytics mode can lead to an inconsistent state in the store. Consider switching to the Subscription management mode.");
  }
  
  @synchronized (self) {
    NSArray *storeProducts = [self.storeKitService getLoadedProducts];
    
    if (self.launchError) {
      [self handleLaunchErrorForProduct:product options:options completion:completion];
    } else if (!self.productsLoading && storeProducts.count == 0) {
      [self handleNoProductsForProduct:product options:options completion:completion];
    } else {
      [self handleDirectPurchaseForProduct:product options:options completion:completion];
    }
  }
}

// MARK: - Private Helper Methods

- (void)handleLaunchErrorForProduct:(QONProduct *)product 
                            options:(QONPurchaseOptions *)options 
                         completion:(nonnull QONPurchaseResultCompletionHandler)completion {
  __block __weak QNProductCenterManager *weakSelf = self;
  [self launchWithTrigger:QONRequestTriggerPurchase completion:^(QONLaunchResult * _Nonnull result, NSError * _Nullable error) {
    NSDictionary<NSString *, QONProduct *> *products = [weakSelf getActualProducts];
    if (error && products.count == 0) {
      [weakSelf handlePurchaseError:error completion:completion];
      return;
    }
    
    if (weakSelf.productsLoading) {
      [weakSelf prepareDelayedPurchase:product options:options completion:completion];
    } else {
      [weakSelf processPurchase:product options:options completion:completion];
    }
  }];
}

- (void)handleNoProductsForProduct:(QONProduct *)product 
                           options:(QONPurchaseOptions *)options 
                        completion:(nonnull QONPurchaseResultCompletionHandler)completion {
  [self prepareDelayedPurchase:product options:options completion:completion];
  [self loadProducts];
}

- (void)handleDirectPurchaseForProduct:(QONProduct *)product 
                               options:(QONPurchaseOptions *)options 
                            completion:(nonnull QONPurchaseResultCompletionHandler)completion {
  [self processPurchase:product options:options completion:completion];
}

- (void)prepareDelayedPurchase:(QONProduct *)product 
                       options:(QONPurchaseOptions *)options 
                    completion:(nonnull QONPurchaseResultCompletionHandler)completion {
  QONProductsCompletionHandler productsCompletion = ^(NSDictionary<NSString *, QONProduct *> *result, NSError  *_Nullable error) {
    if (error) {
      [self handlePurchaseError:error completion:completion];
      return;
    }
    
    [self processPurchase:product options:options completion:completion];
  };
  
  [self.productsBlocks addObject:productsCompletion];
}

- (void)processPurchase:(QONProduct *)product 
                options:(QONPurchaseOptions *)options 
             completion:(nonnull QONPurchaseResultCompletionHandler)completion {
  
  if (self.purchasingBlocks[product.storeID]) {
    QONVERSION_LOG(@"Purchasing in process");
    return;
  }
  
  NSString *identityId = [self.userInfoService obtainCustomIdentityUserID];
  if (product && [_storeKitService purchase:product.storeID options:options identityId:identityId]) {
    [self updatePurchaseOptions:options storeProductId:product.storeID];
    
    self.purchasingBlocks[product.storeID] = completion;
    
    return;
  }
  
  QONVERSION_LOG(@"❌ Store product with id: %@ not found", product.storeID);
  NSError *error = [QONErrors errorWithQONErrorCode:QONErrorCodeProductNotFound];
  [self handlePurchaseError:error completion:completion];
}

- (void)handlePurchaseError:(NSError *)error 
                 completion:(nonnull QONPurchaseResultCompletionHandler)completion {
  QONPurchaseResult *purchaseResult = [QONPurchaseResult errorWithError:error];
  run_block_on_main(completion, purchaseResult);
}


- (void)restoreReceipt:(QNRestoreCompletionHandler)completion {
  if (completion) {
    [self.receiptRestoreBlocks addObject:completion];
  }
  
  if (self.receiptRestoreInProgress) {
    return;
  }
  
  self.receiptRestoreInProgress = YES;
  
  __block __weak QNProductCenterManager *weakSelf = self;
  [self.storeKitService receipt:^(NSString * _Nonnull receipt) {
    [weakSelf launchWithTrigger:QONRequestTriggerRestore completion:^(QONLaunchResult * _Nonnull result, NSError * _Nullable error) {
      if (!error) {
        [weakSelf handleUserSwitchIfNeededWithResult:result];
      }

      @synchronized (weakSelf) {
        weakSelf.receiptRestoreInProgress = NO;
        NSArray<QONEntitlementsCompletionHandler> *completions = [self.receiptRestoreBlocks copy];
        [weakSelf.receiptRestoreBlocks removeAllObjects];
        
        for (QONEntitlementsCompletionHandler block in completions) {
          run_block_on_main(block, result.entitlements, error);
        }
      }
    }];
  }];
}

- (void)restoreTransactions:(QNRestoreCompletionHandler)completion {
  if (completion != nil) {
    [self.restorePurchasesBlocks addObject:completion];
  }

  if (self.restoreInProgress) {
    return;
  }

  self.awaitingRestoreResult = YES;
  self.restoreInProgress = YES;

  [self.storeKitService restore];
}

- (void)actualizeEntitlements:(QONEntitlementsCompletionHandler)completion {
  __block __weak QNProductCenterManager *weakSelf = self;

  [self launchWithTrigger:QONRequestTriggerActualizePermissions completion:^(QONLaunchResult * _Nonnull result, NSError * _Nullable error) {
      weakSelf.unhandledLogoutAvailable = NO;
      NSDictionary<NSString *, QONEntitlement *> *entitlements = result.entitlements;
      NSError *resultError = error;
      if (error && !weakSelf.pendingIdentityUserID) {
        // Preserve backend entitlements when available (e.g. Stripe subscriptions).
        // Only fall back to cache when backend returned no entitlements.
        if (!entitlements || entitlements.count == 0) {
          entitlements = [weakSelf getActualEntitlementsForDefaultState:NO];
        }
        resultError = (entitlements && entitlements.count > 0) ? nil : error;
      }

      run_block_on_main(completion, entitlements, resultError);
  }];
}

- (void)prepareEntitlementsResultWithCompletion:(QONEntitlementsCompletionHandler)completion {
  if (self.launchError || self.unhandledLogoutAvailable) {
    [self actualizeEntitlements:completion];
    return;
  }

  NSDictionary<NSString *, QONEntitlement *> *entitlements = [self getActualEntitlementsForDefaultState:YES];
  entitlements = entitlements ?: @{};

  BOOL entitlementsAreActual = YES;
  NSDate *currentDate = [NSDate date];
  for (NSString *entitlementId in entitlements) {
    QONEntitlement *value = entitlements[entitlementId];
    if (value.isActive && value.expirationDate != nil && value.expirationDate.timeIntervalSince1970 < currentDate.timeIntervalSince1970) {
      entitlementsAreActual = NO;
      break;
    }
  }

  if (entitlementsAreActual) {
    run_block_on_main(completion, entitlements, nil);
  } else {
    [self actualizeEntitlements:completion];
  }
}

- (void)fireEntitlementsBlocks:(NSArray<QONEntitlementsCompletionHandler> *)blocks result:(NSDictionary<NSString *, QONEntitlement *> *)entitlements error:(NSError *)error {
  for (QONEntitlementsCompletionHandler block in blocks) {
    run_block_on_main(block, entitlements, error);
  }
}

- (void)executeEntitlementsBlocksWithError:(NSError *)error {
  @synchronized (self) {
    if (self.entitlementsBlocks.count == 0) {
      return;
    }
    
    NSMutableArray <QONEntitlementsCompletionHandler> *_blocks = [self.entitlementsBlocks copy];
    [self.entitlementsBlocks removeAllObjects];
    
    if (error) {
      if (self.pendingIdentityUserID.length > 0) {
        [self fireEntitlementsBlocks:[_blocks copy] result:@{} error:error];
      } else {
        NSDictionary<NSString *, QONEntitlement *> *cachedEntitlements = [self getActualEntitlementsForDefaultState:NO];
        cachedEntitlements = cachedEntitlements ?: @{};
        [self fireEntitlementsBlocks:[_blocks copy] result:cachedEntitlements error:error];
      }
    } else {
      [self prepareEntitlementsResultWithCompletion:^(NSDictionary<NSString *,QONEntitlement *> * _Nonnull result, NSError * _Nullable error) {
        [self fireEntitlementsBlocks:[_blocks copy] result:result ?: @{} error:error];
      }];
    }
  }
}

- (void)executeUserBlocks {
  @synchronized (self) {
    NSArray <QONUserInfoCompletionHandler> *blocks = [self.userInfoBlocks copy];
    if (blocks.count == 0) {
      return;
    }
    
    [self.userInfoBlocks removeAllObjects];
    
    [self actualizeUserInfo];
    for (QONUserInfoCompletionHandler block in blocks) {
      run_block_on_main(block, self.user, self.launchError);
    }
  }
}

- (void)executeOfferingsBlocks {
  [self executeOfferingsBlocksWithError:nil];
}

- (void)executeOfferingsBlocksWithError:(NSError * _Nullable)error {
  @synchronized (self) {
    if (self.offeringsBlocks.count == 0) {
      return;
    }
    
    NSArray <QONOfferingsCompletionHandler> *blocks = [self.offeringsBlocks copy];
    
    [self.offeringsBlocks removeAllObjects];
    
    if (error) {
      for (QONOfferingsCompletionHandler block in blocks) {
        run_block_on_main(block, nil, error);
      }
      
      return;
    }
    
    NSError *resultError = error ?: _launchError;
    
    QONOfferings *offerings = [self enrichOfferingsWithStoreProducts];
    resultError = offerings ? nil : resultError;
    
    if (!offerings && !resultError) {
      resultError = [QONErrors emptyOfferingsError];
    }
    
    for (QONOfferingsCompletionHandler block in blocks) {
      run_block_on_main(block, offerings, resultError);
    }
  }
}

- (QONOfferings *)enrichOfferingsWithStoreProducts {
  QONOfferings *offerings = [self getActualOfferings];
  
  for (QONOffering *offering in offerings.availableOfferings) {
    for (QONProduct *product in offering.products) {
      QONProduct *qnProduct = [self productAt:product.qonversionID];
      
      product.skProduct = qnProduct.skProduct;
    }
  }
  
  return offerings;
  
}

- (void)executeProductsBlocks {
  [self executeProductsBlocksWithError:nil];
}

- (void)executeProductsBlocksWithError:(NSError * _Nullable)error {
  @synchronized (self) {
    NSArray <QONProductsCompletionHandler> *_blocks = [self->_productsBlocks copy];
    if (_blocks.count == 0) {
      return;
    }
    
    [_productsBlocks removeAllObjects];
    
    if (error) {
      for (QONProductsCompletionHandler _block in _blocks) {
        run_block_on_main(_block, @{}, error);
      }
      
      return;
    }
    
    NSArray *products = [(_launchResult.products ?: @{}) allValues];
    
    NSError *resultError;
    
    if (self.launchError) {
      // check if the cache is actual, set the products, and reset the error
      NSDictionary<NSString *, QONProduct *> *actualProducts = [self getActualProducts];
      products = actualProducts.allValues.count > 0 ? actualProducts.allValues : products;
      resultError = actualProducts.count > 0 ? nil : self.launchError;
    }
    
    NSDictionary *resultProducts = [self enrichProductsWithStoreProducts:products];
    NSDictionary *result = resultError ? @{} : [resultProducts copy];
    for (QONProductsCompletionHandler _block in _blocks) {
      run_block_on_main(_block, result, resultError);
    }
  }
}

- (NSDictionary<NSString *, QONProduct *> *)enrichProductsWithStoreProducts:(NSArray<QONProduct *> *)products {
  NSMutableDictionary *resultProducts = [[NSMutableDictionary alloc] init];
  for (QONProduct *_product in products) {
    if (!_product.qonversionID) {
      continue;
    }
    
    QONProduct *qnProduct = [self productAt:_product.qonversionID];
    if (qnProduct) {
      [resultProducts setValue:qnProduct forKey:_product.qonversionID];
    }
  }
  
  return [resultProducts copy];
}

- (void)loadProducts {
  if (!self.launchResult || self.productsLoading) {
    return;
  }
  
  self.productsLoading = YES;
  
  NSDictionary<NSString *, QONProduct *> *productsMap = [self getActualProducts];
  NSArray<QONProduct *> *products = productsMap.allValues;
  
  NSMutableSet *productsSet = [[NSMutableSet alloc] init];
  
  if (products) {
    for (QONProduct *product in products) {
      if (product.storeID) {
        [productsSet addObject:product.storeID];
      }
    }
  }

  [_storeKitService loadProducts:productsSet];
}

- (void)products:(QONProductsCompletionHandler)completion {
  @synchronized (self) {
    [self.productsBlocks addObject:completion];
    
    if (self.productsLoading) {
      return;
    }
    
    [self retryLaunchFlowWithTrigger:QONRequestTriggerProducts completion:^{
      [self executeProductsBlocks];
    }];
  }
}

- (void)checkTrialIntroEligibilityForProductIds:(NSArray<NSString *> *)productIds completion:(QONEligibilityCompletionHandler)completion {
  NSArray *uniqueProductIdentifiers = [NSSet setWithArray:productIds].allObjects;
  
  __block __weak QNProductCenterManager *weakSelf = self;
  [self products:^(NSDictionary<NSString *,QONProduct *> * _Nonnull result, NSError * _Nullable error) {
    for (NSString *identifier in uniqueProductIdentifiers) {
      QONProduct *product = result[identifier];
      if (!product) {
        QONVERSION_LOG(@"❌ product with id: %@ not found", identifier);
        run_block_on_main(completion, @{}, [QONErrors errorWithQONErrorCode:QONErrorCodeProductNotFound]);
        return;
      }
    }

    NSArray<QONProduct *> *products = [result.allValues filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(QONProduct *product, NSDictionary *bindings) {
      return product.storeID.length > 0;
    }]];
    
    [weakSelf.apiClient checkTrialIntroEligibilityParamsForProducts:products completion:^(NSDictionary * _Nullable dict, NSError * _Nullable error) {
      QNMapperObject *result = [QNMapper mapperObjectFrom:dict];
      if (result.error) {
        run_block_on_main(completion, @{}, result.error);
        return;
      }
      
      NSDictionary<NSString *, QONIntroEligibility *> *eligibilityData = [QNMapper mapProductsEligibility:result.data];
      NSMutableDictionary<NSString *, QONIntroEligibility *> *resultEligibility = [NSMutableDictionary new];
      
      for (NSString *identifier in uniqueProductIdentifiers) {
        QONIntroEligibility *item = eligibilityData[identifier];
        if (item) {
          resultEligibility[identifier] = item;
        }
      }
      
      run_block_on_main(completion, [resultEligibility copy], nil);
    }];
  }];
}

- (void)retryLaunchFlowWithTrigger:(QONRequestTrigger)requestTrigger completion:(void(^)(void))completion {
  if (self.launchError) {
    __block __weak QNProductCenterManager *weakSelf = self;
    [self launchWithTrigger:requestTrigger completion:^(QONLaunchResult * _Nonnull result, NSError * _Nullable error) {
      if (weakSelf.productsLoading) {
        return;
      } else {
        completion();
      }
    }];
  } else {
    NSArray *storeProducts = [self.storeKitService getLoadedProducts];
    if (storeProducts.count > 0) {
      completion();
      return;
    } else {
      [self loadProducts];
    }
  }
}

- (void)offerings:(QONOfferingsCompletionHandler)completion {
  @synchronized (self) {
    [self.offeringsBlocks addObject:completion];
    
    __block __weak QNProductCenterManager *weakSelf = self;
    QONProductsCompletionHandler productsCompletion = ^(NSDictionary<NSString *, QONProduct *> *result, NSError  *_Nullable error) {
      [weakSelf executeOfferingsBlocksWithError:error];
    };
    
    [self products:productsCompletion];
  }
}

- (QONProduct *)productAt:(NSString *)productID {
  QONProduct *product = [self QNProduct:productID];
  if (product) {
    id skProduct = [_storeKitService productAt:product.storeID];
    if (skProduct) {
      [product setSkProduct:skProduct];
    }
    return product;
  }
  return nil;
}

- (QONProduct * _Nullable)QNProduct:(NSString *)productID {
  NSDictionary *products = [self getActualProducts];
  
  return products[productID];
}

- (void)launch:(QONRequestTrigger)requestTrigger
    completion:(void (^)(QONLaunchResult * _Nullable result, NSError * _Nullable error))completion {
  [self launch:requestTrigger isCurrent:nil completion:completion];
}

// Runs writes atomically with the isCurrent check, so a logout cannot land between them.
// Without isCurrent (every launch not started by identify) the writes run as before.
- (BOOL)performIfCurrent:(nullable BOOL (^)(void))isCurrent writes:(void (^)(void))writes {
  if (!isCurrent) {
    writes();
    return YES;
  }

  @synchronized (self) {
    if (!isCurrent()) {
      return NO;
    }
    writes();
    return YES;
  }
}

// A launch started by identify is not started at all if logout already invalidated
// that identify, so it cannot mark launching unfinished and block the logged-out user's
// work. If logout lands while it runs, it publishes nothing, marks launching finished
// only if no newer launch started, and resumes queued work through
// handlePendingRequests, which leaves it to a newer launch or identify that owns it
// (SUP3-239).
- (void)launch:(QONRequestTrigger)requestTrigger
     isCurrent:(nullable BOOL (^)(void))isCurrent
    completion:(void (^)(QONLaunchResult * _Nullable result, NSError * _Nullable error))completion {
  // Both registration writes share one lock section, so a cancelled identify launch
  // finishing in between cannot see the new sequence with launching still finished.
  NSUInteger launchSequence = 0;
  BOOL isInvalidated = NO;
  @synchronized (self) {
    isInvalidated = isCurrent && !isCurrent();
    if (!isInvalidated) {
      _launchingFinished = NO;
      launchSequence = ++self.launchSequence;
    }
  }
  if (isInvalidated) {
    // Work queued behind the invalidated identify may have no other trigger: logout
    // replays only while identify is in progress.
    [self handlePendingRequests:nil];
    return;
  }
  __block __weak QNProductCenterManager *weakSelf = self;
  [self.apiClient launchRequest:requestTrigger completion:^(NSDictionary * _Nullable dict, NSError * _Nullable error) {
    BOOL isLaunchCurrent;
    @synchronized (weakSelf) {
      isLaunchCurrent = !isCurrent || isCurrent();
      if (isLaunchCurrent || launchSequence == weakSelf.launchSequence) {
        weakSelf.launchingFinished = YES;
        NSNotification *notification = [NSNotification notificationWithName:kLaunchIsFinishedNotification object:self];
        [[NSNotificationCenter defaultCenter] postNotification:notification];
      }
    }
    if (!isLaunchCurrent) {
      [weakSelf handlePendingRequests:nil];
      return;
    }
    if (!completion) {
      return;
    }

    if (error) {
      // Try to parse entitlements from the response even when error is present.
      // This handles cases like Stripe users on iOS where the backend returns
      // valid entitlements (200 OK) but StoreKit throws an error due to empty Apple receipt.
      QONLaunchResult *launchResult = [[QONLaunchResult alloc] init];
      if (dict) {
        QNMapperObject *mappedResult = [QNMapper mapperObjectFrom:dict];
        if (!mappedResult.error && mappedResult.data) {
          launchResult = [QNMapper fillLaunchResult:mappedResult.data];
        }
      }
      completion(launchResult, error);
      return;
    }

    QNMapperObject *result = [QNMapper mapperObjectFrom:dict];
    if (result.error) {
      completion([[QONLaunchResult alloc] init], result.error);
      return;
    }

    BOOL isPublished = [weakSelf performIfCurrent:isCurrent writes:^{
      QONUser *user = [QNMapper fillUser:result.data];
      weakSelf.user = user;

      weakSelf.productsEntitlementsRelation = [QNMapper mapProductsEntitlementsRelation:result.data];
      [weakSelf.persistentStorage storeObject:weakSelf.productsEntitlementsRelation forKey:kKeyQUserDefaultsProductsPermissionsRelation];
    }];
    if (!isPublished) {
      [weakSelf handlePendingRequests:nil];
      return;
    }

    QONLaunchResult *launchResult = [QNMapper fillLaunchResult:result.data];
    completion(launchResult, nil);
    
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
      [weakSelf.apiClient processStoredRequests];
    });
  }];
}

- (void)handleFailedTransaction:(SKPaymentTransaction *)transaction forProduct:(SKProduct *)product error:(NSError *)error {
  QONPurchaseResultCompletionHandler _purchasingBlock = _purchasingBlocks[product.productIdentifier];
  
  BOOL isUserCanceled = error.code == QONErrorCodePurchaseCanceled;
  BOOL isPending = error.code == QONErrorCodePurchasePending;

  if (_purchasingBlock) {
    QONPurchaseResult *purchaseResult;
    if (isUserCanceled) {
      purchaseResult = [QONPurchaseResult userCanceled];
    } else if (isPending) {
      purchaseResult = [QONPurchaseResult pending];
    } else {
      purchaseResult = [QONPurchaseResult errorWithError:error];
    }
    run_block_on_main(_purchasingBlock, purchaseResult);
  }
  
  @synchronized (self) {
    [_purchasingBlocks removeObjectForKey:product.productIdentifier];
  }
}

- (void)handlePurchases:(NSArray<QONStoreKit2PurchaseModel *> *)purchasesInfo completion:(QONDefaultCompletionHandler)completion {
  __block __weak QNProductCenterManager *weakSelf = self;
  __block QONDefaultCompletionHandler resultCompletion = [completion copy];
  [self.storeKitService receipt:^(NSString * receipt) {
    for (QONStoreKit2PurchaseModel *purchaseModel in purchasesInfo) {
      __block NSURLRequest *request = [self.apiClient handlePurchase:purchaseModel
                                                             receipt:receipt
                                                      requestTrigger:QONRequestTriggerHandleStoreKit2Transactions
                                                          completion:^(NSDictionary * _Nullable dict, NSError * _Nullable error) {
        BOOL success = error == nil;
        if (error && [QNUtils shouldPurchaseRequestBeRetried:error]) {
          [weakSelf.apiClient storeRequestForRetry:request transactionId:purchaseModel.transactionId];
        } else {
          [weakSelf.apiClient removeStoredRequestForTransactionId:purchaseModel.transactionId];
        }
        
        if (resultCompletion) {
          resultCompletion(success, error);
          resultCompletion = nil;
        }
      }];
    }
  }];
}

// MARK: - QNStoreKitServiceDelegate

- (void)handleRestoredTransactions:(NSArray<SKPaymentTransaction *> *)transactions {
  self.restoredTransactions = [transactions copy];
}

- (void)handleExcessTransactions:(NSArray<SKPaymentTransaction *> *)transactions {
  if (self.launchMode == QONLaunchModeSubscriptionManagement) {
    for (SKPaymentTransaction *transaction in transactions) {
      [self.storeKitService finishTransaction:transaction];
    }
  }
}

- (void)handlePurchasedTransaction:(SKPaymentTransaction *)transaction forProduct:(SKProduct *)product {
  __block __weak QNProductCenterManager *weakSelf = self;
  
  [self.storeKitService receipt:^(NSString * receipt) {
    NSDictionary *allPurchaseOptions = [weakSelf actualPurchaseOptions];
    QONPurchaseOptions *purchaseOptions = allPurchaseOptions[product.productIdentifier];

    QONRequestTrigger requestTrigger = QONRequestTriggerPurchase;
    if (transaction.transactionState == SKPaymentTransactionStateRestored) {
      requestTrigger = QONRequestTriggerSyncHistoricalData;
    }

    __block NSURLRequest *request = [weakSelf.apiClient purchaseRequestWith:product transaction:transaction receipt:receipt purchaseOptions:purchaseOptions requestTrigger:requestTrigger completion:^(NSDictionary * _Nullable dict, NSError * _Nullable error) {
      QONPurchaseResultCompletionHandler _purchasingBlock = weakSelf.purchasingBlocks[product.productIdentifier];
      @synchronized (weakSelf) {
        [weakSelf.purchasingBlocks removeObjectForKey:product.productIdentifier];
      }
      
      [weakSelf removePurchaseOptionsForStoreProductId:product.productIdentifier];
      
      if (transaction.transactionIdentifier != nil) {
        if (error && [QNUtils shouldPurchaseRequestBeRetried:error]) {
          [weakSelf.apiClient storeRequestForRetry:request transactionId:transaction.transactionIdentifier];
        } else {
          [weakSelf.apiClient removeStoredRequestForTransactionId:transaction.transactionIdentifier];
        }
      }

      QNMapperObject *result = [QNMapper mapperObjectFrom:dict];
      NSError *resultError = error ?: result.error;
      
      QONUser *user = [QNMapper fillUser:result.data];
      weakSelf.user = user;
      
      if (weakSelf.launchMode == QONLaunchModeSubscriptionManagement && !resultError) {
        [weakSelf.storeKitService finishTransaction:transaction];
      }
      
      QONLaunchResult *launchResult = [QNMapper fillLaunchResult:result.data];
      
      if (!resultError) {
        @synchronized (weakSelf) {
          weakSelf.launchResult = launchResult;
          weakSelf.launchError = nil;
        }
        
        [weakSelf storeLaunchResultIfNeeded:launchResult];
      }
      
      if (_purchasingBlock) {
        QONPurchaseResult *purchaseResult;
        if (resultError) {
          if ([weakSelf shouldCalculateEntitlementsForError:resultError]) {
            NSDictionary<NSString *, QONEntitlement *> *calculatedEntitlements = [weakSelf calculateEntitlementsForTransactions:@[transaction] products:@[product]];
            purchaseResult = [QONPurchaseResult successFromFallbackWithEntitlements:calculatedEntitlements transaction:transaction];
          } else {
            purchaseResult = [QONPurchaseResult errorWithError:resultError];
          }
        } else {
          purchaseResult = [QONPurchaseResult successWithEntitlements:launchResult.entitlements transaction:transaction];
        }
        run_block_on_main(_purchasingBlock, purchaseResult);
      } else {
        if (transaction.transactionState == SKPaymentTransactionStateRestored) {
          // One successful restored purchase result from API is enough to assume that the receipt is successfully handled by the backend
          if (!resultError) {
            [weakSelf handleRestoreResult:launchResult.entitlements error:nil];
          }
        } else {
          NSDictionary<NSString *, QONEntitlement *> *resultEntitlements = launchResult.entitlements;
          BOOL shouldNotify = NO;
          if (resultError) {
            if ([weakSelf shouldCalculateEntitlementsForError:resultError]) {
              resultEntitlements = [weakSelf calculateEntitlementsForTransactions:@[transaction] products:@[product]];
              shouldNotify = YES;
            }
          } else {
            shouldNotify = YES;
          }
          if (shouldNotify) {
            // Single listener: adapter pattern handles legacy EntitlementsUpdateListener
            QONPurchaseResult *deferredResult = [QONPurchaseResult successWithEntitlements:resultEntitlements transaction:transaction];
            [weakSelf.deferredPurchasesListener deferredPurchaseCompleted:deferredResult];
          }
        }
      }
    }];
  }];
}

- (BOOL)shouldCalculateEntitlementsForError:(NSError *)error {
  return (error.code >= kInternalServerErrorFirstCode && error.code <= kInternalServerErrorLastCode) || [QNUtils isConnectionError:error];
}

- (void)handleRestoreResult:(NSDictionary<NSString *, QONEntitlement *> *)entitlements error:(NSError *)error {
  if (!self.awaitingRestoreResult) {
    return;
  }
  self.awaitingRestoreResult = NO;
  
  self.restoredTransactions = nil;
  
  [self executeRestoreBlocksWithResult:entitlements error:error];
}

- (void)handleRestoreCompletedTransactionsFinished {
  if (!self.awaitingRestoreResult) {
    return;
  }
  self.awaitingRestoreResult = NO;

  NSArray *restoredTransactionsCopy = [self.restoredTransactions copy];
  self.restoredTransactions = nil;
  __block __weak QNProductCenterManager *weakSelf = self;
  [self launch:QONRequestTriggerSyncHistoricalData completion:^(QONLaunchResult * _Nonnull result, NSError * _Nullable error) {
    if (error) {
      if ([weakSelf shouldCalculateEntitlementsForError:error]) {
        NSArray<SKProduct *> *storeProducts = [weakSelf.storeKitService getLoadedProducts];
        NSDictionary<NSString *, QONEntitlement *> *calculatedEntitlements = [weakSelf calculateEntitlementsForRestoredTransactions:restoredTransactionsCopy products:storeProducts];

        [weakSelf executeRestoreBlocksWithResult:calculatedEntitlements error:nil];
      } else {
        [weakSelf executeRestoreBlocksWithResult:@{} error:error];
      }
    } else if (result) {
      [weakSelf handleUserSwitchIfNeededWithResult:result];
      [weakSelf storeLaunchResultIfNeeded:result];
      weakSelf.launchResult = result;
      [weakSelf executeRestoreBlocksWithResult:result.entitlements error:error];
    }
  }];
}

- (void)handleRestoreCompletedTransactionsFailed:(NSError *)error {
  self.awaitingRestoreResult = NO;
  [self executeRestoreBlocksWithResult:@{} error:error];
}

- (void)executeRestoreBlocksWithResult:(NSDictionary<NSString *, QONEntitlement *> *)entitlements error:(NSError *)error {
  self.restoreInProgress = NO;

  NSMutableArray <QONEntitlementsCompletionHandler> *_blocks = [self.restorePurchasesBlocks copy];
  [self.restorePurchasesBlocks removeAllObjects];

  for (QONEntitlementsCompletionHandler block in _blocks) {
    run_block_on_main(block, entitlements, error);
  }

  [self handlePendingRequests:error];
}

- (void)getPromotionalOfferForProduct:(QONProduct *)product
                             discount:(SKProductDiscount *)discount
                           completion:(QONPromotionalOfferCompletionHandler)completion {
  __block __weak QNProductCenterManager *weakSelf = self;
  [self.storeKitService receipt:^(NSString * receipt) {
    NSString *identityId = [weakSelf.userInfoService obtainCustomIdentityUserID];
    NSString *userId = [weakSelf.userInfoService obtainUserID];
    
    [self.apiClient getPromotionalOfferForProduct:product discount:discount userId:userId identityId:identityId receipt:receipt completion:^(NSDictionary * _Nullable dict, NSError * _Nullable error) {
      if (error) {
        run_block_on_main(completion, nil, error);
        return;
      } else {
        NSError *mappingError;
        QONPromotionalOffer *promoOffer = [QNMapper mapPromoOffer:dict productDiscount:discount mappingError:&mappingError];
        if (!promoOffer) {
          run_block_on_main(completion, nil, mappingError);
          return;
        }
        
        run_block_on_main(completion, promoOffer, nil);
      }
    }];
  }];
}

- (void)handleProducts:(NSArray<SKProduct *> *)products {
  @synchronized (self) {
    self->_productsLoading = NO;
  }
  
  [self executeProductsBlocks];
}

- (void)handleProductsRequestFailed:(NSError *)error {
  @synchronized (self) {
    self->_productsLoading = NO;
  }
  
  NSError *er = [QONErrors errorFromTransactionError:error];
  QONVERSION_LOG(@"⚠️ Store products request failed with message: %@", er.description);
  [self executeProductsBlocksWithError:error];
}

- (void)handleDeferredTransaction:(SKPaymentTransaction *)transaction forProduct:(SKProduct *)product {
  NSError *error = [QONErrors deferredTransactionError];
  
  [self handleFailedTransaction:transaction forProduct:product error:error];
}

- (void)handleFailedTransaction:(SKPaymentTransaction *)transaction forProduct:(SKProduct *)product {
  NSError *error = [QONErrors errorFromTransactionError:transaction.error];
  
  [self handleFailedTransaction:transaction forProduct:product error:error];
}

- (BOOL)paymentQueue:(SKPaymentQueue *)queue shouldAddStorePayment:(SKPayment *)payment forProduct:(SKProduct *)product {
  __block __weak QNProductCenterManager *weakSelf = self;
  
  if ([self.promoPurchasesDelegate respondsToSelector:@selector(shouldPurchasePromoProductWithIdentifier:executionBlock:)]) {
    [self.promoPurchasesDelegate shouldPurchasePromoProductWithIdentifier:product.productIdentifier executionBlock:^(QONPurchaseCompletionHandler _Nonnull completion) {
      // Convert legacy completion to PurchaseResult completion
      void(^resultCompletion)(QONPurchaseResult *) = ^(QONPurchaseResult *result) {
        if (completion) {
          if (result.isSuccessful) {
            run_block_on_main(completion, result.entitlements ?: @{}, nil, NO);
          } else if (result.isCanceledByUser) {
            run_block_on_main(completion, @{}, nil, YES);
          } else if (result.isPending) {
            NSError *pendingError = [QONErrors errorWithQONErrorCode:QONErrorCodePurchasePending];
            run_block_on_main(completion, @{}, pendingError, NO);
          } else {
            NSError *error = result.error ?: [QONErrors errorWithQONErrorCode:QONErrorCodeUnknown];
            run_block_on_main(completion, @{}, error, NO);
          }
        }
      };
      
      weakSelf.purchasingBlocks[product.productIdentifier] = resultCompletion;
      
      [weakSelf.storeKitService purchaseProduct:product];
    }];
    
    return NO;
  }
  
  return YES;
}

- (void)storeEntitlements:(NSDictionary<NSString *, QONEntitlement *> *)entitlements {
  self.entitlements = entitlements;
  NSDate *currentDate = [NSDate date];
  
  [self.persistentStorage storeDouble:currentDate.timeIntervalSince1970 forKey:kKeyQUserDefaultsPermissionsTimestamp];
  [self.persistentStorage storeObject:entitlements forKey:kKeyQUserDefaultsPermissions];
}

- (NSDictionary<NSString *, QONEntitlement *> * _Nullable)getActualEntitlementsForDefaultState:(BOOL)defaultState {
  if (self.entitlements) {
    return self.entitlements;
  }
  
  NSDictionary<NSString *, QONEntitlement *> *entitlements = [self.persistentStorage loadObjectForKey:kKeyQUserDefaultsPermissions];
  NSTimeInterval cachedPermissionsTimestamp = [self cachedPermissionsTimestamp];
  BOOL isCacheOutdated = [QNUtils isPermissionsOutdatedForDefaultState:defaultState cacheDataTimeInterval:cachedPermissionsTimestamp cacheLifetime:self.cacheLifetime];

  if (!isCacheOutdated) {
    self.entitlements = entitlements;
  }
  
  return self.entitlements;
}

- (NSTimeInterval)cachedPermissionsTimestamp {
  return [self.persistentStorage loadDoubleForKey:kKeyQUserDefaultsPermissionsTimestamp];
}

- (void)resetActualPermissionsCache {
  self.entitlements = nil;
  [self.persistentStorage removeObjectForKey:kKeyQUserDefaultsPermissions];
  [self.persistentStorage removeObjectForKey:kKeyQUserDefaultsPermissionsTimestamp];
}

- (void)handleUserSwitchIfNeededWithResult:(QONLaunchResult *)result {
  if (!result || result.uid.length == 0) {
    return;
  }

  NSString *currentUserID = [self.userInfoService obtainUserID];
  if ([currentUserID isEqualToString:result.uid]) {
    return;
  }

  QONVERSION_LOG(@"🔄 Restore: user switch detected from %@ to %@", currentUserID, result.uid);

  [self.userInfoService storeIdentity:result.uid];
  [[QNAPIClient shared] setUserID:result.uid];
  [self.remoteConfigManager userHasBeenChanged];
  [self resetActualPermissionsCache];
}

// MARK: - Move to separate file

- (void)handlePurchaseResult:(NSDictionary<NSString *, QONEntitlement *> *)result
                       error:(NSError *)error
                   cancelled:(BOOL)cancelled
                 transaction:(SKPaymentTransaction *)transaction
                     product:(SKProduct *)product
                  completion:(QONPurchaseCompletionHandler)completion {
  if (error) {
    if ([self shouldCalculateEntitlementsForError:error]) {
      NSDictionary<NSString *, QONEntitlement *> *calculatedEntitlements = [self calculateEntitlementsForTransactions:@[transaction] products:@[product]];
      run_block_on_main(completion, calculatedEntitlements, nil, cancelled);
    } else {
      run_block_on_main(completion, @{}, error, cancelled);
    }
  } else {
    run_block_on_main(completion, result, nil, cancelled);
  }
}

- (NSDictionary<NSString *, QONEntitlement *> *)calculateEntitlementsForRestoredTransactions:(NSArray<SKPaymentTransaction *> *)transactions
                                                                                 products:(NSArray<SKProduct *> *)products {
  NSSortDescriptor *dateDescriptor = [NSSortDescriptor sortDescriptorWithKey:@"transactionDate" ascending:NO];
  NSArray *sortDescriptors = [NSArray arrayWithObject:dateDescriptor];
  NSArray *sortedTransactions = [transactions sortedArrayUsingDescriptors:sortDescriptors];

  NSMutableDictionary *resultTransactionsDict = [NSMutableDictionary new];
  for (SKPaymentTransaction *transaction in sortedTransactions) {
    if (resultTransactionsDict[transaction.payment.productIdentifier] == nil) {
      resultTransactionsDict[transaction.payment.productIdentifier] = transaction;
    }
  }

  return [self calculateEntitlementsForTransactions:resultTransactionsDict.allValues products:products];
}

- (NSDictionary<NSString *, QONEntitlement *> *)calculateEntitlementsForTransactions:(NSArray<SKPaymentTransaction *> *)transactions
                                                                            products:(NSArray<SKProduct *> *)products {
  NSMutableDictionary<NSString *, QONEntitlement *> *resultEntitlements = [NSMutableDictionary new];
  NSMutableDictionary<NSString *, SKProduct *> *productsMap = [NSMutableDictionary new];

  for (SKProduct *product in products) {
    productsMap[product.productIdentifier] = product;
  }

  NSMutableDictionary<NSString *, QONProduct *> *qonversionProductsMap = [NSMutableDictionary new];
  NSDictionary<NSString *, QONProduct *> *qonversionProducts = self.launchError ? [self getActualProducts] : self.launchResult.products;
  for (QONProduct *value in qonversionProducts.allValues) {
    if (value.storeID.length > 0) {
      qonversionProductsMap[value.storeID] = value;
    }
  }

  if (@available(iOS 11.2, macOS 10.13.2, watchOS 6.2, tvOS 11.2, *)) {
    for (SKPaymentTransaction *transaction in transactions) {
      SKProduct *product = productsMap[transaction.payment.productIdentifier];
      NSDate *expirationDate = [QNUtils calculateExpirationDateForPeriod:product.subscriptionPeriod fromDate:transaction.transactionDate];
      if (!expirationDate || [expirationDate compare:[NSDate date]] == NSOrderedDescending) {
        NSDictionary<NSString *, QONEntitlement *> *entitlements = [self createEntitlementsForProductsMap:qonversionProductsMap transaction:transaction expirationDate:expirationDate];

        [resultEntitlements addEntriesFromDictionary:entitlements];
      }
    }
  } else {
    for (SKPaymentTransaction *transaction in transactions) {
      QONProduct *qonversionProduct = qonversionProductsMap[transaction.payment.productIdentifier];
      NSDate *expirationDate = [QNUtils calculateExpirationDateForProduct:qonversionProduct fromDate:transaction.transactionDate];
      if (!expirationDate || [expirationDate compare:[NSDate date]] == NSOrderedDescending) {
        NSDictionary<NSString *, QONEntitlement *> *entitlements = [self createEntitlementsForProductsMap:qonversionProductsMap transaction:transaction expirationDate:expirationDate];

        [resultEntitlements addEntriesFromDictionary:entitlements];
      }
    }
  }

  resultEntitlements = [self mergeEntitlements:resultEntitlements];
  
  NSDictionary<NSString *, QONEntitlement *> *resultEntitlementsCopy = [resultEntitlements copy];

  [self storeEntitlements:resultEntitlementsCopy];

  return resultEntitlementsCopy;
}

- (NSMutableDictionary<NSString *, QONEntitlement *> *)mergeEntitlements:(NSMutableDictionary *)entitlements {
  NSDictionary *currentEntitlements = [self getActualEntitlementsForDefaultState:NO];
  NSMutableDictionary<NSString *, QONEntitlement *> *resultEntitlements = currentEntitlements ? [currentEntitlements mutableCopy] : [NSMutableDictionary new];

  for (QONEntitlement *entitlement in entitlements.allValues) {
    QONEntitlement *currentEntitlement = resultEntitlements[entitlement.entitlementID];
    if (!currentEntitlement || !currentEntitlement.isActive || [entitlement.expirationDate compare:currentEntitlement.expirationDate] == NSOrderedDescending) {
      resultEntitlements[entitlement.entitlementID] = entitlement;
    }
  }

  return resultEntitlements;
}

- (NSDictionary<NSString *, QONEntitlement *> *)createEntitlementsForProductsMap:(NSDictionary *)productsMap
                                                                     transaction:(SKPaymentTransaction *)transaction
                                                                  expirationDate:(NSDate *)expirationDate {
  NSMutableDictionary<NSString *, QONEntitlement *> *resultEntitlements = [NSMutableDictionary new];

  QONProduct *qonversionProduct = productsMap[transaction.payment.productIdentifier];
  
  if (self.productsEntitlementsRelation.count == 0) {
    [self actualizeFallbackData];
    self.productsEntitlementsRelation = self.fallbackData.productsEntitlementsRelation;
  }

  NSArray<NSString *> *entitlementsIds = self.productsEntitlementsRelation[qonversionProduct.qonversionID];
  for (NSString *entitlementId in entitlementsIds) {
    QONEntitlement *entitlement = [self createEntitlementsForId:entitlementId qonversionProduct:qonversionProduct transaction:transaction expirationDate:expirationDate];

    resultEntitlements[entitlement.entitlementID] = entitlement;
  }

  return [resultEntitlements copy];
}

- (QONEntitlement *)createEntitlementsForId:(NSString *)entitlementId
                       qonversionProduct:(QONProduct *)qonversionProduct
                             transaction:(SKPaymentTransaction *)transaction
                          expirationDate:(NSDate *)expirationDate {
  QONEntitlement *entitlement = [[QONEntitlement alloc] init];
  entitlement.entitlementID = entitlementId;
  entitlement.isActive = YES;
  entitlement.renewState = QONEntitlementRenewStateUnknown;
  entitlement.source = QONEntitlementSourceAppStore;
  entitlement.productID = qonversionProduct.qonversionID;
  entitlement.startedDate = transaction.transactionDate;
  entitlement.expirationDate = expirationDate;
  entitlement.transactions = @[];

  return entitlement;
}

- (void)actualizeUserInfo {
  NSString *qonversionId = [self.userInfoService obtainUserID];
  NSString *identityId = [self.userInfoService obtainCustomIdentityUserID];

  QONUser *actualUser = [[QONUser alloc] initWithID:qonversionId originalAppVersion:self.user.originalAppVersion identityId:identityId ];
  
  self.user = actualUser;
}

- (void)handlePendingRequests:(NSError *)lastError {
  if (!self.launchingFinished || self.restoreInProgress || self.identityInProgress) {
    return;
  }

  if (self.pendingIdentityUserID) {
    [self identify:self.pendingIdentityUserID completion:nil];
  } else if (self.unhandledLogoutAvailable) {
    [self handleLogout];
  } else {
    [self.remoteConfigManager handlePendingRequests];
    [self executeEntitlementsBlocksWithError:lastError];
  }
}

- (void)addIdentityCompletion:(NSString *)identityId completion:(nullable QONUserInfoCompletionHandler)completion {
    if (!completion) {
        return;
    }

    NSMutableArray *completions = self.pendingIdentityBlocks[identityId];
    if (!completions) {
        completions = [NSMutableArray new];
        self.pendingIdentityBlocks[identityId] = completions;
    }
    [completions addObject:completion];
}

// Takes the callbacks of an identify attempt only while no logout (or, for a binding
// repair, no newer identify) invalidated it, so a late phase cannot take the callbacks
// of a newer identify with the same id (SUP3-239).
- (NSArray<QONUserInfoCompletionHandler> *)takeIdentityCompletions:(NSString *)identityId logoutCounter:(NSUInteger)logoutCounter repairToken:(NSUInteger)repairToken {
    __block NSArray<QONUserInfoCompletionHandler> *completions;
    [self performIfCurrent:[self isIdentifyCurrent:logoutCounter repairToken:repairToken identityId:identityId] writes:^{
        completions = self.pendingIdentityBlocks[identityId];
        self.pendingIdentityBlocks[identityId] = nil;
        if (repairToken > 0) {
            // The repair is finishing: later repeats of its id no longer join it.
            self.isRepairInFlight = NO;
        }
    }];
    return completions;
}

// Same result as the error branch of executeEntitlementsBlocksWithError:, but only takes
// the callbacks; the caller holds the manager lock and delivers them after releasing it.
- (void (^)(void))takeEntitlementsBlocksFailingWithError:(NSError *)error {
    NSArray<QONEntitlementsCompletionHandler> *blocks = [self.entitlementsBlocks copy];
    if (blocks.count == 0) {
        return nil;
    }
    [self.entitlementsBlocks removeAllObjects];
    NSDictionary<NSString *, QONEntitlement *> *result = self.pendingIdentityUserID.length > 0 ? @{} : ([self getActualEntitlementsForDefaultState:NO] ?: @{});
    __block __weak QNProductCenterManager *weakSelf = self;
    return ^{
        [weakSelf fireEntitlementsBlocks:blocks result:result error:error];
    };
}

- (NSError *)identifyInterruptedByLogoutError {
    return [QONErrors errorWithCode:QONErrorCodeUnknown message:@"Identify was interrupted by logout"];
}

- (NSError *)identifySupersededError {
    return [QONErrors errorWithCode:QONErrorCodeUnknown message:@"Identify was superseded by a newer identify"];
}

- (void)fireIdentitySuccess:(NSString *)identityId logoutCounter:(NSUInteger)logoutCounter repairToken:(NSUInteger)repairToken {
    NSArray *completions = [self takeIdentityCompletions:identityId logoutCounter:logoutCounter repairToken:repairToken];
    if (!completions) {
        return;
    }

    // userInfo: can deliver later (after a launch, or after a hop to the main queue).
    __block __weak QNProductCenterManager *weakSelf = self;
    [self userInfo:^(QONUser * _Nullable user, NSError * _Nullable error) {
        [weakSelf deliverIdentityCompletions:completions user:user error:error logoutCounter:logoutCounter repairToken:repairToken];
    }];
}

- (void)fireIdentityError:(NSError * _Nullable)error identityId:(NSString *)identityId logoutCounter:(NSUInteger)logoutCounter repairToken:(NSUInteger)repairToken {
    NSArray *completions = [self takeIdentityCompletions:identityId logoutCounter:logoutCounter repairToken:repairToken];
    if (!completions) {
        return;
    }
    [self deliverIdentityCompletions:completions user:nil error:error logoutCounter:logoutCounter repairToken:repairToken];
}

// Delivers an identify result on the main queue (right away when already on it), checking
// the attempt again right before each callback, since a reply can be delivered after a hop
// and an earlier callback may log out: after a logout the app gets the interruption error,
// not the old account's result, and a binding repair superseded by a newer identify gets
// the superseded error. The lock is held only for the check (SUP3-239).
- (void)deliverIdentityCompletions:(NSArray<QONUserInfoCompletionHandler> *)completions
                              user:(QONUser * _Nullable)user
                             error:(NSError * _Nullable)error
                     logoutCounter:(NSUInteger)logoutCounter
                       repairToken:(NSUInteger)repairToken {
    BOOL (^isLoggedIn)(void) = [self isIdentifyCurrent:logoutCounter];
    BOOL (^isCurrent)(void) = [self isIdentifyCurrent:logoutCounter repairToken:repairToken];
    NSError *interruptionError = [self identifyInterruptedByLogoutError];
    NSError *supersededError = [self identifySupersededError];
    __block __weak QNProductCenterManager *weakSelf = self;
    void (^deliver)(void) = ^{
        for (QONUserInfoCompletionHandler completion in completions) {
            BOOL isStillCurrent = [weakSelf performIfCurrent:isCurrent writes:^{}];
            BOOL isStillLoggedIn = isStillCurrent || [weakSelf performIfCurrent:isLoggedIn writes:^{}];
            if (isStillCurrent) {
                completion(user, error);
            } else {
                completion(nil, isStillLoggedIn ? supersededError : interruptionError);
            }
        }
    };
    if ([NSThread isMainThread]) {
        deliver();
    } else {
        dispatch_async(dispatch_get_main_queue(), deliver);
    }
}


@end
