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
#import "VBASRClient.h"

#define kRingCapacity (24000 * 35) // 35 seconds buffer at 24kHz
#define kScratchMax   2048
#define kMaxCallUnits 8

static void VBStopLocalPreview(void);

typedef struct {
    AudioUnit unit;
    BOOL isCallUnit;
    AURenderCallback origRenderProc;
    void *origRenderRefCon;
    double inRate;
    UInt32 inChannels;
    BOOL inIsFloat;
    BOOL inIsNonInterleaved;
    double outRate;
    UInt32 outChannels;
    BOOL outIsFloat;
    BOOL outIsNonInterleaved;
} VBCallUnitSlot;

static VBCallUnitSlot gSlots[kMaxCallUnits];
static os_unfair_lock gSlotLock = OS_UNFAIR_LOCK_INIT;

static VBConfig *gConfig = nil;
static os_unfair_lock gStateLock = OS_UNFAIR_LOCK_INIT;
static VBRealtimeClient *gUplinkClient = nil;
static VBRealtimeClient *gDownlinkClient = nil;
static VBASRClient *gUplinkASR = nil;
static VBASRClient *gDownlinkASR = nil;

// Lock-free atomic mirrors for the real-time AudioUnit thread (zero ObjC/lock overhead)
static atomic_bool gEnabledAtom = false;
static atomic_bool gClientsEnabledAtom = false;
static atomic_bool gDuckAtom = true;
static atomic_bool gMuteOrigAtom = true;
static atomic_int  gModeAtom = 0;
static atomic_int  gOrigDownGainMilli = 150; // 0.15f
static atomic_bool gUpConnectedAtom = false;
static atomic_bool gDownConnectedAtom = false;
static atomic_bool gUpASRConnectedAtom = false;
static atomic_bool gDownASRConnectedAtom = false;

#define kLastClipCapacity (24000 * 35) // Cache up to 35s of last translated sentence at 24kHz

// Ring buffers storing AI-returned 24kHz mono Int16 PCM
static int16_t gUpStorage[kRingCapacity];
static VBRingBuffer gUpRing;
static int16_t gDownStorage[kRingCapacity];
static VBRingBuffer gDownRing;

// Cached last translated uplink sentence for 0-second-front voice message injection
static int16_t gLastClip[kLastClipCapacity];
static size_t gLastClipLen = 0;
static os_unfair_lock gClipLock = OS_UNFAIR_LOCK_INIT;
static atomic_bool gReplayArmedAtom = false;
static atomic_bool gSuppressMicUploadAtom = false;
static atomic_bool gAudioRunningAtom = false;
static atomic_bool gReplayHapticArmedAtom = false;

// Static scratch buffers to keep CoreAudio real-time thread stacks tiny
static float gUpMonoScratch[kScratchMax];
static int16_t gUp16kScratch[kScratchMax];
static int16_t gUp24kScratch[kScratchMax];
static float gDownMonoScratch[kScratchMax];
static int16_t gDown16kScratch[kScratchMax];
static int16_t gDown24kScratch[kScratchMax];

static AudioUnit gActiveCallUnit = NULL;
static BOOL gLoggedAudioUnit = NO;

// Floating pill & live subtitle UI
static UIWindow *gOverlayWin = nil;
static UIButton *gToggleBtn = nil;
static UIButton *gModeBtn = nil;
static UIButton *gReplayBtn = nil;
static UIButton *gTTSBtn = nil;
static UIButton *gPreviewBtn = nil;
static AVAudioPlayer *gPreviewPlayer = nil;
static UILabel *gSubtitleLabel = nil;
static NSString *gLastStatus = @"就绪";
static NSString *gPendingTTSText = nil;
static atomic_bool gPendingTTSAutoArmAtom = false;
static atomic_bool gTTSBusyAtom = false;

static OSStatus (*gOrigAudioUnitSetProperty)(AudioUnit, AudioUnitPropertyID, AudioUnitScope, AudioUnitElement, const void *, UInt32) = NULL;
static OSStatus (*gOrigAudioUnitRender)(AudioUnit, AudioUnitRenderActionFlags *, const AudioTimeStamp *, UInt32, UInt32, AudioBufferList *) = NULL;
static OSStatus (*gOrigAudioOutputUnitStart)(AudioUnit) = NULL;
static OSStatus (*gOrigAudioOutputUnitStop)(AudioUnit) = NULL;
static OSStatus (*gOrigAudioComponentInstanceDispose)(AudioComponentInstance) = NULL;

static BOOL VBIsVoiceProcessingUnit(AudioUnit unit) {
    if (!unit) return NO;
    AudioComponent comp = AudioComponentInstanceGetComponent(unit);
    if (!comp) return NO;
    AudioComponentDescription desc;
    memset(&desc, 0, sizeof(desc));
    if (AudioComponentGetDescription(comp, &desc) != noErr) return NO;
    return (desc.componentType == kAudioUnitType_Output &&
            desc.componentSubType == kAudioUnitSubType_VoiceProcessingIO);
}

static VBCallUnitSlot *VBFindOrCreateSlotLocked(AudioUnit unit, BOOL createIfMissing) {
    if (!unit) return NULL;
    int emptyIdx = -1;
    for (int i = 0; i < kMaxCallUnits; i++) {
        if (gSlots[i].unit == unit) {
            return &gSlots[i];
        }
        if (emptyIdx < 0 && gSlots[i].unit == NULL) {
            emptyIdx = i;
        }
    }
    if (!createIfMissing || emptyIdx < 0) return NULL;
    VBCallUnitSlot *s = &gSlots[emptyIdx];
    memset(s, 0, sizeof(*s));
    s->unit = unit;
    s->isCallUnit = VBIsVoiceProcessingUnit(unit);
    s->inRate = 16000.0;
    s->inChannels = 1;
    s->outRate = 16000.0;
    s->outChannels = 1;
    return s;
}

static UIViewController *VBTopPresenterVC(void) {
    UIWindow *hostWin = nil;
    for (UIScene *sc in UIApplication.sharedApplication.connectedScenes) {
        if (![sc isKindOfClass:[UIWindowScene class]]) continue;
        UIWindowScene *ws = (UIWindowScene *)sc;
        for (UIWindow *w in ws.windows) {
            if (w == gOverlayWin || w.hidden || w.rootViewController == nil) continue;
            if (w.isKeyWindow) { hostWin = w; break; }
            if (!hostWin) hostWin = w;
        }
        if (hostWin) break;
    }
    UIViewController *vc = hostWin.rootViewController;
    while (vc.presentedViewController) {
        vc = vc.presentedViewController;
    }
    return vc;
}

