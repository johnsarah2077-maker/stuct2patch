#import "KHGestureTrigger.h"
#import "KHProxyPanel.h"
#import "KHLog.h"

#import <UIKit/UIKit.h>
#import <objc/runtime.h>

static const char kKHGestureAttachedKey;

#pragma mark - Window hook

@interface UIWindow (KHGestureHook)
- (void)kh_makeKeyAndVisible;
@end

static void KHAttachGestureToWindow(UIWindow *window);

@implementation UIWindow (KHGestureHook)
- (void)kh_makeKeyAndVisible {
    [self kh_makeKeyAndVisible]; // swizzled -> original
    KHAttachGestureToWindow(self);
}
@end

#pragma mark - Trigger

@interface KHGestureTrigger () <UIGestureRecognizerDelegate>
@end

@implementation KHGestureTrigger

+ (instancetype)shared {
    static KHGestureTrigger *instance;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[KHGestureTrigger alloc] init];
    });
    return instance;
}

/**
 * Attaches the two-finger long press to one window. Idempotent: a window
 * already carrying a recognizer (still in its gestureRecognizers list) is
 * skipped, and the recognizer is re-added if a window dropped it.
 */
static void KHAttachGestureToWindow(UIWindow *window) {
    if (!window) return;
    // Never attach to our own panel window.
    if ([KHProxyPanel isPanelWindow:window]) return;

    UILongPressGestureRecognizer *existing =
        objc_getAssociatedObject(window, &kKHGestureAttachedKey);
    if (existing && existing.view == window) return;

    UILongPressGestureRecognizer *gesture =
        [[UILongPressGestureRecognizer alloc] initWithTarget:[KHGestureTrigger shared]
                                                     action:@selector(handleLongPress:)];
    gesture.numberOfTouchesRequired = 2;   // 双指
    gesture.numberOfTapsRequired = 0;
    gesture.minimumPressDuration = 0.55;
    gesture.allowableMovement = 20.0;
    gesture.cancelsTouchesInView = NO;     // do not break pinch/zoom in YouTube
    gesture.delaysTouchesBegan = NO;
    gesture.delaysTouchesEnded = NO;
    gesture.delegate = [KHGestureTrigger shared];
    [window addGestureRecognizer:gesture];

    objc_setAssociatedObject(window, &kKHGestureAttachedKey, gesture,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

/** Every window the host app currently owns: all connected scenes (iOS 13+)
 *  plus the legacy UIApplication.windows list. */
+ (NSArray<UIWindow *> *)allAppWindows {
    NSMutableArray<UIWindow *> *list = [NSMutableArray array];
    if (@available(iOS 13.0, *)) {
        for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
            if (![scene isKindOfClass:[UIWindowScene class]]) continue;
            for (UIWindow *window in ((UIWindowScene *)scene).windows) {
                if (window && ![list containsObject:window]) [list addObject:window];
            }
        }
    }
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    for (UIWindow *window in [UIApplication sharedApplication].windows) {
        if (window && ![list containsObject:window]) [list addObject:window];
    }
#pragma clang diagnostic pop
    return list;
}

/** Attach to every window that exists right now (including ones created
 *  before install, hidden ones, and extra scenes). */
+ (void)sweepWindows {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self sweepWindows]; });
        return;
    }
    for (UIWindow *window in [self allAppWindows]) {
        KHAttachGestureToWindow(window);
    }
}

- (void)handleLongPress:(UILongPressGestureRecognizer *)gesture {
    if (gesture.state != UIGestureRecognizerStateBegan) return;
    KHLog(@"two-finger long press recognised");
    [KHProxyPanel present];
}

// Let the host app's own two-finger gestures (pinch to zoom, etc.) continue.
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
    shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)otherGestureRecognizer {
    return YES;
}

+ (void)install {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        // 1. Windows created/raised through makeKeyAndVisible.
        Class windowClass = [UIWindow class];
        Method original = class_getInstanceMethod(windowClass, @selector(makeKeyAndVisible));
        Method replacement = class_getInstanceMethod(windowClass, @selector(kh_makeKeyAndVisible));
        if (original && replacement) {
            method_exchangeImplementations(original, replacement);
        }

        // 2. Any window that becomes key or visible (covers windows created
        //    with makeKeyAndVisible, hidden=false, or added to a scene later).
        NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
        [center addObserver:[KHGestureTrigger shared]
                   selector:@selector(windowDidChange:)
                       name:UIWindowDidBecomeKeyNotification
                     object:nil];
        [center addObserver:[KHGestureTrigger shared]
                   selector:@selector(windowDidChange:)
                       name:UIWindowDidBecomeVisibleNotification
                     object:nil];
        [center addObserver:[KHGestureTrigger shared]
                   selector:@selector(applicationDidBecomeActive:)
                       name:UIApplicationDidBecomeActiveNotification
                     object:nil];

        // 3. Windows that exist right now.
        [self sweepWindows];

        // 4. Slow sweep so windows that never post a notification (extra
        //    scenes, overlay windows, re-created windows) still get covered.
        //    Runs in common run loop modes so it keeps firing while scrolling.
        NSTimer *timer = [NSTimer timerWithTimeInterval:1.0
                                                 target:[KHGestureTrigger shared]
                                               selector:@selector(sweepTimerFired:)
                                               userInfo:nil
                                                repeats:YES];
        timer.tolerance = 0.3;
        [[NSRunLoop mainRunLoop] addTimer:timer forMode:NSRunLoopCommonModes];

        KHLog(@"two-finger long press trigger installed (all windows)");
    });
}

- (void)windowDidChange:(NSNotification *)notification {
    id object = notification.object;
    if ([object isKindOfClass:[UIWindow class]]) {
        KHAttachGestureToWindow((UIWindow *)object);
    }
}

- (void)applicationDidBecomeActive:(NSNotification *)notification {
    [KHGestureTrigger sweepWindows];
}

- (void)sweepTimerFired:(NSTimer *)timer {
    [KHGestureTrigger sweepWindows];
}

@end
