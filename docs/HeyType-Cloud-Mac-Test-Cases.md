# HeyType Mac 客户端黑盒测试用例（V4 云端改造）

- **版本**：4.0（对应客户端候选版本 `HeyType 0.7.0`，构建号 `41`）
- **日期**：2026-12-17
- **代码基线**：`Jerry-Xin/macos-dictation-client` `b3cff63`（`0.6.7` build `40`）→ `feature/heytype-cloud-mac`（`0.7.0` build `41`）
- **设计依据**：
  - 《HeyType Mac 客户端研发改造文档（V4）》
  - 《HeyType 后端研发设计文档（V4）》
  - 《HeyType 服务端方案（第四版）》
- **适用平台**：Apple Silicon Mac（`arm64`），macOS 14.0 及以上

---

## 1. 测试范围与黑盒边界

本文档定义 HeyType Mac 客户端 V4 云端改造的完整黑盒验收测试用例，覆盖 12 个功能分组、共 **72 条**测试用例：

1. **未登录零回归与升降级兼容（`MAC-BB-COMPAT`）**：不登录状态下 Google / OpenAI / Qwen 自带 Key 全功能零回归、0.6.7 升级自动迁移、回退 0.6.7 降级兼容、降级编辑后再次升级比对、调试/正式构建服务器地址与 ATS 隔离、版本头 `X-HeyType-Client: mac/0.7.0 (41)`、提示词一致性 JSON 导出。
2. **邮箱验证码登录与会话存储（`MAC-BB-AUTH`）**：受邀邮箱发码与 60 秒重发冷却、`403 invite_required` 未受邀提示（无邀请码输入框、无 Apple 登录按钮）、验证码校验、Secure Enclave `heytype-session.vdc` 加密存储与自带 Key 隔离、`401` 自动刷新与单次重试、会话撤销/过期退回未登录、退出登录保留/清理同步副本、删除账号二次输入「删除」确认。
3. **服务端隐私文本与三类同意（`MAC-BB-CON`）**：`GET /v1/legal/{kind}` 动态拉取与 Markdown 渲染、首次登录拒绝 `privacy` 立即退出、断网兜底拦截（禁止离线盲目同意）、首次使用云端前征得 `cloud_audio`、开启历史同步前征得 `history_sync`、`/v1/config` 版本升级与 `409 conflict` / `403 consent_required` 重弹、已同意项查看与撤回。
4. **设备标识与设备管理（`MAC-BB-DEV`）**：首次启动生成 `0600` `device.json`（不论是否登录）、当前设备标记、设备改名同步（≤ 40 字符）、移除其他设备（可选同时删除其云端历史）。
5. **模型服务选择规则与用量展示（`MAC-BB-ROUTE`）**：4.2 节决策表全行覆盖（用户显式选择保留、有本地 Key 保持 `.byok` 并单次提示、无 Key 自动切 `.cloud`、删除当前供应商 Key 切 `.cloud`、退出/撤销/停用从 `.cloud` 切回 `.byok`）、模型服务页未登录/已登录折叠状态与「仅在使用自己的 Key 时生效」提示、本周输入/输出 Token 与音频秒数百分比、P1「我的用量」日/周/月柱状图与纯数字表格（无模型名、无费用）。
6. **云端五种模式听写、云端学习与幂等（`MAC-BB-CHAT`）**：`POST /v1/chat/completions` 单条 `user` 消息结构（五种模式模型别名、`input_audio` WAV Base64、`rewrite`/`ask` 选区文字、无 `system` 消息）、词典来源自动切换（`cloud` / `inline` / `none`）、录音期间异步预取令牌不阻塞起录、`CloudSpeechProvider` 与本地 `services` 隔离、网络重发沿用 `Idempotency-Key` 而手动重试换新、云端词典学习（`heytype-learn` + 本地校验 + `local` 模式零云端调用）、历史记录云端重试。
7. **错误映射、额度、全站上限、最低版本与功能开关（`MAC-BB-ERR`）**：`402 quota_exceeded`（不自动回退自带 Key，有本地 Key 时追加提示）、`503 daily_limit_reached`（区分「今日」与「本月」）、`403 account_disabled`（清会话、回退自带 Key、提示账号停用）、`426 upgrade_required` 升级提示、网关标准错误映射、后台关闭 `dictionary_sync` / `history_sync` 显示「暂不可用」且保留本地数据并在恢复后自动继续。
8. **词典存储、撤销延迟推送、首次合并、双维筛选与 5,000 上限（`MAC-BB-DIC`）**：`DictionaryStore` 唯一编辑入口与 `DictationSettings` 实时投影、自动学习词条在 ≤ 10 秒撤销通知期内延迟推送（撤销不产生云端孤儿词条）、首次登录合并向导、多设备词典合并与 `410 cursor_expired` 重建及改名冲突提示、来源方式（全部/手动/自动学习/导入）与来源设备（全部设备/本机/{各设备}/多台设备共有）筛选及详情来源/其他写法展示、开启同步时删除确认「将从所有设备删除」、超出 5,000 条灰色显示与启用切换及「只启用最近 5,000 条」裁切。
9. **历史按设备同步、跨设备只读权限、保留期与删除规则（`MAC-BB-HIS`）**：历史同步按设备默认关闭与分批毫秒时间戳上传、设备筛选栏（默认「本机」，持久化于本机设置，登录 + 开启历史同步 + 设备数 ≥ 2 时显示）、其他设备记录只读（禁用回放/下载/重试/删除，悬停提示「录音保存在 {设备名} 上」「只能在 {设备名} 上删除这条记录」）、导出语料仅导出本机记录、手动删除单条推送 `delete` 而保留期到期清理不推送云端删除、切「不保存」时询问同时删除云端历史、关闭本机历史同步同时停止推送与拉取并默认清除其他设备副本。
10. **账号隔离、数据安全与日志脱敏（`MAC-BB-SEC`）**：`Sync/<user_id>/` 目录按账号隔离与切换账号自动清理上一账号的远端历史副本、自带 API Key 绝不上传、录音文件绝不同步、统一日志脱敏（不记录 Key、令牌、验证码、完整邮箱、音频、转写正文、词条）、断网与服务端故障容错。
11. **管理后台联动（≤ 5 秒生效，`MAC-BB-XSVC`）**：配合本地 `heytype-api` + `heytype-admin` 验证后台切换模型路由、停用/恢复账号、关闭/恢复同步功能开关、发布新版本隐私文本在 ≤ 5 秒内对 Mac 客户端生效。

---

## 2. 执行方式与测试分级

### 2.1 执行模式定义

- **自动**：离线自动化黑盒/桩测试（`XCTest` + `URLProtocol` HTTP 桩 + 临时加密归档与临时 `UserDefaults`），不依赖外部网络或本地后端进程，每次构建必须 100% 通过。
- **联调**：在本地同时启动 `heytype-api`（`:8080`）与 `heytype-admin`（`:8081`）+ 模拟供应商，通过 `HEYTYPE_IT_API=http://127.0.0.1:8080 HEYTYPE_IT_ADMIN=http://127.0.0.1:8081 swift test --filter HeyTypeCloudIntegrationTests` 或调试版客户端（`defaults write com.jerryxin.voicedraft heytype.serverURL http://127.0.0.1:8080`）端到端验证。
- **实机**：在 macOS arm64 打包生成的 `.build/HeyType.app` 上核验菜单栏、窗口交互、系统权限与跨应用写回。

### 2.2 标准执行命令