static BOOL VBHasAPIKey(VBConfig *cfg) {
    return [cfg.apiKey stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]].length > 0;
}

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
        gOverlayWin.windowLevel = UIWindowLevelAlert + 500.0;
        gOverlayWin.hidden = !gConfig.showFloatingPill;
        if (!gOverlayWin.hidden) gOverlayWin.alpha = 1.0;
        BOOL on = gConfig.enabled;
        CGRect scr = UIScreen.mainScreen.bounds;
        CGRect wf = gOverlayWin.frame;
        if (on) {
            wf.size.width = 228.0;
            wf.size.height = 96.0;
            wf.origin.x = MAX(8.0, MIN(scr.size.width - wf.size.width - 8.0, wf.origin.x));
            wf.origin.y = MAX(54.0, MIN(scr.size.height - wf.size.height - 40.0, wf.origin.y));
            gOverlayWin.frame = wf;
            gToggleBtn.frame = CGRectMake(0, 0, 226.0, 30.0);
            gToggleBtn.layer.cornerRadius = 15.0;
            gToggleBtn.titleLabel.font = [UIFont boldSystemFontOfSize:11.5];
        } else {
            wf.size.width = 64.0;
            wf.size.height = 26.0;
            wf.origin.x = MAX(8.0, MIN(scr.size.width - wf.size.width - 8.0, wf.origin.x));
            wf.origin.y = MAX(54.0, MIN(scr.size.height - wf.size.height - 40.0, wf.origin.y));
            gOverlayWin.frame = wf;
            gToggleBtn.frame = CGRectMake(0, 0, 64.0, 26.0);
            gToggleBtn.layer.cornerRadius = 13.0;
            gToggleBtn.titleLabel.font = [UIFont boldSystemFontOfSize:10.5];
        }

        NSString *statusText = gLastStatus ?: @"就绪";
        if (!VBHasAPIKey(gConfig)) {
            statusText = @"未填 API Key";
        } else if ([statusText isEqualToString:@"未填 API Key"]) {
            statusText = @"就绪";
        }
        NSString *t = on ? [NSString stringWithFormat:@"同传开 · %@", statusText] : @"同传关";
        [gToggleBtn setTitle:t forState:UIControlStateNormal];
        gToggleBtn.backgroundColor = on
            ? [UIColor colorWithRed:0.16 green:0.72 blue:0.48 alpha:0.90]
            : [UIColor colorWithWhite:0.10 alpha:0.72];

        NSArray *modeTitles = @[ @"中→英", @"中→日", @"AI变声", @"中⇄英" ];
        NSInteger m = MAX(0, MIN(3, gConfig.mode));
        [gModeBtn setTitle:modeTitles[m] forState:UIControlStateNormal];
        gModeBtn.hidden = !on;
        gSubtitleLabel.hidden = !on;

        os_unfair_lock_lock(&gClipLock);
        size_t clipLen = gLastClipLen;
        os_unfair_lock_unlock(&gClipLock);

        if (gReplayBtn) {
            gReplayBtn.hidden = !on;
            BOOL armed = atomic_load(&gReplayArmedAtom);
            if (armed) {
                [gReplayBtn setTitle:@"待灌入..." forState:UIControlStateNormal];
                gReplayBtn.backgroundColor = [UIColor colorWithRed:0.95 green:0.52 blue:0.12 alpha:0.95];
            } else if (clipLen > 0) {
                double sec = (double)clipLen / 24000.0;
                [gReplayBtn setTitle:[NSString stringWithFormat:@"灌入 %.1fs", sec] forState:UIControlStateNormal];
                gReplayBtn.backgroundColor = [UIColor colorWithRed:0.14 green:0.52 blue:0.92 alpha:0.92];
            } else {
                [gReplayBtn setTitle:@"灌入 (无)" forState:UIControlStateNormal];
                gReplayBtn.backgroundColor = [UIColor colorWithWhite:0.18 alpha:0.75];
            }
        }
        if (gTTSBtn) {
            gTTSBtn.hidden = !on;
            BOOL busy = atomic_load(&gTTSBusyAtom);
            [gTTSBtn setTitle:(busy ? @"合成" : @"打字") forState:UIControlStateNormal];
            gTTSBtn.backgroundColor = busy
                ? [UIColor colorWithRed:0.65 green:0.42 blue:0.95 alpha:0.95]
                : [UIColor colorWithRed:0.42 green:0.36 blue:0.90 alpha:0.92];
        }
        if (gPreviewBtn) {
            gPreviewBtn.hidden = !on;
            BOOL playing = (gPreviewPlayer && gPreviewPlayer.isPlaying);
            [gPreviewBtn setTitle:(playing ? @"停止" : @"试听") forState:UIControlStateNormal];
            gPreviewBtn.backgroundColor = playing
                ? [UIColor colorWithRed:0.88 green:0.28 blue:0.32 alpha:0.92]
                : (clipLen > 0
                    ? [UIColor colorWithRed:0.12 green:0.62 blue:0.68 alpha:0.92]
                    : [UIColor colorWithWhite:0.18 alpha:0.75]);
        }
    });
}

static void VBShowSubtitle(NSString *role, NSString *text) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!gSubtitleLabel) return;
        gSubtitleLabel.text = [NSString stringWithFormat:@" %@: %@", role, text];
        gSubtitleLabel.hidden = NO;
    });
}

static void VBDisconnectClientsAndClearRings(void) {
    atomic_store(&gClientsEnabledAtom, false);
    atomic_store(&gUpConnectedAtom, false);
    atomic_store(&gDownConnectedAtom, false);
    atomic_store(&gUpASRConnectedAtom, false);
    atomic_store(&gDownASRConnectedAtom, false);
    [gUplinkClient disconnect];
    [gDownlinkClient disconnect];
    [gUplinkASR disconnect];
    [gDownlinkASR disconnect];
    VBRingBufferClear(&gUpRing);
    VBRingBufferClear(&gDownRing);
}

