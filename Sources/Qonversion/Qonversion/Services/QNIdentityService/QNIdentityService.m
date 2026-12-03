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
    // An error from the request (HTTP status or error envelope) fails the identify even
    // if the body carries an anon_id (SUP3-239).
    if (error) {
      completion(nil, error);
      return;
    }

    NSDictionary *data = dict[@"data"];
    NSString *identityID = [data isKindOfClass:[NSDictionary class]] ? data[@"anon_id"] : nil;
    if ([identityID isKindOfClass:[NSString class]] && identityID.length > 0) {
      completion(identityID, nil);
    } else {
      completion(nil, [QONErrors errorWithQONErrorCode:QONErrorCodeInternalError]);
    }
  }];
}

@end
