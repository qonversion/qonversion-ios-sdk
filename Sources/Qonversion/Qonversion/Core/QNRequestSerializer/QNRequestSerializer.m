#import "QNRequestSerializer.h"
#import "QNUserInfo.h"
#import "QNDevice.h"
#import "QONStoreKitSugare.h"
#import "QONProduct.h"
#import "QONExperiment.h"
#import "QONExperimentGroup.h"
#import "QONStoreKit2PurchaseModel.h"
#import "QONPurchaseOptions.h"
#import <errno.h>
#import <limits.h>
#import <math.h>
#import <stdlib.h>

@interface QNRequestSerializer ()

@property (nonatomic, strong) NSString *userID;

@end

NS_ASSUME_NONNULL_BEGIN

static NSString * _Nullable QNValidatedIntroductoryPrice(NSString * _Nullable price) {
  if (![price isKindOfClass:NSString.class] || price.length == 0) {
    return nil;
  }
  NSString *normalizedPrice;
  if ([price canBeConvertedToEncoding:NSASCIIStringEncoding]) {
    normalizedPrice = [price stringByReplacingOccurrencesOfString:@"," withString:@"."];
  } else {
    // Match the server's Arabic-Indic digit and decimal-separator handling.
    NSMutableString *decimalPrice = [NSMutableString stringWithCapacity:price.length];
    for (NSUInteger index = 0; index < price.length; index++) {
      unichar character = [price characterAtIndex:index];
      if (character >= 0x0660 && character <= 0x0669) {
        [decimalPrice appendFormat:@"%C", (unichar)('0' + character - 0x0660)];
      } else if (character == 0x066B) {
        [decimalPrice appendString:@"."];
      } else {
        return nil;
      }
    }
    normalizedPrice = decimalPrice;
  }
  NSScanner *scanner = [NSScanner scannerWithString:normalizedPrice];
  scanner.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
  scanner.charactersToBeSkipped = nil;
  double amount;
  if (![scanner scanDouble:&amount] || !scanner.isAtEnd || !isfinite(amount) || amount < 0) {
    return nil;
  }
  return normalizedPrice;
}

static BOOL QNIntroductoryIntegerInRange(NSString * _Nullable field, long long minimum, long long maximum) {
  if (![field isKindOfClass:NSString.class]) {
    return NO;
  }
  const char *start = field.UTF8String;
  if (!start || !(*start == '+' || *start == '-' || (*start >= '0' && *start <= '9'))) {
    return NO;
  }
  char *end;
  errno = 0;
  long long value = strtoll(start, &end, 10);
  return errno != ERANGE && end != start &&
    (NSUInteger)(end - start) == [field lengthOfBytesUsingEncoding:NSUTF8StringEncoding] &&
    value >= minimum && value <= maximum;
}

@implementation QNRequestSerializer

- (NSDictionary *)launchData {
  return self.mainData;
}

- (NSDictionary *)mainData {
  return QNUserInfo.overallData;
}

