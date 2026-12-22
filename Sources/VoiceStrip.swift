import SwiftUI
import AppKit

final class StripPress:ObservableObject {
    enum Part {case orb,bar}
    @Published var part:Part?
    private var started=0.0
    private var release:Task<Void,Never>?
    func begin(_ target:Part){
        release?.cancel()
        started=now()
        part=target
    }
    func end(){
        guard part != nil else {return}
        release?.cancel()
        let delay=max(0,0.085-(now()-started))
        release=Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds:UInt64(delay*1e9))
            if !Task.isCancelled {self?.part=nil}
        }
    }
}

private extension View {
    func pressedShape(_ down:Bool,stretch:CGFloat,compression:CGFloat)->some View {
        scaleEffect(x:down ? stretch:1,y:down ? compression:1)
            .offset(y:down ? 1:0)
            .animation(down ? .easeOut(duration:0.085):.spring(response:0.26,dampingFraction:0.68),value:down)
    }
}

private struct StripGlass:NSViewRepresentable {
    func makeNSView(context:Context)->NSVisualEffectView {
        let glass=NSVisualEffectView()
        glass.blendingMode = .behindWindow
        glass.material = .hudWindow
        glass.appearance=NSAppearance(named:.darkAqua)
        glass.state = .active
        glass.wantsLayer=true
        glass.layer?.cornerRadius=18
        glass.layer?.masksToBounds=true
        return glass
    }
    func updateNSView(_ view:NSVisualEffectView,context:Context){}
}

