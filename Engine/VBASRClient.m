#import "VBASRClient.h"
#import <Network/Network.h>

@interface VBASRClient ()
@property (nonatomic, copy, readwrite) NSString *label;
@property (nonatomic, assign, readwrite) BOOL isConnected;
@property (nonatomic, strong, nullable) nw_connection_t conn;
@property (nonatomic, copy, nullable) NSString *activeKey;
@property (nonatomic, copy) NSString *activeURL;
@property (nonatomic, assign) NSInteger silenceMs;
// Only netQueue writes generation; main and audio queues read it to reject stale work.
@property (atomic, assign) NSUInteger generation;
@property (nonatomic, assign) NSUInteger retryDelay;
@property (nonatomic, copy) NSString *language;
@property (nonatomic, strong) dispatch_queue_t netQueue;
@property (nonatomic, strong) NSMutableData *pendingPCM;
@property (nonatomic, assign) BOOL sessionConfigured;
@property (nonatomic, assign) BOOL intentionalClose;
@property (nonatomic, copy) NSString *stage;
@end

static NSData *VBASRDataFromDispatchData(dispatch_data_t dd) {
    if (!dd) return nil;
    NSMutableData *buf = [NSMutableData data];
    dispatch_data_apply(dd, ^bool(__unused dispatch_data_t region, __unused size_t offset, const void *buffer, size_t size) {
        if (buffer && size > 0) {
            [buf appendBytes:buffer length:size];
        }
        return true;
    });
    return buf;
}

@implementation VBASRClient

- (instancetype)initWithLabel:(NSString *)label {
    self = [super init];
    if (self) {
        _label = [label copy];
        _netQueue = dispatch_queue_create("com.axs.voicebridge.asr", DISPATCH_QUEUE_SERIAL);
        _pendingPCM = [[NSMutableData alloc] initWithCapacity:8192];
        _language = @"zh";
        _stage = @"未连接";
    }
    return self;
}

- (void)emitStatus:(NSString *)s {
    NSUInteger generation = self.generation;
    if (self.onStatusChange) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self.generation != generation) return;
            if (self.onStatusChange) self.onStatusChange(s);
        });
    }
}

- (void)connectWithConfig:(VBConfig *)config language:(NSString *)language {
    NSString *key = [[config.apiKey stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] copy];
    NSString *urlStr = [[config resolvedASRWebSocketURL] copy] ?: @"";
    NSString *lang = language.length ? [language copy] : @"zh";
    NSInteger sil = config.silenceMs;
    if (sil < 300 || sil > 1500) sil = 450;
    dispatch_async(self.netQueue, ^{
        if (!self.intentionalClose && (self.conn || self.retryDelay) &&
            [self.activeKey isEqualToString:key] && [self.activeURL isEqualToString:urlStr] &&
            [self.language isEqualToString:lang] && self.silenceMs == sil) return;

        [self disconnectLocked];
        if (key.length == 0) {
            [self emitStatus:@"未填 API Key"];
            return;
        }
        if (![NSURL URLWithString:urlStr].host.length) {
            [self emitStatus:@"ASR URL 无效"];
            [VBConfig appendLog:[NSString stringWithFormat:@"[%@] ASR URL 无效: %@", self.label, urlStr]];
            return;
        }
        self.intentionalClose = NO;
        self.activeKey = key;
        self.activeURL = urlStr;
        self.language = lang;
        self.silenceMs = sil;
        [self startConnectionLocked];
    });
}

