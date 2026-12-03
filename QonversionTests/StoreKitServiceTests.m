#import <XCTest/XCTest.h>
#import <OCMock/OCMock.h>
#import "QNStoreKitService.h"

@interface QNStoreKitService (Testing)
- (void)cacheProductAndProcessWaitingTransactions:(SKProduct *)product;
- (SKProductsRequest *)registerProductLookup:(NSString *)productID;
@end

@interface QNStoreKitServiceTests : XCTestCase
@end

@implementation QNStoreKitServiceTests

- (void)testPaidAndRestoredTransactionsSharingAnOriginalAreAllForwarded {
  id delegate = OCMProtocolMock(@protocol(QNStoreKitServiceDelegate));
  [delegate setExpectationOrderMatters:YES];
  id queue = OCMClassMock([SKPaymentQueue class]);
  OCMStub([queue defaultQueue]).andReturn(queue);
  QNStoreKitService *service = [[QNStoreKitService alloc] initWithDelegate:delegate];
  id finishObserver = OCMPartialMock(service);
  id product = OCMClassMock([SKProduct class]);
  [service setValue:[@{@"subscription": product} mutableCopy] forKey:@"products"];

  id payment = OCMClassMock([SKPayment class]);
  OCMStub([payment productIdentifier]).andReturn(@"subscription");
  SKPaymentTransaction *original;
  NSMutableArray<SKPaymentTransaction *> *transactions = [NSMutableArray new];
  NSMutableArray<SKPaymentTransaction *> *restored = [NSMutableArray new];
  for (NSUInteger index = 0; index < 3; index++) {
    id transaction = OCMClassMock([SKPaymentTransaction class]);
    SKPaymentTransactionState state = index == 0 ? SKPaymentTransactionStatePurchased : SKPaymentTransactionStateRestored;
    OCMStub([transaction transactionState]).andReturn(state);
    NSString *transactionID = [NSString stringWithFormat:@"transaction-%lu", (unsigned long)index];
    OCMStub([transaction transactionIdentifier]).andReturn(transactionID);
    if (index == 0) {
      original = transaction;
    } else {
      OCMStub([transaction originalTransaction]).andReturn(original);
    }
    OCMStub([transaction payment]).andReturn(payment);
    [transactions addObject:transaction];
    if (state == SKPaymentTransactionStateRestored) {
      [restored addObject:transaction];
    }
    OCMReject([finishObserver finishTransaction:transaction]);
    OCMReject([queue finishTransaction:transaction]);
  }
  OCMExpect([delegate handleRestoredTransactions:restored]);
  for (SKPaymentTransaction *transaction in transactions) {
    OCMExpect([delegate handlePurchasedTransaction:transaction forProduct:product]);
  }

  [(id<SKPaymentTransactionObserver>)service paymentQueue:queue updatedTransactions:transactions];
  OCMVerifyAll(delegate);
  [queue removeTransactionObserver:(id<SKPaymentTransactionObserver>)service];
  [finishObserver stopMocking];
  [queue stopMocking];
}

- (void)testSupplyingAProductDrainsTransactionsWaitingForIt {
  id delegate = OCMProtocolMock(@protocol(QNStoreKitServiceDelegate));
  id queue = OCMClassMock([SKPaymentQueue class]);
  OCMStub([queue defaultQueue]).andReturn(queue);
  QNStoreKitService *service = [[QNStoreKitService alloc] initWithDelegate:delegate];
  id product = OCMClassMock([SKProduct class]);
  OCMStub([product productIdentifier]).andReturn(@"example");
  id payment = OCMClassMock([SKPayment class]);
  OCMStub([payment productIdentifier]).andReturn(@"example");
  id transaction = OCMClassMock([SKPaymentTransaction class]);
  OCMStub([transaction payment]).andReturn(payment);
  OCMStub([transaction transactionState]).andReturn(SKPaymentTransactionStatePurchased);
  [service setValue:[@{@"example": @[transaction]} mutableCopy] forKey:@"processingTransactions"];
  OCMExpect([delegate handlePurchasedTransaction:transaction forProduct:product]);

  [service cacheProductAndProcessWaitingTransactions:product];

  OCMVerifyAll(delegate);
  XCTAssertEqual([[service valueForKey:@"processingTransactions"] count], 0u);
  [queue stopMocking];
}

