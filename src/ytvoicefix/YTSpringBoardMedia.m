#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <CoreGraphics/CoreGraphics.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <objc/message.h>
#include <dlfcn.h>
#include <sys/stat.h>
#include "CydiaSubstrate.h"

@interface NSObject (YTSBMediaCompat)
+ (instancetype)sharedInstance;
+ (instancetype)sharedInstanceIfExists;
- (id)_nowPlayingInfo;
- (BOOL)isPlaying;
- (BOOL)isPaused;
- (id)nowPlayingApplication;
- (NSString *)bundleIdentifier;
- (NSString *)displayIdentifier;
- (NSString *)displayName;
- (BOOL)changeTrack:(int)delta;
- (BOOL)togglePlayPause;
- (BOOL)play;
- (BOOL)pause;
- (float)volume;
- (void)setVolume:(float)vol;
- (void)increaseVolume;
- (void)decreaseVolume;
- (BOOL)_sendMediaCommand:(uint32_t)cmd options:(NSDictionary *)opts;
- (void)dismissAnimated:(BOOL)animated;
- (BOOL)isUILocked;
- (BOOL)_isPasscodeVisible;
- (id)dashBoardViewController;
- (BOOL)isPasscodeLockVisible;
- (void)_resetIdleTimerIfTopMost;
- (id)_userAuthController;
- (BOOL)hasPasscodeSet;
- (BOOL)isAuthenticated;
- (void)setPasscodeVisible:(BOOL)visible animated:(BOOL)animated;
- (BOOL)unlockUIFromSource:(int)source withOptions:(NSDictionary *)options;
- (BOOL)launchApplicationWithIdentifier:(NSString *)identifier suspended:(BOOL)suspended;
- (void)_layoutMediaControls;
- (void)updateForPresentation:(id)presentation;
+ (CGRect)suggestedFrameForMediaControlsForPageBounds:(CGRect)bounds;
@end

static void YTSBLog(NSString *fmt, ...) {
    va_list args;
    va_start(args, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:args];
    va_end(args);
    NSLog(@"[YTSpringBoardMedia] %@", msg);
    NSString *logPath = @"/tmp/yt_sb_media.log";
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

typedef void (*PFN_MRRegisterNP)(dispatch_queue_t queue);
typedef void (*PFN_MRGetNPInfo)(dispatch_queue_t queue, void (^completion)(CFDictionaryRef info));
typedef BOOL (*PFN_MRSendCmd)(uint32_t command, CFDictionaryRef options);
typedef CFStringRef (*PFN_MRCopyCmdDesc)(uint32_t command);

static PFN_MRRegisterNP   pMRRegister = NULL;
static PFN_MRGetNPInfo    pMRGetInfo = NULL;
static PFN_MRSendCmd      pMRSendCmd = NULL;
static PFN_MRCopyCmdDesc  pMRCopyCmdDesc = NULL;

static NSString *kMRKeyTitle = nil;
static NSString *kMRKeyArtist = nil;
static NSString *kMRKeyDuration = nil;
static NSString *kMRKeyElapsed = nil;
static NSString *kMRKeyRate = nil;
static NSString *kMRKeyTimestamp = nil;
static NSString *kMRKeyArtworkData = nil;
static NSString *kMROptPlaybackPos = nil;
static NSString *kMROptSkipInterval = nil;

static uint32_t gMRCmdTogglePlayPause = 2;
static uint32_t gMRCmdNextTrack = 4;
static uint32_t gMRCmdPrevTrack = 5;
static uint32_t gMRCmdSkipForward = 17;
static uint32_t gMRCmdSkipBackward = 18;
static uint32_t gMRCmdSeekToPos = 24;

static void YTSBResolveMediaRemote(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        void *h = dlopen("/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote", RTLD_NOLOAD | RTLD_LAZY);
        if (!h) h = dlopen("/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote", RTLD_LAZY);
        if (!h) h = RTLD_DEFAULT;

        pMRRegister    = (PFN_MRRegisterNP)dlsym(h, "MRMediaRemoteRegisterForNowPlayingNotifications");
        pMRGetInfo     = (PFN_MRGetNPInfo)dlsym(h, "MRMediaRemoteGetNowPlayingInfo");
        pMRSendCmd     = (PFN_MRSendCmd)dlsym(h, "MRMediaRemoteSendCommand");
        pMRCopyCmdDesc = (PFN_MRCopyCmdDesc)dlsym(h, "MRMediaRemoteCopyCommandDescription");

        NSString * __strong *p = NULL;
        p = (NSString * __strong *)dlsym(h, "kMRMediaRemoteNowPlayingInfoTitle");
        kMRKeyTitle = (p && *p) ? *p : @"kMRMediaRemoteNowPlayingInfoTitle";
        p = (NSString * __strong *)dlsym(h, "kMRMediaRemoteNowPlayingInfoArtist");
        kMRKeyArtist = (p && *p) ? *p : @"kMRMediaRemoteNowPlayingInfoArtist";
        p = (NSString * __strong *)dlsym(h, "kMRMediaRemoteNowPlayingInfoDuration");
        kMRKeyDuration = (p && *p) ? *p : @"kMRMediaRemoteNowPlayingInfoDuration";
        p = (NSString * __strong *)dlsym(h, "kMRMediaRemoteNowPlayingInfoElapsedTime");
        kMRKeyElapsed = (p && *p) ? *p : @"kMRMediaRemoteNowPlayingInfoElapsedTime";
        p = (NSString * __strong *)dlsym(h, "kMRMediaRemoteNowPlayingInfoPlaybackRate");
        kMRKeyRate = (p && *p) ? *p : @"kMRMediaRemoteNowPlayingInfoPlaybackRate";
        p = (NSString * __strong *)dlsym(h, "kMRMediaRemoteNowPlayingInfoTimestamp");
        kMRKeyTimestamp = (p && *p) ? *p : @"kMRMediaRemoteNowPlayingInfoTimestamp";
        p = (NSString * __strong *)dlsym(h, "kMRMediaRemoteNowPlayingInfoArtworkData");
        kMRKeyArtworkData = (p && *p) ? *p : @"kMRMediaRemoteNowPlayingInfoArtworkData";

        p = (NSString * __strong *)dlsym(h, "kMRMediaRemoteOptionPlaybackPosition");
        kMROptPlaybackPos = (p && *p) ? *p : @"kMRMediaRemoteOptionPlaybackPosition";
        p = (NSString * __strong *)dlsym(h, "kMRMediaRemoteOptionSkipInterval");
        kMROptSkipInterval = (p && *p) ? *p : @"kMRMediaRemoteOptionSkipInterval";

        if (pMRCopyCmdDesc) {
            NSMutableString *cmdDump = [NSMutableString string];
            for (uint32_t c = 0; c <= 32; c++) {
                CFStringRef cfDesc = pMRCopyCmdDesc(c);
                if (cfDesc) {
                    NSString *desc = (__bridge_transfer NSString *)cfDesc;
                    [cmdDump appendFormat:@"%u=%@ ", c, desc];
                    if ([desc isEqualToString:@"TogglePlayPause"]) gMRCmdTogglePlayPause = c;
                    else if ([desc isEqualToString:@"NextTrack"]) gMRCmdNextTrack = c;
                    else if ([desc isEqualToString:@"PreviousTrack"]) gMRCmdPrevTrack = c;
                    else if ([desc isEqualToString:@"SkipForward"]) gMRCmdSkipForward = c;
                    else if ([desc isEqualToString:@"SkipBackward"]) gMRCmdSkipBackward = c;
                    else if ([desc isEqualToString:@"SeekToPlaybackPosition"]) gMRCmdSeekToPos = c;
                }
            }
            YTSBLog(@"Resolved MR cmds: toggle=%u next=%u prev=%u skipF=%u skipB=%u seek=%u (%@)",
                    gMRCmdTogglePlayPause, gMRCmdNextTrack, gMRCmdPrevTrack,
                    gMRCmdSkipForward, gMRCmdSkipBackward, gMRCmdSeekToPos, cmdDump);
        }

        if (pMRRegister) {
            pMRRegister(dispatch_get_main_queue());
        }
    });
}

// Keep Lock Screen & Notification Center card buttons strictly outside TouchDeadZone hardware rects
typedef struct {
    CGFloat x1, y1, x2, y2;
} YTSBDeadRect;

