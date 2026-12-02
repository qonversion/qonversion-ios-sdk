//
//  QNUserInfoServiceTests.m
//  QonversionTests
//
//  Created by Surik Sarkisyan on 19.03.2021.
//  Copyright © 2021 Qonversion Inc. All rights reserved.
//

#import <XCTest/XCTest.h>
#import <OCMock/OCMock.h>

#import "XCTestCase+Unmock.h"

#import "QNUserInfoService.h"
#import "QNLocalStorage.h"

@interface QNUserInfoServiceTests : XCTestCase

@property (nonatomic, strong) QNUserInfoService *service;
@property (nonatomic, strong) id<QNLocalStorage> mockLocalStorage;

@end

@implementation QNUserInfoServiceTests

- (void)setUp {
  [super setUp];
  
  self.service = [QNUserInfoService new];
  self.mockLocalStorage = OCMStrictProtocolMock(@protocol(QNLocalStorage));
  
  self.service.localStorage = self.mockLocalStorage;
}

- (void)tearDown {
  self.service = nil;
  
  [self unmock:self.mockLocalStorage];
    
  [super tearDown];
}

- (void)testObtainUserID_userDefaultsNotEmpty {
  // given
  NSString *storedUserIDKey = [self storedUserIDKey];
  NSString *randomUUID = [self randomUUID];
  
  OCMStub([self.mockLocalStorage loadStringForKey:storedUserIDKey]).andReturn(randomUUID);
  
  OCMExpect([self.mockLocalStorage loadStringForKey:storedUserIDKey]);
  
  // when
  NSString *resultUserID = [self.service obtainUserID];
  
  // then
  OCMVerify([self.mockLocalStorage loadStringForKey:storedUserIDKey]);
  XCTAssertTrue([resultUserID isEqualToString:randomUUID]);
}

- (void)testOriginalUserIsNotAnIdentitySwitch {
  OCMStub([self.mockLocalStorage loadStringForKey:[self originalUserIDKey]]).andReturn(@"installation_uid");
  OCMStub([self.mockLocalStorage loadStringForKey:[self storedUserIDKey]]).andReturn(@"installation_uid");
  OCMStub([self.mockLocalStorage loadStringForKey:@"com.qonversion.keys.identityUserID"]).andReturn(@"login");
  OCMStub([self.mockLocalStorage loadObjectForKey:@"com.qonversion.keys.verifiedIdentityBinding"]).andReturn(nil);
  OCMExpect([self.mockLocalStorage setString:@"login" forKey:@"com.qonversion.keys.identityUserID"]);
  OCMReject([self.mockLocalStorage storeObject:OCMOCK_ANY forKey:@"com.qonversion.keys.verifiedIdentityBinding"]);
  OCMExpect([self.mockLocalStorage removeObjectForKey:@"com.qonversion.keys.verifiedIdentityBinding"]);

  [self.service storeCustomIdentityUserID:@"login"];
  XCTAssertFalse([self.service hasVerifiedIdentityBinding]);
  OCMVerifyAll(self.mockLocalStorage);
}

- (void)testDistinctCurrentUserWithoutAVerifiedBindingIsNotAnIdentitySwitch {
  OCMStub([self.mockLocalStorage loadStringForKey:[self originalUserIDKey]]).andReturn(@"installation_uid");
  OCMStub([self.mockLocalStorage loadStringForKey:[self storedUserIDKey]]).andReturn(@"linked_uid");
  OCMStub([self.mockLocalStorage loadObjectForKey:@"com.qonversion.keys.verifiedIdentityBinding"]).andReturn(nil);

  XCTAssertFalse([self.service hasVerifiedIdentityBinding]);
}

- (void)testVerificationCanPersistForTheInstallationUid {
  OCMStub([self.mockLocalStorage loadStringForKey:[self originalUserIDKey]]).andReturn(@"installation_uid");
  OCMStub([self.mockLocalStorage loadStringForKey:[self storedUserIDKey]]).andReturn(@"installation_uid");
  OCMStub([self.mockLocalStorage loadStringForKey:@"com.qonversion.keys.identityUserID"]).andReturn(@"login");
  NSString *key = @"com.qonversion.keys.verifiedIdentityBinding";
  NSDictionary *expected = @{@"uid": @"installation_uid", @"externalID": @"login"};
  __block NSDictionary *binding;
  OCMStub([self.mockLocalStorage loadObjectForKey:key]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSDictionary *value = binding;
    [invocation setReturnValue:&value];
  });
  OCMExpect([self.mockLocalStorage storeObject:expected forKey:key])
    .andDo(^(NSInvocation *invocation) {
      __unsafe_unretained NSDictionary *value;
      [invocation getArgument:&value atIndex:2];
      binding = value;
    });
  XCTAssertFalse([self.service hasVerifiedIdentityBinding]);
  [self.service markCurrentIdentityBindingVerified];
  XCTAssertTrue([self.service hasVerifiedIdentityBinding]);
  OCMVerifyAll(self.mockLocalStorage);
}

