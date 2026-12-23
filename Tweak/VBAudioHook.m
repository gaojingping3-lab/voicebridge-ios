#import <UIKit/UIKit.h>
#import <AudioToolbox/AudioToolbox.h>
#import <AVFoundation/AVFoundation.h>
#import <substrate.h>
#import <os/lock.h>
#import <stdatomic.h>
#import <notify.h>
#import <math.h>
#import <string.h>

#import "VBPrefs.h"
#import "VBRingBuffer.h"
#import "VBRealtimeClient.h"

#define kRingCapacity (24000 * 12) // 12 seconds buffer at 24kHz
#define kScratchMax   4096

static VBConfig *gConfig = nil;
static os_unfair_lock gStateLock = OS_UNFAIR_LOCK_INIT;
static VBRealtimeClient *gUplinkClient = nil;
static VBRealtimeClient *gDownlinkClient = nil;

// Lock-free atomic mirrors for the real-time AudioUnit thread (zero ObjC/lock overhead)
static atomic_bool gEnabledAtom = false;
static atomic_bool gDuckAtom = true;
static atomic_bool gMuteOrigAtom = true;
static atomic_int  gModeAtom = 0;
static atomic_int  gOrigDownGainMilli = 150; // 0.15f
static atomic_bool gUpConnectedAtom = false;
static atomic_bool gDownConnectedAtom = false;

// Ring buffers storing AI-returned 24kHz mono Int16 PCM
static int16_t gUpStorage[kRingCapacity];
static VBRingBuffer gUpRing;
static int16_t gDownStorage[kRingCapacity];
static VBRingBuffer gDownRing;

// Format tracking for the active VoiceProcessingIO / RemoteIO unit
static double gInRate = 16000.0;
static UInt32 gInChannels = 1;
static BOOL gInIsFloat = NO;
static BOOL gInIsNonInterleaved = NO;

static double gOutRate = 16000.0;
static UInt32 gOutChannels = 1;
static BOOL gOutIsFloat = NO;
static BOOL gOutIsNonInterleaved = NO;

static AudioUnit gActiveUnit = NULL;
static AURenderCallback gOrigRenderProc = NULL;
static void *gOrigRenderRefCon = NULL;

// Floating pill & live subtitle UI
static UIWindow *gOverlayWin = nil;
static UIButton *gToggleBtn = nil;
static UIButton *gModeBtn = nil;
static UILabel *gSubtitleLabel = nil;
static NSString *gLastStatus = @"就绪";
static BOOL gLoggedAudioUnit = NO;

static OSStatus (*gOrigAudioUnitSetProperty)(AudioUnit, AudioUnitPropertyID, AudioUnitScope, AudioUnitElement, const void *, UInt32) = NULL;
static OSStatus (*gOrigAudioUnitRender)(AudioUnit, AudioUnitRenderActionFlags *, const AudioTimeStamp *, UInt32, UInt32, AudioBufferList *) = NULL;
static OSStatus (*gOrigAudioOutputUnitStart)(AudioUnit) = NULL;
static OSStatus (*gOrigAudioOutputUnitStop)(AudioUnit) = NULL;

static void VBSyncAtomicConfig(VBConfig *cfg) {
    if (!cfg) return;
    atomic_store(&gEnabledAtom, cfg.enabled ? true : false);
    atomic_store(&gDuckAtom, cfg.duckMicDuringPlayback ? true : false);
    atomic_store(&gMuteOrigAtom, cfg.muteOriginalUplink ? true : false);
    atomic_store(&gModeAtom, (int)cfg.mode);
    int milli = (int)(cfg.originalDownlinkMix * 1000.0f);
    if (milli < 0) milli = 0;
    if (milli > 1000) milli = 1000;
    atomic_store(&gOrigDownGainMilli, milli);
}

static void VBUpdateOverlayUI(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!gOverlayWin || !gConfig) return;
        gOverlayWin.hidden = !gConfig.showFloatingPill;
        BOOL on = gConfig.enabled;
        NSString *statusText = gLastStatus ?: @"就绪";
        if (gConfig.apiKey.length == 0) {
            statusText = @"未填 API Key";
        } else if ([statusText isEqualToString:@"未填 API Key"]) {
            statusText = @"就绪";
        }
        NSString *t = on ? [NSString stringWithFormat:@"同传开 · %@", statusText] : @"同传关";
        [gToggleBtn setTitle:t forState:UIControlStateNormal];
        gToggleBtn.backgroundColor = on
            ? [UIColor colorWithRed:0.16 green:0.72 blue:0.48 alpha:0.90]
            : [UIColor colorWithWhite:0.12 alpha:0.80];

        NSArray *modeTitles = @[ @"中→英", @"中→日", @"AI变声", @"中⇄英" ];
        NSInteger m = MAX(0, MIN(3, gConfig.mode));
        [gModeBtn setTitle:modeTitles[m] forState:UIControlStateNormal];
        gModeBtn.hidden = !on;
        gSubtitleLabel.hidden = !on;
    });
}

