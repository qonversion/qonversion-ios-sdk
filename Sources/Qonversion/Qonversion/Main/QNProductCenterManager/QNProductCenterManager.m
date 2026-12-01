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

static BOOL QNHasUserID(id value) {
  return [value isKindOfClass:NSString.class] && [value length] > 0;
}

typedef struct {
  NSUInteger accountGeneration;
  NSUInteger restoreAttempt;
  BOOL isHistoricalRestore;
} QNRestoredTransactionContext;

typedef struct {
  NSUInteger accountGeneration;
  NSUInteger identityGeneration;
} QNLaunchContext;

typedef void (^QNAccountLaunchCompletionHandler)(QONLaunchResult *result, NSError *error, QNLaunchContext context);

@interface QNPendingPurchase : NSObject
@property (nonatomic, assign) NSUInteger accountGeneration;
@property (nonatomic, copy) QONPurchaseResultCompletionHandler completion;
@end
@implementation QNPendingPurchase
@end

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
@property (nonatomic, strong) NSMapTable<SKPaymentTransaction *, NSValue *> *restoredTransactionContexts;

@property (nonatomic, strong) NSMutableDictionary<NSString *, QNPendingPurchase *> *pendingPurchases;
@property (nonatomic, strong) NSMutableSet<NSString *> *obsoletePurchaseTransactions;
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
@property (nonatomic, assign) NSUInteger launchesInProgress;
@property (nonatomic, assign) BOOL productsLoading;
@property (nonatomic, assign) BOOL restoreInProgress;
@property (nonatomic, assign) BOOL storeKitRestoreInProgress;
@property (nonatomic, assign) NSUInteger historicalRestoreAttempt;
@property (nonatomic, assign) NSUInteger historicalRestoreGeneration;
@property (nonatomic, assign) BOOL receiptRestoreInProgress;
@property (nonatomic, assign) BOOL receiptRestoreLaunchInProgress;
@property (nonatomic, assign) NSUInteger receiptRestoreGeneration;
@property (nonatomic, assign) BOOL awaitingRestoreResult;
@property (nonatomic, assign) BOOL identityInProgress;
@property (nonatomic, assign) BOOL identityLaunchInProgress;
@property (atomic, assign) NSUInteger identityGeneration;
@property (atomic, assign) NSUInteger accountGeneration;
@property (nonatomic, assign) BOOL unhandledLogoutAvailable;
@property (nonatomic, copy) NSString *activeIdentityUserID;
@property (nonatomic, copy) NSString *pendingIdentityUserID;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSMutableArray<QONUserInfoCompletionHandler> *> *pendingIdentityBlocks;

- (void)launchTrackingAccount:(QONRequestTrigger)requestTrigger completion:(QNAccountLaunchCompletionHandler)completion;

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
    _restoredTransactionContexts = [[NSMapTable alloc] initWithKeyOptions:NSPointerFunctionsWeakMemory | NSPointerFunctionsObjectPointerPersonality
                                                             valueOptions:NSPointerFunctionsStrongMemory
                                                                 capacity:0];
    
    _apiClient = [QNAPIClient shared];
    _storeKitService = [[QNStoreKitService alloc] initWithDelegate:self];
    
    _persistentStorage = localStorage;
    [self transferCachedPermissionsIfNeeded];
    _productsEntitlementsRelation = [_persistentStorage loadObjectForKey:kKeyQUserDefaultsProductsPermissionsRelation];
    
    _pendingPurchases = [NSMutableDictionary new];
    _obsoletePurchaseTransactions = [NSMutableSet new];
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
  __weak QNProductCenterManager *weakSelf = self;

  [self launchTrackingAccount:requestTrigger completion:^(QONLaunchResult *result, NSError *error, QNLaunchContext context) {
    QNProductCenterManager *manager = weakSelf;
    BOOL obsolete;
    @synchronized (manager) {
      obsolete = context.accountGeneration != manager.accountGeneration;
      if (!obsolete) {
        [manager storeLaunchResultIfNeeded:result];
        manager.launchResult = result;
        manager.launchError = error;
      }
    }

    if (obsolete) {
      if (requestTrigger != QONRequestTriggerIdentify || context.identityGeneration == manager.identityGeneration) {
        QONLaunchResult *cancelledResult = [QONLaunchResult new];
        NSError *cancellation = [manager identityCancellationError];
        run_block_on_main(completion, cancelledResult, cancellation);
        [manager executeUserBlocks];
        [manager handlePendingRequests:nil];
      }
      return;
    }

    [weakSelf executeUserBlocks];
    
    NSArray *storeProducts = [weakSelf.storeKitService getLoadedProducts];
    if (!weakSelf.productsLoading && storeProducts.count == 0) {
      [weakSelf loadProducts];
    }

    [weakSelf handlePendingRequests:error];
    
    if (completion) {
      QONLaunchCompletionHandler guardedCompletion = ^(QONLaunchResult *value, NSError *error) {
        if (context.accountGeneration == manager.accountGeneration) {
          completion(value, error);
        } else if (requestTrigger != QONRequestTriggerIdentify || context.identityGeneration == manager.identityGeneration) {
          completion([QONLaunchResult new], [manager identityCancellationError]);
        }
      };
      run_block_on_main(guardedCompletion, result, error);
    }
    
    if (error) {
      QONVERSION_LOG(@"❗️ Request failed %@", error.description);
    }
  }];
}

