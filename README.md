# Groudig

**Groudig** 是一个面向 Apple Silicon macOS 的轻量原生中文语音 + 视觉桌面操控助手（纯 Swift / AppKit / SwiftUI），核心交互对标 OpenAI Skydive：通过本机离线双引擎语音识别（Vosk + Whisper）与 `agy acp`（Gemini Helium），在不抢占用户真实鼠标的前提下完成跨应用多步操控、屏幕高亮陪跑教学与实时打断纠偏。

## 核心特性

- **独立蓝色虚拟光标（零真实鼠标干扰）**：优先通过 macOS 无障碍 API（`kAXPressAction`）与进程直达事件（`CGEvent.postToPid`）执行点击、右键、双击/三击、修饰键点击、悬停、拖拽、四向滚动与后台菜单栏操作；内置 Skydive 风格弧线出舱、发光尾迹、多步呼吸悬停与空闲自动归巢，支持慢速跟随 / 标准 / 极速三档速度。
- **高精度视觉定位与感知帧差**：离屏截图自动叠加 Set-of-Mark（SoM）编号角标与 `0..1000` 坐标微标尺，支持 `zoom` 局部高清放大重瞄与操作前后 64×64 感知帧差校验（`FrameMonitor`），Web/Electron 无响应时自动触发 `<40ms` 原子补点并瞬间归位鼠标。
- **多步跨应用闭环 + 实时插话纠偏（Live Steering）**：最多 12 步跨应用连续执行；任务途中开口说话或按 `⌘⇧K` 立刻冻结当前步骤、通过 `session/cancel` 与热备 ACP 会话零等待响应插话、纠偏或续跑。
- **分步陪跑式教学（Step-by-Step Teach Mode）**：支持“一步步教我 / 带我操作”，高亮圈出每一步并监听用户完成后自动推进到下一步，随时可说“退出教学”或“剩下你帮我点”交接给助手代完成。
- **自然语音收听、双语 Whisper 与高品质 TTS**：自适应停顿切句、本地过滤语气词/自言自语与声学远近提示；内置 `whisper-base` + 中英混杂提示词，可在设置中一键下载升级 `Small Q5_1` / `Large-v3 Turbo`；自动优选 macOS Premium/Enhanced/Siri 中文人声，并支持播报中途近场开口打断（Barge-In）。
- **隐私防截屏护栏、一键撤销与轻量记忆**：`PrivacyShield` 在截屏前拦截密码管理器与敏感窗口标题；`ActionJournal` 支持语音或 `⌘⇧Z` 快速撤销上一步；`MemoryStore` 持久化轻量偏好并按需关联脱敏剪贴板 / Finder 选中文件。
- **Dock 六角形曲线进出场 & 语音/文字互切**：唤起与收起时六角形图标沿三次贝塞尔曲线往返 Dock 栏；支持语音说“转成文字模式 / 切回语音模式”一键切换，点击 Dock 图标即可在屏幕浮窗与收起停麦之间切换。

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

# 运行离线自检
./Groudig.app/Contents/MacOS/Groudig --check

# 启动应用
open ./Groudig.app
```

## 目录结构

- `Sources/`：全部原生 Swift 源码
  - `App.swift` / `VoiceStrip.swift` / `VoiceOrb.swift` / `HexFlight.swift` / `LiveLyrics.swift` / `PermissionGuide.swift`：主界面、顶栏浮窗、Dock 曲线进出场动画、实时歌词字幕与权限引导
  - `DesktopEngine.swift` / `ActionPointer.swift` / `ScreenOverlay.swift` / `VisualGrounding.swift`：独立蓝色虚拟光标、多屏键鼠与菜单栏原语、SoM 标注/放大重瞄/帧差监测、屏幕高亮与拖拽轨迹
  - `Session.swift` / `Helium.swift` / `Speech.swift` / `VoiceUpgrade.swift` / `WebSearch.swift` / `WebReader.swift`：双引擎语音识别、流式抢跑、ACP 协议与热备切换、自然 TTS 与 Barge-In、网页阅读器
  - `TeachCoach.swift` / `PrivacyAndMemory.swift`：分步陪跑教学引擎、隐私防截屏护栏、操作流水撤销与跨会话记忆
- `Resources/`：应用图标、`Info.plist` 与模型协议提示词（`desktop-guide.md`、`research.md`）
- `Vendor/`：内嵌离线语音引擎与模型（Vosk + whisper.cpp，含对应 LICENSE）
- `Test/`：回放测试脚本（`replay.sh`、`Replay.swift`）与离线测试音频样本（`*.aiff`）
