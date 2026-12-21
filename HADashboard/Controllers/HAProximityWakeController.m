#import "HAProximityWakeController.h"
#import "HAAuthManager.h"

NSString *const HAWindowUserDidInteractNotification = @"HAWindowUserDidInteractNotification";
NSString *const HAProximityWakeSetBrightnessNotification = @"HAProximityWakeSetBrightnessNotification";
NSString *const HAProximityWakeSleepNotification = @"HAProximityWakeSleepNotification";

/// Duration of the dim-to-black animation.
static const NSTimeInterval kDimDuration = 4.0;
/// Duration of the wake (overlay fade-out) animation.
static const NSTimeInterval kWakeDuration = 0.35;
/// Brightness to go back to, stored only while the screen is dimmed.
static NSString *const kPreDimBrightnessKey = @"ha_pre_dim_brightness";
/// Stored levels at or below this are not worth restoring: they would "wake"
/// the screen to darkness.
static const CGFloat kMinRestorableBrightness = 0.01;

@interface HAProximityWakeController ()
@property (nonatomic, weak)   UIWindow *window;
@property (nonatomic, strong) NSTimer  *idleTimer;
@property (nonatomic, strong) UIView   *sleepOverlay;
@property (nonatomic, assign) CGFloat   savedBrightness;
@property (nonatomic, assign, getter=isSleeping) BOOL sleeping;
@end

@implementation HAProximityWakeController

- (instancetype)initWithWindow:(UIWindow *)window {
    self = [super init];
    if (self) {
        _window = window;
    }
    return self;
}

#pragma mark - Screen brightness

// Class methods so tests can substitute them: brightness is a no-op on the
// simulator.
+ (CGFloat)screenBrightness {
    return [UIScreen mainScreen].brightness;
}

+ (void)setScreenBrightness:(CGFloat)brightness {
    [UIScreen mainScreen].brightness = brightness;
}

+ (void)storePreDimBrightness:(CGFloat)brightness {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    [defaults setDouble:brightness forKey:kPreDimBrightnessKey];
    [defaults synchronize];
}

+ (void)clearPreDimBrightness {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    [defaults removeObjectForKey:kPreDimBrightnessKey];
    [defaults synchronize];
}

+ (void)restoreBrightnessAfterInterruptedDim {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    if (![defaults objectForKey:kPreDimBrightnessKey]) return;

    CGFloat stored = MIN([defaults doubleForKey:kPreDimBrightnessKey], 1.0);
    [self clearPreDimBrightness];
    if (stored > kMinRestorableBrightness && stored > [self screenBrightness]) {
        [self setScreenBrightness:stored];
    }
}

#pragma mark - Public

- (void)start {
    [self scheduleIdleTimer];
    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    [nc addObserver:self selector:@selector(userDidInteract)
               name:HAWindowUserDidInteractNotification object:nil];
    [nc addObserver:self selector:@selector(remoteBrightnessRequested:)
               name:HAProximityWakeSetBrightnessNotification object:nil];
    [nc addObserver:self selector:@selector(remoteSleepRequested)
               name:HAProximityWakeSleepNotification object:nil];
    [nc addObserver:self selector:@selector(appWillResignActive)
               name:UIApplicationWillResignActiveNotification object:nil];
    [nc addObserver:self selector:@selector(appDidBecomeActive)
               name:UIApplicationDidBecomeActiveNotification object:nil];
}

- (void)stop {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    [self.idleTimer invalidate];
    self.idleTimer = nil;
    [self wakeImmediately];
}

#pragma mark - Idle timer

- (void)scheduleIdleTimer {
    [self.idleTimer invalidate];
    self.idleTimer = [NSTimer scheduledTimerWithTimeInterval:[HAAuthManager sharedManager].proximityWakeDimDelay
                                                      target:self
                                                    selector:@selector(idleTimerFired)
                                                    userInfo:nil
                                                     repeats:NO];
}

- (void)idleTimerFired {
    self.idleTimer = nil;
    [self dim];
}

#pragma mark - Touch handling

- (void)userDidInteract {
    if (self.sleeping) {
        [self wake];
    } else {
        [self scheduleIdleTimer];
    }
}

