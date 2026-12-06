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
- (void)dismissAnimated:(BOOL)animated;
- (BOOL)isUILocked;
- (id)_userAuthController;
- (BOOL)hasPasscodeSet;
- (BOOL)isAuthenticated;
- (void)setPasscodeVisible:(BOOL)visible animated:(BOOL)animated;
- (BOOL)unlockUIFromSource:(int)source withOptions:(NSDictionary *)options;
- (BOOL)launchApplicationWithIdentifier:(NSString *)identifier suspended:(BOOL)suspended;
@end

typedef void (*PFN_MRRegisterNP)(dispatch_queue_t queue);
typedef void (*PFN_MRGetNPInfo)(dispatch_queue_t queue, void (^completion)(CFDictionaryRef info));
typedef BOOL (*PFN_MRSendCmd)(uint32_t command, CFDictionaryRef options);

static PFN_MRRegisterNP pMRRegister = NULL;
static PFN_MRGetNPInfo  pMRGetInfo = NULL;
static PFN_MRSendCmd    pMRSendCmd = NULL;

static NSString *kMRKeyTitle = nil;
static NSString *kMRKeyArtist = nil;
static NSString *kMRKeyDuration = nil;
static NSString *kMRKeyElapsed = nil;
static NSString *kMRKeyRate = nil;
static NSString *kMRKeyTimestamp = nil;
static NSString *kMRKeyArtworkData = nil;

static void YTSBResolveMediaRemote(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        void *h = dlopen("/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote", RTLD_NOLOAD | RTLD_LAZY);
        if (!h) h = dlopen("/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote", RTLD_LAZY);
        if (!h) h = RTLD_DEFAULT;

        pMRRegister = (PFN_MRRegisterNP)dlsym(h, "MRMediaRemoteRegisterForNowPlayingNotifications");
        pMRGetInfo  = (PFN_MRGetNPInfo)dlsym(h, "MRMediaRemoteGetNowPlayingInfo");
        pMRSendCmd  = (PFN_MRSendCmd)dlsym(h, "MRMediaRemoteSendCommand");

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

        if (pMRRegister) {
            pMRRegister(dispatch_get_main_queue());
        }
    });
}

// Keep Notification Center card buttons outside TouchDeadZone hardware rects in all orientations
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

