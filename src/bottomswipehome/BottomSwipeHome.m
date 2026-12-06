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
- (void)noteMenuButtonSinglePress;
- (id)_userAuthController;
- (BOOL)hasPasscodeSet;
- (BOOL)isAuthenticated;
- (BOOL)_isPasscodeVisible;
- (BOOL)handleHomeButtonSinglePressUp;
- (BOOL)isShowingHomescreen;
- (void)_returnToHomeScreenWithCompletion:(void (^)(BOOL))completion;
- (BOOL)isAppSwitcherShowing;
- (BOOL)isVisible;
- (UIView *)viewForSystemGestureRecognizer:(UIGestureRecognizer *)recognizer;
- (id)_accessibilityFrontMostApplication;
@end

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

typedef NS_ENUM(NSInteger, BSHGestureMode) {
    BSHGestureModePassThrough = 0,
    BSHGestureModeUnlockOrHome = 1,
};

static BSHGestureMode gActiveMode = BSHGestureModePassThrough;
static BOOL gTriggeredThisSwipe = NO;
static CGPoint gStartLocInWin = {0.0f, 0.0f};
static int gSwipeEdge = 0; // 0=bottom(-y), 1=top(+y), 2=right(-x), 3=left(+x)

static int BSHDetectClosestEdge(CGPoint pt, CGRect b) {
    CGFloat w = b.size.width > 1.0f ? b.size.width : 768.0f;
    CGFloat h = b.size.height > 1.0f ? b.size.height : 1024.0f;
    CGFloat dBottom = fabsf((float)(h - pt.y));
    CGFloat dTop    = fabsf((float)pt.y);
    CGFloat dRight  = fabsf((float)(w - pt.x));
    CGFloat dLeft   = fabsf((float)pt.x);
    int edge = 0;
    CGFloat minD = dBottom;
    if (dTop < minD) { minD = dTop; edge = 1; }
    if (dRight < minD) { minD = dRight; edge = 2; }
    if (dLeft < minD) { edge = 3; }
    return edge;
}

static void BSHProjectEdge(int edge, CGPoint v, CGFloat *outInward, CGFloat *outOrtho) {
    switch (edge) {
        case 1: *outInward = v.y;  *outOrtho = fabsf((float)v.x); break; // top -> +y
        case 2: *outInward = -v.x; *outOrtho = fabsf((float)v.y); break; // right -> -x
        case 3: *outInward = v.x;  *outOrtho = fabsf((float)v.y); break; // left -> +x
        default: *outInward = -v.y; *outOrtho = fabsf((float)v.x); break; // bottom -> -y
    }
}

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

