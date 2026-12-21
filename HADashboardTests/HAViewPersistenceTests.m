#import <XCTest/XCTest.h>
#import "HADashboardViewController.h"
#import "HAConnectionManager.h"
#import "HAAuthManager.h"
#import "HALovelaceParser.h"
#import "HAEntity.h"
#import "HACacheManager.h"
#import "HARemoteCommandHandler.h"

// -----------------------------------------------------------------------
// Expose private properties/methods for testing.
// -----------------------------------------------------------------------

@interface HADashboardViewController (ViewPersistenceTestAccess)
@property (nonatomic, assign) BOOL statesLoaded;
@property (nonatomic, assign) BOOL lovelaceLoaded;
@property (nonatomic, assign) BOOL lovelaceFetchDone;
@property (nonatomic, strong) HALovelaceDashboard *lovelaceDashboard;
@property (nonatomic, assign) NSUInteger selectedViewIndex;
@property (nonatomic, strong) UICollectionView *collectionView;

- (void)rebuildDashboard;
- (void)showLoading:(BOOL)loading message:(NSString *)message;
- (void)connectionManager:(HAConnectionManager *)manager didReceiveLovelaceDashboard:(HALovelaceDashboard *)dashboard;
- (void)saveSelectedViewSelection;
- (void)actionNavigateRequested:(NSNotification *)note;
@property (nonatomic, strong) UISegmentedControl *viewPicker;
- (void)viewPickerChanged:(UISegmentedControl *)sender;
- (void)applyKioskMode;
- (void)kioskExitTapped;
- (void)kioskHideTimerFired;
- (void)currentUserDidChange:(NSNotification *)note;
@end

@interface HARemoteCommandHandler (ViewPersistenceTestAccess)
- (void)handleSwitchDashboard:(NSDictionary *)data;
@end

@interface HAConnectionManager (ViewPersistenceTestAccess)
@property (nonatomic, strong) NSMutableDictionary<NSString *, HAEntity *> *entityStore;
@property (nonatomic, strong) HALovelaceDashboard *lovelaceDashboard;
@end

// -----------------------------------------------------------------------
// Issue #9: After an app restart or device reboot, the app always goes
// back to the first Lovelace *view* (tab), even though the selected
// *dashboard* is persisted. These tests verify the fix: the last-selected
// view is persisted per dashboard and restored on launch / dashboard load,
// with a launch-argument override and a safe fallback when the saved view
// no longer exists.
// -----------------------------------------------------------------------

@interface HAViewPersistenceTests : XCTestCase
@property (nonatomic, strong) HADashboardViewController *dashVC;
@end

@implementation HAViewPersistenceTests

