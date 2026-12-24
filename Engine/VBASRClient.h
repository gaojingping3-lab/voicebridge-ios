#import <Foundation/Foundation.h>
#import "VBPrefs.h"

NS_ASSUME_NONNULL_BEGIN

@interface VBASRClient : NSObject

@property (nonatomic, copy, readonly) NSString *label;
@property (nonatomic, assign, readonly) BOOL isConnected;
@property (nonatomic, copy, nullable) void (^onInterimText)(NSString *text);
@property (nonatomic, copy, nullable) void (^onFinalText)(NSString *text);
@property (nonatomic, copy, nullable) void (^onStatusChange)(NSString *status);

- (instancetype)initWithLabel:(NSString *)label;
- (void)connectWithConfig:(VBConfig *)config language:(NSString *)language;
- (void)sendPCM16k:(const int16_t *)samples count:(size_t)count;
- (void)disconnect;

@end

NS_ASSUME_NONNULL_END
