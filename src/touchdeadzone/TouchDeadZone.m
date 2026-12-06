#import <Foundation/Foundation.h>
#import <CoreFoundation/CoreFoundation.h>
#import <objc/runtime.h>
#include <dlfcn.h>
#include <stdarg.h>
#include <stdio.h>
#include <sys/stat.h>
#include "CydiaSubstrate.h"

typedef void *IOHIDEventRef;

// IOKit HID Digitizer constants verified against iOS 10.3.3 ARMv7 backboardd
enum {
    kTDZEventTypeDigitizer = 11,
    kTDZFieldDigitizerX = (11 << 16) | 0,         // 0xb0000 float [0..1]
    kTDZFieldDigitizerY = (11 << 16) | 1,         // 0xb0001 float [0..1]
    kTDZFieldDigitizerIndex = (11 << 16) | 5,     // 0xb0005 int
    kTDZFieldDigitizerIdentity = (11 << 16) | 6,  // 0xb0006 int
    kTDZFieldDigitizerEventMask = (11 << 16) | 7, // 0xb0007 int
    kTDZFieldDigitizerRange = (11 << 16) | 8,     // 0xb0008 int
    kTDZFieldDigitizerTouch = (11 << 16) | 9,     // 0xb0009 int
};

static const float kPortraitWidth  = 768.0f;
static const float kPortraitHeight = 1024.0f;

static const char *kConfigPlistPath = "/var/mobile/Library/Preferences/com.local.touchdeadzone.plist";
static const char *kKillSwitchPath  = "/var/mobile/touchdeadzone_disable";
static const char *kDebugLogPath    = "/tmp/tdz_debug.log";

#if defined(__LP64__)
typedef double TDZIOHIDFloat;
#else
typedef float TDZIOHIDFloat;
#endif

typedef uint32_t (*PFN_IOHIDEventGetType)(IOHIDEventRef event);
typedef CFArrayRef (*PFN_IOHIDEventGetChildren)(IOHIDEventRef event);
typedef void (*PFN_IOHIDEventRemoveEvent)(IOHIDEventRef parent, IOHIDEventRef child, uint32_t options);
typedef TDZIOHIDFloat (*PFN_IOHIDEventGetFloatValue)(IOHIDEventRef event, uint32_t field);
typedef int32_t (*PFN_IOHIDEventGetIntegerValue)(IOHIDEventRef event, uint32_t field);
typedef void (*PFN_IOHIDEventSetIntegerValue)(IOHIDEventRef event, uint32_t field, int32_t value);
typedef void (*PFN_IOHIDEventSetFloatValue)(IOHIDEventRef event, uint32_t field, TDZIOHIDFloat value);

static PFN_IOHIDEventGetType         pGetType = NULL;
static PFN_IOHIDEventGetChildren     pGetChildren = NULL;
static PFN_IOHIDEventRemoveEvent     pRemoveEvent = NULL;
static PFN_IOHIDEventGetFloatValue   pGetFloat = NULL;
static PFN_IOHIDEventGetIntegerValue pGetInt = NULL;
static PFN_IOHIDEventSetIntegerValue pSetInt = NULL;
static PFN_IOHIDEventSetFloatValue   pSetFloat = NULL;

typedef struct {
    float x1, y1, x2, y2;
} TDZRect;

#define MAX_TDZ_RECTS 16
#define MAX_SLOTS 32

static dispatch_semaphore_t g_sem = nil;
static bool g_enabled = false;
static bool g_debugLog = false;
static int  g_debugCount = 0;
static CFAbsoluteTime g_lastCheck = 0.0;
static time_t g_lastMtime = 0;
static bool g_hasLoadedOnce = false;

static float g_refWidth  = kPortraitWidth;
static float g_refHeight = kPortraitHeight;
static int g_numRects = 0;
static TDZRect g_rects[MAX_TDZ_RECTS];

static bool    g_active[MAX_SLOTS];
static bool    g_blocked[MAX_SLOTS];
static int32_t g_identity[MAX_SLOTS];

static void tdz_log_line(const char *fmt, ...) __attribute__((format(printf, 1, 2)));
static void tdz_log_line(const char *fmt, ...) {
    if (!g_debugLog || g_debugCount >= 400) return;
    g_debugCount++;
    FILE *f = fopen(kDebugLogPath, "a");
    if (!f) return;
    va_list ap;
    va_start(ap, fmt);
    vfprintf(f, fmt, ap);
    va_end(ap);
    fputc('\n', f);
    fclose(f);
}