- (void)remoteBrightnessRequested:(NSNotification *)notification {
    NSNumber *brightness = notification.userInfo[@"brightness"];
    if (![brightness isKindOfClass:[NSNumber class]]) return;

    CGFloat value = fminf(fmaxf(brightness.floatValue, 0.0), 1.0);
    if (self.sleeping) {
        // Keep the panel visually asleep, but make the next wake use the new
        // level rather than restoring the stale brightness from before sleep.
        self.savedBrightness = value;
        [[self class] storePreDimBrightness:value];
    } else {
        [[self class] setScreenBrightness:value];
    }
}

- (void)remoteSleepRequested {
    if (self.sleeping) {
        // Already dimmed, perhaps only partially: screen-off means fully dark.
        self.sleepOverlay.backgroundColor = [UIColor blackColor];
        [[self class] setScreenBrightness:0.0];
        return;
    }
    [self sleepAtLevel:0.0 duration:0.0];
}

#pragma mark - Dim / wake

- (void)dim {
    [self sleepAtLevel:[HAAuthManager sharedManager].proximityWakeDimLevel duration:kDimDuration];
}

- (void)sleepAtLevel:(CGFloat)level duration:(NSTimeInterval)duration {
    if (self.sleeping) return;

    UIWindow *window = self.window;
    if (!window) return;

    [self.idleTimer invalidate];
    self.idleTimer = nil;
    self.sleeping = YES;
    self.savedBrightness = [[self class] screenBrightness];
    [[self class] storePreDimBrightness:self.savedBrightness];

    UIView *overlay = [[UIView alloc] initWithFrame:window.bounds];
    // Fully dark hides the dashboard; a partial dim leaves it readable.
    overlay.backgroundColor = level > 0 ? [UIColor clearColor] : [UIColor blackColor];
    overlay.alpha = duration > 0 ? 0.0 : 1.0;
    overlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    // userInteractionEnabled YES so it absorbs touches (sendEvent: still fires for wake)
    overlay.userInteractionEnabled = YES;
    self.sleepOverlay = overlay;
    [window addSubview:overlay];

    // Dimming must never make the screen brighter than it already was.
    CGFloat dimmedBrightness = MIN(level, self.savedBrightness);
    void (^applyDim)(void) = ^{
        overlay.alpha = 1.0;
        [[self class] setScreenBrightness:dimmedBrightness];
    };
    if (duration > 0) {
        [UIView animateWithDuration:duration delay:0
                            options:UIViewAnimationOptionCurveEaseIn
                         animations:applyDim completion:nil];
    } else {
        applyDim();
    }
}

- (void)wake {
    if (!self.sleeping) return;
    self.sleeping = NO;

    // Restore brightness immediately so the first thing the user sees is the
    // screen coming back on, not a black frame while the overlay fades.
    [[self class] setScreenBrightness:self.savedBrightness];
    [[self class] clearPreDimBrightness];

    UIView *overlay = self.sleepOverlay;
    self.sleepOverlay = nil;

    [overlay.layer removeAllAnimations]; // cancel any in-progress dim
    [UIView animateWithDuration:kWakeDuration animations:^{
        overlay.alpha = 0.0;
    } completion:^(BOOL finished) {
        [overlay removeFromSuperview];
    }];

    [self scheduleIdleTimer];
}

/// Instant restore with no animation, used when the feature is disabled.
- (void)wakeImmediately {
    if (!self.sleeping) return;
    self.sleeping = NO;
    [[self class] setScreenBrightness:self.savedBrightness];
    [[self class] clearPreDimBrightness];
    [self.sleepOverlay.layer removeAllAnimations];
    [self.sleepOverlay removeFromSuperview];
    self.sleepOverlay = nil;
}

#pragma mark - App lifecycle

- (void)appWillResignActive {
    // Pause idle timer when app is not active (control center, incoming call, etc.)
    // Restore immediately if we dimmed the device so the app doesn't leave the
    // system brightness at 0 while the user is outside the app.
    [self.idleTimer invalidate];
    self.idleTimer = nil;
    [self wakeImmediately];
}

- (void)appDidBecomeActive {
    if (!self.sleeping) {
        [self scheduleIdleTimer];
    }
    // If we were sleeping when resigned, stay sleeping — user will touch to wake.
}

@end