static BOOL YTSBDeadZonesIntersectsFixedRect(CGRect fixedRect) {
    static time_t lastMtime = 0;
    static CFAbsoluteTime lastStatTs = 0.0;
    static BOOL enabled = NO;
    static YTSBDeadRect rects[16];
    static int numRects = 0;

    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (now - lastStatTs > 2.0) {
        lastStatTs = now;
        const char *path = "/var/mobile/Library/Preferences/com.local.touchdeadzone.plist";
        struct stat ks;
        if (stat("/var/mobile/touchdeadzone_disable", &ks) == 0) {
            enabled = NO;
            numRects = 0;
        } else {
            struct stat st;
            if (stat(path, &st) == 0 && st.st_mtimespec.tv_sec != lastMtime) {
                lastMtime = st.st_mtimespec.tv_sec;
                NSDictionary *cfg = [NSDictionary dictionaryWithContentsOfFile:@"/var/mobile/Library/Preferences/com.local.touchdeadzone.plist"];
                if ([cfg isKindOfClass:[NSDictionary class]]) {
                    NSNumber *en = cfg[@"Enabled"];
                    enabled = (en == nil) ? YES : [en boolValue];
                    NSArray *zones = cfg[@"Zones"];
                    int cnt = 0;
                    if ([zones isKindOfClass:[NSArray class]]) {
                        for (id z in zones) {
                            if (cnt >= 16) break;
                            if (![z isKindOfClass:[NSDictionary class]]) continue;
                            CGFloat x1 = [z[@"x1"] doubleValue], y1 = [z[@"y1"] doubleValue];
                            CGFloat x2 = [z[@"x2"] doubleValue], y2 = [z[@"y2"] doubleValue];
                            if (x2 > x1 && y2 > y1) {
                                rects[cnt++] = (YTSBDeadRect){ x1, y1, x2, y2 };
                            }
                        }
                    }
                    numRects = cnt;
                }
            } else if (stat(path, &st) != 0) {
                enabled = NO;
                numRects = 0;
            }
        }
    }

    if (!enabled || numRects == 0) return NO;
    for (int i = 0; i < numRects; i++) {
        CGRect dz = CGRectMake(rects[i].x1, rects[i].y1,
                               rects[i].x2 - rects[i].x1,
                               rects[i].y2 - rects[i].y1);
        if (CGRectIntersectsRect(fixedRect, dz)) {
            return YES;
        }
    }
    return NO;
}

static CGRect YTSBSafeCardFrameForHost(UIView *hostView, BOOL forLockScreen, CGRect *outFixedRect) {
    (void)forLockScreen;
    CGRect b = hostView ? hostView.bounds : CGRectMake(0, 0, 768.0f, 1024.0f);
    CGFloat W = b.size.width > 100.0f ? b.size.width : 768.0f;
    CGFloat H = b.size.height > 100.0f ? b.size.height : 1024.0f;
    CGFloat cardW = MIN(314.0f, MAX(230.0f, W - 28.0f));
    CGFloat cardH = 148.0f;

    CGFloat topY = 24.0f;
    CGFloat midY = MAX(24.0f, (H - cardH) * 0.5f);
    CGFloat botY = MAX(24.0f, H - cardH - 44.0f);

    CGRect cands[8] = {
        CGRectMake(W - cardW - 14.0f, topY, cardW, cardH),
        CGRectMake(W - cardW - 14.0f, botY, cardW, cardH),
        CGRectMake(W - cardW - 14.0f, midY, cardW, cardH),
        CGRectMake(W - cardW - 14.0f, MAX(24.0f, topY + 170.0f), cardW, cardH),
        CGRectMake(14.0f, topY, cardW, cardH),
        CGRectMake(14.0f, botY, cardW, cardH),
        CGRectMake((W - cardW) * 0.5f, botY, cardW, cardH),
        CGRectMake((W - cardW) * 0.5f, MIN(botY, 376.0f), cardW, cardH),
    };

    UIScreen *scr = [UIScreen mainScreen];
    id fixedSpace = (scr && [scr respondsToSelector:@selector(fixedCoordinateSpace)]) ? scr.fixedCoordinateSpace : nil;
    if (!fixedSpace || !hostView || ![hostView respondsToSelector:@selector(convertRect:toCoordinateSpace:)]) {
        if (outFixedRect) *outFixedRect = cands[0];
        return cands[0];
    }

    for (int i = 0; i < 8; i++) {
        CGRect fixedR = [hostView convertRect:CGRectInset(cands[i], -6.0f, -6.0f) toCoordinateSpace:fixedSpace];
        if (!YTSBDeadZonesIntersectsFixedRect(fixedR)) {
            if (outFixedRect) *outFixedRect = fixedR;
            return cands[i];
        }
    }
    CGRect fixedFallback = [hostView convertRect:CGRectInset(cands[0], -6.0f, -6.0f) toCoordinateSpace:fixedSpace];
    if (outFixedRect) *outFixedRect = fixedFallback;
    return cands[0];
}

static void YTSBResetLockScreenIdleTimer(void) {
    Class lsCls = objc_getClass("SBLockScreenManager");
    id ls = (lsCls && [lsCls respondsToSelector:@selector(sharedInstanceIfExists)]) ? [lsCls sharedInstanceIfExists] : nil;
    if (ls && [ls respondsToSelector:@selector(dashBoardViewController)]) {
        id db = [ls dashBoardViewController];
        if (db && [db respondsToSelector:@selector(_resetIdleTimerIfTopMost)]) {
            [db _resetIdleTimerIfTopMost];
        }
    }
}

static UIImage *YTSBDrawTransportIcon(int kind, CGSize sz) {
    // kind: 0=prev, 1=play, 2=pause, 3=next, 4=yt-badge
    UIGraphicsBeginImageContextWithOptions(sz, NO, 0.0f);
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    if (!ctx) {
        UIGraphicsEndImageContext();
        return nil;
    }
    [[UIColor whiteColor] setFill];
    CGFloat w = sz.width, h = sz.height;
    if (kind == 0) {
        CGContextFillRect(ctx, CGRectMake(w * 0.20f, h * 0.24f, 2.5f, h * 0.52f));
        CGContextBeginPath(ctx);
        CGContextMoveToPoint(ctx, w * 0.30f, h * 0.50f);
        CGContextAddLineToPoint(ctx, w * 0.76f, h * 0.22f);
        CGContextAddLineToPoint(ctx, w * 0.76f, h * 0.78f);
        CGContextClosePath(ctx);
        CGContextFillPath(ctx);
    } else if (kind == 1) {
        CGContextBeginPath(ctx);
        CGContextMoveToPoint(ctx, w * 0.28f, h * 0.20f);
        CGContextAddLineToPoint(ctx, w * 0.80f, h * 0.50f);
        CGContextAddLineToPoint(ctx, w * 0.28f, h * 0.80f);
        CGContextClosePath(ctx);
        CGContextFillPath(ctx);
    } else if (kind == 2) {
        CGContextFillRect(ctx, CGRectMake(w * 0.26f, h * 0.22f, w * 0.16f, h * 0.56f));
        CGContextFillRect(ctx, CGRectMake(w * 0.58f, h * 0.22f, w * 0.16f, h * 0.56f));
    } else if (kind == 3) {
        CGContextBeginPath(ctx);
        CGContextMoveToPoint(ctx, w * 0.24f, h * 0.22f);
        CGContextAddLineToPoint(ctx, w * 0.70f, h * 0.50f);
        CGContextAddLineToPoint(ctx, w * 0.24f, h * 0.78f);
        CGContextClosePath(ctx);
        CGContextFillPath(ctx);
        CGContextFillRect(ctx, CGRectMake(w * 0.75f, h * 0.24f, 2.5f, h * 0.52f));
    } else {
        [[UIColor colorWithRed:0.90f green:0.12f blue:0.20f alpha:1.0f] setFill];
        UIBezierPath *bg = [UIBezierPath bezierPathWithRoundedRect:CGRectMake(0, 0, w, h) cornerRadius:8.0f];
        [bg fill];
        [[UIColor whiteColor] setFill];
        CGContextBeginPath(ctx);
        CGContextMoveToPoint(ctx, w * 0.36f, h * 0.28f);
        CGContextAddLineToPoint(ctx, w * 0.70f, h * 0.50f);
        CGContextAddLineToPoint(ctx, w * 0.36f, h * 0.72f);
        CGContextClosePath(ctx);
        CGContextFillPath(ctx);
    }
    UIImage *img = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return img;
}

static NSString *YTSBFormatSeconds(double sec) {
    if (!isfinite(sec) || sec < 0.0) sec = 0.0;
    long total = (long)(sec + 0.5);
    long h = total / 3600;
    long m = (total % 3600) / 60;
    long s = total % 60;
    if (h > 0) {
        return [NSString stringWithFormat:@"%ld:%02ld:%02ld", h, m, s];
    }
    return [NSString stringWithFormat:@"%ld:%02ld", m, s];
}

// Keep UISlider drags from being stolen by DashBoard horizontal pager
@interface YTSBCooperativeSlider : UISlider
@end

@implementation YTSBCooperativeSlider
- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)gestureRecognizer {
    if (gestureRecognizer.view == self) return YES;
    return NO;
}
@end

@interface YTSBMediaCardView : UIView
@property (nonatomic, strong) UIVisualEffectView *blurView;
@property (nonatomic, strong) UIImageView *artView;
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UILabel *subLabel;
@property (nonatomic, strong) UIButton *skipBackBtn;
@property (nonatomic, strong) YTSBCooperativeSlider *seekSlider;
@property (nonatomic, strong) UIButton *skipFwdBtn;
@property (nonatomic, strong) UIButton *prevBtn;
@property (nonatomic, strong) UIButton *playBtn;
@property (nonatomic, strong) UIButton *nextBtn;
@property (nonatomic, strong) UIButton *openBtn;
@property (nonatomic, strong) UIButton *volDownBtn;
@property (nonatomic, strong) YTSBCooperativeSlider *volSlider;
@property (nonatomic, strong) UIButton *volUpBtn;
@property (nonatomic, strong) UILabel *volLabel;
@property (nonatomic, strong) UIImage *badgeImg;
@property (nonatomic, copy) NSString *activeBundleID;
@property (nonatomic, assign) double lastElapsed;
@property (nonatomic, assign) double lastDuration;
@property (nonatomic, assign) BOOL isScrubbing;
@property (nonatomic, assign) CFAbsoluteTime scrubHoldUntil;
@property (nonatomic, assign) BOOL isVolSliding;
@property (nonatomic, assign) CFAbsoluteTime volHoldUntil;
@property (nonatomic, assign) BOOL hasMediaState;
- (void)refreshState;
- (void)syncVolumeUI;
@end

