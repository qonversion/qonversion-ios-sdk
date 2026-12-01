//
//  QNIdentityService.m
//  Qonversion
//
//  Created by Surik Sarkisyan on 22.03.2021.
//  Copyright © 2021 Qonversion Inc. All rights reserved.
//

#import "QNIdentityService.h"
#import "QNAPIClient.h"
#import "QONErrors.h"

@implementation QNIdentityService

- (void)identify:(NSString *)userID anonUserID:(NSString *)anonUserID completion:(QNIdentityServiceCompletionHandler)completion {
  [self.apiClient createIdentityForUserID:userID anonUserID:anonUserID completion:^(NSDictionary * _Nullable dict, NSError * _Nullable error) {
    if (error) {
      completion(nil, error);
      return;
    }

    id data = [dict isKindOfClass:NSDictionary.class] ? dict[@"data"] : nil;
    id identityID = [data isKindOfClass:NSDictionary.class] ? data[@"anon_id"] : nil;
    if ([identityID isKindOfClass:NSString.class] && [identityID length] > 0) {
      completion(identityID, nil);
    } else {
      completion(nil, [QONErrors errorWithQONErrorCode:QONErrorCodeInternalError]);
    }
  }];
}

@end