static void VBShowSubtitle(NSString *role, NSString *text) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!gSubtitleLabel) return;
        gSubtitleLabel.text = [NSString stringWithFormat:@" %@: %@", role, text];
        gSubtitleLabel.hidden = NO;
    });
}

static void VBEnsureClientsConnected(void) {
    os_unfair_lock_lock(&gStateLock);
    VBConfig *cfg = gConfig;
    os_unfair_lock_unlock(&gStateLock);
    VBSyncAtomicConfig(cfg);

    if (!cfg || !cfg.enabled) {
        atomic_store(&gUpConnectedAtom, false);
        atomic_store(&gDownConnectedAtom, false);
        [gUplinkClient disconnect];
        [gDownlinkClient disconnect];
        VBRingBufferClear(&gUpRing);
        VBRingBufferClear(&gDownRing);
        gLastStatus = @"已关闭";
        VBUpdateOverlayUI();
        return;
    }

    if (cfg.apiKey.length == 0) {
        gLastStatus = @"未填 API Key";
        VBUpdateOverlayUI();
        return;
    }

    if (!gUplinkClient) {
        gUplinkClient = [[VBRealtimeClient alloc] initWithLabel:@"我"];
        gUplinkClient.onAudioPCM24k = ^(const int16_t *samples, size_t count) {
            VBRingBufferWrite(&gUpRing, samples, count);
        };
        gUplinkClient.onTranscript = ^(NSString *role, NSString *text) {
            VBShowSubtitle(role, text);
        };
        gUplinkClient.onStatusChange = ^(NSString *status) {
            atomic_store(&gUpConnectedAtom, [status isEqualToString:@"已连接"] ? true : false);
            gLastStatus = status;
            VBUpdateOverlayUI();
        };
    }
    [gUplinkClient connectWithConfig:cfg instructions:[cfg uplinkInstructions]];

    if (cfg.mode == VBModeBilingualZhEn) {
        if (!gDownlinkClient) {
            gDownlinkClient = [[VBRealtimeClient alloc] initWithLabel:@"对方"];
            gDownlinkClient.onAudioPCM24k = ^(const int16_t *samples, size_t count) {
                VBRingBufferWrite(&gDownRing, samples, count);
            };
            gDownlinkClient.onTranscript = ^(NSString *role, NSString *text) {
                VBShowSubtitle(role, text);
            };
            gDownlinkClient.onStatusChange = ^(NSString *status) {
                atomic_store(&gDownConnectedAtom, [status isEqualToString:@"已连接"] ? true : false);
            };
        }
        [gDownlinkClient connectWithConfig:cfg instructions:[cfg downlinkInstructions]];
    } else if (gDownlinkClient) {
        atomic_store(&gDownConnectedAtom, false);
        [gDownlinkClient disconnect];
        VBRingBufferClear(&gDownRing);
    }
}

static void VBReloadConfig(void) {
    VBConfig *fresh = [VBConfig loadFromDisk];
    os_unfair_lock_lock(&gStateLock);
    gConfig = fresh;
    os_unfair_lock_unlock(&gStateLock);
    VBSyncAtomicConfig(fresh);
    if (fresh.apiKey.length == 0) {
        gLastStatus = @"未填 API Key";
    } else if ([gLastStatus isEqualToString:@"未填 API Key"]) {
        gLastStatus = @"就绪";
    }
    if (gActiveUnit) {
        VBEnsureClientsConnected();
    } else {
        VBUpdateOverlayUI();
    }
}

