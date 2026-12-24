#import <Foundation/Foundation.h>
#import "VBPrefs.h"

NS_ASSUME_NONNULL_BEGIN

@interface VBRealtimeClient : NSObject

@property (nonatomic, copy, readonly) NSString *label;
@property (nonatomic, assign, readonly) BOOL isConnected;
@property (nonatomic, copy, nullable) void (^onAudioPCM24k)(const int16_t *samples, size_t count);
@property (nonatomic, copy, nullable) void (^onTranscript)(NSString *role, NSString *text);
@property (nonatomic, copy, nullable) void (^onStatusChange)(NSString *status);
@property (nonatomic, copy, nullable) void (^onSpeechStart)(void);
@property (nonatomic, copy, nullable) void (^onResponseStart)(void);
@property (nonatomic, copy, nullable) void (^onResponseDone)(void);

- (instancetype)initWithLabel:(NSString *)label;
- (void)connectWithConfig:(VBConfig *)config instructions:(NSString *)instructions;
- (void)sendPCM16k:(const int16_t *)samples count:(size_t)count;
- (void)sendTextForSpeech:(NSString *)text;
- (void)sendTextForSpeech:(NSString *)text isDownlink:(BOOL)isDownlink;
- (void)disconnect;

@end

NS_ASSUME_NONNULL_END
