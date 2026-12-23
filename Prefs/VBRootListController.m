#import <UIKit/UIKit.h>
#import <Network/Network.h>
#import <Preferences/PSListController.h>
#import <Preferences/PSSpecifier.h>
#import "VBPrefs.h"

@interface PSSpecifier (VBPrivate)
- (void)setValues:(NSArray *)values titles:(NSArray *)titles;
@end

static NSData *VBVerifierDataFromDispatchData(dispatch_data_t dd) {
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

#pragma mark - Live API Key Verifier (Network.framework WebSocket)

@interface VBKeyVerifier : NSObject
@property (nonatomic, strong, nullable) nw_connection_t conn;
@property (nonatomic, strong) dispatch_queue_t netQueue;
@property (nonatomic, copy, nullable) void (^completion)(BOOL ok, NSString *title, NSString *detail);
@property (nonatomic, assign) BOOL finished;
@property (nonatomic, copy) NSString *modelName;
@property (nonatomic, copy) NSString *stage;
@property (nonatomic, copy) NSString *targetHost;
@property (nonatomic, copy, nullable) NSString *lastRawMsg;
@property (nonatomic, assign) int lastSendErrCode;
@property (nonatomic, assign) NSInteger msgCount;
- (void)verifyConfig:(VBConfig *)config completion:(void (^)(BOOL ok, NSString *title, NSString *detail))completion;
- (void)cancel;
@end

@implementation VBKeyVerifier

- (instancetype)init {
    self = [super init];
    if (self) {
        _netQueue = dispatch_queue_create("com.axs.voicebridge.verify", DISPATCH_QUEUE_SERIAL);
    }
    return self;
}

- (void)finishWithOK:(BOOL)ok title:(NSString *)title detail:(NSString *)detail {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.finished) return;
        self.finished = YES;
        [self cleanupConn];
        void (^cb)(BOOL, NSString *, NSString *) = self.completion;
        self.completion = nil;
        if (cb) cb(ok, title, detail);
    });
}

- (void)cleanupConn {
    nw_connection_t old = self.conn;
    self.conn = nil;
    if (old) {
        nw_connection_cancel(old);
    }
}

- (void)cancel {
    self.finished = YES;
    self.completion = nil;
    [self cleanupConn];
}

