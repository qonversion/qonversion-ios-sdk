#import "QNAPIClient.h"
#import "QNInternalConstants.h"
#import "QNRequestBuilder.h"
#import "QNRequestSerializer.h"
#import "QONErrors.h"
#import "QNUtils.h"
#import "QNAPIConstants.h"
#import "QNErrorsMapper.h"
#import "QNKeyedArchiver.h"
#import "QONStoreKit2PurchaseModel.h"
#import "QNDevice.h"
#import "QONRateLimiter.h"
#import "QNLocalStorage.h"
#import "Qonversion.h"
#import "QONPurchaseOptions.h"

NSUInteger const kUnableToParseEmptyDataDefaultCode = 3840;
static NSString *const kPurchaseRetryDelay = @"QONPurchaseRetryDelay";
static NSString *const kAcknowledgedPurchaseOwners = @"com.qonversion.keys.acknowledgedPurchaseOwners";
static NSString *const kConflictingPurchaseRequests = @"com.qonversion.keys.conflictingPurchaseRequests";
static NSString *const kStoredPurchaseRetryDeadlines = @"com.qonversion.keys.purchaseRetryDeadlines";
static const NSTimeInterval kMaximumAutomaticPurchaseRetryDelay = 60;
static const NSTimeInterval kMaximumPurchaseReplayTimerDelay = 24 * 60 * 60;

static NSTimeInterval QNPurchaseRetryDelay(NSHTTPURLResponse *response) {
  for (NSString *field in response.allHeaderFields) {
    if ([field caseInsensitiveCompare:@"Retry-After"] != NSOrderedSame) {
      continue;
    }
    id header = response.allHeaderFields[field];
    if (![header isKindOfClass:NSString.class]) {
      break;
    }
    NSString *value = [header stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    if (value.length && [value rangeOfCharacterFromSet:
        [[NSCharacterSet characterSetWithCharactersInString:@"0123456789"] invertedSet]].location == NSNotFound) {
      return MAX(1, value.doubleValue);
    }
    NSDate *now = [NSDate date];
    NSDateFormatter *formatter = [NSDateFormatter new];
    formatter.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    formatter.timeZone = [NSTimeZone timeZoneForSecondsFromGMT:0];
    formatter.twoDigitStartDate = [[NSCalendar calendarWithIdentifier:NSCalendarIdentifierGregorian]
      dateByAddingUnit:NSCalendarUnitYear value:-49 toDate:now options:0];
    for (NSString *format in @[@"EEE, dd MMM yyyy HH:mm:ss 'GMT'", @"EEEE, dd-MMM-yy HH:mm:ss 'GMT'", @"EEE MMM d HH:mm:ss yyyy"]) {
      formatter.dateFormat = format;
      NSDate *retryDate = [formatter dateFromString:value];
      if (retryDate) {
        return MAX(1, ceil([retryDate timeIntervalSinceDate:now]));
      }
    }
    break;
  }
  return 30;
}

@interface QNAPIClient()

@property (nonatomic, strong) QNRequestBuilder *requestBuilder;
@property (nonatomic, strong) QNErrorsMapper *errorsMapper;
@property (nonatomic, strong) QONRateLimiter *rateLimiter;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSMutableArray<QNAPIClientDictCompletionHandler> *> *purchaseRequestWaiters;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSURLRequest *> *replayingStoredPurchases;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSDate *> *scheduledPurchaseReplayDeadlines;
@property (nonatomic, copy) NSArray<NSString *> *retriableRequests;
@property (nonatomic, copy) NSArray<NSNumber *> *criticalErrorCodes;
@property (nonatomic, strong) NSError *criticalError;
@property (nonatomic, assign) NSTimeInterval storedPurchaseRetryDelay;
@property (nonatomic, assign) BOOL storedPurchaseReplayScheduled;
@property (nonatomic, copy) NSString *version;

@end

@implementation QNAPIClient

- (instancetype)init {
  self = super.init;
  if (self) {
    _requestSerializer = [[QNRequestSerializer alloc] init];
    _requestBuilder = [[QNRequestBuilder alloc] init];
    _errorsMapper = [QNErrorsMapper new];
    _rateLimiter = [[QONRateLimiter alloc] initWithMaxRequestsPerSecond:kMaxSimilarRequestsPerSecond];
    _purchaseRequestWaiters = [NSMutableDictionary new];
    _replayingStoredPurchases = [NSMutableDictionary new];
    _scheduledPurchaseReplayDeadlines = [NSMutableDictionary new];
    
    _apiKey = @"";
    _userID = @"";
    _debug = NO;
    _session = [NSURLSession sessionWithConfiguration:NSURLSessionConfiguration.defaultSessionConfiguration];
    _retriableRequests = @[kInitEndpoint, kPurchaseEndpoint, kAttributionEndpoint];
    _criticalErrorCodes = [QNUtils authErrorsCodes];
  }
  
  return self;
}

+ (instancetype)shared {
  static id shared = nil;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    shared = self.new;
  });
  
  return shared;
}

- (void)setApiKey:(NSString *)apiKey {
  _apiKey = apiKey;
  [self.requestBuilder setApiKey:[self obtainApiKey]];
}

- (void)setSDKVersion:(NSString *)version {
  _version = version;
  [self.requestBuilder setSDKVersion:version];
}

- (void)setBaseURL:(NSString *)url {
  [self.requestBuilder setBaseURL:url];
}

- (void)setDebug:(BOOL)debug {
  _debug = debug;
  [self.requestBuilder setApiKey:[self obtainApiKey]];
}

- (void)processRequestWithoutResponse:(NSURLRequest *)request completion:(QNAPIClientEmptyCompletionHandler)completion {
  [self processRequest:request parseResponse:NO completion:^(id _Nullable data, NSError * _Nullable error) {
      completion(error);
  }];
}

- (void)processDictRequest:(NSURLRequest *)request completion:(QNAPIClientDictCompletionHandler)completion {
  [self processRequest:request parseResponse:YES completion:^(id _Nullable data, NSError * _Nullable error) {
      if (error != nil || [data isKindOfClass:[NSDictionary class]]) {
        completion(data, error);
      } else {
        completion(nil, [QONErrors internalErrorWithCode:QONErrorCodeResponseParsingFailed]);
      }
  }];
}

- (void)processArrayRequest:(NSURLRequest *)request completion:(QNAPIClientArrayCompletionHandler)completion {
  [self processRequest:request parseResponse:YES completion:^(id _Nullable data, NSError * _Nullable error) {
      if (error != nil || [data isKindOfClass:[NSArray class]]) {
        completion(data, error);
      } else {
        completion(nil, [QONErrors internalErrorWithCode:QONErrorCodeResponseParsingFailed]);
      }
  }];
}

- (void)processRequest:(NSURLRequest *)request parseResponse:(BOOL)parseResponse completion:(QNAPIClientCommonCompletionHandler)completion {
  [self dataTaskWithRequest:request parseResponse:parseResponse completion:^(id _Nullable data, NSError * _Nullable error) {
    if (!self.criticalError && error && [self.criticalErrorCodes containsObject:@(error.code)]) {
      self.criticalError = error;
    }

    if (completion) {
      completion(data, error);
    }
  }];
}

// MARK: - Public

- (void)launchRequest:(QONRequestTrigger)requestTrigger
           completion:(QNAPIClientDictCompletionHandler)completion {
  NSDictionary *launchData = [self.requestSerializer launchData];
  NSDictionary *enrichedData = [self enrichParameters:launchData];

  [self.rateLimiter validateRateLimit:QONRateLimitedRequestTypeInit
                               params:launchData
                           completion:^(NSError *rateLimitError) {
    if (rateLimitError != nil) {
      completion(nil, rateLimitError);
      return;
    }

    NSURLRequest *request = [self.requestBuilder makeInitRequestWith:enrichedData requestTrigger:requestTrigger];
    [self processDictRequest:request completion:completion];
  }];
}

- (NSURLRequest *)handlePurchase:(QONStoreKit2PurchaseModel *)purchaseInfo
               receipt:(nullable NSString *)receipt
                userID:(NSString *)userID
        requestTrigger:(QONRequestTrigger)requestTrigger
            completion:(QNAPIClientDictCompletionHandler)completion {
  NSString *transactionID = purchaseInfo.transactionId;
  NSDictionary *body = [self.requestSerializer purchaseInfo:purchaseInfo receipt:receipt];
  NSString *owner;
  NSURLRequest *request;
  @synchronized (self) {
    owner = [self recordedPurchaseOwnerForTransactionID:transactionID] ?: [self acknowledgedPurchaseOwnerForTransactionID:transactionID] ?:
      [self storedPurchaseOwnerForTransactionId:transactionID] ?: userID;
    NSDictionary *resultData = [self enrichParameters:body userID:owner];
    request = [self.requestBuilder makePurchaseRequestWith:resultData requestTrigger:requestTrigger];
    if (![self beginLivePurchaseForTransactionID:transactionID request:request owner:owner completion:completion]) {
      return [request copy];
    }
    [self storeRequestForRetry:request transactionId:transactionID];
  }

  NSMutableDictionary *rateLimitParameters = [body mutableCopy];
  rateLimitParameters[@"q_uid"] = owner;
  [self.rateLimiter validateRateLimit:QONRateLimitedRequestTypePurchase
                               params:rateLimitParameters
                           completion:^(NSError *rateLimitError) {
    if (rateLimitError) {
      [self completePurchaseRequestForTransactionID:transactionID response:nil error:rateLimitError completion:completion];
      if (transactionID.length > 0) {
        [self scheduleStoredPurchaseReplayStartingAfter:1];
      }
      return;
    }
    [self sendLivePurchase:request transactionID:transactionID completion:completion];
  }];
  return [request copy];
}