static void VBReadMono16kFromABL(AudioBufferList *ioData, UInt32 inNumberFrames, double srcRate, BOOL isFloat, BOOL nonInterleaved, UInt32 channels, int16_t *out16k, size_t *outCount) {
    if (!ioData || ioData->mNumberBuffers == 0 || inNumberFrames == 0 || srcRate < 4000.0) {
        *outCount = 0;
        return;
    }
    float mono[kScratchMax];
    UInt32 frames = MIN(inNumberFrames, (UInt32)kScratchMax);
    UInt32 ch = MAX(1, channels);
    void *p0 = ioData->mBuffers[0].mData;
    if (!p0) { *outCount = 0; return; }

    if (nonInterleaved || ch == 1) {
        if (isFloat) {
            const float *f = (const float *)p0;
            for (UInt32 i = 0; i < frames; i++) mono[i] = f[i];
        } else {
            const int16_t *s = (const int16_t *)p0;
            for (UInt32 i = 0; i < frames; i++) mono[i] = (float)s[i] / 32768.0f;
        }
    } else {
        if (isFloat) {
            const float *f = (const float *)p0;
            for (UInt32 i = 0; i < frames; i++) mono[i] = f[i * ch];
        } else {
            const int16_t *s = (const int16_t *)p0;
            for (UInt32 i = 0; i < frames; i++) mono[i] = (float)s[i * ch] / 32768.0f;
        }
    }

    size_t dstN = (size_t)((double)frames * 16000.0 / srcRate);
    if (dstN > kScratchMax) dstN = kScratchMax;
    for (size_t i = 0; i < dstN; i++) {
        double pos = (double)i * srcRate / 16000.0;
        UInt32 idx = (UInt32)pos;
        float frac = (float)(pos - (double)idx);
        float a = (idx < frames) ? mono[idx] : 0.0f;
        float b = (idx + 1 < frames) ? mono[idx + 1] : a;
        float v = (a + (b - a) * frac) * 32767.0f;
        if (v > 32767.0f) v = 32767.0f;
        if (v < -32768.0f) v = -32768.0f;
        out16k[i] = (int16_t)v;
    }
    *outCount = dstN;
}

static void VBMixOrReplace24kToABL(VBRingBuffer *rb, AudioBufferList *ioData, UInt32 inNumberFrames, double dstRate, BOOL isFloat, BOOL nonInterleaved, UInt32 channels, BOOL replaceOriginal, float origGain) {
    if (!ioData || ioData->mNumberBuffers == 0 || inNumberFrames == 0 || dstRate < 4000.0) return;
    UInt32 frames = MIN(inNumberFrames, (UInt32)kScratchMax);
    size_t need24k = (size_t)ceil((double)frames * 24000.0 / dstRate);
    if (need24k > kScratchMax) need24k = kScratchMax;
    int16_t src24[kScratchMax];
    size_t got = VBRingBufferRead(rb, src24, need24k);

    UInt32 ch = MAX(1, channels);
    for (UInt32 i = 0; i < frames; i++) {
        float ai = 0.0f;
        if (got > 0) {
            double pos = (double)i * 24000.0 / dstRate;
            size_t idx = (size_t)pos;
            float frac = (float)(pos - (double)idx);
            float a = (idx < got) ? ((float)src24[idx] / 32768.0f) : 0.0f;
            float b = (idx + 1 < got) ? ((float)src24[idx + 1] / 32768.0f) : a;
            ai = a + (b - a) * frac;
        }
        if (nonInterleaved) {
            for (UInt32 c = 0; c < ioData->mNumberBuffers; c++) {
                void *p = ioData->mBuffers[c].mData;
                if (!p) continue;
                if (isFloat) {
                    float *f = (float *)p;
                    f[i] = replaceOriginal ? ai : (f[i] * origGain + ai);
                } else {
                    int16_t *s = (int16_t *)p;
                    float out = replaceOriginal ? ai : (((float)s[i] / 32768.0f) * origGain + ai);
                    s[i] = (int16_t)fmaxf(-32768.0f, fminf(32767.0f, out * 32767.0f));
                }
            }
        } else {
            void *p = ioData->mBuffers[0].mData;
            if (!p) continue;
            if (isFloat) {
                float *f = (float *)p;
                for (UInt32 c = 0; c < ch; c++) {
                    f[i * ch + c] = replaceOriginal ? ai : (f[i * ch + c] * origGain + ai);
                }
            } else {
                int16_t *s = (int16_t *)p;
                for (UInt32 c = 0; c < ch; c++) {
                    float out = replaceOriginal ? ai : (((float)s[i * ch + c] / 32768.0f) * origGain + ai);
                    s[i * ch + c] = (int16_t)fmaxf(-32768.0f, fminf(32767.0f, out * 32767.0f));
                }
            }
        }
    }
}

