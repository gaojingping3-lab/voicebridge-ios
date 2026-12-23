#import "VBRealtimeClient.h"

@interface VBRealtimeClient () <NSURLSessionWebSocketDelegate>
@property (nonatomic, copy, readwrite) NSString *label;
@property (nonatomic, assign, readwrite) BOOL isConnected;
@property (nonatomic, strong, nullable) NSURLSession *session;
@property (nonatomic, strong, nullable) NSURLSessionWebSocketTask *wsTask;
@property (nonatomic, strong) VBConfig *activeConfig;
@property (nonatomic, copy) NSString *activeInstructions;
@property (nonatomic, strong) dispatch_queue_t sendQueue;
@property (nonatomic, strong) NSMutableData *pendingPCM;
@property (nonatomic, assign) BOOL sessionConfigured;
@property (nonatomic, assign) BOOL intentionalClose;
@property (nonatomic, copy, nullable) NSString *lastServerError;
@end

@implementation VBRealtimeClient

- (instancetype)initWithLabel:(NSString *)label {
    self = [super init];
    if (self) {
        _label = [label copy];
        _sendQueue = dispatch_queue_create("com.axs.voicebridge.ws", DISPATCH_QUEUE_SERIAL);
        _pendingPCM = [[NSMutableData alloc] initWithCapacity:8192];
    }
    return self;
}

- (void)emitStatus:(NSString *)s {
    if (self.onStatusChange) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self.onStatusChange) self.onStatusChange(s);
        });
    }
}