- (NSURLRequest *)purchaseRequestWith:(SKProduct *)product
                          transaction:(SKPaymentTransaction *)transaction
                              receipt:(nullable NSString *)receipt
                      purchaseOptions:(nullable QONPurchaseOptions *)purchaseOptions
                       requestTrigger:(QONRequestTrigger)requestTrigger
                           completion:(QNAPIClientDictCompletionHandler)completion {
  return [self purchaseRequestWith:product transaction:transaction receipt:receipt purchaseOptions:purchaseOptions
                            userID:_userID requestTrigger:requestTrigger completion:completion];
}

- (NSURLRequest *)purchaseRequestWith:(SKProduct *)product
                          transaction:(SKPaymentTransaction *)transaction
                              receipt:(nullable NSString *)receipt
                      purchaseOptions:(nullable QONPurchaseOptions *)purchaseOptions
                               userID:(NSString *)userID
                       requestTrigger:(QONRequestTrigger)requestTrigger
                           completion:(QNAPIClientDictCompletionHandler)completion {
  NSDictionary *body = [self.requestSerializer purchaseData:product transaction:transaction receipt:receipt purchaseOptions:purchaseOptions];
  return [self purchaseRequestWith:body userID:userID requestTrigger:requestTrigger completion:completion];
}

- (NSURLRequest *)purchaseRequestWith:(NSDictionary *)body
                       requestTrigger:(QONRequestTrigger)requestTrigger
                           completion:(QNAPIClientDictCompletionHandler)completion {
  return [self purchaseRequestWith:body userID:_userID requestTrigger:requestTrigger completion:completion];
}

- (NSURLRequest *)purchaseRequestWith:(NSDictionary *)body
                               userID:(NSString *)userID
                       requestTrigger:(QONRequestTrigger)requestTrigger
                           completion:(QNAPIClientDictCompletionHandler)completion {
  NSDictionary *resultData = [self enrichParameters:body userID:userID];

  NSURLRequest *request = [self.requestBuilder makePurchaseRequestWith:resultData requestTrigger:requestTrigger];
  NSString *transactionID = [self purchaseTransactionIDFromRequest:request];
  @synchronized (self) {
    if (transactionID.length > 0 && ![self purchaseRequestHasReceipt:request]) {
      NSURLRequest *savedRequest = [self storedPurchasesRequests][transactionID];
      if (![self purchaseRequest:savedRequest suppliesDifferentReceiptFrom:request]) {
        savedRequest = [self legacyPurchaseRequestForTransactionId:transactionID];
      }
      if ([self purchaseRequest:savedRequest suppliesDifferentReceiptFrom:request]) {
        request = savedRequest;
      }
    }
    if (![self beginLivePurchaseForTransactionID:transactionID request:request owner:userID completion:completion]) {
      return [request copy];
    }
    [self storeRequestForRetry:request transactionId:transactionID];
  }

  [self.rateLimiter validateRateLimit:QONRateLimitedRequestTypePurchase
                               params:body
                           completion:^(NSError *rateLimitError) {
    if (rateLimitError != nil) {
      [self completePurchaseRequestForTransactionID:transactionID response:nil error:rateLimitError completion:completion];
      if (transactionID.length > 0) {
        [self scheduleStoredPurchaseReplayStartingAfter:1];
      }
      return;
    }

    [self sendLivePurchase:request transactionID:transactionID completion:completion];
  }];

  return [request copy];
}

- (void)checkTrialIntroEligibilityParamsForProducts:(NSArray<QONProduct *> *)products
                                         completion:(QNAPIClientDictCompletionHandler)completion {
  NSDictionary *requestData = [self.requestSerializer introTrialEligibilityDataForProducts:products];
  
  return [self checkTrialIntroEligibilityParamsForData:requestData completion:completion];
}

- (void)checkTrialIntroEligibilityParamsForData:(NSDictionary *)data
                                     completion:(QNAPIClientDictCompletionHandler)completion {
  [self.rateLimiter validateRateLimit:QONRateLimitedRequestTypeEligibilityForProducts
                               params:data
                           completion:^(NSError *rateLimitError) {
    if (rateLimitError != nil) {
      completion(nil, rateLimitError);
      return;
    }

    NSDictionary *resultBody = [self enrichParameters:data];
    NSURLRequest *request = [self.requestBuilder makeIntroTrialEligibilityRequestWithData:resultBody];

    return [self processDictRequest:request completion:completion];
  }];
}

- (void)sendProperties:(NSDictionary *)properties completion:(QNAPIClientDictCompletionHandler)completion {
  NSMutableArray *propertiesForApi = [NSMutableArray new];
  NSArray *keys = [properties allKeys];
  for (NSString *key in keys) {
    NSString *value = properties[key];
    NSDictionary *keyValueObject = @{@"key": key, @"value": value};
    [propertiesForApi addObject:keyValueObject];
  }

  NSURLRequest *request = [self.requestBuilder makeSendPropertiesRequestForUserId:_userID parameters:propertiesForApi];

  [self processDictRequest:request completion:completion];
}

- (void)getProperties:(QNAPIClientArrayCompletionHandler)completion {
  [self.rateLimiter validateRateLimit:QONRateLimitedRequestTypeGetProperties
                                 hash:[self.userID hash]
                           completion:^(NSError *rateLimitError) {
    if (rateLimitError != nil) {
      completion(nil, rateLimitError);
      return;
    }

    NSURLRequest *request = [self.requestBuilder makeGetPropertiesRequestForUserId:self.userID];

    [self processArrayRequest:request completion:completion];
  }];
}

- (void)userInfoRequestWithID:(NSString *)userID completion:(QNAPIClientDictCompletionHandler)completion {
  [self.rateLimiter validateRateLimit:QONRateLimitedRequestTypeUserInfo
                                 hash:[userID hash]
                           completion:^(NSError *rateLimitError) {
    if (rateLimitError != nil) {
      completion(nil, rateLimitError);
      return;
    }

    NSURLRequest *request = [self.requestBuilder makeUserInfoRequestWithID:userID apiKey:[self obtainApiKey]];
    return [self processDictRequest:request completion:completion];
  }];
}

- (void)createIdentityForUserID:(NSString *)userID anonUserID:(NSString *)anonUserID completion:(QNAPIClientDictCompletionHandler)completion {
  NSDictionary *parameters = @{@"anon_id": anonUserID, @"identity_id": userID};

  [self.rateLimiter validateRateLimit:QONRateLimitedRequestTypeIdentify
                               params:parameters
                           completion:^(NSError *rateLimitError) {
    if (rateLimitError != nil) {
      completion(nil, rateLimitError);
      return;
    }

    NSURLRequest *request = [self.requestBuilder makeCreateIdentityRequestWith:parameters];

    return [self processDictRequest:request completion:completion];
  }];
}

- (void)attributionRequest:(QONAttributionProvider)provider
                      data:(NSDictionary *)data
                completion:(QNAPIClientDictCompletionHandler)completion {
  NSDictionary *body = [self.requestSerializer attributionDataWithDict:data fromProvider:provider];

  [self.rateLimiter validateRateLimit:QONRateLimitedRequestTypeAttribution
                               params:body
                           completion:^(NSError *rateLimitError) {
    if (rateLimitError != nil) {
      completion(nil, rateLimitError);
      return;
    }

    NSDictionary *resultData = [self enrichParameters:body];
    NSURLRequest *request = [[self requestBuilder] makeAttributionRequestWith:resultData];
    [self processDictRequest:request completion:completion];
  }];
}

