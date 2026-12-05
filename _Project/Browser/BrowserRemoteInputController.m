#import "BrowserRemoteInputController.h"

static UIImage *BrowserDefaultCursor(void) {
    static UIImage *image;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        image = [UIImage imageNamed:@"Cursor"];
    });
    return image;
}

static UIImage *BrowserPointerCursor(void) {
    static UIImage *image;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        image = [UIImage imageNamed:@"Pointer"];
    });
    return image;
}

// Pointer acceleration: slow, small finger movements are scaled down for precise aiming, while
// fast swipes keep full speed so the cursor can still cross the screen quickly.
static CGFloat const kBrowserCursorMinimumSpeedScale = 0.2;
static CGFloat const kBrowserCursorMaximumSpeedScale = 0.5;
static CGFloat const kBrowserCursorSlowMovementDistance = 4.0;
static CGFloat const kBrowserCursorFastMovementDistance = 30.0;

static CGFloat BrowserCursorSpeedScale(CGFloat movementDistance) {
    CGFloat progress = (movementDistance - kBrowserCursorSlowMovementDistance) /
        (kBrowserCursorFastMovementDistance - kBrowserCursorSlowMovementDistance);
    progress = MIN(MAX(progress, 0.0), 1.0);
    return kBrowserCursorMinimumSpeedScale + (kBrowserCursorMaximumSpeedScale - kBrowserCursorMinimumSpeedScale) * progress;
}

static NSString *BrowserPressTypeString(UIPressType type) {
    switch (type) {
        case UIPressTypeMenu: return @"Menu";
        case UIPressTypePlayPause: return @"PlayPause";
        case UIPressTypeSelect: return @"Select";
        case UIPressTypeUpArrow: return @"Up";
        case UIPressTypeDownArrow: return @"Down";
        case UIPressTypeLeftArrow: return @"Left";
        case UIPressTypeRightArrow: return @"Right";
        default: return [NSString stringWithFormat:@"Type-%ld", (long)type];
    }
}

static NSString *BrowserPressPhaseString(UIPressPhase phase) {
    switch (phase) {
        case UIPressPhaseBegan: return @"Began";
        case UIPressPhaseChanged: return @"Changed";
        case UIPressPhaseStationary: return @"Stationary";
        case UIPressPhaseEnded: return @"Ended";
        case UIPressPhaseCancelled: return @"Cancelled";
        default: return [NSString stringWithFormat:@"Phase-%ld", (long)phase];
    }
}

typedef NS_ENUM(NSInteger, BrowserDOMScrollState) {
    BrowserDOMScrollStateUnresolved = 0,
    BrowserDOMScrollStateResolving,
    BrowserDOMScrollStateActiveDOMTarget,
    BrowserDOMScrollStatePageScrollOnly,
};

@interface BrowserRemoteInputController ()

@property (nonatomic, weak) id<BrowserRemoteInputControllerHost> host;
@property (nonatomic, weak) UIView *rootView;
@property (nonatomic, readwrite) UIImageView *cursorView;
@property (nonatomic, readwrite) UIPanGestureRecognizer *manualScrollPanRecognizer;
@property (nonatomic, readwrite) UITapGestureRecognizer *playPauseDoubleTapRecognizer;
@property (nonatomic, readwrite, getter=isCursorModeEnabled) BOOL cursorModeEnabled;
@property (nonatomic) CGPoint lastTouchLocation;
@property (nonatomic) CADisplayLink *manualScrollDisplayLink;
@property (nonatomic) CGPoint manualScrollVelocity;
@property (nonatomic) CFTimeInterval manualScrollLastTimestamp;
@property (nonatomic) CFTimeInterval manualScrollLastMovementTimestamp;
@property (nonatomic) CFTimeInterval lastDirectSelectPressTimestamp;
@property (nonatomic) CFTimeInterval lastSelectPressTimestamp;
@property (nonatomic) BOOL awaitingSecondSelectPress;
@property (nonatomic) BOOL hoverStateUpdateScheduled;
@property (nonatomic) BrowserDOMScrollState domScrollState;
@property (nonatomic) CGPoint pendingDOMScrollDelta;
@property (nonatomic) BOOL domScrollUpdateInFlight;
@property (nonatomic) NSUInteger domScrollSessionToken;

