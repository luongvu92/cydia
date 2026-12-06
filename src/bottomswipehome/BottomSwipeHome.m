#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <CoreGraphics/CoreGraphics.h>
#import <objc/runtime.h>
#import <objc/message.h>
#include "CydiaSubstrate.h"

@interface NSObject (BSHSpringBoardCompat)
+ (instancetype)sharedInstance;
+ (instancetype)sharedInstanceIfExists;
+ (instancetype)mainDisplayManager;
- (BOOL)isUILocked;
- (BOOL)isLockScreenVisible;
- (BOOL)isLockScreenActive;
- (BOOL)unlockUIFromSource:(int)source withOptions:(NSDictionary *)options;
- (void)unlockWithRequest:(id)request completion:(void (^)(BOOL))completion;
- (void)setSource:(int)source;
- (void)setIntent:(int)intent;
- (void)setName:(NSString *)name;
- (void)setPasscodeVisible:(BOOL)visible animated:(BOOL)animated;
- (void)homeButtonShowPasscodeRecognizerRequestsPasscodeUIToBeShown:(id)recognizer;
- (void)noteMenuButtonSinglePress;
- (id)dashBoardViewController;
- (BOOL)isPasscodeLockVisible;
- (BOOL)isSystemGesturePermittedForPresentingController:(id)controller;
- (id)_userAuthController;
- (BOOL)hasPasscodeSet;
- (BOOL)isAuthenticated;
- (BOOL)_isPasscodeVisible;
- (BOOL)handleHomeButtonSinglePressUp;
- (BOOL)isShowingHomescreen;
- (void)_returnToHomeScreenWithCompletion:(void (^)(BOOL))completion;
- (BOOL)isAppSwitcherShowing;
- (BOOL)isVisible;
- (BOOL)isGestureWithTypeAllowed:(NSUInteger)type;
- (BOOL)_isGestureWithTypeAllowed:(NSUInteger)type;
- (void)_disableSystemGesture:(id)gr withType:(NSUInteger)type;
- (void)_evaluateEnablement;
- (id)_accessibilityFrontMostApplication;
- (id)_lockOutController;
- (id)lockScreenViewController;
- (BOOL)screenIsOn;
- (BOOL)isBlocked;
- (BOOL)isLockedOut;
- (BOOL)_isUnlockDisabled;
- (BOOL)canUIUnlockFromSource:(int)source;
- (BOOL)canBeDeactivatedForUIUnlockFromSource:(int)source;
- (UIInterfaceOrientation)_touchInterfaceOrientation;
- (UIInterfaceOrientation)activeInterfaceOrientation;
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

// 100% of bottom edge dedicated to Unlock/Passcode (LockScreen) or Home (Inside App / Switcher); Control Center reveal disabled.

typedef NS_ENUM(NSInteger, BSHGestureMode) {
    BSHGestureModePassThrough = 0,
    BSHGestureModeUnlockOrHome = 1,
};

static BSHGestureMode gActiveMode = BSHGestureModePassThrough;
static BOOL gTriggeredThisSwipe = NO;
static BOOL gBeganLocked = NO;
static BOOL gBeganPassVisible = NO;
static CGPoint gStartLocInWin = {0.0f, 0.0f};
static CGPoint gStartLocInCur = {0.0f, 0.0f};
static CGRect gBeganCurBounds = {{0.0f, 0.0f}, {768.0f, 1024.0f}};
static CFAbsoluteTime gLastActionTs = 0.0;

static UIInterfaceOrientation BSHActiveOrientation(UIGestureRecognizer *gr) {
    if (gr && [gr respondsToSelector:@selector(_touchInterfaceOrientation)]) {
        UIInterfaceOrientation o = [(id)gr _touchInterfaceOrientation];
        if (o != UIInterfaceOrientationUnknown) return o;
    }
    UIApplication *app = [UIApplication sharedApplication];
    if (app && [app respondsToSelector:@selector(activeInterfaceOrientation)]) {
        UIInterfaceOrientation o = [(id)app activeInterfaceOrientation];
        if (o != UIInterfaceOrientationUnknown) return o;
    }
    return app ? [app statusBarOrientation] : UIInterfaceOrientationPortrait;
}