```sh
# 1. 校验 Mac 与 iOS 5 个共享路径逐字节一致
./scripts/check-shared.sh /opt/data/cc-sandbox/heytype/worktrees/ios-cloud

# 2. 运行全套离线单元测试、签名策略测试、发布载荷测试、品牌测试与 URLProtocol 桩测试（确保 HEYTYPE_IT_API 未设置）
unset HEYTYPE_IT_API
./scripts/test.sh
swift test --arch arm64

# 3. 导出提示词一致性 JSON 供后端逐字比对（可选指定输出目录）
HEYTYPE_EXPORT_PROMPTS_DIR=/tmp/heytype-prompts swift test --arch arm64 --filter PromptConsistencyTests

# 4. 本地临时签名构建原生 HeyType.app（不触碰登录钥匙串与公证）
VOICE_DRAFT_SIGNING_IDENTITY=- ./scripts/build-app.sh
```

---

## 3. 用例统计总表

| 分组编号 | 功能分组 | 用例前缀 | P0 | P1 | 自动 | 联调 | 实机 | 合计 |
|---|---|---|---:|---:|---:|---:|---:|---:|
| 01 | 未登录零回归与升降级兼容 | `MAC-BB-COMPAT` | 7 | 0 | 7 | 0 | 0 | **7** |
| 02 | 邮箱验证码登录与会话存储 | `MAC-BB-AUTH` | 7 | 1 | 8 | 0 | 0 | **8** |
| 03 | 服务端隐私文本与三类同意 | `MAC-BB-CON` | 6 | 1 | 7 | 0 | 0 | **7** |
| 04 | 设备标识与设备管理 | `MAC-BB-DEV` | 3 | 1 | 3 | 1 | 0 | **4** |
| 05 | 模型服务选择规则与用量展示 | `MAC-BB-ROUTE` | 7 | 1 | 8 | 0 | 0 | **8** |
| 06 | 云端五种模式听写、云端学习与幂等 | `MAC-BB-CHAT` | 6 | 1 | 7 | 0 | 0 | **7** |
| 07 | 错误映射、额度、全站上限与功能开关 | `MAC-BB-ERR` | 5 | 1 | 6 | 0 | 0 | **6** |
| 08 | 词典存储、撤销延迟、筛选与 5,000 上限 | `MAC-BB-DIC` | 6 | 1 | 7 | 0 | 0 | **7** |
| 09 | 历史按设备同步、只读权限与删除保留期 | `MAC-BB-HIS` | 7 | 0 | 7 | 0 | 0 | **7** |
| 10 | 账号隔离、数据安全与日志脱敏 | `MAC-BB-SEC` | 5 | 0 | 5 | 0 | 0 | **5** |
| 11 | 管理后台联动（≤ 5 秒生效） | `MAC-BB-XSVC` | 4 | 0 | 0 | 4 | 0 | **4** |
| — | **实机菜单栏与窗口交互冒烟** | `MAC-BB-UI` | 2 | 0 | 0 | 0 | 2 | **2** |
| **合计** | | | **65** | **7** | **65** | **5** | **2** | **72** |

---

## 4. 分组黑盒测试用例明细

### 01　未登录零回归与升降级兼容（`MAC-BB-COMPAT`）

| ID | 优先级 | 方式 | 前置条件与测试步骤 | 通过条件（预期结果） | 对应自动化测试 |
|---|---|---|---|---|---|
| `MAC-BB-COMPAT-001` | P0 | 自动 | 不登录 HeyType 账号，配置 Google / OpenAI / Qwen 任一自带 API Key，依次执行五种模式听写、历史回放/重试/导出、词典增删改查/CSV 导入导出、提交后自动学习与撤销。检查所有出站 HTTP 请求。 | 现有自带 Key 功能、快捷键、写回、学习、历史归档行为与 0.6.7 完全一致；向 `heytype-api` 发出的请求数为 **0**；主导航仍为「首页 / 历史记录 / 词典」，仅侧栏底部、菜单栏和模型服务页顶部多出登录入口。 | `CloudRoutingTests.testByokUnchanged`、`SessionTests`、`ProviderTests`、`WorkspaceRedesignTests` |
| `MAC-BB-COMPAT-002` | P0 | 自动 | 预置 0.6.7 生成的 `dictation.settings.v1` JSON（含 `provider`、`vocabulary`、`termSources`、`termTimestamps`、`historyRetention`）、0.6.7 历史记录 JSON，以及旧版算法生成的 `google.vdc`、`openai.vdc`、`qwen.vdc` 凭据文件。启动 0.7.0 读取。 | 无需用户操作：设置解码成功且默认 `serviceRoute == .byok`、`routeChosenByUser == false`；词典按原插入顺序一次性迁移至 `Dictionary/terms.json`（权限 `0600`），旧无日期词条 `createdAt` 保持 `nil`（未知）；三个旧 `.vdc` 密钥逐字节兼容解密成功；旧历史 `deviceID == nil` 识别为本机记录。 | `RulesTests.testSettingsCompatibility`、`RulesTests.testHistoryCompatibility`、`RulesTests.testMigrationAndProjection`、`CredentialVaultTests.testLegacyProviderFilesStillDecrypt` |
| `MAC-BB-COMPAT-003` | P0 | 自动 | 在 0.7.0 中登录云端、设置 `serviceRoute = .cloud`、通过手动/自动学习/CSV 导入编辑词典，并写入带 `deviceID`、`updatedAt`、`route = .cloud` 的历史记录。随后模拟回退到 0.6.7 解码器读取设置与历史。 | 0.6.7 解码器忽略未知键，自动回到自带 Key 模式且不崩溃；`DictationSettings` 中的 `vocabulary` 完整包含全部已启用词条，`import` 来源被投影为 0.6.7 可识别的 `"manual"`，`termTimestamps` 完整保留；历史记录正常加载显示。 | `RulesTests.testSettingsCompatibility`、`RulesTests.testMigrationAndProjection`、`MacCloudV4Tests.testMAC_BB_DIC_001_002_005_007_DictionaryStoreProjectionUndoHoldFiltersAndOverCapacity` |
| `MAC-BB-COMPAT-004` | P0 | 自动 | 0.7.0 迁移生成 `terms.json`（含词条 `A1`、`B2` 及未启用超额词条 `C3`），投影回设置后模拟降级到 0.6.7：在 0.6.7 中删除 `A1` 并新增 `D4`，再升级回 0.7.0 启动。 | `DictionaryStore.migrate(from:)` 检测到 `settings.vocabulary != lastProjection`：自动移除在 0.6.7 中被删的 `A1`，追加新增的 `D4`，同时完整保留未启用的 `C3`（`enabled == false`）。 | `RulesTests.testReconcileAfterDowngrade` |
| `MAC-BB-COMPAT-005` | P0 | 自动 | 在 `UserDefaults` 写入 `heytype.serverURL = http://127.0.0.1:8080` 及非法协议地址（如 `ftp://...`），分别在调试模式（`allowOverride = true`）和正式发布模式（`allowOverride = false`）解析服务器地址；检查 `packaging/Info.plist` 与 `scripts/build-app.sh`。 | 调试构建读取合法 `http/https` `heytype.serverURL`（非法地址安全回退正式地址），并在打包 `Info.plist` 中注入 `NSAllowsLocalNetworking = true`；正式构建**完全忽略** `heytype.serverURL`，且正式 `Info.plist` 不含 `NSAppTransportSecurity`。客户端绝不连接 `heytype-admin`。 | `MacCloudV4Tests.testMAC_BB_COMPAT_005_ServerAddressDebugOverrideAndReleaseIsolation` |
| `MAC-BB-COMPAT-006` | P0 | 自动 | 读取 `packaging/Info.plist` 与 `MacDeviceInfo`，检查应用短版本号、构建号及每次 API 请求携带的 `X-HeyType-Client` 请求头。 | `CFBundleShortVersionString == "0.7.0"`，`CFBundleVersion == "41"`，`X-HeyType-Client` 为 `mac/0.7.0 (41)`，满足后端默认 `min_version.mac = "0.7.0"`；品牌与发布打包校验脚本全部通过。 | `MacCloudV4Tests.testMAC_BB_COMPAT_006_BundleVersionAndClientHeaderSatisfyMinVersion` |
| `MAC-BB-COMPAT-007` | P0 | 自动 | 运行提示词一致性导出测试，输入与后端 `testdata/prompts/` 相同的 13 组固定用例（Google/OpenAI/Qwen 智能听写、翻译、含 HTML 标签转义的选区改写、无选区/空选区提问、Google 润色指令与输入、词典学习指令与输入），导出 JSON 并校验。 | 13 组提示词模板文本、排序后的 JSON 参考字段、`<` / `>` 转义（`\u003C` / `\u003E`）及斜杠转义与黄金样本逐行一致，可导出标准 JSON 文件供后端 Go 测试直接比对。 | `PromptConsistencyTests.testMAC_BB_COMPAT_007_ExportAndVerifyAllPromptGoldenFixtures` |

