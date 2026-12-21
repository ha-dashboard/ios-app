#import <UIKit/UIKit.h>

/// The app's only window class, used by both launch paths: the scene delegate
/// (iOS 13+/Catalyst) and the app delegate (iOS 9–12).
///
/// - Reports touches with HAWindowUserDidInteractNotification, which Wake on
///   Touch needs to reset its idle timer and wake the screen.
/// - Detects system appearance changes (iOS 13+) and posts
///   HAThemeDidChangeNotification so every view/VC refreshes — not just the
///   dashboard. Also catches background→foreground appearance flips that
///   traitCollectionDidChange on individual VCs can miss.
@interface HAThemeAwareWindow : UIWindow
@end

@interface HAAppDelegate : UIResponder <UIApplicationDelegate>

@property (strong, nonatomic) UIWindow *window;

/// Used by the iOS 13+/Catalyst scene delegate. iOS 9–12 continue to create
/// the same window directly from application:didFinishLaunchingWithOptions:.
- (void)configureInitialInterfaceInWindow:(UIWindow *)window;

/// Scene-based apps do not deliver their foreground transition through the
/// application delegate. Both lifecycle entry points use this shared method.
- (void)resumeForegroundServices;
- (void)suspendForegroundServices;

@end