static void VBEnsureClientsConnected(void) {
    os_unfair_lock_lock(&gStateLock);
    VBConfig *cfg = gConfig;
    os_unfair_lock_unlock(&gStateLock);
    VBSyncAtomicConfig(cfg);

    if (!cfg || !cfg.enabled || !VBHasAPIKey(cfg)) {
        atomic_store(&gTTSBusyAtom, false);
        atomic_store(&gPendingTTSAutoArmAtom, false);
        atomic_store(&gReplayHapticArmedAtom, false);
        os_unfair_lock_lock(&gStateLock);
        gPendingTTSText = nil;
        os_unfair_lock_unlock(&gStateLock);
        VBStopLocalPreview();
        VBDisconnectClientsAndClearRings();
        gLastStatus = cfg.enabled ? @"未填 API Key" : @"已关闭";
        VBUpdateOverlayUI();
        return;
    }

    atomic_store(&gClientsEnabledAtom, true);
    if (!gUplinkClient) {
        gUplinkClient = [[VBRealtimeClient alloc] initWithLabel:@"我"];
        gUplinkClient.onResponseStart = ^{
            os_unfair_lock_lock(&gClipLock);
            gLastClipLen = 0;
            os_unfair_lock_unlock(&gClipLock);
        };
        gUplinkClient.onResponseDone = ^{
            BOOL wasAutoArm = atomic_exchange(&gPendingTTSAutoArmAtom, false);
            atomic_store(&gTTSBusyAtom, false);
            if (wasAutoArm) {
                os_unfair_lock_lock(&gClipLock);
                size_t clipLen = gLastClipLen;
                os_unfair_lock_unlock(&gClipLock);
                if (clipLen > 0) {
                    atomic_store(&gReplayArmedAtom, true);
                    double sec = (double)clipLen / 24000.0;
                    VBShowSubtitle(@"已合成", [NSString stringWithFormat:@"%.1fs 就绪，请按住说话", sec]);
                } else {
                    VBShowSubtitle(@"提示", @"未收到合成音频，请重试");
                }
            }
            VBUpdateOverlayUI();
        };
        gUplinkClient.onAudioPCM24k = ^(const int16_t *samples, size_t count) {
            if (!atomic_load(&gClientsEnabledAtom)) return;
            VBRingBufferWrite(&gUpRing, samples, count);
            if (samples && count > 0) {
                os_unfair_lock_lock(&gClipLock);
                size_t room = (gLastClipLen < kLastClipCapacity) ? (kLastClipCapacity - gLastClipLen) : 0;
                size_t n = (count < room) ? count : room;
                if (n > 0) {
                    memcpy(gLastClip + gLastClipLen, samples, n * sizeof(int16_t));
                    gLastClipLen += n;
                }
                os_unfair_lock_unlock(&gClipLock);
                VBUpdateOverlayUI();
            }
        };
        gUplinkClient.onTranscript = ^(NSString *role, NSString *text) {
            VBShowSubtitle(role, text);
        };
        gUplinkClient.onStatusChange = ^(NSString *status) {
            if (!atomic_load(&gClientsEnabledAtom)) return;
            BOOL connected = gUplinkClient.isConnected;
            atomic_store(&gUpConnectedAtom, connected);
            gLastStatus = status;
            if (connected) {
                NSString *pending = nil;
                os_unfair_lock_lock(&gStateLock);
                pending = gPendingTTSText;
                gPendingTTSText = nil;
                os_unfair_lock_unlock(&gStateLock);
                if (pending.length > 0) {
                    [gUplinkClient sendTextForSpeech:pending];
                }
            } else if ([status hasPrefix:@"断开"] || [status hasPrefix:@"连接失败"] || [status hasPrefix:@"API"] || [status isEqualToString:@"已关闭"] || [status isEqualToString:@"已断开"]) {
                atomic_store(&gTTSBusyAtom, false);
                atomic_store(&gPendingTTSAutoArmAtom, false);
                os_unfair_lock_lock(&gStateLock);
                gPendingTTSText = nil;
                os_unfair_lock_unlock(&gStateLock);
            }
            VBUpdateOverlayUI();
        };
    }
    [gUplinkClient connectWithConfig:cfg instructions:[cfg uplinkInstructions]];

    if (atomic_load(&gAudioRunningAtom)) {
        if (!gUplinkASR) {
            gUplinkASR = [[VBASRClient alloc] initWithLabel:@"上行ASR"];
            gUplinkASR.onInterimText = ^(NSString *text) {
                VBShowSubtitle(@"听见", text);
            };
            gUplinkASR.onFinalText = ^(NSString *text) {
                VBShowSubtitle(@"已识别", text);
                if (gUplinkClient && gUplinkClient.isConnected) {
                    [gUplinkClient sendTextForSpeech:text isDownlink:NO];
                }
            };
            gUplinkASR.onStatusChange = ^(NSString *status) {
                if (!atomic_load(&gClientsEnabledAtom) || !atomic_load(&gAudioRunningAtom)) return;
                atomic_store(&gUpASRConnectedAtom, gUplinkASR.isConnected);
                if ([status hasPrefix:@"识别报错"] || [status hasPrefix:@"识别断开"] || [status hasPrefix:@"ASR"]) {
                    VBShowSubtitle(@"识别", status);
                }
            };
        }
        [gUplinkASR connectWithConfig:cfg language:@"zh"];
    } else if (gUplinkASR) {
        atomic_store(&gUpASRConnectedAtom, false);
        [gUplinkASR disconnect];
    }

    if (cfg.mode == VBModeBilingualZhEn) {
        if (!gDownlinkClient) {
            gDownlinkClient = [[VBRealtimeClient alloc] initWithLabel:@"对方"];
            gDownlinkClient.onAudioPCM24k = ^(const int16_t *samples, size_t count) {
                if (!atomic_load(&gClientsEnabledAtom)) return;
                VBRingBufferWrite(&gDownRing, samples, count);
            };
            gDownlinkClient.onTranscript = ^(NSString *role, NSString *text) {
                VBShowSubtitle(role, text);
            };
            gDownlinkClient.onStatusChange = ^(__unused NSString *status) {
                if (!atomic_load(&gClientsEnabledAtom) || atomic_load(&gModeAtom) != VBModeBilingualZhEn) return;
                atomic_store(&gDownConnectedAtom, gDownlinkClient.isConnected);
            };
        }
        [gDownlinkClient connectWithConfig:cfg instructions:[cfg downlinkInstructions]];
        if (atomic_load(&gAudioRunningAtom)) {
            if (!gDownlinkASR) {
                gDownlinkASR = [[VBASRClient alloc] initWithLabel:@"下行ASR"];
                gDownlinkASR.onFinalText = ^(NSString *text) {
                    if (gDownlinkClient && gDownlinkClient.isConnected) {
                        [gDownlinkClient sendTextForSpeech:text isDownlink:YES];
                    }
                };
                gDownlinkASR.onStatusChange = ^(__unused NSString *status) {
                    if (!atomic_load(&gClientsEnabledAtom) || !atomic_load(&gAudioRunningAtom) || atomic_load(&gModeAtom) != VBModeBilingualZhEn) return;
                    atomic_store(&gDownASRConnectedAtom, gDownlinkASR.isConnected);
                };
            }
            [gDownlinkASR connectWithConfig:cfg language:@"en"];
        } else if (gDownlinkASR) {
            atomic_store(&gDownASRConnectedAtom, false);
            [gDownlinkASR disconnect];
        }
    } else {
        if (gDownlinkClient) {
            atomic_store(&gDownConnectedAtom, false);
            [gDownlinkClient disconnect];
            VBRingBufferClear(&gDownRing);
        }
        if (gDownlinkASR) {
            atomic_store(&gDownASRConnectedAtom, false);
            [gDownlinkASR disconnect];
        }
    }
}

