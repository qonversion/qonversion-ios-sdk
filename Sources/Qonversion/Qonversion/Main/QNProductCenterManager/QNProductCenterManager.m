#import "QNProductCenterManager.h"
#import "QNUserDefaultsStorage.h"
#import "QNStoreKitService.h"
#import "QNAPIClient.h"
#import "QNAPIConstants.h"
#import "QNMapper.h"
#import "QONLaunchResult.h"
#import "QONLaunchResult+Protected.h"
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
static NSString * const kStoreKitPaymentOwners = @"qonversion.storekit.payment.owners";
static NSString * const kProvisionalStoreKit2Owners = @"qonversion.storekit2.provisional.owners";
static NSString * const kStoreKitSignedPromotions = @"qonversion.storekit.signed.promotions";

static NSString *QNStoreKitPaymentOwnerKey(NSString *token, NSString *storeID) {
  NSString *uuid = [[NSUUID alloc] initWithUUIDString:token ?: @""].UUIDString;
  return uuid && storeID.length > 0 ? [NSString stringWithFormat:@"%@:%@", uuid, storeID] : nil;
}
static const NSTimeInterval kRestoredTransactionProcessingTimeout = 30;
static const NSTimeInterval kSignedPromoLifetime = 24 * 60 * 60;

static BOOL QNLaunchPublishesAccess(QONRequestTrigger trigger) {
  return trigger == QONRequestTriggerInit || trigger == QONRequestTriggerIdentify ||
    trigger == QONRequestTriggerActualizePermissions || trigger == QONRequestTriggerLogout;
}

static BOOL QNLaunchCanSupplyCatalog(QONRequestTrigger trigger) {
  return trigger == QONRequestTriggerInit || trigger == QONRequestTriggerProducts;
}

static BOOL QNEntitlementAccessAgrees(NSDictionary<NSString *, QONEntitlement *> *current,
                                     NSDictionary<NSString *, QONEntitlement *> *purchase) {
  if (current.count != purchase.count) {
    return NO;
  }
  for (NSString *identifier in current) {
    QONEntitlement *previous = current[identifier];
    QONEntitlement *received = purchase[identifier];
    if (!received || previous.isActive != received.isActive ||
        (previous.expirationDate != received.expirationDate && ![previous.expirationDate isEqual:received.expirationDate])) {
      return NO;
    }
  }
  return YES;
}

typedef void (^QNTrackedLaunchCompletionHandler)(QONLaunchResult *result, NSError *error, NSUInteger sequence, NSDictionary *data);

@interface QNStoreKitPurchaseScope : NSObject
@property (nonatomic, copy) NSString *uid;
@property (nonatomic, assign) NSUInteger generation;
@property (nonatomic, strong) QONPurchaseOptions *options;
@property (nonatomic, copy) NSString *paymentToken;
@property (nonatomic, strong) NSDate *signedOfferExpiresAt;
@property (nonatomic, copy) NSString *signedIdentityID;
@property (nonatomic, copy) NSArray<NSString *> *paymentOwnerKeys;
@end

@implementation QNStoreKitPurchaseScope
@end

@interface QNStoreKitPurchaseAwaitingAccess : NSObject
@property (nonatomic, strong) SKPaymentTransaction *transaction;
@property (nonatomic, strong) QNStoreKitPurchaseScope *scope;
@property (nonatomic, copy) NSString *storeID;
@property (nonatomic, assign) NSUInteger sequence;
@property (nonatomic, assign) BOOL notifyDeferred;
@property (nonatomic, assign) BOOL retryScheduled;
@end

@implementation QNStoreKitPurchaseAwaitingAccess
@end

@interface QNStoreKitRestoreContext : NSObject
@property (nonatomic, copy) NSString *uid;
@property (nonatomic, assign) NSUInteger generation;
@property (nonatomic, assign) NSUInteger pendingTransactionRequests;
@property (nonatomic, strong) NSMutableSet<SKPaymentTransaction *> *transactionsAwaitingProducts;
@property (nonatomic, assign) BOOL nativeRestoreFinished;
@property (nonatomic, assign) BOOL nativeEnumerationCompleted;
@property (nonatomic, assign) BOOL transactionProcessingTimedOut;
@property (nonatomic, assign) BOOL historicalSyncStarted;
@property (nonatomic, assign) BOOL includesTransactionsFromAnotherOwner;
@property (nonatomic, strong) NSMutableSet<NSString *> *ownersNeedingAccessAfterSync;
@property (nonatomic, strong) NSMutableSet<NSString *> *ownersSettledBeforeHistoricalSync;
@end

@implementation QNStoreKitRestoreContext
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

@property (nonatomic, strong) NSMutableDictionary<NSString *, QONPurchaseResultCompletionHandler> *purchasingBlocks;
@property (nonatomic, strong) NSMutableDictionary<NSString *, QNStoreKitPurchaseScope *> *pendingPurchaseScopes;
@property (nonatomic, strong) NSMutableDictionary<NSString *, QNStoreKitPurchaseScope *> *transactionPurchaseScopes;
@property (nonatomic, strong) NSMutableDictionary<NSString *, QNStoreKitPurchaseScope *> *uncorrelatedPurchaseScopes;
@property (nonatomic, strong) NSMutableDictionary<NSString *, QNStoreKitPurchaseAwaitingAccess *> *purchasesAwaitingAccess;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSString *> *acknowledgedStoredPurchaseOwners;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSString *> *transactionOwnerUIDs;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSString *> *provisionalStoreKit2Owners;
@property (nonatomic, strong) NSCountedSet<NSString *> *activeStoreKit2Submissions;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSDictionary *> *paymentOwners;
@property (nonatomic, strong) NSMutableDictionary<NSUUID *, QNStoreKitPurchaseScope *> *signedPromoScopes;
@property (nonatomic, strong) NSMutableSet<NSString *> *settlingPurchaseIDs;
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
@property (nonatomic, assign) NSUInteger receiptRestoreIdentityGeneration;
@property (nonatomic, assign) BOOL awaitingRestoreResult;
@property (nonatomic, strong) QNStoreKitRestoreContext *nativeRestoreContext;
@property (nonatomic, strong) QNStoreKitRestoreContext *historicalRestoreContext;
@property (nonatomic, strong) NSMapTable<SKPaymentTransaction *, QNStoreKitRestoreContext *> *restoredTransactionContexts;
@property (nonatomic, assign) BOOL identityInProgress;
@property (nonatomic, assign) NSUInteger identityGeneration;
@property (nonatomic, assign) NSUInteger identityBoundDeliveryDepth;
@property (nonatomic, assign) NSUInteger deferredIdentityMutations;
@property (nonatomic, strong) NSMutableArray<dispatch_block_t> *operationsWaitingForIdentityDelivery;
@property (nonatomic, assign) NSUInteger launchSequence;
@property (nonatomic, assign) NSUInteger activeOrdinaryLaunchSequence;
@property (nonatomic, assign) NSUInteger publishedLaunchSequence;
@property (nonatomic, assign) NSUInteger publishedProductsSequence;
@property (nonatomic, assign) NSUInteger publishedOfferingsSequence;
@property (nonatomic, assign) BOOL offeringsCatalogNeedsRefresh;
@property (nonatomic, assign) BOOL offeringsCatalogRetryAttempted;
@property (nonatomic, assign) BOOL offeringsCatalogRetryInProgress;
@property (nonatomic, assign) NSUInteger publishedProductRelationSequence;
@property (nonatomic, strong) NSMutableSet<NSString *> *attemptedStoreProductIDs;
@property (nonatomic, copy) NSSet<NSString *> *loadingStoreProductIDs;
@property (nonatomic, assign) NSUInteger loadingStoreProductsGeneration;
@property (nonatomic, assign) NSUInteger publishedLaunchOutcomeSequence;
@property (nonatomic, assign) NSUInteger publishedRestoreSequence;
@property (nonatomic, assign) NSUInteger publishedAccessSequence;
@property (nonatomic, assign) NSUInteger localAccessPublicationSequence;
@property (nonatomic, assign) NSUInteger minimumIdentityAccessSequence;
@property (nonatomic, assign) BOOL hasLocallyCalculatedEntitlements;
@property (nonatomic, assign) NSUInteger publishedPurchaseSequence;
@property (nonatomic, assign) NSUInteger purchaseAccessReadBoundary;
@property (nonatomic, assign) BOOL productsRetryInProgress;
@property (nonatomic, copy) NSString *activeIdentityUserID;
@property (nonatomic, assign) BOOL unhandledLogoutAvailable;
@property (nonatomic, assign) BOOL needsEntitlementRefresh;
@property (nonatomic, assign) NSUInteger entitlementRefreshAfterSequence;
@property (nonatomic, assign) BOOL settlementAccessRefreshPending;
@property (nonatomic, assign) BOOL settlementAccessRetryInProgress;
@property (nonatomic, copy) NSString *pendingIdentityUserID;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSMutableArray<QONUserInfoCompletionHandler> *> *pendingIdentityBlocks;

@end

@implementation QNProductCenterManager

- (void)setApiClient:(QNAPIClient *)apiClient {
  if (_apiClient == apiClient) {
    return;
  }
  _apiClient.storedPurchaseAcknowledged = nil;
  _apiClient = apiClient;
  __weak QNProductCenterManager *weakSelf = self;
  _apiClient.storedPurchaseAcknowledged = ^(NSString *transactionID, NSString *owner) {
    dispatch_async(dispatch_get_main_queue(), ^{
      [weakSelf handleStoredPurchaseAcknowledgment:transactionID owner:owner];
    });
  };
}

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
    
    [self setApiClient:[QNAPIClient shared]];
    _persistentStorage = localStorage;
    [self transferCachedPermissionsIfNeeded];
    _productsEntitlementsRelation = [_persistentStorage loadObjectForKey:kKeyQUserDefaultsProductsPermissionsRelation];
    
    _purchasingBlocks = [NSMutableDictionary new];
    _pendingPurchaseScopes = [NSMutableDictionary new];
    _transactionPurchaseScopes = [NSMutableDictionary new];
    _uncorrelatedPurchaseScopes = [NSMutableDictionary new];
    _purchasesAwaitingAccess = [NSMutableDictionary new];
    _acknowledgedStoredPurchaseOwners = [NSMutableDictionary new];
    id provisionalOwners = [_persistentStorage loadObjectForKey:kProvisionalStoreKit2Owners];
    _provisionalStoreKit2Owners = [provisionalOwners isKindOfClass:NSDictionary.class] ? [provisionalOwners mutableCopy] : [NSMutableDictionary new];
    _activeStoreKit2Submissions = [NSCountedSet new];
    id savedOwners = [_persistentStorage loadObjectForKey:kStoreKitTransactionOwners];
    _transactionOwnerUIDs = [savedOwners isKindOfClass:NSDictionary.class] ? [savedOwners mutableCopy] : [NSMutableDictionary new];
    id savedPayments = [_persistentStorage loadObjectForKey:kStoreKitPaymentOwners];
    _paymentOwners = [savedPayments isKindOfClass:NSDictionary.class] ? [savedPayments mutableCopy] : [NSMutableDictionary new];
    _settlingPurchaseIDs = [NSMutableSet new];
    _signedPromoScopes = [self loadSignedPromoScopes];
    _restorePurchasesBlocks = [NSMutableArray new];
    _restoredTransactionContexts = [NSMapTable weakToStrongObjectsMapTable];
    _receiptRestoreBlocks = [NSMutableArray new];
    _entitlementsBlocks = [NSMutableArray new];
    _productsBlocks = [NSMutableArray new];
    _attemptedStoreProductIDs = [NSMutableSet new];
    _offeringsBlocks = [NSMutableArray new];
    _userInfoBlocks = [NSMutableArray new];
    _pendingIdentityBlocks = [NSMutableDictionary new];
    _operationsWaitingForIdentityDelivery = [NSMutableArray new];
    _storeKitService = [[QNStoreKitService alloc] initWithDelegate:self];
  }
  
  return self;
}

- (void)updatePurchaseOptions:(QONPurchaseOptions *)purchaseOptions purchaseKey:(NSString *)productId {
  NSMutableDictionary<NSString *, QONPurchaseOptions *> *actualPurchaseOptions = [[self actualPurchaseOptions] mutableCopy];
  actualPurchaseOptions[productId] = purchaseOptions;
  
  self.processingPurchaseOptions = [actualPurchaseOptions copy];
  
  [self.persistentStorage storeObject:self.processingPurchaseOptions forKey:kKeyQUserDefaultsPurchaseOptions];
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
  [self storeLaunchResultIfNeeded:launchResult storeAccess:YES];
}

