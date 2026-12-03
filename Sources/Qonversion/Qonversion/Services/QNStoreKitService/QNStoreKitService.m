#import "QNStoreKitService.h"
#import "QNUtils.h"
#import "QNUserInfo.h"
#import "QONPromotionalOffer.h"
#import "QONPurchaseOptions.h"

static const NSTimeInterval kProductLookupRetryDelay = 1;

@interface QNStoreKitService() <SKPaymentTransactionObserver, SKProductsRequestDelegate>

// Use SKProduct.productIdentifier as hash for fast access to entities
@property (nonatomic, strong, readonly) NSMutableDictionary<NSString *, NSArray<SKPaymentTransaction *> *> *processingTransactions;
@property (nonatomic, strong, readonly) NSMutableDictionary<NSString *, SKProductsRequest *> *productRequests;
@property (nonatomic, strong, readonly) NSMutableSet<NSString *> *retriedProductLookups;
@property (nonatomic, strong, readonly) NSMutableDictionary<NSString *, SKProduct *> *products;
@property (nonatomic, strong, readonly) NSMutableArray<QNStoreKitServiceReceiptFetchCompletionHandler> *receiptRefreshCompletionHandlers;
@property (nonatomic, copy) NSString *purchasingCurrently;
@property (nonatomic, assign) BOOL isProductsLoaded;

@property (nonatomic, strong) SKProductsRequest *productsRequest;
@property (nonatomic, strong) SKReceiptRefreshRequest *receiptRefreshRequest;

@end

@implementation QNStoreKitService

- (void)loadProducts:(NSSet <NSString *> *)products {
  SKProductsRequest *request = [SKProductsRequest.alloc initWithProductIdentifiers:products];
  request.delegate = self;
  self.productsRequest = request;
  [request start];
}

- (instancetype)init {
  return [self initWithDelegate:nil];
}

- (instancetype)initWithDelegate:(id<QNStoreKitServiceDelegate>)delegate {
  self = [super init];
  if (self) {
    _delegate = delegate;
    _processingTransactions = [NSMutableDictionary new];
    _productRequests = [NSMutableDictionary new];
    _retriedProductLookups = [NSMutableSet new];
    _products = [NSMutableDictionary new];
    _receiptRefreshCompletionHandlers = [NSMutableArray new];
    
    _purchasingCurrently = nil;
    _isProductsLoaded = NO;
    [[SKPaymentQueue defaultQueue] addTransactionObserver:self];
  }
  return self;
}

- (SKProduct *)purchase:(NSString *)productID options:(QONPurchaseOptions * _Nullable)options identityId:(NSString *)identityId {
  SKProduct *skProduct = [self productAt:productID];
  
  if (skProduct) {
    [self purchaseProduct:skProduct options:options identityId:identityId];
    
    return skProduct;
  } else {
    return nil;
  }
}

- (SKPaymentTransaction *)unfinishedPaymentForProduct:(NSString *)productID {
  SKPaymentTransaction *pending = nil;
  for (SKPaymentTransaction *transaction in [SKPaymentQueue defaultQueue].transactions) {
    if (![productID isEqualToString:transaction.payment.productIdentifier]) {
      continue;
    }
    SKPaymentTransactionState state = transaction.transactionState;
    if (state == SKPaymentTransactionStatePurchased) {
      return transaction;
    }
    if (!pending && (state == SKPaymentTransactionStatePurchasing || state == SKPaymentTransactionStateDeferred)) {
      pending = transaction;
    }
  }
  return pending;
}

- (SKPaymentTransaction *)unfinishedTransactionWithID:(NSString *)transactionID {
  for (SKPaymentTransaction *transaction in [SKPaymentQueue defaultQueue].transactions) {
    if ((transaction.transactionState == SKPaymentTransactionStatePurchased ||
         transaction.transactionState == SKPaymentTransactionStateRestored) &&
        [transactionID isEqualToString:transaction.transactionIdentifier]) {
      return transaction;
    }
  }
  return nil;
}

- (void)resumeUnfinishedTransaction:(SKPaymentTransaction *)transaction {
  NSString *productID = transaction.payment.productIdentifier;
  @synchronized (self) {
    if (!self.productRequests[productID]) {
      [self.retriedProductLookups removeObject:productID];
    }
  }
  [self handleTransaction:transaction];
}