- (void)processStoredRequests {
  NSMutableArray<NSURLRequest *> *genericRequests = [NSMutableArray new];
  @synchronized (self) {
    NSData *storedRequestsData = [self.localStorage loadObjectForKey:kStoredRequestsKey];
    id storedRequests = [QNKeyedArchiver unarchiveObjectWithData:storedRequestsData];
    if ([storedRequests isKindOfClass:NSArray.class]) {
      NSMutableDictionary *purchases = [[self storedPurchasesRequests] mutableCopy];
      NSMutableDictionary<NSString *, NSURLRequest *> *legacyPurchases = [NSMutableDictionary new];
      NSMutableDictionary<NSString *, NSMutableArray<NSURLRequest *> *> *legacyCandidates = [NSMutableDictionary new];
      for (NSURLRequest *request in storedRequests) {
        if (![request isKindOfClass:NSURLRequest.class]) {
          continue;
        }
        NSString *transactionID = [self purchaseTransactionIDFromRequest:request];
        if (transactionID) {
          legacyPurchases[transactionID] = [self legacyPurchaseRequest:legacyPurchases[transactionID] adding:request];
          NSMutableArray<NSURLRequest *> *candidates = legacyCandidates[transactionID];
          if (!candidates) {
            candidates = [NSMutableArray new];
            legacyCandidates[transactionID] = candidates;
          }
          [candidates addObject:request];
        } else {
          [genericRequests addObject:request];
        }
      }
      NSMutableArray<NSURLRequest *> *remaining = [NSMutableArray new];
      NSDictionary *savedConflicts = [self conflictingPurchaseRequests];
      NSMutableDictionary *conflicts = [savedConflicts mutableCopy];
      for (NSString *transactionID in legacyPurchases) {
        NSArray<NSURLRequest *> *candidates = legacyCandidates[transactionID];
        NSURLRequest *legacy = legacyPurchases[transactionID];
        NSURLRequest *keyed = purchases[transactionID];
        NSString *confirmedOwner = [self recordedPurchaseOwnerForTransactionID:transactionID] ?:
          [self acknowledgedPurchaseOwnerForTransactionID:transactionID];
        if (confirmedOwner) {
          NSURLRequest *confirmedLegacy;
          for (NSURLRequest *candidate in candidates) {
            if ([confirmedOwner isEqualToString:[self purchaseOwnerFromRequest:candidate]]) {
              confirmedLegacy = [self legacyPurchaseRequest:confirmedLegacy adding:candidate];
            }
          }
          if (confirmedLegacy) {
            legacy = confirmedLegacy;
          }
        }
        NSString *legacyOwner = [self purchaseOwnerFromRequest:legacy];
        NSString *keyedOwner = [self purchaseOwnerFromRequest:keyed];
        BOOL keyedHasConfirmedOwner = [confirmedOwner isEqualToString:keyedOwner];
        BOOL useLegacyOwner = legacyOwner && !keyedHasConfirmedOwner && ![legacyOwner isEqualToString:keyedOwner];
        BOOL suppliesReceiptForTheSameOwner = [legacyOwner isEqualToString:keyedOwner] &&
          ![self purchaseRequestHasReceipt:keyed] && [self purchaseRequestHasReceipt:legacy];
        if (![keyed isKindOfClass:NSURLRequest.class] || useLegacyOwner || suppliesReceiptForTheSameOwner) {
          purchases[transactionID] = legacy;
        }
        NSURLRequest *selected = purchases[transactionID];
        [remaining addObjectsFromArray:[self alternatePurchaseReceiptsInRequests:candidates forRequest:selected]];
        if ([keyed isKindOfClass:NSURLRequest.class]) {
          candidates = [candidates arrayByAddingObject:keyed];
        }
        [self retainConflictingPurchaseRequests:candidates forTransactionID:transactionID
                                      owner:[self purchaseOwnerFromRequest:selected] inArchive:conflicts];
      }
      if (![savedConflicts isEqualToDictionary:conflicts]) {
        [self storeConflictingPurchaseRequests:conflicts];
      }
      [self storePurchaseRequests:purchases];
      for (NSURLRequest *request in genericRequests) {
        [self dataTaskWithRequest:request completion:nil];
      }
      NSData *pendingData = [self.localStorage loadObjectForKey:kStoredRequestsKey];
      id pending = [QNKeyedArchiver unarchiveObjectWithData:pendingData];
      NSCountedSet *replayed = [[NSCountedSet alloc] initWithArray:storedRequests];
      if ([pending isKindOfClass:NSArray.class]) {
        for (id request in pending) {
          if ([replayed countForObject:request] > 0) {
            [replayed removeObject:request];
          } else {
            [remaining addObject:request];
          }
        }
      }
      NSData *remainingData = remaining.count ? [QNKeyedArchiver archivedDataWithObject:remaining] : nil;
      [self.localStorage storeObject:remainingData forKey:kStoredRequestsKey];
    } else {
      [self.localStorage storeObject:nil forKey:kStoredRequestsKey];
    }
  }
  [self processStorePurchasesRequests];
}

- (BOOL)purchaseResponse:(id)response acknowledgesOwner:(NSString *)owner {
  id data = [response isKindOfClass:NSDictionary.class] ? response[@"data"] : nil;
  return [data isKindOfClass:NSDictionary.class] && [response[@"success"] isEqual:@YES] && [owner isEqual:data[@"uid"]];
}

- (BOOL)purchaseRequest:(NSURLRequest *)candidate suppliesDifferentReceiptFrom:(NSURLRequest *)request {
  NSString *owner = [self purchaseOwnerFromRequest:request];
  return [owner isEqual:[self purchaseOwnerFromRequest:candidate]] && [self purchaseRequestHasReceipt:candidate] &&
    ![[self requestBody:candidate][@"receipt"] isEqual:[self requestBody:request][@"receipt"]];
}

- (NSArray<NSURLRequest *> *)alternatePurchaseReceiptsInRequests:(NSArray *)requests forRequest:(NSURLRequest *)request {
  if (![request isKindOfClass:NSURLRequest.class]) {
    return @[];
  }
  NSString *transactionID = [self purchaseTransactionIDFromRequest:request];
  NSMutableArray<NSURLRequest *> *alternates = [NSMutableArray new];
  NSMutableSet<NSString *> *seenReceipts = [NSMutableSet new];
  for (NSURLRequest *candidate in requests) {
    if ([candidate isKindOfClass:NSURLRequest.class] &&
        [transactionID isEqualToString:[self purchaseTransactionIDFromRequest:candidate]] &&
        [self purchaseRequest:candidate suppliesDifferentReceiptFrom:request]) {
      NSString *receipt = [self requestBody:candidate][@"receipt"];
      if (![seenReceipts containsObject:receipt]) {
        [alternates addObject:candidate];
        [seenReceipts addObject:receipt];
      }
    }
  }
  return alternates;
}

- (BOOL)beginLivePurchaseForTransactionID:(NSString *)transactionID request:(NSURLRequest *)request
                                    owner:(NSString *)owner completion:(QNAPIClientDictCompletionHandler)completion {
  if (transactionID.length == 0) {
    return YES;
  }
  @synchronized (self) {
    NSString *recordedOwner = [self recordedPurchaseOwnerForTransactionID:transactionID];
    NSString *storedOwner = [self storedPurchaseOwnerForTransactionId:transactionID];
    BOOL changesArchivedOwner = storedOwner && ![storedOwner isEqualToString:owner];
    NSMutableArray<QNAPIClientDictCompletionHandler> *waiters = self.purchaseRequestWaiters[transactionID];
    BOOL canCorrectArchivedOwner = changesArchivedOwner && !waiters && [recordedOwner isEqualToString:owner];
    if (![self purchaseOwner:owner agreesWithOwnershipForTransactionID:transactionID] ||
        (changesArchivedOwner && !canCorrectArchivedOwner)) {
      if (completion) {
        NSError *error = [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorCancelled userInfo:nil];
        dispatch_async(dispatch_get_main_queue(), ^{ completion(nil, error); });
      }
      return NO;
    }
    if (canCorrectArchivedOwner) {
      [self separateLegacyPurchaseRequestsForTransactionID:transactionID owner:owner];
      [self storeRequestForRetry:request transactionId:transactionID];
      [self.scheduledPurchaseReplayDeadlines removeObjectForKey:transactionID];
    }
    if (waiters) {
      BOOL preservesFreshReceipt = [self purchaseRequestHasReceipt:request] &&
        [owner isEqualToString:[self storedPurchaseOwnerForTransactionId:transactionID]];
      if (preservesFreshReceipt) {
        [self storeRequestForRetry:request transactionId:transactionID];
      }
      [waiters addObject:[^(NSDictionary *response, NSError *error) {
        if (!error) {
          if (![self purchaseResponse:response acknowledgesOwner:owner]) {
            error = [QONErrors errorWithQONErrorCode:QONErrorCodeResponseParsingFailed];
            response = nil;
          } else if (preservesFreshReceipt) {
            [self removeStoredPurchaseRequest:request transactionId:transactionID];
          }
        }
        if (completion) {
          completion(response, error);
        }
      } copy]];
      return NO;
    }
    if ([self deferPurchaseReplayIfThrottledForTransactionID:transactionID request:request]) {
      if ([owner isEqualToString:[self storedPurchaseOwnerForTransactionId:transactionID]] && [self purchaseRequestHasReceipt:request]) {
        [self storeRequestForRetry:request transactionId:transactionID];
      }
      if (completion) {
        dispatch_async(dispatch_get_main_queue(), ^{
          completion(nil, [QONErrors errorWithQONErrorCode:QONErrorCodeApiRateLimitExceeded]);
        });
      }
      return NO;
    }
    self.purchaseRequestWaiters[transactionID] = [NSMutableArray new];
    return YES;
  }
}

- (BOOL)deferPurchaseReplayIfThrottledForTransactionID:(NSString *)transactionID request:(NSURLRequest *)request {
  NSDate *deadline = [self purchaseReplayDeadlineForTransactionID:transactionID];
  if ([deadline timeIntervalSinceDate:[self purchaseRetryDate]] > 0) {
    NSString *owner = [self purchaseOwnerFromRequest:request];
    NSString *savedOwner = [self storedPurchaseOwnerForTransactionId:transactionID];
    if (owner == savedOwner || [owner isEqualToString:savedOwner]) {
      [self scheduleDeferredPurchaseReplayForTransactionID:transactionID owner:owner deadline:deadline];
    }
    return YES;
  }
  if (deadline) {
    [self storePurchaseReplayDeadline:nil forTransactionID:transactionID];
  }
  return NO;
}

- (NSDate *)purchaseRetryDate {
  return [NSDate date];
}

- (NSDictionary *)purchaseReplayDeadlines {
  id stored = [self.localStorage loadObjectForKey:kStoredPurchaseRetryDeadlines];
  return [stored isKindOfClass:NSDictionary.class] ? stored : @{};
}

- (NSDate *)purchaseReplayDeadlineForTransactionID:(NSString *)transactionID {
  id deadline = [self purchaseReplayDeadlines][transactionID];
  return [deadline isKindOfClass:NSDate.class] ? deadline : nil;
}

- (void)storePurchaseReplayDeadline:(NSDate *)deadline forTransactionID:(NSString *)transactionID {
  NSMutableDictionary *deadlines = [[self purchaseReplayDeadlines] mutableCopy];
  if (deadline || deadlines[transactionID]) {
    deadlines[transactionID] = deadline;
    [self.localStorage storeObject:deadlines.count > 0 ? [deadlines copy] : nil forKey:kStoredPurchaseRetryDeadlines];
  }
}

