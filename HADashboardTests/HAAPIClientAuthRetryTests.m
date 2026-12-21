#import <XCTest/XCTest.h>
#import <objc/runtime.h>
#import "HAAPIClient.h"
#import "HAAuthManager.h"
#import "NSMutableURLRequest+HAHelpers.h"

/// Answers every request in-process so the tests can count what the client sends.
@interface HAAuthRetryStubProtocol : NSURLProtocol
@end

static NSMutableArray<NSURLRequest *> *sStubRequests;
static NSInteger (^sStubStatus)(NSURLRequest *request);

@implementation HAAuthRetryStubProtocol

+ (BOOL)canInitWithRequest:(NSURLRequest *)request {
    return [request.URL.host isEqualToString:@"ha-auth-retry.test"];
}

+ (NSURLRequest *)canonicalRequestForRequest:(NSURLRequest *)request { return request; }

- (void)startLoading {
    BOOL isRefresh = [self.request.URL.path isEqualToString:@"/auth/token"];
    NSInteger status = 200;
    @synchronized([HAAuthRetryStubProtocol class]) {
        [sStubRequests addObject:self.request];
        if (!isRefresh) status = sStubStatus(self.request);
    }
    NSString *body = isRefresh ? @"{\"access_token\":\"fresh\",\"expires_in\":1800}" : @"{}";
    NSHTTPURLResponse *response = [[NSHTTPURLResponse alloc] initWithURL:self.request.URL
        statusCode:status HTTPVersion:@"HTTP/1.1" headerFields:@{@"Content-Type": @"application/json"}];
    [self.client URLProtocol:self didReceiveResponse:response cacheStoragePolicy:NSURLCacheStorageNotAllowed];
    [self.client URLProtocol:self didLoadData:[body dataUsingEncoding:NSUTF8StringEncoding]];
    [self.client URLProtocolDidFinishLoading:self];
}

- (void)stopLoading {}

@end

@interface NSMutableURLRequest (HAAuthRetryStub)
@end

@implementation NSMutableURLRequest (HAAuthRetryStub)
+ (NSURLSessionConfiguration *)haRetryTest_sessionConfiguration {
    NSURLSessionConfiguration *configuration = [self haRetryTest_sessionConfiguration]; // the original
    configuration.protocolClasses = @[[HAAuthRetryStubProtocol class]];
    return configuration;
}
@end

/// Home Assistant answers 401, not 403, when a user is not allowed to do
/// something. With OAuth the token refresh then succeeds and the retry is
/// refused again, which used to repeat without end (issue #33).
@interface HAAPIClientAuthRetryTests : XCTestCase
@property (nonatomic, strong) HAAPIClient *client;
@end

@implementation HAAPIClientAuthRetryTests

- (void)swapSessionConfiguration {
    method_exchangeImplementations(
        class_getClassMethod([NSMutableURLRequest class], @selector(ha_defaultSessionConfiguration)),
        class_getClassMethod([NSMutableURLRequest class], @selector(haRetryTest_sessionConfiguration)));
}

- (void)setUp {
    [super setUp];
    [self swapSessionConfiguration];
    sStubRequests = [NSMutableArray array];
    sStubStatus = ^NSInteger(NSURLRequest *request) { return 401; };
    [[HAAuthManager sharedManager] saveOAuthCredentials:@"http://ha-auth-retry.test"
        accessToken:@"stale" refreshToken:@"refresh" expiresIn:3600];
    self.client = [[HAAPIClient alloc] initWithBaseURL:[NSURL URLWithString:@"http://ha-auth-retry.test/api"]
                                                 token:@"stale"];
}

- (void)tearDown {
    [self.client cancelAllRequests];
    [[HAAuthManager sharedManager] clearCredentials];
    [self swapSessionConfiguration];
    [super tearDown];
}

- (NSUInteger)requestCountForPath:(NSString *)path {
    @synchronized([HAAuthRetryStubProtocol class]) {
        return [sStubRequests filteredArrayUsingPredicate:
            [NSPredicate predicateWithFormat:@"URL.path == %@", path]].count;
    }
}

/// A looping client never completes, so wait a fixed time and count instead of
/// waiting for the completion.
- (void)letRequestsSettle {
    [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:1.0]];
}

- (void)testRefusedJSONRequestIsRetriedOnceThenFails {
    __block NSError *failure = nil;
    __block NSUInteger completions = 0;
    // The request camera registration makes, which needs an administrator.
    [self.client postJSONAtPath:@"config/config_entries/flow" body:@{} completion:^(id response, NSError *error) {
        failure = error;
        completions++;
    }];
    [self letRequestsSettle];

    XCTAssertEqual([self requestCountForPath:@"/api/config/config_entries/flow"], 2u);
    XCTAssertEqual([self requestCountForPath:@"/auth/token"], 1u);
    XCTAssertEqual(completions, 1u);
    XCTAssertEqualObjects(failure.domain, @"HAAPIClient");
    XCTAssertEqual(failure.code, 401);
}

- (void)testRefusedTemplateRequestIsRetriedOnceThenFails {
    __block NSError *failure = nil;
    [self.client renderTemplate:@"{{ 1 }}" completion:^(id response, NSError *error) { failure = error; }];
    [self letRequestsSettle];

    XCTAssertEqual([self requestCountForPath:@"/api/template"], 2u);
    XCTAssertEqual([self requestCountForPath:@"/auth/token"], 1u);
    XCTAssertEqual(failure.code, 401);
}

/// The limit belongs to each request: one that is being retried must not use
/// up another's retry.
- (void)testConcurrentRefusedRequestsEachGetOneRetry {
    __block NSUInteger failures = 0;
    for (NSString *path in @[@"one", @"two"]) {
        [self.client getJSONAtPath:path completion:^(id response, NSError *error) {
            if (error.code == 401) failures++;
        }];
    }
    [self letRequestsSettle];

    XCTAssertEqual([self requestCountForPath:@"/api/one"], 2u);
    XCTAssertEqual([self requestCountForPath:@"/api/two"], 2u);
    XCTAssertEqual(failures, 2u);
}

- (void)testExpiredTokenIsRefreshedAndRetried {
    sStubStatus = ^NSInteger(NSURLRequest *request) {
        BOOL fresh = [[request valueForHTTPHeaderField:@"Authorization"] isEqualToString:@"Bearer fresh"];
        return fresh ? 200 : 401;
    };
    __block id result = nil;
    __block NSError *failure = nil;
    [self.client getJSONAtPath:@"states" completion:^(id response, NSError *error) {
        result = response;
        failure = error;
    }];
    [self letRequestsSettle];

    XCTAssertEqualObjects(result, @{});
    XCTAssertNil(failure);
    XCTAssertEqual([self requestCountForPath:@"/api/states"], 2u);
}

/// A long-lived token cannot be refreshed, so there is nothing to retry with.
- (void)testLongLivedTokenIsNotRetried {
    [[HAAuthManager sharedManager] saveServerURL:@"http://ha-auth-retry.test" token:@"stale"];
    __block NSError *failure = nil;
    [self.client getJSONAtPath:@"states" completion:^(id response, NSError *error) { failure = error; }];
    [self letRequestsSettle];

    XCTAssertEqual([self requestCountForPath:@"/api/states"], 1u);
    XCTAssertEqual([self requestCountForPath:@"/auth/token"], 0u);
    XCTAssertEqual(failure.code, 401);
}

@end