- (void)verifyConfig:(VBConfig *)config completion:(void (^)(BOOL ok, NSString *title, NSString *detail))completion {
    self.finished = NO;
    self.completion = completion;
    self.modelName = config.modelName.length > 0 ? config.modelName : @"qwen3.8-omni-flash-realtime";
    self.stage = @"1.握手阶段";
    self.lastRawMsg = nil;
    self.lastSendErrCode = 0;
    self.msgCount = 0;

    NSString *key = [config.apiKey stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (key.length == 0) {
        [self finishWithOK:NO title:@"未填写 API Key" detail:@"请先点击上方「设置 API Key」粘贴你的阿里云百炼密钥。"];
        return;
    }
    if (![key hasPrefix:@"sk-"]) {
        [self finishWithOK:NO title:@"密钥格式错误" detail:@"阿里云百炼 API Key 必须以 sk- 开头，请检查是否粘贴错了内容。"];
        return;
    }
    if ([key hasPrefix:@"sk-sp-"]) {
        [self finishWithOK:NO title:@"密钥类型不支持" detail:@"你填的是 sk-sp- 开头的包月订阅密钥，实时同传模型需要使用 sk- 开头的按量付费 API Key。"];
        return;
    }
    if (key.length < 20) {
        [self finishWithOK:NO title:@"密钥长度过短" detail:[NSString stringWithFormat:@"当前密钥只有 %lu 位，可能没有复制完整，请回到百炼控制台重新完整复制。", (unsigned long)key.length]];
        return;
    }
    NSCharacterSet *allowed = [NSCharacterSet characterSetWithCharactersInString:@"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_."];
    if ([key rangeOfCharacterFromSet:[allowed invertedSet]].location != NSNotFound) {
        [self finishWithOK:NO title:@"密钥包含非法字符" detail:@"密钥里夹杂了空格或中文/特殊符号，请重新复制纯英文数字密钥。"];
        return;
    }

    NSString *urlStr = [config resolvedWebSocketURL];
    NSURL *url = [NSURL URLWithString:urlStr];
    if (!url) {
        [self finishWithOK:NO title:@"接口地址无效" detail:[NSString stringWithFormat:@"无法解析地址：%@，请检查业务空间 ID。", urlStr]];
        return;
    }
    self.targetHost = url.host ?: urlStr;

    nw_parameters_t params = nw_parameters_create_secure_tcp(NW_PARAMETERS_DEFAULT_CONFIGURATION, NW_PARAMETERS_DEFAULT_CONFIGURATION);
    nw_protocol_options_t wsOpts = nw_ws_create_options(nw_ws_version_13);
    nw_ws_options_set_auto_reply_ping(wsOpts, true);
    nw_ws_options_set_maximum_message_size(wsOpts, 16 * 1024 * 1024);

    NSString *authVal = [NSString stringWithFormat:@"Bearer %@", key];
    nw_ws_options_add_additional_header(wsOpts, "Authorization", authVal.UTF8String);

    nw_protocol_stack_t stack = nw_parameters_copy_default_protocol_stack(params);
    nw_protocol_stack_prepend_application_protocol(stack, wsOpts);

    nw_endpoint_t endpoint = nw_endpoint_create_url(urlStr.UTF8String);
    nw_connection_t conn = nw_connection_create(endpoint, params);
    self.conn = conn;
    nw_connection_set_queue(conn, self.netQueue);

    __weak VBKeyVerifier *weakSelf = self;
    nw_connection_set_state_changed_handler(conn, ^(nw_connection_state_t state, nw_error_t error) {
        __strong VBKeyVerifier *strongSelf = weakSelf;
        if (!strongSelf || strongSelf.finished || strongSelf.conn != conn) return;
        if (state == nw_connection_state_ready) {
            strongSelf.stage = @"2.握手成功，等待session.created";
            [strongSelf readNextOnConn:conn];
        } else if (state == nw_connection_state_failed) {
            int code = error ? nw_error_get_error_code(error) : 0;
            NSString *detail = [NSString stringWithFormat:@"阶段：%@\n地址：%@\n错误码：%d（若为 401 请核对密钥，若为 403 请核对余额或空间权限）", strongSelf.stage, strongSelf.targetHost, code];
            [strongSelf finishWithOK:NO title:@"连接失败" detail:detail];
        }
    });

    nw_connection_start(conn);

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(10.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        __strong VBKeyVerifier *strongSelf = weakSelf;
        if (!strongSelf || strongSelf.finished) return;
        NSString *msg = [NSString stringWithFormat:@"阶段：%@\n地址：%@\n10 秒内未收到响应，请检查网络或代理。", strongSelf.stage, strongSelf.targetHost];
        [strongSelf finishWithOK:NO title:@"校验超时" detail:msg];
    });
}