- (void)scheduleDeferredPurchaseReplayForTransactionID:(NSString *)transactionID owner:(NSString *)owner deadline:(NSDate *)deadline {
  if ([self.scheduledPurchaseReplayDeadlines[transactionID] isEqualToDate:deadline]) {
    return;
  }
  self.scheduledPurchaseReplayDeadlines[transactionID] = deadline;
  NSTimeInterval remaining = [deadline timeIntervalSinceDate:[self purchaseRetryDate]];
  __weak QNAPIClient *weakSelf = self;
  [self schedulePurchaseRetry:^{
    QNAPIClient *client = weakSelf;
    NSURLRequest *pending;
    @synchronized (client) {
      pending = [client storedPurchasesRequests][transactionID];
      NSString *pendingOwner = [client purchaseOwnerFromRequest:pending];
      if (![client.scheduledPurchaseReplayDeadlines[transactionID] isEqualToDate:deadline] ||
          ![pending isKindOfClass:NSURLRequest.class] || (pendingOwner != owner && ![pendingOwner isEqualToString:owner]) ||
          ![client purchaseOwner:pendingOwner agreesWithOwnershipForTransactionID:transactionID]) {
        return;
      }
      [client.scheduledPurchaseReplayDeadlines removeObjectForKey:transactionID];
      if (client.purchaseRequestWaiters[transactionID] ||
          ![[client purchaseReplayDeadlineForTransactionID:transactionID] isEqualToDate:deadline]) {
        return;
      }
      if ([deadline timeIntervalSinceDate:[client purchaseRetryDate]] > 0) {
        [client scheduleDeferredPurchaseReplayForTransactionID:transactionID owner:owner deadline:deadline];
        return;
      }
      [client storePurchaseReplayDeadline:nil forTransactionID:transactionID];
      client.purchaseRequestWaiters[transactionID] = [NSMutableArray new];
      client.replayingStoredPurchases[transactionID] = pending;
    }
    [client sendStoredPurchase:pending transactionID:transactionID attemptedReceipts:nil allowsRateLimitRetry:NO completion:nil];
  } afterDelay:MAX(1, MIN(remaining, kMaximumPurchaseReplayTimerDelay))];
}

- (void)processStorePurchasesRequests {
  NSMutableDictionary<NSString *, NSURLRequest *> *requestsToReplay = [NSMutableDictionary new];
  @synchronized (self) {
    NSDictionary *storedRequests = [self storedPurchasesRequests];
    for (NSString *transactionID in storedRequests) {
      NSURLRequest *request = storedRequests[transactionID];
      if ([request isKindOfClass:NSURLRequest.class] && !self.purchaseRequestWaiters[transactionID] &&
          [self purchaseOwner:[self purchaseOwnerFromRequest:request] agreesWithOwnershipForTransactionID:transactionID] &&
          ![self deferPurchaseReplayIfThrottledForTransactionID:transactionID request:request]) {
        requestsToReplay[transactionID] = request;
        self.purchaseRequestWaiters[transactionID] = [NSMutableArray new];
        self.replayingStoredPurchases[transactionID] = request;
      }
    }
  }
  for (NSString *transactionID in requestsToReplay) {
    [self sendStoredPurchase:requestsToReplay[transactionID] transactionID:transactionID
           attemptedReceipts:nil allowsRateLimitRetry:YES completion:nil];
  }
}

- (void)sendLivePurchase:(NSURLRequest *)request transactionID:(NSString *)transactionID
               completion:(QNAPIClientDictCompletionHandler)completion {
  if (![self purchaseOwner:[self purchaseOwnerFromRequest:request] agreesWithOwnershipForTransactionID:transactionID]) {
    NSError *error = [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorCancelled userInfo:nil];
    [self completePurchaseRequestForTransactionID:transactionID response:nil error:error completion:completion];
    return;
  }
  [self processDictRequest:request completion:^(NSDictionary *response, NSError *error) {
    [self finishSentPurchase:request transactionID:transactionID response:response error:error
          attemptedReceipts:nil allowsRateLimitRetry:YES completion:completion];
  }];
}

- (void)sendStoredPurchase:(NSURLRequest *)request transactionID:(NSString *)transactionID
         attemptedReceipts:(NSMutableSet<NSString *> *)attemptedReceipts allowsRateLimitRetry:(BOOL)allowsRateLimitRetry
                completion:(QNAPIClientDictCompletionHandler)completion {
  if (![self purchaseOwner:[self purchaseOwnerFromRequest:request] agreesWithOwnershipForTransactionID:transactionID]) {
    NSError *error = [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorCancelled userInfo:nil];
    [self completePurchaseRequestForTransactionID:transactionID response:nil error:error completion:completion];
    return;
  }
  [self dataTaskWithRequest:request completion:^(id response, NSError *error) {
    NSDictionary *result = [response isKindOfClass:NSDictionary.class] ? response : nil;
    [self finishSentPurchase:request transactionID:transactionID response:result error:error
          attemptedReceipts:attemptedReceipts allowsRateLimitRetry:allowsRateLimitRetry completion:completion];
  }];
}

- (void)finishSentPurchase:(NSURLRequest *)request transactionID:(NSString *)transactionID
                  response:(NSDictionary *)response error:(NSError *)error attemptedReceipts:(NSMutableSet<NSString *> *)attemptedReceipts
      allowsRateLimitRetry:(BOOL)allowsRateLimitRetry
                completion:(QNAPIClientDictCompletionHandler)completion {
  NSString *owner = [self purchaseOwnerFromRequest:request];
  BOOL serverAccepted = !error && [self purchaseResponse:response acknowledgesOwner:owner];
  BOOL ownershipAgrees = [self purchaseOwner:owner agreesWithOwnershipForTransactionID:transactionID];
  BOOL accepted = serverAccepted && ownershipAgrees;
  BOOL acknowledgedOwner = accepted && transactionID.length > 0;
  BOOL acknowledgedReplay = acknowledgedOwner && !completion;
  BOOL terminal = owner.length > 0 && error && ![QNUtils shouldPurchaseRequestBeRetried:error] &&
    ![error.userInfo[kPurchaseRetryRetainedErrorKey] boolValue];
  BOOL keptAnotherReceipt = NO;
  NSURLRequest *followUp;
  NSURLRequest *rateLimited;
  NSTimeInterval retryDelay = [error.userInfo[kPurchaseRetryDelay] doubleValue];
  NSArray<QNAPIClientDictCompletionHandler> *waiters;
  @synchronized (self) {
    if (serverAccepted && !ownershipAgrees && transactionID.length > 0 &&
        ![self acknowledgedPurchaseOwnerForTransactionID:transactionID]) {
      // Preserve a conflicting server acknowledgement so the SDK cannot submit a second claim.
      [self storeAcknowledgedPurchaseOwner:owner transactionID:transactionID];
    }
    if (terminal && ownershipAgrees && transactionID.length > 0) {
      keptAnotherReceipt = [self discardTerminalPurchaseReceipt:request transactionID:transactionID];
    }
    if (!accepted && ownershipAgrees && transactionID.length > 0 && error.code != QONErrorCodeApiRateLimitExceeded &&
        ![QNUtils isAuthorizationError:error]) {
      attemptedReceipts = attemptedReceipts ?: [NSMutableSet new];
      followUp = [self nextPurchaseReceiptAfterRequest:request transactionID:transactionID attemptedReceipts:attemptedReceipts
                                     allowLegacyReceipt:![QNUtils isConnectionError:error]];
    }
    if (followUp) {
      self.replayingStoredPurchases[transactionID] = followUp;
    } else {
      if (accepted) {
        self.storedPurchaseRetryDelay = 0;
        if (acknowledgedOwner) {
          [self storeAcknowledgedPurchaseOwner:owner transactionID:transactionID];
          NSDictionary *conflicts = [self conflictingPurchaseRequests];
          if (conflicts[transactionID]) {
            NSMutableDictionary *remaining = [conflicts mutableCopy];
            [remaining removeObjectForKey:transactionID];
            [self storeConflictingPurchaseRequests:remaining];
          }
        }
        [self removeStoredPurchaseRequest:request transactionId:transactionID];
      }
      if (transactionID.length > 0 && retryDelay > 0) {
        rateLimited = [self storedPurchasesRequests][transactionID];
        NSString *savedOwner = [self purchaseOwnerFromRequest:rateLimited];
        if ([rateLimited isKindOfClass:NSURLRequest.class] && (owner == savedOwner || [owner isEqualToString:savedOwner])) {
          NSDate *now = [self purchaseRetryDate];
          NSTimeInterval latestDate = [NSDate.distantFuture timeIntervalSinceDate:now];
          NSDate *deadline = [now dateByAddingTimeInterval:MIN(retryDelay, latestDate)];
          [self storePurchaseReplayDeadline:deadline forTransactionID:transactionID];
          if (!ownershipAgrees) {
            rateLimited = nil;
          } else if (allowsRateLimitRetry && retryDelay <= kMaximumAutomaticPurchaseRetryDelay) {
            // Keep the original callback through one bounded server-directed retry.
            self.replayingStoredPurchases[transactionID] = rateLimited;
          } else {
            [self scheduleDeferredPurchaseReplayForTransactionID:transactionID owner:owner deadline:deadline];
            rateLimited = nil;
          }
        } else {
          rateLimited = nil;
        }
      }
      if (!rateLimited) {
        waiters = [self takePurchaseWaitersForTransactionID:transactionID];
      }
    }
  }
  if (followUp) {
    [self sendStoredPurchase:followUp transactionID:transactionID
           attemptedReceipts:attemptedReceipts allowsRateLimitRetry:allowsRateLimitRetry completion:completion];
    return;
  }
  NSError *resultError = accepted || error ? error : [QONErrors errorWithQONErrorCode:QONErrorCodeResponseParsingFailed];
  if (keptAnotherReceipt) {
    NSMutableDictionary *userInfo = [resultError.userInfo mutableCopy] ?: [NSMutableDictionary new];
    userInfo[kPurchaseRetryRetainedErrorKey] = @YES;
    resultError = [NSError errorWithDomain:resultError.domain code:resultError.code userInfo:userInfo];
  }
  if (rateLimited) {
    __weak QNAPIClient *weakSelf = self;
    [self schedulePurchaseRetry:^{
      QNAPIClient *client = weakSelf;
      NSURLRequest *pending;
      @synchronized (client) {
        pending = [client storedPurchasesRequests][transactionID];
        NSString *pendingOwner = [client purchaseOwnerFromRequest:pending];
        if ([pending isKindOfClass:NSURLRequest.class] && (owner == pendingOwner || [owner isEqualToString:pendingOwner]) &&
            [client purchaseOwner:pendingOwner agreesWithOwnershipForTransactionID:transactionID]) {
          client.replayingStoredPurchases[transactionID] = pending;
        } else {
          pending = nil;
        }
      }
      if (pending) {
        [client sendStoredPurchase:pending transactionID:transactionID
               attemptedReceipts:attemptedReceipts allowsRateLimitRetry:NO completion:completion];
      } else {
        [client completePurchaseRequestForTransactionID:transactionID response:nil error:resultError completion:completion];
      }
    } afterDelay:retryDelay];
    return;
  }
  if (transactionID.length > 0 && ownershipAgrees && !retryDelay && [QNUtils shouldPurchaseRequestBeRetried:resultError]) {
    [self scheduleStoredPurchaseReplayStartingAfter:5];
  }
  if (completion) {
    completion(response, resultError);
  }
  // A joined caller did not initiate this request and cannot publish its access snapshot.
  NSDictionary *waiterResponse = accepted && waiters.count > 0 ? @{@"success": @YES, @"data": @{@"uid": owner}} : response;
  for (QNAPIClientDictCompletionHandler waiter in waiters) {
    waiter(waiterResponse, resultError);
  }
  if (acknowledgedReplay) {
    void (^acknowledged)(NSString *, NSString *) = self.storedPurchaseAcknowledged;
    if (acknowledged) {
      acknowledged(transactionID, owner);
    }
  }
}