---

### 02　邮箱验证码登录与会话存储（`MAC-BB-AUTH`）

| ID | 优先级 | 方式 | 前置条件与测试步骤 | 通过条件（预期结果） | 对应自动化测试 |
|---|---|---|---|---|---|
| `MAC-BB-AUTH-001` | P0 | 自动 | 未登录状态打开账号页，输入带首尾空格与大写字母的受邀邮箱 `  Alice@Example.com `，点击「获取验证码」。分别在第 0 秒、第 35 秒、第 60 秒检查重发冷却状态。 | 发送 `POST /v1/auth/email/start`（请求体邮箱已归一化为小写 `alice@example.com`）；界面进入验证码输入阶段，60 秒内重发按钮禁用并倒计时（0s→60s，35s→25s，60s→0s 恢复可点）；支持点击「更换邮箱」返回。 | `MacCloudV4Tests.testMAC_BB_AUTH_001_002_004_EmailSignInCooldownInviteRequiredAndErrors`、`CloudClientTests.testEmailSignInAndDevicePayload` |
| `MAC-BB-AUTH-002` | P0 | 自动 | 输入不在邀请名单中的邮箱请求验证码，服务端返回 `403 invite_required`。检查账号页登录表单元素与错误提示。 | 停留在邮箱输入阶段，明确显示中文提示「此邮箱尚未被邀请，请联系管理员。」；界面上**没有邀请码输入框**，也**没有通过 Apple 登录按钮**。 | `MacCloudV4Tests.testMAC_BB_AUTH_001_002_004_EmailSignInCooldownInviteRequiredAndErrors`、`CloudClientTests.testInviteRequired` |
| `MAC-BB-AUTH-003` | P0 | 自动 | 输入受邀邮箱与 6 位验证码提交登录。检查 `POST /v1/auth/email/verify` 请求载荷、内存令牌、`Credentials/` 目录文件及菜单栏状态。 | 请求携带完整 `device` 对象（`id`、`platform: "mac"`、`model`、`os_version`、`app_version: "0.7.0 (41)"`、`name`）；`access_token` 仅保存在内存中不落盘；`refresh_token` 与账号摘要加密保存在 `heytype-session.vdc`（权限 `0600`，密文不含明文令牌），不影响 `google.vdc`/`openai.vdc`/`qwen.vdc`；菜单栏更新为 `账号：<邮箱>`。 | `CredentialVaultTests.testSessionEntryIsSeparateFromKeys`、`CloudClientTests.testEmailSignInAndDevicePayload` |
| `MAC-BB-AUTH-004` | P1 | 自动 | 在登录发码或验码阶段分别模拟服务端返回 `401 invalid_code`、`401 code_expired`、`429 rate_limited`、`400 invalid_request`。 | 分别展示准确的可读提示：「验证码错误或已过期。」「请求过于频繁，请稍后再试。」「邮箱或验证码格式不正确。」，不崩溃、不写入残缺会话。 | `MacCloudV4Tests.testMAC_BB_AUTH_001_002_004_EmailSignInCooldownInviteRequiredAndErrors` |
| `MAC-BB-AUTH-005` | P0 | 自动 | 已登录状态下令内存 `access_token` 失效，并发发起业务请求触发 `401 unauthorized`；服务端 `/v1/auth/refresh` 返回新访问令牌与轮换后的新刷新令牌。 | `AccountSession` 合并并发刷新，仅调用一次 `POST /v1/auth/refresh`，将轮换后的新 `refresh_token` 持久化至加密存储，并用新 `access_token` 自动重试原请求一次且成功返回。 | `CloudClientTests.testRefreshAndRetryOnceOn401` |
| `MAC-BB-AUTH-006` | P0 | 自动 | 已登录状态下模拟业务接口返回 `401 session_revoked`，或 `/v1/auth/refresh` 返回 `401`。 | 立即清除本机 `heytype-session.vdc` 与内存令牌，账号状态切为未登录，模型服务按 4.2 节规则从 `.cloud` 切回 `.byok`，提示「登录已失效，请重新登录 HeyType。」。 | `CloudClientTests.testRefreshFailureSignsOut` |
| `MAC-BB-AUTH-007` | P0 | 自动 | 已登录且已同步过其他设备历史副本与合并词典。分别测试：(a) 选择「退出并保留在本机」；(b) 选择「退出并删除此账号同步来的数据」。 | 两者均调用 `POST /v1/auth/logout` 并清除本机会话；(a) 保留本地副本与 `Sync/<user_id>/`；(b) 删除所有其他设备的历史副本并擦除 `Sync/<user_id>/` 状态目录，**本机自身录音与已合并的本机词典完整保留**。 | `MacCloudV4Tests.testMAC_BB_SEC_001_004_And_AUTH_007_008_TwoAccountSwitchIsolationDeleteAccountAndLogRedaction` |
| `MAC-BB-AUTH-008` | P0 | 自动 | 在账号页点击「删除账号…」，依次输入空字符串、`delete`（中文界面下）、错误文字，最后输入精确「删除」（英文界面为 `DELETE`）并确认。 | 未输入精确「删除」前确认按钮保持禁用；确认后发送 `DELETE /v1/me`（请求体 `{"confirm":"DELETE"}`），服务端返回 `204` 后立即清除本机会话、删除该账号同步来的其他设备历史副本与 `Sync/<user_id>/` 目录，本机原有录音与本地词典保留。 | `MacCloudV4Tests.testMAC_BB_SEC_001_004_And_AUTH_007_008_TwoAccountSwitchIsolationDeleteAccountAndLogRedaction` |

---

### 03　服务端隐私文本与三类同意（`MAC-BB-CON`）

