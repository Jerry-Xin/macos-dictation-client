<img src="packaging/HeyType.png" width="112" alt="HeyType">

# HeyType

HeyType 是一个面向 Apple Silicon Mac 的菜单栏语音输入客户端。它使用用户自己的 API Key 直连 Google Gemini 或 OpenAI，处理完成后尝试把文字写回原输入框。

从 0.4.3 起，Voice Draft 更名为 HeyType。升级时退出旧版，再打开 HeyType.app。应用标识沿用 `com.jerryxin.voicedraft`，已有的设置、词典和加密密钥继续使用原路径。历史记录仍在 `~/Library/Application Support/Voice Draft/history.json`。为保持兼容，签名配置和日志子系统也沿用旧标识。

## 本机运行

环境目标为 Apple M1、arm64、macOS 14+。首轮验收使用 macOS 15.0.1。项目基于 SwiftPM 和系统框架。

首次构建先为当前仓库指定可用的代码签名身份。若已配置，可跳过这一步。更换为 Apple 签发的证书时，使用新证书的指纹更新同一项配置。

```sh
security find-identity -p codesigning
git config --local voicedraft.signingIdentity '替换为选定证书的完整指纹'
```

```sh
./scripts/build-app.sh
open ".build/HeyType.app"
```

单次构建可用环境变量 `VOICE_DRAFT_SIGNING_IDENTITY` 覆盖本地配置。缺少签名身份时打包会停止。仅临时调试可显式运行 `VOICE_DRAFT_SIGNING_IDENTITY=- ./scripts/build-app.sh`。建议持续使用固定签名，避免因应用身份改变而需要重新授权麦克风和辅助功能。签名私钥和 Git 本地配置均不随仓库提交。此脚本面向本机开发，未配置对外分发的公证流程。

「开启权限」只触发系统权限请求。仍需操作时，可点「打开系统设置」手动前往对应页面。

在菜单栏找到波形图标并选择「打开 HeyType」。在「API 连接」粘贴所选供应商的 API Key，在「音频」和「常规」开启麦克风和辅助功能。HeyType 的辅助功能权限用于全局快捷键和跨应用写回。若 macOS 在重新打包后撤销了权限，可在系统设置中为当前应用包重新授权。回到 TextEdit 或其他编辑器，把光标放在输入处，按 **Fn** 开始，松开后再按一次结束。默认 **Fn + 左 Shift** 翻译，**Fn + 空格** 语音提问。 屏幕底部的小状态条显示录音电平和 Thinking。没有识别到文字时，状态条会自动收起。处理时可按 **Esc** 取消。菜单栏也提供录音入口。

可在「常规」点「测试写回」，再把光标放到测试输入框中。此操作使用固定测试文字，从同一个写回模块插入。可用浏览器打开 [写回测试页](Tests/Fixtures/writeback.html)，依次测试自动加前缀、拒绝粘贴和普通输入。每次测试只应收到一个粘贴事件。

普通听写发出粘贴后，如果原输入框内容已改变且非空，但无法逐字核实，浮窗会收起，日志记录 `receipt=changed result=pasteRequested`。该状态不保证文字完整，可从菜单栏「查看最近成稿」取回原文。输入框保持原样或被清空时，仍显示复制入口。不会自动重复粘贴。

选区改写需要先选中文字。结果面板提供预览和确认。语音提问的回答会显示在面板内。切换焦点、无法确认目标时，成稿会留在面板供复制。

## 模型和数据

| 供应商 | 听写成稿 | 逐字稿 |
| --- | --- | --- |
| Google | `gemini-transcribe-1` SMART，可选 Flash-Lite 文风整理 | `gemini-transcribe-1` VERBATIM |
| OpenAI | `gpt-audio-1.5` 音频加文字指令 | `gpt-transcribe` |

支持智能听写、逐字稿、翻译、选区改写和语音提问。可为每种模式分配多个快捷键，选择识别语言和书写变体，并在菜单栏切换最多三个翻译目标。词典支持搜索、添加、删除和 CSV 导入导出。音频设置可选择麦克风和提示音。

在侧栏「版本」可查看运行中的版本、构建号并复制版本信息。

### API Key 本机加密存储

从 0.4.1 或更早版本升级到 0.4.2 或更新版本后，请在「API 连接」中切换到要使用的供应商，重新粘贴密钥并点击「保存密钥」。HeyType 不会读取、迁移或删除旧钥匙串条目。「移除密钥」只删除本应用当前保存的对应供应商密钥，不会撤销供应商端的 API Key。

