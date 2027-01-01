#import "VBRealtimeClient.h"
#import <Network/Network.h>

@interface VBRealtimeClient ()
@property (nonatomic, copy, readwrite) NSString *label;
@property (nonatomic, assign, readwrite) BOOL isConnected;
@property (nonatomic, strong, nullable) nw_connection_t conn;
@property (nonatomic, copy) NSString *activeKey;
@property (nonatomic, copy) NSString *activeURL;
@property (nonatomic, copy) NSString *activeVoice;
@property (nonatomic, assign) NSInteger activeMode;
@property (nonatomic, copy) NSString *activeInstructions;
@property (nonatomic, assign) NSUInteger generation;
@property (nonatomic, assign) NSUInteger retryDelay;
@property (nonatomic, assign) NSUInteger responseToken;
@property (nonatomic, strong, nullable) dispatch_source_t responseTimer;
@property (nonatomic, copy, nullable) NSString *responseID;
@property (nonatomic, copy, nullable) NSString *textEventID;
@property (nonatomic, copy, nullable) NSString *createEventID;
@property (nonatomic, strong) dispatch_queue_t netQueue;
@property (nonatomic, strong) NSMutableData *pendingPCM;
@property (nonatomic, strong) NSMutableArray<NSString *> *recentItemIDs;
@property (nonatomic, strong) NSMutableArray<NSDictionary *> *pendingTextQueue;
@property (nonatomic, assign) BOOL responseInFlight;
@property (nonatomic, assign) BOOL sessionConfigured;
@property (nonatomic, assign) BOOL intentionalClose;
@property (nonatomic, copy, nullable) NSString *lastServerError;
@property (nonatomic, copy, nullable) NSString *lastRawMsg;
@property (nonatomic, assign) int lastSendErrCode;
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
        _recentItemIDs = [NSMutableArray array];
        _pendingTextQueue = [NSMutableArray array];
        _responseInFlight = NO;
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
    NSString *key = [config.apiKey stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] ?: @"";
    NSString *urlStr = [[config resolvedWebSocketURL] copy] ?: @"";
    NSString *voice = [config.voiceName copy];
    if (!voice.length) voice = @"Tina";
    NSInteger mode = config.mode;
    NSString *prompt = [instructions copy] ?: @"";
    dispatch_async(self.netQueue, ^{
        if (!self.intentionalClose && (self.conn || self.retryDelay) &&
            [self.activeKey isEqualToString:key] && [self.activeURL isEqualToString:urlStr] &&
            [self.activeVoice isEqualToString:voice] && self.activeMode == mode &&
            [self.activeInstructions isEqualToString:prompt]) return;

        [self disconnectLocked];
        if (!key.length) {
            [self emitStatus:@"未填 API Key"];
            [VBConfig appendLog:[NSString stringWithFormat:@"[%@] 无法连接：未填写阿里云百炼 API Key", self.label]];
            return;
        }
        if (![NSURL URLWithString:urlStr].host.length) {
            [self emitStatus:@"URL 无效"];
            [VBConfig appendLog:[NSString stringWithFormat:@"[%@] WebSocket URL 无效: %@", self.label, urlStr]];
            return;
        }
        self.intentionalClose = NO;
        self.activeKey = key;
        self.activeURL = urlStr;
        self.activeVoice = voice;
        self.activeMode = mode;
        self.activeInstructions = prompt;
        [self startConnectionLocked];
    });
}