| ID | 优先级 | 方式 | 前置条件与测试步骤 | 通过条件（预期结果） | 对应自动化测试 |
|---|---|---|---|---|---|
| `MAC-BB-CON-001` | P0 | 自动 | 新用户验证码登录成功后，检查客户端自动弹出的隐私说明弹窗及点击「同意并继续」后的提交流程。 | 客户端调用 `GET /v1/legal/privacy` 获取服务端标题、版本号与 `content_markdown`（以 Markdown 渲染标题、列表与段落，无客户端内置正式条款）；点击同意后发送 `POST /v1/consents` 提交该精确 `version`，成功后进入首次登录合并向导。 | `MacCloudV4Tests.testMAC_BB_CON_001_002_003_006_007_LegalConsentsDeclineOfflineConflictAndWithdrawal` |
| `MAC-BB-CON-002` | P0 | 自动 | 首次登录成功后弹出 `privacy` 隐私说明时，点击「不同意并退出」。 | 客户端**立即执行退出登录**（调用 `POST /v1/auth/logout` 并清除本机加密会话），模型服务切回 `.byok`，不弹出合并向导，也不启动任何同步。 | `MacCloudV4Tests.testMAC_BB_CON_001_002_003_006_007_LegalConsentsDeclineOfflineConflictAndWithdrawal` |
| `MAC-BB-CON-003` | P0 | 自动 | 弹出同意说明时模拟断网或 `GET /v1/legal/{kind}` 失败，检查弹窗提示与按钮状态；恢复网络后点击「重试」。 | 显示兜底提示「无法加载隐私说明，请检查网络后重试。」，**「同意并继续」按钮处于禁用不可点状态**，绝不展示内置假文本或放行云端功能；点击「重试」成功拉取服务端文本后方可同意。 | `MacCloudV4Tests.testMAC_BB_CON_001_002_003_006_007_LegalConsentsDeclineOfflineConflictAndWithdrawal` |
| `MAC-BB-CON-004` | P0 | 自动 | 已同意 `privacy` 但尚未同意 `cloud_audio`：在模型服务页手动选择「HeyType 云端」或直接发起一次云端听写。 | 切换到云端时自动拉取并弹出 `GET /v1/legal/cloud_audio`（拒绝则自动退回 `.byok`）；未获 `cloud_audio` 同意前发起云端听写会被前置拦截并弹出 `cloud_audio` 同意窗，不会把录音发往服务端。 | `MacCloudV4Tests.testMAC_BB_CON_001_002_003_006_007_LegalConsentsDeclineOfflineConflictAndWithdrawal` |
| `MAC-BB-CON-005` | P0 | 自动 | 在首次登录合并向导勾选「同步本机历史」或在账号页开启「此 Mac 的历史同步」，分别测试拒绝与同意 `history_sync` 说明。 | 开启前必须先弹出服务端 `GET /v1/legal/history_sync`（明确说明不含录音）；拒绝时开关保持关闭且不调用 `PUT /v1/devices/current/history-sync`、不上传任何历史；同意后才开启并开始同步。 | `CloudClientTests.testHistorySyncEnableAndDisable`、`MacCloudV4Tests.testMAC_BB_CON_001_002_003_006_007_LegalConsentsDeclineOfflineConflictAndWithdrawal` |
| `MAC-BB-CON-006` | P0 | 自动 | 测试两类版本变更：(a) 展示旧版本 `2026-12-17.1` 期间服务端发布 `2026-12-17.2`，提交返回 `409 conflict`；(b) `/v1/config` 返回更新的 `consent_versions` 或接口返回 `403 consent_required`（`details.kind`）。 | (a) 收到 `409 conflict` 后自动重新请求 `GET /v1/legal/{kind}` 并刷新弹窗为新版本 `2026-12-17.2` 供用户再次确认；(b) 自动按对应 `kind` 重新弹出新版本隐私文本。 | `MacCloudV4Tests.testMAC_BB_CON_001_002_003_006_007_LegalConsentsDeclineOfflineConflictAndWithdrawal`、`CloudClientTests.testLegalAndConsentConflict` |
| `MAC-BB-CON-007` | P1 | 自动 | 在账号页「隐私说明与已同意项」点击「查看」只读浏览各项说明，随后分别撤回 `cloud_audio`、`history_sync`、`privacy`。 | 「查看」以只读弹窗展示服务端最新 Markdown；撤回调用 `DELETE /v1/consents/{kind}`：撤回 `cloud_audio` 自动切回 `.byok`；撤回 `history_sync` 关闭历史同步并清除本地其他设备副本；撤回 `privacy` 立即退出本机登录。 | `MacCloudV4Tests.testMAC_BB_CON_001_002_003_006_007_LegalConsentsDeclineOfflineConflictAndWithdrawal` |

---

### 04　设备标识与设备管理（`MAC-BB-DEV`）

| ID | 优先级 | 方式 | 前置条件与测试步骤 | 通过条件（预期结果） | 对应自动化测试 |
|---|---|---|---|---|---|
| `MAC-BB-DEV-001` | P0 | 自动 | 全新目录首次启动客户端（不登录），检查 `~/Library/Application Support/com.jerryxin.voicedraft/device.json` 权限与内容；重启再次读取；检查 `MacDeviceInfo` 字段与超长设备名截断。 | 首次启动即原子创建 `device.json`（POSIX 权限 `0600`，含 `id` 与毫秒 `created_at`），重启复用同一 UUID；`platform == "mac"`，硬件型号来自 `hw.model`，名称超过 40 字符时自动截断至 40 字符。 | `RulesTests.testDeviceIdentityFile`、`MacCloudV4Tests.testMAC_BB_COMPAT_006_BundleVersionAndClientHeaderSatisfyMinVersion` |
| `MAC-BB-DEV-002` | P0 | 自动 | 账号下有当前 Mac、另一台 iPhone 及一台已移除（`removed_at != nil`）的旧设备，打开账号页检查设备列表。 | 已移除设备不显示；当前 Mac 显示「当前设备」徽章且**不提供「移除」按钮**；iPhone 正常显示机型/活跃时间并提供「改名…」与「移除…」操作。 | `MacCloudV4Tests.testMAC_BB_ROUTE_And_ERR_RoutingUsageFeatureSwitchesQuotaAndAccountDisabled` |
| `MAC-BB-DEV-003` | P1 | 自动 | 在账号页将设备改名为新名称并保存。 | 发送 `PATCH /v1/devices/{id}` `{"name":"..."}` 并刷新设备列表，词典页与历史页中的来源设备名称同步更新。 | `CloudClientTests.testDeviceManagementAndAccountDeletion` |
| `MAC-BB-DEV-004` | P0 | 联调 | 账号登录 Mac A 与设备 B；在 Mac A 账号页移除设备 B（分别验证 `delete_history=false` 与 `delete_history=true`），随后在设备 B 发起任意云端请求。 | Mac A 发送 `DELETE /v1/devices/{id}?delete_history=...`；设备 B 收到 `401 session_revoked` 并立即退回未登录；`delete_history=true` 时设备 B 此前上传的云端历史被一并清除。 | `AccountIntegrationTests.testDeviceManagement` |

---

### 05　模型服务选择规则与用量展示（`MAC-BB-ROUTE`）