@implementation YTSBMediaCardView

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = [UIColor colorWithWhite:0.08f alpha:0.74f];
        self.layer.cornerRadius = 14.0f;
        self.layer.borderWidth = 1.0f;
        self.layer.borderColor = [UIColor colorWithWhite:1.0f alpha:0.24f].CGColor;
        self.clipsToBounds = YES;

        UIBlurEffect *blur = [UIBlurEffect effectWithStyle:UIBlurEffectStyleDark];
        _blurView = [[UIVisualEffectView alloc] initWithEffect:blur];
        _blurView.frame = self.bounds;
        _blurView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [self addSubview:_blurView];

        _badgeImg = YTSBDrawTransportIcon(4, CGSizeMake(40.0f, 40.0f));

        _artView = [[UIImageView alloc] initWithFrame:CGRectMake(10.0f, 8.0f, 40.0f, 40.0f)];
        _artView.contentMode = UIViewContentModeScaleAspectFill;
        _artView.layer.cornerRadius = 8.0f;
        _artView.clipsToBounds = YES;
        _artView.image = _badgeImg;
        _artView.userInteractionEnabled = YES;
        UITapGestureRecognizer *artTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(onOpenYouTubeTap)];
        [_artView addGestureRecognizer:artTap];
        [self addSubview:_artView];

        _titleLabel = [[UILabel alloc] initWithFrame:CGRectZero];
        _titleLabel.font = [UIFont boldSystemFontOfSize:13.0f];
        _titleLabel.textColor = [UIColor whiteColor];
        _titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
        _titleLabel.text = @"YouTube Audio";
        [self addSubview:_titleLabel];

        _subLabel = [[UILabel alloc] initWithFrame:CGRectZero];
        _subLabel.font = [UIFont systemFontOfSize:11.0f];
        _subLabel.textColor = [UIColor colorWithWhite:1.0f alpha:0.78f];
        _subLabel.lineBreakMode = NSLineBreakByTruncatingTail;
        _subLabel.text = @"Chưa phát • Chạm Mở YT";
        [self addSubview:_subLabel];

        _skipBackBtn = [self makeTextPillButton:@"-10s" bgAlpha:0.12f action:@selector(onSkipBackTap)];
        _skipFwdBtn  = [self makeTextPillButton:@"+10s" bgAlpha:0.12f action:@selector(onSkipFwdTap)];

        _seekSlider = [[YTSBCooperativeSlider alloc] initWithFrame:CGRectZero];
        _seekSlider.minimumValue = 0.0f;
        _seekSlider.maximumValue = 1.0f;
        _seekSlider.value = 0.0f;
        _seekSlider.continuous = YES;
        _seekSlider.exclusiveTouch = YES;
        _seekSlider.minimumTrackTintColor = [UIColor colorWithRed:1.0f green:0.22f blue:0.28f alpha:1.0f];
        _seekSlider.maximumTrackTintColor = [UIColor colorWithWhite:1.0f alpha:0.25f];
        [_seekSlider addTarget:self action:@selector(onSeekBegin) forControlEvents:UIControlEventTouchDown];
        [_seekSlider addTarget:self action:@selector(onSeekChanged) forControlEvents:UIControlEventValueChanged];
        [_seekSlider addTarget:self action:@selector(onSeekCommit) forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];
        [self addSubview:_skipBackBtn];
        [self addSubview:_seekSlider];
        [self addSubview:_skipFwdBtn];

        _prevBtn = [self makeTransportButtonWithIcon:0 action:@selector(onPrevTap)];
        _playBtn = [self makeTransportButtonWithIcon:1 action:@selector(onPlayTap)];
        _nextBtn = [self makeTransportButtonWithIcon:3 action:@selector(onNextTap)];

        _openBtn = [UIButton buttonWithType:UIButtonTypeCustom];
        _openBtn.backgroundColor = [UIColor colorWithRed:0.90f green:0.12f blue:0.20f alpha:0.92f];
        _openBtn.layer.cornerRadius = 9.0f;
        _openBtn.titleLabel.font = [UIFont boldSystemFontOfSize:11.0f];
        [_openBtn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
        [_openBtn setTitle:@"Mở YT" forState:UIControlStateNormal];
        [_openBtn addTarget:self action:@selector(onOpenYouTubeTap) forControlEvents:UIControlEventTouchUpInside];

        [self addSubview:_prevBtn];
        [self addSubview:_playBtn];
        [self addSubview:_nextBtn];
        [self addSubview:_openBtn];

        _volDownBtn = [self makeTextPillButton:@"-" bgAlpha:0.14f action:@selector(onVolDownTap)];
        _volUpBtn   = [self makeTextPillButton:@"+" bgAlpha:0.14f action:@selector(onVolUpTap)];

        _volSlider = [[YTSBCooperativeSlider alloc] initWithFrame:CGRectZero];
        _volSlider.minimumValue = 0.0f;
        _volSlider.maximumValue = 1.0f;
        _volSlider.value = 0.5f;
        _volSlider.continuous = YES;
        _volSlider.exclusiveTouch = YES;
        _volSlider.minimumTrackTintColor = [UIColor whiteColor];
        _volSlider.maximumTrackTintColor = [UIColor colorWithWhite:1.0f alpha:0.22f];
        [_volSlider addTarget:self action:@selector(onVolBegin) forControlEvents:UIControlEventTouchDown];
        [_volSlider addTarget:self action:@selector(onVolChanged) forControlEvents:UIControlEventValueChanged];
        [_volSlider addTarget:self action:@selector(onVolEnd) forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];

        _volLabel = [[UILabel alloc] initWithFrame:CGRectZero];
        _volLabel.font = [UIFont monospacedDigitSystemFontOfSize:10.5f weight:UIFontWeightSemibold];
        _volLabel.textColor = [UIColor colorWithWhite:1.0f alpha:0.85f];
        _volLabel.textAlignment = NSTextAlignmentRight;
        _volLabel.text = @"50%";

        [self addSubview:_volDownBtn];
        [self addSubview:_volSlider];
        [self addSubview:_volUpBtn];
        [self addSubview:_volLabel];
    }
    return self;
}

