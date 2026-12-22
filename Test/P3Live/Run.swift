import ScreenCaptureKit
import SwiftUI
import AVFoundation

@main @MainActor final class P3Run {
    let s=Session()
    lazy var strip=VoiceStrip(session:s,showPanel:{})
    var browser:NSRunningApplication?
    let panel=NSWindow(contentRect:NSRect(x:0,y:0,width:940,height:540),styleMask:[.titled],backing:.buffered,defer:false)
    var start=0.0,voiceStart=0.0
    var done=false
    var frames=0
    static func main(){
        let app=NSApplication.shared
        app.setActivationPolicy(.accessory)
        Task { @MainActor in
            let r=P3Run()
            do {
                for round in CommandLine.arguments.dropFirst() {
                    try await r.run(round)
                    fflush(stdout)
                    try await Task.sleep(nanoseconds:420_000_000)
                }
            } catch {print("ERROR",error);r.s.quit();exit(1)}
            r.s.quit();exit(0)
        }
        app.run()
    }
    func stamp(_ str:String){print(String(format:"%.3f",now()-start),str);fflush(stdout)}
    let output=ProcessInfo.processInfo.environment["P3_RUN"]!
    var roundName=""
    func run(_ number:String) async throws {
        roundName="P3Live"+number
        voiceStart=0
        done=false
        frames=0
        print("BEGIN",number)
        fflush(stdout)
        print("ROUND",number,"ARCHIVE",InterfaceMemory.shared.routes.count)

        if s.model==nil {
            s.model=try SpeechModel()
            s.connect()
            GlobalHotkeys.shared.start()
        }
        while s.connecting {try await Task.sleep(nanoseconds:120_000_000)}
        guard s.heReady else {throw Problem(s.extra)}
        strip.showLyrics=true;strip.centerAtTop();strip.orderFrontRegardless()
        let url=URL(fileURLWithPath:FileManager.default.currentDirectoryPath+"/.build/P3Palette.app")
        let config=NSWorkspace.OpenConfiguration()
        let eventFile=output+"/"+roundName+"-events.log"
        let fixture=["1":"1","7":"move","8":"scroll","9":"scroll","10":"hover","11":"input","12":"input","13":"hover"]
        config.arguments=[eventFile,fixture[number] ?? "2"]
        config.activates=true
        config.createsNewApplicationInstance=true
        let target=try await NSWorkspace.shared.openApplication(at:url,configuration:config)
        browser=target
        defer {if !target.isTerminated {_ = target.terminate()}}
        try await Task.sleep(nanoseconds:950_000_000)
        print("BUNDLE",target.bundleIdentifier ?? "nil");print("ACCESS",AXIsProcessTrusted(),CGPreflightScreenCaptureAccess(),target.localizedName ?? "")
        guard target.bundleURL?.standardizedFileURL.path==url.standardizedFileURL.path else {throw Problem("测试程序路径不匹配")}
        guard AXIsProcessTrusted(),CGPreflightScreenCaptureAccess() else {throw Problem("测试权限未就绪")}
        let bg=NSView(frame:NSScreen.main!.frame)
        bg.wantsLayer=true;bg.layer?.backgroundColor=NSColor(srgbRed:0.066,green:0.078,blue:0.115,alpha:1).cgColor
        panel.styleMask=[.borderless]
        panel.level=NSWindow.Level(rawValue:-12)
        panel.collectionBehavior=[.canJoinAllSpaces,.fullScreenAuxiliary]
        panel.setFrame(NSScreen.main!.frame,display:true);panel.contentView=bg
        let info=NSTextField(labelWithString:"")
        info.frame=NSRect(x:48,y:84,width:1100,height:35);info.font=NSFont.monospacedSystemFont(ofSize:15,weight:.medium);info.textColor = .white
        bg.addSubview(info);panel.orderFront(nil)
        let timing=NSTextField(labelWithString:"")
        timing.font=NSFont.systemFont(ofSize:21,weight:.semibold)
        timing.textColor=NSColor(srgbRed:0.48,green:0.85,blue:1,alpha:1)
        timing.frame=NSRect(x:48,y:120,width:1150,height:40)
        bg.addSubview(timing)
        guard let tailOffset=Double(ProcessInfo.processInfo.environment["P3_AUDIO_END_"+number] ?? "") else {throw Problem("没有配音计时数据")}
        print("AUDIO_TAIL",tailOffset)
        var down:Double?
        var second:Double?
        var checkAt=0.0
        var sawPointer=false
        var first:CGPoint?,maxD:CGFloat=0,samples=0,activeSamples=0
        let method=["5":"并行预判","6":"串行对照","7":"目标换位","8":"滚动后点击","9":"点击后滚动",
                    "10":"悬停后点击","11":"点击后输入","12":"输入后点击","13":"点击后悬停"][number] ??
            "He 首击预判 · 本地复核画面"
        let watcher=Task { @MainActor in
            while !Task.isCancelled {
                let pt=NSEvent.mouseLocation
                if first==nil {first=pt}
                if !sawPointer && ActionPointer.desktop.isVisible && ActionPointer.desktop.alphaValue>0.05 {
                    sawPointer=true;print("FIRST_POINTER",now());fflush(stdout)
                }
                if self.voiceStart>0 {
                    let end=self.voiceStart+tailOffset
                    if second==nil && now()>checkAt {
                        checkAt=now()+0.055
                        if let lines=try? String(contentsOfFile:eventFile,encoding:.utf8) {
                            let taps=lines.split(separator:"\n").filter{$0.contains("NSEventType down")}.compactMap{Double($0.split(separator:" ")[0])}
                            down=taps.first
                            second=taps.dropFirst().first
                        }
                    }
                    if let down,let second {timing.stringValue=String(format:"说完 → 首次点击    %.0f ms       两次点击间隔    %.0f ms",(down-end)*1000,(second-down)*1000)}
                    else if let down {timing.stringValue=String(format:"配音结束 → 窗口收到鼠标按下    %.0f ms",(down-end)*1000)}
                    else if now()<end {timing.stringValue="AI 配音中"}
                    else {timing.stringValue=String(format:"配音已结束    +%.2f s",now()-end)}
                }
                samples+=1
                if target.isActive {activeSamples+=1}
                maxD=max(maxD,hypot(pt.x-first!.x,pt.y-first!.y))
                info.stringValue="第 "+number+" 轮   ·   "+(number=="3" ? "中途改口" : (number=="4" ? "说完再看屏" : method))+"       "+String(format:"系统鼠标   X %.1f   Y %.1f      最大位移  %.1f pt",pt.x,pt.y,maxD)
                try await Task.sleep(nanoseconds:10_000_000)
            }
        }
        defer {watcher.cancel();print("ACTIVE SAMPLES",activeSamples);print("MOUSE",first as Any,"max delta",maxD,"samples",samples)}
        s.serialTest=number=="6"
        s.autoExecute=true;s.earlyVision=number != "4"
        // Only raise this run's own palette. After speech starts, abort on focus changes.
        let ax=AXUIElementCreateApplication(target.processIdentifier)
        var stable=0
        var requested=false
        for tick in 0..<45 {
            guard !target.isTerminated else {throw Problem("测试程序已退出")}
            let active=target.isActive && NSWorkspace.shared.frontmostApplication?.processIdentifier==target.processIdentifier
            var raw:CFTypeRef?
            let err=AXUIElementCopyAttributeValue(ax,kAXWindowsAttribute as CFString,&raw)
            let win=(raw as? [AXUIElement])?.first
            if tick==0 {print("INITIAL_FRONT",active,"AX",err.rawValue,win != nil)}
            if !active && !requested && tick>=3, let win {
                requested=true
                _=target.activate(options:[.activateAllWindows])
                print("AX_FOCUS",AXUIElementSetAttributeValue(ax,kAXFrontmostAttribute as CFString,kCFBooleanTrue).rawValue,
                      AXUIElementPerformAction(win,kAXRaiseAction as CFString).rawValue)
            }
            stable = active && win != nil ? stable+1:0
            if stable>=4 {break}
            try await Task.sleep(nanoseconds:80_000_000)
        }
        guard stable>=4 else {throw Problem("无法确认测试窗口处于前台")}
        print("FOCUS_VERIFIED",target.processIdentifier)
        let preview=s.previewWindow!
        s.previewWindow={app in
            guard app.processIdentifier==target.processIdentifier else {throw Problem("测试窗口已切换")}
            return try await preview(app)
        }
        ActionPointer.desktop.homeAnchor=strip.orbAnchorOnScreen()
        print("READY",s.earlyVision)

        s.micOn=true
        ActionPointer.desktop.setEnabled(true)
        s.speakReplies=false
        let action=s.desktopAction!
        s.desktopAction={app,words,he,decision in
            self.stamp("MODEL "+words+" "+String(describing:decision))
            guard target.isActive,app?.processIdentifier==target.processIdentifier else {throw Problem("测试窗口已切换")}
            return try await action(app,words,he,decision)
        }
        let changed=s.taskChanged
        defer {s.micOn=false;s.taskChanged=changed;s.desktopAction=action;s.previewWindow=preview}
        s.taskChanged={ [weak self] label in changed?(label);self?.stamp("TASK "+label) }
        let audio=ProcessInfo.processInfo.environment["P3_AUDIO_"+number]!
        let file=try AVAudioFile(forReading:URL(fileURLWithPath:audio))
        let chunk=AVAudioFrameCount(file.processingFormat.sampleRate*0.02)
        let block=AVAudioPCMBuffer(pcmFormat:file.processingFormat,frameCapacity:chunk)!
        let decoder=try ConversationDecoder(s.model!)
        let converter=try Resampler(file.processingFormat)
        var meter=VoiceMeter()
        start=now()
        let record=Task {try await self.record()}
        defer {record.cancel()}
        let watch=ProcessInfo.processInfo.environment["P3_WATCH"]=="1"
        func waitForObservation() async throws -> String {
            let deadline=now()+30
            while now()<deadline && target.isActive && s.watchEnabled {
                if let text=await s.screenWatch?.verifiedNote() {
                    stamp("WATCH "+text)
                    s.publishExternalCaption(text,speak:false)
                    return text
                }
                try await Task.sleep(nanoseconds:250_000_000)
            }
            throw Problem("未取到前台测试窗口的有效观察结果 "+s.watchLabel)
        }
        if watch {
            guard s.watchEnabled else {throw Problem("聆听开始后未自动看屏")}
            stamp("WATCH_AUTO")
            _=try await waitForObservation()
            guard !(try String(contentsOfFile:eventFile,encoding:.utf8)).contains("NSEventType down") else {
                throw Problem("观察时发生了意外点击")
            }
        }
        try await Task.sleep(nanoseconds:850_000_000)
        guard target.isActive, NSWorkspace.shared.frontmostApplication?.processIdentifier==target.processIdentifier else {throw Problem("开始配音前已切换窗口")}
        voiceStart=now();print("ORIGIN",start);print("VOICE_START",voiceStart);stamp("AUDIO")
        while file.framePosition<file.length {
            try file.read(into:block,frameCount:chunk)
            let delay=voiceStart+Double(file.framePosition)/file.processingFormat.sampleRate-now()
            if delay>0 {try await Task.sleep(nanoseconds:UInt64(delay*1e9))}
            s.voiceLevel=meter.read(block)
            let pcm=try converter.convert(block)
            if pcm.frameLength>0,let event=try decoder.feed(pcm.int16ChannelData![0],Int(pcm.frameLength),at:now()){if target.isTerminated || !target.isActive {throw Problem("测试窗口已切换")};s.testFeed(event)}
        }
        s.voiceLevel=0
        let zero=[Int16](repeating:0,count:320)
        for _ in 0..<65 {
            if let event=try zero.withUnsafeBufferPointer({try decoder.feed($0.baseAddress!,320,at:now())}){
                if event.finished {stamp("utterance end");print("decoded",event.fast,event.free)}
                if target.isTerminated || !target.isActive {throw Problem("测试窗口已切换")};s.testFeed(event)
                if event.finished {break}
            }
            try await Task.sleep(nanoseconds:20_000_000)
        }
        let deadline=now()+60
        while s.appBusy {
            guard now()<deadline else {throw Problem("执行超时")}
            try await Task.sleep(nanoseconds:40_000_000)
        }
        stamp("END "+s.status);print(s.trace.map{$0.label})
        if watch {
            _=try await waitForObservation()
            try await Task.sleep(nanoseconds:2_000_000_000)
            s.emergencyStop()
            s.syncWatch()
            guard !s.watchEnabled,s.screenWatch==nil,s.automaticWatch else {throw Problem("急停未关闭本次看屏")}
            stamp("WATCH_STOPPED")
            s.micOn=false
            s.micOn=true
            guard s.watchEnabled else {throw Problem("下一次聆听没有自动看屏")}
            s.micOn=false
            guard !s.watchEnabled else {throw Problem("停麦后看屏仍在运行")}
            stamp("WATCH_RESUMED_AND_STOPPED_WITH_MIC")
        }
        try await Task.sleep(nanoseconds:3300_000_000)
        done=true;try await record.value
        print("recorded",frames,"SAVED",InterfaceMemory.shared.routes.count,"uses",InterfaceMemory.shared.routes.first?.uses ?? 0)
    }
    func record() async throws {
        while !done && !Task.isCancelled {
            let src=try await SCShareableContent.excludingDesktopWindows(true,onScreenWindowsOnly:true)
            guard let display=src.displays.first(where:{$0.displayID==CGMainDisplayID()}) else {throw Problem("未找到显示器")}
            let windows=src.windows.filter { w in
                guard let pid=w.owningApplication?.processID else {return false}
                return pid==ProcessInfo.processInfo.processIdentifier || pid==browser?.processIdentifier
            }
            let cfg=SCStreamConfiguration()
            cfg.width=display.width;cfg.height=display.height;cfg.showsCursor=true
            guard let image=try? await SCScreenshotManager.captureImage(contentFilter:SCContentFilter(display:display,including:windows),configuration:cfg) else {try await Task.sleep(nanoseconds:100_000_000);continue}
            let idx=Int((now()-start)*25)
            try autoreleasepool {
                try NSBitmapImageRep(cgImage:image).representation(using:.jpeg,properties:[.compressionFactor:0.88])!.write(to:URL(fileURLWithPath:String(format:output+"/"+roundName+"-frames/%05d.jpg",idx)))
            }
            frames+=1;try await Task.sleep(nanoseconds:16_000_000)
        }
    }
}
extension Session {func testFeed(_ event:Sample) {
            if event.finished {print("FINAL",now(),event.silence,event.shortEndpoint,event.free);fflush(stdout)}
            receive(event)
        }}