- (void)connectWithConfig:(VBConfig *)config instructions:(NSString *)instructions {
    [self disconnect];
    NSString *key = [config.apiKey stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (key.length == 0) {
        [self emitStatus:@"未填 API Key"];
        [VBConfig appendLog:[NSString stringWithFormat:@"[%@] 无法连接：未填写阿里云百炼 API Key", self.label]];
        return;
    }

    self.intentionalClose = NO;
    self.lastServerError = nil;
    self.activeConfig = config;
    self.activeInstructions = instructions ?: @"";
    self.sessionConfigured = NO;

    NSString *urlStr = [config resolvedWebSocketURL];
    NSURL *url = [NSURL URLWithString:urlStr];
    if (!url) {
        [self emitStatus:@"URL 无效"];
        [VBConfig appendLog:[NSString stringWithFormat:@"[%@] WebSocket URL 无效: %@", self.label, urlStr]];
        return;
    }

    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    [req setValue:[NSString stringWithFormat:@"Bearer %@", key] forHTTPHeaderField:@"Authorization"];
    req.timeoutInterval = 15.0;

    NSURLSessionConfiguration *sc = [NSURLSessionConfiguration defaultSessionConfiguration];
    sc.waitsForConnectivity = NO;
    self.session = [NSURLSession sessionWithConfiguration:sc delegate:self delegateQueue:nil];
    self.wsTask = [self.session webSocketTaskWithRequest:req];
    [self emitStatus:@"连接中..."];
    [VBConfig appendLog:[NSString stringWithFormat:@"[%@] 正在连接 %@", self.label, url.host]];
    [self.wsTask resume];
    [self receiveNextMessage];
}

- (void)disconnect {
    self.intentionalClose = YES;
    self.isConnected = NO;
    self.sessionConfigured = NO;
    if (self.wsTask) {
        [self.wsTask cancelWithCloseCode:NSURLSessionWebSocketCloseCodeNormalClosure reason:nil];
        self.wsTask = nil;
    }
    if (self.session) {
        [self.session invalidateAndCancel];
        self.session = nil;
    }
    dispatch_async(self.sendQueue, ^{
        self.pendingPCM.length = 0;
    });
}

- (void)sendJSON:(NSDictionary *)obj {
    if (!self.wsTask || !obj) return;
    NSError *err = nil;
    NSData *data = [NSJSONSerialization dataWithJSONObject:obj options:0 error:&err];
    if (!data || err) return;
    NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (!text) return;
    NSURLSessionWebSocketMessage *msg = [[NSURLSessionWebSocketMessage alloc] initWithString:text];
    [self.wsTask sendMessage:msg completionHandler:^(__unused NSError * _Nullable sendErr) {
    }];
}

- (void)sendSessionUpdate {
    if (!self.activeConfig || self.sessionConfigured) return;
    self.sessionConfigured = YES;
    NSString *voice = self.activeConfig.voiceName.length > 0 ? self.activeConfig.voiceName : @"Tina";
    NSInteger sil = MAX(250, MIN(2000, self.activeConfig.silenceMs));
    NSString *eid = [NSString stringWithFormat:@"evt_%lld", (long long)([[NSDate date] timeIntervalSince1970] * 1000.0)];
    // Exact official Qwen3.8-Omni-Flash-Realtime session.update schema (defaults: 16kHz PCM in / 24kHz PCM out)
    NSDictionary *payload = @{
        @"event_id": eid,
        @"type": @"session.update",
        @"session": @{
            @"modalities": @[ @"text", @"audio" ],
            @"instructions": self.activeInstructions ?: @"",
            @"voice": voice,
            @"turn_detection": @{
                @"type": @"server_vad",
                @"threshold": @0.5,
                @"silence_duration_ms": @(sil)
            }
        }
    };
    [self sendJSON:payload];
}

- (void)sendPCM16k:(const int16_t *)samples count:(size_t)count {
    if (!self.isConnected || !samples || count == 0) return;
    NSData *chunk = [NSData dataWithBytes:samples length:count * sizeof(int16_t)];
    dispatch_async(self.sendQueue, ^{
        [self.pendingPCM appendData:chunk];
        // Send in 100ms chunks (1600 samples = 3200 bytes) to keep WebSocket frames efficient
        const NSUInteger kFrameBytes = 3200;
        while (self.pendingPCM.length >= kFrameBytes) {
            NSData *slice = [self.pendingPCM subdataWithRange:NSMakeRange(0, kFrameBytes)];
            [self.pendingPCM replaceBytesInRange:NSMakeRange(0, kFrameBytes) withBytes:NULL length:0];
            NSString *b64 = [slice base64EncodedStringWithOptions:0];
            [self sendJSON:@{
                @"type": @"input_audio_buffer.append",
                @"audio": b64
            }];
        }
    });
}

- (void)reportConnectionError:(NSError *)error response:(NSURLResponse *)response {
    if (self.intentionalClose) return;
    self.isConnected = NO;
    // Preserve explicit server JSON error if we already received one before socket close
    if (self.lastServerError.length > 0) {
        [self emitStatus:@"API 报错"];
        return;
    }
    NSInteger httpCode = 0;
    if ([response isKindOfClass:[NSHTTPURLResponse class]]) {
        httpCode = ((NSHTTPURLResponse *)response).statusCode;
    }
    if (httpCode == 401) {
        [self emitStatus:@"密钥错误(401)"];
        [VBConfig appendLog:[NSString stringWithFormat:@"[%@] 认证失败 HTTP 401：API Key 错误或已失效", self.label]];
    } else if (httpCode == 403) {
        [self emitStatus:@"无权限(403)"];
        [VBConfig appendLog:[NSString stringWithFormat:@"[%@] 拒绝访问 HTTP 403：无权访问模型或账户余额不足", self.label]];
    } else if (httpCode >= 400) {
        [self emitStatus:[NSString stringWithFormat:@"错误(%ld)", (long)httpCode]];
        [VBConfig appendLog:[NSString stringWithFormat:@"[%@] 握手失败 HTTP %ld: %@", self.label, (long)httpCode, error.localizedDescription ?: @""]];
    } else {
        // HTTP 101 means WebSocket handshake succeeded; disconnect happened afterward
        [self emitStatus:@"连接已断开"];
        if (self.onTranscript && error.localizedDescription.length > 0) {
            self.onTranscript(@"提示", error.localizedDescription);
        }
        [VBConfig appendLog:[NSString stringWithFormat:@"[%@] 连接断开: %@", self.label, error.localizedDescription ?: @"服务端关闭"]];
    }
}

- (void)receiveNextMessage {
    __weak VBRealtimeClient *weakSelf = self;
    NSURLSessionWebSocketTask *task = self.wsTask;
    if (!task) return;
    [task receiveMessageWithCompletionHandler:^(NSURLSessionWebSocketMessage * _Nullable message, NSError * _Nullable error) {
        __strong VBRealtimeClient *strongSelf = weakSelf;
        if (!strongSelf) return;
        if (error) {
            [strongSelf reportConnectionError:error response:task.response];
            return;
        }
        if (message.type == NSURLSessionWebSocketMessageTypeString && message.string.length > 0) {
            [strongSelf handleEventString:message.string];
        }
        if (strongSelf.wsTask == task && !strongSelf.intentionalClose) {
            [strongSelf receiveNextMessage];
        }
    }];
}

- (void)handleEventString:(NSString *)jsonStr {
    NSData *data = [jsonStr dataUsingEncoding:NSUTF8StringEncoding];
    if (!data) return;
    NSDictionary *evt = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![evt isKindOfClass:[NSDictionary class]]) return;
    NSString *type = evt[@"type"];
    if (![type isKindOfClass:[NSString class]]) return;

    if ([type isEqualToString:@"session.created"]) {
        [self sendSessionUpdate];
    } else if ([type isEqualToString:@"session.updated"]) {
        self.isConnected = YES;
        [self emitStatus:@"已连接"];
        [VBConfig appendLog:[NSString stringWithFormat:@"[%@] 会话配置完成", self.label]];
    } else if ([type isEqualToString:@"input_audio_buffer.speech_started"]) {
        if (self.onSpeechStart) self.onSpeechStart();
    } else if ([type isEqualToString:@"response.audio.delta"]) {
        NSString *b64 = evt[@"delta"];
        if ([b64 isKindOfClass:[NSString class]] && b64.length > 0) {
            NSData *pcm = [[NSData alloc] initWithBase64EncodedString:b64 options:NSDataBase64DecodingIgnoreUnknownCharacters];
            if (pcm.length >= 2 && self.onAudioPCM24k) {
                self.onAudioPCM24k((const int16_t *)pcm.bytes, pcm.length / 2);
            }
        }
    } else if ([type isEqualToString:@"response.audio_transcript.done"]) {
        NSString *text = evt[@"transcript"];
        if ([text isKindOfClass:[NSString class]] && text.length > 0 && self.onTranscript) {
            self.onTranscript(self.label, text);
        }
    } else if ([type isEqualToString:@"error"]) {
        NSDictionary *errObj = evt[@"error"];
        NSString *msg = [errObj isKindOfClass:[NSDictionary class]] ? (errObj[@"message"] ?: @"未知错误") : @"错误";
        self.lastServerError = msg;
        [self emitStatus:@"API 报错"];
        if (self.onTranscript) {
            self.onTranscript(@"报错", msg);
        }
        [VBConfig appendLog:[NSString stringWithFormat:@"[%@] 服务端错误: %@", self.label, msg]];
    }
}