static CGRect BSHCurrentScreenBounds(UIGestureRecognizer *gr, UIInterfaceOrientation *outOrient) {
    UIInterfaceOrientation orient = BSHActiveOrientation(gr);
    if (outOrient) *outOrient = orient;
    UIScreen *scr = [UIScreen mainScreen];
    if (!scr) return CGRectMake(0.0f, 0.0f, 768.0f, 1024.0f);
    if ([scr respondsToSelector:@selector(coordinateSpace)]) {
        CGRect b = scr.coordinateSpace.bounds;
        if (b.size.width > 1.0f && b.size.height > 1.0f) return b;
    }
    CGRect fb = scr.bounds;
    CGFloat minSide = MIN(fb.size.width, fb.size.height);
    CGFloat maxSide = MAX(fb.size.width, fb.size.height);
    if (UIInterfaceOrientationIsLandscape(orient)) {
        return CGRectMake(0.0f, 0.0f, maxSide, minSide);
    }
    return CGRectMake(0.0f, 0.0f, minSide, maxSide);
}

static CGPoint BSHPointInCurrentSpace(UIGestureRecognizer *gr, UIView *win, CGPoint ptInWin, CGRect *outCurBounds, UIInterfaceOrientation *outOrient) {
    UIInterfaceOrientation orient = UIInterfaceOrientationPortrait;
    CGRect curB = BSHCurrentScreenBounds(gr, &orient);
    if (outCurBounds) *outCurBounds = curB;
    if (outOrient) *outOrient = orient;
    UIScreen *scr = [UIScreen mainScreen];
    CGRect wb = win ? win.bounds : (scr ? scr.bounds : CGRectMake(0.0f, 0.0f, 768.0f, 1024.0f));
    // NOTE: On iOS 10 FBSystemGestureWindow stays unrotated (768x1024) and convertPoint:toCoordinateSpace: returns unrotated coords.
    if (wb.size.width > wb.size.height && curB.size.width > curB.size.height) {
        return ptInWin;
    }
    if (wb.size.width <= wb.size.height && curB.size.width <= curB.size.height && orient != UIInterfaceOrientationPortraitUpsideDown) {
        return ptInWin;
    }
    if (wb.size.width <= wb.size.height && curB.size.width > curB.size.height && !UIInterfaceOrientationIsLandscape(orient)) {
        orient = UIInterfaceOrientationLandscapeLeft;
        if (outOrient) *outOrient = orient;
    }
    switch (orient) {
        case UIInterfaceOrientationPortraitUpsideDown:
            return CGPointMake(wb.size.width - ptInWin.x, wb.size.height - ptInWin.y);
        case UIInterfaceOrientationLandscapeLeft:
            return CGPointMake(wb.size.height - ptInWin.y, ptInWin.x);
        case UIInterfaceOrientationLandscapeRight:
            return CGPointMake(ptInWin.y, wb.size.width - ptInWin.x);
        default:
            return ptInWin;
    }
}

static CGPoint BSHVectorInCurrentSpace(UIGestureRecognizer *gr, UIView *win, CGPoint vecInWin) {
    UIInterfaceOrientation orient = UIInterfaceOrientationPortrait;
    CGRect curB = BSHCurrentScreenBounds(gr, &orient);
    UIScreen *scr = [UIScreen mainScreen];
    CGRect wb = win ? win.bounds : (scr ? scr.bounds : CGRectMake(0.0f, 0.0f, 768.0f, 1024.0f));
    if ((wb.size.width > wb.size.height) == (curB.size.width > curB.size.height) && orient != UIInterfaceOrientationPortraitUpsideDown) {
        return vecInWin;
    }
    if (wb.size.width <= wb.size.height && curB.size.width > curB.size.height && !UIInterfaceOrientationIsLandscape(orient)) {
        orient = UIInterfaceOrientationLandscapeLeft;
    }
    switch (orient) {
        case UIInterfaceOrientationPortraitUpsideDown:
            return CGPointMake(-vecInWin.x, -vecInWin.y);
        case UIInterfaceOrientationLandscapeLeft:
            return CGPointMake(-vecInWin.y, vecInWin.x);
        case UIInterfaceOrientationLandscapeRight:
            return CGPointMake(vecInWin.y, -vecInWin.x);
        default:
            return vecInWin;
    }
}

