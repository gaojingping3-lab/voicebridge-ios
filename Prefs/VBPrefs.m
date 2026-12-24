#import "VBPrefs.h"
#import <dlfcn.h>
#import <sys/stat.h>

NSString * const kVBPrefsChangedNotification = @"com.axs.voicebridge.prefschanged";
NSString * const kVBConfigFilePath = @"/var/mobile/Library/Preferences/com.axs.voicebridge.plist";
NSString * const kVBLogFilePath = @"/var/mobile/Library/Preferences/VoiceBridge/diagnostic.log";

static CFStringRef const kVBPrefsDomain = CFSTR("com.axs.voicebridge");
static CFStringRef const kVBPrefsConfigKey = CFSTR("config");

static NSString *VBExtractJBRootFromImagePath(void) {
    Dl_info info;
    memset(&info, 0, sizeof(info));
    if (dladdr((const void *)&VBExtractJBRootFromImagePath, &info) != 0 && info.dli_fname != NULL) {
        NSString *imgPath = [NSString stringWithUTF8String:info.dli_fname];
        NSArray<NSString *> *markers = @[ @"/Library/", @"/usr/lib/" ];
        for (NSString *m in markers) {
            NSRange r = [imgPath rangeOfString:m];
            if (r.location != NSNotFound && r.location > 0) {
                return [imgPath substringToIndex:r.location];
            }
        }
    }
    return @"";
}

static NSString *VBDetectJBRootPrefix(void) {
    static NSString *cachedPrefix = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        // 1. Derive directly from our own loaded binary path via dladdr (100% reliable on RootHide!)
        NSString *fromDladdr = VBExtractJBRootFromImagePath();
        if (fromDladdr.length > 0) {
            cachedPrefix = fromDladdr;
            return;
        }
        // 2. Fallback: look up jbroot symbol in global symbol table or libroothide.dylib
        const char *(*jbroot_fn)(const char *) = (const char *(*)(const char *))dlsym(RTLD_DEFAULT, "jbroot");
        if (!jbroot_fn) {
            void *handle = dlopen("/usr/lib/libroothide.dylib", RTLD_LAZY);
            if (!handle) handle = dlopen("@rpath/libroothide.dylib", RTLD_LAZY);
            if (handle) jbroot_fn = (const char *(*)(const char *))dlsym(handle, "jbroot");
        }
        if (jbroot_fn) {
            const char *resolved = jbroot_fn("/");
            if (resolved && resolved[0] != '\0') {
                NSString *s = [NSString stringWithUTF8String:resolved];
                while (s.length > 1 && [s hasSuffix:@"/"]) {
                    s = [s substringToIndex:s.length - 1];
                }
                if (![s isEqualToString:@"/"]) {
                    cachedPrefix = s;
                    return;
                }
            }
        }
        // 3. Fallback: standard rootless /var/jb
        if ([[NSFileManager defaultManager] fileExistsAtPath:@"/var/jb"]) {
            cachedPrefix = @"/var/jb";
            return;
        }
        cachedPrefix = @"";
    });
    return cachedPrefix ?: @"";
}

static NSString *VBResolveJBRoot(NSString *path) {
    NSString *prefix = VBDetectJBRootPrefix();
    if (prefix.length == 0) return path;
    if ([path hasPrefix:@"/"]) {
        return [prefix stringByAppendingString:path];
    }
    return [NSString stringWithFormat:@"%@/%@", prefix, path];
}

static NSArray<NSString *> *VBCandidatePlistPaths(void) {
    NSMutableArray<NSString *> *paths = [NSMutableArray array];
    NSString *jbPrefs = VBResolveJBRoot(kVBConfigFilePath);
    NSString *jbTmp = VBResolveJBRoot(@"/var/tmp/com.axs.voicebridge.plist");
    NSString *localApp = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/com.axs.voicebridge.plist"];
    NSArray<NSString *> *raw = @[ jbPrefs, jbTmp, kVBConfigFilePath, localApp ];
    for (NSString *p in raw) {
        if (p.length > 0 && ![paths containsObject:p]) {
            [paths addObject:p];
        }
    }
    return paths;
}

static NSString *VBDiagnosticLogPath(void) {
    return VBResolveJBRoot(kVBLogFilePath);
}

static void VBEnsureParentDir(NSString *filePath) {
    NSString *dir = [filePath stringByDeletingLastPathComponent];
    if (dir.length == 0) return;
    [[NSFileManager defaultManager] createDirectoryAtPath:dir
                              withIntermediateDirectories:YES
                                               attributes:@{NSFilePosixPermissions: @(0755)}
                                                    error:nil];
    chmod(dir.UTF8String, 0755);
}

@implementation VBConfig

+ (NSString *)resolvedJBRootPrefix {
    return VBDetectJBRootPrefix();
}