// Directly intercept AudioUnitRender on bus 1 (real mic pull) so Douyin Lite genuinely receives AI PCM
static OSStatus VBHookAudioUnitRender(AudioUnit inUnit, AudioUnitRenderActionFlags *ioActionFlags, const AudioTimeStamp *inTimeStamp, UInt32 inOutputBusNumber, UInt32 inNumberFrames, AudioBufferList *ioData) {
    OSStatus err = gOrigAudioUnitRender(inUnit, ioActionFlags, inTimeStamp, inOutputBusNumber, inNumberFrames, ioData);
    if (err != noErr || inUnit != gActiveUnit || inOutputBusNumber != 1 || !ioData || ioData->mNumberBuffers == 0) {
        return err;
    }
    if (!atomic_load(&gEnabledAtom)) {
        return err;
    }

    // 1. Send real microphone audio to AI uplink (skip while speaker plays downlink AI audio to prevent echo loop)
    BOOL duck = (atomic_load(&gDuckAtom) && VBRingBufferAvailable(&gDownRing) > 240);
    if (!duck && atomic_load(&gUpConnectedAtom) && gUplinkClient) {
        int16_t pcm16k[kScratchMax];
        size_t count = 0;
        VBReadMono16kFromABL(ioData, inNumberFrames, gInRate, gInIsFloat, gInIsNonInterleaved, gInChannels, pcm16k, &count);
        if (count > 0) {
            [gUplinkClient sendPCM16k:pcm16k count:count];
        }
    }

    // 2. Replace outgoing uplink buffer with AI translated/voice-changed audio (zero raw Chinese leakage when muted)
    BOOL muteOrig = atomic_load(&gMuteOrigAtom);
    VBMixOrReplace24kToABL(&gUpRing, ioData, inNumberFrames, gInRate, gInIsFloat, gInIsNonInterleaved, gInChannels, muteOrig, muteOrig ? 0.0f : 1.0f);
    return err;
}

// Hooked SPEAKER render callback (intercepts downlink voice from peer for bilingual mode)
static OSStatus VBRenderCallback(void *inRefCon, AudioUnitRenderActionFlags *ioActionFlags, const AudioTimeStamp *inTimeStamp, UInt32 inBusNumber, UInt32 inNumberFrames, AudioBufferList *ioData) {
    OSStatus err = noErr;
    if (gOrigRenderProc) {
        err = gOrigRenderProc(gOrigRenderRefCon, ioActionFlags, inTimeStamp, inBusNumber, inNumberFrames, ioData);
    }
    if (!atomic_load(&gEnabledAtom) || !ioData || ioData->mNumberBuffers == 0) return err;

    if (atomic_load(&gModeAtom) == VBModeBilingualZhEn && atomic_load(&gDownConnectedAtom) && gDownlinkClient) {
        int16_t pcm16k[kScratchMax];
        size_t count = 0;
        VBReadMono16kFromABL(ioData, inNumberFrames, gOutRate, gOutIsFloat, gOutIsNonInterleaved, gOutChannels, pcm16k, &count);
        if (count > 0) {
            [gDownlinkClient sendPCM16k:pcm16k count:count];
        }
        float origGain = (float)atomic_load(&gOrigDownGainMilli) / 1000.0f;
        VBMixOrReplace24kToABL(&gDownRing, ioData, inNumberFrames, gOutRate, gOutIsFloat, gOutIsNonInterleaved, gOutChannels, NO, origGain);
    }
    return err;
}

