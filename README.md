# Groudig

> **专为 Google Antigravity（`agy`）生态打造**：Groudig 是专门为 `agy` 设计的 Apple Silicon macOS 原生中文语音 + 视觉桌面操控助手。应用原生基于本机 `agy acp`（Gemini Helium Low）深度集成与端到端延迟优化，**无需额外配置 API Key**，直接使用你的本机 `agy` 登录态（使用前请先在本机安装并登录 `~/.local/bin/agy`）。

**Groudig** 采用纯 Swift / AppKit / SwiftUI 编写，核心交互对标 OpenAI Skydive：通过本机离线双引擎语音识别（Vosk + Whisper）与 `agy acp`（Gemini Helium），在不抢占用户真实鼠标的前提下完成跨应用多步操控、屏幕高亮陪跑教学与实时打断纠偏。

## 核心特性

- **首击与 He 思考延迟优化、JIT 动作蒸馏与 `AXObserver` 神经反射**：
  - **JIT 动作蒸馏零模型瞬发（`InterfaceMemory`）**：同一应用与界面下连续 2 次经核验的单步低风险点击路线自动蒸馏为本地瞬发通道，零模型调用即刻命中；若控件变化或执行失败自动去优化（deopt）并无缝回退到 He 自愈。
  - **`AXObserver` 神经反射驱动降延迟（`AXReflex`）**：监听目标应用控件树焦点/值变化事件驱动步间结算，缩短无效固定等待，加快连续操作节奏。
  - **Freefall 风格安全多步流式执行（`StreamBatchPolicy`）**：模型边输出边流式执行低风险单步动作，遇高风险动作/快捷键或流式异常自动阻断并取消未执行前序任务，高风险操作始终落盘核验后再走安全门禁。
  - **SASE + CWS + CFL 端到端低延迟引擎**：
    - **SASE 语义吸收态断句（`SASEPolicy`）**：针对明确高频无歧义指令与已稳定完整句动态缩短静音切句阈值（`0.36s` / `0.54s`），遇犹豫词/未完句自动保留耐心等待。
    - **CWS 反事实 Whisper 预热与安全直通（`CWSScheduler`）**：按断句截止期提前触发 Whisper 草案；近场高置信安全本地指令支持零 Whisper 直通。
    - **CFL 因果帧租约与并发冷截屏（`FrameLeaseVector`）**：为 `WindowFrameCache` 增加窗口边界、实时标题哈希、采集时间戳与 `privacyEpoch` 因果租约校验；命中跳过 `SCShareableContent` 枚举 IPC，未命中并发重叠截屏枚举与 AX 控件采集，且截屏前后严格复检实时标题与隐私护栏。
  - **多语言精准应用名解析与话中静默预热（`ApplicationNames` + `EarlyAppPrewarm`）**：扫描 `.lproj/InfoPlist.strings` 做多语言精确匹配（重名冲突严格 fail-closed，不做模糊猜测）；说到「打开/切到某应用…」中途即在后台静默拉起（`activates = false`）或预热窗口帧缓存，支持口误/否定/切模式即时取消并严格遵守 `PrivacyShield`。
  - **ACP 会话刷新、`SCStream` 帧缓存与 1ms 本地指令**：ACP 会话支持空闲静默刷新、首轮直带前台窗口截图、精简提示词与 1024/1280 送图压缩；`WindowFrameCache` 轻量内存 `SCStream` 窗口帧缓存（~4 fps、12 秒空闲自动停止、遇隐私窗口或密码框即时作废）；常见滚动/续滚、缩放、低风险通用快捷键、浏览器标签导航与常用文件夹打开走 1ms 本地直达指令（`InstantCommands`）。