- (void)testCatalogSuccessSuppressesAnUnavailableCallbackQueuedByAnotherThread {
  id delegate = OCMProtocolMock(@protocol(QNStoreKitServiceDelegate));
  id queue = OCMClassMock([SKPaymentQueue class]);
  OCMStub([queue defaultQueue]).andReturn(queue);
  QNStoreKitService *service = [[QNStoreKitService alloc] initWithDelegate:delegate];
  id product = OCMClassMock([SKProduct class]);
  OCMStub([product productIdentifier]).andReturn(@"example");
  id payment = OCMClassMock([SKPayment class]);
  OCMStub([payment productIdentifier]).andReturn(@"example");
  id transaction = OCMClassMock([SKPaymentTransaction class]);
  OCMStub([transaction payment]).andReturn(payment);
  OCMStub([transaction transactionState]).andReturn(SKPaymentTransactionStatePurchased);
  id failedRequest = OCMClassMock([SKProductsRequest class]);
  [service setValue:[@{@"example": @[transaction]} mutableCopy] forKey:@"processingTransactions"];
  [service setValue:[@{@"example": failedRequest} mutableCopy] forKey:@"productRequests"];
  [[service valueForKey:@"retriedProductLookups"] addObject:@"example"];
  OCMExpect([delegate handlePurchasedTransaction:transaction forProduct:product]);

  NSError *offline = [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorNotConnectedToInternet userInfo:nil];
  dispatch_semaphore_t backgroundFinished = dispatch_semaphore_create(0);
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
    @try {
      [(id<SKRequestDelegate>)service request:failedRequest didFailWithError:offline];
    } @finally {
      dispatch_semaphore_signal(backgroundFinished);
    }
  });
  XCTAssertEqual(dispatch_semaphore_wait(backgroundFinished, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)), 0);
  [service cacheProductAndProcessWaitingTransactions:product];
  XCTestExpectation *processed = [self expectationWithDescription:@"The queued failure has passed through the metadata owner"];
  dispatch_async(dispatch_get_main_queue(), ^{ [processed fulfill]; });
  [self waitForExpectationsWithTimeout:1 handler:nil];
  OCMVerifyAll(delegate);
  OCMVerify(times(1), [delegate handlePurchasedTransaction:transaction forProduct:product]);
  OCMVerify(never(), [delegate handleTransactionsWithUnavailableProducts:OCMOCK_ANY]);
  [queue stopMocking];
}

- (void)testPendingPurchaseRetriesProductLookupAfterFailure {
  [self assertTransactionMetadataRetryWithState:SKPaymentTransactionStatePurchased secondFailure:NO];
}

- (void)testUnfinishedPaymentLookupPrefersAPaidTransactionOverEarlierDeferredPayment {
  id queue = OCMClassMock([SKPaymentQueue class]);
  OCMStub([queue defaultQueue]).andReturn(queue);
  QNStoreKitService *service = [[QNStoreKitService alloc] initWithDelegate:nil];
  SKPayment *payment = OCMClassMock([SKPayment class]);
  OCMStub([payment productIdentifier]).andReturn(@"example");
  SKPaymentTransaction *deferred = OCMClassMock([SKPaymentTransaction class]);
  OCMStub([deferred payment]).andReturn(payment);
  OCMStub([deferred transactionState]).andReturn(SKPaymentTransactionStateDeferred);
  SKPaymentTransaction *paid = OCMClassMock([SKPaymentTransaction class]);
  OCMStub([paid payment]).andReturn(payment);
  OCMStub([paid transactionState]).andReturn(SKPaymentTransactionStatePurchased);
  OCMStub([queue transactions]).andReturn((@[deferred, paid]));
  XCTAssertEqual([service unfinishedPaymentForProduct:@"example"], paid);
  [queue stopMocking];
}