@end

@implementation BrowserRemoteInputController

- (instancetype)initWithHost:(id<BrowserRemoteInputControllerHost>)host
                    rootView:(UIView *)rootView {
    self = [super init];
    if (self) {
        _host = host;
        _rootView = rootView;
        _lastTouchLocation = CGPointMake(-1, -1);
        _cursorModeEnabled = YES;

        _cursorView = [[UIImageView alloc] initWithFrame:CGRectMake(0, 0, 64, 64)];
        _cursorView.center = CGPointMake(CGRectGetMidX(rootView.bounds), CGRectGetMidY(rootView.bounds));
        _cursorView.image = BrowserDefaultCursor();

        _playPauseDoubleTapRecognizer = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(handlePlayPauseDoubleTap:)];
        _playPauseDoubleTapRecognizer.numberOfTapsRequired = 2;
        _playPauseDoubleTapRecognizer.allowedPressTypes = @[@(UIPressTypePlayPause)];
        [rootView addGestureRecognizer:_playPauseDoubleTapRecognizer];

        _manualScrollPanRecognizer = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handleManualScrollPan:)];
        _manualScrollPanRecognizer.allowedTouchTypes = @[ @(UITouchTypeIndirect) ];
        _manualScrollPanRecognizer.cancelsTouchesInView = NO;
        _manualScrollPanRecognizer.enabled = NO;
        [rootView addGestureRecognizer:_manualScrollPanRecognizer];
    }
    return self;
}

- (void)resetDOMScrollState {
    self.domScrollSessionToken += 1;
    self.domScrollState = BrowserDOMScrollStateUnresolved;
    self.pendingDOMScrollDelta = CGPointZero;
    self.domScrollUpdateInFlight = NO;
    [self.host browserRemoteInputControllerEndDOMScroll];
}

- (void)setCursorModeEnabled:(BOOL)cursorModeEnabled {
    BOOL wasCursorModeEnabled = self.cursorModeEnabled;
    _cursorModeEnabled = cursorModeEnabled;
    self.lastTouchLocation = CGPointMake(-1, -1);
    [self stopManualScrollInertia];
    [self resetDOMScrollState];
    [self refreshInteractionState];
    if (!wasCursorModeEnabled && cursorModeEnabled) {
        [self.host browserRemoteInputControllerPersistSession];
    }
}

- (void)refreshInteractionState {
    UIScrollView *scrollView = [self.host browserRemoteInputControllerActiveScrollView];
    BOOL topBarFocusActive = [self.host browserRemoteInputControllerTopBarFocusActive];
    BOOL shouldAllowWebInteraction = !self.cursorModeEnabled &&
        ![self.host browserRemoteInputControllerTabOverviewVisible] &&
        !topBarFocusActive;
    BOOL shouldEnableScrollView = shouldAllowWebInteraction &&
        self.domScrollState != BrowserDOMScrollStateResolving &&
        self.domScrollState != BrowserDOMScrollStateActiveDOMTarget;
    scrollView.scrollEnabled = shouldEnableScrollView;
    self.manualScrollPanRecognizer.enabled = shouldAllowWebInteraction;
    [self.host browserRemoteInputControllerSetWebInteractionEnabled:shouldAllowWebInteraction];
    self.cursorView.hidden = !self.cursorModeEnabled ||
        [self.host browserRemoteInputControllerTabOverviewVisible] ||
        topBarFocusActive;
}