- (void)startConnectionLocked {
    NSUInteger generation = ++self.generation;
    self.lastServerError = nil;
    self.lastRawMsg = nil;
    self.lastSendErrCode = 0;
    self.sessionConfigured = NO;
    self.stage = @"握手阶段";
    NSString *urlStr = self.activeURL;
    NSURL *url = [NSURL URLWithString:urlStr];

    nw_parameters_t params = nw_parameters_create_secure_tcp(NW_PARAMETERS_DEFAULT_CONFIGURATION, NW_PARAMETERS_DEFAULT_CONFIGURATION);
    nw_protocol_options_t wsOpts = nw_ws_create_options(nw_ws_version_13);
    nw_ws_options_set_auto_reply_ping(wsOpts, true);
    nw_ws_options_set_maximum_message_size(wsOpts, 16 * 1024 * 1024);

    NSString *authVal = [NSString stringWithFormat:@"Bearer %@", self.activeKey];
    nw_ws_options_add_additional_header(wsOpts, "Authorization", authVal.UTF8String);

    nw_protocol_stack_t stack = nw_parameters_copy_default_protocol_stack(params);
    nw_protocol_stack_prepend_application_protocol(stack, wsOpts);

    nw_endpoint_t endpoint = nw_endpoint_create_url(urlStr.UTF8String);
    nw_connection_t conn = nw_connection_create(endpoint, params);
    self.conn = conn;
    nw_connection_set_queue(conn, self.netQueue);

    __weak VBRealtimeClient *weakSelf = self;
    nw_connection_set_state_changed_handler(conn, ^(nw_connection_state_t state, nw_error_t error) {
        __strong VBRealtimeClient *strongSelf = weakSelf;
        if (!strongSelf || strongSelf.generation != generation || strongSelf.intentionalClose) return;
        if (state == nw_connection_state_ready) {
            strongSelf.stage = @"等待session.created";
            [strongSelf emitStatus:@"初始化会话..."];
            [strongSelf receiveNextOnConnection:strongSelf.conn];
        } else if (state == nw_connection_state_failed || state == nw_connection_state_waiting) {
            int code = error ? nw_error_get_error_code(error) : 0;
            if (strongSelf.lastServerError.length == 0) {
                [strongSelf emitStatus:[NSString stringWithFormat:@"连接失败(%d)", code]];
                if (strongSelf.onTranscript) {
                    strongSelf.onTranscript(@"提示", [NSString stringWithFormat:@"[%@] err=%d", strongSelf.stage, code]);
                }
            }
            [VBConfig appendLog:[NSString stringWithFormat:@"[%@] NW连接失败 [%@] err=%d", strongSelf.label, strongSelf.stage, code]];
            [strongSelf reconnectLocked];
        } else if (state == nw_connection_state_cancelled) {
            [strongSelf reconnectLocked];
        }
    });

    [self emitStatus:@"连接中..."];
    [VBConfig appendLog:[NSString stringWithFormat:@"[%@] 正在连接 %@", self.label, url.host ?: urlStr]];
    nw_connection_start(conn);
}

- (void)disconnect {
    dispatch_async(self.netQueue, ^{ [self disconnectLocked]; });
}

- (void)disconnectLocked {
    self.intentionalClose = YES;
    self.retryDelay = 0;
    self.activeKey = nil;
    [self.pendingTextQueue removeAllObjects];
    [self closeConnectionLocked];
}

- (void)closeConnectionLocked {
    self.generation++;
    self.isConnected = NO;
    self.sessionConfigured = NO;
    nw_connection_t oldConn = self.conn;
    self.conn = nil;
    if (oldConn) nw_connection_cancel(oldConn);
    self.pendingPCM.length = 0;
    [self.recentItemIDs removeAllObjects];
    [self finishResponseLocked];
}

- (void)reconnectLocked {
    if (self.intentionalClose || !self.conn) return;
    [self closeConnectionLocked];
    NSUInteger generation = self.generation;
    self.retryDelay = self.retryDelay ? MIN(self.retryDelay * 2, 15) : 1;
    __weak VBRealtimeClient *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)self.retryDelay * NSEC_PER_SEC), self.netQueue, ^{
        VBRealtimeClient *client = weakSelf;
        if (!client || client.intentionalClose || client.generation != generation || client.conn) return;
        [client startConnectionLocked];
    });
}

