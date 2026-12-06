#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import <MediaPlayer/MediaPlayer.h>
#import <AudioToolbox/AudioToolbox.h>
#import <objc/runtime.h>
#import <objc/message.h>
#include <errno.h>
#include <sys/stat.h>
#include "CydiaSubstrate.h"

// Declare YouTube's internal classes so ARC generates proper typed calls
@interface GSKVoiceSearchResult : NSObject
- (instancetype)initWithRecognitionResult:(NSString *)result confidence:(double)confidence;
@end

@interface GSKSpeechError : NSError
+ (instancetype)speechErrorForUnableToOpenSession;
+ (instancetype)speechErrorForNetworkTimeout;
+ (instancetype)speechErrorForRecording;
@end

@interface GSKSpeechRecognizerClient : NSObject
- (void)setResults:(NSArray *)results;
- (NSArray *)results;
@end

@interface NSObject (GIPSpeechDelegateCallbacks)
- (void)captureDidStart:(id)client;
- (void)captureDidFinish:(id)client;
- (void)recognitionWasCanceled:(id)client;
- (void)recognitionDidComplete:(id)client;
- (void)recognitionDidFail:(id)client withError:(id)error;
- (NSString *)locale;
@end

static id YTVGetIvarId(id obj, const char *ivarName) {
    if (!obj || !ivarName) return nil;
    Ivar iv = class_getInstanceVariable(object_getClass(obj), ivarName);
    if (!iv) return nil;
    const char *enc = ivar_getTypeEncoding(iv);
    if (!enc || enc[0] != '@') return nil;
    return object_getIvar(obj, iv);
}

static int YTVGetIvarInt(id obj, const char *name) {
    if (!obj || !name) return 0;
    Ivar iv = class_getInstanceVariable(object_getClass(obj), name);
    if (!iv) return 0;
    const uint8_t *base = (const uint8_t *)(__bridge void *)obj;
    return *(const int *)(base + ivar_getOffset(iv));
}

static BOOL YTVGetIvarBool(id obj, const char *name) {
    if (!obj || !name) return NO;
    Ivar iv = class_getInstanceVariable(object_getClass(obj), name);
    if (!iv) return NO;
    const uint8_t *base = (const uint8_t *)(__bridge void *)obj;
    return (*(const char *)(base + ivar_getOffset(iv))) != 0;
}

static void YTVSetIvarChar(id obj, const char *name, char val) {
    if (!obj || !name) return;
    Ivar iv = class_getInstanceVariable(object_getClass(obj), name);
    if (!iv) return;
    uint8_t *base = (uint8_t *)(__bridge void *)obj;
    *(char *)(base + ivar_getOffset(iv)) = val;
}

static BOOL YTVIsMLPlayingOrBuffering(id ml, AVPlayer *avp) {
    if (!ml) return NO;
    if ([avp isKindOfClass:[AVPlayer class]] && avp.rate > 0.01f) return YES;
    if (YTVGetIvarBool(ml, "_manuallyPaused")) return NO;
    int st = YTVGetIvarInt(ml, "_state");
    if (st == 4 || st == 7) return NO;
    if (st == 3 || st == 5 || st == 6 || YTVGetIvarBool(ml, "_pendingPlay")) return YES;
    return NO;
}

static BOOL gYTVAppResigning = NO;
static CFAbsoluteTime gYTVResignWindowUntil = 0.0;
static NSInteger gYTVManualPauseDepth = 0;
static NSInteger gYTVSuppressResignPause = 0;
static NSInteger gYTVDestroyingPlayer = 0;
static BOOL gYTVScrubShouldResume = NO;
static CFAbsoluteTime gYTVScrubWindowUntil = 0.0;
static NSInteger gYTVSeekSeq = 0;
static BOOL gYTVNowPlayingLastPlaying = NO;

static double YTVObjCallDouble(id obj, SEL sel);
static id YTVFindWatchVCFromPlayerVC(id pvc);
static void YTVUpdateNowPlayingInfo(id pvcHint, BOOL force, int playingHint);
static BOOL YTVHandleWatchDidPressNextFallback(id watchVC, id oldWS, NSString *curVid, BOOL allowForwardHistory, NSString *tag);
static BOOL YTVHandleWatchDidPressPreviousFallback(id watchVC, id oldWS, NSString *curVid);
static BOOL YTVHandleWatchDidPressPreviousFallback(id watchVC, id oldWS, NSString *curVid);

static void YTVLog(NSString *fmt, ...) {
    va_list args;
    va_start(args, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:args];
    va_end(args);
    NSLog(@"[YTVoiceFix] %@", msg);
    NSString *logPath = [NSTemporaryDirectory() stringByAppendingPathComponent:@"yt_voice.log"];
    NSString *line = [NSString stringWithFormat:@"%@ %@\n", [NSDate date], msg];
    NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
    if (!data) return;
    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:logPath];
    if (!fh) {
        [data writeToFile:logPath atomically:YES];
    } else {
        unsigned long long sz = [fh seekToEndOfFile];
        if (sz > 65536) {
            [fh closeFile];
            [data writeToFile:logPath atomically:YES];
        } else {
            [fh writeData:data];
            [fh closeFile];
        }
    }
}

// Extract raw 16-bit PCM payload from a RIFF WAV file (handles FLLR/junk chunks)
static NSData *YTVExtractPCMFromWAV(NSData *wavData) {
    if (!wavData || wavData.length < 44) return nil;
    const uint8_t *bytes = (const uint8_t *)wavData.bytes;
    NSUInteger len = wavData.length;
    if (memcmp(bytes, "RIFF", 4) != 0 || memcmp(bytes + 8, "WAVE", 4) != 0) {
        return nil;
    }
    NSUInteger pos = 12;
    while (pos + 8 <= len) {
        uint32_t chunkSize = 0;
        memcpy(&chunkSize, bytes + pos + 4, 4);
        if (memcmp(bytes + pos, "data", 4) == 0) {
            NSUInteger start = pos + 8;
            NSUInteger avail = (start < len) ? (len - start) : 0;
            NSUInteger take = (chunkSize > 0 && chunkSize < avail) ? chunkSize : avail;
            if (take == 0) return nil;
            return [NSData dataWithBytes:(bytes + start) length:take];
        }
        NSUInteger step = 8 + (NSUInteger)chunkSize + (chunkSize & 1);
        if (step < 8 || pos + step > len) break;
        pos += step;
    }
    return nil;
}

// Clean 16kHz 16-bit mono PCM: preserve leading syllables, suppress sub-85Hz rumble, normalize softly
static NSData *YTVCleanAndTrimPCM(NSData *pcmData, NSTimeInterval firstSpeech, NSTimeInterval lastSpeech, BOOL hasSpeech) {
    if (!pcmData || pcmData.length < 3200) return pcmData;
    const int16_t *src = (const int16_t *)pcmData.bytes;
    NSUInteger totalSamples = pcmData.length / sizeof(int16_t);
    if (totalSamples < 1600) return pcmData;

    NSUInteger startSample = 0;
    NSUInteger endSample = totalSamples;
    if (hasSpeech && firstSpeech >= 0.0 && lastSpeech >= firstSpeech) {
        // Preserve immediate voice onset while trimming out the ~0.22s speak_now speaker chime.
        double sSec;
        if (firstSpeech <= 0.45) {
            sSec = 0.16;
        } else if (firstSpeech <= 0.65) {
            sSec = 0.24;
        } else {
            sSec = fmax(0.24, firstSpeech - 0.40);
        }
        double maxSec = (double)totalSamples / 16000.0;
        if (sSec > maxSec - 0.2) sSec = 0.0;
        double eSec = lastSpeech + 0.40;
        if (eSec > maxSec) eSec = maxSec;
        NSUInteger candStart = (NSUInteger)(sSec * 16000.0);
        NSUInteger candEnd = (NSUInteger)(eSec * 16000.0);
        if (candEnd <= totalSamples && candEnd > candStart + 1600) {
            startSample = candStart;
            endSample = candEnd;
        }
    }

    NSUInteger outSamples = endSample - startSample;
    float *hp = (float *)malloc(outSamples * sizeof(float));
    if (!hp) {
        return [NSData dataWithBytes:(src + startSample) length:outSamples * sizeof(int16_t)];
    }

    // Gentle 1st-order DC + ~85Hz high-pass filter (alpha = 0.968 @ 16kHz)
    float prevX = (float)src[startSample];
    float prevY = 0.0f;
    float peakAbs = 0.0f;
    const float alpha = 0.968f;
    for (NSUInteger i = 0; i < outSamples; i++) {
        float x = (float)src[startSample + i];
        float y = alpha * (prevY + x - prevX);
        prevX = x;
        prevY = y;
        hp[i] = y;
        float a = fabsf(y);
        if (a > peakAbs) peakAbs = a;
    }

    float gain = 1.0f;
    if (peakAbs > 350.0f && peakAbs < 11000.0f) {
        gain = fminf(2.6f, 18000.0f / peakAbs);
    } else if (peakAbs > 30000.0f) {
        gain = 29500.0f / peakAbs;
    }

    NSMutableData *outData = [NSMutableData dataWithLength:outSamples * sizeof(int16_t)];
    int16_t *dst = (int16_t *)outData.mutableBytes;
    const NSUInteger fadeLen = (outSamples > 160) ? 32 : 0;
    for (NSUInteger i = 0; i < outSamples; i++) {
        float v = hp[i] * gain;
        if (fadeLen > 0) {
            if (i < fadeLen) {
                v *= (float)i / (float)fadeLen;
            } else if (i >= outSamples - fadeLen) {
                v *= (float)(outSamples - 1 - i) / (float)fadeLen;
            }
        }
        if (v > 32767.0f) v = 32767.0f;
        if (v < -32767.0f) v = -32767.0f;
        dst[i] = (int16_t)lrintf(v);
    }
    free(hp);
    return outData;
}

typedef NS_ENUM(NSInteger, YTVState) {
    YTVStateIdle = 0,
    YTVStateCapturing = 1,
    YTVStateRecognizing = 2,
};

typedef struct {
    BOOL hasHeardSpeech;
    BOOL hasInitFloor;
    float noiseFloorDb;
    float peakSpeechDb;
    double firstSpeechTime;
    double lastSpeechTime;
    double pendingSpeechTime;
    double silenceDuration;
    NSInteger speechFrames;
    NSInteger consecutiveVoiced;
    float hpPrevX;
    float hpPrevY;
} YTVVadState;

static void YTVVadInit(YTVVadState *st) {
    memset(st, 0, sizeof(*st));
    st->noiseFloorDb = -52.0f;
    st->peakSpeechDb = -35.0f;
    st->firstSpeechTime = -1.0;
    st->pendingSpeechTime = -1.0;
}

static const char *YTVVadProcessSamples(YTVVadState *st, const int16_t *samples, int count,
                                        double frameStartSec, double dt, float *outNormLevel,
                                        float *outHpDb, float *outPkDb) {
    if (!samples || count <= 0 || dt <= 0.0) return NULL;

    double sumSq = 0.0;
    int16_t peakAbs = 0;
    float px = st->hpPrevX;
    float py = st->hpPrevY;
    const float alpha = 0.945f; // ~145Hz high-pass @ 16kHz suppresses fan/table rumble & tap thumps
    for (int i = 0; i < count; i++) {
        float x = (float)samples[i];
        float y = alpha * (py + x - px);
        px = x;
        py = y;
        float ay = fabsf(y);
        if (ay > (float)peakAbs) peakAbs = (int16_t)ay;
        sumSq += (double)y * (double)y;
    }
    st->hpPrevX = px;
    st->hpPrevY = py;

    double rms = sqrt(sumSq / (double)count);
    float hpRmsDb = (rms > 0.5) ? (float)(20.0 * log10(rms / 32768.0)) : -85.0f;
    float hpPeakDb = (peakAbs > 1) ? (float)(20.0 * log10((double)peakAbs / 32768.0)) : -85.0f;
    if (outHpDb) *outHpDb = hpRmsDb;
    if (outPkDb) *outPkDb = hpPeakDb;

    float norm = (hpRmsDb + 54.0f) / 42.0f;
    if (norm < 0.02f) norm = 0.02f;
    if (norm > 1.0f) norm = 1.0f;
    if (outNormLevel) *outNormLevel = norm;

    // Ignore the ~0.22s speaker chime ("tích") right after mic tap so it cannot inflate noise floor or trigger VAD early.
    if (!st->hasHeardSpeech && frameStartSec < 0.28) {
        return NULL;
    }

    if (!st->hasInitFloor) {
        st->hasInitFloor = YES;
        float seed = hpRmsDb;
        if (seed < -64.0f) seed = -64.0f;
        if (seed > -38.0f) seed = -38.0f;
        st->noiseFloorDb = seed;
    }

    float onsetThresh = fmaxf(-50.0f, st->noiseFloorDb + 6.5f);
    float strongThresh = fmaxf(-42.0f, st->noiseFloorDb + 9.0f);
    float holdThresh = fmaxf(st->noiseFloorDb + 4.8f, fminf(-39.0f, st->peakSpeechDb - 24.0f));
    double elapsed = frameStartSec + dt;

    if (!st->hasHeardSpeech) {
        BOOL strongTick = (hpRmsDb > strongThresh);
        BOOL voicedTick = (hpRmsDb > onsetThresh) || (hpPeakDb > fmaxf(-24.0f, st->noiseFloorDb + 12.0f) && hpRmsDb > st->noiseFloorDb + 3.0f);

        if (!voicedTick) {
            float clamped = fmaxf(-64.0f, fminf(-25.0f, hpRmsDb));
            if (clamped < st->noiseFloorDb) {
                st->noiseFloorDb = st->noiseFloorDb * 0.65f + clamped * 0.35f;
            } else {
                st->noiseFloorDb = st->noiseFloorDb * 0.88f + fminf(clamped, st->noiseFloorDb + 8.0f) * 0.12f;
            }
            st->consecutiveVoiced = 0;
            st->pendingSpeechTime = -1.0;
        } else {
            if (st->consecutiveVoiced == 0) st->pendingSpeechTime = frameStartSec;
            st->consecutiveVoiced++;
            if (st->consecutiveVoiced >= 3 || (strongTick && st->consecutiveVoiced >= 2)) {
                st->hasHeardSpeech = YES;
                st->firstSpeechTime = (st->pendingSpeechTime <= 0.45) ? 0.0 : (st->pendingSpeechTime - 0.15);
                st->lastSpeechTime = elapsed;
                st->speechFrames = st->consecutiveVoiced;
                st->peakSpeechDb = hpRmsDb;
                st->silenceDuration = 0.0;
                YTVLog(@"Speech onset at %.2fs (hp=%.1f pk=%.1f floor=%.1f)", elapsed, hpRmsDb, hpPeakDb, st->noiseFloorDb);
            }
        }
    } else {
        BOOL isStrong = (hpRmsDb > st->noiseFloorDb + 8.0f);
        BOOL isHeld = (hpRmsDb > holdThresh) || (hpPeakDb > fmaxf(-24.0f, st->noiseFloorDb + 11.0f) && hpRmsDb > holdThresh - 2.5f);

        if (isHeld) {
            st->consecutiveVoiced++;
            st->speechFrames++;
            st->lastSpeechTime = elapsed;
            if (hpRmsDb > st->peakSpeechDb) {
                st->peakSpeechDb = hpRmsDb;
            } else {
                st->peakSpeechDb = st->peakSpeechDb * 0.992f + hpRmsDb * 0.008f;
            }
            if (isStrong || st->consecutiveVoiced >= 2 || st->silenceDuration < 0.20) {
                st->silenceDuration = 0.0;
            }
        } else {
            st->consecutiveVoiced = 0;
            st->silenceDuration += dt;
            if (st->silenceDuration >= 0.16 && hpRmsDb < st->peakSpeechDb - 10.0f) {
                float clamped = fmaxf(-64.0f, fminf(-25.0f, hpRmsDb));
                if (clamped < st->noiseFloorDb) {
                    st->noiseFloorDb = st->noiseFloorDb * 0.72f + clamped * 0.28f;
                } else if (clamped < st->noiseFloorDb + 4.0f) {
                    st->noiseFloorDb = st->noiseFloorDb * 0.96f + clamped * 0.04f;
                }
            }
        }
    }

    if (st->hasHeardSpeech && st->speechFrames >= 6 && st->silenceDuration >= 1.15) {
        return "end_of_speech";
    }
    if (st->hasHeardSpeech && st->speechFrames >= 3 && st->silenceDuration >= 1.35) {
        return "short_phrase_cutoff";
    }
    if (!st->hasHeardSpeech && elapsed >= 5.0) {
        return "no_speech_timeout";
    }
    if (elapsed >= 14.0) {
        return "max_limit";
    }
    return NULL;
}

@interface YTVoiceSession : NSObject
@property (atomic, assign) YTVState state;
@property (nonatomic, weak) id client;
@property (nonatomic, weak) id delegate;
@property (nonatomic, strong) AVAudioRecorder *recorder;
@property (nonatomic, strong) NSTimer *meterTimer;
@property (nonatomic, strong) NSURLSessionDataTask *uploadTask;
@property (nonatomic, strong) NSURL *wavURL;
@property (nonatomic, strong) NSArray *lastResults;
@property (nonatomic, assign) NSTimeInterval captureStartWall;
@property (nonatomic, assign) NSTimeInterval lastTickWall;
@property (nonatomic, assign) NSTimeInterval elapsed;
@property (nonatomic, assign) NSTimeInterval silenceDuration;
@property (nonatomic, assign) NSTimeInterval pendingSpeechTime;
@property (nonatomic, assign) NSTimeInterval firstSpeechTime;
@property (nonatomic, assign) NSTimeInterval lastSpeechTime;
@property (nonatomic, assign) float noiseFloorDb;
@property (nonatomic, assign) float peakSpeechAvgDb;
@property (nonatomic, assign) NSInteger floorSamples;
@property (nonatomic, assign) NSInteger speechFrames;
@property (nonatomic, assign) NSInteger consecutiveVoiced;
@property (nonatomic, assign) BOOL hasHeardSpeech;
@property (atomic, assign) float smoothedLevel;
@property (nonatomic, copy) NSString *languageCode;
@property (atomic, assign) BOOL canceled;
@property (atomic, assign) NSInteger captureToken;
@property (atomic, assign) AudioQueueRef audioQueue;
@property (atomic, assign) BOOL aqStopping;
@property (atomic, assign) NSInteger aqFramesReceived;
@property (nonatomic, strong) NSMutableData *pcmBuffer;
@property (nonatomic, assign) YTVVadState vadState;
- (void)handleAudioQueueBuffer:(AudioQueueBufferRef)inBuffer queue:(AudioQueueRef)inAQ;
- (void)stopCaptureAndRecognize;
@end

static void YTVWarmAudioSessionForRecord(BOOL forceActive) {
    AVAudioSession *audioSession = [AVAudioSession sharedInstance];
    AVAudioSessionCategoryOptions wantOpts = (AVAudioSessionCategoryOptionDefaultToSpeaker | AVAudioSessionCategoryOptionAllowBluetooth);
    BOOL needCat = ![audioSession.category isEqualToString:AVAudioSessionCategoryPlayAndRecord] || ((audioSession.categoryOptions & wantOpts) != wantOpts);
    if (needCat) {
        NSError *sessErr = nil;
        [audioSession setCategory:AVAudioSessionCategoryPlayAndRecord
                      withOptions:wantOpts
                            error:&sessErr];
        if (sessErr) {
            YTVLog(@"AVAudioSession setCategory error: %@", sessErr);
        }
    }
    if (![audioSession.mode isEqualToString:AVAudioSessionModeDefault]) {
        NSError *modeErr = nil;
        if (![audioSession setMode:AVAudioSessionModeDefault error:&modeErr] && modeErr) {
            YTVLog(@"AVAudioSession setMode Default error: %@", modeErr);
        }
    }
    if (forceActive || needCat) {
        NSError *actErr = nil;
        [audioSession setActive:YES error:&actErr];
        if (actErr) {
            YTVLog(@"AVAudioSession setActive error: %@", actErr);
        }
    }
}

static void YTVAudioQueueCallback(void *inUserData, AudioQueueRef inAQ, AudioQueueBufferRef inBuffer,
                                  const AudioTimeStamp *inStartTime, UInt32 inNumPackets,
                                  const AudioStreamPacketDescription *inPacketDesc) {
    (void)inStartTime; (void)inNumPackets; (void)inPacketDesc;
    YTVoiceSession *sess = (__bridge YTVoiceSession *)inUserData;
    if (!sess) return;
    [sess handleAudioQueueBuffer:inBuffer queue:inAQ];
}

static id YTVFindActivePlayerVC(void);
static id YTVFindActiveWatchVC(void);
static BOOL YTVShouldAllowBackgroundPlayback(void);
static BOOL YTVIsAppInBackground(void);
static void YTVEnsurePlaybackAudioSession(void);

@implementation YTVoiceSession

- (void)dealloc {
    [self cleanupAudioAndNetwork];
}

- (void)restorePlaybackAudioSession {
    AVAudioSession *audioSession = [AVAudioSession sharedInstance];
    if (!audioSession) return;
    [audioSession setCategory:AVAudioSessionCategoryPlayback error:nil];
    [audioSession setMode:AVAudioSessionModeDefault error:nil];
    if (YTVFindActivePlayerVC() || !YTVIsAppInBackground()) {
        [audioSession setActive:YES error:nil];
    }
}

- (void)teardownAudioQueue {
    AudioQueueRef aq = NULL;
    @synchronized(self) {
        self.aqStopping = YES;
        aq = self.audioQueue;
        self.audioQueue = NULL;
    }
    if (aq) {
        AudioQueueStop(aq, true);
        AudioQueueDispose(aq, true);
    }
}

- (void)cleanupAudioAndNetwork {
    self.captureToken++;
    if (self.meterTimer) {
        [self.meterTimer invalidate];
        self.meterTimer = nil;
    }
    [self teardownAudioQueue];
    if (self.recorder) {
        if (self.recorder.isRecording) {
            [self.recorder stop];
        }
        self.recorder = nil;
    }
    if (self.uploadTask) {
        [self.uploadTask cancel];
        self.uploadTask = nil;
    }
}

- (void)handleAudioQueueBuffer:(AudioQueueBufferRef)inBuffer queue:(AudioQueueRef)inAQ {
    if (!inBuffer || !inAQ) return;
    const char *cutoffReason = NULL;
    NSInteger tok = 0;
    BOOL shouldRequeue = NO;

    @synchronized(self) {
        if (self.aqStopping || inAQ != self.audioQueue || self.state != YTVStateCapturing) {
            return;
        }
        tok = self.captureToken;
        UInt32 byteLen = inBuffer->mAudioDataByteSize;
        int sampleCount = (int)(byteLen / sizeof(int16_t));
        if (sampleCount > 0 && inBuffer->mAudioData) {
            if (!self.pcmBuffer) {
                self.pcmBuffer = [NSMutableData dataWithCapacity:32000 * 6];
            }
            double frameStartSec = (double)(self.pcmBuffer.length / sizeof(int16_t)) / 16000.0;
            double dt = (double)sampleCount / 16000.0;
            [self.pcmBuffer appendBytes:inBuffer->mAudioData length:byteLen];
            self.aqFramesReceived++;

            float norm = 0.02f;
            float hpDb = -60.0f;
            float pkDb = -60.0f;
            YTVVadState vst = self.vadState;
            cutoffReason = YTVVadProcessSamples(&vst, (const int16_t *)inBuffer->mAudioData, sampleCount,
                                                frameStartSec, dt, &norm, &hpDb, &pkDb);
            self.vadState = vst;
            self.smoothedLevel = self.smoothedLevel * 0.40f + norm * 0.60f;
            self.hasHeardSpeech = vst.hasHeardSpeech;
            self.firstSpeechTime = vst.firstSpeechTime;
            self.lastSpeechTime = vst.lastSpeechTime;
            self.elapsed = frameStartSec + dt;
            if (cutoffReason != NULL) {
                YTVLog(@"AQ cutoff '%s' at %.2fs (sil=%.2fs frames=%ld floor=%.1f peak=%.1f)",
                       cutoffReason, self.elapsed, vst.silenceDuration, (long)vst.speechFrames,
                       vst.noiseFloorDb, vst.peakSpeechDb);
            }
        }
        shouldRequeue = (!self.aqStopping && cutoffReason == NULL);
    }

    if (shouldRequeue) {
        AudioQueueEnqueueBuffer(inAQ, inBuffer, 0, NULL);
    } else if (cutoffReason != NULL) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self.state == YTVStateCapturing && self.captureToken == tok) {
                [self stopCaptureAndRecognize];
            }
        });
    }
}

- (NSString *)resolveLanguageFromDelegate:(id)delegate {
    NSString *cand = nil;
    if ([delegate respondsToSelector:@selector(locale)]) {
        cand = [delegate locale];
    }
    if (!cand || cand.length == 0) {
        cand = [[NSLocale preferredLanguages] firstObject];
    }
    if (!cand || cand.length == 0) {
        cand = @"vi-VN";
    }
    cand = [cand stringByReplacingOccurrencesOfString:@"_" withString:@"-"];
    if ([cand.lowercaseString hasPrefix:@"vi"]) {
        return @"vi-VN";
    }
    return cand;
}

- (BOOL)startAVAudioRecorderFallbackWithToken:(NSInteger)tok {
    NSString *wavPath = [NSTemporaryDirectory() stringByAppendingPathComponent:@"yt_voice_capture.wav"];
    [[NSFileManager defaultManager] removeItemAtPath:wavPath error:nil];
    self.wavURL = [NSURL fileURLWithPath:wavPath];

    NSDictionary *settings = @{
        AVFormatIDKey: @(kAudioFormatLinearPCM),
        AVSampleRateKey: @16000.0,
        AVNumberOfChannelsKey: @1,
        AVLinearPCMBitDepthKey: @16,
        AVLinearPCMIsBigEndianKey: @NO,
        AVLinearPCMIsFloatKey: @NO,
        AVEncoderAudioQualityKey: @(AVAudioQualityHigh)
    };

    NSError *recErr = nil;
    AVAudioRecorder *rec = [[AVAudioRecorder alloc] initWithURL:self.wavURL settings:settings error:&recErr];
    if (!rec || recErr) {
        YTVLog(@"AVAudioRecorder fallback init failed: %@", recErr);
        return NO;
    }
    rec.meteringEnabled = YES;
    if (![rec prepareToRecord] || ![rec record]) {
        YTVLog(@"AVAudioRecorder fallback record failed");
        return NO;
    }

    self.recorder = rec;
    self.captureStartWall = CFAbsoluteTimeGetCurrent();
    self.lastTickWall = self.captureStartWall;
    self.noiseFloorDb = -52.0f;
    self.floorSamples = 0;

    NSTimer *tm = [NSTimer timerWithTimeInterval:0.04 target:self selector:@selector(onMeterTick:) userInfo:@(tok) repeats:YES];
    [[NSRunLoop mainRunLoop] addTimer:tm forMode:NSRunLoopCommonModes];
    self.meterTimer = tm;
    YTVLog(@"Capture fallback started via AVAudioRecorder (lang=%@)", self.languageCode);
    return YES;
}

- (void)startCaptureWithClient:(id)client delegate:(id)delegate {
    dispatch_block_t startBlock = ^{
        [self cleanupAudioAndNetwork];
        NSInteger tok = ++self.captureToken;
        self.client = client;
        self.delegate = delegate;
        self.lastResults = nil;
        self.canceled = NO;
        self.captureStartWall = CFAbsoluteTimeGetCurrent();
        self.lastTickWall = self.captureStartWall;
        self.elapsed = 0;
        self.silenceDuration = 0;
        self.pendingSpeechTime = -1.0;
        self.firstSpeechTime = -1.0;
        self.lastSpeechTime = 0.0;
        self.noiseFloorDb = -52.0f;
        self.peakSpeechAvgDb = -35.0f;
        self.floorSamples = 0;
        self.speechFrames = 0;
        self.consecutiveVoiced = 0;
        self.hasHeardSpeech = NO;
        self.smoothedLevel = 0.05f;
        self.aqFramesReceived = 0;
        self.aqStopping = NO;
        self.pcmBuffer = [NSMutableData dataWithCapacity:32000 * 6];
        YTVVadState vst;
        YTVVadInit(&vst);
        self.vadState = vst;
        self.languageCode = [self resolveLanguageFromDelegate:delegate];

        YTVWarmAudioSessionForRecord(NO);

        AudioStreamBasicDescription fmt = {0};
        fmt.mSampleRate = 16000.0;
        fmt.mFormatID = kAudioFormatLinearPCM;
        fmt.mFormatFlags = kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked;
        fmt.mBytesPerPacket = 2;
        fmt.mFramesPerPacket = 1;
        fmt.mBytesPerFrame = 2;
        fmt.mChannelsPerFrame = 1;
        fmt.mBitsPerChannel = 16;

        AudioQueueRef aq = NULL;
        OSStatus aqSt = AudioQueueNewInput(&fmt, YTVAudioQueueCallback, (__bridge void *)self, NULL, NULL, 0, &aq);
        BOOL aqStarted = NO;
        if (aqSt == noErr && aq) {
            for (int i = 0; i < 4; i++) {
                AudioQueueBufferRef buf = NULL;
                if (AudioQueueAllocateBuffer(aq, 1280, &buf) == noErr && buf) {
                    AudioQueueEnqueueBuffer(aq, buf, 0, NULL);
                }
            }
            @synchronized(self) {
                self.audioQueue = aq;
            }
            aqSt = AudioQueueStart(aq, NULL);
            if (aqSt == noErr) {
                aqStarted = YES;
                YTVLog(@"Capture started via AudioQueue (lang=%@, 40ms frames)", self.languageCode);
            } else {
                YTVLog(@"AudioQueueStart failed st=%d, tearing down for fallback", (int)aqSt);
                [self teardownAudioQueue];
            }
        } else {
            YTVLog(@"AudioQueueNewInput failed st=%d, falling back", (int)aqSt);
        }

        if (!aqStarted) {
            if (![self startAVAudioRecorderFallbackWithToken:tok]) {
                [self restorePlaybackAudioSession];
                self.state = YTVStateIdle;
                id err = [NSClassFromString(@"GSKSpeechError") speechErrorForRecording];
                if ([delegate respondsToSelector:@selector(recognitionDidFail:withError:)]) {
                    [delegate recognitionDidFail:client withError:err];
                }
                return;
            }
        }

        self.state = YTVStateCapturing;
        if ([delegate respondsToSelector:@selector(captureDidStart:)]) {
            [delegate captureDidStart:client];
        }

        if (aqStarted) {
            // Watchdog: if AudioQueue fails to yield PCM buffers in 0.6s, switch to AVAudioRecorder fallback;
            // also enforce hard 14.5s wall-clock ceiling so capture can never hang.
            __weak YTVoiceSession *weakSelf = self;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.65 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                YTVoiceSession *s = weakSelf;
                if (!s || s.state != YTVStateCapturing || s.captureToken != tok) return;
                if (s.aqFramesReceived == 0 && s.audioQueue) {
                    YTVLog(@"AudioQueue yielded 0 frames after 0.65s -> switching to AVAudioRecorder fallback");
                    [s teardownAudioQueue];
                    if (![s startAVAudioRecorderFallbackWithToken:tok]) {
                        [s stopCaptureAndRecognize];
                    }
                }
            });
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(14.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                YTVoiceSession *s = weakSelf;
                if (s && s.state == YTVStateCapturing && s.captureToken == tok) {
                    YTVLog(@"Wall-clock hard max ceiling hit at %.2fs", CFAbsoluteTimeGetCurrent() - s.captureStartWall);
                    [s stopCaptureAndRecognize];
                }
            });
        }
    };
    if ([NSThread isMainThread]) {
        startBlock();
    } else {
        dispatch_async(dispatch_get_main_queue(), startBlock);
    }
}

- (void)onMeterTick:(NSTimer *)timer {
    NSInteger expectedTok = [timer.userInfo isKindOfClass:[NSNumber class]] ? [timer.userInfo integerValue] : self.captureToken;
    if (self.state != YTVStateCapturing || !self.recorder || expectedTok != self.captureToken) {
        [timer invalidate];
        if (self.meterTimer == timer) self.meterTimer = nil;
        return;
    }

    double now = CFAbsoluteTimeGetCurrent();
    double dt = now - self.lastTickWall;
    if (dt < 0.005) dt = 0.005;
    if (dt > 0.5) dt = 0.5;
    self.lastTickWall = now;
    self.elapsed = now - self.captureStartWall;

    [self.recorder updateMeters];
    float avgDb = [self.recorder averagePowerForChannel:0];
    float peakDb = [self.recorder peakPowerForChannel:0];

    float norm = (avgDb + 52.0f) / 42.0f;
    if (norm < 0.02f) norm = 0.02f;
    if (norm > 1.0f) norm = 1.0f;
    self.smoothedLevel = self.smoothedLevel * 0.40f + norm * 0.60f;

    if (self.floorSamples == 0) {
        self.noiseFloorDb = fmaxf(-62.0f, fminf(-28.0f, avgDb));
        self.floorSamples = 1;
    }

    if (!self.hasHeardSpeech) {
        float onsetAvg = fmaxf(-46.0f, self.noiseFloorDb + 6.5f);
        float onsetPeak = fmaxf(-25.0f, self.noiseFloorDb + 10.5f);
        BOOL strongOnset = (avgDb > self.noiseFloorDb + 8.5f && avgDb > -40.0f);
        BOOL tickVoiced = (avgDb > onsetAvg) || (peakDb > onsetPeak && avgDb > self.noiseFloorDb + 3.0f);
        if (tickVoiced) {
            if (self.consecutiveVoiced == 0) {
                self.pendingSpeechTime = fmax(0.0, self.elapsed - dt);
            }
            self.consecutiveVoiced++;
            if (self.consecutiveVoiced >= 3 || (strongOnset && self.consecutiveVoiced >= 2)) {
                self.hasHeardSpeech = YES;
                self.firstSpeechTime = (self.pendingSpeechTime <= 0.45) ? 0.0 : (self.pendingSpeechTime - 0.15);
                self.lastSpeechTime = self.elapsed;
                self.speechFrames = self.consecutiveVoiced;
                self.peakSpeechAvgDb = avgDb;
                self.silenceDuration = 0;
                YTVLog(@"Fallback onset at %.2fs (avg=%.1f peak=%.1f floor=%.1f)", self.elapsed, avgDb, peakDb, self.noiseFloorDb);
            }
        } else {
            float clamped = fmaxf(-62.0f, fminf(-25.0f, avgDb));
            if (clamped < self.noiseFloorDb) {
                self.noiseFloorDb = self.noiseFloorDb * 0.65f + clamped * 0.35f;
            } else {
                self.noiseFloorDb = self.noiseFloorDb * 0.88f + fminf(clamped, self.noiseFloorDb + 8.0f) * 0.12f;
            }
            self.floorSamples++;
            self.consecutiveVoiced = 0;
        }
    } else {
        float holdThresh = fmaxf(self.noiseFloorDb + 4.8f, fminf(-39.0f, self.peakSpeechAvgDb - 24.0f));
        BOOL isStrong = (avgDb > self.noiseFloorDb + 8.0f);
        BOOL isHeld = (avgDb > holdThresh) || (peakDb > fmaxf(-24.0f, self.noiseFloorDb + 11.0f) && avgDb > holdThresh - 2.5f);

        if (isHeld) {
            self.consecutiveVoiced++;
            self.speechFrames++;
            self.lastSpeechTime = self.elapsed;
            if (avgDb > self.peakSpeechAvgDb) {
                self.peakSpeechAvgDb = avgDb;
            } else {
                self.peakSpeechAvgDb = self.peakSpeechAvgDb * 0.992f + avgDb * 0.008f;
            }
            if (isStrong || self.consecutiveVoiced >= 2 || self.silenceDuration < 0.20) {
                self.silenceDuration = 0;
            }
        } else {
            self.consecutiveVoiced = 0;
            self.silenceDuration += dt;
            if (self.silenceDuration >= 0.16 && avgDb < self.peakSpeechAvgDb - 10.0f) {
                float clamped = fmaxf(-62.0f, fminf(-25.0f, avgDb));
                if (clamped < self.noiseFloorDb) {
                    self.noiseFloorDb = self.noiseFloorDb * 0.72f + clamped * 0.28f;
                } else if (clamped < self.noiseFloorDb + 4.0f) {
                    self.noiseFloorDb = self.noiseFloorDb * 0.96f + clamped * 0.04f;
                }
            }
        }
    }

    if (self.hasHeardSpeech && self.speechFrames >= 6 && self.silenceDuration >= 1.15) {
        YTVLog(@"Fallback end-of-speech at %.2fs (sil=%.2fs floor=%.1f peak=%.1f)", self.elapsed, self.silenceDuration, self.noiseFloorDb, self.peakSpeechAvgDb);
        [self stopCaptureAndRecognize];
    } else if (self.hasHeardSpeech && self.speechFrames >= 3 && self.silenceDuration >= 1.35) {
        YTVLog(@"Fallback short-phrase cutoff at %.2fs (sil=%.2fs)", self.elapsed, self.silenceDuration);
        [self stopCaptureAndRecognize];
    } else if (!self.hasHeardSpeech && self.elapsed >= 5.0) {
        YTVLog(@"Fallback no-speech timeout at %.2fs", self.elapsed);
        [self stopCaptureAndRecognize];
    } else if (self.elapsed >= 14.0) {
        YTVLog(@"Fallback max limit reached at %.2fs", self.elapsed);
        [self stopCaptureAndRecognize];
    }
}

- (void)stopCaptureAndRecognize {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.state != YTVStateCapturing) return;

        self.captureToken++;
        if (self.meterTimer) {
            [self.meterTimer invalidate];
            self.meterTimer = nil;
        }
        BOOL usedAQ = (self.audioQueue != NULL || self.aqFramesReceived > 0);
        [self teardownAudioQueue];

        NSData *rawPcm = nil;
        NSUInteger wavLen = 0;
        if (self.recorder) {
            if (self.recorder.isRecording) {
                [self.recorder stop];
            }
            self.recorder = nil;
            NSData *wavData = [NSData dataWithContentsOfURL:self.wavURL];
            wavLen = wavData.length;
            rawPcm = YTVExtractPCMFromWAV(wavData);
            [[NSFileManager defaultManager] removeItemAtURL:self.wavURL error:nil];
        } else if (usedAQ) {
            rawPcm = [self.pcmBuffer copy];
            self.pcmBuffer = nil;
        }
        [self restorePlaybackAudioSession];

        self.state = YTVStateRecognizing;
        self.smoothedLevel = 0.0f;

        id client = self.client;
        id delegate = self.delegate;
        if ([delegate respondsToSelector:@selector(captureDidFinish:)]) {
            [delegate captureDidFinish:client];
        }

        NSData *pcmData = YTVCleanAndTrimPCM(rawPcm, self.firstSpeechTime, self.lastSpeechTime, self.hasHeardSpeech);
        YTVLog(@"src=%s wall=%.2fs WAV=%lu rawPCM=%lu cleanPCM=%lu bytes (%.2fs)",
               usedAQ ? "AudioQueue" : "AVAudioRecorder",
               CFAbsoluteTimeGetCurrent() - self.captureStartWall,
               (unsigned long)wavLen,
               (unsigned long)rawPcm.length,
               (unsigned long)pcmData.length,
               (double)pcmData.length / 32000.0);

        if (!pcmData || pcmData.length < 3200) {
            self.state = YTVStateIdle;
            id err = [[NSClassFromString(@"GSKSpeechError") alloc] initWithDomain:@"kGSKRecognizerErrorDomain" code:0 userInfo:nil];
            if ([delegate respondsToSelector:@selector(recognitionDidFail:withError:)]) {
                [delegate recognitionDidFail:client withError:err];
            }
            return;
        }

        NSString *lang = self.languageCode ?: @"vi-VN";
        NSString *escapedLang = [lang stringByAddingPercentEncodingWithAllowedCharacters:[NSCharacterSet URLQueryAllowedCharacterSet]];
        NSString *urlStr = [NSString stringWithFormat:
            @"https://www.google.com/speech-api/v2/recognize?output=json&lang=%@&client=chromium&pfilter=0&maxresults=5&key=AIzaSyBOti4mM-6x9WDnZIjIeyEU21OpBXqWBgw",
            escapedLang];

        NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:urlStr]];
        req.HTTPMethod = @"POST";
        req.timeoutInterval = 10.0;
        [req setValue:@"audio/l16; rate=16000" forHTTPHeaderField:@"Content-Type"];
        req.HTTPBody = pcmData;

        __weak YTVoiceSession *weakSelf = self;
        NSURLSession *session = [NSURLSession sharedSession];
        self.uploadTask = [session dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
            dispatch_async(dispatch_get_main_queue(), ^{
                YTVoiceSession *strongSelf = weakSelf;
                if (!strongSelf || strongSelf.canceled) return;
                strongSelf.uploadTask = nil;
                strongSelf.state = YTVStateIdle;

                id cli = strongSelf.client;
                id del = strongSelf.delegate;
                NSInteger statusCode = [(NSHTTPURLResponse *)response statusCode];

                if (error || statusCode != 200 || !data) {
                    YTVLog(@"STT HTTP error: status=%ld err=%@", (long)statusCode, error);
                    id gskErr = [NSClassFromString(@"GSKSpeechError") speechErrorForNetworkTimeout];
                    if ([del respondsToSelector:@selector(recognitionDidFail:withError:)]) {
                        [del recognitionDidFail:cli withError:gskErr];
                    }
                    return;
                }

                NSString *body = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
                YTVLog(@"STT raw response: %@", body);

                NSArray *bestAlts = nil;
                BOOL sawFinal = NO;
                for (NSString *line in [body componentsSeparatedByString:@"\n"]) {
                    NSString *trimmed = [line stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
                    if (trimmed.length == 0) continue;
                    NSData *lineData = [trimmed dataUsingEncoding:NSUTF8StringEncoding];
                    NSDictionary *obj = [NSJSONSerialization JSONObjectWithData:lineData options:0 error:nil];
                    if (![obj isKindOfClass:[NSDictionary class]]) continue;
                    NSArray *results = obj[@"result"];
                    if (![results isKindOfClass:[NSArray class]] || results.count == 0) continue;
                    NSDictionary *firstRes = results[0];
                    if (![firstRes isKindOfClass:[NSDictionary class]]) continue;
                    NSArray *alts = firstRes[@"alternative"];
                    if (![alts isKindOfClass:[NSArray class]] || alts.count == 0) continue;
                    BOOL isFinal = [firstRes[@"final"] boolValue];
                    if (isFinal || !sawFinal) {
                        bestAlts = alts;
                        if (isFinal) sawFinal = YES;
                    }
                }

                NSMutableArray *resultObjs = [NSMutableArray array];
                NSString *topTranscript = nil;
                double topConfidence = 0.9;
                for (NSDictionary *alt in bestAlts) {
                    if (![alt isKindOfClass:[NSDictionary class]]) continue;
                    NSString *t = alt[@"transcript"];
                    if (![t isKindOfClass:[NSString class]] || t.length == 0) continue;
                    double conf = [alt[@"confidence"] isKindOfClass:[NSNumber class]] ? [alt[@"confidence"] doubleValue] : 0.85;
                    if (!topTranscript) {
                        topTranscript = t;
                        topConfidence = conf;
                    }
                    GSKVoiceSearchResult *resObj = [(GSKVoiceSearchResult *)[NSClassFromString(@"GSKVoiceSearchResult") alloc] initWithRecognitionResult:t confidence:conf];
                    if (resObj) {
                        [resultObjs addObject:resObj];
                    }
                }

                if (resultObjs.count > 0 && topTranscript.length > 0) {
                    YTVLog(@"STT recognized: '%@' (%.2f, %lu alts)", topTranscript, topConfidence, (unsigned long)resultObjs.count);
                    strongSelf.lastResults = resultObjs;
                    if ([cli respondsToSelector:@selector(setResults:)]) {
                        [cli setResults:resultObjs];
                    }
                    if ([del respondsToSelector:@selector(recognitionDidComplete:)]) {
                        [del recognitionDidComplete:cli];
                    }
                } else {
                    YTVLog(@"STT returned empty transcript");
                    id gskErr = [[NSClassFromString(@"GSKSpeechError") alloc] initWithDomain:@"kGSKRecognizerErrorDomain" code:0 userInfo:nil];
                    if ([del respondsToSelector:@selector(recognitionDidFail:withError:)]) {
                        [del recognitionDidFail:cli withError:gskErr];
                    }
                }
            });
        }];
        [self.uploadTask resume];
    });
}

- (void)cancelAll {
    dispatch_async(dispatch_get_main_queue(), ^{
        self.canceled = YES;
        YTVState prev = self.state;
        AVAudioSession *sess = [AVAudioSession sharedInstance];
        BOOL wasRecCat = (sess && [sess.category isEqualToString:AVAudioSessionCategoryPlayAndRecord]);
        [self cleanupAudioAndNetwork];
        if (prev != YTVStateIdle || wasRecCat) {
            [self restorePlaybackAudioSession];
        }
        [[NSFileManager defaultManager] removeItemAtURL:self.wavURL error:nil];
        self.state = YTVStateIdle;
        self.smoothedLevel = 0.0f;
        YTVLog(@"Canceled (prevState=%ld wasRecCat=%d)", (long)prev, wasRecCat);
        id del = self.delegate;
        id cli = self.client;
        if (prev != YTVStateIdle && [del respondsToSelector:@selector(recognitionWasCanceled:)]) {
            [del recognitionWasCanceled:cli];
        }
    });
}

@end

static const void *kYTVSessionKey = &kYTVSessionKey;

static YTVoiceSession *YTVGetSession(id client) {
    if (!client) return nil;
    YTVoiceSession *s = objc_getAssociatedObject(client, kYTVSessionKey);
    if (!s) {
        s = [[YTVoiceSession alloc] init];
        objc_setAssociatedObject(client, kYTVSessionKey, s, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return s;
}

// Hooks for GSKSpeechRecognizerClient
static id (*orig_initWithSessionConfig)(id, SEL, id) = NULL;
static id hook_initWithSessionConfig(id self, SEL _cmd, id config) {
    if (orig_initWithSessionConfig) {
        self = orig_initWithSessionConfig(self, _cmd, config);
    }
    if (self) {
        YTVGetSession(self);
    }
    return self;
}

static void hook_initializeRecognizerWithConfig(id self, SEL _cmd, id config) {
    YTVGetSession(self);
}

static void hook_resetSessionWithConfig(id self, SEL _cmd, id config) {
    YTVoiceSession *s = YTVGetSession(self);
    [s cleanupAudioAndNetwork];
    s.state = YTVStateIdle;
}

static void hook_closeRecognizer(id self, SEL _cmd) {
    YTVoiceSession *s = objc_getAssociatedObject(self, kYTVSessionKey);
    [s cleanupAudioAndNetwork];
    s.state = YTVStateIdle;
}

static void hook_recognizeWithConfigDelegate(id self, SEL _cmd, id config, id delegate) {
    YTVLog(@"recognizeWithConfig called, delegate=%@", delegate);
    YTVoiceSession *s = YTVGetSession(self);
    [s startCaptureWithClient:self delegate:delegate];
}

static void hook_stopRecognitionWithButtonPress(id self, SEL _cmd, BOOL pressed) {
    YTVLog(@"stopRecognitionWithButtonPress:%d", pressed);
    YTVoiceSession *s = YTVGetSession(self);
    [s stopCaptureAndRecognize];
}

static void hook_cancelRecognition(id self, SEL _cmd) {
    YTVoiceSession *s = YTVGetSession(self);
    [s cancelAll];
}

static NSArray * (*orig_recognitionResults)(id, SEL) = NULL;
static NSArray * hook_recognitionResults(id self, SEL _cmd) {
    YTVoiceSession *s = objc_getAssociatedObject(self, kYTVSessionKey);
    if (s && s.lastResults) {
        return s.lastResults;
    }
    return orig_recognitionResults ? orig_recognitionResults(self, _cmd) : @[];
}

static BOOL hook_isIdle(id self, SEL _cmd) {
    YTVoiceSession *s = YTVGetSession(self);
    return s.state == YTVStateIdle;
}

static BOOL hook_isCapturing(id self, SEL _cmd) {
    YTVoiceSession *s = YTVGetSession(self);
    return s.state == YTVStateCapturing;
}

static BOOL hook_isRecognizing(id self, SEL _cmd) {
    YTVoiceSession *s = YTVGetSession(self);
    return s.state == YTVStateRecognizing;
}

static BOOL hook_isSuspended(id self, SEL _cmd) {
    return NO;
}

static void hook_suspend(id self, SEL _cmd) {}
static void hook_resume(id self, SEL _cmd, BOOL arg) {}

static float hook_audioInputLevel(id self, SEL _cmd) {
    YTVoiceSession *s = objc_getAssociatedObject(self, kYTVSessionKey);
    return s ? s.smoothedLevel : 0.0f;
}

// Ensure GIPAudioController never falsely reports missing microphone
static BOOL (*orig_audioInit)(id, SEL) = NULL;
static BOOL hook_audioInit(id self, SEL _cmd) {
    BOOL ok = orig_audioInit ? orig_audioInit(self, _cmd) : YES;
    YTVLog(@"GIPAudioController audioInit -> %d", ok);
    return YES;
}

static BOOL (*orig_audioInputAvailable)(id, SEL) = NULL;
static BOOL hook_audioInputAvailable(id self, SEL _cmd) {
    BOOL ok = orig_audioInputAvailable ? orig_audioInputAvailable(self, _cmd) : YES;
    YTVLog(@"GIPAudioController audioInputAvailable -> %d", ok);
    return YES;
}

static BOOL (*orig_gip_audioSetInactive)(id, SEL) = NULL;
static BOOL hook_gip_audioSetInactive(id self, SEL _cmd) {
    if (YTVShouldAllowBackgroundPlayback() && YTVFindActivePlayerVC() != nil) {
        YTVLog(@"GIPAudioController audioSessionSetInactive skipped (active player)");
        YTVEnsurePlaybackAudioSession();
        return YES;
    }
    return orig_gip_audioSetInactive ? orig_gip_audioSetInactive(self, _cmd) : YES;
}

// Force YouTube mic button visible even if audio route wasn't initialized yet
static BOOL hook_fastEnoughForWaveform(id self, SEL _cmd) {
    return YES;
}

static void (*orig_gip_start)(id, SEL) = NULL;
static void hook_gip_start(id self, SEL _cmd) {
    if (orig_gip_start) orig_gip_start(self, _cmd);
    YTVWarmAudioSessionForRecord(YES);
    YTVLog(@"GIPSpeechController start (prewarmed audio session)");
}

static void (*orig_gip_beginRecognition)(id, SEL, id) = NULL;
static void hook_gip_beginRecognition(id self, SEL _cmd, id req) {
    YTVWarmAudioSessionForRecord(YES);
    YTVLog(@"GIPSpeechController beginRecognition:%@", req);
    if (orig_gip_beginRecognition) orig_gip_beginRecognition(self, _cmd, req);
}

static void (*orig_gip_reallyBeginRecognition)(id, SEL, unsigned long long) = NULL;
static void hook_gip_reallyBeginRecognition(id self, SEL _cmd, unsigned long long ts) {
    id sr = [self respondsToSelector:@selector(speechRecognizer)]
        ? ((id (*)(id, SEL))objc_msgSend)(self, @selector(speechRecognizer))
        : YTVGetIvarId(self, "speechRecognizer_");
    if (sr && [sr respondsToSelector:@selector(isIdle)] && !((BOOL (*)(id, SEL))objc_msgSend)(sr, @selector(isIdle))) {
        YTVLog(@"GIPSpeechController reallyBeginRecognition:%llu skipped (already active)", ts);
        return;
    }
    YTVLog(@"GIPSpeechController reallyBeginRecognition:%llu", ts);
    if (orig_gip_reallyBeginRecognition) orig_gip_reallyBeginRecognition(self, _cmd, ts);
}

static void (*orig_gip_playSound)(id, SEL, NSString *) = NULL;
static void hook_gip_playSound(id self, SEL _cmd, NSString *soundName) {
    AVAudioSession *sess = [AVAudioSession sharedInstance];
    YTVLog(@"GIPSpeechController playSound:%@ (cat=%@ opts=0x%lx vol=%.2f)",
           soundName, sess.category, (unsigned long)sess.categoryOptions, sess.outputVolume);
    if (orig_gip_playSound) orig_gip_playSound(self, _cmd, soundName);
    if ([soundName isEqualToString:@"speak_now"]) {
        // beginRecognition passes req == nil, so trigger reallyBeginRecognition whenever recognizer is idle
        id sr = [self respondsToSelector:@selector(speechRecognizer)]
            ? ((id (*)(id, SEL))objc_msgSend)(self, @selector(speechRecognizer))
            : YTVGetIvarId(self, "speechRecognizer_");
        BOOL idle = sr ? ((BOOL (*)(id, SEL))objc_msgSend)(sr, @selector(isIdle)) : YES;
        if (idle) {
            YTVLog(@"Instant capture trigger for speak_now (sr=%p)", sr);
            ((void (*)(id, SEL, unsigned long long))objc_msgSend)(self, @selector(reallyBeginRecognition:), 0ULL);
        }
    }
}

static void (*orig_gip_playbackComplete)(id, SEL, id) = NULL;
static void hook_gip_playbackComplete(id self, SEL _cmd, id notif) {
    YTVLog(@"GIPSpeechController audioPlaybackDidComplete:%@",
           [notif respondsToSelector:@selector(userInfo)] ? [notif userInfo] : notif);
    if (orig_gip_playbackComplete) orig_gip_playbackComplete(self, _cmd, notif);
}

static void (*orig_gip_showError)(id, SEL, id) = NULL;
static void hook_gip_showError(id self, SEL _cmd, id err) {
    YTVLog(@"GIPSpeechController showError:%@", err);
    if (orig_gip_showError) orig_gip_showError(self, _cmd, err);
}

__attribute__((constructor))
static void YTVoiceFixInit(void) {
    @autoreleasepool {
        YTVLog(@"Initializing YTVoiceFix...");
        Class gsk = objc_getClass("GSKSpeechRecognizerClient");
        if (gsk) {
            MSHookMessageEx(gsk, @selector(initWithSessionConfig:), (IMP)hook_initWithSessionConfig, (IMP *)&orig_initWithSessionConfig);
            MSHookMessageEx(gsk, @selector(initializeRecognizerWithConfig:), (IMP)hook_initializeRecognizerWithConfig, NULL);
            MSHookMessageEx(gsk, @selector(resetSessionWithConfig:), (IMP)hook_resetSessionWithConfig, NULL);
            MSHookMessageEx(gsk, @selector(closeRecognizer), (IMP)hook_closeRecognizer, NULL);
            MSHookMessageEx(gsk, @selector(recognizeWithConfig:delegate:), (IMP)hook_recognizeWithConfigDelegate, NULL);
            MSHookMessageEx(gsk, @selector(stopRecognitionWithButtonPress:), (IMP)hook_stopRecognitionWithButtonPress, NULL);
            MSHookMessageEx(gsk, @selector(cancelRecognition), (IMP)hook_cancelRecognition, NULL);
            MSHookMessageEx(gsk, @selector(recognitionResults), (IMP)hook_recognitionResults, (IMP *)&orig_recognitionResults);
            MSHookMessageEx(gsk, @selector(isIdle), (IMP)hook_isIdle, NULL);
            MSHookMessageEx(gsk, @selector(isCapturing), (IMP)hook_isCapturing, NULL);
            MSHookMessageEx(gsk, @selector(isRecognizing), (IMP)hook_isRecognizing, NULL);
            MSHookMessageEx(gsk, @selector(isSuspended), (IMP)hook_isSuspended, NULL);
            MSHookMessageEx(gsk, @selector(suspend), (IMP)hook_suspend, NULL);
            MSHookMessageEx(gsk, @selector(resume:), (IMP)hook_resume, NULL);
            MSHookMessageEx(gsk, @selector(audioInputLevel), (IMP)hook_audioInputLevel, NULL);
            YTVLog(@"Hooked GSKSpeechRecognizerClient successfully");
        } else {
            YTVLog(@"ERROR: GSKSpeechRecognizerClient class not found!");
        }

        Class gipAudio = objc_getClass("GIPAudioController");
        if (gipAudio) {
            MSHookMessageEx(gipAudio, @selector(audioInit), (IMP)hook_audioInit, (IMP *)&orig_audioInit);
            MSHookMessageEx(gipAudio, @selector(audioInputAvailable), (IMP)hook_audioInputAvailable, (IMP *)&orig_audioInputAvailable);
            if (class_getInstanceMethod(gipAudio, @selector(audioSessionSetInactive))) {
                MSHookMessageEx(gipAudio, @selector(audioSessionSetInactive), (IMP)hook_gip_audioSetInactive, (IMP *)&orig_gip_audioSetInactive);
            }
        }

        Class gipSpeech = objc_getClass("GIPSpeechController");
        if (gipSpeech) {
            MSHookMessageEx(gipSpeech, @selector(start), (IMP)hook_gip_start, (IMP *)&orig_gip_start);
            MSHookMessageEx(gipSpeech, @selector(fastEnoughForWaveform), (IMP)hook_fastEnoughForWaveform, NULL);
            MSHookMessageEx(gipSpeech, @selector(beginRecognition:), (IMP)hook_gip_beginRecognition, (IMP *)&orig_gip_beginRecognition);
            MSHookMessageEx(gipSpeech, @selector(reallyBeginRecognition:), (IMP)hook_gip_reallyBeginRecognition, (IMP *)&orig_gip_reallyBeginRecognition);
            MSHookMessageEx(gipSpeech, @selector(playSound:), (IMP)hook_gip_playSound, (IMP *)&orig_gip_playSound);
            MSHookMessageEx(gipSpeech, @selector(audioPlaybackDidComplete:), (IMP)hook_gip_playbackComplete, (IMP *)&orig_gip_playbackComplete);
            MSHookMessageEx(gipSpeech, @selector(showError:), (IMP)hook_gip_showError, (IMP *)&orig_gip_showError);
        }
    }
}


// --- Playlist Sanitizer, Pagination & Multi-Singer Spread ---

@interface NSObject (YTVFeedCompat)
- (NSString *)title;
@end

static NSString *YTVExtractContinuationToken(NSDictionary *item) {
    if (![item isKindOfClass:[NSDictionary class]]) return nil;
    NSDictionary *cir = item[@"continuationItemRenderer"];
    if ([cir isKindOfClass:[NSDictionary class]]) {
        id tok = cir[@"continuationEndpoint"][@"continuationCommand"][@"token"];
        if ([tok isKindOfClass:[NSString class]] && [tok length] > 0) return tok;
    }
    NSDictionary *civm = item[@"continuationItemViewModel"];
    if ([civm isKindOfClass:[NSDictionary class]]) {
        id cmd = civm[@"continuationCommand"];
        if ([cmd isKindOfClass:[NSDictionary class]]) {
            id inner = cmd[@"innertubeCommand"];
            if ([inner isKindOfClass:[NSDictionary class]]) {
                id cc = inner[@"continuationCommand"];
                if ([cc isKindOfClass:[NSDictionary class]]) {
                    id tok = cc[@"token"];
                    if ([tok isKindOfClass:[NSString class]] && [tok length] > 0) return tok;
                }
            }
        }
        id ep = civm[@"continuationEndpoint"];
        if ([ep isKindOfClass:[NSDictionary class]]) {
            id cc = ep[@"continuationCommand"];
            if ([cc isKindOfClass:[NSDictionary class]]) {
                id tok = cc[@"token"];
                if ([tok isKindOfClass:[NSString class]] && [tok length] > 0) return tok;
            }
        }
    }
    return nil;
}

static NSDictionary *YTVLockupFromItem(id obj) {
    if (![obj isKindOfClass:[NSDictionary class]]) return nil;
    NSDictionary *dict = (NSDictionary *)obj;
    id lv = dict[@"lockupViewModel"];
    if ([lv isKindOfClass:[NSDictionary class]]) return lv;
    id rich = dict[@"richItemRenderer"];
    if ([rich isKindOfClass:[NSDictionary class]]) {
        id content = rich[@"content"];
        if ([content isKindOfClass:[NSDictionary class]]) {
            id rlv = content[@"lockupViewModel"];
            if ([rlv isKindOfClass:[NSDictionary class]]) return rlv;
        }
    }
    return nil;
}

static NSString *YTVLockupTitle(NSDictionary *lv) {
    if (![lv isKindOfClass:[NSDictionary class]]) return nil;
    id meta = lv[@"metadata"];
    if (![meta isKindOfClass:[NSDictionary class]]) return nil;
    id lmvm = meta[@"lockupMetadataViewModel"];
    if (![lmvm isKindOfClass:[NSDictionary class]]) return nil;
    id titleDict = lmvm[@"title"];
    if (![titleDict isKindOfClass:[NSDictionary class]]) return nil;
    id content = titleDict[@"content"];
    return [content isKindOfClass:[NSString class]] ? (NSString *)content : nil;
}

static NSString *YTVLockupChannel(NSDictionary *lv) {
    if (![lv isKindOfClass:[NSDictionary class]]) return @"";
    id rows = lv[@"metadata"][@"lockupMetadataViewModel"][@"metadata"][@"contentMetadataViewModel"][@"metadataRows"];
    if (![rows isKindOfClass:[NSArray class]] || [rows count] == 0) return @"";
    id firstRow = [rows objectAtIndex:0];
    if (![firstRow isKindOfClass:[NSDictionary class]]) return @"";
    id parts = firstRow[@"metadataParts"];
    if (![parts isKindOfClass:[NSArray class]] || [parts count] == 0) return @"";
    id part0 = [parts objectAtIndex:0];
    if (![part0 isKindOfClass:[NSDictionary class]]) return @"";
    id textDict = part0[@"text"];
    if (![textDict isKindOfClass:[NSDictionary class]]) return @"";
    id ch = textDict[@"content"];
    return [ch isKindOfClass:[NSString class]] ? (NSString *)ch : @"";
}

static BOOL YTVIsUnavailableLockup(NSDictionary *lv) {
    NSString *title = YTVLockupTitle(lv);
    if (!title || [title length] == 0) return YES;
    if ([title isEqualToString:@"[Deleted video]"] ||
        [title isEqualToString:@"[Private video]"] ||
        [title isEqualToString:@"[Video đã bị xóa]"] ||
        [title isEqualToString:@"[Video riêng tư]"]) {
        return YES;
    }
    return NO;
}

static id (*orig_translateFeedItem)(id, SEL, id, id, NSError * __autoreleasing *) = NULL;
static id hook_translateFeedItem(id self, SEL _cmd, id item, id context, NSError * __autoreleasing *error) {
    NSDictionary *lv = YTVLockupFromItem(item);
    if (lv && YTVIsUnavailableLockup(lv)) {
        return nil;
    }
    id res = orig_translateFeedItem ? orig_translateFeedItem(self, _cmd, item, context, error) : nil;
    if (res && [res respondsToSelector:@selector(title)]) {
        NSString *t = [res title];
        if (![t isKindOfClass:[NSString class]] || [t length] == 0) {
            return nil;
        }
    }
    return res;
}

static NSArray *(*orig_extractItemsFromFeed)(id, SEL, id) = NULL;
static NSArray *hook_extractItemsFromFeed(id self, SEL _cmd, id json) {
    NSArray *raw = orig_extractItemsFromFeed ? orig_extractItemsFromFeed(self, _cmd, json) : nil;
    if (![raw isKindOfClass:[NSArray class]] || [raw count] == 0) return raw;

    NSMutableArray *clean = [NSMutableArray arrayWithCapacity:[raw count]];
    NSMutableArray *conts = [NSMutableArray array];
    NSUInteger lockupCount = 0;

    for (id obj in raw) {
        if (![obj isKindOfClass:[NSDictionary class]]) continue;
        NSDictionary *dict = (NSDictionary *)obj;

        if (dict[@"continuationItemRenderer"]) {
            [conts addObject:dict];
            continue;
        }
        NSString *contTok = YTVExtractContinuationToken(dict);
        if (contTok) {
            [conts addObject:@{
                @"continuationItemRenderer": @{
                    @"continuationEndpoint": @{
                        @"continuationCommand": @{ @"token": contTok }
                    }
                }
            }];
            continue;
        }

        NSDictionary *lv = YTVLockupFromItem(dict);
        if (lv) {
            if (YTVIsUnavailableLockup(lv)) {
                continue;
            }
            lockupCount++;
        }
        [clean addObject:dict];
    }

    // Spread multi-channel playlist items round-robin by channel so different singers/channels alternate
    if ([clean count] >= 4 && lockupCount == [clean count]) {
        NSMutableArray *channelOrder = [NSMutableArray array];
        NSMutableDictionary *buckets = [NSMutableDictionary dictionary];
        for (NSDictionary *dict in clean) {
            NSDictionary *lv = YTVLockupFromItem(dict);
            NSString *ch = YTVLockupChannel(lv);
            if ([ch length] == 0) ch = @"__other__";
            NSMutableArray *b = buckets[ch];
            if (!b) {
                b = [NSMutableArray array];
                buckets[ch] = b;
                [channelOrder addObject:ch];
            }
            [b addObject:dict];
        }
        if ([channelOrder count] >= 3) {
            NSMutableArray *spread = [NSMutableArray arrayWithCapacity:[clean count]];
            NSMutableDictionary *cursors = [NSMutableDictionary dictionaryWithCapacity:[channelOrder count]];
            BOOL added = YES;
            while (added) {
                added = NO;
                for (NSString *ch in channelOrder) {
                    NSUInteger idx = [cursors[ch] unsignedIntegerValue];
                    NSArray *b = buckets[ch];
                    if (idx < [b count]) {
                        [spread addObject:b[idx]];
                        cursors[ch] = @(idx + 1);
                        added = YES;
                    }
                }
            }
            clean = spread;
        }
    }

    NSMutableArray *top4 = [NSMutableArray array];
    for (NSUInteger i = 0; i < [clean count] && i < 4; i++) {
        NSDictionary *tlv = YTVLockupFromItem(clean[i]);
        if (tlv) {
            [top4 addObject:[NSString stringWithFormat:@"%@ [%@]", YTVLockupTitle(tlv) ?: @"", YTVLockupChannel(tlv) ?: @""]];
        }
    }
    YTVLog(@"Feed parsed: raw=%lu clean=%lu cont=%lu lockups=%lu top4=%@",
           (unsigned long)[raw count],
           (unsigned long)[clean count],
           (unsigned long)[conts count],
           (unsigned long)lockupCount,
           [top4 componentsJoinedByString:@" || "]);

    if ([conts count] > 0) {
        [clean addObjectsFromArray:conts];
    }
    return clean;
}

// --- Player Stream Rescue (Fixes false "Video da bi xoa" when formats[] is omitted) ---

#include <sys/socket.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <unistd.h>
#include <math.h>

@interface NSObject (YTVPlayerCompat)
- (NSArray *)streams;
+ (id)streamWithURL:(NSURL *)url MIMEType:(NSString *)mime format:(NSInteger)fmt;
+ (id)streamWithURL:(NSURL *)url format:(NSInteger)fmt encrypted:(BOOL)enc precached:(BOOL)pre;
- (id)userAuth;
- (id)authentication;
- (BOOL)isAuthenticated;
- (BOOL)canAuthorize;
- (NSString *)sapisid;
- (BOOL)authorizeNSRequest:(NSMutableURLRequest *)request;
- (BOOL)authorizeRequest:(NSMutableURLRequest *)request;
- (void)authorizeRequest:(NSMutableURLRequest *)request completionHandler:(void (^)(NSError *error))handler;
- (id)deviceAuthorizer;
- (id)challengeSolver;
- (NSString *)mintPOTokenOrColdStart:(NSString *)videoId;
- (int)nsigSignatureTimestamp;
- (NSString *)decipherUrl:(NSString *)url signatureCipher:(NSString *)cipher;
- (void)showPlayerErrorWithMessage:(NSString *)msg;
- (void)makePlayerRequestWithVideoID:(id)videoID responseBlock:(id)respBlock errorBlock:(id)errBlock;
@end

static NSString *gYTVLastPlayerVideoId = nil;
static id gYTVLastUserAuth = nil;
static __weak id gYTVLastGDataService = nil;
static NSString *gYTVLastFailVid = nil;
static NSString *gYTVLastFailStatus = nil;
static NSString *gYTVLastFailReason = nil;
static CFAbsoluteTime gYTVLastFailTs = 0.0;
static CFAbsoluteTime gYTVBotCooldownUntil = 0.0;
static CFAbsoluteTime gYTVLastAuthLogTs = 0.0;
static NSString *gYTVVisitorData = nil;
static CFAbsoluteTime gYTVVisitorDataTs = 0.0;
static NSObject *gYTVPlayerLock = nil;

static void YTVEnsurePlayerLock(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        gYTVPlayerLock = [[NSObject alloc] init];
    });
}

static NSString *YTVGetLastPlayerVideoId(void) {
    YTVEnsurePlayerLock();
    @synchronized (gYTVPlayerLock) {
        return gYTVLastPlayerVideoId;
    }
}

static id YTVCurrentSignedInAuth(void) {
    YTVEnsurePlayerLock();
    id ua = nil;
    @synchronized (gYTVPlayerLock) {
        ua = gYTVLastUserAuth;
    }
    BOOL isAuthFlag = (ua && [ua respondsToSelector:@selector(isAuthenticated)]) ? [ua isAuthenticated] : NO;
    id auth = (ua && [ua respondsToSelector:@selector(authentication)]) ? [ua authentication] : nil;
    BOOL canAuth = (auth && [auth respondsToSelector:@selector(canAuthorize)]) ? [auth canAuthorize] : NO;
    BOOL hasNSReq = (auth && [auth respondsToSelector:@selector(authorizeNSRequest:)]);
    BOOL hasSyncReq = (auth && [auth respondsToSelector:@selector(authorizeRequest:)]);
    BOOL hasReqHandler = (auth && [auth respondsToSelector:@selector(authorizeRequest:completionHandler:)]);
    NSString *sap = (auth && [auth respondsToSelector:@selector(sapisid)]) ? [auth sapisid] : nil;
    BOOL hasSap = ([sap isKindOfClass:[NSString class]] && [sap length] > 0);

    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if ((now - gYTVLastAuthLogTs) > 10.0) {
        gYTVLastAuthLogTs = now;
        NSArray *ytCookies = [[NSHTTPCookieStorage sharedHTTPCookieStorage] cookiesForURL:[NSURL URLWithString:@"https://www.youtube.com/"]];
        YTVLog(@"AuthState ua=%@ isAuth=%d auth=%@ canAuth=%d nsReq=%d syncReq=%d reqH=%d hasSap=%d ytCookies=%lu",
               ua ? NSStringFromClass([ua class]) : @"(nil)",
               isAuthFlag,
               auth ? NSStringFromClass([auth class]) : @"(nil)",
               canAuth, hasNSReq, hasSyncReq, hasReqHandler, hasSap,
               (unsigned long)[ytCookies count]);
    }

    if (!auth || (!hasNSReq && !hasSyncReq && !hasReqHandler)) return nil;
    if ([auth respondsToSelector:@selector(sapisid)] && !hasSap && !canAuth) return nil;
    return auth;
}

static void YTVRecordPlayerFailure(NSString *vid, NSString *status, NSString *reason) {
    YTVEnsurePlayerLock();
    @synchronized (gYTVPlayerLock) {
        gYTVLastFailVid = [vid copy];
        gYTVLastFailStatus = [status copy];
        gYTVLastFailReason = [reason copy];
        gYTVLastFailTs = CFAbsoluteTimeGetCurrent();
    }
}

static void YTVResetPlayerFailure(void) {
    YTVEnsurePlayerLock();
    @synchronized (gYTVPlayerLock) {
        gYTVLastFailStatus = nil;
        gYTVLastFailReason = nil;
        gYTVLastFailTs = 0.0;
    }
}

static id (*orig_playerBody)(id, SEL, id, id, id, id) = NULL;
static id hook_playerBody(id self, SEL _cmd, id videoId, id poToken, id signatureTimestamp, id client) {
    if ([videoId isKindOfClass:[NSString class]] && [videoId length] > 0) {
        YTVEnsurePlayerLock();
        @synchronized (gYTVPlayerLock) {
            gYTVLastPlayerVideoId = [videoId copy];
        }
    }
    return orig_playerBody ? orig_playerBody(self, _cmd, videoId, poToken, signatureTimestamp, client) : nil;
}

static NSString *YTVGetVisitorData(void) {
    YTVEnsurePlayerLock();
    @synchronized (gYTVPlayerLock) {
        if (gYTVVisitorData && (CFAbsoluteTimeGetCurrent() - gYTVVisitorDataTs) < 1800.0) {
            return gYTVVisitorData;
        }
    }
    NSURL *url = [NSURL URLWithString:@"https://www.youtube.com/youtubei/v1/visitor_id?prettyPrint=false"];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    req.HTTPMethod = @"POST";
    req.timeoutInterval = 3.0;
    [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    [req setValue:@"Mozilla/5.0" forHTTPHeaderField:@"User-Agent"];
    NSDictionary *body = @{ @"context": @{ @"client": @{ @"clientName": @"WEB", @"clientVersion": @"2.20260301.00.00" } } };
    req.HTTPBody = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
    if (!req.HTTPBody) return nil;

    NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    cfg.timeoutIntervalForRequest = 3.0;
    cfg.timeoutIntervalForResource = 4.0;
    NSURLSession *sess = [NSURLSession sessionWithConfiguration:cfg];
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block NSString *vd = nil;
    [[sess dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        if (data && [data length] > 0) {
            id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
            if ([obj isKindOfClass:[NSDictionary class]]) {
                id rc = obj[@"responseContext"];
                if ([rc isKindOfClass:[NSDictionary class]] && [rc[@"visitorData"] isKindOfClass:[NSString class]]) {
                    vd = rc[@"visitorData"];
                }
            }
        }
        dispatch_semaphore_signal(sem);
    }] resume];
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(4.0 * NSEC_PER_SEC)));
    [sess finishTasksAndInvalidate];

    if ([vd length] > 0) {
        @synchronized (gYTVPlayerLock) {
            gYTVVisitorData = [vd copy];
            gYTVVisitorDataTs = CFAbsoluteTimeGetCurrent();
        }
    }
    return vd;
}

static NSDictionary *YTVFetchPlayerJSONWithAuthEx(NSString *videoId, NSDictionary *clientInfo, NSString *userAgent, id authObj, id solverObj) {
    if (!videoId || [videoId length] == 0 || !clientInfo) return nil;
    NSURL *url = [NSURL URLWithString:@"https://www.youtube.com/youtubei/v1/player?prettyPrint=false"];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    req.HTTPMethod = @"POST";
    req.timeoutInterval = 5.0;
    [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    if (userAgent) [req setValue:userAgent forHTTPHeaderField:@"User-Agent"];
    if (authObj) {
        [req setValue:@"https://www.youtube.com" forHTTPHeaderField:@"Origin"];
        [req setValue:@"https://www.youtube.com/" forHTTPHeaderField:@"Referer"];
        [req setValue:@"0" forHTTPHeaderField:@"X-Goog-AuthUser"];
        if ([authObj respondsToSelector:@selector(authorizeNSRequest:)]) {
            [authObj authorizeNSRequest:req];
        } else if ([authObj respondsToSelector:@selector(authorizeRequest:)]) {
            [authObj authorizeRequest:req];
        } else if ([authObj respondsToSelector:@selector(authorizeRequest:completionHandler:)]) {
            dispatch_semaphore_t authSem = dispatch_semaphore_create(0);
            [authObj authorizeRequest:req completionHandler:^(NSError *aErr) {
                (void)aErr;
                dispatch_semaphore_signal(authSem);
            }];
            dispatch_semaphore_wait(authSem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)));
        }
    }
    NSMutableDictionary *body = [@{
        @"context": @{ @"client": clientInfo },
        @"videoId": videoId,
        @"racyCheckOk": @YES,
        @"contentCheckOk": @YES,
    } mutableCopy];
    if (authObj && solverObj) {
        if ([solverObj respondsToSelector:@selector(nsigSignatureTimestamp)]) {
            int sts = [solverObj nsigSignatureTimestamp];
            if (sts > 0) {
                body[@"playbackContext"] = @{ @"contentPlaybackContext": @{ @"signatureTimestamp": @(sts) } };
            }
        }
        if ([solverObj respondsToSelector:@selector(mintPOTokenOrColdStart:)]) {
            NSString *po = [solverObj mintPOTokenOrColdStart:videoId];
            if ([po isKindOfClass:[NSString class]] && [po length] > 0) {
                body[@"serviceIntegrityDimensions"] = @{ @"poToken": po };
            }
        }
    }
    req.HTTPBody = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
    if (!req.HTTPBody) return nil;

    NSURLSessionConfiguration *cfg = authObj
        ? [NSURLSessionConfiguration defaultSessionConfiguration]
        : [NSURLSessionConfiguration ephemeralSessionConfiguration];
    cfg.timeoutIntervalForRequest = 5.0;
    cfg.timeoutIntervalForResource = 7.0;
    NSURLSession *sess = [NSURLSession sessionWithConfiguration:cfg];
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block NSDictionary *parsed = nil;
    [[sess dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        if (data && [data length] > 0) {
            id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
            if ([obj isKindOfClass:[NSDictionary class]]) {
                parsed = (NSDictionary *)obj;
            }
        }
        dispatch_semaphore_signal(sem);
    }] resume];
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(7.0 * NSEC_PER_SEC)));
    [sess finishTasksAndInvalidate];
    return parsed;
}

static inline uint32_t YTVReadBE32(const uint8_t *p) {
    return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) | ((uint32_t)p[2] << 8) | (uint32_t)p[3];
}
static inline uint64_t YTVReadBE64(const uint8_t *p) {
    return ((uint64_t)YTVReadBE32(p) << 32) | (uint64_t)YTVReadBE32(p + 4);
}

static NSString *YTVExtractCodecString(NSString *mime) {
    if (![mime isKindOfClass:[NSString class]]) return @"";
    NSRange r = [mime rangeOfString:@"codecs=\""];
    if (r.location == NSNotFound) return @"";
    NSString *tail = [mime substringFromIndex:NSMaxRange(r)];
    NSRange q = [tail rangeOfString:@"\""];
    return (q.location == NSNotFound) ? tail : [tail substringToIndex:q.location];
}

static BOOL YTVFormatHasUsableAdaptiveFields(NSDictionary *fmt) {
    if (![fmt isKindOfClass:[NSDictionary class]]) return NO;
    id u = fmt[@"url"];
    id ir = fmt[@"initRange"];
    id xr = fmt[@"indexRange"];
    return ([u isKindOfClass:[NSString class]] && [u length] > 0 &&
            [ir isKindOfClass:[NSDictionary class]] &&
            [xr isKindOfClass:[NSDictionary class]]);
}

static BOOL YTVPickAdaptiveVideoAndAudio(NSDictionary *json, NSDictionary **outV, NSDictionary **outA) {
    NSArray *af = json[@"streamingData"][@"adaptiveFormats"];
    if (![af isKindOfClass:[NSArray class]]) return NO;
    // Prefer 480p (135) or 360p (134) -> 720p (136) -> 240p (133) -> 144p (160) -> any avc1
    int vPref[] = {135, 134, 136, 133, 160};
    NSDictionary *vBest = nil;
    int vScore = 999;
    NSDictionary *aBest = nil;
    int aScore = 999;

    for (id item in af) {
        if (!YTVFormatHasUsableAdaptiveFields(item)) continue;
        NSDictionary *f = (NSDictionary *)item;
        NSString *mime = f[@"mimeType"] ?: @"";
        int itag = [f[@"itag"] intValue];
        if ([mime rangeOfString:@"avc1"].location != NSNotFound) {
            int score = 100;
            for (int k = 0; k < 5; k++) {
                if (itag == vPref[k]) { score = k; break; }
            }
            if (score < vScore) { vScore = score; vBest = f; }
        } else if ([mime rangeOfString:@"mp4a"].location != NSNotFound) {
            int score = (itag == 140) ? 0 : ((itag == 139) ? 1 : 10);
            if (score < aScore) { aScore = score; aBest = f; }
        }
    }
    if (vBest && aBest) {
        if (outV) *outV = vBest;
        if (outA) *outA = aBest;
        return YES;
    }
    return NO;
}

static NSString *YTVBuildAdaptiveMediaM3U8(NSDictionary *fmt, NSString *ua, NSString *segUri) {
    NSString *urlStr = fmt[@"url"];
    NSDictionary *initR = fmt[@"initRange"];
    NSDictionary *idxR = fmt[@"indexRange"];
    long long initStart = [initR[@"start"] longLongValue];
    long long initEnd = [initR[@"end"] longLongValue];
    long long idxStart = [idxR[@"start"] longLongValue];
    long long idxEnd = [idxR[@"end"] longLongValue];
    if (initEnd < initStart || idxEnd <= idxStart || idxEnd > 262144) return nil;
    long long initLen = initEnd - initStart + 1;

    NSString *rangeUrl = [NSString stringWithFormat:@"%@&range=0-%lld", urlStr, idxEnd];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:rangeUrl]];
    req.timeoutInterval = 5.0;
    if (ua) [req setValue:ua forHTTPHeaderField:@"User-Agent"];

    NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    cfg.timeoutIntervalForRequest = 5.0;
    cfg.timeoutIntervalForResource = 7.0;
    NSURLSession *sess = [NSURLSession sessionWithConfiguration:cfg];
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block NSData *hdrData = nil;
    [[sess dataTaskWithRequest:req completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
        hdrData = d;
        dispatch_semaphore_signal(sem);
    }] resume];
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(7.0 * NSEC_PER_SEC)));
    [sess finishTasksAndInvalidate];

    if (!hdrData || (long long)[hdrData length] < idxEnd + 1) return nil;
    const uint8_t *b = (const uint8_t *)[hdrData bytes] + idxStart;
    size_t slen = (size_t)(idxEnd - idxStart + 1);
    if (slen < 32 || memcmp(b + 4, "sidx", 4) != 0) return nil;

    uint8_t ver = b[8];
    uint32_t timescale = YTVReadBE32(b + 16);
    if (timescale == 0) return nil;
    size_t pos = 20;
    uint64_t firstOff = 0;
    if (ver == 0) {
        if (pos + 8 > slen) return nil;
        firstOff = YTVReadBE32(b + pos + 4);
        pos += 8;
    } else {
        if (pos + 16 > slen) return nil;
        firstOff = YTVReadBE64(b + pos + 8);
        pos += 16;
    }
    if (pos + 4 > slen) return nil;
    uint16_t refCount = ((uint16_t)b[pos + 2] << 8) | (uint16_t)b[pos + 3];
    pos += 4;
    if (pos + (size_t)refCount * 12 > slen || refCount == 0) return nil;

    uint64_t curOff = (uint64_t)(idxEnd + 1) + firstOff;
    double maxDur = 1.0;
    NSMutableString *segLines = [NSMutableString stringWithCapacity:(size_t)refCount * 64];
    for (uint16_t i = 0; i < refCount; i++) {
        uint32_t w0 = YTVReadBE32(b + pos + i * 12);
        uint32_t w1 = YTVReadBE32(b + pos + i * 12 + 4);
        uint32_t sz = w0 & 0x7fffffffU;
        double dur = (double)w1 / (double)timescale;
        if (dur > maxDur) maxDur = dur;
        [segLines appendFormat:@"#EXTINF:%.6f,\n#EXT-X-BYTERANGE:%u@%llu\n%@\n",
            dur, (unsigned)sz, (unsigned long long)curOff, segUri];
        curOff += sz;
    }
    NSMutableString *m3u = [NSMutableString string];
    [m3u appendString:@"#EXTM3U\n#EXT-X-VERSION:7\n"];
    [m3u appendFormat:@"#EXT-X-TARGETDURATION:%d\n", (int)ceil(maxDur)];
    [m3u appendString:@"#EXT-X-MEDIA-SEQUENCE:0\n#EXT-X-PLAYLIST-TYPE:VOD\n"];
    [m3u appendFormat:@"#EXT-X-MAP:URI=\"%@\",BYTERANGE=\"%lld@%lld\"\n", segUri, initLen, initStart];
    [m3u appendString:segLines];
    [m3u appendString:@"#EXT-X-ENDLIST\n"];
    return m3u;
}

static int gYTVHLSSrvSock = -1;
static uint16_t gYTVHLSPort = 0;
static NSMutableDictionary *gYTVHLSStore = nil;
static NSMutableArray *gYTVHLSKeys = nil;
static NSURLSession *gYTVProxySession = nil;

static void YTVSendAll(int fd, const void *buf, size_t len) {
    const uint8_t *p = (const uint8_t *)buf;
    size_t sent = 0;
    while (sent < len) {
        ssize_t n = send(fd, p + sent, len - sent, 0);
        if (n <= 0) break;
        sent += (size_t)n;
    }
}

static void YTVHandleHLSClient(int cli) {
    int nosig = 1;
    setsockopt(cli, SOL_SOCKET, SO_NOSIGPIPE, &nosig, sizeof(nosig));

    NSMutableData *reqBuf = [NSMutableData dataWithCapacity:1024];
    char tmp[1024];
    while ([reqBuf length] < 8192) {
        ssize_t n = recv(cli, tmp, sizeof(tmp), 0);
        if (n <= 0) break;
        [reqBuf appendBytes:tmp length:(NSUInteger)n];
        const void *hdrEnd = memmem([reqBuf bytes], [reqBuf length], "\r\n\r\n", 4);
        if (hdrEnd) break;
    }
    if ([reqBuf length] == 0) {
        close(cli);
        return;
    }

    NSString *raw = [[NSString alloc] initWithData:reqBuf encoding:NSUTF8StringEncoding];
    NSArray *lines = [raw componentsSeparatedByString:@"\r\n"];
    NSString *first = lines.firstObject ?: @"";
    NSArray *parts = [first componentsSeparatedByString:@" "];
    NSString *path = ([parts count] >= 2) ? parts[1] : @"";
    NSString *rangeHdr = nil;
    for (NSString *ln in lines) {
        if ([[ln lowercaseString] hasPrefix:@"range:"]) {
            rangeHdr = [[ln substringFromIndex:6] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
            break;
        }
    }

    // Path shape: /hls/<key>/<file>
    NSArray *comps = [path componentsSeparatedByString:@"/"];
    NSDictionary *entry = nil;
    NSString *filePart = nil;
    if ([comps count] >= 4 && [comps[1] isEqualToString:@"hls"]) {
        NSString *key = comps[2];
        filePart = comps[3];
        if ([comps count] >= 5 && [comps[3] isEqualToString:@"seg"]) {
            filePart = [NSString stringWithFormat:@"seg/%@", comps[4]];
        }
        YTVEnsurePlayerLock();
        @synchronized (gYTVPlayerLock) {
            entry = gYTVHLSStore[key];
        }
    }

    if (!entry) {
        const char *r404 = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
        YTVSendAll(cli, r404, strlen(r404));
        close(cli);
        return;
    }

    if ([filePart isEqualToString:@"master.m3u8"] ||
        [filePart isEqualToString:@"video.m3u8"] ||
        [filePart isEqualToString:@"audio.m3u8"]) {
        NSString *bodyStr = [filePart isEqualToString:@"master.m3u8"]
            ? entry[@"master"]
            : ([filePart isEqualToString:@"video.m3u8"] ? entry[@"video"] : entry[@"audio"]);
        NSData *bd = [bodyStr dataUsingEncoding:NSUTF8StringEncoding];
        NSString *hdr = [NSString stringWithFormat:
            @"HTTP/1.1 200 OK\r\nContent-Type: application/vnd.apple.mpegurl\r\nContent-Length: %lu\r\nConnection: close\r\n\r\n",
            (unsigned long)[bd length]];
        NSData *hd = [hdr dataUsingEncoding:NSUTF8StringEncoding];
        YTVSendAll(cli, [hd bytes], [hd length]);
        YTVSendAll(cli, [bd bytes], [bd length]);
        close(cli);
        return;
    }

    if ([filePart isEqualToString:@"seg/v.mp4"] || [filePart isEqualToString:@"seg/a.mp4"]) {
        BOOL isV = [filePart isEqualToString:@"seg/v.mp4"];
        NSString *cdn = isV ? entry[@"vUrl"] : entry[@"aUrl"];
        long long tot = isV ? [entry[@"vLen"] longLongValue] : [entry[@"aLen"] longLongValue];
        NSString *ua = entry[@"ua"];
        NSString *rngVal = [rangeHdr hasPrefix:@"bytes="] ? [rangeHdr substringFromIndex:6] : @"0-1023";
        NSString *fetchUrl = [NSString stringWithFormat:@"%@&range=%@", cdn, rngVal];
        NSMutableURLRequest *rq = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:fetchUrl]];
        rq.timeoutInterval = 12.0;
        if (ua) [rq setValue:ua forHTTPHeaderField:@"User-Agent"];

        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
        __block NSData *segD = nil;
        [[gYTVProxySession dataTaskWithRequest:rq completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
            NSInteger sc = [r isKindOfClass:[NSHTTPURLResponse class]] ? [(NSHTTPURLResponse *)r statusCode] : 0;
            if (sc >= 200 && sc < 300) segD = d;
            dispatch_semaphore_signal(sem);
        }] resume];
        dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(12.0 * NSEC_PER_SEC)));

        if (segD && [segD length] > 0) {
            NSArray *rp = [rngVal componentsSeparatedByString:@"-"];
            long long s = ([rp count] > 0) ? [rp[0] longLongValue] : 0;
            long long e = s + (long long)[segD length] - 1;
            long long finalTot = (tot > e) ? tot : (e + 1);
            NSString *hdr = [NSString stringWithFormat:
                @"HTTP/1.1 206 Partial Content\r\nContent-Type: %@\r\nContent-Range: bytes %lld-%lld/%lld\r\nContent-Length: %lu\r\nAccept-Ranges: bytes\r\nConnection: close\r\n\r\n",
                isV ? @"video/mp4" : @"audio/mp4", s, e, finalTot, (unsigned long)[segD length]];
            NSData *hd = [hdr dataUsingEncoding:NSUTF8StringEncoding];
            YTVSendAll(cli, [hd bytes], [hd length]);
            YTVSendAll(cli, [segD bytes], [segD length]);
        } else {
            const char *r502 = "HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
            YTVSendAll(cli, r502, strlen(r502));
        }
        close(cli);
        return;
    }

    const char *r404 = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
    YTVSendAll(cli, r404, strlen(r404));
    close(cli);
}

static uint16_t YTVEnsureLocalHLSServer(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        YTVEnsurePlayerLock();
        gYTVHLSStore = [[NSMutableDictionary alloc] init];
        gYTVHLSKeys = [[NSMutableArray alloc] init];
        NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration defaultSessionConfiguration];
        cfg.timeoutIntervalForRequest = 12.0;
        cfg.HTTPMaximumConnectionsPerHost = 6;
        gYTVProxySession = [NSURLSession sessionWithConfiguration:cfg];

        int srv = socket(AF_INET, SOCK_STREAM, 0);
        if (srv >= 0) {
            int yes = 1;
            setsockopt(srv, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));
            struct sockaddr_in addr = {0};
            addr.sin_family = AF_INET;
            addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
            addr.sin_port = 0;
            if (bind(srv, (struct sockaddr *)&addr, sizeof(addr)) == 0 && listen(srv, 32) == 0) {
                socklen_t alen = sizeof(addr);
                if (getsockname(srv, (struct sockaddr *)&addr, &alen) == 0) {
                    gYTVHLSPort = ntohs(addr.sin_port);
                    gYTVHLSSrvSock = srv;
                    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
                        int curSrv = srv;
                        while (1) {
                            int cli = accept(curSrv, NULL, NULL);
                            if (cli < 0) {
                                int err = errno;
                                if (err == EINTR || err == EAGAIN || err == EWOULDBLOCK || err == ECONNABORTED) {
                                    continue;
                                }
                                close(curSrv);
                                usleep(50000);
                                int ns = socket(AF_INET, SOCK_STREAM, 0);
                                if (ns < 0) break;
                                int y2 = 1;
                                setsockopt(ns, SOL_SOCKET, SO_REUSEADDR, &y2, sizeof(y2));
                                struct sockaddr_in a2 = {0};
                                a2.sin_family = AF_INET;
                                a2.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
                                a2.sin_port = htons(gYTVHLSPort);
                                if (bind(ns, (struct sockaddr *)&a2, sizeof(a2)) != 0 || listen(ns, 32) != 0) {
                                    close(ns);
                                    break;
                                }
                                curSrv = ns;
                                gYTVHLSSrvSock = ns;
                                continue;
                            }
                            dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
                                @autoreleasepool {
                                    YTVHandleHLSClient(cli);
                                }
                            });
                        }
                    });
                } else {
                    close(srv);
                }
            } else {
                close(srv);
            }
        }
    });
    return gYTVHLSPort;
}

static int YTVObjCallInt(id obj, const char *selName, int defVal) {
    if (!obj) return defVal;
    SEL s = sel_registerName(selName);
    Method m = class_getInstanceMethod(object_getClass(obj), s);
    if (!m) return defVal;
    return ((int (*)(id, SEL))method_getImplementation(m))(obj, s);
}

static BOOL YTVObjCallBool(id obj, const char *selName) {
    if (!obj) return NO;
    SEL s = sel_registerName(selName);
    Method m = class_getInstanceMethod(object_getClass(obj), s);
    if (!m) return NO;
    return ((BOOL (*)(id, SEL))method_getImplementation(m))(obj, s);
}

static id YTVObjCallId(id obj, const char *selName) {
    if (!obj) return nil;
    SEL s = sel_registerName(selName);
    Method m = class_getInstanceMethod(object_getClass(obj), s);
    if (!m) return nil;
    return ((id (*)(id, SEL))method_getImplementation(m))(obj, s);
}

typedef BOOL (*YTVOpenURLIMP)(id, SEL, id, id, id, id);
static YTVOpenURLIMP orig_ytv_openURL = NULL;
static BOOL hook_ytv_openURL(id self, SEL _cmd, id app, id url, id srcApp, id ann) {
    if (!orig_ytv_openURL) return NO;
    return orig_ytv_openURL(self, _cmd, app, url, srcApp ?: @"com.apple.springboard", ann ?: @{});
}

__attribute__((constructor))
static void YTVOpenURLGuardInit(void) {
    Class appDel = NSClassFromString(@"YTAppDelegate");
    if (appDel) {
        Method m = class_getInstanceMethod(appDel, @selector(application:openURL:sourceApplication:annotation:));
        if (m) {
            orig_ytv_openURL = (YTVOpenURLIMP)method_getImplementation(m);
            method_setImplementation(m, (IMP)hook_ytv_openURL);
        }
    }
}

static id YTVBuildStreamObject(NSURL *url, NSString *mime, NSInteger formatCode) {
    Class ytStream = NSClassFromString(@"YTStream");
    if (!ytStream || !url) return nil;
    if ([ytStream respondsToSelector:@selector(streamWithURL:MIMEType:format:)]) {
        return [ytStream streamWithURL:url MIMEType:mime format:formatCode];
    }
    if ([ytStream respondsToSelector:@selector(streamWithURL:format:encrypted:precached:)]) {
        return [ytStream streamWithURL:url format:formatCode encrypted:NO precached:NO];
    }
    return nil;
}

static BOOL YTVAssignStreamsToVideo(id videoObj, NSArray *newStreams) {
    if (!videoObj || !newStreams || [newStreams count] == 0) return NO;
    id cur = [videoObj respondsToSelector:@selector(streams)] ? [videoObj streams] : nil;
    if ([cur isKindOfClass:[NSMutableArray class]]) {
        [(NSMutableArray *)cur removeAllObjects];
        [(NSMutableArray *)cur addObjectsFromArray:newStreams];
        return [[videoObj streams] count] > 0;
    }
    Ivar iv = class_getInstanceVariable(object_getClass(videoObj), "_streams");
    if (iv) {
        object_setIvar(videoObj, iv, [newStreams mutableCopy]);
        return [[videoObj streams] count] > 0;
    }
    return NO;
}

static NSInteger YTVProgressiveFormatCode(NSDictionary *item) {
    NSInteger h = [item[@"height"] respondsToSelector:@selector(integerValue)] ? [item[@"height"] integerValue] : 0;
    NSInteger itag = [item[@"itag"] respondsToSelector:@selector(integerValue)] ? [item[@"itag"] integerValue] : 0;
    if (h <= 0) {
        if (itag == 22 || itag == 37 || itag == 38) h = 720;
        else if (itag == 18 || itag == 43) h = 360;
        else if (itag == 36 || itag == 5) h = 240;
        else if (itag == 17) h = 144;
    }
    if (h > 360) return 5;   // kYTStreamFormat720p
    if (h > 240) return 4;   // kYTStreamFormat360p
    if (h > 144) return 3;   // kYTStreamFormat240p
    if (h > 0)   return 2;   // kYTStreamFormat144p
    return 4;                // default 360p progressive
}

static NSArray *YTVExtractProgressiveStreams(NSDictionary *json) {
    NSArray *fmts = json[@"streamingData"][@"formats"];
    if (![fmts isKindOfClass:[NSArray class]] || [fmts count] == 0) return nil;
    NSMutableArray *out = [NSMutableArray array];
    for (id item in fmts) {
        if (![item isKindOfClass:[NSDictionary class]]) continue;
        NSString *uStr = item[@"url"];
        if (![uStr isKindOfClass:[NSString class]] || [uStr length] == 0) continue;
        NSURL *u = [NSURL URLWithString:uStr];
        NSInteger fmtCode = YTVProgressiveFormatCode(item);
        id st = YTVBuildStreamObject(u, @"video/mp4", fmtCode);
        if (st) [out addObject:st];
    }
    return ([out count] > 0) ? out : nil;
}

static id (*orig_translateJSON)(id, SEL, id, NSError * __autoreleasing *) = NULL;
static id hook_translateJSON(id self, SEL _cmd, id json, NSError * __autoreleasing *error) {
    id res = orig_translateJSON ? orig_translateJSON(self, _cmd, json, error) : nil;
    if (![json isKindOfClass:[NSDictionary class]]) return res;
    NSDictionary *dict = (NSDictionary *)json;
    BOOL isPlayer = (dict[@"playabilityStatus"] != nil || dict[@"streamingData"] != nil || dict[@"videoDetails"] != nil);
    if (!isPlayer) return res;

    NSArray *curStreams = (res && [res respondsToSelector:@selector(streams)]) ? [res streams] : nil;
    if (res && [curStreams count] > 0) {
        YTVResetPlayerFailure();
        return res;
    }

    NSString *vid = [dict[@"videoDetails"][@"videoId"] isKindOfClass:[NSString class]]
        ? dict[@"videoDetails"][@"videoId"] : YTVGetLastPlayerVideoId();
    if (!vid || [vid length] == 0) return res;

    NSDictionary *ps = [dict[@"playabilityStatus"] isKindOfClass:[NSDictionary class]] ? dict[@"playabilityStatus"] : @{};
    NSDictionary *sd = [dict[@"streamingData"] isKindOfClass:[NSDictionary class]] ? dict[@"streamingData"] : @{};
    NSString *origStatus = [ps[@"status"] isKindOfClass:[NSString class]] ? ps[@"status"] : @"";
    NSString *origReason = [ps[@"reason"] isKindOfClass:[NSString class]] ? ps[@"reason"] : @"";
    YTVLog(@"Player empty streams: vid=%@ status=%@ fmts=%lu hls=%d af=%lu reason=%@",
           vid,
           [origStatus length] > 0 ? origStatus : @"(nil)",
           (unsigned long)([sd[@"formats"] isKindOfClass:[NSArray class]] ? [sd[@"formats"] count] : 0),
           (sd[@"hlsManifestUrl"] != nil),
           (unsigned long)([sd[@"adaptiveFormats"] isKindOfClass:[NSArray class]] ? [sd[@"adaptiveFormats"] count] : 0),
           origReason);

    BOOL isLoginReq = [origStatus isEqualToString:@"LOGIN_REQUIRED"];
    BOOL isBotCheck = isLoginReq && (
        [origReason rangeOfString:@"robot" options:NSCaseInsensitiveSearch].location != NSNotFound ||
        [origReason rangeOfString:@"bot" options:NSCaseInsensitiveSearch].location != NSNotFound ||
        [origReason rangeOfString:@"Sign in" options:NSCaseInsensitiveSearch].location != NSNotFound ||
        [origReason rangeOfString:@"Đăng nhập" options:NSCaseInsensitiveSearch].location != NSNotFound ||
        [origReason length] == 0
    );

    NSString *bestStatus = origStatus;
    NSString *bestReason = origReason;
    NSDictionary *bestAdaptiveJson = nil;
    NSString *bestAdaptiveUA = @"com.google.android.youtube/20.10.38 (Linux; U; Android 11) gzip";
    NSDictionary *tmpV = nil, *tmpA = nil;
    if ([origStatus isEqual:@"OK"] && YTVPickAdaptiveVideoAndAudio(dict, &tmpV, &tmpA)) {
        bestAdaptiveJson = dict;
    }

    NSString *vd = YTVGetVisitorData();
    NSMutableArray *candidates = [NSMutableArray array];

    // If LOGIN_REQUIRED and user is signed into YouTube app, try their own authenticated MWEB & WEB session first.
    id signedInAuth = YTVCurrentSignedInAuth();
    id trSolver = nil;
    if (signedInAuth) {
        Class solverCls = NSClassFromString(@"TRPOTokenSolver");
        SEL sharedSel = sel_registerName("sharedInstance");
        if (solverCls && [solverCls respondsToSelector:sharedSel]) {
            trSolver = ((id (*)(id, SEL))objc_msgSend)(solverCls, sharedSel);
        }
        if (!trSolver) {
            id gds = nil;
            @synchronized (gYTVPlayerLock) { gds = gYTVLastGDataService; }
            if (gds) {
                SEL daSel = sel_registerName("deviceAuthorizer");
                id da = [gds respondsToSelector:daSel] ? ((id (*)(id, SEL))objc_msgSend)(gds, daSel) : nil;
                if (!da) {
                    Ivar iv = class_getInstanceVariable(object_getClass(gds), "_deviceAuthorizer");
                    if (iv) da = object_getIvar(gds, iv);
                }
                SEL csSel = sel_registerName("challengeSolver");
                if (da && [da respondsToSelector:csSel]) {
                    trSolver = ((id (*)(id, SEL))objc_msgSend)(da, csSel);
                }
            }
        }
        if (trSolver) {
            SEL wvSel = sel_registerName("isWebViewReady");
            SEL nsigSel = sel_registerName("nsigJS");
            SEL setupNsigSel = sel_registerName("setupNSig");
            SEL initWvSel = sel_registerName("initWebViewWithCallback:");
            BOOL wvReady = [trSolver respondsToSelector:wvSel] && ((BOOL (*)(id, SEL))objc_msgSend)(trSolver, wvSel);
            id nsigJs = [trSolver respondsToSelector:nsigSel] ? ((id (*)(id, SEL))objc_msgSend)(trSolver, nsigSel) : nil;
            if (!wvReady || !nsigJs) {
                static NSTimeInterval sLastWarmupReq = 0;
                NSTimeInterval now = CFAbsoluteTimeGetCurrent();
                if (now - sLastWarmupReq > 1.5) {
                    sLastWarmupReq = now;
                    id solverRef = trSolver;
                    dispatch_async(dispatch_get_main_queue(), ^{
                        UIWindow *kw = [UIApplication sharedApplication].keyWindow;
                        if (kw && [solverRef respondsToSelector:initWvSel] &&
                            !([solverRef respondsToSelector:wvSel] && ((BOOL (*)(id, SEL))objc_msgSend)(solverRef, wvSel))) {
                            void (^noopCb)(void) = ^{};
                            ((void (*)(id, SEL, id))objc_msgSend)(solverRef, initWvSel, noopCb);
                        }
                        if ([solverRef respondsToSelector:setupNsigSel] &&
                            !([solverRef respondsToSelector:nsigSel] && ((id (*)(id, SEL))objc_msgSend)(solverRef, nsigSel) != nil)) {
                            ((void (*)(id, SEL))objc_msgSend)(solverRef, setupNsigSel);
                        }
                    });
                }
                if (![NSThread isMainThread]) {
                    for (int w = 0; w < 70; w++) {
                        wvReady = [trSolver respondsToSelector:wvSel] && ((BOOL (*)(id, SEL))objc_msgSend)(trSolver, wvSel);
                        nsigJs = [trSolver respondsToSelector:nsigSel] ? ((id (*)(id, SEL))objc_msgSend)(trSolver, nsigSel) : nil;
                        if (wvReady && nsigJs) break;
                        [NSThread sleepForTimeInterval:0.05];
                    }
                }
                YTVLog(@"Solver warmup: solver=%@ wvReady=%d nsigLen=%u",
                       trSolver, (int)wvReady, (unsigned)([nsigJs isKindOfClass:[NSString class]] ? [(NSString *)nsigJs length] : 0));
            }
        }
    }
    if (isLoginReq && signedInAuth) {
        NSMutableDictionary *mwebCli = [@{
            @"clientName": @"MWEB",
            @"clientVersion": @"2.20260301.00.00",
            @"hl": @"vi",
            @"gl": @"VN"
        } mutableCopy];
        if ([vd length] > 0) mwebCli[@"visitorData"] = vd;
        [candidates addObject:@{
            @"label": @"MWEB_AUTH",
            @"ua": @"Mozilla/5.0 (iPhone; CPU iPhone OS 18_3 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.3 Mobile/15E148 Safari/604.1",
            @"client": mwebCli,
            @"auth": signedInAuth,
            @"useSolver": @YES
        }];
        NSMutableDictionary *webCli = [@{
            @"clientName": @"WEB",
            @"clientVersion": @"2.20260301.00.00",
            @"hl": @"vi",
            @"gl": @"VN"
        } mutableCopy];
        if ([vd length] > 0) webCli[@"visitorData"] = vd;
        [candidates addObject:@{
            @"label": @"WEB_AUTH",
            @"ua": @"Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.3 Safari/605.1.15",
            @"client": webCli,
            @"auth": signedInAuth,
            @"useSolver": @YES
        }];
    }

    BOOL allowUnauthSweep = YES;
    CFAbsoluteTime nowTs = CFAbsoluteTimeGetCurrent();
    if (isBotCheck) {
        @synchronized (gYTVPlayerLock) {
            if (nowTs < gYTVBotCooldownUntil) {
                allowUnauthSweep = NO;
            }
        }
    }

    if (allowUnauthSweep) {
        NSMutableDictionary *cliVr = [@{
            @"clientName": @"ANDROID_VR",
            @"clientVersion": @"1.60.19",
            @"deviceMake": @"Oculus",
            @"deviceModel": @"Quest 3",
            @"androidSdkVersion": @32,
            @"osName": @"Android",
            @"osVersion": @"12L",
            @"hl": @"vi",
            @"gl": @"VN"
        } mutableCopy];
        if ([vd length] > 0) cliVr[@"visitorData"] = vd;

        NSMutableDictionary *cli2003 = [@{
            @"clientName": @"ANDROID",
            @"clientVersion": @"20.03.35",
            @"androidSdkVersion": @34,
            @"osName": @"Android",
            @"osVersion": @"14",
            @"platform": @"MOBILE",
            @"hl": @"vi",
            @"gl": @"VN"
        } mutableCopy];
        if ([vd length] > 0) cli2003[@"visitorData"] = vd;

        NSMutableDictionary *cli2051 = [@{
            @"clientName": @"ANDROID",
            @"clientVersion": @"20.51.39",
            @"androidSdkVersion": @35,
            @"osName": @"Android",
            @"osVersion": @"15",
            @"platform": @"MOBILE",
            @"hl": @"vi",
            @"gl": @"VN"
        } mutableCopy];
        if ([vd length] > 0) cli2051[@"visitorData"] = vd;

        NSMutableDictionary *cliIos = [@{
            @"clientName": @"IOS",
            @"clientVersion": @"21.08.3",
            @"osName": @"iPhone",
            @"osVersion": @"18.5.0.22F76",
            @"platform": @"MOBILE",
            @"hl": @"vi",
            @"gl": @"VN"
        } mutableCopy];
        if ([vd length] > 0) cliIos[@"visitorData"] = vd;

        if (isBotCheck) {
            // Avoid hammering unauthenticated endpoints during an IP rate limit; try only ANDROID_VR once per cooldown window.
            [candidates addObject:@{
                @"label": @"ANDROID_VR_1.60",
                @"ua": @"com.google.android.apps.youtube.vr.oculus/1.60.19 (Linux; U; Android 12L) gzip",
                @"client": cliVr
            }];
        } else {
            [candidates addObject:@{
                @"label": @"ANDROID_20.03",
                @"ua": @"com.google.android.youtube/20.03.35 (Linux; U; Android 14) gzip",
                @"client": cli2003
            }];
            [candidates addObject:@{
                @"label": @"ANDROID_VR_1.60",
                @"ua": @"com.google.android.apps.youtube.vr.oculus/1.60.19 (Linux; U; Android 12L) gzip",
                @"client": cliVr
            }];
            [candidates addObject:@{
                @"label": @"ANDROID_20.51",
                @"ua": @"com.google.android.youtube/20.51.39 (Linux; U; Android 15) gzip",
                @"client": cli2051
            }];
            [candidates addObject:@{
                @"label": @"ANDROID_20.10_noctx",
                @"ua": @"com.google.android.youtube/20.10.38 (Linux; U; Android 11) gzip",
                @"client": @{ @"clientName": @"ANDROID", @"clientVersion": @"20.10.38", @"osName": @"Android", @"osVersion": @"11", @"platform": @"MOBILE", @"hl": @"vi", @"gl": @"VN" }
            }];
            [candidates addObject:@{
                @"label": @"IOS_21.08",
                @"ua": @"com.google.ios.youtube/21.08.3 (iPhone; U; CPU iOS 18_5_0 like Mac OS X) gzip",
                @"client": cliIos
            }];
        }
    }

    for (NSDictionary *candCfg in candidates) {
        NSString *label = candCfg[@"label"];
        NSString *ua = candCfg[@"ua"];
        if ([label isEqualToString:@"IOS_21.08"] && bestAdaptiveJson != nil) {
            continue;
        }
        id candSolver = [candCfg[@"useSolver"] boolValue] ? trSolver : nil;
        NSDictionary *cand = YTVFetchPlayerJSONWithAuthEx(vid, candCfg[@"client"], ua, candCfg[@"auth"], candSolver);
        if (!cand) {
            YTVLog(@"Rescue cand vid=%@ via %@ -> nil JSON", vid, label);
            continue;
        }
        SEL wvSel2 = sel_registerName("isWebViewReady");
        SEL nsigSel2 = sel_registerName("nsigJS");
        BOOL solverReady = (candSolver != nil &&
            [candSolver respondsToSelector:@selector(decipherUrl:signatureCipher:)] &&
            (!([candSolver respondsToSelector:wvSel2]) || ((BOOL (*)(id, SEL))objc_msgSend)(candSolver, wvSel2)) &&
            (!([candSolver respondsToSelector:nsigSel2]) || ((id (*)(id, SEL))objc_msgSend)(candSolver, nsigSel2) != nil));
        if (solverReady) {
            NSDictionary *csd = cand[@"streamingData"];
            if ([csd isKindOfClass:[NSDictionary class]]) {
                NSMutableDictionary *mutCand = [cand mutableCopy];
                NSMutableDictionary *mutSd = [csd mutableCopy];
                NSString *hlsUrl = mutSd[@"hlsManifestUrl"];
                if ([hlsUrl isKindOfClass:[NSString class]] && [hlsUrl length] > 0) {
                    NSString *decHls = [candSolver decipherUrl:hlsUrl signatureCipher:nil];
                    if ([decHls isKindOfClass:[NSString class]] && [decHls length] > 0) {
                        mutSd[@"hlsManifestUrl"] = decHls;
                    }
                }
                for (NSString *arrKey in @[@"formats", @"adaptiveFormats"]) {
                    NSArray *arr = mutSd[arrKey];
                    if ([arr isKindOfClass:[NSArray class]]) {
                        NSMutableArray *mutArr = [NSMutableArray arrayWithCapacity:[arr count]];
                        for (id it in arr) {
                            if ([it isKindOfClass:[NSDictionary class]]) {
                                NSString *rawUrl = [it[@"url"] isKindOfClass:[NSString class]] ? it[@"url"] : nil;
                                NSString *cipher = [it[@"signatureCipher"] isKindOfClass:[NSString class]] ? it[@"signatureCipher"] : nil;
                                if (rawUrl || cipher) {
                                    NSString *dec = [candSolver decipherUrl:rawUrl signatureCipher:cipher];
                                    if ([dec isKindOfClass:[NSString class]] && [dec length] > 0) {
                                        if (!rawUrl || ![dec isEqualToString:rawUrl]) {
                                            YTVLog(@"Deciphered %@ itag=%@ (hadUrl=%d cipher=%d len=%u->%u)",
                                                   arrKey, it[@"itag"], (int)(rawUrl != nil), (int)(cipher != nil),
                                                   (unsigned)(rawUrl ? [rawUrl length] : 0), (unsigned)[dec length]);
                                        }
                                        NSMutableDictionary *mit = [it mutableCopy];
                                        mit[@"url"] = dec;
                                        [mutArr addObject:mit];
                                        continue;
                                    }
                                }
                            }
                            [mutArr addObject:it];
                        }
                        mutSd[arrKey] = mutArr;
                    }
                }
                mutCand[@"streamingData"] = mutSd;
                cand = mutCand;
            }
        }
        NSString *cst = cand[@"playabilityStatus"][@"status"];
        NSString *crs = cand[@"playabilityStatus"][@"reason"];
        if (![cst isEqual:@"OK"]) {
            YTVLog(@"Rescue cand vid=%@ via %@ -> status=%@ reason=%@", vid, label, cst ?: @"(nil)", crs ?: @"");
            if ([cst isKindOfClass:[NSString class]] && [cst length] > 0 && [bestStatus length] == 0) bestStatus = cst;
            if ([crs isKindOfClass:[NSString class]] && [crs length] > 0 && [bestReason length] == 0) bestReason = crs;
            continue;
        }

        if (!bestAdaptiveJson && YTVPickAdaptiveVideoAndAudio(cand, &tmpV, &tmpA)) {
            bestAdaptiveJson = cand;
            bestAdaptiveUA = ua;
        }

        NSArray *directStreams = YTVExtractProgressiveStreams(cand);
        NSString *hlsStr = cand[@"streamingData"][@"hlsManifestUrl"];
        BOOL hasHls = ([hlsStr isKindOfClass:[NSString class]] && [hlsStr length] > 0);

        if (directStreams || hasHls) {
            id rebuilt = orig_translateJSON ? orig_translateJSON(self, _cmd, cand, error) : nil;
            NSArray *rs = YTVObjCallId(rebuilt, "streams");
            BOOL rebuiltPlayable = YTVObjCallBool(rebuilt, "isPlayable");

            BOOL hasBadFmt1Mp4 = NO;
            for (id st in rs) {
                int fmt = YTVObjCallInt(st, "format", -1);
                NSString *mm = YTVObjCallId(st, "MIMEType");
                if (fmt == 1 && mm && [mm rangeOfString:@"mp4"].location != NSNotFound) {
                    hasBadFmt1Mp4 = YES;
                    break;
                }
            }
            id target = rebuilt ?: res;
            if (directStreams && target && ([rs count] == 0 || hasBadFmt1Mp4) && YTVAssignStreamsToVideo(target, directStreams)) {
                if (error) *error = nil;
                YTVResetPlayerFailure();
                YTVLog(@"RESCUED vid=%@ via %@ progressive streams=%lu", vid, label, (unsigned long)[directStreams count]);
                return target;
            }
            if (rebuilt && [rs count] > 0 && rebuiltPlayable) {
                if (error) *error = nil;
                YTVResetPlayerFailure();
                YTVLog(@"RESCUED vid=%@ via %@ rebuilt streams=%lu", vid, label, (unsigned long)[rs count]);
                return rebuilt;
            }
            if (hasHls && target) {
                id hlsSt = YTVBuildStreamObject([NSURL URLWithString:hlsStr], @"application/x-mpegURL", 1);
                if (hlsSt && YTVAssignStreamsToVideo(target, @[hlsSt])) {
                    if (error) *error = nil;
                    YTVResetPlayerFailure();
                    YTVLog(@"RESCUED vid=%@ via %@ hls", vid, label);
                    return target;
                }
            }
        }
    }

    if (isBotCheck) {
        @synchronized (gYTVPlayerLock) {
            gYTVBotCooldownUntil = CFAbsoluteTimeGetCurrent() + 20.0;
        }
    }
    YTVRecordPlayerFailure(vid, bestStatus, bestReason);

    // Fallback Layer 2: Synthesize fMP4 HLS proxy from adaptiveFormats (avc1 + mp4a)
    if (bestAdaptiveJson && YTVPickAdaptiveVideoAndAudio(bestAdaptiveJson, &tmpV, &tmpA)) {
        uint16_t port = YTVEnsureLocalHLSServer();
        if (port > 0) {
            NSString *key = [[NSUUID UUID] UUIDString];
            NSString *vSegUri = [NSString stringWithFormat:@"http://127.0.0.1:%u/hls/%@/seg/v.mp4", port, key];
            NSString *aSegUri = [NSString stringWithFormat:@"http://127.0.0.1:%u/hls/%@/seg/a.mp4", port, key];
            NSString *vM3U = YTVBuildAdaptiveMediaM3U8(tmpV, bestAdaptiveUA, vSegUri);
            NSString *aM3U = YTVBuildAdaptiveMediaM3U8(tmpA, bestAdaptiveUA, aSegUri);
            if (vM3U && aM3U) {
                NSString *vc = YTVExtractCodecString(tmpV[@"mimeType"]);
                NSString *ac = YTVExtractCodecString(tmpA[@"mimeType"]);
                NSString *codecAttr = ([vc length] > 0 && [ac length] > 0)
                    ? [NSString stringWithFormat:@",CODECS=\"%@,%@\"", vc, ac] : @"";
                NSString *master = [NSString stringWithFormat:
                    @"#EXTM3U\n#EXT-X-VERSION:7\n#EXT-X-INDEPENDENT-SEGMENTS\n"
                    "#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID=\"aud\",NAME=\"Audio\",DEFAULT=YES,AUTOSELECT=YES,URI=\"audio.m3u8\"\n"
                    "#EXT-X-STREAM-INF:BANDWIDTH=%@%@,RESOLUTION=%@x%@,AUDIO=\"aud\"\n"
                    "video.m3u8\n",
                    tmpV[@"bitrate"] ?: @1200000, codecAttr, tmpV[@"width"] ?: @854, tmpV[@"height"] ?: @480];

                YTVEnsurePlayerLock();
                @synchronized (gYTVPlayerLock) {
                    gYTVHLSStore[key] = @{
                        @"master": master,
                        @"video": vM3U,
                        @"audio": aM3U,
                        @"vUrl": tmpV[@"url"],
                        @"aUrl": tmpA[@"url"],
                        @"vLen": tmpV[@"contentLength"] ?: @0,
                        @"aLen": tmpA[@"contentLength"] ?: @0,
                        @"ua": bestAdaptiveUA,
                    };
                    [gYTVHLSKeys addObject:key];
                    while ([gYTVHLSKeys count] > 8) {
                        NSString *oldKey = gYTVHLSKeys[0];
                        [gYTVHLSKeys removeObjectAtIndex:0];
                        [gYTVHLSStore removeObjectForKey:oldKey];
                    }
                }

                id targetVideo = res;
                if (bestAdaptiveJson != dict && orig_translateJSON) {
                    id tmpTarget = orig_translateJSON(self, _cmd, bestAdaptiveJson, error);
                    if (tmpTarget) targetVideo = tmpTarget;
                }
                NSURL *masterURL = [NSURL URLWithString:[NSString stringWithFormat:@"http://127.0.0.1:%u/hls/%@/master.m3u8", port, key]];
                id hlsStream = YTVBuildStreamObject(masterURL, @"application/x-mpegURL", 1);
                if (targetVideo && hlsStream && YTVAssignStreamsToVideo(targetVideo, @[hlsStream])) {
                    if (error) *error = nil;
                    YTVResetPlayerFailure();
                    YTVLog(@"RESCUED vid=%@ via AdaptiveHLS itag=%@+%@", vid, tmpV[@"itag"], tmpA[@"itag"]);
                    return targetVideo;
                }
            }
        }
    }

    return res;
}

static void (*orig_gdata_makePlayerReq)(id, SEL, id, id, id) = NULL;
static void hook_gdata_makePlayerReq(id self, SEL _cmd, id videoID, id respBlock, id errBlock) {
    YTVEnsurePlayerLock();
    @synchronized (gYTVPlayerLock) {
        if ([videoID isKindOfClass:[NSString class]] && [videoID length] > 0) {
            gYTVLastPlayerVideoId = [videoID copy];
        }
        gYTVLastGDataService = self;
        id ua = [self respondsToSelector:@selector(userAuth)] ? [self userAuth] : YTVGetIvarId(self, "_userAuth");
        if (ua) gYTVLastUserAuth = ua;
    }
    if (orig_gdata_makePlayerReq) {
        orig_gdata_makePlayerReq(self, _cmd, videoID, respBlock, errBlock);
    }
}

static NSString *YTVRewriteMisleadingPlayerError(NSString *msg) {
    YTVEnsurePlayerLock();
    NSString *st = nil, *rs = nil;
    CFAbsoluteTime ts = 0.0;
    @synchronized (gYTVPlayerLock) {
        st = gYTVLastFailStatus;
        rs = gYTVLastFailReason;
        ts = gYTVLastFailTs;
    }
    if (!st || (CFAbsoluteTimeGetCurrent() - ts) > 20.0) return msg;

    BOOL isGenericDeleted = !msg || [msg length] == 0 ||
        [msg rangeOfString:@"đã bị xóa" options:NSCaseInsensitiveSearch].location != NSNotFound ||
        [msg rangeOfString:@"deleted" options:NSCaseInsensitiveSearch].location != NSNotFound ||
        [msg rangeOfString:@"Lỗi phát" options:NSCaseInsensitiveSearch].location != NSNotFound ||
        [msg rangeOfString:@"error occurred" options:NSCaseInsensitiveSearch].location != NSNotFound;
    if (!isGenericDeleted) return msg;

    if ([st isEqualToString:@"LOGIN_REQUIRED"]) {
        BOOL hasAuth = (YTVCurrentSignedInAuth() != nil);
        NSString *detail = ([rs length] > 0) ? rs : @"Đăng nhập để xác nhận bạn không phải là robot";
        if (!hasAuth) {
            return [NSString stringWithFormat:@"YouTube đang chặn phát ẩn danh (%@).\nMở menu ☰ -> Đăng nhập tài khoản Google/YouTube hoặc đổi sang mạng Wi-Fi/4G khác rồi thử lại.", detail];
        }
        return [NSString stringWithFormat:@"YouTube vẫn yêu cầu xác minh (%@).\nHãy thử đổi sang mạng Wi-Fi/4G khác hoặc đăng nhập lại tài khoản trong menu ☰.", detail];
    }
    if ([rs length] > 0) {
        return [NSString stringWithFormat:@"YouTube: %@", rs];
    }
    return msg;
}

static void YTVMaybeAutoSkipOnPlayerError(id watchVC);

static void (*orig_watch_base_showErr)(id, SEL, id) = NULL;
static void hook_watch_base_showErr(id self, SEL _cmd, NSString *msg) {
    NSString *rewritten = YTVRewriteMisleadingPlayerError(msg);
    if (orig_watch_base_showErr) orig_watch_base_showErr(self, _cmd, rewritten);
    YTVMaybeAutoSkipOnPlayerError(self);
}

static void (*orig_watch_ipad_showErr)(id, SEL, id) = NULL;
static void hook_watch_ipad_showErr(id self, SEL _cmd, NSString *msg) {
    NSString *rewritten = YTVRewriteMisleadingPlayerError(msg);
    if (orig_watch_ipad_showErr) orig_watch_ipad_showErr(self, _cmd, rewritten);
    YTVMaybeAutoSkipOnPlayerError(self);
}

static void (*orig_watch_iphone_showErr)(id, SEL, id) = NULL;
static void hook_watch_iphone_showErr(id self, SEL _cmd, NSString *msg) {
    NSString *rewritten = YTVRewriteMisleadingPlayerError(msg);
    if (orig_watch_iphone_showErr) orig_watch_iphone_showErr(self, _cmd, rewritten);
    YTVMaybeAutoSkipOnPlayerError(self);
}

static BOOL gYTVFeedHooked = NO;
static void YTVTryHookTubeReplacerFeeds(void) {
    if (gYTVFeedHooked) return;
    Class vTrans = NSClassFromString(@"TRVideoTranslator");
    Class fTrans = NSClassFromString(@"TRFeedTranslator");
    if (!vTrans || !fTrans) return;
    Class gdSvc = NSClassFromString(@"YTGDataService");
    if (gdSvc) {
        MSHookMessageEx(gdSvc,
                        @selector(makePlayerRequestWithVideoID:responseBlock:errorBlock:),
                        (IMP)hook_gdata_makePlayerReq,
                        (IMP *)&orig_gdata_makePlayerReq);
    }
    Class reqBuilder = NSClassFromString(@"TRRequestBuilder");
    if (reqBuilder) {
        Class reqMeta = object_getClass((id)reqBuilder);
        if (reqMeta) {
            MSHookMessageEx(reqMeta,
                            @selector(playerBodyWithVideoId:poToken:signatureTimestamp:client:),
                            (IMP)hook_playerBody,
                            (IMP *)&orig_playerBody);
        }
    }
    MSHookMessageEx(vTrans,
                    @selector(translateJSON:error:),
                    (IMP)hook_translateJSON,
                    (IMP *)&orig_translateJSON);
    MSHookMessageEx(vTrans,
                    @selector(translateFeedItem:withContext:error:),
                    (IMP)hook_translateFeedItem,
                    (IMP *)&orig_translateFeedItem);
    MSHookMessageEx(fTrans,
                    @selector(extractItemsFromFeed:),
                    (IMP)hook_extractItemsFromFeed,
                    (IMP *)&orig_extractItemsFromFeed);
    gYTVFeedHooked = YES;
    YTVLog(@"Hooked TRRequestBuilder, TRVideoTranslator & TRFeedTranslator for stream rescue + feed polish");
}

// --- Remove "Trực tiếp" (Live) Row Cleanly from Hamburger Menu (YTGuideTableView) ---

@interface NSObject (YTVGuideTableCompat)
- (NSInteger)categoriesSection;
@end

static const void *kYTVShiftedIPKey = &kYTVShiftedIPKey;
static NSIndexPath *YTVShiftGuideIP(id tableView, NSIndexPath *ip) {
    if (!ip || objc_getAssociatedObject(ip, kYTVShiftedIPKey)) return ip;
    NSInteger catSec = [tableView categoriesSection];
    if (ip.section == catSec && ip.row >= 1) {
        NSIndexPath *shifted = [NSIndexPath indexPathForRow:(ip.row + 1) inSection:ip.section];
        objc_setAssociatedObject(shifted, kYTVShiftedIPKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return shifted;
    }
    return ip;
}

static BOOL hook_isLiveIndexPath(id self, SEL _cmd, NSIndexPath *ip) {
    return NO;
}

static NSInteger (*orig_guideNumRows)(id, SEL, id, NSInteger) = NULL;
static NSInteger hook_guideNumRows(id self, SEL _cmd, id tv, NSInteger section) {
    NSInteger rows = orig_guideNumRows ? orig_guideNumRows(self, _cmd, tv, section) : 0;
    if (section == [self categoriesSection] && rows > 1) {
        return rows - 1;
    }
    return rows;
}

static id (*orig_guideCellForRow)(id, SEL, id, NSIndexPath *) = NULL;
static id hook_guideCellForRow(id self, SEL _cmd, id tv, NSIndexPath *ip) {
    return orig_guideCellForRow ? orig_guideCellForRow(self, _cmd, tv, YTVShiftGuideIP(self, ip)) : nil;
}

static CGFloat (*orig_guideHeightForRow)(id, SEL, id, NSIndexPath *) = NULL;
static CGFloat hook_guideHeightForRow(id self, SEL _cmd, id tv, NSIndexPath *ip) {
    return orig_guideHeightForRow ? orig_guideHeightForRow(self, _cmd, tv, YTVShiftGuideIP(self, ip)) : 48.0f;
}

static void (*orig_guideDidSelectRow)(id, SEL, id, NSIndexPath *) = NULL;
static void hook_guideDidSelectRow(id self, SEL _cmd, id tv, NSIndexPath *ip) {
    if (orig_guideDidSelectRow) {
        orig_guideDidSelectRow(self, _cmd, tv, YTVShiftGuideIP(self, ip));
    }
}

static NSInteger (*orig_feedEntryIndexWithIP)(id, SEL, NSIndexPath *) = NULL;
static NSInteger hook_feedEntryIndexWithIP(id self, SEL _cmd, NSIndexPath *ip) {
    return orig_feedEntryIndexWithIP ? orig_feedEntryIndexWithIP(self, _cmd, YTVShiftGuideIP(self, ip)) : 0;
}

static NSIndexPath *(*orig_ipForFeedEntryIndex)(id, SEL, NSInteger) = NULL;
static NSIndexPath *hook_ipForFeedEntryIndex(id self, SEL _cmd, NSInteger idx) {
    NSIndexPath *ip = orig_ipForFeedEntryIndex ? orig_ipForFeedEntryIndex(self, _cmd, idx) : nil;
    if (ip && ip.section == [self categoriesSection] && ip.row >= 1) {
        return [NSIndexPath indexPathForRow:(ip.row - 1) inSection:ip.section];
    }
    return ip;
}

// --- Modern YouTube Fullscreen Player Controls (Seek +-10s, Center Play/Pause, Speed, Screen Lock) ---

@interface NSObject (YTVFullscreenCompat)
- (NSInteger)playerViewLayout;
- (UIView *)autoHideView;
- (id)delegate;
- (UIButton *)previousButton;
- (UIButton *)nextButton;
- (id)videoPlayerOverlayView;
- (id)videoPlayerOverlayViewControllerDelegate;
- (void)didPressPlay;
- (void)didPressPause;
- (void)didPressReplay;
- (void)didStartScrubbing;
- (void)didSeekToTime:(double)time;
- (void)didEndScrubbing;
- (double)currentVideoMediaTime;
- (BOOL)isVideoFinished;
- (void)resetAutoHideTimer;
- (void)setMediaTime:(double)time;
- (void)setAutoHideViewAlpha:(CGFloat)alpha;
- (double)totalMediaTime;
- (BOOL)isLive;
@end

static float gYTVPlaybackRate = 1.0f;
static const void *kYTVFSControlsKey = &kYTVFSControlsKey;

typedef struct {
    CGFloat x1, y1, x2, y2;
} YTVDeadRect;

static BOOL YTVDeadZonesIntersectsFixedRect(CGRect fixedRect) {
    static time_t lastMtime = 0;
    static CFAbsoluteTime lastStatTs = 0.0;
    static BOOL enabled = NO;
    static YTVDeadRect rects[16];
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
                                rects[cnt++] = (YTVDeadRect){ x1, y1, x2, y2 };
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

static BOOL YTVRectSafeInOverlay(UIView *ov, CGRect rectInOverlay) {
    if (!ov) return YES;
    UIScreen *scr = [UIScreen mainScreen];
    id fixedSpace = (scr && [scr respondsToSelector:@selector(fixedCoordinateSpace)]) ? scr.fixedCoordinateSpace : nil;
    if (!fixedSpace || ![ov respondsToSelector:@selector(convertRect:toCoordinateSpace:)]) {
        return YES;
    }
    CGRect fixedR = [ov convertRect:CGRectInset(rectInOverlay, -3.0f, -3.0f) toCoordinateSpace:fixedSpace];
    return !YTVDeadZonesIntersectsFixedRect(fixedR);
}

static UIImage *YTVDrawSkipTrackIcon(BOOL isNext, CGSize sz) {
    UIGraphicsBeginImageContextWithOptions(sz, NO, 0.0f);
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    if (!ctx) {
        UIGraphicsEndImageContext();
        return nil;
    }
    [[UIColor whiteColor] setFill];
    CGFloat w = sz.width, h = sz.height;
    if (isNext) {
        CGContextBeginPath(ctx);
        CGContextMoveToPoint(ctx, w * 0.24f, h * 0.24f);
        CGContextAddLineToPoint(ctx, w * 0.68f, h * 0.50f);
        CGContextAddLineToPoint(ctx, w * 0.24f, h * 0.76f);
        CGContextClosePath(ctx);
        CGContextFillPath(ctx);
        CGContextFillRect(ctx, CGRectMake(w * 0.72f, h * 0.25f, 3.0f, h * 0.50f));
    } else {
        CGContextFillRect(ctx, CGRectMake(w * 0.22f, h * 0.25f, 3.0f, h * 0.50f));
        CGContextBeginPath(ctx);
        CGContextMoveToPoint(ctx, w * 0.32f, h * 0.50f);
        CGContextAddLineToPoint(ctx, w * 0.76f, h * 0.24f);
        CGContextAddLineToPoint(ctx, w * 0.76f, h * 0.76f);
        CGContextClosePath(ctx);
        CGContextFillPath(ctx);
    }
    UIImage *img = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return [img imageWithRenderingMode:UIImageRenderingModeAlwaysOriginal];
}

static UIImage *YTVDrawSeekIcon(BOOL forward, CGSize sz) {
    UIGraphicsBeginImageContextWithOptions(sz, NO, 0.0f);
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    if (!ctx) return nil;

    [[UIColor whiteColor] setStroke];
    [[UIColor whiteColor] setFill];

    CGPoint c = CGPointMake(sz.width * 0.5f, sz.height * 0.5f);
    CGFloat r = 16.5f;
    UIBezierPath *arc = [UIBezierPath bezierPath];
    arc.lineWidth = 2.2f;
    arc.lineCapStyle = kCGLineCapRound;

    if (forward) {
        // Gap at top-right (-60deg..0deg), clockwise arc with arrowhead pointing right/down
        [arc addArcWithCenter:c radius:r startAngle:(CGFloat)(-M_PI * 0.25) endAngle:(CGFloat)(M_PI * 1.40) clockwise:YES];
        [arc stroke];
        CGFloat ang = (CGFloat)(-M_PI * 0.25);
        CGPoint tip = CGPointMake(c.x + r * cosf(ang), c.y + r * sinf(ang));
        UIBezierPath *tri = [UIBezierPath bezierPath];
        [tri moveToPoint:CGPointMake(tip.x + 3.0f, tip.y + 1.5f)];
        [tri addLineToPoint:CGPointMake(tip.x - 5.5f, tip.y + 1.5f)];
        [tri addLineToPoint:CGPointMake(tip.x + 1.5f, tip.y - 5.5f)];
        [tri closePath];
        [tri fill];
    } else {
        // Counter-clockwise arc with arrowhead at top-left
        [arc addArcWithCenter:c radius:r startAngle:(CGFloat)(-M_PI * 0.75) endAngle:(CGFloat)(M_PI * 0.60) clockwise:NO];
        [arc stroke];
        CGFloat ang = (CGFloat)(-M_PI * 0.75);
        CGPoint tip = CGPointMake(c.x + r * cosf(ang), c.y + r * sinf(ang));
        UIBezierPath *tri = [UIBezierPath bezierPath];
        [tri moveToPoint:CGPointMake(tip.x - 3.0f, tip.y + 1.5f)];
        [tri addLineToPoint:CGPointMake(tip.x + 5.5f, tip.y + 1.5f)];
        [tri addLineToPoint:CGPointMake(tip.x - 1.5f, tip.y - 5.5f)];
        [tri closePath];
        [tri fill];
    }

    NSString *num = @"10";
    UIFont *font = [UIFont boldSystemFontOfSize:11.5f];
    NSDictionary *attrs = @{NSFontAttributeName: font, NSForegroundColorAttributeName: [UIColor whiteColor]};
    CGSize tsz = [num sizeWithAttributes:attrs];
    [num drawAtPoint:CGPointMake(c.x - tsz.width * 0.5f, c.y - tsz.height * 0.5f + 0.5f) withAttributes:attrs];

    UIImage *img = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return [img imageWithRenderingMode:UIImageRenderingModeAlwaysOriginal];
}

static UIImage *YTVDrawCenterTransportIcon(NSInteger mode, CGSize sz) {
    // mode: 0 = Play triangle, 1 = Pause bars, 2 = Replay
    UIGraphicsBeginImageContextWithOptions(sz, NO, 0.0f);
    [[UIColor whiteColor] setFill];
    [[UIColor whiteColor] setStroke];
    CGPoint c = CGPointMake(sz.width * 0.5f, sz.height * 0.5f);

    if (mode == 1) {
        UIBezierPath *left = [UIBezierPath bezierPathWithRoundedRect:CGRectMake(c.x - 9.0f, c.y - 11.5f, 6.0f, 23.0f) cornerRadius:1.8f];
        UIBezierPath *right = [UIBezierPath bezierPathWithRoundedRect:CGRectMake(c.x + 3.0f, c.y - 11.5f, 6.0f, 23.0f) cornerRadius:1.8f];
        [left fill];
        [right fill];
    } else if (mode == 2) {
        CGFloat r = 13.5f;
        UIBezierPath *arc = [UIBezierPath bezierPathWithArcCenter:c radius:r startAngle:(CGFloat)(-M_PI * 0.68) endAngle:(CGFloat)(M_PI * 0.92) clockwise:NO];
        arc.lineWidth = 2.8f;
        arc.lineCapStyle = kCGLineCapRound;
        [arc stroke];
        CGFloat ang = (CGFloat)(-M_PI * 0.68);
        CGPoint tip = CGPointMake(c.x + r * cosf(ang), c.y + r * sinf(ang));
        UIBezierPath *tri = [UIBezierPath bezierPath];
        [tri moveToPoint:CGPointMake(tip.x - 3.0f, tip.y + 2.0f)];
        [tri addLineToPoint:CGPointMake(tip.x + 6.5f, tip.y + 1.5f)];
        [tri addLineToPoint:CGPointMake(tip.x - 1.5f, tip.y - 6.0f)];
        [tri closePath];
        [tri fill];
    } else {
        UIBezierPath *tri = [UIBezierPath bezierPath];
        [tri moveToPoint:CGPointMake(c.x - 8.0f, c.y - 12.0f)];
        [tri addLineToPoint:CGPointMake(c.x + 12.5f, c.y)];
        [tri addLineToPoint:CGPointMake(c.x - 8.0f, c.y + 12.0f)];
        [tri closePath];
        [tri fill];
    }

    UIImage *img = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return [img imageWithRenderingMode:UIImageRenderingModeAlwaysOriginal];
}

static UIImage *YTVDrawPadlockIcon(BOOL unlocked, CGSize sz) {
    UIGraphicsBeginImageContextWithOptions(sz, NO, 0.0f);
    [[UIColor whiteColor] setStroke];
    [[UIColor whiteColor] setFill];

    CGRect body = CGRectMake(2.5f, 6.2f, 9.0f, 6.3f);
    UIBezierPath *bpath = [UIBezierPath bezierPathWithRoundedRect:body cornerRadius:1.4f];
    [bpath fill];

    UIBezierPath *shackle = [UIBezierPath bezierPath];
    shackle.lineWidth = 1.6f;
    if (unlocked) {
        [shackle addArcWithCenter:CGPointMake(9.5f, 5.2f) radius:2.7f startAngle:(CGFloat)M_PI endAngle:(CGFloat)(M_PI * 2.0) clockwise:YES];
        [shackle moveToPoint:CGPointMake(6.8f, 5.2f)];
        [shackle addLineToPoint:CGPointMake(6.8f, 6.4f)];
    } else {
        [shackle addArcWithCenter:CGPointMake(7.0f, 5.2f) radius:2.7f startAngle:(CGFloat)M_PI endAngle:(CGFloat)(M_PI * 2.0) clockwise:YES];
        [shackle moveToPoint:CGPointMake(4.3f, 5.2f)];
        [shackle addLineToPoint:CGPointMake(4.3f, 6.4f)];
        [shackle moveToPoint:CGPointMake(9.7f, 5.2f)];
        [shackle addLineToPoint:CGPointMake(9.7f, 6.4f)];
    }
    [shackle stroke];

    UIImage *img = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return [img imageWithRenderingMode:UIImageRenderingModeAlwaysOriginal];
}

@interface YTVHitThroughContainerView : UIView
@end

@implementation YTVHitThroughContainerView

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    if (self.hidden || !self.userInteractionEnabled || self.alpha < 0.05f) {
        return nil;
    }
    for (UIView *sub in [self.subviews reverseObjectEnumerator]) {
        if (sub.hidden || !sub.userInteractionEnabled || sub.alpha < 0.05f) {
            continue;
        }
        CGPoint p = [sub convertPoint:point fromView:self];
        if (CGRectContainsPoint(CGRectInset(sub.bounds, -6.0f, -6.0f), p)) {
            UIView *hit = [sub hitTest:p withEvent:event];
            return hit ? hit : sub;
        }
    }
    return nil;
}

- (BOOL)pointInside:(CGPoint)point withEvent:(UIEvent *)event {
    return ([self hitTest:point withEvent:event] != nil);
}

@end

@interface YTVFullscreenControlsHolder : NSObject
@property (nonatomic, weak) UIView *overlayView;
@property (nonatomic, strong) YTVHitThroughContainerView *fsContainerView;
@property (nonatomic, strong) UIButton *inlinePrevBtn;
@property (nonatomic, strong) UIButton *inlineNextBtn;
@property (nonatomic, strong) UIButton *rewindBtn;
@property (nonatomic, strong) UIButton *centerPlayBtn;
@property (nonatomic, strong) UIButton *forwardBtn;
@property (nonatomic, strong) UIButton *speedBtn;
@property (nonatomic, strong) UIButton *lockBtn;
@property (nonatomic, strong) UIView *lockShieldView;
@property (nonatomic, strong) UIButton *unlockPillBtn;
@property (nonatomic, assign) NSInteger playMode; // 0=play, 1=pause, 2=replay
@property (nonatomic, assign) BOOL screenLocked;
@property (nonatomic, assign) NSInteger lockHintToken;
@property (nonatomic, assign) NSInteger lastLoggedLayout;
@property (nonatomic, assign) CGSize lastLoggedSize;
@end

static NSString *YTVFormatSpeedTitle(float rate) {
    if (fabsf(rate - 1.25f) < 0.02f) return @"Tốc độ 1.25x";
    if (fabsf(rate - 1.5f) < 0.02f) return @"Tốc độ 1.5x";
    if (fabsf(rate - 2.0f) < 0.02f) return @"Tốc độ 2x";
    if (fabsf(rate - 0.75f) < 0.02f) return @"Tốc độ 0.75x";
    return @"Tốc độ 1x";
}

@implementation YTVFullscreenControlsHolder

- (id)overlayController {
    UIView *ov = self.overlayView;
    if (!ov) return nil;
    Class ovcCls = objc_getClass("YTVideoPlayerOverlayViewController");
    if (!ovcCls) ovcCls = objc_getClass("YTPlayerOverlayViewController");
    UIResponder *r = [ov nextResponder];
    while (r) {
        if (ovcCls && [r isKindOfClass:ovcCls]) return r;
        if ([r respondsToSelector:@selector(resetAutoHideTimer)]) return r;
        r = [r nextResponder];
    }
    id del = [ov respondsToSelector:@selector(delegate)] ? [ov delegate] : YTVGetIvarId(ov, "_delegate");
    if (del && [del respondsToSelector:@selector(resetAutoHideTimer)]) return del;
    return nil;
}

- (id)playerViewController {
    UIView *ov = self.overlayView;
    if (!ov) return nil;
    id del = [ov respondsToSelector:@selector(delegate)] ? [ov delegate] : YTVGetIvarId(ov, "_delegate");
    if (del && ([del respondsToSelector:@selector(didPressPlay)] || [del respondsToSelector:@selector(didSeekToTime:)])) {
        return del;
    }
    UIView *playerBar = (UIView *)YTVGetIvarId(ov, "_playerBarView");
    if (playerBar) {
        id barDel = [playerBar respondsToSelector:@selector(delegate)] ? [playerBar delegate] : YTVGetIvarId(playerBar, "_delegate");
        if (barDel && ([barDel respondsToSelector:@selector(didPressPlay)] || [barDel respondsToSelector:@selector(didSeekToTime:)])) {
            return barDel;
        }
    }
    id ovc = [self overlayController];
    if (ovc) {
        if ([ovc respondsToSelector:@selector(videoPlayerOverlayViewControllerDelegate)]) {
            id vdel = [ovc videoPlayerOverlayViewControllerDelegate];
            if (vdel && ([vdel respondsToSelector:@selector(didPressPlay)] || [vdel respondsToSelector:@selector(didSeekToTime:)])) {
                return vdel;
            }
        }
        id odel = YTVGetIvarId(ovc, "_delegate");
        if (odel && ([odel respondsToSelector:@selector(didPressPlay)] || [odel respondsToSelector:@selector(didSeekToTime:)])) {
            return odel;
        }
    }
    Class pvcCls = objc_getClass("YTPlayerViewController");
    UIResponder *r = [ov nextResponder];
    while (r) {
        if (pvcCls && [r isKindOfClass:pvcCls]) return r;
        if ([r respondsToSelector:@selector(didPressPlay)] || [r respondsToSelector:@selector(didSeekToTime:)]) return r;
        r = [r nextResponder];
    }
    return nil;
}

- (void)touchAutoHideReset {
    id ovc = [self overlayController];
    if (ovc && [ovc respondsToSelector:@selector(resetAutoHideTimer)]) {
        [ovc resetAutoHideTimer];
    }
}

- (void)ensureViewsCreated {
    if (self.fsContainerView) return;

    self.fsContainerView = [[YTVHitThroughContainerView alloc] initWithFrame:CGRectZero];
    self.fsContainerView.backgroundColor = [UIColor clearColor];
    self.fsContainerView.userInteractionEnabled = YES;
    self.fsContainerView.hidden = YES;

    self.inlinePrevBtn = [UIButton buttonWithType:UIButtonTypeCustom];
    self.inlinePrevBtn.tag = 9107;
    self.inlinePrevBtn.backgroundColor = [UIColor colorWithWhite:0.0f alpha:0.52f];
    self.inlinePrevBtn.layer.cornerRadius = 21.0f;
    self.inlinePrevBtn.clipsToBounds = YES;
    [self.inlinePrevBtn setImage:YTVDrawSkipTrackIcon(NO, CGSizeMake(24.0f, 24.0f)) forState:UIControlStateNormal];
    [self.inlinePrevBtn addTarget:self action:@selector(onInlinePrevTap) forControlEvents:UIControlEventTouchUpInside];

    self.inlineNextBtn = [UIButton buttonWithType:UIButtonTypeCustom];
    self.inlineNextBtn.tag = 9108;
    self.inlineNextBtn.backgroundColor = [UIColor colorWithWhite:0.0f alpha:0.52f];
    self.inlineNextBtn.layer.cornerRadius = 21.0f;
    self.inlineNextBtn.clipsToBounds = YES;
    [self.inlineNextBtn setImage:YTVDrawSkipTrackIcon(YES, CGSizeMake(24.0f, 24.0f)) forState:UIControlStateNormal];
    [self.inlineNextBtn addTarget:self action:@selector(onInlineNextTap) forControlEvents:UIControlEventTouchUpInside];

    self.rewindBtn = [UIButton buttonWithType:UIButtonTypeCustom];
    self.rewindBtn.tag = 9101;
    self.rewindBtn.backgroundColor = [UIColor colorWithWhite:0.0f alpha:0.48f];
    self.rewindBtn.layer.cornerRadius = 26.0f;
    self.rewindBtn.clipsToBounds = YES;
    [self.rewindBtn setImage:YTVDrawSeekIcon(NO, CGSizeMake(44.0f, 44.0f)) forState:UIControlStateNormal];
    [self.rewindBtn addTarget:self action:@selector(onRewindTap) forControlEvents:UIControlEventTouchUpInside];

    self.centerPlayBtn = [UIButton buttonWithType:UIButtonTypeCustom];
    self.centerPlayBtn.tag = 9102;
    self.centerPlayBtn.backgroundColor = [UIColor colorWithWhite:0.0f alpha:0.55f];
    self.centerPlayBtn.layer.cornerRadius = 32.0f;
    self.centerPlayBtn.clipsToBounds = YES;
    self.playMode = 1;
    [self.centerPlayBtn setImage:YTVDrawCenterTransportIcon(1, CGSizeMake(48.0f, 48.0f)) forState:UIControlStateNormal];
    [self.centerPlayBtn addTarget:self action:@selector(onCenterPlayTap) forControlEvents:UIControlEventTouchUpInside];

    self.forwardBtn = [UIButton buttonWithType:UIButtonTypeCustom];
    self.forwardBtn.tag = 9103;
    self.forwardBtn.backgroundColor = [UIColor colorWithWhite:0.0f alpha:0.48f];
    self.forwardBtn.layer.cornerRadius = 26.0f;
    self.forwardBtn.clipsToBounds = YES;
    [self.forwardBtn setImage:YTVDrawSeekIcon(YES, CGSizeMake(44.0f, 44.0f)) forState:UIControlStateNormal];
    [self.forwardBtn addTarget:self action:@selector(onForwardTap) forControlEvents:UIControlEventTouchUpInside];

    self.speedBtn = [UIButton buttonWithType:UIButtonTypeCustom];
    self.speedBtn.tag = 9104;
    self.speedBtn.backgroundColor = [UIColor colorWithWhite:0.08f alpha:0.70f];
    self.speedBtn.layer.cornerRadius = 15.0f;
    self.speedBtn.layer.borderWidth = 1.0f;
    self.speedBtn.layer.borderColor = [UIColor colorWithWhite:1.0f alpha:0.25f].CGColor;
    self.speedBtn.titleLabel.font = [UIFont boldSystemFontOfSize:12.0f];
    [self.speedBtn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    [self.speedBtn setTitle:YTVFormatSpeedTitle(gYTVPlaybackRate) forState:UIControlStateNormal];
    [self.speedBtn addTarget:self action:@selector(onSpeedTap) forControlEvents:UIControlEventTouchUpInside];

    self.lockBtn = [UIButton buttonWithType:UIButtonTypeCustom];
    self.lockBtn.tag = 9105;
    self.lockBtn.backgroundColor = [UIColor colorWithWhite:0.08f alpha:0.70f];
    self.lockBtn.layer.cornerRadius = 15.0f;
    self.lockBtn.layer.borderWidth = 1.0f;
    self.lockBtn.layer.borderColor = [UIColor colorWithWhite:1.0f alpha:0.25f].CGColor;
    self.lockBtn.titleLabel.font = [UIFont boldSystemFontOfSize:12.0f];
    [self.lockBtn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    [self.lockBtn setImage:YTVDrawPadlockIcon(NO, CGSizeMake(14.0f, 14.0f)) forState:UIControlStateNormal];
    [self.lockBtn setTitle:@" Khóa" forState:UIControlStateNormal];
    [self.lockBtn addTarget:self action:@selector(onLockTap) forControlEvents:UIControlEventTouchUpInside];

    self.lockShieldView = [[UIView alloc] initWithFrame:CGRectZero];
    self.lockShieldView.backgroundColor = [UIColor colorWithWhite:0.0f alpha:0.01f];
    self.lockShieldView.hidden = YES;
    self.lockShieldView.userInteractionEnabled = YES;
    UITapGestureRecognizer *shieldTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(onShieldTap)];
    [self.lockShieldView addGestureRecognizer:shieldTap];

    self.unlockPillBtn = [UIButton buttonWithType:UIButtonTypeCustom];
    self.unlockPillBtn.tag = 9106;
    self.unlockPillBtn.backgroundColor = [UIColor colorWithWhite:0.08f alpha:0.86f];
    self.unlockPillBtn.layer.cornerRadius = 19.0f;
    self.unlockPillBtn.layer.borderWidth = 1.2f;
    self.unlockPillBtn.layer.borderColor = [UIColor colorWithWhite:1.0f alpha:0.35f].CGColor;
    self.unlockPillBtn.titleLabel.font = [UIFont boldSystemFontOfSize:13.0f];
    [self.unlockPillBtn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    [self.unlockPillBtn setImage:YTVDrawPadlockIcon(YES, CGSizeMake(14.0f, 14.0f)) forState:UIControlStateNormal];
    [self.unlockPillBtn setTitle:@" Đã khóa • Chạm để mở" forState:UIControlStateNormal];
    [self.unlockPillBtn addTarget:self action:@selector(onUnlockTap) forControlEvents:UIControlEventTouchUpInside];
    [self.lockShieldView addSubview:self.unlockPillBtn];
}

- (void)syncPlayIconFromPlayer {
    id pvc = [self playerViewController];
    id ml = YTVGetIvarId(pvc, "_player");
    AVPlayer *avp = (AVPlayer *)YTVGetIvarId(ml, "_player");
    if ([avp isKindOfClass:[AVPlayer class]]) {
        NSInteger mode = (avp.rate > 0.0f) ? 1 : ((pvc && [pvc respondsToSelector:@selector(isVideoFinished)] && [pvc isVideoFinished]) ? 2 : 0);
        if (mode != self.playMode) {
            self.playMode = mode;
            [self.centerPlayBtn setImage:YTVDrawCenterTransportIcon(mode, CGSizeMake(48.0f, 48.0f)) forState:UIControlStateNormal];
        }
    }
}

- (void)setPlayMode:(NSInteger)mode updateImage:(BOOL)update {
    _playMode = mode;
    if (update && self.centerPlayBtn) {
        [self.centerPlayBtn setImage:YTVDrawCenterTransportIcon(mode, CGSizeMake(48.0f, 48.0f)) forState:UIControlStateNormal];
    }
}

- (void)seekByDelta:(double)delta {
    id pvc = [self playerViewController];
    if (!pvc) {
        YTVLog(@"FS seekByDelta=%.1f aborted: playerViewController is nil", delta);
        return;
    }
    id ml = YTVGetIvarId(pvc, "_player");
    if (ml && [ml respondsToSelector:@selector(isLive)] && [ml isLive]) return;

    AVPlayer *avp = (AVPlayer *)YTVGetIvarId(ml, "_player");
    BOOL wasPlaying = YTVIsMLPlayingOrBuffering(ml, avp) || gYTVNowPlayingLastPlaying;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (now < gYTVScrubWindowUntil) wasPlaying = gYTVScrubShouldResume;
    gYTVScrubShouldResume = wasPlaying;
    gYTVScrubWindowUntil = now + 2.5;
    if (pvc) YTVSetIvarChar(pvc, "_wasPlayingBeforeSeeking", wasPlaying ? 1 : 0);
    if (ml) {
        YTVSetIvarChar(ml, "_pendingPlay", wasPlaying ? 1 : 0);
        if (wasPlaying) YTVSetIvarChar(ml, "_manuallyPaused", 0);
    }

    double cur = [pvc respondsToSelector:@selector(currentVideoMediaTime)] ? [pvc currentVideoMediaTime] : 0.0;
    if (cur <= 0.001 && ml && [ml respondsToSelector:@selector(currentMediaTime)]) {
        double mlCur = ((double (*)(id, SEL))objc_msgSend)(ml, @selector(currentMediaTime));
        if (mlCur > cur) cur = mlCur;
    }
    double dur = (ml && [ml respondsToSelector:@selector(totalMediaTime)]) ? [ml totalMediaTime] : 0.0;
    double target = cur + delta;
    if (target < 0.0) target = 0.0;
    if (dur > 1.0 && target > dur - 0.5) target = dur - 0.5;

    YTVLog(@"FS seek delta=%.0f cur=%.2f target=%.2f dur=%.2f wasPlay=%d (pvc=%@)",
           delta, cur, target, dur, wasPlaying, NSStringFromClass([pvc class]));
    if ([pvc respondsToSelector:@selector(didStartScrubbing)]) [pvc didStartScrubbing];
    if ([pvc respondsToSelector:@selector(didSeekToTime:)]) {
        [pvc didSeekToTime:target];
    } else if (ml && [ml respondsToSelector:@selector(seekToTime:)]) {
        ((void (*)(id, SEL, double))objc_msgSend)(ml, @selector(seekToTime:), target);
    }
    if ([pvc respondsToSelector:@selector(didEndScrubbing)]) [pvc didEndScrubbing];
    if (wasPlaying && ml && (![avp isKindOfClass:[AVPlayer class]] || avp.rate < 0.01f)) {
        if ([ml respondsToSelector:@selector(play)]) ((void (*)(id, SEL))objc_msgSend)(ml, @selector(play));
    }

    UIView *ov = self.overlayView;
    if (ov && [ov respondsToSelector:@selector(setMediaTime:)]) {
        [ov setMediaTime:target];
    }
    [self touchAutoHideReset];
}

- (void)onRewindTap { [self seekByDelta:-10.0]; }
- (void)onForwardTap { [self seekByDelta:10.0]; }

- (id)watchViewController {
    id pvc = [self playerViewController];
    id w = pvc ? YTVFindWatchVCFromPlayerVC(pvc) : nil;
    return w ?: YTVFindActiveWatchVC();
}

- (void)onInlinePrevTap {
    id watchVC = [self watchViewController];
    if (!watchVC) return;
    YTVLog(@"Inline prev tap (watchVC=%@)", NSStringFromClass([watchVC class]));
    if ([watchVC respondsToSelector:@selector(didPressPrevious)]) {
        ((void (*)(id, SEL))objc_msgSend)(watchVC, @selector(didPressPrevious));
    } else {
        NSString *curVid = YTVGetIvarId(watchVC, "_video") ? YTVObjCallId(YTVGetIvarId(watchVC, "_video"), "ID") : nil;
        id oldWS = YTVGetIvarId(watchVC, "_watchState");
        YTVHandleWatchDidPressPreviousFallback(watchVC, oldWS, curVid);
    }
    [self touchAutoHideReset];
}

- (void)onInlineNextTap {
    id watchVC = [self watchViewController];
    if (!watchVC) return;
    YTVLog(@"Inline next tap (watchVC=%@)", NSStringFromClass([watchVC class]));
    if ([watchVC respondsToSelector:@selector(didPressNext)]) {
        ((void (*)(id, SEL))objc_msgSend)(watchVC, @selector(didPressNext));
    } else {
        NSString *curVid = YTVGetIvarId(watchVC, "_video") ? YTVObjCallId(YTVGetIvarId(watchVC, "_video"), "ID") : nil;
        id oldWS = YTVGetIvarId(watchVC, "_watchState");
        YTVHandleWatchDidPressNextFallback(watchVC, oldWS, curVid, YES, @"inline-next");
    }
    [self touchAutoHideReset];
}

- (void)onCenterPlayTap {
    id pvc = [self playerViewController];
    if (!pvc) {
        YTVLog(@"FS onCenterPlayTap aborted: playerViewController is nil");
        return;
    }
    id ml = YTVGetIvarId(pvc, "_player");
    AVPlayer *avp = (AVPlayer *)YTVGetIvarId(ml, "_player");

    BOOL finished = ([pvc respondsToSelector:@selector(isVideoFinished)] && [pvc isVideoFinished]);
    BOOL playing = YTVIsMLPlayingOrBuffering(ml, avp);
    if (!playing && !finished && self.playMode == 1 && !avp) {
        playing = YES;
    }
    YTVLog(@"Overlay playTap playing=%d finished=%d mode=%ld pvc=%@",
           playing, finished, (long)self.playMode, NSStringFromClass([pvc class]));

    if (finished) {
        gYTVScrubShouldResume = YES;
        if ([pvc respondsToSelector:@selector(didPressReplay)]) [pvc didPressReplay];
        else if ([pvc respondsToSelector:@selector(didPressPlay)]) [pvc didPressPlay];
        [self setPlayMode:1 updateImage:YES];
    } else if (playing) {
        gYTVScrubShouldResume = NO;
        gYTVScrubWindowUntil = 0.0;
        gYTVManualPauseDepth++;
        if ([pvc respondsToSelector:@selector(didPressPause)]) [pvc didPressPause];
        else if (ml && [ml respondsToSelector:@selector(pause)]) ((void (*)(id, SEL))objc_msgSend)(ml, @selector(pause));
        gYTVManualPauseDepth--;
        [self setPlayMode:0 updateImage:YES];
    } else {
        if ([pvc respondsToSelector:@selector(didPressPlay)]) [pvc didPressPlay];
        else if (ml && [ml respondsToSelector:@selector(play)]) ((void (*)(id, SEL))objc_msgSend)(ml, @selector(play));
        [self setPlayMode:1 updateImage:YES];
    }
    [self touchAutoHideReset];
}

- (void)onSpeedTap {
    if (fabsf(gYTVPlaybackRate - 1.0f) < 0.02f) gYTVPlaybackRate = 1.25f;
    else if (fabsf(gYTVPlaybackRate - 1.25f) < 0.02f) gYTVPlaybackRate = 1.5f;
    else if (fabsf(gYTVPlaybackRate - 1.5f) < 0.02f) gYTVPlaybackRate = 2.0f;
    else if (fabsf(gYTVPlaybackRate - 2.0f) < 0.02f) gYTVPlaybackRate = 0.75f;
    else gYTVPlaybackRate = 1.0f;

    [self.speedBtn setTitle:YTVFormatSpeedTitle(gYTVPlaybackRate) forState:UIControlStateNormal];

    id pvc = [self playerViewController];
    id ml = YTVGetIvarId(pvc, "_player");
    AVPlayer *avp = (AVPlayer *)YTVGetIvarId(ml, "_player");
    if ([avp isKindOfClass:[AVPlayer class]] && avp.rate > 0.0f) {
        avp.rate = gYTVPlaybackRate;
    }
    YTVUpdateNowPlayingInfo(pvc, YES, -1);
    [self touchAutoHideReset];
}

- (void)flashUnlockPillHint {
    self.unlockPillBtn.alpha = 1.0f;
    self.unlockPillBtn.hidden = NO;
    NSInteger tok = ++self.lockHintToken;
    __weak YTVFullscreenControlsHolder *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.4 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        YTVFullscreenControlsHolder *strongSelf = weakSelf;
        if (!strongSelf || !strongSelf.screenLocked || strongSelf.lockHintToken != tok) return;
        [UIView animateWithDuration:0.25 animations:^{
            strongSelf.unlockPillBtn.alpha = 0.0f;
        }];
    });
}

- (void)applyScreenLocked:(BOOL)locked {
    self.screenLocked = locked;
    UIView *ov = self.overlayView;
    UIView *hud = (ov && [ov respondsToSelector:@selector(autoHideView)]) ? [ov autoHideView] : nil;

    if (locked) {
        if (self.fsContainerView) {
            self.fsContainerView.hidden = YES;
        }
        if (hud) {
            hud.hidden = YES;
            hud.userInteractionEnabled = NO;
        }
        self.lockShieldView.hidden = NO;
        [ov bringSubviewToFront:self.lockShieldView];
        [self flashUnlockPillHint];
    } else {
        self.lockHintToken++;
        self.lockShieldView.hidden = YES;
        self.unlockPillBtn.alpha = 0.0f;
        if (hud) {
            hud.hidden = NO;
            hud.userInteractionEnabled = YES;
        }
        if (self.fsContainerView) {
            self.fsContainerView.hidden = NO;
            self.fsContainerView.alpha = hud ? hud.alpha : 1.0f;
            [ov bringSubviewToFront:self.fsContainerView];
        }
    }
}

- (void)onLockTap { [self applyScreenLocked:YES]; }
- (void)onShieldTap { [self flashUnlockPillHint]; }

- (void)onUnlockTap {
    [self applyScreenLocked:NO];
    [self touchAutoHideReset];
}

- (void)layoutForOverlay:(UIView *)ov {
    if (!ov) return;
    [self ensureViewsCreated];

    NSInteger layout = [ov respondsToSelector:@selector(playerViewLayout)] ? [ov playerViewLayout] : 0;
    CGRect b = ov.bounds;
    BOOL isFullscreen = (layout == 2 && b.size.width >= 480.0f && b.size.height >= 280.0f);
    BOOL isInline = (!isFullscreen && layout != 3 && b.size.width >= 260.0f && b.size.height >= 135.0f);

    if (layout != self.lastLoggedLayout ||
        fabs(b.size.width - self.lastLoggedSize.width) > 4.0f ||
        fabs(b.size.height - self.lastLoggedSize.height) > 4.0f) {
        self.lastLoggedLayout = layout;
        self.lastLoggedSize = b.size;
        YTVLog(@"Overlay layout=%ld size=%.0fx%.0f fs=%d inline=%d",
               (long)layout, b.size.width, b.size.height, isFullscreen, isInline);
    }

    if (!isFullscreen && !isInline) {
        if (self.screenLocked) {
            [self applyScreenLocked:NO];
        } else {
            self.lockShieldView.hidden = YES;
        }
        self.fsContainerView.hidden = YES;
        self.unlockPillBtn.alpha = 0.0f;
        return;
    }

    UIView *hud = [ov respondsToSelector:@selector(autoHideView)] ? [ov autoHideView] : nil;
    if (self.fsContainerView.superview != ov) [ov addSubview:self.fsContainerView];
    self.fsContainerView.frame = b;

    UIView *playerBar = (UIView *)YTVGetIvarId(ov, "_playerBarView");
    CGFloat barTop = (playerBar && !playerBar.hidden && playerBar.frame.size.height > 8.0f)
        ? CGRectGetMinY(playerBar.frame)
        : (b.size.height - (isFullscreen ? 52.0f : 44.0f));

    if (isInline) {
        if (self.screenLocked) [self applyScreenLocked:NO];
        self.lockShieldView.hidden = YES;
        self.unlockPillBtn.alpha = 0.0f;

        NSArray *allInline = @[self.inlinePrevBtn, self.centerPlayBtn, self.inlineNextBtn];
        for (UIButton *btn in allInline) {
            if (btn.superview != self.fsContainerView) [self.fsContainerView addSubview:btn];
            btn.hidden = NO;
        }
        for (UIButton *fsOnly in @[self.rewindBtn, self.forwardBtn, self.speedBtn, self.lockBtn]) {
            fsOnly.hidden = YES;
        }

        CGFloat playSz = 50.0f;
        CGFloat sideSz = 40.0f;
        CGFloat stepX = 68.0f;
        CGFloat baseCx = CGRectGetMidX(b);
        CGFloat baseCy = MIN(CGRectGetMidY(b) - 2.0f, barTop - 38.0f);
        if (baseCy < playSz * 0.5f + 8.0f) baseCy = playSz * 0.5f + 8.0f;
        CGFloat rightCx = MAX(stepX + sideSz * 0.5f + 8.0f, b.size.width - stepX - sideSz * 0.5f - 10.0f);

        CGPoint cands[6] = {
            CGPointMake(baseCx, baseCy),
            CGPointMake(rightCx, baseCy),
            CGPointMake(rightCx, MAX(playSz * 0.5f + 8.0f, barTop - 34.0f)),
            CGPointMake(baseCx, MAX(playSz * 0.5f + 8.0f, barTop - 34.0f)),
            CGPointMake(MIN(b.size.width - stepX - sideSz * 0.5f - 8.0f, b.size.width * 0.72f), baseCy),
            CGPointMake(MAX(stepX + sideSz * 0.5f + 8.0f, b.size.width * 0.28f), baseCy),
        };
        CGPoint chosen = cands[0];
        BOOL foundSafe = NO;
        for (int i = 0; i < 6; i++) {
            CGRect groupR = CGRectMake(cands[i].x - stepX - sideSz * 0.5f,
                                       cands[i].y - playSz * 0.5f,
                                       stepX * 2.0f + sideSz,
                                       playSz);
            if (CGRectGetMinX(groupR) >= 2.0f && CGRectGetMaxX(groupR) <= b.size.width - 2.0f &&
                CGRectGetMinY(groupR) >= 2.0f && CGRectGetMaxY(groupR) <= barTop - 2.0f &&
                YTVRectSafeInOverlay(ov, groupR)) {
                chosen = cands[i];
                foundSafe = YES;
                break;
            }
        }
        if (!foundSafe) {
            // Try compact spacing so all 3 fit outside deadzone even inside narrow inline frames
            CGFloat cPlay = 44.0f, cSide = 36.0f, cStep = 52.0f;
            CGFloat cRight = MAX(cStep + cSide * 0.5f + 6.0f, b.size.width - cStep - cSide * 0.5f - 8.0f);
            CGPoint cPts[3] = {
                CGPointMake(cRight, MAX(cPlay * 0.5f + 6.0f, barTop - 30.0f)),
                CGPointMake(baseCx, MAX(cPlay * 0.5f + 6.0f, barTop - 30.0f)),
                CGPointMake(cStep + cSide * 0.5f + 6.0f, MAX(cPlay * 0.5f + 6.0f, barTop - 30.0f)),
            };
            for (int i = 0; i < 3; i++) {
                CGRect groupR = CGRectMake(cPts[i].x - cStep - cSide * 0.5f,
                                           cPts[i].y - cPlay * 0.5f,
                                           cStep * 2.0f + cSide,
                                           cPlay);
                if (CGRectGetMinX(groupR) >= 2.0f && CGRectGetMaxX(groupR) <= b.size.width - 2.0f &&
                    YTVRectSafeInOverlay(ov, groupR)) {
                    chosen = cPts[i];
                    playSz = cPlay;
                    sideSz = cSide;
                    stepX = cStep;
                    foundSafe = YES;
                    break;
                }
            }
        }

        self.centerPlayBtn.layer.cornerRadius = playSz * 0.5f;
        self.inlinePrevBtn.layer.cornerRadius = sideSz * 0.5f;
        self.inlineNextBtn.layer.cornerRadius = sideSz * 0.5f;
        self.centerPlayBtn.frame = CGRectMake(chosen.x - playSz * 0.5f, chosen.y - playSz * 0.5f, playSz, playSz);
        self.inlinePrevBtn.frame = CGRectMake(chosen.x - stepX - sideSz * 0.5f, chosen.y - sideSz * 0.5f, sideSz, sideSz);
        self.inlineNextBtn.frame = CGRectMake(chosen.x + stepX - sideSz * 0.5f, chosen.y - sideSz * 0.5f, sideSz, sideSz);

        self.fsContainerView.hidden = hud ? hud.hidden : NO;
        self.fsContainerView.alpha = hud ? hud.alpha : 1.0f;
        [ov bringSubviewToFront:self.fsContainerView];
        return;
    }

    self.inlinePrevBtn.hidden = YES;
    self.inlineNextBtn.hidden = YES;
    self.centerPlayBtn.layer.cornerRadius = 32.0f;

    NSArray *btns = @[self.rewindBtn, self.centerPlayBtn, self.forwardBtn, self.speedBtn, self.lockBtn];
    for (UIButton *btn in btns) {
        if (btn.superview != self.fsContainerView) [self.fsContainerView addSubview:btn];
        btn.hidden = NO;
    }
    if (self.screenLocked) {
        self.fsContainerView.hidden = YES;
    } else {
        self.fsContainerView.hidden = hud ? hud.hidden : NO;
        self.fsContainerView.alpha = hud ? hud.alpha : 1.0f;
        [ov bringSubviewToFront:self.fsContainerView];
    }
    [self.speedBtn setTitle:YTVFormatSpeedTitle(gYTVPlaybackRate) forState:UIControlStateNormal];

    if (self.lockShieldView.superview != ov) [ov addSubview:self.lockShieldView];
    self.lockShieldView.frame = b;

    CGFloat cx = CGRectGetMidX(b);
    CGFloat cy = MIN(CGRectGetMidY(b) - 4.0f, barTop * 0.50f);

    self.centerPlayBtn.frame = CGRectMake(cx - 32.0f, cy - 32.0f, 64.0f, 64.0f);
    self.rewindBtn.frame     = CGRectMake(cx - 104.0f - 26.0f, cy - 26.0f, 52.0f, 52.0f);
    self.forwardBtn.frame    = CGRectMake(cx + 104.0f - 26.0f, cy - 26.0f, 52.0f, 52.0f);

    // Keep playlist previousButton / nextButton clear of -10s / +10s if shown
    UIButton *prevBtn = [ov respondsToSelector:@selector(previousButton)] ? [ov previousButton] : nil;
    UIButton *nextBtn = [ov respondsToSelector:@selector(nextButton)] ? [ov nextButton] : nil;
    if (prevBtn && !prevBtn.hidden && prevBtn.alpha > 0.05f && prevBtn.frame.size.width > 1.0f) {
        CGRect pf = prevBtn.frame;
        if (CGRectGetMaxX(pf) > CGRectGetMinX(self.rewindBtn.frame) - 14.0f) {
            pf.origin.x = CGRectGetMinX(self.rewindBtn.frame) - pf.size.width - 22.0f;
            pf.origin.y = cy - pf.size.height * 0.5f;
            prevBtn.frame = pf;
        }
    }
    if (nextBtn && !nextBtn.hidden && nextBtn.alpha > 0.05f && nextBtn.frame.size.width > 1.0f) {
        CGRect nf = nextBtn.frame;
        if (CGRectGetMinX(nf) < CGRectGetMaxX(self.forwardBtn.frame) + 14.0f) {
            nf.origin.x = CGRectGetMaxX(self.forwardBtn.frame) + 22.0f;
            nf.origin.y = cy - nf.size.height * 0.5f;
            nextBtn.frame = nf;
        }
    }

    CGFloat pillY = barTop - 42.0f;
    if (pillY < cy + 44.0f) pillY = cy + 44.0f;
    self.speedBtn.frame = CGRectMake(cx - 98.0f, pillY, 96.0f, 30.0f);
    self.lockBtn.frame  = CGRectMake(cx + 6.0f,  pillY, 84.0f, 30.0f);
    self.unlockPillBtn.frame = CGRectMake(cx - 115.0f, b.size.height - 86.0f, 230.0f, 38.0f);

    if (self.screenLocked) {
        [ov bringSubviewToFront:self.lockShieldView];
        if (hud) {
            hud.hidden = YES;
            hud.userInteractionEnabled = NO;
        }
    }
}

@end

static YTVFullscreenControlsHolder *YTVGetFSControls(UIView *ov) {
    if (!ov) return nil;
    YTVFullscreenControlsHolder *h = objc_getAssociatedObject(ov, kYTVFSControlsKey);
    if (!h) {
        h = [[YTVFullscreenControlsHolder alloc] init];
        h.overlayView = ov;
        objc_setAssociatedObject(ov, kYTVFSControlsKey, h, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return h;
}

static BOOL YTVIsRegularVideoOverlay(id ov) {
    if (!ov || ![ov isKindOfClass:objc_getClass("YTVideoPlayerOverlayView")]) return NO;
    if ([NSStringFromClass([ov class]) containsString:@"Ad"]) return NO;
    id del = [ov respondsToSelector:@selector(delegate)] ? [ov delegate] : YTVGetIvarId(ov, "_delegate");
    Class adOVC = objc_getClass("YTAdVideoPlayerOverlayViewController");
    if (adOVC && del && [del isKindOfClass:adOVC]) return NO;
    return YES;
}

static void (*orig_overlay_layoutSubviews)(id, SEL) = NULL;
static void hook_overlay_layoutSubviews(id self, SEL _cmd) {
    if (orig_overlay_layoutSubviews) orig_overlay_layoutSubviews(self, _cmd);
    if (!YTVIsRegularVideoOverlay(self)) return;
    YTVFullscreenControlsHolder *h = YTVGetFSControls((UIView *)self);
    [h layoutForOverlay:(UIView *)self];
    [h syncPlayIconFromPlayer];
}

static void (*orig_overlay_setLayout)(id, SEL, NSInteger) = NULL;
static void hook_overlay_setLayout(id self, SEL _cmd, NSInteger layout) {
    if (orig_overlay_setLayout) orig_overlay_setLayout(self, _cmd, layout);
    if (!YTVIsRegularVideoOverlay(self)) return;
    YTVFullscreenControlsHolder *h = YTVGetFSControls((UIView *)self);
    [h layoutForOverlay:(UIView *)self];
    [(UIView *)self setNeedsLayout];
}

static void (*orig_overlay_showPlay)(id, SEL) = NULL;
static void hook_overlay_showPlay(id self, SEL _cmd) {
    if (orig_overlay_showPlay) orig_overlay_showPlay(self, _cmd);
    YTVFullscreenControlsHolder *h = objc_getAssociatedObject(self, kYTVFSControlsKey);
    if (h) [h setPlayMode:0 updateImage:YES];
}

static void (*orig_overlay_showPause)(id, SEL) = NULL;
static void hook_overlay_showPause(id self, SEL _cmd) {
    if (orig_overlay_showPause) orig_overlay_showPause(self, _cmd);
    YTVFullscreenControlsHolder *h = objc_getAssociatedObject(self, kYTVFSControlsKey);
    if (h) [h setPlayMode:1 updateImage:YES];
}

static void (*orig_overlay_showReplay)(id, SEL) = NULL;
static void hook_overlay_showReplay(id self, SEL _cmd) {
    if (orig_overlay_showReplay) orig_overlay_showReplay(self, _cmd);
    YTVFullscreenControlsHolder *h = objc_getAssociatedObject(self, kYTVFSControlsKey);
    if (h) [h setPlayMode:2 updateImage:YES];
}

static UIView *(*orig_overlay_hitTest)(id, SEL, CGPoint, UIEvent *) = NULL;
static UIView *hook_overlay_hitTest(id self, SEL _cmd, CGPoint point, UIEvent *event) {
    if (YTVIsRegularVideoOverlay(self)) {
        YTVFullscreenControlsHolder *h = objc_getAssociatedObject(self, kYTVFSControlsKey);
        if (h) {
            if (h.screenLocked && h.lockShieldView && !h.lockShieldView.hidden) {
                if (h.unlockPillBtn && !h.unlockPillBtn.hidden && h.unlockPillBtn.alpha > 0.05f) {
                    CGPoint pUnlock = [h.unlockPillBtn convertPoint:point fromView:(UIView *)self];
                    if (CGRectContainsPoint(CGRectInset(h.unlockPillBtn.bounds, -6.0f, -6.0f), pUnlock)) {
                        return h.unlockPillBtn;
                    }
                }
                return h.lockShieldView;
            }
            if (h.fsContainerView && !h.fsContainerView.hidden && h.fsContainerView.alpha > 0.05f) {
                CGPoint pC = [h.fsContainerView convertPoint:point fromView:(UIView *)self];
                UIView *hit = [h.fsContainerView hitTest:pC withEvent:event];
                if (hit) return hit;
            }
        }
    }
    return orig_overlay_hitTest ? orig_overlay_hitTest(self, _cmd, point, event) : nil;
}

static void (*orig_overlay_setAutoHideAlpha)(id, SEL, CGFloat) = NULL;
static void hook_overlay_setAutoHideAlpha(id self, SEL _cmd, CGFloat alpha) {
    if (orig_overlay_setAutoHideAlpha) orig_overlay_setAutoHideAlpha(self, _cmd, alpha);
    YTVFullscreenControlsHolder *h = objc_getAssociatedObject(self, kYTVFSControlsKey);
    if (h && h.fsContainerView && !h.screenLocked) {
        NSInteger layout = [self respondsToSelector:@selector(playerViewLayout)] ? [self playerViewLayout] : 0;
        CGRect b = [(UIView *)self bounds];
        BOOL activeOv = ((layout == 2 && b.size.width >= 480.0f && b.size.height >= 280.0f) ||
                         (layout != 3 && b.size.width >= 260.0f && b.size.height >= 135.0f));
        if (activeOv) {
            h.fsContainerView.alpha = alpha;
            h.fsContainerView.hidden = (alpha < 0.02f);
        }
    }
}

static void (*orig_ovc_autoHideDidHide)(id, SEL) = NULL;
static void hook_ovc_autoHideDidHide(id self, SEL _cmd) {
    if (orig_ovc_autoHideDidHide) orig_ovc_autoHideDidHide(self, _cmd);
    UIView *ov = [self respondsToSelector:@selector(videoPlayerOverlayView)] ? [self videoPlayerOverlayView] : nil;
    YTVFullscreenControlsHolder *h = ov ? objc_getAssociatedObject(ov, kYTVFSControlsKey) : nil;
    if (h && h.fsContainerView) {
        h.fsContainerView.hidden = YES;
        h.fsContainerView.alpha = 0.0f;
    }
}

static void (*orig_ovc_autoHideWillShow)(id, SEL) = NULL;
static void hook_ovc_autoHideWillShow(id self, SEL _cmd) {
    if (orig_ovc_autoHideWillShow) orig_ovc_autoHideWillShow(self, _cmd);
    UIView *ov = [self respondsToSelector:@selector(videoPlayerOverlayView)] ? [self videoPlayerOverlayView] : nil;
    YTVFullscreenControlsHolder *h = ov ? objc_getAssociatedObject(ov, kYTVFSControlsKey) : nil;
    if (h && h.fsContainerView && !h.screenLocked) {
        NSInteger layout = [ov respondsToSelector:@selector(playerViewLayout)] ? [ov playerViewLayout] : 0;
        CGRect b = ov.bounds;
        BOOL activeOv = ((layout == 2 && b.size.width >= 480.0f && b.size.height >= 280.0f) ||
                         (layout != 3 && b.size.width >= 260.0f && b.size.height >= 135.0f));
        if (activeOv) {
            [h layoutForOverlay:ov];
            h.fsContainerView.hidden = NO;
            h.fsContainerView.alpha = 1.0f;
            [ov bringSubviewToFront:h.fsContainerView];
        }
    }
}

static BOOL (*orig_ovc_shouldReceiveTouch)(id, SEL, id, UITouch *) = NULL;
static BOOL hook_ovc_shouldReceiveTouch(id self, SEL _cmd, id gr, UITouch *touch) {
    if (touch && touch.view) {
        UIView *v = touch.view;
        while (v) {
            if ([v isKindOfClass:[YTVHitThroughContainerView class]] ||
                ([v isKindOfClass:[UIButton class]] && v.tag >= 9101 && v.tag <= 9199)) {
                return NO;
            }
            if ([v isKindOfClass:objc_getClass("YTVideoPlayerOverlayView")]) break;
            v = v.superview;
        }
    }
    return orig_ovc_shouldReceiveTouch ? orig_ovc_shouldReceiveTouch(self, _cmd, gr, touch) : YES;
}

@interface NSObject (YTVRemoteMediaCompat)
- (NSString *)ID;
- (NSString *)title;
- (NSString *)uploaderDisplayName;
- (NSDictionary *)thumbnailURLs;
- (unsigned int)duration;
- (id)video;
- (double)currentVideoMediaTime;
- (double)totalMediaTime;
- (void)didPressPlay;
- (void)didPressPause;
- (void)didPressNext;
- (void)didPressPrevious;
- (void)didSeekToTime:(double)time;
- (BOOL)hasPreviousVideo;
@end

static id gYTVAutoNextLock = nil;
static NSMutableArray *gYTVRecentVideoIDs = nil;
static NSMutableArray *gYTVHistoryList = nil;
static NSInteger gYTVHistoryIdx = -1;
static __weak id gYTVActiveWatchVC = nil;
static __weak id gYTVActivePlayerVC = nil;
static NSString *gYTVAutoNextPendingForVid = nil;
static CFAbsoluteTime gYTVAutoNextLastTriggerTime = 0;
static CFAbsoluteTime gYTVAutoNextTransitionTime = 0;
static CFAbsoluteTime gYTVRemoteNextCmdTime = 0;
static NSInteger gYTVAutoNextFailCount = 0;
static NSString *gYTVAutoNextLastErrVid = nil;
static CFAbsoluteTime gYTVAutoNextLastErrTime = 0;
static NSURLSession *gYTVAutoNextSession = nil;
static BOOL gYTVInBackground = NO;
static UIBackgroundTaskIdentifier gYTVAutoNextBgTask = 0;
static NSInteger gYTVAutoNextBgTaskSeq = 0;
static BOOL gYTVBkgPrefCached = YES;
static CFAbsoluteTime gYTVBkgPrefTime = 0;
static NSString *gYTVArtworkVid = nil;
static MPMediaItemArtwork *gYTVArtworkObj = nil;
static NSString *gYTVArtworkLoadingVid = nil;
static NSString *gYTVNowPlayingLastVid = nil;
static double gYTVNowPlayingLastCur = -1.0;
static float gYTVNowPlayingLastRate = -1.0f;
static CFAbsoluteTime gYTVNowPlayingLastSyncTime = 0.0;
static BOOL gYTVNowPlayingHadArt = NO;
static BOOL gYTVNavigatingHistory = NO;
static NSString *gYTVNavigatingVid = nil;
static CFAbsoluteTime gYTVNavigatingTs = 0.0;

static const void *kYTVAVPBoundaryObsKey = &kYTVAVPBoundaryObsKey;
static const void *kYTVBoundaryAttachedKey = &kYTVBoundaryAttachedKey;
static const void *kYTVDetachedLayerLoggedKey = &kYTVDetachedLayerLoggedKey;
static const void *kYTVEOFStallTsKey = &kYTVEOFStallTsKey;

static void YTVEnsureAutoNextState(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        gYTVAutoNextLock = [[NSObject alloc] init];
        gYTVRecentVideoIDs = [[NSMutableArray alloc] init];
        gYTVHistoryList = [[NSMutableArray alloc] init];
        gYTVHistoryIdx = -1;
        gYTVAutoNextBgTask = UIBackgroundTaskInvalid;
        NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration defaultSessionConfiguration];
        cfg.timeoutIntervalForRequest = 8.0;
        gYTVAutoNextSession = [NSURLSession sessionWithConfiguration:cfg];
    });
}

static BOOL YTVShouldAllowBackgroundPlayback(void) {
    YTVEnsureAutoNextState();
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    @synchronized (gYTVAutoNextLock) {
        if (gYTVBkgPrefTime > 0 && (now - gYTVBkgPrefTime) < 2.0) {
            return gYTVBkgPrefCached;
        }
        BOOL val = YES;
        NSDictionary *prefs = [NSDictionary dictionaryWithContentsOfFile:@"/var/mobile/Library/Preferences/dev.preloading.tubereplacer.preferences.plist"];
        id raw = prefs[@"BkgPlay"];
        if ([raw respondsToSelector:@selector(boolValue)]) {
            val = [raw boolValue];
        }
        gYTVBkgPrefCached = val;
        gYTVBkgPrefTime = now;
        return val;
    }
}

static BOOL YTVIsAppInBackground(void) {
    if (gYTVInBackground) return YES;
    UIApplication *app = [UIApplication sharedApplication];
    return (app && app.applicationState == UIApplicationStateBackground);
}

static BOOL YTVIsAppBackgroundOrResigning(void) {
    if (gYTVInBackground || gYTVAppResigning) return YES;
    UIApplication *app = [UIApplication sharedApplication];
    return (app && app.applicationState != UIApplicationStateActive);
}

static void YTVEndAutoNextBgTask(void) {
    UIApplication *app = [UIApplication sharedApplication];
    if (!app) return;
    YTVEnsureAutoNextState();
    UIBackgroundTaskIdentifier tid = UIBackgroundTaskInvalid;
    @synchronized (gYTVAutoNextLock) {
        tid = gYTVAutoNextBgTask;
        gYTVAutoNextBgTask = UIBackgroundTaskInvalid;
        gYTVAutoNextBgTaskSeq++;
    }
    if (tid != UIBackgroundTaskInvalid) {
        [app endBackgroundTask:tid];
    }
}

static void YTVBeginAutoNextBgTask(NSString *reasonTag) {
    UIApplication *app = [UIApplication sharedApplication];
    if (!app) return;
    YTVEnsureAutoNextState();
    __block UIBackgroundTaskIdentifier prevTid = UIBackgroundTaskInvalid;
    __block NSInteger mySeq = 0;
    UIBackgroundTaskIdentifier newTid = [app beginBackgroundTaskWithName:[@"YTVAutoNext-" stringByAppendingString:(reasonTag ?: @"task")]
                                                     expirationHandler:^{
        UIApplication *a2 = [UIApplication sharedApplication];
        UIBackgroundTaskIdentifier expTid = UIBackgroundTaskInvalid;
        @synchronized (gYTVAutoNextLock) {
            if (gYTVAutoNextBgTaskSeq == mySeq) {
                expTid = gYTVAutoNextBgTask;
                gYTVAutoNextBgTask = UIBackgroundTaskInvalid;
                gYTVAutoNextBgTaskSeq++;
            }
        }
        if (a2 && expTid != UIBackgroundTaskInvalid) {
            [a2 endBackgroundTask:expTid];
        }
    }];
    if (newTid == UIBackgroundTaskInvalid) return;
    @synchronized (gYTVAutoNextLock) {
        prevTid = gYTVAutoNextBgTask;
        gYTVAutoNextBgTask = newTid;
        mySeq = ++gYTVAutoNextBgTaskSeq;
    }
    if (prevTid != UIBackgroundTaskInvalid) {
        [app endBackgroundTask:prevTid];
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(25.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        UIApplication *a3 = [UIApplication sharedApplication];
        UIBackgroundTaskIdentifier dropTid = UIBackgroundTaskInvalid;
        @synchronized (gYTVAutoNextLock) {
            if (gYTVAutoNextBgTaskSeq == mySeq) {
                dropTid = gYTVAutoNextBgTask;
                gYTVAutoNextBgTask = UIBackgroundTaskInvalid;
                gYTVAutoNextBgTaskSeq++;
            }
        }
        if (a3 && dropTid != UIBackgroundTaskInvalid) {
            [a3 endBackgroundTask:dropTid];
        }
    });
}

static void YTVEnsurePlaybackAudioSession(void) {
    if (!YTVShouldAllowBackgroundPlayback()) return;
    AVAudioSession *sess = [AVAudioSession sharedInstance];
    if (!sess) return;
    if ([sess.category isEqualToString:AVAudioSessionCategoryPlayAndRecord]) return;
    BOOL needCat = ![sess.category isEqualToString:AVAudioSessionCategoryPlayback];
    if (needCat) {
        [sess setCategory:AVAudioSessionCategoryPlayback error:nil];
        [sess setMode:AVAudioSessionModeDefault error:nil];
        [sess setActive:YES error:nil];
    } else if (YTVIsAppBackgroundOrResigning() || YTVFindActivePlayerVC() != nil) {
        [sess setActive:YES error:nil];
    }
}

static void YTVForceBackgroundPlaybackAllowed(id target) {
    if (!target || !YTVShouldAllowBackgroundPlayback()) return;
    if ([target respondsToSelector:@selector(setBackgroundPlaybackAllowed:)]) {
        ((void (*)(id, SEL, BOOL))objc_msgSend)(target, @selector(setBackgroundPlaybackAllowed:), YES);
    }
}

static void YTVDetachPlayerLayerIfBackground(id mlPlayer) {
    if (!mlPlayer || !YTVShouldAllowBackgroundPlayback() || !YTVIsAppBackgroundOrResigning()) return;
    id rv = YTVGetIvarId(mlPlayer, "_renderingView");
    if (!rv && [mlPlayer respondsToSelector:@selector(renderingView)]) {
        rv = ((id (*)(id, SEL))objc_msgSend)(mlPlayer, @selector(renderingView));
    }
    if (!rv || ![rv respondsToSelector:@selector(playerLayer)]) return;
    id layer = ((id (*)(id, SEL))objc_msgSend)(rv, @selector(playerLayer));
    if (!layer || ![layer respondsToSelector:@selector(setPlayer:)]) return;
    id curLayerPlayer = [layer respondsToSelector:@selector(player)] ? ((id (*)(id, SEL))objc_msgSend)(layer, @selector(player)) : (id)mlPlayer;
    if (curLayerPlayer != nil) {
        ((void (*)(id, SEL, id))objc_msgSend)(layer, @selector(setPlayer:), nil);
        if (!objc_getAssociatedObject(mlPlayer, kYTVDetachedLayerLoggedKey)) {
            objc_setAssociatedObject(mlPlayer, kYTVDetachedLayerLoggedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            YTVLog(@"AutoNext detached AVPlayerLayer (bg=%d resign=%d)", gYTVInBackground, gYTVAppResigning);
        }
    }
}

static void YTVReattachPlayerLayerIfForeground(id mlPlayer) {
    if (!mlPlayer || YTVIsAppBackgroundOrResigning()) return;
    id avp = YTVGetIvarId(mlPlayer, "_player");
    if (!avp) return;
    id rv = YTVGetIvarId(mlPlayer, "_renderingView");
    if (!rv && [mlPlayer respondsToSelector:@selector(renderingView)]) {
        rv = ((id (*)(id, SEL))objc_msgSend)(mlPlayer, @selector(renderingView));
    }
    if (!rv || ![rv respondsToSelector:@selector(playerLayer)]) return;
    id layer = ((id (*)(id, SEL))objc_msgSend)(rv, @selector(playerLayer));
    if (!layer || ![layer respondsToSelector:@selector(setPlayer:)]) return;
    id curLayerPlayer = [layer respondsToSelector:@selector(player)] ? ((id (*)(id, SEL))objc_msgSend)(layer, @selector(player)) : nil;
    if (curLayerPlayer != avp) {
        ((void (*)(id, SEL, id))objc_msgSend)(layer, @selector(setPlayer:), avp);
        objc_setAssociatedObject(mlPlayer, kYTVDetachedLayerLoggedKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        YTVLog(@"Reattached AVPlayerLayer in foreground");
    }
}

static void YTVRemoveBoundaryObserverFromAVP(AVPlayer *avp) {
    if (![avp isKindOfClass:[AVPlayer class]]) return;
    id obs = objc_getAssociatedObject(avp, kYTVAVPBoundaryObsKey);
    if (obs) {
        objc_setAssociatedObject(avp, kYTVAVPBoundaryObsKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [avp removeTimeObserver:obs];
    }
}

static void YTVEnsureBoundaryEOFObserverForMLPlayer(id mlPlayer);

static void (*orig_mlPlayer_pause)(id, SEL) = NULL;
static void hook_mlPlayer_pause(id self, SEL _cmd) {
    double cur = YTVObjCallDouble(self, @selector(currentMediaTime));
    double dur = YTVObjCallDouble(self, @selector(totalMediaTime));
    BOOL atEOF = (YTVGetIvarInt(self, "_state") == 7) || (dur > 1.5 && cur >= dur - 0.6);
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    BOOL inResignWindow = (gYTVSuppressResignPause > 0) || (now < gYTVResignWindowUntil);
    BOOL shouldBlock = (gYTVManualPauseDepth == 0 &&
                        gYTVDestroyingPlayer == 0 &&
                        !atEOF &&
                        inResignWindow &&
                        YTVShouldAllowBackgroundPlayback() &&
                        YTVFindActiveWatchVC() != nil);
    if (shouldBlock) {
        YTVLog(@"MLPlayer pause BLOCKED (sup=%ld win=%d bg=%d resign=%d cur=%.2f/%.2f)",
               (long)gYTVSuppressResignPause, (now < gYTVResignWindowUntil), gYTVInBackground, gYTVAppResigning, cur, dur);
        YTVForceBackgroundPlaybackAllowed(self);
        YTVDetachPlayerLayerIfBackground(self);
        YTVEnsurePlaybackAudioSession();
        return;
    }
    if (orig_mlPlayer_pause) orig_mlPlayer_pause(self, _cmd);
    dispatch_async(dispatch_get_main_queue(), ^{
        YTVUpdateNowPlayingInfo(nil, YES, 0);
    });
}

static void (*orig_mlPlayer_play)(id, SEL) = NULL;
static void hook_mlPlayer_play(id self, SEL _cmd) {
    YTVForceBackgroundPlaybackAllowed(self);
    YTVDetachPlayerLayerIfBackground(self);
    YTVReattachPlayerLayerIfForeground(self);
    YTVEnsurePlaybackAudioSession();
    if (orig_mlPlayer_play) orig_mlPlayer_play(self, _cmd);
    YTVDetachPlayerLayerIfBackground(self);
    YTVEnsureBoundaryEOFObserverForMLPlayer(self);
    dispatch_async(dispatch_get_main_queue(), ^{
        YTVUpdateNowPlayingInfo(nil, YES, 1);
    });
    if (fabsf(gYTVPlaybackRate - 1.0f) < 0.02f) return;
    id del = YTVGetIvarId(self, "_delegate");
    id activeOVC = YTVGetIvarId(del, "_activePlayerOverlayViewController");
    id videoOVC = YTVGetIvarId(del, "_videoPlayerOverlayViewController");
    if (activeOVC && videoOVC && activeOVC == videoOVC) {
        AVPlayer *avp = (AVPlayer *)YTVGetIvarId(self, "_player");
        if ([avp isKindOfClass:[AVPlayer class]] && avp.rate > 0.0f && fabsf(avp.rate - gYTVPlaybackRate) > 0.01f) {
            avp.rate = gYTVPlaybackRate;
        }
    }
}

static void YTVRecordPlayedVideoIDEx(NSString *vid, BOOL pushHistory) {
    if (![vid isKindOfClass:[NSString class]] || [vid length] == 0) return;
    YTVEnsureAutoNextState();
    @synchronized (gYTVAutoNextLock) {
        [gYTVRecentVideoIDs removeObject:vid];
        [gYTVRecentVideoIDs addObject:[vid copy]];
        while ([gYTVRecentVideoIDs count] > 24) {
            [gYTVRecentVideoIDs removeObjectAtIndex:0];
        }
        if (pushHistory) {
            BOOL sameAsCur = (gYTVHistoryIdx >= 0 &&
                              gYTVHistoryIdx < (NSInteger)[gYTVHistoryList count] &&
                              [gYTVHistoryList[(NSUInteger)gYTVHistoryIdx] isEqualToString:vid]);
            if (!sameAsCur) {
                if (gYTVHistoryIdx >= 0 && gYTVHistoryIdx + 1 < (NSInteger)[gYTVHistoryList count]) {
                    NSRange drop = NSMakeRange((NSUInteger)(gYTVHistoryIdx + 1),
                                               [gYTVHistoryList count] - (NSUInteger)(gYTVHistoryIdx + 1));
                    [gYTVHistoryList removeObjectsInRange:drop];
                }
                [gYTVHistoryList addObject:[vid copy]];
                while ([gYTVHistoryList count] > 50) {
                    [gYTVHistoryList removeObjectAtIndex:0];
                    if (gYTVHistoryIdx > 0) gYTVHistoryIdx--;
                }
                gYTVHistoryIdx = (NSInteger)[gYTVHistoryList count] - 1;
            }
        }
    }
}

static void YTVRecordPlayedVideoID(NSString *vid) {
    YTVRecordPlayedVideoIDEx(vid, YES);
}

static NSString *YTVHistoryStepBackVideoID(NSString *curVid) {
    YTVEnsureAutoNextState();
    @synchronized (gYTVAutoNextLock) {
        if ([gYTVHistoryList count] == 0) return nil;
        if (gYTVHistoryIdx < 0 || gYTVHistoryIdx >= (NSInteger)[gYTVHistoryList count]) {
            gYTVHistoryIdx = (NSInteger)[gYTVHistoryList count] - 1;
        }
        NSInteger idx = gYTVHistoryIdx - 1;
        while (idx >= 0 && curVid && [gYTVHistoryList[(NSUInteger)idx] isEqualToString:curVid]) {
            idx--;
        }
        if (idx < 0) return nil;
        gYTVHistoryIdx = idx;
        NSString *res = gYTVHistoryList[(NSUInteger)idx];
        gYTVNavigatingHistory = YES;
        gYTVNavigatingVid = [res copy];
        gYTVNavigatingTs = CFAbsoluteTimeGetCurrent();
        return res;
    }
}

static NSString *YTVHistoryStepForwardVideoID(NSString *curVid) {
    YTVEnsureAutoNextState();
    @synchronized (gYTVAutoNextLock) {
        if (gYTVHistoryIdx < 0) return nil;
        NSInteger idx = gYTVHistoryIdx + 1;
        while (idx < (NSInteger)[gYTVHistoryList count] && curVid && [gYTVHistoryList[(NSUInteger)idx] isEqualToString:curVid]) {
            idx++;
        }
        if (idx >= (NSInteger)[gYTVHistoryList count]) return nil;
        gYTVHistoryIdx = idx;
        NSString *res = gYTVHistoryList[(NSUInteger)idx];
        gYTVNavigatingHistory = YES;
        gYTVNavigatingVid = [res copy];
        gYTVNavigatingTs = CFAbsoluteTimeGetCurrent();
        return res;
    }
}

static BOOL YTVIsRecentVideoID(NSString *vid) {
    if (![vid isKindOfClass:[NSString class]] || [vid length] == 0) return NO;
    YTVEnsureAutoNextState();
    @synchronized (gYTVAutoNextLock) {
        return [gYTVRecentVideoIDs containsObject:vid];
    }
}

static NSString *YTVWatchCurrentVideoID(id watchVC) {
    if (!watchVC) return nil;
    id ws = YTVGetIvarId(watchVC, "_watchState");
    NSString *vid = YTVObjCallId(ws, "videoID");
    if ([vid isKindOfClass:[NSString class]] && [vid length] > 0) return vid;
    id v = YTVGetIvarId(watchVC, "_video");
    vid = YTVObjCallId(v, "ID");
    return ([vid isKindOfClass:[NSString class]] && [vid length] > 0) ? vid : nil;
}

static NSUInteger YTVVideoListEntryCount(id videoListVC) {
    if (!videoListVC) return 0;
    id list = YTVGetIvarId(videoListVC, "_videoList");
    if (!list) return 0;
    if ([list respondsToSelector:@selector(count)]) {
        return ((NSUInteger (*)(id, SEL))objc_msgSend)(list, @selector(count));
    }
    return 0;
}

static NSString *YTVPickNextVideoIDFromSuggestions(id watchVC, NSString *curVid, NSString **outTitle) {
    if (outTitle) *outTitle = nil;
    if (!watchVC) return nil;
    Class ytVideoCls = objc_getClass("YTVideo");
    const char *detailsIvars[] = { "_videoDetailsViewController", "_descriptionDetailsViewController" };
    NSString *fallbackVid = nil;
    NSString *fallbackTitle = nil;

    for (size_t k = 0; k < 2; k++) {
        id detailsVC = YTVGetIvarId(watchVC, detailsIvars[k]);
        if (!detailsVC) continue;
        id sugg = YTVGetIvarId(detailsVC, "_suggestionsController");
        if (!sugg) continue;
        id entries = YTVGetIvarId(sugg, "_entries");
        if (![entries isKindOfClass:[NSArray class]] || [(NSArray *)entries count] == 0) continue;

        for (id entry in (NSArray *)entries) {
            if (ytVideoCls && ![entry isKindOfClass:ytVideoCls]) continue;
            NSString *eid = YTVObjCallId(entry, "ID");
            if (![eid isKindOfClass:[NSString class]] || [eid length] == 0) continue;
            if (curVid && [eid isEqualToString:curVid]) continue;
            if (YTVObjCallBool(entry, "isLive")) continue;
            if ([entry respondsToSelector:@selector(isPlayable)] && !YTVObjCallBool(entry, "isPlayable")) continue;

            NSString *etitle = YTVObjCallId(entry, "title");
            if (![etitle isKindOfClass:[NSString class]]) etitle = @"";
            if (!YTVIsRecentVideoID(eid)) {
                if (outTitle) *outTitle = etitle;
                return eid;
            }
            if (!fallbackVid) {
                fallbackVid = eid;
                fallbackTitle = etitle;
            }
        }
    }

    if (fallbackVid) {
        if (outTitle) *outTitle = fallbackTitle;
        return fallbackVid;
    }
    return nil;
}

static void YTVCollectCandidateIDsFromNextJSON(id root, NSMutableArray *outIDs) {
    if (!root || !outIDs) return;
    NSMutableArray *queue = [NSMutableArray arrayWithObject:root];
    NSUInteger idx = 0;
    while (idx < [queue count] && idx < 4000) {
        id node = queue[idx++];
        if ([node isKindOfClass:[NSDictionary class]]) {
            NSDictionary *d = (NSDictionary *)node;
            NSDictionary *compact = d[@"compactVideoRenderer"];
            if ([compact isKindOfClass:[NSDictionary class]]) {
                NSString *vid = compact[@"videoId"];
                if ([vid isKindOfClass:[NSString class]] && [vid length] > 0 && !compact[@"upcomingEventData"]) {
                    if (![outIDs containsObject:vid]) [outIDs addObject:vid];
                }
            }
            NSDictionary *panel = d[@"playlistPanelVideoRenderer"];
            if ([panel isKindOfClass:[NSDictionary class]]) {
                NSString *vid = panel[@"videoId"];
                if ([vid isKindOfClass:[NSString class]] && [vid length] > 0) {
                    if (![outIDs containsObject:vid]) [outIDs addObject:vid];
                }
            }
            NSDictionary *lockup = d[@"lockupViewModel"];
            if ([lockup isKindOfClass:[NSDictionary class]]) {
                NSString *cid = lockup[@"contentId"];
                NSString *ctype = [lockup[@"contentType"] isKindOfClass:[NSString class]] ? lockup[@"contentType"] : @"";
                BOOL looksVideo = ([ctype length] == 0 || [ctype rangeOfString:@"VIDEO" options:NSCaseInsensitiveSearch].location != NSNotFound);
                if (looksVideo && [cid isKindOfClass:[NSString class]] && [cid length] == 11) {
                    if (![outIDs containsObject:cid]) [outIDs addObject:cid];
                }
            }
            for (id val in [d allValues]) {
                if ([val isKindOfClass:[NSDictionary class]] || [val isKindOfClass:[NSArray class]]) {
                    [queue addObject:val];
                }
            }
        } else if ([node isKindOfClass:[NSArray class]]) {
            for (id item in (NSArray *)node) {
                if ([item isKindOfClass:[NSDictionary class]] || [item isKindOfClass:[NSArray class]]) {
                    [queue addObject:item];
                }
            }
        }
    }
}

static BOOL YTVAdvanceWatchVCToVideoIDEx(id watchVC, NSString *nextVidID, id src, BOOL autoplay, NSString *reasonTag, NSString *titleHint, BOOL recordHistory) {
    if (!watchVC || ![nextVidID isKindOfClass:[NSString class]] || [nextVidID length] == 0) return NO;
    if (!YTVGetIvarId(watchVC, "_watchState")) {
        YTVLog(@"AutoNext aborted (%@): watchState already cleared", reasonTag ?: @"?");
        return NO;
    }

    Class wsCls = objc_getClass("YTWatchState");
    SEL wsSel = @selector(watchStateWithVideoID:source:playlistID:videoIndex:);
    if (!wsCls || ![wsCls respondsToSelector:wsSel]) return NO;

    if (!src) {
        id curWS = YTVGetIvarId(watchVC, "_watchState");
        src = YTVObjCallId(curWS, "source");
    }
    if (!src) {
        Class srcCls = objc_getClass("YTSource");
        if (srcCls && [srcCls respondsToSelector:@selector(sourceWithValue:)]) {
            src = ((id (*)(id, SEL, int))objc_msgSend)((id)srcCls, @selector(sourceWithValue:), 1);
        }
    }

    id nextWS = ((id (*)(id, SEL, id, id, id, NSUInteger))objc_msgSend)((id)wsCls, wsSel, nextVidID, src, nil, 0);
    if (!nextWS) return NO;

    YTVEnsureAutoNextState();
    @synchronized (gYTVAutoNextLock) {
        gYTVAutoNextTransitionTime = CFAbsoluteTimeGetCurrent();
    }
    YTVRecordPlayedVideoIDEx(nextVidID, recordHistory);

    YTVBeginAutoNextBgTask(@"advance");
    YTVEnsurePlaybackAudioSession();
    YTVLog(@"AutoNext [%@] -> vid=%@ autoplay=%d bg=%d title=%@",
           reasonTag ?: @"finish", nextVidID, autoplay, YTVIsAppInBackground() ? 1 : 0, titleHint ?: @"");
    ((void (*)(id, SEL, id, BOOL))objc_msgSend)(watchVC, @selector(setWatchState:autoplay:), nextWS, autoplay);
    return YES;
}

static BOOL YTVAdvanceWatchVCToVideoID(id watchVC, NSString *nextVidID, id src, BOOL autoplay, NSString *reasonTag, NSString *titleHint) {
    return YTVAdvanceWatchVCToVideoIDEx(watchVC, nextVidID, src, autoplay, reasonTag, titleHint, YES);
}

static void YTVFetchNextAndAdvanceWatchVC(id watchVC, NSString *curVid, id src, NSString *reasonTag) {
    if (!watchVC || [curVid length] == 0) {
        YTVEndAutoNextBgTask();
        return;
    }
    YTVEnsureAutoNextState();
    YTVBeginAutoNextBgTask(@"next-api");
    __weak id weakWatchVC = watchVC;
    NSURL *url = [NSURL URLWithString:@"https://www.youtube.com/youtubei/v1/next?prettyPrint=false"];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    req.HTTPMethod = @"POST";
    req.timeoutInterval = 8.0;
    [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    [req setValue:@"Mozilla/5.0 (iPad; CPU OS 10_3_3 like Mac OS X) AppleWebKit/603.3.8 (KHTML, like Gecko) Version/10.0 Mobile/14G60 Safari/602.1" forHTTPHeaderField:@"User-Agent"];

    NSMutableDictionary *client = [@{
        @"clientName": @"WEB",
        @"clientVersion": @"2.20260301.00.00",
        @"hl": @"vi",
        @"gl": @"VN"
    } mutableCopy];
    NSString *vd = YTVGetVisitorData();
    if ([vd length] > 0) client[@"visitorData"] = vd;
    NSDictionary *body = @{
        @"context": @{ @"client": client },
        @"videoId": curVid
    };
    req.HTTPBody = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];

    YTVLog(@"AutoNext fallback querying /youtubei/v1/next for cur=%@", curVid);
    [[gYTVAutoNextSession dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        if (err || [data length] == 0) {
            YTVLog(@"AutoNext fallback /next failed cur=%@ err=%@", curVid, err);
            YTVEndAutoNextBgTask();
            return;
        }
        id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        NSMutableArray *cands = [NSMutableArray array];
        YTVCollectCandidateIDsFromNextJSON(json, cands);
        NSString *chosen = nil;
        NSString *fallback = nil;
        for (NSString *cand in cands) {
            if ([cand isEqualToString:curVid]) continue;
            if (!YTVIsRecentVideoID(cand)) {
                chosen = cand;
                break;
            }
            if (!fallback) fallback = cand;
        }
        if (!chosen) chosen = fallback;
        YTVLog(@"AutoNext fallback /next parsed %lu candidates -> chosen=%@",
               (unsigned long)[cands count], chosen ?: @"(nil)");
        if (!chosen) {
            YTVEndAutoNextBgTask();
            return;
        }

        dispatch_async(dispatch_get_main_queue(), ^{
            id strongWatch = weakWatchVC;
            if (!strongWatch) {
                YTVEndAutoNextBgTask();
                return;
            }
            NSString *nowVid = YTVWatchCurrentVideoID(strongWatch);
            if (nowVid && ![nowVid isEqualToString:curVid]) {
                YTVEndAutoNextBgTask();
                return;
            }
            if (!YTVAdvanceWatchVCToVideoID(strongWatch, chosen, src, YES, reasonTag, @"(next-api)")) {
                YTVEndAutoNextBgTask();
            }
        });
    }] resume];
}

static BOOL YTVShouldTriggerSingleAutoNext(id watchVC) {
    if (!watchVC) return NO;
    if (YTVGetIvarBool(watchVC, "_connectedToMDX")) return NO;
    id videoListVC = YTVGetIvarId(watchVC, "_videoListViewController");
    if (videoListVC && YTVVideoListEntryCount(videoListVC) > 1) return NO;
    return ([YTVWatchCurrentVideoID(watchVC) length] > 0);
}

static void YTVScheduleAutoNextForWatchVC(id watchVC, NSString *curVid, id src, NSString *reasonTag) {
    if (!watchVC || [curVid length] == 0) return;
    YTVRecordPlayedVideoID(curVid);
    YTVBeginAutoNextBgTask(reasonTag ?: @"schedule");
    __weak id weakWatchVC = watchVC;
    dispatch_async(dispatch_get_main_queue(), ^{
        id strongWatch = weakWatchVC;
        if (!strongWatch) {
            YTVEndAutoNextBgTask();
            return;
        }
        NSString *nowVid = YTVWatchCurrentVideoID(strongWatch);
        if (nowVid && ![nowVid isEqualToString:curVid]) {
            YTVEndAutoNextBgTask();
            return;
        }
        NSString *title = nil;
        NSString *nextVid = YTVPickNextVideoIDFromSuggestions(strongWatch, curVid, &title);
        if ([nextVid length] > 0) {
            if (!YTVAdvanceWatchVCToVideoID(strongWatch, nextVid, src, YES, reasonTag, title)) {
                YTVEndAutoNextBgTask();
            }
        } else {
            YTVFetchNextAndAdvanceWatchVC(strongWatch, curVid, src, reasonTag);
        }
    });
}

static id YTVFindActiveWatchVC(void) {
    id w = gYTVActiveWatchVC;
    if (w && YTVGetIvarId(w, "_watchState")) return w;
    id p = gYTVActivePlayerVC;
    if (p) {
        w = YTVFindWatchVCFromPlayerVC(p);
        if (w && YTVGetIvarId(w, "_watchState")) {
            gYTVActiveWatchVC = w;
            return w;
        }
    }
    return nil;
}

static id YTVFindActivePlayerVC(void) {
    id w = YTVFindActiveWatchVC();
    if (w) {
        id pFromW = YTVGetIvarId(w, "_playerViewController");
        if (pFromW) {
            gYTVActivePlayerVC = pFromW;
            return pFromW;
        }
    }
    id p = gYTVActivePlayerVC;
    if (p && (YTVGetIvarId(p, "_player") || YTVObjCallId(p, "video") || YTVGetIvarId(p, "_video"))) {
        return p;
    }
    return nil;
}

static NSURL *YTVBestThumbnailURLForVideo(id video, NSString *vid) {
    if (video && [video respondsToSelector:@selector(thumbnailURLs)]) {
        NSDictionary *thumbs = YTVObjCallId(video, "thumbnailURLs");
        if ([thumbs isKindOfClass:[NSDictionary class]] && [thumbs count] > 0) {
            NSArray *prefKeys = @[@"maxres", @"maxresdefault", @"standard", @"sddefault", @"high", @"hqdefault", @"hq", @"medium", @"default"];
            for (NSString *k in prefKeys) {
                id val = thumbs[k];
                if ([val isKindOfClass:[NSURL class]]) return (NSURL *)val;
                if ([val isKindOfClass:[NSString class]] && [(NSString *)val hasPrefix:@"http"]) {
                    return [NSURL URLWithString:(NSString *)val];
                }
            }
            for (id val in [thumbs allValues]) {
                if ([val isKindOfClass:[NSURL class]]) return (NSURL *)val;
                if ([val isKindOfClass:[NSString class]] && [(NSString *)val hasPrefix:@"http"]) {
                    return [NSURL URLWithString:(NSString *)val];
                }
            }
        }
    }
    if ([vid isKindOfClass:[NSString class]] && [vid length] > 0) {
        return [NSURL URLWithString:[NSString stringWithFormat:@"https://i.ytimg.com/vi/%@/hqdefault.jpg", vid]];
    }
    return nil;
}

static MPMediaItemArtwork *YTVBuildArtworkFromImage(UIImage *img) {
    if (!img) return nil;
    if ([MPMediaItemArtwork instancesRespondToSelector:@selector(initWithBoundsSize:requestHandler:)]) {
        CGSize sz = (img.size.width > 1.0f && img.size.height > 1.0f) ? img.size : CGSizeMake(480.0f, 360.0f);
        return [[MPMediaItemArtwork alloc] initWithBoundsSize:sz requestHandler:^UIImage *(CGSize requested) {
            (void)requested;
            return img;
        }];
    }
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    return [[MPMediaItemArtwork alloc] initWithImage:img];
#pragma clang diagnostic pop
}

static void YTVMaybeFetchArtworkForVideo(id video, NSString *vid) {
    if (![vid isKindOfClass:[NSString class]] || [vid length] == 0) return;
    YTVEnsureAutoNextState();
    @synchronized (gYTVAutoNextLock) {
        if ([gYTVArtworkVid isEqualToString:vid] && gYTVArtworkObj) return;
        if ([gYTVArtworkLoadingVid isEqualToString:vid]) return;
        gYTVArtworkLoadingVid = [vid copy];
    }
    NSURL *thumbURL = YTVBestThumbnailURLForVideo(video, vid);
    if (!thumbURL) {
        @synchronized (gYTVAutoNextLock) { gYTVArtworkLoadingVid = nil; }
        return;
    }
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:thumbURL];
    req.timeoutInterval = 8.0;
    [[gYTVAutoNextSession dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        (void)resp;
        UIImage *img = (!err && [data length] > 0) ? [UIImage imageWithData:data] : nil;
        MPMediaItemArtwork *art = img ? YTVBuildArtworkFromImage(img) : nil;
        @synchronized (gYTVAutoNextLock) {
            if ([gYTVArtworkLoadingVid isEqualToString:vid]) {
                gYTVArtworkLoadingVid = nil;
            }
            if (art) {
                gYTVArtworkVid = [vid copy];
                gYTVArtworkObj = art;
            }
        }
        if (art) {
            dispatch_async(dispatch_get_main_queue(), ^{
                YTVUpdateNowPlayingInfo(nil, YES, -1);
            });
        }
    }] resume];
}

static void YTVUpdateNowPlayingInfo(id pvcHint, BOOL force, int playingHint) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            YTVUpdateNowPlayingInfo(pvcHint, force, playingHint);
        });
        return;
    }
    YTVEnsureAutoNextState();
    id pvc = pvcHint ?: YTVFindActivePlayerVC();
    if (!pvc) {
        if (force) {
            MPNowPlayingInfoCenter *center = [MPNowPlayingInfoCenter defaultCenter];
            if (center.nowPlayingInfo) {
                center.nowPlayingInfo = nil;
            }
            @synchronized (gYTVAutoNextLock) {
                gYTVNowPlayingLastVid = nil;
                gYTVNowPlayingLastCur = -1.0;
                gYTVNowPlayingLastRate = -1.0f;
                gYTVNowPlayingHadArt = NO;
                gYTVNowPlayingLastPlaying = NO;
            }
        }
        return;
    }

    id watchVC = YTVFindActiveWatchVC();
    id video = YTVObjCallId(pvc, "video");
    if (!video) video = YTVGetIvarId(pvc, "_video");
    if (!video && watchVC) video = YTVGetIvarId(watchVC, "_video");

    NSString *vid = video ? YTVObjCallId(video, "ID") : nil;
    if ([vid length] == 0 && watchVC) vid = YTVWatchCurrentVideoID(watchVC);
    if ([vid length] == 0) return;

    id ml = YTVGetIvarId(pvc, "_player");
    AVPlayer *avp = (AVPlayer *)YTVGetIvarId(ml, "_player");
    int mlSt = ml ? YTVGetIvarInt(ml, "_state") : 0;
    BOOL manPaused = ml ? YTVGetIvarBool(ml, "_manuallyPaused") : NO;
    BOOL pendPlay = ml ? YTVGetIvarBool(ml, "_pendingPlay") : NO;
    BOOL inScrub = (CFAbsoluteTimeGetCurrent() < gYTVScrubWindowUntil);
    BOOL isPlaying = NO;
    if (playingHint == 1) {
        isPlaying = YES;
    } else if (playingHint == 0) {
        isPlaying = NO;
    } else if ([avp isKindOfClass:[AVPlayer class]] && avp.rate > 0.01f) {
        isPlaying = YES;
    } else if (inScrub && gYTVScrubShouldResume && !manPaused) {
        isPlaying = YES;
    } else if (manPaused || mlSt == 4 || mlSt == 7) {
        isPlaying = NO;
    } else if (mlSt == 3 || mlSt == 5 || mlSt == 6 || pendPlay) {
        isPlaying = YES;
    } else {
        isPlaying = gYTVNowPlayingLastPlaying;
    }
    gYTVNowPlayingLastPlaying = isPlaying;
    float rate = isPlaying ? ((avp && avp.rate > 0.01f) ? avp.rate : gYTVPlaybackRate) : 0.0f;
    if (isPlaying && rate < 0.05f) rate = 1.0f;

    double cur = [pvc respondsToSelector:@selector(currentVideoMediaTime)] ? [pvc currentVideoMediaTime] : 0.0;
    if ((!isfinite(cur) || cur <= 0.001) && ml && [ml respondsToSelector:@selector(currentMediaTime)]) {
        double mlCur = YTVObjCallDouble(ml, @selector(currentMediaTime));
        if (isfinite(mlCur) && mlCur > cur) cur = mlCur;
    }
    if (!isfinite(cur) || cur < 0.0) cur = 0.0;

    double dur = [pvc respondsToSelector:@selector(totalMediaTime)] ? [pvc totalMediaTime] : 0.0;
    if ((!isfinite(dur) || dur <= 0.5) && ml && [ml respondsToSelector:@selector(totalMediaTime)]) {
        double mlDur = YTVObjCallDouble(ml, @selector(totalMediaTime));
        if (isfinite(mlDur) && mlDur > dur) dur = mlDur;
    }
    if ((!isfinite(dur) || dur <= 0.5) && video && [video respondsToSelector:@selector(duration)]) {
        unsigned int vd = ((unsigned int (*)(id, SEL))objc_msgSend)(video, @selector(duration));
        if (vd > 0) dur = (double)vd;
    }
    if (!isfinite(dur) || dur < 0.0) dur = 0.0;
    if (dur > 0.0 && cur > dur) cur = dur;

    MPMediaItemArtwork *art = nil;
    CFAbsoluteTime nowTs = CFAbsoluteTimeGetCurrent();
    BOOL needArtworkFetch = NO;
    @synchronized (gYTVAutoNextLock) {
        if ([gYTVArtworkVid isEqualToString:vid] && gYTVArtworkObj) {
            art = gYTVArtworkObj;
        } else {
            needArtworkFetch = YES;
        }
        if (!force &&
            [gYTVNowPlayingLastVid isEqualToString:vid] &&
            fabsf(gYTVNowPlayingLastRate - rate) < 0.02f &&
            (art != nil) == gYTVNowPlayingHadArt) {
            CFAbsoluteTime dt = nowTs - gYTVNowPlayingLastSyncTime;
            double expected = gYTVNowPlayingLastCur + (double)gYTVNowPlayingLastRate * dt;
            if (dt < 12.0 && fabs(cur - expected) < 2.5) {
                return;
            }
        }
        gYTVNowPlayingLastVid = [vid copy];
        gYTVNowPlayingLastCur = cur;
        gYTVNowPlayingLastRate = rate;
        gYTVNowPlayingLastSyncTime = nowTs;
        gYTVNowPlayingHadArt = (art != nil);
    }

    if (needArtworkFetch) {
        YTVMaybeFetchArtworkForVideo(video, vid);
    }

    NSString *title = video ? YTVObjCallId(video, "title") : nil;
    if (![title isKindOfClass:[NSString class]] || [title length] == 0) title = vid;
    NSString *artist = video ? YTVObjCallId(video, "uploaderDisplayName") : nil;
    if (![artist isKindOfClass:[NSString class]] || [artist length] == 0) artist = @"YouTube";

    NSMutableDictionary *info = [NSMutableDictionary dictionary];
    info[MPMediaItemPropertyTitle] = title;
    info[MPMediaItemPropertyArtist] = artist;
    info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = @(cur);
    info[MPNowPlayingInfoPropertyPlaybackRate] = @(rate);
    info[MPNowPlayingInfoPropertyDefaultPlaybackRate] = @(gYTVPlaybackRate > 0.05f ? gYTVPlaybackRate : 1.0f);
    if (dur > 0.0) {
        info[MPMediaItemPropertyPlaybackDuration] = @(dur);
    }
    if (&MPNowPlayingInfoPropertyMediaType != NULL) {
        info[MPNowPlayingInfoPropertyMediaType] = @(MPNowPlayingInfoMediaTypeAudio);
    }
    if (art) {
        info[MPMediaItemPropertyArtwork] = art;
    }
    [MPNowPlayingInfoCenter defaultCenter].nowPlayingInfo = info;
}

static void YTVRemoteExecuteOnMain(void (^block)(id watchVC, id pvc, id ml)) {
    if (!block) return;
    void (^runBlock)(void) = ^{
        id watchVC = YTVFindActiveWatchVC();
        id pvc = YTVFindActivePlayerVC();
        id ml = pvc ? YTVGetIvarId(pvc, "_player") : nil;
        block(watchVC, pvc, ml);
    };
    if ([NSThread isMainThread]) {
        runBlock();
    } else {
        dispatch_async(dispatch_get_main_queue(), runBlock);
    }
}

static MPRemoteCommandHandlerStatus YTVHandleRemotePlay(void) {
    id ap = YTVFindActivePlayerVC();
    id aw = YTVFindActiveWatchVC();
    YTVLog(@"RemoteCmd PLAY activePvc=%d watch=%d", ap != nil, aw != nil);
    YTVRemoteExecuteOnMain(^(id watchVC, id pvc, id ml) {
        (void)watchVC;
        if (!pvc && !ml) return;
        gYTVScrubShouldResume = YES;
        YTVForceBackgroundPlaybackAllowed(pvc);
        YTVForceBackgroundPlaybackAllowed(ml);
        YTVEnsurePlaybackAudioSession();
        YTVDetachPlayerLayerIfBackground(ml);
        if (ml) YTVSetIvarChar(ml, "_manuallyPaused", 0);
        BOOL finished = (pvc && [pvc respondsToSelector:@selector(isVideoFinished)] && [pvc isVideoFinished]);
        if (finished && [pvc respondsToSelector:@selector(didPressReplay)]) {
            [pvc didPressReplay];
        } else if (pvc && [pvc respondsToSelector:@selector(didPressPlay)]) {
            [pvc didPressPlay];
        }
        AVPlayer *avp = (AVPlayer *)YTVGetIvarId(ml, "_player");
        if (ml && [ml respondsToSelector:@selector(play)] && (![avp isKindOfClass:[AVPlayer class]] || avp.rate < 0.01f)) {
            ((void (*)(id, SEL))objc_msgSend)(ml, @selector(play));
        }
        if ([avp isKindOfClass:[AVPlayer class]] && avp.rate > 0.01f && fabsf(gYTVPlaybackRate - 1.0f) >= 0.02f) {
            avp.rate = gYTVPlaybackRate;
        }
        YTVDetachPlayerLayerIfBackground(ml);
        YTVUpdateNowPlayingInfo(pvc, YES, 1);
    });
    return (ap || aw) ? MPRemoteCommandHandlerStatusSuccess : MPRemoteCommandHandlerStatusNoActionableNowPlayingItem;
}

static MPRemoteCommandHandlerStatus YTVHandleRemotePause(void) {
    id ap = YTVFindActivePlayerVC();
    id aw = YTVFindActiveWatchVC();
    YTVLog(@"RemoteCmd PAUSE activePvc=%d watch=%d", ap != nil, aw != nil);
    YTVRemoteExecuteOnMain(^(id watchVC, id pvc, id ml) {
        (void)watchVC;
        if (!pvc && !ml) return;
        gYTVScrubShouldResume = NO;
        gYTVScrubWindowUntil = 0.0;
        gYTVManualPauseDepth++;
        if (pvc && [pvc respondsToSelector:@selector(didPressPause)]) {
            [pvc didPressPause];
        } else if (ml && [ml respondsToSelector:@selector(pause)]) {
            ((void (*)(id, SEL))objc_msgSend)(ml, @selector(pause));
        }
        gYTVManualPauseDepth--;
        YTVUpdateNowPlayingInfo(pvc, YES, 0);
    });
    return (ap || aw) ? MPRemoteCommandHandlerStatusSuccess : MPRemoteCommandHandlerStatusNoActionableNowPlayingItem;
}

static MPRemoteCommandHandlerStatus YTVHandleRemoteTogglePlayPause(void) {
    id pvc = YTVFindActivePlayerVC();
    if (!pvc) {
        YTVLog(@"RemoteCmd TOGGLE skipped: no active pvc");
        return MPRemoteCommandHandlerStatusNoActionableNowPlayingItem;
    }
    id ml = YTVGetIvarId(pvc, "_player");
    AVPlayer *avp = (AVPlayer *)YTVGetIvarId(ml, "_player");
    BOOL isPlaying = YTVIsMLPlayingOrBuffering(ml, avp);
    YTVLog(@"RemoteCmd TOGGLE -> %@", isPlaying ? @"PAUSE" : @"PLAY");
    return isPlaying ? YTVHandleRemotePause() : YTVHandleRemotePlay();
}

static MPRemoteCommandHandlerStatus YTVHandleRemoteNextTrack(void) {
    id w = YTVFindActiveWatchVC();
    YTVLog(@"RemoteCmd NEXT watch=%d", w != nil);
    if (!w) return MPRemoteCommandHandlerStatusNoActionableNowPlayingItem;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    YTVEnsureAutoNextState();
    @synchronized (gYTVAutoNextLock) {
        if ((now - gYTVRemoteNextCmdTime) < 0.35) {
            return MPRemoteCommandHandlerStatusSuccess;
        }
        gYTVRemoteNextCmdTime = now;
    }
    YTVBeginAutoNextBgTask(@"remote-next");
    YTVEnsurePlaybackAudioSession();
    YTVRemoteExecuteOnMain(^(id watchVC, id pvc, id ml) {
        (void)pvc; (void)ml;
        if (!watchVC) {
            YTVEndAutoNextBgTask();
            return;
        }
        if ([watchVC respondsToSelector:@selector(didPressNext)]) {
            [watchVC didPressNext];
        } else {
            NSString *curVid = YTVWatchCurrentVideoID(watchVC);
            id oldWS = YTVGetIvarId(watchVC, "_watchState");
            if (!YTVHandleWatchDidPressNextFallback(watchVC, oldWS, curVid, YES, @"remote-next")) {
                YTVEndAutoNextBgTask();
            }
        }
    });
    return MPRemoteCommandHandlerStatusSuccess;
}

static MPRemoteCommandHandlerStatus YTVHandleRemotePreviousTrack(void) {
    id w = YTVFindActiveWatchVC();
    YTVLog(@"RemoteCmd PREV watch=%d", w != nil);
    if (!w) return MPRemoteCommandHandlerStatusNoActionableNowPlayingItem;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    YTVEnsureAutoNextState();
    @synchronized (gYTVAutoNextLock) {
        if ((now - gYTVRemoteNextCmdTime) < 0.35) {
            return MPRemoteCommandHandlerStatusSuccess;
        }
        gYTVRemoteNextCmdTime = now;
    }
    YTVBeginAutoNextBgTask(@"remote-prev");
    YTVEnsurePlaybackAudioSession();
    YTVRemoteExecuteOnMain(^(id watchVC, id pvc, id ml) {
        (void)pvc; (void)ml;
        if (!watchVC) {
            YTVEndAutoNextBgTask();
            return;
        }
        if ([watchVC respondsToSelector:@selector(didPressPrevious)]) {
            [watchVC didPressPrevious];
        } else {
            NSString *curVid = YTVWatchCurrentVideoID(watchVC);
            id oldWS = YTVGetIvarId(watchVC, "_watchState");
            if (!YTVHandleWatchDidPressPreviousFallback(watchVC, oldWS, curVid)) {
                YTVEndAutoNextBgTask();
            }
        }
    });
    return MPRemoteCommandHandlerStatusSuccess;
}

static MPRemoteCommandHandlerStatus YTVHandleRemoteSeekTo(NSTimeInterval pos) {
    id pvc = YTVFindActivePlayerVC();
    YTVLog(@"RemoteCmd SEEK pos=%.2f pvc=%d", pos, pvc != nil);
    if (!pvc) return MPRemoteCommandHandlerStatusNoActionableNowPlayingItem;
    YTVRemoteExecuteOnMain(^(id watchVC, id p2, id ml) {
        (void)watchVC;
        if (!p2) return;
        if (ml && YTVObjCallBool(ml, "isLive")) return;
        AVPlayer *avp = (AVPlayer *)YTVGetIvarId(ml, "_player");
        CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        BOOL wasPlaying = (now < gYTVScrubWindowUntil)
            ? gYTVScrubShouldResume
            : (YTVIsMLPlayingOrBuffering(ml, avp) || gYTVNowPlayingLastPlaying);
        gYTVScrubShouldResume = wasPlaying;
        gYTVScrubWindowUntil = now + 3.0;
        NSInteger seq = ++gYTVSeekSeq;

        double target = isfinite(pos) && pos >= 0.0 ? pos : 0.0;
        double dur = [p2 respondsToSelector:@selector(totalMediaTime)] ? [p2 totalMediaTime] : 0.0;
        if (dur > 1.0 && target > dur - 0.5) target = dur - 0.5;
        YTVForceBackgroundPlaybackAllowed(p2);
        YTVForceBackgroundPlaybackAllowed(ml);
        YTVEnsurePlaybackAudioSession();
        YTVDetachPlayerLayerIfBackground(ml);
        YTVSetIvarChar(p2, "_wasPlayingBeforeSeeking", wasPlaying ? 1 : 0);
        if (ml) {
            YTVSetIvarChar(ml, "_pendingPlay", wasPlaying ? 1 : 0);
            YTVSetIvarChar(ml, "_manuallyPaused", wasPlaying ? 0 : 1);
        }
        if ([p2 respondsToSelector:@selector(didSeekToTime:)]) {
            [p2 didSeekToTime:target];
        } else if (ml && [ml respondsToSelector:@selector(seekToTime:)]) {
            ((void (*)(id, SEL, double))objc_msgSend)(ml, @selector(seekToTime:), target);
        }
        if (wasPlaying) {
            if (ml && [ml respondsToSelector:@selector(play)] && (![avp isKindOfClass:[AVPlayer class]] || avp.rate < 0.01f)) {
                ((void (*)(id, SEL))objc_msgSend)(ml, @selector(play));
            }
            if ([avp isKindOfClass:[AVPlayer class]] && avp.rate > 0.01f && fabsf(gYTVPlaybackRate - 1.0f) >= 0.02f) {
                avp.rate = gYTVPlaybackRate;
            }
            YTVDetachPlayerLayerIfBackground(ml);
            __weak id weakP2 = p2;
            for (NSNumber *delayNum in @[@0.35, @0.90]) {
                double delaySec = [delayNum doubleValue];
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delaySec * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    if (gYTVSeekSeq != seq || !gYTVScrubShouldResume) return;
                    id sp2 = weakP2;
                    id sml = sp2 ? YTVGetIvarId(sp2, "_player") : nil;
                    AVPlayer *savp = (AVPlayer *)YTVGetIvarId(sml, "_player");
                    if (!sml || YTVGetIvarBool(sml, "_manuallyPaused")) return;
                    if (![savp isKindOfClass:[AVPlayer class]] || savp.rate < 0.01f) {
                        YTVForceBackgroundPlaybackAllowed(sp2);
                        YTVForceBackgroundPlaybackAllowed(sml);
                        YTVEnsurePlaybackAudioSession();
                        YTVDetachPlayerLayerIfBackground(sml);
                        if ([sml respondsToSelector:@selector(play)]) {
                            ((void (*)(id, SEL))objc_msgSend)(sml, @selector(play));
                        }
                        if ([savp isKindOfClass:[AVPlayer class]] && savp.rate > 0.01f && fabsf(gYTVPlaybackRate - 1.0f) >= 0.02f) {
                            savp.rate = gYTVPlaybackRate;
                        }
                        YTVUpdateNowPlayingInfo(sp2, YES, 1);
                    }
                });
            }
        }
        YTVUpdateNowPlayingInfo(p2, YES, wasPlaying ? 1 : 0);
    });
    return MPRemoteCommandHandlerStatusSuccess;
}

static void (*orig_app_remoteControl)(id, SEL, UIEvent *) = NULL;
static void hook_app_remoteControl(id self, SEL _cmd, UIEvent *event) {
    if (event && event.type == UIEventTypeRemoteControl) {
        switch (event.subtype) {
            case UIEventSubtypeRemoteControlPlay:            YTVHandleRemotePlay(); return;
            case UIEventSubtypeRemoteControlPause:           YTVHandleRemotePause(); return;
            case UIEventSubtypeRemoteControlStop:            YTVHandleRemotePause(); return;
            case UIEventSubtypeRemoteControlTogglePlayPause: YTVHandleRemoteTogglePlayPause(); return;
            case UIEventSubtypeRemoteControlNextTrack:       YTVHandleRemoteNextTrack(); return;
            case UIEventSubtypeRemoteControlPreviousTrack:   YTVHandleRemotePreviousTrack(); return;
            default: break;
        }
    }
    if (orig_app_remoteControl) orig_app_remoteControl(self, _cmd, event);
}

static void YTVSetupRemoteCommands(void) {
    static dispatch_once_t rccOnce;
    dispatch_once(&rccOnce, ^{
        dispatch_async(dispatch_get_main_queue(), ^{
            UIApplication *app = [UIApplication sharedApplication];
            if (app && [app respondsToSelector:@selector(beginReceivingRemoteControlEvents)]) {
                [app beginReceivingRemoteControlEvents];
            }
        });

        MPRemoteCommandCenter *rcc = [MPRemoteCommandCenter sharedCommandCenter];
        if (!rcc) return;

        rcc.playCommand.enabled = YES;
        [rcc.playCommand addTargetWithHandler:^MPRemoteCommandHandlerStatus(MPRemoteCommandEvent *e) {
            (void)e;
            return YTVHandleRemotePlay();
        }];

        rcc.pauseCommand.enabled = YES;
        [rcc.pauseCommand addTargetWithHandler:^MPRemoteCommandHandlerStatus(MPRemoteCommandEvent *e) {
            (void)e;
            return YTVHandleRemotePause();
        }];

        rcc.togglePlayPauseCommand.enabled = YES;
        [rcc.togglePlayPauseCommand addTargetWithHandler:^MPRemoteCommandHandlerStatus(MPRemoteCommandEvent *e) {
            (void)e;
            return YTVHandleRemoteTogglePlayPause();
        }];

        rcc.nextTrackCommand.enabled = YES;
        [rcc.nextTrackCommand addTargetWithHandler:^MPRemoteCommandHandlerStatus(MPRemoteCommandEvent *e) {
            (void)e;
            return YTVHandleRemoteNextTrack();
        }];

        rcc.previousTrackCommand.enabled = YES;
        [rcc.previousTrackCommand addTargetWithHandler:^MPRemoteCommandHandlerStatus(MPRemoteCommandEvent *e) {
            (void)e;
            return YTVHandleRemotePreviousTrack();
        }];

        if ([rcc respondsToSelector:@selector(changePlaybackPositionCommand)] && rcc.changePlaybackPositionCommand) {
            rcc.changePlaybackPositionCommand.enabled = YES;
            [rcc.changePlaybackPositionCommand addTargetWithHandler:^MPRemoteCommandHandlerStatus(MPRemoteCommandEvent *e) {
                MPChangePlaybackPositionCommandEvent *pe = (MPChangePlaybackPositionCommandEvent *)e;
                return [pe respondsToSelector:@selector(positionTime)]
                    ? YTVHandleRemoteSeekTo(pe.positionTime)
                    : MPRemoteCommandHandlerStatusCommandFailed;
            }];
        }

        // Disable 15s skip / rating / feedback so LockScreen displays clean Previous / Play-Pause / Next
        rcc.skipForwardCommand.enabled = NO;
        rcc.skipBackwardCommand.enabled = NO;
        rcc.seekForwardCommand.enabled = NO;
        rcc.seekBackwardCommand.enabled = NO;
        rcc.likeCommand.enabled = NO;
        rcc.dislikeCommand.enabled = NO;
        rcc.bookmarkCommand.enabled = NO;
    });
}

static void (*orig_baseWatch_setWatchState)(id, SEL, id, BOOL) = NULL;
static void hook_baseWatch_setWatchState(id self, SEL _cmd, id ws, BOOL autoplay) {
    gYTVActiveWatchVC = self;
    if (orig_baseWatch_setWatchState) orig_baseWatch_setWatchState(self, _cmd, ws, autoplay);
    id pvc = YTVGetIvarId(self, "_playerViewController");
    if (pvc) gYTVActivePlayerVC = pvc;
}

static void (*orig_baseWatch_destroyPlayer)(id, SEL) = NULL;
static void hook_baseWatch_destroyPlayer(id self, SEL _cmd) {
    gYTVDestroyingPlayer++;
    if (orig_baseWatch_destroyPlayer) orig_baseWatch_destroyPlayer(self, _cmd);
    gYTVDestroyingPlayer--;
    gYTVScrubShouldResume = NO;
    gYTVScrubWindowUntil = 0.0;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (!YTVFindActivePlayerVC()) {
            YTVUpdateNowPlayingInfo(nil, YES, 0);
        }
    });
}

static void (*orig_baseWatch_didFinishPlaying)(id, SEL, id) = NULL;
static void hook_baseWatch_didFinishPlaying(id self, SEL _cmd, id pvc) {
    gYTVActiveWatchVC = self;
    if (pvc) gYTVActivePlayerVC = pvc;
    NSString *curVid = YTVWatchCurrentVideoID(self);
    id oldWS = YTVGetIvarId(self, "_watchState");
    id videoListVC = YTVGetIvarId(self, "_videoListViewController");
    BOOL mdx = YTVGetIvarBool(self, "_connectedToMDX");
    NSUInteger plCount = videoListVC ? YTVVideoListEntryCount(videoListVC) : 0;

    if (curVid) YTVRecordPlayedVideoID(curVid);

    if (orig_baseWatch_didFinishPlaying) {
        orig_baseWatch_didFinishPlaying(self, _cmd, pvc);
    }

    if (mdx) return;
    id newWS = YTVGetIvarId(self, "_watchState");
    if (newWS && newWS != oldWS) {
        id nvid = YTVObjCallId(newWS, "videoID");
        YTVBeginAutoNextBgTask(@"pl-native");
        YTVLog(@"AutoNext native playlist advanced -> vid=%@", nvid ?: @"?");
        YTVEnsureAutoNextState();
        @synchronized (gYTVAutoNextLock) {
            gYTVAutoNextTransitionTime = CFAbsoluteTimeGetCurrent();
        }
        return;
    }

    if (videoListVC && plCount > 1) {
        YTVLog(@"AutoNext playlist finished (count=%lu, loop off)", (unsigned long)plCount);
        YTVEndAutoNextBgTask();
        return;
    }

    if ([curVid length] == 0) return;

    YTVEnsureAutoNextState();
    CFAbsoluteTime nowTs = CFAbsoluteTimeGetCurrent();
    @synchronized (gYTVAutoNextLock) {
        if ((nowTs - gYTVAutoNextLastTriggerTime) < 1.5 && [gYTVAutoNextPendingForVid isEqualToString:curVid]) {
            return;
        }
        gYTVAutoNextPendingForVid = [curVid copy];
        gYTVAutoNextLastTriggerTime = nowTs;
    }

    id src = YTVObjCallId(oldWS, "source");
    YTVScheduleAutoNextForWatchVC(self, curVid, src, videoListVC ? @"single-pl-fallback" : @"finish");
}

static BOOL (*orig_watchIPad_shouldExitFS)(id, SEL) = NULL;
static BOOL hook_watchIPad_shouldExitFS(id self, SEL _cmd) {
    BOOL orig = orig_watchIPad_shouldExitFS ? orig_watchIPad_shouldExitFS(self, _cmd) : YES;
    if (!orig) return NO;
    if (YTVShouldTriggerSingleAutoNext(self)) {
        return NO;
    }
    return YES;
}

static BOOL (*orig_watchIPhone_shouldExitFS)(id, SEL) = NULL;
static BOOL hook_watchIPhone_shouldExitFS(id self, SEL _cmd) {
    BOOL orig = orig_watchIPhone_shouldExitFS ? orig_watchIPhone_shouldExitFS(self, _cmd) : YES;
    if (!orig) return NO;
    if (YTVShouldTriggerSingleAutoNext(self)) {
        return NO;
    }
    return YES;
}

static BOOL YTVHandleWatchDidPressNextFallback(id watchVC, id oldWS, NSString *curVid, BOOL allowForwardHistory, NSString *tag) {
    if (!watchVC || YTVGetIvarBool(watchVC, "_connectedToMDX")) return NO;
    id newWS = YTVGetIvarId(watchVC, "_watchState");
    if (newWS != oldWS || !YTVShouldTriggerSingleAutoNext(watchVC) || [curVid length] == 0) {
        return NO;
    }
    id src = YTVObjCallId(oldWS, "source");
    if (allowForwardHistory) {
        NSString *fwdVid = YTVHistoryStepForwardVideoID(curVid);
        if ([fwdVid length] > 0) {
            return YTVAdvanceWatchVCToVideoIDEx(watchVC, fwdVid, src, YES, @"next-hist", nil, NO);
        }
    }
    YTVScheduleAutoNextForWatchVC(watchVC, curVid, src, tag ?: @"next-btn");
    return YES;
}

static BOOL YTVHandleWatchDidPressPreviousFallback(id watchVC, id oldWS, NSString *curVid) {
    if (!watchVC || YTVGetIvarBool(watchVC, "_connectedToMDX")) return NO;
    id newWS = YTVGetIvarId(watchVC, "_watchState");
    if (newWS != oldWS || !YTVShouldTriggerSingleAutoNext(watchVC) || [curVid length] == 0) {
        return NO;
    }
    id src = YTVObjCallId(oldWS, "source");
    NSString *prevVid = YTVHistoryStepBackVideoID(curVid);
    if ([prevVid length] > 0) {
        return YTVAdvanceWatchVCToVideoIDEx(watchVC, prevVid, src, YES, @"prev-hist", nil, NO);
    }
    id pvc = YTVGetIvarId(watchVC, "_playerViewController") ?: gYTVActivePlayerVC;
    id mlp = YTVGetIvarId(pvc, "_player");
    if ([pvc respondsToSelector:@selector(didSeekToTime:)]) {
        ((void (*)(id, SEL, double))objc_msgSend)(pvc, @selector(didSeekToTime:), 0.0);
    } else if (mlp && [mlp respondsToSelector:@selector(seekToTime:)]) {
        ((void (*)(id, SEL, double))objc_msgSend)(mlp, @selector(seekToTime:), 0.0);
    }
    YTVForceBackgroundPlaybackAllowed(pvc);
    YTVForceBackgroundPlaybackAllowed(mlp);
    YTVEnsurePlaybackAudioSession();
    if ([pvc respondsToSelector:@selector(didPressPlay)]) {
        ((void (*)(id, SEL))objc_msgSend)(pvc, @selector(didPressPlay));
    } else if (mlp && [mlp respondsToSelector:@selector(play)]) {
        ((void (*)(id, SEL))objc_msgSend)(mlp, @selector(play));
    }
    YTVDetachPlayerLayerIfBackground(mlp);
    YTVUpdateNowPlayingInfo(pvc, YES, 1);
    return YES;
}

static void (*orig_watchIPad_didPressNext)(id, SEL) = NULL;
static void hook_watchIPad_didPressNext(id self, SEL _cmd) {
    gYTVActiveWatchVC = self;
    id oldWS = YTVGetIvarId(self, "_watchState");
    NSString *curVid = YTVWatchCurrentVideoID(self);
    if (orig_watchIPad_didPressNext) orig_watchIPad_didPressNext(self, _cmd);
    YTVHandleWatchDidPressNextFallback(self, oldWS, curVid, YES, @"next-btn");
}

static void (*orig_watchIPhone_didPressNext)(id, SEL) = NULL;
static void hook_watchIPhone_didPressNext(id self, SEL _cmd) {
    gYTVActiveWatchVC = self;
    id oldWS = YTVGetIvarId(self, "_watchState");
    NSString *curVid = YTVWatchCurrentVideoID(self);
    if (orig_watchIPhone_didPressNext) orig_watchIPhone_didPressNext(self, _cmd);
    YTVHandleWatchDidPressNextFallback(self, oldWS, curVid, YES, @"next-btn");
}

static void (*orig_watchIPad_didPressPrevious)(id, SEL) = NULL;
static void hook_watchIPad_didPressPrevious(id self, SEL _cmd) {
    gYTVActiveWatchVC = self;
    id oldWS = YTVGetIvarId(self, "_watchState");
    NSString *curVid = YTVWatchCurrentVideoID(self);
    if (orig_watchIPad_didPressPrevious) orig_watchIPad_didPressPrevious(self, _cmd);
    YTVHandleWatchDidPressPreviousFallback(self, oldWS, curVid);
}

static void (*orig_watchIPhone_didPressPrevious)(id, SEL) = NULL;
static void hook_watchIPhone_didPressPrevious(id self, SEL _cmd) {
    gYTVActiveWatchVC = self;
    id oldWS = YTVGetIvarId(self, "_watchState");
    NSString *curVid = YTVWatchCurrentVideoID(self);
    if (orig_watchIPhone_didPressPrevious) orig_watchIPhone_didPressPrevious(self, _cmd);
    YTVHandleWatchDidPressPreviousFallback(self, oldWS, curVid);
}

static void (*orig_pvc_statePlaying)(id, SEL) = NULL;
static void hook_pvc_statePlaying(id self, SEL _cmd) {
    gYTVActivePlayerVC = self;
    id watchVC = YTVFindWatchVCFromPlayerVC(self);
    if (watchVC) gYTVActiveWatchVC = watchVC;
    YTVForceBackgroundPlaybackAllowed(self);
    id mlp = YTVGetIvarId(self, "_player");
    if (mlp) {
        YTVForceBackgroundPlaybackAllowed(mlp);
        YTVDetachPlayerLayerIfBackground(mlp);
        YTVEnsureBoundaryEOFObserverForMLPlayer(mlp);
    }
    if (orig_pvc_statePlaying) orig_pvc_statePlaying(self, _cmd);
    YTVDetachPlayerLayerIfBackground(mlp);
    YTVEndAutoNextBgTask();
    YTVEnsureAutoNextState();
    @synchronized (gYTVAutoNextLock) {
        gYTVAutoNextFailCount = 0;
        gYTVAutoNextLastErrVid = nil;
        gYTVAutoNextLastErrTime = 0;
    }
    YTVUpdateNowPlayingInfo(self, YES, 1);
}

static void (*orig_pvc_statePaused)(id, SEL) = NULL;
static void hook_pvc_statePaused(id self, SEL _cmd) {
    gYTVActivePlayerVC = self;
    if (orig_pvc_statePaused) orig_pvc_statePaused(self, _cmd);
    YTVUpdateNowPlayingInfo(self, YES, 0);
}

static void (*orig_pvc_stateFinished)(id, SEL) = NULL;
static void hook_pvc_stateFinished(id self, SEL _cmd) {
    gYTVActivePlayerVC = self;
    if (orig_pvc_stateFinished) orig_pvc_stateFinished(self, _cmd);
    YTVUpdateNowPlayingInfo(self, YES, 0);
}

static void (*orig_pvc_timeChanged)(id, SEL, double) = NULL;
static void hook_pvc_timeChanged(id self, SEL _cmd, double t) {
    if (orig_pvc_timeChanged) orig_pvc_timeChanged(self, _cmd, t);
    gYTVActivePlayerVC = self;
    YTVUpdateNowPlayingInfo(self, NO, -1);
}

static void (*orig_pvc_didStartScrubbing)(id, SEL) = NULL;
static void hook_pvc_didStartScrubbing(id self, SEL _cmd) {
    gYTVActivePlayerVC = self;
    id ml = YTVGetIvarId(self, "_player");
    AVPlayer *avp = (AVPlayer *)YTVGetIvarId(ml, "_player");
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    BOOL wasPlaying = (now < gYTVScrubWindowUntil)
        ? gYTVScrubShouldResume
        : (YTVIsMLPlayingOrBuffering(ml, avp) || gYTVNowPlayingLastPlaying);
    gYTVScrubShouldResume = wasPlaying;
    gYTVScrubWindowUntil = now + 4.0;
    if (orig_pvc_didStartScrubbing) orig_pvc_didStartScrubbing(self, _cmd);
    if (wasPlaying) {
        YTVSetIvarChar(self, "_wasPlayingBeforeSeeking", 1);
    }
}

static void (*orig_pvc_didSeekToTime)(id, SEL, double) = NULL;
static void hook_pvc_didSeekToTime(id self, SEL _cmd, double t) {
    gYTVActivePlayerVC = self;
    id ml = YTVGetIvarId(self, "_player");
    AVPlayer *avp = (AVPlayer *)YTVGetIvarId(ml, "_player");
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    BOOL wasPlaying = (now < gYTVScrubWindowUntil)
        ? gYTVScrubShouldResume
        : (YTVIsMLPlayingOrBuffering(ml, avp) || YTVGetIvarBool(self, "_wasPlayingBeforeSeeking") || gYTVNowPlayingLastPlaying);
    gYTVScrubShouldResume = wasPlaying;
    gYTVScrubWindowUntil = now + 3.0;
    NSInteger seq = ++gYTVSeekSeq;
    if (wasPlaying) {
        YTVSetIvarChar(self, "_wasPlayingBeforeSeeking", 1);
        if (ml) {
            YTVSetIvarChar(ml, "_pendingPlay", 1);
            YTVSetIvarChar(ml, "_manuallyPaused", 0);
        }
    }
    if (orig_pvc_didSeekToTime) orig_pvc_didSeekToTime(self, _cmd, t);
    if (wasPlaying) {
        YTVEnsurePlaybackAudioSession();
        YTVDetachPlayerLayerIfBackground(ml);
        if (ml && (![avp isKindOfClass:[AVPlayer class]] || avp.rate < 0.01f) && [ml respondsToSelector:@selector(play)]) {
            ((void (*)(id, SEL))objc_msgSend)(ml, @selector(play));
        }
        if ([avp isKindOfClass:[AVPlayer class]] && avp.rate > 0.01f && fabsf(gYTVPlaybackRate - 1.0f) >= 0.02f) {
            avp.rate = gYTVPlaybackRate;
        }
        __weak id weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.40 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (gYTVSeekSeq != seq || !gYTVScrubShouldResume) return;
            id ss = weakSelf;
            id sml = ss ? YTVGetIvarId(ss, "_player") : nil;
            AVPlayer *savp = (AVPlayer *)YTVGetIvarId(sml, "_player");
            if (sml && !YTVGetIvarBool(sml, "_manuallyPaused") && (![savp isKindOfClass:[AVPlayer class]] || savp.rate < 0.01f)) {
                YTVEnsurePlaybackAudioSession();
                if ([sml respondsToSelector:@selector(play)]) ((void (*)(id, SEL))objc_msgSend)(sml, @selector(play));
                YTVUpdateNowPlayingInfo(ss, YES, 1);
            }
        });
    }
    YTVUpdateNowPlayingInfo(self, YES, wasPlaying ? 1 : -1);
}

static void (*orig_pvc_didEndScrubbing)(id, SEL) = NULL;
static void hook_pvc_didEndScrubbing(id self, SEL _cmd) {
    gYTVActivePlayerVC = self;
    if (orig_pvc_didEndScrubbing) orig_pvc_didEndScrubbing(self, _cmd);
    if (gYTVScrubShouldResume) {
        gYTVScrubWindowUntil = CFAbsoluteTimeGetCurrent() + 2.5;
        id ml = YTVGetIvarId(self, "_player");
        AVPlayer *avp = (AVPlayer *)YTVGetIvarId(ml, "_player");
        if (ml && !YTVGetIvarBool(ml, "_manuallyPaused") && (![avp isKindOfClass:[AVPlayer class]] || avp.rate < 0.01f)) {
            YTVEnsurePlaybackAudioSession();
            if ([ml respondsToSelector:@selector(play)]) ((void (*)(id, SEL))objc_msgSend)(ml, @selector(play));
        }
        YTVUpdateNowPlayingInfo(self, YES, 1);
    }
}

static void (*orig_pvc_didPressPlay)(id, SEL) = NULL;
static void hook_pvc_didPressPlay(id self, SEL _cmd) {
    gYTVActivePlayerVC = self;
    gYTVScrubShouldResume = YES;
    YTVForceBackgroundPlaybackAllowed(self);
    YTVEnsurePlaybackAudioSession();
    id mlp = YTVGetIvarId(self, "_player");
    if (mlp) {
        YTVSetIvarChar(mlp, "_manuallyPaused", 0);
        YTVForceBackgroundPlaybackAllowed(mlp);
        YTVDetachPlayerLayerIfBackground(mlp);
    }
    if (orig_pvc_didPressPlay) orig_pvc_didPressPlay(self, _cmd);
    if (mlp) YTVDetachPlayerLayerIfBackground(mlp);
    YTVUpdateNowPlayingInfo(self, YES, 1);
}

static void (*orig_pvc_didPressPause)(id, SEL) = NULL;
static void hook_pvc_didPressPause(id self, SEL _cmd) {
    gYTVActivePlayerVC = self;
    gYTVScrubShouldResume = NO;
    gYTVScrubWindowUntil = 0.0;
    gYTVManualPauseDepth++;
    if (orig_pvc_didPressPause) orig_pvc_didPressPause(self, _cmd);
    gYTVManualPauseDepth--;
    YTVUpdateNowPlayingInfo(self, YES, 0);
}

static void (*orig_pvc_readyToPlay)(id, SEL) = NULL;
static void hook_pvc_readyToPlay(id self, SEL _cmd) {
    YTVForceBackgroundPlaybackAllowed(self);
    id mlp = YTVGetIvarId(self, "_player");
    if (mlp) {
        YTVForceBackgroundPlaybackAllowed(mlp);
        YTVDetachPlayerLayerIfBackground(mlp);
    }
    YTVEnsurePlaybackAudioSession();
    if (orig_pvc_readyToPlay) orig_pvc_readyToPlay(self, _cmd);
    gYTVActivePlayerVC = self;
    id watchVC = YTVFindWatchVCFromPlayerVC(self);
    if (watchVC) gYTVActiveWatchVC = watchVC;
    if (mlp) {
        YTVDetachPlayerLayerIfBackground(mlp);
        YTVEnsureBoundaryEOFObserverForMLPlayer(mlp);
    }
    YTVUpdateNowPlayingInfo(self, YES, -1);
}

static void (*orig_pvc_loadWithStreamManifest)(id, SEL, id, id, BOOL) = NULL;
static void hook_pvc_loadWithStreamManifest(id self, SEL _cmd, id manifest, id caps, BOOL airPlay) {
    YTVForceBackgroundPlaybackAllowed(self);
    YTVEnsurePlaybackAudioSession();
    if (orig_pvc_loadWithStreamManifest) orig_pvc_loadWithStreamManifest(self, _cmd, manifest, caps, airPlay);
}

static void (*orig_pvc_appWillResignActive)(id, SEL) = NULL;
static void hook_pvc_appWillResignActive(id self, SEL _cmd) {
    gYTVAppResigning = YES;
    gYTVResignWindowUntil = CFAbsoluteTimeGetCurrent() + 1.5;
    YTVForceBackgroundPlaybackAllowed(self);
    id mlp = YTVGetIvarId(self, "_player");
    if (mlp) {
        YTVForceBackgroundPlaybackAllowed(mlp);
        YTVDetachPlayerLayerIfBackground(mlp);
    }
    YTVEnsurePlaybackAudioSession();
    if (YTVShouldAllowBackgroundPlayback()) {
        gYTVSuppressResignPause++;
        if (orig_pvc_appWillResignActive) orig_pvc_appWillResignActive(self, _cmd);
        gYTVSuppressResignPause--;
    } else if (orig_pvc_appWillResignActive) {
        orig_pvc_appWillResignActive(self, _cmd);
    }
    if (mlp) YTVDetachPlayerLayerIfBackground(mlp);
    YTVUpdateNowPlayingInfo(self, YES, -1);
}

static void (*orig_pvc_viewWillDisappear)(id, SEL, BOOL) = NULL;
static void hook_pvc_viewWillDisappear(id self, SEL _cmd, BOOL animated) {
    BOOL keepBkg = (YTVShouldAllowBackgroundPlayback() &&
                    gYTVDestroyingPlayer == 0 &&
                    YTVIsAppBackgroundOrResigning() &&
                    YTVFindActiveWatchVC() != nil);
    if (keepBkg) {
        gYTVResignWindowUntil = CFAbsoluteTimeGetCurrent() + 1.5;
        YTVForceBackgroundPlaybackAllowed(self);
        id mlp = YTVGetIvarId(self, "_player");
        if (mlp) {
            YTVForceBackgroundPlaybackAllowed(mlp);
            YTVDetachPlayerLayerIfBackground(mlp);
        }
        YTVEnsurePlaybackAudioSession();
        gYTVSuppressResignPause++;
        if (orig_pvc_viewWillDisappear) orig_pvc_viewWillDisappear(self, _cmd, animated);
        gYTVSuppressResignPause--;
        if (mlp) YTVDetachPlayerLayerIfBackground(mlp);
        YTVUpdateNowPlayingInfo(self, YES, -1);
        return;
    }
    if (orig_pvc_viewWillDisappear) orig_pvc_viewWillDisappear(self, _cmd, animated);
}

static void (*orig_pvc_appDidEnterBackground)(id, SEL) = NULL;
static void hook_pvc_appDidEnterBackground(id self, SEL _cmd) {
    gYTVInBackground = YES;
    gYTVResignWindowUntil = CFAbsoluteTimeGetCurrent() + 1.5;
    YTVForceBackgroundPlaybackAllowed(self);
    id mlp = YTVGetIvarId(self, "_player");
    if (mlp) {
        YTVForceBackgroundPlaybackAllowed(mlp);
        YTVDetachPlayerLayerIfBackground(mlp);
    }
    YTVEnsurePlaybackAudioSession();
    if (YTVShouldAllowBackgroundPlayback()) {
        gYTVSuppressResignPause++;
        if (orig_pvc_appDidEnterBackground) orig_pvc_appDidEnterBackground(self, _cmd);
        gYTVSuppressResignPause--;
    } else if (orig_pvc_appDidEnterBackground) {
        orig_pvc_appDidEnterBackground(self, _cmd);
    }
    if (mlp) YTVDetachPlayerLayerIfBackground(mlp);
    YTVUpdateNowPlayingInfo(self, YES, -1);
}

static BOOL (*orig_pvc_bkgAllowed)(id, SEL) = NULL;
static BOOL hook_pvc_bkgAllowed(id self, SEL _cmd) {
    if (YTVShouldAllowBackgroundPlayback()) return YES;
    return orig_pvc_bkgAllowed ? orig_pvc_bkgAllowed(self, _cmd) : NO;
}

static void (*orig_mlPlayer_loadManifest)(id, SEL, id, id, id, double, BOOL, id) = NULL;
static void hook_mlPlayer_loadManifest(id self, SEL _cmd, id manifest, id caps, id services, double initTime, BOOL airPlay, id auth) {
    YTVForceBackgroundPlaybackAllowed(self);
    YTVEnsurePlaybackAudioSession();
    if (orig_mlPlayer_loadManifest) orig_mlPlayer_loadManifest(self, _cmd, manifest, caps, services, initTime, airPlay, auth);
    YTVForceBackgroundPlaybackAllowed(self);
    YTVDetachPlayerLayerIfBackground(self);
}

static void (*orig_mlPlayer_setAndObserve)(id, SEL, id, id) = NULL;
static void hook_mlPlayer_setAndObserve(id self, SEL _cmd, id item, id player) {
    AVPlayer *oldAVP = (AVPlayer *)YTVGetIvarId(self, "_player");
    YTVRemoveBoundaryObserverFromAVP(oldAVP);
    if ([player isKindOfClass:[AVPlayer class]]) {
        YTVRemoveBoundaryObserverFromAVP((AVPlayer *)player);
    }
    YTVForceBackgroundPlaybackAllowed(self);
    YTVEnsurePlaybackAudioSession();
    if (orig_mlPlayer_setAndObserve) orig_mlPlayer_setAndObserve(self, _cmd, item, player);
    YTVDetachPlayerLayerIfBackground(self);
    YTVEnsureBoundaryEOFObserverForMLPlayer(self);
}

static void (*orig_mlPlayer_appDidEnterBackground)(id, SEL) = NULL;
static void hook_mlPlayer_appDidEnterBackground(id self, SEL _cmd) {
    gYTVInBackground = YES;
    gYTVResignWindowUntil = CFAbsoluteTimeGetCurrent() + 1.5;
    YTVForceBackgroundPlaybackAllowed(self);
    YTVDetachPlayerLayerIfBackground(self);
    YTVEnsurePlaybackAudioSession();
    if (YTVShouldAllowBackgroundPlayback()) {
        gYTVSuppressResignPause++;
        if (orig_mlPlayer_appDidEnterBackground) orig_mlPlayer_appDidEnterBackground(self, _cmd);
        gYTVSuppressResignPause--;
    } else if (orig_mlPlayer_appDidEnterBackground) {
        orig_mlPlayer_appDidEnterBackground(self, _cmd);
    }
    YTVDetachPlayerLayerIfBackground(self);
}

static void (*orig_mlPlayer_appDidBecomeActive)(id, SEL) = NULL;
static void hook_mlPlayer_appDidBecomeActive(id self, SEL _cmd) {
    gYTVInBackground = NO;
    gYTVAppResigning = NO;
    YTVForceBackgroundPlaybackAllowed(self);
    YTVReattachPlayerLayerIfForeground(self);
    if (orig_mlPlayer_appDidBecomeActive) orig_mlPlayer_appDidBecomeActive(self, _cmd);
}

static void (*orig_mlPlayer_seekToTime)(id, SEL, double) = NULL;
static void hook_mlPlayer_seekToTime(id self, SEL _cmd, double t) {
    AVPlayer *avp = (AVPlayer *)YTVGetIvarId(self, "_player");
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    BOOL wasPlaying = (now < gYTVScrubWindowUntil)
        ? gYTVScrubShouldResume
        : (YTVIsMLPlayingOrBuffering(self, avp) || gYTVNowPlayingLastPlaying);
    if (orig_mlPlayer_seekToTime) orig_mlPlayer_seekToTime(self, _cmd, t);
    if (wasPlaying && !YTVGetIvarBool(self, "_manuallyPaused")) {
        gYTVScrubShouldResume = YES;
        gYTVScrubWindowUntil = now + 2.5;
        YTVSetIvarChar(self, "_pendingPlay", 1);
        YTVDetachPlayerLayerIfBackground(self);
    }
}

static void (*orig_mlPlayer_itemStatusDidChange)(id, SEL) = NULL;
static void hook_mlPlayer_itemStatusDidChange(id self, SEL _cmd) {
    if (orig_mlPlayer_itemStatusDidChange) orig_mlPlayer_itemStatusDidChange(self, _cmd);
    AVPlayerItem *item = (AVPlayerItem *)YTVGetIvarId(self, "_playerItem");
    AVPlayer *avp = (AVPlayer *)YTVGetIvarId(self, "_player");
    if ([item isKindOfClass:[AVPlayerItem class]] && item.status == AVPlayerItemStatusReadyToPlay) {
        YTVDetachPlayerLayerIfBackground(self);
        YTVEnsureBoundaryEOFObserverForMLPlayer(self);
        CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        if (now < gYTVScrubWindowUntil && gYTVScrubShouldResume && !YTVGetIvarBool(self, "_manuallyPaused")) {
            if (![avp isKindOfClass:[AVPlayer class]] || avp.rate < 0.01f) {
                YTVEnsurePlaybackAudioSession();
                if ([self respondsToSelector:@selector(play)]) {
                    ((void (*)(id, SEL))objc_msgSend)(self, @selector(play));
                }
            }
        }
    }
}

static void (*orig_mlPlayer_playbackDidReachEnd)(id, SEL) = NULL;
static void hook_mlPlayer_playbackDidReachEnd(id self, SEL _cmd) {
    YTVBeginAutoNextBgTask(@"reachEnd");
    AVPlayer *avp = (AVPlayer *)YTVGetIvarId(self, "_player");
    YTVRemoveBoundaryObserverFromAVP(avp);
    if (orig_mlPlayer_playbackDidReachEnd) orig_mlPlayer_playbackDidReachEnd(self, _cmd);
}

static BOOL (*orig_mlPlayer_bkgAllowed)(id, SEL) = NULL;
static BOOL hook_mlPlayer_bkgAllowed(id self, SEL _cmd) {
    if (YTVShouldAllowBackgroundPlayback()) return YES;
    return orig_mlPlayer_bkgAllowed ? orig_mlPlayer_bkgAllowed(self, _cmd) : NO;
}

static double YTVObjCallDouble(id obj, SEL sel) {
    if (!obj || ![obj respondsToSelector:sel]) return 0.0;
    return ((double (*)(id, SEL))objc_msgSend)(obj, sel);
}

static id YTVFindWatchVCFromPlayerVC(id pvc) {
    if (!pvc) return nil;
    Class watchCls = objc_getClass("YTBaseWatchViewController");
    if (!watchCls) return nil;
    if ([pvc isKindOfClass:[UIViewController class]]) {
        UIViewController *vc = [(UIViewController *)pvc parentViewController];
        while (vc) {
            if ([vc isKindOfClass:watchCls]) return vc;
            vc = [vc parentViewController];
        }
        UIResponder *r = [[(UIViewController *)pvc view] nextResponder];
        while (r) {
            if ([r isKindOfClass:watchCls]) return r;
            r = [r nextResponder];
        }
    }
    return nil;
}

static BOOL YTVIsMLPlayerStuckAtEOF(id mlPlayer, double *outCur, double *outDur, float *outRate, int *outState) {
    int state = YTVGetIvarInt(mlPlayer, "_state");
    if (outState) *outState = state;
    if (state == 7 || state <= 1) return NO;
    if (YTVGetIvarBool(mlPlayer, "_manuallyPaused")) return NO;
    if (YTVObjCallBool(mlPlayer, "isLive")) return NO;

    AVPlayer *avp = (AVPlayer *)YTVGetIvarId(mlPlayer, "_player");
    AVPlayerItem *item = (AVPlayerItem *)YTVGetIvarId(mlPlayer, "_playerItem");
    if (![avp isKindOfClass:[AVPlayer class]] || ![item isKindOfClass:[AVPlayerItem class]]) return NO;
    if (item.status != AVPlayerItemStatusReadyToPlay) return NO;

    double cur = YTVObjCallDouble(mlPlayer, @selector(currentMediaTime));
    double dur = YTVObjCallDouble(mlPlayer, @selector(totalMediaTime));
    if (outCur) *outCur = cur;
    if (outDur) *outDur = dur;
    if (outRate) *outRate = avp.rate;
    if (!isfinite(cur) || !isfinite(dur) || dur <= 3.0 || cur <= 3.0) return NO;
    if (cur < dur - 1.0) return NO;
    return (avp.rate < 0.01f || cur >= dur - 0.08);
}

static void YTVEnsureBoundaryEOFObserverForMLPlayer(id mlPlayer) {
    if (!mlPlayer) return;
    AVPlayer *avp = (AVPlayer *)YTVGetIvarId(mlPlayer, "_player");
    AVPlayerItem *item = (AVPlayerItem *)YTVGetIvarId(mlPlayer, "_playerItem");
    if (![avp isKindOfClass:[AVPlayer class]] || ![item isKindOfClass:[AVPlayerItem class]]) return;
    if (item.status != AVPlayerItemStatusReadyToPlay) return;
    if (objc_getAssociatedObject(item, kYTVBoundaryAttachedKey)) return;

    double dur = YTVObjCallDouble(mlPlayer, @selector(totalMediaTime));
    if (!isfinite(dur) || dur <= 3.0 || YTVObjCallBool(mlPlayer, "isLive")) return;

    YTVRemoveBoundaryObserverFromAVP(avp);
    objc_setAssociatedObject(item, kYTVBoundaryAttachedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    CMTime tEnd = CMTimeMakeWithSeconds(MAX(0.5, dur - 0.2), 600);
    __weak id weakML = mlPlayer;
    __weak id weakItem = item;
    id obs = [avp addBoundaryTimeObserverForTimes:@[[NSValue valueWithCMTime:tEnd]]
                                            queue:dispatch_get_main_queue()
                                       usingBlock:^{
        id strongML = weakML;
        id strongItem = weakItem;
        if (!strongML || !strongItem) return;
        if (YTVGetIvarId(strongML, "_playerItem") != strongItem) return;
        if (YTVGetIvarInt(strongML, "_state") == 7) return;
        if (YTVGetIvarBool(strongML, "_manuallyPaused")) return;

        YTVBeginAutoNextBgTask(@"boundary-eof");
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.75 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            id sML = weakML;
            id sItem = weakItem;
            if (!sML || !sItem) return;
            if (YTVGetIvarId(sML, "_playerItem") != sItem) return;
            double c2 = 0.0, d2 = 0.0;
            float r2 = 0.0f;
            int st2 = 0;
            if (YTVIsMLPlayerStuckAtEOF(sML, &c2, &d2, &r2, &st2)) {
                YTVLog(@"AutoNext EOF boundary recovery (state=%d cur=%.2f dur=%.2f rate=%.2f bg=%d) -> playbackDidReachEnd",
                       st2, c2, d2, r2, YTVIsAppInBackground() ? 1 : 0);
                ((void (*)(id, SEL))objc_msgSend)(sML, @selector(playbackDidReachEnd));
            }
        });
    }];
    if (obs) {
        objc_setAssociatedObject(avp, kYTVAVPBoundaryObsKey, obs, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
}

static void (*orig_mlPlayer_updateTimes)(id, SEL) = NULL;
static void hook_mlPlayer_updateTimes(id self, SEL _cmd) {
    if (orig_mlPlayer_updateTimes) orig_mlPlayer_updateTimes(self, _cmd);
    YTVDetachPlayerLayerIfBackground(self);
    YTVEnsureBoundaryEOFObserverForMLPlayer(self);
    AVPlayerItem *item = (AVPlayerItem *)YTVGetIvarId(self, "_playerItem");
    if (![item isKindOfClass:[AVPlayerItem class]]) return;

    double cur = 0.0, dur = 0.0;
    float rate = 0.0f;
    int state = 0;
    if (!YTVIsMLPlayerStuckAtEOF(self, &cur, &dur, &rate, &state)) {
        if (objc_getAssociatedObject(item, kYTVEOFStallTsKey)) {
            objc_setAssociatedObject(item, kYTVEOFStallTsKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        return;
    }

    YTVBeginAutoNextBgTask(@"updateTimes-eof");
    CFAbsoluteTime nowTs = CFAbsoluteTimeGetCurrent();
    NSNumber *firstTs = objc_getAssociatedObject(item, kYTVEOFStallTsKey);
    if (!firstTs) {
        objc_setAssociatedObject(item, kYTVEOFStallTsKey, @(nowTs), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if (YTVIsAppInBackground() && cur >= dur - 0.05) {
            objc_setAssociatedObject(item, kYTVEOFStallTsKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            YTVLog(@"AutoNext EOF stall recovery (bg updateTimes immediate cur=%.2f dur=%.2f rate=%.2f) -> playbackDidReachEnd", cur, dur, rate);
            ((void (*)(id, SEL))objc_msgSend)(self, @selector(playbackDidReachEnd));
        }
        return;
    }
    double waitNeed = YTVIsAppInBackground() ? 0.5 : 1.2;
    if ((nowTs - [firstTs doubleValue]) >= waitNeed) {
        objc_setAssociatedObject(item, kYTVEOFStallTsKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        YTVLog(@"AutoNext EOF stall recovery (updateTimes state=%d cur=%.2f dur=%.2f rate=%.2f bg=%d) -> playbackDidReachEnd",
               state, cur, dur, rate, YTVIsAppInBackground() ? 1 : 0);
        ((void (*)(id, SEL))objc_msgSend)(self, @selector(playbackDidReachEnd));
    }
}

static void (*orig_mlPlayer_rateDidChange)(id, SEL) = NULL;
static void hook_mlPlayer_rateDidChange(id self, SEL _cmd) {
    if (orig_mlPlayer_rateDidChange) orig_mlPlayer_rateDidChange(self, _cmd);
    YTVDetachPlayerLayerIfBackground(self);
    YTVEnsureBoundaryEOFObserverForMLPlayer(self);
    AVPlayer *avp = (AVPlayer *)YTVGetIvarId(self, "_player");
    AVPlayerItem *item = (AVPlayerItem *)YTVGetIvarId(self, "_playerItem");
    if ([avp isKindOfClass:[AVPlayer class]] && avp.rate > 0.01f) {
        if (fabsf(gYTVPlaybackRate - 1.0f) >= 0.02f && fabsf(avp.rate - gYTVPlaybackRate) > 0.01f) {
            avp.rate = gYTVPlaybackRate;
        }
        YTVUpdateNowPlayingInfo(nil, YES, 1);
    } else if ([item isKindOfClass:[AVPlayerItem class]] && item.status == AVPlayerItemStatusReadyToPlay) {
        CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        if (now < gYTVScrubWindowUntil && gYTVScrubShouldResume && !YTVGetIvarBool(self, "_manuallyPaused")) {
            double c0 = YTVObjCallDouble(self, @selector(currentMediaTime));
            double d0 = YTVObjCallDouble(self, @selector(totalMediaTime));
            if (d0 <= 1.0 || c0 < d0 - 0.8) {
                YTVEnsurePlaybackAudioSession();
                if ([self respondsToSelector:@selector(play)]) ((void (*)(id, SEL))objc_msgSend)(self, @selector(play));
            }
        }
    }
    double cur = 0.0, dur = 0.0;
    float rate = 0.0f;
    int state = 0;
    if (!YTVIsMLPlayerStuckAtEOF(self, &cur, &dur, &rate, &state)) return;

    YTVBeginAutoNextBgTask(@"rateDidChange-eof");
    __weak id weakSelf = self;
    __weak id weakItem = item;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        id strongSelf = weakSelf;
        id strongItem = weakItem;
        if (!strongSelf || !strongItem) return;
        if (YTVGetIvarId(strongSelf, "_playerItem") != strongItem) return;
        double c2 = 0.0, d2 = 0.0;
        float r2 = 0.0f;
        int st2 = 0;
        if (YTVIsMLPlayerStuckAtEOF(strongSelf, &c2, &d2, &r2, &st2)) {
            YTVLog(@"AutoNext EOF stall recovery (rateDidChange state=%d cur=%.2f dur=%.2f rate=%.2f bg=%d) -> playbackDidReachEnd",
                   st2, c2, d2, r2, YTVIsAppInBackground() ? 1 : 0);
            ((void (*)(id, SEL))objc_msgSend)(strongSelf, @selector(playbackDidReachEnd));
        }
    });
}

// --- Signed-In Safety & Karaoke UI Preservation (1.0.11) ---
static NSTimeInterval gYTVManualWhatToWatchTs = 0;

static void ytv_noopSetAuthentication(id self, SEL _cmd, id auth) {
    (void)self; (void)_cmd; (void)auth;
}

static void YTVEnsureStreamSetAuthenticationSafe(void) {
    SEL sel = @selector(setAuthentication:);
    const char *names[] = { "YTStream", "MLRemoteStream" };
    for (int i = 0; i < 2; i++) {
        Class cls = objc_getClass(names[i]);
        if (cls && !class_respondsToSelector(cls, sel)) {
            BOOL added = class_addMethod(cls, sel, (IMP)ytv_noopSetAuthentication, "v@:@");
            YTVLog(@"Added safe setAuthentication: on %s -> %d", names[i], (int)added);
        }
    }
}

static BOOL YTVHasKaraokePreset(void) {
    static BOOL sChecked = NO;
    static BOOL sHasKaraoke = NO;
    static NSTimeInterval sLastCheck = 0;
    NSTimeInterval now = CFAbsoluteTimeGetCurrent();
    if (!sChecked || (now - sLastCheck > 3.0)) {
        sLastCheck = now;
        sChecked = YES;
        NSDictionary *prefs = [NSDictionary dictionaryWithContentsOfFile:
            @"/var/mobile/Library/Preferences/dev.preloading.tubereplacer.preferences.plist"];
        id trend = [prefs isKindOfClass:[NSDictionary class]] ? prefs[@"TrendingBrowseId"] : nil;
        sHasKaraoke = ([trend isKindOfClass:[NSString class]] && [(NSString *)trend length] > 0);
    }
    return sHasKaraoke;
}

static id YTVGetIvarObj(id obj, const char *ivarName) {
    if (!obj || !ivarName) return nil;
    Ivar iv = class_getInstanceVariable(object_getClass(obj), ivarName);
    return iv ? object_getIvar(obj, iv) : nil;
}

static void (*orig_naviPad_showHome)(id, SEL) = NULL;
static void hook_naviPad_showHome(id self, SEL _cmd) {
    if (YTVHasKaraokePreset()) {
        id gc = YTVGetIvarObj(self, "_guideController");
        SEL spSel = @selector(selectPopular);
        if (gc && [gc respondsToSelector:spSel]) {
            ((void (*)(id, SEL))objc_msgSend)(gc, spSel);
            return;
        }
    }
    if (orig_naviPad_showHome) orig_naviPad_showHome(self, _cmd);
}

static void (*orig_naviPhone_showHome)(id, SEL) = NULL;
static void hook_naviPhone_showHome(id self, SEL _cmd) {
    if (YTVHasKaraokePreset()) {
        id gvc = YTVGetIvarObj(self, "_guideViewController");
        SEL gcSel = @selector(guideController);
        id gc = (gvc && [gvc respondsToSelector:gcSel]) ? ((id (*)(id, SEL))objc_msgSend)(gvc, gcSel) : nil;
        SEL spSel = @selector(selectPopular);
        if (gc && [gc respondsToSelector:spSel]) {
            ((void (*)(id, SEL))objc_msgSend)(gc, spSel);
            return;
        }
    }
    if (orig_naviPhone_showHome) orig_naviPhone_showHome(self, _cmd);
}

static void (*orig_guide_selectWhatToWatch)(id, SEL) = NULL;
static void hook_guide_selectWhatToWatch(id self, SEL _cmd) {
    if (YTVHasKaraokePreset() && (CFAbsoluteTimeGetCurrent() - gYTVManualWhatToWatchTs > 1.5)) {
        SEL spSel = @selector(selectPopular);
        if ([self respondsToSelector:spSel]) {
            ((void (*)(id, SEL))objc_msgSend)(self, spSel);
            return;
        }
    }
    gYTVManualWhatToWatchTs = 0;
    if (orig_guide_selectWhatToWatch) orig_guide_selectWhatToWatch(self, _cmd);
}

static void (*orig_guideFeed_didSelectWTW)(id, SEL) = NULL;
static void hook_guideFeed_didSelectWTW(id self, SEL _cmd) {
    gYTVManualWhatToWatchTs = CFAbsoluteTimeGetCurrent();
    if (orig_guideFeed_didSelectWTW) orig_guideFeed_didSelectWTW(self, _cmd);
}

static void (*orig_guideFeed_addCategories)(id, SEL) = NULL;
static void hook_guideFeed_addCategories(id self, SEL _cmd) {
    SEL ccSel = @selector(categoriesCount);
    if ([self respondsToSelector:ccSel]) {
        NSUInteger cc = ((NSUInteger (*)(id, SEL))objc_msgSend)(self, ccSel);
        if (cc > 0) return;
    }
    if (orig_guideFeed_addCategories) orig_guideFeed_addCategories(self, _cmd);
}

static void YTVEnsureGuideFeedCategories(id feedCtrl) {
    if (!feedCtrl || !YTVHasKaraokePreset()) return;
    SEL ccSel = @selector(categoriesCount);
    SEL addSel = @selector(addCategories);
    if ([feedCtrl respondsToSelector:ccSel] && [feedCtrl respondsToSelector:addSel]) {
        if (((NSUInteger (*)(id, SEL))objc_msgSend)(feedCtrl, ccSel) == 0) {
            ((void (*)(id, SEL))objc_msgSend)(feedCtrl, addSel);
        }
    }
}

static void (*orig_guideFeed_updateViews)(id, SEL, id) = NULL;
static void hook_guideFeed_updateViews(id self, SEL _cmd, id arg) {
    if (orig_guideFeed_updateViews) orig_guideFeed_updateViews(self, _cmd, arg);
    YTVEnsureGuideFeedCategories(self);
}

static void (*orig_guideFeed_handleEntries)(id, SEL, id) = NULL;
static void hook_guideFeed_handleEntries(id self, SEL _cmd, id entries) {
    id filteredEntries = entries;
    if (YTVHasKaraokePreset() && [entries isKindOfClass:[NSArray class]]) {
        Class subCls = objc_getClass("YTSubscription");
        if (subCls) {
            NSMutableArray *kept = [NSMutableArray arrayWithCapacity:[(NSArray *)entries count]];
            for (id entry in (NSArray *)entries) {
                if (![entry isKindOfClass:subCls]) {
                    [kept addObject:entry];
                }
            }
            filteredEntries = kept;
        }
    }
    if (orig_guideFeed_handleEntries) orig_guideFeed_handleEntries(self, _cmd, filteredEntries);
    YTVEnsureGuideFeedCategories(self);
}

static void (*orig_guideFeed_subscriptionDidChange)(id, SEL, id) = NULL;
static void hook_guideFeed_subscriptionDidChange(id self, SEL _cmd, id note) {
    if (YTVHasKaraokePreset()) {
        return;
    }
    if (orig_guideFeed_subscriptionDidChange) orig_guideFeed_subscriptionDidChange(self, _cmd, note);
}

static BOOL (*orig_guideTV_showSubscriptionsSection)(id, SEL) = NULL;
static BOOL hook_guideTV_showSubscriptionsSection(id self, SEL _cmd) {
    if (YTVHasKaraokePreset()) {
        return NO;
    }
    return orig_guideTV_showSubscriptionsSection ? orig_guideTV_showSubscriptionsSection(self, _cmd) : NO;
}

static void (*orig_guideFeed_authDidChange)(id, SEL, id) = NULL;
static void hook_guideFeed_authDidChange(id self, SEL _cmd, id auth) {
    if (orig_guideFeed_authDidChange) orig_guideFeed_authDidChange(self, _cmd, auth);
    YTVEnsureGuideFeedCategories(self);
}

static void YTVWarmupSolverOnMainAsync(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        Class solverCls = NSClassFromString(@"TRPOTokenSolver");
        SEL sharedSel = sel_registerName("sharedInstance");
        if (!solverCls || ![solverCls respondsToSelector:sharedSel]) return;
        id solver = ((id (*)(id, SEL))objc_msgSend)(solverCls, sharedSel);
        if (!solver) return;
        SEL wvSel = sel_registerName("isWebViewReady");
        SEL initWvSel = sel_registerName("initWebViewWithCallback:");
        SEL nsigSel = sel_registerName("nsigJS");
        SEL setupNsigSel = sel_registerName("setupNSig");
        UIWindow *kw = [UIApplication sharedApplication].keyWindow;
        if (kw && [solver respondsToSelector:initWvSel] &&
            !([solver respondsToSelector:wvSel] && ((BOOL (*)(id, SEL))objc_msgSend)(solver, wvSel))) {
            void (^noopCb)(void) = ^{};
            ((void (*)(id, SEL, id))objc_msgSend)(solver, initWvSel, noopCb);
        }
        if ([solver respondsToSelector:setupNsigSel] &&
            !([solver respondsToSelector:nsigSel] && ((id (*)(id, SEL))objc_msgSend)(solver, nsigSel) != nil)) {
            ((void (*)(id, SEL))objc_msgSend)(solver, setupNsigSel);
        }
    });
}

static void YTVHookClassMethodSafe(Class cls, SEL sel, IMP hookImp, IMP *outOrig) {
    if (!cls || !sel || !hookImp || !outOrig) return;
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return;
    IMP cur = method_getImplementation(m);
    if (cur == hookImp) return;
    *outOrig = method_setImplementation(m, hookImp);
}

static void YTVInstallSignedInAndKaraokeHooks(void) {
    YTVEnsureStreamSetAuthenticationSafe();
    YTVHookClassMethodSafe(objc_getClass("YTNavigation_iPad"), @selector(showHome),
                           (IMP)hook_naviPad_showHome, (IMP *)&orig_naviPad_showHome);
    YTVHookClassMethodSafe(objc_getClass("YTNavigation_iPhone"), @selector(showHome),
                           (IMP)hook_naviPhone_showHome, (IMP *)&orig_naviPhone_showHome);
    YTVHookClassMethodSafe(objc_getClass("YTGuideController"), @selector(selectWhatToWatch),
                           (IMP)hook_guide_selectWhatToWatch, (IMP *)&orig_guide_selectWhatToWatch);
    Class gf = objc_getClass("YTGuideFeedController");
    YTVHookClassMethodSafe(gf, @selector(didSelectWhatToWatch),
                           (IMP)hook_guideFeed_didSelectWTW, (IMP *)&orig_guideFeed_didSelectWTW);
    YTVHookClassMethodSafe(gf, @selector(addCategories),
                           (IMP)hook_guideFeed_addCategories, (IMP *)&orig_guideFeed_addCategories);
    YTVHookClassMethodSafe(gf, @selector(updateViews:),
                           (IMP)hook_guideFeed_updateViews, (IMP *)&orig_guideFeed_updateViews);
    YTVHookClassMethodSafe(gf, @selector(handleEntries:),
                           (IMP)hook_guideFeed_handleEntries, (IMP *)&orig_guideFeed_handleEntries);
    YTVHookClassMethodSafe(gf, @selector(authenticationDidChangeWithAuth:),
                           (IMP)hook_guideFeed_authDidChange, (IMP *)&orig_guideFeed_authDidChange);
    YTVHookClassMethodSafe(gf, @selector(subscriptionDidChangeNotification:),
                           (IMP)hook_guideFeed_subscriptionDidChange, (IMP *)&orig_guideFeed_subscriptionDidChange);
    Class gtv = objc_getClass("YTGuideTableView");
    YTVHookClassMethodSafe(gtv, @selector(showSubscriptionsSection),
                           (IMP)hook_guideTV_showSubscriptionsSection, (IMP *)&orig_guideTV_showSubscriptionsSection);
}

__attribute__((constructor))
static void YTVSignedInFixesInit(void) {
    @autoreleasepool {
        YTVInstallSignedInAndKaraokeHooks();
        Class uiApp = objc_getClass("UIApplication");
        if (uiApp) {
            [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidFinishLaunchingNotification
                                                              object:nil
                                                               queue:[NSOperationQueue mainQueue]
                                                          usingBlock:^(NSNotification *n) {
                (void)n;
                YTVInstallSignedInAndKaraokeHooks();
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{
                    YTVInstallSignedInAndKaraokeHooks();
                    YTVWarmupSolverOnMainAsync();
                });
            }];
            [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidBecomeActiveNotification
                                                              object:nil
                                                               queue:[NSOperationQueue mainQueue]
                                                          usingBlock:^(NSNotification *n) {
                (void)n;
                YTVInstallSignedInAndKaraokeHooks();
                YTVWarmupSolverOnMainAsync();
            }];
        }
    }
}

static void (*orig_pvc_playbackDidFailWithError)(id, SEL, id) = NULL;
static void hook_pvc_playbackDidFailWithError(id self, SEL _cmd, id err) {
    NSError *nsErr = [err isKindOfClass:[NSError class]] ? (NSError *)err : nil;
    NSError *itemErr = nil;
    NSString *lastLog = @"";
    id pl = nil;
    Ivar plIv = class_getInstanceVariable(object_getClass(self), "_player");
    if (plIv) pl = object_getIvar(self, plIv);
    if (!pl && [self respondsToSelector:@selector(player)]) pl = ((id (*)(id, SEL))objc_msgSend)(self, @selector(player));
    id item = nil;
    if (pl) {
        SEL curSel = sel_registerName("currentItem");
        if ([pl respondsToSelector:curSel]) item = ((id (*)(id, SEL))objc_msgSend)(pl, curSel);
        if (!item) {
            Ivar itemIv = class_getInstanceVariable(object_getClass(pl), "_playerItem");
            if (itemIv) item = object_getIvar(pl, itemIv);
        }
    }
    if ([item isKindOfClass:[AVPlayerItem class]]) {
        AVPlayerItem *avi = (AVPlayerItem *)item;
        itemErr = avi.error;
        NSArray *ev = avi.errorLog.events;
        if ([ev count] > 0) {
            AVPlayerItemErrorLogEvent *last = [ev lastObject];
            lastLog = [NSString stringWithFormat:@"status=%ld dom=%@ uri=%@ cmt=%@",
                       (long)last.errorStatusCode, last.errorDomain, last.URI, last.errorComment];
        }
    }
    YTVLog(@"PVC playbackDidFailWithError: err=%@ (dom=%@ code=%ld) itemErr=%@ [%@]",
           nsErr.localizedDescription ?: err, nsErr.domain, (long)nsErr.code,
           itemErr.localizedDescription ?: itemErr, lastLog);
    if (orig_pvc_playbackDidFailWithError) orig_pvc_playbackDidFailWithError(self, _cmd, err);
    id watchVC = YTVFindWatchVCFromPlayerVC(self);
    if (watchVC) {
        YTVMaybeAutoSkipOnPlayerError(watchVC);
    }
}

static void YTVMaybeAutoSkipOnPlayerError(id watchVC) {
    if (!watchVC) return;
    if (YTVGetIvarBool(watchVC, "_connectedToMDX")) return;
    NSString *curVid = YTVWatchCurrentVideoID(watchVC);
    YTVEnsureAutoNextState();
    BOOL shouldSkip = NO;
    CFAbsoluteTime nowTs = CFAbsoluteTimeGetCurrent();
    @synchronized (gYTVAutoNextLock) {
        if (curVid && gYTVAutoNextLastErrVid && [curVid isEqualToString:gYTVAutoNextLastErrVid] && (nowTs - gYTVAutoNextLastErrTime) < 2.0) {
            return;
        }
        if (gYTVAutoNextTransitionTime > 0 && (nowTs - gYTVAutoNextTransitionTime) < 12.0 && gYTVAutoNextFailCount < 3) {
            gYTVAutoNextFailCount++;
            gYTVAutoNextLastErrVid = [curVid copy];
            gYTVAutoNextLastErrTime = nowTs;
            shouldSkip = YES;
        }
    }
    if (!shouldSkip) return;

    if (curVid) YTVRecordPlayedVideoID(curVid);
    YTVBeginAutoNextBgTask(@"skip-error");
    id src = nil;
    id ws = YTVGetIvarId(watchVC, "_watchState");
    if (ws) src = YTVObjCallId(ws, "source");

    __weak id weakSelf = watchVC;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        id strongSelf = weakSelf;
        if (!strongSelf || !YTVGetIvarId(strongSelf, "_watchState")) {
            YTVEndAutoNextBgTask();
            return;
        }
        NSString *nowVid = YTVWatchCurrentVideoID(strongSelf);
        if (curVid && nowVid && ![nowVid isEqualToString:curVid]) {
            YTVEndAutoNextBgTask();
            return;
        }
        id curVL = YTVGetIvarId(strongSelf, "_videoListViewController");
        if (curVL && YTVVideoListEntryCount(curVL) > 1 && [curVL respondsToSelector:@selector(hasNextVideo)] && YTVObjCallBool(curVL, "hasNextVideo")) {
            YTVLog(@"AutoNext skipping failed playlist item vid=%@", curVid ?: @"?");
            ((void (*)(id, SEL, BOOL))objc_msgSend)(curVL, @selector(playNextWithAutoplay:), YES);
        } else if ([curVid length] > 0) {
            YTVLog(@"AutoNext skipping failed video vid=%@", curVid);
            YTVScheduleAutoNextForWatchVC(strongSelf, curVid, src, @"skip-error");
        } else {
            YTVEndAutoNextBgTask();
        }
    });
}

static void YTVRunOnMainNow(dispatch_block_t block) {
    if (!block) return;
    if ([NSThread isMainThread]) block();
    else dispatch_async(dispatch_get_main_queue(), block);
}

static void YTVAutoNextInit(void) {
    YTVEnsureAutoNextState();
    [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationWillResignActiveNotification
                                                      object:nil
                                                       queue:nil
                                                  usingBlock:^(NSNotification *n) {
        (void)n;
        YTVRunOnMainNow(^{
            gYTVAppResigning = YES;
            gYTVResignWindowUntil = CFAbsoluteTimeGetCurrent() + 1.5;
            id pvc = YTVFindActivePlayerVC();
            id mlp = pvc ? YTVGetIvarId(pvc, "_player") : nil;
            if (pvc) YTVForceBackgroundPlaybackAllowed(pvc);
            if (mlp) {
                YTVForceBackgroundPlaybackAllowed(mlp);
                YTVDetachPlayerLayerIfBackground(mlp);
            }
            YTVEnsurePlaybackAudioSession();
            if (pvc) YTVUpdateNowPlayingInfo(pvc, YES, -1);
        });
    }];
    [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidEnterBackgroundNotification
                                                      object:nil
                                                       queue:nil
                                                  usingBlock:^(NSNotification *n) {
        (void)n;
        YTVRunOnMainNow(^{
            gYTVInBackground = YES;
            gYTVResignWindowUntil = CFAbsoluteTimeGetCurrent() + 1.5;
            id pvc = YTVFindActivePlayerVC();
            id mlp = pvc ? YTVGetIvarId(pvc, "_player") : nil;
            if (pvc) YTVForceBackgroundPlaybackAllowed(pvc);
            if (mlp) {
                YTVForceBackgroundPlaybackAllowed(mlp);
                YTVDetachPlayerLayerIfBackground(mlp);
            }
            YTVEnsurePlaybackAudioSession();
            if (pvc) YTVUpdateNowPlayingInfo(pvc, YES, -1);
        });
    }];
    [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationWillEnterForegroundNotification
                                                      object:nil
                                                       queue:nil
                                                  usingBlock:^(NSNotification *n) {
        (void)n;
        YTVRunOnMainNow(^{
            gYTVInBackground = NO;
            gYTVAppResigning = NO;
            id pvc = YTVFindActivePlayerVC();
            id mlp = pvc ? YTVGetIvarId(pvc, "_player") : nil;
            if (mlp) YTVReattachPlayerLayerIfForeground(mlp);
        });
    }];
    [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidBecomeActiveNotification
                                                      object:nil
                                                       queue:nil
                                                  usingBlock:^(NSNotification *n) {
        (void)n;
        YTVRunOnMainNow(^{
            gYTVInBackground = NO;
            gYTVAppResigning = NO;
            id pvc = YTVFindActivePlayerVC();
            id mlp = pvc ? YTVGetIvarId(pvc, "_player") : nil;
            if (mlp) YTVReattachPlayerLayerIfForeground(mlp);
        });
    }];

    YTVSetupRemoteCommands();

    Class appDelCls = objc_getClass("YTAppDelegate");
    if (appDelCls) {
        if (class_getInstanceMethod(appDelCls, @selector(remoteControlReceivedWithEvent:))) {
            MSHookMessageEx(appDelCls, @selector(remoteControlReceivedWithEvent:), (IMP)hook_app_remoteControl, (IMP *)&orig_app_remoteControl);
        } else {
            class_addMethod(appDelCls, @selector(remoteControlReceivedWithEvent:), (IMP)hook_app_remoteControl, "v@:@");
        }
    }

    Class baseWatch = objc_getClass("YTBaseWatchViewController");
    if (baseWatch) {
        if (class_getInstanceMethod(baseWatch, @selector(playerControllerDidFinishPlaying:))) {
            MSHookMessageEx(baseWatch, @selector(playerControllerDidFinishPlaying:), (IMP)hook_baseWatch_didFinishPlaying, (IMP *)&orig_baseWatch_didFinishPlaying);
        }
        if (class_getInstanceMethod(baseWatch, @selector(setWatchState:autoplay:))) {
            MSHookMessageEx(baseWatch, @selector(setWatchState:autoplay:), (IMP)hook_baseWatch_setWatchState, (IMP *)&orig_baseWatch_setWatchState);
        }
        if (class_getInstanceMethod(baseWatch, @selector(destroyPlayerController))) {
            MSHookMessageEx(baseWatch, @selector(destroyPlayerController), (IMP)hook_baseWatch_destroyPlayer, (IMP *)&orig_baseWatch_destroyPlayer);
        }
    }
    Class ipadWatch = objc_getClass("YTWatchViewController_iPad");
    if (ipadWatch) {
        if (class_getInstanceMethod(ipadWatch, @selector(shouldExitFullscreenOnFinish))) {
            MSHookMessageEx(ipadWatch, @selector(shouldExitFullscreenOnFinish), (IMP)hook_watchIPad_shouldExitFS, (IMP *)&orig_watchIPad_shouldExitFS);
        }
        if (class_getInstanceMethod(ipadWatch, @selector(didPressNext))) {
            MSHookMessageEx(ipadWatch, @selector(didPressNext), (IMP)hook_watchIPad_didPressNext, (IMP *)&orig_watchIPad_didPressNext);
        }
        if (class_getInstanceMethod(ipadWatch, @selector(didPressPrevious))) {
            MSHookMessageEx(ipadWatch, @selector(didPressPrevious), (IMP)hook_watchIPad_didPressPrevious, (IMP *)&orig_watchIPad_didPressPrevious);
        }
    }
    Class iphoneWatch = objc_getClass("YTWatchViewController_iPhone");
    if (iphoneWatch) {
        if (class_getInstanceMethod(iphoneWatch, @selector(shouldExitFullscreenOnFinish))) {
            MSHookMessageEx(iphoneWatch, @selector(shouldExitFullscreenOnFinish), (IMP)hook_watchIPhone_shouldExitFS, (IMP *)&orig_watchIPhone_shouldExitFS);
        }
        if (class_getInstanceMethod(iphoneWatch, @selector(didPressNext))) {
            MSHookMessageEx(iphoneWatch, @selector(didPressNext), (IMP)hook_watchIPhone_didPressNext, (IMP *)&orig_watchIPhone_didPressNext);
        }
        if (class_getInstanceMethod(iphoneWatch, @selector(didPressPrevious))) {
            MSHookMessageEx(iphoneWatch, @selector(didPressPrevious), (IMP)hook_watchIPhone_didPressPrevious, (IMP *)&orig_watchIPhone_didPressPrevious);
        }
    }
    Class pvcCls = objc_getClass("YTPlayerViewController");
    if (pvcCls) {
        if (class_getInstanceMethod(pvcCls, @selector(playerStateDidChangeToPlaying))) {
            MSHookMessageEx(pvcCls, @selector(playerStateDidChangeToPlaying), (IMP)hook_pvc_statePlaying, (IMP *)&orig_pvc_statePlaying);
        }
        if (class_getInstanceMethod(pvcCls, @selector(playerStateDidChangeToPaused))) {
            MSHookMessageEx(pvcCls, @selector(playerStateDidChangeToPaused), (IMP)hook_pvc_statePaused, (IMP *)&orig_pvc_statePaused);
        }
        if (class_getInstanceMethod(pvcCls, @selector(playerStateDidChangeToFinished))) {
            MSHookMessageEx(pvcCls, @selector(playerStateDidChangeToFinished), (IMP)hook_pvc_stateFinished, (IMP *)&orig_pvc_stateFinished);
        }
        if (class_getInstanceMethod(pvcCls, @selector(playerStateDidChangeToReadyToPlay))) {
            MSHookMessageEx(pvcCls, @selector(playerStateDidChangeToReadyToPlay), (IMP)hook_pvc_readyToPlay, (IMP *)&orig_pvc_readyToPlay);
        }
        if (class_getInstanceMethod(pvcCls, @selector(currentMediaTimeDidChangeToTime:))) {
            MSHookMessageEx(pvcCls, @selector(currentMediaTimeDidChangeToTime:), (IMP)hook_pvc_timeChanged, (IMP *)&orig_pvc_timeChanged);
        }
        if (class_getInstanceMethod(pvcCls, @selector(didStartScrubbing))) {
            MSHookMessageEx(pvcCls, @selector(didStartScrubbing), (IMP)hook_pvc_didStartScrubbing, (IMP *)&orig_pvc_didStartScrubbing);
        }
        if (class_getInstanceMethod(pvcCls, @selector(didSeekToTime:))) {
            MSHookMessageEx(pvcCls, @selector(didSeekToTime:), (IMP)hook_pvc_didSeekToTime, (IMP *)&orig_pvc_didSeekToTime);
        }
        if (class_getInstanceMethod(pvcCls, @selector(didEndScrubbing))) {
            MSHookMessageEx(pvcCls, @selector(didEndScrubbing), (IMP)hook_pvc_didEndScrubbing, (IMP *)&orig_pvc_didEndScrubbing);
        }
        if (class_getInstanceMethod(pvcCls, @selector(viewWillDisappear:))) {
            MSHookMessageEx(pvcCls, @selector(viewWillDisappear:), (IMP)hook_pvc_viewWillDisappear, (IMP *)&orig_pvc_viewWillDisappear);
        }
        if (class_getInstanceMethod(pvcCls, @selector(didPressPlay))) {
            MSHookMessageEx(pvcCls, @selector(didPressPlay), (IMP)hook_pvc_didPressPlay, (IMP *)&orig_pvc_didPressPlay);
        }
        if (class_getInstanceMethod(pvcCls, @selector(didPressPause))) {
            MSHookMessageEx(pvcCls, @selector(didPressPause), (IMP)hook_pvc_didPressPause, (IMP *)&orig_pvc_didPressPause);
        }
        if (class_getInstanceMethod(pvcCls, @selector(loadPlayerWithStreamManifest:deviceCapabilities:airPlayAllowed:))) {
            MSHookMessageEx(pvcCls, @selector(loadPlayerWithStreamManifest:deviceCapabilities:airPlayAllowed:), (IMP)hook_pvc_loadWithStreamManifest, (IMP *)&orig_pvc_loadWithStreamManifest);
        }
        if (class_getInstanceMethod(pvcCls, @selector(appWillResignActive))) {
            MSHookMessageEx(pvcCls, @selector(appWillResignActive), (IMP)hook_pvc_appWillResignActive, (IMP *)&orig_pvc_appWillResignActive);
        }
        if (class_getInstanceMethod(pvcCls, @selector(appDidEnterBackground))) {
            MSHookMessageEx(pvcCls, @selector(appDidEnterBackground), (IMP)hook_pvc_appDidEnterBackground, (IMP *)&orig_pvc_appDidEnterBackground);
        }
        if (class_getInstanceMethod(pvcCls, @selector(backgroundPlaybackAllowed))) {
            MSHookMessageEx(pvcCls, @selector(backgroundPlaybackAllowed), (IMP)hook_pvc_bkgAllowed, (IMP *)&orig_pvc_bkgAllowed);
        }
        if (class_getInstanceMethod(pvcCls, @selector(playbackDidFailWithError:))) {
            MSHookMessageEx(pvcCls, @selector(playbackDidFailWithError:), (IMP)hook_pvc_playbackDidFailWithError, (IMP *)&orig_pvc_playbackDidFailWithError);
        }
    }
    Class mlCls = objc_getClass("MLPlayer");
    if (mlCls) {
        if (class_getInstanceMethod(mlCls, @selector(updateStateAndReportMediaTimes))) {
            MSHookMessageEx(mlCls, @selector(updateStateAndReportMediaTimes), (IMP)hook_mlPlayer_updateTimes, (IMP *)&orig_mlPlayer_updateTimes);
        }
        if (class_getInstanceMethod(mlCls, @selector(playerRateDidChange))) {
            MSHookMessageEx(mlCls, @selector(playerRateDidChange), (IMP)hook_mlPlayer_rateDidChange, (IMP *)&orig_mlPlayer_rateDidChange);
        }
        if (class_getInstanceMethod(mlCls, @selector(playerItemStatusDidChange))) {
            MSHookMessageEx(mlCls, @selector(playerItemStatusDidChange), (IMP)hook_mlPlayer_itemStatusDidChange, (IMP *)&orig_mlPlayer_itemStatusDidChange);
        }
        if (class_getInstanceMethod(mlCls, @selector(seekToTime:))) {
            MSHookMessageEx(mlCls, @selector(seekToTime:), (IMP)hook_mlPlayer_seekToTime, (IMP *)&orig_mlPlayer_seekToTime);
        }
        if (class_getInstanceMethod(mlCls, @selector(loadWithStreamManifest:deviceCapabilities:services:initialMediaTime:airPlayAllowed:authentication:))) {
            MSHookMessageEx(mlCls, @selector(loadWithStreamManifest:deviceCapabilities:services:initialMediaTime:airPlayAllowed:authentication:), (IMP)hook_mlPlayer_loadManifest, (IMP *)&orig_mlPlayer_loadManifest);
        }
        if (class_getInstanceMethod(mlCls, @selector(setAndObservePlayerItem:player:))) {
            MSHookMessageEx(mlCls, @selector(setAndObservePlayerItem:player:), (IMP)hook_mlPlayer_setAndObserve, (IMP *)&orig_mlPlayer_setAndObserve);
        }
        if (class_getInstanceMethod(mlCls, @selector(appDidEnterBackground))) {
            MSHookMessageEx(mlCls, @selector(appDidEnterBackground), (IMP)hook_mlPlayer_appDidEnterBackground, (IMP *)&orig_mlPlayer_appDidEnterBackground);
        }
        if (class_getInstanceMethod(mlCls, @selector(appDidBecomeActive))) {
            MSHookMessageEx(mlCls, @selector(appDidBecomeActive), (IMP)hook_mlPlayer_appDidBecomeActive, (IMP *)&orig_mlPlayer_appDidBecomeActive);
        }
        if (class_getInstanceMethod(mlCls, @selector(playbackDidReachEnd))) {
            MSHookMessageEx(mlCls, @selector(playbackDidReachEnd), (IMP)hook_mlPlayer_playbackDidReachEnd, (IMP *)&orig_mlPlayer_playbackDidReachEnd);
        }
        if (class_getInstanceMethod(mlCls, @selector(backgroundPlaybackAllowed))) {
            MSHookMessageEx(mlCls, @selector(backgroundPlaybackAllowed), (IMP)hook_mlPlayer_bkgAllowed, (IMP *)&orig_mlPlayer_bkgAllowed);
        }
    }
    YTVLog(@"Hooked single-video & playlist AutoNext on finish (+ bg layer/task, EOF boundary, error skip & LockScreen MediaRemote)");
}

static void (*orig_pvc_loadPlayer)(id, SEL, id, id, id) = NULL;
static void hook_pvc_loadPlayer(id self, SEL _cmd, id data, id video, id cpn) {
    gYTVActivePlayerVC = self;
    id watchVC = YTVFindWatchVCFromPlayerVC(self);
    if (watchVC) gYTVActiveWatchVC = watchVC;
    YTVForceBackgroundPlaybackAllowed(self);
    YTVEnsurePlaybackAudioSession();
    gYTVPlaybackRate = 1.0f;
    NSString *vid = YTVObjCallId(video, "ID");
    if ([vid isKindOfClass:[NSString class]] && [vid length] > 0) {
        BOOL pushHist = YES;
        YTVEnsureAutoNextState();
        @synchronized (gYTVAutoNextLock) {
            if (gYTVNavigatingHistory &&
                gYTVNavigatingVid &&
                [gYTVNavigatingVid isEqualToString:vid] &&
                (CFAbsoluteTimeGetCurrent() - gYTVNavigatingTs) < 8.0) {
                pushHist = NO;
            }
            gYTVNavigatingHistory = NO;
            gYTVNavigatingVid = nil;
        }
        YTVRecordPlayedVideoIDEx(vid, pushHist);
    }
    id ovc = YTVGetIvarId(self, "_videoPlayerOverlayViewController");
    UIView *ov = [ovc respondsToSelector:@selector(videoPlayerOverlayView)] ? [ovc videoPlayerOverlayView] : nil;
    YTVFullscreenControlsHolder *h = ov ? objc_getAssociatedObject(ov, kYTVFSControlsKey) : nil;
    if (h) {
        if (h.screenLocked) [h applyScreenLocked:NO];
        [h.speedBtn setTitle:YTVFormatSpeedTitle(1.0f) forState:UIControlStateNormal];
    }
    if (orig_pvc_loadPlayer) orig_pvc_loadPlayer(self, _cmd, data, video, cpn);
    if (ov) {
        [(UIView *)ov setNeedsLayout];
        YTVFullscreenControlsHolder *h2 = objc_getAssociatedObject(ov, kYTVFSControlsKey);
        if (h2) {
            [h2 layoutForOverlay:(UIView *)ov];
            [h2 syncPlayIconFromPlayer];
        }
        if ([self respondsToSelector:@selector(showPlayerControls)]) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                if ([(id)self respondsToSelector:@selector(showPlayerControls)]) {
                    ((void (*)(id, SEL))objc_msgSend)(self, @selector(showPlayerControls));
                }
            });
        }
    }
    YTVUpdateNowPlayingInfo(self, YES, -1);
}

static void YTVFullscreenControlsInit(void) {
    Class baseOverlayCls = objc_getClass("YTPlayerOverlayView");
    if (baseOverlayCls) {
        MSHookMessageEx(baseOverlayCls, @selector(setAutoHideViewAlpha:), (IMP)hook_overlay_setAutoHideAlpha, (IMP *)&orig_overlay_setAutoHideAlpha);
    }

    Class overlayCls = objc_getClass("YTVideoPlayerOverlayView");
    if (overlayCls) {
        MSHookMessageEx(overlayCls, @selector(hitTest:withEvent:), (IMP)hook_overlay_hitTest, (IMP *)&orig_overlay_hitTest);
        MSHookMessageEx(overlayCls, @selector(layoutSubviews), (IMP)hook_overlay_layoutSubviews, (IMP *)&orig_overlay_layoutSubviews);
        MSHookMessageEx(overlayCls, @selector(setPlayerViewLayout:), (IMP)hook_overlay_setLayout, (IMP *)&orig_overlay_setLayout);
        MSHookMessageEx(overlayCls, @selector(showPlayButton), (IMP)hook_overlay_showPlay, (IMP *)&orig_overlay_showPlay);
        MSHookMessageEx(overlayCls, @selector(showPauseButton), (IMP)hook_overlay_showPause, (IMP *)&orig_overlay_showPause);
        MSHookMessageEx(overlayCls, @selector(showReplayButton), (IMP)hook_overlay_showReplay, (IMP *)&orig_overlay_showReplay);
    }

    Class videoOVC = objc_getClass("YTVideoPlayerOverlayViewController");
    if (videoOVC) {
        MSHookMessageEx(videoOVC, @selector(autoHideViewDidHide), (IMP)hook_ovc_autoHideDidHide, (IMP *)&orig_ovc_autoHideDidHide);
        MSHookMessageEx(videoOVC, @selector(autoHideViewWillShow), (IMP)hook_ovc_autoHideWillShow, (IMP *)&orig_ovc_autoHideWillShow);
    }

    Class baseOVC = objc_getClass("YTPlayerOverlayViewController");
    if (baseOVC) {
        MSHookMessageEx(baseOVC, @selector(gestureRecognizer:shouldReceiveTouch:), (IMP)hook_ovc_shouldReceiveTouch, (IMP *)&orig_ovc_shouldReceiveTouch);
    }

    Class mlCls = objc_getClass("MLPlayer");
    if (mlCls) {
        MSHookMessageEx(mlCls, @selector(play), (IMP)hook_mlPlayer_play, (IMP *)&orig_mlPlayer_play);
        if (class_getInstanceMethod(mlCls, @selector(pause))) {
            MSHookMessageEx(mlCls, @selector(pause), (IMP)hook_mlPlayer_pause, (IMP *)&orig_mlPlayer_pause);
        }
    }

    Class pvcCls = objc_getClass("YTPlayerViewController");
    if (pvcCls) {
        MSHookMessageEx(pvcCls, @selector(loadPlayerWithData:video:CPN:), (IMP)hook_pvc_loadPlayer, (IMP *)&orig_pvc_loadPlayer);
    }

    YTVAutoNextInit();
    YTVLog(@"Hooked modern YouTube fullscreen player controls (-10s/Play/+10s/Speed/Lock)");
}

__attribute__((constructor))
static void YTVFeedFixInit(void) {
    @autoreleasepool {
        YTVFullscreenControlsInit();
        Class guideTV = objc_getClass("YTGuideTableView");
        if (guideTV) {
            MSHookMessageEx(guideTV, @selector(isLiveIndexPath:), (IMP)hook_isLiveIndexPath, NULL);
            MSHookMessageEx(guideTV, @selector(tableView:numberOfRowsInSection:), (IMP)hook_guideNumRows, (IMP *)&orig_guideNumRows);
            MSHookMessageEx(guideTV, @selector(tableView:cellForRowAtIndexPath:), (IMP)hook_guideCellForRow, (IMP *)&orig_guideCellForRow);
            MSHookMessageEx(guideTV, @selector(tableView:heightForRowAtIndexPath:), (IMP)hook_guideHeightForRow, (IMP *)&orig_guideHeightForRow);
            MSHookMessageEx(guideTV, @selector(tableView:didSelectRowAtIndexPath:), (IMP)hook_guideDidSelectRow, (IMP *)&orig_guideDidSelectRow);
            MSHookMessageEx(guideTV, @selector(feedEntryIndexWithIndexPath:), (IMP)hook_feedEntryIndexWithIP, (IMP *)&orig_feedEntryIndexWithIP);
            MSHookMessageEx(guideTV, @selector(indexPathForFeedEntryIndex:), (IMP)hook_ipForFeedEntryIndex, (IMP *)&orig_ipForFeedEntryIndex);
            YTVLog(@"Hooked YTGuideTableView to remove Live tab cleanly");
        }

        SEL errSel = @selector(showPlayerErrorWithMessage:);
        Class baseWatch = objc_getClass("YTBaseWatchViewController");
        IMP baseImp = baseWatch ? class_getMethodImplementation(baseWatch, errSel) : NULL;
        if (baseWatch && class_getInstanceMethod(baseWatch, errSel)) {
            MSHookMessageEx(baseWatch, errSel, (IMP)hook_watch_base_showErr, (IMP *)&orig_watch_base_showErr);
        }
        Class ipadWatch = objc_getClass("YTWatchViewController_iPad");
        if (ipadWatch && class_getInstanceMethod(ipadWatch, errSel) && class_getMethodImplementation(ipadWatch, errSel) != baseImp) {
            MSHookMessageEx(ipadWatch, errSel, (IMP)hook_watch_ipad_showErr, (IMP *)&orig_watch_ipad_showErr);
        }
        Class iphoneWatch = objc_getClass("YTWatchViewController_iPhone");
        if (iphoneWatch && class_getInstanceMethod(iphoneWatch, errSel) && class_getMethodImplementation(iphoneWatch, errSel) != baseImp) {
            MSHookMessageEx(iphoneWatch, errSel, (IMP)hook_watch_iphone_showErr, (IMP *)&orig_watch_iphone_showErr);
        }

        YTVTryHookTubeReplacerFeeds();
        if (!gYTVFeedHooked) {
            [[NSNotificationCenter defaultCenter] addObserverForName:NSBundleDidLoadNotification
                                                              object:nil
                                                               queue:nil
                                                          usingBlock:^(NSNotification *note) {
                YTVTryHookTubeReplacerFeeds();
            }];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                YTVTryHookTubeReplacerFeeds();
            });
        }
    }
}