Google 和 OpenAI 的密钥分别保存在 `~/Library/Application Support/com.jerryxin.voicedraft/Credentials/`。应用通过 Secure Enclave 中的 P-256 密钥进行 ECDH 密钥协商，用 HKDF 派生对称密钥，再用 AES-256-GCM 加密并校验数据。保存和读取 API Key 无需输入本机密码。硬件不可用时操作会失败，不会改用明文存储。

密钥受这台 Mac 的硬件保护。换机后需要重新填写 API Key。同一台 Mac 上以同一用户身份运行的其他程序，如果能读到完整凭据文件，也可能解密它。请勿共享该目录或将其提交到仓库。

### 修改后自动学习词条

「词典 → 提交后学习手动纠正」可关闭学习或选择「仅本地」和「跟随听写供应商」。新装和旧配置迁移默认仅本地。启用跟随后，切换「API 连接」或菜单栏供应商即可同步切换词典模型和对应的 API Key。各供应商独立保存自定义模型 ID，点击「恢复默认」只重置当前供应商。

| 听写供应商 | 默认词典模型 | 自定义模型要求 |
|---|---|---|
| Google | `gemini-3.5-flash-lite` | Interactions API，支持结构化文本输出 |
| OpenAI | `gpt-6-luna` | Chat Completions API，支持 JSON Schema |

在支持的输入框中，每次写入后观察 45 秒。同一个窗口、同一个输入框中连续听写，已确认且相邻的片段会合并。可以修正前一段人名并删除后一次重念。按回车或点击发送、搜索后，程序检查原输入框是否已清空，或搜索页是否跳转到对应查询。若无法确认提交，跳过学习。切换输入框、超时、原有前后文变化、控件读数不可靠时不会跨范围合并。

本地模式使用 Apple Natural Language 分词及规则。仅改变大小写时使用本地识别，不调用云端。已入词典的同名词会更新大小写，撤销时恢复原拼写。云端模式在提交确认后才发送修改前后的听写片段，每侧最多 512 字，变化范围两端各保留最多 60 字上下文。词典模型的提示词不包含音频、历史记录或 API Key。超长片段、部分常见密钥格式、无密钥、接口异常会回退本地。需要处理敏感文本时请使用仅本地模式或关闭学习。模型明确返回无改词时不再用规则猜测。每次最多学习一个出现在改稿里的完整词条，并可通过浮窗撤销。加入的词条会在后续听写中提供给语音供应商。

录音在停止后发送到所选供应商，同时发送当前模式所需的词条和本次获准的选区。用于重试的录音仅在当前进程中临时保留。成稿与会话信息保存在本机，默认保留 30 天，可在「历史记录」中更改期限、关闭保存、复制或删除条目。

## 开发

`DictationContracts` 定义会话、音频、供应商及交付接口。录音、macOS 集成、两家供应商、会话、本机存储和界面可单独开发。应用入口负责装配。取消、焦点校验以及只交付一次的行为由会话与系统集成负责。

```sh
./scripts/test.sh
```

单元测试使用模拟录音、模拟目标控件和模拟 HTTP 响应。麦克风授权、辅助功能、快捷键和跨应用粘贴需要使用本机应用包验收。

配置固定签名后，可在支持 Secure Enclave 的 Mac 上运行 `./scripts/test-signing-upgrade.sh`。测试程序在临时目录使用虚构密钥，调用真实硬件验证加密保存、跨版本读取、覆盖和删除。修改签名、打包或密钥存储代码后请重跑此项。

如果本机 Command Line Tools 的 SwiftPM 构建失败，应用打包脚本会尝试直接调用 Swift 编译器。也可通过 `VOICE_DRAFT_BUILD_SYSTEM=native ./scripts/build-app.sh` 直接选择该路径。每次功能修改或修复都要补充回归用例并运行全部测试。打包脚本会先运行全套离线测试，失败时停止。安装 Xcode 时使用 XCTest，仅安装 Command Line Tools 时用兼容断言执行同一批 Swift 测试源文件，自动核对发现的测试方法数量。

## 诊断日志

使用 macOS 统一日志查看权限、录音、本机密钥存储状态、模型请求、文本写回及词典学习的诊断事件。日志不包含密钥、录音、转写正文或词条内容。

词典诊断使用同一个 `anchor` 关联听写目标。一条 `submit attempt` 记录发送信号、即时回读状态、改稿来源和候选结果。`post-submit read` 和 `submit result` 使用 `attempt` 关联应用清空输入框、切换窗口或等待超时等后续结果。`correction added` 表示词条已加入本机词典。

```sh
/usr/bin/log show --last 30m --info --predicate 'subsystem == "com.jerryxin.voicedraft"'
```