- **多窗口全局检索 & 隐藏/最小化/跨桌面窗口自动唤出**：支持检索同一应用下所有普通、后台、最小化及跨 macOS Space 窗口，直接按中英文关键词精准唤出并切至目标窗口（跳过隐私保护窗口），同步向 He 提供多窗口摘要避免漏找。
- **防误打断近场语音 & 触控板惯性过滤**：任务执行中严格按近场声学信噪比与有效语长过滤环境人声/杂音，超出近场范围自动恢复执行不中断；手势监测过滤 macOS 触控板惯性滚动余波，避免误判用户接管。
- **Freefall / Skydive 交互与 UI 升级**：
  - **四档执行模式（`ExecutionMode`）**：支持「后台静默」「预演确认」「纯指路教学」「接管执行」一键切换；纯指路教学与屏幕标注支持自动/指定起点**箭头与连线标注（`arrow` / `line`）**，智能避让屏幕边缘清晰指向目标控件。
  - **五态 60/120fps 流体光球 & 固定胶囊**：空闲 / 聆听 / 思考 / 执行 / 提示五态 GPU 平滑过渡，说话随音量实时增亮；执行中浮窗提供一键红色急停，底部状态胶囊恒定宽度不跳动。
  - **纯黑 Skydive 字幕 & 操作抽屉**：纯黑高对比度浮动字幕，支持 Markdown 代码块卡片一键复制与上下文快捷操作胶囊；内置最近 10 条记录抽屉（`HistoryDrawer`）与目标控件微高亮（Target Halo）。
  - **首次启动权限引导、权限快照与自动检查更新**：新增分步式权限引导窗口（`OnboardingView`），并在启动与权限变化时写入隐私精简的 `readiness.json` 权限快照（`AppReadiness`，供 `--doctor` 独立展示 `Groudig.app` 自身 TCC 状态）；内置 `UpdateCheck` 每日静默检查 GitHub Releases 新版本，也可从菜单手动检查更新。
- **独立蓝色虚拟光标（零真实鼠标干扰）**：普通鼠标动作使用进程直达事件（`CGEvent.postToPid`）执行点击、右键、双击/三击、修饰键点击、悬停、拖拽、四向滚动与后台菜单栏操作；内置 Skydive 风格弧线出舱、发光尾迹、多步呼吸悬停与空闲自动归巢，支持慢速跟随 / 标准 / 极速三档速度。
- **高精度视觉定位、256×160 `FrameGate` 与遇阻换路自愈**：离屏截图叠加 Set-of-Mark（SoM）编号角标与 `0..1000` 坐标微标尺，支持 `zoom` 局部高清放大重瞄与操作前后 128×128 彩色帧差 + 256×160 粘性基线 `FrameGate` 细粒度变动检测；内置遇阻换路多策略自愈（`FallbackStrategy`）、按应用持久化操作备注（`AppNotesStore`）、安全常用文件夹打开与自主后续盯屏（`OutcomeWatcher`），防止发送/提交类操作静默失败。窗口定位依赖 macOS 非公开符号 `CGEventSetWindowLocation`，部分应用可能忽略定向事件。
- **多步跨应用闭环 + 实时插话纠偏（Live Steering）**：最多 12 步跨应用连续执行；支持流式行指令解析与防漂移护栏（`StreamGuard`）；任务途中开口说话或按 `⌘⇧K` 立刻冻结当前步骤、通过 `session/cancel` 与热备 ACP 会话零等待响应插话、纠偏或续跑。
- **分步陪跑式教学（Step-by-Step Teach Mode）**：支持“一步步教我 / 带我操作”，高亮圈出每一步并监听用户完成后自动推进到下一步，随时可说“退出教学”或“剩下你帮我点”交接给助手代完成。
- **自然语音收听、双语 Whisper 与高品质 TTS**：自适应停顿切句、本地过滤语气词/自言自语与声学远近提示；内置 `whisper-base` + 中英混杂提示词，可在设置中一键下载升级 `Small Q5_1` / `Large-v3 Turbo`；自动优选 macOS Premium/Enhanced/Siri 中文人声，并支持播报中途近场开口打断（Barge-In）。
- **隐私防截屏护栏、密码框遮罩与一键撤销**：`PrivacyShield` 在截屏前拦截密码管理器与敏感窗口标题；`SecureFieldMask` 按需开启 `AXManualAccessibility` 并对密码框实施失败即拒（fail-closed）全黑像素遮罩；`ActionJournal` 支持语音或 `⌘⇧Z` 快速撤销上一步；`MemoryStore` 持久化轻量偏好并按需关联脱敏剪贴板 / Finder 选中文件。
- **本地 MCP Server 与六时钟诊断工具**：支持 `--mcp` 启动受 `PrivacyShield` 与 `SafetyGuard` 保护的 stdio JSON-RPC 2.0 MCP 服务（提供 `groudig_doctor`、`groudig_observe_window`、`groudig_plan_action`、`groudig_list_routes`）；提供 `--doctor` 环境权限一键体检，以及六时钟 JSONL 延迟记录（`ActionClock`）与 `--replay` p50/p95 离线回放统计。
- **Dock 六角形曲线进出场 & 语音/文字互切**：唤起与收起时六角形图标沿三次贝塞尔曲线往返 Dock 栏；支持语音说“转成文字模式 / 切回语音模式”一键切换，点击 Dock 图标即可在屏幕浮窗与收起停麦之间切换。

## 协同操作

