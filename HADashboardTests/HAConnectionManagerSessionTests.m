#import <XCTest/XCTest.h>
#import "HAConnectionManager.h"
#import "HAConnectionManager+TestAccess.h"
#import "HAWebSocketClient.h"

@interface HAConnectionManager (SessionTestAccess)
@property (nonatomic, strong) HAWebSocketClient *wsClient;
@end

/// An authenticated client that records commands instead of sending them.
@interface HARecordingWebSocketClient : HAWebSocketClient
@property (nonatomic, strong) NSMutableArray<NSDictionary *> *commands; // message id = index + 1
@end

@implementation HARecordingWebSocketClient
- (instancetype)init {
    self = [super initWithURL:[NSURL URLWithString:@"ws://127.0.0.1:1"] token:@"test"];
    if (self) _commands = [NSMutableArray array];
    return self;
}
- (BOOL)isAuthenticated { return YES; }
- (NSInteger)sendCommand:(NSDictionary *)command {
    [self.commands addObject:command];
    return (NSInteger)self.commands.count;
}
@end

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

@end
