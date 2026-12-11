# Voice Draft

Voice Draft 是一个面向 Apple Silicon Mac 的菜单栏语音输入客户端。它使用用户自己的 API Key 直连 Google Gemini 或 OpenAI，处理完成后尝试把文字写回原输入框。

## 本机运行

环境目标为 Apple M1、arm64、macOS 14+。首轮验收使用 macOS 15.0.1。项目基于 SwiftPM 和系统框架。

```sh
./scripts/build-app.sh
open ".build/Voice Draft.app"
```

在菜单栏找到波形图标并打开设置。保存所选供应商的 API Key，按系统提示开启麦克风和辅助功能。回到 TextEdit 或其他编辑器，把光标放在输入处，按 **Control + Option + 空格** 开始，再按一次结束。处理时可按 **Esc** 取消。菜单栏也提供录音入口。

选区改写需要先选中文字。结果面板提供预览和确认。语音提问的回答会显示在面板内。切换焦点、无法确认目标时，成稿会留在面板供复制。

## 模型和数据

| 供应商 | 听写成稿 | 逐字稿 |
| --- | --- | --- |
| Google | `gemini-transcribe-1` SMART，可选 Flash-Lite 文风整理 | `gemini-transcribe-1` VERBATIM |
| OpenAI | `gpt-audio-1.5` 音频加文字指令 | `gpt-transcribe` |

支持智能听写、逐字稿、翻译、选区改写、语音提问和个人词典。本版本使用停录后上传，快捷键是固定组合。成稿及重试录音只在当前进程内保留，密钥由 macOS Keychain 保存。录音和本次获准的选区会发送到设置中选择的供应商。

## 开发

`DictationContracts` 定义会话、音频、供应商及交付接口。录音、macOS 集成、两家供应商、会话、本机存储和界面可单独开发。应用入口负责装配。取消、焦点校验以及只交付一次的行为由会话与系统集成负责。

```sh
swift test
```

单元测试使用模拟录音、模拟目标控件和模拟 HTTP 响应。麦克风授权、辅助功能、快捷键和跨应用粘贴需要使用本机应用包验收。构建脚本支持 `VOICE_DRAFT_SIGNING_IDENTITY` 来选择本机签名身份。

如果本机 Command Line Tools 的 SwiftPM 构建失败，应用打包脚本会尝试直接调用 Swift 编译器。也可通过 `VOICE_DRAFT_BUILD_SYSTEM=native ./scripts/build-app.sh` 直接选择该路径。运行完整 XCTest 测试需要包含 XCTest 的 Xcode 工具链。