static CGRect YTSBSafeCardFrameForHost(UIView *hostView) {
    CGRect b = hostView ? hostView.bounds : CGRectMake(0, 0, 768.0f, 1024.0f);
    CGFloat W = b.size.width;
    CGFloat H = b.size.height;
    CGFloat cardW = MIN(314.0f, MAX(220.0f, W - 28.0f));
    CGFloat cardH = 96.0f;

    CGRect cands[5] = {
        CGRectMake(W - cardW - 14.0f, 24.0f, cardW, cardH),
        CGRectMake(W - cardW - 14.0f, H - cardH - 46.0f, cardW, cardH),
        CGRectMake(14.0f, 24.0f, cardW, cardH),
        CGRectMake(W - cardW - 14.0f, MAX(24.0f, (H - cardH) * 0.5f), cardW, cardH),
        CGRectMake((W - cardW) * 0.5f, MAX(380.0f, H * 0.5f - cardH * 0.5f), cardW, cardH),
    };

    UIScreen *scr = [UIScreen mainScreen];
    id fixedSpace = (scr && [scr respondsToSelector:@selector(fixedCoordinateSpace)]) ? scr.fixedCoordinateSpace : nil;
    if (!fixedSpace || !hostView || ![hostView respondsToSelector:@selector(convertRect:toCoordinateSpace:)]) {
        return cands[0];
    }

    for (int i = 0; i < 5; i++) {
        CGRect fixedR = [hostView convertRect:CGRectInset(cands[i], -4.0f, -4.0f) toCoordinateSpace:fixedSpace];
        if (!YTSBDeadZonesIntersectsFixedRect(fixedR)) {
            return cands[i];
        }
    }
    return cands[0];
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
        // |<<
        CGContextFillRect(ctx, CGRectMake(w * 0.20f, h * 0.24f, 2.5f, h * 0.52f));
        CGContextBeginPath(ctx);
        CGContextMoveToPoint(ctx, w * 0.30f, h * 0.50f);
        CGContextAddLineToPoint(ctx, w * 0.76f, h * 0.22f);
        CGContextAddLineToPoint(ctx, w * 0.76f, h * 0.78f);
        CGContextClosePath(ctx);
        CGContextFillPath(ctx);
    } else if (kind == 1) {
        // Play triangle
        CGContextBeginPath(ctx);
        CGContextMoveToPoint(ctx, w * 0.28f, h * 0.20f);
        CGContextAddLineToPoint(ctx, w * 0.80f, h * 0.50f);
        CGContextAddLineToPoint(ctx, w * 0.28f, h * 0.80f);
        CGContextClosePath(ctx);
        CGContextFillPath(ctx);
    } else if (kind == 2) {
        // Pause bars
        CGContextFillRect(ctx, CGRectMake(w * 0.26f, h * 0.22f, w * 0.16f, h * 0.56f));
        CGContextFillRect(ctx, CGRectMake(w * 0.58f, h * 0.22f, w * 0.16f, h * 0.56f));
    } else if (kind == 3) {
        // >>|
        CGContextBeginPath(ctx);
        CGContextMoveToPoint(ctx, w * 0.24f, h * 0.22f);
        CGContextAddLineToPoint(ctx, w * 0.70f, h * 0.50f);
        CGContextAddLineToPoint(ctx, w * 0.24f, h * 0.78f);
        CGContextClosePath(ctx);
        CGContextFillPath(ctx);
        CGContextFillRect(ctx, CGRectMake(w * 0.75f, h * 0.24f, 2.5f, h * 0.52f));
    } else {
        // Crimson YouTube badge fallback artwork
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

@interface YTSBMediaCardView : UIView
@property (nonatomic, strong) UIVisualEffectView *blurView;
@property (nonatomic, strong) UIImageView *artView;
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UILabel *subLabel;
@property (nonatomic, strong) UIView *progTrack;
@property (nonatomic, strong) UIView *progFill;
@property (nonatomic, strong) UIButton *prevBtn;
@property (nonatomic, strong) UIButton *playBtn;
@property (nonatomic, strong) UIButton *nextBtn;
@property (nonatomic, strong) UIButton *openBtn;
@property (nonatomic, strong) UIImage *badgeImg;
@property (nonatomic, copy) NSString *activeBundleID;
@property (nonatomic, assign) double lastProgress;
- (void)refreshState;
@end

@implementation YTSBMediaCardView

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = [UIColor colorWithWhite:0.08f alpha:0.65f];
        self.layer.cornerRadius = 14.0f;
        self.layer.borderWidth = 1.0f;
        self.layer.borderColor = [UIColor colorWithWhite:1.0f alpha:0.22f].CGColor;
        self.clipsToBounds = YES;

        UIBlurEffect *blur = [UIBlurEffect effectWithStyle:UIBlurEffectStyleDark];
        _blurView = [[UIVisualEffectView alloc] initWithEffect:blur];
        _blurView.frame = self.bounds;
        _blurView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [self addSubview:_blurView];

        _badgeImg = YTSBDrawTransportIcon(4, CGSizeMake(44.0f, 44.0f));

        _artView = [[UIImageView alloc] initWithFrame:CGRectMake(10.0f, 8.0f, 44.0f, 44.0f)];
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
        _subLabel.textColor = [UIColor colorWithWhite:1.0f alpha:0.75f];
        _subLabel.lineBreakMode = NSLineBreakByTruncatingTail;
        _subLabel.text = @"Chưa phát • Chạm Mở YT";
        [self addSubview:_subLabel];

        _progTrack = [[UIView alloc] initWithFrame:CGRectZero];
        _progTrack.backgroundColor = [UIColor colorWithWhite:1.0f alpha:0.18f];
        _progTrack.layer.cornerRadius = 1.5f;
        [self addSubview:_progTrack];

        _progFill = [[UIView alloc] initWithFrame:CGRectZero];
        _progFill.backgroundColor = [UIColor colorWithRed:1.0f green:0.22f blue:0.28f alpha:0.95f];
        _progFill.layer.cornerRadius = 1.5f;
        [_progTrack addSubview:_progFill];

        _prevBtn = [self makeTransportButtonWithIcon:0 action:@selector(onPrevTap)];
        _playBtn = [self makeTransportButtonWithIcon:1 action:@selector(onPlayTap)];
        _nextBtn = [self makeTransportButtonWithIcon:3 action:@selector(onNextTap)];

        _openBtn = [UIButton buttonWithType:UIButtonTypeCustom];
        _openBtn.backgroundColor = [UIColor colorWithRed:0.90f green:0.12f blue:0.20f alpha:0.90f];
        _openBtn.layer.cornerRadius = 9.0f;
        _openBtn.titleLabel.font = [UIFont boldSystemFontOfSize:11.0f];
        [_openBtn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
        [_openBtn setTitle:@"Mở YT" forState:UIControlStateNormal];
        [_openBtn addTarget:self action:@selector(onOpenYouTubeTap) forControlEvents:UIControlEventTouchUpInside];

        [self addSubview:_prevBtn];
        [self addSubview:_playBtn];
        [self addSubview:_nextBtn];
        [self addSubview:_openBtn];
    }
    return self;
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
    _progTrack.frame  = CGRectMake(10.0f, 52.0f, w - 20.0f, 3.0f);
    CGFloat p = MAX(0.0, MIN(1.0, self.lastProgress));
    _progFill.frame   = CGRectMake(0.0f, 0.0f, (w - 20.0f) * p, 3.0f);

    CGFloat btnY = 59.0f;
    CGFloat btnH = 30.0f;
    CGFloat gap = 6.0f;
    CGFloat openW = 72.0f;
    CGFloat transW = floorf((float)((w - 20.0f - openW - gap * 3.0f) / 3.0f));
    _prevBtn.frame = CGRectMake(10.0f, btnY, transW, btnH);
    _playBtn.frame = CGRectMake(10.0f + (transW + gap), btnY, transW, btnH);
    _nextBtn.frame = CGRectMake(10.0f + (transW + gap) * 2.0f, btnY, transW, btnH);
    _openBtn.frame = CGRectMake(w - 10.0f - openW, btnY, openW, btnH);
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

    if (playing && rate < 0.05) rate = 1.0;
    if (playing && ts) {
        NSTimeInterval dt = [[NSDate date] timeIntervalSinceDate:ts];
        if (dt > 0.0 && dt < 7200.0) {
            elapsed += dt * rate;
        }
    }
    if (elapsed < 0.0) elapsed = 0.0;
    if (dur > 0.0 && elapsed > dur) elapsed = dur;

    BOOL hasMedia = ([title length] > 0 || self.activeBundleID != nil || playing);
    if (hasMedia) {
        NSString *appName = ([app respondsToSelector:@selector(displayName)] && [[app displayName] length] > 0) ? [app displayName] : @"YouTube";
        _titleLabel.text = ([title length] > 0) ? title : appName;
        NSMutableString *sub = [NSMutableString stringWithString:([artist length] > 0) ? artist : appName];
        if (dur > 0.5) {
            [sub appendFormat:@" • %@ / %@", YTSBFormatSeconds(elapsed), YTSBFormatSeconds(dur)];
        } else if (elapsed > 0.5) {
            [sub appendFormat:@" • %@", YTSBFormatSeconds(elapsed)];
        } else {
            [sub appendString:(playing ? @" • Đang phát" : @" • Tạm dừng")];
        }
        _subLabel.text = sub;
        self.lastProgress = (dur > 0.5) ? (elapsed / dur) : 0.0;
    } else {
        _titleLabel.text = @"YouTube Audio";
        _subLabel.text = @"Chưa phát nhạc • Chạm Mở YT";
        self.lastProgress = 0.0;
    }

    UIImage *artImg = ([artData isKindOfClass:[NSData class]] && [artData length] > 0) ? [UIImage imageWithData:artData] : nil;
    _artView.image = artImg ?: _badgeImg;
    [_playBtn setImage:YTSBDrawTransportIcon(playing ? 2 : 1, CGSizeMake(22.0f, 22.0f)) forState:UIControlStateNormal];

    CGFloat w = self.bounds.size.width;
    if (w > 40.0f) {
        double p = MAX(0.0, MIN(1.0, self.lastProgress));
        _progFill.frame = CGRectMake(0.0f, 0.0f, (w - 20.0f) * p, 3.0f);
    }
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
    YTSBResolveMediaRemote();
    Class mcCls = objc_getClass("SBMediaController");
    id mc = (mcCls && [mcCls respondsToSelector:@selector(sharedInstance)]) ? [mcCls sharedInstance] : nil;
    BOOL ok = (mc && [mc respondsToSelector:@selector(changeTrack:)]) ? [mc changeTrack:-1] : NO;
    if (!ok && pMRSendCmd) pMRSendCmd(5, NULL); // kMRPreviousTrack
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [self refreshState];
    });
}