static OSStatus VBHookAudioUnitSetProperty(AudioUnit inUnit, AudioUnitPropertyID inID, AudioUnitScope inScope, AudioUnitElement inElement, const void *inData, UInt32 inDataSize) {
    if (inData && inID == kAudioUnitProperty_StreamFormat && inDataSize >= sizeof(AudioStreamBasicDescription)) {
        const AudioStreamBasicDescription *asbd = (const AudioStreamBasicDescription *)inData;
        if (inElement == 1 && inScope == kAudioUnitScope_Output) {
            gInRate = asbd->mSampleRate;
            gInChannels = asbd->mChannelsPerFrame;
            gInIsFloat = (asbd->mFormatFlags & kAudioFormatFlagIsFloat) != 0;
            gInIsNonInterleaved = (asbd->mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0;
        } else if (inElement == 0 && inScope == kAudioUnitScope_Input) {
            gOutRate = asbd->mSampleRate;
            gOutChannels = asbd->mChannelsPerFrame;
            gOutIsFloat = (asbd->mFormatFlags & kAudioFormatFlagIsFloat) != 0;
            gOutIsNonInterleaved = (asbd->mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0;
        }
    } else if (inData && inID == kAudioOutputUnitProperty_SetInputCallback && inDataSize >= sizeof(AURenderCallbackStruct)) {
        // Record the active call AudioUnit without altering its input callback (AudioUnitRender is hooked directly)
        gActiveUnit = inUnit;
        if (!gLoggedAudioUnit) {
            gLoggedAudioUnit = YES;
            [VBConfig appendLog:[NSString stringWithFormat:@"捕获通话 AudioUnit (in=%.0fHz ch=%u float=%d ni=%d out=%.0fHz)", gInRate, (unsigned)gInChannels, gInIsFloat ? 1 : 0, gInIsNonInterleaved ? 1 : 0, gOutRate]];
        }
    } else if (inData && inID == kAudioUnitProperty_SetRenderCallback && inElement == 0 && inDataSize >= sizeof(AURenderCallbackStruct)) {
        const AURenderCallbackStruct *cb = (const AURenderCallbackStruct *)inData;
        if (cb->inputProc && cb->inputProc != VBRenderCallback) {
            gActiveUnit = inUnit;
            gOrigRenderProc = cb->inputProc;
            gOrigRenderRefCon = cb->inputProcRefCon;
            AURenderCallbackStruct hooked = { VBRenderCallback, NULL };
            return gOrigAudioUnitSetProperty(inUnit, inID, inScope, inElement, &hooked, sizeof(hooked));
        }
    }
    return gOrigAudioUnitSetProperty(inUnit, inID, inScope, inElement, inData, inDataSize);
}

static OSStatus VBHookAudioOutputUnitStart(AudioUnit ci) {
    if (ci == gActiveUnit) {
        VBReloadConfig();
        if (atomic_load(&gEnabledAtom)) {
            VBEnsureClientsConnected();
        }
    }
    return gOrigAudioOutputUnitStart(ci);
}

static OSStatus VBHookAudioOutputUnitStop(AudioUnit ci) {
    if (ci == gActiveUnit) {
        atomic_store(&gUpConnectedAtom, false);
        atomic_store(&gDownConnectedAtom, false);
        [gUplinkClient disconnect];
        [gDownlinkClient disconnect];
        VBRingBufferClear(&gUpRing);
        VBRingBufferClear(&gDownRing);
    }
    return gOrigAudioOutputUnitStop(ci);
}

@interface VBOverlayHelper : NSObject
+ (instancetype)shared;
- (void)toggleEnabled;
- (void)cycleMode;
- (void)handlePan:(UIPanGestureRecognizer *)pan;
@end

@implementation VBOverlayHelper
+ (instancetype)shared {
    static VBOverlayHelper *h = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ h = [[VBOverlayHelper alloc] init]; });
    return h;
}
- (void)toggleEnabled {
    VBConfig *fresh = [VBConfig loadFromDisk];
    fresh.enabled = !fresh.enabled;
    os_unfair_lock_lock(&gStateLock);
    gConfig = fresh;
    os_unfair_lock_unlock(&gStateLock);
    [fresh saveToDiskAndNotify:NO];
    VBEnsureClientsConnected();
}
- (void)cycleMode {
    VBConfig *fresh = [VBConfig loadFromDisk];
    fresh.mode = (fresh.mode + 1) % 4;
    os_unfair_lock_lock(&gStateLock);
    gConfig = fresh;
    os_unfair_lock_unlock(&gStateLock);
    [fresh saveToDiskAndNotify:NO];
    VBEnsureClientsConnected();
}
- (void)handlePan:(UIPanGestureRecognizer *)pan {
    if (!gOverlayWin) return;
    CGPoint d = [pan translationInView:gOverlayWin.superview];
    [pan setTranslation:CGPointZero inView:gOverlayWin.superview];
    CGRect f = gOverlayWin.frame;
    CGRect s = UIScreen.mainScreen.bounds;
    f.origin.x = MAX(8.0, MIN(s.size.width - f.size.width - 8.0, f.origin.x + d.x));
    f.origin.y = MAX(54.0, MIN(s.size.height - f.size.height - 40.0, f.origin.y + d.y));
    gOverlayWin.frame = f;
}
@end

