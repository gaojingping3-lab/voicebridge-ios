# VoiceBridge

**iOS 17 RootHide / Rootless 实时语音通话同传 & AI 变声 / 克隆音色插件（开源）**

An open-source iOS 16/17 (RootHide / Rootless) CoreAudio tweak that hooks live VoIP voice/video calls and chat voice-message microphone streams in real time, replaces your voice with end-to-end multimodal AI simultaneous interpretation, AI voice conversion, or custom cloned voices (`qwen3.8-omni-flash-realtime`), and injects the audio directly into third-party apps.

## 实机演示 / Live Demo

🎥 [点击观看实机演示视频（中文实时转日语女声 0 秒灌入语音条）](https://github.com/user-attachments/assets/1d080642-67af-4896-afe2-be9e0b532b90)

## 核心特性 / Features

- **实时语音 / 视频通话同传 & 变声**：直接拦截 App 内的实时语音/视频通话麦克风链路，边说边译或实时变声直接传给对方；同样支持聊天界面的「按住说话」发语音条。
- **支持官方音色 & 阿里云声音复刻（克隆音色）**：内置支持阿里云百炼 `qwen3.8-omni-flash-realtime` 数十种官方音色（如日语女声 `Ono Anna`、`Tina`、`Cici`、`Zane` 等），也支持在百炼控制台通过「声音复刻（`qwen-voice-enrollment`）」克隆任意自定义音色，把返回的音色 ID 直接填进插件设置「音色名」即可生效。
- **四种实时模式**：支持 `中→英`、`中→日`、`AI 变声`、`中⇄英双向同传`，内置实时悬浮字幕与状态胶囊（支持拖动，长按可随时快速填入 API Key）。
- **彻底屏蔽原声**：开启「完全屏蔽原始麦克风中文声」后，通话或录音中对方只会听到 AI 译音/变声，绝不漏出原始人声。
- **发语音条 0 秒起手「灌入」**：自动缓存最新一句译音（最长 15 秒），点击「灌入」进入 `待灌入...` 状态后再按住发语音，译音从 `0.0s` 直接灌入，开头零空白。
- **CoreAudio 精准隔离 & 原生低延迟栈**：仅锁定通话与录音 `AudioUnit`（`VoiceProcessingIO` / Bus-1 麦克风链路），不影响短视频播放与刷流；基于苹果原生 `Network.framework` WebSocket（40ms 音频分片 + 300ms 快速 VAD 判定）与 `dladdr` RootHide 跨进程配置同步。

## 实测环境 / Tested On

- **设备**：iPhone 15 Pro Max（iOS 17.2.1）
- **越狱**：Relaxin（RootHide）
- **默认注入目标**：抖音极速版（`com.ss.iphone.ugc.aweme.lite`）

## 如何适配其他 App / Target Other Apps

修改 `VoiceBridge.plist` 中的 `Bundles` 为目标 App 的 Bundle ID 后重新编译即可（例如微信、Telegram、Discord、WhatsApp 等使用 CoreAudio 采集麦克风的 App）。

## 安装与使用 / Installation & Setup

1. 在本仓库 [Releases](https://github.com/gaojingping3-lab/voicebridge-ios/releases) 下载最新 `.deb` 安装包，使用 Sileo / Zebra 安装（RootHide 环境按常规转换后安装）。
2. 前往 [阿里云百炼控制台](https://bailian.console.aliyun.com/)（华北2-北京）获取按量付费 **API Key** 与 **业务空间 ID（`ws-...`）**，并确认关闭 `qwen3.8-omni-flash-realtime` 的「免费额度用完即停」。
3. 打开 iPhone **设置 → VoiceBridge 同传变声**，填入 API Key、业务空间 ID 与音色名（可填官方音色如 `Ono Anna`，或填入你在阿里云百炼复刻好的自定义克隆音色 ID），点击 **「校验 API Key」** 确认通过。
4. 打开目标 App，打语音/视频电话或发语音条时开启左上角绿色悬浮开关即可使用。

## 编译 / Build

使用 Theos（`THEOS_PACKAGE_SCHEME=rootless`）编译：

```bash
make package FINALPACKAGE=1
```

## 免责声明 / Disclaimer

本项目仅用于技术学习与个人无障碍/跨语言沟通研究，请勿用于任何违法或侵犯他人权益的用途。
