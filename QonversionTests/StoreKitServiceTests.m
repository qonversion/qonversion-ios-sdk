#import <XCTest/XCTest.h>
#import <OCMock/OCMock.h>
#import "QNStoreKitService.h"

@interface QNStoreKitService (Testing)
- (void)cacheProductAndProcessWaitingTransactions:(SKProduct *)product;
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
  id original = OCMClassMock([SKPaymentTransaction class]);
  OCMStub([original transactionIdentifier]).andReturn(@"original");
  NSMutableArray<SKPaymentTransaction *> *transactions = [NSMutableArray new];
  NSMutableArray<SKPaymentTransaction *> *restored = [NSMutableArray new];
  for (NSUInteger index = 0; index < 3; index++) {
    id transaction = OCMClassMock([SKPaymentTransaction class]);
    SKPaymentTransactionState state = index == 0 ? SKPaymentTransactionStatePurchased : SKPaymentTransactionStateRestored;
    OCMStub([transaction transactionState]).andReturn(state);
    NSString *transactionID = [NSString stringWithFormat:@"transaction-%lu", (unsigned long)index];
    OCMStub([transaction transactionIdentifier]).andReturn(transactionID);
    OCMStub([transaction originalTransaction]).andReturn(original);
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