- (UIButton *)makeTextPillButton:(NSString *)title bgAlpha:(CGFloat)bgAlpha action:(SEL)sel {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
    b.backgroundColor = [UIColor colorWithWhite:1.0f alpha:bgAlpha];
    b.layer.cornerRadius = 7.0f;
    b.titleLabel.font = [UIFont boldSystemFontOfSize:11.0f];
    [b setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    [b setTitle:title forState:UIControlStateNormal];
    [b addTarget:self action:sel forControlEvents:UIControlEventTouchUpInside];
    return b;
}

- (UIButton *)makeTransportButtonWithIcon:(int)iconKind action:(SEL)sel {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
    b.backgroundColor = [UIColor colorWithWhite:1.0f alpha:0.14f];
    b.layer.cornerRadius = 9.0f;
    UIImage *img = YTSBDrawTransportIcon(iconKind, CGSizeMake(22.0f, 22.0f));
    [b setImage:img forState:UIControlStateNormal];
    [b addTarget:self action:sel forControlEvents:UIControlEventTouchUpInside];
    return b;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat w = self.bounds.size.width;
    _artView.frame = CGRectMake(10.0f, 8.0f, 40.0f, 40.0f);
    CGFloat textX = 58.0f;
    CGFloat textW = MAX(80.0f, w - textX - 10.0f);
    _titleLabel.frame = CGRectMake(textX, 8.0f, textW, 17.0f);
    _subLabel.frame   = CGRectMake(textX, 26.0f, textW, 15.0f);

    // Row 2: -10s | Seek Slider | +10s
    CGFloat skipW = 36.0f;
    _skipBackBtn.frame = CGRectMake(10.0f, 52.0f, skipW, 24.0f);
    _skipFwdBtn.frame  = CGRectMake(w - 10.0f - skipW, 52.0f, skipW, 24.0f);
    _seekSlider.frame  = CGRectMake(10.0f + skipW + 6.0f, 50.0f, MAX(40.0f, w - 20.0f - skipW * 2.0f - 12.0f), 28.0f);

    // Row 3: Prev | Play/Pause | Next | Open YT
    CGFloat btnY = 81.0f;
    CGFloat btnH = 30.0f;
    CGFloat gap = 6.0f;
    CGFloat openW = 64.0f;
    CGFloat transW = floorf((float)((w - 20.0f - openW - gap * 3.0f) / 3.0f));
    _prevBtn.frame = CGRectMake(10.0f, btnY, transW, btnH);
    _playBtn.frame = CGRectMake(10.0f + (transW + gap), btnY, transW, btnH);
    _nextBtn.frame = CGRectMake(10.0f + (transW + gap) * 2.0f, btnY, transW, btnH);
    _openBtn.frame = CGRectMake(w - 10.0f - openW, btnY, openW, btnH);

    // Row 4: Vol - | Volume Slider | Vol + | %
    CGFloat volY = 117.0f;
    CGFloat vbW = 28.0f;
    CGFloat pctW = 34.0f;
    _volDownBtn.frame = CGRectMake(10.0f, volY, vbW, 23.0f);
    _volLabel.frame   = CGRectMake(w - 10.0f - pctW, volY, pctW, 23.0f);
    _volUpBtn.frame   = CGRectMake(w - 10.0f - pctW - 4.0f - vbW, volY, vbW, 23.0f);
    CGFloat vsX = 10.0f + vbW + 6.0f;
    _volSlider.frame  = CGRectMake(vsX, volY - 2.0f, MAX(40.0f, CGRectGetMinX(_volUpBtn.frame) - 6.0f - vsX), 27.0f);
}

- (void)syncVolumeUI {
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (self.isVolSliding || now < self.volHoldUntil) return;
    Class mcCls = objc_getClass("SBMediaController");
    id mc = (mcCls && [mcCls respondsToSelector:@selector(sharedInstance)]) ? [mcCls sharedInstance] : nil;
    if (mc && [mc respondsToSelector:@selector(volume)]) {
        float v = [mc volume];
        if (!isfinite(v)) v = 0.5f;
        if (v < 0.0f) v = 0.0f;
        if (v > 1.0f) v = 1.0f;
        _volSlider.value = v;
        _volLabel.text = [NSString stringWithFormat:@"%d%%", (int)(v * 100.0f + 0.5f)];
    }
}

- (void)sendSeekToTime:(double)targetSec {
    YTSBResolveMediaRemote();
    if (targetSec < 0.0) targetSec = 0.0;
    if (self.lastDuration > 1.0 && targetSec > self.lastDuration - 0.5) {
        targetSec = self.lastDuration - 0.5;
    }
    NSDictionary *opts = @{ (kMROptPlaybackPos ?: @"kMRMediaRemoteOptionPlaybackPosition"): @(targetSec) };
    BOOL ok = NO;
    if (pMRSendCmd) {
        ok = pMRSendCmd(gMRCmdSeekToPos, (__bridge CFDictionaryRef)opts);
    }
    if (!ok) {
        Class mcCls = objc_getClass("SBMediaController");
        id mc = (mcCls && [mcCls respondsToSelector:@selector(sharedInstance)]) ? [mcCls sharedInstance] : nil;
        if (mc && [mc respondsToSelector:@selector(_sendMediaCommand:options:)]) {
            ok = [mc _sendMediaCommand:gMRCmdSeekToPos options:opts];
        }
    }
    YTSBLog(@"SB Card seekTo=%.2f dur=%.2f ok=%d", targetSec, self.lastDuration, ok);
}

- (void)onSeekBegin {
    self.isScrubbing = YES;
    YTSBResetLockScreenIdleTimer();
}

- (void)onSeekChanged {
    YTSBResetLockScreenIdleTimer();
    double t = _seekSlider.value;
    self.lastElapsed = t;
    if (self.lastDuration > 0.5) {
        _subLabel.text = [NSString stringWithFormat:@"Tua tới %@ / %@", YTSBFormatSeconds(t), YTSBFormatSeconds(self.lastDuration)];
    }
}

- (void)onSeekCommit {
    YTSBResetLockScreenIdleTimer();
    double t = _seekSlider.value;
    self.isScrubbing = NO;
    self.scrubHoldUntil = CFAbsoluteTimeGetCurrent() + 1.2;
    self.lastElapsed = t;
    [self sendSeekToTime:t];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.50 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [self refreshState];
    });
}

- (void)onSkipBackTap {
    YTSBResetLockScreenIdleTimer();
    double t = MAX(0.0, self.lastElapsed - 10.0);
    self.lastElapsed = t;
    self.scrubHoldUntil = CFAbsoluteTimeGetCurrent() + 1.0;
    if (_seekSlider.maximumValue > 1.0) _seekSlider.value = (float)t;
    [self sendSeekToTime:t];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.40 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [self refreshState];
    });
}

- (void)onSkipFwdTap {
    YTSBResetLockScreenIdleTimer();
    double dur = self.lastDuration;
    double t = self.lastElapsed + 10.0;
    if (dur > 1.0 && t > dur - 0.5) t = dur - 0.5;
    self.lastElapsed = t;
    self.scrubHoldUntil = CFAbsoluteTimeGetCurrent() + 1.0;
    if (_seekSlider.maximumValue > 1.0) _seekSlider.value = (float)t;
    [self sendSeekToTime:t];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.40 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [self refreshState];
    });
}

- (void)applySystemVolume:(float)vol {
    if (vol < 0.0f) vol = 0.0f;
    if (vol > 1.0f) vol = 1.0f;
    Class mcCls = objc_getClass("SBMediaController");
    id mc = (mcCls && [mcCls respondsToSelector:@selector(sharedInstance)]) ? [mcCls sharedInstance] : nil;
    if (mc && [mc respondsToSelector:@selector(setVolume:)]) {
        [mc setVolume:vol];
    }
    _volSlider.value = vol;
    _volLabel.text = [NSString stringWithFormat:@"%d%%", (int)(vol * 100.0f + 0.5f)];
}

- (void)onVolBegin {
    self.isVolSliding = YES;
    YTSBResetLockScreenIdleTimer();
}

- (void)onVolChanged {
    YTSBResetLockScreenIdleTimer();
    [self applySystemVolume:_volSlider.value];
}

- (void)onVolEnd {
    YTSBResetLockScreenIdleTimer();
    self.isVolSliding = NO;
    self.volHoldUntil = CFAbsoluteTimeGetCurrent() + 0.5;
    [self applySystemVolume:_volSlider.value];
}

- (void)onVolDownTap {
    YTSBResetLockScreenIdleTimer();
    Class mcCls = objc_getClass("SBMediaController");
    id mc = (mcCls && [mcCls respondsToSelector:@selector(sharedInstance)]) ? [mcCls sharedInstance] : nil;
    float cur = (mc && [mc respondsToSelector:@selector(volume)]) ? [mc volume] : _volSlider.value;
    float nv = MAX(0.0f, cur - 0.08f);
    self.volHoldUntil = CFAbsoluteTimeGetCurrent() + 0.4;
    [self applySystemVolume:nv];
    YTSBLog(@"SB Card volDown -> %.2f", nv);
}

- (void)onVolUpTap {
    YTSBResetLockScreenIdleTimer();
    Class mcCls = objc_getClass("SBMediaController");
    id mc = (mcCls && [mcCls respondsToSelector:@selector(sharedInstance)]) ? [mcCls sharedInstance] : nil;
    float cur = (mc && [mc respondsToSelector:@selector(volume)]) ? [mc volume] : _volSlider.value;
    float nv = MIN(1.0f, cur + 0.08f);
    self.volHoldUntil = CFAbsoluteTimeGetCurrent() + 0.4;
    [self applySystemVolume:nv];
    YTSBLog(@"SB Card volUp -> %.2f", nv);
}