- (NSDictionary *)purchaseData:(SKProduct *)product
                   transaction:(SKPaymentTransaction *)transaction
                       receipt:(nullable NSString *)receipt
               purchaseOptions:(nullable QONPurchaseOptions *)purchaseOptions {

  NSMutableDictionary *result = [[NSMutableDictionary alloc] initWithDictionary:self.mainData];
  NSMutableDictionary *purchaseDict = [[NSMutableDictionary alloc] init];

  if (receipt) {
    result[@"receipt"] = receipt;
  }
  
  purchaseDict[@"product"] = product.productIdentifier;
  purchaseDict[@"currency"] = product.prettyCurrency;
  purchaseDict[@"value"] = product.price.stringValue;
  purchaseDict[@"transaction_id"] = transaction.transactionIdentifier ?: @"";
  purchaseDict[@"original_transaction_id"] = transaction.originalTransaction.transactionIdentifier ?: @"";
  
  if (@available(iOS 11.2, macOS 10.13.2, tvOS 11.2, *)) {
    if (product.subscriptionPeriod != nil) {
      purchaseDict[@"period_unit"] = @(product.subscriptionPeriod.unit).stringValue;
      purchaseDict[@"period_number_of_units"] = @(product.subscriptionPeriod.numberOfUnits).stringValue;
    }
    
    if (product.introductoryPrice != nil) {
      NSMutableDictionary *introOffer = [[NSMutableDictionary alloc] init];
      
      SKProductDiscount *introductoryPrice = product.introductoryPrice;
      
      introOffer[@"value"] = introductoryPrice.price.stringValue;
      introOffer[@"number_of_periods"] = @(introductoryPrice.numberOfPeriods).stringValue;
      introOffer[@"period_number_of_units"] = @(introductoryPrice.subscriptionPeriod.numberOfUnits).stringValue;
      introOffer[@"period_unit"] = @(introductoryPrice.subscriptionPeriod.unit).stringValue;
      introOffer[@"payment_mode"] = @(introductoryPrice.paymentMode).stringValue;
      
      result[@"introductory_offer"] = introOffer;
    }
  }
  
  if (@available(iOS 12.2, macOS 10.14.4, watchOS 6.2, visionOS 1.0, tvOS 12.2, *)) {
    NSString *offerId = transaction.payment.paymentDiscount.identifier;
    if (offerId.length > 0) {
      NSMutableDictionary *promoOffer = [[NSMutableDictionary alloc] init];
      SKProductDiscount *purchasedDiscount = nil;
      for (SKProductDiscount *discount in product.discounts) {
        if ([discount.identifier isEqualToString:offerId]) {
          purchasedDiscount = discount;
        }
      }
      
      if (purchasedDiscount) {
        promoOffer[@"id"] = offerId;
        promoOffer[@"value"] = purchasedDiscount.price.stringValue;
        promoOffer[@"number_of_periods"] = @(purchasedDiscount.numberOfPeriods).stringValue;
        promoOffer[@"period_number_of_units"] = @(purchasedDiscount.subscriptionPeriod.numberOfUnits).stringValue;
        promoOffer[@"period_unit"] = @(purchasedDiscount.subscriptionPeriod.unit).stringValue;
        promoOffer[@"payment_mode"] = @(purchasedDiscount.paymentMode).stringValue;

        result[@"promo_offer"] = [promoOffer copy];
      }
    }
  }
  
  if (purchaseOptions.contextKeys.count > 0) {
    purchaseDict[@"context_keys"] = purchaseOptions.contextKeys;
  }

  if (purchaseOptions.screenUid) {
    purchaseDict[@"screen_uid"] = purchaseOptions.screenUid;
  }
  
  if (@available(iOS 13.0, macos 10.15, tvOS 13.0, *)) {
    NSString *countryCode = SKPaymentQueue.defaultQueue.storefront.countryCode ?: @"";
    purchaseDict[@"country"] = countryCode;
  }
  
  result[@"purchase"] = purchaseDict;
  
  return result;
}

- (NSDictionary *)promotionalOfferInfoForProduct:(QONProduct *)product
                                      identityId:(NSString *)identityId
                                         receipt:(nullable NSString *)receipt {
  NSMutableDictionary *result = [NSMutableDictionary new];
  
  result[@"product"] = product.storeID;
  result[@"app_account_token"] = identityId;
  result[@"app_bundle_id"] = [NSBundle mainBundle].bundleIdentifier;
  
  return [result copy];
}

- (NSDictionary *)purchaseInfo:(QONStoreKit2PurchaseModel *)purchaseModel
                       receipt:(nullable NSString *)receipt {
  NSMutableDictionary *result = [[NSMutableDictionary alloc] initWithDictionary:self.mainData];
  NSMutableDictionary *purchaseDict = [[NSMutableDictionary alloc] init];

  if (receipt) {
    result[@"receipt"] = receipt;
  }
  
  purchaseDict[@"product"] = purchaseModel.productId;
  purchaseDict[@"currency"] = purchaseModel.currency;
  purchaseDict[@"value"] = purchaseModel.price;
  purchaseDict[@"transaction_id"] = purchaseModel.transactionId;
  purchaseDict[@"original_transaction_id"] = purchaseModel.originalTransactionId;
  purchaseDict[@"period_unit"] = purchaseModel.subscriptionPeriodUnit;
  purchaseDict[@"period_number_of_units"] = purchaseModel.subscriptionPeriodNumberOfUnits;
    
  NSString *introductoryPrice = QNValidatedIntroductoryPrice(purchaseModel.introductoryPrice);
  NSString *introductoryNumberOfPeriods = purchaseModel.introductoryNumberOfPeriods;
  NSString *introductoryPeriodNumberOfUnits = purchaseModel.introductoryPeriodNumberOfUnits;
  NSString *introductoryPeriodUnit = purchaseModel.introductoryPeriodUnit;
  NSString *introductoryPaymentMode = purchaseModel.introductoryPaymentMode;
  if (introductoryPrice && QNIntroductoryIntegerInRange(introductoryNumberOfPeriods, 1, LLONG_MAX) &&
      QNIntroductoryIntegerInRange(introductoryPeriodNumberOfUnits, 1, LLONG_MAX) &&
      QNIntroductoryIntegerInRange(introductoryPeriodUnit, 0, 3) &&
      QNIntroductoryIntegerInRange(introductoryPaymentMode, 0, 2)) {
    result[@"introductory_offer"] = @{
      @"value": introductoryPrice,
      @"number_of_periods": introductoryNumberOfPeriods,
      @"period_number_of_units": introductoryPeriodNumberOfUnits,
      @"period_unit": introductoryPeriodUnit,
      @"payment_mode": introductoryPaymentMode
    };
  }
  
  NSMutableDictionary *promoOffer = [[NSMutableDictionary alloc] init];
  promoOffer[@"id"] = purchaseModel.promoOfferId;
  promoOffer[@"value"] = purchaseModel.promoOfferPrice;
  promoOffer[@"number_of_periods"] = purchaseModel.promoOfferNumberOfPeriods;
  promoOffer[@"period_number_of_units"] = purchaseModel.promoOfferPeriodNumberOfUnits;
  promoOffer[@"period_unit"] = purchaseModel.promoOfferPeriodUnit;
  promoOffer[@"payment_mode"] = purchaseModel.promoOfferPaymentMode;

  result[@"promo_offer"] = [promoOffer copy];
  
  purchaseDict[@"country"] = purchaseModel.storefrontCountryCode;
  
  result[@"purchase"] = purchaseDict;
  
  return result;
}