| ID | 优先级 | 方式 | 前置条件与测试步骤 | 通过条件（预期结果） | 对应自动化测试 |
|---|---|---|---|---|---|
| `MAC-BB-ROUTE-001` | P0 | 自动 | `routeChosenByUser == true` 且当前为 `.byok`（或 `.cloud`），触发登录成功事件（`.signedIn`）。 | 严格保留用户先前的显式选择，`routeChosenByUser` 仍为 `true`，不弹干扰提示。 | `RulesTests.testSignInKeepsUserChoice` |
| `MAC-BB-ROUTE-002` | P0 | 自动 | `routeChosenByUser == false`，本机任一供应商（如 Google 或 OpenAI）已保存 API Key，完成账号登录。 | 保持 `.byok`（`settings.provider` 不变），弹出一次提示：「已登录。你仍在使用自己的 Key，可在 模型服务 中切换到 HeyType 云端。」。 | `RulesTests.testSignInWithKeyStaysOnOwnKey`、`MacCloudV4Tests.testMAC_BB_ROUTE_And_ERR_RoutingUsageFeatureSwitchesQuotaAndAccountDisabled` |
| `MAC-BB-ROUTE-003` | P0 | 自动 | `routeChosenByUser == false`，本机没有任何已保存的供应商 API Key，完成账号登录。 | 自动将 `settings.serviceRoute` 切换为 `.cloud`，首页不再提示「配置 API Key 开始听写」。 | `RulesTests.testSignInWithoutKeyUsesCloud`、`MacCloudV4Tests.testMAC_BB_CON_001_002_003_006_007_LegalConsentsDeclineOfflineConflictAndWithdrawal` |
| `MAC-BB-ROUTE-004` | P0 | 自动 | 已登录状态下，用户在「模型服务」页手动点选 `HeyType 云端` 或 `使用自己的 API Key`。 | `settings.serviceRoute` 按用户所选更新，且 `settings.routeChosenByUser` 持久化为 `true`。 | `RulesTests.testUserChoice` |
| `MAC-BB-ROUTE-005` | P0 | 自动 | 已登录、当前 `.byok`（选中供应商为 Google，同时存有 OpenAI Key）：先移除 OpenAI Key，再移除当前选中的 Google Key。另测未登录时移除 Key。 | 移除非当前选中的 OpenAI Key 时保持 `.byok`；移除当前选中的 Google Key 时自动切到 `.cloud` 并提示「已改用 HeyType 云端。」；未登录时移除任何 Key 仍保持 `.byok`。 | `RulesTests.testKeyRemoval`、`MacCloudV4Tests.testMAC_BB_ROUTE_And_ERR_RoutingUsageFeatureSwitchesQuotaAndAccountDisabled` |
| `MAC-BB-ROUTE-006` | P0 | 自动 | 分别在 (a) 当前 `.cloud` 且有本地 Key、(b) 当前 `.cloud` 且无任何本地 Key、(c) 当前 `.byok` 三种状态下触发退出登录或会话被撤销（`session_revoked` / `account_disabled`）。 | (a) 切回 `.byok`，无额外未配置警告；(b) 切回 `.byok` 并提示「尚未配置模型服务。请保存 API Key 或重新登录 HeyType。」；(c) 保持 `.byok` 不变。 | `RulesTests.testSignOut` |
| `MAC-BB-ROUTE-007` | P0 | 自动 | 检查「设置 → 模型服务」页面在未登录、已登录且 `.cloud`、已登录且 `.byok` 三种状态下的布局。 | 未登录：与 0.6.7 完全一致，仅顶部多一行「登录以使用 HeyType 云端」按钮；已登录：顶部显示 `HeyType 云端（推荐）` 与 `使用自己的 API Key（{供应商}）` 单选，「高级：自己的 API Key」在 `.cloud` 下默认折叠、在 `.byok` 下默认展开，且内部模型选择区域注明「仅在使用自己的 Key 时生效。」。 | `ProviderSettingsTests`、`MacCloudV4Tests.testMAC_BB_ROUTE_And_ERR_RoutingUsageFeatureSwitchesQuotaAndAccountDisabled` |
| `MAC-BB-ROUTE-008` | P1 | 自动 | 服务端返回 `tokens`（`used: 734,000 / limit: 2,000,000, input: 712,000, output: 22,000`）与 `audio_seconds`（`used: 1,200 / limit: 36,000`），检查摘要行、展开明细，并打开账号页「我的用量」切换按日 / 按周 / 按月（`GET /v1/me/usage`）。 | 百分比取 token 与音频比例的较高者（向下取整 `36%`）并显示重置日期；展开明细分别列出输入与输出 token、音频秒数及「按模型实际用量统计」；「我的用量」展示柱状图与周期表格（请求数、输入/输出/合计 Token、音频秒数），**绝不展示模型名称或费用金额**。 | `MacCloudV4Tests.testMAC_BB_ROUTE_And_ERR_RoutingUsageFeatureSwitchesQuotaAndAccountDisabled` |

---

### 06　云端五种模式听写、云端学习与幂等（`MAC-BB-CHAT`）

| ID | 优先级 | 方式 | 前置条件与测试步骤 | 通过条件（预期结果） | 对应自动化测试 |
|---|---|---|---|---|---|
| `MAC-BB-CHAT-001` | P0 | 自动 | 选择 `.cloud` 路由，依次构造 `dictate`、`verbatim`、`translate`、`rewrite`（带选区）、`ask`（带选区与无选区）的听写请求，抓包校验 `POST /v1/chat/completions` 请求体。 | `model` 依次为 `heytype-dictate`、`heytype-verbatim`、`heytype-translate`、`heytype-rewrite`、`heytype-ask`；`stream == false`；`messages` **仅有单条 `role: "user"` 消息**（绝无 `system` 消息），含 WAV Base64 `input_audio`，`rewrite` 与有选区的 `ask` 附带 `text` 部分；`heytype` 扩展含小写 `entry_id`、`language_hint`、`writing_variant`、`target_language`（仅翻译）、`style`（仅听写与翻译）、`whisper: false`。 | `CloudClientTests.testChatRequestShapesForAllModes` |
| `MAC-BB-CHAT-002` | P0 | 自动 | 分别在 (a) 词典同步开启且可用、(b) 词典同步关闭且本机有启用词条、(c) 词典同步关闭且词典为空 三种条件下生成云端听写请求。 | `heytype.vocabulary` 分别为：(a) `{"source":"cloud"}`；(b) `{"source":"inline","terms":[...]}`（不超过 5,000 条）；(c) `{"source":"none"}`。 | `CloudClientTests.testChatRequestShapesForAllModes`、`MacCloudV4Tests.testMAC_BB_ROUTE_And_ERR_RoutingUsageFeatureSwitchesQuotaAndAccountDisabled` |
| `MAC-BB-CHAT-003` | P0 | 自动 | 令令牌获取阻塞等待，按快捷键启动云端录音；停止录音后放行令牌并返回两步调用响应（含 `heytype.calls`、`heytype.transcript`、`heytype.provider: "qwen"`、`heytype.quota`）。 | **开始录音立即进入 `.recording`，绝不被令牌刷新阻塞**；HUD 显示「HeyType 云端」；响应完成后结果写回目标输入框，历史 `HistoryAttempt` 记录 `route == .cloud`、`provider == .qwen`、`models` 顺序与第一步中间稿 `transcript`，同时实时刷新界面本周 `usage`。 | `CloudRoutingTests.testCloudUsesTokenAndRecordsRoute`、`CloudClientTests.testChatResponseRecordsTraceAndQuota` |
| `MAC-BB-CHAT-004` | P0 | 自动 | 检查 `SessionCoordinator` 组装时的 BYOK `providers` 字典表与 `CloudSpeechProvider.id`。 | `CloudSpeechProvider` 绝不加入 `services` 数组，`SessionCoordinator` 初始化不因 `ProviderID` 键冲突崩溃；自带 Key 与云端分别走独立解析分支。 | `CloudRoutingTests.testCloudProviderNotInByokTable` |
| `MAC-BB-CHAT-005` | P0 | 自动 | 发起云端听写请求，第一次模拟底层网络闪断（`URLError`）触发自动重发；随后让请求业务失败，用户在 HUD 点击「重试」。检查各次请求的 `Idempotency-Key` 与 `heytype.entry_id`。 | 同一次请求因网络错误自动重发时**沿用完全相同的 `Idempotency-Key`**（避免服务端重复计费）；用户手动点击「重试」时生成**全新的 `Idempotency-Key`** 并重新获取有效令牌，同时保持相同的 `heytype.entry_id`。 | `CloudClientTests.testIdempotencyKeyReusedOnNetworkRetryAndRotatedOnNewCall`、`CloudRoutingTests.testCloudFailureIsReportedAndRetryable` |
| `MAC-BB-CHAT-006` | P0 | 自动 | `serviceRoute == .cloud`：(a) 个性化设为「跟随听写供应商」（故意将本地 Google 模型字段置为非法值），提交改稿「试用 Cloud Code」→「试用 Claude Code」；(b) 个性化设为「仅本地」，提交改稿。 | (a) 跳过本地供应商与模型列表校验，调用 `POST /v1/chat/completions`（`model: "heytype-learn"`，`content` 为 `CorrectionEdit` JSON），将模型原始输出交由本地 `validatedTerm(from:)` 校验后加入 `DictionaryStore`，历史记录纠错模型为 `heytype-learn`；(b)「仅本地」时云端请求数为 **0**。 | `CloudRoutingTests.testLearnerCloudPath`、`CloudRoutingTests.testLearnerLocalAndByokUnchanged`、`MacCloudV4Tests.testMAC_BB_HIS_002_To_007_And_CHAT_006_007_HistoryReadOnlyFilterExportRetentionAndCloudRetry` |
| `MAC-BB-CHAT-007` | P1 | 自动 | 对一条本机历史录音打开「重试」，选择「HeyType 云端」执行重试。 | 复用原录音 WAV 与原记录 `entryID` 发送云端请求，新增一条 `route == .cloud` 及服务端真实供应商的 `HistoryAttempt`，保留原首稿且不自动粘贴到当前输入框。 | `CloudRoutingTests.testRetryResolver`、`MacCloudV4Tests.testMAC_BB_HIS_002_To_007_And_CHAT_006_007_HistoryReadOnlyFilterExportRetentionAndCloudRetry` |