- (void)readNextOnConn:(nw_connection_t)conn {
    __weak VBKeyVerifier *weakSelf = self;
    nw_connection_receive_message(conn, ^(dispatch_data_t content, nw_content_context_t context, bool is_complete, nw_error_t error) {
        __strong VBKeyVerifier *strongSelf = weakSelf;
        if (!strongSelf || strongSelf.finished || strongSelf.conn != conn) return;

        NSData *rawData = content ? VBVerifierDataFromDispatchData(content) : nil;
        NSString *rawText = rawData.length > 0 ? [[NSString alloc] initWithData:rawData encoding:NSUTF8StringEncoding] : nil;

        if (rawText.length > 0) {
            strongSelf.msgCount += 1;
            NSString *brief = rawText.length > 220 ? [rawText substringToIndex:220] : rawText;
            strongSelf.lastRawMsg = brief;
            [VBConfig appendLog:[NSString stringWithFormat:@"[校验收包#%ld] %@", (long)strongSelf.msgCount, brief]];

            NSDictionary *evt = [NSJSONSerialization JSONObjectWithData:rawData options:0 error:nil];
            NSString *type = ([evt isKindOfClass:[NSDictionary class]] && [evt[@"type"] isKindOfClass:[NSString class]]) ? evt[@"type"] : @"";
            if ([type isEqualToString:@"session.created"]) {
                strongSelf.stage = @"3.已收session.created，等待session.updated";
                NSString *evtId = [NSString stringWithFormat:@"event_%lld", (long long)([[NSDate date] timeIntervalSince1970] * 1000.0)];
                NSDictionary *upd = @{
                    @"event_id": evtId,
                    @"type": @"session.update",
                    @"session": @{
                        @"modalities": @[ @"text", @"audio" ],
                        @"instructions": @"You are a helpful assistant.",
                        @"turn_detection": @{
                            @"type": @"server_vad",
                            @"threshold": @0.5,
                            @"prefix_padding_ms": @500,
                            @"silence_duration_ms": @800
                        },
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
                                @"voice": @"Tina",
                                @"format": @{
                                    @"type": @"pcm",
                                    @"sample_rate": @24000
                                }
                            }
                        }
                    }
                };
                NSData *ud = [NSJSONSerialization dataWithJSONObject:upd options:0 error:nil];
                if (ud) {
                    nw_protocol_metadata_t wsMeta = nw_ws_create_metadata(nw_ws_opcode_text);
                    nw_content_context_t ctx = nw_content_context_create("ws_text");
                    nw_content_context_set_metadata_for_protocol(ctx, wsMeta);
                    dispatch_data_t dd = dispatch_data_create(ud.bytes, ud.length, NULL, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
                    nw_connection_send(conn, dd, ctx, true, ^(nw_error_t sendErr) {
                        if (sendErr) {
                            strongSelf.lastSendErrCode = nw_error_get_error_code(sendErr);
                            [VBConfig appendLog:[NSString stringWithFormat:@"[校验发包失败] err=%d", strongSelf.lastSendErrCode]];
                        }
                    });
                }
                [strongSelf readNextOnConn:conn];
                return;
            }
            if ([type isEqualToString:@"session.updated"]) {
                NSString *msg = [NSString stringWithFormat:@"API Key 有效！认证与实时语音会话配置全部通过。\n地址：%@\n模型：%@", strongSelf.targetHost, strongSelf.modelName];
                [strongSelf finishWithOK:YES title:@"校验通过" detail:msg];
                return;
            }
            if ([type isEqualToString:@"error"] || ([evt isKindOfClass:[NSDictionary class]] && (evt[@"error"] != nil || (type.length == 0 && evt[@"message"] != nil)))) {
                NSDictionary *errObj = [evt[@"error"] isKindOfClass:[NSDictionary class]] ? evt[@"error"] : evt;
                NSString *code = [errObj isKindOfClass:[NSDictionary class]] ? (errObj[@"code"] ?: @"") : @"";
                NSString *emsg = [errObj isKindOfClass:[NSDictionary class]] ? (errObj[@"message"] ?: brief) : brief;
                NSString *detail = [NSString stringWithFormat:@"阶段：%@\n错误%@：%@", strongSelf.stage, code.length > 0 ? [NSString stringWithFormat:@" (%@)", code] : @"", emsg];
                [strongSelf finishWithOK:NO title:@"密钥或服务异常" detail:detail];
                return;
            }
        }

        if (context) {
            nw_protocol_metadata_t meta = nw_content_context_copy_protocol_metadata(context, nw_protocol_copy_ws_definition());
            if (meta && nw_ws_metadata_get_opcode(meta) == nw_ws_opcode_close) {
                nw_ws_close_code_t cc = nw_ws_metadata_get_close_code(meta);
                NSString *reason = @"";
                if (rawData.length > 2) {
                    NSData *rData = [rawData subdataWithRange:NSMakeRange(2, rawData.length - 2)];
                    reason = [[NSString alloc] initWithData:rData encoding:NSUTF8StringEncoding] ?: @"";
                }
                NSString *detail = [NSString stringWithFormat:@"阶段：%@\n地址：%@\n关闭码：%u%@\n末包：%@",
                                    strongSelf.stage,
                                    strongSelf.targetHost,
                                    (unsigned)cc,
                                    reason.length > 0 ? [NSString stringWithFormat:@"\n原因：%@", reason] : @"",
                                    strongSelf.lastRawMsg ?: @"无"];
                [strongSelf finishWithOK:NO title:@"服务端关闭连接" detail:detail];
                return;
            }
        }

        if (error) {
            int code = nw_error_get_error_code(error);
            NSString *detail = [NSString stringWithFormat:@"阶段：%@\n地址：%@\n错误码：%d（发包：%d，收包数：%ld）\n末包：%@",
                                strongSelf.stage,
                                strongSelf.targetHost,
                                code,
                                strongSelf.lastSendErrCode,
                                (long)strongSelf.msgCount,
                                strongSelf.lastRawMsg ?: @"无"];
            [strongSelf finishWithOK:NO title:@"连接中断" detail:detail];
            return;
        }

        if (is_complete && !content && !context) {
            NSString *detail = [NSString stringWithFormat:@"阶段：%@\n地址：%@\n连接被远端关闭（收包数：%ld）\n末包：%@",
                                strongSelf.stage,
                                strongSelf.targetHost,
                                (long)strongSelf.msgCount,
                                strongSelf.lastRawMsg ?: @"无"];
            [strongSelf finishWithOK:NO title:@"连接关闭" detail:detail];
            return;
        }

        [strongSelf readNextOnConn:conn];
    });
}