- (void)flushPendingDOMScrollDelta {
    if (self.domScrollState != BrowserDOMScrollStateActiveDOMTarget || self.domScrollUpdateInFlight) {
        return;
    }

    CGPoint delta = self.pendingDOMScrollDelta;
    if (CGPointEqualToPoint(delta, CGPointZero)) {
        return;
    }

    self.pendingDOMScrollDelta = CGPointZero;
    self.domScrollUpdateInFlight = YES;
    NSUInteger sessionToken = self.domScrollSessionToken;

    __weak typeof(self) weakSelf = self;
    [self.host browserRemoteInputControllerContinueDOMScrollWithDelta:delta completion:^(BOOL hasDOMTarget, BOOL didMove) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (strongSelf == nil || sessionToken != strongSelf.domScrollSessionToken) {
            return;
        }
        strongSelf.domScrollUpdateInFlight = NO;
        if (!hasDOMTarget) {
            strongSelf.domScrollState = BrowserDOMScrollStatePageScrollOnly;
            [strongSelf refreshInteractionState];
            return;
        }
        if (!CGPointEqualToPoint(strongSelf.pendingDOMScrollDelta, CGPointZero)) {
            [strongSelf flushPendingDOMScrollDelta];
        } else if (!didMove && strongSelf.manualScrollDisplayLink != nil) {
            [strongSelf stopManualScrollInertia];
            [strongSelf.host browserRemoteInputControllerPersistSession];
        }
    }];
}

- (void)handleScrollDelta:(CGPoint)delta {
    switch (self.domScrollState) {
        case BrowserDOMScrollStateUnresolved: {
            self.domScrollState = BrowserDOMScrollStateResolving;
            self.domScrollUpdateInFlight = YES;
            self.pendingDOMScrollDelta = CGPointZero;
            [self refreshInteractionState];

            NSUInteger sessionToken = self.domScrollSessionToken;
            __weak typeof(self) weakSelf = self;
            [self.host browserRemoteInputControllerBeginDOMScrollAtCursorPoint:self.cursorView.frame.origin
                                                                         delta:delta
                                                                    completion:^(BOOL hasDOMTarget, BOOL didMove) {
                __strong typeof(weakSelf) strongSelf = weakSelf;
                if (strongSelf == nil || sessionToken != strongSelf.domScrollSessionToken) {
                    return;
                }
                strongSelf.domScrollUpdateInFlight = NO;
                if (hasDOMTarget) {
                    strongSelf.domScrollState = BrowserDOMScrollStateActiveDOMTarget;
                    [strongSelf refreshInteractionState];
                    if (!CGPointEqualToPoint(strongSelf.pendingDOMScrollDelta, CGPointZero)) {
                        [strongSelf flushPendingDOMScrollDelta];
                    } else if (!didMove && strongSelf.manualScrollDisplayLink != nil) {
                        [strongSelf stopManualScrollInertia];
                        [strongSelf.host browserRemoteInputControllerPersistSession];
                    }
                } else {
                    strongSelf.domScrollState = BrowserDOMScrollStatePageScrollOnly;
                    [strongSelf refreshInteractionState];
                    CGPoint combinedDelta = CGPointMake(delta.x + strongSelf.pendingDOMScrollDelta.x,
                                                        delta.y + strongSelf.pendingDOMScrollDelta.y);
                    strongSelf.pendingDOMScrollDelta = CGPointZero;
                    BOOL moved = [strongSelf applyManualScrollDelta:combinedDelta];
                    if (!moved && strongSelf.manualScrollDisplayLink != nil) {
                        [strongSelf stopManualScrollInertia];
                        [strongSelf.host browserRemoteInputControllerPersistSession];
                    }
                }
            }];
            break;
        }
        case BrowserDOMScrollStateResolving:
            self.pendingDOMScrollDelta = CGPointMake(self.pendingDOMScrollDelta.x + delta.x,
                                                     self.pendingDOMScrollDelta.y + delta.y);
            break;
        case BrowserDOMScrollStateActiveDOMTarget:
            self.pendingDOMScrollDelta = CGPointMake(self.pendingDOMScrollDelta.x + delta.x,
                                                     self.pendingDOMScrollDelta.y + delta.y);
            [self flushPendingDOMScrollDelta];
            break;
        case BrowserDOMScrollStatePageScrollOnly:
            [self applyManualScrollDelta:delta];
            break;
    }
}

