#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <CoreGraphics/CoreGraphics.h>
#import <objc/runtime.h>
#import <objc/message.h>
#include "CydiaSubstrate.h"

@interface NSObject (BSHSpringBoardCompat)
+ (instancetype)sharedInstance;
- (BOOL)isUILocked;
- (BOOL)isLockScreenVisible;
- (BOOL)isLockScreenActive;
- (BOOL)unlockUIFromSource:(int)source withOptions:(NSDictionary *)options;
- (void)unlockWithRequest:(id)request completion:(void (^)(BOOL))completion;
- (BOOL)_attemptUnlockWithPasscode:(NSString *)passcode finishUIUnlock:(BOOL)finish;
- (void)setSource:(int)source;
- (void)setIntent:(int)intent;
- (void)setName:(NSString *)name;
- (void)homeButtonShowPasscodeRecognizerRequestsPasscodeUIToBeShown:(id)recognizer;
- (BOOL)handleHomeButtonSinglePressUp;
- (BOOL)isShowingHomescreen;
- (void)_returnToHomeScreenWithCompletion:(void (^)(BOOL))completion;
- (BOOL)isAppSwitcherShowing;
- (BOOL)isVisible;
- (UIView *)viewForSystemGestureRecognizer:(UIGestureRecognizer *)recognizer;
- (id)_accessibilityFrontMostApplication;
@end

static id BSHGetIvarId(id obj, const char *ivarName) {
    if (!obj || !ivarName) return nil;
    Ivar iv = class_getInstanceVariable(object_getClass(obj), ivarName);
    if (!iv) return nil;
    const char *enc = ivar_getTypeEncoding(iv);
    if (!enc || enc[0] != '@') return nil;
    return object_getIvar(obj, iv);
}

static void BSHLog(NSString *fmt, ...) {
    va_list args;
    va_start(args, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:args];
    va_end(args);
    NSLog(@"[BottomSwipeHome] %@", msg);
    NSString *logPath = @"/tmp/bottom_swipe.log";
    NSString *line = [NSString stringWithFormat:@"%@ %@\n", [NSDate date], msg];
    NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
    if (!data) return;
    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:logPath];
    if (!fh) {
        [data writeToFile:logPath atomically:YES];
    } else {
        unsigned long long size = [fh seekToEndOfFile];
        if (size > 131072) {
            [fh closeFile];
            [data writeToFile:logPath atomically:YES];
        } else {
            [fh writeData:data];
            [fh closeFile];
        }
    }
}

// 100% of bottom edge dedicated to Unlock (LockScreen) / Home (Inside App / Switcher); Control Center reveal disabled.
static const CGFloat kBSHHomeZoneWidthRatio = 1.0f;

typedef NS_ENUM(NSInteger, BSHGestureMode) {
    BSHGestureModePassThrough = 0,
    BSHGestureModeUnlockOrHome = 1,
};

static BSHGestureMode gActiveMode = BSHGestureModePassThrough;
static BOOL gTriggeredThisSwipe = NO;

static BOOL BSHIsScreenLocked(void) {
    Class lsCls = objc_getClass("SBLockScreenManager");
    id ls = (lsCls && [lsCls respondsToSelector:@selector(sharedInstance)]) ? [lsCls sharedInstance] : nil;
    if (!ls) return NO;
    if ([ls respondsToSelector:@selector(isUILocked)] && [ls isUILocked]) return YES;
    if ([ls respondsToSelector:@selector(isLockScreenVisible)] && [ls isLockScreenVisible]) return YES;
    return NO;
}

static BOOL BSHShouldActAsHome(void) {
    Class uiCls = objc_getClass("SBUIController");
    id ui = (uiCls && [uiCls respondsToSelector:@selector(sharedInstance)]) ? [uiCls sharedInstance] : nil;
    if (ui && [ui respondsToSelector:@selector(isAppSwitcherShowing)] && [ui isAppSwitcherShowing]) {
        return YES;
    }
    UIApplication *app = [UIApplication sharedApplication];
    if (app && [app respondsToSelector:@selector(_accessibilityFrontMostApplication)]) {
        if ([app _accessibilityFrontMostApplication] != nil) {
            return YES;
        }
    }
    if (app && [app respondsToSelector:@selector(isShowingHomescreen)]) {
        if (![app isShowingHomescreen]) {
            return YES;
        }
    }
    return NO;
}

static BOOL BSHIsInHomeSwipeZone(id ccController, UIGestureRecognizer *gr) {
    (void)ccController;
    return (gr != nil && kBSHHomeZoneWidthRatio >= 0.99f);
}