- (void)storeLaunchResultIfNeeded:(QONLaunchResult *)launchResult storeAccess:(BOOL)storeAccess {
  if (launchResult.timestamp > 0) {
    NSDate *currentDate = [NSDate date];
    if (storeAccess) {
      [self storeEntitlements:launchResult.entitlements];
    }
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
  NSString *uid = [self.userInfoService obtainUserID];
  QONOfferings *offerings = [uid isEqualToString:self.launchResult.uid] ? self.launchResult.offerings : nil;

  if (self.launchError) {
    QONLaunchResult *cachedResult = [self cachedLaunchResult];
    if ([uid isEqualToString:cachedResult.uid]) {
      offerings = cachedResult.offerings;
    }
    if (!offerings) {
      [self actualizeFallbackData];
      offerings = self.fallbackData.offerings;
    }
  }

  return offerings;
}

- (BOOL)isUserStable {
  @synchronized (self) {
    return self.launchingFinished && ![self isTargetingIdentityChanging];
  }
}

- (BOOL)isTargetingIdentityChanging {
  @synchronized (self) {
    return [self isRestoringForIdentity] || self.identityInProgress || self.deferredIdentityMutations > 0 ||
      self.pendingIdentityUserID.length > 0 || self.unhandledLogoutAvailable;
  }
}

- (NSString *)currentTargetingUserID {
  return [self.userInfoService obtainUserID];
}

- (void)beginIdentityBoundDelivery {
  @synchronized (self) {
    self.identityBoundDeliveryDepth++;
  }
}

- (void)endIdentityBoundDelivery {
  @synchronized (self) {
    self.identityBoundDeliveryDepth--;
    if (self.identityBoundDeliveryDepth == 0) {
      for (dispatch_block_t operation in self.operationsWaitingForIdentityDelivery) {
        dispatch_async(dispatch_get_main_queue(), operation);
      }
      [self.operationsWaitingForIdentityDelivery removeAllObjects];
    }
  }
}

- (void)completeIdentityBoundDelivery:(dispatch_block_t)delivery {
  @try {
    delivery();
  } @finally {
    [self endIdentityBoundDelivery];
  }
}

- (BOOL)deferTargetingMutationDuringDelivery:(dispatch_block_t)mutation {
  @synchronized (self) {
    if (self.identityBoundDeliveryDepth > 0 && ![NSThread isMainThread]) {
      // The app callback may be waiting for this worker to return.
      [self.operationsWaitingForIdentityDelivery addObject:[mutation copy]];
      return YES;
    }
    return NO;
  }
}

- (BOOL)deferIdentityMutationDuringDelivery:(dispatch_block_t)mutation {
  if (self.deferredIdentityMutations == 0 && (self.identityBoundDeliveryDepth == 0 || [NSThread isMainThread])) {
    return NO;
  }
  self.deferredIdentityMutations++;
  dispatch_block_t applyMutation = ^{
    @try {
      mutation();
    } @finally {
      @synchronized (self) {
        self.deferredIdentityMutations--;
      }
    }
    [self handlePendingRequests:nil];
    [self resumeProductsAfterInterruptedLaunch];
  };
  if (self.identityBoundDeliveryDepth > 0) {
    [self.operationsWaitingForIdentityDelivery addObject:[applyMutation copy]];
  } else {
    dispatch_async(dispatch_get_main_queue(), applyMutation);
  }
  return YES;
}

- (BOOL)isRestoringForIdentity {
  return self.restoreInProgress || (self.receiptRestoreInProgress && self.receiptRestoreIdentityGeneration == self.identityGeneration);
}

- (void)launchWithTrigger:(QONRequestTrigger)requestTrigger completion:(nullable QONLaunchCompletionHandler)completion {
  [self launchWithTrigger:requestTrigger completion:completion completesObsoleteCatalog:NO];
}

- (void)launchWithTrigger:(QONRequestTrigger)requestTrigger completion:(nullable QONLaunchCompletionHandler)completion
  completesObsoleteCatalog:(BOOL)completesObsoleteCatalog {
  __weak QNProductCenterManager *weakSelf = self;
  NSUInteger generation;
  @synchronized (self) {
    generation = self.identityGeneration;
  }
  
  [self launch:requestTrigger identityGeneration:generation completion:^(QONLaunchResult *result, NSError *error, NSUInteger sequence, NSDictionary *data) {
    QNProductCenterManager *manager = weakSelf;
    BOOL obsolete;
    BOOL finished;
    BOOL validatedPartialAccess = NO;
    BOOL deferredAccessCompletion = NO;
    BOOL retriesIdentifyAccess = NO;
    QONLaunchResult *newerIdentifyResult;
    QONLaunchResult *newerOrdinaryResult;
    NSError *newerOrdinaryError;
    @synchronized (manager) {
      BOOL permissionsRefresh = QNLaunchPublishesAccess(requestTrigger);
      NSUInteger publishedSequence = permissionsRefresh ? [manager latestAccessPublicationSequence] : manager.publishedLaunchSequence;
      BOOL readOverlappedPurchase = permissionsRefresh && sequence > manager.publishedAccessSequence &&
        sequence <= manager.purchaseAccessReadBoundary;
      BOOL olderAccess = permissionsRefresh && (sequence < publishedSequence || readOverlappedPurchase);
      BOOL suppliesCatalog = QNLaunchCanSupplyCatalog(requestTrigger) && !error &&
        [manager canApplyCatalogData:data sequence:sequence];
      BOOL currentGeneration = generation == manager.identityGeneration;
      obsolete = !currentGeneration || ((sequence < publishedSequence || readOverlappedPurchase) && !suppliesCatalog);
      if (requestTrigger == QONRequestTriggerIdentify && currentGeneration && obsolete) {
        BOOL purchaseNeedsVerification = manager.needsEntitlementRefresh &&
          sequence <= manager.purchaseAccessReadBoundary &&
          manager.publishedAccessSequence <= manager.entitlementRefreshAfterSequence;
        if (purchaseNeedsVerification) {
          retriesIdentifyAccess = YES;
        } else if (sequence < manager.publishedAccessSequence &&
                   manager.publishedAccessSequence >= manager.minimumIdentityAccessSequence &&
                   !manager.hasLocallyCalculatedEntitlements &&
                   [manager.launchResult.uid isEqualToString:[manager.userInfoService obtainUserID]]) {
          newerIdentifyResult = manager.launchResult;
          if (manager.publishedAccessSequence > manager.entitlementRefreshAfterSequence) {
            manager.needsEntitlementRefresh = NO;
            manager.settlementAccessRefreshPending = NO;
          }
        }
      } else if (obsolete && currentGeneration && requestTrigger != QONRequestTriggerIdentify &&
                 requestTrigger != QONRequestTriggerProducts) {
        NSString *uid = [manager.userInfoService obtainUserID];
        BOOL waitsForVerification = requestTrigger == QONRequestTriggerActualizePermissions &&
          sequence <= manager.purchaseAccessReadBoundary && manager.needsEntitlementRefresh &&
          manager.entitlementRefreshAfterSequence >= manager.purchaseAccessReadBoundary &&
          manager.publishedAccessSequence <= manager.entitlementRefreshAfterSequence;
        if (waitsForVerification && completion) {
          [manager deferLaunchCompletion:completion untilVerifiedAccessAfterSequence:manager.entitlementRefreshAfterSequence owner:uid];
          deferredAccessCompletion = YES;
        }
        newerOrdinaryResult = !permissionsRefresh || [manager.launchResult.uid isEqualToString:uid] ? manager.launchResult : nil;
        if (permissionsRefresh && manager.hasLocallyCalculatedEntitlements && !newerOrdinaryResult) {
          newerOrdinaryResult = [QONLaunchResult new];
          newerOrdinaryResult.entitlements = manager.entitlements;
        }
        newerOrdinaryError = permissionsRefresh ? nil : manager.launchError;
      }
      if (currentGeneration && readOverlappedPurchase && requestTrigger != QONRequestTriggerIdentify &&
          !manager.needsEntitlementRefresh) {
        manager.needsEntitlementRefresh = YES;
        manager.entitlementRefreshAfterSequence = MAX(manager.entitlementRefreshAfterSequence, manager.purchaseAccessReadBoundary);
        manager.settlementAccessRefreshPending = YES;
      }
      if (!obsolete) {
        validatedPartialAccess = error && requestTrigger == QONRequestTriggerActualizePermissions &&
          [manager hasValidLaunchTimestamp:data[@"timestamp"]] && [manager hasCompletePermissions:data[@"permissions"]] &&
          [result.uid isEqualToString:[manager.userInfoService obtainUserID]] &&
          !([error.domain isEqualToString:NSURLErrorDomain] && error.code == NSURLErrorCancelled);
        BOOL verifiedAccess = permissionsRefresh && !olderAccess && (validatedPartialAccess ||
          ([result.uid isEqualToString:[manager.userInfoService obtainUserID]] &&
           [manager hasValidLaunchTimestamp:data[@"timestamp"]] && [manager hasCompletePermissions:data[@"permissions"]]));
        if (!error || validatedPartialAccess) {
          if (requestTrigger == QONRequestTriggerProducts && !result.uid.length) {
            result.uid = [manager.userInfoService obtainUserID];
          }
          if (verifiedAccess) {
            manager.publishedAccessSequence = MAX(manager.publishedAccessSequence, sequence);
          } else {
            NSDictionary *freshEntitlements = [manager getActualEntitlementsForDefaultState:YES];
            result.entitlements = freshEntitlements ?: [manager getActualEntitlementsForDefaultState:NO] ?: @{};
            if (!freshEntitlements) {
              manager.needsEntitlementRefresh = YES;
            }
          }
          [manager preserveCatalogInResult:result data:data sequence:sequence];
          [manager publishProductEntitlementRelation:data sequence:sequence];
          [manager storeLaunchResultIfNeeded:result storeAccess:verifiedAccess];
          if (verifiedAccess && sequence > manager.entitlementRefreshAfterSequence &&
              (requestTrigger == QONRequestTriggerIdentify || (!manager.identityInProgress && !manager.pendingIdentityUserID))) {
            manager.needsEntitlementRefresh = NO;
            manager.settlementAccessRefreshPending = NO;
          }
          manager.launchResult = result;
          manager.publishedLaunchSequence = MAX(manager.publishedLaunchSequence, sequence);
          if (verifiedAccess) {
            [manager finishPurchasesAwaitingAccessAfterSequence:sequence owner:result.uid];
          }
        }
        if (sequence >= manager.publishedLaunchOutcomeSequence ||
            (requestTrigger == QONRequestTriggerIdentify && !error)) {
          manager.publishedLaunchOutcomeSequence = MAX(manager.publishedLaunchOutcomeSequence, sequence);
          if (error || verifiedAccess || requestTrigger == QONRequestTriggerProducts || !manager.needsEntitlementRefresh) {
            manager.launchError = validatedPartialAccess ? nil : error;
          }
        }
      }
      finished = requestTrigger != QONRequestTriggerIdentify && [manager markOrdinaryLaunchFinished:sequence];
    }
    [manager notifyIfLaunchFinished:finished];
    if (finished || !obsolete) {
      [manager executeUserBlocksForGeneration:generation];
    }
    if (obsolete) {
      if (requestTrigger == QONRequestTriggerIdentify) {
        @synchronized (manager) {
          if (generation != manager.identityGeneration) {
            return;
          }
          if (retriesIdentifyAccess) {
            [manager launchWithTrigger:QONRequestTriggerIdentify completion:completion];
            return;
          }
        }
        run_block_on_main(completion, newerIdentifyResult ?: [QONLaunchResult new],
                          newerIdentifyResult ? nil : [manager identityCancellationError]);
      } else {
        if (requestTrigger != QONRequestTriggerProducts) {
          if (completion && !deferredAccessCompletion) {
            dispatch_block_t deliver = ^{
              BOOL canUseNewerResult;
              @synchronized (manager) {
                canUseNewerResult = generation == manager.identityGeneration && newerOrdinaryResult;
                [manager beginIdentityBoundDelivery];
              }
              [manager completeIdentityBoundDelivery:^{
                completion(canUseNewerResult ? newerOrdinaryResult : [QONLaunchResult new],
                           canUseNewerResult ? newerOrdinaryError : [manager identityCancellationError]);
              }];
            };
            run_block_on_main(deliver);
          }
        } else {
          QONLaunchResult *latestCatalog = nil;
          NSError *latestError = nil;
          BOOL completesCatalog = NO;
          @synchronized (manager) {
            if (generation == manager.identityGeneration) {
              if (completesObsoleteCatalog && completion) {
                completesCatalog = YES;
                latestCatalog = manager.launchResult;
                latestError = manager.launchError;
              } else {
                manager.productsRetryInProgress = NO;
              }
            }
          }
          if (completesCatalog) {
            run_block_on_main(completion, latestCatalog ?: [QONLaunchResult new], latestError);
          }
        }
        [manager handlePendingRequests:nil];
        [manager resumeProductsAfterInterruptedLaunch];
      }
      return;
    }

    @synchronized (manager) {
      if (generation == manager.identityGeneration && !manager.productsLoading &&
          ![manager loadProducts] && [manager isUserStable]) {
        [manager executeProductsBlocks];
      }
    }

    [weakSelf handlePendingRequests:validatedPartialAccess ? nil : error];
    
    if (completion) {
      QONLaunchCompletionHandler deliver = ^(QONLaunchResult *value, NSError *resultError) {
        BOOL current;
        @synchronized (manager) {
          current = generation == manager.identityGeneration;
          [manager beginIdentityBoundDelivery];
        }
        [manager completeIdentityBoundDelivery:^{
          completion(current ? value : [QONLaunchResult new], current ? resultError : [manager identityCancellationError]);
        }];
      };
      run_block_on_main(deliver, result, validatedPartialAccess ? nil : error);
    }

    if (error) {
      QONVERSION_LOG(@"❗️ Request failed %@", error.description);
    }
  }];
}

- (void)deferLaunchCompletion:(QONLaunchCompletionHandler)completion untilVerifiedAccessAfterSequence:(NSUInteger)boundary owner:(NSString *)uid {
  __weak QNProductCenterManager *weakSelf = self;
  QONEntitlementsCompletionHandler verified = ^(NSDictionary *entitlements, NSError *error) {
    QNProductCenterManager *manager = weakSelf;
    QONLaunchResult *result;
    @synchronized (manager) {
      if (!error && manager.publishedAccessSequence > boundary && !manager.hasLocallyCalculatedEntitlements &&
          [uid isEqualToString:[manager.userInfoService obtainUserID]] && [manager.launchResult.uid isEqualToString:uid]) {
        result = manager.launchResult;
      }
    }
    completion(result ?: [QONLaunchResult new], error ?: (result ? nil :
      [QONErrors errorWithQONErrorCode:QONErrorCodeResponseParsingFailed]));
  };
  [self.entitlementsBlocks addObject:[verified copy]];
}

- (void)identify:(NSString *)identityId completion:(nullable QONUserInfoCompletionHandler)completion {
  [self identify:identityId completion:completion allowDeferral:YES];
}

- (void)identify:(NSString *)identityId completion:(nullable QONUserInfoCompletionHandler)completion allowDeferral:(BOOL)allowDeferral {
  NSArray<QONUserInfoCompletionHandler> *cachedCompletions;
  NSUInteger cachedGeneration;
  QONUser *cachedUser = nil;
  NSError *cachedError = nil;
  @synchronized (self) {
    if (allowDeferral && [self deferIdentityMutationDuringDelivery:^{ [self identify:identityId completion:completion allowDeferral:NO]; }]) {
      return;
    }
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
    BOOL canUseCachedIdentity = self.launchingFinished && ![self isRestoringForIdentity] && !self.identityInProgress && !self.launchError &&
      !self.needsEntitlementRefresh && [currentIdentityId isEqualToString:identityId] &&
      [self.userInfoService hasVerifiedIdentityBinding];
    [self addIdentityCompletion:identityId completion:completion];
    if (canUseCachedIdentity) {
      cachedCompletions = [self takeIdentityCompletions:identityId];
      cachedGeneration = self.identityGeneration;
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
      if (!self.launchingFinished || [self isRestoringForIdentity] || self.identityInProgress) {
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
            if (manager.needsEntitlementRefresh || ![cachedID isEqualToString:identityId] ||
                ![manager.userInfoService hasVerifiedIdentityBinding]) {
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
      [self deliverUserCompletions:cachedCompletions generation:cachedGeneration user:cachedUser error:cachedError];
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
      NSUInteger acceptedGeneration = generation;
      if (!error) {
        @synchronized (manager) {
          if (generation != manager.identityGeneration) {
            return;
          }
          NSString *currentUserID = [manager.userInfoService obtainUserID];
          NSString *currentIdentityID = [manager.userInfoService obtainCustomIdentityUserID];
          BOOL changesUID = ![currentUserID isEqualToString:result];
          BOOL revalidatesCachedIdentity = [currentIdentityID isEqualToString:identityId] &&
            ![manager.userInfoService hasVerifiedIdentityBinding];
          BOOL changesExternalIdentity = ![currentIdentityID isEqualToString:identityId];
          BOOL changesAccessScope = changesUID || changesExternalIdentity;
          BOOL verifiesIdentityAccess = changesAccessScope || revalidatesCachedIdentity;
          if (verifiesIdentityAccess) {
            acceptedGeneration = [manager advanceIdentityGenerationClearingOfferings:YES];
            manager.minimumIdentityAccessSequence = manager.launchSequence + 1;
            [manager resetActualPermissionsCache];
            manager.launchResult.entitlements = @{};
          }
          // Store both values under the same lock used by logout.
          [manager.userInfoService storeIdentity:result];
          [manager.userInfoService storeCustomIdentityUserID:identityId];

          if (changesUID) {
            [[QNAPIClient shared] setUserID:result];
          }
          if (changesUID || (changesExternalIdentity && currentIdentityID.length > 0)) {
            [manager.remoteConfigManager userHasBeenChanged];
          } else if (changesExternalIdentity || revalidatesCachedIdentity) {
            [manager.remoteConfigManager bindFirstExternalIdentity];
          } else {
            [manager.remoteConfigManager invalidateRemoteConfigsCache];
          }
          if (verifiesIdentityAccess || manager.needsEntitlementRefresh) {
            manager.needsEntitlementRefresh = YES;
            [manager launchWithTrigger:QONRequestTriggerIdentify completion:^(QONLaunchResult *result, NSError *error) {
              QNProductCenterManager *currentManager = weakSelf;
              [currentManager finishIdentity:identityId generation:acceptedGeneration error:error];
            }];
            return;
          }
        }
      }
      [manager finishIdentity:identityId generation:acceptedGeneration error:error];
    });
  }];
}

- (void)finishIdentity:(NSString *)identityId generation:(NSUInteger)generation error:(NSError *)error {
  NSArray<QONUserInfoCompletionHandler> *completions;
  NSArray<QONEntitlementsCompletionHandler> *entitlementCompletions = nil;
  QONUser *user = nil;
  BOOL anotherIdentityIsPending;
  @synchronized (self) {
    if (generation != self.identityGeneration) {
      return;
    }
    self.identityInProgress = NO;
    self.activeIdentityUserID = nil;
    anotherIdentityIsPending = self.pendingIdentityUserID && ![self.pendingIdentityUserID isEqualToString:identityId];
    if (!anotherIdentityIsPending) {
      self.pendingIdentityUserID = nil;
    }
    completions = [self takeIdentityCompletions:identityId];
    if (error && !anotherIdentityIsPending && ![self isRestoringForIdentity]) {
      [self.remoteConfigManager userChangingRequestFailedWithError:error];
      entitlementCompletions = [self.entitlementsBlocks copy];
      [self.entitlementsBlocks removeAllObjects];
    } else if (!error) {
      if (!self.needsEntitlementRefresh && ![self.userInfoService hasVerifiedIdentityBinding]) {
        [self.userInfoService markCurrentIdentityBindingVerified];
      }
      [self actualizeUserInfo];
      user = self.user;
    }
    if (!anotherIdentityIsPending && ![QNUtils isAuthorizationError:error]) {
      [self resumeRetainedPurchaseAccessRetries];
    }
  }

  [self fireEntitlementsBlocks:entitlementCompletions result:@{} error:error generation:generation];
  [self handlePendingRequests:anotherIdentityIsPending ? nil : error];
  [self resumeProductsAfterInterruptedLaunch];

  [self deliverUserCompletions:completions generation:generation user:user error:error];
}

- (void)logout {
  [self logoutAllowingDeferral:YES];
}

- (void)logoutAllowingDeferral:(BOOL)allowDeferral {
  NSArray<NSArray<QONUserInfoCompletionHandler> *> *pendingCompletions;
  NSArray<QONUserInfoCompletionHandler> *cancelledUsers;
  NSArray<QONEntitlementsCompletionHandler> *cancelledEntitlements;
  BOOL interruptedIdentity;
  BOOL refreshAfterLogout;
  @synchronized (self) {
    if (allowDeferral && [self deferIdentityMutationDuringDelivery:^{ [self logoutAllowingDeferral:NO]; }]) {
      return;
    }
    BOOL hadIdentity = [self.userInfoService obtainCustomIdentityUserID].length > 0;
    BOOL changedUID = [self.identityManager logoutIfNeeded];
    if (!hadIdentity && !changedUID && !self.identityInProgress && !self.pendingIdentityUserID) {
      return;
    }
    if (!hadIdentity && !changedUID && !self.identityInProgress && ![self isRestoringForIdentity] &&
        !self.launchingFinished && !self.launchError && !self.launchResult && self.activeOrdinaryLaunchSequence) {
      NSArray<QONUserInfoCompletionHandler> *queued = [self takeIdentityCompletions:self.pendingIdentityUserID];
      self.pendingIdentityUserID = nil;
      dispatch_async(dispatch_get_main_queue(), ^{
        [self deliverIdentityCompletions:queued user:nil error:[self identityCancellationError]];
      });
      return;
    }
    refreshAfterLogout = changedUID || hadIdentity;
    [self advanceIdentityGenerationClearingOfferings:refreshAfterLogout];
    interruptedIdentity = self.identityInProgress;
    self.pendingIdentityUserID = nil;
    [self resetActiveIdentity];
    cancelledUsers = [self.userInfoBlocks copy];
    cancelledEntitlements = [self.entitlementsBlocks copy];
    [self.userInfoBlocks removeAllObjects];
    [self.entitlementsBlocks removeAllObjects];
    pendingCompletions = self.pendingIdentityBlocks.allValues;
    [self.pendingIdentityBlocks removeAllObjects];

    [self.userInfoService storeCustomIdentityUserID:nil];
    if (changedUID) {
      NSString *userID = [self.userInfoService obtainUserID];
      [[QNAPIClient shared] setUserID:userID];
    }
    if (refreshAfterLogout) {
      self.unhandledLogoutAvailable = YES;
      self.needsEntitlementRefresh = YES;
      [self.remoteConfigManager userHasBeenChanged];
      [self resetActualPermissionsCache];
      [self resumeRetainedPurchaseAccessRetries];
    }
  }

  NSError *cancellation = [self identityCancellationError];
  for (QONUserInfoCompletionHandler completion in cancelledUsers) {
    run_block_on_main(completion, nil, cancellation);
  }
  for (QONEntitlementsCompletionHandler completion in cancelledEntitlements) {
    run_block_on_main(completion, @{}, cancellation);
  }
  if (interruptedIdentity) {
    [self handlePendingRequests:nil];
  } else if (refreshAfterLogout) {
    __weak QNProductCenterManager *weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
      [weakSelf handlePendingRequests:nil];
    });
  } else {
    [self.remoteConfigManager handlePendingRequests];
  }
  if (pendingCompletions.count > 0) {
    for (NSArray<QONUserInfoCompletionHandler> *blocks in pendingCompletions) {
      [self deliverIdentityCompletions:blocks user:nil error:cancellation];
    }
  }
}

- (void)resetActiveIdentity {
  self.identityInProgress = NO;
  self.activeIdentityUserID = nil;
}

- (NSUInteger)advanceIdentityGenerationClearingOfferings:(BOOL)clearOfferings {
  if (clearOfferings) {
    QONLaunchResult *cached = [self cachedLaunchResult];
    if (cached.offerings) {
      cached.offerings = nil;
      [self.persistentStorage storeObject:cached forKey:kLaunchResult];
    }
    self.launchResult.offerings = nil;
    self.publishedOfferingsSequence = 0;
    self.offeringsCatalogNeedsRefresh = YES;
  }
  self.productsRetryInProgress = NO;
  self.publishedAccessSequence = 0;
  self.localAccessPublicationSequence = 0;
  self.offeringsCatalogRetryAttempted = NO;
  self.offeringsCatalogRetryInProgress = NO;
  self.minimumIdentityAccessSequence = 0;
  self.hasLocallyCalculatedEntitlements = NO;
  self.publishedPurchaseSequence = 0;
  self.purchaseAccessReadBoundary = 0;
  self.entitlementRefreshAfterSequence = 0;
  self.settlementAccessRefreshPending = NO;
  NSMutableArray<QNRestoreCompletionHandler> *cancelled = [self.receiptRestoreBlocks mutableCopy];
  [cancelled addObjectsFromArray:[self takeHistoricalRestoreCompletions]];
  [self.receiptRestoreBlocks removeAllObjects];
  self.receiptRestoreInProgress = NO;
  if (cancelled.count > 0) {
    dispatch_async(dispatch_get_main_queue(), ^{
      NSError *error = [self identityCancellationError];
      for (QNRestoreCompletionHandler completion in cancelled) {
        completion(@{}, error);
      }
    });
  }
  if (!self.launchingFinished) {
    self.activeOrdinaryLaunchSequence = 0;
    self.launchingFinished = YES;
    if (!self.launchResult) {
      self.launchError = [self identityCancellationError];
    }
  }
  NSArray<QONProductsCompletionHandler> *cancelledProducts = [self.productsBlocks copy];
  NSArray<QONOfferingsCompletionHandler> *cancelledOfferings = [self.offeringsBlocks copy];
  [self.productsBlocks removeAllObjects];
  [self.offeringsBlocks removeAllObjects];
  if (cancelledProducts.count + cancelledOfferings.count > 0) {
    dispatch_async(dispatch_get_main_queue(), ^{
      NSError *error = [self identityCancellationError];
      for (QONProductsCompletionHandler completion in cancelledProducts) {
        completion(@{}, error);
      }
      for (QONOfferingsCompletionHandler completion in cancelledOfferings) {
        completion(nil, error);
      }
    });
  }
  return ++self.identityGeneration;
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
  if (!completion) {
    return;
  }
  QONUser *user;
  NSError *error;
  NSUInteger generation;
  @synchronized (self) {
    if (!self.launchingFinished) {
      [self.userInfoBlocks addObject:completion];
      return;
    }
    [self actualizeUserInfo];
    user = self.user;
    error = self.launchError;
    generation = self.identityGeneration;
  }
  [self deliverUserCompletions:@[completion] generation:generation user:user error:error];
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
  @synchronized (self) {
    if (!self.unhandledLogoutAvailable) {
      return;
    }
    self.unhandledLogoutAvailable = NO;
    self.launchingFinished = NO;
  }
  [self launchWithTrigger:QONRequestTriggerLogout completion:nil];
}

- (void)purchase:(QONProduct *)product options:(QONPurchaseOptions *)options completion:(QONPurchaseCompletionHandler)completion {
  [self purchase:product.qonversionID purchaseOptions:options completion:completion];
}

- (void)purchase:(NSString *)productID purchaseOptions:(QONPurchaseOptions *)options completion:(QONPurchaseCompletionHandler)completion {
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
  
  [self purchaseWithProductID:productID options:options completion:resultCompletion];
}

- (void)purchaseWithProductID:(NSString *)productID options:(QONPurchaseOptions *)options
                   completion:(QONPurchaseResultCompletionHandler)completion {
  __weak QNProductCenterManager *weakSelf = self;
  @synchronized (self) {
    if ([self deferPurchaseUntilIdentifyCompletes:^(NSError *error) {
      if (error) {
        [weakSelf handlePurchaseError:error completion:completion];
      } else {
        [weakSelf purchaseWithProductID:productID options:options completion:completion];
      }
    }]) {
      return;
    }
    QONProduct *product = productID.length > 0 ? [self QNProduct:productID] : nil;
    if (!product) {
      [self handlePurchaseError:[QONErrors errorWithQONErrorCode:QONErrorCodeProductNotFound] completion:completion];
      return;
    }
    [self purchaseWithResult:product options:options completion:completion];
  }
}