+ (instancetype)defaultConfig {
    VBConfig *cfg = [[VBConfig alloc] init];
    cfg.enabled = NO;
    cfg.showFloatingPill = YES;
    cfg.duckMicDuringPlayback = YES;
    cfg.muteOriginalUplink = YES;
    cfg.originalDownlinkMix = 0.15f;
    cfg.mode = VBModeTranslateZhToEn;
    cfg.silenceMs = 550;
    cfg.apiKey = @"";
    cfg.workspaceId = @"";
    cfg.region = @"cn-beijing";
    cfg.modelName = @"qwen3.8-omni-flash-realtime";
    cfg.voiceName = @"Tina";
    cfg.customWssUrl = @"";
    return cfg;
}

- (NSDictionary *)toDictionary {
    return @{
        @"enabled": @(self.enabled),
        @"showFloatingPill": @(self.showFloatingPill),
        @"duckMicDuringPlayback": @(self.duckMicDuringPlayback),
        @"muteOriginalUplink": @(self.muteOriginalUplink),
        @"originalDownlinkMix": @(self.originalDownlinkMix),
        @"mode": @(self.mode),
        @"silenceMs": @(self.silenceMs),
        @"apiKey": self.apiKey ?: @"",
        @"workspaceId": self.workspaceId ?: @"",
        @"region": self.region ?: @"cn-beijing",
        @"modelName": self.modelName ?: @"qwen3.8-omni-flash-realtime",
        @"voiceName": self.voiceName ?: @"Tina",
        @"customWssUrl": self.customWssUrl ?: @"",
        @"updatedAt": @([[NSDate date] timeIntervalSince1970]),
    };
}

- (void)applyDictionary:(NSDictionary *)d {
    if (![d isKindOfClass:[NSDictionary class]]) return;
    if (d[@"enabled"] != nil) self.enabled = [d[@"enabled"] boolValue];
    if (d[@"showFloatingPill"] != nil) self.showFloatingPill = [d[@"showFloatingPill"] boolValue];
    if (d[@"duckMicDuringPlayback"] != nil) self.duckMicDuringPlayback = [d[@"duckMicDuringPlayback"] boolValue];
    if (d[@"muteOriginalUplink"] != nil) self.muteOriginalUplink = [d[@"muteOriginalUplink"] boolValue];
    if (d[@"originalDownlinkMix"] != nil) self.originalDownlinkMix = [d[@"originalDownlinkMix"] floatValue];
    if (d[@"mode"] != nil) self.mode = [d[@"mode"] integerValue];
    if (d[@"silenceMs"] != nil) {
        NSInteger s = [d[@"silenceMs"] integerValue];
        self.silenceMs = MAX(250, MIN(2000, s));
    }
    if ([d[@"apiKey"] isKindOfClass:[NSString class]]) self.apiKey = d[@"apiKey"];
    if ([d[@"workspaceId"] isKindOfClass:[NSString class]]) self.workspaceId = d[@"workspaceId"];
    if ([d[@"region"] isKindOfClass:[NSString class]] && ((NSString *)d[@"region"]).length > 0) self.region = d[@"region"];
    if ([d[@"modelName"] isKindOfClass:[NSString class]] && ((NSString *)d[@"modelName"]).length > 0) self.modelName = d[@"modelName"];
    if ([d[@"voiceName"] isKindOfClass:[NSString class]] && ((NSString *)d[@"voiceName"]).length > 0) self.voiceName = d[@"voiceName"];
    if ([d[@"customWssUrl"] isKindOfClass:[NSString class]]) self.customWssUrl = d[@"customWssUrl"];
}

+ (instancetype)loadFromDisk {
    VBConfig *cfg = [VBConfig defaultConfig];

    NSMutableArray<NSDictionary *> *candidates = [NSMutableArray array];
    for (NSString *path in VBCandidatePlistPaths()) {
        NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:path];
        if ([d isKindOfClass:[NSDictionary class]] && d.count > 0) {
            [candidates addObject:d];
        }
    }

    CFPreferencesAppSynchronize(kVBPrefsDomain);
    id cfObj = CFBridgingRelease(CFPreferencesCopyAppValue(kVBPrefsConfigKey, kVBPrefsDomain));
    if ([cfObj isKindOfClass:[NSDictionary class]] && ((NSDictionary *)cfObj).count > 0) {
        [candidates addObject:(NSDictionary *)cfObj];
    }

    NSDictionary *best = nil;
    double bestTime = -1.0;
    for (NSDictionary *d in candidates) {
        double t = [d[@"updatedAt"] doubleValue];
        if (!best || t > bestTime) {
            best = d;
            bestTime = t;
        }
    }
    if (best) {
        [cfg applyDictionary:best];
    }
    // If newest record somehow lacks apiKey (e.g. toggled before sync), preserve non-empty apiKey from any readable store
    if (cfg.apiKey.length == 0) {
        for (NSDictionary *d in candidates) {
            NSString *k = d[@"apiKey"];
            if ([k isKindOfClass:[NSString class]] && k.length > 0) {
                cfg.apiKey = k;
                break;
            }
        }
    }
    return cfg;
}