- (void)testVerifiedBindingMatchesCurrentUidAndExternalId {
  OCMStub([self.mockLocalStorage loadStringForKey:[self originalUserIDKey]]).andReturn(@"installation_uid");
  OCMStub([self.mockLocalStorage loadStringForKey:[self storedUserIDKey]]).andReturn(@"linked_uid");
  OCMStub([self.mockLocalStorage loadStringForKey:@"com.qonversion.keys.identityUserID"]).andReturn(@"login");
  NSDictionary *binding = @{@"uid": @"linked_uid", @"externalID": @"login"};
  OCMStub([self.mockLocalStorage loadObjectForKey:@"com.qonversion.keys.verifiedIdentityBinding"]).andReturn(binding);
  OCMExpect([self.mockLocalStorage setString:@"login" forKey:@"com.qonversion.keys.identityUserID"]);
  OCMExpect([self.mockLocalStorage storeObject:binding forKey:@"com.qonversion.keys.verifiedIdentityBinding"]);

  [self.service storeCustomIdentityUserID:@"login"];
  XCTAssertTrue([self.service hasVerifiedIdentityBinding]);
  OCMVerifyAll(self.mockLocalStorage);
}

- (void)testVerifiedBindingForPreviousUidIsRejected {
  OCMStub([self.mockLocalStorage loadStringForKey:[self originalUserIDKey]]).andReturn(@"installation_uid");
  OCMStub([self.mockLocalStorage loadStringForKey:[self storedUserIDKey]]).andReturn(@"restored_uid");
  OCMStub([self.mockLocalStorage loadStringForKey:@"com.qonversion.keys.identityUserID"]).andReturn(@"login");
  NSDictionary *binding = @{@"uid": @"linked_uid", @"externalID": @"login"};
  OCMStub([self.mockLocalStorage loadObjectForKey:@"com.qonversion.keys.verifiedIdentityBinding"]).andReturn(binding);

  XCTAssertFalse([self.service hasVerifiedIdentityBinding]);
}

- (void)testVerifiedBindingWithDifferentExternalIdIsRejected {
  OCMStub([self.mockLocalStorage loadStringForKey:[self originalUserIDKey]]).andReturn(@"installation_uid");
  OCMStub([self.mockLocalStorage loadStringForKey:[self storedUserIDKey]]).andReturn(@"linked_uid");
  OCMStub([self.mockLocalStorage loadStringForKey:@"com.qonversion.keys.identityUserID"]).andReturn(@"replacement");
  NSDictionary *binding = @{@"uid": @"linked_uid", @"externalID": @"login"};
  OCMStub([self.mockLocalStorage loadObjectForKey:@"com.qonversion.keys.verifiedIdentityBinding"]).andReturn(binding);

  XCTAssertFalse([self.service hasVerifiedIdentityBinding]);
}

- (void)testMissingOriginalUserDoesNotProveAnIdentitySwitch {
  OCMStub([self.mockLocalStorage loadStringForKey:[self originalUserIDKey]]).andReturn(nil);
  OCMStub([self.mockLocalStorage loadStringForKey:[self storedUserIDKey]]).andReturn(@"linked_uid");

  XCTAssertFalse([self.service hasVerifiedIdentityBinding]);
}

- (void)testDeleteUser {
  // given
  NSString *storedUserIDKey = [self storedUserIDKey];
  NSString *originalUserIDKey = [self originalUserIDKey];
  
  OCMExpect([self.mockLocalStorage removeObjectForKey:storedUserIDKey]);
  OCMExpect([self.mockLocalStorage removeObjectForKey:originalUserIDKey]);
  OCMExpect([self.mockLocalStorage removeObjectForKey:@"com.qonversion.keys.verifiedIdentityBinding"]);
  
  // when
  [self.service deleteUser];
  
  // then
  OCMVerify([self.mockLocalStorage removeObjectForKey:storedUserIDKey]);
  OCMVerify([self.mockLocalStorage removeObjectForKey:originalUserIDKey]);
  OCMVerify([self.mockLocalStorage removeObjectForKey:@"com.qonversion.keys.verifiedIdentityBinding"]);
}

- (void)testStoreIdentity {
  // given
  NSString *testID = @"some_test_id";
  NSString *key = @"com.qonversion.keys.storedUserID";
  
  OCMExpect([self.mockLocalStorage setString:testID forKey:key]);
  
  // when
  [self.service storeIdentity:testID];
  
  // then
  OCMVerifyAll(self.mockLocalStorage);
}

#pragma mark - Helpers

- (NSString *)storedUserIDKey {
  return @"com.qonversion.keys.storedUserID";
}

- (NSString *)originalUserIDKey {
  return @"com.qonversion.keys.originalUserID";
}

- (NSString *)randomUUID {
  return @"some-random-uuid";
}

- (NSString *)formattedRandomUUID {
  return @"QON_somerandomuuid";
}

- (id)mockUUIDWithString:(NSString *)uuidString {
  id uuidMock = OCMClassMock([NSUUID class]);
  OCMStub([uuidMock new]).andReturn(uuidMock);
  OCMStub([uuidMock UUIDString]).andReturn(uuidString);
}

@end