#pragma mark - NSURLSessionWebSocketDelegate

- (void)URLSession:(NSURLSession *)session webSocketTask:(NSURLSessionWebSocketTask *)webSocketTask didOpenWithProtocol:(NSString *)protocol {
    [self emitStatus:@"初始化会话..."];
    // Wait for session.created before sending session.update (per Bailian Qwen3.8 spec)
}

- (void)URLSession:(NSURLSession *)session webSocketTask:(NSURLSessionWebSocketTask *)webSocketTask didCloseWithCode:(NSURLSessionWebSocketCloseCode)closeCode reason:(NSData *)reason {
    self.isConnected = NO;
    if (self.intentionalClose) return;
    NSString *r = reason.length > 0 ? [[NSString alloc] initWithData:reason encoding:NSUTF8StringEncoding] : @"";
    if (self.lastServerError.length == 0) {
        [self emitStatus:@"已断开"];
        if (r.length > 0 && self.onTranscript) {
            self.onTranscript(@"断开", r);
        }
    }
    [VBConfig appendLog:[NSString stringWithFormat:@"[%@] WebSocket 已关闭 code=%ld %@", self.label, (long)closeCode, r ?: @""]];
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
    if (error && !self.intentionalClose) {
        [self reportConnectionError:error response:task.response];
    }
}

@end