- (void)purchaseWithResult:(QONProduct *)product options:(QONPurchaseOptions *)options completion:(nonnull QONPurchaseResultCompletionHandler)completion {
  if (self.launchMode == QONLaunchModeAnalytics) {
    QONVERSION_LOG(@"⚠️ Making purchases via Qonversion in the Analytics mode can lead to an inconsistent state in the store. Consider switching to the Subscription management mode.");
  }

  __weak QNProductCenterManager *weakSelf = self;
  @synchronized (self) {
    if ([self deferPurchaseUntilIdentifyCompletes:^(NSError *error) {
      if (error) {
        [weakSelf handlePurchaseError:error completion:completion];
      } else if (product.qonversionID.length > 0) {
        [weakSelf purchaseWithProductID:product.qonversionID options:options completion:completion];
      } else {
        [weakSelf purchaseWithResult:product options:options completion:completion];
      }
    }]) {
      return;
    }
    NSString *storeID = product.storeID;
    if ([self handlePendingPurchaseForStoreID:storeID completion:completion]) {
      return;
    }
    BOOL needsStoreProduct = storeID.length > 0 && ![self.storeKitService productAt:storeID];
    if (needsStoreProduct && ![self.loadingStoreProductIDs containsObject:storeID]) {
      [self.attemptedStoreProductIDs removeObject:storeID];
    }

    if (self.launchError) {
      [self handleLaunchErrorForProduct:product options:options completion:completion];
    } else if (needsStoreProduct) {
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
  NSUInteger generation = self.identityGeneration;
  __weak QNProductCenterManager *weakSelf = self;
  [self launchWithTrigger:QONRequestTriggerPurchase completion:^(QONLaunchResult *result, NSError *error) {
    QNProductCenterManager *manager = weakSelf;
    @synchronized (manager) {
      if (generation != manager.identityGeneration) {
        error = [manager identityCancellationError];
      } else if (!error || ([manager getActualProducts].count > 0 &&
                            !([error.domain isEqualToString:NSURLErrorDomain] && error.code == NSURLErrorCancelled))) {
        QONProduct *recoveredProduct = product.qonversionID.length > 0 ? [manager QNProduct:product.qonversionID] : product;
        if (recoveredProduct) {
          if (manager.productsLoading) {
            [manager prepareDelayedPurchase:recoveredProduct options:options completion:completion];
          } else {
            [manager processPurchase:recoveredProduct options:options completion:completion];
          }
          return;
        }
        error = [QONErrors errorWithQONErrorCode:QONErrorCodeProductNotFound];
      }
    }
    [manager handlePurchaseError:error completion:completion];
  }];
}

- (void)handleNoProductsForProduct:(QONProduct *)product 
                           options:(QONPurchaseOptions *)options 
                        completion:(nonnull QONPurchaseResultCompletionHandler)completion {
  [self prepareDelayedPurchase:product options:options completion:completion];
  if (![self loadProducts] && !self.productsLoading && self.launchingFinished) {
    [self executeProductsBlocks];
  }
}

- (void)handleDirectPurchaseForProduct:(QONProduct *)product 
                               options:(QONPurchaseOptions *)options 
                            completion:(nonnull QONPurchaseResultCompletionHandler)completion {
  [self processPurchase:product options:options completion:completion];
}

- (void)prepareDelayedPurchase:(QONProduct *)product 
                       options:(QONPurchaseOptions *)options 
                    completion:(nonnull QONPurchaseResultCompletionHandler)completion {
  NSUInteger generation = self.identityGeneration;
  QONProductsCompletionHandler productsCompletion = ^(NSDictionary<NSString *, QONProduct *> *result, NSError *error) {
    @synchronized (self) {
      if (generation != self.identityGeneration) {
        error = [self identityCancellationError];
      } else if (!error) {
        QONProduct *loadedProduct = product.qonversionID.length > 0 ? result[product.qonversionID] : product;
        if (loadedProduct) {
          [self processPurchase:loadedProduct options:options completion:completion];
          return;
        }
        error = [QONErrors errorWithQONErrorCode:QONErrorCodeProductNotFound];
      }
    }
    [self handlePurchaseError:error completion:completion];
  };
  
  [self.productsBlocks addObject:productsCompletion];
}

- (void)processPurchase:(QONProduct *)product 
                options:(QONPurchaseOptions *)options 
             completion:(nonnull QONPurchaseResultCompletionHandler)completion {
  if (self.pendingIdentityUserID.length > 0 || self.identityInProgress) {
    [self handlePurchaseError:[self identityCancellationError] completion:completion];
    return;
  }

  if ([self handlePendingPurchaseForStoreID:product.storeID completion:completion]) {
    return;
  }
  
  if (product.storeID.length > 0) {
    if (@available(iOS 12.2, macOS 10.14.4, watchOS 6.2, visionOS 1.0, tvOS 12.2, *)) {
      if (![self canUseSignedPromoNonce:options.promoOffer.paymentDiscount.nonce]) {
        [self handlePurchaseError:[self identityCancellationError] completion:completion];
        return;
      }
    }
    QNStoreKitPurchaseScope *scope = [self registerPurchaseWithStoreID:product.storeID options:options completion:completion];
    if (!scope) {
      dispatch_async(dispatch_get_main_queue(), ^{
        completion([QONPurchaseResult pending]);
      });
      return;
    }
    if ([_storeKitService purchase:product.storeID options:options identityId:scope.paymentToken]) {
      return;
    }
    [self.purchasingBlocks removeObjectForKey:product.storeID];
    [self.pendingPurchaseScopes removeObjectForKey:product.storeID];
    [self forgetPaymentOwnerForKey:scope.paymentOwnerKeys.firstObject];
    if (scope.paymentOwnerKeys.count == 0) {
      [self updatePurchaseOptions:nil purchaseKey:product.storeID];
    }
  }

  QONVERSION_LOG(@"❌ Store product with id: %@ not found", product.storeID);
  NSError *error = [QONErrors errorWithQONErrorCode:QONErrorCodeProductNotFound];
  [self handlePurchaseError:error completion:completion];
}

- (QNStoreKitPurchaseScope *)currentPurchaseScope {
  QNStoreKitPurchaseScope *scope = [QNStoreKitPurchaseScope new];
  scope.generation = self.identityGeneration;
  scope.uid = [self.userInfoService obtainUserID];
  return scope;
}

- (BOOL)canUseSignedPromoNonce:(NSUUID *)nonce {
  QNStoreKitPurchaseScope *scope = nonce ? self.signedPromoScopes[nonce] : nil;
  NSString *identityID = [self.userInfoService obtainCustomIdentityUserID] ?: @"";
  return !scope || (scope.generation == self.identityGeneration && [scope.uid isEqualToString:[self.userInfoService obtainUserID]] &&
    [scope.signedIdentityID isEqualToString:identityID] && [scope.signedOfferExpiresAt timeIntervalSinceNow] > 0);
}

- (NSMutableDictionary<NSUUID *, QNStoreKitPurchaseScope *> *)loadSignedPromoScopes {
  NSMutableDictionary<NSUUID *, QNStoreKitPurchaseScope *> *scopes = [NSMutableDictionary new];
  id stored = [self.persistentStorage loadObjectForKey:kStoreKitSignedPromotions];
  if (![stored isKindOfClass:NSDictionary.class]) {
    return scopes;
  }
  for (id key in stored) {
    id saved = stored[key];
    NSUUID *nonce = [key isKindOfClass:NSString.class] ? [[NSUUID alloc] initWithUUIDString:key] : nil;
    if (!nonce || ![saved isKindOfClass:NSDictionary.class]) {
      continue;
    }
    id uid = saved[@"uid"];
    id token = saved[@"token"];
    id externalID = saved[@"externalID"];
    id expires = saved[@"expires"];
    if (![uid isKindOfClass:NSString.class] || [uid length] == 0 || ![token isKindOfClass:NSString.class] ||
        ![[NSUUID alloc] initWithUUIDString:token] || ![externalID isKindOfClass:NSString.class] ||
        ![expires isKindOfClass:NSDate.class] || [expires timeIntervalSinceNow] <= 0) {
      continue;
    }
    QNStoreKitPurchaseScope *scope = [QNStoreKitPurchaseScope new];
    scope.generation = self.identityGeneration;
    scope.uid = uid;
    scope.paymentToken = token;
    scope.signedIdentityID = externalID;
    scope.signedOfferExpiresAt = expires;
    scopes[nonce] = scope;
  }
  return scopes;
}

- (void)persistSignedPromoScopes {
  NSMutableDictionary *saved = [NSMutableDictionary new];
  for (NSUUID *nonce in self.signedPromoScopes.allKeys) {
    QNStoreKitPurchaseScope *scope = self.signedPromoScopes[nonce];
    if ([scope.signedOfferExpiresAt timeIntervalSinceNow] <= 0 || scope.uid.length == 0) {
      [self.signedPromoScopes removeObjectForKey:nonce];
    } else {
      saved[nonce.UUIDString] = @{
        @"uid": scope.uid, @"token": scope.paymentToken, @"externalID": scope.signedIdentityID, @"expires": scope.signedOfferExpiresAt
      };
    }
  }
  [self.persistentStorage storeObject:[saved copy] forKey:kStoreKitSignedPromotions];
}

- (BOOL)handlePendingPurchaseForStoreID:(NSString *)storeID completion:(QONPurchaseResultCompletionHandler)completion {
  if (storeID.length == 0) {
    return NO;
  }
  NSString *activeUID = [self.userInfoService obtainUserID];
  BOOL pending = self.pendingPurchaseScopes[storeID] != nil || self.purchasingBlocks[storeID] != nil;
  SKPaymentTransaction *transaction = [self.storeKitService unfinishedPaymentForProduct:storeID];
  NSString *transactionID = transaction.transactionIdentifier;
  QNStoreKitPurchaseAwaitingAccess *acceptedPurchase = transactionID ? self.purchasesAwaitingAccess[transactionID] : nil;
  if (!acceptedPurchase) {
    for (QNStoreKitPurchaseAwaitingAccess *purchase in self.purchasesAwaitingAccess.allValues) {
      if ([purchase.scope.uid isEqualToString:activeUID] && [purchase.storeID isEqualToString:storeID]) {
        acceptedPurchase = purchase;
        break;
      }
    }
  }
  if (acceptedPurchase) {
    [self refreshEntitlementsForActiveOwner:acceptedPurchase.scope.uid];
  } else if (transaction && transaction.transactionState == SKPaymentTransactionStatePurchased) {
    BOOL settlementInFlight = transactionID.length > 0 && [self.settlingPurchaseIDs containsObject:transactionID];
    QNStoreKitPurchaseScope *scope = transactionID.length > 0 ? self.transactionPurchaseScopes[transactionID] : nil;
    QNStoreKitPurchaseScope *pendingScope = self.pendingPurchaseScopes[storeID];
    NSString *owner = scope.uid ?: [self recordedOwnerForPurchasedTransaction:transaction storeID:storeID];
    BOOL joinsSettlement = completion && transactionID.length > 0 && [owner isEqualToString:activeUID] &&
      !self.purchasingBlocks[storeID] && (!pendingScope || pendingScope == scope);
    if (joinsSettlement) {
      scope = scope ?: [self currentPurchaseScope];
      scope.generation = self.identityGeneration;
      self.transactionPurchaseScopes[transactionID] = scope;
      self.pendingPurchaseScopes[storeID] = scope;
      self.purchasingBlocks[storeID] = completion;
    }
    if (!settlementInFlight) {
      [self.storeKitService resumeUnfinishedTransaction:transaction];
    }
    if (joinsSettlement) {
      return YES;
    }
  }
  if (!pending && !transaction && !acceptedPurchase) {
    return NO;
  }
  if (completion) {
    dispatch_async(dispatch_get_main_queue(), ^{ completion([QONPurchaseResult pending]); });
  }
  return YES;
}

- (QNStoreKitPurchaseScope *)registerPurchaseWithStoreID:(NSString *)storeID options:(QONPurchaseOptions *)options
                                              completion:(QONPurchaseResultCompletionHandler)completion {
  QONPurchaseResultCompletionHandler previousBuyer = self.purchasingBlocks[storeID];
  QNStoreKitPurchaseScope *scope = [self currentPurchaseScope];
  scope.options = options;
  scope.paymentToken = NSUUID.UUID.UUIDString;
  NSString *discountKey;
  if (@available(iOS 12.2, macOS 10.14.4, watchOS 6.2, visionOS 1.0, tvOS 12.2, *)) {
    if (options.promoOffer) {
      NSUUID *nonce = options.promoOffer.paymentDiscount.nonce;
      QNStoreKitPurchaseScope *signingScope = nonce ? self.signedPromoScopes[nonce] : nil;
      // A caller-signed offer must retain the application username used in its signature.
      scope.paymentToken = signingScope ? signingScope.paymentToken : [self.userInfoService obtainCustomIdentityUserID];
      discountKey = QNStoreKitPaymentOwnerKey(nonce.UUIDString, storeID);
    }
  }
  scope.paymentOwnerKeys = [self paymentOwnerKeysForUsername:scope.paymentToken discountKey:discountKey storeID:storeID];
  return [self storePaymentScope:scope storeID:storeID completion:completion previousBuyer:previousBuyer] ? scope : nil;
}

- (NSArray<NSString *> *)paymentOwnerKeysForUsername:(NSString *)username discountKey:(NSString *)discountKey
                                           storeID:(NSString *)storeID {
  NSString *usernameKey = QNStoreKitPaymentOwnerKey(username, storeID);
  if (usernameKey && discountKey && ![usernameKey isEqualToString:discountKey]) {
    return @[discountKey, usernameKey];
  }
  NSString *key = usernameKey ?: discountKey;
  return key ? @[key] : @[];
}

- (BOOL)storePaymentScope:(QNStoreKitPurchaseScope *)scope storeID:(NSString *)storeID
               completion:(QONPurchaseResultCompletionHandler)completion
            previousBuyer:(QONPurchaseResultCompletionHandler)previousBuyer {
  if (![self persistPaymentScope:scope]) {
    return NO;
  }
  self.pendingPurchaseScopes[storeID] = scope;
  self.purchasingBlocks[storeID] = completion;
  if (scope.options) {
    [self updatePurchaseOptions:scope.options purchaseKey:scope.paymentOwnerKeys.firstObject ?: storeID];
  }
  if (previousBuyer) {
    dispatch_async(dispatch_get_main_queue(), ^{
      previousBuyer([QONPurchaseResult errorWithError:[self identityCancellationError]]);
    });
  }
  return YES;
}

- (BOOL)persistPaymentScope:(QNStoreKitPurchaseScope *)scope {
  for (NSString *ownerKey in scope.paymentOwnerKeys) {
    if (self.paymentOwners[ownerKey]) {
      return NO;
    }
  }
  if (scope.paymentOwnerKeys.count > 0 && scope.uid.length > 0) {
    NSDictionary *owner = @{@"uid": scope.uid, @"keys": scope.paymentOwnerKeys};
    for (NSString *ownerKey in scope.paymentOwnerKeys) {
      self.paymentOwners[ownerKey] = owner;
    }
    [self.persistentStorage storeObject:[self.paymentOwners copy] forKey:kStoreKitPaymentOwners];
  }
  return YES;
}

- (NSString *)paymentOwnerKeyForTransaction:(SKPaymentTransaction *)transaction storeID:(NSString *)storeID {
  NSString *discountKey;
  if (@available(iOS 12.2, macOS 10.14.4, watchOS 6.2, visionOS 1.0, tvOS 12.2, *)) {
    discountKey = QNStoreKitPaymentOwnerKey(transaction.payment.paymentDiscount.nonce.UUIDString, storeID);
  }
  NSArray<NSString *> *keys = [self paymentOwnerKeysForUsername:transaction.payment.applicationUsername
                                                    discountKey:discountKey storeID:storeID];
  for (NSString *key in keys) {
    if (self.paymentOwners[key]) {
      return key;
    }
  }
  return keys.firstObject;
}

- (BOOL)hasPersistedPaymentOwnerForStoreID:(NSString *)storeID {
  if (storeID.length == 0) {
    return NO;
  }
  NSString *suffix = [@":" stringByAppendingString:storeID];
  for (id key in self.paymentOwners) {
    if ([key isKindOfClass:NSString.class] && [key hasSuffix:suffix]) {
      return YES;
    }
  }
  return NO;
}

- (void)forgetPaymentOwnerForKey:(NSString *)ownerKey {
  NSDictionary *owner = ownerKey ? self.paymentOwners[ownerKey] : nil;
  if ([owner isKindOfClass:NSDictionary.class]) {
    NSArray<NSString *> *keys = owner[@"keys"];
    for (NSString *key in keys) {
      if ([self.paymentOwners[key] isEqual:owner]) {
        [self.paymentOwners removeObjectForKey:key];
      }
    }
    [self.persistentStorage storeObject:[self.paymentOwners copy] forKey:kStoreKitPaymentOwners];
    [self updatePurchaseOptions:nil purchaseKey:keys.firstObject ?: ownerKey];
  }
}

- (void)rememberPurchaseOwner:(NSString *)uid transactionID:(NSString *)transactionID {
  if (transactionID.length > 0 && uid.length > 0 && ![uid isEqual:self.transactionOwnerUIDs[transactionID]]) {
    self.transactionOwnerUIDs[transactionID] = uid;
    [self.persistentStorage storeObject:[self.transactionOwnerUIDs copy] forKey:kStoreKitTransactionOwners];
  }
}

- (void)handlePurchaseError:(NSError *)error
                 completion:(nonnull QONPurchaseResultCompletionHandler)completion {
  if (completion) {
    dispatch_async(dispatch_get_main_queue(), ^{
      completion([QONPurchaseResult errorWithError:error]);
    });
  }
}


- (void)restoreReceipt:(QNRestoreCompletionHandler)completion {
  NSUInteger generation;
  NSArray<QNRestoreCompletionHandler> *superseded = nil;
  @synchronized (self) {
    generation = self.identityGeneration;
    if (self.receiptRestoreInProgress && generation != self.receiptRestoreIdentityGeneration) {
      superseded = [self.receiptRestoreBlocks copy];
      [self.receiptRestoreBlocks removeAllObjects];
      self.receiptRestoreInProgress = NO;
    }
    if (completion) {
      [self.receiptRestoreBlocks addObject:completion];
    }
    if (self.receiptRestoreInProgress) {
      return;
    }
    self.receiptRestoreInProgress = YES;
    self.receiptRestoreIdentityGeneration = generation;
  }

  for (QNRestoreCompletionHandler oldCompletion in superseded) {
    run_block_on_main(oldCompletion, @{}, [self identityCancellationError]);
  }
  __weak QNProductCenterManager *weakSelf = self;
  [self.storeKitService receipt:^(NSString *receipt) {
    dispatch_async(dispatch_get_main_queue(), ^{
      QNProductCenterManager *manager = weakSelf;
      @synchronized (manager) {
        if (generation == manager.identityGeneration) {
          [manager launch:QONRequestTriggerRestore identityGeneration:generation
                completion:^(QONLaunchResult *result, NSError *error, NSUInteger sequence, NSDictionary *data) {
            dispatch_async(dispatch_get_main_queue(), ^{
              [weakSelf finishReceiptRestore:result error:error generation:generation sequence:sequence data:data];
            });
          }];
          return;
        }
      }
      [manager finishReceiptRestore:nil error:[manager identityCancellationError] generation:generation sequence:0 data:nil];
    });
  }];
}

- (void)finishReceiptRestore:(QONLaunchResult *)result error:(NSError *)error
                  generation:(NSUInteger)generation sequence:(NSUInteger)sequence data:(NSDictionary *)data {
  NSArray<QNRestoreCompletionHandler> *completions;
  NSDictionary<NSString *, QONEntitlement *> *entitlements = @{};
  BOOL current;
  BOOL finished;
  NSUInteger completedGeneration;
  @synchronized (self) {
    if (!self.receiptRestoreInProgress || generation != self.receiptRestoreIdentityGeneration) {
      return;
    }
    current = generation == self.identityGeneration && [self canApplyRestoreResult:result sequence:sequence];
    self.receiptRestoreInProgress = NO;
    completions = [self.receiptRestoreBlocks copy];
    [self.receiptRestoreBlocks removeAllObjects];
    if (current && !error && [self deferRestoreCompletionsOverlappingPurchase:completions result:result sequence:sequence]) {
      completions = @[];
    } else if (current) {
      if (!error) {
        [self handleUserSwitchIfNeededWithResult:result];
        [self preserveCatalogInResult:result data:data sequence:sequence];
        [self publishProductEntitlementRelation:data sequence:sequence];
        [self publishLaunchMetadata:data sequence:sequence];
        [self storeLaunchResultIfNeeded:result];
        self.launchResult = result;
        self.publishedRestoreSequence = sequence;
        self.publishedLaunchSequence = MAX(self.publishedLaunchSequence, sequence);
        self.publishedAccessSequence = sequence;
        self.publishedLaunchOutcomeSequence = MAX(self.publishedLaunchOutcomeSequence, sequence);
        self.entitlements = result.entitlements ?: @{};
        self.hasLocallyCalculatedEntitlements = NO;
        [self finishPurchasesAwaitingAccessAfterSequence:sequence owner:result.uid];
        if (sequence > self.entitlementRefreshAfterSequence && !self.identityInProgress && !self.pendingIdentityUserID) {
          self.needsEntitlementRefresh = NO;
          self.settlementAccessRefreshPending = NO;
        }
      }
      if (!error || [[self.userInfoService obtainUserID] isEqual:result.uid]) {
        entitlements = result.entitlements ?: @{};
      }
      self.launchError = error;
    }
    finished = [self markOrdinaryLaunchFinished:sequence];
    completedGeneration = self.identityGeneration;
  }
  [self notifyIfLaunchFinished:finished];
  [self executeUserBlocksForGeneration:completedGeneration];
  @synchronized (self) {
    if (current && completedGeneration == self.identityGeneration) {
      [self loadProducts];
    }
  }
  [self handlePendingRequests:current ? error : nil];
  [self resumeProductsAfterInterruptedLaunch];
  for (QNRestoreCompletionHandler completion in completions) {
    dispatch_block_t deliver = ^{
      BOOL canDeliver;
      @synchronized (self) {
        canDeliver = current && completedGeneration == self.identityGeneration;
        [self beginIdentityBoundDelivery];
      }
      [self completeIdentityBoundDelivery:^{
        completion(canDeliver ? entitlements : @{}, canDeliver ? error : [self identityCancellationError]);
      }];
    };
    run_block_on_main(deliver);
  }
}

- (BOOL)canApplyRestoreResult:(QONLaunchResult *)result sequence:(NSUInteger)sequence {
  if ([self restoreReadOverlappedPurchaseForUID:result.uid sequence:sequence]) {
    return YES;
  }
  if (sequence < MAX(self.publishedRestoreSequence, self.publishedPurchaseSequence)) {
    return NO;
  }
  // A restore can discover a different account. Other access refreshes can only update the current one.
  BOOL restoresCurrentAccount = !result.uid.length || [result.uid isEqualToString:[self.userInfoService obtainUserID]];
  return !restoresCurrentAccount || sequence >= [self latestAccessPublicationSequence];
}

- (BOOL)restoreReadOverlappedPurchaseForUID:(id)uid sequence:(NSUInteger)sequence {
  return sequence > 0 && sequence >= self.publishedRestoreSequence &&
    sequence <= self.purchaseAccessReadBoundary && [[self.userInfoService obtainUserID] isEqual:uid];
}

- (BOOL)deferRestoreCompletionsOverlappingPurchase:(NSArray<QNRestoreCompletionHandler> *)completions
                                           result:(QONLaunchResult *)result sequence:(NSUInteger)sequence {
  if (![self restoreReadOverlappedPurchaseForUID:result.uid sequence:sequence]) {
    return NO;
  }
  NSUInteger boundary = self.purchaseAccessReadBoundary;
  NSUInteger generation = self.identityGeneration;
  NSString *owner = result.uid;
  __weak QNProductCenterManager *weakSelf = self;
  for (QNRestoreCompletionHandler completion in completions) {
    QONEntitlementsCompletionHandler verifyAccess = ^(NSDictionary *entitlements, NSError *error) {
      QNProductCenterManager *manager = weakSelf;
      NSDictionary *verifiedAccess;
      @synchronized (manager) {
        if (generation != manager.identityGeneration || ![owner isEqualToString:[manager.userInfoService obtainUserID]]) {
          error = [manager identityCancellationError];
        } else if (!error && manager.publishedAccessSequence > boundary && !manager.hasLocallyCalculatedEntitlements) {
          verifiedAccess = [manager getActualEntitlementsForDefaultState:NO] ?: @{};
        }
      }
      completion(verifiedAccess ?: @{}, error ?: (verifiedAccess ? nil :
        [QONErrors errorWithQONErrorCode:QONErrorCodeResponseParsingFailed]));
    };
    [self.entitlementsBlocks addObject:[verifyAccess copy]];
  }
  if (self.publishedAccessSequence <= boundary || self.hasLocallyCalculatedEntitlements) {
    self.needsEntitlementRefresh = YES;
    self.entitlementRefreshAfterSequence = MAX(self.entitlementRefreshAfterSequence, boundary);
    self.settlementAccessRefreshPending = YES;
  }
  return YES;
}

- (void)restoreTransactions:(QNRestoreCompletionHandler)completion {
  @synchronized (self) {
    if (self.restoreInProgress) {
      if (completion) {
        [self.restorePurchasesBlocks addObject:completion];
      }
      return;
    }
    if (self.nativeRestoreContext) {
      // StoreKit's native enumeration callbacks have no request ID. Keep the retiring
      // context for those callbacks and restore the active account through its receipt.
      [self restoreReceipt:completion];
      return;
    }
    if (completion) {
      [self.restorePurchasesBlocks addObject:completion];
    }
    self.awaitingRestoreResult = YES;
    self.restoreInProgress = YES;
    self.restoredTransactions = nil;
    QNStoreKitRestoreContext *context = [QNStoreKitRestoreContext new];
    context.generation = self.identityGeneration;
    context.uid = [self.userInfoService obtainUserID];
    context.transactionsAwaitingProducts = [NSMutableSet new];
    context.ownersNeedingAccessAfterSync = [NSMutableSet new];
    context.ownersSettledBeforeHistoricalSync = [NSMutableSet new];
    self.historicalRestoreContext = context;
    __weak QNProductCenterManager *weakSelf = self;
    [self scheduleHistoricalRestoreDeadline:^{
      [weakSelf continueHistoricalRestoreAfterTransactionTimeout:context];
    }];
    dispatch_async(dispatch_get_main_queue(), ^{
      @synchronized (self) {
        if (!self.awaitingRestoreResult || self.historicalRestoreContext != context) {
          return;
        }
        self.nativeRestoreContext = context;
      }
      [self.storeKitService restore];
    });
  }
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
      if (error && !weakSelf.pendingIdentityUserID &&
          (!weakSelf.needsEntitlementRefresh || weakSelf.hasLocallyCalculatedEntitlements)) {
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
  if (self.launchError || self.unhandledLogoutAvailable || self.needsEntitlementRefresh) {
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
    // A synchronous rate-limit failure can reach this path from inside a locked refresh.
    dispatch_async(dispatch_get_main_queue(), ^{
      BOOL current;
      @synchronized (self) {
        current = generation == self.identityGeneration;
        [self beginIdentityBoundDelivery];
      }
      [self completeIdentityBoundDelivery:^{
        block(current ? entitlements : @{}, current ? error : [self identityCancellationError]);
      }];
    });
  }
}

- (void)executeEntitlementsBlocksWithError:(NSError *)error {
  NSArray<QONEntitlementsCompletionHandler> *blocks;
  NSDictionary<NSString *, QONEntitlement *> *cachedEntitlements;
  NSUInteger generation;
  @synchronized (self) {
    if (!self.launchingFinished || [self isRestoringForIdentity] || self.identityInProgress ||
        self.pendingIdentityUserID.length > 0 || self.entitlementsBlocks.count == 0) {
      return;
    }
    blocks = [self.entitlementsBlocks copy];
    [self.entitlementsBlocks removeAllObjects];
    generation = self.identityGeneration;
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

- (void)executeUserBlocksForGeneration:(NSUInteger)generation {
  NSArray<QONUserInfoCompletionHandler> *blocks;
  QONUser *user;
  NSError *error;
  @synchronized (self) {
    if (generation != self.identityGeneration || !self.launchingFinished || self.userInfoBlocks.count == 0) {
      return;
    }
    blocks = [self.userInfoBlocks copy];
    [self.userInfoBlocks removeAllObjects];
    [self actualizeUserInfo];
    user = self.user;
    error = self.launchError;
  }
  [self deliverUserCompletions:blocks generation:generation user:user error:error];
}

- (void)executeOfferingsBlocks {
  [self executeOfferingsBlocksWithError:nil];
}

- (void)executeOfferingsBlocksWithError:(NSError * _Nullable)error {
  NSArray<QONOfferingsCompletionHandler> *blocks;
  QONOfferings *offerings;
  NSError *resultError = error;
  NSUInteger generation;
  @synchronized (self) {
    if (self.offeringsBlocks.count == 0 || ![self isUserStable] || self.offeringsCatalogRetryInProgress) {
      return;
    }
    if (!error && [self refreshOfferingsAfterIdentityIfNeeded]) {
      return;
    }
    blocks = [self.offeringsBlocks copy];
    [self.offeringsBlocks removeAllObjects];
    generation = self.identityGeneration;
    if (!error) {
      offerings = [self enrichOfferingsWithStoreProducts];
      resultError = offerings ? nil : (self.launchError ?: [QONErrors emptyOfferingsError]);
    }
  }
  for (QONOfferingsCompletionHandler completion in blocks) {
    dispatch_async(dispatch_get_main_queue(), ^{
      NSError *deliveryError;
      @synchronized (self) {
        if (generation == self.identityGeneration && ![self isUserStable]) {
          [self offerings:completion];
          return;
        }
        deliveryError = generation == self.identityGeneration ? resultError : [self identityCancellationError];
        [self beginIdentityBoundDelivery];
      }
      [self completeIdentityBoundDelivery:^{
        completion(deliveryError ? nil : offerings, deliveryError);
      }];
    });
  }
}

- (BOOL)refreshOfferingsAfterIdentityIfNeeded {
  if (!self.offeringsCatalogNeedsRefresh || self.offeringsCatalogRetryAttempted || [self getActualOfferings]) {
    return NO;
  }
  NSUInteger generation = self.identityGeneration;
  self.offeringsCatalogRetryAttempted = YES;
  self.offeringsCatalogRetryInProgress = YES;
  __weak QNProductCenterManager *weakSelf = self;
  [self launchWithTrigger:QONRequestTriggerProducts completion:^(QONLaunchResult *result, NSError *error) {
    QNProductCenterManager *manager = weakSelf;
    @synchronized (manager) {
      if (generation != manager.identityGeneration) {
        return;
      }
      manager.offeringsCatalogRetryInProgress = NO;
      if (manager.productsLoading) {
        [manager.productsBlocks addObject:[^(NSDictionary *products, NSError *productError) {
          QNProductCenterManager *currentManager = weakSelf;
          @synchronized (currentManager) {
            if (generation == currentManager.identityGeneration) {
              [currentManager executeOfferingsBlocksWithError:productError];
            }
          }
        } copy]];
      } else {
        BOOL cancelled = [error.domain isEqualToString:NSURLErrorDomain] && error.code == NSURLErrorCancelled;
        [manager executeOfferingsBlocksWithError:cancelled ? error : nil];
      }
    }
  } completesObsoleteCatalog:YES];
  return YES;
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
  NSArray<QONProductsCompletionHandler> *blocks;
  NSDictionary *result = @{};
  NSError *resultError = error;
  NSUInteger generation;
  @synchronized (self) {
    if (self.productsBlocks.count == 0 || self.productsRetryInProgress || ![self isUserStable]) {
      return;
    }
    blocks = [self.productsBlocks copy];
    [self.productsBlocks removeAllObjects];
    generation = self.identityGeneration;
    if (!error) {
      NSArray *products = (self.launchResult.products ?: @{}).allValues;
      if (self.launchError) {
        NSDictionary<NSString *, QONProduct *> *actualProducts = [self getActualProducts];
        products = actualProducts.count > 0 ? actualProducts.allValues : products;
        resultError = actualProducts.count > 0 ? nil : self.launchError;
      }
      result = resultError ? @{} : [self enrichProductsWithStoreProducts:products];
    }
  }
  for (QONProductsCompletionHandler completion in blocks) {
    dispatch_async(dispatch_get_main_queue(), ^{
      NSError *deliveryError;
      @synchronized (self) {
        if (generation == self.identityGeneration && ![self isUserStable]) {
          [self.productsBlocks addObject:completion];
          return;
        }
        deliveryError = generation == self.identityGeneration ? resultError : [self identityCancellationError];
        [self beginIdentityBoundDelivery];
      }
      [self completeIdentityBoundDelivery:^{
        completion(deliveryError ? @{} : result, deliveryError);
      }];
    });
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

- (BOOL)loadProducts {
  if (self.productsLoading) {
    return NO;
  }
  NSMutableSet<NSString *> *missing = [NSMutableSet new];
  for (QONProduct *product in [self getActualProducts].allValues) {
    if (product.storeID.length > 0 && ![self.attemptedStoreProductIDs containsObject:product.storeID] &&
        ![self.storeKitService productAt:product.storeID]) {
      [missing addObject:product.storeID];
    }
  }
  if (missing.count == 0) {
    return NO;
  }
  self.productsLoading = YES;
  self.loadingStoreProductIDs = missing;
  self.loadingStoreProductsGeneration = self.identityGeneration;
  [self.attemptedStoreProductIDs unionSet:missing];
  [self.storeKitService loadProducts:missing];
  return YES;
}

- (BOOL)deferRequestUntilIdentifyCompletes:(void (^)(NSError *error))resume {
  if (self.deferredIdentityMutations > 0) {
    dispatch_block_t resumeRequest = ^{ resume(nil); };
    if (self.identityBoundDeliveryDepth > 0) {
      [self.operationsWaitingForIdentityDelivery addObject:[resumeRequest copy]];
    } else {
      dispatch_async(dispatch_get_main_queue(), resumeRequest);
    }
    return YES;
  }
  NSString *identityId = self.pendingIdentityUserID ?: self.activeIdentityUserID;
  if (identityId.length == 0) {
    return NO;
  }
  [self addIdentityCompletion:identityId completion:^(QONUser *user, NSError *error) {
    resume(error);
  }];
  return YES;
}

- (BOOL)deferPurchaseUntilIdentifyCompletes:(void (^)(NSError *error))resume {
  NSString *identityId = self.pendingIdentityUserID ?: self.activeIdentityUserID;
  __weak QNProductCenterManager *weakSelf = self;
  return [self deferRequestUntilIdentifyCompletes:^(NSError *error) {
    QNProductCenterManager *manager = weakSelf;
    @synchronized (manager) {
      NSString *nextIdentityId = manager.pendingIdentityUserID ?: manager.activeIdentityUserID;
      BOOL superseded = identityId.length > 0 && nextIdentityId.length > 0 && ![identityId isEqualToString:nextIdentityId];
      resume(error ?: (superseded ? [manager identityCancellationError] : nil));
    }
  }];
}

- (void)products:(QONProductsCompletionHandler)completion {
  __weak QNProductCenterManager *weakSelf = self;
  @synchronized (self) {
    if ([self deferRequestUntilIdentifyCompletes:^(NSError *error) {
      if (error) {
        completion(@{}, error);
      } else {
        [weakSelf products:completion];
      }
    }]) {
      return;
    }
    [self.productsBlocks addObject:completion];
    
    if (self.productsLoading || self.identityInProgress || [self isRestoringForIdentity]) {
      return;
    }
    
    [self.attemptedStoreProductIDs removeAllObjects];
    [self resumeProductRequests];
  }
}

- (void)resumeProductRequests {
  if (self.productsRetryInProgress) {
    return;
  }
  if (!self.launchError && (!self.launchingFinished || self.launchResult)) {
    if (![self loadProducts] && self.launchResult) {
      [self executeProductsBlocks];
    }
    return;
  }

  self.productsRetryInProgress = YES;
  NSUInteger generation = self.identityGeneration;
  [self launchWithTrigger:QONRequestTriggerProducts completion:^(QONLaunchResult *result, NSError *error) {
    @synchronized (self) {
      if (generation != self.identityGeneration) {
        return;
      }
      self.productsRetryInProgress = NO;
      if (![self isUserStable]) {
        return;
      }
      if ([error.domain isEqualToString:NSURLErrorDomain] && error.code == NSURLErrorCancelled) {
        [self executeProductsBlocksWithError:error];
      } else if (!self.productsLoading) {
        [self executeProductsBlocks];
      }
    }
  }];
}

- (void)resumeProductsAfterInterruptedLaunch {
  @synchronized (self) {
    if (self.productsBlocks.count > 0 && !self.productsLoading && [self isUserStable]) {
      [self resumeProductRequests];
    }
  }
}

- (void)checkTrialIntroEligibilityForProductIds:(NSArray<NSString *> *)productIds completion:(QONEligibilityCompletionHandler)completion {
  NSArray *uniqueProductIdentifiers = [NSSet setWithArray:productIds].allObjects;

  __block __weak QNProductCenterManager *weakSelf = self;
  [self products:^(NSDictionary<NSString *,QONProduct *> * _Nonnull result, NSError * _Nullable error) {
    if (error) {
      run_block_on_main(completion, @{}, error);
      return;
    }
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
    NSUInteger generation = weakSelf.identityGeneration;
    QONEligibilityCompletionHandler deliver = ^(NSDictionary *eligibility, NSError *resultError) {
      QNProductCenterManager *manager = weakSelf;
      BOOL current;
      @synchronized (manager) {
        current = generation == manager.identityGeneration;
        [manager beginIdentityBoundDelivery];
      }
      [manager completeIdentityBoundDelivery:^{
        run_block(completion, current ? eligibility : @{}, current ? resultError : [manager identityCancellationError]);
      }];
    };
    [weakSelf.apiClient checkTrialIntroEligibilityParamsForProducts:products completion:^(NSDictionary * _Nullable dict, NSError * _Nullable error) {
      if (error) {
        run_block_on_main(deliver, @{}, error);
        return;
      }
      QNMapperObject *result = [QNMapper mapperObjectFrom:dict];
      if (result.error) {
        run_block_on_main(deliver, @{}, result.error);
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
      
      run_block_on_main(deliver, [resultEligibility copy], nil);
    }];
  }];
}

- (void)offerings:(QONOfferingsCompletionHandler)completion {
  __weak QNProductCenterManager *weakSelf = self;
  @synchronized (self) {
    if ([self deferRequestUntilIdentifyCompletes:^(NSError *error) {
      if (error) {
        completion(nil, error);
      } else {
        [weakSelf offerings:completion];
      }
    }]) {
      return;
    }
    [self.offeringsBlocks addObject:completion];

    NSUInteger generation = self.identityGeneration;
    QONProductsCompletionHandler productsCompletion = ^(NSDictionary<NSString *, QONProduct *> *result, NSError *_Nullable error) {
      QNProductCenterManager *manager = weakSelf;
      @synchronized (manager) {
        if (generation == manager.identityGeneration) {
          [manager executeOfferingsBlocksWithError:error];
        }
      }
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
    completion:(QONLaunchCompletionHandler)completion {
  NSUInteger generation;
  @synchronized (self) {
    generation = self.identityGeneration;
  }
  __weak QNProductCenterManager *weakSelf = self;
  [self launch:requestTrigger identityGeneration:generation completion:^(QONLaunchResult *result, NSError *error, NSUInteger sequence, NSDictionary *data) {
    QNProductCenterManager *manager = weakSelf;
    BOOL finished;
    @synchronized (manager) {
      finished = requestTrigger != QONRequestTriggerIdentify && [manager markOrdinaryLaunchFinished:sequence];
    }
    [manager notifyIfLaunchFinished:finished];
    if (completion) {
      completion(result, error);
    }
  }];
}

- (void)launch:(QONRequestTrigger)requestTrigger
identityGeneration:(NSUInteger)generation
    completion:(QNTrackedLaunchCompletionHandler)completion {
  BOOL identityLaunch = requestTrigger == QONRequestTriggerIdentify;
  BOOL permissionsRefresh = QNLaunchPublishesAccess(requestTrigger);
  BOOL restoreLaunch = requestTrigger == QONRequestTriggerRestore || requestTrigger == QONRequestTriggerSyncHistoricalData;
  NSUInteger sequence;
  @synchronized (self) {
    if (generation != self.identityGeneration) {
      if (completion) {
        dispatch_async(dispatch_get_main_queue(), ^{
          completion([QONLaunchResult new], [self identityCancellationError], 0, nil);
        });
      }
      return;
    }
    sequence = ++self.launchSequence;
    if (!identityLaunch) {
      self.activeOrdinaryLaunchSequence = sequence;
      self.launchingFinished = NO;
    }
  }
  __weak QNProductCenterManager *weakSelf = self;
  NSThread *requestThread = NSThread.currentThread;
  __block BOOL requestReturned = NO;
  [self.apiClient launchRequest:requestTrigger completion:^(NSDictionary *dict, NSError *error) {
    dispatch_block_t deliver = ^{
      QNProductCenterManager *manager = weakSelf;
      BOOL obsolete;
      id responseData = [dict isKindOfClass:NSDictionary.class] ? dict[@"data"] : nil;
      id catalogData = QNLaunchCanSupplyCatalog(requestTrigger) ? responseData : nil;
      @synchronized (manager) {
        NSUInteger publishedSequence = restoreLaunch ? MAX(manager.publishedRestoreSequence, manager.publishedPurchaseSequence) :
          (permissionsRefresh ? [manager latestAccessPublicationSequence] : manager.publishedLaunchSequence);
        BOOL suppliesCatalog = !error && [manager canApplyCatalogData:catalogData sequence:sequence];
        BOOL deferRestore = restoreLaunch && !error && [responseData isKindOfClass:NSDictionary.class] &&
          [manager restoreReadOverlappedPurchaseForUID:responseData[@"uid"] sequence:sequence];
        obsolete = generation != manager.identityGeneration || (sequence < publishedSequence && !suppliesCatalog && !deferRestore);
      }
      if (obsolete) {
        if (completion) {
          completion([QONLaunchResult new], [manager identityCancellationError], sequence, nil);
        }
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
        NSDictionary *launchData = nil;
        if (dict) {
          QNMapperObject *mappedResult = [QNMapper mapperObjectFrom:dict];
          if (!mappedResult.error && [mappedResult.data isKindOfClass:NSDictionary.class]) {
            if (requestTrigger != QONRequestTriggerActualizePermissions ||
                ([mappedResult.data[@"uid"] isEqual:[manager.userInfoService obtainUserID]] &&
                 [manager hasCompletePermissions:mappedResult.data[@"permissions"]] &&
                 [manager hasValidLaunchTimestamp:mappedResult.data[@"timestamp"]])) {
              launchResult = [QNMapper fillLaunchResult:mappedResult.data];
              launchData = mappedResult.data;
            }
          }
        }
        completion(launchResult, error, sequence, launchData);
        return;
      }

      QNMapperObject *result = [QNMapper mapperObjectFrom:dict];
      if (result.error) {
        completion([[QONLaunchResult alloc] init], result.error, sequence, nil);
        return;
      }

      if (permissionsRefresh || restoreLaunch) {
        id uid = [result.data isKindOfClass:NSDictionary.class] ? result.data[@"uid"] : nil;
        NSString *currentUID = [manager.userInfoService obtainUserID];
        id permissions = uid ? result.data[@"permissions"] : nil;
        BOOL allowsCatalogOnly = requestTrigger == QONRequestTriggerInit && !permissions;
        if (![uid isKindOfClass:NSString.class] || [uid length] == 0 ||
            (permissionsRefresh && ![uid isEqualToString:currentUID]) ||
            (!allowsCatalogOnly && ![manager hasCompletePermissions:permissions]) ||
            ![manager hasValidLaunchTimestamp:result.data[@"timestamp"]]) {
          NSError *invalid = [QONErrors errorWithQONErrorCode:QONErrorCodeResponseParsingFailed];
          completion([QONLaunchResult new], invalid, sequence, nil);
          return;
        }
      }

      @synchronized (manager) {
        NSUInteger publishedSequence = restoreLaunch ? MAX(manager.publishedRestoreSequence, manager.publishedPurchaseSequence) :
          (permissionsRefresh ? [manager latestAccessPublicationSequence] : manager.publishedLaunchSequence);
        BOOL suppliesCatalog = [manager canApplyCatalogData:catalogData sequence:sequence];
        BOOL deferRestore = restoreLaunch && [manager restoreReadOverlappedPurchaseForUID:result.data[@"uid"] sequence:sequence];
        obsolete = generation != manager.identityGeneration || (sequence < publishedSequence && !suppliesCatalog && !deferRestore);
        if (!obsolete && !restoreLaunch && sequence >= publishedSequence) {
          [manager publishLaunchMetadata:result.data sequence:sequence];
        }
      }
      if (obsolete) {
        completion([QONLaunchResult new], [manager identityCancellationError], sequence, nil);
        return;
      }

      QONLaunchResult *launchResult = [QNMapper fillLaunchResult:result.data];
      completion(launchResult, nil, sequence, result.data);

      static dispatch_once_t onceToken;
      dispatch_once(&onceToken, ^{
        [weakSelf.apiClient processStoredRequests];
      });
    };
    // Local failures can arrive inline while the caller still owns the manager lock.
    BOOL inlineFailure = error && NSThread.currentThread == requestThread && !requestReturned;
    if (inlineFailure || identityLaunch || requestTrigger == QONRequestTriggerSyncHistoricalData) {
      dispatch_async(dispatch_get_main_queue(), deliver);
    } else {
      deliver();
    }
  }];
  requestReturned = YES;
}

- (BOOL)markOrdinaryLaunchFinished:(NSUInteger)sequence {
  if (!sequence || sequence != self.activeOrdinaryLaunchSequence) {
    return NO;
  }
  self.activeOrdinaryLaunchSequence = 0;
  self.launchingFinished = YES;
  return YES;
}

- (void)notifyIfLaunchFinished:(BOOL)finished {
  if (finished) {
    [[NSNotificationCenter defaultCenter] postNotificationName:kLaunchIsFinishedNotification object:self];
  }
}

- (BOOL)canApplyCatalogData:(id)data sequence:(NSUInteger)sequence {
  if (![data isKindOfClass:NSDictionary.class]) {
    return NO;
  }
  return (sequence >= self.publishedProductsSequence && [data[@"products"] isKindOfClass:NSArray.class]) ||
    (sequence >= self.publishedOfferingsSequence && [data[@"offerings"] isKindOfClass:NSArray.class]);
}

- (void)preserveCatalogInResult:(QONLaunchResult *)result data:(NSDictionary *)data sequence:(NSUInteger)sequence {
  QONLaunchResult *catalog = self.launchResult ?: [self cachedLaunchResult];
  if (sequence >= self.publishedProductsSequence && [data[@"products"] isKindOfClass:NSArray.class]) {
    self.publishedProductsSequence = sequence;
  } else if (catalog) {
    result.products = catalog.products;
  }
  BOOL sameCatalogUser = result.uid.length > 0 && [result.uid isEqualToString:catalog.uid];
  if (!sameCatalogUser) {
    self.publishedOfferingsSequence = 0;
  }
  if (sequence >= self.publishedOfferingsSequence && [data[@"offerings"] isKindOfClass:NSArray.class]) {
    self.publishedOfferingsSequence = sequence;
    self.offeringsCatalogNeedsRefresh = NO;
  } else if (sameCatalogUser) {
    result.offerings = catalog.offerings;
  }
}

- (void)publishProductEntitlementRelation:(NSDictionary *)data sequence:(NSUInteger)sequence {
  NSDictionary *relation = [QNMapper mapProductsEntitlementsRelation:data];
  if (relation && sequence >= self.publishedProductRelationSequence) {
    self.publishedProductRelationSequence = sequence;
    self.productsEntitlementsRelation = relation;
    [self.persistentStorage storeObject:relation forKey:kKeyQUserDefaultsProductsPermissionsRelation];
  }
}

- (void)publishLaunchMetadata:(NSDictionary *)data sequence:(NSUInteger)sequence {
  id uid = data[@"uid"];
  if (![uid isKindOfClass:NSString.class] || [uid length] == 0) {
    return;
  }
  if (sequence >= self.publishedLaunchSequence ||
      ([uid isEqual:[self.userInfoService obtainUserID]] && ![self.user.qonversionId isEqual:uid])) {
    self.user = [QNMapper fillUser:data];
  }
}

- (BOOL)hasValidLaunchTimestamp:(id)timestamp {
  if (![timestamp isKindOfClass:NSNumber.class] || CFGetTypeID((__bridge CFTypeRef)timestamp) == CFBooleanGetTypeID()) {
    return NO;
  }
  long long seconds = [timestamp longLongValue];
  return seconds > 0 && [timestamp isEqualToNumber:@(seconds)];
}

- (BOOL)hasCompletePermissions:(id)permissions {
  if (![permissions isKindOfClass:NSArray.class]) {
    return NO;
  }
  for (id permission in permissions) {
    if (![permission isKindOfClass:NSDictionary.class] ||
        ![permission[@"id"] isKindOfClass:NSString.class] || [permission[@"id"] length] == 0) {
      return NO;
    }
    id active = permission[@"active"];
    // The v1 response uses numeric 0 and 1. NSNumber also represents JSON booleans.
    if (![active isKindOfClass:NSNumber.class] || (![active isEqual:@0] && ![active isEqual:@1])) {
      return NO;
    }
  }
  return YES;
}

- (BOOL)transaction:(SKPaymentTransaction *)transaction matchesPendingScope:(QNStoreKitPurchaseScope *)scope storeID:(NSString *)storeID {
  NSString *transactionID = transaction.transactionIdentifier;
  QNStoreKitPurchaseScope *observedScope = transactionID ? self.transactionPurchaseScopes[transactionID] : nil;
  if (observedScope) {
    return observedScope == scope;
  }
  NSString *token = transaction.payment.applicationUsername;
  NSString *ownerKey = [self paymentOwnerKeyForTransaction:transaction storeID:storeID];
  if (ownerKey || scope.paymentOwnerKeys.count > 0) {
    return ownerKey && [scope.paymentOwnerKeys containsObject:ownerKey];
  }
  return !token.length || [token isEqualToString:scope.paymentToken];
}

- (void)handleFailedTransaction:(SKPaymentTransaction *)transaction forProduct:(SKProduct *)product error:(NSError *)error {
  NSString *storeID = product.productIdentifier;
  BOOL isUserCanceled = error.code == QONErrorCodePurchaseCanceled;
  BOOL isPending = error.code == QONErrorCodePurchasePending;
  QONPurchaseResultCompletionHandler purchasingBlock;
  @synchronized (self) {
    QNStoreKitPurchaseScope *scope = self.pendingPurchaseScopes[storeID];
    BOOL matchesScope = !scope || [self transaction:transaction matchesPendingScope:scope storeID:storeID];
    if (matchesScope) {
      purchasingBlock = self.purchasingBlocks[storeID];
      [self.purchasingBlocks removeObjectForKey:storeID];
      if (!isPending) {
        [self.pendingPurchaseScopes removeObjectForKey:storeID];
      }
    }
    if (!isPending) {
      NSString *ownerKey = [self paymentOwnerKeyForTransaction:transaction storeID:storeID];
      ownerKey = ownerKey ?: (matchesScope ? scope.paymentOwnerKeys.firstObject : nil);
      [self forgetPaymentOwnerForKey:ownerKey];
      if (!ownerKey && matchesScope) {
        [self updatePurchaseOptions:nil purchaseKey:storeID];
      }
    }
  }
  if (purchasingBlock) {
    QONPurchaseResult *purchaseResult;
    if (isUserCanceled) {
      purchaseResult = [QONPurchaseResult userCanceled];
    } else if (isPending) {
      purchaseResult = [QONPurchaseResult pending];
    } else {
      purchaseResult = [QONPurchaseResult errorWithError:error];
    }
    run_block_on_main(purchasingBlock, purchaseResult);
  }
}

- (QONStoreKit2PurchaseSubmission)beginStoreKit2Submission {
  NSString *uid;
  @synchronized (self) {
    uid = [self.userInfoService obtainUserID];
  }
  return ^(NSArray<QONStoreKit2PurchaseModel *> *purchases, QONDefaultCompletionHandler completion) {
    [self handlePurchases:purchases submissionUID:uid completion:completion];
  };
}

- (void)handlePurchases:(NSArray<QONStoreKit2PurchaseModel *> *)purchasesInfo completion:(QONDefaultCompletionHandler)completion {
  [self beginStoreKit2Submission](purchasesInfo, completion);
}

- (void)handlePurchases:(NSArray<QONStoreKit2PurchaseModel *> *)purchasesInfo submissionUID:(NSString *)uid
             completion:(QONDefaultCompletionHandler)completion {
  QNAPIClient *client = self.apiClient;
  if (!client) {
    return;
  }
  NSMutableDictionary<NSString *, NSString *> *owners = [NSMutableDictionary new];
  @synchronized (self) {
    // Receipt retrieval can finish out of order or be interrupted by a restart.
    BOOL provisionalOwnersChanged = NO;
    for (QONStoreKit2PurchaseModel *purchaseModel in purchasesInfo) {
      NSString *transactionID = purchaseModel.transactionId;
      if (transactionID.length == 0) {
        continue;
      }
      NSString *originalID = [purchaseModel.originalTransactionId isEqualToString:transactionID] ? nil : purchaseModel.originalTransactionId;
      NSString *confirmedOwner = [self confirmedPurchaseOwnerForTransactionID:transactionID] ?:
        [self confirmedPurchaseOwnerForTransactionID:originalID];
      if (!confirmedOwner && purchaseModel.appAccountToken) {
        NSString *key = QNStoreKitPaymentOwnerKey(purchaseModel.appAccountToken.UUIDString, purchaseModel.productId);
        id record = key ? self.paymentOwners[key] : nil;
        id paymentOwner = [record isKindOfClass:NSDictionary.class] ? record[@"uid"] : nil;
        if ([paymentOwner isKindOfClass:NSString.class] && [paymentOwner length] > 0) {
          confirmedOwner = paymentOwner;
        }
      }
      NSString *archivedOwner = [client storedPurchaseOwnerForTransactionId:transactionID];
      NSString *originalRetryOwner = originalID.length > 0 ? [client storedPurchaseOwnerForTransactionId:originalID] : nil;
      id storedProvisionalOwner = self.provisionalStoreKit2Owners[transactionID];
      NSString *provisionalOwner = [storedProvisionalOwner isKindOfClass:NSString.class] && [storedProvisionalOwner length] > 0 ?
        storedProvisionalOwner : nil;
      NSString *owner = confirmedOwner ?: archivedOwner ?: originalRetryOwner ?: provisionalOwner ?: uid;
      [self.activeStoreKit2Submissions addObject:transactionID];
      owners[transactionID] = owner;
      if (confirmedOwner) {
        [self rememberPurchaseOwner:confirmedOwner transactionID:transactionID];
      } else if (!provisionalOwner && owner.length > 0) {
        self.provisionalStoreKit2Owners[transactionID] = owner;
        provisionalOwnersChanged = YES;
      }
    }
    if (provisionalOwnersChanged) {
      [self.persistentStorage storeObject:[self.provisionalStoreKit2Owners copy] forKey:kProvisionalStoreKit2Owners];
    }
  }
  [self.storeKitService receipt:^(NSString *receipt) {
    dispatch_group_t submitted = dispatch_group_create();
    __block NSError *firstError;
    for (QONStoreKit2PurchaseModel *purchaseModel in purchasesInfo) {
      NSString *transactionID = purchaseModel.transactionId;
      NSString *owner;
      @synchronized (self) {
        owner = transactionID.length > 0 ? [self confirmedPurchaseOwnerForTransactionID:transactionID] ?: owners[transactionID] ?: uid : uid;
      }
      dispatch_group_enter(submitted);
      [client handlePurchase:purchaseModel receipt:receipt userID:owner
                requestTrigger:QONRequestTriggerHandleStoreKit2Transactions
                    completion:^(NSDictionary *response, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
          if (transactionID.length > 0) {
            @synchronized (self) {
              if (!error) {
                NSError *validationError = nil;
                NSString *confirmedOwner = [client acknowledgedPurchaseOwnerForTransactionID:transactionID] ?:
                  [self settlementDataFromResponse:response userID:owner error:&validationError][@"uid"];
                [self rememberPurchaseOwner:confirmedOwner transactionID:transactionID];
              }
              [self.activeStoreKit2Submissions removeObject:transactionID];
              if (![self.activeStoreKit2Submissions countForObject:transactionID] && self.provisionalStoreKit2Owners[transactionID]) {
                [self.provisionalStoreKit2Owners removeObjectForKey:transactionID];
                [self.persistentStorage storeObject:[self.provisionalStoreKit2Owners copy] forKey:kProvisionalStoreKit2Owners];
              }
            }
          }
          firstError = firstError ?: error;
          dispatch_group_leave(submitted);
        });
      }];
    }
    if (completion) {
      dispatch_group_notify(submitted, dispatch_get_main_queue(), ^{
        completion(firstError == nil, firstError);
      });
    }
  }];
}

// MARK: - QNStoreKitServiceDelegate

- (void)handleRestoredTransactions:(NSArray<SKPaymentTransaction *> *)transactions {
  @synchronized (self) {
    QNStoreKitRestoreContext *context = self.nativeRestoreContext;
    if (!context) {
      context = [QNStoreKitRestoreContext new];
      context.generation = self.identityGeneration;
      context.uid = [self.userInfoService obtainUserID];
    }
    for (SKPaymentTransaction *transaction in transactions) {
      if (![self.restoredTransactionContexts objectForKey:transaction]) {
        [self.restoredTransactionContexts setObject:context forKey:transaction];
      }
    }
    if (self.awaitingRestoreResult && self.historicalRestoreContext == context) {
      NSMutableOrderedSet<SKPaymentTransaction *> *restored = [NSMutableOrderedSet orderedSetWithArray:self.restoredTransactions ?: @[]];
      for (SKPaymentTransaction *transaction in transactions) {
        NSString *transactionID = transaction.transactionIdentifier;
        NSUInteger index = [restored indexOfObjectPassingTest:^BOOL(SKPaymentTransaction *previous, NSUInteger idx, BOOL *stop) {
          return previous == transaction || (transactionID.length > 0 && [transactionID isEqualToString:previous.transactionIdentifier]);
        }];
        if ([self.restoredTransactionContexts objectForKey:transaction] == context && index == NSNotFound) {
          NSString *owner = [self recordedOwnerForRestoredTransaction:transaction];
          if (owner.length > 0 && ![owner isEqualToString:context.uid]) {
            context.includesTransactionsFromAnotherOwner = YES;
          }
          [context.transactionsAwaitingProducts addObject:transaction];
          [restored addObject:transaction];
        }
      }
      self.restoredTransactions = restored.array;
    }
  }
}

- (void)handleTransactionsWithUnavailableProducts:(NSArray<SKPaymentTransaction *> *)transactions {
  NSMutableArray<QONPurchaseResultCompletionHandler> *buyers = [NSMutableArray new];
  @synchronized (self) {
    QNStoreKitRestoreContext *context = self.historicalRestoreContext;
    for (SKPaymentTransaction *transaction in transactions) {
      if ([self.restoredTransactionContexts objectForKey:transaction] == context) {
        [context.transactionsAwaitingProducts removeObject:transaction];
      }
      NSString *storeID = transaction.payment.productIdentifier;
      if (transaction.transactionState != SKPaymentTransactionStatePurchased || storeID.length == 0) {
        continue;
      }
      if (transaction.transactionIdentifier && [self.settlingPurchaseIDs containsObject:transaction.transactionIdentifier]) {
        continue;
      }
      QNStoreKitPurchaseScope *scope = self.pendingPurchaseScopes[storeID];
      QONPurchaseResultCompletionHandler buyer = self.purchasingBlocks[storeID];
      if (buyer && scope && [self transaction:transaction matchesPendingScope:scope storeID:storeID]) {
        // Keep the transaction and its owner available for settlement when StoreKit returns the product.
        [buyers addObject:buyer];
        [self.purchasingBlocks removeObjectForKey:storeID];
      }
    }
    [self startHistoricalRestoreIfReady:context];
  }
  for (QONPurchaseResultCompletionHandler buyer in buyers) {
    dispatch_async(dispatch_get_main_queue(), ^{ buyer([QONPurchaseResult pending]); });
  }
}

- (void)handlePurchasedTransaction:(SKPaymentTransaction *)transaction forProduct:(SKProduct *)product {
  if (transaction.transactionState == SKPaymentTransactionStateRestored) {
    [self syncRestoredTransaction:transaction product:product];
    return;
  }
  NSUInteger generation;
  NSString *uid;
  NSString *transactionID = transaction.transactionIdentifier;
  NSString *storeID = product.productIdentifier;
  QONPurchaseOptions *options;
  QONPurchaseResultCompletionHandler buyer;
  QNStoreKitPurchaseScope *scope;
  BOOL acknowledgedByReplay = NO;
  @synchronized (self) {
    if (transactionID && [self.settlingPurchaseIDs containsObject:transactionID]) {
      return;
    }
    QNStoreKitPurchaseAwaitingAccess *acceptedPurchase = transactionID ? self.purchasesAwaitingAccess[transactionID] : nil;
    if (acceptedPurchase) {
      [self refreshEntitlementsForActiveOwner:acceptedPurchase.scope.uid];
      return;
    }
    NSString *ownerKey = [self paymentOwnerKeyForTransaction:transaction storeID:storeID];
    NSString *transactionKey = transactionID.length > 0 ? [@"transaction:" stringByAppendingString:transactionID] : nil;
    QNStoreKitPurchaseScope *pendingScope = self.pendingPurchaseScopes[storeID];
    BOOL matchesPendingPayment = pendingScope && [self transaction:transaction matchesPendingScope:pendingScope storeID:storeID];
    QNStoreKitPurchaseScope *transactionScope = transactionID ? self.transactionPurchaseScopes[transactionID] : nil;
    NSString *savedOwner = [self recordedOwnerForPurchasedTransaction:transaction storeID:storeID];
    id ownerRecord = ownerKey ? self.paymentOwners[ownerKey] : nil;
    NSDictionary *paymentOwner = [ownerRecord isKindOfClass:NSDictionary.class] ? ownerRecord : nil;
    if (!transactionScope && !savedOwner && !matchesPendingPayment && [self hasPersistedPaymentOwnerForStoreID:storeID]) {
      if (transactionID.length > 0 && pendingScope) {
        self.uncorrelatedPurchaseScopes[transactionID] = pendingScope;
      }
      QONVERSION_LOG(@"StoreKit purchase is waiting for its persisted payment owner to be resolved.");
      return;
    }
    if (!transactionScope && savedOwner &&
        (!matchesPendingPayment || ![savedOwner isEqual:pendingScope.uid])) {
      transactionScope = [self currentPurchaseScope];
      transactionScope.uid = savedOwner;
    }
    scope = transactionScope ?: (matchesPendingPayment ? pendingScope : nil) ?: [self currentPurchaseScope];
    if (transactionID) {
      [self.uncorrelatedPurchaseScopes removeObjectForKey:transactionID];
      self.transactionPurchaseScopes[transactionID] = scope;
      [self.settlingPurchaseIDs addObject:transactionID];
      [self rememberPurchaseOwner:scope.uid transactionID:transactionID];
      NSString *acknowledgedOwner = self.acknowledgedStoredPurchaseOwners[transactionID] ?:
        [self.apiClient acknowledgedPurchaseOwnerForTransactionID:transactionID];
      acknowledgedByReplay = [scope.uid isEqualToString:acknowledgedOwner];
      if (acknowledgedByReplay) {
        [self.acknowledgedStoredPurchaseOwners removeObjectForKey:transactionID];
      }
    }
    generation = scope.generation;
    uid = scope.uid;
    buyer = scope == pendingScope || !pendingScope ? self.purchasingBlocks[storeID] : nil;
    NSDictionary<NSString *, QONPurchaseOptions *> *savedOptions = [self actualPurchaseOptions];
    NSString *savedOptionsKey = [paymentOwner[@"keys"] firstObject];
    options = scope.options ?: (transactionKey ? savedOptions[transactionKey] : nil) ?:
      (savedOptionsKey ? savedOptions[savedOptionsKey] : nil) ?: (!pendingScope ? savedOptions[storeID] : nil);
    if (transactionKey) {
      if (options && !savedOptions[transactionKey]) {
        [self updatePurchaseOptions:options purchaseKey:transactionKey];
      }
      NSString *completedKey = ownerKey ?: (scope == pendingScope ? scope.paymentOwnerKeys.firstObject : nil);
      [self forgetPaymentOwnerForKey:completedKey];
    }
  }
  __weak QNProductCenterManager *weakSelf = self;
  QNStoreKitServiceReceiptFetchWithReceiptCompletionHandler sendPurchase = ^(NSString *receipt) {
    dispatch_async(dispatch_get_main_queue(), ^{
      QNProductCenterManager *manager = weakSelf;
      NSUInteger sequence;
      @synchronized (manager) {
        sequence = ++manager.launchSequence;
      }
      if (acknowledgedByReplay) {
        // The archived request can predate current access. Verify fresh permissions before finishing.
        NSDictionary *acknowledged = @{@"success": @YES, @"data": @{@"uid": uid}};
        [manager completePurchasedTransaction:transaction product:product buyer:buyer response:acknowledged
                                        error:nil request:nil scope:scope generation:generation sequence:sequence];
        return;
      }
      __block NSURLRequest *request = [manager.apiClient purchaseRequestWith:product
                                                               transaction:transaction
                                                                   receipt:receipt
                                                           purchaseOptions:options
                                                                    userID:uid
                                                            requestTrigger:QONRequestTriggerPurchase
                                                                completion:^(NSDictionary *response, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
          [weakSelf completePurchasedTransaction:transaction product:product buyer:buyer response:response
                                           error:error request:request scope:scope generation:generation sequence:sequence];
        });
      }];
    });
  };
  if (acknowledgedByReplay) {
    sendPurchase(@"");
  } else {
    [self.storeKitService receipt:sendPurchase];
  }
}

- (void)handleStoredPurchaseAcknowledgment:(NSString *)transactionID owner:(NSString *)owner {
  SKPaymentTransaction *transaction = [self.storeKitService unfinishedTransactionWithID:transactionID];
  if (!transaction) {
    return;
  }
  @synchronized (self) {
    NSString *recordedOwner = [self recordedPurchaseOwnerForTransactionID:transactionID];
    if (recordedOwner && ![owner isEqualToString:recordedOwner]) {
      return;
    }
    [self rememberPurchaseOwner:owner transactionID:transactionID];
    self.acknowledgedStoredPurchaseOwners[transactionID] = owner;
  }
  SKProduct *product = [self.storeKitService productAt:transaction.payment.productIdentifier];
  if (product) {
    [self handlePurchasedTransaction:transaction forProduct:product];
  } else {
    [self.storeKitService resumeUnfinishedTransaction:transaction];
  }
}

- (NSDictionary *)settlementDataFromResponse:(NSDictionary *)response userID:(NSString *)uid error:(NSError **)error {
  if (*error) {
    return nil;
  }
  id data = [response isKindOfClass:NSDictionary.class] ? response[@"data"] : nil;
  if (![data isKindOfClass:NSDictionary.class] || ![response[@"success"] isEqual:@YES] || ![uid isEqual:data[@"uid"]]) {
    *error = [QONErrors errorWithQONErrorCode:QONErrorCodeResponseParsingFailed];
    return nil;
  }
  return data;
}

- (void)updateSettlementRetryForTransactionID:(NSString *)transactionID request:(NSURLRequest *)request error:(NSError *)error {
  if (transactionID.length == 0 || !request) {
    return;
  }
  if ([QNUtils shouldPurchaseRequestBeRetried:error] || [error.userInfo[kPurchaseRetryRetainedErrorKey] boolValue]) {
    [self.apiClient keepPurchaseRequestIfNotStored:request transactionID:transactionID];
  } else {
    [self.apiClient removeStoredPurchaseRequest:request transactionId:transactionID];
  }
}

- (void)completePurchasedTransaction:(SKPaymentTransaction *)transaction product:(SKProduct *)product
                               buyer:(QONPurchaseResultCompletionHandler)buyer response:(NSDictionary *)response
                               error:(NSError *)error request:(NSURLRequest *)request
                               scope:(QNStoreKitPurchaseScope *)scope generation:(NSUInteger)generation sequence:(NSUInteger)sequence {
  NSString *uid = scope.uid;
  NSError *purchaseError = error;
  NSDictionary *data = [self settlementDataFromResponse:response userID:uid error:&purchaseError];
  BOOL verifiedAccess = !purchaseError && [self hasValidLaunchTimestamp:data[@"timestamp"]] &&
    [self hasCompletePermissions:data[@"permissions"]];
  QONLaunchResult *launchResult = verifiedAccess ? [QNMapper fillLaunchResult:data] : nil;

  NSString *transactionID = transaction.transactionIdentifier;
  [self updateSettlementRetryForTransactionID:transactionID request:request error:purchaseError];

  BOOL finishesInSDK = self.launchMode == QONLaunchModeSubscriptionManagement;
  BOOL finishAfterVerification = !purchaseError && !verifiedAccess && finishesInSDK;
  BOOL finishWithPurchaseReply = !purchaseError && verifiedAccess && finishesInSDK;

  QONPurchaseResult *purchaseResult;
  BOOL ownsBuyer;
  NSUInteger buyerGeneration;
  BOOL refreshAccess = NO;
  @synchronized (self) {
    NSString *storeID = product.productIdentifier;
    QNStoreKitPurchaseScope *pendingScope = self.pendingPurchaseScopes[storeID];
    if (!buyer && pendingScope == scope) {
      buyer = self.purchasingBlocks[storeID];
    }
    ownsBuyer = buyer && self.purchasingBlocks[storeID] == buyer && (!pendingScope || pendingScope == scope);
    buyerGeneration = scope.generation;
    if (ownsBuyer) {
      [self.purchasingBlocks removeObjectForKey:storeID];
    }
    BOOL ownerIsActive = [uid isEqualToString:[self.userInfoService obtainUserID]];
    BOOL current = generation == self.identityGeneration && ownerIsActive;
    BOOL overlappedPurchase = current && verifiedAccess && sequence > self.publishedAccessSequence &&
      sequence <= self.purchaseAccessReadBoundary;
    if (overlappedPurchase && finishesInSDK) {
      finishAfterVerification = YES;
      finishWithPurchaseReply = NO;
    }
    if (!current) {
      BOOL joinedAfterIdentityChange = ownsBuyer && ownerIsActive && buyerGeneration == self.identityGeneration;
      if (joinedAfterIdentityChange && !purchaseError) {
        // The existing reply acknowledges the payment. This checkout needs access for its current identity.
        finishAfterVerification = finishesInSDK;
        finishWithPurchaseReply = NO;
        refreshAccess = YES;
      } else {
        purchaseResult = [QONPurchaseResult errorWithError:joinedAfterIdentityChange ? purchaseError : [self identityCancellationError]];
      }
    } else if (purchaseError) {
      if (sequence >= self.publishedAccessSequence && [self shouldCalculateEntitlementsForError:purchaseError] &&
          [self canCalculateEntitlementsForTransactions:@[transaction] products:@[product]]) {
        NSDictionary *entitlements = [self calculateEntitlementsForTransactions:@[transaction] products:@[product]];
        purchaseResult = buyer ? [QONPurchaseResult successFromFallbackWithEntitlements:entitlements transaction:transaction] :
          [QONPurchaseResult successWithEntitlements:entitlements transaction:transaction];
      } else {
        purchaseResult = [QONPurchaseResult errorWithError:purchaseError];
      }
    } else if (!verifiedAccess) {
      // The purchase was accepted. Refresh its access separately.
      self.publishedPurchaseSequence = MAX(self.publishedPurchaseSequence, sequence);
      self.purchaseAccessReadBoundary = self.launchSequence;
      [self markSettlementAccessRefreshNeeded];
      refreshAccess = YES;
    } else {
      self.publishedPurchaseSequence = MAX(self.publishedPurchaseSequence, sequence);
      NSDictionary<NSString *, QONEntitlement *> *entitlements = launchResult.entitlements;
      if (!overlappedPurchase && sequence >= [self latestAccessPublicationSequence]) {
        [self preserveCatalogInResult:launchResult data:data sequence:sequence];
        self.publishedLaunchSequence = MAX(self.publishedLaunchSequence, sequence);
        self.publishedAccessSequence = sequence;
        self.purchaseAccessReadBoundary = self.launchSequence;
        self.user = [QNMapper fillUser:data];
        self.launchResult = launchResult;
        if (sequence >= self.publishedLaunchOutcomeSequence) {
          self.publishedLaunchOutcomeSequence = sequence;
          self.launchError = nil;
        }
        [self storeLaunchResultIfNeeded:launchResult];
        [self finishPurchasesAwaitingAccessAfterSequence:sequence owner:uid];
        if (sequence > self.entitlementRefreshAfterSequence && !self.identityInProgress && !self.pendingIdentityUserID) {
          self.needsEntitlementRefresh = NO;
          self.settlementAccessRefreshPending = NO;
        }
      } else {
        entitlements = [self getActualEntitlementsForDefaultState:NO] ?: @{};
        refreshAccess = overlappedPurchase || self.hasLocallyCalculatedEntitlements ||
          !QNEntitlementAccessAgrees(entitlements, launchResult.entitlements);
        if (refreshAccess) {
          finishAfterVerification = finishesInSDK;
          finishWithPurchaseReply = NO;
          self.purchaseAccessReadBoundary = self.launchSequence;
          [self markSettlementAccessRefreshNeeded];
        }
      }
      purchaseResult = [QONPurchaseResult successWithEntitlements:entitlements transaction:transaction];
    }
    if (transactionID.length > 0 && self.transactionPurchaseScopes[transactionID] != scope) {
      finishAfterVerification = NO;
      finishWithPurchaseReply = NO;
    }
    if (pendingScope == scope && !finishAfterVerification) {
      [self.pendingPurchaseScopes removeObjectForKey:storeID];
    }
    if (transactionID && !finishWithPurchaseReply && !finishAfterVerification) {
      [self.settlingPurchaseIDs removeObject:transactionID];
    }
  }

  if (finishWithPurchaseReply) {
    [self.storeKitService finishTransaction:transaction];
  }

  dispatch_block_t deliver = nil;
  @synchronized (self) {
    BOOL ownerIsActive = [uid isEqualToString:[self.userInfoService obtainUserID]];
    BOOL current = generation == self.identityGeneration && ownerIsActive;
    BOOL currentBuyer = ownsBuyer && buyerGeneration == self.identityGeneration && ownerIsActive;
    BOOL awaitsAccess = (current || currentBuyer) && !purchaseError && refreshAccess;
    BOOL waitsToFinish = finishAfterVerification && ownerIsActive;
    if (ownerIsActive && !current && !purchaseError) {
      self.purchaseAccessReadBoundary = self.launchSequence;
    }
    if (waitsToFinish || (awaitsAccess && (ownsBuyer || (!buyer && self.deferredPurchasesListener)))) {
      [self waitForVerifiedAccessAfterSequence:self.launchSequence transaction:transaction scope:scope
                                    generation:self.identityGeneration storeID:product.productIdentifier
                             finishTransaction:finishAfterVerification buyer:currentBuyer ? buyer : nil];
    } else if (finishAfterVerification && transactionID) {
      [self retainAcceptedPurchaseAwaitingAccess:transaction scope:scope storeID:product.productIdentifier
                                       sequence:self.launchSequence notifyDeferred:buyer == nil];
      [self.settlingPurchaseIDs removeObject:transactionID];
    }
    if (ownerIsActive && (refreshAccess || (!current && !purchaseError))) {
      [self refreshEntitlementsForActiveOwner:uid];
      ownerIsActive = [uid isEqualToString:[self.userInfoService obtainUserID]];
      current = generation == self.identityGeneration && ownerIsActive;
      currentBuyer = ownsBuyer && buyerGeneration == self.identityGeneration && ownerIsActive;
    }
    if (awaitsAccess) {
      return;
    }
    if (ownsBuyer) {
      deliver = ^{ buyer(currentBuyer ? purchaseResult : [QONPurchaseResult errorWithError:[self identityCancellationError]]); };
    } else if (!buyer && current && !purchaseResult.error) {
      deliver = ^{ [self.deferredPurchasesListener deferredPurchaseCompleted:purchaseResult]; };
    }
    if (deliver) {
      [self beginIdentityBoundDelivery];
    }
  }
  if (deliver) {
    [self completeIdentityBoundDelivery:deliver];
  }
}

- (void)waitForVerifiedAccessAfterSequence:(NSUInteger)sequence transaction:(SKPaymentTransaction *)transaction
                                    scope:(QNStoreKitPurchaseScope *)scope generation:(NSUInteger)generation storeID:(NSString *)storeID
                        finishTransaction:(BOOL)finishTransaction buyer:(QONPurchaseResultCompletionHandler)buyer {
  __weak QNProductCenterManager *weakSelf = self;
  QONEntitlementsCompletionHandler completion = ^(NSDictionary *entitlements, NSError *error) {
    QNProductCenterManager *manager = weakSelf;
    QONPurchaseResult *result;
    BOOL finishVerifiedTransaction = NO;
    @synchronized (manager) {
      BOOL current = generation == manager.identityGeneration && [scope.uid isEqual:[manager.userInfoService obtainUserID]];
      if (!current) {
        result = [QONPurchaseResult errorWithError:[manager identityCancellationError]];
      } else if (manager.publishedAccessSequence > sequence && !manager.hasLocallyCalculatedEntitlements) {
        NSDictionary *verified = [manager getActualEntitlementsForDefaultState:NO] ?: @{};
        result = [QONPurchaseResult successWithEntitlements:verified transaction:transaction];
      } else {
        result = [QONPurchaseResult errorWithError:error ?: [QONErrors errorWithQONErrorCode:QONErrorCodeResponseParsingFailed]];
      }
      NSString *transactionID = transaction.transactionIdentifier;
      BOOL stillQueued = transactionID.length == 0 || manager.transactionPurchaseScopes[transactionID] == scope;
      if (finishTransaction && stillQueued) {
        if (result.isSuccessful) {
          finishVerifiedTransaction = YES;
          if (manager.pendingPurchaseScopes[storeID] == scope) {
            [manager.pendingPurchaseScopes removeObjectForKey:storeID];
          }
        } else {
          [manager retainAcceptedPurchaseAwaitingAccess:transaction scope:scope storeID:storeID
                                              sequence:sequence notifyDeferred:buyer == nil];
          if (transactionID.length > 0) {
            [manager.settlingPurchaseIDs removeObject:transactionID];
          }
        }
      }
    }
    if (finishVerifiedTransaction) {
      [manager.storeKitService finishTransaction:transaction];
    }
    if (buyer) {
      buyer(result);
    } else if (result.isSuccessful) {
      [manager.deferredPurchasesListener deferredPurchaseCompleted:result];
    }
  };
  [self.entitlementsBlocks addObject:[completion copy]];
}

- (void)retainAcceptedPurchaseAwaitingAccess:(SKPaymentTransaction *)transaction scope:(QNStoreKitPurchaseScope *)scope
                                     storeID:(NSString *)storeID sequence:(NSUInteger)sequence notifyDeferred:(BOOL)notifyDeferred {
  NSString *transactionID = transaction.transactionIdentifier;
  if (!transactionID.length || self.transactionPurchaseScopes[transactionID] != scope) {
    return;
  }
  QNStoreKitPurchaseAwaitingAccess *purchase = [QNStoreKitPurchaseAwaitingAccess new];
  purchase.transaction = transaction;
  purchase.scope = scope;
  purchase.storeID = storeID;
  purchase.sequence = sequence;
  purchase.notifyDeferred = notifyDeferred;
  self.purchasesAwaitingAccess[transactionID] = purchase;
  [self retryAccessForRetainedPurchase:purchase transactionID:transactionID afterDelay:5];
}

- (void)resumeRetainedPurchaseAccessRetries {
  NSString *uid = [self.userInfoService obtainUserID];
  for (NSString *transactionID in self.purchasesAwaitingAccess) {
    QNStoreKitPurchaseAwaitingAccess *purchase = self.purchasesAwaitingAccess[transactionID];
    if ([purchase.scope.uid isEqualToString:uid]) {
      [self retryAccessForRetainedPurchase:purchase transactionID:transactionID afterDelay:5];
    }
  }
}

- (void)retryAccessForRetainedPurchase:(QNStoreKitPurchaseAwaitingAccess *)purchase transactionID:(NSString *)transactionID
                          afterDelay:(NSTimeInterval)delay {
  if (purchase.retryScheduled) {
    return;
  }
  purchase.retryScheduled = YES;
  __weak QNProductCenterManager *weakSelf = self;
  [self scheduleSettlementAccessRetry:^{
    QNProductCenterManager *manager = weakSelf;
    @synchronized (manager) {
      purchase.retryScheduled = NO;
      if (manager.purchasesAwaitingAccess[transactionID] != purchase ||
          ![purchase.scope.uid isEqualToString:[manager.userInfoService obtainUserID]]) {
        return;
      }
      if (![manager isUserStable] || manager.settlementAccessRetryInProgress) {
        [manager retryAccessForRetainedPurchase:purchase transactionID:transactionID afterDelay:delay];
        return;
      }
      manager.settlementAccessRetryInProgress = YES;
      [manager markSettlementAccessRefreshNeeded];
      manager.settlementAccessRefreshPending = NO;
      [manager actualizeEntitlements:^(NSDictionary *entitlements, NSError *error) {
        QNProductCenterManager *currentManager = weakSelf;
        @synchronized (currentManager) {
          currentManager.settlementAccessRetryInProgress = NO;
          if (currentManager.purchasesAwaitingAccess[transactionID] == purchase && ![QNUtils isAuthorizationError:error]) {
            [currentManager retryAccessForRetainedPurchase:purchase transactionID:transactionID afterDelay:MIN(delay * 2, 60)];
          }
        }
      }];
    }
  } afterDelay:delay];
}

- (void)scheduleSettlementAccessRetry:(dispatch_block_t)retry afterDelay:(NSTimeInterval)delay {
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), retry);
}

- (void)finishPurchasesAwaitingAccessAfterSequence:(NSUInteger)sequence owner:(NSString *)uid {
  for (NSString *transactionID in self.purchasesAwaitingAccess.allKeys) {
    QNStoreKitPurchaseAwaitingAccess *purchase = self.purchasesAwaitingAccess[transactionID];
    if (sequence <= purchase.sequence || ![uid isEqualToString:purchase.scope.uid]) {
      continue;
    }
    [self.purchasesAwaitingAccess removeObjectForKey:transactionID];
    [self.settlingPurchaseIDs addObject:transactionID];
    if (self.pendingPurchaseScopes[purchase.storeID] == purchase.scope) {
      [self.pendingPurchaseScopes removeObjectForKey:purchase.storeID];
    }
    NSUInteger generation = self.identityGeneration;
    NSDictionary *entitlements = purchase.notifyDeferred ? [self getActualEntitlementsForDefaultState:NO] ?: @{} : nil;
    dispatch_async(dispatch_get_main_queue(), ^{
      BOOL stillQueued;
      @synchronized (self) {
        stillQueued = self.transactionPurchaseScopes[transactionID] == purchase.scope;
      }
      if (stillQueued) {
        [self.storeKitService finishTransaction:purchase.transaction];
      }
      BOOL notifyDeferred;
      @synchronized (self) {
        notifyDeferred = stillQueued && purchase.notifyDeferred && generation == self.identityGeneration &&
          [uid isEqualToString:[self.userInfoService obtainUserID]];
        if (notifyDeferred) {
          [self beginIdentityBoundDelivery];
        }
      }
      if (notifyDeferred) {
        [self completeIdentityBoundDelivery:^{
          QONPurchaseResult *result = [QONPurchaseResult successWithEntitlements:entitlements transaction:purchase.transaction];
          [self.deferredPurchasesListener deferredPurchaseCompleted:result];
        }];
      }
    });
  }
}

- (void)handleRemovedTransactions:(NSArray<SKPaymentTransaction *> *)transactions {
  NSMutableArray<dispatch_block_t> *notifications = [NSMutableArray new];
  @synchronized (self) {
    for (SKPaymentTransaction *transaction in transactions) {
      NSString *transactionID = transaction.transactionIdentifier;
      BOOL settling = transactionID.length > 0 && [self.settlingPurchaseIDs containsObject:transactionID];
      BOOL uncorrelated = transactionID.length > 0 && self.uncorrelatedPurchaseScopes[transactionID] != nil;
      QONPurchaseResultCompletionHandler buyer = [self clearRemovedPurchase:transaction];
      if (buyer) {
        SKPaymentTransactionState state = transaction.transactionState;
        NSError *error = [self identityCancellationError];
        if (state == SKPaymentTransactionStateFailed) {
          error = [QONErrors errorFromTransactionError:transaction.error];
        } else if (state == SKPaymentTransactionStatePurchased && !settling && !uncorrelated) {
          error = [QONErrors errorWithQONErrorCode:QONErrorCodeProductNotFound];
        }
        QONPurchaseResult *result = error.code == QONErrorCodePurchaseCanceled ?
          [QONPurchaseResult userCanceled] : [QONPurchaseResult errorWithError:error];
        [notifications addObject:^{ run_block_on_main(buyer, result); }];
      }
      if (transaction.transactionIdentifier.length > 0) {
        [self clearTemporaryPurchaseDataForTransactionID:transaction.transactionIdentifier];
      }
    }
  }
  for (dispatch_block_t notification in notifications) {
    notification();
  }
}

- (QONPurchaseResultCompletionHandler)clearRemovedPurchase:(SKPaymentTransaction *)transaction {
  NSString *storeID = transaction.payment.productIdentifier;
  NSString *transactionID = transaction.transactionIdentifier;
  SKPaymentTransactionState state = transaction.transactionState;
  if (state == SKPaymentTransactionStateRestored) {
    [self retirePaymentAliasesForRemovedRestore:transaction];
    return nil;
  }
  BOOL ownsPendingPayment = state == SKPaymentTransactionStatePurchasing || state == SKPaymentTransactionStateDeferred ||
    state == SKPaymentTransactionStatePurchased || state == SKPaymentTransactionStateFailed;
  if (!ownsPendingPayment || storeID.length == 0) {
    return nil;
  }
  QNStoreKitPurchaseScope *scope = self.pendingPurchaseScopes[storeID];
  NSString *ownerKey = [self paymentOwnerKeyForTransaction:transaction storeID:storeID];
  QONPurchaseResultCompletionHandler buyer;
  NSString *owner;
  BOOL matchesScope = scope && [self transaction:transaction matchesPendingScope:scope storeID:storeID];
  BOOL clearsUncorrelatedScope = scope && transactionID.length > 0 && self.uncorrelatedPurchaseScopes[transactionID] == scope &&
    ![self.storeKitService unfinishedPaymentForProduct:storeID];
  if (matchesScope || clearsUncorrelatedScope) {
    buyer = self.purchasingBlocks[storeID];
    if (matchesScope) {
      owner = scope.uid;
    }
    ownerKey = ownerKey ?: scope.paymentOwnerKeys.firstObject;
    [self.purchasingBlocks removeObjectForKey:storeID];
    [self.pendingPurchaseScopes removeObjectForKey:storeID];
  }
  if (ownerKey) {
    id record = self.paymentOwners[ownerKey];
    id savedOwner = [record isKindOfClass:NSDictionary.class] ? record[@"uid"] : nil;
    if ([savedOwner isKindOfClass:NSString.class]) {
      owner = savedOwner;
    }
  }
  if (state != SKPaymentTransactionStateFailed && !clearsUncorrelatedScope &&
      ![self recordedPurchaseOwnerForTransactionID:transactionID]) {
    [self rememberPurchaseOwner:owner transactionID:transactionID];
  }
  [self forgetPaymentOwnerForKey:ownerKey];
  return buyer;
}

- (void)retirePaymentAliasesForRemovedRestore:(SKPaymentTransaction *)transaction {
  NSString *owner = [self recordedOwnerForRestoredTransaction:transaction];
  if (!owner) {
    return;
  }
  [self rememberPurchaseOwner:owner transactionID:transaction.transactionIdentifier];

  SKPaymentTransaction *original = transaction.originalTransaction;
  NSString *originalID = original.transactionIdentifier;
  BOOL originalIsOpen = originalID.length > 0 && ![originalID isEqualToString:transaction.transactionIdentifier] &&
    [self.storeKitService unfinishedTransactionWithID:originalID] != nil;
  NSString *originalKey = [self paymentOwnerKeyForTransaction:original storeID:original.payment.productIdentifier];
  NSDictionary *openOriginalOwner = originalIsOpen && originalKey ? self.paymentOwners[originalKey] : nil;
  NSArray<SKPaymentTransaction *> *candidates = original ? @[transaction, original] : @[transaction];

  for (SKPaymentTransaction *candidate in candidates) {
    NSString *storeID = candidate.payment.productIdentifier;
    NSString *ownerKey = [self paymentOwnerKeyForTransaction:candidate storeID:storeID];
    NSDictionary *paymentOwner = ownerKey ? self.paymentOwners[ownerKey] : nil;
    if (![paymentOwner isKindOfClass:NSDictionary.class] || ![owner isEqual:paymentOwner[@"uid"]]) {
      continue;
    }
    if (originalID.length > 0 && ![self recordedPurchaseOwnerForTransactionID:originalID]) {
      [self rememberPurchaseOwner:owner transactionID:originalID];
    }
    QNStoreKitPurchaseScope *pendingScope = self.pendingPurchaseScopes[storeID];
    if (![paymentOwner isEqual:openOriginalOwner] && ![pendingScope.paymentOwnerKeys containsObject:ownerKey]) {
      [self forgetPaymentOwnerForKey:ownerKey];
    }
  }
}

- (void)clearTemporaryPurchaseDataForTransactionID:(NSString *)transactionID {
  QNStoreKitPurchaseAwaitingAccess *purchase = self.purchasesAwaitingAccess[transactionID];
  if (purchase && self.pendingPurchaseScopes[purchase.storeID] == purchase.scope) {
    [self.pendingPurchaseScopes removeObjectForKey:purchase.storeID];
  }
  [self.purchasesAwaitingAccess removeObjectForKey:transactionID];
  [self.acknowledgedStoredPurchaseOwners removeObjectForKey:transactionID];
  [self.transactionPurchaseScopes removeObjectForKey:transactionID];
  [self.uncorrelatedPurchaseScopes removeObjectForKey:transactionID];
  [self.settlingPurchaseIDs removeObject:transactionID];
  [self.apiClient removeAcknowledgedPurchaseOwnerForTransactionID:transactionID];
  [self updatePurchaseOptions:nil purchaseKey:[@"transaction:" stringByAppendingString:transactionID]];
  // StoreKit can restore a finished purchase later using its original transaction ID.
}

- (BOOL)shouldCalculateEntitlementsForError:(NSError *)error {
  return (error.code >= kInternalServerErrorFirstCode && error.code <= kInternalServerErrorLastCode) || [QNUtils isConnectionError:error];
}

- (NSString *)recordedPurchaseOwnerForTransactionID:(NSString *)transactionID {
  if (transactionID.length == 0) {
    return nil;
  }
  id owner = self.transactionOwnerUIDs[transactionID];
  if ([owner isKindOfClass:NSString.class] && [owner length] > 0) {
    return owner;
  }
  return [self.apiClient storedPurchaseOwnerForTransactionId:transactionID] ?:
    [self.apiClient acknowledgedPurchaseOwnerForTransactionID:transactionID];
}

- (NSString *)confirmedPurchaseOwnerForTransactionID:(NSString *)transactionID {
  if (transactionID.length == 0) {
    return nil;
  }
  id owner = self.transactionOwnerUIDs[transactionID];
  return [owner isKindOfClass:NSString.class] && [owner length] > 0 ? owner :
    [self.apiClient acknowledgedPurchaseOwnerForTransactionID:transactionID];
}

- (NSString *)recordedOwnerForPurchasedTransaction:(SKPaymentTransaction *)transaction storeID:(NSString *)storeID {
  NSString *transactionID = transaction.transactionIdentifier;
  id recordedOwner = transactionID.length > 0 ? self.transactionOwnerUIDs[transactionID] : nil;
  if ([recordedOwner isKindOfClass:NSString.class] && [recordedOwner length] > 0) {
    return recordedOwner;
  }
  SKPaymentTransaction *original = transaction.originalTransaction;
  return [self recordedPaymentOwnerForTransaction:transaction storeID:storeID] ?:
    [self recordedPurchaseOwnerForTransactionID:transactionID] ?:
    [self recordedPurchaseOwnerForTransactionID:original.transactionIdentifier] ?:
    [self recordedPaymentOwnerForTransaction:original storeID:original.payment.productIdentifier ?: storeID];
}

- (NSString *)recordedOwnerForRestoredTransaction:(SKPaymentTransaction *)transaction {
  NSString *transactionID = transaction.transactionIdentifier;
  NSString *owner = [self recordedPurchaseOwnerForTransactionID:transactionID];
  if (owner) {
    return owner;
  }
  SKPaymentTransaction *original = transaction.originalTransaction;
  NSString *originalID = original.transactionIdentifier;
  if (![originalID isEqualToString:transactionID]) {
    owner = [self recordedPurchaseOwnerForTransactionID:originalID];
  }
  return owner ?: [self recordedPaymentOwnerForTransaction:transaction storeID:transaction.payment.productIdentifier] ?:
    [self recordedPaymentOwnerForTransaction:original storeID:original.payment.productIdentifier];
}

- (NSString *)recordedPaymentOwnerForTransaction:(SKPaymentTransaction *)transaction storeID:(NSString *)storeID {
  NSString *key = [self paymentOwnerKeyForTransaction:transaction storeID:storeID];
  id record = key ? self.paymentOwners[key] : nil;
  id uid = [record isKindOfClass:NSDictionary.class] ? record[@"uid"] : nil;
  return [uid isKindOfClass:NSString.class] && [uid length] > 0 ? uid : nil;
}

- (void)syncRestoredTransaction:(SKPaymentTransaction *)transaction product:(SKProduct *)product {
  QNStoreKitRestoreContext *context;
  BOOL tracksNativeRestore;
  BOOL acknowledgedByReplay = NO;
  NSString *uid;
  QNStoreKitPurchaseScope *scope;
  NSString *transactionID = transaction.transactionIdentifier;
  @synchronized (self) {
    context = [self.restoredTransactionContexts objectForKey:transaction] ?: self.nativeRestoreContext;
    if (!context) {
      context = [QNStoreKitRestoreContext new];
      context.generation = self.identityGeneration;
      context.uid = [self.userInfoService obtainUserID];
    }
    uid = [self recordedOwnerForRestoredTransaction:transaction] ?: context.uid;
    scope = [self currentPurchaseScope];
    scope.uid = uid;
    if (![uid isEqualToString:context.uid]) {
      context.includesTransactionsFromAnotherOwner = YES;
    }
    tracksNativeRestore = context == self.historicalRestoreContext && !context.historicalSyncStarted;
    if (tracksNativeRestore) {
      [context.transactionsAwaitingProducts removeObject:transaction];
    }
    if (transactionID.length > 0) {
      QNStoreKitPurchaseAwaitingAccess *acceptedPurchase = self.purchasesAwaitingAccess[transactionID];
      if (acceptedPurchase) {
        [self trackAcceptedRestoredTransactionForOwner:acceptedPurchase.scope.uid context:context];
        if (tracksNativeRestore) {
          [self startHistoricalRestoreIfReady:context];
        }
        return;
      }
      if ([self.settlingPurchaseIDs containsObject:transactionID]) {
        if (tracksNativeRestore) {
          [self startHistoricalRestoreIfReady:context];
        }
        return;
      }
      [self.settlingPurchaseIDs addObject:transactionID];
      self.transactionPurchaseScopes[transactionID] = scope;
      [self rememberPurchaseOwner:uid transactionID:transactionID];
      NSString *acknowledgedOwner = self.acknowledgedStoredPurchaseOwners[transactionID] ?:
        [self.apiClient acknowledgedPurchaseOwnerForTransactionID:transactionID];
      acknowledgedByReplay = [uid isEqualToString:acknowledgedOwner];
      if (acknowledgedByReplay) {
        [self.acknowledgedStoredPurchaseOwners removeObjectForKey:transactionID];
      }
    }
    if (tracksNativeRestore) {
      context.pendingTransactionRequests++;
    }
  }
  __weak QNProductCenterManager *weakSelf = self;
  if (acknowledgedByReplay) {
    dispatch_async(dispatch_get_main_queue(), ^{
      NSDictionary *acknowledged = @{@"success": @YES, @"data": @{@"uid": uid}};
      [weakSelf finishRestoredTransaction:transaction storeID:product.productIdentifier response:acknowledged error:nil
                                   request:nil scope:scope restoreContext:context tracksNativeRestore:tracksNativeRestore];
    });
    return;
  }
  [self.storeKitService receipt:^(NSString *receipt) {
    dispatch_async(dispatch_get_main_queue(), ^{
      QNProductCenterManager *manager = weakSelf;
      __block NSURLRequest *request = [manager.apiClient purchaseRequestWith:product
                                                                 transaction:transaction
                                                                     receipt:receipt
                                                             purchaseOptions:nil
                                                                      userID:uid
                                                              requestTrigger:QONRequestTriggerSyncHistoricalData
                                                                  completion:^(NSDictionary *response, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
          [weakSelf finishRestoredTransaction:transaction storeID:product.productIdentifier response:response error:error request:request scope:scope
                                    restoreContext:context tracksNativeRestore:tracksNativeRestore];
        });
      }];
    });
  }];
}

- (void)finishRestoredTransaction:(SKPaymentTransaction *)transaction storeID:(NSString *)storeID
                        response:(NSDictionary *)response error:(NSError *)error
                         request:(NSURLRequest *)request scope:(QNStoreKitPurchaseScope *)scope restoreContext:(QNStoreKitRestoreContext *)context
              tracksNativeRestore:(BOOL)tracksNativeRestore {
  NSString *uid = scope.uid;
  NSError *settlementError = error;
  NSDictionary *data = [self settlementDataFromResponse:response userID:uid error:&settlementError];
  NSString *transactionID = transaction.transactionIdentifier;
  [self updateSettlementRetryForTransactionID:transactionID request:request error:settlementError];

  BOOL accepted = !settlementError;
  BOOL verifiedAccess = accepted && [self hasValidLaunchTimestamp:data[@"timestamp"]] &&
    [self hasCompletePermissions:data[@"permissions"]];
  BOOL finishesInSDK = self.launchMode == QONLaunchModeSubscriptionManagement;
  BOOL stillQueued;
  @synchronized (self) {
    stillQueued = transactionID.length == 0 || self.transactionPurchaseScopes[transactionID] == scope;
  }
  if (stillQueued && verifiedAccess && finishesInSDK) {
    [self.storeKitService finishTransaction:transaction];
  }
  @synchronized (self) {
    if (transactionID.length > 0 && self.transactionPurchaseScopes[transactionID] == scope) {
      if (!verifiedAccess || !finishesInSDK) {
        [self.settlingPurchaseIDs removeObject:transactionID];
      }
      if (accepted && finishesInSDK && !verifiedAccess) {
        [self retainAcceptedPurchaseAwaitingAccess:transaction scope:scope storeID:storeID
                                         sequence:self.launchSequence notifyDeferred:NO];
      }
    }
    BOOL belongsToActiveRestore = context == self.historicalRestoreContext;
    if (tracksNativeRestore && belongsToActiveRestore) {
      context.pendingTransactionRequests--;
    }
    if (accepted) {
      [self trackAcceptedRestoredTransactionForOwner:uid context:context];
    }
    if (belongsToActiveRestore) {
      [self startHistoricalRestoreIfReady:context];
    }
  }
}

- (void)trackAcceptedRestoredTransactionForOwner:(NSString *)uid context:(QNStoreKitRestoreContext *)context {
  if (context != self.historicalRestoreContext) {
    [self refreshEntitlementsForActiveOwner:uid];
  } else if (context.historicalSyncStarted) {
    [context.ownersNeedingAccessAfterSync addObject:uid];
  } else {
    [context.ownersSettledBeforeHistoricalSync addObject:uid];
  }
}

- (void)refreshEntitlementsForActiveOwner:(NSString *)uid {
  if ([uid isEqualToString:[self.userInfoService obtainUserID]]) {
    [self markSettlementAccessRefreshNeeded];
    [self startSettlementAccessRefreshIfStable];
  }
}

- (void)markSettlementAccessRefreshNeeded {
  self.needsEntitlementRefresh = YES;
  self.entitlementRefreshAfterSequence = self.launchSequence;
  self.settlementAccessRefreshPending = YES;
}

- (BOOL)startSettlementAccessRefreshIfStable {
  @synchronized (self) {
    if (!self.settlementAccessRefreshPending || ![self isUserStable]) {
      return NO;
    }
    self.settlementAccessRefreshPending = NO;
    [self actualizeEntitlements:^(NSDictionary *entitlements, NSError *error) {}];
    return YES;
  }
}

- (void)handleRestoreCompletedTransactionsFinished {
  @synchronized (self) {
    QNStoreKitRestoreContext *context = self.nativeRestoreContext;
    self.nativeRestoreContext = nil;
    if (!context || self.historicalRestoreContext != context || !self.awaitingRestoreResult) {
      return;
    }
    self.awaitingRestoreResult = NO;
    context.nativeRestoreFinished = YES;
    context.nativeEnumerationCompleted = YES;
    [self startHistoricalRestoreIfReady:context];
  }
}

- (void)scheduleHistoricalRestoreDeadline:(dispatch_block_t)deadline {
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kRestoredTransactionProcessingTimeout * NSEC_PER_SEC)),
                 dispatch_get_main_queue(), deadline);
}