static void VBSetupFloatingUI(void) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (gOverlayWin) return;
        UIWindowScene *scene = nil;
        for (UIScene *sc in UIApplication.sharedApplication.connectedScenes) {
            if ([sc isKindOfClass:[UIWindowScene class]] && sc.activationState == UISceneActivationStateForegroundActive) {
                scene = (UIWindowScene *)sc;
                break;
            }
        }
        if (!scene) return;
        CGRect bounds = scene.coordinateSpace.bounds;
        UIWindow *w = [[UIWindow alloc] initWithWindowScene:scene];
        w.frame = CGRectMake(12.0, 128.0, 200.0, 96.0);
        w.windowLevel = UIWindowLevelAlert + 55.0;
        w.backgroundColor = UIColor.clearColor;
        w.rootViewController = [[UIViewController alloc] init];
        w.rootViewController.view.backgroundColor = UIColor.clearColor;

        UIButton *tBtn = [UIButton buttonWithType:UIButtonTypeCustom];
        tBtn.frame = CGRectMake(0, 0, 168.0, 32.0);
        tBtn.layer.cornerRadius = 16.0;
        tBtn.titleLabel.font = [UIFont boldSystemFontOfSize:11.5];
        [tBtn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
        [tBtn addTarget:[VBOverlayHelper shared] action:@selector(toggleEnabled) forControlEvents:UIControlEventTouchUpInside];
        UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:[VBOverlayHelper shared] action:@selector(handlePan:)];
        [tBtn addGestureRecognizer:pan];

        UIButton *mBtn = [UIButton buttonWithType:UIButtonTypeCustom];
        mBtn.frame = CGRectMake(0, 36.0, 76.0, 28.0);
        mBtn.layer.cornerRadius = 14.0;
        mBtn.backgroundColor = [UIColor colorWithWhite:0.15 alpha:0.85];
        mBtn.titleLabel.font = [UIFont boldSystemFontOfSize:11.0];
        [mBtn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
        [mBtn addTarget:[VBOverlayHelper shared] action:@selector(cycleMode) forControlEvents:UIControlEventTouchUpInside];

        UILabel *sub = [[UILabel alloc] initWithFrame:CGRectMake(0, 68.0, MIN(bounds.size.width - 24.0, 200.0), 26.0)];
        sub.backgroundColor = [UIColor colorWithWhite:0.06 alpha:0.70];
        sub.layer.cornerRadius = 8.0;
        sub.clipsToBounds = YES;
        sub.textColor = UIColor.whiteColor;
        sub.font = [UIFont systemFontOfSize:11.0];
        sub.numberOfLines = 1;
        sub.text = @" 等待语音...";

        [w.rootViewController.view addSubview:tBtn];
        [w.rootViewController.view addSubview:mBtn];
        [w.rootViewController.view addSubview:sub];
        gOverlayWin = w;
        gToggleBtn = tBtn;
        gModeBtn = mBtn;
        gSubtitleLabel = sub;
        VBUpdateOverlayUI();
    });
}

__attribute__((constructor))
static void VBInit(void) {
    @autoreleasepool {
        VBRingBufferInit(&gUpRing, gUpStorage, kRingCapacity);
        VBRingBufferInit(&gDownRing, gDownStorage, kRingCapacity);
        gConfig = [VBConfig loadFromDisk];
        VBSyncAtomicConfig(gConfig);

        MSHookFunction((void *)AudioUnitSetProperty, (void *)VBHookAudioUnitSetProperty, (void **)&gOrigAudioUnitSetProperty);
        MSHookFunction((void *)AudioUnitRender, (void *)VBHookAudioUnitRender, (void **)&gOrigAudioUnitRender);
        MSHookFunction((void *)AudioOutputUnitStart, (void *)VBHookAudioOutputUnitStart, (void **)&gOrigAudioOutputUnitStart);
        MSHookFunction((void *)AudioOutputUnitStop, (void *)VBHookAudioOutputUnitStop, (void **)&gOrigAudioOutputUnitStop);

        int tok = 0;
        notify_register_dispatch([kVBPrefsChangedNotification UTF8String], &tok, dispatch_get_main_queue(), ^(__unused int t) {
            VBReloadConfig();
        });
        [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidBecomeActiveNotification
                                                          object:nil
                                                           queue:[NSOperationQueue mainQueue]
                                                      usingBlock:^(__unused NSNotification *note) {
            VBReloadConfig();
        }];
        VBSetupFloatingUI();
    }
}