- (void)testExplicitResumeRestartsAnExhaustedProductLookup {
  id queue = OCMClassMock([SKPaymentQueue class]);
  OCMStub([queue defaultQueue]).andReturn(queue);
  QNStoreKitService *service = [[QNStoreKitService alloc] initWithDelegate:nil];
  id payment = OCMClassMock([SKPayment class]);
  OCMStub([payment productIdentifier]).andReturn(@"example");
  SKPaymentTransaction *transaction = OCMClassMock([SKPaymentTransaction class]);
  OCMStub([transaction payment]).andReturn(payment);
  OCMStub([transaction transactionState]).andReturn(SKPaymentTransactionStatePurchased);
  [service setValue:[@{@"example": @[transaction]} mutableCopy] forKey:@"processingTransactions"];
  [[service valueForKey:@"retriedProductLookups"] addObject:@"example"];
  id request = OCMClassMock([SKProductsRequest class]);
  id lookup = OCMPartialMock(service);
  OCMExpect([lookup registerProductLookup:@"example"]).andReturn(request);
  OCMExpect([(SKProductsRequest *)request start]);
  [service resumeUnfinishedTransaction:transaction];
  XCTAssertFalse([[service valueForKey:@"retriedProductLookups"] containsObject:@"example"]);
  OCMVerifyAll(lookup);
  OCMVerifyAll(request);
  [lookup stopMocking];
  [queue stopMocking];
}

- (void)testRestoreRemainsPendingUntilTheMetadataRetryIsExhausted {
  [self assertTransactionMetadataRetryWithState:SKPaymentTransactionStateRestored secondFailure:YES];
}

- (void)assertTransactionMetadataRetryWithState:(SKPaymentTransactionState)state secondFailure:(BOOL)secondFailure {
  id delegate = OCMProtocolMock(@protocol(QNStoreKitServiceDelegate));
  id queue = OCMClassMock([SKPaymentQueue class]);
  OCMStub([queue defaultQueue]).andReturn(queue);
  QNStoreKitService *service = [[QNStoreKitService alloc] initWithDelegate:delegate];
  id product = OCMClassMock([SKProduct class]);
  OCMStub([product productIdentifier]).andReturn(@"example");
  id payment = OCMClassMock([SKPayment class]);
  OCMStub([payment productIdentifier]).andReturn(@"example");
  id transaction = OCMClassMock([SKPaymentTransaction class]);
  OCMStub([transaction payment]).andReturn(payment);
  OCMStub([transaction transactionState]).andReturn(state);
  id failedRequest = OCMClassMock([SKProductsRequest class]);
  [service setValue:[@{@"example": @[transaction]} mutableCopy] forKey:@"processingTransactions"];
  [service setValue:[@{@"example": failedRequest} mutableCopy] forKey:@"productRequests"];
  NSError *offline = [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorNotConnectedToInternet userInfo:nil];

  [(id<SKRequestDelegate>)service request:failedRequest didFailWithError:offline];
  OCMVerify(never(), [delegate handleTransactionsWithUnavailableProducts:@[transaction]]);
  SKProductsRequest *retry = [service valueForKey:@"productRequests"][@"example"];
  XCTAssertNotNil(retry);
  XCTAssertNotEqual(retry, failedRequest);
  if (!retry || retry == failedRequest) {
    [queue stopMocking];
    return;
  }
  XCTestExpectation *retryStarted = [self expectationWithDescription:@"The product lookup retries without another transaction update"];
  id retryObserver = OCMPartialMock(retry);
  OCMExpect([(SKProductsRequest *)retryObserver start]).andDo(^(NSInvocation *invocation) {
    [retryStarted fulfill];
  });
  [self waitForExpectationsWithTimeout:3 handler:nil];
  OCMVerifyAll(retryObserver);
  [retryObserver stopMocking];
  OCMVerify(never(), [delegate handleTransactionsWithUnavailableProducts:@[transaction]]);

  if (secondFailure) {
    OCMExpect([delegate handleTransactionsWithUnavailableProducts:@[transaction]]);
    [(id<SKRequestDelegate>)service request:retry didFailWithError:offline];
    XCTAssertEqual([[service valueForKey:@"productRequests"] count], 0u);
    XCTAssertEqual([[service valueForKey:@"processingTransactions"] count], 1u);
  }
  OCMExpect([delegate handlePurchasedTransaction:transaction forProduct:product]);
  if (secondFailure) {
    [service cacheProductAndProcessWaitingTransactions:product];
  } else {
    SKProductsResponse *response = OCMClassMock([SKProductsResponse class]);
    OCMStub([response products]).andReturn(@[product]);
    [(id<SKProductsRequestDelegate>)service productsRequest:retry didReceiveResponse:response];
  }

  OCMVerifyAll(delegate);
  XCTAssertEqual([[service valueForKey:@"processingTransactions"] count], 0u);
  XCTAssertEqual([[service valueForKey:@"productRequests"] count], 0u);
  [queue stopMocking];
}