---

### 07　错误映射、额度、全站上限与功能开关（`MAC-BB-ERR`）

| ID | 优先级 | 方式 | 前置条件与测试步骤 | 通过条件（预期结果） | 对应自动化测试 |
|---|---|---|---|---|---|
| `MAC-BB-ERR-001` | P0 | 自动 | 云端听写返回 `402 quota_exceeded`（带 `details.resets_at`），分别在本机无任何 API Key 与本机已保存 Google API Key 两种场景下验证。 | 显示「本周 HeyType 云端额度已用完，将于 {日期} 重置。」；**绝不自动改用自带 Key 重发请求**；当本机存有 API Key 时，提示末尾追加「可在 模型服务 中改用自己的 Key。」。 | `MacCloudV4Tests.testMAC_BB_ROUTE_And_ERR_RoutingUsageFeatureSwitchesQuotaAndAccountDisabled`、`CloudClientTests.testErrorMappings` |
| `MAC-BB-ERR-002` | P0 | 自动 | 云端听写分别返回 `503 daily_limit_reached` + `details.period = "day"` 与 `details.period = "month"`（均带 `resets_at`）。 | 准确区分提示文案：`day` 显示「HeyType 云端**今日**暂停服务，将于 {时间} 恢复。」；`month` 显示「HeyType 云端**本月**暂停服务，将于 {时间} 恢复。」。 | `MacCloudV4Tests.testMAC_BB_ROUTE_And_ERR_RoutingUsageFeatureSwitchesQuotaAndAccountDisabled`、`CloudClientTests.testErrorMappings` |
| `MAC-BB-ERR-003` | P0 | 自动 | 已登录且使用 `.cloud`，任意接口（配置、同步、听写或令牌刷新）返回 `403 account_disabled`。 | 立即清除本机会话，模型服务从 `.cloud` 切回 `.byok`，提示「你的 HeyType 账号已停用，如有疑问请联系管理员。自己的 API Key 仍可使用。」。 | `MacCloudV4Tests.testMAC_BB_ROUTE_And_ERR_RoutingUsageFeatureSwitchesQuotaAndAccountDisabled`、`CloudClientTests.testAccountDisabledEndsSession` |
| `MAC-BB-ERR-004` | P0 | 自动 | 服务端提高 `min_version.mac` 后返回 `426 upgrade_required`。 | `cloud.upgradeRequired` 置为 `true`，界面与弹窗明确提示「请升级 HeyType 后再使用 HeyType 云端。」（不误显示「请求参数有误」），自带 Key 功能不受影响。 | `MacCloudV4Tests.testMAC_BB_ROUTE_And_ERR_RoutingUsageFeatureSwitchesQuotaAndAccountDisabled`、`CloudClientTests.testErrorMappings` |
| `MAC-BB-ERR-005` | P1 | 自动 | 依次模拟网关返回 `422 no_speech`、`429 rate_limited`、`502 upstream_error`、`504 timeout`、`400 model_not_found`、`413 payload_too_large` 及网络超时/断连。 | 分别映射为 `.noTranscript`（静默收起浮窗）、`.rateLimited`、`.providerUnavailable(status:)`、`.requestTimedOut`、`.invalidRequest`、`.invalidRequest`、`.networkUnavailable`（保留录音可重试）。 | `CloudClientTests.testErrorMappings` |
| `MAC-BB-ERR-006` | P0 | 自动 | `/v1/config` 将 `features.dictionary_sync` 或 `features.history_sync` 设为 `false`，或同步接口返回 `403 forbidden`（`details.feature`）；随后恢复为 `true`。 | 对应同步立即停止，账号页对应开关禁用并显示**「暂不可用」**，**绝不删除任何本机词典或历史数据**；词典同步关闭期间云端听写自动回退为 `inline` 发送本机词条；下次 `/v1/config` 恢复 `true` 时自动恢复可用与同步。 | `MacCloudV4Tests.testMAC_BB_ROUTE_And_ERR_RoutingUsageFeatureSwitchesQuotaAndAccountDisabled`、`CloudClientTests.testFeatureSwitchStopsSyncWithoutDeletingLocalDataAndResumes` |

---

### 08　词典存储、撤销延迟、筛选与 5,000 上限（`MAC-BB-DIC`）

