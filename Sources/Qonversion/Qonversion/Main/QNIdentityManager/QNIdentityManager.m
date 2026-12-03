//
//  QNIdentityManager.m
//  Qonversion
//
//  Created by Surik Sarkisyan on 22.03.2021.
//  Copyright © 2021 Qonversion Inc. All rights reserved.
//

#import "QNIdentityManager.h"
#import "QNIdentityServiceInterface.h"
#import "QNUserInfoServiceInterface.h"

@implementation QNIdentityManager

- (void)identify:(NSString *)userID completion:(QNIdentityCompletionHandler)completion {
  // The caller persists the returned uid, so a result that arrives after logout
  // can be dropped without writing it (SUP3-239).
  NSString *anonUserID = [self.userInfoService obtainUserID];
  [self identify:userID anonUserID:anonUserID completion:completion];
}

// The caller captures anonUserID together with its own validity check (SUP3-239).
- (void)identify:(NSString *)userID anonUserID:(NSString *)anonUserID completion:(QNIdentityCompletionHandler)completion {
  [self.identityService identify:userID anonUserID:anonUserID completion:completion];
}

- (BOOL)logoutIfNeeded {
  return [self.userInfoService logoutIfNeeded];
}

@end