- (void)setUp {
    [super setUp];
    [[HAConnectionManager sharedManager] clearEntityStore];
    [self clearStoredViewSelections];
    [[NSUserDefaults standardUserDefaults] removeObjectForKey:@"HAViewIndex"];

    self.dashVC = [[HADashboardViewController alloc] init];
    [self.dashVC loadViewIfNeeded];
    UIWindow *window = [[UIWindow alloc] initWithFrame:CGRectMake(0, 0, 1024, 768)];
    window.rootViewController = [[UINavigationController alloc] initWithRootViewController:self.dashVC];
    [window makeKeyAndVisible];
    [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
}

- (void)tearDown {
    self.dashVC = nil;
    [self clearStoredViewSelections];
    [[NSUserDefaults standardUserDefaults] removeObjectForKey:@"HAViewIndex"];
    [[HAAuthManager sharedManager] saveSelectedDashboardPath:nil];
    [[HAAuthManager sharedManager] setKioskMode:NO];
    [super tearDown];
}

// Cleans up the NSUserDefaults key this feature writes to, so tests don't
// leak state into each other or into a real device's settings.
- (void)clearStoredViewSelections {
    [[HAAuthManager sharedManager] saveCurrentUserId:nil];
    [[NSUserDefaults standardUserDefaults] removeObjectForKey:@"ha_last_selected_views"];
}

#pragma mark - Helpers

- (NSDictionary *)configWithViewPaths:(NSArray<NSString *> *)paths {
    NSMutableArray *views = [NSMutableArray array];
    for (NSString *path in paths) {
        [views addObject:@{
            @"title": path,
            @"path": path,
            @"cards": @[@{
                @"type": @"entities",
                @"entities": @[@{@"entity": @"light.test_0"}]
            }]
        }];
    }
    return @{@"views": views};
}

- (HALovelaceDashboard *)dashboardWithViewPaths:(NSArray<NSString *> *)paths {
    return [HALovelaceParser parseDashboardFromDictionary:[self configWithViewPaths:paths]];
}

- (void)populateOneEntity {
    HAConnectionManager *conn = [HAConnectionManager sharedManager];
    HAEntity *entity = [[HAEntity alloc] initWithDictionary:@{
        @"entity_id": @"light.test_0",
        @"state": @"on",
        @"attributes": @{@"friendly_name": @"Test Light"},
        @"last_changed": @"2026-03-17T02:41:00Z",
        @"last_updated": @"2026-03-17T02:41:00Z"
    }];
    conn.entityStore[@"light.test_0"] = entity;
}

#pragma mark - Fix Verification: Issue #9

/// Selecting a view on one dashboard and then loading a *different*
/// dashboard, then coming back to the first, should restore the view
/// that was selected on the first dashboard (not reset to 0).
- (void)testFix_PersistsLastSelectedViewPerDashboard {
    [self populateOneEntity];

    HALovelaceDashboard *dashboardA = [self dashboardWithViewPaths:@[@"home", @"climate", @"security"]];

    self.dashVC.lovelaceLoaded = NO;
    [self.dashVC connectionManager:[HAConnectionManager sharedManager] didReceiveLovelaceDashboard:dashboardA];
    XCTAssertEqual(self.dashVC.selectedViewIndex, 0, @"First load should start at view 0");

    // User taps to view index 2 ("security") on dashboard A.
    self.dashVC.selectedViewIndex = 2;
    [self.dashVC saveSelectedViewSelection];

    // Switch to a different dashboard (simulates HAAuthManager path change).
    [[HAAuthManager sharedManager] saveSelectedDashboardPath:@"other-dashboard"];
    self.dashVC.lovelaceLoaded = NO;
    HALovelaceDashboard *dashboardB = [self dashboardWithViewPaths:@[@"only-view"]];
    [self.dashVC connectionManager:[HAConnectionManager sharedManager] didReceiveLovelaceDashboard:dashboardB];
    XCTAssertEqual(self.dashVC.selectedViewIndex, 0, @"Other dashboard has no saved view yet, should default to 0");

    // Switch back to dashboard A (nil / default path).
    [[HAAuthManager sharedManager] saveSelectedDashboardPath:nil];
    self.dashVC.lovelaceLoaded = NO;
    [self.dashVC connectionManager:[HAConnectionManager sharedManager] didReceiveLovelaceDashboard:dashboardA];

    XCTAssertEqual(self.dashVC.selectedViewIndex, 2,
                   @"Returning to dashboard A should restore its own last-selected view (index 2), "
                   @"not reset to view 0.");
}

/// Simulates an app restart: the view index is NOT persisted in the VC
/// (it's a fresh instance), only in HAAuthManager-backed storage. A new
/// HADashboardViewController loading the same dashboard should restore it.
- (void)testFix_RestoresSavedViewOnFreshLaunch {
    [self populateOneEntity];
    [[HAAuthManager sharedManager] saveSelectedDashboardPath:nil];

    HALovelaceDashboard *dashboard = [self dashboardWithViewPaths:@[@"home", @"climate", @"security"]];

    self.dashVC.lovelaceLoaded = NO;
    [self.dashVC connectionManager:[HAConnectionManager sharedManager] didReceiveLovelaceDashboard:dashboard];
    self.dashVC.selectedViewIndex = 1; // "climate"
    [self.dashVC saveSelectedViewSelection];

    // Simulate app restart: brand-new view controller instance, same
    // persisted NSUserDefaults state.
    HADashboardViewController *freshVC = [[HADashboardViewController alloc] init];
    [freshVC loadViewIfNeeded];
    UIWindow *window = [[UIWindow alloc] initWithFrame:CGRectMake(0, 0, 1024, 768)];
    window.rootViewController = [[UINavigationController alloc] initWithRootViewController:freshVC];
    [window makeKeyAndVisible];

    [freshVC connectionManager:[HAConnectionManager sharedManager] didReceiveLovelaceDashboard:dashboard];

    XCTAssertEqual(freshVC.selectedViewIndex, 1,
                   @"A fresh launch should restore the previously-selected view (index 1), "
                   @"not always land back on view 0 (Issue #9).");
}

/// If the previously-selected view has since been removed from the
/// dashboard, restoring must fall back to view 0 rather than crashing
/// or pointing at an out-of-range/wrong index.
- (void)testFix_RemovedViewFallsBackToZero {
    [self populateOneEntity];
    [[HAAuthManager sharedManager] saveSelectedDashboardPath:nil];

    HALovelaceDashboard *original = [self dashboardWithViewPaths:@[@"home", @"climate", @"security"]];
    self.dashVC.lovelaceLoaded = NO;
    [self.dashVC connectionManager:[HAConnectionManager sharedManager] didReceiveLovelaceDashboard:original];
    self.dashVC.selectedViewIndex = 2; // "security"
    [self.dashVC saveSelectedViewSelection];

    // Dashboard reconfigured server-side: "security" view removed.
    HALovelaceDashboard *reduced = [self dashboardWithViewPaths:@[@"home", @"climate"]];
    self.dashVC.lovelaceLoaded = NO;
    [self.dashVC connectionManager:[HAConnectionManager sharedManager] didReceiveLovelaceDashboard:reduced];

    XCTAssertEqual(self.dashVC.selectedViewIndex, 0,
                   @"When the saved view no longer exists, restore should fall back to view 0.");
}

/// The -HAViewIndex launch argument (used by the screenshot test harness)
/// must still override any persisted selection.
- (void)testFix_LaunchArgumentOverridesPersistedSelection {
    [self populateOneEntity];
    [[HAAuthManager sharedManager] saveSelectedDashboardPath:nil];

    HALovelaceDashboard *dashboard = [self dashboardWithViewPaths:@[@"home", @"climate", @"security"]];
    self.dashVC.lovelaceLoaded = NO;
    [self.dashVC connectionManager:[HAConnectionManager sharedManager] didReceiveLovelaceDashboard:dashboard];
    self.dashVC.selectedViewIndex = 2;
    [self.dashVC saveSelectedViewSelection];

    // -HAViewIndex 1 should win even though index 2 was persisted.
    [[NSUserDefaults standardUserDefaults] setInteger:1 forKey:@"HAViewIndex"];

    HADashboardViewController *freshVC = [[HADashboardViewController alloc] init];
    [freshVC loadViewIfNeeded];
    UIWindow *window = [[UIWindow alloc] initWithFrame:CGRectMake(0, 0, 1024, 768)];
    window.rootViewController = [[UINavigationController alloc] initWithRootViewController:freshVC];
    [window makeKeyAndVisible];

    [freshVC connectionManager:[HAConnectionManager sharedManager] didReceiveLovelaceDashboard:dashboard];

    XCTAssertEqual(freshVC.selectedViewIndex, 1,
                   @"-HAViewIndex launch argument must override the persisted view selection.");
}

/// Views can be reordered server-side (e.g. user drags a tab in the HA
/// Lovelace UI). Because views are matched by their stable `path`, not
/// positional index, the restored view should follow the path even when
/// its index in the array changes.
- (void)testFix_PathBasedRestoreSurvivesReordering {
    [self populateOneEntity];
    [[HAAuthManager sharedManager] saveSelectedDashboardPath:nil];

    HALovelaceDashboard *original = [self dashboardWithViewPaths:@[@"home", @"climate", @"security"]];
    self.dashVC.lovelaceLoaded = NO;
    [self.dashVC connectionManager:[HAConnectionManager sharedManager] didReceiveLovelaceDashboard:original];
    self.dashVC.selectedViewIndex = 2; // "security" at index 2
    [self.dashVC saveSelectedViewSelection];

    // Server reorders views: "security" is now at index 0.
    HALovelaceDashboard *reordered = [self dashboardWithViewPaths:@[@"security", @"home", @"climate"]];
    self.dashVC.lovelaceLoaded = NO;
    [self.dashVC connectionManager:[HAConnectionManager sharedManager] didReceiveLovelaceDashboard:reordered];

    XCTAssertEqual(self.dashVC.selectedViewIndex, 0,
                   @"Path-based matching should find \"security\" at its new index (0) after reordering, "
                   @"rather than resetting to the old positional index or view 0 by coincidence.");

    HALovelaceView *restoredView = reordered.views[self.dashVC.selectedViewIndex];
    XCTAssertEqualObjects(restoredView.path, @"security");
}

#pragma mark - Cached cold launch

/// Runs the real launch sequence (viewWillAppear loads the disk cache, then the
/// live config arrives) with `savedPath` stored as the last-selected view.
- (void)launchWithCachedPaths:(NSArray<NSString *> *)cachedPaths
                    livePaths:(NSArray<NSString *> *)livePaths
                    savedPath:(NSString *)savedPath
                        kiosk:(BOOL)kiosk
                       verify:(void (^)(NSUInteger cachedIndex, NSUInteger liveIndex))verify {
    HAAuthManager *auth = [HAAuthManager sharedManager];
    HAConnectionManager *conn = [HAConnectionManager sharedManager];
    HACacheManager *cache = [HACacheManager sharedManager];
    NSString *serverURL = @"http://127.0.0.1:1"; // nothing listens here
    [auth saveServerURL:serverURL token:@"test"];
    [auth saveSelectedDashboardPath:nil];
    [auth setKioskMode:kiosk];
    cache.serverURL = serverURL;
    [cache clearAllCaches];
    XCTAssertTrue([cache writeJSONSync:[self configWithViewPaths:cachedPaths]
                                toFile:@"dashboard-config-_default.json"]);
    [self populateOneEntity];
    [auth saveLastSelectedView:@{@"path": savedPath} forDashboardPath:nil];

    HADashboardViewController *freshVC = [[HADashboardViewController alloc] init];
    [freshVC loadViewIfNeeded];
    [freshVC viewWillAppear:NO];
    XCTAssertTrue(freshVC.lovelaceLoaded, @"Precondition: the cached dashboard must have been loaded");
    NSUInteger cachedIndex = freshVC.selectedViewIndex;
    [freshVC connectionManager:conn didReceiveLovelaceDashboard:[self dashboardWithViewPaths:livePaths]];
    NSUInteger liveIndex = freshVC.selectedViewIndex;

    [freshVC viewWillDisappear:NO];
    [conn disconnect];
    [conn clearEntityStore];
    [cache clearAllCaches];
    [auth clearCredentials];
    verify(cachedIndex, liveIndex);
}

- (void)testCachedLaunchRestoresSavedView {
    NSArray *paths = @[@"home", @"climate", @"security"];
    for (NSNumber *kiosk in @[@NO, @YES]) {
        [self launchWithCachedPaths:paths livePaths:paths savedPath:@"security" kiosk:kiosk.boolValue
                             verify:^(NSUInteger cachedIndex, NSUInteger liveIndex) {
            XCTAssertEqual(cachedIndex, 2, @"The first cached render must show the saved view (kiosk=%@)", kiosk);
            XCTAssertEqual(liveIndex, 2, @"The live config must keep the saved view (kiosk=%@)", kiosk);
        }];
    }
}

/// Views reordered on the server while the app was closed: the cached index
/// no longer points at the same view once the live config arrives.
- (void)testCachedLaunchFollowsViewReorderedOnServer {
    [self launchWithCachedPaths:@[@"home", @"climate", @"security"]
                      livePaths:@[@"security", @"home", @"climate"]
                      savedPath:@"security" kiosk:NO
                         verify:^(NSUInteger cachedIndex, NSUInteger liveIndex) {
        XCTAssertEqual(cachedIndex, 2);
        XCTAssertEqual(liveIndex, 0);
    }];
}

- (void)testRemoteDashboardSwitchRestoresThatDashboardsView {
    [self populateOneEntity];
    HAAuthManager *auth = [HAAuthManager sharedManager];
    HAConnectionManager *conn = [HAConnectionManager sharedManager];
    HALovelaceDashboard *dashboard = [self dashboardWithViewPaths:@[@"home", @"climate", @"security"]];
    [self.dashVC connectionManager:conn didReceiveLovelaceDashboard:dashboard];
    self.dashVC.selectedViewIndex = 2;
    [self.dashVC saveSelectedViewSelection];
    [auth saveLastSelectedView:@{@"path": @"climate"} forDashboardPath:@"other"];

    [[[HARemoteCommandHandler alloc] init] handleSwitchDashboard:@{@"dashboard": @"other"}];
    // A selection made before the new config arrives still belongs to the old dashboard.
    [self.dashVC saveSelectedViewSelection];
    [self.dashVC connectionManager:conn didReceiveLovelaceDashboard:dashboard];

    XCTAssertEqual(self.dashVC.selectedViewIndex, 1);
    XCTAssertEqualObjects([auth lastSelectedViewForDashboardPath:nil][@"path"], @"security");
}

- (void)testNavigateByIndexAcceptsZeroButNotUnknownNames {
    [self populateOneEntity];
    HAConnectionManager *conn = [HAConnectionManager sharedManager];
    HALovelaceDashboard *dashboard = [self dashboardWithViewPaths:@[@"home", @"climate", @"security"]];
    conn.lovelaceDashboard = dashboard;
    [self.dashVC connectionManager:conn didReceiveLovelaceDashboard:dashboard];
    void (^navigate)(NSString *) = ^(NSString *path) {
        [self.dashVC actionNavigateRequested:[NSNotification notificationWithName:@"test" object:nil
                                                                         userInfo:@{@"path": path}]];
    };
    navigate(@"2");
    XCTAssertEqual(self.dashVC.selectedViewIndex, 2);
    navigate(@"no-such-view");
    XCTAssertEqual(self.dashVC.selectedViewIndex, 2, @"An unknown name must not be read as index 0");
    navigate(@"0");
    XCTAssertEqual(self.dashVC.selectedViewIndex, 0);
}

#pragma mark - Listed views (subview / visible)

- (HALovelaceDashboard *)dashboardWithViewOptions:(NSArray<NSDictionary *> *)options {
    NSMutableArray *views = [NSMutableArray array];
    for (NSDictionary *extra in options) {
        NSMutableDictionary *view = [[[self configWithViewPaths:@[extra[@"path"]]][@"views"] firstObject] mutableCopy];
        [view addEntriesFromDictionary:extra];
        [views addObject:view];
    }
    return [HALovelaceParser parseDashboardFromDictionary:@{@"views": views}];
}

/// home, detail (subview), climate, off (visible: false), mine (user "me"), security
- (HALovelaceDashboard *)mixedDashboard {
    return [self dashboardWithViewOptions:@[
        @{@"path": @"home"},
        @{@"path": @"detail", @"subview": @YES},
        @{@"path": @"climate", @"visible": @YES},
        @{@"path": @"off", @"visible": @NO},
        @{@"path": @"mine", @"visible": @[@{@"user": @"someone"}, @{@"user": @"me"}]},
        @{@"path": @"security"},
    ]];
}

- (NSArray<NSString *> *)pickerTitles {
    NSMutableArray *titles = [NSMutableArray array];
    for (NSUInteger i = 0; i < self.dashVC.viewPicker.numberOfSegments; i++) {
        [titles addObject:[self.dashVC.viewPicker titleForSegmentAtIndex:i]];
    }
    return titles;
}

- (void)navigateTo:(NSString *)path {
    [self.dashVC actionNavigateRequested:[NSNotification notificationWithName:@"test" object:nil
                                                                     userInfo:@{@"path": path}]];
}

- (void)showDashboard:(HALovelaceDashboard *)dashboard {
    [self populateOneEntity];
    HAConnectionManager *conn = [HAConnectionManager sharedManager];
    conn.lovelaceDashboard = dashboard;
    [self.dashVC connectionManager:conn didReceiveLovelaceDashboard:dashboard];
}

- (void)testListedViewsPerUser {
    HALovelaceDashboard *d = [self mixedDashboard];
    NSMutableIndexSet *withMine = [NSMutableIndexSet indexSetWithIndex:0];
    [withMine addIndex:2]; [withMine addIndex:4]; [withMine addIndex:5];
    NSMutableIndexSet *withoutMine = [withMine mutableCopy];
    [withoutMine removeIndex:4];
    XCTAssertEqualObjects([d listedViewIndexesForUserId:@"me"], withMine);
    XCTAssertEqualObjects([d listedViewIndexesForUserId:@"other"], withoutMine);
    XCTAssertEqualObjects([d listedViewIndexesForUserId:nil], withMine, @"An unknown user must not lose views");
}

- (void)testMalformedVisibilityKeepsHAsBehaviour {
    HALovelaceDashboard *d = [self dashboardWithViewOptions:@[
        @{@"path": @"string", @"visible": @"me"},               // not a list: HA shows the tab
        @{@"path": @"null", @"visible": [NSNull null], @"subview": [NSNull null]},
        @{@"path": @"empty", @"visible": @[]},                  // names nobody
        @{@"path": @"junk", @"visible": @[@"me", @42, @{}]},    // no {user: id} entries
    ]];
    XCTAssertEqualObjects([d listedViewIndexesForUserId:@"me"],
                          [NSIndexSet indexSetWithIndexesInRange:NSMakeRange(0, 2)]);
}

- (void)testNextAndPreviousListedViewStopAtEnds {
    HALovelaceDashboard *d = [self mixedDashboard];
    XCTAssertEqual([d listedViewIndexFromIndex:0 forward:YES userId:@"me"], 2);
    XCTAssertEqual([d listedViewIndexFromIndex:2 forward:YES userId:@"me"], 4);
    XCTAssertEqual([d listedViewIndexFromIndex:2 forward:YES userId:@"other"], 5);
    XCTAssertEqual([d listedViewIndexFromIndex:5 forward:YES userId:@"me"], NSNotFound);
    XCTAssertEqual([d listedViewIndexFromIndex:2 forward:NO userId:@"me"], 0);
    XCTAssertEqual([d listedViewIndexFromIndex:0 forward:NO userId:@"me"], NSNotFound);
    // From an unlisted view, to its listed neighbours
    XCTAssertEqual([d listedViewIndexFromIndex:1 forward:YES userId:@"me"], 2);
    XCTAssertEqual([d listedViewIndexFromIndex:1 forward:NO userId:@"me"], 0);
}

- (void)testAllViewsHiddenStillShowsFirstView {
    [self showDashboard:[self dashboardWithViewOptions:@[
        @{@"path": @"a", @"visible": @NO}, @{@"path": @"b", @"subview": @YES}]]];
    XCTAssertEqual(self.dashVC.selectedViewIndex, 0);
    XCTAssertTrue(self.dashVC.viewPicker.hidden);
    XCTAssertEqual([self.dashVC.lovelaceDashboard listedViewIndexFromIndex:0 forward:YES userId:nil], NSNotFound);
}

- (void)testFirstLaunchOpensFirstListedView {
    [self showDashboard:[self dashboardWithViewOptions:@[
        @{@"path": @"hidden", @"visible": @NO}, @{@"path": @"home"}, @{@"path": @"climate"}]]];
    XCTAssertEqual(self.dashVC.selectedViewIndex, 1);
}

- (void)testPickerListsOnlyListedViewsAndMapsSegments {
    [[HAAuthManager sharedManager] saveCurrentUserId:@"other"];
    [self showDashboard:[self mixedDashboard]];
    XCTAssertEqualObjects([self pickerTitles], (@[@"home", @"climate", @"security"]));
    XCTAssertEqual(self.dashVC.viewPicker.selectedSegmentIndex, 0);

    self.dashVC.viewPicker.selectedSegmentIndex = 2;
    [self.dashVC viewPickerChanged:self.dashVC.viewPicker];
    XCTAssertEqual(self.dashVC.selectedViewIndex, 5, @"Segment 2 is the view at index 5");
    XCTAssertEqual(self.dashVC.viewPicker.selectedSegmentIndex, 2);
}

- (void)testPickerFollowsCurrentUser {
    HAAuthManager *auth = [HAAuthManager sharedManager];
    [self showDashboard:[self mixedDashboard]];
    XCTAssertTrue([[self pickerTitles] containsObject:@"mine"], @"Shown until the user is known");
    [auth saveCurrentUserId:@"other"];
    [self.dashVC currentUserDidChange:nil];
    XCTAssertFalse([[self pickerTitles] containsObject:@"mine"]);
    // Signing in as another account must forget the old user
    [auth saveServerURL:@"http://127.0.0.1:1" token:@"test"];
    XCTAssertNil(auth.currentUserId);
    [auth clearCredentials];
}

- (void)testNavigateOpensUnlistedViewsWithNoSegmentSelected {
    [self showDashboard:[self mixedDashboard]];
    for (NSString *path in @[@"detail", @"off"]) {
        [self navigateTo:path];
        XCTAssertEqualObjects(self.dashVC.lovelaceDashboard.views[self.dashVC.selectedViewIndex].path, path);
        XCTAssertEqual(self.dashVC.viewPicker.selectedSegmentIndex, UISegmentedControlNoSegment);
        XCTAssertFalse(self.dashVC.viewPicker.hidden);
    }
}

- (void)testSubviewOfSingleViewDashboardCanBeLeft {
    [self showDashboard:[self dashboardWithViewOptions:@[
        @{@"path": @"home"}, @{@"path": @"detail", @"subview": @YES}]]];
    XCTAssertTrue(self.dashVC.viewPicker.hidden, @"One listed view needs no picker");
    [self navigateTo:@"detail"];
    XCTAssertFalse(self.dashVC.viewPicker.hidden, @"The picker is the only way back");
}

#pragma mark - Kiosk picker

- (void)testKioskPickerStaysVisibleAndClearOfTheCards {
    [[HAAuthManager sharedManager] setKioskMode:YES];
    [self showDashboard:[self dashboardWithViewPaths:@[@"home", @"climate"]]];
    void (^check)(NSString *) = ^(NSString *step) {
        [self.dashVC.view layoutIfNeeded];
        XCTAssertFalse(self.dashVC.viewPicker.hidden, @"%@", step);
        XCTAssertGreaterThanOrEqual(CGRectGetMinY(self.dashVC.collectionView.frame),
                                    CGRectGetMaxY(self.dashVC.viewPicker.frame), @"%@", step);
    };
    check(@"after rebuild");
    [self.dashVC applyKioskMode];
    check(@"after auth update");
    [self.dashVC kioskExitTapped];
    check(@"after triple tap");
    [self.dashVC kioskHideTimerFired];
    check(@"after hide timer");
}

/// Token refreshes post this too; one that leaves kiosk mode as it was skips
/// the picker in applyKioskMode, so the rebuild has to keep it right.
- (void)testKioskPickerIsRightAfterAuthNotificationsWithKioskUnchanged {
    HAAuthManager *auth = [HAAuthManager sharedManager];
    [auth setKioskMode:YES];
    void (^postAuthUpdate)(void) = ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:HAAuthManagerDidUpdateNotification object:auth];
    };
    postAuthUpdate();
    [self showDashboard:[self dashboardWithViewPaths:@[@"home", @"climate"]]];
    XCTAssertFalse(self.dashVC.viewPicker.hidden);
    postAuthUpdate();
    XCTAssertFalse(self.dashVC.viewPicker.hidden);
    XCTAssertEqualObjects([self pickerTitles], (@[@"home", @"climate"]));

    [self showDashboard:[self dashboardWithViewPaths:@[@"home"]]];
    postAuthUpdate();
    XCTAssertTrue(self.dashVC.viewPicker.hidden, @"one view needs no picker");

    [self showDashboard:[self dashboardWithViewPaths:@[@"home", @"climate"]]];
    postAuthUpdate();
    [self.dashVC.view layoutIfNeeded];
    XCTAssertFalse(self.dashVC.viewPicker.hidden);
    XCTAssertGreaterThanOrEqual(CGRectGetMinY(self.dashVC.collectionView.frame),
                                CGRectGetMaxY(self.dashVC.viewPicker.frame));
}

@end
