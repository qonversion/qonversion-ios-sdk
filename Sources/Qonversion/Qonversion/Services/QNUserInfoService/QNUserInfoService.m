//
//  QNUserInfoService.m
//  Qonversion
//
//  Created by Surik Sarkisyan on 18.03.2021.
//  Copyright © 2021 Qonversion Inc. All rights reserved.
//

#import "QNUserInfoService.h"
#import "QNUserInfoServiceInterface.h"
#import "QNLocalStorage.h"
#import "QNInternalConstants.h"
#import "QNUserInfoMapperInterface.h"
#import "QNAPIClient.h"

static NSString *const kVerifiedIdentityBinding = @"com.qonversion.keys.verifiedIdentityBinding";

@implementation QNUserInfoService

- (void)obtainUserInfo:(QONUserInfoCompletionHandler)completion {
  NSString *userID = [self obtainUserID];
  
  __block __weak QNUserInfoService *weakSelf = self;
  [self.apiClient userInfoRequestWithID:userID completion:^(NSDictionary * _Nullable dict, NSError * _Nullable error) {
    QONUser *user = [weakSelf.mapper mapUserInfo:dict];
    completion(user, error);
  }];
}

- (NSString *)obtainUserID {
  NSString *cachedUserID = [self.localStorage loadStringForKey:kKeyQUserDefaultsUserID];
  
  if (cachedUserID.length == 0) {
    cachedUserID = [self generateRandomUserID];
    [self.localStorage setString:cachedUserID forKey:kKeyQUserDefaultsUserID];
    [self.localStorage setString:cachedUserID forKey:kKeyQUserDefaultsOriginalUserID];
  }
  
  return cachedUserID;
}

- (void)storeIdentity:(NSString *)userID {
  [self.localStorage setString:userID forKey:kKeyQUserDefaultsUserID];
}

- (BOOL)hasVerifiedIdentityBinding {
  NSString *originalUserID = [self.localStorage loadStringForKey:kKeyQUserDefaultsOriginalUserID];
  NSString *currentUserID = [self.localStorage loadStringForKey:kKeyQUserDefaultsUserID];
  if (originalUserID.length == 0 || currentUserID.length == 0) {
    return NO;
  }
  id binding = [self.localStorage loadObjectForKey:kVerifiedIdentityBinding];
  return [binding isKindOfClass:NSDictionary.class] &&
    [currentUserID isEqual:binding[@"uid"]] &&
    [[self obtainCustomIdentityUserID] isEqual:binding[@"externalID"]];
}

- (void)markCurrentIdentityBindingVerified {
  NSString *uid = [self.localStorage loadStringForKey:kKeyQUserDefaultsUserID];
  NSString *externalID = [self obtainCustomIdentityUserID];
  if (uid.length > 0 && externalID.length > 0) {
    [self.localStorage storeObject:@{@"uid": uid, @"externalID": externalID} forKey:kVerifiedIdentityBinding];
  }
}

- (BOOL)logoutIfNeeded {
  NSString *originalUserID = [self.localStorage loadStringForKey:kKeyQUserDefaultsOriginalUserID];
  NSString *defaultUserID = [self.localStorage loadStringForKey:kKeyQUserDefaultsUserID];
  
  if ([originalUserID isEqualToString:defaultUserID]) {
    return NO;
  }
  
  [self.localStorage setString:originalUserID forKey:kKeyQUserDefaultsUserID];
  
  return YES;
}

- (void)deleteUser {
  [self.localStorage removeObjectForKey:kKeyQUserDefaultsUserID];
  [self.localStorage removeObjectForKey:kKeyQUserDefaultsOriginalUserID];
  [self.localStorage removeObjectForKey:kVerifiedIdentityBinding];
}

- (NSString *)obtainCustomIdentityUserID {
  return [self.localStorage loadStringForKey:kKeyQUserDefaultsIdentityUserID];
}

- (void)storeCustomIdentityUserID:(NSString *)userID {
  [self.localStorage setString:userID forKey:kKeyQUserDefaultsIdentityUserID];
  NSString *uid = userID.length > 0 ? [self.localStorage loadStringForKey:kKeyQUserDefaultsUserID] : nil;
  NSString *installationUID = uid.length > 0 ? [self.localStorage loadStringForKey:kKeyQUserDefaultsOriginalUserID] : nil;
  if (uid.length > 0 && installationUID.length > 0 && ![uid isEqualToString:installationUID]) {
    [self.localStorage storeObject:@{@"uid": uid, @"externalID": userID} forKey:kVerifiedIdentityBinding];
  } else if (![self hasVerifiedIdentityBinding]) {
    [self.localStorage removeObjectForKey:kVerifiedIdentityBinding];
  }
}

#pragma mark - Private

- (NSString *)generateRandomUserID {
  NSUUID *uuid = [NSUUID new];
  NSString *uuidString = [uuid.UUIDString stringByReplacingOccurrencesOfString:@"-" withString:@""];
  NSString *qonversionUID = [NSString stringWithFormat:@"%@%@%@", kKeyQUserIDPrefix, kKeyQUserIDSeparator, uuidString.lowercaseString];
  
  return qonversionUID;
}

@end