- (void)purchaseProduct:(SKProduct *)product options:(QONPurchaseOptions * _Nullable)options identityId:(NSString *)identityId {
  SKMutablePayment *payment = [SKMutablePayment paymentWithProduct:product];
  
  if (options.quantity > 1) {
    payment.quantity = options.quantity;
  }
  
  if (@available(iOS 12.2, macOS 10.14.4, watchOS 6.2, visionOS 1.0, tvOS 12.2, *)) {
    if (options.promoOffer) {
      payment.paymentDiscount = options.promoOffer.paymentDiscount;
    }
  }
  
  payment.applicationUsername = identityId;
  [self enqueuePayment:payment forProduct:product queue:[SKPaymentQueue defaultQueue]];
}

- (void)enqueuePayment:(SKPayment *)payment forProduct:(SKProduct *)product queue:(SKPaymentQueue *)queue {
  if (!NSThread.isMainThread) {
    dispatch_async(dispatch_get_main_queue(), ^{
      [self enqueuePayment:payment forProduct:product queue:queue];
    });
    return;
  }
  @synchronized (self) {
    self->_purchasingCurrently = product.productIdentifier;
  }
  [self cacheProductAndProcessWaitingTransactions:product];
  [queue addPayment:[payment copy]];
}

- (void)presentCodeRedemptionSheet {
#if TARGET_OS_IOS || TARGET_OS_VISION
  if (@available(iOS 14.0, *)) {
    [[SKPaymentQueue defaultQueue] presentCodeRedemptionSheet];
  }
#endif
}

- (void)restore {
  [[SKPaymentQueue defaultQueue] restoreCompletedTransactions];
}

- (nullable SKProduct *)productAt:(NSString *)productID {
  @synchronized (self) {
    return self.products[productID];
  }
}

- (NSArray<SKProduct *> *)getLoadedProducts {
  @synchronized (self) {
    return self.isProductsLoaded ? self.products.allValues : @[];
  }
}

- (void)fetchReceipt:(QNStoreKitServiceReceiptFetchCompletionHandler)completion {
  @synchronized(self) {
    [self.receiptRefreshCompletionHandlers addObject:[completion copy]];
    if (!self.receiptRefreshRequest) {
      [self startReceiptRefreshRequest];
    }
  }
}

- (void)receipt:(QNStoreKitServiceReceiptFetchWithReceiptCompletionHandler)completion {
  NSString *receipt = [self receipt];
  if (receipt.length > 0) {
    completion(receipt);
  } else {
    QONVERSION_LOG(@"❎ Try to fetch user receipt...");
    [self refreshReceipt:completion];
  }
}

- (void)refreshReceipt:(QNStoreKitServiceReceiptFetchWithReceiptCompletionHandler)completion {
  [self fetchReceipt:^{
    NSString *newReceipt = [self receipt];
    if (newReceipt == nil || newReceipt.length == 0) {
      QONVERSION_LOG(@"⚠️ Receipt not found");
    } else {
      QONVERSION_LOG(@"✅ Receipt was fetched");
    }
    completion(newReceipt ?: @"");
  }];
}

- (nullable NSString *)receipt {
  NSURL *receiptURL = QNUserInfo.bundle.appStoreReceiptURL;
  
  if (!receiptURL) {
    return nil;
  }
  
  NSData *receiptData = [NSData dataWithContentsOfURL:receiptURL];
  
  if (!receiptData) {
    NSURL *url = [NSBundle mainBundle].appStoreReceiptURL;
    receiptData = [NSData dataWithContentsOfURL:url];
    
    if (!receiptData) {
      return nil;
    }
  }
  
  return [receiptData base64EncodedStringWithOptions:0];
}

// MARK: - SKPaymentTransactionObserver

- (void)paymentQueueRestoreCompletedTransactionsFinished:(SKPaymentQueue *)queue {
  if ([self.delegate respondsToSelector:@selector(handleRestoreCompletedTransactionsFinished)]) {
    [self.delegate handleRestoreCompletedTransactionsFinished];
  }
}