- (void)continueHistoricalRestoreAfterTransactionTimeout:(QNStoreKitRestoreContext *)context {
  @synchronized (self) {
    if (context != self.historicalRestoreContext || context.historicalSyncStarted) {
      return;
    }
    QONVERSION_LOG(@"StoreKit restore timed out. Continuing with the receipt.");
    self.awaitingRestoreResult = NO;
    context.nativeRestoreFinished = YES;
    context.transactionProcessingTimedOut = YES;
    [self startHistoricalRestoreIfReady:context];
  }
}

- (void)startHistoricalRestoreIfReady:(QNStoreKitRestoreContext *)context {
  BOOL stillProcessing = context.pendingTransactionRequests > 0 || context.transactionsAwaitingProducts.count > 0;
  if (!context.nativeRestoreFinished || context.historicalSyncStarted ||
      (stillProcessing && !context.transactionProcessingTimedOut)) {
    return;
  }
  context.historicalSyncStarted = YES;
  [context.transactionsAwaitingProducts removeAllObjects];
  NSArray<SKPaymentTransaction *> *transactions = [self.restoredTransactions copy];
  self.restoredTransactions = nil;
  __weak QNProductCenterManager *weakSelf = self;
  [self launch:QONRequestTriggerSyncHistoricalData identityGeneration:context.generation
    completion:^(QONLaunchResult *result, NSError *error, NSUInteger sequence, NSDictionary *data) {
    [weakSelf finishHistoricalRestore:result error:error transactions:transactions context:context sequence:sequence data:data];
  }];
}

