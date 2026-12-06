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
- (void)homeButtonShowPasscodeRecognizerRequestsPasscodeUIToBeShown:(id)recognizer;
- (BOOL)handleHomeButtonSinglePressUp;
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

// Left+Center 78% of bottom edge -> Unlock (LockScreen) or Home (Inside App / Switcher).
// Rightmost 22% stays dedicated to Control Center so sliders & toggles remain accessible.
static const CGFloat kBSHHomeZoneWidthRatio = 0.78f;

typedef NS_ENUM(NSInteger, BSHGestureMode) {
    BSHGestureModePassThrough = 0,
    BSHGestureModeUnlockOrHome = 1,
};

static BSHGestureMode gActiveMode = BSHGestureModePassThrough;
static BOOL gTriggeredThisSwipe = NO;
static BOOL gForceAllowLockGesture = NO;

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
    return NO;
}

static BOOL BSHIsInHomeSwipeZone(id ccController, UIGestureRecognizer *gr) {
    if (!gr) return NO;
    UIView *v = nil;
    if (ccController && [ccController respondsToSelector:@selector(viewForSystemGestureRecognizer:)]) {
        v = [ccController viewForSystemGestureRecognizer:gr];
    }
    if (!v) v = gr.view;
    CGFloat w = (v && v.bounds.size.width > 1.0f) ? v.bounds.size.width : [UIScreen mainScreen].bounds.size.width;
    if (w <= 1.0f) return NO;
    CGPoint loc = v ? [gr locationInView:v] : [gr locationInView:nil];
    return (loc.x >= 0.0f && loc.x < w * kBSHHomeZoneWidthRatio);
}

static void BSHPerformUnlockOrHome(void) {
    if (BSHIsScreenLocked()) {
        Class lsCls = objc_getClass("SBLockScreenManager");
        id ls = (lsCls && [lsCls respondsToSelector:@selector(sharedInstance)]) ? [lsCls sharedInstance] : nil;
        if (!ls) return;
        BOOL unlocked = NO;
        if ([ls respondsToSelector:@selector(unlockUIFromSource:withOptions:)]) {
            unlocked = [ls unlockUIFromSource:12 withOptions:nil];
        }
        BSHLog(@"LockScreen swipe-up unlock -> ok=%d", unlocked);
        if (!unlocked && [ls respondsToSelector:@selector(homeButtonShowPasscodeRecognizerRequestsPasscodeUIToBeShown:)]) {
            [ls homeButtonShowPasscodeRecognizerRequestsPasscodeUIToBeShown:nil];
        }
        return;
    }

    Class uiCls = objc_getClass("SBUIController");
    id ui = (uiCls && [uiCls respondsToSelector:@selector(sharedInstance)]) ? [uiCls sharedInstance] : nil;
    if (ui && [ui respondsToSelector:@selector(handleHomeButtonSinglePressUp)]) {
        BOOL handled = [ui handleHomeButtonSinglePressUp];
        BSHLog(@"In-app swipe-up Home -> handled=%d", handled);
    }
}

static BOOL (*orig_cc_allowShowSys)(id, SEL) = NULL;
static BOOL hook_cc_allowShowSys(id self, SEL _cmd) {
    if (gForceAllowLockGesture && (BSHIsScreenLocked() || BSHShouldActAsHome())) {
        return YES;
    }
    return orig_cc_allowShowSys ? orig_cc_allowShowSys(self, _cmd) : NO;
}

static BOOL (*orig_cc_allowShowTransitionSys)(id, SEL) = NULL;
static BOOL hook_cc_allowShowTransitionSys(id self, SEL _cmd) {
    if (gForceAllowLockGesture && (BSHIsScreenLocked() || BSHShouldActAsHome())) {
        return YES;
    }
    return orig_cc_allowShowTransitionSys ? orig_cc_allowShowTransitionSys(self, _cmd) : NO;
}