#if (TARGET_OS_IOS && !TARGET_OS_MACCATALYST) || TARGET_OS_TV || TARGET_OS_VISION
- (BOOL)paymentQueue:(SKPaymentQueue *)queue shouldAddStorePayment:(SKPayment *)payment forProduct:(SKProduct *)product {
  return [self.delegate paymentQueue:queue shouldAddStorePayment:payment forProduct:product];
}
#endif

- (void)paymentQueue:(SKPaymentQueue *)queue restoreCompletedTransactionsFailedWithError:(NSError *)error {
  if ([self.delegate respondsToSelector:@selector(handleRestoreCompletedTransactionsFailed:)]) {
    [self.delegate handleRestoreCompletedTransactionsFailed:error];
  }
}

- (void)paymentQueue:(SKPaymentQueue *)queue removedTransactions:(NSArray<SKPaymentTransaction *> *)transactions {
  NSMutableSet<NSString *> *removedIDs = [NSMutableSet new];
  for (SKPaymentTransaction *transaction in transactions) {
    if (transaction.transactionIdentifier.length > 0) {
      [removedIDs addObject:transaction.transactionIdentifier];
    }
  }
  NSMutableArray<SKPaymentTransaction *> *discarded = [NSMutableArray new];
  @synchronized (self) {
    for (NSString *productID in self.processingTransactions.allKeys) {
      NSArray<SKPaymentTransaction *> *pending = self.processingTransactions[productID];
      NSMutableArray<SKPaymentTransaction *> *kept = [NSMutableArray new];
      for (SKPaymentTransaction *transaction in pending) {
        NSString *transactionID = transaction.transactionIdentifier;
        if ([transactions containsObject:transaction] || (transactionID.length > 0 && [removedIDs containsObject:transactionID])) {
          [discarded addObject:transaction];
        } else {
          [kept addObject:transaction];
        }
      }
      self.processingTransactions[productID] = kept.count > 0 ? [kept copy] : nil;
      if (kept.count == 0) {
        [self.productRequests removeObjectForKey:productID];
        [self.retriedProductLookups removeObject:productID];
      }
    }
  }
  if ([self.delegate respondsToSelector:@selector(handleRemovedTransactions:)]) {
    [self.delegate handleRemovedTransactions:transactions];
  }
  if (discarded.count > 0 && [self.delegate respondsToSelector:@selector(handleTransactionsWithUnavailableProducts:)]) {
    [self.delegate handleTransactionsWithUnavailableProducts:discarded];
  }
}

- (void)paymentQueue:(nonnull SKPaymentQueue *)queue
 updatedTransactions:(nonnull NSArray<SKPaymentTransaction *> *)transactions {
  NSPredicate *predicate = [NSPredicate predicateWithBlock:^BOOL(id  _Nullable evaluatedObject, NSDictionary<NSString *,id> * _Nullable bindings) {
    if (![evaluatedObject isKindOfClass:[SKPaymentTransaction class]]) {
      return false;
    }
    return ((SKPaymentTransaction *)evaluatedObject).transactionState == SKPaymentTransactionStateRestored;
  }];
  NSArray *restoredTransactions = [transactions filteredArrayUsingPredicate:predicate];
  if (restoredTransactions.count > 0 && [self.delegate respondsToSelector:@selector(handleRestoredTransactions:)]) {
    [self.delegate handleRestoredTransactions:restoredTransactions];
  }
  
  for (SKPaymentTransaction *transaction in transactions) {
    [self handleTransaction:transaction];
  }
}

- (void)handleTransaction:(nonnull SKPaymentTransaction *)transaction {
  switch (transaction.transactionState) {
    case SKPaymentTransactionStatePurchasing:
      break;
    case SKPaymentTransactionStatePurchased:
      [self handlePurchasedTransaction:transaction];
      break;
    case SKPaymentTransactionStateFailed:
      [self handleFailedTransaction:transaction];
      break;
    case SKPaymentTransactionStateRestored:
      [self handlePurchasedTransaction:transaction];
      break;
    case SKPaymentTransactionStateDeferred:
      [self handleDeferredTransaction:transaction];
      break;
    default:
      break;
  }
}