- (void)finishHistoricalRestore:(QONLaunchResult *)result error:(NSError *)error
                   transactions:(NSArray<SKPaymentTransaction *> *)transactions context:(QNStoreKitRestoreContext *)context
                       sequence:(NSUInteger)sequence data:(NSDictionary *)data {
  NSArray<QNRestoreCompletionHandler> *completions;
  NSDictionary<NSString *, QONEntitlement *> *entitlements = @{};
  NSUInteger completedGeneration;
  BOOL finished;
  BOOL verifiedHistoricalAccess = NO;
  @synchronized (self) {
    if (context.generation != self.identityGeneration || context != self.historicalRestoreContext) {
      return;
    }
    completions = [self takeHistoricalRestoreCompletions];
    if (![self canApplyRestoreResult:result sequence:sequence]) {
      error = [self identityCancellationError];
    }
    BOOL cancelled = [error.domain isEqualToString:NSURLErrorDomain] && error.code == NSURLErrorCancelled;
    if (error && !cancelled && context.nativeEnumerationCompleted && [self shouldCalculateEntitlementsForError:error] &&
        !context.includesTransactionsFromAnotherOwner && [context.uid isEqualToString:[self.userInfoService obtainUserID]]) {
      NSMutableArray<SKProduct *> *products = [NSMutableArray new];
      for (SKPaymentTransaction *transaction in transactions) {
        NSString *owner = [self recordedOwnerForRestoredTransaction:transaction];
        if (owner.length > 0 && ![owner isEqualToString:context.uid]) {
          context.includesTransactionsFromAnotherOwner = YES;
          break;
        }
        NSString *storeID = transaction.payment.productIdentifier;
        SKProduct *product = storeID.length > 0 ? [self.storeKitService productAt:storeID] : nil;
        if (product) {
          [products addObject:product];
        }
      }
      if (!context.includesTransactionsFromAnotherOwner && [self canCalculateEntitlementsForTransactions:transactions products:products]) {
        entitlements = [self calculateEntitlementsForRestoredTransactions:transactions products:products];
        error = nil;
      }
    } else if (!error && [self deferRestoreCompletionsOverlappingPurchase:completions result:result sequence:sequence]) {
      completions = @[];
    } else if (!error && result) {
      [self handleUserSwitchIfNeededWithResult:result];
      [self preserveCatalogInResult:result data:data sequence:sequence];
      [self publishProductEntitlementRelation:data sequence:sequence];
      [self publishLaunchMetadata:data sequence:sequence];
      [self storeLaunchResultIfNeeded:result];
      self.launchResult = result;
      self.launchError = nil;
      self.publishedRestoreSequence = sequence;
      self.publishedLaunchSequence = MAX(self.publishedLaunchSequence, sequence);
      self.publishedAccessSequence = sequence;
      [self finishPurchasesAwaitingAccessAfterSequence:sequence owner:result.uid];
      verifiedHistoricalAccess = YES;
      self.publishedLaunchOutcomeSequence = MAX(self.publishedLaunchOutcomeSequence, sequence);
      if (sequence > self.entitlementRefreshAfterSequence && !self.identityInProgress && !self.pendingIdentityUserID) {
        self.needsEntitlementRefresh = NO;
        self.settlementAccessRefreshPending = NO;
      }
      entitlements = result.entitlements ?: @{};
    }
    finished = [self markOrdinaryLaunchFinished:sequence];
    completedGeneration = self.identityGeneration;
    NSString *activeUID = [self.userInfoService obtainUserID];
    BOOL acceptedBeforeSyncWithoutAccess = !verifiedHistoricalAccess &&
      [context.ownersSettledBeforeHistoricalSync containsObject:activeUID];
    if ([context.ownersNeedingAccessAfterSync containsObject:activeUID] || acceptedBeforeSyncWithoutAccess) {
      [self markSettlementAccessRefreshNeeded];
    }
  }
  [self notifyIfLaunchFinished:finished];
  [self deliverHistoricalRestoreCompletions:completions entitlements:entitlements error:error generation:completedGeneration];
  [self executeUserBlocksForGeneration:completedGeneration];
  [self resumeProductsAfterInterruptedLaunch];
}