- (void)onPlayTap {
    YTSBResolveMediaRemote();
    Class mcCls = objc_getClass("SBMediaController");
    id mc = (mcCls && [mcCls respondsToSelector:@selector(sharedInstance)]) ? [mcCls sharedInstance] : nil;
    id info = (mc && [mc respondsToSelector:@selector(_nowPlayingInfo)]) ? [mc _nowPlayingInfo] : nil;
    BOOL playing = (mc && [mc respondsToSelector:@selector(isPlaying)]) ? [mc isPlaying] : NO;
    id app = (mc && [mc respondsToSelector:@selector(nowPlayingApplication)]) ? [mc nowPlayingApplication] : nil;
    if (!playing && !app && (![info isKindOfClass:[NSDictionary class]] || [info count] == 0)) {
        [self onOpenYouTubeTap];
        return;
    }
    BOOL ok = (mc && [mc respondsToSelector:@selector(togglePlayPause)]) ? [mc togglePlayPause] : NO;
    if (!ok && pMRSendCmd) pMRSendCmd(2, NULL); // kMRTogglePlayPause
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.20 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [self refreshState];
    });
}

- (void)onNextTap {
    YTSBResolveMediaRemote();
    Class mcCls = objc_getClass("SBMediaController");
    id mc = (mcCls && [mcCls respondsToSelector:@selector(sharedInstance)]) ? [mcCls sharedInstance] : nil;
    BOOL ok = (mc && [mc respondsToSelector:@selector(changeTrack:)]) ? [mc changeTrack:1] : NO;
    if (!ok && pMRSendCmd) pMRSendCmd(4, NULL); // kMRNextTrack
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [self refreshState];
    });
}