final class VoiceStrip:NSPanel {
    private let press=StripPress()
    override func sendEvent(_ event:NSEvent){
        switch event.type {
        case .leftMouseDown:
            let point=event.locationInWindow
            if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                if !voiceOnly || point.y<=30 {press.begin(.bar)}
                else if hypot(point.x-frame.width/2,point.y-49)<=24 {press.begin(.orb)}
            }
        case .leftMouseUp,.leftMouseDragged:press.end()
        default:break
        }
        super.sendEvent(event)
    }
    private let pointer=ActionPointer.desktop
    private let lyrics=LiveLyrics()
    private let historyDrawer=HistoryDrawer()
    private lazy var commandBar=CommandBarPanel(
        onSubmit:{ [weak self] text in self?.handleTextCommand(text) },
        onCancel:{ [weak self] in self?.hideCommandBar() },
        onVoiceMode:{ [weak self] in self?.switchInputMode(.voice) }
    )
    private var previousAppBeforeBar:NSRunningApplication?
    private(set) var isDismissedToDock=false
    private static let lyricsKey="GroudigShowLyrics"
    var showLyrics=UserDefaults.standard.object(forKey:VoiceStrip.lyricsKey) as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(showLyrics,forKey:Self.lyricsKey)
            if !showLyrics {lyrics.clear()}
        }
    }
    private static let locationKey = "GroudigVoiceStrip"
    private static let styleKey="GroudigVoiceOnly"
    private var voiceOnly=UserDefaults.standard.object(forKey:VoiceStrip.styleKey) as? Bool ?? true
    private let session:Session
    private let showPanel:()->Void
    override var canBecomeKey:Bool { false }
    override var canBecomeMain:Bool { false }

    init(session:Session, showPanel:@escaping ()->Void) {
        self.session=session
        self.showPanel=showPanel
        super.init(contentRect:NSRect(x:0,y:0,width:240,height:36),
                   styleMask:[.borderless,.nonactivatingPanel],backing:.buffered,defer:false)
        title="Groudig 语音浮窗"
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces,.fullScreenAuxiliary,.ignoresCycle,.stationary]
        isFloatingPanel=true
        hidesOnDeactivate=false
        isReleasedWhenClosed=false
        isOpaque=false
        backgroundColor = .clear
        hasShadow=true
        animationBehavior = .none
        session.taskChanged={ [weak self] label in
            guard let self,self.voiceOnly,let display=self.screen ?? NSScreen.main else {return}
            let size=VoiceOnlyView.size(for:label)
            guard size != self.frame.size else {return}
            self.snap?.cancel()
            let origin=self.topOrigin(self.position,on:display,size:size)
            self.setFrame(NSRect(origin:origin,size:size),display:true)
            self.invalidateShadow()
        }
        pointer.startDesktop()
        pointer.onStep={ [weak session,weak self] label,index,count,point in
            self?.lyrics.avoidClick(point)
            let step=count>1 ? "\(index)/\(count) · " : ""
            session?.showTask(step+"正在点击 "+label)
        }
        lyrics.onDismiss={ [weak session] number in session?.dismissReply(number) }
        lyrics.onQuickAction={ [weak self] command in
            guard let self else {return}
            self.lyrics.clear()
            switch command {
            case "__dismiss__":
                self.session.dismissCurrentReply()
            case "取消":
                self.session.emergencyStop(reason:"已取消操作")
            case "继续":
                if !self.session.proposal.isEmpty {
                    self.session.accept()
                } else if self.session.steeringPaused {
                    self.session.resumePausedTask(explicit:true)
                } else {
                    self.session.submitText("继续")
                }
            default:
                self.session.submitText(command)
            }
        }
        session.captionChanged={ [weak self] text,turn,seconds in
            guard let self,self.showLyrics else {return}
            if text.isEmpty {self.lyrics.clear()}
            else {
                self.lyrics.show(
                    text,
                    turn:turn,
                    screen:self.screen,
                    seconds:seconds,
                    tone:self.session.lastCaptionTone,
                    actions:self.session.lastCaptionActions
                )
            }
        }
        session.prewarmApp={ @MainActor url in
            let entry=ApplicationNames.loadBundleEntry(at:url)
            let bundleID=entry?.bundleID ?? Bundle(url:url)?.bundleIdentifier
            let name=url.deletingPathExtension().lastPathComponent
            var names=Set([name])
            if let bundleID {names.insert(bundleID)}
            if let entry {names.formUnion(entry.identityNames.union(entry.localizedNames))}
            guard !Task.isCancelled,bundleID != Bundle.main.bundleIdentifier,
                  names.allSatisfy({PrivacyShield.shared.blockReason(appName:$0,bundleID:bundleID ?? "",windowTitle:"")==nil})
                  else {return}
            let workspace=NSWorkspace.shared
            if let running=workspace.runningApplications.first(where:{$0.bundleURL==url}) {
                guard CGPreflightScreenCaptureAccess(),DesktopEngine.shared.hasOnScreenWindow(for:running),
                      PrivacyShield.shared.blockReason(app:running,windowTitle:"")==nil else {return}
                _ = try? await DesktopEngine.shared.capture(preferredApp:running,fullScreen:false,windowOnly:false)
            } else {
                let config=NSWorkspace.OpenConfiguration()
                config.activates=false
                _ = try? await workspace.openApplication(at:url,configuration:config)
            }
        }
        session.previewWindow={ [weak self] app in
            guard let self,app.processIdentifier==NSWorkspace.shared.frontmostApplication?.processIdentifier,
                  app.processIdentifier != ProcessInfo.processInfo.processIdentifier else {throw Problem("前台窗口已切换")}
            if let blocked=self.privacyBlockReason(for:app) {throw Problem(blocked)}
            let frame=try await DesktopEngine.shared.capture(preferredApp:app,windowOnly:true)
            try Task.checkCancellation()
            if self.privacyBlockReason(for:app) != nil ||
               PrivacyShield.shared.blockReason(app:app,windowTitle:frame.windowTitle) != nil {
                throw Problem("目标窗口受隐私保护，已停止查看")
            }
            guard !frame.isFullScreen else {
                throw Problem("全屏窗口不支持单窗口预取")
            }
            guard frame.app?.processIdentifier==app.processIdentifier,frame.windowID != nil,
                  NSWorkspace.shared.frontmostApplication?.processIdentifier==app.processIdentifier else {
                throw Problem("前台窗口已切换，已停止查看")
            }
            return frame
        }
        session.desktopAction={ [weak self] app,words,he,initial in
            guard let self else {throw Problem("浮窗已关闭")}
            return try await self.planDesktop(app,words:words,he:he,initial:initial)
        }
        session.instantDesktopAction={ [weak self] app,words,decision in
            guard let self else {throw Problem("浮窗已关闭")}
            return try await self.executeInstantDesktop(app,words:words,decision:decision)
        }
        session.visualClick={ [weak self] app,words,client in
            guard let self else {throw Problem("浮窗已关闭")}
            if let blocked=PrivacyShield.shared.blockReason(app:app,windowTitle:self.activeWindowTitle(for:app)) {
                self.session.log("隐私保护已拦截单次视觉截屏","lock.shield.fill")
                return blocked
            }
            return try await self.pointer.look(app,task:words,he:client,from:self.frame){labels in
                self.session.showTask("待确认点击 "+labels.joined(separator:" → "))
                let alert=NSAlert()
                alert.messageText="确认在"+(app.localizedName ?? "目标窗口")+"中点击？"
                alert.informativeText=words+"\n"+labels.joined(separator:" → ")
                alert.addButton(withTitle:"取消")
                alert.addButton(withTitle:"执行")
                NSApp.activate(ignoringOtherApps:true)
                return alert.runModal() == .alertSecondButtonReturn
            }
        }
        session.pressButtons={ [weak self] app,buttons in
            guard let self else {throw Problem("浮窗已关闭")}
            try await self.pointer.press(in:app,labels:buttons,from:self.frame)
        }
        session.pointToApplication={ [weak self] target in
            guard let self else {return}
            self.pointer.point(to:target,from:self.frame)
        }
        session.onSwitchMode={ [weak self] mode in
            self?.switchInputMode(mode)
        }
        session.onDismissToDock={ [weak self] in
            self?.dismissToDock()
        }
        session.onUndoLast={ [weak self] in
            guard let self else {throw Problem("浮窗已关闭")}
            return try await self.undoLastAction()
        }
        TeachCoach.shared.onStatus={ [weak session] text in
            session?.showTask(text)
        }
        TeachCoach.shared.onCaption={ [weak session] text in
            session?.publishExternalCaption(text,speak:true)
        }
        TeachCoach.shared.onFinished={ [weak session] reason in
            guard let session else {return}
            session.showTask("")
            if !reason.isEmpty {
                session.status=reason
                session.log(reason,"graduationcap")
            }
        }
        TeachCoach.shared.onRequestNextStep={ [weak self] goal,completed,stepIndex,app in
            guard let self else {return .stop(reason:"浮窗已关闭")}
            return try await self.requestNextTeachStep(goal:goal,completedSteps:completed,stepIndex:stepIndex,app:app)
        }
        let restored=setFrameUsingName(Self.locationKey,force:true)
        if restored {
            if let saved=UserDefaults.standard.string(forKey:Self.slotKey),let slot=Slot(rawValue:saved) {
                position=slot
            } else if let screen {position=nearest(frame.midX,on:screen)}
        }
        installStyle()
    }

    func orbAnchorOnScreen()->CGPoint {
        if voiceOnly {
            return CGPoint(x:frame.midX,y:frame.maxY-31)
        }
        return CGPoint(x:frame.midX,y:frame.midY)
    }

    func presentFromDock(openTextBar:Bool=false,resumeMic:Bool=false){
        let display=screen ?? NSScreen.main ?? NSScreen.screens.first
        if let display {
            setFrameOrigin(topOrigin(position,on:display,size:frame.size))
        }
        isDismissedToDock=false
        alphaValue=0
        orderFrontRegardless()
        let target=orbAnchorOnScreen()
        pointer.homeAnchor=target
        HexFlight.shared.flyIn(to:target,on:display,onProgress:{ [weak self] progress in
            guard let self else {return}
            if progress>=0.76 {
                self.alphaValue=min(1,CGFloat((progress-0.76)/0.24))
            }
        }){ [weak self] in
            guard let self else {return}
            self.alphaValue=1
            self.orderFrontRegardless()
            if openTextBar {
                self.session.stopListeningForTextMode()
                self.showCommandBar()
            } else if resumeMic && !self.session.micOn && self.session.model != nil {
                self.session.start()
            }
        }
    }

    func toggleHistoryDrawer(){
        historyDrawer.toggle(near:frame)
    }

    func dismissToDock(completion:(()->Void)?=nil){
        guard !isDismissedToDock else {completion?();return}
        isDismissedToDock=true
        let start=orbAnchorOnScreen()
        let display=screen ?? NSScreen.main ?? NSScreen.screens.first
        commandBar.orderOut(nil)
        historyDrawer.hide()
        lyrics.clear()
        session.cancel()
        pointer.hideImmediately()
        orderOut(nil)
        HexFlight.shared.flyOut(from:start,on:display,completion:completion)
    }

    func switchInputMode(_ mode:Helium.InputMode){
        if isDismissedToDock {
            presentFromDock(openTextBar:mode == .text,resumeMic:mode == .voice)
            return
        }
        switch mode {
        case .text:
            session.stopListeningForTextMode()
            showCommandBar()
            session.showModeMessage("已切换到文字模式，请直接输入指令。")
        case .voice:
            hideCommandBar()
            if !session.micOn && session.model != nil {
                session.start()
            }
            session.showModeMessage("已切回语音模式，请直接说话。")
        }
    }

    private func showCommandBar(){
        let pausedForSteer=session.appBusy && session.pauseForSteering(reason:"已暂停 · 输入插话或纠偏")
        let front=NSWorkspace.shared.frontmostApplication
        if front?.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            previousAppBeforeBar=front
        }
        commandBar.show(below:frame,steering:pausedForSteer || session.steeringPaused)
    }

    func toggleCommandBar(){
        if isDismissedToDock {
            presentFromDock(openTextBar:true)
            return
        }
        if commandBar.isVisible {
            hideCommandBar()
        } else {
            showCommandBar()
        }
    }
    func hideCommandBar(){
        commandBar.orderOut(nil)
        if let prev=previousAppBeforeBar,!prev.isTerminated {
            prev.activate()
        }
        if session.steeringPaused {
            session.resumePausedTask()
        }
    }
    private func handleTextCommand(_ text:String){
        commandBar.orderOut(nil)
        if let prev=previousAppBeforeBar,!prev.isTerminated {
            prev.activate()
        }
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds:90_000_000)
            self?.session.submitText(text)
        }
    }

    private func confirmAction(title:String,detail:String,actionTitle:String="执行",reason:String?=nil)->Bool {
        if session.autoExecute && reason==nil {return true}
        session.showTask("待确认 · "+title)
        let alert=NSAlert()
        alert.messageText=reason.map{"\(title)（\($0)）"} ?? title
        alert.informativeText=detail
        alert.addButton(withTitle:"取消")
        alert.addButton(withTitle:actionTitle)
        NSApp.activate(ignoringOtherApps:true)
        return alert.runModal() == .alertSecondButtonReturn
    }

    private func resolveAppURL(_ rawName:String)->URL? {
        ApplicationNames.resolveInstalled(rawName)
    }

    private func activeWindowTitle(for app:NSRunningApplication?)->String {
        guard let app,!app.isTerminated else {return ""}
        let pid=app.processIdentifier
        let appEl=AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl,0.2)
        for key in [kAXFocusedWindowAttribute,kAXMainWindowAttribute] {
            var winRef:CFTypeRef?
            if AXUIElementCopyAttributeValue(appEl,key as CFString,&winRef) == .success,
               let winRef,CFGetTypeID(winRef) == AXUIElementGetTypeID() {
                var titleRef:CFTypeRef?
                if AXUIElementCopyAttributeValue(winRef as! AXUIElement,kAXTitleAttribute as CFString,&titleRef) == .success,
                   let title=titleRef as? String,!title.isEmpty {
                    return title
                }
            }
        }
        if let rows=CGWindowListCopyWindowInfo([.optionOnScreenOnly,.excludeDesktopElements],kCGNullWindowID) as? [[String:Any]] {
            for row in rows where row[kCGWindowOwnerPID as String] as? pid_t == pid && row[kCGWindowLayer as String] as? Int == 0 {
                if let name=row[kCGWindowName as String] as? String,!name.isEmpty {return name}
            }
        }
        return ""
    }

    private func privacyBlockReason(for app:NSRunningApplication?)->String? {
        let selfPID=ProcessInfo.processInfo.processIdentifier
        let candidate:NSRunningApplication? = {
            if let app,app.processIdentifier != selfPID {return app}
            if let front=NSWorkspace.shared.frontmostApplication,front.processIdentifier != selfPID {return front}
            return nil
        }()
        return PrivacyShield.shared.blockReason(app:candidate,windowTitle:activeWindowTitle(for:candidate))
    }

    private func prepareModelImage(for snap:DesktopSnapshot)->(data:Data,mimeType:String) {
        if let rendered=try? VisualGrounding.renderSetOfMark(
            image:snap.cgImage,
            bounds:snap.cgRect,
            points:snap.points,
            roles:snap.hits.map(\.role)
        ) {
            return rendered
        }
        return (snap.imageData,snap.mimeType)
    }

    private func buildOverlays(from items:[Helium.AnnotationSpec],snap:DesktopSnapshot,zoom:ZoomRegion?)->[ScreenAnnotationItem] {
        items.map { item -> ScreenAnnotationItem in
            let nx:Int,ny:Int,nw:Int,nh:Int
            if let zoom {
                let mapped=zoom.mapRectToParent(localX:item.x,localY:item.y,localW:item.w ?? 96,localH:item.h ?? 44)
                nx=mapped.x; ny=mapped.y; nw=mapped.w; nh=mapped.h
            } else {
                nx=item.x; ny=item.y; nw=item.w ?? 96; nh=item.h ?? 44
            }
            let rect=snap.cocoaRect(normX:nx,normY:ny,normW:nw,normH:nh)
            let shape=item.shape?.trimmingCharacters(in:.whitespacesAndNewlines).lowercased() ?? "box"
            var fromPt:CGPoint?=nil
            var toPt:CGPoint?=nil
            if let fx=item.fromX,let fy=item.fromY {
                let mappedFrom=zoom?.mapToParent(localX:fx,localY:fy) ?? (fx,fy)
                fromPt=snap.cocoaPoint(normX:mappedFrom.0,normY:mappedFrom.1)
                toPt=CGPoint(x:rect.midX,y:rect.midY)
            }
            return ScreenAnnotationItem(
                rect:rect,
                label:item.label ?? "",
                shape:shape.isEmpty ? "box" : shape,
                fromPoint:fromPt,
                toPoint:toPt
            )
        }
    }

    private func captureTransition(
        frame:DesktopSnapshot?,
        tracker:WindowTracker,
        focusRect:CGRect?=nil,
        minWait:Double,
        maxWait:Double=1.4,
        reflex:AXReflexWaiter?=nil
    ) async throws ->(transition:String,changed:Bool,stable:Bool) {
        guard let frame, let before=FrameMonitor.fingerprint(of:frame.cgImage) else {
            reflex?.stop()
            return ("",true,false)
        }
        var signalElapsed:Double?=nil
        if let reflex {
            signalElapsed=await reflex.waitForSignal(timeout:min(minWait,0.12))
            reflex.stop()
        }
        let effectiveMinWait=AXReflexPolicy.resolvedMinWait(signalElapsed:signalElapsed,fallbackMinWait:minWait)
        let effectiveStable=AXReflexPolicy.resolvedStableSamples(signalFired:signalElapsed != nil,defaultSamples:2)
        let settled=try await FrameMonitor.waitUntilSettled(
            initial:before,
            minWait:effectiveMinWait,
            maxWait:maxWait,
            pollInterval:0.10,
            settleThreshold:0.008,
            stableSamplesRequired:effectiveStable,
            focusRect:focusRect
        ) {
            if let reason=self.privacyBlockReason(for:frame.app) {throw Problem(reason)}
            if frame.isFullScreen {
                return try await DesktopEngine.shared.capture(preferredApp:frame.app,fullScreen:true).cgImage
            }
            return try await tracker.sample(frame)
        }
        return (settled.transitionDescription,settled.changedFromInitial,settled.settled)
    }

    /// A moving clock elsewhere in the window should not invalidate a still-valid button.
    private func actionRegion(_ action:Helium.Decision,frame:DesktopSnapshot,zoom:ZoomRegion?) -> CGRect? {
        func region(_ id:Int?,_ x:Int?,_ y:Int?) -> CGRect? {
            let pt:(Int,Int)
            if let id,frame.points.indices.contains(id),frame.points[id].count>=3 {
                pt=(frame.points[id][1],frame.points[id][2])
            } else if let x,let y {
                pt=zoom?.mapToParent(localX:x,localY:y) ?? (x,y)
            } else {return nil}
            return CGRect(x:pt.0-55,y:pt.1-55,width:110,height:110)
        }
        switch action {
        case .click(let ids,let coords,_,_,_,_) where ids.count+coords.count==1:
            return region(ids.first,coords.first?.0,coords.first?.1)
        case .hover(let id,let x,let y,_),.type(_,let id,let x,let y,_,_,_):
            return region(id,x,y)
        case .scroll(_,_,let x,let y):
            return region(nil,x ?? 500,y ?? 500)
        default:return nil
        }
    }

    func undoLastAction() async throws ->String {
        guard let record=ActionJournal.shared.popLastUndo() else {
            return "暂无可撤销的操作。"
        }
        let targetApp:NSRunningApplication? = {
            if !record.bundleID.isEmpty,
               let match=NSRunningApplication.runningApplications(withBundleIdentifier:record.bundleID).first {
                return match
            }
            if !record.appName.isEmpty,
               let match=NSWorkspace.shared.runningApplications.first(where:{ $0.localizedName == record.appName }) {
                return match
            }
            return nil
        }()
        guard let targetApp,targetApp.processIdentifier != getpid(),privacyBlockReason(for:targetApp)==nil else {
            throw Problem("找不到原应用，已停止撤销")
        }
        let target=try await DesktopEngine.shared.capture(preferredApp:targetApp)
        let combo=record.undoHint.suggestedHotkey ?? "cmd+z"
        try await DesktopEngine.shared.performHotkey(combo,app:targetApp,windowID:target.windowID)
        InterfaceMemory.shared.undo(record.id)
        let appPrefix=record.appName.isEmpty ? "" : "\(record.appName) · "
        return "已撤销上一步（\(appPrefix)\(record.summary)）。"
    }

    private func requestNextTeachStep(
        goal:String,
        completedSteps:[String],
        stepIndex:Int,
        app:NSRunningApplication?
    ) async throws ->TeachStepResult {
        let selfPID=ProcessInfo.processInfo.processIdentifier
        let targetApp:NSRunningApplication? = {
            if let front=NSWorkspace.shared.frontmostApplication,front.processIdentifier != selfPID {return front}
            return app
        }()
        if let reason=privacyBlockReason(for:targetApp) {
            return .stop(reason:reason)
        }
        guard let he=session.activeHelium else {
            return .stop(reason:"He 未连接，已结束教学指引。")
        }
        let captured=try await DesktopEngine.shared.capture(preferredApp:targetApp,fullScreen:false)
        if let reason=PrivacyShield.shared.blockReason(app:captured.app,windowTitle:captured.windowTitle) {
            return .stop(reason:reason)
        }
        let som=prepareModelImage(for:captured)
        let ctx="前台应用：\(captured.appName)\(captured.windowTitle.isEmpty ? "" : "（\(captured.windowTitle)）")；当前处于交互式分步教学第 \(stepIndex) 步；已打开应用：\(captured.visibleApps.joined(separator:"、"))"
        let prompt="【分步教学模式】教学目标：\(goal)。请根据最新截图判断：若目标已达成返回 action=teach 且 done=true；否则仅用 action=teach 圈出第 \(stepIndex) 步需要用户点击的位置并给出简短中文指引，绝不代点。"
        let decision=try await session.decideDesktop(
            he,
            words:prompt,
            image:som.data,
            mimeType:som.mimeType,
            points:captured.points,
            controls:captured.controlSummary,
            context:ctx,
            progress:completedSteps
        )
        switch decision {
        case .teach(let items,let instruction,let done):
            if done {
                return .completed(summary:instruction)
            }
            let overlays=buildOverlays(from:items,snap:captured,zoom:nil)
            guard let first=overlays.first else {
                return .completed(summary:instruction)
            }
            let tip=CGPoint(x:first.rect.midX,y:first.rect.midY)
            let cgRect=DesktopEngine.cgRect(fromCocoa:first.rect)
            return .highlight(items:overlays,instruction:instruction,anchorTip:tip,app:captured.app ?? targetApp,targetRectCG:cgRect)
        case .annotate(let items,let reply):
            let overlays=buildOverlays(from:items,snap:captured,zoom:nil)
            guard let first=overlays.first else {
                return .completed(summary:reply ?? "已完成教学指引。")
            }
            let tip=CGPoint(x:first.rect.midX,y:first.rect.midY)
            let cgRect=DesktopEngine.cgRect(fromCocoa:first.rect)
            return .highlight(items:overlays,instruction:reply ?? "请点击高亮位置",anchorTip:tip,app:captured.app ?? targetApp,targetRectCG:cgRect)
        case .answer(let msg):
            return .completed(summary:msg)
        default:
            return .stop(reason:"已完成当前教学指引。")
        }
    }

    private func executeInstantDesktop(_ app:NSRunningApplication?,words:String,decision:Helium.Decision) async throws ->String {
        guard session.executionMode.allowsActuation else {
            throw Problem("当前执行模式不支持直接操作")
        }
        if case .open(let name, _) = decision {
            if let targetApp = app ?? NSWorkspace.shared.frontmostApplication,
               targetApp.processIdentifier != getpid(),
               let blocked = privacyBlockReason(for: targetApp) {
                session.log("隐私保护已拦截本地直达操作","lock.shield.fill")
                return blocked
            }
            guard let folderURL = OpenTarget.safeFolderURL(for: name) else {
                throw Problem("未找到文件夹 "+name)
            }
            guard confirmAction(title:"打开文件夹 "+name+"？",detail:folderURL.path,actionTitle:"打开") else {
                return "未执行"
            }
            ScreenAnnotator.shared.clearAnnotations()
            session.showTask("正在打开 "+name)
            guard NSWorkspace.shared.open(folderURL) else {
                throw Problem("未能打开文件夹 "+name)
            }
            ActionJournal.shared.record(
                appName:"Finder",
                bundleID:"com.apple.finder",
                actionType:"open",
                summary:"打开文件夹 "+name,
                undoHint:.none
            )
            let suffix = name.hasSuffix("文件夹") ? "" : "文件夹"
            let step = "已打开\(name)\(suffix)。"
            session.showTask("已打开 "+name,brief:true)
            session.log(step,"folder")
            return step
        }
        var currentApp=session.initialSnapshot?.app ?? app
        if currentApp == nil || currentApp?.processIdentifier == getpid() {
            currentApp=NSWorkspace.shared.frontmostApplication
        }
        guard let targetApp=currentApp,!targetApp.isTerminated,targetApp.processIdentifier != getpid() else {
            throw Problem("没有可验证的目标窗口")
        }
        if let blocked=privacyBlockReason(for:targetApp) {
            session.log("隐私保护已拦截本地直达操作","lock.shield.fill")
            return blocked
        }
        var snapshot=session.initialSnapshot
        if snapshot == nil || snapshot?.app?.processIdentifier != targetApp.processIdentifier {
            let captured=try await DesktopEngine.shared.capture(preferredApp:targetApp,fullScreen:false)
            try Task.checkCancellation()
            if let blocked=PrivacyShield.shared.blockReason(app:captured.app,windowTitle:captured.windowTitle) {
                session.log("隐私保护已拦截敏感窗口","lock.shield.fill")
                return blocked
            }
            snapshot=captured
            currentApp=captured.app ?? targetApp
        } else if let snap=snapshot,
                  let blocked=PrivacyShield.shared.blockReason(app:snap.app ?? targetApp,windowTitle:snap.windowTitle) {
            session.log("隐私保护已拦截敏感窗口","lock.shield.fill")
            return blocked
        }
        let tracker=WindowTracker()
        if let snap=snapshot {tracker.start(snap)}
        session.watchInput(in:currentApp,fullScreen:snapshot?.isFullScreen ?? false)
        pointer.homeAnchor=orbAnchorOnScreen()
        defer {
            tracker.stop()
            if !Task.isCancelled {GlobalHotkeys.shared.setAutomating(false)}
            if !session.steeringPaused && !TeachCoach.shared.active {
                pointer.setThinking(false)
                pointer.rest(after:0.42)
            }
        }
        switch decision {
        case .click(let ids,_,_,_,_,let customLabel) where ids.count == 1:
            guard let snap=snapshot else {throw JITDeoptError()}
            let id=ids[0]
            guard snap.hits.indices.contains(id) else {throw JITDeoptError()}
            let hit=snap.hits[id]
            let label=customLabel ?? hit.label
            let risk=SafetyGuard.riskReason(action:"click",detail:hit.label)
            guard risk == nil else {throw JITDeoptError()}
            guard confirmAction(title:"在\(snap.appName.isEmpty ? "当前界面" : snap.appName)中点击？",detail:label,reason:risk) else {return "未执行"}
            ScreenAnnotator.shared.clearAnnotations()
            let haloRect=targetCocoaRect(for:decision,snap:snap,zoom:nil) ?? {
                let pt=DesktopEngine.cocoaPoint(fromCG:hit.cgCenter)
                return CGRect(x:pt.x-28,y:pt.y-20,width:56,height:40)
            }()
            ActionPointer.desktop.flashTarget(haloRect,tone:.targeting)
            let focusRect:CGRect? = snap.points.indices.contains(id) && snap.points[id].count >= 3
                ? CGRect(x:max(0,snap.points[id][1]-60),y:max(0,snap.points[id][2]-60),width:120,height:120)
                : nil
            let reflex=AXReflexWaiter()
            reflex.start(pid:targetApp.processIdentifier)
            defer {reflex.stop()}
            session.showTask("正在点击 "+label)
            do {
                try await DesktopEngine.shared.performClick(
                    at:hit.cgCenter,
                    app:currentApp,
                    hit:hit,
                    windowID:snap.windowID,
                    button:.left,
                    clickCount:1,
                    modifiers:[],
                    label:label,
                    stripFrame:frame
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if let blocked=privacyBlockReason(for:currentApp) {
                    throw Problem(blocked)
                }
                let msg=error.localizedDescription
                if msg.contains("隐私保护") || msg.contains("密码") || msg.contains("安全") {
                    throw error
                }
                throw JITDeoptError()
            }
            let (_,changed,_)=try await captureTransition(
                frame:snap,
                tracker:tracker,
                focusRect:focusRect,
                minWait:0.09,
                maxWait:0.55,
                reflex:reflex
            )
            guard changed || reflex.didFire else {throw JITDeoptError()}
            ActionPointer.desktop.flashTarget(haloRect,tone:.success)
            let undoHint:UndoKind = {
                let lower=label.lowercased()
                if lower.contains("新建标签") || lower.contains("new tab") {return .closeTab}
                if DesktopEngine.isWebOrElectronApp(currentApp) && hit.role == "link" {return .backNavigation}
                return .hotkey("cmd+z")
            }()
            ActionJournal.shared.record(
                appName:snap.appName,
                bundleID:(currentApp ?? snap.app)?.bundleIdentifier,
                actionType:"click",
                summary:"点击 "+label,
                undoHint:undoHint
            )
            session.showTask("已点击 "+label,brief:true)
            return "已点击「\(label)」。"
        case .hotkey(let keys,let customLabel):
            let desc=customLabel ?? keys
            let risk=SafetyGuard.riskReason(action:"hotkey",detail:keys)
            guard confirmAction(title:"按下快捷键 \(keys)？",detail:desc,reason:risk) else {return "未执行"}
            ScreenAnnotator.shared.clearAnnotations()
            session.showTask("快捷键 "+desc)
            try await DesktopEngine.shared.performHotkey(keys,app:currentApp,windowID:snapshot?.windowID)
            let normKey=keys.lowercased().replacingOccurrences(of:" ",with:"")
            let undoHint:UndoKind = {
                if normKey == "cmd+t" || normKey == "command+t" {return .closeTab}
                if normKey == "cmd+z" || normKey == "command+z" {return .none}
                return .hotkey("cmd+z")
            }()
            ActionJournal.shared.record(
                appName:snapshot?.appName ?? (currentApp?.localizedName ?? ""),
                bundleID:(currentApp ?? snapshot?.app)?.bundleIdentifier,
                actionType:"hotkey",
                summary:"快捷键 \(keys)",
                undoHint:undoHint
            )
            let step="已按快捷键 \(keys)（\(desc)）"
            session.log(step,"command")
            return step
        case .scroll(let direction,let amount,let x,let y):
            guard let snap=snapshot else {throw Problem("没有可验证的目标窗口，已停止滚动")}
            let pt:CGPoint = {
                if let x,let y {return snap.cgPoint(normX:x,normY:y)}
                return CGPoint(x:snap.cgRect.midX,y:snap.cgRect.midY)
            }()
            ScreenAnnotator.shared.clearAnnotations()
            session.showTask("正在滚动页面")
            try await DesktopEngine.shared.performScroll(at:pt,app:currentApp,windowID:snap.windowID,direction:direction,amount:amount,stripFrame:frame)
            ActionJournal.shared.record(
                appName:snap.appName,
                bundleID:(currentApp ?? snap.app)?.bundleIdentifier,
                actionType:"scroll",
                summary:"向\(direction)滚动",
                undoHint:.none
            )
            let step="已向\(direction)滚动"
            session.log(step,"arrow.up.arrow.down")
            return step
        default:
            throw Problem("不支持本地直达该操作")
        }
    }

    /// Maps a decision's target area to Cocoa screen coordinates for halos, dry-run, and guide mode.
    private func targetCocoaRect(for decision:Helium.Decision,snap:DesktopSnapshot,zoom:ZoomRegion?) -> CGRect? {
        if let norm=actionRegion(decision,frame:snap,zoom:zoom) {
            let nx=Int(max(0,min(1000,norm.minX.rounded())))
            let ny=Int(max(0,min(1000,norm.minY.rounded())))
            let nw=max(28,Int(min(1000,norm.width.rounded())))
            let nh=max(28,Int(min(1000,norm.height.rounded())))
            let rect=snap.cocoaRect(normX:nx,normY:ny,normW:nw,normH:nh)
            if rect.width < 28 || rect.height < 28 {
                let w=max(28,rect.width),h=max(28,rect.height)
                return CGRect(x:rect.midX-w/2,y:rect.midY-h/2,width:w,height:h)
            }
            return rect
        }
        if case .drag(let fx,let fy,_,_,_)=decision {
            let mapped=zoom?.mapToParent(localX:fx,localY:fy) ?? (fx,fy)
            let pt=snap.cocoaPoint(normX:mapped.0,normY:mapped.1)
            return CGRect(x:pt.x-28,y:pt.y-28,width:56,height:56)
        }
        return nil
    }

    private func planActionSummary(for decision:Helium.Decision,snap:DesktopSnapshot?) -> String {
        switch decision {
        case .click(let ids,_,_,let clickCount,_,let label):
            if let label,!label.isEmpty {return "点击「\(label)」"}
            if let id=ids.first,let snap,snap.hits.indices.contains(id) {
                return (clickCount == 2 ? "双击" : "点击")+"「\(snap.hits[id].label)」"
            }
            return clickCount == 2 ? "双击目标位置" : "点击目标位置"
        case .hover(let id,_,_,let label):
            if let label,!label.isEmpty {return "悬停「\(label)」"}
            if let id,let snap,snap.hits.indices.contains(id) {return "悬停「\(snap.hits[id].label)」"}
            return "悬停目标位置"
        case .type(let text,_,_,_,_,_,let label):
            return label ?? "输入「\(String(text.prefix(18)))」"
        case .hotkey(let keys,let label):
            return label.map{"快捷键 \(keys)（\($0)）"} ?? "快捷键 \(keys)"
        case .menubar(let path):
            return "菜单「\(path.joined(separator:" → "))」"
        case .scroll(let direction,_,_,_):
            return "向\(direction)滚动"
        case .drag(_,_,_,_,let label):
            return label ?? "拖拽目标"
        default:
            return "执行桌面操作"
        }
    }

    @MainActor private final class LiveStreamAbort {
        var aborted=false
        var tasks:[Task<Void,Never>]=[]

        func cancelAll() {
            aborted=true
            tasks.forEach { $0.cancel() }
            tasks.removeAll()
        }
    }

    private func planDesktop(_ app:NSRunningApplication?,words:String,he:Helium,initial:Helium.Decision) async throws ->String {
        var currentApp=session.initialSnapshot?.app ?? app
        var snapshot=session.initialSnapshot
        let tracker=WindowTracker()
        var stalePlans=0
        var checkForChanges=false
        session.watchInput(in:currentApp)
        var activeZoom:ZoomRegion?=nil
        var decision=initial
        var progress=session.activeProgress
        let memory=InterfaceMemory.shared
        var trial=InterfaceMemory.Trial(generation:memory.generation)
        trial.invalid = !memory.enabled || !progress.isEmpty
        var stepSignatures=[String:Int]()
        var fallback=StrategyTracker()
        var lastTargetRect:CGRect?=nil
        let maxSteps=12
        var stepsTaken=0
        var pointerRetractDelay=0.42
        var queuedActions:[Helium.Decision]=[]
        pointer.homeAnchor=orbAnchorOnScreen()

        func nextStepOrScreen(fallbackFull:Bool)->Helium.Decision {
            if !queuedActions.isEmpty,
               !Task.isCancelled,
               session.executionMode.allowsActuation,
               session.autoExecute,
               !session.steeringPaused,
               stepsTaken < maxSteps,
               let app=currentApp,
               !app.isTerminated,
               privacyBlockReason(for:app)==nil {
                let next=queuedActions.removeFirst()
                switch next {
                case .click(let ids,let coords,_,_,_,_):
                    checkForChanges=ids.isEmpty && !coords.isEmpty
                case .hover(nil,.some,_,_), .drag:
                    checkForChanges=true
                default:
                    checkForChanges=false
                }
                return next
            }
            queuedActions.removeAll()
            return .screen(full:fallbackFull)
        }

        func interceptIfDuplicate(
            signature:String,
            method:StrategyTracker.ActionMethod,
            summary:String
        )->(exhausted:String?,intercepted:Bool) {
            guard fallback.shouldInterceptDuplicate(signature:signature,method:method,summary:summary) else {
                return (nil,false)
            }
            queuedActions.removeAll()
            session.nextStepPlan?.cancel()
            activeZoom=nil
            if let retryRect = lastTargetRect ?? snapshot.map({ DesktopEngine.cocoaRect(fromCG:$0.cgRect) }) {
                ActionPointer.desktop.flashTarget(retryRect,tone:.retry,label:"换路重试")
            }
            if fallback.isExhausted || stepsTaken >= maxSteps {
                return (fallback.exhaustionSummary(),true)
            }
            session.log("该方式已尝试未生效，改换其他方法","arrow.triangle.branch")
            stepsTaken+=1
            decision = .screen(full:snapshot?.isFullScreen ?? false)
            return (nil,true)
        }

        func handleActuatorError(
            _ error:Error,
            method:StrategyTracker.ActionMethod,
            signature:String,
            summary:String
        ) throws -> String? {
            queuedActions.removeAll()
            switch StrategyTracker.classifyError(error) {
            case .terminal:
                throw error
            case .recoverable(let reason):
                session.nextStepPlan?.cancel()
                trial.invalid=true
                activeZoom=nil
                if let retryRect = lastTargetRect ?? snapshot.map({ DesktopEngine.cocoaRect(fromCG:$0.cgRect) }) {
                    ActionPointer.desktop.flashTarget(retryRect,tone:.retry,label:"换路重试")
                }
                _ = fallback.recordFailure(method:method,signature:signature,summary:summary,reason:reason)
                let step="尝试方式[\(method.rawValue): \(summary)]失败（\(reason)）"
                progress.append(step)
                session.activeProgress=progress
                session.log(step,"arrow.triangle.branch")
                if fallback.isExhausted || stepsTaken >= maxSteps {
                    return fallback.exhaustionSummary()
                }
                stepsTaken+=1
                decision = .screen(full:snapshot?.isFullScreen ?? false)
                return nil
            }
        }

        defer {
            tracker.stop()
            if !Task.isCancelled {GlobalHotkeys.shared.setAutomating(false)}
            if !session.steeringPaused && !TeachCoach.shared.active {
                pointer.setThinking(false)
                pointer.rest(after:pointerRetractDelay)
            }
        }

        var requestedWatch:Helium.WatchSpec?=nil
        while true {
            try Task.checkCancellation()
            var usingForecast=false

            if case .screen(let wantFull)=decision {
                queuedActions.removeAll()
                session.activeTaskOnScreen=true
                activeZoom=nil
                if stepsTaken > 0 || !progress.isEmpty {
                    pointer.setThinking(true,label:"观察界面")
                }
                if currentApp==nil || currentApp?.processIdentifier==getpid() {
                    currentApp=NSWorkspace.shared.frontmostApplication
                }
                session.watchInput(in:currentApp,fullScreen:wantFull)
                if let blocked=privacyBlockReason(for:currentApp) {
                    session.log("隐私保护已拦截截屏","lock.shield.fill")
                    return blocked
                }
                let targetLabel=wantFull ? "整个桌面" : (currentApp?.localizedName ?? "当前窗口")
                session.showTask("正在查看 "+targetLabel)
                if session.executionMode.allowsActuation, !wantFull,
                   let target=currentApp,
                   target.processIdentifier != getpid(),
                   privacyBlockReason(for:target)==nil {
                    if stepsTaken == 0 && snapshot == nil,
                       let matchedTitle = await DesktopEngine.shared.focusWindow(for:target,matchingQuery:words,appURL:target.bundleURL) {
                        session.log("已直接切到匹配窗口：\(matchedTitle)","macwindow")
                    } else if !DesktopEngine.shared.hasOnScreenWindow(for:target) {
                        _ = await DesktopEngine.shared.revealWindowIfNeeded(for:target,appURL:target.bundleURL)
                    }
                    try Task.checkCancellation()
                }
                // The first voice preview uses the smaller single-window capture.
                // Keep the same pixel grid when validating a forecast from that frame.
                let checkPreview = !wantFull && session.nextStepPlan?.advanced==true &&
                    session.initialSnapshot != nil && currentApp?.isActive==true
                let captured=try await DesktopEngine.shared.capture(preferredApp:currentApp,fullScreen:wantFull,
                    windowOnly:checkPreview,reusing:tracker.latest)
                try Task.checkCancellation()
                if let blocked=PrivacyShield.shared.blockReason(app:captured.app,windowTitle:captured.windowTitle) {
                    session.log("隐私保护已拦截敏感窗口","lock.shield.fill")
                    return blocked
                }
                snapshot=captured
                currentApp=captured.app ?? currentApp
                tracker.start(captured)
                checkForChanges=true
                var ctx="目标应用：\(captured.appName)\(captured.windowTitle.isEmpty ? "" : "（\(captured.windowTitle)）")；模式：\(captured.isFullScreen ? "全屏" : "单窗口")；已打开应用：\(captured.visibleApps.joined(separator:"、"))"
                if let winApp = captured.app ?? currentApp,
                   let otherWinSummary = DesktopEngine.shared.appWindowsPromptSummary(for:winApp,currentTitle:captured.windowTitle) {
                    ctx+="。"+otherWinSummary
                }
                if let modeHint=session.executionMode.promptHint {
                    ctx+="。"+modeHint
                }
                if let appNotes=AppNotesStore.shared.promptSnippet(for:captured.appName) {
                    ctx+="。"+appNotes
                }
                let fallbackCtx=fallback.promptContext()
                if !fallbackCtx.isEmpty {
                    ctx+="。"+fallbackCtx
                }
                if stepsTaken==0,progress.isEmpty,case .scroll(let direction,_,_,_)=initial {
                    ctx+="。上一轮仅提出向 \(direction) 滚动，还没有执行。核对本次画面，别跳过第一步。"
                }
                session.log("已捕获\(captured.isFullScreen ? "全屏" : "窗口")画面（SoM \(captured.hits.count) 个控件）","camera.viewfinder")
                var verified=false
                var forecast:Helium.Decision?
                if let plan=session.nextStepPlan,plan.advanced {
                    forecast=try await plan.consume(captured)
                    try Task.checkCancellation()
                    if !session.earlyVision || !session.autoExecute || session.steeringPaused {forecast=nil}
                    if forecast==nil {
                        let late = !plan.ready && NextStepPlan.sameWindow(plan.frame,captured)
                        plan.cancel()
                        session.log(late ? "预判未及时返回，按新画面规划":"后续目标未通过核对，按新画面规划","viewfinder")
                    }
                }
                if let forecast {
                    usingForecast=true
                    requestedWatch=nil
                    session.log("已核对新画面，复用后续预判","checkmark.circle")
                    decision=forecast
                } else {
                    if stepsTaken==0 && progress.isEmpty {session.planAhead(in:captured,words:words)}
                    let som=prepareModelImage(for:captured)
                    let prior=trial.invalid ? nil : session.priorControl(captured,words:words,after:trial.steps)
                    requestedWatch=nil
                    let canStreamBatch = session.executionMode.allowsActuation
                        && session.autoExecute
                        && !captured.isFullScreen
                        && !session.steeringPaused
                        && stepsTaken < maxSteps
                    if canStreamBatch {
                        let liveAbort=LiveStreamAbort()
                        var liveTask:Task<Void,Never>?=nil
                        var liveExecutedCount=0
                        var liveFailed=false
                        var batchPrefix:[Helium.Decision]=[]

                        func waitLiveReflex(_ reflex:AXReflexWaiter,timeout:Double=0.12) async throws {
                            let signal=await reflex.waitForSignal(timeout:timeout)
                            try Task.checkCancellation()
                            let settle = signal != nil ? AXReflexPolicy.postSignalFlushDelay : 0.06
                            try await Task.sleep(nanoseconds:UInt64((settle*1_000_000_000).rounded()))
                            try Task.checkCancellation()
                        }

                        func executeLiveStep(_ liveDecision:Helium.Decision) async -> Bool {
                            guard !liveAbort.aborted, !Task.isCancelled,
                                  !session.steeringPaused,
                                  session.executionMode.allowsActuation,
                                  session.autoExecute,
                                  stepsTaken < maxSteps,
                                  let liveApp=currentApp ?? captured.app,
                                  !liveApp.isTerminated,
                                  privacyBlockReason(for:liveApp)==nil,
                                  StreamBatchPolicy.isLiveStreamable(liveDecision,controls:captured.controlSummary) else {
                                return false
                            }
                            session.nextStepPlan?.cancel()
                            trial.invalid=true
                            activeZoom=nil
                            ScreenAnnotator.shared.clearAnnotations()
                            do {
                                switch liveDecision {
                                case .click(let ids,let coords,let right,let clickCount,let modifiers,let customLabel):
                                    guard !right,clickCount==1,modifiers.isEmpty else {return false}
                                    let targetHit:DesktopHit? = ids.first.flatMap { captured.hits.indices.contains($0) ? captured.hits[$0] : nil }
                                    let targetCG:CGPoint? = {
                                        if let targetHit {return targetHit.cgCenter}
                                        if let c=coords.first {return captured.cgPoint(normX:c.0,normY:c.1)}
                                        return nil
                                    }()
                                    guard let targetCG else {return false}
                                    let label=customLabel ?? targetHit?.label ?? "点击"
                                    guard SafetyGuard.riskReason(action:"click",detail:label+" "+words)==nil else {return false}
                                    let pt=DesktopEngine.cocoaPoint(fromCG:targetCG)
                                    let haloRect=CGRect(x:pt.x-28,y:pt.y-20,width:56,height:40)
                                    lastTargetRect=haloRect
                                    ActionPointer.desktop.flashTarget(haloRect,tone:.targeting)
                                    session.showTask("正在点击 "+label)
                                    let reflex=AXReflexWaiter()
                                    reflex.start(pid:liveApp.processIdentifier)
                                    defer {reflex.stop()}
                                    guard !liveAbort.aborted, !Task.isCancelled else {return false}
                                    try await DesktopEngine.shared.performClick(
                                        at:targetCG,
                                        app:liveApp,
                                        hit:targetHit,
                                        windowID:captured.windowID,
                                        button:.left,
                                        clickCount:1,
                                        modifiers:[],
                                        label:label,
                                        stripFrame:frame
                                    )
                                    try await waitLiveReflex(reflex)
                                    let lower=label.lowercased()
                                    let undoHint:UndoKind = {
                                        if lower.contains("新建标签") || lower.contains("new tab") {return .closeTab}
                                        if DesktopEngine.isWebOrElectronApp(liveApp) && targetHit?.role == "link" {return .backNavigation}
                                        return .hotkey("cmd+z")
                                    }()
                                    ActionJournal.shared.record(
                                        appName:captured.appName,
                                        bundleID:liveApp.bundleIdentifier,
                                        actionType:"click",
                                        summary:"点击 "+label,
                                        undoHint:undoHint
                                    )
                                    ActionPointer.desktop.flashTarget(haloRect,tone:.success)
                                    progress.append("已点击 \(label)")
                                    session.activeProgress=progress
                                    stepsTaken+=1
                                    fallback.recordProgress()
                                    session.log("流式提前执行 · 点击 \(label)","bolt.horizontal.fill")
                                    return true
                                case .hover(let id,let x,let y,let customLabel):
                                    let targetHit:DesktopHit? = id.flatMap { captured.hits.indices.contains($0) ? captured.hits[$0] : nil }
                                    let targetCG:CGPoint? = {
                                        if let targetHit {return targetHit.cgCenter}
                                        if let x,let y {return captured.cgPoint(normX:x,normY:y)}
                                        return nil
                                    }()
                                    guard let targetCG else {return false}
                                    let label=customLabel ?? targetHit?.label ?? "悬停"
                                    guard SafetyGuard.riskReason(action:"hover",detail:label)==nil else {return false}
                                    let pt=DesktopEngine.cocoaPoint(fromCG:targetCG)
                                    let haloRect=CGRect(x:pt.x-28,y:pt.y-20,width:56,height:40)
                                    lastTargetRect=haloRect
                                    ActionPointer.desktop.flashTarget(haloRect,tone:.targeting)
                                    lyrics.avoidClick(pt)
                                    session.showTask("正在悬停 "+label)
                                    let reflex=AXReflexWaiter()
                                    reflex.start(pid:liveApp.processIdentifier)
                                    defer {reflex.stop()}
                                    guard !liveAbort.aborted, !Task.isCancelled else {return false}
                                    try await DesktopEngine.shared.performHover(
                                        at:targetCG,
                                        app:liveApp,
                                        windowID:captured.windowID,
                                        label:label,
                                        stripFrame:frame
                                    )
                                    try await waitLiveReflex(reflex,timeout:0.14)
                                    ActionJournal.shared.record(
                                        appName:captured.appName,
                                        bundleID:liveApp.bundleIdentifier,
                                        actionType:"hover",
                                        summary:"悬停 "+label,
                                        undoHint:.none
                                    )
                                    ActionPointer.desktop.flashTarget(haloRect,tone:.success)
                                    progress.append("已悬停 \(label)")
                                    session.activeProgress=progress
                                    stepsTaken+=1
                                    fallback.recordProgress()
                                    session.log("流式提前执行 · 悬停 \(label)","bolt.horizontal.fill")
                                    return true
                                case .type(let text,let id,let x,let y,let clear,let submit,let customLabel):
                                    guard !submit,!text.isEmpty else {return false}
                                    let targetHit:DesktopHit? = id.flatMap { captured.hits.indices.contains($0) ? captured.hits[$0] : nil }
                                    let targetCG:CGPoint? = {
                                        if let targetHit {return targetHit.cgCenter}
                                        if let x,let y {return captured.cgPoint(normX:x,normY:y)}
                                        return nil
                                    }()
                                    let desc=customLabel ?? "输入「\(String(text.prefix(18)))」"
                                    guard SafetyGuard.riskReason(action:"type",detail:text+" "+desc)==nil else {return false}
                                    let haloRect:CGRect? = targetCG.map { cg in
                                        let pt=DesktopEngine.cocoaPoint(fromCG:cg)
                                        return CGRect(x:pt.x-44,y:pt.y-18,width:88,height:36)
                                    } ?? lastTargetRect
                                    if let haloRect {
                                        lastTargetRect=haloRect
                                        ActionPointer.desktop.flashTarget(haloRect,tone:.targeting)
                                    }
                                    session.showTask("正在输入…")
                                    let reflex=AXReflexWaiter()
                                    reflex.start(pid:liveApp.processIdentifier)
                                    defer {reflex.stop()}
                                    guard !liveAbort.aborted, !Task.isCancelled else {return false}
                                    try await DesktopEngine.shared.performType(
                                        text:text,
                                        at:targetCG,
                                        app:liveApp,
                                        hit:targetHit,
                                        windowID:captured.windowID,
                                        clearFirst:clear,
                                        submit:false,
                                        stripFrame:frame,
                                        requireEmptyFocus:false
                                    )
                                    try await waitLiveReflex(reflex)
                                    ActionJournal.shared.record(
                                        appName:captured.appName,
                                        bundleID:liveApp.bundleIdentifier,
                                        actionType:"type",
                                        summary:"输入「\(String(text.prefix(18)))」",
                                        undoHint:.hotkey("cmd+z")
                                    )
                                    if let haloRect {ActionPointer.desktop.flashTarget(haloRect,tone:.success)}
                                    progress.append("已输入「\(String(text.prefix(24)))」")
                                    session.activeProgress=progress
                                    stepsTaken+=1
                                    fallback.recordProgress()
                                    session.log("流式提前执行 · 输入「\(String(text.prefix(18)))」","bolt.horizontal.fill")
                                    return true
                                case .scroll(let direction,let amount,let x,let y):
                                    let pt:CGPoint = (x != nil && y != nil)
                                        ? captured.cgPoint(normX:x!,normY:y!)
                                        : CGPoint(x:captured.cgRect.midX,y:captured.cgRect.midY)
                                    let haloRect=DesktopEngine.cocoaRect(fromCG:captured.cgRect)
                                    ActionPointer.desktop.flashTarget(haloRect,tone:.targeting)
                                    session.showTask("正在滚动页面")
                                    let reflex=AXReflexWaiter()
                                    reflex.start(pid:liveApp.processIdentifier)
                                    defer {reflex.stop()}
                                    guard !liveAbort.aborted, !Task.isCancelled else {return false}
                                    try await DesktopEngine.shared.performScroll(
                                        at:pt,
                                        app:liveApp,
                                        windowID:captured.windowID,
                                        direction:direction,
                                        amount:amount,
                                        stripFrame:frame
                                    )
                                    try await waitLiveReflex(reflex)
                                    ActionJournal.shared.record(
                                        appName:captured.appName,
                                        bundleID:liveApp.bundleIdentifier,
                                        actionType:"scroll",
                                        summary:"向\(direction)滚动",
                                        undoHint:.none
                                    )
                                    ActionPointer.desktop.flashTarget(haloRect,tone:.success)
                                    progress.append("已向\(direction)滚动")
                                    session.activeProgress=progress
                                    stepsTaken+=1
                                    fallback.recordProgress()
                                    session.log("流式提前执行 · 向\(direction)滚动","bolt.horizontal.fill")
                                    return true
                                case .hotkey(let keys,let customLabel):
                                    let desc=customLabel ?? keys
                                    guard SafetyGuard.riskReason(action:"hotkey",detail:keys)==nil else {return false}
                                    let haloRect=lastTargetRect ?? DesktopEngine.cocoaRect(fromCG:captured.cgRect)
                                    ActionPointer.desktop.flashTarget(haloRect,tone:.targeting)
                                    session.showTask("快捷键 "+desc)
                                    let reflex=AXReflexWaiter()
                                    reflex.start(pid:liveApp.processIdentifier)
                                    defer {reflex.stop()}
                                    guard !liveAbort.aborted, !Task.isCancelled else {return false}
                                    try await DesktopEngine.shared.performHotkey(keys,app:liveApp,windowID:captured.windowID)
                                    try await waitLiveReflex(reflex)
                                    let normKey=keys.lowercased().replacingOccurrences(of:" ",with:"")
                                    let undoHint:UndoKind = {
                                        if normKey == "cmd+t" || normKey == "command+t" {return .closeTab}
                                        if normKey == "cmd+z" || normKey == "command+z" {return .none}
                                        return .hotkey("cmd+z")
                                    }()
                                    ActionJournal.shared.record(
                                        appName:captured.appName,
                                        bundleID:liveApp.bundleIdentifier,
                                        actionType:"hotkey",
                                        summary:"快捷键 \(keys)",
                                        undoHint:undoHint
                                    )
                                    ActionPointer.desktop.flashTarget(haloRect,tone:.success)
                                    progress.append("已按快捷键 \(keys)（\(desc)）")
                                    session.activeProgress=progress
                                    stepsTaken+=1
                                    fallback.recordProgress()
                                    session.log("流式提前执行 · 快捷键 \(keys)","bolt.horizontal.fill")
                                    return true
                                case .wait(let secs):
                                    guard secs.isFinite,secs>=0,secs<=2.0 else {return false}
                                    session.showTask("等待界面更新…")
                                    try await Task.sleep(nanoseconds:UInt64((secs*1_000_000_000).rounded()))
                                    try Task.checkCancellation()
                                    progress.append("已等待 \(String(format:"%.1f",secs)) 秒")
                                    session.activeProgress=progress
                                    stepsTaken+=1
                                    fallback.recordProgress()
                                    session.log("流式提前执行 · 等待 \(String(format:"%.1f",secs))s","bolt.horizontal.fill")
                                    return true
                                default:
                                    return false
                                }
                            } catch {
                                return false
                            }
                        }

                        do {
                            decision=try await session.decideDesktop(
                                he,
                                words:words,
                                image:som.data,
                                mimeType:som.mimeType,
                                points:captured.points,
                                controls:captured.controlSummary,
                                context:ctx,
                                progress:progress,
                                priorControl:prior,
                                onVerified:{verified=true},
                                onWatch:{requestedWatch=$0},
                                onLiveStep:{ [weak self] step in
                                    guard !liveAbort.aborted else {return}
                                    let prev=liveTask
                                    let task=Task<Void,Never> { @MainActor in
                                        guard !liveAbort.aborted else {return}
                                        await prev?.value
                                        guard !liveAbort.aborted,let self,!liveFailed,!Task.isCancelled,!self.session.steeringPaused,stepsTaken < maxSteps else {
                                            liveFailed=true
                                            liveAbort.cancelAll()
                                            return
                                        }
                                        if await executeLiveStep(step) {
                                            liveExecutedCount+=1
                                        } else {
                                            liveFailed=true
                                            liveAbort.cancelAll()
                                        }
                                    }
                                    liveTask=task
                                    liveAbort.tasks.append(task)
                                },
                                onQueuedSteps:{ steps in
                                    batchPrefix=steps
                                }
                            )
                        } catch {
                            let pending=liveAbort.tasks
                            liveAbort.cancelAll()
                            for task in pending {await task.value}
                            throw error
                        }
                        await liveTask?.value
                        if liveFailed {
                            queuedActions.removeAll()
                            decision = .screen(full:captured.isFullScreen)
                            continue
                        }
                        if !batchPrefix.isEmpty {
                            queuedActions=Array(batchPrefix.dropFirst())+[decision]
                            decision=batchPrefix[0]
                            if liveExecutedCount > 0 {checkForChanges=false}
                        } else if liveExecutedCount > 0 {
                            if case .ignore=decision {
                                decision = .screen(full:captured.isFullScreen)
                                continue
                            } else {
                                checkForChanges=false
                            }
                        }
                    } else {
                        decision=try await session.decideDesktop(
                            he,
                            words:words,
                            image:som.data,
                            mimeType:som.mimeType,
                            points:captured.points,
                            controls:captured.controlSummary,
                            context:ctx,
                            progress:progress,
                            priorControl:prior,
                            onVerified:{verified=true},
                            onWatch:{requestedWatch=$0}
                        )
                    }
                }
                if verified {
                    if let okRect = lastTargetRect {
                        ActionPointer.desktop.flashTarget(okRect,tone:.success)
                    }
                    if !trial.invalid,!trial.steps.isEmpty,!Task.isCancelled,
                       let page=memory.page(captured),privacyBlockReason(for:currentApp)==nil,
                       (try? await tracker.changed(captured,near:nil)) == false,!Task.isCancelled,
                       memory.finish(trial,words:words,result:page,verified:verified) {
                        session.log("已在本机记住 \(trial.steps.count) 步操作","brain")
                    }
                }
            }

            try Task.checkCancellation()

            switch decision {
            case .click,.type,.hover,.scroll:break
            default:session.nextStepPlan?.cancel()
            }
            switch decision {
            case .click,.wait,.zoom,.answer:break
            case .open where trial.steps.isEmpty:break
            default:trial.invalid=true
            }
            switch decision {
            case .click,.hover,.type,.hotkey,.menubar,.scroll,.drag:
                guard let snap=snapshot else {decision = .screen(full:false);continue}
                if stepsTaken==0 && progress.isEmpty && activeZoom==nil {
                    session.planAhead(in:snap,words:words)
                }
                if snap.isFullScreen {
                    guard currentApp?.isActive==true else {throw Problem("前台已切换，已停止全屏操作")}
                    switch decision {
                    case .type,.hotkey:decision = .screen(full:false);continue
                    default:break
                    }
                }
                if checkForChanges {
                    let area=actionRegion(decision,frame:snap,zoom:activeZoom)
                    if try await tracker.changed(snap,near:area) {
                        queuedActions.removeAll()
                        session.nextStepPlan?.cancel()
                        stalePlans+=1
                        guard stalePlans<=2 else {throw Problem("目标持续变化，已停止操作")}
                        session.log("目标区域已变化，放弃旧坐标并重新观察","viewfinder")
                        decision = .screen(full:snap.isFullScreen)
                        continue
                    }
                    checkForChanges=false
                }
                if let blocked=privacyBlockReason(for:currentApp) {throw Problem(blocked)}
                try Task.checkCancellation()
                if usingForecast && (currentApp?.isActive != true || !session.autoExecute || !session.earlyVision) {
                    queuedActions.removeAll()
                    session.nextStepPlan?.cancel()
                    decision = .screen(full:false)
                    continue
                }
                let plannedRect=targetCocoaRect(for:decision,snap:snap,zoom:activeZoom)
                let fallbackWindowRect=DesktopEngine.cocoaRect(fromCG:snap.cgRect)
                if session.executionMode.isDryRun {
                    queuedActions.removeAll()
                    let summary=planActionSummary(for:decision,snap:snap)
                    let highlightRect=plannedRect ?? fallbackWindowRect
                    activeZoom=nil
                    if let rect=plannedRect {
                        let center=CGPoint(x:rect.midX,y:rect.midY)
                        try? await pointer.glide(from:CGPoint(x:frame.midX,y:frame.minY),to:center,label:"预演 · "+summary)
                    }
                    ActionPointer.desktop.flashTarget(highlightRect,tone:.targeting,label:"预演")
                    session.log("预演模式 · \(summary)","eye.trianglebadge.exclamationmark")
                    return "【预演模式】计划执行：\(summary)（未实际触发输入）"
                }
                if session.executionMode.isGuideOnly {
                    queuedActions.removeAll()
                    let summary=planActionSummary(for:decision,snap:snap)
                    let highlightRect=plannedRect ?? fallbackWindowRect
                    activeZoom=nil
                    let item=ScreenAnnotationItem(rect:highlightRect,label:summary,shape:"arrow")
                    ScreenAnnotator.shared.showAnnotations([item],duration:10.0)
                    let center=CGPoint(x:highlightRect.midX,y:highlightRect.midY)
                    try? await pointer.glide(from:CGPoint(x:frame.midX,y:frame.minY),to:center,label:"指路")
                    pointerRetractDelay=9.5
                    session.log("指路模式 · \(summary)","hand.point.up.left")
                    return "【指路模式】请自己操作标出的位置：\(summary)"
                }
                lastTargetRect=plannedRect ?? fallbackWindowRect
            default:break
            }

            switch decision {
            case .screen:
                throw Problem("当前画面信息不足，请补充你要操作的目标。")
            case .answer(let response):
                queuedActions.removeAll()
                if let watch=requestedWatch,let snap=snapshot,let wid=snap.windowID,
                   let watchApp=currentApp ?? snap.app {
                    session.startOutcomeWatch(spec:watch,app:watchApp,windowID:wid,baseline:snap.cgImage)
                }
                return response
            case .cursor(let visible):
                queuedActions.removeAll()
                return pointer.setEnabled(visible)
            case .mode(let target):
                queuedActions.removeAll()
                switchInputMode(target)
                return "未执行"
            case .dismiss:
                queuedActions.removeAll()
                dismissToDock()
                return "未执行"
            case .ignore:
                queuedActions.removeAll()
                return "未执行"
            case .search:
                queuedActions.removeAll()
                return try session.executeSearch(decision)
            case .undo:
                queuedActions.removeAll()
                return try await undoLastAction()
            case .remember(let key,let value):
                queuedActions.removeAll()
                MemoryStore.shared.remember(key:key,value:value)
                return "已记住：\(key)（\(value)）。"
            case .forget(let query):
                queuedActions.removeAll()
                let removed=MemoryStore.shared.forget(matching:query)
                return removed>0 ? "已忘掉关于「\(query)」的 \(removed) 条记忆。" : "没有找到关于「\(query)」的偏好记忆。"
            case .wait(let secs):
                activeZoom=nil
                session.showTask("等待界面更新…")
                try await Task.sleep(nanoseconds:UInt64(secs*1_000_000_000))
                decision = nextStepOrScreen(fallbackFull:snapshot?.isFullScreen ?? false)
            case .zoom(let zx,let zy,let span,let customLabel):
                queuedActions.removeAll()
                guard let snap=snapshot else {
                    decision = .screen(full:false)
                    continue
                }
                guard stepsTaken < maxSteps else {return "已连续执行 \(maxSteps) 步，请确认当前结果。"}
                let (parentX,parentY) = activeZoom?.mapToParent(localX:zx,localY:zy) ?? (zx,zy)
                let region=try VisualGrounding.cropRegion(image:snap.cgImage,normX:parentX,normY:parentY,span:span)
                activeZoom=region
                let zoomLabel=customLabel ?? "精确定位"
                session.showTask("局部放大查看…")
                session.log("已局部放大 \(String(format:"%.1fx",region.zoomFactor))（\(zoomLabel)）","plus.magnifyingglass")
                let zoomCtx="【局部放大视图 \(String(format:"%.1fx",region.zoomFactor))】当前为原窗口局部区域的高清放大图，自带 0..1000 局部刻度。请直接用该放大图内的局部 (x,y) 坐标执行 click/hover/type/annotate，客户端会自动映射回原窗口。前台应用：\(snap.appName)"
                stepsTaken+=1
                requestedWatch=nil
                decision=try await session.decideDesktop(
                    he,
                    words:words,
                    image:region.imageData,
                    mimeType:region.mimeType,
                    points:[],
                    controls:[],
                    context:zoomCtx,
                    progress:progress,
                    onWatch:{requestedWatch=$0}
                )
            case .annotate(let items,let reply):
                queuedActions.removeAll()
                guard let snap=snapshot else {
                    decision = .screen(full:false)
                    continue
                }
                let overlays=buildOverlays(from:items,snap:snap,zoom:activeZoom)
                activeZoom=nil
                ScreenAnnotator.shared.showAnnotations(overlays,duration:10.0)
                if let first=overlays.first {
                    let tip=CGPoint(x:first.rect.midX,y:first.rect.midY)
                    try? await pointer.glide(from:CGPoint(x:frame.midX,y:frame.minY),to:tip,label:first.label.isEmpty ? "在这里" : first.label)
                    pointerRetractDelay=9.5
                }
                return reply ?? "已在屏幕上为你标出位置。"
            case .teach(let items,let instruction,let done):
                queuedActions.removeAll()
                if done {
                    activeZoom=nil
                    TeachCoach.shared.stop(reason:instruction)
                    return instruction
                }
                guard let snap=snapshot else {
                    decision = .screen(full:false)
                    continue
                }
                let overlays=buildOverlays(from:items,snap:snap,zoom:activeZoom)
                activeZoom=nil
                guard let first=overlays.first else {
                    return instruction
                }
                let tip=CGPoint(x:first.rect.midX,y:first.rect.midY)
                let cgRect=DesktopEngine.cgRect(fromCocoa:first.rect)
                TeachCoach.shared.start(
                    goal:words,
                    firstStep:.highlight(items:overlays,instruction:instruction,anchorTip:tip,app:currentApp ?? snap.app,targetRectCG:cgRect),
                    stripFrame:frame
                )
                return "未执行"
            case .open(let name,let followUp):
                queuedActions.removeAll()
                activeZoom=nil
                let openSig="open:\(name.trimmingCharacters(in:.whitespacesAndNewlines).lowercased()):\(followUp)"
                let dupOpen=interceptIfDuplicate(signature:openSig,method:.open,summary:name)
                if let done=dupOpen.exhausted {return done}
                if dupOpen.intercepted {continue}
                let appURL=resolveAppURL(name)
                let folderURL = appURL == nil ? OpenTarget.safeFolderURL(for:name) : nil
                guard let targetURL = appURL ?? folderURL else {
                    if let exhausted=try handleActuatorError(Problem("未找到应用 "+name),method:.open,signature:openSig,summary:name) {
                        return exhausted
                    }
                    continue
                }
                if let folderURL {
                    guard confirmAction(title:"打开文件夹 "+name+"？",detail:folderURL.path,actionTitle:"打开") else {return "未执行"}
                    session.showTask("正在打开 "+name)
                    let opened=NSWorkspace.shared.open(folderURL)
                    guard opened else {
                        if let exhausted=try handleActuatorError(Problem("未找到应用 "+name),method:.open,signature:openSig,summary:name) {
                            return exhausted
                        }
                        continue
                    }
                    try Task.checkCancellation()
                    fallback.recordProgress()
                    currentApp=NSRunningApplication.runningApplications(withBundleIdentifier:"com.apple.finder").first ?? currentApp
                    snapshot=nil
                    tracker.stop()
                    session.watchInput(in:currentApp)
                    ActionJournal.shared.record(
                        appName:"Finder",
                        bundleID:"com.apple.finder",
                        actionType:"open",
                        summary:"打开文件夹 "+name,
                        undoHint:.none
                    )
                    let step="已打开文件夹 "+name
                    progress.append(step)
                    session.activeProgress=progress
                    session.log(step,"folder")
                    if followUp && stepsTaken < maxSteps {
                        stepsTaken+=1
                        try await Task.sleep(nanoseconds:420_000_000)
                        decision = .screen(full:false)
                        continue
                    }
                    session.showTask("已打开 "+name,brief:true)
                    return "已打开文件夹 "+name+"。"
                }
                guard confirmAction(title:"打开 "+name+"？",detail:words,actionTitle:"打开") else {return "未执行"}
                session.showTask("正在打开 "+name)
                let config=NSWorkspace.OpenConfiguration()
                config.activates = !followUp
                let openedApp:NSRunningApplication
                do {
                    openedApp=try await NSWorkspace.shared.openApplication(at:targetURL,configuration:config)
                } catch {
                    if let exhausted=try handleActuatorError(error,method:.open,signature:openSig,summary:name) {
                        return exhausted
                    }
                    continue
                }
                try Task.checkCancellation()
                fallback.recordProgress()
                currentApp=openedApp
                snapshot=nil
                tracker.stop()
                session.watchInput(in:currentApp)
                ActionJournal.shared.record(
                    appName:openedApp.localizedName ?? name,
                    bundleID:openedApp.bundleIdentifier,
                    actionType:"open",
                    summary:"打开 "+name,
                    undoHint:.none
                )
                let step="已打开应用 "+name
                progress.append(step)
                session.activeProgress=progress
                session.log(step,"app.badge.checkmark")
                if followUp && stepsTaken < maxSteps {
                    stepsTaken+=1
                    let matchedTitle = await DesktopEngine.shared.focusWindow(for:openedApp,matchingQuery:words,appURL:targetURL)
                    if let matchedTitle {
                        session.log("已直接切到匹配窗口：\(matchedTitle)","macwindow")
                        try await Task.sleep(nanoseconds:180_000_000)
                    } else {
                        let alreadyVisible=DesktopEngine.shared.hasOnScreenWindow(for:openedApp)
                        if !alreadyVisible {
                            _ = await DesktopEngine.shared.revealWindowIfNeeded(for:openedApp,appURL:targetURL)
                        }
                        try await Task.sleep(nanoseconds:alreadyVisible ? 180_000_000 : 220_000_000)
                    }
                    decision = .screen(full:false)
                    continue
                }
                session.showTask("已打开 "+name,brief:true)
                return "已打开 "+name+"。"
            case .click(let ids,let coords,let right,let clickCount,let modifiers,let customLabel):
                guard let snap=snapshot else {
                    decision = .screen(full:false)
                    continue
                }
                guard stepsTaken < maxSteps else {return "已连续执行 \(maxSteps) 步，请确认当前结果或继续告诉我下一步。"}
                let zoomUsed=activeZoom
                activeZoom=nil
                let mappedCoords=coords.map { pair -> (Int,Int) in
                    if let zoomUsed {return zoomUsed.mapToParent(localX:pair.0,localY:pair.1)}
                    return pair
                }
                var targets=[(cg:CGPoint,label:String,hit:DesktopHit?,norm:(Int,Int)?)]()
                // Never dispatch a predicted sequence in a batch on the old frame.
                let oneAtATime=session.nextStepPlan != nil && ids.count>1
                for id in ids.prefix(oneAtATime ? 1:ids.count) where snap.hits.indices.contains(id) {
                    let h=snap.hits[id]
                    let normPt:(Int,Int)? = snap.points.indices.contains(id) && snap.points[id].count >= 3 ? (snap.points[id][1],snap.points[id][2]) : nil
                    targets.append((h.cgCenter,oneAtATime ? h.label:(customLabel ?? h.label),h,normPt))
                }
                if targets.isEmpty {
                    for (nx,ny) in mappedCoords {
                        targets.append((snap.cgPoint(normX:nx,normY:ny),customLabel ?? "点击",nil,(nx,ny)))
                    }
                }
                guard !targets.isEmpty else {throw Problem("未定位到可点击位置")}
                let clickMethod:StrategyTracker.ActionMethod = targets.first?.hit != nil ? .clickControl : .clickCoord
                let summary=targets.map(\.label).joined(separator:" → ")
                let sig="click:\(ids):\(mappedCoords.map{"\($0.0),\($0.1)"}):\(right):\(clickCount):\(modifiers.joined(separator:","))"
                let dupClick=interceptIfDuplicate(signature:sig,method:clickMethod,summary:summary)
                if let done=dupClick.exhausted {return done}
                if dupClick.intercepted {continue}
                stepSignatures[sig,default:0]+=1
                guard stepSignatures[sig]! <= 2 else {return "目标「\(summary)」已多次点击未见变化，已停止避免重复操作。"}
                let risk=SafetyGuard.riskReason(action:"click",detail:summary+" "+words)
                guard confirmAction(title:"在\(snap.appName.isEmpty ? "当前界面" : snap.appName)中点击？",detail:summary,reason:risk) else {return "未执行"}
                ScreenAnnotator.shared.clearAnnotations()
                let focusRect:CGRect? = targets.first?.norm.map { n in
                    CGRect(x:max(0,n.0-60),y:max(0,n.1-60),width:120,height:120)
                }
                let clickHaloRect:CGRect? = targets.first.map { t in
                    let pt=DesktopEngine.cocoaPoint(fromCG:t.cg)
                    return CGRect(x:pt.x-28,y:pt.y-20,width:56,height:40)
                } ?? lastTargetRect
                if let clickHaloRect {
                    lastTargetRect=clickHaloRect
                    ActionPointer.desktop.flashTarget(clickHaloRect,tone:.targeting)
                }
                var clicked=[String]()
                var clickRecovered=false
                let clickReflex=AXReflexWaiter()
                if let pid=(currentApp ?? snap.app)?.processIdentifier {clickReflex.start(pid:pid)}
                defer {clickReflex.stop()}
                for (index,target) in targets.enumerated() {
                    if index>0,try await tracker.changed(snap,near:nil) {
                        queuedActions.removeAll()
                        session.log("点击后界面已变化，重新定位剩余目标","viewfinder")
                        break
                    }
                    session.showTask("正在点击 "+target.label)
                    do {
                        try await DesktopEngine.shared.performClick(
                            at:target.cg,
                            app:currentApp,
                            hit:target.hit,
                            windowID:snap.windowID,
                            button:right ? .right : .left,
                            clickCount:clickCount,
                            modifiers:modifiers,
                            label:target.label,
                            stripFrame:frame
                        )
                    } catch {
                        clickReflex.stop()
                        if let exhausted=try handleActuatorError(error,method:clickMethod,signature:sig,summary:summary) {
                            return exhausted
                        }
                        clickRecovered=true
                        break
                    }
                    clicked.append(target.label)
                }
                if clickRecovered {continue}
                let executed=clicked.joined(separator:" → ")
                let transition=try await captureTransition(
                    frame:snapshot,
                    tracker:tracker,
                    focusRect:focusRect,
                    minWait:pointer.speed.settleDelay,
                    maxWait:1.4,
                    reflex:clickReflex
                )
                if transition.changed {
                    fallback.recordProgress()
                    if let clickHaloRect { ActionPointer.desktop.flashTarget(clickHaloRect,tone:.success) }
                } else {
                    session.log("未检测到画面变化，不重复点击","cursorarrow")
                    let isFieldFocusClick = targets.count == 1 &&
                        ["input","search","text","combo"].contains(targets[0].hit?.role ?? "")
                    if !isFieldFocusClick {
                        fallback.recordNoEffect(method:clickMethod,signature:sig,summary:summary)
                    }
                }
                let eligible = !right && clickCount==1 && modifiers.isEmpty && coords.isEmpty &&
                    risk==nil && zoomUsed==nil && targets.count==1 && targets.first?.hit != nil
                session.nextStepPlan?.didPerform(eligible ? ids.first.map(NextStepPlan.Step.click):nil,
                    changed:transition.changed,stable:transition.stable)
                let undoHint:UndoKind = {
                    let lower=executed.lowercased()
                    if lower.contains("新建标签") || lower.contains("new tab") {return .closeTab}
                    if DesktopEngine.isWebOrElectronApp(currentApp) && targets.first?.hit?.role == "link" {return .backNavigation}
                    return .hotkey("cmd+z")
                }()
                let record=ActionJournal.shared.record(
                    appName:snap.appName,
                    bundleID:(currentApp ?? snap.app)?.bundleIdentifier,
                    actionType:"click",
                    summary:"点击 "+executed,
                    undoHint:undoHint
                )
                let suffix=transition.transition.isEmpty ? "" : "（\(transition.transition)）"
                if !trial.invalid {
                    let simple = !right && clickCount==1 && modifiers.isEmpty && ids.count==1 &&
                        coords.isEmpty && risk==nil && targets.count==1 && targets.first?.hit != nil
                    trial.add(page:simple ? memory.page(snap):nil,id:ids.first,
                              changed:transition.changed && transition.stable,journalID:record.id)
                }
                if !transition.changed {
                    let isFieldFocusClick = targets.count == 1 &&
                        ["input","search","text","combo"].contains(targets[0].hit?.role ?? "")
                    if !isFieldFocusClick && fallback.isExhausted {
                        return fallback.exhaustionSummary()
                    }
                }
                let step="已点击 \(executed)\(suffix)"
                progress.append(step)
                session.activeProgress=progress
                session.log(step,"cursorarrow.click")
                stepsTaken+=1
                decision = nextStepOrScreen(fallbackFull:snap.isFullScreen)
            case .hover(let id,let x,let y,let customLabel):
                guard let snap=snapshot else {
                    decision = .screen(full:false)
                    continue
                }
                guard stepsTaken < maxSteps else {return "已连续执行 \(maxSteps) 步，已暂停。"}
                let zoomUsed=activeZoom
                activeZoom=nil
                let targetHit:DesktopHit? = id.flatMap { snap.hits.indices.contains($0) ? snap.hits[$0] : nil }
                let resolvedNorm:(Int,Int)? = {
                    if let x,let y {return zoomUsed?.mapToParent(localX:x,localY:y) ?? (x,y)}
                    if let id,snap.points.indices.contains(id),snap.points[id].count >= 3 {return (snap.points[id][1],snap.points[id][2])}
                    return nil
                }()
                let targetCG:CGPoint? = {
                    if let targetHit {return targetHit.cgCenter}
                    if let n=resolvedNorm {return snap.cgPoint(normX:n.0,normY:n.1)}
                    return nil
                }()
                guard let targetCG else {throw Problem("未定位到悬停目标")}
                let desc=customLabel ?? targetHit?.label ?? "悬停"
                let hoverSig="hover:\(id.map(String.init) ?? "-"):\(resolvedNorm.map{"\($0.0),\($0.1)"} ?? "-")"
                let dupHover=interceptIfDuplicate(signature:hoverSig,method:.hover,summary:desc)
                if let done=dupHover.exhausted {return done}
                if dupHover.intercepted {continue}
                let focusRect:CGRect? = resolvedNorm.map { n in CGRect(x:max(0,n.0-70),y:max(0,n.1-70),width:140,height:140) }
                ScreenAnnotator.shared.clearAnnotations()
                let hoverPt=DesktopEngine.cocoaPoint(fromCG:targetCG)
                let hoverHaloRect=CGRect(x:hoverPt.x-28,y:hoverPt.y-20,width:56,height:40)
                lastTargetRect=hoverHaloRect
                ActionPointer.desktop.flashTarget(hoverHaloRect,tone:.targeting)
                lyrics.avoidClick(hoverPt)
                session.showTask("正在悬停 "+desc)
                do {
                    try await DesktopEngine.shared.performHover(
                        at:targetCG,
                        app:currentApp,
                        windowID:snap.windowID,
                        label:desc,
                        stripFrame:frame
                    )
                } catch {
                    if let exhausted=try handleActuatorError(error,method:.hover,signature:hoverSig,summary:desc) {
                        return exhausted
                    }
                    continue
                }
                let transition=try await captureTransition(
                    frame:snapshot,
                    tracker:tracker,
                    focusRect:focusRect,
                    minWait:0.28,
                    maxWait:1.0
                )
                if transition.changed {
                    fallback.recordProgress()
                    ActionPointer.desktop.flashTarget(hoverHaloRect,tone:.success)
                } else if session.nextStepPlan == nil {
                    fallback.recordNoEffect(method:.hover,signature:hoverSig,summary:desc)
                }
                session.nextStepPlan?.didPerform(zoomUsed==nil && targetHit != nil ? id.map(NextStepPlan.Step.hover):nil,
                    changed:transition.changed,stable:transition.stable)
                ActionJournal.shared.record(
                    appName:snap.appName,
                    bundleID:(currentApp ?? snap.app)?.bundleIdentifier,
                    actionType:"hover",
                    summary:"悬停 "+desc,
                    undoHint:.none
                )
                let suffix=transition.transition.isEmpty ? "" : "（\(transition.transition)）"
                if !transition.changed && session.nextStepPlan == nil && fallback.isExhausted {
                    return fallback.exhaustionSummary()
                }
                let step="已悬停 \(desc)\(suffix)"
                progress.append(step)
                session.activeProgress=progress
                session.log(step,"cursorarrow.motionlines")
                stepsTaken+=1
                decision = nextStepOrScreen(fallbackFull:snap.isFullScreen)
            case .type(let text,let id,let x,let y,let clear,let submit,let customLabel):
                guard stepsTaken < maxSteps else {return "已连续执行 \(maxSteps) 步，已暂停。"}
                let zoomUsed=activeZoom
                activeZoom=nil
                let targetHit:DesktopHit? = (id != nil && snapshot?.hits.indices.contains(id!) == true) ? snapshot?.hits[id!] : nil
                let targetCG:CGPoint? = {
                    if let targetHit {return targetHit.cgCenter}
                    if let snap=snapshot,let x,let y {
                        let mapped=zoomUsed?.mapToParent(localX:x,localY:y) ?? (x,y)
                        return snap.cgPoint(normX:mapped.0,normY:mapped.1)
                    }
                    return nil
                }()
                let desc=customLabel ?? "输入「\(String(text.prefix(18)))」"
                let typeSig="type:\(id.map(String.init) ?? "-"):\(x.map(String.init) ?? "-"),\(y.map(String.init) ?? "-"):\(clear):\(submit):\(String(text.prefix(24)))"
                let dupType=interceptIfDuplicate(signature:typeSig,method:.type,summary:desc)
                if let done=dupType.exhausted {return done}
                if dupType.intercepted {continue}
                let risk=SafetyGuard.riskReason(action:"type",detail:text+" "+desc)
                guard confirmAction(title:"输入文字？",detail:text,actionTitle:"输入",reason:risk) else {return "未执行"}
                ScreenAnnotator.shared.clearAnnotations()
                let typeHaloRect:CGRect? = targetCG.map { cg in
                    let pt=DesktopEngine.cocoaPoint(fromCG:cg)
                    return CGRect(x:pt.x-44,y:pt.y-18,width:88,height:36)
                } ?? lastTargetRect
                if let typeHaloRect {
                    lastTargetRect=typeHaloRect
                    ActionPointer.desktop.flashTarget(typeHaloRect,tone:.targeting)
                }
                session.showTask("正在输入…")
                let typeReflex=AXReflexWaiter()
                if let pid=(currentApp ?? snapshot?.app)?.processIdentifier {typeReflex.start(pid:pid)}
                defer {typeReflex.stop()}
                do {
                    try await DesktopEngine.shared.performType(
                        text:text,
                        at:targetCG,
                        app:currentApp,
                        hit:targetHit,
                        windowID:snapshot?.windowID,
                        clearFirst:clear,
                        submit:submit,
                        stripFrame:frame,
                        requireEmptyFocus:usingForecast
                    )
                } catch {
                    typeReflex.stop()
                    if let exhausted=try handleActuatorError(error,method:.type,signature:typeSig,summary:desc) {
                        return exhausted
                    }
                    continue
                }
                let transition=try await captureTransition(
                    frame:snapshot,
                    tracker:tracker,
                    minWait:0.28,
                    maxWait:1.2,
                    reflex:typeReflex
                )
                if transition.changed {
                    fallback.recordProgress()
                    if let typeHaloRect { ActionPointer.desktop.flashTarget(typeHaloRect,tone:.success) }
                } else {
                    fallback.recordNoEffect(method:.type,signature:typeSig,summary:desc)
                }
                let plainInput = zoomUsed==nil && targetHit != nil && !clear && !submit && risk==nil
                session.nextStepPlan?.didPerform(plainInput ? id.map{.type($0,text)}:nil,
                    changed:transition.changed,stable:transition.stable)
                ActionJournal.shared.record(
                    appName:snapshot?.appName ?? (currentApp?.localizedName ?? ""),
                    bundleID:(currentApp ?? snapshot?.app)?.bundleIdentifier,
                    actionType:"type",
                    summary:"输入「\(String(text.prefix(18)))」",
                    undoHint:.hotkey("cmd+z")
                )
                let suffix=transition.transition.isEmpty ? "" : "（\(transition.transition)）"
                if !transition.changed && fallback.isExhausted {
                    return fallback.exhaustionSummary()
                }
                let step="已输入「\(String(text.prefix(24)))」\(submit ? "并回车" : "")\(suffix)"
                progress.append(step)
                session.activeProgress=progress
                session.log(step,"keyboard")
                stepsTaken+=1
                decision = nextStepOrScreen(fallbackFull:snapshot?.isFullScreen ?? false)
            case .hotkey(let keys,let customLabel):
                activeZoom=nil
                guard stepsTaken < maxSteps else {return "已连续执行 \(maxSteps) 步，已暂停。"}
                let desc=customLabel ?? keys
                let hotkeySig="hotkey:\(keys.lowercased().replacingOccurrences(of:" ",with:""))"
                let dupHotkey=interceptIfDuplicate(signature:hotkeySig,method:.hotkey,summary:desc)
                if let done=dupHotkey.exhausted {return done}
                if dupHotkey.intercepted {continue}
                let risk=SafetyGuard.riskReason(action:"hotkey",detail:keys)
                guard confirmAction(title:"按下快捷键 \(keys)？",detail:desc,reason:risk) else {return "未执行"}
                ScreenAnnotator.shared.clearAnnotations()
                session.showTask("快捷键 "+desc)
                let hotkeyReflex=AXReflexWaiter()
                if let pid=(currentApp ?? snapshot?.app)?.processIdentifier {hotkeyReflex.start(pid:pid)}
                defer {hotkeyReflex.stop()}
                do {
                    try await DesktopEngine.shared.performHotkey(keys,app:currentApp,windowID:snapshot?.windowID)
                } catch {
                    hotkeyReflex.stop()
                    if let exhausted=try handleActuatorError(error,method:.hotkey,signature:hotkeySig,summary:desc) {
                        return exhausted
                    }
                    continue
                }
                let transition=try await captureTransition(
                    frame:snapshot,
                    tracker:tracker,
                    minWait:0.24,
                    maxWait:1.2,
                    reflex:hotkeyReflex
                )
                if transition.changed {
                    fallback.recordProgress()
                } else {
                    fallback.recordNoEffect(method:.hotkey,signature:hotkeySig,summary:desc)
                }
                let normKey=keys.lowercased().replacingOccurrences(of:" ",with:"")
                let undoHint:UndoKind = {
                    if normKey == "cmd+t" || normKey == "command+t" {return .closeTab}
                    if normKey == "cmd+z" || normKey == "command+z" {return .none}
                    return .hotkey("cmd+z")
                }()
                ActionJournal.shared.record(
                    appName:snapshot?.appName ?? (currentApp?.localizedName ?? ""),
                    bundleID:(currentApp ?? snapshot?.app)?.bundleIdentifier,
                    actionType:"hotkey",
                    summary:"快捷键 \(keys)",
                    undoHint:undoHint
                )
                let suffix=transition.transition.isEmpty ? "" : "（\(transition.transition)）"
                if !transition.changed && fallback.isExhausted {
                    return fallback.exhaustionSummary()
                }
                let step="已按快捷键 \(keys)（\(desc)）\(suffix)"
                progress.append(step)
                session.activeProgress=progress
                session.log(step,"command")
                stepsTaken+=1
                if session.instantSingleShot {return step}
                decision = nextStepOrScreen(fallbackFull:snapshot?.isFullScreen ?? false)
            case .menubar(let path):
                queuedActions.removeAll()
                activeZoom=nil
                guard stepsTaken < maxSteps else {return "已连续执行 \(maxSteps) 步，已暂停。"}
                let joined=path.joined(separator:" → ")
                let menuSig="menubar:\(joined.lowercased())"
                let dupMenu=interceptIfDuplicate(signature:menuSig,method:.menubar,summary:joined)
                if let done=dupMenu.exhausted {return done}
                if dupMenu.intercepted {continue}
                let risk=SafetyGuard.riskReason(action:"menubar",detail:joined)
                guard confirmAction(title:"执行菜单命令？",detail:joined,reason:risk) else {return "未执行"}
                ScreenAnnotator.shared.clearAnnotations()
                session.showTask("菜单 · "+(path.last ?? joined))
                let menuReflex=AXReflexWaiter()
                if let pid=(currentApp ?? snapshot?.app)?.processIdentifier {menuReflex.start(pid:pid)}
                defer {menuReflex.stop()}
                let executed:String
                do {
                    executed=try await DesktopEngine.shared.performMenuBar(app:currentApp,path:path)
                } catch {
                    menuReflex.stop()
                    if let exhausted=try handleActuatorError(error,method:.menubar,signature:menuSig,summary:joined) {
                        return exhausted
                    }
                    continue
                }
                let transition=try await captureTransition(
                    frame:snapshot,
                    tracker:tracker,
                    minWait:0.26,
                    maxWait:1.3,
                    reflex:menuReflex
                )
                if transition.changed {
                    fallback.recordProgress()
                } else {
                    fallback.recordNoEffect(method:.menubar,signature:menuSig,summary:joined)
                }
                let lower=executed.lowercased()
                let undoHint:UndoKind = (lower.contains("新建标签") || lower.contains("new tab")) ? .closeTab : .hotkey("cmd+z")
                ActionJournal.shared.record(
                    appName:snapshot?.appName ?? (currentApp?.localizedName ?? ""),
                    bundleID:(currentApp ?? snapshot?.app)?.bundleIdentifier,
                    actionType:"menubar",
                    summary:"菜单 "+executed,
                    undoHint:undoHint
                )
                let suffix=transition.transition.isEmpty ? "" : "（\(transition.transition)）"
                if !transition.changed && fallback.isExhausted {
                    return fallback.exhaustionSummary()
                }
                let step="已执行菜单 \(executed)\(suffix)"
                progress.append(step)
                session.activeProgress=progress
                session.log(step,"menubar.rectangle")
                stepsTaken+=1
                decision = .screen(full:snapshot?.isFullScreen ?? false)
            case .scroll(let direction,let amount,let x,let y):
                guard stepsTaken < maxSteps else {return "已连续执行 \(maxSteps) 步，已暂停。"}
                guard let snap=snapshot else {
                    decision = .screen(full:false)
                    continue
                }
                let zoomUsed=activeZoom
                activeZoom=nil
                let pt:CGPoint = {
                    if let x,let y {
                        let mapped=zoomUsed?.mapToParent(localX:x,localY:y) ?? (x,y)
                        return snap.cgPoint(normX:mapped.0,normY:mapped.1)
                    }
                    if let zoomUsed {
                        let mapped=zoomUsed.mapToParent(localX:500,localY:500)
                        return snap.cgPoint(normX:mapped.0,normY:mapped.1)
                    }
                    return CGPoint(x:snap.cgRect.midX,y:snap.cgRect.midY)
                }()
                let scrollSummary="向\(direction)滚动"
                let scrollSig="scroll:\(direction.lowercased()):\(amount):\(x.map(String.init) ?? "-"),\(y.map(String.init) ?? "-")"
                let dupScroll=interceptIfDuplicate(signature:scrollSig,method:.scroll,summary:scrollSummary)
                if let done=dupScroll.exhausted {return done}
                if dupScroll.intercepted {continue}
                ScreenAnnotator.shared.clearAnnotations()
                session.showTask("正在滚动页面")
                let scrollReflex=AXReflexWaiter()
                if let pid=(currentApp ?? snap.app)?.processIdentifier {scrollReflex.start(pid:pid)}
                defer {scrollReflex.stop()}
                do {
                    try await DesktopEngine.shared.performScroll(at:pt,app:currentApp,windowID:snap.windowID,direction:direction,amount:amount,stripFrame:frame)
                } catch {
                    scrollReflex.stop()
                    if let exhausted=try handleActuatorError(error,method:.scroll,signature:scrollSig,summary:scrollSummary) {
                        return exhausted
                    }
                    continue
                }
                let transition=try await captureTransition(
                    frame:snapshot,
                    tracker:tracker,
                    minWait:0.22,
                    maxWait:1.0,
                    reflex:scrollReflex
                )
                if transition.changed {
                    fallback.recordProgress()
                } else {
                    fallback.recordNoEffect(method:.scroll,signature:scrollSig,summary:scrollSummary)
                }
                session.nextStepPlan?.didPerform(zoomUsed==nil ? .scroll(direction):nil,
                    changed:transition.changed,stable:transition.stable)
                ActionJournal.shared.record(
                    appName:snap.appName,
                    bundleID:(currentApp ?? snap.app)?.bundleIdentifier,
                    actionType:"scroll",
                    summary:"向\(direction)滚动",
                    undoHint:.none
                )
                let suffix=transition.transition.isEmpty ? "" : "（\(transition.transition)）"
                if !transition.changed && fallback.isExhausted {
                    return fallback.exhaustionSummary()
                }
                let step="已向\(direction)滚动\(suffix)"
                progress.append(step)
                session.activeProgress=progress
                session.log(step,"arrow.up.arrow.down")
                stepsTaken+=1
                if session.instantSingleShot {return step}
                decision = nextStepOrScreen(fallbackFull:snap.isFullScreen)
            case .drag(let fx,let fy,let tx,let ty,let customLabel):
                queuedActions.removeAll()
                guard stepsTaken < maxSteps else {return "已连续执行 \(maxSteps) 步，已暂停。"}
                guard let snap=snapshot else {
                    decision = .screen(full:false)
                    continue
                }
                let zoomUsed=activeZoom
                activeZoom=nil
                let startNorm=zoomUsed?.mapToParent(localX:fx,localY:fy) ?? (fx,fy)
                let endNorm=zoomUsed?.mapToParent(localX:tx,localY:ty) ?? (tx,ty)
                let desc=customLabel ?? "拖拽"
                let dragSig="drag:\(startNorm.0),\(startNorm.1)->\(endNorm.0),\(endNorm.1)"
                let dupDrag=interceptIfDuplicate(signature:dragSig,method:.drag,summary:desc)
                if let done=dupDrag.exhausted {return done}
                if dupDrag.intercepted {continue}
                guard confirmAction(title:"执行拖拽？",detail:desc) else {return "未执行"}
                ScreenAnnotator.shared.clearAnnotations()
                session.showTask("正在"+desc)
                do {
                    try await DesktopEngine.shared.performDrag(
                        from:snap.cgPoint(normX:startNorm.0,normY:startNorm.1),
                        to:snap.cgPoint(normX:endNorm.0,normY:endNorm.1),
                        app:currentApp,
                        windowID:snap.windowID,
                        label:desc,
                        stripFrame:frame
                    )
                } catch {
                    if let exhausted=try handleActuatorError(error,method:.drag,signature:dragSig,summary:desc) {
                        return exhausted
                    }
                    continue
                }
                let transition=try await captureTransition(
                    frame:snapshot,
                    tracker:tracker,
                    minWait:0.24,
                    maxWait:1.2
                )
                if transition.changed {
                    fallback.recordProgress()
                } else {
                    fallback.recordNoEffect(method:.drag,signature:dragSig,summary:desc)
                }
                ActionJournal.shared.record(
                    appName:snap.appName,
                    bundleID:(currentApp ?? snap.app)?.bundleIdentifier,
                    actionType:"drag",
                    summary:desc,
                    undoHint:.hotkey("cmd+z")
                )
                let suffix=transition.transition.isEmpty ? "" : "（\(transition.transition)）"
                if !transition.changed && fallback.isExhausted {
                    return fallback.exhaustionSummary()
                }
                let step="已完成\(desc)\(suffix)"
                progress.append(step)
                session.activeProgress=progress
                session.log(step,"hand.draw")
                stepsTaken+=1
                decision = .screen(full:snap.isFullScreen)
            }
        }
    }

    func switchStyle(){
        voiceOnly.toggle()
        UserDefaults.standard.set(voiceOnly,forKey:Self.styleKey)
        installStyle()
    }

    private func installStyle(){
        snap?.cancel()
        let swap:()->Void = {[weak self] in self?.switchStyle()}
        let openBar:()->Void = {[weak self] in self?.toggleCommandBar()}
        let openHistory:()->Void = {[weak self] in self?.toggleHistoryDrawer()}
        let dismiss:()->Void = {[weak self] in self?.dismissToDock()}
        let toMode:(Helium.InputMode)->Void = {[weak self] mode in self?.switchInputMode(mode)}
        let size=voiceOnly ? VoiceOnlyView.size(for:session.taskLabel):NSSize(width:316,height:40)
        let display=screen ?? NSScreen.main
        let origin=display.map{topOrigin(position,on:$0,size:size)} ?? frame.origin
        contentView=nil
        setFrame(NSRect(origin:origin,size:size),display:false)
        if voiceOnly {
            let face=NSHostingView(rootView:VoiceOnlyView(s:session,showPanel:showPanel,switchStyle:swap,toggleCommandBar:openBar,toggleHistory:openHistory,dismissToDock:dismiss,switchMode:toMode,press:press))
            face.sizingOptions=[]
            contentView=face
        } else {
            let face=NSHostingView(rootView:StripView(s:session,showPanel:showPanel,switchStyle:swap,toggleCommandBar:openBar,toggleHistory:openHistory,dismissToDock:dismiss,switchMode:toMode,press:press))
            face.sizingOptions=[]
            contentView=face
        }
        invalidateShadow()
        savePosition()
        pointer.homeAnchor=orbAnchorOnScreen()
    }

    private static let slotKey="GroudigTopAlignment"
    enum Slot:String {case left,center,right}
    private var snap:Task<Void,Never>?
    private var position:Slot = .center

    private func topOrigin(_ slot:Slot,on display:NSScreen,size:NSSize)->NSPoint {
        let area=display.visibleFrame
        let top=min(area.maxY,display.frame.maxY-display.safeAreaInsets.top)
        let x:CGFloat
        switch slot {
        case .left:x=area.minX+6
        case .center:x=round(area.midX-size.width/2)
        case .right:x=area.maxX-size.width-6
        }
        return NSPoint(x:x,y:top-size.height-3)
    }
    private func nearest(_ x:CGFloat,on display:NSScreen)->Slot {
        let area=display.visibleFrame
        let third=area.width/3
        if x<area.minX+third {return .left}
        if x>area.maxX-third {return .right}
        return .center
    }
    private func savePosition(){
        saveFrame(usingName:Self.locationKey)
        UserDefaults.standard.set(position.rawValue,forKey:Self.slotKey)
        pointer.homeAnchor=orbAnchorOnScreen()
    }
    func place(_ slot:Slot,on display:NSScreen?=nil){
        guard let display=display ?? screen ?? NSScreen.main else {return}
        snap?.cancel()
        position=slot
        let end=topOrigin(slot,on:display,size:frame.size)
        let start=frame.minX
        guard isVisible,screen==display,abs(start-end.x)>1,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            setFrameOrigin(end);savePosition();return
        }
        snap=Task { @MainActor [weak self] in
            let duration=min(0.40,0.22+abs(end.x-start)/3600)
            let began=now()
            while !Task.isCancelled,let self {
                let t=min(1,(now()-began)/duration)
                self.setFrameOrigin(NSPoint(x:round(end.x+(start-end.x)*pow(1-t,3)),y:end.y))
                if t>=1 {self.savePosition();return}
                try? await Task.sleep(nanoseconds:12_000_000)
            }
        }
    }
    fileprivate func slide(to point:NSPoint,offset:CGFloat,released:Bool) {
        snap?.cancel()
        guard let display=NSScreen.screens.first(where:{$0.frame.contains(point)}) ?? screen else {return}
        let area=display.visibleFrame
        let x=min(max(point.x-offset,area.minX+6),area.maxX-frame.width-6)
        if released {place(nearest(x+frame.width/2,on:display),on:display)}
        else {setFrameOrigin(NSPoint(x:x,y:topOrigin(.center,on:display,size:frame.size).y))}
    }
    @objc func centerAtTop() {place(.center)}
    func keepOnScreen() {place(position);pointer.keepOnScreen()}
}