| ID | 优先级 | 方式 | 前置条件与测试步骤 | 通过条件（预期结果） | 对应自动化测试 |
|---|---|---|---|---|---|
| `MAC-BB-DIC-001` | P0 | 自动 | 依次通过 `TermEditor` 手动添加与重命名词条、通过 `DictionaryImport` 导入 CSV 词条、通过 `CorrectionController` 自动学习词条。检查 `DictionaryStore` 文件与 `DictationSettings` 投影。 | 所有变更均写入 `Dictionary/terms.json`（`0600` 原子写）：手动记为 `manual`、CSV 导入记为 `import`、纠错学习记为 `auto`；每次变更实时投影至 `settings.vocabulary`（保序）、`settings.termSources`（`manual`/`import`→`"manual"`，仅 `auto`→`"auto"`）和 `settings.termTimestamps`。 | `MacCloudV4Tests.testMAC_BB_DIC_001_002_005_007_DictionaryStoreProjectionUndoHoldFiltersAndOverCapacity` |
| `MAC-BB-DIC-002` | P0 | 自动 | 已登录且开启词典同步。自动学习新词弹出撤销横幅（≤ 10 秒持有期）：(a) 在横幅显示期间运行同步，随后点击「撤销」；(b) 重新学习新词，关闭横幅释放持有期后运行同步。 | (a) 横幅显示期间该词条处于 `holdUntil` 暂缓期，同步引擎跳过推送（`deferred == 1`，推送请求数 `0`）；点击「撤销」直接在本机删除该来源/词条，云端零孤儿词条；(b) 横幅消失释放持有后，同步立即推送 `add` 操作。 | `MacCloudV4Tests.testMAC_BB_DIC_001_002_005_007_DictionaryStoreProjectionUndoHoldFiltersAndOverCapacity` |
| `MAC-BB-DIC-003` | P0 | 自动 | 本机预置若干词条后首次登录新账号并同意 `privacy` 说明，检查合并向导默认勾选状态及提交行为；退出后用同一账号再次登录。 | 首次出现合并向导：`☑ 同步词典（将本机 {n} 个词条与云端合并）` 默认勾选，`☐ 同步本机历史` 默认不勾选；确认后登录前词条归属本机上传合并；同一账号再次登录不再重复弹出向导。 | `MacCloudV4Tests.testMAC_BB_CON_001_002_003_006_007_LegalConsentsDeclineOfflineConflictAndWithdrawal` |
| `MAC-BB-DIC-004` | P0 | 自动 | 两台设备并发添加同 `match_key` 不同大小写词条、远端删除词条、改名触发 `conflict` 冲突，以及模拟游标过期返回 `410 cursor_expired`。 | 同词合并保留多设备 `sources` 与 `variants`（以服务端拼写为准）；远端删除同步移除本地条目；改名冲突弹出提示「该写法已存在：…」并采纳服务端状态；收到 `410 cursor_expired` 自动重置游标为 0 全量拉取重建。 | `CloudClientTests.testDictionarySyncPushPullConflictAndCursorExpired` |
| `MAC-BB-DIC-005` | P0 | 自动 | 账号下有 ≥ 2 台活跃设备，词典含不同来源方式（手动/自动学习/导入）、不同来源设备（仅本机/仅手机/两台共有）及带 `variants`（「百炼」）的词条。测试来源方式筛选、来源设备筛选、关键词搜索与词条详情。 | 来源方式筛选准确区分「全部 / 手动 / 自动学习 / 导入」；设备数 ≥ 2 时显示来源设备筛选「全部设备 / 本机 / {各设备名} / 多台设备共有」（单设备或未登录隐藏）；搜索同时匹配主词条与 `variants`；点击词条详情展示每条来源的设备名、方式、首次与最近加入时间及「其他写法」。 | `MacCloudV4Tests.testMAC_BB_DIC_001_002_005_007_DictionaryStoreProjectionUndoHoldFiltersAndOverCapacity` |
| `MAC-BB-DIC-006` | P1 | 自动 | 分别在 (a) 未登录或关闭词典同步、(b) 已登录且开启词典同步 两种状态下在词典页删除词条。 | (a) 直接删除并在底部显示可「撤销」提示条；(b) 弹出删除确认框明确提示**「“{词条}”将从所有设备删除。」**，确认后删除并向云端推送 `delete`。 | `DictionaryView` + `CloudClientTests.testDictionarySyncPushPullConflictAndCursorExpired` |
| `MAC-BB-DIC-007` | P0 | 自动 | 多端合并后词典总词条数超过 5,000（如 5,003 条）：检查超额提示框，选择「只启用最近加入的 5,000 条」，检查未启用词条展示、启用上限拦截及 `settings.vocabulary` 投影。 | 弹出超出上限提示并指明超出条数；选择「只启用最近加入的 5,000 条」后自动保留最新 5,000 条启用、其余置为未启用（`enabled == false`）并同步 `set_enabled`；未启用词条保留在库中、界面以灰色 +「未启用」标签展示，不进入 `settings.vocabulary` 投影；已满 5,000 条启用时尝试再启用会提示上限拦截。 | `MacCloudV4Tests.testMAC_BB_DIC_001_002_005_007_DictionaryStoreProjectionUndoHoldFiltersAndOverCapacity`、`RulesTests.testEditing` |

---

### 09　历史按设备同步、只读权限与删除保留期（`MAC-BB-HIS`）

| ID | 优先级 | 方式 | 前置条件与测试步骤 | 通过条件（预期结果） | 对应自动化测试 |
|---|---|---|---|---|---|
| `MAC-BB-HIS-001` | P0 | 自动 | 登录后默认检查 `historySyncOn == false`；同意 `history_sync` 开启此 Mac 历史同步后运行同步，检查上传批次与 `attempts` JSON 日期格式。 | 默认关闭且不上传/不拉取历史；开启后调用 `PUT /v1/devices/current/history-sync {"enabled":true}`，将本机现有已完成记录按批次 `upsert`（不含音频），`attempts` JSON 字符串中的日期统一编码为 Unix 毫秒整数（单条超出 64 KB 时优先丢弃最早尝试）。 | `RulesTests.testHistoryWireMapping`、`RulesTests.testAttemptsSizeLimit`、`CloudClientTests.testHistorySyncEnableAndDisable` |
| `MAC-BB-HIS-002` | P0 | 自动 | 历史库同时存在本机记录与同步拉取的 iPhone 记录。检查默认列表筛选、切换「本机 / 全部设备 / Ken 的 iPhone」及本机设置持久化。 | **默认筛选为「本机」**（仅显示本机记录）；只有已登录、开启历史同步且活跃设备数 ≥ 2 时才显示设备筛选栏；选择保存在本机 `heytype.historyDeviceFilter`，重启后恢复。 | `MacCloudV4Tests.testMAC_BB_HIS_002_To_007_And_CHAT_006_007_HistoryReadOnlyFilterExportRetentionAndCloudRetry` |
| `MAC-BB-HIS-003` | P0 | 自动 | 切到「全部设备」或「Ken 的 iPhone」查看同步来的其他设备历史记录，检查行标签、回放/下载/重试/删除按钮状态与悬停文案、复制与搜索，并尝试调用删除/重试接口。 | 其他设备记录在加密库中 `hasAudio == false` 且带来源 `deviceID`；显示设备名标签；**回放、下载、重试、删除全部禁用**，悬停提示精确为**「录音保存在 Ken 的 iPhone 上」**与**「只能在 Ken 的 iPhone 上删除这条记录」**；复制文字、查看详情与全文搜索正常工作；控制器层拒绝任何针对远端记录的删除或重试调用。 | `MacCloudV4Tests.testMAC_BB_HIS_002_To_007_And_CHAT_006_007_HistoryReadOnlyFilterExportRetentionAndCloudRetry`、`RemoteHistoryEventTests` |
| `MAC-BB-HIS-004` | P0 | 自动 | 历史库含本机录音记录与其他设备同步副本，打开「导出本地语料」并测试 `exportData`。 | 导出预览列表仅展示本机记录；导出执行严格过滤远端记录，尝试导出任何远端设备记录均被拒绝，确保导出语料 100% 为本机记录。 | `MacCloudV4Tests.testMAC_BB_HIS_002_To_007_And_CHAT_006_007_HistoryReadOnlyFilterExportRetentionAndCloudRetry` |
| `MAC-BB-HIS-005` | P0 | 自动 | 已开启历史同步且记录已上传：(a) 将本机保留期限从「30 天」缩短为「7 天」，令 12 天前的记录到期自动清理；(b) 用户在历史页手动删除一条本机记录。 | (a) 保留期到期清理仅从本机删除过期记录（同时适用于其他设备的本地副本），**绝不向云端推送 `delete`**；(b) 用户手动删除本机记录时删除本机记录与录音，并向云端推送 `delete` 操作。 | `MacCloudV4Tests.testMAC_BB_HIS_002_To_007_And_CHAT_006_007_HistoryReadOnlyFilterExportRetentionAndCloudRetry` |
| `MAC-BB-HIS-006` | P0 | 自动 | 已登录且此 Mac 已开启历史同步，将历史保留期切换为「不保存」（`HistoryRetention.disabled`）。 | 本机历史清空的同时，弹出确认框**「同时删除这台 Mac 上传到云端的历史？」**；用户确认后自动调用服务端接口关闭此 Mac 的历史同步（服务端随即删除该设备的全部云端历史）。 | `MacCloudV4Tests.testMAC_BB_HIS_002_To_007_And_CHAT_006_007_HistoryReadOnlyFilterExportRetentionAndCloudRetry` |
| `MAC-BB-HIS-007` | P0 | 自动 | 在账号页关闭「此 Mac 的历史同步」（或收到服务端 `409 sync_disabled`），验证默认清除其他设备副本与停止双向同步。 | 调用 `PUT /v1/devices/current/history-sync {"enabled":false}`（服务端删除本机云端历史）；**同时停止推送与拉取**；本机原有记录与录音保留不变；默认清除本机中其他设备的历史副本。 | `CloudClientTests.testHistorySyncEnableAndDisable`、`RemoteHistoryEventTests.testRemoteRemoval` |

