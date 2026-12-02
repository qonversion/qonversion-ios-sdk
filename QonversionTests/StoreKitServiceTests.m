#import <XCTest/XCTest.h>
#import <OCMock/OCMock.h>
#import "QNStoreKitService.h"

@interface QNStoreKitServiceTests : XCTestCase
@end

@implementation QNStoreKitServiceTests

- (void)testPaidAndRestoredTransactionsSharingAnOriginalAreAllForwarded {
  id delegate = OCMProtocolMock(@protocol(QNStoreKitServiceDelegate));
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
    OCMExpect([delegate handlePurchasedTransaction:transaction forProduct:product]);
    OCMReject([finishObserver finishTransaction:transaction]);
  }
  OCMExpect([delegate handleRestoredTransactions:restored]);

  SKPaymentQueue *queue = [SKPaymentQueue defaultQueue];
  [(id<SKPaymentTransactionObserver>)service paymentQueue:queue updatedTransactions:transactions];
  OCMVerifyAll(delegate);
  [queue removeTransactionObserver:(id<SKPaymentTransactionObserver>)service];
  [finishObserver stopMocking];
}

@end