- (void)identify:(NSString *)identityId completion:(nullable QONUserInfoCompletionHandler)completion {
  NSArray<QONUserInfoCompletionHandler> *cachedCompletions;
  QNLaunchContext cachedContext;
  QONUser *cachedUser = nil;
  NSError *cachedError = nil;
  @synchronized (self) {
    self.unhandledLogoutAvailable = NO;
    NSString *pendingID = self.pendingIdentityUserID;
    if (pendingID && ![pendingID isEqualToString:self.activeIdentityUserID] && ![pendingID isEqualToString:identityId]) {
      self.pendingIdentityUserID = nil;
      NSArray<QONUserInfoCompletionHandler> *superseded = [self takeIdentityCompletions:pendingID];
      dispatch_async(dispatch_get_main_queue(), ^{
        [self deliverIdentityCompletions:superseded user:nil error:[self identityCancellationError]];
      });
    }

    NSString *currentIdentityId = [self.userInfoService obtainCustomIdentityUserID];
    // An older SDK could cache the external ID on the installation UID.
    BOOL canUseCachedIdentity = self.launchingFinished && ![self isRestoringCurrentAccount] && !self.identityInProgress && !self.launchError &&
      [currentIdentityId isEqualToString:identityId] && [self.userInfoService hasSwitchedFromOriginalUser];
    [self addIdentityCompletion:identityId completion:completion];
    if (canUseCachedIdentity) {
      cachedCompletions = [self takeIdentityCompletions:identityId];
      cachedContext = (QNLaunchContext){self.accountGeneration, self.identityGeneration};
      if (cachedCompletions.count > 0) {
        [self actualizeUserInfo];
        cachedUser = self.user;
        cachedError = self.launchError;
      }
    } else {

      self.pendingIdentityUserID = identityId;
      if ([self.activeIdentityUserID isEqualToString:identityId]) {
        return;
      }
      if (!self.launchingFinished || [self isRestoringCurrentAccount] || self.identityInProgress) {
        return;
      }

      self.identityInProgress = YES;
      self.activeIdentityUserID = identityId;
      if (self.launchError) {
        NSUInteger generation = self.identityGeneration;
        __weak QNProductCenterManager *weakSelf = self;
        [self launchWithTrigger:QONRequestTriggerIdentify completion:^(QONLaunchResult *result, NSError *error) {
          QNProductCenterManager *manager = weakSelf;
          if (error) {
            [manager finishIdentity:identityId generation:generation error:error];
            return;
          }
          @synchronized (manager) {
            if (generation != manager.identityGeneration) {
              return;
            }
            NSString *cachedID = [manager.userInfoService obtainCustomIdentityUserID];
            if (![cachedID isEqualToString:identityId] || ![manager.userInfoService hasSwitchedFromOriginalUser]) {
              [manager processIdentity:identityId];
              return;
            }
          }
          [manager finishIdentity:identityId generation:generation error:nil];
        }];
      } else {
        [self processIdentity:identityId];
      }
      return;
    }
  }

  if (cachedCompletions.count > 0) {
    dispatch_async(dispatch_get_main_queue(), ^{
      [self deliverIdentityCompletions:cachedCompletions context:cachedContext user:cachedUser error:cachedError];
    });
  }
}

- (void)processIdentity:(NSString *)identityId {
  NSUInteger generation = self.identityGeneration;
  __weak QNProductCenterManager *weakSelf = self;
  [self.identityManager identify:identityId completion:^(NSString *result, NSError *error) {
    // The transport can complete synchronously, including on rate-limit failures.
    dispatch_async(dispatch_get_main_queue(), ^{
      QNProductCenterManager *manager = weakSelf;
      if (!error) {
        @synchronized (manager) {
          if (generation != manager.identityGeneration) {
            return;
          }
          NSString *currentUserID = [manager.userInfoService obtainUserID];
          // Store both values under the same lock used by logout.
          [manager.userInfoService storeIdentity:result];
          [manager.userInfoService storeCustomIdentityUserID:identityId];

          if (![currentUserID isEqualToString:result]) {
            NSArray<QNRestoreCompletionHandler> *cancelledRestores = [manager cancelRestoresForAccountChange];
            [manager cancelPendingPurchaseCallbacks];
            if (cancelledRestores.count > 0) {
              dispatch_async(dispatch_get_main_queue(), ^{
                NSError *cancellation = [manager identityCancellationError];
                for (QNRestoreCompletionHandler completion in cancelledRestores) {
                  completion(@{}, cancellation);
                }
              });
            }
            manager.accountGeneration++;
            [[QNAPIClient shared] setUserID:result];
            [manager.remoteConfigManager userHasBeenIdentified];
            [manager resetActualPermissionsCache];
            [manager launchWithTrigger:QONRequestTriggerIdentify completion:^(QONLaunchResult *result, NSError *error) {
              [weakSelf finishIdentity:identityId generation:generation error:error];
            }];
            return;
          }
          // Targeting may change even if the server keeps the same UID.
          [manager.remoteConfigManager invalidateRemoteConfigsCache];
        }
      }
      [manager finishIdentity:identityId generation:generation error:error];
    });
  }];
}

- (void)finishIdentity:(NSString *)identityId generation:(NSUInteger)generation error:(NSError *)error {
  NSArray<QONUserInfoCompletionHandler> *completions;
  NSArray<QONEntitlementsCompletionHandler> *entitlementCompletions = nil;
  QONUser *user = nil;
  BOOL anotherIdentityIsPending;
  NSUInteger accountGeneration;
  @synchronized (self) {
    if (generation != self.identityGeneration) {
      return;
    }
    accountGeneration = self.accountGeneration;
    self.identityInProgress = NO;
    self.activeIdentityUserID = nil;
    anotherIdentityIsPending = self.pendingIdentityUserID && ![self.pendingIdentityUserID isEqualToString:identityId];
    if (!anotherIdentityIsPending) {
      self.pendingIdentityUserID = nil;
    }
    completions = [self takeIdentityCompletions:identityId];
    if (error && !anotherIdentityIsPending) {
      entitlementCompletions = [self.entitlementsBlocks copy];
      [self.entitlementsBlocks removeAllObjects];
    } else if (!error) {
      [self actualizeUserInfo];
      user = self.user;
    }
  }

  if (error && !anotherIdentityIsPending) {
    if (accountGeneration == self.accountGeneration) {
      [self.remoteConfigManager userChangingRequestFailedWithError:error];
    }
    [self fireEntitlementsBlocks:entitlementCompletions result:@{} error:error generation:accountGeneration];
  }
  [self handlePendingRequests:anotherIdentityIsPending ? nil : error];

  QNLaunchContext context = (QNLaunchContext){accountGeneration, generation};
  [self deliverIdentityCompletions:completions context:context user:user error:error];
}

