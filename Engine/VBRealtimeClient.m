#import "VBRealtimeClient.h"
#import <Network/Network.h>

@interface VBRealtimeClient ()
@property (nonatomic, copy, readwrite) NSString *label;
@property (nonatomic, assign, readwrite) BOOL isConnected;
@property (nonatomic, strong, nullable) nw_connection_t conn;
@property (nonatomic, strong) VBConfig *activeConfig;
@property (nonatomic, copy) NSString *activeInstructions;
@property (nonatomic, strong) dispatch_queue_t netQueue;
@property (nonatomic, strong) NSMutableData *pendingPCM;
@property (nonatomic, assign) BOOL sessionConfigured;
@property (nonatomic, assign) BOOL intentionalClose;
@property (nonatomic, copy, nullable) NSString *lastServerError;
@property (nonatomic, copy) NSString *stage;
@end

static NSData *VBDataFromDispatchData(dispatch_data_t dd) {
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

@implementation VBRealtimeClient

- (instancetype)initWithLabel:(NSString *)label {
    self = [super init];
    if (self) {
        _label = [label copy];
        _netQueue = dispatch_queue_create("com.axs.voicebridge.nw", DISPATCH_QUEUE_SERIAL);
        _pendingPCM = [[NSMutableData alloc] initWithCapacity:8192];
        _stage = @"未连接";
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
    self.stage = @"握手阶段";

    NSString *urlStr = [config resolvedWebSocketURL];
    NSURL *url = [NSURL URLWithString:urlStr];
    if (!url) {
        [self emitStatus:@"URL 无效"];
        [VBConfig appendLog:[NSString stringWithFormat:@"[%@] WebSocket URL 无效: %@", self.label, urlStr]];
        return;
    }

    // Use Network.framework WebSocket (no buggy permessage-deflate compression extension!)
    nw_parameters_t params = nw_parameters_create_secure_tcp(NW_PARAMETERS_DEFAULT_CONFIGURATION, NW_PARAMETERS_DEFAULT_CONFIGURATION);
    nw_protocol_options_t wsOpts = nw_ws_create_options(nw_ws_version_13);
    nw_ws_options_set_auto_reply_ping(wsOpts, true);
    nw_ws_options_set_maximum_message_size(wsOpts, 16 * 1024 * 1024);

    NSString *authVal = [NSString stringWithFormat:@"Bearer %@", key];
    nw_ws_options_add_additional_header(wsOpts, "Authorization", authVal.UTF8String);
    NSString *ws = [config.workspaceId stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (ws.length > 0) {
        nw_ws_options_add_additional_header(wsOpts, "X-DashScope-WorkSpace", ws.UTF8String);
    }

    nw_protocol_stack_t stack = nw_parameters_copy_default_protocol_stack(params);
    nw_protocol_stack_prepend_application_protocol(stack, wsOpts);

    nw_endpoint_t endpoint = nw_endpoint_create_url(urlStr.UTF8String);
    nw_connection_t conn = nw_connection_create(endpoint, params);
    self.conn = conn;
    nw_connection_set_queue(conn, self.netQueue);

    __weak VBRealtimeClient *weakSelf = self;
    nw_connection_set_state_changed_handler(conn, ^(nw_connection_state_t state, nw_error_t error) {
        __strong VBRealtimeClient *strongSelf = weakSelf;
        if (!strongSelf || strongSelf.conn != conn || strongSelf.intentionalClose) return;
        if (state == nw_connection_state_ready) {
            strongSelf.stage = @"等待session.created";
            [strongSelf emitStatus:@"初始化会话..."];
            [strongSelf receiveNextOnConnection:conn];
        } else if (state == nw_connection_state_failed) {
            strongSelf.isConnected = NO;
            int code = error ? nw_error_get_error_code(error) : 0;
            if (strongSelf.lastServerError.length == 0) {
                [strongSelf emitStatus:[NSString stringWithFormat:@"连接失败(%d)", code]];
                if (strongSelf.onTranscript) {
                    strongSelf.onTranscript(@"提示", [NSString stringWithFormat:@"[%@] err=%d", strongSelf.stage, code]);
                }
            }
            [VBConfig appendLog:[NSString stringWithFormat:@"[%@] NW连接失败 [%@] err=%d", strongSelf.label, strongSelf.stage, code]];
        } else if (state == nw_connection_state_cancelled) {
            strongSelf.isConnected = NO;
        }
    });

    [self emitStatus:@"连接中..."];
    [VBConfig appendLog:[NSString stringWithFormat:@"[%@] 正在连接 %@", self.label, url.host ?: urlStr]];
    nw_connection_start(conn);
}

- (void)disconnect {
    self.intentionalClose = YES;
    self.isConnected = NO;
    self.sessionConfigured = NO;
    nw_connection_t oldConn = self.conn;
    self.conn = nil;
    if (oldConn) {
        nw_connection_cancel(oldConn);
    }
    dispatch_async(self.netQueue, ^{
        self.pendingPCM.length = 0;
    });
}

- (void)scheduleKeepAlivePing:(nw_connection_t)conn {
    __weak VBRealtimeClient *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(15.0 * NSEC_PER_SEC)), self.netQueue, ^{
        __strong VBRealtimeClient *strongSelf = weakSelf;
        if (!strongSelf || strongSelf.intentionalClose || strongSelf.conn != conn) return;
        nw_protocol_metadata_t pingMeta = nw_ws_create_metadata(nw_ws_opcode_ping);
        nw_content_context_t ctx = nw_content_context_create("ws_ping");
        nw_content_context_set_metadata_for_protocol(ctx, pingMeta);
        nw_connection_send(conn, NULL, ctx, true, ^(nw_error_t sendErr) {
            if (!sendErr) {
                [strongSelf scheduleKeepAlivePing:conn];
            }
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
    nw_content_context_t ctx = nw_content_context_create("ws_text");
    nw_content_context_set_metadata_for_protocol(ctx, wsMeta);
    dispatch_data_t dd = dispatch_data_create(data.bytes, data.length, self.netQueue, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
    nw_connection_send(conn, dd, ctx, true, ^(__unused nw_error_t sendErr) {
    });
}

- (void)sendSessionUpdate {
    if (!self.activeConfig || self.sessionConfigured) return;
    self.sessionConfigured = YES;
    self.stage = @"配置会话";
    NSString *voice = self.activeConfig.voiceName.length > 0 ? self.activeConfig.voiceName : @"Tina";
    NSInteger sil = MAX(250, MIN(2000, self.activeConfig.silenceMs));
    NSDictionary *payload = @{
        @"type": @"session.update",
        @"session": @{
            @"modalities": @[ @"text", @"audio" ],
            @"instructions": self.activeInstructions ?: @"",
            @"voice": voice,
            @"turn_detection": @{
                @"type": @"server_vad",
                @"silence_duration_ms": @(sil)
            }
        }
    };
    [self sendJSON:payload];
}

- (void)sendPCM16k:(const int16_t *)samples count:(size_t)count {
    if (!self.isConnected || !samples || count == 0) return;
    NSData *chunk = [NSData dataWithBytes:samples length:count * sizeof(int16_t)];
    dispatch_async(self.netQueue, ^{
        [self.pendingPCM appendData:chunk];
        // Send in 100ms chunks (1600 samples = 3200 bytes)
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

- (void)receiveNextOnConnection:(nw_connection_t)conn {
    __weak VBRealtimeClient *weakSelf = self;
    nw_connection_receive_message(conn, ^(dispatch_data_t content, nw_content_context_t context, bool is_complete, nw_error_t error) {
        __strong VBRealtimeClient *strongSelf = weakSelf;
        if (!strongSelf || strongSelf.conn != conn || strongSelf.intentionalClose) return;

        if (content) {
            NSData *data = VBDataFromDispatchData(content);
            if (data.length > 0) {
                NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
                if (text.length > 0) {
                    [strongSelf handleEventString:text];
                }
            }
        }

        if (context) {
            nw_protocol_metadata_t meta = nw_content_context_copy_protocol_metadata(context, nw_protocol_copy_ws_definition());
            if (meta && nw_ws_metadata_get_opcode(meta) == nw_ws_opcode_close) {
                nw_ws_close_code_t cc = nw_ws_metadata_get_close_code(meta);
                strongSelf.isConnected = NO;
                if (strongSelf.lastServerError.length == 0) {
                    [strongSelf emitStatus:[NSString stringWithFormat:@"断开(%u)", (unsigned)cc]];
                    if (strongSelf.onTranscript) {
                        strongSelf.onTranscript(@"断开", [NSString stringWithFormat:@"[%@] close=%u", strongSelf.stage, (unsigned)cc]);
                    }
                }
                return;
            }
        }

        if (error) {
            strongSelf.isConnected = NO;
            int code = nw_error_get_error_code(error);
            if (strongSelf.lastServerError.length == 0) {
                [strongSelf emitStatus:[NSString stringWithFormat:@"断开(%d)", code]];
                if (strongSelf.onTranscript) {
                    strongSelf.onTranscript(@"提示", [NSString stringWithFormat:@"[%@] err=%d", strongSelf.stage, code]);
                }
            }
            return;
        }

        if (is_complete && !content && !context) {
            strongSelf.isConnected = NO;
            if (strongSelf.lastServerError.length == 0) {
                [strongSelf emitStatus:@"已断开"];
            }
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
    NSString *type = evt[@"type"];
    if (![type isKindOfClass:[NSString class]]) return;

    if ([type isEqualToString:@"session.created"]) {
        [self sendSessionUpdate];
    } else if ([type isEqualToString:@"session.updated"]) {
        self.isConnected = YES;
        self.stage = @"已连接";
        [self emitStatus:@"已连接"];
        [self scheduleKeepAlivePing:self.conn];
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

@end
