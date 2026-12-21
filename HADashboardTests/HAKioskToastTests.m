#import <XCTest/XCTest.h>
#import "HADashboardViewController.h"
#import "HAAuthManager.h"
#import "HAToastView.h"

@interface HADashboardViewController (KioskToastTestAccess)
@property (nonatomic, strong) HAToastView *kioskToast;
@property (nonatomic, strong) id proximityWakeController;
- (void)kioskExitTapped;
@end

/// The kiosk toast used to return every five seconds while something kept
/// posting HAAuthManagerDidUpdateNotification (issue #30).
@interface HAKioskToastTests : XCTestCase
@property (nonatomic, strong) UIWindow *window;
@property (nonatomic, strong) UINavigationController *navigation;
@property (nonatomic, strong) HADashboardViewController *dashboard;
@end

@implementation HAKioskToastTests

- (void)setUp {
    [super setUp];
    [[HAAuthManager sharedManager] clearCredentials];
}

- (void)tearDown {
    self.window.hidden = YES;
    self.window.rootViewController = nil;
    self.window = nil;
    self.navigation = nil;
    self.dashboard = nil;
    [[HAAuthManager sharedManager] clearCredentials];
    [super tearDown];
}

- (void)settle {
    [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.2]];
}

- (void)showDashboard {
    self.dashboard = [[HADashboardViewController alloc] init];
    self.navigation = [[UINavigationController alloc] initWithRootViewController:self.dashboard];
    self.window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    if (@available(iOS 13.0, *)) {
        self.window.windowScene = (UIWindowScene *)[UIApplication sharedApplication].connectedScenes.anyObject;
    }
    self.window.rootViewController = self.navigation;
    self.window.hidden = NO;
    [self settle];
    XCTAssertNotNil(self.dashboard.view.window, @"the dashboard must be on screen");
}

/// Takes the toast away as its timer would, and reports whether there was one.
- (BOOL)consumeToast {
    BOOL shown = self.dashboard.kioskToast.superview != nil;
    [self.dashboard.kioskToast removeFromSuperview];
    self.dashboard.kioskToast = nil;
    return shown;
}

- (void)postAuthUpdates:(NSUInteger)count {
    for (NSUInteger i = 0; i < count; i++) {
        [[NSNotificationCenter defaultCenter] postNotificationName:HAAuthManagerDidUpdateNotification
                                                            object:[HAAuthManager sharedManager]];
        [self settle];
    }
}

- (void)testTokenRefreshesDoNotRepeatTheToast {
    [HAAuthManager sharedManager].kioskMode = YES;
    [self showDashboard];
    XCTAssertTrue([self consumeToast], @"shown once when the dashboard first appears");

    [self postAuthUpdates:5];
    XCTAssertFalse([self consumeToast]);
}

- (void)testToastShowsEachTimeKioskModeIsTurnedOn {
    [self showDashboard];
    XCTAssertFalse([self consumeToast]);
    for (NSUInteger i = 0; i < 2; i++) {
        [HAAuthManager sharedManager].kioskMode = YES;
        [self settle];
        XCTAssertTrue([self consumeToast]);
        [HAAuthManager sharedManager].kioskMode = NO;
        [self settle];
        XCTAssertFalse([self consumeToast]);
    }
}

- (void)testReturningFromSettingsDoesNotRepeatTheToast {
    [HAAuthManager sharedManager].kioskMode = YES;
    [self showDashboard];
    [self consumeToast];

    [self.navigation pushViewController:[[UIViewController alloc] init] animated:NO];
    [self settle];
    [self.navigation popViewControllerAnimated:NO];
    [self settle];
    XCTAssertFalse([self consumeToast]);
    XCTAssertTrue(self.navigation.navigationBarHidden, @"kiosk mode still applies");
}

- (void)testKioskModeTurnedOnInSettingsShowsTheToastOnReturn {
    [self showDashboard];
    [self.navigation pushViewController:[[UIViewController alloc] init] animated:NO];
    [self settle];
    [HAAuthManager sharedManager].kioskMode = YES;
    [self.navigation popViewControllerAnimated:NO];
    [self settle];
    XCTAssertTrue([self consumeToast]);
}

- (void)testAuthUpdateLeavesTheTripleTapNavigationBarVisible {
    [HAAuthManager sharedManager].kioskMode = YES;
    [self showDashboard];
    XCTAssertTrue(self.navigation.navigationBarHidden);

    [self.dashboard kioskExitTapped];
    XCTAssertFalse(self.navigation.navigationBarHidden);
    [self postAuthUpdates:1];
    XCTAssertFalse(self.navigation.navigationBarHidden);
}

- (void)testWakeOnTouchStillFollowsItsSetting {
    [HAAuthManager sharedManager].kioskMode = YES;
    [self showDashboard];
    [self consumeToast];
    XCTAssertNil(self.dashboard.proximityWakeController);

    [HAAuthManager sharedManager].proximityWakeEnabled = YES;
    [self settle];
    XCTAssertNotNil(self.dashboard.proximityWakeController);
    XCTAssertFalse([self consumeToast]);

    [HAAuthManager sharedManager].proximityWakeEnabled = NO;
    [self settle];
    XCTAssertNil(self.dashboard.proximityWakeController);
}

@end