- (BOOL)applyManualScrollDelta:(CGPoint)delta {
    UIScrollView *scrollView = [self.host browserRemoteInputControllerActiveScrollView];
    if (scrollView == nil) {
        return NO;
    }

    CGPoint contentOffset = scrollView.contentOffset;
    CGFloat maxOffsetX = MAX(0.0, scrollView.contentSize.width - CGRectGetWidth(scrollView.bounds));
    CGFloat maxOffsetY = MAX(0.0, scrollView.contentSize.height - CGRectGetHeight(scrollView.bounds));
    CGFloat nextOffsetX = MIN(MAX(contentOffset.x + delta.x, 0.0), maxOffsetX);
    CGFloat nextOffsetY = MIN(MAX(contentOffset.y + delta.y, 0.0), maxOffsetY);
    CGPoint nextOffset = CGPointMake(nextOffsetX, nextOffsetY);
    [scrollView setContentOffset:nextOffset animated:NO];
    return !CGPointEqualToPoint(contentOffset, nextOffset);
}

- (void)stopManualScrollInertia {
    [self.manualScrollDisplayLink invalidate];
    self.manualScrollDisplayLink = nil;
    self.manualScrollVelocity = CGPointZero;
    self.manualScrollLastTimestamp = 0;
    self.manualScrollLastMovementTimestamp = 0;
}

- (void)startManualScrollInertiaWithVelocity:(CGPoint)velocity {
    [self stopManualScrollInertia];
    if (fabs(velocity.x) < 25.0 && fabs(velocity.y) < 25.0) {
        return;
    }

    self.manualScrollVelocity = velocity;
    self.manualScrollLastTimestamp = 0;
    self.manualScrollDisplayLink = [CADisplayLink displayLinkWithTarget:self selector:@selector(handleManualScrollDisplayLink:)];
    [self.manualScrollDisplayLink addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
}

- (void)handleManualScrollDisplayLink:(CADisplayLink *)displayLink {
    if (self.cursorModeEnabled ||
        [self.host browserRemoteInputControllerTabOverviewVisible] ||
        [self.host browserRemoteInputControllerTopBarFocusActive]) {
        [self stopManualScrollInertia];
        return;
    }

    if (self.manualScrollLastTimestamp <= 0) {
        self.manualScrollLastTimestamp = displayLink.timestamp;
        return;
    }

    CFTimeInterval deltaTime = displayLink.timestamp - self.manualScrollLastTimestamp;
    self.manualScrollLastTimestamp = displayLink.timestamp;

    CGPoint step = CGPointMake(self.manualScrollVelocity.x * deltaTime, self.manualScrollVelocity.y * deltaTime);
    BOOL didMove = YES;
    if (self.domScrollState == BrowserDOMScrollStatePageScrollOnly ||
        self.domScrollState == BrowserDOMScrollStateUnresolved) {
        didMove = [self applyManualScrollDelta:step];
    } else {
        [self handleScrollDelta:step];
    }

    CGFloat decay = pow(0.92, deltaTime * 60.0);
    self.manualScrollVelocity = CGPointMake(self.manualScrollVelocity.x * decay, self.manualScrollVelocity.y * decay);

    if (!didMove ||
        (fabs(self.manualScrollVelocity.x) < 10.0 && fabs(self.manualScrollVelocity.y) < 10.0)) {
        [self stopManualScrollInertia];
        [self.host browserRemoteInputControllerPersistSession];
    }
}

- (void)handleGlobalSelectPressEndedNotification {
    if ([self.host browserRemoteInputControllerPresentedViewController] != nil) {
        return;
    }

    if ([self.host browserRemoteInputControllerTopBarFocusActive]) {
        return;
    }

    if ((CACurrentMediaTime() - self.lastDirectSelectPressTimestamp) < 0.15) {
        return;
    }

    [self handleSelectPressEnded];
}

- (void)handleDeferredSelectPressAction {
    if (!self.awaitingSecondSelectPress) {
        return;
    }

    self.awaitingSecondSelectPress = NO;
    self.lastTouchLocation = CGPointMake(-1, -1);

    if ([self.host browserRemoteInputControllerPresentedViewController] != nil) {
        return;
    }

    if ([self.host browserRemoteInputControllerTabOverviewVisible]) {
        [self.host browserRemoteInputControllerHandleTabOverviewSelectionAtPoint:self.cursorView.frame.origin];
        return;
    }

    [self.host browserRemoteInputControllerHandlePrimaryAction];
}

- (void)handleSelectPressEnded {
    CFTimeInterval now = CACurrentMediaTime();
    if (self.awaitingSecondSelectPress && (now - self.lastSelectPressTimestamp) < 0.35) {
        self.awaitingSecondSelectPress = NO;
        self.lastSelectPressTimestamp = now;
        [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(handleDeferredSelectPressAction) object:nil];
        if (![self.host browserRemoteInputControllerTabOverviewVisible]) {
            [self setCursorModeEnabled:!self.cursorModeEnabled];
        }
        return;
    }

    self.awaitingSecondSelectPress = YES;
    self.lastSelectPressTimestamp = now;
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(handleDeferredSelectPressAction) object:nil];
    [self performSelector:@selector(handleDeferredSelectPressAction) withObject:nil afterDelay:0.3];
}