- (NSURLRequest *)nextPurchaseReceiptAfterRequest:(NSURLRequest *)request transactionID:(NSString *)transactionID
                               attemptedReceipts:(NSMutableSet<NSString *> *)attemptedReceipts allowLegacyReceipt:(BOOL)allowLegacyReceipt {
  if ([self purchaseRequestHasReceipt:request]) {
    [attemptedReceipts addObject:[self requestBody:request][@"receipt"]];
  }
  NSURLRequest *pending = [self storedPurchasesRequests][transactionID];
  if ([self purchaseRequest:pending suppliesDifferentReceiptFrom:request] &&
      ![attemptedReceipts containsObject:[self requestBody:pending][@"receipt"]]) {
    return pending;
  }
  if (!allowLegacyReceipt) {
    return nil;
  }
  NSData *data = [self.localStorage loadObjectForKey:kStoredRequestsKey];
  id legacy = data.length ? [QNKeyedArchiver unarchiveObjectWithData:data] : nil;
  if (![legacy isKindOfClass:NSArray.class]) {
    return nil;
  }
  for (NSURLRequest *candidate in [self alternatePurchaseReceiptsInRequests:legacy forRequest:request].reverseObjectEnumerator) {
    if (![attemptedReceipts containsObject:[self requestBody:candidate][@"receipt"]]) {
      [self storeRequestForRetry:candidate transactionId:transactionID];
      return candidate;
    }
  }
  return nil;
}

- (void)schedulePurchaseRetry:(dispatch_block_t)retry afterDelay:(NSTimeInterval)delay {
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                 dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), retry);
}

- (NSArray<QNAPIClientDictCompletionHandler> *)takePurchaseWaitersForTransactionID:(NSString *)transactionID {
  if (transactionID.length == 0) {
    return nil;
  }
  @synchronized (self) {
    NSArray<QNAPIClientDictCompletionHandler> *waiters = self.purchaseRequestWaiters[transactionID];
    [self.purchaseRequestWaiters removeObjectForKey:transactionID];
    [self.replayingStoredPurchases removeObjectForKey:transactionID];
    return waiters;
  }
}

- (void)completePurchaseRequestForTransactionID:(NSString *)transactionID response:(NSDictionary *)response
                                          error:(NSError *)error completion:(QNAPIClientDictCompletionHandler)completion {
  NSArray<QNAPIClientDictCompletionHandler> *waiters = [self takePurchaseWaitersForTransactionID:transactionID];
  if (completion) {
    completion(response, error);
  }
  for (QNAPIClientDictCompletionHandler waiter in waiters) {
    waiter(response, error);
  }
}

- (void)sendCrashReport:(NSDictionary *)data completion:(QNAPIClientEmptyCompletionHandler)completion {
  NSDictionary *body = [self enrichSdkLogParameters:data];
  NSURLRequest *request = [self.requestBuilder makeSdkLogsRequestWithBody:body];
  NSMutableURLRequest *mutableRequest = [request mutableCopy];
  [mutableRequest setAllHTTPHeaderFields:@{
          @"Content-Type": @"application/json"
  }];

  [self processRequestWithoutResponse:mutableRequest completion:completion];
}

- (void)getPromotionalOfferForProduct:(QONProduct *)product
                             discount:(SKProductDiscount *)discount
                               userId:(NSString *)userId
                           identityId:(NSString *)identityId
                              receipt:(nullable NSString *)receipt
                           completion:(QNAPIClientDictCompletionHandler)completion {
  NSDictionary *body = [self.requestSerializer promotionalOfferInfoForProduct:product identityId:identityId receipt:receipt];
  
  NSURLRequest *request = [self.requestBuilder makePostPromotionalOfferRequestWithBody:body userId:userId offerId: discount.identifier];
  
  [self processDictRequest:request completion:completion];
}

- (void)loadRemoteConfig:(NSString * _Nullable)contextKey completion:(QNAPIClientDictCompletionHandler)completion {
  // The context key must participate in the hash (Android keys its limiter
  // on the context key): otherwise distinct-key loads share one bucket, and
  // a post-invalidation refetch burst across several context keys trips the
  // limiter with a nil-config error.
  [self.rateLimiter validateRateLimit:QONRateLimitedRequestTypeRemoteConfig
                                 hash:[[NSString stringWithFormat:@"%@|%@", self.userID ?: @"", contextKey ?: @""] hash]
                           completion:^(NSError *rateLimitError) {
    if (rateLimitError != nil) {
      completion(nil, rateLimitError);
      return;
    }

    NSURLRequest *request = [self.requestBuilder makeRemoteConfigRequestForUserId:self.userID contextKey:contextKey];

    return [self processDictRequest:request completion:completion];
  }];
}

- (void)loadRemoteConfigList:(QNAPIClientArrayCompletionHandler)completion {
  [self.rateLimiter validateRateLimit:QONRateLimitedRequestTypeRemoteConfigList
                                 hash:[self.userID hash]
                           completion:^(NSError *rateLimitError) {
    if (rateLimitError != nil) {
      completion(nil, rateLimitError);
      return;
    }

    NSURLRequest *request = [self.requestBuilder makeRemoteConfigListRequestForUserId:self.userID];

    return [self processArrayRequest:request completion:completion];
  }];
}

- (void)loadRemoteConfigListForContextKeys:(NSArray<NSString *> *)contextKeys
                    includeEmptyContextKey:(BOOL)includeEmptyContextKey
                                completion:(QNAPIClientArrayCompletionHandler)completion {
  [self.rateLimiter validateRateLimit:QONRateLimitedRequestTypeRemoteConfigList
                               params:@{@"contextKeys": contextKeys, @"userId": self.userID}
                           completion:^(NSError *rateLimitError) {
    if (rateLimitError != nil) {
      completion(nil, rateLimitError);
      return;
    }

    NSURLRequest *request = [self.requestBuilder makeRemoteConfigListRequestForUserId:self.userID contextKeys:contextKeys includeEmptyContextKey:includeEmptyContextKey];

    return [self processArrayRequest:request completion:completion];
  }];
}

- (void)attachUserToExperiment:(NSString *)experimentId groupId:(NSString *)groupId completion:(QNAPIClientEmptyCompletionHandler)completion {
  NSString *userID = self.userID;
  [self.rateLimiter validateRateLimit:QONRateLimitedRequestTypeAttachUserToExperiment
                                 hash:[[NSString stringWithFormat:@"%@%@%@", userID, experimentId, groupId] hash]
                           completion:^(NSError *rateLimitError) {
    if (rateLimitError != nil) {
      completion(rateLimitError);
      return;
    }

    NSURLRequest *request = [self.requestBuilder makeAttachUserToExperimentRequest:experimentId groupId:groupId userID:userID];

    [self processRequestWithoutResponse:request completion:completion];
  }];
}