static BOOL BSHIsBottomEdgeStart(CGPoint curPt, CGRect curBounds) {
    CGFloat h = (curBounds.size.height > 1.0f) ? curBounds.size.height : 1024.0f;
    // Allow up to 180pt upward travel before ShouldBegin/Began fires on fast flicks
    return (curPt.y >= h - 180.0f && curPt.y <= h + 24.0f);
}

static id BSHGetLockScreenManager(void) {
    Class lsCls = objc_getClass("SBLockScreenManager");
    if (!lsCls) return nil;
    if ([lsCls respondsToSelector:@selector(sharedInstanceIfExists)]) {
        return [lsCls sharedInstanceIfExists];
    }
    return [lsCls respondsToSelector:@selector(sharedInstance)] ? [lsCls sharedInstance] : nil;
}

static BOOL BSHIsScreenLocked(void) {
    id ls = BSHGetLockScreenManager();
    if (!ls) return NO;
    if ([ls respondsToSelector:@selector(isUILocked)] && [ls isUILocked]) return YES;
    if ([ls respondsToSelector:@selector(isLockScreenVisible)] && [ls isLockScreenVisible]) return YES;
    return NO;
}

static BOOL BSHIsPasscodeUIVisible(id ls) {
    if (!ls) return NO;
    if ([ls respondsToSelector:@selector(_isPasscodeVisible)] && [ls _isPasscodeVisible]) return YES;
    id db = [ls respondsToSelector:@selector(dashBoardViewController)] ? [ls dashBoardViewController] : nil;
    if (db && [db respondsToSelector:@selector(isPasscodeLockVisible)] && [db isPasscodeLockVisible]) return YES;
    return NO;
}