- (void)handlePlayPauseDoubleTap:(UITapGestureRecognizer *)sender {
    if (sender.state != UIGestureRecognizerStateEnded) {
        return;
    }
    if ([self.host browserRemoteInputControllerTopBarFocusActive]) {
        return;
    }
    if ([self.host browserRemoteInputControllerTabOverviewVisible]) {
        [self.host browserRemoteInputControllerDismissTabOverview];
        return;
    }
    [self.host browserRemoteInputControllerHandleAdvancedMenuPress];
}

- (void)handleManualScrollPan:(UIPanGestureRecognizer *)gestureRecognizer {
    if (self.cursorModeEnabled ||
        [self.host browserRemoteInputControllerTabOverviewVisible] ||
        [self.host browserRemoteInputControllerTopBarFocusActive]) {
        return;
    }

    if (gestureRecognizer.state == UIGestureRecognizerStateBegan) {
        [self stopManualScrollInertia];
        [self resetDOMScrollState];
        [self refreshInteractionState];
    }

    CGPoint translation = [gestureRecognizer translationInView:self.rootView];
    if (!CGPointEqualToPoint(translation, CGPointZero)) {
        [self handleScrollDelta:CGPointMake(-translation.x, -translation.y)];
        [gestureRecognizer setTranslation:CGPointZero inView:self.rootView];
        self.manualScrollLastMovementTimestamp = CACurrentMediaTime();
    }

    if (gestureRecognizer.state == UIGestureRecognizerStateEnded) {
        CFTimeInterval timeSinceLastMovement = CACurrentMediaTime() - self.manualScrollLastMovementTimestamp;
        CGPoint velocity = [gestureRecognizer velocityInView:self.rootView];
        if (timeSinceLastMovement < 0.08) {
            [self startManualScrollInertiaWithVelocity:CGPointMake(-velocity.x, -velocity.y)];
        } else {
            [self stopManualScrollInertia];
            if (self.domScrollState == BrowserDOMScrollStateUnresolved) {
                [self refreshInteractionState];
            }
        }
        [self.host browserRemoteInputControllerPersistSession];
    } else if (gestureRecognizer.state == UIGestureRecognizerStateCancelled ||
               gestureRecognizer.state == UIGestureRecognizerStateFailed) {
        [self stopManualScrollInertia];
        if (self.domScrollState == BrowserDOMScrollStateUnresolved) {
            [self refreshInteractionState];
        }
        [self.host browserRemoteInputControllerPersistSession];
    }
}