- (void)startConnectionLocked {
    NSUInteger generation = ++self.generation;
    self.stage = @"握手阶段";
    NSString *urlStr = self.activeURL;
    NSURL *url = [NSURL URLWithString:urlStr];

    nw_parameters_t params = nw_parameters_create_secure_tcp(NW_PARAMETERS_DEFAULT_CONFIGURATION, NW_PARAMETERS_DEFAULT_CONFIGURATION);
    nw_protocol_options_t wsOpts = nw_ws_create_options(nw_ws_version_13);
    nw_ws_options_set_auto_reply_ping(wsOpts, true);
    nw_ws_options_set_maximum_message_size(wsOpts, 4 * 1024 * 1024);

    NSString *authVal = [NSString stringWithFormat:@"Bearer %@", self.activeKey];
    nw_ws_options_add_additional_header(wsOpts, "Authorization", authVal.UTF8String);
    nw_ws_options_add_additional_header(wsOpts, "OpenAI-Beta", "realtime=v1");

    nw_protocol_stack_t stack = nw_parameters_copy_default_protocol_stack(params);
    nw_protocol_stack_prepend_application_protocol(stack, wsOpts);

    nw_endpoint_t endpoint = nw_endpoint_create_url(urlStr.UTF8String);
    nw_connection_t conn = nw_connection_create(endpoint, params);
    self.conn = conn;
    nw_connection_set_queue(conn, self.netQueue);

    __weak VBASRClient *weakSelf = self;
    nw_connection_set_state_changed_handler(conn, ^(nw_connection_state_t state, nw_error_t error) {
        __strong VBASRClient *strongSelf = weakSelf;
        if (!strongSelf || strongSelf.generation != generation || strongSelf.intentionalClose) return;
        if (state == nw_connection_state_ready) {
            strongSelf.stage = @"等待session.created";
            [strongSelf emitStatus:@"识别初始化..."];
            [strongSelf receiveNextOnConnection:strongSelf.conn];
        } else if (state == nw_connection_state_failed || state == nw_connection_state_waiting) {
            int code = error ? nw_error_get_error_code(error) : 0;
            [VBConfig appendLog:[NSString stringWithFormat:@"[%@] ASR连接失败 [%@] err=%d", strongSelf.label, strongSelf.stage, code]];
            [strongSelf reconnectLockedWithStatus:[NSString stringWithFormat:@"识别断开(%d)", code]];
        } else if (state == nw_connection_state_cancelled) {
            [strongSelf reconnectLockedWithStatus:@"识别已断开"];
        }
    });

    [VBConfig appendLog:[NSString stringWithFormat:@"[%@] 正在连接 ASR (%@) %@", self.label, self.language, url.host ?: urlStr]];
    nw_connection_start(conn);
}

- (void)disconnect {
    dispatch_async(self.netQueue, ^{ [self disconnectLocked]; });
}

- (void)disconnectLocked {
    self.intentionalClose = YES;
    self.retryDelay = 0;
    self.activeKey = nil;
    [self closeConnectionLocked];
}

- (void)closeConnectionLocked {
    self.generation++;
    self.isConnected = NO;
    self.sessionConfigured = NO;
    self.stage = @"未连接";
    self.pendingPCM.length = 0;
    nw_connection_t oldConn = self.conn;
    self.conn = nil;
    if (oldConn) nw_connection_cancel(oldConn);
}

- (void)reconnectLockedWithStatus:(NSString *)status {
    if (self.intentionalClose || !self.conn) return;
    [self closeConnectionLocked];
    [self emitStatus:status];
    self.retryDelay = self.retryDelay ? MIN(self.retryDelay * 2, 15) : 1;
    NSUInteger generation = self.generation;
    __weak VBASRClient *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)self.retryDelay * NSEC_PER_SEC), self.netQueue, ^{
        VBASRClient *client = weakSelf;
        if (!client || client.generation != generation || client.intentionalClose || client.conn) return;
        [client startConnectionLocked];
    });
}

- (void)scheduleKeepAlivePing:(nw_connection_t)conn {
    NSUInteger generation = self.generation;
    __weak VBASRClient *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(15.0 * NSEC_PER_SEC)), self.netQueue, ^{
        __strong VBASRClient *strongSelf = weakSelf;
        if (!strongSelf || strongSelf.generation != generation || strongSelf.intentionalClose || strongSelf.conn != conn) return;
        nw_protocol_metadata_t pingMeta = nw_ws_create_metadata(nw_ws_opcode_ping);
        nw_content_context_t ctx = nw_content_context_create("ws_asr_ping");
        nw_content_context_set_metadata_for_protocol(ctx, pingMeta);
        nw_connection_send(conn, NULL, ctx, true, ^(nw_error_t sendErr) {
            if (strongSelf.generation != generation) return;
            if (sendErr) [strongSelf reconnectLockedWithStatus:@"识别心跳失败"];
            else [strongSelf scheduleKeepAlivePing:conn];
        });
    });
}

