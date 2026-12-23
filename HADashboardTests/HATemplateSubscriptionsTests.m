#import <XCTest/XCTest.h>
#import "HATemplateSubscriptions.h"
#import "HARecordingWebSocketClient.h"
#import "HAConnectionManager+TestAccess.h"
#import "HADashboardViewController.h"
#import "HADashboardConfig.h"
#import "HALovelaceParser.h"
#import "HAEntity.h"

@interface HADashboardViewController (TemplateTestAccess)
@property (nonatomic, assign) BOOL statesLoaded;
@property (nonatomic, assign) BOOL lovelaceFetchDone;
@property (nonatomic, strong) HALovelaceDashboard *lovelaceDashboard;
@property (nonatomic, strong) HADashboardConfig *dashboardConfig;
@property (nonatomic, strong) NSMutableSet<NSIndexPath *> *pendingReloadPaths;
- (void)rebuildDashboard;
- (void)entityDidUpdate:(NSNotification *)notification;
@end

/// Templates rendered by Home Assistant over the WebSocket (issue #33).
@interface HATemplateSubscriptionsTests : XCTestCase
@property (nonatomic, strong) HAConnectionManager *manager;
@property (nonatomic, strong) HARecordingWebSocketClient *client;
@property (nonatomic, strong) HATemplateSubscriptions *templates;
@property (nonatomic, assign) NSUInteger changes;
@end

@implementation HATemplateSubscriptionsTests

- (void)setUp {
    [super setUp];
    [self useManager:[[HAConnectionManager alloc] init]];
}

- (void)tearDown {
    self.templates = nil;
    [self.manager cancelReconnect];
    self.manager.wsClient = nil;
    self.manager = nil;
    [super tearDown];
}

- (void)useManager:(HAConnectionManager *)manager {
    self.manager = manager;
    self.client = [[HARecordingWebSocketClient alloc] init];
    manager.wsClient = self.client;
    self.templates = [[HATemplateSubscriptions alloc] initWithConnectionManager:manager];
    __weak typeof(self) weakSelf = self;
    self.templates.onChange = ^{ weakSelf.changes++; };
}

- (NSArray<NSDictionary *> *)commandsOfType:(NSString *)type {
    return [self.client.commands filteredArrayUsingPredicate:
        [NSPredicate predicateWithFormat:@"type == %@", type]];
}

- (NSUInteger)renderCount {
    return [self commandsOfType:@"render_template"].count;
}

/// Message id of the newest subscription to a template.
- (NSNumber *)idOfTemplate:(NSString *)templateString {
    NSUInteger index = [self.client.commands indexOfObjectWithOptions:NSEnumerationReverse
        passingTest:^BOOL(NSDictionary *command, NSUInteger i, BOOL *stop) {
            return [command[@"template"] isEqual:templateString];
        }];
    XCTAssertNotEqual(index, (NSUInteger)NSNotFound);
    return @(index + 1);
}

