#import <XCTest/XCTest.h>
#import "HAViewSwipeController.h"
#import "HADashboardViewController.h"
#import "HAProximityWakeController.h"
#import "HAThermostatGaugeCell.h"
#import "HAConnectionManager.h"
#import "HAAuthManager.h"
#import "HALovelaceParser.h"
#import "HAEntity.h"

@interface HAViewSwipeController (TestAccess)
- (void)handlePan:(UIPanGestureRecognizer *)gesture;
@end

@interface HADashboardViewController (ViewSwipeTestAccess)
@property (nonatomic, assign) NSUInteger selectedViewIndex;
@property (nonatomic, strong) UICollectionView *collectionView;
@property (nonatomic, strong) UISegmentedControl *viewPicker;
@property (nonatomic, strong) HAViewSwipeController *viewSwipeController;
- (void)connectionManager:(HAConnectionManager *)manager didReceiveLovelaceDashboard:(HALovelaceDashboard *)dashboard;
- (void)actionNavigateRequested:(NSNotification *)note;
@end

@interface HAConnectionManager (ViewSwipeTestAccess)
@property (nonatomic, strong) NSMutableDictionary<NSString *, HAEntity *> *entityStore;
@property (nonatomic, strong) HALovelaceDashboard *lovelaceDashboard;
@end

@interface HAThermostatGaugeCell (ViewSwipeTestAccess)
@property (nonatomic, strong) UIPanGestureRecognizer *thumbPanGesture;
@end

@interface HAProximityWakeController (ViewSwipeTestAccess)
- (void)dim;
- (void)wake;
@end

/// A pan whose movement the test chooses.
@interface HAFakePan : UIPanGestureRecognizer
@property (nonatomic, assign) CGPoint fakeTranslation;
@property (nonatomic, assign) CGPoint fakeVelocity;
@property (nonatomic, assign) UIGestureRecognizerState fakeState;
@end
@implementation HAFakePan
- (CGPoint)translationInView:(UIView *)view { return self.fakeTranslation; }
- (CGPoint)velocityInView:(UIView *)view { return self.fakeVelocity; }
- (UIGestureRecognizerState)state { return self.fakeState; }
@end

@interface HAFakeTouch : UITouch
@property (nonatomic, strong) UIView *fakeView;
@end
@implementation HAFakeTouch
- (UIView *)view { return self.fakeView; }
@end

/// Stands in for a wake controller that reports its state.
@interface HAFakeWakeController : NSObject
@property (nonatomic, assign, getter=isSleeping) BOOL sleeping;
@end
@implementation HAFakeWakeController
- (void)stop {}
@end

@interface HAViewSwipeTests : XCTestCase
@property (nonatomic, strong) UIWindow *window;
@property (nonatomic, strong) UICollectionView *collectionView;
@property (nonatomic, strong) UIView *card;
@property (nonatomic, strong) HAViewSwipeController *swipe;
@property (nonatomic, strong) NSMutableArray<NSNumber *> *swipes;
@property (nonatomic, assign) BOOL enabled;
@end

@implementation HAViewSwipeTests

- (void)setUp {
    [super setUp];
    self.window = [[UIWindow alloc] initWithFrame:CGRectMake(0, 0, 1000, 700)];
    UIView *root = [[UIView alloc] initWithFrame:self.window.bounds];
    [self.window addSubview:root];
    self.collectionView = [[UICollectionView alloc] initWithFrame:root.bounds
                                             collectionViewLayout:[[UICollectionViewFlowLayout alloc] init]];
    [root addSubview:self.collectionView];
    self.card = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 300, 200)];
    [self.collectionView addSubview:self.card];
    self.swipes = [NSMutableArray array];
    self.enabled = YES;
    __weak typeof(self) weakSelf = self;
    self.swipe = [[HAViewSwipeController alloc] initWithCollectionView:self.collectionView
        isEnabled:^BOOL { return weakSelf.enabled; }
        onSwipe:^(BOOL forward) { [weakSelf.swipes addObject:@(forward)]; }];
}

- (void)tearDown {
    HAAuthManager *auth = [HAAuthManager sharedManager];
    [auth setKioskMode:NO];
    [auth setSwipeBetweenViews:YES];
    [auth saveCurrentUserId:nil];
    [auth saveSelectedDashboardPath:nil];
    [[NSUserDefaults standardUserDefaults] removeObjectForKey:@"ha_last_selected_views"];
    [[NSUserDefaults standardUserDefaults] removeObjectForKey:@"ha_swipe_between_views"];
    [[HAConnectionManager sharedManager] clearEntityStore];
    self.window = nil;
    [super tearDown];
}