- (void)onOpenYouTubeTap {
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

@interface YTSBNotificationHostView : UIView
@property (nonatomic, strong) YTSBMediaCardView *cardView;
@end

@implementation YTSBNotificationHostView

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = [UIColor clearColor];
        self.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        _cardView = [[YTSBMediaCardView alloc] initWithFrame:YTSBSafeCardFrameForHost(self)];
        [self addSubview:_cardView];
    }
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    if (_cardView) {
        _cardView.frame = YTSBSafeCardFrameForHost(self);
    }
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
@end
@implementation YTSBWeakTimerTarget
- (void)onTick:(NSTimer *)t {
    YTSBMediaCardView *c = self.card;
    if (!c) {
        [t invalidate];
        return;
    }
    [c refreshState];
}
@end

static const void *kYTSBNCHostKey = &kYTSBNCHostKey;
static const void *kYTSBNCTimerKey = &kYTSBNCTimerKey;
static __weak YTSBNotificationHostView *gYTSBActiveNCHost = nil;

static YTSBNotificationHostView *YTSBEnsureHostOnNCVC(UIViewController *vc) {
    if (!vc || ![vc isViewLoaded] || !vc.view) return nil;
    YTSBNotificationHostView *host = objc_getAssociatedObject(vc, kYTSBNCHostKey);
    if (!host) {
        host = [[YTSBNotificationHostView alloc] initWithFrame:vc.view.bounds];
        objc_setAssociatedObject(vc, kYTSBNCHostKey, host, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    gYTSBActiveNCHost = host;
    if (host.superview != vc.view) {
        host.frame = vc.view.bounds;
        [vc.view addSubview:host];
    }
    [vc.view bringSubviewToFront:host];
    host.cardView.frame = YTSBSafeCardFrameForHost(host);
    return host;
}

static void (*orig_ncvc_viewDidLoad)(id, SEL) = NULL;
static void hook_ncvc_viewDidLoad(id self, SEL _cmd) {
    if (orig_ncvc_viewDidLoad) orig_ncvc_viewDidLoad(self, _cmd);
    YTSBNotificationHostView *host = YTSBEnsureHostOnNCVC((UIViewController *)self);
    [host.cardView refreshState];
}

static void (*orig_ncvc_viewWillAppear)(id, SEL, BOOL) = NULL;
static void hook_ncvc_viewWillAppear(id self, SEL _cmd, BOOL animated) {
    if (orig_ncvc_viewWillAppear) orig_ncvc_viewWillAppear(self, _cmd, animated);
    YTSBNotificationHostView *host = YTSBEnsureHostOnNCVC((UIViewController *)self);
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

__attribute__((constructor))
static void YTSpringBoardMediaInit(void) {
    @autoreleasepool {
        YTSBResolveMediaRemote();
        Class ncvc = objc_getClass("SBNotificationCenterViewController");
        if (!ncvc) {
            NSLog(@"[YTSpringBoardMedia] SBNotificationCenterViewController not found");
            return;
        }
        MSHookMessageEx(ncvc, @selector(viewDidLoad), (IMP)hook_ncvc_viewDidLoad, (IMP *)&orig_ncvc_viewDidLoad);
        MSHookMessageEx(ncvc, @selector(viewWillAppear:), (IMP)hook_ncvc_viewWillAppear, (IMP *)&orig_ncvc_viewWillAppear);
        MSHookMessageEx(ncvc, @selector(viewDidDisappear:), (IMP)hook_ncvc_viewDidDisappear, (IMP *)&orig_ncvc_viewDidDisappear);

        NSNotificationCenter *dc = [NSNotificationCenter defaultCenter];
        for (NSString *nName in @[
            @"SBMediaNowPlayingChangedNotification",
            @"SBMediaNowPlayingAppChangedNotification",
            @"kMRMediaRemoteNowPlayingInfoDidChangeNotification",
            @"kMRMediaRemoteNowPlayingApplicationIsPlayingDidChangeNotification",
        ]) {
            [dc addObserverForName:nName object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *note) {
                (void)note;
                YTSBNotificationHostView *h = gYTSBActiveNCHost;
                if (h && h.window && h.cardView) {
                    [h.cardView refreshState];
                }
            }];
        }
        NSLog(@"[YTSpringBoardMedia] Hooked Notification Center media card safely");
    }
}