static void BSHPerformUnlockOrHome(void) {
    if (BSHIsScreenLocked()) {
        Class lsCls = objc_getClass("SBLockScreenManager");
        id ls = (lsCls && [lsCls respondsToSelector:@selector(sharedInstance)]) ? [lsCls sharedInstance] : nil;
        if (!ls) return;

        Class reqCls = objc_getClass("SBLockScreenUnlockRequest");
        if (reqCls && [ls respondsToSelector:@selector(unlockWithRequest:completion:)]) {
            id req = [[reqCls alloc] init];
            if (req) {
                if ([req respondsToSelector:@selector(setSource:)]) [req setSource:23];
                if ([req respondsToSelector:@selector(setIntent:)]) [req setIntent:2];
                if ([req respondsToSelector:@selector(setName:)]) [req setName:@"SBDashBoardSlideUpToAppController"];
                [ls unlockWithRequest:req completion:^(BOOL ok) {
                    BSHLog(@"LockScreen unlockWithRequest completion ok=%d locked=%d", ok, BSHIsScreenLocked());
                }];
            }
        }

        BOOL unlocked = !BSHIsScreenLocked();
        if (!unlocked && [ls respondsToSelector:@selector(unlockUIFromSource:withOptions:)]) {
            unlocked = [ls unlockUIFromSource:23 withOptions:@{@"SBUIUnlockOptionsTurnOnScreenFirstKey": @YES}];
        }
        if (BSHIsScreenLocked() && [ls respondsToSelector:@selector(_attemptUnlockWithPasscode:finishUIUnlock:)]) {
            unlocked = [ls _attemptUnlockWithPasscode:nil finishUIUnlock:YES];
        }
        BSHLog(@"LockScreen swipe-up unlock -> ok=%d stillLocked=%d", unlocked, BSHIsScreenLocked());
        if (BSHIsScreenLocked() && [ls respondsToSelector:@selector(homeButtonShowPasscodeRecognizerRequestsPasscodeUIToBeShown:)]) {
            [ls homeButtonShowPasscodeRecognizerRequestsPasscodeUIToBeShown:nil];
        }
        return;
    }

    Class uiCls = objc_getClass("SBUIController");
    id ui = (uiCls && [uiCls respondsToSelector:@selector(sharedInstance)]) ? [uiCls sharedInstance] : nil;
    BOOL handled = NO;
    if (ui && [ui respondsToSelector:@selector(handleHomeButtonSinglePressUp)]) {
        handled = [ui handleHomeButtonSinglePressUp];
    }
    if (!handled) {
        UIApplication *app = [UIApplication sharedApplication];
        if (app && [app respondsToSelector:@selector(_returnToHomeScreenWithCompletion:)]) {
            [app _returnToHomeScreenWithCompletion:nil];
            handled = YES;
        }
    }
    BSHLog(@"In-app swipe-up Home -> handled=%d", handled);
}

static BOOL (*orig_cc_allowShow)(id, SEL) = NULL;
static BOOL hook_cc_allowShow(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    return NO;
}

static BOOL (*orig_cc_allowShowSys)(id, SEL) = NULL;
static BOOL hook_cc_allowShowSys(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    return (BSHIsScreenLocked() || BSHShouldActAsHome());
}

static BOOL (*orig_cc_allowShowTransitionSys)(id, SEL) = NULL;
static BOOL hook_cc_allowShowTransitionSys(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    return (BSHIsScreenLocked() || BSHShouldActAsHome());
}

static BOOL (*orig_cc_shouldShowGrabber)(id, SEL) = NULL;
static BOOL hook_cc_shouldShowGrabber(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    return NO;
}

static BOOL (*orig_cc_isGrabberVisible)(id, SEL) = NULL;
static BOOL hook_cc_isGrabberVisible(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    return NO;
}

static BOOL (*orig_cc_inGrabberOnlyMode)(id, SEL) = NULL;
static BOOL hook_cc_inGrabberOnlyMode(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    return NO;
}

static void (*orig_cc_beginSysPres)(id, SEL, id) = NULL;
static void hook_cc_beginSysPres(id self, SEL _cmd, id gr) {
    (void)self; (void)_cmd; (void)gr;
}

static BOOL (*orig_cc_gestureShouldBegin)(id, SEL, UIGestureRecognizer *) = NULL;
static BOOL hook_cc_gestureShouldBegin(id self, SEL _cmd, UIGestureRecognizer *gr) {
    (void)self; (void)_cmd;
    BOOL locked = BSHIsScreenLocked();
    BOOL inApp = !locked && BSHShouldActAsHome();
    if (gr && (locked || inApp)) {
        return YES;
    }
    return NO;
}