#pragma mark - Where a swipe may start

- (BOOL)receivesTouchOn:(UIView *)view {
    HAFakeTouch *touch = [[HAFakeTouch alloc] init];
    touch.fakeView = view;
    return [self.swipe gestureRecognizer:self.swipe.panGesture shouldReceiveTouch:touch];
}

- (void)testStartsOnEmptySpaceCardsAndButtons {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.card addSubview:button];
    XCTAssertTrue([self receivesTouchOn:self.collectionView]);
    XCTAssertTrue([self receivesTouchOn:self.card]);
    XCTAssertTrue([self receivesTouchOn:button]);
}

- (void)testNeverStartsOnDragControls {
    for (Class cls in @[[UISlider class], [UISwitch class], [UISegmentedControl class]]) {
        UIView *control = [[cls alloc] init];
        UIView *inner = [[UIView alloc] init]; // touches can land on private subviews
        [control addSubview:inner];
        [self.card addSubview:control];
        XCTAssertFalse([self receivesTouchOn:control], @"%@", cls);
        XCTAssertFalse([self receivesTouchOn:inner], @"%@", cls);
    }
}

- (void)testOnlyOverflowingScrollersKeepTheirDrags {
    UIScrollView *scroller = [[UIScrollView alloc] initWithFrame:CGRectMake(0, 0, 200, 30)];
    UIView *chip = [[UIView alloc] init];
    [scroller addSubview:chip];
    [self.card addSubview:scroller];
    scroller.contentSize = CGSizeMake(200, 30);
    XCTAssertTrue([self receivesTouchOn:chip]);
    scroller.contentSize = CGSizeMake(200, 900); // e.g. the calendar list
    XCTAssertTrue([self receivesTouchOn:chip]);
    scroller.contentSize = CGSizeMake(500, 30);
    XCTAssertFalse([self receivesTouchOn:chip]);
}

- (void)testSettingOffRefusesTouches {
    self.enabled = NO;
    XCTAssertFalse([self receivesTouchOn:self.collectionView]);
}

#pragma mark - Gesture priorities

- (void)testThermostatThumbGoesFirstAndScrollingWaits {
    HAThermostatGaugeCell *cell = [[HAThermostatGaugeCell alloc] initWithFrame:CGRectMake(0, 0, 300, 400)];
    [self.collectionView addSubview:cell];
    UIPanGestureRecognizer *pan = self.swipe.panGesture;
    UIPanGestureRecognizer *thumb = cell.thumbPanGesture;
    XCTAssertNotNil(thumb);
    XCTAssertTrue([self.swipe gestureRecognizer:pan shouldRequireFailureOfGestureRecognizer:thumb]);
    XCTAssertFalse([self.swipe gestureRecognizer:pan shouldBeRequiredToFailByGestureRecognizer:thumb]);

    UIPanGestureRecognizer *scroll = self.collectionView.panGestureRecognizer;
    XCTAssertFalse([self.swipe gestureRecognizer:pan shouldRequireFailureOfGestureRecognizer:scroll]);
    XCTAssertTrue([self.swipe gestureRecognizer:pan shouldBeRequiredToFailByGestureRecognizer:scroll]);
}

- (void)testThermostatDeclinesDragsAwayFromItsThumb {
    HAThermostatGaugeCell *cell = [[HAThermostatGaugeCell alloc] initWithFrame:CGRectMake(0, 0, 300, 400)];
    XCTAssertFalse([(id<UIGestureRecognizerDelegate>)cell gestureRecognizerShouldBegin:cell.thumbPanGesture],
                   @"Otherwise the swipe would wait on it over the whole card");
}

#pragma mark - Direction, distance and speed

- (BOOL)beginsWithVelocity:(CGPoint)velocity {
    HAFakePan *pan = [[HAFakePan alloc] init];
    pan.fakeVelocity = velocity;
    [self.swipe setValue:pan forKey:@"panGesture"];
    return [self.swipe gestureRecognizerShouldBegin:pan];
}

- (void)testBeginsOnlyOnClearlyHorizontalMovement {
    XCTAssertTrue([self beginsWithVelocity:CGPointMake(300, 0)]);
    XCTAssertTrue([self beginsWithVelocity:CGPointMake(-300, 100)]);
    XCTAssertFalse([self beginsWithVelocity:CGPointMake(300, 200)], @"diagonal");
    XCTAssertFalse([self beginsWithVelocity:CGPointMake(20, -400)], @"scroll");
    XCTAssertFalse([self beginsWithVelocity:CGPointZero]);
}