- He 开始语音聆听后默认自动看屏，无需单独开启。需同时开启提前发送和隐私防截屏。即使尚未说话，前台窗口截图也可能发给 He，可能包含个人信息并消耗订阅额度。隐私保护无法识别所有敏感信息。右键浮窗或从左上角 Groudig 菜单取消「聆听时自动看屏」，选择会保留到下次启动。
- 空闲时约每秒在本机检查一次，首次画面稳定或后续明显变化并稳定时才发送，间隔至少 5 秒。观察会话只能描述画面。右键浮窗选择「显示 He 看到的内容」可查看经当前窗口复核的描述。受保护窗口会暂停观察。停麦、切换文字模式、收起到 Dock 或双击 Esc 会停止本次观察，下次开始语音聆听时自动恢复。

- 「说话时提前向 He 发送前台窗口」默认开启。识别出明确的界面操作请求时，Groudig 可能在你说完前把部分转写和前台窗口截图发给 He。说完后才核对完整指令、窗口和控件，再决定是否执行。可在 Groudig 菜单中关闭提前发送。
- 开启提前发送和自动执行时，针对明确点名的唯一控件，独立的 He 会话会先收到片段、应用名、控件列表及位置，不附截图。若后半句追加了可核对的操作，仍可复用第一步。说完后会比对转写、窗口、控件身份和画面。改口、转写冲突或目标变化时会放弃旧预判。光标预览不会向应用发送点击。
- 开启提前发送和自动执行后，Groudig 可用备用 He 会话并行规划同一窗口内明确指定的后续操作。支持连续点击，也可以把滚动、悬停或输入和点击组合起来，例如「向下滚动，然后点击图层」或者「点击搜索框，然后输入北京天气」。后续操作一旦能从语音中识别，就可能提前发送当前转写（包括待输入文字）和控件列表。断句后发出的请求还可能包含备选转写。这一步不附加截图。
- 每一步都会核对实际操作、新画面和控件。预判只复用当前可见的目标。按钮换位、进入新页面、任务被打断或预测不一致时，会放弃预判。预判输入只会向已聚焦的空白普通输入框写入核对过的原文，不自动清空或提交。
- 独立光标滚动时，优先操作目标窗口中光标下方可核对的原生滚动条。无法定位可写滚动条时，向该应用单独发送滚轮事件。不同应用对后台滚轮事件的支持程度不同。
- 执行期间会在本机连续比对目标窗口的彩色画面。界面变化时会核对目标位置，下一步把变化范围和更新后的窗口交给 He。只在规划步骤发送画面。
- 在目标应用中按键、点击、拖动或滚动会暂停任务。说或输入「继续」后会重新查看界面。移动鼠标或操作其他应用不会中断单窗口任务。全屏任务会对任意应用的输入让行。
- 文本优先写入已核对的普通输入框，快捷键只发送到目标进程。输入文字不占用系统剪贴板。后台操作需要应用提供可核对的窗口或控件，不支持时会停止。单独要求打开应用时仍会切到该应用。

## 操作经验

设置里的「操作经验」默认开启。Groudig 会记住同一应用窗口中经过验证的普通单击路线，包括多步导航。每步需要观察到稳定的画面变化，最后还需 He 从结果画面确认任务完成。被打断的任务、文字输入、按键操作、风险操作、全屏和临时放行的窗口都不参与学习。关闭隐私防截屏时也会暂停学习和使用。

应用版本、控件集合、任务和前序步骤匹配后，仅向 He 提供本次画面中唯一对应的候选编号。按钮可以换位置。遇到同名、缺失或历史分歧时放弃提示。仍由 He 查看当前画面决定操作。

本机文件 `~/Library/Application Support/Groudig/interface-routes-v1.json` 保存应用标识、带盐的任务和界面指纹、点击顺序、记录编号、使用次数及更新时间。操作经验不保存截图、标题、控件文字、指令原文或旧坐标。最多保留 100 条，90 天未更新的记录失效。可暂停学习与使用、忘记单个应用或清空，和个人偏好分开管理。

构建应用后，运行 `Test/p2-check.sh` 可离线检查经验的保存、匹配、撤销和清理。测试使用临时文件，不访问屏幕或模型。

## 常用快捷键

| 快捷键 | 功能 |
| :--- | :--- |
| `⌃Space` | 全局开关语音聆听 / 从 Dock 唤起 |
| `⌘⇧K` | 弹出文字指令栏 / 任务中途暂停插话 |
| 双击 `Esc` | 任意应用下瞬间急停当前任务 |
| `⌘⇧Z` | 撤销助手刚才执行的上一步操作 |
| `⌘D` | 切换纯语音 / 胶囊浮窗样式 |
| `⌘H` | 收起到 Dock / 唤起浮窗 |
| `⌘,` | 打开设置与延迟监控面板 |