static BOOL BSHShouldActAsHome(void) {
    Class uiCls = objc_getClass("SBUIController");
    id ui = nil;
    if (uiCls && [uiCls respondsToSelector:@selector(sharedInstanceIfExists)]) {
        ui = [uiCls sharedInstanceIfExists];
    } else if (uiCls && [uiCls respondsToSelector:@selector(sharedInstance)]) {
        ui = [uiCls sharedInstance];
    }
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

static void BSHPerformLockScreenSwipeUp(void) {
    id ls = BSHGetLockScreenManager();
    if (!ls || !BSHIsScreenLocked()) return;

    if (BSHIsPasscodeUIVisible(ls)) {
        BSHLog(@"LockScreen passcode keypad already visible -> swipe ignored safely");
        return;
    }

    id auth = [ls respondsToSelector:@selector(_userAuthController)] ? [ls _userAuthController] : nil;
    BOOL hasPass = (auth && [auth respondsToSelector:@selector(hasPasscodeSet)]) ? [auth hasPasscodeSet] : NO;
    BOOL isAuth = (auth && [auth respondsToSelector:@selector(isAuthenticated)]) ? [auth isAuthenticated] : YES;

    if (hasPass && !isAuth) {
        // Show passcode keypad cleanly AFTER finger lifts; never call unlock/attempt APIs that could fail attempts.
        BOOL shown = NO;
        if ([ls respondsToSelector:@selector(setPasscodeVisible:animated:)]) {
            [ls setPasscodeVisible:YES animated:YES];
            shown = YES;
        } else if ([ls respondsToSelector:@selector(homeButtonShowPasscodeRecognizerRequestsPasscodeUIToBeShown:)]) {
            [ls homeButtonShowPasscodeRecognizerRequestsPasscodeUIToBeShown:nil];
            shown = YES;
        }
        BSHLog(@"LockScreen swipe-up (passcode set) -> showPasscode=%d passVis=%d",
               shown, BSHIsPasscodeUIVisible(ls));
        return;
    }

    // No passcode (or already authenticated): unlock directly to Home screen.
    // Note: SBLockScreenManager unlockWithRequest:completion: hardcodes SBUIUnlockOptionsTurnOnScreenFirstKey=@YES,
    // which makes unlockUIFromSource: abort when shouldAutoUnlockForSource: is NO (e.g. source 10 on woken screen).
    // Calling unlockUIFromSource: directly with TurnOnScreenFirstKey=@NO mirrors SBHomeHardwareButtonActions when screenIsOn.
    id lockOut = [ls respondsToSelector:@selector(_lockOutController)] ? [ls _lockOutController] : nil;
    id dash = [ls respondsToSelector:@selector(lockScreenViewController)] ? [ls lockScreenViewController] : nil;
    id bkCls = objc_getClass("SBBacklightController");
    id bk = (bkCls && [bkCls respondsToSelector:@selector(sharedInstance)]) ? [bkCls sharedInstance] : nil;
    BOOL screenOn = (bk && [bk respondsToSelector:@selector(screenIsOn)]) ? [bk screenIsOn] : YES;
    BOOL isBlocked = (lockOut && [lockOut respondsToSelector:@selector(isBlocked)]) ? [lockOut isBlocked] : NO;
    BOOL isLockedOut = (lockOut && [lockOut respondsToSelector:@selector(isLockedOut)]) ? [lockOut isLockedOut] : NO;
    BOOL unlockDis = [ls respondsToSelector:@selector(_isUnlockDisabled)] ? [ls _isUnlockDisabled] : NO;
    int canUI10 = (dash && [dash respondsToSelector:@selector(canUIUnlockFromSource:)]) ? (int)[dash canUIUnlockFromSource:10] : -1;
    int canUI11 = (dash && [dash respondsToSelector:@selector(canUIUnlockFromSource:)]) ? (int)[dash canUIUnlockFromSource:11] : -1;
    int canDeact10 = (dash && [dash respondsToSelector:@selector(canBeDeactivatedForUIUnlockFromSource:)]) ? (int)[dash canBeDeactivatedForUIUnlockFromSource:10] : -1;
    BSHLog(@"LockScreen state: hasPass=%d isAuth=%d screenOn=%d blocked=%d lockedOut=%d dis=%d can10=%d can11=%d deact10=%d",
           hasPass, isAuth, screenOn, isBlocked, isLockedOut, unlockDis, canUI10, canUI11, canDeact10);

    NSDictionary *opts = @{
        @"SBUIUnlockOptionsTurnOnScreenFirstKey": @(screenOn ? NO : YES),
        @"SBUIUnlockOptionsStartFadeInAnimation": @NO
    };
    BOOL unlocked = NO;
    if ([ls respondsToSelector:@selector(unlockUIFromSource:withOptions:)]) {
        unlocked = [ls unlockUIFromSource:10 withOptions:opts];
        if (!unlocked && BSHIsScreenLocked()) {
            unlocked = [ls unlockUIFromSource:11 withOptions:opts];
        }
    }
    BSHLog(@"LockScreen unlockUIFromSource -> ok=%d uiLocked=%d",
           unlocked, [ls respondsToSelector:@selector(isUILocked)] ? [ls isUILocked] : -1);
}

static void BSHPerformHomeAction(void) {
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

static BOOL (*orig_sgm_isAllowed)(id, SEL, NSUInteger) = NULL;
static BOOL hook_sgm_isAllowed(id self, SEL _cmd, NSUInteger type) {
    if (type == 3) {
        return YES;
    }
    return orig_sgm_isAllowed ? orig_sgm_isAllowed(self, _cmd, type) : YES;
}

static BOOL (*orig_sgm_privIsAllowed)(id, SEL, NSUInteger) = NULL;
static BOOL hook_sgm_privIsAllowed(id self, SEL _cmd, NSUInteger type) {
    if (type == 3) {
        return YES;
    }
    return orig_sgm_privIsAllowed ? orig_sgm_privIsAllowed(self, _cmd, type) : YES;
}

static BOOL (*orig_mdSgm_privIsAllowed)(id, SEL, NSUInteger) = NULL;
static BOOL hook_mdSgm_privIsAllowed(id self, SEL _cmd, NSUInteger type) {
    if (type == 3) {
        return YES;
    }
    return orig_mdSgm_privIsAllowed ? orig_mdSgm_privIsAllowed(self, _cmd, type) : YES;
}

static void (*orig_sgm_disableGesture)(id, SEL, id, NSUInteger) = NULL;
static void hook_sgm_disableGesture(id self, SEL _cmd, id gr, NSUInteger type) {
    // Keep ControlCenter's edge pan recognizer attached on LockScreen so BottomSwipeHome stays active.
    if (type == 3) {
        return;
    }
    if (orig_sgm_disableGesture) {
        orig_sgm_disableGesture(self, _cmd, gr, type);
    }
}

static BOOL (*orig_db_isSysGesturePermitted)(id, SEL, id) = NULL;
static BOOL hook_db_isSysGesturePermitted(id self, SEL _cmd, id controller) {
    Class ccCls = objc_getClass("SBControlCenterController");
    if (ccCls && controller && [controller isKindOfClass:ccCls]) {
        return YES;
    }
    return orig_db_isSysGesturePermitted ? orig_db_isSysGesturePermitted(self, _cmd, controller) : YES;
}

static BOOL (*orig_cc_gestureShouldBegin)(id, SEL, UIGestureRecognizer *) = NULL;
static BOOL hook_cc_gestureShouldBegin(id self, SEL _cmd, UIGestureRecognizer *gr) {
    (void)self; (void)_cmd;
    if (!gr) return NO;
    UIView *win = gr.view;
    if (win) {
        CGRect curB = CGRectZero;
        UIInterfaceOrientation orient = UIInterfaceOrientationPortrait;
        CGPoint locWin = [gr locationInView:win];
        CGPoint startCur = BSHPointInCurrentSpace(gr, win, locWin, &curB, &orient);
        if (!BSHIsBottomEdgeStart(startCur, curB)) {
            BSHLog(@"ShouldBegin REJECT non-bottom o=%d startWin=(%.0f,%.0f) startCur=(%.0f,%.0f) cur=%.0fx%.0f winB=%.0fx%.0f",
                   (int)orient, locWin.x, locWin.y, startCur.x, startCur.y,
                   curB.size.width, curB.size.height,
                   win.bounds.size.width, win.bounds.size.height);
            return NO;
        }
    }
    gr.cancelsTouchesInView = YES;
    gr.delaysTouchesEnded = YES;
    BOOL locked = BSHIsScreenLocked();
    BOOL inApp = !locked && BSHShouldActAsHome();
    if (!locked && !inApp) {
        BSHLog(@"ShouldBegin REJECT idle/home locked=%d inApp=%d", locked, inApp);
        return NO;
    }
    return YES;
}

static void (*orig_cc_handleGesture)(id, SEL, UIPanGestureRecognizer *) = NULL;
static void hook_cc_handleGesture(id self, SEL _cmd, UIPanGestureRecognizer *gr) {
    (void)self; (void)_cmd;
    if (!gr) return;

    UIView *win = gr.view;
    UIGestureRecognizerState st = gr.state;
    if (st == UIGestureRecognizerStateBegan) {
        gr.cancelsTouchesInView = YES;
        gr.delaysTouchesEnded = YES;
        BOOL locked = BSHIsScreenLocked();
        BOOL inApp = !locked && BSHShouldActAsHome();
        gTriggeredThisSwipe = NO;
        gBeganLocked = locked;
        gBeganPassVisible = locked ? BSHIsPasscodeUIVisible(BSHGetLockScreenManager()) : NO;
        if (locked || inApp) {
            gStartLocInWin = win ? [gr locationInView:win] : CGPointZero;
            CGRect curB = CGRectZero;
            UIInterfaceOrientation orient = UIInterfaceOrientationPortrait;
            CGPoint startCur = BSHPointInCurrentSpace(gr, win, gStartLocInWin, &curB, &orient);
            gStartLocInCur = startCur;
            gBeganCurBounds = curB;
            if (!BSHIsBottomEdgeStart(startCur, curB)) {
                gActiveMode = BSHGestureModePassThrough;
                BSHLog(@"Bottom swipe REJECTED non-bottom o=%d startWin=(%.0f,%.0f) startCur=(%.0f,%.0f) cur=%.0fx%.0f",
                       (int)orient, gStartLocInWin.x, gStartLocInWin.y, startCur.x, startCur.y, curB.size.width, curB.size.height);
                return;
            }
            gActiveMode = BSHGestureModeUnlockOrHome;
            BSHLog(@"Bottom swipe began (o=%d locked=%d passVis=%d inApp=%d startWin=(%.0f,%.0f) startCur=(%.0f,%.0f) cur=%.0fx%.0f)",
                   (int)orient, locked, gBeganPassVisible, inApp,
                   gStartLocInWin.x, gStartLocInWin.y,
                   startCur.x, startCur.y,
                   curB.size.width, curB.size.height);
            return;
        }
        gActiveMode = BSHGestureModePassThrough;
        return;
    }

    if (gActiveMode == BSHGestureModeUnlockOrHome) {
        CGPoint curWin = win ? [gr locationInView:win] : CGPointZero;
        CGPoint transWin = win ? [gr translationInView:win] : CGPointZero;
        CGPoint velWin = win ? [gr velocityInView:win] : CGPointZero;

        CGRect curB = gBeganCurBounds;
        CGPoint curCur = BSHPointInCurrentSpace(gr, win, curWin, &curB, NULL);
        CGPoint locDeltaCur = CGPointMake(curCur.x - gStartLocInCur.x, curCur.y - gStartLocInCur.y);
        CGPoint transCur = BSHVectorInCurrentSpace(gr, win, transWin);
        CGPoint velCur = BSHVectorInCurrentSpace(gr, win, velWin);

        CGFloat upLoc = -locDeltaCur.y;
        CGFloat horizLoc = fabsf((float)locDeltaCur.x);
        CGFloat upTrans = -transCur.y;
        CGFloat horizTrans = fabsf((float)transCur.x);

        CGFloat bestUp = MAX(upLoc, upTrans);
        CGFloat bestHoriz = (upLoc >= upTrans) ? horizLoc : horizTrans;
        CGFloat upVel = -velCur.y;

        BOOL dirOk = (bestUp >= bestHoriz * 0.65f);
        CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();

        if (gBeganLocked) {
            // Wait for finger lift (Ended) on LockScreen so Passcode keypad never slides under active touches.
            if (st == UIGestureRecognizerStateEnded && !gTriggeredThisSwipe && !gBeganPassVisible) {
                BOOL swipeOk = dirOk && (bestUp >= 14.0f || (upVel >= 100.0f && bestUp >= 6.0f)) && bestUp >= 4.0f;
                if (swipeOk && (now - gLastActionTs >= 0.45)) {
                    gTriggeredThisSwipe = YES;
                    gLastActionTs = now;
                    BSHPerformLockScreenSwipeUp();
                }
            }
        } else {
            if ((st == UIGestureRecognizerStateChanged || st == UIGestureRecognizerStateEnded) && !gTriggeredThisSwipe) {
                BOOL draggedUp = (dirOk && bestUp >= 14.0f);
                BOOL endedSwipe = (st == UIGestureRecognizerStateEnded && dirOk && (bestUp >= 8.0f || (upVel >= 80.0f && bestUp >= 4.0f)));
                if ((draggedUp || endedSwipe) && (now - gLastActionTs >= 0.35)) {
                    gTriggeredThisSwipe = YES;
                    gLastActionTs = now;
                    BSHPerformHomeAction();
                }
            }
        }

        if (st == UIGestureRecognizerStateEnded ||
            st == UIGestureRecognizerStateCancelled ||
            st == UIGestureRecognizerStateFailed) {
            if (!gTriggeredThisSwipe) {
                BSHLog(@"Bottom swipe end NO-TRIG locked=%d passVis=%d st=%ld up=%.1f horiz=%.1f upVel=%.0f dirOk=%d",
                       gBeganLocked, gBeganPassVisible, (long)st, bestUp, bestHoriz, upVel, dirOk);
            }
            gActiveMode = BSHGestureModePassThrough;
            gTriggeredThisSwipe = NO;
            gBeganLocked = NO;
            gBeganPassVisible = NO;
        }
    }
}

static id (*orig_cc_init)(id, SEL) = NULL;
static id hook_cc_init(id self, SEL _cmd) {
    id res = orig_cc_init ? orig_cc_init(self, _cmd) : self;
    if (res) {
        Ivar iv = class_getInstanceVariable([res class], "_controlCenterGestureRecognizer");
        if (iv) {
            id gr = object_getIvar(res, iv);
            if ([gr isKindOfClass:[UIGestureRecognizer class]]) {
                [(UIGestureRecognizer *)gr setCancelsTouchesInView:YES];
                [(UIGestureRecognizer *)gr setDelaysTouchesEnded:YES];
            }
        }
    }
    return res;
}

__attribute__((constructor))
static void BottomSwipeHomeInit(void) {
    @autoreleasepool {
        Class cc = objc_getClass("SBControlCenterController");
        if (!cc) {
            BSHLog(@"ERROR: SBControlCenterController not found");
            return;
        }
        MSHookMessageEx(cc, @selector(init), (IMP)hook_cc_init, (IMP *)&orig_cc_init);
        MSHookMessageEx(cc, @selector(allowShowTransition), (IMP)hook_cc_allowShow, (IMP *)&orig_cc_allowShow);
        MSHookMessageEx(cc, @selector(_allowShowTransitionSystemGesture), (IMP)hook_cc_allowShowSys, (IMP *)&orig_cc_allowShowSys);
        MSHookMessageEx(cc, @selector(allowShowTransitionSystemGesture), (IMP)hook_cc_allowShowTransitionSys, (IMP *)&orig_cc_allowShowTransitionSys);
        MSHookMessageEx(cc, @selector(_shouldShowGrabberOnFirstSwipe), (IMP)hook_cc_shouldShowGrabber, (IMP *)&orig_cc_shouldShowGrabber);
        MSHookMessageEx(cc, @selector(isGrabberVisible), (IMP)hook_cc_isGrabberVisible, (IMP *)&orig_cc_isGrabberVisible);
        MSHookMessageEx(cc, @selector(inGrabberOnlyMode), (IMP)hook_cc_inGrabberOnlyMode, (IMP *)&orig_cc_inGrabberOnlyMode);
        MSHookMessageEx(cc, @selector(_beginSystemGesturePresentationWithGestureRecognizer:), (IMP)hook_cc_beginSysPres, (IMP *)&orig_cc_beginSysPres);
        MSHookMessageEx(cc, @selector(gestureRecognizerShouldBegin:), (IMP)hook_cc_gestureShouldBegin, (IMP *)&orig_cc_gestureShouldBegin);
        MSHookMessageEx(cc, @selector(_handleShowControlCenterGesture:), (IMP)hook_cc_handleGesture, (IMP *)&orig_cc_handleGesture);

        Class sgm = objc_getClass("SBSystemGestureManager");
        if (sgm) {
            MSHookMessageEx(sgm, @selector(isGestureWithTypeAllowed:), (IMP)hook_sgm_isAllowed, (IMP *)&orig_sgm_isAllowed);
            MSHookMessageEx(sgm, @selector(_isGestureWithTypeAllowed:), (IMP)hook_sgm_privIsAllowed, (IMP *)&orig_sgm_privIsAllowed);
            MSHookMessageEx(sgm, @selector(_disableSystemGesture:withType:), (IMP)hook_sgm_disableGesture, (IMP *)&orig_sgm_disableGesture);
        }

        Class mdSgm = objc_getClass("SBMainDisplaySystemGestureManager");
        if (mdSgm) {
            MSHookMessageEx(mdSgm, @selector(_isGestureWithTypeAllowed:), (IMP)hook_mdSgm_privIsAllowed, (IMP *)&orig_mdSgm_privIsAllowed);
        }

        Class db = objc_getClass("SBDashBoardViewController");
        if (db) {
            MSHookMessageEx(db, @selector(isSystemGesturePermittedForPresentingController:), (IMP)hook_db_isSysGesturePermitted, (IMP *)&orig_db_isSysGesturePermitted);
        }

        BSHLog(@"Initialized v1.0.8 on SpringBoard (fixed Portrait FBSystemGestureWindow -> Landscape/Portrait rotation transform)");
    }
}
