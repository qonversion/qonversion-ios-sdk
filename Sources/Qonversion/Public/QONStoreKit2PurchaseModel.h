//
//  QONStoreKit2PurchaseModel.h
//  Qonversion
//
//  Created by Suren Sarkisyan on 20.04.2023.
//  Copyright © 2023 Qonversion Inc. All rights reserved.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

NS_SWIFT_NAME(Qonversion.StoreKit2PurchaseModel)
@interface QONStoreKit2PurchaseModel : NSObject

@property (nonatomic, copy, nonnull) NSString *productId;
@property (nonatomic, copy, nonnull) NSString *price;
@property (nonatomic, copy, nonnull) NSString *currency;
@property (nonatomic, copy, nonnull) NSString *transactionId;
@property (nonatomic, copy, nonnull) NSString *originalTransactionId;
/**
 The optional account token from the StoreKit 2 transaction.
 Copy StoreKit's `Transaction.appAccountToken` when mapping a transaction and leave this property nil if StoreKit supplies no token.
 The SDK uses a recognized token to preserve the account associated with the original payment.
 */
@property (nonatomic, copy, nullable) NSUUID *appAccountToken;
@property (nonatomic, copy, nullable) NSString *subscriptionPeriodUnit;
@property (nonatomic, copy, nullable) NSString *subscriptionPeriodNumberOfUnits;
@property (nonatomic, copy, nullable) NSString *introductoryPrice;
@property (nonatomic, copy, nullable) NSString *introductoryNumberOfPeriods;
@property (nonatomic, copy, nullable) NSString *introductoryPeriodUnit;
@property (nonatomic, copy, nullable) NSString *introductoryPeriodNumberOfUnits;
@property (nonatomic, copy, nullable) NSString *introductoryPaymentMode;
@property (nonatomic, copy, nullable) NSString *promoOfferId;
@property (nonatomic, copy, nullable) NSString *promoOfferPrice;
@property (nonatomic, copy, nullable) NSString *promoOfferNumberOfPeriods;
@property (nonatomic, copy, nullable) NSString *promoOfferPeriodUnit;
@property (nonatomic, copy, nullable) NSString *promoOfferPeriodNumberOfUnits;
@property (nonatomic, copy, nullable) NSString *promoOfferPaymentMode;
@property (nonatomic, copy, nullable) NSString *storefrontCountryCode;

@end

NS_ASSUME_NONNULL_END