- (void)sendJSON:(NSDictionary *)obj {
    nw_connection_t conn = self.conn;
    if (!conn || !obj) return;
    NSError *err = nil;
    NSData *data = [NSJSONSerialization dataWithJSONObject:obj options:0 error:&err];
    if (!data || err) return;

    nw_protocol_metadata_t wsMeta = nw_ws_create_metadata(nw_ws_opcode_text);
    nw_content_context_t ctx = nw_content_context_create("ws_asr_text");
    nw_content_context_set_metadata_for_protocol(ctx, wsMeta);
    dispatch_data_t dd = dispatch_data_create(data.bytes, data.length, NULL, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
    NSUInteger generation = self.generation;
    __weak VBASRClient *weakSelf = self;
    nw_connection_send(conn, dd, ctx, true, ^(nw_error_t sendErr) {
        VBASRClient *client = weakSelf;
        if (!sendErr || !client || client.generation != generation) return;
        [client reconnectLockedWithStatus:@"识别发送失败"];
    });
}

- (void)sendSessionUpdate {
    if (!self.conn || self.sessionConfigured) return;
    self.sessionConfigured = YES;
    self.stage = @"配置ASR会话";
    NSInteger sil = self.silenceMs;
    NSString *evtId = [NSString stringWithFormat:@"asr_cfg_%lld", (long long)([[NSDate date] timeIntervalSince1970] * 1000.0)];
    NSDictionary *payload = @{
        @"event_id": evtId,
        @"type": @"session.update",
        @"session": @{
            @"modalities": @[ @"text" ],
            @"input_audio_format": @"pcm",
            @"sample_rate": @16000,
            @"input_audio_transcription": @{
                @"language": self.language ?: @"zh"
            },
            @"turn_detection": @{
                @"type": @"server_vad",
                @"threshold": @0.35,
                @"silence_duration_ms": @(sil)
            }
        }
    };
    [self sendJSON:payload];
}

- (void)sendPCM16k:(const int16_t *)samples count:(size_t)count {
    if (!samples || count == 0) return;
    NSUInteger generation = self.generation;
    NSData *chunk = [NSData dataWithBytes:samples length:count * sizeof(int16_t)];
    dispatch_async(self.netQueue, ^{
        if (self.generation != generation || !self.isConnected || !self.conn) return;
        [self.pendingPCM appendData:chunk];
        // Send in 100ms chunks (1600 samples = 3200 bytes) per official Qwen-ASR-Realtime guidance
        const NSUInteger kFrameBytes = 3200;
        while (self.pendingPCM.length >= kFrameBytes) {
            NSData *slice = [self.pendingPCM subdataWithRange:NSMakeRange(0, kFrameBytes)];
            [self.pendingPCM replaceBytesInRange:NSMakeRange(0, kFrameBytes) withBytes:NULL length:0];
            NSString *b64 = [slice base64EncodedStringWithOptions:0];
            [self sendJSON:@{
                @"event_id": [NSString stringWithFormat:@"asr_a_%lld", (long long)([[NSDate date] timeIntervalSince1970] * 1000.0)],
                @"type": @"input_audio_buffer.append",
                @"audio": b64
            }];
        }
    });
}

- (void)receiveNextOnConnection:(nw_connection_t)conn {
    NSUInteger generation = self.generation;
    __weak VBASRClient *weakSelf = self;
    nw_connection_receive_message(conn, ^(dispatch_data_t content, nw_content_context_t context, bool is_complete, nw_error_t error) {
        __strong VBASRClient *strongSelf = weakSelf;
        if (!strongSelf || strongSelf.generation != generation || strongSelf.conn != conn || strongSelf.intentionalClose) return;

        NSData *rawData = content ? VBASRDataFromDispatchData(content) : nil;
        if (rawData.length > 0) {
            NSString *text = [[NSString alloc] initWithData:rawData encoding:NSUTF8StringEncoding];
            if (text.length > 0) {
                [strongSelf handleEventString:text];
            }
        }
        if (strongSelf.generation != generation) return;

        if (context) {
            nw_protocol_metadata_t meta = nw_content_context_copy_protocol_metadata(context, nw_protocol_copy_ws_definition());
            if (meta && nw_ws_metadata_get_opcode(meta) == nw_ws_opcode_close) {
                nw_ws_close_code_t cc = nw_ws_metadata_get_close_code(meta);
                [VBConfig appendLog:[NSString stringWithFormat:@"[%@] ASR WS关闭 code=%u", strongSelf.label, (unsigned)cc]];
                [strongSelf reconnectLockedWithStatus:[NSString stringWithFormat:@"识别断开(%u)", (unsigned)cc]];
                return;
            }
        }

        if (error) {
            int code = nw_error_get_error_code(error);
            [VBConfig appendLog:[NSString stringWithFormat:@"[%@] ASR接收中断 err=%d", strongSelf.label, code]];
            [strongSelf reconnectLockedWithStatus:[NSString stringWithFormat:@"识别断开(%d)", code]];
            return;
        }

        if (is_complete && ((!content && !context) || (context && nw_content_context_get_is_final(context)))) {
            [strongSelf reconnectLockedWithStatus:@"识别已断开"];
            return;
        }

        [strongSelf receiveNextOnConnection:conn];
    });
}

- (void)handleEventString:(NSString *)jsonStr {
    NSData *data = [jsonStr dataUsingEncoding:NSUTF8StringEncoding];
    if (!data) return;
    NSDictionary *evt = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![evt isKindOfClass:[NSDictionary class]]) return;

    NSString *type = [evt[@"type"] isKindOfClass:[NSString class]] ? evt[@"type"] : @"";
    if ([type isEqualToString:@"session.created"]) {
        [self sendSessionUpdate];
    } else if ([type isEqualToString:@"session.updated"]) {
        if (self.isConnected) return;
        self.isConnected = YES;
        self.retryDelay = 0;
        self.stage = @"已连接";
        [self emitStatus:@"已连接"];
        [self scheduleKeepAlivePing:self.conn];
        [VBConfig appendLog:[NSString stringWithFormat:@"[%@] ASR会话就绪", self.label]];
    } else if ([type isEqualToString:@"conversation.item.input_audio_transcription.text"]) {
        NSString *t = [evt[@"text"] isKindOfClass:[NSString class]] ? evt[@"text"] : @"";
        NSString *stash = [evt[@"stash"] isKindOfClass:[NSString class]] ? evt[@"stash"] : @"";
        NSString *preview = [[t stringByAppendingString:stash] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (preview.length > 0 && self.onInterimText) {
            self.onInterimText(preview);
        }
    } else if ([type isEqualToString:@"conversation.item.input_audio_transcription.completed"]) {
        NSString *transcript = [evt[@"transcript"] isKindOfClass:[NSString class]] ? evt[@"transcript"] : @"";
        NSString *trimmed = [transcript stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (trimmed.length > 0 && [trimmed rangeOfCharacterFromSet:[NSCharacterSet alphanumericCharacterSet]].location != NSNotFound) {
            if (self.onFinalText) {
                self.onFinalText(trimmed);
            }
        }
    } else if ([type isEqualToString:@"error"] || [type isEqualToString:@"conversation.item.input_audio_transcription.failed"]) {
        NSDictionary *errObj = [evt[@"error"] isKindOfClass:[NSDictionary class]] ? evt[@"error"] : evt;
        NSString *msg = [errObj[@"message"] isKindOfClass:[NSString class]] ? errObj[@"message"] : jsonStr;
        [VBConfig appendLog:[NSString stringWithFormat:@"[%@] ASR错误: %@", self.label, msg]];
        // A failed utterance does not change transport or session readiness.
        if ([type isEqualToString:@"conversation.item.input_audio_transcription.failed"]) return;
        if (!self.isConnected) [self reconnectLockedWithStatus:@"识别初始化报错"];
        else [self emitStatus:@"识别报错"];
    }
}

@end