// MARK: - SKProductsRequestDelegate

- (void)productsRequest:(nonnull SKProductsRequest *)request didReceiveResponse:(nonnull SKProductsResponse *)response {
  if (!NSThread.isMainThread) {
    dispatch_async(dispatch_get_main_queue(), ^{
      [self productsRequest:request didReceiveResponse:response];
    });
    return;
  }
  if (response.invalidProductIdentifiers.count > 0) {
    QONVERSION_LOG(@"❌ Invalid store products identifiers: %@", response.invalidProductIdentifiers);
  }
  
  BOOL autoTracked;
  @synchronized (self) {
    autoTracked = [self.productRequests allKeysForObject:request].count > 0;
  }
  for (SKProduct *product in response.products) {
    [self cacheProductAndProcessWaitingTransactions:product];
  }
  [self notifyTransactionsWithoutProductForRequest:request];
  
  if (request != self.productsRequest) {
    return;
  }
  
  @synchronized (self) {
    self.isProductsLoaded = YES;
  }
  
  if (!autoTracked && [self.delegate respondsToSelector:@selector(handleProducts:)]) {
    [self.delegate handleProducts:response.products];
  }
}

- (void)cacheProductAndProcessWaitingTransactions:(SKProduct *)product {
  NSString *productID = product.productIdentifier;
  NSArray<SKPaymentTransaction *> *transactions;
  @synchronized (self) {
    self.products[productID] = product;
    transactions = self.processingTransactions[productID];
    [self.productRequests removeObjectForKey:productID];
    [self.retriedProductLookups removeObject:productID];
  }
  for (SKPaymentTransaction *transaction in transactions) {
    @synchronized (self) {
      NSMutableArray<SKPaymentTransaction *> *waiting = [self.processingTransactions[productID] mutableCopy];
      if (!waiting || [waiting indexOfObjectIdenticalTo:transaction] == NSNotFound) {
        continue;
      }
      // A removal can still discard transactions whose delivery has not been claimed.
      [waiting removeObjectIdenticalTo:transaction];
      self.processingTransactions[productID] = waiting.count > 0 ? [waiting copy] : nil;
    }
    [self handleTransaction:transaction];
  }
}

// MARK: - Private

- (void)startReceiptRefreshRequest {
  @synchronized(self) {
    self.receiptRefreshRequest = [self buildReceiptRefreshRequest];
    self.receiptRefreshRequest.delegate = self;
    [self.receiptRefreshRequest start];
  }
}

- (void)handleFailedTransaction:(SKPaymentTransaction *)transaction {
  NSString *productIdentifier = transaction.payment.productIdentifier;
  SKProduct *skProduct = [self productAt:productIdentifier];
  [self finishTransaction:transaction];
  
  if (skProduct) {
    if ([self.delegate respondsToSelector:@selector(handleFailedTransaction:forProduct:)]) {
      [self.delegate handleFailedTransaction:transaction forProduct:skProduct];
    }
  }
}

- (void)handleDeferredTransaction:(SKPaymentTransaction *)transaction {
  NSString *productIdentifier = transaction.payment.productIdentifier;
  SKProduct *skProduct = [self productAt:productIdentifier];
  
  if (skProduct) {
    if ([self.delegate respondsToSelector:@selector(handleDeferredTransaction:forProduct:)]) {
      [self.delegate handleDeferredTransaction:transaction forProduct:skProduct];
    }
  }
}

- (void)handlePurchasedTransaction:(SKPaymentTransaction *)transaction {
  NSString *productIdentifier = transaction.payment.productIdentifier;
  SKProductsRequest *request;
  SKProduct *product;
  @synchronized (self) {
    product = self.products[productIdentifier];
    if (!product) {
      NSArray<SKPaymentTransaction *> *transactions = self.processingTransactions[productIdentifier] ?: @[];
      NSString *transactionID = transaction.transactionIdentifier;
      NSUInteger index = [transactions indexOfObjectPassingTest:^BOOL(SKPaymentTransaction *pending, NSUInteger idx, BOOL *stop) {
        return pending == transaction || (transactionID.length > 0 && [transactionID isEqualToString:pending.transactionIdentifier]);
      }];
      if (index == NSNotFound) {
        self.processingTransactions[productIdentifier] = [transactions arrayByAddingObject:transaction];
      }
      if (!self.productRequests[productIdentifier]) {
        request = [self registerProductLookup:productIdentifier];
      }
    }
  }
  if (product && [self.delegate respondsToSelector:@selector(handlePurchasedTransaction:forProduct:)]) {
    [self.delegate handlePurchasedTransaction:transaction forProduct:product];
  }
  [request start];
}

