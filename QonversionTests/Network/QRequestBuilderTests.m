#import <XCTest/XCTest.h>
#import "QNRequestBuilder.h"
#import "QNAPIConstants.h"
#import "QONRequestTrigger.h"

@interface QNRequestBuilderTests : XCTestCase
@property (nonatomic, strong) QNRequestBuilder *requestBuilder;
@end

@interface QNRequestBuilder (Private)

- (NSMutableURLRequest *)baseRequestWithURL:(NSURL *)url type:(NSString *)type;

@end

@implementation QNRequestBuilderTests

- (void)setUp {
  _requestBuilder = [[QNRequestBuilder alloc] init];
  [_requestBuilder setBaseURL:kAPIBase];
}

- (void)tearDown {
  _requestBuilder = nil;
}

- (void)testThatBuilderSetCorrectRequestSettings {
  NSURL *url = [[NSURL alloc] initWithString:@"https://api2.qonversion.io/"];
  NSURLRequest *request = [_requestBuilder baseRequestWithURL:url type:@"POST"];
  
  XCTAssertEqualObjects(request.HTTPMethod, @"POST");
  NSString *contentType = [request.allHTTPHeaderFields valueForKey:@"Content-Type"];
  
  XCTAssertNotNil(contentType);
  XCTAssertEqualObjects(contentType, @"application/json; charset=utf-8");
}

- (void)testThatInitRequestBuilderSetCorrectURL {
  NSURLRequest *request = [_requestBuilder makeInitRequestWith:@{} requestTrigger:QONRequestTriggerInit];
  XCTAssertNotNil(request);
  
  XCTAssertNotNil(request.URL);
  XCTAssertEqualObjects(request.URL.absoluteString, @"https://api2.qonversion.io/v1/user/init");
}

- (void)testThatPurchaseRequestBuilderSetCorrectURL {
  NSURLRequest *request = [_requestBuilder makePurchaseRequestWith:@{} requestTrigger:QONRequestTriggerPurchase];
  XCTAssertNotNil(request);
  
  XCTAssertNotNil(request.URL);
  XCTAssertEqualObjects(request.URL.absoluteString, @"https://api2.qonversion.io/v1/user/purchase");
}

- (void)testRemoteConfigContextKeyIsOneLiteralQueryValue {
  NSURLRequest *request = [_requestBuilder makeRemoteConfigRequestForUserId:@"user"
                                                                contextKey:@"offer+A & tag#1 20% / café"];
  XCTAssertEqualObjects(request.URL.query, @"user_id=user&context_key=offer%2BA%20%26%20tag%231%2020%25%20%2F%20caf%C3%A9");
  XCTAssertNil(request.URL.fragment);
}

- (void)testRemoteConfigListPreservesDistinctKeysAndEscapesLiteralPercent {
  NSArray *keys = @[@"offer+A", @"offer A", @"offer%20A", @"promo&sale", @"tag#1", @"a_b-1.~", @"offer+A"];
  NSURLRequest *request = [_requestBuilder makeRemoteConfigListRequestForUserId:@"user"
                                                                    contextKeys:keys
                                                         includeEmptyContextKey:YES];
  XCTAssertEqualObjects(request.URL.query, @"user_id=user&with_empty_context_key=true&context_key=offer%2BA"
                        @"&context_key=offer%20A&context_key=offer%2520A&context_key=promo%26sale"
                        @"&context_key=tag%231&context_key=a_b-1.~&context_key=offer%2BA");
  XCTAssertNil(request.URL.fragment);
}

- (void)testRemoteConfigDefaultAndAllContextsAreUnchanged {
  XCTAssertEqualObjects([_requestBuilder makeRemoteConfigRequestForUserId:@"user" contextKey:nil].URL.query,
                        @"user_id=user");
  XCTAssertEqualObjects([_requestBuilder makeRemoteConfigRequestForUserId:@"user" contextKey:@""].URL.query,
                        @"user_id=user&context_key=");
  XCTAssertEqualObjects([_requestBuilder makeRemoteConfigListRequestForUserId:@"user"].URL.query,
                        @"user_id=user&all_context_keys=true");
  XCTAssertEqualObjects([_requestBuilder makeRemoteConfigListRequestForUserId:@"user" contextKeys:@[] includeEmptyContextKey:NO].URL.query,
                        @"user_id=user&with_empty_context_key=false");
}

@end
