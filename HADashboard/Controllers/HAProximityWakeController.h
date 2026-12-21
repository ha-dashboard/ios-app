#import <UIKit/UIKit.h>

/// Posted by HAThemeAwareWindow on every UITouchPhaseBegan event.
/// HAProximityWakeController observes this to reset the idle timer.
extern NSString *const HAWindowUserDidInteractNotification;

/// Posted by remote-control commands to change the brightness without waking a
/// sleeping kiosk. userInfo: @{ @"brightness": NSNumber (0.0–1.0) }.
extern NSString *const HAProximityWakeSetBrightnessNotification;

/// Posted by the remote screen-off command to put a wake-on-touch kiosk to
/// sleep immediately. The controller adds the touch-absorbing overlay so the
/// next physical touch wakes the screen without activating dashboard content.
extern NSString *const HAProximityWakeSleepNotification;

/// Implements fake-sleep/wake for kiosk mode.
///
/// When started, a 60-second idle timer runs. If no touch occurs before it
/// fires, the screen is dimmed to black (brightness → 0 + opaque overlay).
/// Any subsequent touch instantly restores brightness and removes the overlay.
/// Stops cleanly on app resign-active and restores state on become-active.
@interface HAProximityWakeController : NSObject

- (instancetype)initWithWindow:(UIWindow *)window NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;

/// Restores the brightness from before a dim that never got to wake, because
/// the app was killed, crashed or was updated while dimmed. iOS keeps the
/// dimmed level in that case. Only ever raises the brightness, so a level the
/// user has since turned up is kept. Call when the app becomes active, whether
/// or not Wake on Touch is still enabled: iOS ignores brightness changes from
/// an app that is not active yet.
+ (void)restoreBrightnessAfterInterruptedDim;

/// Starts the idle timer. Call when kiosk + proximity wake are both enabled.
- (void)start;

/// Stops the idle timer and immediately restores the screen if sleeping.
- (void)stop;

@end