- (void)handlePressesBegan:(NSSet<UIPress *> *)presses withEvent:(UIPressesEvent *)event {
    UIPress *press = presses.anyObject;
    if (press != nil && (press.type == UIPressTypeMenu || press.type == UIPressTypePlayPause || press.type == UIPressTypeSelect)) {
        NSLog(@"[InputTrace][Root] pressesBegan type=%@ phase=%@ presented=%@",
              BrowserPressTypeString(press.type),
              BrowserPressPhaseString(press.phase),
              [self.host browserRemoteInputControllerPresentedViewController] == nil ? @"(nil)" : NSStringFromClass([[self.host browserRemoteInputControllerPresentedViewController] class]));
    }
    (void)event;
}

- (BOOL)handlePressesEnded:(NSSet<UIPress *> *)presses withEvent:(UIPressesEvent *)event {
    (void)event;
    UIPress *press = presses.anyObject;
    if (press == nil) {
        return NO;
    }

    if (press.type == UIPressTypeMenu || press.type == UIPressTypePlayPause || press.type == UIPressTypeSelect) {
        NSLog(@"[InputTrace][Root] pressesEnded type=%@ phase=%@ presented=%@ tabOverview=%@",
              BrowserPressTypeString(press.type),
              BrowserPressPhaseString(press.phase),
              [self.host browserRemoteInputControllerPresentedViewController] == nil ? @"(nil)" : NSStringFromClass([[self.host browserRemoteInputControllerPresentedViewController] class]),
              [self.host browserRemoteInputControllerTabOverviewVisible] ? @"YES" : @"NO");
    }

    if ([self.host browserRemoteInputControllerTopBarFocusActive]) {
        if (press.type == UIPressTypeMenu || press.type == UIPressTypeDownArrow) {
            [self.host browserRemoteInputControllerDeactivateTopBarFocus];
            return YES;
        }
        if (press.type == UIPressTypePlayPause) {
            return YES;
        }
        if (press.type == UIPressTypeSelect ||
            press.type == UIPressTypeLeftArrow ||
            press.type == UIPressTypeRightArrow ||
            press.type == UIPressTypeUpArrow) {
            return NO;
        }
    }

    UIViewController *presentedViewController = [self.host browserRemoteInputControllerPresentedViewController];
    if (presentedViewController != nil && ![presentedViewController isKindOfClass:[UIAlertController class]]) {
        if ([self.host browserRemoteInputControllerTabOverviewVisible]) {
            if (press.type == UIPressTypeMenu) {
                [self.host browserRemoteInputControllerDismissTabOverview];
                return YES;
            }
            if (press.type == UIPressTypePlayPause) {
                [self.host browserRemoteInputControllerHandleTabOverviewAlternateAction];
                return YES;
            }
            return NO;
        }
        if (press.type == UIPressTypeMenu) {
            [presentedViewController dismissViewControllerAnimated:YES completion:nil];
            return YES;
        }
        return YES;
    }

    if (press.type == UIPressTypeSelect) {
        self.lastDirectSelectPressTimestamp = CACurrentMediaTime();
        [self handleSelectPressEnded];
        return YES;
    }

    if (press.type == UIPressTypeUpArrow &&
        [self.host browserRemoteInputControllerCanActivateTopBarFocus]) {
        [self.host browserRemoteInputControllerActivateTopBarFocus];
        return YES;
    }

    if ([self.host browserRemoteInputControllerTabOverviewVisible]) {
        if (press.type == UIPressTypeMenu || press.type == UIPressTypePlayPause) {
            [self.host browserRemoteInputControllerDismissTabOverview];
            return YES;
        }
        if (press.type == UIPressTypeSelect) {
            [self.host browserRemoteInputControllerHandleTabOverviewSelectionAtPoint:self.cursorView.frame.origin];
            return YES;
        }
    }

    if (press.type == UIPressTypeMenu) {
        [self.host browserRemoteInputControllerHandleMenuPress];
        return YES;
    }
    if (press.type == UIPressTypePlayPause) {
        [self.host browserRemoteInputControllerHandlePlayPausePress];
        return YES;
    }
    return NO;
}