- (void)handleRestoreCompletedTransactionsFailed:(NSError *)error {
  NSArray<QNRestoreCompletionHandler> *completions;
  NSUInteger generation;
  @synchronized (self) {
    QNStoreKitRestoreContext *context = self.nativeRestoreContext;
    self.nativeRestoreContext = nil;
    if (!context || self.historicalRestoreContext != context || !self.awaitingRestoreResult) {
      return;
    }
    generation = self.identityGeneration;
    completions = [self takeHistoricalRestoreCompletions];
  }
  [self deliverHistoricalRestoreCompletions:completions entitlements:@{} error:error generation:generation];
  [self resumeProductsAfterInterruptedLaunch];
}

- (NSArray<QNRestoreCompletionHandler> *)takeHistoricalRestoreCompletions {
  self.awaitingRestoreResult = NO;
  self.restoreInProgress = NO;
  self.historicalRestoreContext = nil;
  self.restoredTransactions = nil;
  NSArray<QNRestoreCompletionHandler> *completions = [self.restorePurchasesBlocks copy];
  [self.restorePurchasesBlocks removeAllObjects];
  return completions;
}

- (void)deliverHistoricalRestoreCompletions:(NSArray<QNRestoreCompletionHandler> *)completions
                               entitlements:(NSDictionary<NSString *, QONEntitlement *> *)entitlements
                                       error:(NSError *)error generation:(NSUInteger)generation {
  for (QNRestoreCompletionHandler completion in completions) {
    QNRestoreCompletionHandler deliver = ^(NSDictionary *result, NSError *restoreError) {
      BOOL current;
      @synchronized (self) {
        current = generation == self.identityGeneration;
        [self beginIdentityBoundDelivery];
      }
      [self completeIdentityBoundDelivery:^{
        completion(current ? result : @{}, current ? restoreError : [self identityCancellationError]);
      }];
    };
    run_block_on_main(deliver, entitlements, error);
  }
  [self handlePendingRequests:generation == self.identityGeneration ? error : nil];
}