- (void)logout {
  NSArray<NSArray<QONUserInfoCompletionHandler> *> *pendingCompletions;
  NSArray<QNRestoreCompletionHandler> *cancelledRestores;
  NSArray<QONUserInfoCompletionHandler> *cancelledUserRequests;
  NSArray<QONEntitlementsCompletionHandler> *cancelledEntitlementRequests;
  BOOL interruptedRestore;
  BOOL interruptedIdentity;
  BOOL interruptedLaunch;
  @synchronized (self) {
    interruptedRestore = [self isRestoringCurrentAccount] || self.receiptRestoreInProgress;
    cancelledRestores = [self cancelRestoresForAccountChange];
    [self cancelPendingPurchaseCallbacks];
    cancelledUserRequests = [self.userInfoBlocks copy];
    cancelledEntitlementRequests = [self.entitlementsBlocks copy];
    [self.userInfoBlocks removeAllObjects];
    [self.entitlementsBlocks removeAllObjects];
    self.identityGeneration++;
    self.accountGeneration++;
    interruptedIdentity = self.identityInProgress;
    interruptedLaunch = self.identityLaunchInProgress;
    self.identityInProgress = NO;
    self.activeIdentityUserID = nil;
    self.pendingIdentityUserID = nil;
    if (interruptedLaunch) {
      self.identityLaunchInProgress = NO;
      self.launchesInProgress--;
      self.launchingFinished = self.launchesInProgress == 0;
    }
    pendingCompletions = self.pendingIdentityBlocks.allValues;
    [self.pendingIdentityBlocks removeAllObjects];

    BOOL hadIdentity = [self.userInfoService obtainCustomIdentityUserID].length > 0;
    [self.userInfoService storeCustomIdentityUserID:nil];
    if ([self.identityManager logoutIfNeeded]) {
      self.unhandledLogoutAvailable = YES;
      [self.remoteConfigManager userHasBeenChanged];
      NSString *userID = [self.userInfoService obtainUserID];
      [[QNAPIClient shared] setUserID:userID];
      [self resetActualPermissionsCache];
    } else if (hadIdentity) {
      // The targeting account changed even though the underlying UID stayed the same.
      [self.remoteConfigManager userHasBeenChanged];
    }
  }

  NSError *cancellation = [self identityCancellationError];
  for (QONUserInfoCompletionHandler completion in cancelledUserRequests) {
    run_block_on_main(completion, nil, cancellation);
  }
  for (QONEntitlementsCompletionHandler completion in cancelledEntitlementRequests) {
    run_block_on_main(completion, @{}, cancellation);
  }
  if (interruptedIdentity || interruptedRestore) {
    [self handlePendingRequests:nil];
  }
  if (cancelledRestores.count > 0) {
    for (QNRestoreCompletionHandler completion in cancelledRestores) {
      run_block_on_main(completion, @{}, cancellation);
    }
  }
  if (pendingCompletions.count > 0) {
    for (NSArray<QONUserInfoCompletionHandler> *blocks in pendingCompletions) {
      [self deliverIdentityCompletions:blocks user:nil error:cancellation];
    }
  }
}

- (NSError *)identityCancellationError {
  return [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorCancelled userInfo:nil];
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
  QONUser *user;
  NSError *error;
  NSUInteger generation;
  @synchronized (self) {
    if (!self.launchingFinished || self.receiptRestoreLaunchInProgress) {
      [self.userInfoBlocks addObject:completion];
      return;
    }
    [self actualizeUserInfo];
    user = self.user;
    error = self.launchError;
    generation = self.accountGeneration;
  }
  [self deliverUserInfoCompletion:completion user:user error:error generation:generation];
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
  }
  [self handlePendingRequests:nil];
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
    if ([error.domain isEqualToString:NSURLErrorDomain] && error.code == NSURLErrorCancelled) {
      [weakSelf handlePurchaseError:error completion:completion];
      return;
    }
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
  NSUInteger generation = self.accountGeneration;
  QONProductsCompletionHandler productsCompletion = ^(NSDictionary<NSString *, QONProduct *> *result, NSError  *_Nullable error) {
    if (generation != self.accountGeneration) {
      error = [self identityCancellationError];
    }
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
  
  NSError *error;
  NSString *productID = product.storeID;
  @synchronized (self) {
    if (productID.length > 0 && self.pendingPurchases[productID]) {
      error = [self purchaseBusyError];
    } else {
      NSString *identityId = [self.userInfoService obtainCustomIdentityUserID];
      if (productID.length > 0) {
        [self reservePurchase:productID completion:completion];
        if ([_storeKitService purchase:productID options:options identityId:identityId]) {
          [self updatePurchaseOptions:options storeProductId:productID];
          return;
        }
        [self.pendingPurchases removeObjectForKey:productID];
      }
      QONVERSION_LOG(@"❌ Store product with id: %@ not found", product.storeID);
      error = [QONErrors errorWithQONErrorCode:QONErrorCodeProductNotFound];
    }
  }
  dispatch_async(dispatch_get_main_queue(), ^{
    [self handlePurchaseError:error completion:completion];
  });
}

- (void)reservePurchase:(NSString *)productID completion:(QONPurchaseResultCompletionHandler)completion {
  QNPendingPurchase *pending = [QNPendingPurchase new];
  pending.accountGeneration = self.accountGeneration;
  pending.completion = completion;
  self.pendingPurchases[productID] = pending;
}

- (NSError *)purchaseBusyError {
  return [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorResourceUnavailable
                         userInfo:@{NSLocalizedDescriptionKey: @"A purchase for this product is still finishing."}];
}

- (void)cancelPendingPurchaseCallbacks {
  NSMutableArray<QONPurchaseResultCompletionHandler> *cancelled = [NSMutableArray new];
  for (QNPendingPurchase *pending in self.pendingPurchases.allValues) {
    if (pending.completion) {
      [cancelled addObject:pending.completion];
      pending.completion = nil;
    }
  }
  if (cancelled.count > 0) {
    dispatch_async(dispatch_get_main_queue(), ^{
      QONPurchaseResult *result = [QONPurchaseResult errorWithError:[self identityCancellationError]];
      for (QONPurchaseResultCompletionHandler completion in cancelled) {
        completion(result);
      }
    });
  }
}

- (void)handlePurchaseError:(NSError *)error 
                 completion:(nonnull QONPurchaseResultCompletionHandler)completion {
  QONPurchaseResult *purchaseResult = [QONPurchaseResult errorWithError:error];
  run_block_on_main(completion, purchaseResult);
}


- (void)restoreReceipt:(QNRestoreCompletionHandler)completion {
  NSUInteger generation;
  NSArray<QNRestoreCompletionHandler> *superseded = nil;
  @synchronized (self) {
    generation = self.accountGeneration;
    if (self.receiptRestoreInProgress && generation != self.receiptRestoreGeneration) {
      superseded = [self.receiptRestoreBlocks copy];
      [self.receiptRestoreBlocks removeAllObjects];
      self.receiptRestoreInProgress = NO;
      self.receiptRestoreLaunchInProgress = NO;
    }
    if (completion) {
      [self.receiptRestoreBlocks addObject:completion];
    }
    if (self.receiptRestoreInProgress) {
      return;
    }
    self.receiptRestoreInProgress = YES;
    self.receiptRestoreGeneration = generation;
  }

  for (QNRestoreCompletionHandler block in superseded) {
    run_block_on_main(block, @{}, [self identityCancellationError]);
  }
  __weak QNProductCenterManager *weakSelf = self;
  [self.storeKitService receipt:^(NSString *receipt) {
    // StoreKit can invoke receipt callbacks synchronously under its own lock.
    dispatch_async(dispatch_get_main_queue(), ^{
      QNProductCenterManager *manager = weakSelf;
      @synchronized (manager) {
        if (manager.receiptRestoreInProgress && generation == manager.receiptRestoreGeneration &&
            generation == manager.accountGeneration) {
          manager.receiptRestoreLaunchInProgress = YES;
          [manager launchTrackingAccount:QONRequestTriggerRestore completion:^(QONLaunchResult *result, NSError *error, QNLaunchContext context) {
            [weakSelf finishReceiptRestore:result error:error generation:context.accountGeneration];
          }];
          return;
        }
      }
      [manager finishReceiptRestore:nil error:[manager identityCancellationError] generation:generation];
    });
  }];
}