- (void)applyNowPlayingDict:(NSDictionary *)info isPlaying:(BOOL)playing appObj:(id)app {
    if ([app respondsToSelector:@selector(bundleIdentifier)]) {
        self.activeBundleID = [app bundleIdentifier];
    } else if ([app respondsToSelector:@selector(displayIdentifier)]) {
        self.activeBundleID = [app displayIdentifier];
    } else {
        self.activeBundleID = nil;
    }

    NSString *title = nil;
    NSString *artist = nil;
    double dur = 0.0;
    double elapsed = 0.0;
    double rate = playing ? 1.0 : 0.0;
    NSDate *ts = nil;
    NSData *artData = nil;

    if ([info isKindOfClass:[NSDictionary class]] && [info count] > 0) {
        title = info[kMRKeyTitle] ?: info[@"title"];
        artist = info[kMRKeyArtist] ?: info[@"artist"];
        id dObj = info[kMRKeyDuration] ?: info[@"duration"];
        if ([dObj respondsToSelector:@selector(doubleValue)]) dur = [dObj doubleValue];
        id eObj = info[kMRKeyElapsed] ?: info[@"elapsedTime"];
        if ([eObj respondsToSelector:@selector(doubleValue)]) elapsed = [eObj doubleValue];
        id rObj = info[kMRKeyRate] ?: info[@"playbackRate"];
        if ([rObj respondsToSelector:@selector(doubleValue)]) rate = [rObj doubleValue];
        id tObj = info[kMRKeyTimestamp] ?: info[@"timestamp"];
        if ([tObj isKindOfClass:[NSDate class]]) ts = (NSDate *)tObj;
        artData = info[kMRKeyArtworkData] ?: info[@"artworkData"];
    }

    BOOL effectivelyPlaying = playing || (rate > 0.05);
    if (effectivelyPlaying && rate < 0.05) rate = 1.0;
    if (effectivelyPlaying && ts) {
        NSTimeInterval dt = [[NSDate date] timeIntervalSinceDate:ts];
        if (dt > 0.0 && dt < 7200.0) {
            elapsed += dt * rate;
        }
    }
    if (!isfinite(elapsed) || elapsed < 0.0) elapsed = 0.0;
    if (!isfinite(dur) || dur < 0.0) dur = 0.0;
    if (dur > 0.0 && elapsed > dur) elapsed = dur;

    BOOL hasMedia = ([title length] > 0 || self.activeBundleID != nil || effectivelyPlaying);
    self.hasMediaState = hasMedia;
    self.lastDuration = dur;

    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    BOOL keepLocalScrub = (self.isScrubbing || now < self.scrubHoldUntil);
    if (!keepLocalScrub) {
        self.lastElapsed = elapsed;
    } else {
        elapsed = self.lastElapsed;
    }

    if (hasMedia) {
        NSString *appName = ([app respondsToSelector:@selector(displayName)] && [[app displayName] length] > 0) ? [app displayName] : @"YouTube";
        _titleLabel.text = ([title length] > 0) ? title : appName;
        if (!self.isScrubbing) {
            NSMutableString *sub = [NSMutableString stringWithString:([artist length] > 0) ? artist : appName];
            if (dur > 0.5) {
                [sub appendFormat:@" • %@ / %@", YTSBFormatSeconds(elapsed), YTSBFormatSeconds(dur)];
            } else if (elapsed > 0.5) {
                [sub appendFormat:@" • %@", YTSBFormatSeconds(elapsed)];
            } else {
                [sub appendString:(effectivelyPlaying ? @" • Đang phát" : @" • Tạm dừng")];
            }
            _subLabel.text = sub;
        }
        _seekSlider.enabled = (dur > 1.0);
        if (!keepLocalScrub) {
            _seekSlider.maximumValue = (float)(dur > 1.0 ? dur : 1.0);
            _seekSlider.value = (float)(dur > 1.0 ? elapsed : 0.0);
        }
    } else {
        _titleLabel.text = @"YouTube Audio";
        _subLabel.text = @"Chưa phát nhạc • Chạm Mở YT";
        _seekSlider.enabled = NO;
        _seekSlider.maximumValue = 1.0f;
        _seekSlider.value = 0.0f;
    }

    UIImage *artImg = ([artData isKindOfClass:[NSData class]] && [artData length] > 0) ? [UIImage imageWithData:artData] : nil;
    _artView.image = artImg ?: _badgeImg;
    [_playBtn setImage:YTSBDrawTransportIcon(effectivelyPlaying ? 2 : 1, CGSizeMake(22.0f, 22.0f)) forState:UIControlStateNormal];
    [self syncVolumeUI];
}

- (void)refreshState {
    YTSBResolveMediaRemote();
    Class mcCls = objc_getClass("SBMediaController");
    id mc = (mcCls && [mcCls respondsToSelector:@selector(sharedInstance)]) ? [mcCls sharedInstance] : nil;
    NSDictionary *cachedInfo = (mc && [mc respondsToSelector:@selector(_nowPlayingInfo)]) ? [mc _nowPlayingInfo] : nil;
    BOOL playing = (mc && [mc respondsToSelector:@selector(isPlaying)]) ? [mc isPlaying] : NO;
    id app = (mc && [mc respondsToSelector:@selector(nowPlayingApplication)]) ? [mc nowPlayingApplication] : nil;

    [self applyNowPlayingDict:cachedInfo isPlaying:playing appObj:app];

    if (pMRGetInfo) {
        __weak YTSBMediaCardView *weakSelf = self;
        pMRGetInfo(dispatch_get_main_queue(), ^(CFDictionaryRef infoRef) {
            YTSBMediaCardView *strongSelf = weakSelf;
            if (!strongSelf) return;
            NSDictionary *mrInfo = (__bridge NSDictionary *)infoRef;
            if ([mrInfo isKindOfClass:[NSDictionary class]] && [mrInfo count] > 0) {
                id mc2 = (mcCls && [mcCls respondsToSelector:@selector(sharedInstance)]) ? [mcCls sharedInstance] : nil;
                BOOL p2 = (mc2 && [mc2 respondsToSelector:@selector(isPlaying)]) ? [mc2 isPlaying] : playing;
                id app2 = (mc2 && [mc2 respondsToSelector:@selector(nowPlayingApplication)]) ? [mc2 nowPlayingApplication] : app;
                [strongSelf applyNowPlayingDict:mrInfo isPlaying:p2 appObj:app2];
            }
        });
    }
}

- (void)onPrevTap {
    YTSBResetLockScreenIdleTimer();
    YTSBResolveMediaRemote();
    Class mcCls = objc_getClass("SBMediaController");
    id mc = (mcCls && [mcCls respondsToSelector:@selector(sharedInstance)]) ? [mcCls sharedInstance] : nil;
    BOOL ok = (mc && [mc respondsToSelector:@selector(changeTrack:)]) ? [mc changeTrack:-1] : NO;
    BOOL mrOk = NO;
    if (!ok && pMRSendCmd) mrOk = pMRSendCmd(gMRCmdPrevTrack, NULL);
    YTSBLog(@"SB Card PREV mcOk=%d mrOk=%d", ok, mrOk);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [self refreshState];
    });
}

- (void)onPlayTap {
    YTSBResetLockScreenIdleTimer();
    YTSBResolveMediaRemote();
    Class mcCls = objc_getClass("SBMediaController");
    id mc = (mcCls && [mcCls respondsToSelector:@selector(sharedInstance)]) ? [mcCls sharedInstance] : nil;
    id info = (mc && [mc respondsToSelector:@selector(_nowPlayingInfo)]) ? [mc _nowPlayingInfo] : nil;
    BOOL mcPlaying = (mc && [mc respondsToSelector:@selector(isPlaying)]) ? [mc isPlaying] : NO;
    id app = (mc && [mc respondsToSelector:@selector(nowPlayingApplication)]) ? [mc nowPlayingApplication] : nil;
    if (!mcPlaying && !self.hasMediaState && !app && (![info isKindOfClass:[NSDictionary class]] || [info count] == 0)) {
        [self onOpenYouTubeTap];
        return;
    }
    BOOL ok = (mc && [mc respondsToSelector:@selector(togglePlayPause)]) ? [mc togglePlayPause] : NO;
    BOOL mrOk = NO;
    if (!ok && pMRSendCmd) mrOk = pMRSendCmd(gMRCmdTogglePlayPause, NULL);
    YTSBLog(@"SB Card TOGGLE mcPlaying=%d hasMedia=%d mcOk=%d mrOk=%d", mcPlaying, self.hasMediaState, ok, mrOk);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [self refreshState];
    });
}

- (void)onNextTap {
    YTSBResetLockScreenIdleTimer();
    YTSBResolveMediaRemote();
    Class mcCls = objc_getClass("SBMediaController");
    id mc = (mcCls && [mcCls respondsToSelector:@selector(sharedInstance)]) ? [mcCls sharedInstance] : nil;
    BOOL ok = (mc && [mc respondsToSelector:@selector(changeTrack:)]) ? [mc changeTrack:1] : NO;
    BOOL mrOk = NO;
    if (!ok && pMRSendCmd) mrOk = pMRSendCmd(gMRCmdNextTrack, NULL);
    YTSBLog(@"SB Card NEXT mcOk=%d mrOk=%d", ok, mrOk);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [self refreshState];
    });
}

- (void)onOpenYouTubeTap {
    YTSBResetLockScreenIdleTimer();
    NSString *targetID = ([self.activeBundleID length] > 0) ? self.activeBundleID : @"com.google.ios.youtube";
    Class ncCls = objc_getClass("SBNotificationCenterController");
    id nc = nil;
    if (ncCls && [ncCls respondsToSelector:@selector(sharedInstanceIfExists)]) nc = [ncCls sharedInstanceIfExists];
    else if (ncCls && [ncCls respondsToSelector:@selector(sharedInstance)]) nc = [ncCls sharedInstance];
    if (nc && [nc respondsToSelector:@selector(dismissAnimated:)]) {
        [nc dismissAnimated:YES];
    }

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.12 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        Class lsCls = objc_getClass("SBLockScreenManager");
        id ls = (lsCls && [lsCls respondsToSelector:@selector(sharedInstanceIfExists)]) ? [lsCls sharedInstanceIfExists] : nil;
        if (ls && [ls respondsToSelector:@selector(isUILocked)] && [ls isUILocked]) {
            id auth = [ls respondsToSelector:@selector(_userAuthController)] ? [ls _userAuthController] : nil;
            BOOL hasPass = (auth && [auth respondsToSelector:@selector(hasPasscodeSet)]) ? [auth hasPasscodeSet] : NO;
            BOOL isAuth = (auth && [auth respondsToSelector:@selector(isAuthenticated)]) ? [auth isAuthenticated] : YES;
            if (hasPass && !isAuth) {
                if ([ls respondsToSelector:@selector(setPasscodeVisible:animated:)]) {
                    [ls setPasscodeVisible:YES animated:YES];
                }
                return;
            }
            if ([ls respondsToSelector:@selector(unlockUIFromSource:withOptions:)]) {
                [ls unlockUIFromSource:10 withOptions:@{
                    @"SBUIUnlockOptionsTurnOnScreenFirstKey": @NO,
                    @"SBUIUnlockOptionsStartFadeInAnimation": @NO
                }];
            }
        }
        UIApplication *app = [UIApplication sharedApplication];
        if (app && [app respondsToSelector:@selector(launchApplicationWithIdentifier:suspended:)]) {
            [app launchApplicationWithIdentifier:targetID suspended:NO];
        }
    });
}

