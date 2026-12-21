#import <UIKit/UIKit.h>

/// Recognizes a horizontal swipe on the dashboard that switches to the next or
/// previous view, without taking drags from sliders and other controls in cards.
@interface HAViewSwipeController : NSObject <UIGestureRecognizerDelegate>

@property (nonatomic, strong, readonly) UIPanGestureRecognizer *panGesture;

/// Adds the gesture to `collectionView`. `isEnabled` is asked at every touch.
/// `onSwipe` gets YES for a swipe to the left, which moves to the next view.
- (instancetype)initWithCollectionView:(UICollectionView *)collectionView
                             isEnabled:(BOOL (^)(void))isEnabled
                               onSwipe:(void (^)(BOOL forward))onSwipe;

/// NO if a horizontal drag starting on `view` belongs to a control inside a card.
- (BOOL)canSwipeFromView:(UIView *)view;

@end
