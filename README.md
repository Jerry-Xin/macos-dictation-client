# Voice Draft

Voice Draft 是一个面向 Apple Silicon Mac 的菜单栏语音输入客户端。它使用用户自己的 API Key 直连 Google Gemini 或 OpenAI，处理完成后尝试把文字写回原输入框。

## 本机运行

环境目标为 Apple M1、arm64、macOS 14+。首轮验收使用 macOS 15.0.1。项目基于 SwiftPM 和系统框架。

```sh
./scripts/build-app.sh
open ".build/Voice Draft.app"
```

在菜单栏找到波形图标并选择「打开 Voice Draft」。在「API 连接」粘贴所选供应商的 API Key，在「音频」和「常规」开启麦克风和辅助功能。Voice Draft 的辅助功能权限用于全局快捷键和跨应用写回。若 macOS 在重新打包后撤销了权限，可在系统设置中为当前应用包重新授权。回到 TextEdit 或其他编辑器，把光标放在输入处，按 **Fn** 开始，松开后再按一次结束。默认 **Fn + 左 Shift** 翻译，**Fn + 空格** 语音提问。 屏幕底部的小状态条显示录音电平和 Thinking。没有识别到文字时，状态条会自动收起。处理时可按 **Esc** 取消。菜单栏也提供录音入口。

可在「常规」点「测试写回」，再把光标放到测试输入框中。此操作使用固定测试文字，从同一个写回模块插入。可用浏览器打开 [写回测试页](Tests/Fixtures/writeback.html)，依次测试自动加前缀、拒绝粘贴和普通输入。每次测试只应收到一个粘贴事件。

普通听写发出粘贴后，如果原输入框内容已改变且非空，但无法逐字核实，浮窗会收起，日志记录 `receipt=changed result=pasteRequested`。该状态不保证文字完整，可从菜单栏「查看最近成稿」取回原文。输入框保持原样或被清空时，仍显示复制入口。不会自动重复粘贴。

选区改写需要先选中文字。结果面板提供预览和确认。语音提问的回答会显示在面板内。切换焦点、无法确认目标时，成稿会留在面板供复制。

## 模型和数据

| 供应商 | 听写成稿 | 逐字稿 |
| --- | --- | --- |
| Google | `gemini-transcribe-1` SMART，可选 Flash-Lite 文风整理 | `gemini-transcribe-1` VERBATIM |
| OpenAI | `gpt-audio-1.5` 音频加文字指令 | `gpt-transcribe` |

支持智能听写、逐字稿、翻译、选区改写和语音提问。可为每种模式分配多个快捷键，选择识别语言和书写变体，并在菜单栏切换最多三个翻译目标。词典支持搜索、添加、删除和 CSV 导入导出。音频设置可选择麦克风和提示音。

在支持的编辑器中，Voice Draft 会在确认写回后临时跟踪本次插入的范围。手动改正一个词并提交时，会把新词加入词典并显示「撤销」。例如，将听写输出的 `Cloud` 改为 `Claude` 后发送，后续听写就会使用 `Claude` 作为提示词。可在「词典」中关闭这项功能。

录音在停止后发送到所选供应商，同时发送当前模式所需的词条和本次获准的选区。用于重试的录音仅在当前进程中临时保留。成稿与会话信息保存在本机，默认保留 30 天，可在「历史记录」中更改期限、关闭保存、复制或删除条目。密钥由 macOS 钥匙串保存。

## 开发

`DictationContracts` 定义会话、音频、供应商及交付接口。录音、macOS 集成、两家供应商、会话、本机存储和界面可单独开发。应用入口负责装配。取消、焦点校验以及只交付一次的行为由会话与系统集成负责。

```sh
swift test
```

单元测试使用模拟录音、模拟目标控件和模拟 HTTP 响应。麦克风授权、辅助功能、快捷键和跨应用粘贴需要使用本机应用包验收。构建脚本支持 `VOICE_DRAFT_SIGNING_IDENTITY` 来选择本机签名身份。

如果本机 Command Line Tools 的 SwiftPM 构建失败，应用打包脚本会尝试直接调用 Swift 编译器。也可通过 `VOICE_DRAFT_BUILD_SYSTEM=native ./scripts/build-app.sh` 直接选择该路径。运行完整 XCTest 测试需要包含 XCTest 的 Xcode 工具链。

## 诊断日志

使用 macOS 统一日志查看权限、录音、钥匙串读取状态、模型请求、文本写回及词典学习的诊断事件。日志不包含密钥、录音、转写正文或词条内容。

词典诊断使用同一个 `anchor` 关联听写目标。一条 `submit attempt` 记录发送信号、即时回读状态、改稿来源和候选结果。`post-submit read` 和 `submit result` 使用 `attempt` 关联应用清空输入框、切换窗口或等待超时等后续结果。`correction added` 表示词条已加入本机词典。

```sh
/usr/bin/log show --last 30m --info --predicate 'subsystem == "com.jerryxin.voicedraft"'
```