- (void)getPromotionalOfferForProduct:(QONProduct *)product
                             discount:(SKProductDiscount *)discount
                           completion:(QONPromotionalOfferCompletionHandler)completion {
  QNStoreKitPurchaseScope *signingScope;
  @synchronized (self) {
    signingScope = [self currentPurchaseScope];
    signingScope.paymentToken = NSUUID.UUID.UUIDString.lowercaseString;
    signingScope.signedIdentityID = [self.userInfoService obtainCustomIdentityUserID] ?: @"";
  }
  __weak QNProductCenterManager *weakSelf = self;
  [self.storeKitService receipt:^(NSString *receipt) {
    [weakSelf.apiClient getPromotionalOfferForProduct:product discount:discount userId:signingScope.uid
                                         identityId:signingScope.paymentToken receipt:receipt completion:^(NSDictionary *dict, NSError *error) {
      if (error) {
        run_block_on_main(completion, nil, error);
        return;
      }
      NSError *mappingError;
      QONPromotionalOffer *offer = [QNMapper mapPromoOffer:dict productDiscount:discount mappingError:&mappingError];
      if (@available(iOS 12.2, macOS 10.14.4, watchOS 6.2, visionOS 1.0, tvOS 12.2, *)) {
        NSUUID *nonce = offer.paymentDiscount.nonce;
        if (nonce) {
          NSTimeInterval signedAt = offer.paymentDiscount.timestamp.doubleValue / 1000;
          signingScope.signedOfferExpiresAt = [NSDate dateWithTimeIntervalSince1970:signedAt + kSignedPromoLifetime];
          QNProductCenterManager *manager = weakSelf;
          @synchronized (manager) {
            manager.signedPromoScopes[nonce] = signingScope;
            [manager persistSignedPromoScopes];
          }
        }
      }
      run_block_on_main(completion, offer, mappingError);
    }];
  }];
}