- (NSDictionary *)introTrialEligibilityDataForProducts:(NSArray<QONProduct *> *)products {
  NSMutableDictionary *result = [[self mainData] mutableCopy];
  
  NSMutableArray *productsLocalData = [NSMutableArray new];
  
  for (QONProduct *product in products) {
    NSMutableDictionary *param = [NSMutableDictionary new];
    param[@"store_id"] = product.storeID;
    
    if (@available(iOS 12.0, macOS 10.14, watchOS 6.2, tvOS 12.0, *)) {
      param[@"subscription_group_identifier"] = product.skProduct.subscriptionGroupIdentifier;
    }
    
    [productsLocalData addObject:param];
  }
  
  result[@"products_local_data"] = productsLocalData;
  
  return [result copy];
}

- (NSURLRequest *)addTryCountToHeader:(NSNumber *)tryCount request:(NSURLRequest *)request {
  NSMutableURLRequest *mutableRequest = [request mutableCopy];
  NSString *attempt = [NSString stringWithFormat:@"%ld", (long)tryCount.integerValue + 1];
  [mutableRequest addValue:attempt forHTTPHeaderField:@"Attempt"];
  request = [mutableRequest copy];
  
  return request;
}

- (NSDictionary *)attributionDataWithDict:(NSDictionary *)data fromProvider:(QONAttributionProvider)provider {
  NSMutableDictionary *deviceData = [self.mainData mutableCopy];
  // remove unused field for attribution request
  deviceData[@"receipt"] = nil;
  
  NSMutableDictionary *body = @{@"d": [deviceData copy]}.mutableCopy;
  NSMutableDictionary *providerData = [NSMutableDictionary new];
  
  switch (provider) {
    case QONAttributionProviderAppsFlyer:
      [providerData setValue:@"appsflyer" forKey:@"provider"];
      break;
    case QONAttributionProviderAdjust:
      [providerData setValue:@"adjust" forKey:@"provider"];
      break;
    case QONAttributionProviderBranch:
      [providerData setValue:@"branch" forKey:@"provider"];
      break;
    case QONAttributionProviderAppleSearchAds:
      [providerData setValue:@"apple_search_ads" forKey:@"provider"];
      break;
    case QONAttributionProviderAppleAdServices:
      [providerData setValue:@"apple_adservices_token" forKey:@"provider"];
      break;
  }
  
  NSString *_uid = nil;
#if !(TARGET_OS_WATCH || TARGET_OS_VISION)
  NSString *af_uid = QNDevice.current.afUserID;
  if (af_uid && provider == QONAttributionProviderAppsFlyer) {
    _uid = af_uid;
  }
#endif
  
  [providerData setValue:data forKey:@"d"];
  
  if (_uid) {
    [providerData setValue:_uid forKey:@"uid"];
  }
  
  [body setValue:providerData forKey:@"provider_data"];
  
  return body;
}

@end

NS_ASSUME_NONNULL_END