- (void)scheduleKeepAlivePing:(nw_connection_t)conn {
    NSUInteger generation = self.generation;
    __weak VBRealtimeClient *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(15.0 * NSEC_PER_SEC)), self.netQueue, ^{
        __strong VBRealtimeClient *strongSelf = weakSelf;
        if (!strongSelf || strongSelf.intentionalClose || strongSelf.generation != generation) return;
        nw_protocol_metadata_t pingMeta = nw_ws_create_metadata(nw_ws_opcode_ping);
        nw_content_context_t ctx = nw_content_context_create("ws_ping");
        nw_content_context_set_metadata_for_protocol(ctx, pingMeta);
        nw_connection_send(conn, NULL, ctx, true, ^(nw_error_t sendErr) {
            if (strongSelf.generation != generation) return;
            if (sendErr) [strongSelf reconnectLocked];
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
    nw_content_context_t ctx = nw_content_context_create("ws_text");
    nw_content_context_set_metadata_for_protocol(ctx, wsMeta);
    dispatch_data_t dd = dispatch_data_create(data.bytes, data.length, NULL, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
    NSUInteger generation = self.generation, token = self.responseToken;
    BOOL responseFrame = [obj[@"type"] isEqual:@"conversation.item.create"] || [obj[@"type"] isEqual:@"response.create"];
    BOOL sessionFrame = [obj[@"type"] isEqual:@"session.update"];
    __weak VBRealtimeClient *weakSelf = self;
    nw_connection_send(conn, dd, ctx, true, ^(nw_error_t sendErr) {
        if (sendErr) {
            __strong VBRealtimeClient *strongSelf = weakSelf;
            if (!strongSelf || strongSelf.generation != generation) return;
            if (responseFrame && (!strongSelf.responseInFlight || strongSelf.responseToken != token)) return;
            int sc = nw_error_get_error_code(sendErr);
            strongSelf.lastSendErrCode = sc;
            [VBConfig appendLog:[NSString stringWithFormat:@"[%@] 发送帧失败 err=%d", strongSelf.label ?: @"VB", sc]];
            if (responseFrame || sessionFrame) [strongSelf reconnectLocked];
        }
    });
}

- (void)sendSessionUpdate {
    if (!self.conn || self.sessionConfigured) return;
    self.sessionConfigured = YES;
    self.stage = @"配置会话";
    NSString *voice = self.activeVoice;
    NSString *evtId = [NSString stringWithFormat:@"event_%lld", (long long)([[NSDate date] timeIntervalSince1970] * 1000.0)];
    NSDictionary *payload = @{
        @"event_id": evtId,
        @"type": @"session.update",
        @"session": @{
            @"modalities": @[ @"text", @"audio" ],
            @"instructions": self.activeInstructions ?: @"",
            @"temperature": @0.1,
            @"turn_detection": [NSNull null],
            @"audio": @{
                @"input": @{
                    @"format": @{
                        @"type": @"pcm",
                        @"sample_rate": @16000,
                        @"sample_format": @"s16le",
                        @"channels": @1,
                        @"packing": @"interleaved",
                        @"channel_layout": @"mono"
                    }
                },
                @"output": @{
                    @"voice": voice,
                    @"format": @{
                        @"type": @"pcm",
                        @"sample_rate": @24000
                    }
                }
            }
        }
    };
    [self sendJSON:payload];
}

- (void)sendPCM16k:(const int16_t *)samples count:(size_t)count {
    if (!samples || count == 0) return;
    NSData *chunk = [NSData dataWithBytes:samples length:count * sizeof(int16_t)];
    dispatch_async(self.netQueue, ^{
        if (!self.isConnected) return;
        [self.pendingPCM appendData:chunk];
        // Send in 40ms chunks (640 samples = 1280 bytes) for lower latency
        const NSUInteger kFrameBytes = 1280;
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

- (void)advanceQueueLocked {
    if (self.responseInFlight || !self.isConnected || !self.conn || !self.pendingTextQueue.count) return;
    NSDictionary *next = self.pendingTextQueue.firstObject;
    [self.pendingTextQueue removeObjectAtIndex:0];
    [self dispatchWrappedTextLocked:next[@"text"] isDownlink:[next[@"downlink"] boolValue]];
}

- (void)finishResponseLocked {
    if (!self.responseInFlight) return;
    self.responseInFlight = NO;
    if (self.responseTimer) dispatch_source_cancel(self.responseTimer);
    self.responseTimer = nil;
    self.responseID = nil;
    self.textEventID = nil;
    self.createEventID = nil;
    if (self.onResponseDone) self.onResponseDone();
    [self advanceQueueLocked];
}

- (void)startResponseTimerLocked {
    NSUInteger generation = self.generation, token = ++self.responseToken;
    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, self.netQueue);
    self.responseTimer = timer;
    __weak VBRealtimeClient *weakSelf = self;
    dispatch_source_set_event_handler(timer, ^{
        VBRealtimeClient *client = weakSelf;
        if (!client || client.generation != generation || client.responseToken != token || !client.responseInFlight) return;
        [VBConfig appendLog:[NSString stringWithFormat:@"[%@] 响应超时，重连后继续队列", client.label]];
        // Retire the socket so late deltas or done cannot affect the next sentence.
        [client reconnectLocked];
    });
    dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, 20LL * NSEC_PER_SEC), DISPATCH_TIME_FOREVER, 0);
    dispatch_resume(timer);
}

- (void)dispatchWrappedTextLocked:(NSString *)trimmed isDownlink:(BOOL)isDownlink {
    self.responseInFlight = YES;
    [self startResponseTimerLocked];
    NSInteger mode = self.activeMode;
    NSString *wrapped = nil;
    if (isDownlink) {
        wrapped = [NSString stringWithFormat:@"Translate the text inside the quotes into natural spoken Simplified Chinese ONLY. Never answer, never output English: 「%@」", trimmed];
    } else if (mode == VBModeTranslateZhToJa) {
        wrapped = [NSString stringWithFormat:@"Translate the text inside the quotes into natural spoken Japanese ONLY. Never answer, never output Chinese: 「%@」", trimmed];
    } else if (mode == VBModeVoiceChange) {
        wrapped = [NSString stringWithFormat:@"Read the exact Chinese text inside the quotes verbatim. Never answer, never add or change any word: 「%@」", trimmed];
    } else {
        wrapped = [NSString stringWithFormat:@"Translate the text inside the quotes into natural spoken English ONLY. Never answer, never output Chinese: 「%@」", trimmed];
    }
    long long ts = (long long)([[NSDate date] timeIntervalSince1970] * 1000.0);
    self.textEventID = [NSString stringWithFormat:@"evt_txt_%lld_%lu", ts, (unsigned long)self.responseToken];
    self.createEventID = [NSString stringWithFormat:@"evt_rsp_%lld_%lu", ts + 1, (unsigned long)self.responseToken];
    [self sendJSON:@{
        @"event_id": self.textEventID,
        @"type": @"conversation.item.create",
        @"item": @{
            @"type": @"message",
            @"role": @"user",
            @"content": @[
                @{
                    @"type": @"input_text",
                    @"text": wrapped
                }
            ]
        }
    }];
    [self sendJSON:@{
        @"event_id": self.createEventID,
        @"type": @"response.create"
    }];
}

- (void)sendTextForSpeech:(NSString *)text {
    [self sendTextForSpeech:text isDownlink:NO];
}

- (void)sendTextForSpeech:(NSString *)text isDownlink:(BOOL)isDownlink {
    NSString *trimmed = [text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (trimmed.length == 0) return;
    dispatch_async(self.netQueue, ^{
        if (!self.isConnected && !self.retryDelay) return;
        if (self.pendingTextQueue.count >= 5) {
            [self.pendingTextQueue removeObjectAtIndex:0];
        }
        [self.pendingTextQueue addObject:@{
            @"text": trimmed,
            @"downlink": @(isDownlink)
        }];
        [self advanceQueueLocked];
    });
}

- (void)receiveNextOnConnection:(nw_connection_t)conn {
    NSUInteger generation = self.generation;
    __weak VBRealtimeClient *weakSelf = self;
    nw_connection_receive_message(conn, ^(dispatch_data_t content, nw_content_context_t context, bool is_complete, nw_error_t error) {
        __strong VBRealtimeClient *strongSelf = weakSelf;
        if (!strongSelf || strongSelf.generation != generation || strongSelf.intentionalClose) return;

        NSData *rawData = content ? VBDataFromDispatchData(content) : nil;
        if (context) {
            nw_protocol_metadata_t meta = nw_content_context_copy_protocol_metadata(context, nw_protocol_copy_ws_definition());
            if (meta && nw_ws_metadata_get_opcode(meta) == nw_ws_opcode_close) {
                nw_ws_close_code_t cc = nw_ws_metadata_get_close_code(meta);
                NSString *reason = @"";
                if (rawData.length > 2) {
                    NSData *rData = [rawData subdataWithRange:NSMakeRange(2, rawData.length - 2)];
                    reason = [[NSString alloc] initWithData:rData encoding:NSUTF8StringEncoding] ?: @"";
                }
                if (strongSelf.lastServerError.length == 0) {
                    [strongSelf emitStatus:[NSString stringWithFormat:@"断开(%u)", (unsigned)cc]];
                    if (strongSelf.onTranscript) {
                        strongSelf.onTranscript(@"断开", [NSString stringWithFormat:@"[%@] close=%u %@", strongSelf.stage, (unsigned)cc, reason]);
                    }
                }
                [VBConfig appendLog:[NSString stringWithFormat:@"[%@] WS关闭 [%@] code=%u reason=%@", strongSelf.label, strongSelf.stage, (unsigned)cc, reason]];
                [strongSelf reconnectLocked];
                return;
            }
        }

        if (error) {
            int code = nw_error_get_error_code(error);
            if (strongSelf.lastServerError.length == 0) {
                [strongSelf emitStatus:[NSString stringWithFormat:@"断开(%d)", code]];
                if (strongSelf.onTranscript) {
                    strongSelf.onTranscript(@"提示", [NSString stringWithFormat:@"[%@] err=%d send=%d", strongSelf.stage, code, strongSelf.lastSendErrCode]);
                }
            }
            [VBConfig appendLog:[NSString stringWithFormat:@"[%@] 接收中断 [%@] err=%d send=%d last=%@", strongSelf.label, strongSelf.stage, code, strongSelf.lastSendErrCode, strongSelf.lastRawMsg ?: @""]];
            [strongSelf reconnectLocked];
            return;
        }

        if (is_complete && !content && (!context || nw_content_context_get_is_final(context))) {
            if (strongSelf.lastServerError.length == 0) {
                [strongSelf emitStatus:@"已断开"];
            }
            [strongSelf reconnectLocked];
            return;
        }

        if (rawData.length > 0) {
            NSString *text = [[NSString alloc] initWithData:rawData encoding:NSUTF8StringEncoding];
            if (text.length > 0) [strongSelf handleEventString:text];
        }
        if (strongSelf.generation == generation) [strongSelf receiveNextOnConnection:conn];
    });
}

- (void)handleEventString:(NSString *)jsonStr {
    NSData *data = [jsonStr dataUsingEncoding:NSUTF8StringEncoding];
    if (!data) return;
    NSDictionary *evt = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![evt isKindOfClass:[NSDictionary class]]) {
        self.lastRawMsg = jsonStr.length > 200 ? [jsonStr substringToIndex:200] : jsonStr;
        return;
    }
    NSString *type = [evt[@"type"] isKindOfClass:[NSString class]] ? evt[@"type"] : @"";
    if (![type isEqualToString:@"response.audio.delta"]) {
        self.lastRawMsg = jsonStr.length > 200 ? [jsonStr substringToIndex:200] : jsonStr;
    }

    if ([type hasPrefix:@"response."]) {
        if (!self.responseInFlight) return;
        NSDictionary *response = [evt[@"response"] isKindOfClass:[NSDictionary class]] ? evt[@"response"] : nil;
        NSString *rid = [evt[@"response_id"] isKindOfClass:[NSString class]] ? evt[@"response_id"] : response[@"id"];
        if ([rid isKindOfClass:[NSString class]] && rid.length) {
            if (self.responseID && ![self.responseID isEqualToString:rid]) return;
            self.responseID = rid;
        }
        dispatch_source_set_timer(self.responseTimer, dispatch_time(DISPATCH_TIME_NOW, 10LL * NSEC_PER_SEC), DISPATCH_TIME_FOREVER, 0);
    }

    if ([type isEqualToString:@"session.created"]) {
        [self sendSessionUpdate];
    } else if ([type isEqualToString:@"session.updated"]) {
        if (self.isConnected) return;
        self.isConnected = YES;
        self.retryDelay = 0;
        self.stage = @"已连接";
        [self emitStatus:@"已连接"];
        [self scheduleKeepAlivePing:self.conn];
        [VBConfig appendLog:[NSString stringWithFormat:@"[%@] 会话配置完成", self.label]];
        [self advanceQueueLocked];
    } else if ([type isEqualToString:@"conversation.item.created"]) {
        NSDictionary *item = [evt[@"item"] isKindOfClass:[NSDictionary class]] ? evt[@"item"] : nil;
        NSString *itemId = [item[@"id"] isKindOfClass:[NSString class]] ? item[@"id"] : nil;
        if (itemId.length > 0) {
            [self.recentItemIDs addObject:itemId];
        }
    } else if ([type isEqualToString:@"response.created"]) {
        if (self.onResponseStart) self.onResponseStart();
    } else if ([type isEqualToString:@"response.done"] || [type isEqualToString:@"response.cancelled"] ||
               [type isEqualToString:@"response.canceled"] || [type isEqualToString:@"response.failed"]) {
        if (self.recentItemIDs.count > 0 && self.isConnected && self.conn) {
            NSArray<NSString *> *toDelete = [self.recentItemIDs copy];
            [self.recentItemIDs removeAllObjects];
            long long ts = (long long)([[NSDate date] timeIntervalSince1970] * 1000.0);
            NSUInteger idx = 0;
            for (NSString *iid in toDelete) {
                [self sendJSON:@{
                    @"event_id": [NSString stringWithFormat:@"evt_del_%lld_%lu", ts, (unsigned long)idx++],
                    @"type": @"conversation.item.delete",
                    @"item_id": iid
                }];
            }
        }
        [self finishResponseLocked];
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
    } else if ([type isEqualToString:@"error"] || evt[@"error"] != nil || (type.length == 0 && evt[@"message"] != nil)) {
        NSDictionary *errObj = [evt[@"error"] isKindOfClass:[NSDictionary class]] ? evt[@"error"] : evt;
        NSString *msg = [errObj[@"message"] isKindOfClass:[NSString class]] ? errObj[@"message"] : jsonStr;
        NSString *errEvtId = [errObj[@"event_id"] isKindOfClass:[NSString class]] ? errObj[@"event_id"] : ([evt[@"event_id"] isKindOfClass:[NSString class]] ? evt[@"event_id"] : @"");
        if ([errEvtId hasPrefix:@"evt_del_"] || [msg containsString:@"item_not_found"] || [msg containsString:@"conversation.item.delete"]) {
            return;
        }
        if (([errEvtId hasPrefix:@"evt_txt_"] || [errEvtId hasPrefix:@"evt_rsp_"]) &&
            ![errEvtId isEqualToString:self.textEventID] && ![errEvtId isEqualToString:self.createEventID]) return;
        self.lastServerError = msg;
        [self emitStatus:@"API 报错"];
        if (self.onTranscript) {
            self.onTranscript(@"报错", msg);
        }
        [VBConfig appendLog:[NSString stringWithFormat:@"[%@] 服务端错误: %@", self.label, msg]];
        if (!self.isConnected || self.responseID || [errEvtId isEqualToString:self.textEventID]) {
            [self reconnectLocked];
        } else {
            [self finishResponseLocked];
        }
    }
}

@end
