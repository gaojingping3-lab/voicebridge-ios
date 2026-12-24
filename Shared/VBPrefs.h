#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, VBWorkMode) {
    VBModeTranslateZhToEn = 0, // 单向: 我说中文 -> 对方听英文
    VBModeTranslateZhToJa = 1, // 单向: 我说中文 -> 对方听日文
    VBModeVoiceChange     = 2, // AI真人变声: 我说中文 -> 换音色说中文
    VBModeBilingualZhEn   = 3, // 双向: 中 <-> 英 同声传译
};

extern NSString * const kVBPrefsChangedNotification;
extern NSString * const kVBConfigFilePath;
extern NSString * const kVBLogFilePath;

@interface VBConfig : NSObject

@property (nonatomic, assign) BOOL enabled;
@property (nonatomic, assign) BOOL showFloatingPill;
@property (nonatomic, assign) BOOL duckMicDuringPlayback; // 外放防回声: 播译音时压低麦克风输入
@property (nonatomic, assign) BOOL muteOriginalUplink;    // 开启时完全屏蔽原始麦克风中文声
@property (nonatomic, assign) float originalDownlinkMix;  // 双向模式保留对方原声音量 (0.0~0.5)
@property (nonatomic, assign) NSInteger mode;             // VBWorkMode
@property (nonatomic, assign) NSInteger silenceMs;        // VAD 停顿检测 ms (默认 550)

@property (nonatomic, copy) NSString *apiKey;
@property (nonatomic, copy) NSString *workspaceId;        // 阿里云百炼业务空间ID
@property (nonatomic, copy) NSString *region;             // cn-beijing / ap-southeast-1
@property (nonatomic, copy) NSString *modelName;          // qwen3.8-omni-flash-realtime
@property (nonatomic, copy) NSString *voiceName;          // Tina / Ethan / longanlingxin 等
@property (nonatomic, copy) NSString *customWssUrl;       // 可选: 自定义完整 wss:// 地址

+ (instancetype)defaultConfig;
+ (instancetype)loadFromDisk;
- (BOOL)saveToDiskAndNotify:(BOOL)notify;
+ (NSString *)resolvedJBRootPrefix;
- (NSString *)resolvedWebSocketURL;
- (NSString *)resolvedASRWebSocketURL;
- (NSString *)uplinkInstructions;
- (NSString *)downlinkInstructions;

+ (void)appendLog:(NSString *)message;
+ (NSString *)readRecentLog;
+ (void)clearLog;

@end

NS_ASSUME_NONNULL_END