static void VBReloadConfig(void) {
    VBConfig *fresh = [VBConfig loadFromDisk];
    os_unfair_lock_lock(&gStateLock);
    gConfig = fresh;
    os_unfair_lock_unlock(&gStateLock);
    VBSyncAtomicConfig(fresh);
    if (!VBHasAPIKey(fresh)) {
        gLastStatus = @"未填 API Key";
    } else if (!atomic_load(&gUpConnectedAtom)) {
        gLastStatus = @"就绪";
    }
    if (gActiveCallUnit || !VBHasAPIKey(fresh)) {
        VBEnsureClientsConnected();
    } else {
        VBUpdateOverlayUI();
    }
}

static void VBPromptAPIKeyInApp(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIViewController *vc = VBTopPresenterVC();
        if (!vc) return;
        VBConfig *cur = [VBConfig loadFromDisk];
        UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"快速填入 API Key"
                                                                    message:@"粘贴阿里云百炼 sk- 开头密钥（长按悬浮球可随时修改）"
                                                             preferredStyle:UIAlertControllerStyleAlert];
        [ac addTextFieldWithConfigurationHandler:^(UITextField *tf) {
            tf.text = cur.apiKey ?: @"";
            tf.placeholder = @"sk-...";
            tf.clearButtonMode = UITextFieldViewModeWhileEditing;
            tf.autocorrectionType = UITextAutocorrectionTypeNo;
            tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
        }];
        [ac addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
        [ac addAction:[UIAlertAction actionWithTitle:@"保存并启用" style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *a) {
            NSString *val = [ac.textFields.firstObject.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            VBConfig *cfg = [VBConfig loadFromDisk];
            cfg.apiKey = val ?: @"";
            if (cfg.apiKey.length > 0) cfg.enabled = YES;
            os_unfair_lock_lock(&gStateLock);
            gConfig = cfg;
            os_unfair_lock_unlock(&gStateLock);
            [cfg saveToDiskAndNotify:YES];
            VBSyncAtomicConfig(cfg);
            gLastStatus = (cfg.apiKey.length > 0) ? @"就绪" : @"未填 API Key";
            if (gActiveCallUnit || !VBHasAPIKey(cfg)) {
                VBEnsureClientsConnected();
            } else {
                VBUpdateOverlayUI();
            }
        }]];
        [vc presentViewController:ac animated:YES completion:nil];
    });
}


static NSData *VBBuildWavFromPCM24k(const int16_t *pcm, size_t sampleCount) {
    if (!pcm || sampleCount == 0) return nil;
    uint32_t dataBytes = (uint32_t)(sampleCount * sizeof(int16_t));
    uint32_t riffSize = 36 + dataBytes;
    uint32_t fmtSize = 16;
    uint16_t audioFmt = 1;
    uint16_t numChannels = 1;
    uint32_t sampleRate = 24000;
    uint32_t byteRate = sampleRate * numChannels * 2;
    uint16_t blockAlign = numChannels * 2;
    uint16_t bitsPerSample = 16;

    NSMutableData *wav = [NSMutableData dataWithCapacity:(44 + dataBytes)];
    [wav appendBytes:"RIFF" length:4];
    [wav appendBytes:&riffSize length:4];
    [wav appendBytes:"WAVE" length:4];
    [wav appendBytes:"fmt " length:4];
    [wav appendBytes:&fmtSize length:4];
    [wav appendBytes:&audioFmt length:2];
    [wav appendBytes:&numChannels length:2];
    [wav appendBytes:&sampleRate length:4];
    [wav appendBytes:&byteRate length:4];
    [wav appendBytes:&blockAlign length:2];
    [wav appendBytes:&bitsPerSample length:2];
    [wav appendBytes:"data" length:4];
    [wav appendBytes:&dataBytes length:4];
    [wav appendBytes:pcm length:dataBytes];
    return wav;
}

static void VBStopLocalPreview(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (gPreviewPlayer) {
            if (gPreviewPlayer.isPlaying) [gPreviewPlayer stop];
            gPreviewPlayer = nil;
            VBUpdateOverlayUI();
        }
    });
}

static void VBPromptTTSInApp(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        VBConfig *cur = [VBConfig loadFromDisk];
        if (!VBHasAPIKey(cur)) {
            VBReloadConfig();
            VBPromptAPIKeyInApp();
            return;
        }
        UIViewController *vc = VBTopPresenterVC();
        if (!vc) return;
        BOOL inCall = (gActiveCallUnit != NULL && atomic_load(&gAudioRunningAtom));
        NSArray *modeTitles = @[ @"中→英", @"中→日", @"AI变声", @"中⇄英" ];
        NSString *mName = modeTitles[MAX(0, MIN(3, cur.mode))];
        NSString *vName = cur.voiceName.length > 0 ? cur.voiceName : @"Tina";
        NSString *msg = inCall
            ? [NSString stringWithFormat:@"模式：%@ · 音色：%@\n当前在通话中，合成后将直接发给对方", mName, vName]
            : [NSString stringWithFormat:@"模式：%@ · 音色：%@\n合成后自动进入待灌入，可先试听或直接按住说话", mName, vName];
        UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"文字转语音"
                                                                    message:msg
                                                             preferredStyle:UIAlertControllerStyleAlert];
        [ac addTextFieldWithConfigurationHandler:^(UITextField *tf) {
            tf.placeholder = @"输入想发出的话...";
            tf.clearButtonMode = UITextFieldViewModeWhileEditing;
            tf.returnKeyType = UIReturnKeyDone;
        }];
        [ac addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
        [ac addAction:[UIAlertAction actionWithTitle:@"合成语音" style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *a) {
            NSString *val = [ac.textFields.firstObject.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if (val.length == 0) return;
            VBStopLocalPreview();
            VBConfig *cfg = [VBConfig loadFromDisk];
            cfg.enabled = YES;
            os_unfair_lock_lock(&gStateLock);
            gConfig = cfg;
            os_unfair_lock_unlock(&gStateLock);
            VBSyncAtomicConfig(cfg);
            if (!VBHasAPIKey(cfg)) {
                VBEnsureClientsConnected();
                return;
            }
            BOOL stillInCall = (gActiveCallUnit != NULL && atomic_load(&gAudioRunningAtom));
            atomic_store(&gTTSBusyAtom, true);
            atomic_store(&gPendingTTSAutoArmAtom, !stillInCall);
            if (!stillInCall) atomic_store(&gReplayArmedAtom, false);
            VBShowSubtitle(stillInCall ? @"通话合成" : @"合成中", val);
            VBUpdateOverlayUI();
            if (atomic_load(&gClientsEnabledAtom) && gUplinkClient && gUplinkClient.isConnected) {
                [gUplinkClient sendTextForSpeech:val];
            } else {
                os_unfair_lock_lock(&gStateLock);
                gPendingTTSText = val;
                os_unfair_lock_unlock(&gStateLock);
                VBEnsureClientsConnected();
            }
        }]];
        [vc presentViewController:ac animated:YES completion:nil];
    });
}

