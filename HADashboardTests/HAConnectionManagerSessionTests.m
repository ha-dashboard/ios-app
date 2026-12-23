#import <XCTest/XCTest.h>
#import "HAConnectionManager.h"
#import "HAConnectionManager+TestAccess.h"
#import "HARecordingWebSocketClient.h"
#import "HAAuthManager.h"

/// State that belongs to one authenticated WebSocket session.
@interface HAConnectionManagerSessionTests : XCTestCase
@property (nonatomic, strong) HAConnectionManager *manager;
@property (nonatomic, strong) HARecordingWebSocketClient *client;
@end

@implementation HAConnectionManagerSessionTests

- (void)setUp {
    [super setUp];
    self.manager = [[HAConnectionManager alloc] init];
    [self replaceClient];
}

- (void)tearDown {
    [self.manager cancelReconnect];
    self.manager = nil;
    [[HAAuthManager sharedManager] saveCurrentUserId:nil];
    self.client = nil;
    [super tearDown];
}

- (void)replaceClient {
    self.client = [[HARecordingWebSocketClient alloc] init];
    self.manager.wsClient = self.client;
}

- (void)drainMainQueue {
    [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
}

- (void)receiveEventForId:(NSInteger)messageId {
    [self.manager webSocketClient:self.client
                didReceiveMessage:@{@"type": @"event", @"id": @(messageId), @"event": @{@"result": @"x"}}];
    [self drainMainQueue];
}

#pragma mark - Dropped connection

- (void)testDroppedConnectionForgetsSubscriptions {
    __block NSUInteger events = 0;
    NSInteger subscription = [self.manager subscribeWithCommand:@{@"type": @"test"}
                                                        handler:^(NSDictionary *event) { events++; }];
    [self receiveEventForId:subscription];
    XCTAssertEqual(events, 1u);

    [self.manager webSocketClient:self.client didDisconnectWithError:nil];
    [self replaceClient];
    // The new socket reuses the id for something else.
    [self receiveEventForId:subscription];
    XCTAssertEqual(events, 1u);
}

- (void)testDroppedConnectionFailsPendingCommands {
    __block NSError *failure = nil;
    __block NSUInteger completions = 0;
    [self.manager sendCommand:@{@"type": @"test"} completion:^(id result, NSError *error) {
        failure = error;
        completions++;
    }];

    [self.manager webSocketClient:self.client didDisconnectWithError:nil];
    XCTAssertEqual(completions, 1u);
    XCTAssertNotNil(failure);

    [self replaceClient];
    [self.manager webSocketClient:self.client
                didReceiveMessage:@{@"type": @"result", @"id": @1, @"success": @YES, @"result": @{}}];
    XCTAssertEqual(completions, 1u, @"another command's result must not reach it");
}

- (void)testLateDisconnectOfAReplacedClientKeepsNewSubscriptions {
    HAWebSocketClient *replaced = self.client;
    [self replaceClient];
    __block NSUInteger events = 0;
    NSInteger subscription = [self.manager subscribeWithCommand:@{@"type": @"test"}
                                                        handler:^(NSDictionary *event) { events++; }];
    [self.manager webSocketClient:replaced didDisconnectWithError:nil];
    [self receiveEventForId:subscription];
    XCTAssertEqual(events, 1u);
}

#pragma mark - Current user

- (NSUInteger)indexOfCommand:(NSString *)key value:(NSString *)value {
    return [self.client.commands indexOfObjectPassingTest:^BOOL(NSDictionary *command, NSUInteger i, BOOL *stop) {
        return [command[key] isEqual:value];
    }];
}

- (BOOL)subscribedToStarted {
    return [self indexOfCommand:@"event_type" value:@"homeassistant_started"] != NSNotFound;
}

/// Authenticates and answers auth/current_user; a nil user is a refusal.
- (void)connectAsUser:(NSDictionary *)user {
    [self.manager webSocketClientDidAuthenticate:self.client];
    NSUInteger index = [self indexOfCommand:@"type" value:@"auth/current_user"];
    XCTAssertNotEqual(index, (NSUInteger)NSNotFound);
    XCTAssertFalse([self subscribedToStarted], @"must wait for the answer");
    [self.manager webSocketClient:self.client didReceiveMessage:@{
        @"type": @"result", @"id": @(index + 1), @"success": @(user != nil),
        user ? @"result" : @"error": user ?: @{@"code": @"unknown_command", @"message": @"Unknown command."},
    }];
}

- (void)testNonAdministratorIsKnownAndSkipsTheRefusedSubscription {
    [self expectationForNotification:HAConnectionManagerCurrentUserDidChangeNotification
                              object:self.manager handler:nil];
    [self connectAsUser:@{@"id": @"abc", @"is_admin": @NO}];
    [self waitForExpectationsWithTimeout:1 handler:nil];

    XCTAssertEqualObjects([HAAuthManager sharedManager].currentUserId, @"abc");
    XCTAssertTrue(self.manager.currentUserIsKnown);
    XCTAssertFalse(self.manager.currentUserIsAdmin);
    XCTAssertFalse([self subscribedToStarted]);
}

- (void)testAdministratorSubscribesToStarted {
    [self connectAsUser:@{@"id": @"abc", @"is_admin": @YES}];
    XCTAssertTrue(self.manager.currentUserIsAdmin);
    XCTAssertTrue([self subscribedToStarted]);
}

- (void)testUnknownUserSubscribesToStartedAsBefore {
    [self connectAsUser:nil];
    XCTAssertFalse(self.manager.currentUserIsKnown);
    XCTAssertFalse(self.manager.currentUserIsAdmin);
    XCTAssertTrue([self subscribedToStarted]);
}

- (void)testConnectionLostBeforeTheAnswerSubscribesToNothing {
    [self.manager webSocketClientDidAuthenticate:self.client];
    [self.manager webSocketClient:self.client didDisconnectWithError:nil];
    XCTAssertFalse([self subscribedToStarted]);
    XCTAssertFalse(self.manager.currentUserIsKnown);
}

/// The id is already stored on a later connection, but the rights are not.
- (void)testReturningUserIsAskedAboutAgain {
    [[HAAuthManager sharedManager] saveCurrentUserId:@"abc"];
    [self connectAsUser:@{@"id": @"abc", @"is_admin": @YES}];
    XCTAssertTrue(self.manager.currentUserIsAdmin);

    [self.manager webSocketClient:self.client didDisconnectWithError:nil];
    XCTAssertFalse(self.manager.currentUserIsKnown);
    XCTAssertFalse(self.manager.currentUserIsAdmin);

    [self replaceClient];
    [self connectAsUser:@{@"id": @"abc", @"is_admin": @NO}];
    XCTAssertTrue(self.manager.currentUserIsKnown);
    XCTAssertFalse([self subscribedToStarted]);
}

@end