static void (*orig_cc_handleGesture)(id, SEL, UIPanGestureRecognizer *) = NULL;
static void hook_cc_handleGesture(id self, SEL _cmd, UIPanGestureRecognizer *gr) {
    (void)_cmd;
    if (!gr) return;

    UIGestureRecognizerState st = gr.state;
    if (st == UIGestureRecognizerStateBegan) {
        BOOL locked = BSHIsScreenLocked();
        BOOL inApp = !locked && BSHShouldActAsHome();
        gTriggeredThisSwipe = NO;
        if (locked || inApp) {
            gActiveMode = BSHGestureModeUnlockOrHome;
            BSHLog(@"Bottom swipe began (locked=%d inApp=%d)", locked, inApp);
            return;
        }
        gActiveMode = BSHGestureModePassThrough;
        return;
    }

    if (gActiveMode == BSHGestureModeUnlockOrHome) {
        UIView *v = [self respondsToSelector:@selector(viewForSystemGestureRecognizer:)]
            ? [self viewForSystemGestureRecognizer:gr]
            : gr.view;
        if (!v) v = gr.view;

        if (st == UIGestureRecognizerStateChanged || st == UIGestureRecognizerStateEnded) {
            if (!gTriggeredThisSwipe) {
                CGPoint trans = v ? [gr translationInView:v] : CGPointZero;
                CGPoint vel = v ? [gr velocityInView:v] : CGPointZero;
                BOOL verticalEnough = (fabsf((float)trans.y) >= fabsf((float)trans.x) * 0.70f);
                BOOL draggedUp = (trans.y <= -24.0f && verticalEnough);
                BOOL flickedUp = (st == UIGestureRecognizerStateEnded && trans.y <= -10.0f && vel.y < -150.0f && verticalEnough);
                if (draggedUp || flickedUp) {
                    gTriggeredThisSwipe = YES;
                    BSHPerformUnlockOrHome();
                }
            }
        }

        if (st == UIGestureRecognizerStateEnded ||
            st == UIGestureRecognizerStateCancelled ||
            st == UIGestureRecognizerStateFailed) {
            gActiveMode = BSHGestureModePassThrough;
            gTriggeredThisSwipe = NO;
        }
    }
}

__attribute__((constructor))
static void BottomSwipeHomeInit(void) {
    @autoreleasepool {
        Class cc = objc_getClass("SBControlCenterController");
        if (!cc) {
            BSHLog(@"ERROR: SBControlCenterController not found");
            return;
        }
        MSHookMessageEx(cc, @selector(allowShowTransition), (IMP)hook_cc_allowShow, (IMP *)&orig_cc_allowShow);
        MSHookMessageEx(cc, @selector(_allowShowTransitionSystemGesture), (IMP)hook_cc_allowShowSys, (IMP *)&orig_cc_allowShowSys);
        MSHookMessageEx(cc, @selector(allowShowTransitionSystemGesture), (IMP)hook_cc_allowShowTransitionSys, (IMP *)&orig_cc_allowShowTransitionSys);
        MSHookMessageEx(cc, @selector(_shouldShowGrabberOnFirstSwipe), (IMP)hook_cc_shouldShowGrabber, (IMP *)&orig_cc_shouldShowGrabber);
        MSHookMessageEx(cc, @selector(isGrabberVisible), (IMP)hook_cc_isGrabberVisible, (IMP *)&orig_cc_isGrabberVisible);
        MSHookMessageEx(cc, @selector(inGrabberOnlyMode), (IMP)hook_cc_inGrabberOnlyMode, (IMP *)&orig_cc_inGrabberOnlyMode);
        MSHookMessageEx(cc, @selector(_beginSystemGesturePresentationWithGestureRecognizer:), (IMP)hook_cc_beginSysPres, (IMP *)&orig_cc_beginSysPres);
        MSHookMessageEx(cc, @selector(gestureRecognizerShouldBegin:), (IMP)hook_cc_gestureShouldBegin, (IMP *)&orig_cc_gestureShouldBegin);
        MSHookMessageEx(cc, @selector(_handleShowControlCenterGesture:), (IMP)hook_cc_handleGesture, (IMP *)&orig_cc_handleGesture);
        BSHLog(@"Initialized on SpringBoard (Home/Unlock zone=100%% bottom edge, ControlCenter disabled)");
    }
}