- (void)render:(NSString *)templateString as:(id)result {
    [self.manager webSocketClient:self.client didReceiveMessage:@{
        @"type": @"event", @"id": [self idOfTemplate:templateString], @"event": @{@"result": result}}];
    [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
}

- (void)refuse:(NSString *)templateString {
    [self.manager webSocketClient:self.client didReceiveMessage:@{
        @"type": @"result", @"id": [self idOfTemplate:templateString], @"success": @NO,
        @"error": @{@"code": @"template_error", @"message": @"refused"}}];
}

- (void)reconnect {
    [self.manager webSocketClient:self.client didDisconnectWithError:nil];
    [self.manager cancelReconnect];
    self.client = [[HARecordingWebSocketClient alloc] init];
    self.manager.wsClient = self.client;
    [[NSNotificationCenter defaultCenter] postNotificationName:HAConnectionManagerDidConnectNotification
                                                        object:self.manager];
}

- (void)testPushedResultsReplaceTheText {
    [self.templates setActiveTemplates:[NSSet setWithObject:@"{{ a }}"]];
    XCTAssertEqualObjects([self.templates textForTemplate:@"{{ a }}"], @"");

    [self render:@"{{ a }}" as:@"one"];
    [self render:@"{{ a }}" as:@"two"];
    [self render:@"{{ a }}" as:@"two"];

    XCTAssertEqualObjects([self.templates textForTemplate:@"{{ a }}"], @"two");
    XCTAssertEqual(self.changes, 2u);
    XCTAssertEqual([self renderCount], 1u);
}

- (void)testOnlyActiveTemplatesStaySubscribed {
    [self.templates setActiveTemplates:[NSSet setWithObjects:@"{{ a }}", @"{{ b }}", nil]];
    [self render:@"{{ a }}" as:@"one"];
    NSNumber *dropped = [self idOfTemplate:@"{{ b }}"];

    [self.templates setActiveTemplates:[NSSet setWithObject:@"{{ a }}"]];

    XCTAssertEqual([self renderCount], 2u, @"the remaining template must not be subscribed again");
    XCTAssertEqualObjects([self.templates textForTemplate:@"{{ a }}"], @"one");
    XCTAssertEqualObjects([[self commandsOfType:@"unsubscribe_events"] valueForKey:@"subscription"], @[dropped]);
}

- (void)testRefusedTemplateIsNotRetriedUntilTheNextConnection {
    NSSet *active = [NSSet setWithObject:@"{{ a }}"];
    [self.templates setActiveTemplates:active];
    [self refuse:@"{{ a }}"];
    XCTAssertEqualObjects([self.templates textForTemplate:@"{{ a }}"], @"{{ a }}");

    [self.templates setActiveTemplates:active];
    [self.templates setActiveTemplates:active];
    XCTAssertEqual([self renderCount], 1u);

    [self reconnect];
    XCTAssertEqual([self renderCount], 1u, @"once on the new connection");
}

- (void)testReconnectSubscribesAgainAndKeepsTheText {
    [self.templates setActiveTemplates:[NSSet setWithObject:@"{{ a }}"]];
    [self render:@"{{ a }}" as:@"one"];
    [self reconnect];
    XCTAssertEqual([self renderCount], 1u);
    XCTAssertEqualObjects([self.templates textForTemplate:@"{{ a }}"], @"one");

    [self refuse:@"{{ a }}"];
    XCTAssertEqualObjects([self.templates textForTemplate:@"{{ a }}"], @"one");
}

- (void)testLostConnectionIsNotARefusal {
    [self.templates setActiveTemplates:[NSSet setWithObject:@"{{ a }}"]];
    [self.manager webSocketClient:self.client didDisconnectWithError:nil];
    XCTAssertEqualObjects([self.templates textForTemplate:@"{{ a }}"], @"");
}

- (void)testReleaseUnsubscribes {
    [self.templates setActiveTemplates:[NSSet setWithObject:@"{{ a }}"]];
    self.templates = nil;
    XCTAssertEqual([self commandsOfType:@"unsubscribe_events"].count, 1u);
}

- (void)testResultsAreShownAsText {
    NSDictionary *expected = @{@"a": @"a", @"21.5": @21.5, @"0.1": @0.1, @"7": @7, @"true": @YES,
                               @"false": @NO, @"[1,\"b\"]": @[@1, @"b"], @"{\"k\":1}": @{@"k": @1}, @"": [NSNull null]};
    [expected enumerateKeysAndObjectsUsingBlock:^(NSString *text, id result, BOOL *stop) {
        XCTAssertEqualObjects([HATemplateSubscriptions textForResult:result], text);
    }];
}

#pragma mark - Dashboard

- (void)testDashboardSubscribesOnceAndKeepsTheTextAcrossRebuilds {
    [self useManager:[HAConnectionManager sharedManager]];
    NSString *source = @"{{ states('sensor.a') }}";
    HADashboardViewController *dashboard = [[HADashboardViewController alloc] init];
    [dashboard loadViewIfNeeded];
    dashboard.statesLoaded = YES;
    dashboard.lovelaceFetchDone = YES;
    dashboard.lovelaceDashboard = [HALovelaceParser parseDashboardFromDictionary:@{
        @"views": @[@{@"cards": @[@{@"type": @"markdown", @"content": source}]}]}];
    NSString *(^content)(void) = ^NSString *{
        HADashboardConfigItem *item = dashboard.dashboardConfig.sections.firstObject.items.firstObject;
        return item.customProperties[@"markdown_content"];
    };

    [dashboard rebuildDashboard];
    XCTAssertEqualObjects(content(), @"", @"the source must not flash");
    [self render:source as:@"21"];
    XCTAssertEqualObjects(content(), @"21");
    XCTAssertEqual(dashboard.pendingReloadPaths.count, 1u);

    HAEntity *entity = [[HAEntity alloc] initWithDictionary:@{@"entity_id": @"sensor.a", @"state": @"1", @"attributes": @{}}];
    for (NSUInteger i = 0; i < 5; i++) {
        [dashboard entityDidUpdate:[NSNotification notificationWithName:@"test" object:nil userInfo:@{@"entity": entity}]];
    }
    [dashboard rebuildDashboard];
    XCTAssertEqualObjects(content(), @"21");
    XCTAssertEqual([self renderCount], 1u, @"state changes and rebuilds must not ask again");
}

@end