- (BOOL)saveToDiskAndNotify:(BOOL)notify {
    NSDictionary *dict = [self toDictionary];
    BOOL anyOk = NO;

    for (NSString *path in VBCandidatePlistPaths()) {
        VBEnsureParentDir(path);
        if ([dict writeToFile:path atomically:YES]) {
            chmod(path.UTF8String, 0644);
            anyOk = YES;
        }
    }

    CFPreferencesSetAppValue(kVBPrefsConfigKey, (__bridge CFPropertyListRef)dict, kVBPrefsDomain);
    if (CFPreferencesAppSynchronize(kVBPrefsDomain)) {
        anyOk = YES;
    }

    if (anyOk && notify) {
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(),
            (__bridge CFStringRef)kVBPrefsChangedNotification,
            NULL,
            NULL,
            true
        );
    }
    return anyOk;
}

- (NSString *)resolvedWebSocketURL {
    NSString *custom = [self.customWssUrl stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (custom.length > 0) {
        return custom;
    }
    NSString *ws = [self.workspaceId stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSString *reg = (self.region.length > 0) ? self.region : @"cn-beijing";
    NSString *model = (self.modelName.length > 0) ? self.modelName : @"qwen3.8-omni-flash-realtime";
    if (ws.length > 0) {
        return [NSString stringWithFormat:@"wss://%@.%@.maas.aliyuncs.com/api-ws/v1/realtime?model=%@", ws, reg, model];
    }
    return [NSString stringWithFormat:@"wss://dashscope.aliyuncs.com/api-ws/v1/realtime?model=%@", model];
}

- (NSString *)resolvedASRWebSocketURL {
    NSString *ws = [self.workspaceId stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSString *reg = (self.region.length > 0) ? self.region : @"cn-beijing";
    if (ws.length > 0) {
        return [NSString stringWithFormat:@"wss://%@.%@.maas.aliyuncs.com/api-ws/v1/realtime?model=qwen3-asr-flash-realtime", ws, reg];
    }
    NSString *custom = [self.customWssUrl stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (custom.length > 0) {
        NSURL *u = [NSURL URLWithString:custom];
        if (u.host.length > 0) {
            return [NSString stringWithFormat:@"wss://%@/api-ws/v1/realtime?model=qwen3-asr-flash-realtime", u.host];
        }
    }
    if ([reg isEqualToString:@"ap-southeast-1"]) {
        return @"wss://dashscope-intl.aliyuncs.com/api-ws/v1/realtime?model=qwen3-asr-flash-realtime";
    }
    return @"wss://dashscope.aliyuncs.com/api-ws/v1/realtime?model=qwen3-asr-flash-realtime";
}

- (NSString *)uplinkInstructions {
    switch (self.mode) {
        case VBModeTranslateZhToJa:
            return @"Simultaneously translate everything the user says into natural spoken Japanese. Output ONLY Japanese. Never output Chinese, never answer questions, never comment, never explain.";
        case VBModeVoiceChange:
            return @"Repeat the exact spoken Chinese words verbatim with natural human intonation. Never answer questions, never chat, never add, omit, or change any word.";
        case VBModeBilingualZhEn:
        case VBModeTranslateZhToEn:
        default:
            return @"Simultaneously translate everything the user says into natural spoken English. Output ONLY English. Never output Chinese, never answer questions, never comment, never explain.";
    }
}

- (NSString *)downlinkInstructions {
    return @"Simultaneously translate everything the speaker says into natural spoken Simplified Chinese. Output ONLY Chinese. Never answer questions, never comment, never explain.";
}

+ (void)appendLog:(NSString *)message {
    if (!message.length) return;
    static NSDateFormatter *fmt = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        fmt = [[NSDateFormatter alloc] init];
        fmt.dateFormat = @"HH:mm:ss";
    });
    NSString *line = [NSString stringWithFormat:@"[%@] %@\n", [fmt stringFromDate:[NSDate date]], message];
    NSString *path = VBDiagnosticLogPath();
    VBEnsureParentDir(path);
    NSString *existing = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil] ?: @"";
    NSString *combined = [existing stringByAppendingString:line];
    if (combined.length > 16384) {
        combined = [combined substringFromIndex:(combined.length - 12288)];
    }
    if ([combined writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil]) {
        chmod(path.UTF8String, 0644);
    }
}

+ (NSString *)readRecentLog {
    NSString *path = VBDiagnosticLogPath();
    NSString *txt = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
    if (!txt.length) return @"暂无日志";
    if (txt.length > 4000) {
        return [txt substringFromIndex:txt.length - 4000];
    }
    return txt;
}

+ (void)clearLog {
    NSString *path = VBDiagnosticLogPath();
    [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
}

@end