static UInt32 VBSafeFrameCount(AudioBufferList *ioData, UInt32 inNumberFrames, BOOL isFloat, BOOL nonInterleaved, UInt32 channels) {
    if (!ioData || ioData->mNumberBuffers == 0 || inNumberFrames == 0) return 0;
    UInt32 ch = MAX(1, channels);
    UInt32 bytesPerSample = isFloat ? sizeof(float) : sizeof(int16_t);
    UInt32 bytesPerFrame = nonInterleaved ? bytesPerSample : (bytesPerSample * ch);
    if (bytesPerFrame == 0) return 0;
    UInt32 bufBytes = ioData->mBuffers[0].mDataByteSize;
    UInt32 maxByBuf = bufBytes / bytesPerFrame;
    UInt32 frames = MIN(inNumberFrames, maxByBuf);
    return MIN(frames, (UInt32)kScratchMax);
}

static void VBReadMono16kFromABL(AudioBufferList *ioData, UInt32 inNumberFrames, double srcRate, BOOL isFloat, BOOL nonInterleaved, UInt32 channels, float *mono, int16_t *out16k, size_t *outCount) {
    if (!ioData || ioData->mNumberBuffers == 0 || inNumberFrames == 0 || srcRate < 4000.0) {
        *outCount = 0;
        return;
    }
    UInt32 frames = VBSafeFrameCount(ioData, inNumberFrames, isFloat, nonInterleaved, channels);
    void *p0 = ioData->mBuffers[0].mData;
    if (!p0 || frames == 0) { *outCount = 0; return; }
    UInt32 ch = MAX(1, channels);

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

static void VBMixOrReplace24kToABL(VBRingBuffer *rb, AudioBufferList *ioData, UInt32 inNumberFrames, double dstRate, BOOL isFloat, BOOL nonInterleaved, UInt32 channels, BOOL replaceOriginal, float origGain, int16_t *src24) {
    if (!ioData || ioData->mNumberBuffers == 0 || inNumberFrames == 0 || dstRate < 4000.0) return;
    UInt32 frames = VBSafeFrameCount(ioData, inNumberFrames, isFloat, nonInterleaved, channels);
    if (frames == 0) return;
    size_t need24k = (size_t)ceil((double)frames * 24000.0 / dstRate);
    if (need24k > kScratchMax) need24k = kScratchMax;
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
            UInt32 bytesPerSample = isFloat ? sizeof(float) : sizeof(int16_t);
            for (UInt32 c = 0; c < ioData->mNumberBuffers; c++) {
                void *p = ioData->mBuffers[c].mData;
                if (!p || (i + 1) * bytesPerSample > ioData->mBuffers[c].mDataByteSize) continue;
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

// Directly intercept AudioUnitRender on bus 1 (real mic pull of a CALL AudioUnit ONLY)
static OSStatus VBHookAudioUnitRender(AudioUnit inUnit, AudioUnitRenderActionFlags *ioActionFlags, const AudioTimeStamp *inTimeStamp, UInt32 inOutputBusNumber, UInt32 inNumberFrames, AudioBufferList *ioData) {
    OSStatus err = gOrigAudioUnitRender(inUnit, ioActionFlags, inTimeStamp, inOutputBusNumber, inNumberFrames, ioData);
    if (err != noErr || inOutputBusNumber != 1 || !ioData || ioData->mNumberBuffers == 0) {
        return err;
    }
    if (!atomic_load(&gEnabledAtom)) {
        return err;
    }

    double inRate = 16000.0;
    UInt32 inCh = 1;
    BOOL inFloat = NO, inNI = NO, isCall = NO;
    os_unfair_lock_lock(&gSlotLock);
    VBCallUnitSlot *slot = VBFindOrCreateSlotLocked(inUnit, NO);
    if (slot && slot->isCallUnit) {
        isCall = YES;
        inRate = slot->inRate;
        inCh = slot->inChannels;
        inFloat = slot->inIsFloat;
        inNI = slot->inIsNonInterleaved;
    }
    os_unfair_lock_unlock(&gSlotLock);
    if (!isCall) return err;

    BOOL duck = (atomic_load(&gDuckAtom) && VBRingBufferAvailable(&gDownRing) > 240);
    if (!duck && !atomic_load(&gSuppressMicUploadAtom) && atomic_load(&gUpASRConnectedAtom) && gUplinkASR) {
        size_t count = 0;
        VBReadMono16kFromABL(ioData, inNumberFrames, inRate, inFloat, inNI, inCh, gUpMonoScratch, gUp16kScratch, &count);
        if (count > 0) {
            [gUplinkASR sendPCM16k:gUp16kScratch count:count];
        }
    }

    BOOL muteOrig = atomic_load(&gMuteOrigAtom);
    size_t availBefore = VBRingBufferAvailable(&gUpRing);
    VBMixOrReplace24kToABL(&gUpRing, ioData, inNumberFrames, inRate, inFloat, inNI, inCh, muteOrig, muteOrig ? 0.0f : 1.0f, gUp24kScratch);
    if (availBefore > 0 && VBRingBufferAvailable(&gUpRing) == 0 && atomic_exchange(&gReplayHapticArmedAtom, false)) {
        dispatch_async(dispatch_get_main_queue(), ^{
            UIImpactFeedbackGenerator *gen = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium];
            [gen prepare];
            [gen impactOccurred];
            VBShowSubtitle(@"灌入完成", @"可松手发送");
        });
    }
    return err;
}

// Hooked SPEAKER render callback ONLY for verified CALL AudioUnits (never touches video playback!)
static OSStatus VBRenderCallback(void *inRefCon, AudioUnitRenderActionFlags *ioActionFlags, const AudioTimeStamp *inTimeStamp, UInt32 inBusNumber, UInt32 inNumberFrames, AudioBufferList *ioData) {
    AudioUnit unit = (AudioUnit)inRefCon;
    AURenderCallback origProc = NULL;
    void *origRef = NULL;
    double outRate = 16000.0;
    UInt32 outCh = 1;
    BOOL outFloat = NO, outNI = NO;

    os_unfair_lock_lock(&gSlotLock);
    VBCallUnitSlot *slot = VBFindOrCreateSlotLocked(unit, NO);
    if (slot) {
        origProc = slot->origRenderProc;
        origRef = slot->origRenderRefCon;
        outRate = slot->outRate;
        outCh = slot->outChannels;
        outFloat = slot->outIsFloat;
        outNI = slot->outIsNonInterleaved;
    }
    os_unfair_lock_unlock(&gSlotLock);

    OSStatus err = noErr;
    if (origProc) {
        err = origProc(origRef, ioActionFlags, inTimeStamp, inBusNumber, inNumberFrames, ioData);
    }
    if (err != noErr) return err;
    if (!atomic_load(&gEnabledAtom) || !ioData || ioData->mNumberBuffers == 0) return err;

    if (atomic_load(&gModeAtom) == VBModeBilingualZhEn) {
        if (atomic_load(&gDownASRConnectedAtom) && gDownlinkASR) {
            size_t count = 0;
            VBReadMono16kFromABL(ioData, inNumberFrames, outRate, outFloat, outNI, outCh, gDownMonoScratch, gDown16kScratch, &count);
            if (count > 0) {
                [gDownlinkASR sendPCM16k:gDown16kScratch count:count];
            }
        }
        float origGain = (float)atomic_load(&gOrigDownGainMilli) / 1000.0f;
        VBMixOrReplace24kToABL(&gDownRing, ioData, inNumberFrames, outRate, outFloat, outNI, outCh, NO, origGain, gDown24kScratch);
    }
    return err;
}

static OSStatus VBHookAudioUnitSetProperty(AudioUnit inUnit, AudioUnitPropertyID inID, AudioUnitScope inScope, AudioUnitElement inElement, const void *inData, UInt32 inDataSize) {
    if (inID == kAudioOutputUnitProperty_EnableIO && inElement == 1 && inScope == kAudioUnitScope_Input && inData && inDataSize >= sizeof(UInt32)) {
        UInt32 enable = *(const UInt32 *)inData;
        if (enable != 0) {
            os_unfair_lock_lock(&gSlotLock);
            VBCallUnitSlot *s = VBFindOrCreateSlotLocked(inUnit, YES);
            if (s) s->isCallUnit = YES;
            os_unfair_lock_unlock(&gSlotLock);
        }
    } else if (inData && inID == kAudioUnitProperty_StreamFormat && inDataSize >= sizeof(AudioStreamBasicDescription)) {
        const AudioStreamBasicDescription *asbd = (const AudioStreamBasicDescription *)inData;
        os_unfair_lock_lock(&gSlotLock);
        VBCallUnitSlot *s = VBFindOrCreateSlotLocked(inUnit, VBIsVoiceProcessingUnit(inUnit));
        if (s) {
            if (inElement == 1 && inScope == kAudioUnitScope_Output) {
                s->inRate = asbd->mSampleRate;
                s->inChannels = asbd->mChannelsPerFrame;
                s->inIsFloat = (asbd->mFormatFlags & kAudioFormatFlagIsFloat) != 0;
                s->inIsNonInterleaved = (asbd->mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0;
            } else if (inElement == 0 && inScope == kAudioUnitScope_Input) {
                s->outRate = asbd->mSampleRate;
                s->outChannels = asbd->mChannelsPerFrame;
                s->outIsFloat = (asbd->mFormatFlags & kAudioFormatFlagIsFloat) != 0;
                s->outIsNonInterleaved = (asbd->mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0;
            }
        }
        os_unfair_lock_unlock(&gSlotLock);
    } else if (inData && inID == kAudioOutputUnitProperty_SetInputCallback && inDataSize >= sizeof(AURenderCallbackStruct)) {
        const AURenderCallbackStruct *cb = (const AURenderCallbackStruct *)inData;
        double inRate = 16000.0, outRate = 16000.0;
        UInt32 inCh = 1;
        BOOL inF = NO, inNI = NO;
        os_unfair_lock_lock(&gSlotLock);
        VBCallUnitSlot *s = VBFindOrCreateSlotLocked(inUnit, cb->inputProc != NULL);
        if (s) {
            s->isCallUnit = (cb->inputProc != NULL);
            inRate = s->inRate;
            outRate = s->outRate;
            inCh = s->inChannels;
            inF = s->inIsFloat;
            inNI = s->inIsNonInterleaved;
        }
        os_unfair_lock_unlock(&gSlotLock);
        if (cb->inputProc != NULL) {
            if (!gLoggedAudioUnit) {
                gLoggedAudioUnit = YES;
                [VBConfig appendLog:[NSString stringWithFormat:@"捕获通话 AudioUnit (in=%.0fHz ch=%u float=%d ni=%d out=%.0fHz)", inRate, (unsigned)inCh, inF ? 1 : 0, inNI ? 1 : 0, outRate]];
            }
        }
    } else if (inID == kAudioUnitProperty_SetRenderCallback && inElement == 0 && inData && inDataSize >= sizeof(AURenderCallbackStruct)) {
        const AURenderCallbackStruct *cb = (const AURenderCallbackStruct *)inData;
        // CRITICAL: Only hook render callback on verified CALL AudioUnits (never touch Douyin short-video players!)
        BOOL shouldHook = NO;
        os_unfair_lock_lock(&gSlotLock);
        VBCallUnitSlot *s = VBFindOrCreateSlotLocked(inUnit, VBIsVoiceProcessingUnit(inUnit));
        if (s && s->isCallUnit) {
            if (cb->inputProc == NULL) {
                s->origRenderProc = NULL;
                s->origRenderRefCon = NULL;
            } else if (cb->inputProc != VBRenderCallback) {
                s->origRenderProc = cb->inputProc;
                s->origRenderRefCon = cb->inputProcRefCon;
                shouldHook = YES;
            }
        }
        os_unfair_lock_unlock(&gSlotLock);
        if (shouldHook) {
            AURenderCallbackStruct hooked = { VBRenderCallback, (void *)inUnit };
            return gOrigAudioUnitSetProperty(inUnit, inID, inScope, inElement, &hooked, sizeof(hooked));
        }
    }
    return gOrigAudioUnitSetProperty(inUnit, inID, inScope, inElement, inData, inDataSize);
}

static OSStatus VBHookAudioOutputUnitStart(AudioUnit ci) {
    BOOL isCall = NO;
    os_unfair_lock_lock(&gSlotLock);
    VBCallUnitSlot *s = VBFindOrCreateSlotLocked(ci, NO);
    if (s && s->isCallUnit) isCall = YES;
    os_unfair_lock_unlock(&gSlotLock);

    if (!isCall) return gOrigAudioOutputUnitStart(ci);
    VBStopLocalPreview();
    // Preload replay before the first render, but publish running state only on success.
    BOOL replay = atomic_load(&gEnabledAtom) && atomic_exchange(&gReplayArmedAtom, false);
    if (replay) {
        VBRingBufferClear(&gUpRing);
        BOOL hasClip = NO;
        os_unfair_lock_lock(&gClipLock);
        if (gLastClipLen > 0) {
            VBRingBufferWrite(&gUpRing, gLastClip, gLastClipLen);
            hasClip = YES;
        }
        os_unfair_lock_unlock(&gClipLock);
        atomic_store(&gReplayHapticArmedAtom, hasClip);
        atomic_store(&gSuppressMicUploadAtom, true);
    }
    OSStatus err = gOrigAudioOutputUnitStart(ci);
    if (err != noErr) {
        if (replay) {
            VBRingBufferClear(&gUpRing);
            atomic_store(&gReplayHapticArmedAtom, false);
            atomic_store(&gSuppressMicUploadAtom, false);
            atomic_store(&gReplayArmedAtom, true);
            VBUpdateOverlayUI();
        }
        return err;
    }
    gActiveCallUnit = ci;
    atomic_store(&gAudioRunningAtom, true);
    if (replay) {
        VBUpdateOverlayUI();
    } else {
        atomic_store(&gReplayHapticArmedAtom, false);
        atomic_store(&gSuppressMicUploadAtom, false);
        VBReloadConfig();
    }
    return err;
}

static void VBClearActiveCall(AudioUnit ci) {
    if (!ci || ci != gActiveCallUnit) return;
    gActiveCallUnit = NULL;
    atomic_store(&gAudioRunningAtom, false);
    atomic_store(&gSuppressMicUploadAtom, false);
    atomic_store(&gReplayHapticArmedAtom, false);
    VBDisconnectClientsAndClearRings();
}

static OSStatus VBHookAudioOutputUnitStop(AudioUnit ci) {
    VBClearActiveCall(ci);
    return gOrigAudioOutputUnitStop(ci);
}

static OSStatus VBHookAudioComponentInstanceDispose(AudioComponentInstance inInstance) {
    if (inInstance) {
        os_unfair_lock_lock(&gSlotLock);
        for (int i = 0; i < kMaxCallUnits; i++) {
            if (gSlots[i].unit == (AudioUnit)inInstance) {
                memset(&gSlots[i], 0, sizeof(gSlots[i]));
                break;
            }
        }
        os_unfair_lock_unlock(&gSlotLock);
        VBClearActiveCall((AudioUnit)inInstance);
    }
    return gOrigAudioComponentInstanceDispose(inInstance);
}

@interface VBOverlayHelper : NSObject <AVAudioPlayerDelegate>
+ (instancetype)shared;
- (void)toggleEnabled;
- (void)cycleMode;
- (void)triggerReplay;
- (void)promptTTS;
- (void)previewClip;
- (void)handlePan:(UIPanGestureRecognizer *)pan;
- (void)handleLongPress:(UILongPressGestureRecognizer *)lp;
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
    if (!VBHasAPIKey(fresh)) {
        os_unfair_lock_lock(&gStateLock);
        gConfig = fresh;
        os_unfair_lock_unlock(&gStateLock);
        VBEnsureClientsConnected();
        VBPromptAPIKeyInApp();
        return;
    }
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
- (void)triggerReplay {
    os_unfair_lock_lock(&gClipLock);
    size_t clipLen = gLastClipLen;
    os_unfair_lock_unlock(&gClipLock);
    if (clipLen == 0) {
        VBShowSubtitle(@"提示", @"还没有可灌入的译音");
        return;
    }
    if (gActiveCallUnit && atomic_load(&gAudioRunningAtom)) {
        // Already recording / in call: inject immediately
        VBRingBufferClear(&gUpRing);
        BOOL hasClip = NO;
        os_unfair_lock_lock(&gClipLock);
        if (gLastClipLen > 0) {
            VBRingBufferWrite(&gUpRing, gLastClip, gLastClipLen);
            hasClip = YES;
        }
        os_unfair_lock_unlock(&gClipLock);
        atomic_store(&gReplayHapticArmedAtom, hasClip);
        VBShowSubtitle(@"灌入", @"正在灌入译音...");
        VBUpdateOverlayUI();
    } else {
        // Not recording yet: toggle armed state for 0-second start on next voice press
        BOOL wasArmed = atomic_load(&gReplayArmedAtom);
        atomic_store(&gReplayArmedAtom, !wasArmed);
        VBShowSubtitle(@"灌入", !wasArmed ? @"已就绪，请按住说话" : @"已取消待灌入");
        VBUpdateOverlayUI();
    }
}
- (void)promptTTS {
    VBPromptTTSInApp();
}
- (void)previewClip {
    if (gPreviewPlayer && gPreviewPlayer.isPlaying) {
        [gPreviewPlayer stop];
        gPreviewPlayer = nil;
        VBShowSubtitle(@"试听", @"已停止试听");
        VBUpdateOverlayUI();
        return;
    }
    if (gActiveCallUnit && atomic_load(&gAudioRunningAtom)) {
        VBShowSubtitle(@"提示", @"通话中无法本地试听");
        return;
    }
    NSData *wav = nil;
    double sec = 0.0;
    os_unfair_lock_lock(&gClipLock);
    if (gLastClipLen > 0) {
        wav = VBBuildWavFromPCM24k(gLastClip, gLastClipLen);
        sec = (double)gLastClipLen / 24000.0;
    }
    os_unfair_lock_unlock(&gClipLock);
    if (!wav) {
        VBShowSubtitle(@"提示", @"暂无可试听的音频");
        return;
    }
    NSError *err = nil;
    [[AVAudioSession sharedInstance] setCategory:AVAudioSessionCategoryPlayAndRecord
                                     withOptions:(AVAudioSessionCategoryOptionDefaultToSpeaker | AVAudioSessionCategoryOptionMixWithOthers)
                                           error:nil];
    [[AVAudioSession sharedInstance] setActive:YES error:nil];
    AVAudioPlayer *player = [[AVAudioPlayer alloc] initWithData:wav error:&err];
    if (!player || err) {
        VBShowSubtitle(@"提示", @"试听播放失败");
        return;
    }
    player.delegate = self;
    gPreviewPlayer = player;
    [player play];
    VBShowSubtitle(@"试听中", [NSString stringWithFormat:@"%.1fs...", sec]);
    VBUpdateOverlayUI();
}
- (void)audioPlayerDidFinishPlaying:(AVAudioPlayer *)player successfully:(BOOL)flag {
    if (gPreviewPlayer == player) {
        gPreviewPlayer = nil;
        VBShowSubtitle(@"试听完毕", atomic_load(&gReplayArmedAtom) ? @"已就绪，请按住说话" : @"可点灌入发送");
        VBUpdateOverlayUI();
    }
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
- (void)handleLongPress:(UILongPressGestureRecognizer *)lp {
    if (lp.state == UIGestureRecognizerStateBegan) {
        VBPromptAPIKeyInApp();
    }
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
        w.frame = CGRectMake(12.0, 128.0, 228.0, 96.0);
        w.windowLevel = UIWindowLevelAlert + 500.0;
        w.backgroundColor = UIColor.clearColor;
        w.rootViewController = [[UIViewController alloc] init];
        w.rootViewController.view.backgroundColor = UIColor.clearColor;

        UIButton *tBtn = [UIButton buttonWithType:UIButtonTypeCustom];
        tBtn.frame = CGRectMake(0, 0, 226.0, 30.0);
        tBtn.layer.cornerRadius = 15.0;
        tBtn.titleLabel.font = [UIFont boldSystemFontOfSize:11.5];
        [tBtn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
        [tBtn addTarget:[VBOverlayHelper shared] action:@selector(toggleEnabled) forControlEvents:UIControlEventTouchUpInside];
        UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:[VBOverlayHelper shared] action:@selector(handlePan:)];
        [tBtn addGestureRecognizer:pan];
        UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc] initWithTarget:[VBOverlayHelper shared] action:@selector(handleLongPress:)];
        lp.minimumPressDuration = 0.6;
        [tBtn addGestureRecognizer:lp];

        UIButton *mBtn = [UIButton buttonWithType:UIButtonTypeCustom];
        mBtn.frame = CGRectMake(0, 34.0, 58.0, 28.0);
        mBtn.layer.cornerRadius = 14.0;
        mBtn.titleLabel.font = [UIFont boldSystemFontOfSize:10.5];
        mBtn.backgroundColor = [UIColor colorWithWhite:0.15 alpha:0.85];
        [mBtn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
        [mBtn addTarget:[VBOverlayHelper shared] action:@selector(cycleMode) forControlEvents:UIControlEventTouchUpInside];

        UIButton *rBtn = [UIButton buttonWithType:UIButtonTypeCustom];
        rBtn.frame = CGRectMake(62.0, 34.0, 72.0, 28.0);
        rBtn.layer.cornerRadius = 14.0;
        rBtn.titleLabel.font = [UIFont boldSystemFontOfSize:10.5];
        rBtn.backgroundColor = [UIColor colorWithWhite:0.18 alpha:0.75];
        [rBtn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
        [rBtn setTitle:@"灌入 (无)" forState:UIControlStateNormal];
        [rBtn addTarget:[VBOverlayHelper shared] action:@selector(triggerReplay) forControlEvents:UIControlEventTouchUpInside];

        UIButton *ttsBtn = [UIButton buttonWithType:UIButtonTypeCustom];
        ttsBtn.frame = CGRectMake(138.0, 34.0, 42.0, 28.0);
        ttsBtn.layer.cornerRadius = 14.0;
        ttsBtn.titleLabel.font = [UIFont boldSystemFontOfSize:10.5];
        ttsBtn.backgroundColor = [UIColor colorWithRed:0.42 green:0.36 blue:0.90 alpha:0.92];
        [ttsBtn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
        [ttsBtn setTitle:@"打字" forState:UIControlStateNormal];
        [ttsBtn addTarget:[VBOverlayHelper shared] action:@selector(promptTTS) forControlEvents:UIControlEventTouchUpInside];

        UIButton *pBtn = [UIButton buttonWithType:UIButtonTypeCustom];
        pBtn.frame = CGRectMake(184.0, 34.0, 42.0, 28.0);
        pBtn.layer.cornerRadius = 14.0;
        pBtn.titleLabel.font = [UIFont boldSystemFontOfSize:10.5];
        pBtn.backgroundColor = [UIColor colorWithWhite:0.18 alpha:0.75];
        [pBtn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
        [pBtn setTitle:@"试听" forState:UIControlStateNormal];
        [pBtn addTarget:[VBOverlayHelper shared] action:@selector(previewClip) forControlEvents:UIControlEventTouchUpInside];

        UILabel *sub = [[UILabel alloc] initWithFrame:CGRectMake(0, 66.0, MIN(bounds.size.width - 24.0, 226.0), 26.0)];
        sub.backgroundColor = [UIColor colorWithWhite:0.06 alpha:0.70];
        sub.layer.cornerRadius = 8.0;
        sub.clipsToBounds = YES;
        sub.textColor = UIColor.whiteColor;
        sub.font = [UIFont systemFontOfSize:11.0];
        sub.numberOfLines = 1;
        sub.text = @" 等待语音...";

        [w.rootViewController.view addSubview:tBtn];
        [w.rootViewController.view addSubview:mBtn];
        [w.rootViewController.view addSubview:rBtn];
        [w.rootViewController.view addSubview:ttsBtn];
        [w.rootViewController.view addSubview:pBtn];
        [w.rootViewController.view addSubview:sub];
        gOverlayWin = w;
        gToggleBtn = tBtn;
        gModeBtn = mBtn;
        gReplayBtn = rBtn;
        gTTSBtn = ttsBtn;
        gPreviewBtn = pBtn;
        gSubtitleLabel = sub;
        VBUpdateOverlayUI();
    });
}

__attribute__((constructor))
static void VBInit(void) {
    @autoreleasepool {
        memset(gSlots, 0, sizeof(gSlots));
        VBRingBufferInit(&gUpRing, gUpStorage, kRingCapacity);
        VBRingBufferInit(&gDownRing, gDownStorage, kRingCapacity);
        gConfig = [VBConfig loadFromDisk];
        VBSyncAtomicConfig(gConfig);

        MSHookFunction((void *)AudioUnitSetProperty, (void *)VBHookAudioUnitSetProperty, (void **)&gOrigAudioUnitSetProperty);
        MSHookFunction((void *)AudioUnitRender, (void *)VBHookAudioUnitRender, (void **)&gOrigAudioUnitRender);
        MSHookFunction((void *)AudioOutputUnitStart, (void *)VBHookAudioOutputUnitStart, (void **)&gOrigAudioOutputUnitStart);
        MSHookFunction((void *)AudioOutputUnitStop, (void *)VBHookAudioOutputUnitStop, (void **)&gOrigAudioOutputUnitStop);
        MSHookFunction((void *)AudioComponentInstanceDispose, (void *)VBHookAudioComponentInstanceDispose, (void **)&gOrigAudioComponentInstanceDispose);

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