- (void)detachUserFromExperiment:(NSString *)experimentId completion:(QNAPIClientEmptyCompletionHandler)completion {
  NSString *userID = self.userID;
  [self.rateLimiter validateRateLimit:QONRateLimitedRequestTypeDetachUserFromExperiment
                                 hash:[[NSString stringWithFormat:@"%@%@", userID, experimentId] hash]
                           completion:^(NSError *rateLimitError) {
    if (rateLimitError != nil) {
      completion(rateLimitError);
      return;
    }

    NSURLRequest *request = [self.requestBuilder makeDetachUserFromExperimentRequest:experimentId userID:userID];

    [self processRequestWithoutResponse:request completion:completion];
  }];
}

- (void)attachUserToRemoteConfiguration:(NSString *)remoteConfigurationId completion:(QNAPIClientEmptyCompletionHandler)completion {
  NSString *userID = self.userID;
  [self.rateLimiter validateRateLimit:QONRateLimitedRequestTypeAttachUserToRemoteConfiguration
                                 hash:[[NSString stringWithFormat:@"%@%@", userID, remoteConfigurationId] hash]
                           completion:^(NSError *rateLimitError) {
    if (rateLimitError != nil) {
      completion(rateLimitError);
      return;
    }

    NSURLRequest *request = [self.requestBuilder makeAttachUserToRemoteConfigurationRequest:remoteConfigurationId userID:userID];

    [self processRequestWithoutResponse:request completion:completion];
  }];
}

- (void)detachUserFromRemoteConfiguration:(NSString *)remoteConfigurationId completion:(QNAPIClientEmptyCompletionHandler)completion {
  NSString *userID = self.userID;
  [self.rateLimiter validateRateLimit:QONRateLimitedRequestTypeDetachUserFromRemoteConfiguration
                                 hash:[[NSString stringWithFormat:@"%@%@", userID, remoteConfigurationId] hash]
                           completion:^(NSError *rateLimitError) {
    if (rateLimitError != nil) {
      completion(rateLimitError);
      return;
    }

    NSURLRequest *request = [self.requestBuilder makeDetachUserFromRemoteConfigurationRequest:remoteConfigurationId userID:userID];

    [self processRequestWithoutResponse:request completion:completion];
  }];
}

// MARK: - Private

- (NSString *)obtainApiKey {
  return self.debug ? [NSString stringWithFormat:@"test_%@", self.apiKey] : self.apiKey;
}

- (NSDictionary *)enrichParameters:(NSDictionary *)parameters {
  return [self enrichParameters:parameters userID:_userID];
}

- (NSDictionary *)enrichParameters:(NSDictionary *)parameters userID:(NSString *)userID {
  NSDictionary *_parameters = parameters ?: @{};

  NSMutableDictionary *baseDict = [[NSMutableDictionary alloc] initWithDictionary:_parameters];
  baseDict[@"access_token"] = _apiKey;

  baseDict[@"q_uid"] = userID;
  baseDict[@"client_uid"] = userID;
  baseDict[@"version"] = self.version;
  baseDict[@"debug_mode"] = @(self.debug);

  return [baseDict copy];
}

- (NSDictionary *)enrichSdkLogParameters:(NSDictionary *)parameters {
  NSMutableDictionary *mutableParameters = [parameters mutableCopy] ?: [NSMutableDictionary new];

  NSString *platformVersion = [QNDevice current].osVersion;
  NSString *platform = [QNDevice current].osName;
  NSString *source = [[NSUserDefaults standardUserDefaults] stringForKey:keyQSource] ?: @"iOS";
  NSString *sourceVersion = [[NSUserDefaults standardUserDefaults] stringForKey:keyQSourceVersion] ?: self.version;
  
  NSMutableDictionary *device = [NSMutableDictionary new];
  
  device[@"platform"] = platform;
  device[@"platform_version"] = platformVersion;
  device[@"source"] = source;
  device[@"source_version"] = sourceVersion;
  device[@"project_key"] = [self obtainApiKey];
  device[@"uid"] = self.userID;

  mutableParameters[@"device"] = device;

  return [mutableParameters copy];
}

- (void)dataTaskWithRequest:(NSURLRequest *)request
                 completion:(QNAPIClientCommonCompletionHandler)completion {
  [self dataTaskWithRequest:request parseResponse:YES completion:completion];
}

- (void)dataTaskWithRequest:(NSURLRequest *)request
              parseResponse:(BOOL)parseResponse
                 completion:(QNAPIClientCommonCompletionHandler)completion {
  NSError *criticalError = self.criticalError;
  if (criticalError) {
    if (completion) {
      if ([self isPurchaseRequest:request]) {
        NSMutableDictionary *userInfo = [criticalError.userInfo mutableCopy];
        userInfo[kPurchaseRetryRetainedErrorKey] = @YES;
        criticalError = [NSError errorWithDomain:criticalError.domain code:criticalError.code userInfo:userInfo];
      }
      completion(nil, criticalError);
    }
    return;
  }
  
  [self dataTaskWithRequest:request tryCount:0 parseResponse:parseResponse completion:completion];
}

- (void)dataTaskWithRequest:(NSURLRequest *)request
                   tryCount:(NSInteger)tryCount
              parseResponse:(BOOL)parseResponse
                 completion:(QNAPIClientCommonCompletionHandler)completion {
  __block NSInteger doneTryCount = tryCount;

  request = [self.requestSerializer addTryCountToHeader:@(tryCount) request:request];
  
  __block __weak QNAPIClient *weakSelf = self;
  [[self.session dataTaskWithRequest:request completionHandler:^(id _Nullable data, NSURLResponse * _Nullable response, NSError * _Nullable error) {
    if (error) {
      BOOL isConnectionError = [QNUtils isConnectionError:error];
      if (isConnectionError) {
        if (doneTryCount < 3) {
          doneTryCount++;
          [weakSelf dataTaskWithRequest:request tryCount:doneTryCount parseResponse:parseResponse completion:completion];
          
          return;
        } else {
          [weakSelf storeRequestIfNeeded:request];
        }
      }

      if (completion) {
        completion(nil, error);
      }
      
      return;
    }
    
    if (!completion) {
      return;
    }
    
    NSError *criticalError = [weakSelf criticalErrorFromResponse:response];
    if (criticalError) {
      completion(nil, criticalError);
      return;
    }
    
    if ([response isKindOfClass:NSHTTPURLResponse.class] &&
        ((NSHTTPURLResponse *)response).statusCode == 429 && [weakSelf isPurchaseRequest:request]) {
      NSError *rateLimitError = [QONErrors errorWithQONErrorCode:QONErrorCodeApiRateLimitExceeded];
      NSMutableDictionary *userInfo = [rateLimitError.userInfo mutableCopy] ?: [NSMutableDictionary new];
      userInfo[kPurchaseRetryDelay] = @(QNPurchaseRetryDelay((NSHTTPURLResponse *)response));
      completion(nil, [NSError errorWithDomain:rateLimitError.domain code:rateLimitError.code userInfo:userInfo]);
      return;
    }
    NSError *responseError = [weakSelf internalErrorFromResponse:response];
    if (responseError) {
      completion(nil, responseError);
      return;
    }
    
    if ((!data || ![data isKindOfClass:NSData.class])) {
      completion(nil, [QONErrors internalErrorWithCode:QONErrorCodeFailedToReceiveData]);
      return;
    }

    NSError *jsonError;
    id dict = [NSJSONSerialization JSONObjectWithData:data options:kNilOptions error:&jsonError];

    if (jsonError.code == kUnableToParseEmptyDataDefaultCode && !parseResponse) {
      completion(nil, nil);
      return;
    }

    if ((jsonError.code || !dict)) {
      completion(nil, [QONErrors internalErrorWithCode:QONErrorCodeResponseParsingFailed]);
      return;
    }

    NSError *apiError = [weakSelf.errorsMapper errorFromRequestResult:dict];

    if (apiError) {
      QONVERSION_LOG(@"❌ SDK %@ request failed (error code %ld)", request.HTTPMethod, (long)apiError.code);
      completion(nil, apiError);
      return;
    }

    completion(dict, nil);
  }] resume];
}

- (NSError *)internalErrorFromResponse:(NSURLResponse *)response {
  if ([response isKindOfClass:[NSHTTPURLResponse class]]) {
    NSHTTPURLResponse *httpURLResponse = (NSHTTPURLResponse *)response;
    
    if (httpURLResponse.statusCode >= kInternalServerErrorFirstCode && httpURLResponse.statusCode <= kInternalServerErrorLastCode) {
      NSMutableDictionary *userInfo = [NSMutableDictionary new];
      userInfo[NSLocalizedDescriptionKey] = kInternalServerError;
      NSError *error = [NSError errorWithDomain:QonversionErrorDomain code:httpURLResponse.statusCode userInfo:userInfo];
      
      return error;
    }
  }
  
  return nil;
}

- (NSError *)criticalErrorFromResponse:(NSURLResponse *)response {
  if ([response isKindOfClass:[NSHTTPURLResponse class]]) {
    NSHTTPURLResponse *httpURLResponse = (NSHTTPURLResponse *)response;
    NSInteger statusCode = httpURLResponse.statusCode;
    
    if ([self.criticalErrorCodes containsObject:@(statusCode)]) {
      NSMutableDictionary *userInfo = [NSMutableDictionary new];
      userInfo[NSLocalizedDescriptionKey] = kAccessDeniedError;
      NSError *error = [NSError errorWithDomain:QonversionErrorDomain code:statusCode userInfo:userInfo];
      
      return error;
    }
  }
  
  return nil;
}

- (BOOL)purchaseRequest:(NSURLRequest *)request matches:(NSURLRequest *)other {
  return request == other || ([request isKindOfClass:NSURLRequest.class] && [request isEqual:other] &&
    (request.HTTPBody == other.HTTPBody || [request.HTTPBody isEqual:other.HTTPBody]) &&
    (request.allHTTPHeaderFields == other.allHTTPHeaderFields || [request.allHTTPHeaderFields isEqual:other.allHTTPHeaderFields]));
}