@end

@interface YTSBMediaHostView : UIView
@property (nonatomic, strong) YTSBMediaCardView *cardView;
@property (nonatomic, assign) BOOL forLockScreen;
@property (nonatomic, assign) CGRect lastLoggedCardFrame;
@end

@implementation YTSBMediaHostView

- (instancetype)initWithFrame:(CGRect)frame forLockScreen:(BOOL)forLock {
    self = [super initWithFrame:frame];
    if (self) {
        _forLockScreen = forLock;
        self.backgroundColor = [UIColor clearColor];
        self.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        CGRect fixedR = CGRectZero;
        _cardView = [[YTSBMediaCardView alloc] initWithFrame:YTSBSafeCardFrameForHost(self, forLock, &fixedR)];
        [self addSubview:_cardView];
    }
    return self;
}

- (void)updateSafeCardFrame {
    if (!_cardView) return;
    CGRect fixedR = CGRectZero;
    CGRect f = YTSBSafeCardFrameForHost(self, self.forLockScreen, &fixedR);
    if (!CGRectEqualToRect(_cardView.frame, f)) {
        _cardView.frame = f;
        if (!CGRectEqualToRect(self.lastLoggedCardFrame, f)) {
            self.lastLoggedCardFrame = f;
            YTSBLog(@"Host[%@] bounds=%.0fx%.0f card=(%.0f,%.0f,%.0f,%.0f) fixed=(%.0f,%.0f,%.0f,%.0f) dz=%d",
                    self.forLockScreen ? @"LS" : @"NC",
                    self.bounds.size.width, self.bounds.size.height,
                    f.origin.x, f.origin.y, f.size.width, f.size.height,
                    fixedR.origin.x, fixedR.origin.y, fixedR.size.width, fixedR.size.height,
                    YTSBDeadZonesIntersectsFixedRect(fixedR));
        }
    }
}

- (void)layoutSubviews {
    [super layoutSubviews];
    [self updateSafeCardFrame];
}

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    if (!self.hidden && self.alpha > 0.01f && _cardView && !_cardView.hidden && _cardView.alpha > 0.01f) {
        CGPoint p = [_cardView convertPoint:point fromView:self];
        if (CGRectContainsPoint(_cardView.bounds, p)) {
            return [_cardView hitTest:p withEvent:event];
        }
    }
    return nil;
}

@end

@interface YTSBWeakTimerTarget : NSObject
@property (nonatomic, weak) YTSBMediaCardView *card;
@property (nonatomic, copy) void (^onTickBlock)(void);
@end
@implementation YTSBWeakTimerTarget
- (void)onTick:(NSTimer *)t {
    YTSBMediaCardView *c = self.card;
    if (!c) {
        [t invalidate];
        return;
    }
    [c refreshState];
    if (self.onTickBlock) self.onTickBlock();
}
@end

static const void *kYTSBNCHostKey = &kYTSBNCHostKey;
static const void *kYTSBNCTimerKey = &kYTSBNCTimerKey;
static const void *kYTSBOrigArtFrameKey = &kYTSBOrigArtFrameKey;
static __weak YTSBMediaHostView *gYTSBActiveNCHost = nil;

// Relocate native Lock Screen media controls & artwork cleanly outside TouchDeadZone (no duplicate NC card on Lock Screen)
static __weak UIViewController *gYTSBActiveDBControlsVC = nil;
static __weak UIViewController *gYTSBActiveDBArtworkVC = nil;
static CGRect gYTSBLastSafeCtrlFrame = {{0, 0}, {0, 0}};
static BOOL gYTSBLSCtrlShifted = NO;
static CGRect gYTSBLastLoggedCtrlFrame = {{0, 0}, {0, 0}};
static CGRect gYTSBLastLoggedArtFrame = {{0, 0}, {0, 0}};

static id YTSBGetIvarObj(id obj, const char *name) {
    if (!obj || !name) return nil;
    Ivar iv = class_getInstanceVariable([obj class], name);
    if (!iv) return nil;
    return object_getIvar(obj, iv);
}

static CGRect YTSBConvertRectToFixedSpaceForLockVC(UIView *pageView, CGRect rectInView) {
    UIScreen *scr = [UIScreen mainScreen];
    id fixedSpace = (scr && [scr respondsToSelector:@selector(fixedCoordinateSpace)]) ? scr.fixedCoordinateSpace : nil;
    if (!fixedSpace || !pageView) return rectInView;
    if (pageView.window && [pageView respondsToSelector:@selector(convertRect:toCoordinateSpace:)]) {
        return [pageView convertRect:rectInView toCoordinateSpace:fixedSpace];
    }
    CGRect fixedBounds = scr.fixedCoordinateSpace.bounds;
    CGFloat fW = fixedBounds.size.width > 100.0f ? fixedBounds.size.width : 768.0f;
    CGFloat fH = fixedBounds.size.height > 100.0f ? fixedBounds.size.height : 1024.0f;
    CGFloat pW = pageView.bounds.size.width;
    UIInterfaceOrientation orient = [[UIApplication sharedApplication] statusBarOrientation];
    CGFloat x = rectInView.origin.x;
    CGFloat y = rectInView.origin.y;
    CGFloat w = rectInView.size.width;
    CGFloat h = rectInView.size.height;
    if (orient == UIInterfaceOrientationLandscapeLeft || orient == UIInterfaceOrientationLandscapeRight) {
        CGFloat xOff = (pageView.frame.origin.x > 10.0f)
            ? pageView.frame.origin.x
            : ((pW > 100.0f && pW < fH - 100.0f) ? (fH - pW) : 0.0f);
        CGFloat xw = x + xOff;
        if (orient == UIInterfaceOrientationLandscapeLeft) {
            return CGRectMake(y, fH - (xw + w), h, w);
        }
        return CGRectMake(fW - (y + h), xw, h, w);
    } else if (orient == UIInterfaceOrientationPortraitUpsideDown) {
        return CGRectMake(fW - (x + w), fH - (y + h), w, h);
    }
    return rectInView;
}

static BOOL YTSBLockControlsFrameHitsDeadZone(UIView *pageView, CGRect ctrlFrame, CGRect *outFixedBand) {
    CGFloat cw = ctrlFrame.size.width;
    CGFloat ch = ctrlFrame.size.height;
    CGFloat horizInset = (cw <= 560.0f) ? 80.0f : 160.0f;
    if (cw - horizInset * 2.0f < 140.0f) horizInset = MAX(16.0f, (cw - 140.0f) * 0.5f);
    CGRect band = CGRectMake(ctrlFrame.origin.x + horizInset,
                             ctrlFrame.origin.y + 34.0f,
                             MAX(80.0f, cw - horizInset * 2.0f),
                             MAX(100.0f, ch - 62.0f));
    CGRect fixedR = YTSBConvertRectToFixedSpaceForLockVC(pageView, CGRectInset(band, -6.0f, -6.0f));
    if (outFixedBand) *outFixedBand = fixedR;
    return YTSBDeadZonesIntersectsFixedRect(fixedR);
}

static CGRect YTSBSafeLockControlsFrameForPageView(UIView *pageView, CGRect origCtrl, BOOL *outShifted, CGRect *outFixedBand) {
    if (outShifted) *outShifted = NO;
    CGRect b = pageView ? pageView.bounds : origCtrl;
    CGFloat H = b.size.height;
    CGFloat ch = origCtrl.size.height;
    if (H < ch + 60.0f || ch < 120.0f) {
        if (outFixedBand) *outFixedBand = origCtrl;
        return origCtrl;
    }

    CGRect fixedOrig = CGRectZero;
    if (!YTSBLockControlsFrameHitsDeadZone(pageView, origCtrl, &fixedOrig)) {
        if (outFixedBand) *outFixedBand = fixedOrig;
        return origCtrl;
    }

    CGFloat maxY = H - ch - 18.0f;
    for (CGFloat cy = MAX(24.0f, origCtrl.origin.y + 12.0f); cy <= maxY; cy += 12.0f) {
        CGRect cand = CGRectMake(origCtrl.origin.x, cy, origCtrl.size.width, ch);
        CGRect fixedCand = CGRectZero;
        if (!YTSBLockControlsFrameHitsDeadZone(pageView, cand, &fixedCand)) {
            if (outShifted) *outShifted = YES;
            if (outFixedBand) *outFixedBand = fixedCand;
            return cand;
        }
    }
    if (maxY > origCtrl.origin.y + 12.0f) {
        CGRect candMax = CGRectMake(origCtrl.origin.x, maxY, origCtrl.size.width, ch);
        CGRect fixedCand = CGRectZero;
        if (!YTSBLockControlsFrameHitsDeadZone(pageView, candMax, &fixedCand)) {
            if (outShifted) *outShifted = YES;
            if (outFixedBand) *outFixedBand = fixedCand;
            return candMax;
        }
    }
    if (outFixedBand) *outFixedBand = fixedOrig;
    return origCtrl;
}