- (void)endPanWithDistance:(CGFloat)distance velocity:(CGFloat)velocity state:(UIGestureRecognizerState)state {
    HAFakePan *pan = [[HAFakePan alloc] init];
    pan.fakeTranslation = CGPointMake(distance, 0);
    pan.fakeVelocity = CGPointMake(velocity, 0);
    pan.fakeState = state;
    [self.swipe handlePan:pan];
}

- (void)testSwipeThresholds {
    // The collection view is 1000 pt wide, so a slow drag needs 150 pt
    UIGestureRecognizerState ended = UIGestureRecognizerStateEnded;
    [self endPanWithDistance:-149 velocity:0 state:ended];
    [self endPanWithDistance:-10 velocity:-900 state:ended];  // a twitch
    [self endPanWithDistance:-300 velocity:900 state:ended];  // flung back
    [self endPanWithDistance:-300 velocity:0 state:UIGestureRecognizerStateChanged];
    [self endPanWithDistance:-300 velocity:0 state:UIGestureRecognizerStateCancelled];
    XCTAssertEqualObjects(self.swipes, @[]);

    [self endPanWithDistance:-150 velocity:0 state:ended];
    [self endPanWithDistance:150 velocity:0 state:ended];
    [self endPanWithDistance:-30 velocity:-900 state:ended];
    XCTAssertEqualObjects(self.swipes, (@[@YES, @NO, @YES]));
}

#pragma mark - Dimmed screen

- (void)testRefusesToBeginUnderACoveringView {
    XCTAssertTrue([self beginsWithVelocity:CGPointMake(300, 0)]);
    UIView *overlay = [[UIView alloc] initWithFrame:self.window.bounds];
    [self.window addSubview:overlay];
    XCTAssertFalse([self beginsWithVelocity:CGPointMake(300, 0)]);
    XCTAssertFalse([self receivesTouchOn:self.collectionView]);
    overlay.alpha = 0.0; // fading out after a wake: touches already pass through
    XCTAssertTrue([self beginsWithVelocity:CGPointMake(300, 0)]);
    overlay.alpha = 1.0;
    overlay.frame = CGRectMake(0, 0, 200, 40); // e.g. the camera indicator
    XCTAssertTrue([self beginsWithVelocity:CGPointMake(300, 0)]);
}

- (void)testRefusesToBeginWhileTheScreenIsDimmed {
    HAProximityWakeController *wake = [[HAProximityWakeController alloc] initWithWindow:self.window];
    [wake dim];
    XCTAssertFalse([self beginsWithVelocity:CGPointMake(300, 0)]);
    XCTAssertFalse([self receivesTouchOn:self.collectionView]);
    [wake wake];
    XCTAssertTrue([self beginsWithVelocity:CGPointMake(300, 0)]);
    [wake stop];
}

#pragma mark - On the dashboard

- (HADashboardViewController *)dashboardShowingViews:(NSArray<NSDictionary *> *)options {
    HAConnectionManager *conn = [HAConnectionManager sharedManager];
    conn.entityStore[@"light.test"] = [[HAEntity alloc] initWithDictionary:@{
        @"entity_id": @"light.test", @"state": @"on", @"attributes": @{@"friendly_name": @"Test"}}];
    NSMutableArray *views = [NSMutableArray array];
    for (NSDictionary *extra in options) {
        NSMutableDictionary *view = [@{@"title": extra[@"path"],
            @"cards": @[@{@"type": @"entities", @"entities": @[@"light.test"]}]} mutableCopy];
        [view addEntriesFromDictionary:extra];
        [views addObject:view];
    }
    HADashboardViewController *vc = [[HADashboardViewController alloc] init];
    self.window.rootViewController = [[UINavigationController alloc] initWithRootViewController:vc];
    [vc loadViewIfNeeded];
    vc.view.frame = self.window.bounds;
    [vc.view layoutIfNeeded];
    HALovelaceDashboard *dashboard = [HALovelaceParser parseDashboardFromDictionary:@{@"views": views}];
    conn.lovelaceDashboard = dashboard;
    [vc connectionManager:conn didReceiveLovelaceDashboard:dashboard];
    return vc;
}

- (void)swipeForward:(BOOL)forward on:(HADashboardViewController *)vc {
    HAFakePan *pan = [[HAFakePan alloc] init];
    pan.fakeTranslation = CGPointMake(forward ? -400 : 400, 0);
    pan.fakeState = UIGestureRecognizerStateEnded;
    [vc.viewSwipeController handlePan:pan];
}