---

### 10　账号隔离、数据安全与日志脱敏（`MAC-BB-SEC`）

| ID | 优先级 | 方式 | 前置条件与测试步骤 | 通过条件（预期结果） | 对应自动化测试 |
|---|---|---|---|---|---|
| `MAC-BB-SEC-001` | P0 | 自动 | 账号 A 登录并同步拉取账号 A 手机的历史副本，随后选择「退出并保留在本机」；接着在同一台 Mac 上登录另一个账号 B。检查历史列表与 `Sync/` 目录。 | 同步游标与状态按用户 ID 独立存放在 `Sync/user-A/state.json` 与 `Sync/user-B/state.json`（权限 `0600`）；账号 B 登录瞬间自动清除账号 A 遗留的所有其他设备历史副本并重置设备筛选为「本机」，**账号 B 绝不会看到账号 A 的任何远端历史副本**，本机自身原有录音保留。 | `MacCloudV4Tests.testMAC_BB_SEC_001_004_And_AUTH_007_008_TwoAccountSwitchIsolationDeleteAccountAndLogRedaction` |
| `MAC-BB-SEC-002` | P0 | 自动 | 本机保存 Google、OpenAI、Qwen 三个自带 API Key 后登录 HeyType 账号，完整执行登录、配置获取、云端听写、云端学习、词典同步与历史同步，扫描全部出站请求头与请求体。 | 所有发往 `heytype-api` 的请求中**绝不包含任何本地保存的供应商 API Key 字符串**；`heytype-session.vdc` 的保存与清除不影响任何自带 Key 文件。 | `CredentialVaultTests.testSessionEntryIsSeparateFromKeys`、`CloudRoutingTests.testCloudUsesTokenAndRecordsRoute` |
| `MAC-BB-SEC-003` | P0 | 自动 | 开启历史同步并完成带录音的听写、重试与终稿提交，检查 `/v1/sync/history` 上传载荷。 | `RemoteHistoryEntry` 仅包含元数据、识别文字、终稿文字、`audio_ms` 时长整数与 `attempts` 文本记录，**绝不包含任何 WAV / FLAC 音频字节或本地文件路径**。 | `RulesTests.testHistoryWireMapping` |
| `MAC-BB-SEC-004` | P0 | 自动 | 检查日志脱敏工具 `CloudLogRedaction.maskEmail` 及登录、会话、听写、词典、历史模块的 `Logger` 输出格式。 | 邮箱统一脱敏为 `a***@example.com` 格式（不含完整邮箱前缀）；任何日志中均不打印 `access_token`、`refresh_token`、6 位验证码、自带 API Key、音频二进制、转写正文或词典词条内容。 | `MacCloudV4Tests.testMAC_BB_SEC_001_004_And_AUTH_007_008_TwoAccountSwitchIsolationDeleteAccountAndLogRedaction`、`CorrectionLearnerTests.testRetryDiagnosticsExposeOnlyCodesAndRespectServerDelay` |
| `MAC-BB-SEC-005` | P0 | 自动 | 模拟断网或 `heytype-api` 返回 `502`/`503`/连接拒绝：测试本地词典编辑、本地历史浏览回放、自带 Key 听写，以及网络恢复后的同步续传。 | 服务端不可用时完全不影响本机历史、本机词典和自带 Key 听写；断网期间产生的词典与历史变更保存在本地状态，网络恢复后下次同步自动补推完成。 | `CloudClientTests`、`CloudRoutingTests.testByokUnchanged` |

---

### 11　管理后台联动（≤ 5 秒生效，`MAC-BB-XSVC`）

| ID | 优先级 | 方式 | 前置条件与测试步骤 | 通过条件（预期结果） | 对应联调测试 |
|---|---|---|---|---|---|
| `MAC-BB-XSVC-001` | P0 | 联调 | 同时启动本地 `heytype-api` 与 `heytype-admin`。Mac 客户端登录并发起一次 `heytype-dictate`（初始路由为 Google）；在管理后台将 `dictate` 路由切换为 Qwen，等待 ≤ 5 秒后再次发起 `heytype-dictate`。 | 客户端无需重启或改配置，第二次请求自动路由到 Qwen，`HistoryAttempt` 记录 `provider == .qwen` 及 Qwen 模型名。 | `AdminControlIntegrationTests.testRouteSwitchTakesEffectWithinFiveSeconds` |
| `MAC-BB-XSVC-002` | P0 | 联调 | Mac 客户端已登录；管理员在 `heytype-admin` 停用该用户账号，等待 ≤ 5 秒后客户端请求 `/v1/me` 或发起云端听写。 | `heytype-api` 返回 `403 account_disabled`，Mac 客户端立即清除本机会话、切回 `.byok` 并提示账号已停用。 | `AccountIntegrationTests.testAccountDisabledEndsSession`、`AdminControlIntegrationTests` |
| `MAC-BB-XSVC-003` | P0 | 联调 | Mac 客户端已开启词典同步与历史同步；管理员在 `heytype-admin` 关闭 `history_sync` 功能开关，等待 ≤ 5 秒后客户端刷新配置或同步；随后管理员重新开启。 | 关闭后 5 秒内客户端停止历史同步、开关变为「暂不可用」且本地数据不丢失；重新开启后 5 秒内自动恢复同步。 | `AdminControlIntegrationTests.testFeatureSwitchPropagates` |
| `MAC-BB-XSVC-004` | P0 | 联调 | 管理员在 `heytype-admin` 发布新版本 `cloud_audio` 隐私文本（如 `2026-12-17.2`），等待 ≤ 5 秒后 Mac 客户端发起云端听写或刷新 `/v1/config`。 | 客户端收到新 `consent_versions` 或 `403 consent_required`，立即拉取并弹出新版本 `2026-12-17.2` Markdown 说明，用户点击同意后重试听写即成功。 | `AdminControlIntegrationTests.testPublishedLegalVersionRequiresReconsent` |

---

### 12　实机菜单栏与窗口交互冒烟（`MAC-BB-UI`）

| ID | 优先级 | 方式 | 前置条件与测试步骤 | 通过条件（预期结果） | 验收方式 |
|---|---|---|---|---|---|
| `MAC-BB-UI-001` | P0 | 实机 | 运行 `VOICE_DRAFT_SIGNING_IDENTITY=- ./scripts/build-app.sh` 构建 `.build/HeyType.app`，检查包内 `Contents/Info.plist`、图标集与代码签名；在隔离测试环境中打开菜单栏菜单。 | 应用包版本为 `0.7.0 (41)`，`codesign --verify --strict --deep` 通过；菜单栏显示 `账号：未登录`（登录后显示 `账号：<邮箱>`），点击该项直接打开设置中的「账号」页。 | `./scripts/build-app.sh` + 实机菜单核验 |
| `MAC-BB-UI-002` | P0 | 实机 | 在调试构建应用包中配置本地 `heytype.serverURL`，依次走通邮箱验证码登录、Markdown 隐私同意、首次登录合并向导、五种模式快捷键听写、词典双筛选与跨设备只读历史悬停提示。 | 全链路无卡顿、无崩溃、无主线程阻塞（起录无延迟）；悬停远端历史记录的播放与删除图标分别准确浮现「录音保存在 {设备名} 上」与「只能在 {设备名} 上删除这条记录」。 | 实机端到端核验 |
