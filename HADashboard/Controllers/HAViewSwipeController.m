#import "HAViewSwipeController.h"

/// How much faster sideways than up or down a drag must be to count as a swipe.
static const CGFloat kHorizontalBias = 2.0;
/// Part of the dashboard's width a slow drag has to cover.
static const CGFloat kMinDistanceFraction = 0.15;
/// A flick needs only this speed (points per second) and distance.
static const CGFloat kFlickVelocity = 500.0;
static const CGFloat kFlickMinDistance = 20.0;

@interface HAViewSwipeController ()
@property (nonatomic, weak) UICollectionView *collectionView;
@property (nonatomic, copy) BOOL (^isEnabled)(void);
@property (nonatomic, copy) void (^onSwipe)(BOOL forward);
@property (nonatomic, strong, readwrite) UIPanGestureRecognizer *panGesture;
@end

@implementation HAViewSwipeController

- (instancetype)initWithCollectionView:(UICollectionView *)collectionView
                             isEnabled:(BOOL (^)(void))isEnabled
                               onSwipe:(void (^)(BOOL forward))onSwipe {
    self = [super init];
    if (self) {
        _collectionView = collectionView;
        _isEnabled = [isEnabled copy];
        _onSwipe = [onSwipe copy];
        _panGesture = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handlePan:)];
        _panGesture.maximumNumberOfTouches = 1;
        _panGesture.delegate = self;
        [collectionView addGestureRecognizer:_panGesture];
    }
    return self;
}

- (void)handlePan:(UIPanGestureRecognizer *)gesture {
    if (gesture.state != UIGestureRecognizerStateEnded) return;

    CGFloat distance = [gesture translationInView:self.collectionView].x;
    CGFloat velocity = [gesture velocityInView:self.collectionView].x;
    BOOL movingBack = distance * velocity < 0; // dragged out, then flung back: changed their mind
    BOOL farEnough = fabs(distance) >= self.collectionView.bounds.size.width * kMinDistanceFraction;
    BOOL flicked = fabs(velocity) >= kFlickVelocity && fabs(distance) >= kFlickMinDistance;
    if (flicked ? !movingBack : farEnough) self.onSwipe(distance < 0);
}

- (BOOL)canSwipeFromView:(UIView *)view {
    for (UIView *v = view; v && v != self.collectionView; v = v.superview) {
        if ([v isKindOfClass:[UISlider class]] || [v isKindOfClass:[UISwitch class]] ||
            [v isKindOfClass:[UISegmentedControl class]]) return NO;
        if ([v isKindOfClass:[UIScrollView class]] &&
            ((UIScrollView *)v).contentSize.width > v.bounds.size.width + 1.0) return NO;
    }
    return YES;
}

/// YES while something else in the window, such as the dimmed-screen overlay or
/// a presented sheet, lies over the dashboard.
- (BOOL)isDashboardCovered {
    UIWindow *window = self.collectionView.window;
    if (!window) return NO;

    UIView *root = self.collectionView;
    while (root.superview && root.superview != window) root = root.superview;
    CGRect dashboard = [self.collectionView convertRect:self.collectionView.bounds toView:window];
    NSUInteger rootIndex = [window.subviews indexOfObject:root];
    if (rootIndex == NSNotFound) return NO;
    for (NSUInteger i = rootIndex + 1; i < window.subviews.count; i++) {
        UIView *above = window.subviews[i];
        // Same rules as hit testing, so an overlay fading out does not count
        if (above.hidden || above.alpha < 0.01 || !above.userInteractionEnabled) continue;
        if (CGRectContainsRect(above.frame, dashboard)) return YES;
    }
    return NO;
}

#pragma mark - UIGestureRecognizerDelegate

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer shouldReceiveTouch:(UITouch *)touch {
    return self.isEnabled() && ![self isDashboardCovered] && [self canSwipeFromView:touch.view];
}

- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)gestureRecognizer {
    if (!self.isEnabled() || [self isDashboardCovered]) return NO;
    CGPoint velocity = [self.panGesture velocityInView:self.collectionView];
    return fabs(velocity.x) > fabs(velocity.y) * kHorizontalBias;
}

/// Drags inside a card (the thermostat's thumb) go first. They decline touches
/// that miss their target, which leaves the rest of the card free to swipe.
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
    shouldRequireFailureOfGestureRecognizer:(UIGestureRecognizer *)other {
    return [other isKindOfClass:[UIPanGestureRecognizer class]] &&
           ![other.view isKindOfClass:[UIScrollView class]] &&
           [other.view isDescendantOfView:self.collectionView];
}

/// Scrolling waits for the swipe to fail, which any mostly vertical drag does as
/// soon as it starts moving.
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
    shouldBeRequiredToFailByGestureRecognizer:(UIGestureRecognizer *)other {
    return [other.view isKindOfClass:[UIScrollView class]] &&
           other == ((UIScrollView *)other.view).panGestureRecognizer &&
           [other.view isDescendantOfView:self.collectionView];
}

@end