// The orb and caption are drag handles. Controls keep their own hit areas.
private struct DragArea:NSViewRepresentable {
    var click:()->Void
    final class Handle:NSView {
        var click:(()->Void)?
        private var anchor:NSPoint?
        private var moved=false
        override func acceptsFirstMouse(for event:NSEvent?)->Bool {true}
        override var mouseDownCanMoveWindow:Bool {false}
        override func resetCursorRects(){addCursorRect(bounds,cursor:.openHand)}
        override func mouseDown(with event:NSEvent){
            anchor=event.locationInWindow
            moved=false
        }
        override func mouseDragged(with event:NSEvent){
            guard let strip=window as? VoiceStrip,let anchor else {return}
            let delta=event.locationInWindow
            guard moved || hypot(delta.x-anchor.x,delta.y-anchor.y)>=2 else {return}
            moved=true
            strip.slide(to:strip.convertPoint(toScreen:delta),offset:anchor.x,released:false)
        }
        override func mouseUp(with event:NSEvent){
            guard let start=anchor else {return}
            anchor=nil
            if !moved {click?();return}
            guard let strip=window as? VoiceStrip else {return}
            strip.slide(to:strip.convertPoint(toScreen:event.locationInWindow),offset:start.x,released:true)
        }
    }
    func makeNSView(context:Context)->Handle {Handle()}
    func updateNSView(_ view:Handle,context:Context){view.click=click}
}