- (BOOL)discardTerminalPurchaseReceipt:(NSURLRequest *)request transactionID:(NSString *)transactionID {
  NSMutableDictionary *storedRequests = [[self storedPurchasesRequests] mutableCopy];
  NSData *legacyData = [self.localStorage loadObjectForKey:kStoredRequestsKey];
  id legacy = legacyData.length > 0 ? [QNKeyedArchiver unarchiveObjectWithData:legacyData] : nil;
  NSString *owner = [self purchaseOwnerFromRequest:request];
  id receipt = [self requestBody:request][@"receipt"];
  NSMutableArray<NSURLRequest *> *remaining = [NSMutableArray new];
  if ([legacy isKindOfClass:NSArray.class]) {
    for (NSURLRequest *candidate in legacy) {
      id candidateReceipt = [self requestBody:candidate][@"receipt"];
      NSString *candidateOwner = [self purchaseOwnerFromRequest:candidate];
      BOOL rejected = [transactionID isEqualToString:[self purchaseTransactionIDFromRequest:candidate]] &&
        (owner == candidateOwner || [owner isEqualToString:candidateOwner]) &&
        (receipt == candidateReceipt || [receipt isEqual:candidateReceipt]);
      if (!rejected) {
        [remaining addObject:candidate];
      }
    }
    if (remaining.count != [legacy count]) {
      NSData *updated = remaining.count ? [QNKeyedArchiver archivedDataWithObject:remaining] : nil;
      [self.localStorage storeObject:updated forKey:kStoredRequestsKey];
    }
  }
  NSURLRequest *pending = storedRequests[transactionID];
  if ([self purchaseRequest:pending matches:request]) {
    pending = [self alternatePurchaseReceiptsInRequests:remaining forRequest:request].firstObject;
    storedRequests[transactionID] = pending;
    [self storePurchaseRequests:storedRequests];
    if (!pending) {
      [self storePurchaseReplayDeadline:nil forTransactionID:transactionID];
      [self.scheduledPurchaseReplayDeadlines removeObjectForKey:transactionID];
    }
  }
  return [self purchaseRequest:pending suppliesDifferentReceiptFrom:request];
}

- (void)removeStoredPurchaseRequest:(NSURLRequest *)request transactionId:(NSString *)transactionId {
  if (transactionId.length == 0) {
    return;
  }
  @synchronized (self) {
    NSURLRequest *stored = [self storedPurchasesRequests][transactionId];
    if (stored && request && [self purchaseRequest:stored matches:request]) {
      [self removeStoredRequestForTransactionId:transactionId];
    }
  }
}

- (void)removeStoredRequestForTransactionId:(NSString *)transactionId {
  if (transactionId.length == 0) {
    return;
  }
  @synchronized (self) {
    NSMutableDictionary *storedRequests = [[self storedPurchasesRequests] mutableCopy];
    NSData *legacyData = [self.localStorage loadObjectForKey:kStoredRequestsKey];
    id legacyRequests = legacyData.length > 0 ? [QNKeyedArchiver unarchiveObjectWithData:legacyData] : nil;
    if ([legacyRequests isKindOfClass:NSArray.class]) {
      NSMutableArray *remaining = [NSMutableArray new];
      for (id request in legacyRequests) {
        if (![request isKindOfClass:NSURLRequest.class] ||
            ![[self purchaseTransactionIDFromRequest:request] isEqualToString:transactionId]) {
          [remaining addObject:request];
        }
      }
      if (remaining.count != [legacyRequests count]) {
        NSData *data = remaining.count > 0 ? [QNKeyedArchiver archivedDataWithObject:[remaining copy]] : nil;
        [self.localStorage storeObject:data forKey:kStoredRequestsKey];
      }
    }
    [storedRequests removeObjectForKey:transactionId];
    [self storePurchaseRequests:storedRequests];
    [self storePurchaseReplayDeadline:nil forTransactionID:transactionId];
    [self.scheduledPurchaseReplayDeadlines removeObjectForKey:transactionId];
  }
}

- (void)storePurchaseRequests:(NSDictionary *)requests {
  NSData *updatedStoredRequestsData = [QNKeyedArchiver archivedDataWithObject:[requests copy]];
  [self.localStorage storeObject:updatedStoredRequestsData forKey:kKeyQUserDefaultsStoredPurchasesRequests];
}

- (NSDictionary *)storedPurchasesRequests {
  NSData *storedRequestsData = [self.localStorage loadObjectForKey:kKeyQUserDefaultsStoredPurchasesRequests];
  NSDictionary *unarchivedData = [QNKeyedArchiver unarchiveObjectWithData:storedRequestsData] ?: @{};
  if (![unarchivedData isKindOfClass:[NSDictionary class]]) {
    unarchivedData = @{};
  }
  
  return unarchivedData;
}

- (void)retainConflictingPurchaseRequests:(NSArray<NSURLRequest *> *)candidates forTransactionID:(NSString *)transactionID
                                    owner:(NSString *)owner inArchive:(NSMutableDictionary *)archive {
  if (!owner) {
    return;
  }
  id previouslyRetained = archive[transactionID];
  NSMutableArray<NSURLRequest *> *retained = [previouslyRetained isKindOfClass:NSArray.class] ?
    [previouslyRetained mutableCopy] : [NSMutableArray new];
  for (NSURLRequest *candidate in candidates) {
    NSString *candidateOwner = [self purchaseOwnerFromRequest:candidate];
    if (!candidateOwner || [owner isEqualToString:candidateOwner]) {
      continue;
    }
    NSUInteger match = [retained indexOfObjectPassingTest:^BOOL(NSURLRequest *stored, NSUInteger index, BOOL *stop) {
      return [self purchaseRequest:stored matches:candidate];
    }];
    if (match == NSNotFound) {
      [retained addObject:candidate];
    }
  }
  if (retained.count > 0) {
    archive[transactionID] = retained;
  }
}

- (NSDictionary *)conflictingPurchaseRequests {
  id saved = [QNKeyedArchiver unarchiveObjectWithData:[self.localStorage loadObjectForKey:kConflictingPurchaseRequests]];
  return [saved isKindOfClass:NSDictionary.class] ? saved : @{};
}

- (void)storeConflictingPurchaseRequests:(NSDictionary *)requests {
  NSData *data = requests.count > 0 ? [QNKeyedArchiver archivedDataWithObject:[requests copy]] : nil;
  [self.localStorage storeObject:data forKey:kConflictingPurchaseRequests];
}

- (void)separateLegacyPurchaseRequestsForTransactionID:(NSString *)transactionID owner:(NSString *)owner {
  id saved = [QNKeyedArchiver unarchiveObjectWithData:[self.localStorage loadObjectForKey:kStoredRequestsKey]];
  if (![saved isKindOfClass:NSArray.class]) {
    return;
  }
  NSMutableArray *remaining = [NSMutableArray new];
  NSMutableArray<NSURLRequest *> *conflicts = [NSMutableArray new];
  for (id request in saved) {
    NSString *requestOwner = [self purchaseOwnerFromRequest:request];
    if (requestOwner && ![owner isEqualToString:requestOwner] &&
        [transactionID isEqualToString:[self purchaseTransactionIDFromRequest:request]]) {
      [conflicts addObject:request];
    } else {
      [remaining addObject:request];
    }
  }
  if (conflicts.count > 0) {
    NSMutableDictionary *archive = [[self conflictingPurchaseRequests] mutableCopy];
    [self retainConflictingPurchaseRequests:conflicts forTransactionID:transactionID owner:owner inArchive:archive];
    [self storeConflictingPurchaseRequests:archive];
    NSData *data = remaining.count > 0 ? [QNKeyedArchiver archivedDataWithObject:remaining] : nil;
    [self.localStorage storeObject:data forKey:kStoredRequestsKey];
  }
}

- (NSString *)recordedPurchaseOwnerForTransactionID:(NSString *)transactionID {
  if (!transactionID.length) {
    return nil;
  }
  id records = [self.localStorage loadObjectForKey:kStoreKitTransactionOwners];
  id owner = [records isKindOfClass:NSDictionary.class] ? records[transactionID] : nil;
  return [owner isKindOfClass:NSString.class] && [owner length] > 0 ? owner : nil;
}

- (BOOL)purchaseOwner:(NSString *)owner agreesWithOwnershipForTransactionID:(NSString *)transactionID {
  NSString *recorded = [self recordedPurchaseOwnerForTransactionID:transactionID];
  NSString *acknowledged = [self acknowledgedPurchaseOwnerForTransactionID:transactionID];
  return (!recorded || [recorded isEqualToString:owner]) && (!acknowledged || [acknowledged isEqualToString:owner]);
}

- (NSDictionary *)acknowledgedPurchaseOwners {
  id saved = [self.localStorage loadObjectForKey:kAcknowledgedPurchaseOwners];
  return [saved isKindOfClass:NSDictionary.class] ? saved : @{};
}

- (NSString *)acknowledgedPurchaseOwnerForTransactionID:(NSString *)transactionID {
  if (transactionID.length == 0) {
    return nil;
  }
  @synchronized (self) {
    id owner = [self acknowledgedPurchaseOwners][transactionID];
    return [owner isKindOfClass:NSString.class] && [owner length] > 0 ? owner : nil;
  }
}

