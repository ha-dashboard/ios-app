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
/// When started, an idle timer runs for HAAuthManager's proximityWakeDimDelay.
/// If no touch occurs before it fires, the screen dims to proximityWakeDimLevel:
/// at 0 to black (brightness → 0 + opaque overlay), otherwise to that brightness
/// with a clear overlay so the dashboard stays readable. The remote screen-off
/// command always dims to black. The overlay absorbs touches in both cases.
/// Any subsequent touch instantly restores brightness and removes the overlay.
/// Stops cleanly on app resign-active and restores state on become-active.
@interface HAProximityWakeController : NSObject

- (instancetype)initWithWindow:(UIWindow *)window NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;

/// YES while the screen is dimmed, fully or partially. Still YES while the
/// waking touch itself is being delivered to views and gesture recognizers.
@property (nonatomic, readonly, getter=isSleeping) BOOL sleeping;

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