@end

#pragma mark - Settings Controller

@interface VBRootListController : PSListController
@property (nonatomic, strong) VBConfig *config;
@property (nonatomic, strong, nullable) VBKeyVerifier *activeVerifier;
@end

@implementation VBRootListController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"VoiceBridge 同传变声";
    self.config = [VBConfig loadFromDisk];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    self.config = [VBConfig loadFromDisk];
    [self reloadSpecifiers];
}

- (NSString *)maskedAPIKey {
    NSString *k = self.config.apiKey ?: @"";
    if (k.length == 0) return @"未填写";
    if (k.length <= 10) return @"已保存";
    return [NSString stringWithFormat:@"已保存 %@...%@",
            [k substringToIndex:6],
            [k substringFromIndex:k.length - 4]];
}

- (NSArray *)specifiers {
    if (!_specifiers) {
        if (!self.config) self.config = [VBConfig loadFromDisk];
        NSMutableArray *list = [NSMutableArray array];

        PSSpecifier *g1 = [PSSpecifier groupSpecifierWithName:@"核心开关（仅注入抖音极速版）"];
        [g1 setProperty:@"填写阿里云百炼 API Key 后，打开抖音极速版通话界面左上角会显示「同传」悬浮按钮。" forKey:@"footerText"];
        [list addObject:g1];

        PSSpecifier *swEn = [PSSpecifier preferenceSpecifierNamed:@"启用实时同传/变声" target:self set:@selector(setEnabled:specifier:) get:@selector(getEnabled:) detail:nil cell:PSSwitchCell edit:nil];
        [list addObject:swEn];

        PSSpecifier *swPill = [PSSpecifier preferenceSpecifierNamed:@"显示通话悬浮开关" target:self set:@selector(setShowPill:specifier:) get:@selector(getShowPill:) detail:nil cell:PSSwitchCell edit:nil];
        [list addObject:swPill];

        PSSpecifier *modeSpec = [PSSpecifier preferenceSpecifierNamed:@"工作模式" target:self set:@selector(setMode:specifier:) get:@selector(getMode:) detail:nil cell:PSSegmentCell edit:nil];
        [modeSpec setValues:@[@0, @1, @2, @3] titles:@[@"中→英", @"中→日", @"变声", @"双向"]];
        [list addObject:modeSpec];

        PSSpecifier *g2 = [PSSpecifier groupSpecifierWithName:@"阿里云百炼 Qwen-Omni-Realtime"];
        [g2 setProperty:@"API Key 格式为 sk- 开头（不要用包月订阅的 sk-sp-）。填完后可点「校验 API Key」直连百炼服务器测试密钥是否有效。" forKey:@"footerText"];
        [list addObject:g2];

        NSString *keyTitle = [NSString stringWithFormat:@"设置 API Key（%@）", [self maskedAPIKey]];
        PSSpecifier *keyBtn = [PSSpecifier preferenceSpecifierNamed:keyTitle target:self set:nil get:nil detail:nil cell:PSButtonCell edit:nil];
        [keyBtn setButtonAction:@selector(promptAPIKey)];
        [list addObject:keyBtn];

        PSSpecifier *verifyBtn = [PSSpecifier preferenceSpecifierNamed:@"校验 API Key 是否有效" target:self set:nil get:nil detail:nil cell:PSButtonCell edit:nil];
        [verifyBtn setButtonAction:@selector(verifyAPIKey)];
        [list addObject:verifyBtn];

        NSString *wsTitle = self.config.workspaceId.length > 0
            ? [NSString stringWithFormat:@"业务空间 ID（%@）", self.config.workspaceId]
            : @"设置业务空间 ID（可选）";
        PSSpecifier *wsBtn = [PSSpecifier preferenceSpecifierNamed:wsTitle target:self set:nil get:nil detail:nil cell:PSButtonCell edit:nil];
        [wsBtn setButtonAction:@selector(promptWorkspaceID)];
        [list addObject:wsBtn];

        NSString *voiceTitle = [NSString stringWithFormat:@"音色名称（当前: %@）", self.config.voiceName.length > 0 ? self.config.voiceName : @"Tina"];
        PSSpecifier *voiceSpec = [PSSpecifier preferenceSpecifierNamed:voiceTitle target:self set:nil get:nil detail:nil cell:PSButtonCell edit:nil];
        [voiceSpec setButtonAction:@selector(promptVoiceName)];
        [list addObject:voiceSpec];

        PSSpecifier *g3 = [PSSpecifier groupSpecifierWithName:@"外放防回声与日志"];
        [list addObject:g3];

        PSSpecifier *swDuck = [PSSpecifier preferenceSpecifierNamed:@"播译音时压制麦克风防回声" target:self set:@selector(setDuck:specifier:) get:@selector(getDuck:) detail:nil cell:PSSwitchCell edit:nil];
        [list addObject:swDuck];

        PSSpecifier *swMute = [PSSpecifier preferenceSpecifierNamed:@"完全屏蔽原始麦克风中文声" target:self set:@selector(setMuteOrig:specifier:) get:@selector(getMuteOrig:) detail:nil cell:PSSwitchCell edit:nil];
        [list addObject:swMute];

        PSSpecifier *logBtn = [PSSpecifier preferenceSpecifierNamed:@"查看运行日志" target:self set:nil get:nil detail:nil cell:PSButtonCell edit:nil];
        [logBtn setButtonAction:@selector(showLogs)];
        [list addObject:logBtn];

        _specifiers = list;
    }
    return _specifiers;
}