- (BOOL)handleTouchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)touches;
    (void)event;
    if ([self.host browserRemoteInputControllerTopBarFocusActive]) {
        return NO;
    }
    if ([self.host browserRemoteInputControllerTabOverviewVisible]) {
        return NO;
    }
    if (!self.cursorModeEnabled) {
        return NO;
    }
    self.lastTouchLocation = CGPointMake(-1, -1);
    return YES;
}

- (BOOL)handleTouchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)event;
    if ([self.host browserRemoteInputControllerTopBarFocusActive]) {
        return NO;
    }
    if ([self.host browserRemoteInputControllerTabOverviewVisible]) {
        return NO;
    }
    if (!self.cursorModeEnabled) {
        return NO;
    }

    for (UITouch *touch in touches) {
        UIScrollView *activeScrollView = [self.host browserRemoteInputControllerActiveScrollView];
        UIView *targetView = activeScrollView ?: self.rootView;
        CGPoint location = [touch locationInView:targetView];

        if (self.lastTouchLocation.x == -1 && self.lastTouchLocation.y == -1) {
            self.lastTouchLocation = location;
        } else {
            CGFloat speedScale = BrowserCursorSpeedScale(hypot(location.x - self.lastTouchLocation.x,
                                                               location.y - self.lastTouchLocation.y));
            CGFloat xDiff = (location.x - self.lastTouchLocation.x) * speedScale;
            CGFloat yDiff = (location.y - self.lastTouchLocation.y) * speedScale;
            CGRect rect = self.cursorView.frame;

            rect.origin.x = MIN(MAX(rect.origin.x + xDiff, 0.0), 1920.0);
            rect.origin.y = MIN(MAX(rect.origin.y + yDiff, 0.0), 1080.0);
            self.cursorView.frame = rect;
            self.lastTouchLocation = location;
        }

        if ([self.host browserRemoteInputControllerTabOverviewVisible]) {
            BOOL containsPoint = [self.host browserRemoteInputControllerTabOverviewContainsPoint:self.cursorView.frame.origin];
            self.cursorView.image = containsPoint ? BrowserPointerCursor() : BrowserDefaultCursor();
            break;
        }
        if (self.cursorModeEnabled) {
            [self scheduleHoverStateUpdate];
        }
        break;
    }

    return YES;
}

// The hover check evaluates page JavaScript synchronously, which pumps the run loop. Doing that
// while UIKit is still dispatching the touch lets the next touch re-enter -[UIApplication sendEvent:],
// which tvOS 27 traps on, so it runs right after the current event instead.
- (void)scheduleHoverStateUpdate {
    if (self.hoverStateUpdateScheduled) {
        return;
    }
    self.hoverStateUpdateScheduled = YES;

    dispatch_async(dispatch_get_main_queue(), ^{
        CGPoint cursorOrigin = self.cursorView.frame.origin;
        if (self.cursorModeEnabled && ![self.host browserRemoteInputControllerTabOverviewVisible]) {
            NSString *containsLink = [self.host browserRemoteInputControllerHoverStateAtCursorPoint:cursorOrigin];
            self.cursorView.image = [containsLink isEqualToString:@"true"] ? BrowserPointerCursor() : BrowserDefaultCursor();
        }
        self.hoverStateUpdateScheduled = NO;

        // The cursor may have moved while the page was being queried.
        if (!CGPointEqualToPoint(cursorOrigin, self.cursorView.frame.origin)) {
            [self scheduleHoverStateUpdate];
        }
    });
}

- (void)handleTouchesEnded {
    self.lastTouchLocation = CGPointMake(-1, -1);
}

@end
