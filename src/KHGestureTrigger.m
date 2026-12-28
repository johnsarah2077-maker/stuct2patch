#import "KHGestureTrigger.h"
#import "KHProxyPanel.h"
#import "KHLog.h"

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

static void KHAttachGestureToWindow(UIWindow *window) {
    if (!window) return;
    // Our own panel window sits above UIWindowLevelAlert; never attach to it.
    if (window.windowLevel >= UIWindowLevelAlert) return;
    if (objc_getAssociatedObject(window, &kKHGestureAttachedKey)) return;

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
        Class windowClass = [UIWindow class];
        Method original = class_getInstanceMethod(windowClass, @selector(makeKeyAndVisible));
        Method replacement = class_getInstanceMethod(windowClass, @selector(kh_makeKeyAndVisible));
        if (original && replacement) {
            method_exchangeImplementations(original, replacement);
        }

        [[NSNotificationCenter defaultCenter] addObserver:[KHGestureTrigger shared]
                                                 selector:@selector(windowDidBecomeKey:)
                                                     name:UIWindowDidBecomeKeyNotification
                                                   object:nil];

        if (@available(iOS 13.0, *)) {
            for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
                if ([scene isKindOfClass:[UIWindowScene class]]) {
                    for (UIWindow *window in ((UIWindowScene *)scene).windows) {
                        KHAttachGestureToWindow(window);
                    }
                }
            }
        }
        KHLog(@"two-finger long press trigger installed");
    });
}

- (void)windowDidBecomeKey:(NSNotification *)notification {
    id object = notification.object;
    if ([object isKindOfClass:[UIWindow class]]) {
        KHAttachGestureToWindow((UIWindow *)object);
    }
}

@end