- (void)storeAcknowledgedPurchaseOwner:(NSString *)owner transactionID:(NSString *)transactionID {
  @synchronized (self) {
    NSMutableDictionary *owners = [[self acknowledgedPurchaseOwners] mutableCopy];
    if (owner || owners[transactionID]) {
      owners[transactionID] = owner;
      [self.localStorage storeObject:owners.count > 0 ? [owners copy] : nil forKey:kAcknowledgedPurchaseOwners];
    }
  }
}

- (void)removeAcknowledgedPurchaseOwnerForTransactionID:(NSString *)transactionID {
  if (transactionID.length > 0) {
    [self storeAcknowledgedPurchaseOwner:nil transactionID:transactionID];
  }
}

- (NSString *)storedPurchaseOwnerForTransactionId:(NSString *)transactionId {
  if (!transactionId.length) {
    return nil;
  }
  @synchronized (self) {
    NSString *replayOwner = [self purchaseOwnerFromRequest:self.replayingStoredPurchases[transactionId]];
    if (replayOwner) {
      return replayOwner;
    }
    NSString *keyedOwner = [self purchaseOwnerFromRequest:[self storedPurchasesRequests][transactionId]];
    NSString *legacyOwner = [self purchaseOwnerFromRequest:[self legacyPurchaseRequestForTransactionId:transactionId]];
    NSString *confirmedOwner = [self acknowledgedPurchaseOwnerForTransactionID:transactionId];
    return [confirmedOwner isEqualToString:keyedOwner] ? keyedOwner : legacyOwner ?: keyedOwner;
  }
}

- (NSURLRequest *)legacyPurchaseRequestForTransactionId:(NSString *)transactionId {
  NSData *data = [self.localStorage loadObjectForKey:kStoredRequestsKey];
  id requests = data.length ? [QNKeyedArchiver unarchiveObjectWithData:data] : nil;
  NSURLRequest *selected;
  if ([requests isKindOfClass:NSArray.class]) {
    for (NSURLRequest *request in requests) {
      if ([request isKindOfClass:NSURLRequest.class] &&
          [[self purchaseTransactionIDFromRequest:request] isEqualToString:transactionId] &&
          [self purchaseOwnerFromRequest:request]) {
        selected = [self legacyPurchaseRequest:selected adding:request];
        if ([self purchaseRequestHasReceipt:selected]) {
          break;
        }
      }
    }
  }
  return selected;
}

- (NSURLRequest *)legacyPurchaseRequest:(NSURLRequest *)selected adding:(NSURLRequest *)candidate {
  NSString *owner = [self purchaseOwnerFromRequest:selected];
  NSString *candidateOwner = [self purchaseOwnerFromRequest:candidate];
  // Keep the first known owner. An earlier row can have no receipt.
  BOOL suppliesMissingReceipt = [owner isEqualToString:candidateOwner] &&
    ![self purchaseRequestHasReceipt:selected] && [self purchaseRequestHasReceipt:candidate];
  return !selected || (candidateOwner && !owner) || suppliesMissingReceipt ? candidate : selected;
}

- (BOOL)purchaseRequestHasReceipt:(NSURLRequest *)request {
  id receipt = [request isKindOfClass:NSURLRequest.class] ? [self requestBody:request][@"receipt"] : nil;
  return [receipt isKindOfClass:NSString.class] && [receipt length] > 0;
}

- (NSString *)purchaseOwnerFromRequest:(NSURLRequest *)request {
  id owner = [request isKindOfClass:NSURLRequest.class] ? [self requestBody:request][@"q_uid"] : nil;
  return [owner isKindOfClass:NSString.class] && [owner length] > 0 ? owner : nil;
}

- (void)storeRequestForRetry:(NSURLRequest *)request transactionId:(NSString *)transactionId {
  if (!request || !transactionId.length) {
    return;
  }
  @synchronized (self) {
    NSURLRequest *legacy = [self legacyPurchaseRequestForTransactionId:transactionId];
    NSMutableDictionary *storedRequests = [[self storedPurchasesRequests] mutableCopy];
    NSURLRequest *stored = storedRequests[transactionId];
    NSString *owner = [self purchaseOwnerFromRequest:request];
    NSString *storedOwner = [self purchaseOwnerFromRequest:stored];
    NSString *legacyOwner = [self purchaseOwnerFromRequest:legacy];
    NSString *existingOwner = [self recordedPurchaseOwnerForTransactionID:transactionId] ?: legacyOwner ?: storedOwner;
    if (![self purchaseOwner:owner agreesWithOwnershipForTransactionID:transactionId] ||
        (existingOwner && ![existingOwner isEqualToString:owner])) {
      return;
    }
    if (![self purchaseRequestHasReceipt:request]) {
      if ([storedOwner isEqualToString:owner] && [self purchaseRequestHasReceipt:stored]) {
        return;
      }
      if ([owner isEqualToString:legacyOwner] && [self purchaseRequestHasReceipt:legacy]) {
        request = legacy;
      }
    }
    if (storedOwner && ![storedOwner isEqualToString:owner]) {
      NSMutableDictionary *conflicts = [[self conflictingPurchaseRequests] mutableCopy];
      [self retainConflictingPurchaseRequests:@[stored] forTransactionID:transactionId owner:owner inArchive:conflicts];
      [self storeConflictingPurchaseRequests:conflicts];
    }
    if ([self purchaseRequest:stored suppliesDifferentReceiptFrom:request]) {
      NSData *legacyData = [self.localStorage loadObjectForKey:kStoredRequestsKey];
      id unarchived = legacyData.length > 0 ? [QNKeyedArchiver unarchiveObjectWithData:legacyData] : nil;
      NSArray *alternateRequests = [unarchived isKindOfClass:NSArray.class] ? unarchived : @[];
      if ([alternateRequests indexOfObjectPassingTest:^BOOL(id existing, NSUInteger index, BOOL *stop) {
        return [self purchaseRequest:existing matches:stored];
      }] == NSNotFound) {
        NSArray *retained = [alternateRequests arrayByAddingObject:stored];
        [self.localStorage storeObject:[QNKeyedArchiver archivedDataWithObject:retained] forKey:kStoredRequestsKey];
      }
    }
    storedRequests[transactionId] = request;
    [self storePurchaseRequests:storedRequests];
  }
}

- (void)storeRequestIfNeeded:(NSURLRequest *)request {
  NSString *transactionID = [self purchaseTransactionIDFromRequest:request];
  if (transactionID) {
    [self keepPurchaseRequestIfNotStored:request transactionID:transactionID];
    return;
  }
  NSURLComponents *components = [NSURLComponents componentsWithString:request.URL.absoluteString];
  NSString *requestString = [components.path stringByReplacingOccurrencesOfString:@"/" withString:@"" options:NSCaseInsensitiveSearch range:(NSRange){0, 1}];
  if ([self.retriableRequests containsObject:requestString]) {
    @synchronized (self) {
      NSData *storedRequestsData = [self.localStorage loadObjectForKey:kStoredRequestsKey];
      id unarchivedData = [QNKeyedArchiver unarchiveObjectWithData:storedRequestsData];
      NSMutableArray *storedRequests = [unarchivedData isKindOfClass:NSArray.class] ? [unarchivedData mutableCopy] : [NSMutableArray new];
      [storedRequests addObject:request];
      NSData *updatedStoredRequestsData = [QNKeyedArchiver archivedDataWithObject:[storedRequests copy]];
      [self.localStorage storeObject:updatedStoredRequestsData forKey:kStoredRequestsKey];
    }
  }
}

- (void)scheduleStoredPurchaseReplayStartingAfter:(NSTimeInterval)delay {
  @synchronized (self) {
    if (self.storedPurchaseReplayScheduled || ![self storedPurchasesRequests].count) {
      return;
    }
    self.storedPurchaseReplayScheduled = YES;
    self.storedPurchaseRetryDelay = MAX(delay, MIN(self.storedPurchaseRetryDelay * 2, 60));
    __weak QNAPIClient *weakSelf = self;
    [self scheduleStoredPurchaseRetry:^{
      QNAPIClient *client = weakSelf;
      @synchronized (client) {
        client.storedPurchaseReplayScheduled = NO;
      }
      [client processStorePurchasesRequests];
    } afterDelay:self.storedPurchaseRetryDelay];
  }
}

- (void)scheduleStoredPurchaseRetry:(dispatch_block_t)retry afterDelay:(NSTimeInterval)delay {
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), retry);
}

- (void)keepPurchaseRequestIfNotStored:(NSURLRequest *)request transactionID:(NSString *)transactionID {
  @synchronized (self) {
    if (![self storedPurchasesRequests][transactionID]) {
      [self storeRequestForRetry:request transactionId:transactionID];
    }
  }
}

- (BOOL)isPurchaseRequest:(NSURLRequest *)request {
  return [request isKindOfClass:NSURLRequest.class] &&
    [request.URL.path hasSuffix:[@"/" stringByAppendingString:kPurchaseEndpoint]];
}

- (NSString *)purchaseTransactionIDFromRequest:(NSURLRequest *)request {
  if (![self isPurchaseRequest:request]) {
    return nil;
  }
  id purchase = [self requestBody:request][@"purchase"];
  id transactionID = [purchase isKindOfClass:NSDictionary.class] ? purchase[@"transaction_id"] : nil;
  return [transactionID isKindOfClass:NSString.class] && [transactionID length] > 0 ? transactionID : nil;
}

- (NSDictionary *)requestBody:(NSURLRequest *)request {
  if (![request isKindOfClass:NSURLRequest.class]) {
    return nil;
  }
  NSData *body = request.HTTPBody;
  id object = body ? [NSJSONSerialization JSONObjectWithData:body options:0 error:nil] : nil;
  return [object isKindOfClass:NSDictionary.class] ? object : nil;
}

@end
