#import <XCTest/XCTest.h>
#import "QNRequestSerializer.h"
#import "QONStoreKit2PurchaseModel.h"

@interface QNRequestSerializerTests : XCTestCase

@property (nonatomic, strong) QNRequestSerializer *serializer;

@end
  
@implementation QNRequestSerializerTests

- (void)setUp {
    [super setUp];
    
    self.serializer = [[QNRequestSerializer alloc] init];
}

- (void)testThatLaunchDataCorrect {
    id launchData = self.serializer.launchData;
    XCTAssertTrue([launchData isKindOfClass:[NSDictionary class]]);
    XCTAssertNotNil(launchData);
}

- (void)testStoreKit2PaidIntroReportsTheOfferAndRegularPricesSeparately {
    QONStoreKit2PurchaseModel *model = [self storeKit2SubscriptionWithPaidIntro];
    NSDictionary *data = [self.serializer purchaseInfo:model receipt:nil];

    XCTAssertEqualObjects(data[@"purchase"][@"value"], @"49.99");
    XCTAssertEqualObjects(data[@"introductory_offer"], (@{
        @"value": @"2.99",
        @"number_of_periods": @"1",
        @"period_number_of_units": @"1",
        @"period_unit": @"2",
        @"payment_mode": @"1"
    }));
}

- (void)testStoreKit2FreeTrialReportsZero {
    QONStoreKit2PurchaseModel *model = [self storeKit2Subscription];
    model.introductoryPrice = @"0";
    model.introductoryNumberOfPeriods = @"1";
    model.introductoryPeriodNumberOfUnits = @"7";
    model.introductoryPeriodUnit = @"0";
    model.introductoryPaymentMode = @"2";

    NSDictionary *data = [self.serializer purchaseInfo:model receipt:nil];

    XCTAssertEqualObjects(data[@"purchase"][@"value"], @"49.99");
    XCTAssertEqualObjects(data[@"introductory_offer"][@"value"], @"0");
    XCTAssertEqualObjects(data[@"introductory_offer"][@"payment_mode"], @"2");
}

- (void)testStoreKit2PurchaseWithoutAnIntroOmitsTheOffer {
    NSDictionary *data = [self.serializer purchaseInfo:[self storeKit2Subscription] receipt:nil];

    XCTAssertEqualObjects(data[@"purchase"][@"value"], @"49.99");
    XCTAssertNil(data[@"introductory_offer"]);
}

- (void)testStoreKit2OfferMetadataWithoutAPriceOmitsTheOffer {
    QONStoreKit2PurchaseModel *model = [self storeKit2SubscriptionWithPaidIntro];
    model.introductoryPrice = nil;

    NSDictionary *data = [self.serializer purchaseInfo:model receipt:nil];

    XCTAssertEqualObjects(data[@"purchase"][@"value"], @"49.99");
    XCTAssertNil(data[@"introductory_offer"]);
}

- (void)testStoreKit2OfferWithoutRequiredMetadataOmitsTheOffer {
    NSArray<NSString *> *requiredFields = @[
        @"introductoryPeriodUnit", @"introductoryNumberOfPeriods",
        @"introductoryPeriodNumberOfUnits", @"introductoryPaymentMode"
    ];
    for (NSString *field in requiredFields) {
        QONStoreKit2PurchaseModel *model = [self storeKit2SubscriptionWithPaidIntro];
        [model setValue:nil forKey:field];

        NSDictionary *data = [self.serializer purchaseInfo:model receipt:nil];

        XCTAssertNil(data[@"introductory_offer"], @"Unexpected offer when %@ is missing", field);
    }
}

- (void)testStoreKit2OfferWithAnInvalidPriceOmitsTheOffer {
    QONStoreKit2PurchaseModel *model = [self storeKit2SubscriptionWithPaidIntro];
    NSArray<NSString *> *invalidPrices = @[
        @"abc", @"2.99 USD", @"NaN", @"-0.01", @"-1e-999", @"1e999", @"１２.３", @"١٬٠٠٠"
    ];
    for (NSString *price in invalidPrices) {
        model.introductoryPrice = price;

        NSDictionary *data = [self.serializer purchaseInfo:model receipt:nil];

        XCTAssertNil(data[@"introductory_offer"], @"Unexpected offer for price %@", price);
        XCTAssertEqualObjects(data[@"purchase"][@"value"], @"49.99");
    }
}

- (void)testStoreKit2OfferAcceptsLocalizedPrices {
    QONStoreKit2PurchaseModel *model = [self storeKit2SubscriptionWithPaidIntro];
    for (NSString *price in @[@"2,99", @"٢٫٩٩", @"٢.99", @"2٫٩٩", @"2٫99", @"٢,99"]) {
        model.introductoryPrice = price;

        NSDictionary *data = [self.serializer purchaseInfo:model receipt:nil];

        XCTAssertEqualObjects(data[@"introductory_offer"][@"value"], @"2.99");
    }
}

- (void)testStoreKit2OfferWithAnUnknownPeriodOmitsTheOffer {
    QONStoreKit2PurchaseModel *model = [self storeKit2SubscriptionWithPaidIntro];
    model.introductoryPeriodUnit = @"-1";

    NSDictionary *data = [self.serializer purchaseInfo:model receipt:nil];

    XCTAssertNil(data[@"introductory_offer"]);
}

- (void)testStoreKit2OfferWithInvalidPeriodCountsOmitsTheOffer {
    for (NSString *count in @[@"0", @"-1", @"1.5", @"9223372036854775808"]) {
        QONStoreKit2PurchaseModel *model = [self storeKit2SubscriptionWithPaidIntro];
        model.introductoryNumberOfPeriods = count;
        XCTAssertNil([self.serializer purchaseInfo:model receipt:nil][@"introductory_offer"]);

        model.introductoryNumberOfPeriods = @"1";
        model.introductoryPeriodNumberOfUnits = count;
        XCTAssertNil([self.serializer purchaseInfo:model receipt:nil][@"introductory_offer"]);
    }
}

- (void)testStoreKit2OfferWithAnUnknownPaymentModeOmitsTheOffer {
    QONStoreKit2PurchaseModel *model = [self storeKit2SubscriptionWithPaidIntro];
    model.introductoryPaymentMode = @"3";

    XCTAssertNil([self.serializer purchaseInfo:model receipt:nil][@"introductory_offer"]);
}

- (QONStoreKit2PurchaseModel *)storeKit2SubscriptionWithPaidIntro {
    QONStoreKit2PurchaseModel *model = [self storeKit2Subscription];
    model.introductoryPrice = @"2.99";
    model.introductoryNumberOfPeriods = @"1";
    model.introductoryPeriodNumberOfUnits = @"1";
    model.introductoryPeriodUnit = @"2";
    model.introductoryPaymentMode = @"1";
    return model;
}

- (QONStoreKit2PurchaseModel *)storeKit2Subscription {
    QONStoreKit2PurchaseModel *model = [QONStoreKit2PurchaseModel new];
    model.productId = @"com.example.subscription";
    model.price = @"49.99";
    model.currency = @"USD";
    model.transactionId = @"1000000000000001";
    model.originalTransactionId = @"1000000000000001";
    model.subscriptionPeriodUnit = @"2";
    model.subscriptionPeriodNumberOfUnits = @"1";
    return model;
}

@end