static void YTSBApplySafeArtworkLayout(UIViewController *artVC) {
    if (!artVC || ![artVC isViewLoaded] || !artVC.view) return;
    UIView *artView = (UIView *)YTSBGetIvarObj(artVC, "_artworkView");
    if (!artView) return;

    CGRect pageBounds = artVC.view.bounds;
    CGFloat W = pageBounds.size.width;
    CGFloat H = pageBounds.size.height;
    if (W < 150.0f || H < 300.0f) return;

    CGRect ctrlInArt = CGRectZero;
    BOOL shifted = NO;
    UIViewController *ctrlVC = gYTSBActiveDBControlsVC;
    if (ctrlVC && [ctrlVC isViewLoaded] && ctrlVC.view && !CGRectIsEmpty(gYTSBLastSafeCtrlFrame)) {
        shifted = gYTSBLSCtrlShifted;
        if (ctrlVC.view.window && artVC.view.window && ctrlVC.view.window == artVC.view.window) {
            ctrlInArt = [ctrlVC.view convertRect:gYTSBLastSafeCtrlFrame toView:artVC.view];
        } else {
            ctrlInArt = gYTSBLastSafeCtrlFrame;
        }
    } else {
        Class mCls = objc_getClass("SBFDashBoardViewMetrics");
        if (mCls && [mCls respondsToSelector:@selector(suggestedFrameForMediaControlsForPageBounds:)]) {
            CGRect origCtrl = [mCls suggestedFrameForMediaControlsForPageBounds:pageBounds];
            CGRect fb = CGRectZero;
            ctrlInArt = YTSBSafeLockControlsFrameForPageView(artVC.view, origCtrl, &shifted, &fb);
        }
    }

    if (!shifted || CGRectIsEmpty(ctrlInArt)) {
        if (artView.hidden) artView.hidden = NO;
        NSValue *origVal = objc_getAssociatedObject(artVC, kYTSBOrigArtFrameKey);
        if (origVal) {
            CGRect origArt = [origVal CGRectValue];
            if (!CGRectIsEmpty(origArt) && !CGRectEqualToRect(artView.frame, origArt)) {
                artView.frame = origArt;
                [artView layoutIfNeeded];
            }
        }
        return;
    }

    CGFloat spaceBelow = H - CGRectGetMaxY(ctrlInArt) - 24.0f;
    CGFloat spaceAbove = ctrlInArt.origin.y - 28.0f;
    CGRect targetArt = CGRectZero;
    BOOL hideArt = NO;

    if (spaceBelow >= 240.0f) {
        CGFloat side = MIN(361.0f, MIN(W - 40.0f, spaceBelow - 16.0f));
        CGFloat ax = ctrlInArt.origin.x + (ctrlInArt.size.width - side) * 0.5f;
        CGFloat ay = CGRectGetMaxY(ctrlInArt) + (spaceBelow - side) * 0.5f;
        targetArt = CGRectMake(ax, ay, side, side);
    } else if (spaceAbove >= 220.0f) {
        CGFloat side = MIN(361.0f, MIN(W - 40.0f, spaceAbove - 16.0f));
        CGFloat ax = ctrlInArt.origin.x + (ctrlInArt.size.width - side) * 0.5f;
        CGFloat ay = 28.0f + (spaceAbove - side) * 0.5f;
        targetArt = CGRectMake(ax, ay, side, side);
    } else if (spaceBelow >= 140.0f || spaceAbove >= 140.0f) {
        BOOL useAbove = (spaceAbove >= spaceBelow);
        CGFloat avail = useAbove ? spaceAbove : spaceBelow;
        CGFloat side = MIN(300.0f, MIN(W - 40.0f, avail - 12.0f));
        CGFloat ax = ctrlInArt.origin.x + (ctrlInArt.size.width - side) * 0.5f;
        CGFloat ay = useAbove ? (28.0f + (spaceAbove - side) * 0.5f) : (CGRectGetMaxY(ctrlInArt) + (spaceBelow - side) * 0.5f);
        targetArt = CGRectMake(ax, ay, side, side);
    } else {
        hideArt = YES;
    }

    artView.hidden = hideArt;
    if (!hideArt && !CGRectEqualToRect(artView.frame, targetArt)) {
        artView.frame = targetArt;
        [artView layoutIfNeeded];
        if (!CGRectEqualToRect(gYTSBLastLoggedArtFrame, targetArt)) {
            gYTSBLastLoggedArtFrame = targetArt;
            YTSBLog(@"LS Art bounds=%.0fx%.0f art=(%.0f,%.0f,%.0f,%.0f) above=%.0f below=%.0f",
                    W, H, targetArt.origin.x, targetArt.origin.y, targetArt.size.width, targetArt.size.height,
                    spaceAbove, spaceBelow);
        }
    }
}

static void YTSBApplySafeControlsLayout(UIViewController *ctrlVC) {
    if (!ctrlVC || ![ctrlVC isViewLoaded] || !ctrlVC.view) return;
    UIViewController *inner = (UIViewController *)YTSBGetIvarObj(ctrlVC, "_mediaControlsViewController");
    if (!inner || ![inner isViewLoaded] || !inner.view) return;

    CGRect origCtrl = inner.view.frame;
    if (CGRectIsEmpty(origCtrl)) return;

    BOOL shifted = NO;
    CGRect fixedBand = CGRectZero;
    CGRect safeCtrl = YTSBSafeLockControlsFrameForPageView(ctrlVC.view, origCtrl, &shifted, &fixedBand);
    gYTSBLastSafeCtrlFrame = safeCtrl;
    gYTSBLSCtrlShifted = shifted;

    if (shifted && !CGRectEqualToRect(inner.view.frame, safeCtrl)) {
        inner.view.frame = safeCtrl;
        [inner.view layoutIfNeeded];
    }

    if (!CGRectEqualToRect(gYTSBLastLoggedCtrlFrame, safeCtrl)) {
        gYTSBLastLoggedCtrlFrame = safeCtrl;
        YTSBLog(@"LS Controls bounds=%.0fx%.0f win=%d orig=(%.0f,%.0f,%.0f,%.0f) safe=(%.0f,%.0f,%.0f,%.0f) fixedBand=(%.0f,%.0f,%.0f,%.0f) shifted=%d dz=%d",
                ctrlVC.view.bounds.size.width, ctrlVC.view.bounds.size.height,
                ctrlVC.view.window != nil,
                origCtrl.origin.x, origCtrl.origin.y, origCtrl.size.width, origCtrl.size.height,
                safeCtrl.origin.x, safeCtrl.origin.y, safeCtrl.size.width, safeCtrl.size.height,
                fixedBand.origin.x, fixedBand.origin.y, fixedBand.size.width, fixedBand.size.height,
                shifted, YTSBDeadZonesIntersectsFixedRect(fixedBand));
    }

    if (gYTSBActiveDBArtworkVC) {
        YTSBApplySafeArtworkLayout(gYTSBActiveDBArtworkVC);
    }
}

static void YTSBTriggerLockMediaRelayout(void) {
    UIViewController *cVC = gYTSBActiveDBControlsVC;
    if (cVC && [cVC respondsToSelector:@selector(_layoutMediaControls)]) {
        [cVC _layoutMediaControls];
    }
    UIViewController *aVC = gYTSBActiveDBArtworkVC;
    if (aVC) {
        YTSBApplySafeArtworkLayout(aVC);
    }
}