- (id)getEnabled:(PSSpecifier *)s { return @(self.config.enabled); }
- (void)setEnabled:(id)v specifier:(PSSpecifier *)s { self.config.enabled = [v boolValue]; [self.config saveToDiskAndNotify:YES]; }

- (id)getShowPill:(PSSpecifier *)s { return @(self.config.showFloatingPill); }
- (void)setShowPill:(id)v specifier:(PSSpecifier *)s { self.config.showFloatingPill = [v boolValue]; [self.config saveToDiskAndNotify:YES]; }

- (id)getMode:(PSSpecifier *)s { return @(self.config.mode); }
- (void)setMode:(id)v specifier:(PSSpecifier *)s { self.config.mode = [v integerValue]; [self.config saveToDiskAndNotify:YES]; }

- (id)getDuck:(PSSpecifier *)s { return @(self.config.duckMicDuringPlayback); }
- (void)setDuck:(id)v specifier:(PSSpecifier *)s { self.config.duckMicDuringPlayback = [v boolValue]; [self.config saveToDiskAndNotify:YES]; }

- (id)getMuteOrig:(PSSpecifier *)s { return @(self.config.muteOriginalUplink); }
- (void)setMuteOrig:(id)v specifier:(PSSpecifier *)s { self.config.muteOriginalUplink = [v boolValue]; [self.config saveToDiskAndNotify:YES]; }

