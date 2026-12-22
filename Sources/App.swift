import SwiftUI
import AppKit

@main
enum Groudig {
    private static let usageText = """
    Usage: Groudig [options]
      --doctor            检查辅助功能、录屏、输入监控权限与 AGY / 本地语音模型
      --replay [path]     回放六时钟 JSONL 延迟统计（默认 ~/Library/Logs/Groudig/clocks.jsonl）
      --mcp               启动 stdio JSON-RPC 2.0 MCP 服务
      --check             运行离线语音与规则自检
      --check-live        运行在线自检（含 He 联调与计算器激活）
      -h, --help          显示此帮助信息
    """

    private static func isMacOSLaunchArg(_ arg: String) -> Bool {
        arg.hasPrefix("-psn_") || arg == "-AppleLanguages" || arg == "-AppleLocale" || arg.hasPrefix("-NS")
    }

    @MainActor static func main(){
        let args = Array(CommandLine.arguments.dropFirst())
        var idx = 0
        var runCheck = false
        var checkLive = false

        while idx < args.count {
            let arg = args[idx]
            if arg == "--help" || arg == "-h" {
                print(usageText)
                exit(0)
            }
            if arg == "--doctor" {
                Check.runDoctor(exitOnFinish: true)
                return
            }
            if arg == "--replay" {
                let path: String?
                if idx + 1 < args.count {
                    let next = args[idx + 1]
                    if next == "--" {
                        path = (idx + 2 < args.count) ? args[idx + 2] : nil
                    } else {
                        path = next
                    }
                } else {
                    path = nil
                }
                Check.runReplay(path: path, exitOnFinish: true)
                return
            }
            if arg.hasPrefix("--replay=") {
                let raw = String(arg.dropFirst("--replay=".count))
                Check.runReplay(path: raw.isEmpty ? nil : raw, exitOnFinish: true)
                return
            }
            if arg == "--mcp" {
                GroudigMCPServer.shared.runStdio()
                exit(0)
            }
            if arg == "--check" {
                runCheck = true
                idx += 1
                continue
            }
            if arg == "--check-live" {
                runCheck = true
                checkLive = true
                idx += 1
                continue
            }
            if arg == "--with-he" {
                checkLive = true
                idx += 1
                continue
            }
            if isMacOSLaunchArg(arg) {
                idx += 1
                if (arg == "-AppleLanguages" || arg == "-AppleLocale" || arg.hasPrefix("-NS")),
                   idx < args.count, !args[idx].hasPrefix("-") {
                    idx += 1
                }
                continue
            }
            if arg.hasPrefix("-") {
                fputs("未知参数：\(arg)\n\(usageText)\n", stderr)
                exit(2)
            }
            idx += 1
        }

        let app=NSApplication.shared
        if runCheck {
            Check.run(live: checkLive)
            app.run()
            return
        }
        let delegate=AppDelegate()
        app.setActivationPolicy(.regular)
        app.delegate=delegate
        withExtendedLifetime(delegate){app.run()}
    }
}
@MainActor
final class AppDelegate:NSObject,NSApplicationDelegate,NSWindowDelegate {
    private var window:NSWindow!
    private var strip:VoiceStrip!
    private let session=Session()
    private let guide=PermissionGuide()
    private var setupWindow:NSWindow?
    func applicationDidFinishLaunching(_ notification:Notification){
        guide.refresh()
        let initialReadiness=AppReadinessRecord.current(heReady:session.heReady)
        AppReadinessRecord.write(initialReadiness)
        UpdateController.shared.checkOnLaunchIfNeeded()
        if guide.ready {
            startDemo()
            if OnboardingStore.shouldAutoShow(readiness:initialReadiness) {
                OnboardingWindowController.shared.show(heReady:{ [weak session] in session?.heReady ?? false })
            }
            return
        }
        let menu=NSMenu(),appMenu=NSMenu(),item=NSMenuItem()
        menu.addItem(item);item.submenu=appMenu
        appMenu.addItem(withTitle:"权限引导…",action:#selector(showOnboarding),keyEquivalent:"").target=self
        appMenu.addItem(withTitle:"检查更新…",action:#selector(checkForUpdates),keyEquivalent:"").target=self
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle:"退出 Groudig",action:#selector(NSApplication.terminate(_:)),keyEquivalent:"q")
        NSApp.mainMenu=menu
        let setup=NSWindow(contentRect:NSRect(x:0,y:0,width:510,height:430),
                           styleMask:[.titled,.closable,.miniaturizable],backing:.buffered,defer:false)
        setup.title="Groudig · 使用前设置"
        setup.isReleasedWhenClosed=false
        setup.delegate=self
        let view=NSHostingView(rootView:SetupView(guide:guide){[weak self] in self?.startDemo()})
        setup.contentView=view
        setup.setContentSize(view.fittingSize)
        setup.center()
        setupWindow=setup
        NSApp.activate(ignoringOtherApps:true)
        setup.makeKeyAndOrderFront(nil)
    }
    func applicationDidBecomeActive(_ notification:Notification){
        if setupWindow != nil {guide.refresh()}
    }
    private func startDemo(){
        if setupWindow != nil {guide.refresh()}
        guard guide.ready,strip==nil else {return}
        setupWindow?.orderOut(nil)
        setupWindow=nil
        let menu=NSMenu(), submenu=NSMenu()
        let item=NSMenuItem()
        menu.addItem(item);item.submenu=submenu
        submenu.addItem(withTitle:"设置…",action:#selector(showPanel),keyEquivalent:",").target=self
        submenu.addItem(withTitle:"文字模式 / 指令栏",action:#selector(toggleCommandBar),keyEquivalent:"k").target=self
        submenu.addItem(withTitle:"收起到 Dock / 唤起浮窗",action:#selector(toggleDockPresence),keyEquivalent:"h").target=self
        submenu.addItem(withTitle:"切换浮窗样式",action:#selector(switchStrip),keyEquivalent:"d").target=self
        let lyrics=submenu.addItem(withTitle:"显示助手回复字幕",action:#selector(toggleLyrics(_:)),keyEquivalent:"")
        lyrics.target=self
        let cursor=submenu.addItem(withTitle:"显示助手光标",action:#selector(toggleCursor),keyEquivalent:"")
        cursor.target=self
        cursor.state=ActionPointer.desktop.enabled ? .on:.off
        ActionPointer.desktop.visibilityMenu=cursor
        let autoExec=submenu.addItem(withTitle:"丝滑自动执行（高风险仍确认）",action:#selector(toggleAutoExecute(_:)),keyEquivalent:"")
        autoExec.target=self
        autoExec.state=session.autoExecute ? .on:.off
        let preview=submenu.addItem(withTitle:"说话时提前向 He 发送前台窗口",action:#selector(togglePreview(_:)),keyEquivalent:"")
        preview.target=self
        preview.state=session.earlyVision ? .on:.off
        let watch=submenu.addItem(withTitle:"聆听时自动看屏（前台窗口变化时发给 He）",action:#selector(toggleWatch),keyEquivalent:"")
        watch.target=self
        watch.state=session.automaticWatch ? .on:.off
        watch.toolTip="会消耗模型额度。双击 Esc 暂停至下次聆听，取消勾选可长期关闭。"
        session.watchChanged={ [weak watch] active in watch?.state=active ? .on:.off }
        let speak=submenu.addItem(withTitle:"语音播报回复",action:#selector(toggleSpeakReplies(_:)),keyEquivalent:"")
        speak.target=self
        speak.state=session.speakReplies ? .on:.off
        let shield=submenu.addItem(withTitle:"隐私防截屏保护",action:#selector(togglePrivacyShield(_:)),keyEquivalent:"")
        shield.target=self
        shield.state=session.privacyShieldEnabled ? .on:.off
        let undoItem=submenu.addItem(withTitle:"撤销上一步（⌘⇧Z）",action:#selector(undoLastStep),keyEquivalent:"z")
        undoItem.keyEquivalentModifierMask=[.command,.shift]
        undoItem.target=self
        submenu.addItem(withTitle:"急停当前任务（双击 Esc）",action:#selector(emergencyStopTask),keyEquivalent:"").target=self
        let placement=NSMenu()
        let anchor=submenu.addItem(withTitle:"浮窗位置",action:nil,keyEquivalent:"")
        anchor.submenu=placement
        placement.addItem(withTitle:"顶部靠左",action:#selector(leftStrip),keyEquivalent:"").target=self
        placement.addItem(withTitle:"顶部居中",action:#selector(resetStrip),keyEquivalent:"").target=self
        placement.addItem(withTitle:"顶部靠右",action:#selector(rightStrip),keyEquivalent:"").target=self
        submenu.addItem(withTitle:"关闭设置",action:#selector(collapse),keyEquivalent:"w").target=self
        submenu.addItem(.separator())
        submenu.addItem(withTitle:"权限引导…",action:#selector(showOnboarding),keyEquivalent:"").target=self
        submenu.addItem(withTitle:"检查更新…",action:#selector(checkForUpdates),keyEquivalent:"").target=self
        submenu.addItem(.separator())
        submenu.addItem(withTitle:"退出 Groudig",action:#selector(NSApplication.terminate(_:)),keyEquivalent:"q")
        NSApp.mainMenu=menu
        let root=Panel(s:session,openCommandBar:{[weak self] in self?.toggleCommandBar()})
        window=NSWindow(contentRect:NSRect(x:0,y:0,width:436,height:706),styleMask:[.titled,.closable,.miniaturizable,.fullSizeContentView],backing:.buffered,defer:false)
        window.title="Groudig"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent=true
        window.isMovableByWindowBackground=true
        window.isReleasedWhenClosed=false
        window.delegate=self
        window.contentView=NSHostingView(rootView:root)
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        strip=VoiceStrip(session:session){[weak self] in self?.showPanel()}
        lyrics.state=strip.showLyrics ? .on:.off
        strip.presentFromDock()
        GlobalHotkeys.shared.onEmergencyStop={ [weak self] in
            self?.session.emergencyStop(reason:"双击 Esc 已急停")
        }
        GlobalHotkeys.shared.onToggleListening={ [weak self] in
            guard let self else {return}
            if self.strip.isDismissedToDock {
                self.strip.presentFromDock(resumeMic:true)
            } else {
                self.session.toggleMic()
            }
        }
        GlobalHotkeys.shared.onToggleCommandBar={ [weak self] in
            self?.strip?.toggleCommandBar()
        }
        GlobalHotkeys.shared.start()
        session.load()
    }
    @objc private func toggleDockPresence(){
        if strip.isDismissedToDock {
            strip.presentFromDock(resumeMic:true)
        } else {
            strip.dismissToDock()
        }
    }
    @objc private func toggleCommandBar(){strip?.toggleCommandBar()}
    @objc private func toggleAutoExecute(_ item:NSMenuItem){
        session.autoExecute.toggle()
        item.state=session.autoExecute ? .on:.off
    }
    @objc private func togglePreview(_ item:NSMenuItem){
        session.earlyVision.toggle()
        item.state=session.earlyVision ? .on:.off
    }
    @objc private func toggleWatch(){session.automaticWatch.toggle()}
    @objc private func toggleSpeakReplies(_ item:NSMenuItem){
        session.speakReplies.toggle()
        item.state=session.speakReplies ? .on:.off
    }
    @objc private func togglePrivacyShield(_ item:NSMenuItem){
        session.privacyShieldEnabled.toggle()
        item.state=session.privacyShieldEnabled ? .on:.off
    }
    @objc private func undoLastStep(){session.triggerUndoLast()}
    @objc private func emergencyStopTask(){session.emergencyStop()}
    @objc private func showOnboarding(){
        OnboardingWindowController.shared.show(heReady:{ [weak self] in self?.session.heReady ?? false })
    }
    @objc private func checkForUpdates(){
        UpdateController.shared.checkNow(userInitiated:true)
    }
    @objc private func toggleLyrics(_ item:NSMenuItem){
        strip.showLyrics.toggle()
        item.state=strip.showLyrics ? .on:.off
    }
    @objc private func toggleCursor(){
        ActionPointer.desktop.setEnabled(!ActionPointer.desktop.enabled)
    }
    @objc private func switchStrip(){strip.switchStyle()}
    @objc private func leftStrip(){strip.place(.left)}
    @objc private func rightStrip(){strip.place(.right)}
    @objc private func resetStrip(){strip.centerAtTop()}
    @objc private func showPanel() {
        if window.isMiniaturized {window.deminiaturize(nil)}
        if !window.isVisible, let screen=strip.screen ?? NSScreen.main {
            let area=screen.visibleFrame
            window.setFrameTopLeftPoint(NSPoint(x:round(area.midX-window.frame.width/2),
                y:round(area.midY+window.frame.height/2)))
        }
        NSApp.activate(ignoringOtherApps:true)
        window.makeKeyAndOrderFront(nil)
        strip.orderFrontRegardless()
    }
    @objc private func collapse(){
        window.orderOut(nil)
        strip.orderFrontRegardless()
    }
    func windowShouldClose(_ sender:NSWindow)->Bool {
        if sender === setupWindow {NSApp.terminate(nil);return false}
        collapse()
        return false
    }
    func applicationDidChangeScreenParameters(_ notification:Notification) {strip?.keepOnScreen()}
    private var terminating=false
    func applicationShouldHandleReopen(_ sender:NSApplication,hasVisibleWindows flag:Bool)->Bool {
        if let setupWindow {
            guide.refresh()
            if setupWindow.isMiniaturized {setupWindow.deminiaturize(nil)}
            setupWindow.makeKeyAndOrderFront(nil)
        } else if let strip {
            if strip.isDismissedToDock {
                strip.presentFromDock(resumeMic:true)
            } else {
                strip.dismissToDock()
            }
        }
        return false
    }
    func applicationShouldTerminate(_ sender:NSApplication)->NSApplication.TerminateReply {
        guard !terminating,let strip,!strip.isDismissedToDock,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            return .terminateNow
        }
        terminating=true
        window?.orderOut(nil)
        strip.dismissToDock {
            sender.reply(toApplicationShouldTerminate:true)
        }
        return .terminateLater
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender:NSApplication)->Bool {false}
    func applicationWillTerminate(_ notification:Notification) {session.quit()}
}
enum Palette {
    static let ink=Color(red:0.085,green:0.12,blue:0.18)
    static let secondary=Color(red:0.34,green:0.39,blue:0.47)
    static let blue=Color(red:0.035,green:0.37,blue:0.89)
    static let sky=Color(red:0.25,green:0.80,blue:1)
    static let ice=Color(red:0.945,green:0.97,blue:1)
}

struct Panel:View {
    @ObservedObject var s:Session
    @ObservedObject private var journal=ActionJournal.shared
    @ObservedObject private var memory=MemoryStore.shared
    @ObservedObject private var experience=InterfaceMemory.shared
    private var experienceMenu: some View {
        Menu {
            Toggle("学习并使用操作经验",isOn:$experience.enabled)
            Text("仅记录已核实的点击路线，保留 90 天")
            if experience.storageError {Text("无法更新本地经验文件，请检查文件权限")}
            Divider()
            ForEach(Array(Set(experience.routes.map(\.bundle))).sorted(),id:\.self) { bundle in
                let name=NSWorkspace.shared.urlForApplication(withBundleIdentifier:bundle)?
                    .deletingPathExtension().lastPathComponent ?? bundle
                Button("忘记「"+name+"」的操作经验"){experience.clear(bundle:bundle)}
            }
            Button("清空全部操作经验",role:.destructive){experience.clear()}
                .disabled(experience.routes.isEmpty && !experience.storageError)
        } label: {
            Text(experience.storageError ? "经验存储异常" :
                    (experience.enabled ? "操作经验 \(experience.routes.count)" : "经验已关"))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("只在本机保存操作特征。关闭后停止学习和使用，已有记录保留。")
    }
    var openCommandBar:()->Void = {}
    private var downloadTargetTier:WhisperTier? {
        if s.whisperTier == .small || s.whisperTier == .largeV3Turbo {
            return WhisperModelCatalog.shared.isInstalled(s.whisperTier) ? nil : s.whisperTier
        }
        if !WhisperModelCatalog.shared.isInstalled(.small) {return .small}
        if !WhisperModelCatalog.shared.isInstalled(.largeV3Turbo) {return .largeV3Turbo}
        return nil
    }
    private func compactWhisperLabel(_ tier:WhisperTier)->String {
        switch tier {
        case .auto: return "自动"
        case .base: return "Base"
        case .small: return "Small"
        case .largeV3Turbo: return "Turbo"
        }
    }
    var body:some View {
        VStack(spacing:0) {
            HStack {
                Text("Groudig").font(.system(size:14,weight:.semibold,design:.rounded))
                Spacer()
                Button {if !s.heReady && !s.connecting && !s.thinking {s.connect()}} label:{
                    HStack(spacing:5){
                        Circle().fill(s.heReady ? Color.green:Color.orange).frame(width:6,height:6)
                        Text(s.heReady ? "Helium Low" : (s.connecting ? "连接中":"重连 He"))
                            .font(.system(size:11,weight:.medium))
                    }.foregroundStyle(Palette.secondary)
                }.buttonStyle(.plain)
            }.padding(.leading,62).frame(height:38)
            Spacer(minLength:4)
            VoiceOrb(size:74,active:s.micOn,power:s.voiceLevel)
            Text(s.transcript.isEmpty ? (s.micOn ? "正在聆听" : "想打开什么？") : s.transcript)
                .font(.system(size:21,weight:.medium)).multilineTextAlignment(.center)
                .lineLimit(2).minimumScaleFactor(0.72).frame(height:50)
            Text(s.status).font(.system(size:12)).lineLimit(1).minimumScaleFactor(0.8)
                .foregroundStyle(Palette.secondary)
            HStack(spacing:8){
                Button(action:s.toggleMic){
                    Label(s.busy ? "停止聆听":"开始聆听",systemImage:s.busy ? "stop.fill":"mic.fill")
                        .font(.system(size:13.5,weight:.medium)).foregroundStyle(.white)
                        .padding(.horizontal,16).frame(height:34)
                        .background(s.busy ? Palette.ink:Palette.blue,in:Capsule())
                }.buttonStyle(.plain).keyboardShortcut(.space,modifiers:[]).disabled(s.model==nil)
                Button(action:openCommandBar){
                    Label("文字指令",systemImage:"keyboard")
                        .font(.system(size:12.5,weight:.medium)).foregroundStyle(Palette.ink)
                        .padding(.horizontal,12).frame(height:34)
                        .background(Color.black.opacity(0.06),in:Capsule())
                }.buttonStyle(.plain).help("打开文字指令栏（⌘⇧K）")
                if journal.canUndoLast {
                    Button {s.triggerUndoLast()} label:{
                        Label("撤销",systemImage:"arrow.uturn.backward")
                            .font(.system(size:12.5,weight:.medium)).foregroundStyle(Palette.blue)
                            .padding(.horizontal,11).frame(height:34)
                            .background(Palette.blue.opacity(0.1),in:Capsule())
                    }.buttonStyle(.plain).help(journal.describeLastUndo() ?? "撤销上一步操作")
                }
                if s.denied {
                    Button("麦克风设置"){NSWorkspace.shared.open(URL(string:"x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!)}
                }
                if !s.proposal.isEmpty {
                    Button("打开"+s.proposal.map(\.title).joined(separator:"、")){s.accept()}.disabled(s.appBusy)
                    Button("忽略"){s.ignoreProposal()}
                }
            }.padding(.vertical,10)
            Picker("指令处理",selection:$s.route){
                ForEach(Route.allCases,id:\.self){route in Text(route.rawValue).tag(route)}
            }.labelsHidden().pickerStyle(.segmented).disabled(s.busy).frame(width:245)
            Picker("收音范围",selection:$s.listeningRange){
                ForEach(ListeningRange.allCases,id:\.self){r in Text(r.rawValue).tag(r)}
            }.pickerStyle(.segmented).frame(width:372).padding(.top,6)
             .help("按声音大小过滤，无法识别说话人。误触时选仅近处大声，漏听时选较远。")
            Picker("光标速度",selection:$s.pointerSpeed){
                ForEach(PointerSpeed.allCases,id:\.self){spd in Text(spd.rawValue).tag(spd)}
            }.pickerStyle(.segmented).frame(width:372).padding(.top,6)
             .help("调节独立蓝色光标的飞行与执行节奏（类似 Skydive 速度档位）。")
            HStack(spacing:14){
                Toggle("丝滑自动执行",isOn:$s.autoExecute)
                    .help("自动完成点击、打字、滚动与跨应用操作；遇到付款、删除等高风险动作仍会弹窗确认。")
                Toggle("语音播报回复",isOn:$s.speakReplies)
                    .help("朗读助手回复（支持自然插话打断与分句低延迟播报）。")
                Toggle("隐私防截屏",isOn:$s.privacyShieldEnabled)
                    .help("自动拦截密码管理器、银行及敏感隐私窗口的截屏发送。")
            }.toggleStyle(.checkbox).font(.system(size:11.5)).padding(.top,8)
            VStack(spacing:6){
                Picker("语音识别",selection:$s.whisperTier){
                    ForEach(WhisperTier.allCases){tier in Text(compactWhisperLabel(tier)).tag(tier)}
                }.pickerStyle(.segmented).labelsHidden()
                HStack(spacing:6){
                    Text("识别：\(s.whisperModelStatus)")
                        .lineLimit(1).truncationMode(.tail)
                    Spacer()
                    if let progress=s.whisperDownloadProgress {
                        Button("取消 \(Int((progress*100).rounded()))%"){s.cancelWhisperDownload()}
                            .font(.system(size:10.5,weight:.medium))
                            .controlSize(.mini)
                    } else if let target=downloadTargetTier {
                        Button("下载 \(compactWhisperLabel(target))"){s.downloadWhisperModel(target)}
                            .font(.system(size:10.5,weight:.medium))
                            .controlSize(.mini)
                            .help("下载 \(target.displayName) 到本地以大幅提升中英混合识别率")
                    }
                }.font(.system(size:10.5)).foregroundStyle(Palette.secondary)
                HStack(spacing:6){
                    Text("音色：\(VoiceSpeaker.shared.activeVoiceName)")
                        .lineLimit(1).truncationMode(.tail)
                    Spacer()
                    experienceMenu
                    Text("偏好 \(memory.items.count)")
                    Button("清空"){memory.clearAll()}
                        .buttonStyle(.link)
                        .font(.system(size:10.5))
                        .disabled(memory.items.isEmpty)
                }.font(.system(size:10.5)).foregroundStyle(Palette.secondary)
            }
            .padding(.horizontal,10).padding(.vertical,7)
            .background(Color.black.opacity(0.035),in:RoundedRectangle(cornerRadius:8,style:.continuous))
            .padding(.top,8)
            Spacer(minLength:8)
            Divider()
            Group {
                if s.trace.isEmpty {
                    VStack(alignment:.leading,spacing:8){
                        hint("bolt","说出你的需求",s.route == .offline ? "本地口令":"He 判断如何回应")
                        hint("sparkles","一步步教我开启深色模式","交互式教学")
                        Text(s.extra.isEmpty ? "联网时附近谈话也可能被转写并发送给 He" : s.extra)
                            .font(.system(size:11)).foregroundStyle(Palette.secondary)
                    }
                } else {
                    VStack(spacing:8){
                        HStack(spacing:4){
                            metric("开口到激活",s.firstAction.flatMap{t in s.detected.map{t-$0}})
                            metric("命中到激活",s.applied)
                            metric((s.beforeEnd ?? 0)<0 ? "晚于句末":"早于句末",s.speaking ? nil:s.beforeEnd.map{abs($0)})
                            metric("He 首字",s.heFirst)
                        }
                        ScrollView{
                            VStack(spacing:4){
                                ForEach(Array(s.trace.reversed())){e in
                                    HStack{
                                        Image(systemName:e.icon).frame(width:15).foregroundStyle(Palette.blue)
                                        Text(e.label); Spacer();Text(e.time).monospacedDigit()
                                    }.font(.system(size:11)).foregroundStyle(Palette.secondary)
                                }
                            }
                        }
                    }.padding(.vertical,8)
                }
            }.frame(maxWidth:.infinity, minHeight:96,maxHeight:96,alignment:.leading)
            Divider()
            HStack(spacing:5) {
                Image(systemName:s.micOn ? "mic.fill":"mic.slash")
                Text(s.micOn ? "持续聆听 · 已听 \(s.sentenceCount) 句" : "麦克风已关闭")
                Spacer()
                Text("双击 Esc 急停 · ⌃Space 聆听 · ⌘⇧K 文字")
            }.font(.system(size:10.5)).foregroundStyle(Palette.secondary).frame(height:34)
        }
        .padding(.horizontal,20).frame(width:436,height:706)
        .foregroundStyle(Palette.ink)
        .background(LinearGradient(colors:[Palette.ice,.white,.white],startPoint:.top,endPoint:.bottom))
        .preferredColorScheme(.light)
    }
    func hint(_ icon:String,_ command:String,_ detail:String)->some View {
        HStack {
            Image(systemName:icon).frame(width:16).foregroundStyle(Palette.blue)
            Text(command)
            Spacer()
            Text(detail).foregroundStyle(Palette.secondary)
        }.font(.system(size:12))
    }
    func metric(_ name:String,_ value:Double?)->some View {
        VStack(alignment:.leading,spacing:2) {
            Text(name).font(.system(size:10)).foregroundStyle(Palette.secondary)
            Text(value.map{ms($0)+" ms"} ?? "—").font(.system(size:13,weight:.medium)).monospacedDigit()
        }.frame(maxWidth:.infinity,alignment:.leading)
    }
}
