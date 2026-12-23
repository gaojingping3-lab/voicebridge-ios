#import <UIKit/UIKit.h>
#import <Preferences/PSListController.h>
#import <Preferences/PSSpecifier.h>
#import "VBPrefs.h"

@interface PSSpecifier (VBPrivate)
- (void)setValues:(NSArray *)values titles:(NSArray *)titles;
@end

@interface VBRootListController : PSListController
@property (nonatomic, strong) VBConfig *config;
@end

@implementation VBRootListController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"VoiceBridge 同传变声";
    self.config = [VBConfig loadFromDisk];
}

- (NSArray *)specifiers {
    if (!_specifiers) {
        if (!self.config) self.config = [VBConfig loadFromDisk];
        NSMutableArray *list = [NSMutableArray array];

        PSSpecifier *g1 = [PSSpecifier groupSpecifierWithName:@"核心开关（仅注入抖音极速版）"];
        [g1 setProperty: @"填写阿里云百炼 API Key 后，打开抖音极速版通话界面左上角会显示「同传」悬浮按钮。" forKey:@"footerText"];
        [list addObject:g1];

        PSSpecifier *swEn = [PSSpecifier preferenceSpecifierNamed:@"启用实时同传/变声" target:self set:@selector(setEnabled:specifier:) get:@selector(getEnabled:) detail:nil cell:PSSwitchCell edit:nil];
        [list addObject:swEn];

        PSSpecifier *swPill = [PSSpecifier preferenceSpecifierNamed:@"显示通话悬浮开关" target:self set:@selector(setShowPill:specifier:) get:@selector(getShowPill:) detail:nil cell:PSSwitchCell edit:nil];
        [list addObject:swPill];

        PSSpecifier *modeSpec = [PSSpecifier preferenceSpecifierNamed:@"工作模式" target:self set:@selector(setMode:specifier:) get:@selector(getMode:) detail:nil cell:PSSegmentCell edit:nil];
        [modeSpec setValues:@[@0, @1, @2, @3] titles:@[@"中→英", @"中→日", @"变声", @"双向"]];
        [list addObject:modeSpec];

        PSSpecifier *g2 = [PSSpecifier groupSpecifierWithName:@"阿里云百炼 Qwen-Omni-Realtime"];
        [g2 setProperty: @"API Key 格式为 sk- 开头（不要用包月订阅的 sk-sp-）。如果账号有业务空间 ID，填在这里会自动拼接专属地址。" forKey:@"footerText"];
        [list addObject:g2];

        PSSpecifier *keyBtn = [PSSpecifier preferenceSpecifierNamed:@"设置 API Key" target:self set:nil get:nil detail:nil cell:PSButtonCell edit:nil];
        [keyBtn setButtonAction:@selector(promptAPIKey)];
        [list addObject:keyBtn];

        PSSpecifier *wsBtn = [PSSpecifier preferenceSpecifierNamed:@"设置业务空间 ID（可选）" target:self set:nil get:nil detail:nil cell:PSButtonCell edit:nil];
        [wsBtn setButtonAction:@selector(promptWorkspaceID)];
        [list addObject:wsBtn];

        PSSpecifier *voiceSpec = [PSSpecifier preferenceSpecifierNamed:@"音色名称（如 Tina / Ethan）" target:self set:nil get:nil detail:nil cell:PSButtonCell edit:nil];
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
        tf.autocorrectionType = UITextAutocorrectionTypeNo;
        tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
    }];
    [ac addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [ac addAction:[UIAlertAction actionWithTitle:@"保存" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        NSString *val = [ac.textFields.firstObject.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        onSave(val ?: @"");
        [self.config saveToDiskAndNotify:YES];
    }]];
    [self presentViewController:ac animated:YES completion:nil];
}

- (void)promptAPIKey {
    [self promptTextWithTitle:@"阿里云百炼 API Key" message:@"填入 sk- 开头的按量付费密钥" current:self.config.apiKey secure:YES onSave:^(NSString *v) {
        self.config.apiKey = v;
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