## 环境要求

- **硬件与系统**：Apple Silicon Mac，macOS 14.0+（`swiftc` / Xcode Command Line Tools）
- **AI 后端**：本机已安装并登录 `~/.local/bin/agy`
- **系统权限**：首次启动按引导授予 **麦克风**、**辅助功能**、**屏幕与系统录音** 三项权限

## 构建与运行

仓库已包含 `Vendor/` 下的离线 Vosk 中文模型、`libvosk.dylib`、`whisper-cli` 与 `whisper-base.bin`，克隆后即可直接构建：

```bash
# 使用 ad-hoc 签名构建（推荐新环境快速试跑）
GROUDIG_SIGN_IDENTITY=- ./build.sh

# 或指定自己的本机代码签名证书 SHA-1 / 名称（跨更新保留 macOS 权限）
GROUDIG_SIGN_IDENTITY="<your-codesign-identity>" ./build.sh

# 环境权限与本地模型诊断
./Groudig.app/Contents/MacOS/Groudig --doctor

# 回放六时钟 JSONL 延迟统计（默认 ~/Library/Logs/Groudig/clocks.jsonl）
./Groudig.app/Contents/MacOS/Groudig --replay

# 启动本地 stdio MCP Server
./Groudig.app/Contents/MacOS/Groudig --mcp

# 运行离线自检与完整单元测试
./Groudig.app/Contents/MacOS/Groudig --check
GROUDIG_CLOCK_LOG=off bash Test/p3-check.sh

# 启动应用
open ./Groudig.app
```

## 目录结构

- `Sources/`：全部原生 Swift 源码
  - `App.swift` / `VoiceStrip.swift` / `VoiceOrb.swift` / `HexFlight.swift` / `LiveLyrics.swift` / `HistoryDrawer.swift` / `ExecutionMode.swift` / `PermissionGuide.swift` / `OnboardingView.swift` / `AppReadiness.swift` / `UpdateCheck.swift`：CLI 入口、四档执行模式、五态流体光球与顶栏浮窗、纯黑 Skydive 字幕与代码卡、最近 10 条记录抽屉、Dock 曲线进出场动画、分步权限引导与 `readiness.json` 快照、GitHub Release 自动检查更新
  - `DesktopEngine.swift` / `AXReflex.swift` / `WindowFrameCache.swift` / `ActionPointer.swift` / `ScreenOverlay.swift` / `VisualGrounding.swift` / `SecureFieldMask.swift` / `ScreenWatch.swift`：独立蓝色虚拟光标、Target Halo 与箭头/连线标注、`AXObserver` 神经反射等待、多窗口全局发现与自动唤出、轻量 `SCStream` 窗口帧缓存、多屏键鼠与菜单栏原语、SoM 标注/放大重瞄/256×160 `FrameGate`、密码框全黑遮罩与自动看屏
  - `Session.swift` / `Helium.swift` / `StreamActions.swift` / `InstantCommands.swift` / `NextStepPlan.swift` / `FallbackStrategy.swift` / `OutcomeWatcher.swift` / `AppNotes.swift` / `ApplicationNames.swift` / `EarlyAppPrewarm.swift`：首击抢跑与并行后续规划、防误打断近场语音判定、ACP 会话静默刷新与安全多步流式执行、多语言精准应用解析与话中后台静默预热、1ms 本地直达指令、遇阻换路自愈、发送/提交自主盯屏与应用备注
  - `Speech.swift` / `VoiceUpgrade.swift` / `WebSearch.swift` / `WebReader.swift`：双引擎语音识别、自然 TTS 与 Barge-In、网页搜索与阅读器
  - `InterfaceMemory.swift` / `TeachCoach.swift` / `PrivacyAndMemory.swift`：操作经验路线与 JIT 动作蒸馏、分步陪跑教学引擎、隐私防截屏护栏、操作流水撤销与跨会话记忆
  - `LatencyClock.swift` / `MCPServer.swift` / `Check.swift`：六时钟 JSONL 延迟记录与回放、`GroudigDoctor` 诊断与本地 stdio MCP Server
- `Resources/`：应用图标、`Info.plist` 与模型协议提示词（`desktop-guide.md`、`ax-preview.md`、`screen-watch.md`、`research.md`）
- `Vendor/`：内嵌离线语音引擎与模型（Vosk + whisper.cpp，含对应 LICENSE）
- `Test/`：离线单测（`p3-check.sh`、`P3Check.swift`、`p2-check.sh`）、端到端录屏实测（`P3Live/`）与语音回放样本（`replay.sh`、`*.aiff`）
