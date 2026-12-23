#import "VBPrefs.h"
#import <notify.h>

NSString * const kVBPrefsChangedNotification = @"com.axs.voicebridge.prefschanged";
NSString * const kVBConfigFilePath = @"/var/mobile/Library/Preferences/com.axs.voicebridge.json";
NSString * const kVBLogFilePath = @"/var/mobile/Library/Preferences/com.axs.voicebridge.log";

static NSString *VBResolveWritablePath(NSString *fallback) {
    return fallback;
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
    };
}

- (void)applyDictionary:(NSDictionary *)d {
    if (![d isKindOfClass:[NSDictionary class]]) return;
    if (d[@"enabled"]) self.enabled = [d[@"enabled"] boolValue];
    if (d[@"showFloatingPill"]) self.showFloatingPill = [d[@"showFloatingPill"] boolValue];
    if (d[@"duckMicDuringPlayback"]) self.duckMicDuringPlayback = [d[@"duckMicDuringPlayback"] boolValue];
    if (d[@"muteOriginalUplink"]) self.muteOriginalUplink = [d[@"muteOriginalUplink"] boolValue];
    if (d[@"originalDownlinkMix"]) self.originalDownlinkMix = [d[@"originalDownlinkMix"] floatValue];
    if (d[@"mode"]) self.mode = [d[@"mode"] integerValue];
    if (d[@"silenceMs"]) {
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
    NSString *path = VBResolveWritablePath(kVBConfigFilePath);
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (data.length > 0) {
        id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if ([obj isKindOfClass:[NSDictionary class]]) {
            [cfg applyDictionary:(NSDictionary *)obj];
        }
    }
    return cfg;
}

- (void)saveToDiskAndNotify:(BOOL)notify {
    NSString *path = VBResolveWritablePath(kVBConfigFilePath);
    NSString *dir = [path stringByDeletingLastPathComponent];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    NSData *data = [NSJSONSerialization dataWithJSONObject:[self toDictionary] options:NSJSONWritingPrettyPrinted error:nil];
    if (data) {
        [data writeToFile:path atomically:YES];
    }
    if (notify) {
        notify_post([kVBPrefsChangedNotification UTF8String]);
    }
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
    NSString *path = VBResolveWritablePath(kVBLogFilePath);
    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
    if (!fh) {
        [line writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
        return;
    }
    @try {
        [fh seekToEndOfFile];
        [fh writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
        [fh closeFile];
    } @catch (__unused NSException *e) {
    }
}

+ (NSString *)readRecentLog {
    NSString *path = VBResolveWritablePath(kVBLogFilePath);
    NSString *txt = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
    if (!txt.length) return @"暂无日志";
    if (txt.length > 4000) {
        return [txt substringFromIndex:txt.length - 4000];
    }
    return txt;
}

+ (void)clearLog {
    NSString *path = VBResolveWritablePath(kVBLogFilePath);
    [@"" writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
}

@end