private struct StripView:View {
    @ObservedObject var s:Session
    @ObservedObject private var journal=ActionJournal.shared
    @ObservedObject private var coach=TeachCoach.shared
    @ObservedObject private var updater=UpdateController.shared
    let showPanel:()->Void
    let switchStyle:()->Void
    let toggleCommandBar:()->Void
    let toggleHistory:()->Void
    let dismissToDock:()->Void
    let switchMode:(Helium.InputMode)->Void
    @ObservedObject var press=StripPress()
    private var isActivelyRunning:Bool { s.appBusy || s.thinking }
    var label:String {
        if s.visionApp != nil {return "请说指令"}
        if !s.visionMessage.isEmpty {return s.visionMessage}
        if s.requesting {return "等待麦克风授权"}
        if s.denied {return "检查麦克风权限"}
        if s.model==nil {return "正在准备…"}
        if !s.micOn {return "Control computer"}
        if !s.feedback.isEmpty {return s.status}
        if !s.proposal.isEmpty {return "点此查看 He 建议"}
        if s.thinking {return "正在聆听 · He 处理中"}
        if !s.taskLabel.isEmpty {return s.taskLabel}
        return "正在聆听"
    }
    var body:some View {
        HStack(spacing:0){
            HStack(spacing:6){
                Text(label)
                    .font(.system(size:13,weight:.semibold))
                    .lineLimit(1).truncationMode(.tail)
                if s.executionMode != .background {
                    Text(s.executionMode.shortLabel)
                        .font(.system(size:10,weight:.semibold))
                        .foregroundStyle(s.executionMode == .drive ? Color.orange : Color.cyan)
                        .padding(.horizontal,5).padding(.vertical,1.5)
                        .background(
                            (s.executionMode == .drive ? Color.orange : Color.cyan).opacity(0.16),
                            in:Capsule()
                        )
                        .overlay(
                            Capsule().strokeBorder(
                                (s.executionMode == .drive ? Color.orange : Color.cyan).opacity(0.38),
                                lineWidth:0.6
                            )
                        )
                }
            }
            .padding(.leading,14)
            .frame(maxWidth:.infinity,maxHeight:.infinity,alignment:.leading)
            .overlay(DragArea{
                if s.denied || !s.feedback.isEmpty || !s.visionMessage.isEmpty || !s.proposal.isEmpty {showPanel()}
                else {NSApp.activate(ignoringOtherApps:true)}
            })
            .help("横向拖到顶部左侧、中央或右侧，单击后可从 Groudig 菜单打开设置")
            Button(action:toggleHistory) {
                Image(systemName:"clock.arrow.circlepath")
                    .font(.system(size:12.5,weight:.regular))
                    .frame(width:26,height:36)
                    .contentShape(Rectangle())
            }.buttonStyle(.plain)
             .help("最近记录（最多 10 条）")
             .accessibilityLabel("最近记录")
            Button(action:toggleCommandBar) {
                Image(systemName:"keyboard")
                    .font(.system(size:13,weight:.regular))
                    .frame(width:26,height:36)
                    .contentShape(Rectangle())
            }.buttonStyle(.plain)
             .help("文字指令栏（⌘⇧K）")
             .accessibilityLabel("文字指令栏")
            if isActivelyRunning {
                Button {
                    s.emergencyStop(reason:"已停止当前操作")
                } label:{
                    Image(systemName:"stop.fill")
                        .font(.system(size:10.5,weight:.bold))
                        .foregroundStyle(.white)
                        .frame(width:24,height:24)
                        .background(
                            LinearGradient(
                                colors:[Color(red:1.0,green:0.36,blue:0.32),Color(red:0.86,green:0.18,blue:0.20)],
                                startPoint:.top,
                                endPoint:.bottom
                            ),
                            in:Circle()
                        )
                        .overlay(Circle().strokeBorder(.white.opacity(0.30),lineWidth:0.75))
                        .shadow(color:Color.red.opacity(0.42),radius:4,y:1)
                        .frame(width:38,height:36,alignment:.center)
                        .contentShape(Rectangle())
                }.buttonStyle(.plain)
                 .help("一键急停当前操作（双击 Esc）")
                 .accessibilityLabel("急停当前操作")
            } else {
                Button {
                    if s.denied {showPanel()} else {s.toggleMic()}
                } label:{
                    HStack(spacing:5){
                        if s.micOn {
                            Circle().fill(Color(red:1,green:0.43,blue:0.36)).frame(width:6,height:6)
                        }
                        Image(systemName:s.busy ? "stop.fill":"mic")
                            .font(.system(size:s.busy ? 12:15,weight:.regular))
                            .frame(width:16)
                    }.padding(.trailing,11).frame(width:40,height:36,alignment:.trailing)
                     .contentShape(Rectangle())
                }.buttonStyle(.plain).disabled(s.model==nil)
                 .help(s.busy ? "停止聆听并取消任务（双击 Esc 急停）":"开始连续聆听（⌃Space）")
                 .accessibilityLabel(s.busy ? "停止聆听":"开始聆听")
            }
        }
        .frame(width:306,height:36)
        .foregroundStyle(Color.white.opacity(0.75))
        .background(LinearGradient(colors:[Color(white:0.185).opacity(0.84),Color(white:0.155).opacity(0.84),Color(white:0.22).opacity(0.84)],startPoint:.top,endPoint:.bottom),in:Capsule())
        .overlay(Capsule().strokeBorder(.white.opacity(0.19),lineWidth:0.8).allowsHitTesting(false))
        .background(StripGlass().allowsHitTesting(false))
        .clipShape(Capsule())
        .pressedShape(press.part == .bar,stretch:1.032,compression:0.955)
        .frame(width:316,height:40)
        .preferredColorScheme(.dark)
        .contextMenu {
            Button("最近记录（最多 10 条）",action:toggleHistory)
            Button("转成文字模式（⌘⇧K）"){switchMode(.text)}
            Button("切回语音模式（⌃Space）"){switchMode(.voice)}
            Menu("执行模式（\(s.executionMode.title)）") {
                ForEach(ExecutionMode.allCases) { mode in
                    Button {
                        s.executionMode=mode
                    } label:{
                        if s.executionMode == mode {
                            Label(mode.title,systemImage:"checkmark")
                        } else {
                            Text(mode.title)
                        }
                    }
                }
            }
            Toggle("丝滑自动执行",isOn:$s.autoExecute)
            Toggle("语音播报回复",isOn:$s.speakReplies)
            Toggle("隐私防截屏保护",isOn:$s.privacyShieldEnabled)
            Menu("光标速度（\(s.pointerSpeed.rawValue)）") {
                ForEach(PointerSpeed.allCases,id:\.self){spd in
                    Button(spd.rawValue){s.pointerSpeed=spd}
                }
            }
            Divider()
            Button("撤销上一步"){s.triggerUndoLast()}.disabled(!journal.canUndoLast)
            if coach.active {
                Button("退出教学指引"){TeachCoach.shared.stop()}
            }
            VisionMenu(s:s)
            Button("切换到纯语音",action:switchStyle)
            Button(s.busy ? "暂停聆听":"恢复聆听"){s.toggleMic()}.disabled(s.model==nil)
            Button("急停当前任务（双击 Esc）"){s.emergencyStop()}
            Divider()
            Button("权限引导…"){
                let sessionRef=s
                OnboardingWindowController.shared.show(heReady:{ [weak sessionRef] in sessionRef?.heReady ?? false })
            }
            Button(updater.availableUpdate.map { "发现新版本 v\($0.version.description)" } ?? "检查更新…") {
                UpdateController.shared.checkNow(userInitiated:true)
            }
            Button("收起到 Dock",action:dismissToDock)
            Button("退出 Groudig"){NSApp.terminate(nil)}
        }
    }
}