- (void)finishReceiptRestore:(QONLaunchResult *)result error:(NSError *)error generation:(NSUInteger)generation {
  NSArray<QNRestoreCompletionHandler> *completions = nil;
  NSDictionary *entitlements = @{};
  NSError *launchError = nil;
  NSUInteger completedGeneration = generation;
  BOOL accepted = NO;
  @synchronized (self) {
    if (self.receiptRestoreInProgress && generation == self.receiptRestoreGeneration) {
      completions = [self takeReceiptRestoreCompletions];
      accepted = generation == self.accountGeneration;
      if (accepted) {
        if (!error) {
          [self handleUserSwitchIfNeededWithResult:result];
        }
        if (!error || (QNHasUserID(result.uid) && [result.uid isEqualToString:[self.userInfoService obtainUserID]])) {
          [self storeLaunchResultIfNeeded:result];
          self.launchResult = result;
          entitlements = result.entitlements ?: @{};
        }
        self.launchError = error;
        launchError = error;
      }
      completedGeneration = self.accountGeneration;
    }
  }

  [self executeUserBlocks];
  if (accepted && !self.productsLoading && [self.storeKitService getLoadedProducts].count == 0) {
    [self loadProducts];
  }
  [self handlePendingRequests:launchError];
  for (QNRestoreCompletionHandler block in completions) {
    if (accepted && completedGeneration == self.accountGeneration) {
      run_block_on_main(block, entitlements, error);
    } else {
      run_block_on_main(block, @{}, [self identityCancellationError]);
    }
  }
}

- (NSArray<QNRestoreCompletionHandler> *)takeReceiptRestoreCompletions {
  self.receiptRestoreInProgress = NO;
  self.receiptRestoreLaunchInProgress = NO;
  NSArray<QNRestoreCompletionHandler> *completions = [self.receiptRestoreBlocks copy];
  [self.receiptRestoreBlocks removeAllObjects];
  return completions;
}

- (NSArray<QNRestoreCompletionHandler> *)cancelRestoresForAccountChange {
  NSArray<QNRestoreCompletionHandler> *historical;
  if (self.storeKitRestoreInProgress) {
    historical = [self.restorePurchasesBlocks copy];
    [self.restorePurchasesBlocks removeAllObjects];
    self.restoredTransactions = nil;
  } else {
    historical = [self takeHistoricalRestoreCompletions];
  }
  return [historical arrayByAddingObjectsFromArray:[self takeReceiptRestoreCompletions]];
}

- (BOOL)isRestoringCurrentAccount {
  @synchronized (self) {
    return self.restoreInProgress && self.historicalRestoreGeneration == self.accountGeneration;
  }
}

- (void)restoreTransactions:(QNRestoreCompletionHandler)completion {
  @synchronized (self) {
    if ([self isRestoringCurrentAccount]) {
      if (completion) {
        [self.restorePurchasesBlocks addObject:completion];
      }
      return;
    }
    if (!self.restoreInProgress && !self.storeKitRestoreInProgress) {
      if (completion) {
        [self.restorePurchasesBlocks addObject:completion];
      }
      self.awaitingRestoreResult = YES;
      self.restoreInProgress = YES;
      self.storeKitRestoreInProgress = YES;
      self.historicalRestoreAttempt++;
      NSUInteger attempt = self.historicalRestoreAttempt;
      self.historicalRestoreGeneration = self.accountGeneration;
      self.restoredTransactions = nil;

      // StoreKit restore uses one global delegate without a per-request token.
      dispatch_async(dispatch_get_main_queue(), ^{
        NSArray<QNRestoreCompletionHandler> *cancelled;
        NSUInteger generation;
        @synchronized (self) {
          if (!self.storeKitRestoreInProgress || attempt != self.historicalRestoreAttempt) {
            return;
          }
          if ([self isRestoringCurrentAccount]) {
            cancelled = nil;
          } else {
            self.storeKitRestoreInProgress = NO;
            cancelled = [self takeHistoricalRestoreCompletions];
          }
          generation = self.accountGeneration;
        }
        if (!cancelled) {
          [self.storeKitService restore];
        } else {
          [self deliverHistoricalRestoreCompletions:cancelled entitlements:@{} error:nil generation:generation];
        }
      });
      return;
    }
  }

  NSError *busy = [NSError errorWithDomain:NSURLErrorDomain
                                     code:NSURLErrorResourceUnavailable
                                 userInfo:@{NSLocalizedDescriptionKey: @"A previous StoreKit restore is still finishing. Try again after it completes."}];
  run_block_on_main(completion, @{}, busy);
}