- (void)request:(SKRequest *)request didFailWithError:(NSError *)error {
  if ([request isKindOfClass:SKProductsRequest.class]) {
    if (!NSThread.isMainThread) {
      dispatch_async(dispatch_get_main_queue(), ^{
        [self request:request didFailWithError:error];
      });
      return;
    }
    [self notifyTransactionsWithoutProductForRequest:(SKProductsRequest *)request];
    if (request == self.productsRequest && [self.delegate respondsToSelector:@selector(handleProductsRequestFailed:)]) {
      [self.delegate handleProductsRequestFailed:error];
    }
    return;
  }
  
  if ([request isKindOfClass:[SKReceiptRefreshRequest class]]) {
    [self finishReceiptFetchRequest:request];
  }
}

- (void)requestDidFinish:(SKRequest *)request {
  if ([request isKindOfClass:[SKReceiptRefreshRequest class]]) {
    [self finishReceiptFetchRequest:request];
  }
}

- (SKProductsRequest *)registerProductLookup:(NSString *)productIdentifier {
  SKProductsRequest *request = [[SKProductsRequest alloc] initWithProductIdentifiers:[NSSet setWithObject:productIdentifier]];
  request.delegate = self;
  self.productRequests[productIdentifier] = request;
  return request;
}

- (void)notifyTransactionsWithoutProductForRequest:(SKProductsRequest *)request {
  NSArray<SKPaymentTransaction *> *transactions;
  NSString *productIdentifier;
  SKProductsRequest *retry;
  @synchronized (self) {
    productIdentifier = [self.productRequests allKeysForObject:request].firstObject;
    if (!productIdentifier) {
      return;
    }
    transactions = self.processingTransactions[productIdentifier];
    [self.productRequests removeObjectForKey:productIdentifier];
    if (transactions.count && ![self.retriedProductLookups containsObject:productIdentifier]) {
      [self.retriedProductLookups addObject:productIdentifier];
      retry = [self registerProductLookup:productIdentifier];
    }
  }
  if (retry) {
    __weak QNStoreKitService *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kProductLookupRetryDelay * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
      QNStoreKitService *service = weakSelf;
      @synchronized (service) {
        if (service.productRequests[productIdentifier] == retry) {
          [retry start];
        }
      }
    });
  } else if (transactions.count && [self.delegate respondsToSelector:@selector(handleTransactionsWithUnavailableProducts:)]) {
    // Restore can wait for the pending metadata retry until its own deadline.
    [self.delegate handleTransactionsWithUnavailableProducts:transactions];
  }
}

- (void)finishTransaction:(SKPaymentTransaction *)transaction {
  if (transaction.transactionState == SKPaymentTransactionStateFailed
      || transaction.transactionState == SKPaymentTransactionStatePurchased
      || transaction.transactionState == SKPaymentTransactionStateRestored) {
    [[SKPaymentQueue defaultQueue] finishTransaction:transaction];
  }
  
  return;
}

- (SKReceiptRefreshRequest *)buildReceiptRefreshRequest {
  return [[SKReceiptRefreshRequest alloc] init];
}

- (void)finishReceiptFetchRequest:(SKRequest *)request {
  @synchronized(self) {
    [self.receiptRefreshRequest cancel];
    self.receiptRefreshRequest = nil;
    NSArray<QNStoreKitServiceReceiptFetchCompletionHandler> *handlers = [self.receiptRefreshCompletionHandlers copy];
    [self.receiptRefreshCompletionHandlers removeAllObjects];
    
    for (QNStoreKitServiceReceiptFetchCompletionHandler handler in handlers) {
      handler();
    }
  }
}

@end