struct VoiceOnlyView:View {
    private final class Hover:ObservableObject { @Published var inside=false }
    @StateObject private var hover=Hover()
    static let size=NSSize(width:168,height:80)
    static func size(for task:String)->NSSize {
        size
    }
    @ObservedObject var s:Session
    @ObservedObject private var journal=ActionJournal.shared
    @ObservedObject private var coach=TeachCoach.shared
    @ObservedObject private var updater=UpdateController.shared
    let showPanel:()->Void
    let switchStyle:()->Void
    let toggleCommandBar:()->Void
    let toggleHistory:()->Void
    let dismissToDock:()->Void
    let switchMode:(Helium.InputMode)->Void
    @ObservedObject var press=StripPress()
    private var isActivelyRunning:Bool { s.appBusy || s.thinking }
    private var label:String {
        if s.denied {return "检查权限"}
        if !s.taskLabel.isEmpty {return s.taskLabel}
        if s.visionApp != nil {return "请说指令"}
        if !s.visionMessage.isEmpty {return s.visionMessage}
        if s.requesting {return "授权中…"}
        if !s.proposal.isEmpty {return "查看建议"}
        if s.micOn && !s.feedback.isEmpty {return s.feedback}
        if s.micOn && s.thinking {return "He 处理中"}
        if s.micOn {return "Listening"}
        return s.model == nil ? "准备中…" : "已暂停"
    }
    private func focus(){
        if s.denied || !s.feedback.isEmpty || !s.visionMessage.isEmpty || !s.proposal.isEmpty {showPanel()}
        else {NSApp.activate(ignoringOtherApps:true)}
    }
    private func hoverCircleButton(systemName:String,tint:Color = .white,fill:Color = Color(white:0.15).opacity(0.84),help:String,action:@escaping ()->Void) -> some View {
        Button(action:action) {
            Image(systemName:systemName)
                .font(.system(size:10.5,weight:.semibold))
                .foregroundStyle(tint)
                .frame(width:22,height:22)
                .background(fill,in:Circle())
                .overlay(Circle().strokeBorder(.white.opacity(0.22),lineWidth:0.75))
                .shadow(color:.black.opacity(0.42),radius:2,y:1)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
    }
    var body:some View {
        let bounds=Self.size
        let pillWidth:CGFloat = s.executionMode == .background ? 84 : 112
        ZStack(alignment:.top) {
            HStack(spacing:4){
                Text(label)
                    .font(.system(size:11,weight:.semibold))
                    .foregroundStyle(Color(white:0.88))
                    .lineLimit(1).minimumScaleFactor(0.78)
                    .truncationMode(.tail)
                if s.executionMode != .background {
                    Text(s.executionMode.shortLabel)
                        .font(.system(size:9,weight:.bold))
                        .foregroundStyle(s.executionMode == .drive ? Color.orange : Color.cyan)
                        .padding(.horizontal,4).padding(.vertical,1)
                        .background(
                            (s.executionMode == .drive ? Color.orange : Color.cyan).opacity(0.18),
                            in:Capsule()
                        )
                }
            }
            .frame(width:pillWidth,height:28)
            .padding(.horizontal,10)
            .overlay(DragArea(click:focus))
            .help(label)
            .background(LinearGradient(colors:[Color(white:0.21),Color(white:0.145),Color(white:0.19)],startPoint:.top,endPoint:.bottom),in:Capsule())
            .overlay(Capsule().strokeBorder(.white.opacity(0.18),lineWidth:0.75).allowsHitTesting(false))
            .pressedShape(press.part == .bar,stretch:1+min(0.055,6/bounds.width),compression:0.95)
            .offset(y:50)

            VoiceOrb(size:48,active:s.micOn,power:s.voiceLevel,state:s.orbVisualState)
                .pressedShape(press.part == .orb,stretch:1.085,compression:0.96)
                .overlay(DragArea(click:focus).frame(width:44,height:44))
                .help("横向拖到顶部左侧、中央或右侧，单击后可从 Groudig 菜单打开设置")
                .offset(y:7)

            // Left hover controls: History + Text Bar
            HStack(spacing:5){
                hoverCircleButton(systemName:"clock.arrow.circlepath",help:"最近记录（最多 10 条）",action:toggleHistory)
                hoverCircleButton(systemName:"keyboard",help:"文字指令栏（⌘⇧K）",action:toggleCommandBar)
            }
            .offset(x:-55,y:18)
            .opacity(hover.inside ? 1:0)
            .allowsHitTesting(hover.inside)
            .animation(.easeOut(duration:0.14),value:hover.inside)

            // Right hover controls: Switch to strip + Emergency Stop (when active) or Mic toggle
            HStack(spacing:5){
                Button(action:switchStyle) {
                    RoundedRectangle(cornerRadius:2.4)
                        .strokeBorder(.white,lineWidth:1.1)
                        .frame(width:11,height:10)
                        .overlay(Capsule().fill(.white).frame(width:1.1,height:5.5).offset(x:2.8))
                        .frame(width:22,height:22)
                        .background(Color(white:0.15).opacity(0.84),in:Circle())
                        .overlay(Circle().strokeBorder(.white.opacity(0.22),lineWidth:0.75))
                        .shadow(color:.black.opacity(0.42),radius:2,y:1)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help("切换到胶囊浮窗（⌘D）")
                .accessibilityLabel("切换到胶囊浮窗")

                if isActivelyRunning {
                    hoverCircleButton(
                        systemName:"stop.fill",
                        tint:.white,
                        fill:Color(red:0.92,green:0.24,blue:0.24).opacity(0.95),
                        help:"一键急停当前操作（双击 Esc）"
                    ) {
                        s.emergencyStop(reason:"已停止当前操作")
                    }
                } else {
                    hoverCircleButton(
                        systemName:s.micOn ? "mic.fill":"mic.slash",
                        tint:s.micOn ? Color.cyan : Color.white.opacity(0.78),
                        help:s.micOn ? "暂停聆听（⌃Space）":"开始连续聆听（⌃Space）"
                    ) {
                        if s.denied {showPanel()} else {s.toggleMic()}
                    }
                    .disabled(s.model == nil)
                }
            }
            .offset(x:55,y:18)
            .opacity(hover.inside ? 1:0)
            .allowsHitTesting(hover.inside)
            .animation(.easeOut(duration:0.14),value:hover.inside)
        }
        .frame(width:bounds.width,height:bounds.height,alignment:.top)
        .contentShape(Rectangle())
        .onHover {hover.inside=$0}
        .preferredColorScheme(.dark)
        .contextMenu {
            Button("最近记录（最多 10 条）",action:toggleHistory)
            Button("转成文字模式（⌘⇧K）"){switchMode(.text)}
            Button("切回语音模式（⌃Space）"){switchMode(.voice)}
            Menu("执行模式（\(s.executionMode.title)）") {
                ForEach(ExecutionMode.allCases) { mode in
                    Button {
                        s.executionMode=mode
                    } label:{
                        if s.executionMode == mode {
                            Label(mode.title,systemImage:"checkmark")
                        } else {
                            Text(mode.title)
                        }
                    }
                }
            }
            Toggle("丝滑自动执行",isOn:$s.autoExecute)
            Toggle("语音播报回复",isOn:$s.speakReplies)
            Toggle("隐私防截屏保护",isOn:$s.privacyShieldEnabled)
            Menu("光标速度（\(s.pointerSpeed.rawValue)）") {
                ForEach(PointerSpeed.allCases,id:\.self){spd in
                    Button(spd.rawValue){s.pointerSpeed=spd}
                }
            }
            Divider()
            Button("撤销上一步"){s.triggerUndoLast()}.disabled(!journal.canUndoLast)
            if coach.active {
                Button("退出教学指引"){TeachCoach.shared.stop()}
            }
            VisionMenu(s:s)
            Button("切换到胶囊浮窗",action:switchStyle)
            Button(s.busy ? "暂停聆听":"恢复聆听"){s.toggleMic()}.disabled(s.model==nil)
            Button("急停当前任务（双击 Esc）"){s.emergencyStop()}
            Divider()
            Button("权限引导…"){
                let sessionRef=s
                OnboardingWindowController.shared.show(heReady:{ [weak sessionRef] in sessionRef?.heReady ?? false })
            }
            Button(updater.availableUpdate.map { "发现新版本 v\($0.version.description)" } ?? "检查更新…") {
                UpdateController.shared.checkNow(userInitiated:true)
            }
            Button("收起到 Dock",action:dismissToDock)
            Button("退出 Groudig"){NSApp.terminate(nil)}
        }
    }
}

private struct VisionMenu:View {
    @ObservedObject var s:Session
    var body:some View {
        Toggle("聆听时自动看屏（前台窗口变化时发给 He）",isOn:$s.automaticWatch)
        if s.watchEnabled {
            Button("显示 He 看到的内容"){s.showObservation()}.disabled(s.appBusy)
        }
        Menu("发送主窗口截图给 He · 单次语音") {
            ForEach(NSWorkspace.shared.runningApplications.filter {
                $0.activationPolicy == .regular && $0.processIdentifier != ProcessInfo.processInfo.processIdentifier
            },id:\.processIdentifier){app in
                Button(app.localizedName ?? "应用"){s.armVision(app)}
            }
        }.disabled(!s.canArmVision)
    }
}

@MainActor
final class CommandBarPanel:NSPanel {
    private let state=CommandBarState()
    private let onSubmit:(String)->Void
    private let onCancel:()->Void
    private let onVoiceMode:()->Void

    override var canBecomeKey:Bool {true}
    override var canBecomeMain:Bool {false}

    init(onSubmit:@escaping(String)->Void,onCancel:@escaping()->Void,onVoiceMode:@escaping()->Void){
        self.onSubmit=onSubmit
        self.onCancel=onCancel
        self.onVoiceMode=onVoiceMode
        super.init(contentRect:NSRect(x:0,y:0,width:454,height:48),
                   styleMask:[.borderless,.nonactivatingPanel],backing:.buffered,defer:false)
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces,.fullScreenAuxiliary,.ignoresCycle]
        isFloatingPanel=true
        hidesOnDeactivate=false
        isReleasedWhenClosed=false
        isOpaque=false
        backgroundColor = .clear
        hasShadow=true
        let host=NSHostingView(rootView:CommandBarView(state:state,onSubmit:{ [weak self] text in
            self?.state.text=""
            self?.onSubmit(text)
        },onCancel:{ [weak self] in
            self?.onCancel()
        },onVoiceMode:{ [weak self] in
            self?.state.text=""
            self?.onVoiceMode()
        }))
        host.sizingOptions=[]
        contentView=host
    }

    func show(below stripFrame:NSRect,steering:Bool=false){
        let area=(NSScreen.screens.first(where:{$0.frame.intersects(stripFrame)}) ?? NSScreen.main)?.visibleFrame
            ?? NSRect(x:0,y:0,width:1440,height:900)
        let x=min(max(round(stripFrame.midX-frame.width/2),area.minX+12),area.maxX-frame.width-12)
        let y=max(area.minY+12,stripFrame.minY-frame.height-10)
        setFrameOrigin(NSPoint(x:x,y:y))
        state.steering=steering
        state.focusToken+=1
        NSApp.activate(ignoringOtherApps:true)
        makeKeyAndOrderFront(nil)
    }

    override func cancelOperation(_ sender:Any?){
        onCancel()
    }
}

@MainActor
private final class CommandBarState:ObservableObject {
    @Published var text=""
    @Published var focusToken=0
    @Published var steering=false
}

private struct CommandBarView:View {
    @ObservedObject var state:CommandBarState
    let onSubmit:(String)->Void
    let onCancel:()->Void
    let onVoiceMode:()->Void
    @FocusState private var focused:Bool

