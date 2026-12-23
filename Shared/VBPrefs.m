#import "VBPrefs.h"
#import <dlfcn.h>
#import <sys/stat.h>

NSString * const kVBPrefsChangedNotification = @"com.axs.voicebridge.prefschanged";
NSString * const kVBConfigFilePath = @"/var/mobile/Library/Preferences/com.axs.voicebridge.plist";
NSString * const kVBLogFilePath = @"/var/mobile/Library/Preferences/VoiceBridge/diagnostic.log";

static CFStringRef const kVBPrefsDomain = CFSTR("com.axs.voicebridge");
static CFStringRef const kVBPrefsConfigKey = CFSTR("config");

static NSString *VBResolveJBRoot(NSString *path) {
    static const char *(*jbroot_fn)(const char *) = NULL;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        void *handle = dlopen("/usr/lib/libroothide.dylib", RTLD_LAZY);
        if (!handle) {
            handle = dlopen("@rpath/libroothide.dylib", RTLD_LAZY);
        }
        if (handle) {
            jbroot_fn = (const char *(*)(const char *))dlsym(handle, "jbroot");
        }
    });
    if (jbroot_fn) {
        const char *resolved = jbroot_fn(path.UTF8String);
        if (resolved && resolved[0] != '\0') {
            return [NSString stringWithUTF8String:resolved];
        }
    }
    if ([[NSFileManager defaultManager] fileExistsAtPath:@"/var/jb"]) {
        if ([path hasPrefix:@"/"]) {
            return [@"/var/jb" stringByAppendingString:path];
        }
        return [@"/var/jb/" stringByAppendingString:path];
    }
    return path;
}

static NSString *VBPrefsPlistPath(void) {
    return VBResolveJBRoot(kVBConfigFilePath);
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

    // 1. RootHide jbroot plist (proven cross-process storage on iOS 17 RootHide)
    NSDictionary *plistDict = [NSDictionary dictionaryWithContentsOfFile:VBPrefsPlistPath()];

    // 2. CFPreferences via cfprefsd XPC (fallback & sync layer for sandboxed processes)
    CFPreferencesAppSynchronize(kVBPrefsDomain);
    id cfObj = CFBridgingRelease(CFPreferencesCopyAppValue(kVBPrefsConfigKey, kVBPrefsDomain));
    NSDictionary *cfDict = [cfObj isKindOfClass:[NSDictionary class]] ? (NSDictionary *)cfObj : nil;

    NSDictionary *chosen = nil;
    if (plistDict && cfDict) {
        double tPlist = [plistDict[@"updatedAt"] doubleValue];
        double tCF = [cfDict[@"updatedAt"] doubleValue];
        chosen = (tCF > tPlist) ? cfDict : plistDict;
    } else if (plistDict) {
        chosen = plistDict;
    } else if (cfDict) {
        chosen = cfDict;
    }

    if (chosen) {
        [cfg applyDictionary:chosen];
    }
    return cfg;
}

- (BOOL)saveToDiskAndNotify:(BOOL)notify {
    NSDictionary *dict = [self toDictionary];

    // 1. Write to jbroot plist with 0644 permissions
    NSString *path = VBPrefsPlistPath();
    VBEnsureParentDir(path);
    BOOL plistOk = [dict writeToFile:path atomically:YES];
    if (plistOk) {
        chmod(path.UTF8String, 0644);
    }

    // 2. Mirror to CFPreferences (cfprefsd XPC)
    CFPreferencesSetAppValue(kVBPrefsConfigKey, (__bridge CFPropertyListRef)dict, kVBPrefsDomain);
    BOOL cfOk = CFPreferencesAppSynchronize(kVBPrefsDomain) ? YES : NO;

    BOOL ok = (plistOk || cfOk);
    if (ok && notify) {
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(),
            (__bridge CFStringRef)kVBPrefsChangedNotification,
            NULL,
            NULL,
            true
        );
    }
    return ok;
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

- (NSString *)uplinkInstructions {
    switch (self.mode) {
        case VBModeTranslateZhToJa:
            return @"You are a strict real-time simultaneous interpreter. Translate every spoken Chinese sentence directly into natural, spoken Japanese. Output ONLY the Japanese translation. Never answer questions, never explain, never add filler.";
        case VBModeVoiceChange:
            return @"You are a real-time voice changer. Repeat the exact spoken Chinese words verbatim with natural human intonation and emotion. Never answer questions, never translate, never add or omit words.";
        case VBModeBilingualZhEn:
        case VBModeTranslateZhToEn:
        default:
            return @"You are a strict real-time simultaneous interpreter. Translate every spoken Chinese sentence directly into natural, spoken conversational English. Output ONLY the English translation. Never answer questions, never explain, never add filler.";
    }
}

- (NSString *)downlinkInstructions {
    return @"You are a strict real-time simultaneous interpreter. Translate every spoken English sentence directly into natural, spoken Simplified Chinese. Output ONLY the Chinese translation. Never answer questions, never explain, never add filler.";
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