static YTSBMediaHostView *YTSBEnsureHostOnNCVC(UIViewController *vc) {
    if (!vc || ![vc isViewLoaded] || !vc.view) return nil;
    YTSBMediaHostView *host = objc_getAssociatedObject(vc, kYTSBNCHostKey);
    if (!host) {
        host = [[YTSBMediaHostView alloc] initWithFrame:vc.view.bounds forLockScreen:NO];
        objc_setAssociatedObject(vc, kYTSBNCHostKey, host, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    gYTSBActiveNCHost = host;
    if (host.superview != vc.view) {
        host.frame = vc.view.bounds;
        [vc.view addSubview:host];
    }
    [vc.view bringSubviewToFront:host];
    [host updateSafeCardFrame];
    return host;
}

// Notification Center hooks
static void (*orig_ncvc_viewDidLoad)(id, SEL) = NULL;
static void hook_ncvc_viewDidLoad(id self, SEL _cmd) {
    if (orig_ncvc_viewDidLoad) orig_ncvc_viewDidLoad(self, _cmd);
    YTSBMediaHostView *host = YTSBEnsureHostOnNCVC((UIViewController *)self);
    [host.cardView refreshState];
}

static void (*orig_ncvc_viewWillAppear)(id, SEL, BOOL) = NULL;
static void hook_ncvc_viewWillAppear(id self, SEL _cmd, BOOL animated) {
    if (orig_ncvc_viewWillAppear) orig_ncvc_viewWillAppear(self, _cmd, animated);
    YTSBMediaHostView *host = YTSBEnsureHostOnNCVC((UIViewController *)self);
    [host.cardView refreshState];

    NSTimer *oldT = objc_getAssociatedObject(self, kYTSBNCTimerKey);
    if (oldT) [oldT invalidate];
    if (host && host.cardView) {
        YTSBWeakTimerTarget *wt = [[YTSBWeakTimerTarget alloc] init];
        wt.card = host.cardView;
        NSTimer *t = [NSTimer scheduledTimerWithTimeInterval:1.0
                                                      target:wt
                                                    selector:@selector(onTick:)
                                                    userInfo:nil
                                                     repeats:YES];
        objc_setAssociatedObject(self, kYTSBNCTimerKey, t, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
}

static void (*orig_ncvc_viewDidDisappear)(id, SEL, BOOL) = NULL;
static void hook_ncvc_viewDidDisappear(id self, SEL _cmd, BOOL animated) {
    if (orig_ncvc_viewDidDisappear) orig_ncvc_viewDidDisappear(self, _cmd, animated);
    NSTimer *oldT = objc_getAssociatedObject(self, kYTSBNCTimerKey);
    if (oldT) {
        [oldT invalidate];
        objc_setAssociatedObject(self, kYTSBNCTimerKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
}

// Native Lock Screen media controls & artwork dead-zone relocation hooks (direct class methods only)
static void (*orig_dbMediaCtrl_layoutMedia)(id, SEL) = NULL;
static void hook_dbMediaCtrl_layoutMedia(id self, SEL _cmd) {
    if (orig_dbMediaCtrl_layoutMedia) orig_dbMediaCtrl_layoutMedia(self, _cmd);
    UIViewController *vc = (UIViewController *)self;
    gYTSBActiveDBControlsVC = vc;
    YTSBApplySafeControlsLayout(vc);
    if (vc && [vc isViewLoaded] && vc.view && !vc.view.window) {
        __weak UIViewController *weakVC = vc;
        dispatch_async(dispatch_get_main_queue(), ^{
            UIViewController *sVC = weakVC;
            if (sVC && [sVC respondsToSelector:@selector(_layoutMediaControls)]) {
                [sVC _layoutMediaControls];
            }
        });
    }
}

static void (*orig_dbArt_updateForPres)(id, SEL, id) = NULL;
static void hook_dbArt_updateForPres(id self, SEL _cmd, id presentation) {
    if (orig_dbArt_updateForPres) orig_dbArt_updateForPres(self, _cmd, presentation);
    UIViewController *vc = (UIViewController *)self;
    gYTSBActiveDBArtworkVC = vc;
    UIView *artView = (UIView *)YTSBGetIvarObj(vc, "_artworkView");
    if (artView) {
        objc_setAssociatedObject(vc, kYTSBOrigArtFrameKey, [NSValue valueWithCGRect:artView.frame], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    YTSBApplySafeArtworkLayout(vc);
}

static void (*orig_dbMain_viewWillAppear)(id, SEL, BOOL) = NULL;
static void hook_dbMain_viewWillAppear(id self, SEL _cmd, BOOL animated) {
    if (orig_dbMain_viewWillAppear) orig_dbMain_viewWillAppear(self, _cmd, animated);
    YTSBTriggerLockMediaRelayout();
    dispatch_async(dispatch_get_main_queue(), ^{
        YTSBTriggerLockMediaRelayout();
    });
}

static void (*orig_dbMain_viewDidAppear)(id, SEL, BOOL) = NULL;
static void hook_dbMain_viewDidAppear(id self, SEL _cmd, BOOL animated) {
    if (orig_dbMain_viewDidAppear) orig_dbMain_viewDidAppear(self, _cmd, animated);
    YTSBTriggerLockMediaRelayout();
}

static void (*orig_dbMain_updateMediaVis)(id, SEL) = NULL;
static void hook_dbMain_updateMediaVis(id self, SEL _cmd) {
    if (orig_dbMain_updateMediaVis) orig_dbMain_updateMediaVis(self, _cmd);
    YTSBTriggerLockMediaRelayout();
}

static void (*orig_db_displayWillTurnOn)(id, SEL, id) = NULL;
static void hook_db_displayWillTurnOn(id self, SEL _cmd, id note) {
    if (orig_db_displayWillTurnOn) orig_db_displayWillTurnOn(self, _cmd, note);
    YTSBTriggerLockMediaRelayout();
}

__attribute__((constructor))
static void YTSpringBoardMediaInit(void) {
    @autoreleasepool {
        YTSBResolveMediaRemote();
        Class ncvc = objc_getClass("SBNotificationCenterViewController");
        if (ncvc) {
            MSHookMessageEx(ncvc, @selector(viewDidLoad), (IMP)hook_ncvc_viewDidLoad, (IMP *)&orig_ncvc_viewDidLoad);
            MSHookMessageEx(ncvc, @selector(viewWillAppear:), (IMP)hook_ncvc_viewWillAppear, (IMP *)&orig_ncvc_viewWillAppear);
            MSHookMessageEx(ncvc, @selector(viewDidDisappear:), (IMP)hook_ncvc_viewDidDisappear, (IMP *)&orig_ncvc_viewDidDisappear);
            YTSBLog(@"Hooked SBNotificationCenterViewController media card");
        } else {
            YTSBLog(@"WARN: SBNotificationCenterViewController not found");
        }

        Class dbMediaCtrl = objc_getClass("SBDashBoardMediaControlsViewController");
        if (dbMediaCtrl) {
            if (class_getInstanceMethod(dbMediaCtrl, @selector(_layoutMediaControls))) {
                MSHookMessageEx(dbMediaCtrl, @selector(_layoutMediaControls), (IMP)hook_dbMediaCtrl_layoutMedia, (IMP *)&orig_dbMediaCtrl_layoutMedia);
            }
            YTSBLog(@"Hooked SBDashBoardMediaControlsViewController dead-zone layout");
        } else {
            YTSBLog(@"WARN: SBDashBoardMediaControlsViewController not found");
        }

        Class dbArt = objc_getClass("SBDashBoardMediaArtworkViewController");
        if (dbArt) {
            if (class_getInstanceMethod(dbArt, @selector(updateForPresentation:))) {
                MSHookMessageEx(dbArt, @selector(updateForPresentation:), (IMP)hook_dbArt_updateForPres, (IMP *)&orig_dbArt_updateForPres);
            }
            YTSBLog(@"Hooked SBDashBoardMediaArtworkViewController safe layout");
        } else {
            YTSBLog(@"WARN: SBDashBoardMediaArtworkViewController not found");
        }

        Class dbMain = objc_getClass("SBDashBoardMainPageContentViewController");
        if (dbMain) {
            MSHookMessageEx(dbMain, @selector(viewWillAppear:), (IMP)hook_dbMain_viewWillAppear, (IMP *)&orig_dbMain_viewWillAppear);
            MSHookMessageEx(dbMain, @selector(viewDidAppear:), (IMP)hook_dbMain_viewDidAppear, (IMP *)&orig_dbMain_viewDidAppear);
            if (class_getInstanceMethod(dbMain, @selector(_updateMediaControlsVisibility))) {
                MSHookMessageEx(dbMain, @selector(_updateMediaControlsVisibility), (IMP)hook_dbMain_updateMediaVis, (IMP *)&orig_dbMain_updateMediaVis);
            }
        }

        Class db = objc_getClass("SBDashBoardViewController");
        if (db) {
            if (class_getInstanceMethod(db, @selector(_displayWillTurnOnWhileOnDashBoard:))) {
                MSHookMessageEx(db, @selector(_displayWillTurnOnWhileOnDashBoard:), (IMP)hook_db_displayWillTurnOn, (IMP *)&orig_db_displayWillTurnOn);
            }
        }

        NSNotificationCenter *dc = [NSNotificationCenter defaultCenter];
        for (NSString *nName in @[
            @"SBMediaNowPlayingChangedNotification",
            @"SBMediaNowPlayingAppChangedNotification",
            @"kMRMediaRemoteNowPlayingInfoDidChangeNotification",
            @"kMRMediaRemoteNowPlayingApplicationIsPlayingDidChangeNotification",
        ]) {
            [dc addObserverForName:nName object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *note) {
                (void)note;
                YTSBMediaHostView *ncH = gYTSBActiveNCHost;
                if (ncH && ncH.window && ncH.cardView) {
                    [ncH.cardView refreshState];
                }
            }];
        }
        [dc addObserverForName:UIApplicationDidChangeStatusBarOrientationNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *note) {
            (void)note;
            dispatch_async(dispatch_get_main_queue(), ^{
                YTSBTriggerLockMediaRelayout();
            });
        }];
        for (NSString *vName in @[
            @"SBMediaVolumeChangedNotification",
            @"AVSystemController_SystemVolumeDidChangeNotification",
        ]) {
            [dc addObserverForName:vName object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *note) {
                (void)note;
                YTSBMediaHostView *ncH = gYTSBActiveNCHost;
                if (ncH && ncH.window && ncH.cardView) [ncH.cardView syncVolumeUI];
            }];
        }
    }
}