- (void)testSwipingSkipsUnlistedViewsStopsAtEndsAndIsRemembered {
    HAAuthManager *auth = [HAAuthManager sharedManager];
    for (NSNumber *kiosk in @[@NO, @YES]) {
        [[NSUserDefaults standardUserDefaults] removeObjectForKey:@"ha_last_selected_views"];
        [auth setKioskMode:kiosk.boolValue];
        HADashboardViewController *vc = [self dashboardShowingViews:@[
            @{@"path": @"home"}, @{@"path": @"detail", @"subview": @YES},
            @{@"path": @"off", @"visible": @NO}, @{@"path": @"last"}]];
        [self swipeForward:NO on:vc];
        XCTAssertEqual(vc.selectedViewIndex, 0, @"No wrap at the first view");
        [self swipeForward:YES on:vc];
        XCTAssertEqual(vc.selectedViewIndex, 3);
        XCTAssertEqual(vc.viewPicker.selectedSegmentIndex, 1);
        XCTAssertEqualObjects([auth lastSelectedViewForDashboardPath:nil][@"path"], @"last");
        [self swipeForward:YES on:vc];
        XCTAssertEqual(vc.selectedViewIndex, 3, @"No wrap at the last view");
        [self swipeForward:NO on:vc];
        XCTAssertEqual(vc.selectedViewIndex, 0);
    }
}

- (void)testSwipingLeavesASubview {
    HADashboardViewController *vc = [self dashboardShowingViews:@[
        @{@"path": @"home"}, @{@"path": @"detail", @"subview": @YES}, @{@"path": @"last"}]];
    [vc actionNavigateRequested:[NSNotification notificationWithName:@"test" object:nil userInfo:@{@"path": @"detail"}]];
    XCTAssertEqual(vc.selectedViewIndex, 1);
    [self swipeForward:YES on:vc];
    XCTAssertEqual(vc.selectedViewIndex, 2);
}

- (void)testNewViewStartsAtItsTopAndEndsInPlace {
    HADashboardViewController *vc = [self dashboardShowingViews:@[@{@"path": @"home"}, @{@"path": @"last"}]];
    CGFloat top = vc.collectionView.contentOffset.y;
    vc.collectionView.contentOffset = CGPointMake(0, 300);
    [self swipeForward:YES on:vc];
    XCTAssertEqualWithAccuracy(vc.collectionView.contentOffset.y, top, 0.5);
    XCTAssertTrue(CGAffineTransformIsIdentity(vc.collectionView.transform));
}

- (void)testDashboardGestureRefusesWhileTheWakeControllerSleeps {
    HADashboardViewController *vc = [self dashboardShowingViews:@[@{@"path": @"home"}, @{@"path": @"last"}]];
    HAViewSwipeController *swipe = vc.viewSwipeController;
    HAFakeTouch *touch = [[HAFakeTouch alloc] init];
    touch.fakeView = vc.collectionView;
    HAFakePan *pan = [[HAFakePan alloc] init];
    pan.fakeVelocity = CGPointMake(-300, 0);
    [swipe setValue:pan forKey:@"panGesture"];
    HAFakeWakeController *wake = [[HAFakeWakeController alloc] init];
    [vc setValue:wake forKey:@"proximityWakeController"];
    for (NSNumber *sleeping in @[@YES, @NO]) {
        wake.sleeping = sleeping.boolValue;
        XCTAssertEqual([swipe gestureRecognizer:pan shouldReceiveTouch:touch], !sleeping.boolValue);
        XCTAssertEqual([swipe gestureRecognizerShouldBegin:pan], !sleeping.boolValue);
    }
    [vc setValue:nil forKey:@"proximityWakeController"];
}

- (void)testDashboardGestureFollowsTheSetting {
    HADashboardViewController *vc = [self dashboardShowingViews:@[@{@"path": @"home"}, @{@"path": @"last"}]];
    HAViewSwipeController *swipe = vc.viewSwipeController;
    HAFakeTouch *touch = [[HAFakeTouch alloc] init];
    touch.fakeView = vc.collectionView;
    XCTAssertTrue([HAAuthManager sharedManager].swipeBetweenViews, @"On by default");
    XCTAssertTrue([swipe gestureRecognizer:swipe.panGesture shouldReceiveTouch:touch]);
    [[HAAuthManager sharedManager] setSwipeBetweenViews:NO];
    XCTAssertFalse([swipe gestureRecognizer:swipe.panGesture shouldReceiveTouch:touch]);
}

@end
