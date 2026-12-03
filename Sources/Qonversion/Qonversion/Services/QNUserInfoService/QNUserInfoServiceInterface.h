//
//  QNUserInfoServiceInterface.h
//  Qonversion
//
//  Created by Surik Sarkisyan on 18.03.2021.
//  Copyright © 2021 Qonversion Inc. All rights reserved.
//

#import <Foundation/Foundation.h>
#import "QONLaunchResult.h"

@protocol QNUserInfoServiceInterface <NSObject>

- (void)obtainUserInfo:(QONUserInfoCompletionHandler)completion;
- (NSString *)obtainUserID;
// Nil when the install-time uid was never stored. Not annotated here: one nullability
// specifier would require annotating every pointer in this header.
- (NSString *)obtainOriginalUserID;
- (void)storeIdentity:(NSString *)userID;
- (BOOL)logoutIfNeeded;
- (void)deleteUser;
- (NSString *)obtainCustomIdentityUserID;
- (void)storeCustomIdentityUserID:(NSString *)userID;

@end