- (void)handleProducts:(NSArray<SKProduct *> *)products {
  @synchronized (self) {
    self.productsLoading = NO;
    self.loadingStoreProductIDs = nil;
    if ([self isUserStable] && ![self loadProducts]) {
      [self executeProductsBlocks];
    }
  }
}

- (void)handleProductsRequestFailed:(NSError *)error {
  NSError *storeError = [QONErrors errorFromTransactionError:error];
  QONVERSION_LOG(@"⚠️ Store products request failed with message: %@", storeError.description);
  @synchronized (self) {
    if (self.loadingStoreProductIDs) {
      [self.attemptedStoreProductIDs minusSet:self.loadingStoreProductIDs];
    }
    self.productsLoading = NO;
    self.loadingStoreProductIDs = nil;
    if (![self isUserStable]) {
      return;
    }
    if (self.loadingStoreProductsGeneration == self.identityGeneration) {
      [self executeProductsBlocksWithError:error];
    } else if (![self loadProducts]) {
      [self executeProductsBlocks];
    }
  }
}

- (void)handleDeferredTransaction:(SKPaymentTransaction *)transaction forProduct:(SKProduct *)product {
  NSError *error = [QONErrors deferredTransactionError];
  
  [self handleFailedTransaction:transaction forProduct:product error:error];
}

- (void)handleFailedTransaction:(SKPaymentTransaction *)transaction forProduct:(SKProduct *)product {
  NSError *error = [QONErrors errorFromTransactionError:transaction.error];
  
  [self handleFailedTransaction:transaction forProduct:product error:error];
}

- (QNStoreKitPurchaseScope *)scopeForAppStorePayment:(SKMutablePayment *)payment product:(SKProduct *)product {
  QNStoreKitPurchaseScope *scope = [self currentPurchaseScope];
  NSString *discountKey;
  BOOL hasSignedDiscount = NO;
  if (@available(iOS 12.2, macOS 10.14.4, watchOS 6.2, visionOS 1.0, tvOS 12.2, *)) {
    SKPaymentDiscount *discount = payment.paymentDiscount;
    hasSignedDiscount = discount != nil;
    discountKey = QNStoreKitPaymentOwnerKey(discount.nonce.UUIDString, product.productIdentifier);
  }
  // StoreKit persists UUID usernames. A signed discount must keep its original value.
  NSString *usernameKey = QNStoreKitPaymentOwnerKey(payment.applicationUsername, product.productIdentifier);
  if (!hasSignedDiscount && (!usernameKey || self.paymentOwners[usernameKey])) {
    payment.applicationUsername = NSUUID.UUID.UUIDString;
  }
  scope.paymentToken = payment.applicationUsername;
  scope.paymentOwnerKeys = [self paymentOwnerKeysForUsername:scope.paymentToken discountKey:discountKey storeID:product.productIdentifier];
  return scope;
}

- (BOOL)paymentQueue:(SKPaymentQueue *)queue shouldAddStorePayment:(SKPayment *)payment forProduct:(SKProduct *)product {
  __weak QNProductCenterManager *weakSelf = self;
  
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
      
      [weakSelf enqueueAppStorePayment:payment forProduct:product queue:queue completion:resultCompletion];
    }];
    
    return NO;
  }
  
  [self enqueueAppStorePayment:payment forProduct:product queue:queue completion:nil];
  return NO;
}

- (void)enqueueAppStorePayment:(SKPayment *)payment forProduct:(SKProduct *)product queue:(SKPaymentQueue *)queue
                    completion:(nullable QONPurchaseResultCompletionHandler)completion {
  __weak QNProductCenterManager *weakSelf = self;
  @synchronized (self) {
    if ([self deferPurchaseUntilIdentifyCompletes:^(NSError *error) {
      if (error) {
        if (completion) {
          [weakSelf handlePurchaseError:error completion:completion];
        } else {
          QONVERSION_LOG(@"StoreKit promotion skipped because identify failed with code %ld", (long)error.code);
        }
      } else {
        [weakSelf enqueueAppStorePayment:payment forProduct:product queue:queue completion:completion];
      }
    }]) {
      return;
    }
    if (self.identityInProgress) {
      if (completion) {
        [self handlePurchaseError:[self identityCancellationError] completion:completion];
      }
      return;
    }
    if (@available(iOS 12.2, macOS 10.14.4, watchOS 6.2, visionOS 1.0, tvOS 12.2, *)) {
      if (![self canUseSignedPromoNonce:payment.paymentDiscount.nonce]) {
        if (completion) {
          [self handlePurchaseError:[self identityCancellationError] completion:completion];
        }
        return;
      }
    }
    NSString *storeID = product.productIdentifier;
    if ([self handlePendingPurchaseForStoreID:storeID completion:completion]) {
      return;
    }
    SKMutablePayment *acceptedPayment = [payment mutableCopy];
    QNStoreKitPurchaseScope *scope = [self scopeForAppStorePayment:acceptedPayment product:product];
    BOOL saved = completion ? [self storePaymentScope:scope storeID:storeID completion:completion
                                       previousBuyer:self.purchasingBlocks[storeID]] : [self persistPaymentScope:scope];
    if (saved) {
      self.pendingPurchaseScopes[storeID] = scope;
      if (self.storeKitService) {
        [self.storeKitService enqueuePayment:acceptedPayment forProduct:product queue:queue];
      } else {
        [queue addPayment:[acceptedPayment copy]];
      }
      return;
    }
  }
  if (completion) {
    dispatch_async(dispatch_get_main_queue(), ^{ completion([QONPurchaseResult pending]); });
  } else {
    QONVERSION_LOG(@"StoreKit promotion skipped while its payment token is already pending");
  }
}

- (NSUInteger)latestAccessPublicationSequence {
  return MAX(self.publishedAccessSequence, self.localAccessPublicationSequence);
}

- (void)storeEntitlements:(NSDictionary<NSString *, QONEntitlement *> *)entitlements {
  self.entitlements = entitlements;
  self.hasLocallyCalculatedEntitlements = NO;
  NSDate *currentDate = [NSDate date];
  
  [self.persistentStorage storeDouble:currentDate.timeIntervalSince1970 forKey:kKeyQUserDefaultsPermissionsTimestamp];
  [self.persistentStorage storeObject:entitlements forKey:kKeyQUserDefaultsPermissions];
}

- (NSDictionary<NSString *, QONEntitlement *> * _Nullable)getActualEntitlementsForDefaultState:(BOOL)defaultState {
  @synchronized (self) {
    if (self.publishedAccessSequence < self.minimumIdentityAccessSequence && !self.hasLocallyCalculatedEntitlements) {
      return nil;
    }
    if (self.entitlements) {
      return self.entitlements;
    }

    NSDictionary<NSString *, QONEntitlement *> *entitlements = [self.persistentStorage loadObjectForKey:kKeyQUserDefaultsPermissions];
    NSTimeInterval cachedPermissionsTimestamp = [self cachedPermissionsTimestamp];
    BOOL isCacheOutdated = [QNUtils isPermissionsOutdatedForDefaultState:defaultState cacheDataTimeInterval:cachedPermissionsTimestamp cacheLifetime:self.cacheLifetime];

    if (isCacheOutdated) {
      return nil;
    }
    if (defaultState) {
      self.entitlements = entitlements;
    }
    return entitlements;
  }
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
  id resolvedUID = result.uid;
  if (![resolvedUID isKindOfClass:NSString.class] || [resolvedUID length] == 0) {
    return;
  }
  NSArray<QONUserInfoCompletionHandler> *cancelled;
  NSUInteger generation;
  @synchronized (self) {
    if ([[self.userInfoService obtainUserID] isEqualToString:resolvedUID]) {
      return;
    }
    QONVERSION_LOG(@"🔄 Restore: user switch detected");

    generation = [self advanceIdentityGenerationClearingOfferings:YES];
    NSString *activeID = self.activeIdentityUserID;
    cancelled = activeID ? [self takeIdentityCompletions:activeID] : nil;
    if ([self.pendingIdentityUserID isEqualToString:activeID]) {
      self.pendingIdentityUserID = nil;
    }
    [self resetActiveIdentity];
    // Restore's UID alone does not establish that the previous external ID is linked.
    [self.userInfoService storeCustomIdentityUserID:nil];
    [self.userInfoService storeIdentity:resolvedUID];
    [[QNAPIClient shared] setUserID:resolvedUID];
    [self.remoteConfigManager userHasBeenChanged];
    [self resetActualPermissionsCache];
  }
  dispatch_async(dispatch_get_main_queue(), ^{
    [self deliverIdentityCompletions:cancelled user:nil error:[self identityCancellationError]];
    [self executeUserBlocksForGeneration:generation];
    [self handlePendingRequests:nil];
  });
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

- (BOOL)canCalculateEntitlementsForTransactions:(NSArray<SKPaymentTransaction *> *)transactions
                                      products:(NSArray<SKProduct *> *)products {
  if (transactions.count == 0) {
    return NO;
  }
  NSMutableSet<NSString *> *storeProductIDs = [NSMutableSet new];
  for (SKProduct *product in products) {
    if (product.productIdentifier.length) {
      [storeProductIDs addObject:product.productIdentifier];
    }
  }
  if (self.productsEntitlementsRelation.count == 0) {
    [self actualizeFallbackData];
    self.productsEntitlementsRelation = self.fallbackData.productsEntitlementsRelation;
  }
  NSDictionary<NSString *, QONProduct *> *catalog = [self catalogProductsByStoreID];
  for (SKPaymentTransaction *transaction in transactions) {
    NSString *storeID = transaction.payment.productIdentifier;
    if (storeID.length == 0 || ![storeProductIDs containsObject:storeID]) {
      return NO;
    }
    NSString *productID = catalog[storeID].qonversionID;
    id relatedEntitlements = productID.length > 0 ? self.productsEntitlementsRelation[productID] : nil;
    if (![relatedEntitlements isKindOfClass:NSArray.class] || [relatedEntitlements count] == 0) {
      return NO;
    }
  }
  return YES;
}

- (NSDictionary<NSString *, QONProduct *> *)catalogProductsByStoreID {
  NSDictionary<NSString *, QONProduct *> *catalog = self.launchError ? [self getActualProducts] : self.launchResult.products;
  NSMutableDictionary<NSString *, QONProduct *> *products = [NSMutableDictionary new];
  for (QONProduct *product in catalog.allValues) {
    if (product.storeID.length > 0) {
      products[product.storeID] = product;
    }
  }
  return products;
}

- (NSDictionary<NSString *, QONEntitlement *> *)calculateEntitlementsForTransactions:(NSArray<SKPaymentTransaction *> *)transactions
                                                                            products:(NSArray<SKProduct *> *)products {
  NSMutableDictionary<NSString *, QONEntitlement *> *resultEntitlements = [NSMutableDictionary new];
  NSMutableDictionary<NSString *, SKProduct *> *productsMap = [NSMutableDictionary new];

  for (SKProduct *product in products) {
    productsMap[product.productIdentifier] = product;
  }

  NSDictionary<NSString *, QONProduct *> *qonversionProductsMap = [self catalogProductsByStoreID];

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
  self.launchResult.entitlements = resultEntitlementsCopy;
  self.hasLocallyCalculatedEntitlements = YES;
  // An in-flight response predates this grant, even if it started after the purchase.
  self.localAccessPublicationSequence = ++self.launchSequence;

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

  NSString *originalAppVersion = [qonversionId isEqualToString:self.user.qonversionId] ? self.user.originalAppVersion : nil;
  QONUser *actualUser = [[QONUser alloc] initWithID:qonversionId originalAppVersion:originalAppVersion identityId:identityId];
  
  self.user = actualUser;
}

- (void)handlePendingRequests:(NSError *)lastError {
  BOOL shouldHandleLogout;
  @synchronized (self) {
    if (!self.launchingFinished || [self isRestoringForIdentity] || self.identityInProgress || self.deferredIdentityMutations > 0) {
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
  } else if (![self startSettlementAccessRefreshIfStable]) {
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

- (void)deliverUserCompletions:(NSArray<QONUserInfoCompletionHandler> *)completions
                   generation:(NSUInteger)generation
                         user:(QONUser *)user
                        error:(NSError *)error {
  for (QONUserInfoCompletionHandler completion in completions) {
    dispatch_block_t deliver = ^{
      BOOL current;
      @synchronized (self) {
        current = generation == self.identityGeneration;
        [self beginIdentityBoundDelivery];
      }
      [self completeIdentityBoundDelivery:^{
        completion(current ? user : nil, current ? error : [self identityCancellationError]);
      }];
    };
    run_block_on_main(deliver);
  }
}

@end