- (void)promptTextWithTitle:(NSString *)title message:(NSString *)msg current:(NSString *)cur secure:(BOOL)sec onSave:(void(^)(NSString *val))onSave {
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:title message:msg preferredStyle:UIAlertControllerStyleAlert];
    [ac addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.text = cur ?: @"";
        tf.secureTextEntry = sec;
        tf.clearButtonMode = UITextFieldViewModeWhileEditing;
        tf.autocorrectionType = UITextAutocorrectionTypeNo;
        tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
    }];
    [ac addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [ac addAction:[UIAlertAction actionWithTitle:@"保存" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        NSString *val = [ac.textFields.firstObject.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        onSave(val ?: @"");
        BOOL ok = [self.config saveToDiskAndNotify:YES];
        self.config = [VBConfig loadFromDisk];
        [self reloadSpecifiers];
        if (!ok) {
            UIAlertController *err = [UIAlertController alertControllerWithTitle:@"保存失败" message:@"无法写入配置文件，请检查越狱环境权限。" preferredStyle:UIAlertControllerStyleAlert];
            [err addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
            [self presentViewController:err animated:YES completion:nil];
        }
    }]];
    [self presentViewController:ac animated:YES completion:nil];
}

- (void)promptAPIKey {
    [self promptTextWithTitle:@"阿里云百炼 API Key" message:@"填入 sk- 开头的按量付费密钥" current:self.config.apiKey secure:NO onSave:^(NSString *v) {
        self.config.apiKey = v;
    }];
}

- (void)verifyAPIKey {
    self.config = [VBConfig loadFromDisk];
    if (self.activeVerifier) {
        [self.activeVerifier cancel];
        self.activeVerifier = nil;
    }

    UIAlertController *loading = [UIAlertController alertControllerWithTitle:@"正在校验 API Key" message:@"正在连接阿里云百炼实时语音接口验证密钥..." preferredStyle:UIAlertControllerStyleAlert];
    __weak VBRootListController *weakSelf = self;
    [loading addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:^(__unused UIAlertAction *a) {
        __strong VBRootListController *strongSelf = weakSelf;
        if (strongSelf.activeVerifier) {
            [strongSelf.activeVerifier cancel];
            strongSelf.activeVerifier = nil;
        }
    }]];
    [self presentViewController:loading animated:YES completion:^{
        __strong VBRootListController *strongSelf = weakSelf;
        if (!strongSelf) return;
        VBKeyVerifier *verifier = [[VBKeyVerifier alloc] init];
        strongSelf.activeVerifier = verifier;
        [verifier verifyConfig:strongSelf.config completion:^(BOOL ok, NSString *title, NSString *detail) {
            __strong VBRootListController *s2 = weakSelf;
            if (!s2) return;
            s2.activeVerifier = nil;
            [VBConfig appendLog:[NSString stringWithFormat:@"[密钥校验] %@ - %@ | %@", ok ? @"通过" : @"失败", title, detail]];
            void (^showResult)(void) = ^{
                NSString *fullTitle = ok ? [NSString stringWithFormat:@"%@ ✓", title] : [NSString stringWithFormat:@"%@ ✕", title];
                UIAlertController *res = [UIAlertController alertControllerWithTitle:fullTitle message:detail preferredStyle:UIAlertControllerStyleAlert];
                [res addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
                [s2 presentViewController:res animated:YES completion:nil];
            };
            if (s2.presentedViewController == loading) {
                [loading dismissViewControllerAnimated:YES completion:showResult];
            } else {
                showResult();
            }
        }];
    }];
}

- (void)promptWorkspaceID {
    [self promptTextWithTitle:@"业务空间 ID" message:@"可选：若 qwen3.8 需要专属地址则填写" current:self.config.workspaceId secure:NO onSave:^(NSString *v) {
        self.config.workspaceId = v;
    }];
}

- (void)promptVoiceName {
    [self promptTextWithTitle:@"音色名称" message:@"默认 Tina，也可填 Ethan / longanlingxin 等百炼音色 ID" current:self.config.voiceName secure:NO onSave:^(NSString *v) {
        if (v.length > 0) self.config.voiceName = v;
    }];
}

- (void)showLogs {
    NSString *log = [VBConfig readRecentLog];
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"运行日志" message:log preferredStyle:UIAlertControllerStyleAlert];
    [ac addAction:[UIAlertAction actionWithTitle:@"清空" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
        [VBConfig clearLog];
    }]];
    [ac addAction:[UIAlertAction actionWithTitle:@"关闭" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:ac animated:YES completion:nil];
}

@end