- (void)testRemovalDuringProductDeliveryDiscardsTheRemainingTransaction {
  id delegate = OCMProtocolMock(@protocol(QNStoreKitServiceDelegate));
  id queue = OCMClassMock([SKPaymentQueue class]);
  OCMStub([queue defaultQueue]).andReturn(queue);
  QNStoreKitService *service = [[QNStoreKitService alloc] initWithDelegate:delegate];
  id product = OCMClassMock([SKProduct class]);
  OCMStub([product productIdentifier]).andReturn(@"example");
  id payment = OCMClassMock([SKPayment class]);
  OCMStub([payment productIdentifier]).andReturn(@"example");
  id first = OCMClassMock([SKPaymentTransaction class]);
  OCMStub([first payment]).andReturn(payment);
  OCMStub([first transactionState]).andReturn(SKPaymentTransactionStatePurchased);
  id second = OCMClassMock([SKPaymentTransaction class]);
  OCMStub([second payment]).andReturn(payment);
  OCMStub([second transactionIdentifier]).andReturn(@"removed");
  OCMStub([second transactionState]).andReturn(SKPaymentTransactionStatePurchased);
  [service setValue:[@{@"example": @[first, second]} mutableCopy] forKey:@"processingTransactions"];
  id removal = OCMClassMock([SKPaymentTransaction class]);
  OCMStub([removal transactionIdentifier]).andReturn(@"removed");
  OCMExpect([delegate handlePurchasedTransaction:first forProduct:product]).andDo(^(NSInvocation *invocation) {
    [(id<SKPaymentTransactionObserver>)service paymentQueue:queue removedTransactions:@[removal]];
  });
  OCMExpect([delegate handleTransactionsWithUnavailableProducts:@[second]]);
  OCMReject([delegate handlePurchasedTransaction:second forProduct:product]);

  [service cacheProductAndProcessWaitingTransactions:product];

  OCMVerifyAll(delegate);
  XCTAssertEqual([[service valueForKey:@"processingTransactions"] count], 0u);
  [queue stopMocking];
}

- (void)testRemovedTransactionDoesNotResumeWhenItsProductArrives {
  id delegate = OCMProtocolMock(@protocol(QNStoreKitServiceDelegate));
  id queue = OCMClassMock([SKPaymentQueue class]);
  OCMStub([queue defaultQueue]).andReturn(queue);
  QNStoreKitService *service = [[QNStoreKitService alloc] initWithDelegate:delegate];
  id product = OCMClassMock([SKProduct class]);
  OCMStub([product productIdentifier]).andReturn(@"example");
  id payment = OCMClassMock([SKPayment class]);
  OCMStub([payment productIdentifier]).andReturn(@"example");
  id pending = OCMClassMock([SKPaymentTransaction class]);
  OCMStub([pending payment]).andReturn(payment);
  OCMStub([pending transactionState]).andReturn(SKPaymentTransactionStatePurchased);
  OCMStub([pending transactionIdentifier]).andReturn(@"transaction");
  id removed = OCMClassMock([SKPaymentTransaction class]);
  OCMStub([removed transactionIdentifier]).andReturn(@"transaction");
  [service setValue:[@{@"example": @[pending]} mutableCopy] forKey:@"processingTransactions"];
  OCMExpect([delegate handleRemovedTransactions:@[removed]]);
  OCMExpect([delegate handleTransactionsWithUnavailableProducts:@[pending]]);
  OCMReject([delegate handlePurchasedTransaction:pending forProduct:product]);

  [(id<SKPaymentTransactionObserver>)service paymentQueue:queue removedTransactions:@[removed]];
  XCTAssertEqual([[service valueForKey:@"processingTransactions"] count], 0u);
  [service cacheProductAndProcessWaitingTransactions:product];

  OCMVerifyAll(delegate);
  [queue stopMocking];
}

@end