static void BSHPerformUnlockOrHome(void) {
    if (BSHIsScreenLocked()) {
        Class lsCls = objc_getClass("SBLockScreenManager");
        id ls = (lsCls && [lsCls respondsToSelector:@selector(sharedInstance)]) ? [lsCls sharedInstance] : nil;
        if (!ls) return;

        id auth = [ls respondsToSelector:@selector(_userAuthController)] ? [ls _userAuthController] : nil;
        BOOL hasPass = (auth && [auth respondsToSelector:@selector(hasPasscodeSet)]) ? [auth hasPasscodeSet] : NO;
        BOOL isAuth = (auth && [auth respondsToSelector:@selector(isAuthenticated)]) ? [auth isAuthenticated] : YES;

        Class reqCls = objc_getClass("SBLockScreenUnlockRequest");
        if (reqCls && [ls respondsToSelector:@selector(unlockWithRequest:completion:)]) {
            id req = [[reqCls alloc] init];
            if (req) {
                if ([req respondsToSelector:@selector(setSource:)]) [req setSource:10];
                if ([req respondsToSelector:@selector(setIntent:)]) [req setIntent:3];
                if ([req respondsToSelector:@selector(setName:)]) [req setName:@"BSHBottomSwipeUnlock"];
                [ls unlockWithRequest:req completion:^(BOOL ok) {
                    BSHLog(@"LockScreen unlockWithRequest(10,3) ok=%d uiLocked=%d lsVis=%d passVis=%d",
                           ok,
                           [ls respondsToSelector:@selector(isUILocked)] ? [ls isUILocked] : -1,
                           [ls respondsToSelector:@selector(isLockScreenVisible)] ? [ls isLockScreenVisible] : -1,
                           [ls respondsToSelector:@selector(_isPasscodeVisible)] ? [ls _isPasscodeVisible] : -1);
                }];
            }
        }

        BOOL unlocked = !BSHIsScreenLocked();
        if (!unlocked && [ls respondsToSelector:@selector(unlockUIFromSource:withOptions:)]) {
            unlocked = [ls unlockUIFromSource:10 withOptions:@{@"SBUIUnlockOptionsTurnOnScreenFirstKey": @YES}];
        }
        if (BSHIsScreenLocked() && !hasPass && [ls respondsToSelector:@selector(noteMenuButtonSinglePress)]) {
            [ls noteMenuButtonSinglePress];
        }
        BSHLog(@"LockScreen swipe-up unlock -> ok=%d hasPass=%d isAuth=%d uiLocked=%d passVis=%d",
               unlocked, hasPass, isAuth,
               [ls respondsToSelector:@selector(isUILocked)] ? [ls isUILocked] : -1,
               [ls respondsToSelector:@selector(_isPasscodeVisible)] ? [ls _isPasscodeVisible] : -1);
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
    (void)self; (void)_cmd;
    if (!gr) return;

    UIView *win = gr.view;
    UIGestureRecognizerState st = gr.state;
    if (st == UIGestureRecognizerStateBegan) {
        BOOL locked = BSHIsScreenLocked();
        BOOL inApp = !locked && BSHShouldActAsHome();
        gTriggeredThisSwipe = NO;
        if (locked || inApp) {
            gActiveMode = BSHGestureModeUnlockOrHome;
            gStartLocInWin = win ? [gr locationInView:win] : CGPointZero;
            CGRect wb = win ? win.bounds : [UIScreen mainScreen].bounds;
            gSwipeEdge = BSHDetectClosestEdge(gStartLocInWin, wb);
            BSHLog(@"Bottom swipe began (locked=%d inApp=%d edge=%d start=(%.0f,%.0f) win=%.0fx%.0f)",
                   locked, inApp, gSwipeEdge, gStartLocInWin.x, gStartLocInWin.y, wb.size.width, wb.size.height);
            return;
        }
        gActiveMode = BSHGestureModePassThrough;
        return;
    }

    if (gActiveMode == BSHGestureModeUnlockOrHome) {
        CGPoint loc = win ? [gr locationInView:win] : CGPointZero;
        CGPoint locDelta = CGPointMake(loc.x - gStartLocInWin.x, loc.y - gStartLocInWin.y);
        CGPoint trans = win ? [gr translationInView:win] : CGPointZero;
        CGPoint vel = win ? [gr velocityInView:win] : CGPointZero;

        CGFloat inLoc = 0.0f, orthoLoc = 0.0f;
        CGFloat inTrans = 0.0f, orthoTrans = 0.0f;
        CGFloat inVel = 0.0f, orthoVel = 0.0f;
        BSHProjectEdge(gSwipeEdge, locDelta, &inLoc, &orthoLoc);
        BSHProjectEdge(gSwipeEdge, trans, &inTrans, &orthoTrans);
        BSHProjectEdge(gSwipeEdge, vel, &inVel, &orthoVel);

        CGFloat bestInward = MAX(inLoc, inTrans);
        CGFloat bestOrtho = (inLoc >= inTrans) ? orthoLoc : orthoTrans;
        (void)orthoVel;

        if ((st == UIGestureRecognizerStateChanged || st == UIGestureRecognizerStateEnded) && !gTriggeredThisSwipe) {
            BOOL dirOk = (bestInward >= bestOrtho * 0.45f);
            BOOL draggedInward = (bestInward >= 10.0f && dirOk);
            BOOL endedSwipe = (st == UIGestureRecognizerStateEnded && (bestInward >= 3.0f || inVel >= 50.0f) && bestInward >= -4.0f);
            if (draggedInward || endedSwipe) {
                gTriggeredThisSwipe = YES;
                BSHPerformUnlockOrHome();
            }
        }

        if (st == UIGestureRecognizerStateEnded ||
            st == UIGestureRecognizerStateCancelled ||
            st == UIGestureRecognizerStateFailed) {
            if (!gTriggeredThisSwipe) {
                BSHLog(@"Bottom swipe end NO-TRIG st=%ld edge=%d in=%.1f inVel=%.0f loc=(%.0f,%.0f) trans=(%.1f,%.1f)",
                       (long)st, gSwipeEdge, bestInward, inVel, loc.x, loc.y, trans.x, trans.y);
            }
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