- (void)actualizeEntitlements:(QONEntitlementsCompletionHandler)completion {
  __block __weak QNProductCenterManager *weakSelf = self;

  [self launchWithTrigger:QONRequestTriggerActualizePermissions completion:^(QONLaunchResult * _Nonnull result, NSError * _Nullable error) {
      if ([error.domain isEqualToString:NSURLErrorDomain] && error.code == NSURLErrorCancelled) {
        run_block_on_main(completion, @{}, error);
        return;
      }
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

- (void)fireEntitlementsBlocks:(NSArray<QONEntitlementsCompletionHandler> *)blocks
                        result:(NSDictionary<NSString *, QONEntitlement *> *)entitlements
                         error:(NSError *)error
                    generation:(NSUInteger)generation {
  for (QONEntitlementsCompletionHandler block in blocks) {
    QONEntitlementsCompletionHandler checkedCompletion = ^(NSDictionary *result, NSError *resultError) {
      if (generation == self.accountGeneration) {
        block(result, resultError);
      } else {
        block(@{}, [self identityCancellationError]);
      }
    };
    run_block_on_main(checkedCompletion, entitlements, error);
  }
}

- (void)executeEntitlementsBlocksWithError:(NSError *)error {
  NSArray<QONEntitlementsCompletionHandler> *blocks;
  NSDictionary<NSString *, QONEntitlement *> *cachedEntitlements;
  NSUInteger generation;
  @synchronized (self) {
    if (!self.launchingFinished || self.receiptRestoreLaunchInProgress || [self isRestoringCurrentAccount] || self.identityInProgress || self.entitlementsBlocks.count == 0) {
      return;
    }
    blocks = [self.entitlementsBlocks copy];
    [self.entitlementsBlocks removeAllObjects];
    generation = self.accountGeneration;
    cachedEntitlements = @{};
    if (error && self.pendingIdentityUserID.length == 0) {
      cachedEntitlements = [self getActualEntitlementsForDefaultState:NO] ?: @{};
    }
  }
  if (error) {
    [self fireEntitlementsBlocks:blocks result:cachedEntitlements error:error generation:generation];
  } else {
    [self prepareEntitlementsResultWithCompletion:^(NSDictionary<NSString *,QONEntitlement *> *result, NSError *resultError) {
      [self fireEntitlementsBlocks:blocks result:result ?: @{} error:resultError generation:generation];
    }];
  }
}

- (void)executeUserBlocks {
  NSArray<QONUserInfoCompletionHandler> *blocks;
  QONUser *user;
  NSError *error;
  NSUInteger generation;
  @synchronized (self) {
    if (!self.launchingFinished || self.receiptRestoreLaunchInProgress || self.userInfoBlocks.count == 0) {
      return;
    }
    blocks = [self.userInfoBlocks copy];
    [self.userInfoBlocks removeAllObjects];
    [self actualizeUserInfo];
    user = self.user;
    error = self.launchError;
    generation = self.accountGeneration;
  }
  for (QONUserInfoCompletionHandler block in blocks) {
    [self deliverUserInfoCompletion:block user:user error:error generation:generation];
  }
}

- (void)deliverUserInfoCompletion:(QONUserInfoCompletionHandler)completion
                             user:(QONUser *)user
                            error:(NSError *)error
                       generation:(NSUInteger)generation {
  if (!completion) {
    return;
  }
  QONUserInfoCompletionHandler checkedCompletion = ^(QONUser *result, NSError *resultError) {
    if (generation == self.accountGeneration) {
      completion(result, resultError);
    } else {
      completion(nil, [self identityCancellationError]);
    }
  };
  run_block_on_main(checkedCompletion, user, error);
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
    
    [self retryLaunchFlowWithTrigger:QONRequestTriggerProducts completion:^(NSError *error) {
      [self executeProductsBlocksWithError:error];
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

- (void)retryLaunchFlowWithTrigger:(QONRequestTrigger)requestTrigger completion:(void(^)(NSError *error))completion {
  if (self.launchError) {
    __block __weak QNProductCenterManager *weakSelf = self;
    [self launchWithTrigger:requestTrigger completion:^(QONLaunchResult * _Nonnull result, NSError * _Nullable error) {
      if ([error.domain isEqualToString:NSURLErrorDomain] && error.code == NSURLErrorCancelled) {
        completion(error);
      } else if (!weakSelf.productsLoading) {
        completion(nil);
      }
    }];
  } else {
    NSArray *storeProducts = [self.storeKitService getLoadedProducts];
    if (storeProducts.count > 0) {
      completion(nil);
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
  QNAccountLaunchCompletionHandler trackedCompletion = nil;
  if (completion) {
    trackedCompletion = ^(QONLaunchResult *result, NSError *error, QNLaunchContext context) {
      completion(result, error);
    };
  }
  [self launchTrackingAccount:requestTrigger completion:trackedCompletion];
}

- (void)launchTrackingAccount:(QONRequestTrigger)requestTrigger completion:(QNAccountLaunchCompletionHandler)completion {
  BOOL identityLaunch = requestTrigger == QONRequestTriggerIdentify;
  BOOL restoreLaunch = requestTrigger == QONRequestTriggerRestore || requestTrigger == QONRequestTriggerSyncHistoricalData;
  QNLaunchContext context;
  @synchronized (self) {
    self.launchingFinished = NO;
    self.launchesInProgress++;
    if (identityLaunch) {
      self.identityLaunchInProgress = YES;
    }
    context = (QNLaunchContext){self.accountGeneration, self.identityGeneration};
  }

  __weak QNProductCenterManager *weakSelf = self;
  [self.apiClient launchRequest:requestTrigger completion:^(NSDictionary *dict, NSError *error) {
    dispatch_block_t handleResponse = ^{
      QNProductCenterManager *manager = weakSelf;
      BOOL obsolete;
      @synchronized (manager) {
        obsolete = context.accountGeneration != manager.accountGeneration;
        if (identityLaunch && context.identityGeneration != manager.identityGeneration) {
          return;
        }
        manager.launchesInProgress--;
        manager.launchingFinished = manager.launchesInProgress == 0;
        if (identityLaunch) {
          manager.identityLaunchInProgress = NO;
        }
      }
      [[NSNotificationCenter defaultCenter] postNotificationName:kLaunchIsFinishedNotification object:manager];

      if (!completion) {
        return;
      }
      if (obsolete) {
        completion([QONLaunchResult new], [manager identityCancellationError], context);
        return;
      }

      if (error) {
        // A valid error envelope can also carry entitlements from another store.
        QONLaunchResult *launchResult = [[QONLaunchResult alloc] init];
        if (dict) {
          QNMapperObject *mappedResult = [QNMapper mapperObjectFrom:dict];
          if (!mappedResult.error && mappedResult.data) {
            launchResult = [QNMapper fillLaunchResult:mappedResult.data];
          }
        }
        completion(launchResult, error, context);
        return;
      }

      QNMapperObject *result = [QNMapper mapperObjectFrom:dict];
      if (result.error) {
        completion([[QONLaunchResult alloc] init], result.error, context);
        return;
      }
      if (restoreLaunch) {
        id uid = [result.data isKindOfClass:NSDictionary.class] ? result.data[@"uid"] : nil;
        if (!QNHasUserID(uid)) {
          NSError *invalid = [QONErrors errorWithQONErrorCode:QONErrorCodeResponseParsingFailed];
          completion([QONLaunchResult new], invalid, context);
          return;
        }
      }

      @synchronized (manager) {
        obsolete = context.accountGeneration != manager.accountGeneration;
        if (!obsolete) {
          manager.user = [QNMapper fillUser:result.data];
          manager.productsEntitlementsRelation = [QNMapper mapProductsEntitlementsRelation:result.data];
          [manager.persistentStorage storeObject:manager.productsEntitlementsRelation forKey:kKeyQUserDefaultsProductsPermissionsRelation];
        }
      }

      if (obsolete) {
        completion([QONLaunchResult new], [manager identityCancellationError], context);
        return;
      }
      QONLaunchResult *launchResult = [QNMapper fillLaunchResult:result.data];
      completion(launchResult, nil, context);

      static dispatch_once_t onceToken;
      dispatch_once(&onceToken, ^{
        [manager.apiClient processStoredRequests];
      });
    };

    // Identity and restore may start a launch under the account state lock.
    if (identityLaunch || restoreLaunch) {
      dispatch_async(dispatch_get_main_queue(), handleResponse);
    } else {
      handleResponse();
    }
  }];
}

- (void)handleFailedTransaction:(SKPaymentTransaction *)transaction forProduct:(SKProduct *)product error:(NSError *)error {
  NSString *productID = product.productIdentifier;
  QONPurchaseResultCompletionHandler completion;
  BOOL pending = error.code == QONErrorCodePurchasePending;
  @synchronized (self) {
    QNPendingPurchase *purchase = self.pendingPurchases[productID];
    completion = purchase.completion;
    purchase.completion = nil;
    if (!pending) {
      [self.pendingPurchases removeObjectForKey:productID];
    }
  }
  if (!completion) {
    return;
  }
  QONPurchaseResult *result;
  if (error.code == QONErrorCodePurchaseCanceled) {
    result = [QONPurchaseResult userCanceled];
  } else if (pending) {
    result = [QONPurchaseResult pending];
  } else {
    result = [QONPurchaseResult errorWithError:error];
  }
  run_block_on_main(completion, result);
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

- (QNRestoredTransactionContext)currentRestoredTransactionContext {
  if (self.storeKitRestoreInProgress) {
    return (QNRestoredTransactionContext){self.historicalRestoreGeneration, self.historicalRestoreAttempt, YES};
  }
  return (QNRestoredTransactionContext){self.accountGeneration, self.historicalRestoreAttempt, NO};
}

- (void)handleRestoredTransactions:(NSArray<SKPaymentTransaction *> *)transactions {
  @synchronized (self) {
    // Product lookup may deliver these same objects after StoreKit's restore has ended.
    QNRestoredTransactionContext context = [self currentRestoredTransactionContext];
    NSValue *storedContext = [NSValue valueWithBytes:&context objCType:@encode(QNRestoredTransactionContext)];
    for (SKPaymentTransaction *transaction in transactions) {
      [self.restoredTransactionContexts setObject:storedContext forKey:transaction];
    }
    if (self.awaitingRestoreResult && [self isRestoringCurrentAccount]) {
      self.restoredTransactions = [transactions copy];
    }
  }
}

- (void)handleExcessTransactions:(NSArray<SKPaymentTransaction *> *)transactions {
  if (self.launchMode == QONLaunchModeSubscriptionManagement) {
    for (SKPaymentTransaction *transaction in transactions) {
      [self.storeKitService finishTransaction:transaction];
    }
  }
}

- (void)handlePurchasedTransaction:(SKPaymentTransaction *)transaction forProduct:(SKProduct *)product {
  if (transaction.transactionState == SKPaymentTransactionStateRestored) {
    [self syncRestoredTransaction:transaction product:product];
    return;
  }

  NSUInteger generation;
  NSString *productID = product.productIdentifier;
  QNPendingPurchase *purchase;
  @synchronized (self) {
    if (transaction.transactionIdentifier && [self.obsoletePurchaseTransactions containsObject:transaction.transactionIdentifier]) {
      return;
    }
    purchase = self.pendingPurchases[productID];
    generation = purchase ? purchase.accountGeneration : self.accountGeneration;
    if (generation != self.accountGeneration) {
      [self discardObsoletePurchase:transaction productID:productID purchase:purchase];
      return;
    }
  }

  __weak QNProductCenterManager *weakSelf = self;
  [self.storeKitService receipt:^(NSString *receipt) {
    dispatch_async(dispatch_get_main_queue(), ^{
      QNProductCenterManager *manager = weakSelf;
      @synchronized (manager) {
        if (generation != manager.accountGeneration) {
          [manager discardObsoletePurchase:transaction productID:productID purchase:purchase];
          return;
        }
        QONPurchaseOptions *options = [manager actualPurchaseOptions][productID];
        __block NSURLRequest *request = [manager.apiClient purchaseRequestWith:product
                                                                  transaction:transaction
                                                                      receipt:receipt
                                                              purchaseOptions:options
                                                               requestTrigger:QONRequestTriggerPurchase
                                                                   completion:^(NSDictionary *dict, NSError *error) {
          dispatch_async(dispatch_get_main_queue(), ^{
            QNProductCenterManager *manager = weakSelf;
            QONPurchaseResult *result;
            QONPurchaseResultCompletionHandler completion = nil;
            @synchronized (manager) {
              if (generation != manager.accountGeneration) {
                // This request was already sent for its original SDK user.
                [manager updateRetryForRequest:request transaction:transaction error:error];
                if (!error && manager.launchMode == QONLaunchModeSubscriptionManagement &&
                    ![QNMapper mapperObjectFrom:dict].error) {
                  [manager.storeKitService finishTransaction:transaction];
                }
                [manager discardObsoletePurchase:transaction productID:productID purchase:purchase];
                return;
              }
              if (manager.pendingPurchases[productID] == purchase) {
                completion = purchase.completion;
                [manager.pendingPurchases removeObjectForKey:productID];
                [manager removePurchaseOptionsForStoreProductId:productID];
              }
              [manager updateRetryForRequest:request transaction:transaction error:error];
              result = [manager applyPurchaseResponse:dict error:error transaction:transaction product:product];
            }

            if (completion) {
              completion(generation == manager.accountGeneration ? result :
                         [QONPurchaseResult errorWithError:[manager identityCancellationError]]);
            } else if (result.isSuccessful && generation == manager.accountGeneration) {
              QONPurchaseResult *deferredResult = [QONPurchaseResult successWithEntitlements:result.entitlements transaction:transaction];
              [manager.deferredPurchasesListener deferredPurchaseCompleted:deferredResult];
            }
          });
        }];
      }
    });
  }];
}

- (void)discardObsoletePurchase:(SKPaymentTransaction *)transaction productID:(NSString *)productID purchase:(QNPendingPurchase *)purchase {
  // An unfinished transaction can be observed again before a deliberate restore.
  NSString *transactionID = transaction.transactionIdentifier;
  if (transactionID) {
    [self.obsoletePurchaseTransactions addObject:transactionID];
  }
  if (purchase && self.pendingPurchases[productID] == purchase) {
    [self.pendingPurchases removeObjectForKey:productID];
    [self removePurchaseOptionsForStoreProductId:productID];
  }
}

- (QONPurchaseResult *)applyPurchaseResponse:(NSDictionary *)response
                                       error:(NSError *)error
                                 transaction:(SKPaymentTransaction *)transaction
                                     product:(SKProduct *)product {
  QNMapperObject *mapped = [QNMapper mapperObjectFrom:response];
  NSError *resultError = error ?: mapped.error;
  if (resultError) {
    if ([self shouldCalculateEntitlementsForError:resultError]) {
      NSDictionary *entitlements = [self calculateEntitlementsForTransactions:@[transaction] products:@[product]];
      return [QONPurchaseResult successFromFallbackWithEntitlements:entitlements transaction:transaction];
    }
    return [QONPurchaseResult errorWithError:resultError];
  }

  if (self.launchMode == QONLaunchModeSubscriptionManagement) {
    [self.storeKitService finishTransaction:transaction];
  }
  QONLaunchResult *launchResult = [QNMapper fillLaunchResult:mapped.data];
  self.user = [QNMapper fillUser:mapped.data];
  self.launchResult = launchResult;
  self.launchError = nil;
  [self storeLaunchResultIfNeeded:launchResult];
  return [QONPurchaseResult successWithEntitlements:launchResult.entitlements transaction:transaction];
}

- (void)syncRestoredTransaction:(SKPaymentTransaction *)transaction product:(SKProduct *)product {
  QNRestoredTransactionContext context;
  @synchronized (self) {
    context = [self currentRestoredTransactionContext];
    [[self.restoredTransactionContexts objectForKey:transaction] getValue:&context size:sizeof(context)];
    if (context.accountGeneration != self.accountGeneration) {
      return;
    }
  }
  __weak QNProductCenterManager *weakSelf = self;
  [self.storeKitService receipt:^(NSString *receipt) {
    // Receipt callbacks can run synchronously under StoreKit's lock.
    dispatch_async(dispatch_get_main_queue(), ^{
      QNProductCenterManager *manager = weakSelf;
      @synchronized (manager) {
        if (context.accountGeneration != manager.accountGeneration) {
          return;
        }
        QONPurchaseOptions *options = [manager actualPurchaseOptions][product.productIdentifier];
        __block NSURLRequest *request = [manager.apiClient purchaseRequestWith:product
                                                                  transaction:transaction
                                                                      receipt:receipt
                                                              purchaseOptions:options
                                                               requestTrigger:QONRequestTriggerSyncHistoricalData
                                                                   completion:^(NSDictionary *dict, NSError *error) {
          dispatch_async(dispatch_get_main_queue(), ^{
            QNProductCenterManager *manager = weakSelf;
            QONLaunchResult *result;
            @synchronized (manager) {
              if (context.accountGeneration != manager.accountGeneration) {
                return;
              }
              [manager updateRetryForRequest:request transaction:transaction error:error];
              if (options && [manager actualPurchaseOptions][product.productIdentifier] == options &&
                  !manager.pendingPurchases[product.productIdentifier]) {
                [manager removePurchaseOptionsForStoreProductId:product.productIdentifier];
              }
              QNMapperObject *mapped = [QNMapper mapperObjectFrom:dict];
              if (error || mapped.error) {
                return;
              }
              if (manager.launchMode == QONLaunchModeSubscriptionManagement) {
                [manager.storeKitService finishTransaction:transaction];
              }
              if (context.restoreAttempt != manager.historicalRestoreAttempt) {
                return;
              }
              id uid = [mapped.data isKindOfClass:NSDictionary.class] ? mapped.data[@"uid"] : nil;
              if (!QNHasUserID(uid) || ![uid isEqualToString:[manager.userInfoService obtainUserID]]) {
                // Only a restore launch may adopt a different UID and publish its entitlements.
                return;
              }
              result = [QNMapper fillLaunchResult:mapped.data];
              manager.user = [QNMapper fillUser:mapped.data];
              manager.launchResult = result;
              manager.launchError = nil;
              [manager storeLaunchResultIfNeeded:result];
            }
            if (context.isHistoricalRestore) {
              [manager finishEarlyHistoricalRestore:result.entitlements generation:context.accountGeneration attempt:context.restoreAttempt];
            }
          });
        }];
      }
    });
  }];
}

- (void)updateRetryForRequest:(NSURLRequest *)request transaction:(SKPaymentTransaction *)transaction error:(NSError *)error {
  NSString *transactionID = transaction.transactionIdentifier;
  if (!transactionID) {
    return;
  }
  if (error && [QNUtils shouldPurchaseRequestBeRetried:error]) {
    [self.apiClient storeRequestForRetry:request transactionId:transactionID];
  } else {
    [self.apiClient removeStoredRequestForTransactionId:transactionID];
  }
}

- (BOOL)shouldCalculateEntitlementsForError:(NSError *)error {
  return (error.code >= kInternalServerErrorFirstCode && error.code <= kInternalServerErrorLastCode) || [QNUtils isConnectionError:error];
}

- (void)finishEarlyHistoricalRestore:(NSDictionary<NSString *, QONEntitlement *> *)entitlements
                          generation:(NSUInteger)generation
                             attempt:(NSUInteger)attempt {
  NSArray<QNRestoreCompletionHandler> *completions;
  @synchronized (self) {
    if (!self.awaitingRestoreResult || attempt == 0 || attempt != self.historicalRestoreAttempt ||
        generation != self.accountGeneration || ![self isRestoringCurrentAccount]) {
      return;
    }
    // StoreKit still owns the untagged terminal callback after the API succeeds.
    completions = [self takeHistoricalRestoreCompletions];
  }
  [self deliverHistoricalRestoreCompletions:completions entitlements:entitlements error:nil generation:generation];
}

- (void)handleRestoreCompletedTransactionsFinished {
  NSArray<QNRestoreCompletionHandler> *obsolete;
  NSUInteger currentGeneration;
  @synchronized (self) {
    self.storeKitRestoreInProgress = NO;
    if (!self.awaitingRestoreResult) {
      return;
    }
    self.awaitingRestoreResult = NO;

    NSArray *restoredTransactions = [self.restoredTransactions copy];
    self.restoredTransactions = nil;
    NSUInteger generation = self.historicalRestoreGeneration;
    NSUInteger attempt = self.historicalRestoreAttempt;
    currentGeneration = self.accountGeneration;
    if (generation == currentGeneration) {
      __weak QNProductCenterManager *weakSelf = self;
      [self launchTrackingAccount:QONRequestTriggerSyncHistoricalData completion:^(QONLaunchResult *result, NSError *error, QNLaunchContext context) {
        [weakSelf finishHistoricalRestore:result error:error transactions:restoredTransactions generation:context.accountGeneration attempt:attempt];
      }];
      return;
    }
    obsolete = [self takeHistoricalRestoreCompletions];
  }

  [self deliverHistoricalRestoreCompletions:obsolete entitlements:@{} error:nil generation:currentGeneration];
}

- (void)finishHistoricalRestore:(QONLaunchResult *)result
                          error:(NSError *)error
                   transactions:(NSArray<SKPaymentTransaction *> *)transactions
                     generation:(NSUInteger)generation
                        attempt:(NSUInteger)attempt {
  NSDictionary<NSString *, QONEntitlement *> *entitlements = @{};
  NSArray<QNRestoreCompletionHandler> *completions = nil;
  NSUInteger completedGeneration;
  @synchronized (self) {
    completedGeneration = self.accountGeneration;
    if (!self.restoreInProgress || attempt != self.historicalRestoreAttempt || generation != completedGeneration) {
      error = nil;
    } else {
      completions = [self takeHistoricalRestoreCompletions];
      if (error && [self shouldCalculateEntitlementsForError:error]) {
        NSArray<SKProduct *> *products = [self.storeKitService getLoadedProducts];
        entitlements = [self calculateEntitlementsForRestoredTransactions:transactions products:products];
        error = nil;
      } else if (!error && result) {
        [self handleUserSwitchIfNeededWithResult:result];
        [self storeLaunchResultIfNeeded:result];
        self.launchResult = result;
        self.launchError = nil;
        entitlements = result.entitlements;
      }
      completedGeneration = self.accountGeneration;
    }
  }
  [self deliverHistoricalRestoreCompletions:completions entitlements:entitlements error:error generation:completedGeneration];
  [self executeUserBlocks];
}

- (void)handleRestoreCompletedTransactionsFailed:(NSError *)error {
  NSArray<QNRestoreCompletionHandler> *completions;
  NSUInteger generation;
  @synchronized (self) {
    self.storeKitRestoreInProgress = NO;
    if (!self.awaitingRestoreResult) {
      return;
    }
    generation = self.accountGeneration;
    error = generation == self.historicalRestoreGeneration ? error : nil;
    completions = [self takeHistoricalRestoreCompletions];
  }
  [self deliverHistoricalRestoreCompletions:completions entitlements:@{} error:error generation:generation];
}

- (NSArray<QNRestoreCompletionHandler> *)takeHistoricalRestoreCompletions {
  self.awaitingRestoreResult = NO;
  self.restoreInProgress = NO;
  self.restoredTransactions = nil;
  NSArray<QNRestoreCompletionHandler> *completions = [self.restorePurchasesBlocks copy];
  [self.restorePurchasesBlocks removeAllObjects];
  return completions;
}

- (void)deliverHistoricalRestoreCompletions:(NSArray<QNRestoreCompletionHandler> *)completions
                               entitlements:(NSDictionary<NSString *, QONEntitlement *> *)entitlements
                                       error:(NSError *)error
                                  generation:(NSUInteger)generation {
  for (QNRestoreCompletionHandler completion in completions) {
    QNRestoreCompletionHandler checkedCompletion = ^(NSDictionary *result, NSError *restoreError) {
      if (generation == self.accountGeneration) {
        completion(result, restoreError);
      } else {
        completion(@{}, [self identityCancellationError]);
      }
    };
    run_block_on_main(checkedCompletion, entitlements, error);
  }

  [self handlePendingRequests:generation == self.accountGeneration ? error : nil];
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
      
      QNProductCenterManager *manager = weakSelf;
      @synchronized (manager) {
        if (!manager.pendingPurchases[product.productIdentifier]) {
          [manager reservePurchase:product.productIdentifier completion:resultCompletion];
          [manager.storeKitService purchaseProduct:product];
          return;
        }
      }
      [manager handlePurchaseError:[manager purchaseBusyError] completion:resultCompletion];
    }];
    
    return NO;
  }
  
  @synchronized (self) {
    if (self.pendingPurchases[product.productIdentifier]) {
      return NO;
    }
    [self reservePurchase:product.productIdentifier completion:nil];
    return YES;
  }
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
  if (!QNHasUserID(result.uid)) {
    return;
  }
  NSArray<QONUserInfoCompletionHandler> *cancelled;
  NSArray<QNRestoreCompletionHandler> *cancelledRestores;
  @synchronized (self) {
    NSString *currentUserID = [self.userInfoService obtainUserID];
    if ([currentUserID isEqualToString:result.uid]) {
      return;
    }
    QONVERSION_LOG(@"🔄 Restore: user switch detected");
    // The operation accepting this UID already detached its own completions.
    cancelledRestores = [self cancelRestoresForAccountChange];
    [self cancelPendingPurchaseCallbacks];

    // Keep requests that have not started. An already-issued identity
    // belongs to the old UID and cannot overwrite the restored account.
    self.identityGeneration++;
    NSString *activeID = self.activeIdentityUserID;
    cancelled = activeID ? [self takeIdentityCompletions:activeID] : nil;
    if ([self.pendingIdentityUserID isEqualToString:activeID]) {
      self.pendingIdentityUserID = nil;
    }
    self.activeIdentityUserID = nil;
    self.identityInProgress = NO;
    if (self.identityLaunchInProgress) {
      self.identityLaunchInProgress = NO;
      self.launchesInProgress--;
      self.launchingFinished = self.launchesInProgress == 0;
    }

    // A restore UID alone does not confirm the cached external ID's association.
    [self.userInfoService storeCustomIdentityUserID:nil];
    [self.userInfoService storeIdentity:result.uid];
    self.accountGeneration++;
    [[QNAPIClient shared] setUserID:result.uid];
    [self.remoteConfigManager userHasBeenChanged];
    [self resetActualPermissionsCache];
  }
  if (cancelled.count > 0 || cancelledRestores.count > 0) {
    dispatch_async(dispatch_get_main_queue(), ^{
      NSError *error = [self identityCancellationError];
      [self deliverIdentityCompletions:cancelled user:nil error:error];
      for (QNRestoreCompletionHandler completion in cancelledRestores) {
        completion(@{}, error);
      }
    });
  }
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
  BOOL shouldHandleLogout;
  @synchronized (self) {
    if (!self.launchingFinished || self.receiptRestoreLaunchInProgress || [self isRestoringCurrentAccount] || self.identityInProgress) {
      return;
    }
    NSString *pendingID = self.pendingIdentityUserID;
    if (pendingID) {
      self.pendingIdentityUserID = nil;
      [self identify:pendingID completion:nil];
      if (self.identityInProgress) {
        return;
      }
    }
    shouldHandleLogout = self.unhandledLogoutAvailable;
  }

  if (shouldHandleLogout) {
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

- (NSArray<QONUserInfoCompletionHandler> *)takeIdentityCompletions:(NSString *)identityId {
  NSArray<QONUserInfoCompletionHandler> *completions = self.pendingIdentityBlocks[identityId];
  [self.pendingIdentityBlocks removeObjectForKey:identityId];
  return completions;
}

- (void)deliverIdentityCompletions:(NSArray<QONUserInfoCompletionHandler> *)completions
                             user:(QONUser *)user
                            error:(NSError *)error {
  for (QONUserInfoCompletionHandler completion in completions) {
    run_block_on_main(completion, user, error);
  }
}

- (void)deliverIdentityCompletions:(NSArray<QONUserInfoCompletionHandler> *)completions
                          context:(QNLaunchContext)context
                             user:(QONUser *)user
                            error:(NSError *)error {
  for (QONUserInfoCompletionHandler completion in completions) {
    BOOL cancelled;
    @synchronized (self) {
      cancelled = context.identityGeneration != self.identityGeneration || context.accountGeneration != self.accountGeneration;
    }
    completion(cancelled ? nil : user, cancelled ? [self identityCancellationError] : error);
  }
}

@end