static BOOL (*orig_cc_shouldShowGrabber)(id, SEL) = NULL;
static BOOL hook_cc_shouldShowGrabber(id self, SEL _cmd) {
    UIGestureRecognizer *gr = (UIGestureRecognizer *)BSHGetIvarId(self, "_controlCenterGestureRecognizer");
    if (gr && BSHIsInHomeSwipeZone(self, gr)) {
        return NO;
    }
    return orig_cc_shouldShowGrabber ? orig_cc_shouldShowGrabber(self, _cmd) : NO;
}

static BOOL (*orig_cc_gestureShouldBegin)(id, SEL, UIGestureRecognizer *) = NULL;
static BOOL hook_cc_gestureShouldBegin(id self, SEL _cmd, UIGestureRecognizer *gr) {
    BOOL inZone = BSHIsInHomeSwipeZone(self, gr);
    BOOL locked = BSHIsScreenLocked();
    BOOL inApp = !locked && BSHShouldActAsHome();

    if (inZone && (locked || inApp)) {
        gForceAllowLockGesture = YES;
        BOOL orig = orig_cc_gestureShouldBegin ? orig_cc_gestureShouldBegin(self, _cmd, gr) : YES;
        gForceAllowLockGesture = NO;
        BOOL alreadyVisible = [self respondsToSelector:@selector(isVisible)] && [self isVisible];
        return alreadyVisible ? orig : YES;
    }
    return orig_cc_gestureShouldBegin ? orig_cc_gestureShouldBegin(self, _cmd, gr) : NO;
}

static void (*orig_cc_handleGesture)(id, SEL, UIPanGestureRecognizer *) = NULL;
static void hook_cc_handleGesture(id self, SEL _cmd, UIPanGestureRecognizer *gr) {
    if (!gr) {
        if (orig_cc_handleGesture) orig_cc_handleGesture(self, _cmd, gr);
        return;
    }

    UIGestureRecognizerState st = gr.state;
    if (st == UIGestureRecognizerStateBegan) {
        BOOL inZone = BSHIsInHomeSwipeZone(self, gr);
        BOOL locked = BSHIsScreenLocked();
        BOOL inApp = !locked && BSHShouldActAsHome();
        gTriggeredThisSwipe = NO;
        if (inZone && (locked || inApp)) {
            gActiveMode = BSHGestureModeUnlockOrHome;
            return;
        }
        gActiveMode = BSHGestureModePassThrough;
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
                BOOL verticalEnough = (fabsf((float)trans.y) >= fabsf((float)trans.x) * 0.75f);
                BOOL draggedUp = (trans.y <= -38.0f && verticalEnough);
                BOOL flickedUp = (st == UIGestureRecognizerStateEnded && trans.y <= -18.0f && vel.y < -250.0f && verticalEnough);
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
        return;
    }

    if (orig_cc_handleGesture) {
        orig_cc_handleGesture(self, _cmd, gr);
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
        MSHookMessageEx(cc, @selector(_allowShowTransitionSystemGesture), (IMP)hook_cc_allowShowSys, (IMP *)&orig_cc_allowShowSys);
        MSHookMessageEx(cc, @selector(allowShowTransitionSystemGesture), (IMP)hook_cc_allowShowTransitionSys, (IMP *)&orig_cc_allowShowTransitionSys);
        MSHookMessageEx(cc, @selector(_shouldShowGrabberOnFirstSwipe), (IMP)hook_cc_shouldShowGrabber, (IMP *)&orig_cc_shouldShowGrabber);
        MSHookMessageEx(cc, @selector(gestureRecognizerShouldBegin:), (IMP)hook_cc_gestureShouldBegin, (IMP *)&orig_cc_gestureShouldBegin);
        MSHookMessageEx(cc, @selector(_handleShowControlCenterGesture:), (IMP)hook_cc_handleGesture, (IMP *)&orig_cc_handleGesture);
        BSHLog(@"Initialized on SpringBoard (Home/Unlock zone=%.0f%% left+center, ControlCenter=%.0f%% right)",
               kBSHHomeZoneWidthRatio * 100.0f, (1.0f - kBSHHomeZoneWidthRatio) * 100.0f);
    }
}