static void tdz_reload_config_locked(void) {
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (g_hasLoadedOnce && (now - g_lastCheck) < 2.0) {
        return;
    }
    g_lastCheck = now;

    struct stat ks;
    if (stat(kKillSwitchPath, &ks) == 0) {
        g_enabled = false;
        g_debugLog = false;
        g_hasLoadedOnce = true;
        return;
    }

    struct stat st;
    if (stat(kConfigPlistPath, &st) != 0) {
        if (!g_hasLoadedOnce) {
            g_enabled = false;
            g_debugLog = false;
            g_numRects = 0;
            g_hasLoadedOnce = true;
        }
        return;
    }

    if (g_hasLoadedOnce && st.st_mtimespec.tv_sec == g_lastMtime) {
        return;
    }
    g_lastMtime = st.st_mtimespec.tv_sec;
    g_hasLoadedOnce = true;

    @autoreleasepool {
        NSDictionary *cfg = [NSDictionary dictionaryWithContentsOfFile:
                             [NSString stringWithUTF8String:kConfigPlistPath]];
        if (![cfg isKindOfClass:[NSDictionary class]]) {
            return;
        }
        NSNumber *en = cfg[@"Enabled"];
        g_enabled = (en == nil) ? true : [en boolValue];

        NSNumber *rw = cfg[@"ScreenWidth"];
        NSNumber *rh = cfg[@"ScreenHeight"];
        if (rw && [rw floatValue] > 100.0f) g_refWidth = [rw floatValue];
        if (rh && [rh floatValue] > 100.0f) g_refHeight = [rh floatValue];

        NSNumber *dbg = cfg[@"DebugLog"];
        bool nextDbg = (dbg != nil) ? [dbg boolValue] : false;
        if (nextDbg != g_debugLog) {
            g_debugCount = 0;
        }
        g_debugLog = nextDbg;

        NSArray *zones = cfg[@"Zones"];
        if ([zones isKindOfClass:[NSArray class]]) {
            int count = 0;
            for (id item in zones) {
                if (count >= MAX_TDZ_RECTS) break;
                if (![item isKindOfClass:[NSDictionary class]]) continue;
                NSNumber *nx1 = item[@"x1"];
                NSNumber *ny1 = item[@"y1"];
                NSNumber *nx2 = item[@"x2"];
                NSNumber *ny2 = item[@"y2"];
                if (!nx1 || !ny1 || !nx2 || !ny2) continue;
                float x1 = [nx1 floatValue], y1 = [ny1 floatValue];
                float x2 = [nx2 floatValue], y2 = [ny2 floatValue];
                if (x2 > x1 && y2 > y1) {
                    g_rects[count++] = (TDZRect){ x1, y1, x2, y2 };
                }
            }
            g_numRects = count;
        }
    }
}

static inline bool tdz_point_in_deadzone(float px, float py) {
    for (int i = 0; i < g_numRects; i++) {
        const TDZRect *r = &g_rects[i];
        if (px >= r->x1 && px <= r->x2 && py >= r->y1 && py <= r->y2) {
            return true;
        }
    }
    return false;
}

static id (*orig_infoForDigitizer_event)(id self, SEL _cmd, id digitizer, IOHIDEventRef event) = NULL;