    var body:some View {
        HStack(spacing:10){
            Image(systemName:state.steering ? "arrow.triangle.branch" : "sparkles")
                .font(.system(size:14,weight:.semibold))
                .foregroundStyle(state.steering ? Color.orange : Color.cyan)
            TextField(state.steering ? "任务已暂停 · 输入插话或纠偏（回车立即转向 / Esc 继续）" : "文字模式 · 输入指令，或输入“切回语音模式”",text:$state.text)
                .textFieldStyle(.plain)
                .font(.system(size:13.5,weight:.medium))
                .foregroundStyle(.white)
                .focused($focused)
                .onSubmit {
                    let value=state.text.trimmingCharacters(in:.whitespacesAndNewlines)
                    guard !value.isEmpty else {onCancel();return}
                    onSubmit(value)
                }
            Button(action:onVoiceMode) {
                Image(systemName:"mic.circle.fill")
                    .font(.system(size:18))
                    .foregroundStyle(Color.white.opacity(0.68))
            }.buttonStyle(.plain).help("切回语音模式（⌃Space）")
            Button {
                let value=state.text.trimmingCharacters(in:.whitespacesAndNewlines)
                guard !value.isEmpty else {onCancel();return}
                onSubmit(value)
            } label:{
                Image(systemName:"arrow.up.circle.fill")
                    .font(.system(size:18))
                    .foregroundStyle(state.text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty ? Color.white.opacity(0.35) : Color.cyan)
            }.buttonStyle(.plain)
        }
        .padding(.horizontal,15)
        .frame(width:454,height:48)
        .background(Color(white:0.13).opacity(0.92),in:Capsule())
        .overlay(Capsule().strokeBorder(Color.cyan.opacity(0.42),lineWidth:1.0))
        .preferredColorScheme(.dark)
        .onAppear {focused=true}
        .onChange(of:state.focusToken) {focused=true}
    }
}