static id hook_infoForDigitizer_event(id self, SEL _cmd, id digitizer, IOHIDEventRef event) {
    if (!event || !pGetType || pGetType(event) != kTDZEventTypeDigitizer) {
        return orig_infoForDigitizer_event(self, _cmd, digitizer, event);
    }

    if (g_sem) dispatch_semaphore_wait(g_sem, DISPATCH_TIME_FOREVER);
    tdz_reload_config_locked();

    if (g_enabled && g_numRects > 0) {
        CFArrayRef kids = pGetChildren(event);
        CFArrayRef kidsCopy = kids ? CFArrayCreateCopy(kCFAllocatorDefault, kids) : NULL;
        CFIndex n = kidsCopy ? CFArrayGetCount(kidsCopy) : 0;

        IOHIDEventRef toRemove[MAX_SLOTS];
        int remN = 0;
        int kept = 0;
        int blocked = 0;
        uint32_t seenMask = 0;
        TDZIOHIDFloat keptX = -1.0, keptY = -1.0;

        for (CFIndex i = 0; i < n; i++) {
            IOHIDEventRef ch = (IOHIDEventRef)CFArrayGetValueAtIndex(kidsCopy, i);
            if (!ch || pGetType(ch) != kTDZEventTypeDigitizer) {
                continue;
            }

            int32_t idx   = pGetInt(ch, kTDZFieldDigitizerIndex);
            int32_t ident = pGetInt(ch, kTDZFieldDigitizerIdentity);
            int32_t mask  = pGetInt(ch, kTDZFieldDigitizerEventMask);
            int32_t range = pGetInt(ch, kTDZFieldDigitizerRange);
            int32_t touch = pGetInt(ch, kTDZFieldDigitizerTouch);
            TDZIOHIDFloat nx = pGetFloat(ch, kTDZFieldDigitizerX);
            TDZIOHIDFloat ny = pGetFloat(ch, kTDZFieldDigitizerY);
            float   px    = (float)nx * g_refWidth;
            float   py    = (float)ny * g_refHeight;

            uint32_t s = (idx >= 0 && idx < MAX_SLOTS) ? (uint32_t)idx : (MAX_SLOTS - 1);
            seenMask |= (1u << s);

            bool downOrHover = (touch != 0 || range != 0);
            if (!g_active[s] || g_identity[s] != ident) {
                g_blocked[s]  = tdz_point_in_deadzone(px, py);
                g_identity[s] = ident;
            }
            bool blockThis = g_blocked[s];

            if (g_debugLog) {
                tdz_log_line("kid slot=%ld id=%ld mask=0x%x r=%ld t=%ld pt=(%.1f,%.1f) %s",
                             (long)idx, (long)ident, (unsigned)mask, (long)range, (long)touch,
                             px, py, blockThis ? "BLOCKED" : "PASS");
            }

            if (!downOrHover || (mask & 0x80)) {
                g_active[s]  = false;
                g_blocked[s] = false;
            } else {
                g_active[s]  = true;
            }

            if (blockThis) {
                if (remN < MAX_SLOTS) {
                    toRemove[remN++] = ch;
                }
                blocked++;
            } else {
                if (kept == 0) {
                    keptX = nx;
                    keptY = ny;
                }
                kept++;
            }
        }

        // Reset any slots missing from this frame
        for (int s = 0; s < MAX_SLOTS; s++) {
            if (!(seenMask & (1u << s))) {
                g_active[s]  = false;
                g_blocked[s] = false;
            }
        }

        if (n == 0) {
            int32_t ptouch = pGetInt(event, kTDZFieldDigitizerTouch);
            int32_t prange = pGetInt(event, kTDZFieldDigitizerRange);
            if (ptouch != 0 || prange != 0) {
                float px = (float)pGetFloat(event, kTDZFieldDigitizerX) * g_refWidth;
                float py = (float)pGetFloat(event, kTDZFieldDigitizerY) * g_refHeight;
                bool blockParent = tdz_point_in_deadzone(px, py);
                if (g_debugLog) {
                    tdz_log_line("parentOnly r=%ld t=%ld pt=(%.1f,%.1f) %s",
                                 (long)prange, (long)ptouch, px, py,
                                 blockParent ? "BLOCKED" : "PASS");
                }
                if (blockParent) {
                    pSetInt(event, kTDZFieldDigitizerEventMask, 0);
                    pSetInt(event, kTDZFieldDigitizerRange, 0);
                    pSetInt(event, kTDZFieldDigitizerTouch, 0);
                }
            }
        } else {
            for (int r = 0; r < remN; r++) {
                pRemoveEvent(event, toRemove[r], 0);
            }
            if (blocked > 0 && kept == 0) {
                pSetInt(event, kTDZFieldDigitizerEventMask, 0);
                pSetInt(event, kTDZFieldDigitizerRange, 0);
                pSetInt(event, kTDZFieldDigitizerTouch, 0);
            } else if (blocked > 0 && kept > 0 && pSetFloat && keptX >= 0.0f) {
                pSetFloat(event, kTDZFieldDigitizerX, keptX);
                pSetFloat(event, kTDZFieldDigitizerY, keptY);
            }
        }

        if (kidsCopy) {
            CFRelease(kidsCopy);
        }
    }

    if (g_sem) dispatch_semaphore_signal(g_sem);
    return orig_infoForDigitizer_event(self, _cmd, digitizer, event);
}

__attribute__((constructor))
static void tdz_init(void) {
    void *iokit = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOLOAD | RTLD_LAZY);
    if (!iokit) {
        iokit = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY);
    }
    if (!iokit) return;

    pGetType     = (PFN_IOHIDEventGetType)dlsym(iokit, "IOHIDEventGetType");
    pGetChildren = (PFN_IOHIDEventGetChildren)dlsym(iokit, "IOHIDEventGetChildren");
    pRemoveEvent = (PFN_IOHIDEventRemoveEvent)dlsym(iokit, "IOHIDEventRemoveEvent");
    pGetFloat    = (PFN_IOHIDEventGetFloatValue)dlsym(iokit, "IOHIDEventGetFloatValue");
    pGetInt      = (PFN_IOHIDEventGetIntegerValue)dlsym(iokit, "IOHIDEventGetIntegerValue");
    pSetInt      = (PFN_IOHIDEventSetIntegerValue)dlsym(iokit, "IOHIDEventSetIntegerValue");
    pSetFloat    = (PFN_IOHIDEventSetFloatValue)dlsym(iokit, "IOHIDEventSetFloatValue");

    if (!pGetType || !pGetChildren || !pRemoveEvent || !pGetFloat || !pGetInt || !pSetInt) {
        return;
    }

    g_sem = dispatch_semaphore_create(1);

    Class cls = objc_getClass("BKDigitizerSwizzler");
    SEL sel = sel_registerName("infoForDigitizer:event:");
    Method m = (cls && sel) ? class_getInstanceMethod(cls, sel) : NULL;
    if (m) {
        MSHookMessageEx(cls, sel, (IMP)hook_infoForDigitizer_event, (IMP *)&orig_infoForDigitizer_event);
    }

    if (g_sem) dispatch_semaphore_wait(g_sem, DISPATCH_TIME_FOREVER);
    tdz_reload_config_locked();
    if (g_debugLog) {
        tdz_log_line("TDZ init cls=%p m=%p orig=%p rects=%d enabled=%d",
                     cls, m, orig_infoForDigitizer_event, g_numRects, g_enabled ? 1 : 0);
    }
    if (g_sem) dispatch_semaphore_signal(g_sem);
}
