import AppKit
import SwiftUI

enum PointerSpeed:String,CaseIterable {
    case careful="慢速跟随",normal="标准",fast="极速"
    var glideDuration:Double {
        switch self {case .careful:return 0.38;case .normal:return 0.22;case .fast:return 0.11}
    }
    var settleDelay:Double {
        switch self {case .careful:return 0.36;case .normal:return 0.24;case .fast:return 0.13}
    }
}

@MainActor
private final class PointerVisualState:ObservableObject {
    @Published var label=""
    @Published var pressed=false
    @Published var thinking=false
    @Published var scale:CGFloat=1.0
    @Published var tilt:Double=0.0
    @Published var pulse=false
}

// A click-through cursor follows confirmed activations without changing the
// hardware pointer, keyboard focus, or the time taken to launch the app.
@MainActor final class ActionPointer:NSPanel {
    static let desktop=ActionPointer()
    private static let speedKey="GroudigPointerSpeed"
    var speed=PointerSpeed(rawValue:UserDefaults.standard.string(forKey:ActionPointer.speedKey) ?? "") ?? .normal {
        didSet {UserDefaults.standard.set(speed.rawValue,forKey:Self.speedKey)}
    }
    /// Screen coordinate (Cocoa) of the top VoiceStrip orb where the cursor launches from & retracts into.
    var homeAnchor:CGPoint?
    private var previewMotion:Task<Void,Never>?
    // Drawing only. No onStep callback, mouse events, hover or press here.
    func preview(at point:CGPoint) {
        guard enabled else {return}
        previewMotion?.cancel()
        previewMotion=Task { @MainActor [weak self] in
            guard let self,!Task.isCancelled else {return}
            do {
                try await self.glide(from:self.homeAnchor ?? point,to:point,label:"预览",preview:true)
                try await Task.sleep(nanoseconds:4_000_000_000)
                self.endPreview()
            } catch {}
        }
    }
    func endPreview(keepPosition:Bool=false) {
        guard let previewMotion else {return}
        previewMotion.cancel()
        self.previewMotion=nil
        if !keepPosition {hideImmediately()}
    }
    private(set) var enabled = !UserDefaults.standard.bool(forKey:"GroudigHidePointer")
    weak var visibilityMenu:NSMenuItem?
    private let visual=PointerVisualState()
    private var hideTask:Task<Void,Never>?
    private var hoverTask:Task<Void,Never>?
    @discardableResult func setEnabled(_ visible:Bool)->String {
        enabled=visible
        UserDefaults.standard.set(!visible,forKey:"GroudigHidePointer")
        visibilityMenu?.state=visible ? .on:.off
        motion?.cancel()
        if !visible {hideImmediately()}
        return visible ? "已开启助手光标，操作时从浮窗飞出、空闲自动收起。":"已关闭助手光标。"
    }
    private var tip:CGPoint {
        CGPoint(x:frame.minX+16,y:frame.maxY-16)
    }
    private func moveTip(to cocoaTip:CGPoint){
        setFrameTopLeftPoint(CGPoint(x:cocoaTip.x-16,y:cocoaTip.y+16))
    }
    private func stopHover(){
        hoverTask?.cancel();hoverTask=nil
        visual.thinking=false
    }
    func startDesktop(){
        hideImmediately()
    }
    func keepOnScreen(){
        guard isVisible,let screen=NSScreen.main else {return}
        if !NSScreen.screens.contains(where:{$0.visibleFrame.contains(tip)}) {
            let area=screen.visibleFrame
            moveTip(to:CGPoint(x:area.minX+area.width*0.78,y:area.minY+area.height*0.66))
        }
    }
    func hideImmediately(){
        endPreview(keepPosition:true)
        hideTask?.cancel();hideTask=nil
        motion?.cancel();motion=nil
        stopHover()
        ScreenAnnotator.shared.clearCursorTrail()
        visual.pressed=false;visual.scale=1.0;visual.tilt=0
        alphaValue=0
        orderOut(nil)
    }
    func flashTarget(_ rect: CGRect, tone: HaloTone, label: String = "") {
        ScreenAnnotator.shared.showTargetHalo(rect: rect, tone: tone, label: label)
    }

    /// Skydive-style gentle breathing hover state between consecutive multi-step actions.
    func setThinking(_ active:Bool,label:String="观察界面"){
        guard enabled else {return}
        if !active {stopHover();return}
        guard isVisible else {return}
        hideTask?.cancel();hideTask=nil
        stopHover()
        visual.thinking=true
        visual.pressed=false
        visual.label=String(label.prefix(8))
        visual.tilt=0
        let anchor=tip
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {return}
        hoverTask=Task { @MainActor [weak self] in
            let began=now()
            while let self,!Task.isCancelled,self.isVisible,self.visual.thinking {
                let phase=(now()-began)*3.2
                let dy=CGFloat(sin(phase)*2.2)
                let dx=CGFloat(cos(phase*0.7)*1.2)
                self.moveTip(to:CGPoint(x:anchor.x+dx,y:anchor.y+dy))
                try? await Task.sleep(nanoseconds:16_000_000)
            }
        }
    }
    /// Retracts the cursor smoothly back into the top VoiceStrip along a curved trail when idle.
    func rest(after delay:Double=0.42){
        hideTask?.cancel();hideTask=nil
        stopHover()
        guard isVisible else {return}
        guard delay>=0,!NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            hideImmediately()
            return
        }
        hideTask=Task { @MainActor [weak self] in
            if delay>0 {
                try? await Task.sleep(nanoseconds:UInt64(delay*1e9))
            }
            guard let self,!Task.isCancelled,self.isVisible else {return}
            self.visual.pressed=false
            self.visual.thinking=false
            self.visual.label=""
            let start=self.tip
            let target=self.homeAnchor ?? CGPoint(x:start.x,y:start.y+40)
            let dist=hypot(target.x-start.x,target.y-start.y)
            let duration=min(0.32,max(0.18,Double(dist)/2400.0))
            let cp=self.curveControl(from:start,to:target,flip:true)
            let began=now()
            while !Task.isCancelled {
                let t=min(1.0,(now()-began)/duration)
                let eased=t*t*(3-2*t)
                let pt=self.quadBezier(start,cp,target,t:CGFloat(eased))
                self.moveTip(to:pt)
                self.visual.scale=CGFloat(1.0-0.62*eased)
                self.visual.tilt=14.0*eased
                self.alphaValue=CGFloat(max(0,1.0-eased*1.15))
                if t<0.85 {ScreenAnnotator.shared.appendCursorTrail(pt)}
                if t>=1.0 {
                    self.visual.scale=1.0
                    self.visual.tilt=0
                    self.alphaValue=0
                    self.orderOut(nil)
                    return
                }
                try? await Task.sleep(nanoseconds:10_000_000)
            }
        }
    }
    private func quadBezier(_ p0:CGPoint,_ c:CGPoint,_ p1:CGPoint,t:CGFloat)->CGPoint {
        let u=1-t
        return CGPoint(x:u*u*p0.x+2*u*t*c.x+t*t*p1.x,y:u*u*p0.y+2*u*t*c.y+t*t*p1.y)
    }
    private func curveControl(from a:CGPoint,to b:CGPoint,flip:Bool=false)->CGPoint {
        let dx=b.x-a.x,dy=b.y-a.y
        let dist=hypot(dx,dy)
        guard dist>24 else {return CGPoint(x:(a.x+b.x)/2,y:(a.y+b.y)/2)}
        let arc=min(48,max(12,dist*0.14))*(flip ? -1:1)
        let nx = -dy/dist, ny = dx/dist
        return CGPoint(x:(a.x+b.x)/2+nx*arc,y:(a.y+b.y)/2+ny*arc)
    }
    var onStep:((String,Int,Int,CGPoint)->Void)?
    private var motion:Task<Void,Never>?
    override var canBecomeKey:Bool {false}
    override var canBecomeMain:Bool {false}
    init(){
        super.init(contentRect:NSRect(x:0,y:0,width:152,height:74),
                   styleMask:[.nonactivatingPanel,.borderless],backing:.buffered,defer:false)
        backgroundColor = .clear
        isOpaque=false
        level = .statusBar
        ignoresMouseEvents=true
        hasShadow=false
        hidesOnDeactivate=false
        isReleasedWhenClosed=false
        animationBehavior = .none
        collectionBehavior = [.canJoinAllSpaces,.fullScreenAuxiliary,.ignoresCycle,.stationary]
        let host=NSHostingView(rootView:PointerBadge(state:visual))
        host.sizingOptions=[]
        contentView=host
    }

    // WindowServer uses top-left coordinates on the primary display.
    private func destination(_ pid:pid_t)->CGPoint? {
        guard let primary=NSScreen.screens.first,
              let rows=CGWindowListCopyWindowInfo([.optionOnScreenOnly,.excludeDesktopElements],kCGNullWindowID) as? [[String:Any]] else {return nil}
        for row in rows {
            guard row[kCGWindowOwnerPID as String] as? pid_t==pid,
                  row[kCGWindowLayer as String] as? Int==0,
                  let bounds=row[kCGWindowBounds as String] as? [String:Any],
                  let rect=CGRect(dictionaryRepresentation:bounds as CFDictionary),
                  rect.width>=100,rect.height>=70 else {continue}
            let appRect=NSRect(x:rect.minX,y:primary.frame.maxY-rect.maxY,width:rect.width,height:rect.height)
            guard let area=NSScreen.screens.map({$0.visibleFrame.intersection(appRect)})
                .max(by:{$0.width*$0.height<$1.width*$1.height}),area.width>96,area.height>58 else {continue}
            return CGPoint(x:area.midX-6,y:area.maxY-min(96,max(20,area.height*0.14)))
        }
        return nil
    }
    func point(to target:Target?,from strip:NSRect){
        motion?.cancel()
        hideTask?.cancel();hideTask=nil
        guard enabled,let target else {rest(after:0);return}
        motion=Task { @MainActor [weak self] in
            guard let self else {return}
            for _ in 0..<12 {
                guard !Task.isCancelled,let app=NSWorkspace.shared.frontmostApplication,
                      app.bundleIdentifier==target.spec.1 else {return}
                if let tip=self.destination(app.processIdentifier){
                    self.visual.label=target.title
                    self.visual.pressed=false
                    self.visual.thinking=false
                    self.visual.scale=1.0
                    let start=self.isVisible && self.alphaValue>0.2 ? self.tip:(self.homeAnchor ?? CGPoint(x:strip.midX,y:strip.minY))
                    await self.travel(from:start,to:tip,pid:app.processIdentifier)
                    return
                }
                try? await Task.sleep(nanoseconds:50_000_000)
            }
        }
    }
    private func travel(from origin:CGPoint,to tip:CGPoint,pid:pid_t) async {
        hideTask?.cancel();hideTask=nil
        stopHover()
        let start=now()
        let duration=NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0.0:max(0.16,speed.glideDuration)
        let cp=curveControl(from:origin,to:tip)
        while !Task.isCancelled {
            let elapsed=now()-start
            guard elapsed<duration+0.68,NSWorkspace.shared.frontmostApplication?.processIdentifier==pid else {break}
            let t=duration==0 ? 1:min(1,elapsed/duration)
            let progress=1-pow(1-t,3)
            let pt=quadBezier(origin,cp,tip,t:CGFloat(progress))
            moveTip(to:pt)
            if t<1 {
                visual.scale=CGFloat(0.65+0.35*progress)
                ScreenAnnotator.shared.appendCursorTrail(pt)
            } else {
                visual.scale=1.0
            }
            alphaValue=1
            if !isVisible {orderFrontRegardless()}
            try? await Task.sleep(nanoseconds:12_000_000)
        }
        if !Task.isCancelled {rest(after:0.05)}
    }
}

private struct PointerBadge:View {
    @ObservedObject var state:PointerVisualState
    var body:some View {
        ZStack(alignment:.topLeading) {
            // Skydive soft luminous breathing halo around tip while waiting/observing
            if state.thinking {
                Circle()
                    .stroke(
                        LinearGradient(colors:[Color.cyan.opacity(0.85),Color.blue.opacity(0.65)],startPoint:.topLeading,endPoint:.bottomTrailing),
                        lineWidth:state.pulse ? 2.2 : 1.3
                    )
                    .fill(Color.cyan.opacity(state.pulse ? 0.14 : 0.05))
                    .frame(width:state.pulse ? 28 : 20,height:state.pulse ? 28 : 20)
                    .offset(x:state.pulse ? 2 : 6,y:state.pulse ? 2 : 6)
                    .shadow(color:Color.cyan.opacity(0.55),radius:6)
            }
            CursorGlyph.pointer
                .fill(LinearGradient(colors:[state.pressed ? Color.white : Color.cyan,Color.blue],startPoint:UnitPoint(x:0.05,y:0.1),endPoint:UnitPoint(x:0.19,y:0.47)))
                .stroke(.white,style:StrokeStyle(lineWidth:1.7,lineJoin:.round))
                .scaleEffect((state.pressed ? 0.85 : 1.0)*state.scale,anchor:UnitPoint(x:0.12,y:0.12))
                .rotationEffect(.degrees(state.tilt),anchor:UnitPoint(x:0.12,y:0.12))
                .offset(x:10+(state.pressed ? 1 : 0),y:10+(state.pressed ? 2 : 0))
                .shadow(color:Color.cyan.opacity(state.pressed ? 0.85 : 0.45),radius:state.pressed ? 6 : 3,y:1)
            HStack(spacing: 4) {
                if state.thinking {
                    Circle()
                        .fill(Color.cyan)
                        .frame(width: 5, height: 5)
                        .opacity(state.pulse ? 1.0 : 0.35)
                }
                Text(state.label)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.96))
                    .lineLimit(1)
            }
            .padding(.horizontal, 9.5)
            .padding(.vertical, 4)
            .background(
                Capsule()
                    .fill(Color(red: 0.08, green: 0.11, blue: 0.17).opacity(0.86))
                    .overlay(
                        Capsule()
                            .fill(
                                LinearGradient(
                                    colors: [Color.white.opacity(0.14), Color.clear],
                                    startPoint: .top,
                                    endPoint: .center
                                )
                            )
                    )
            )
            .overlay(
                Capsule()
                    .strokeBorder(
                        LinearGradient(
                            colors: [
                                Color.white.opacity(0.32),
                                Color.cyan.opacity(0.55),
                                Color.cyan.opacity(0.18)
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 0.85
                    )
            )
            .shadow(color: .black.opacity(0.32), radius: 5, y: 2)
            .offset(x: 33, y: 34)
            .opacity(state.label.isEmpty ? 0 : 1)
            .scaleEffect((state.label.isEmpty ? 0.88 : 1.0) * state.scale, anchor: .topLeading)
            .animation(.easeOut(duration: 0.16), value: state.label.isEmpty)
        }
        .frame(width: 152, height: 74, alignment: .topLeading)
        .allowsHitTesting(false)
        .shadow(color:.black.opacity(0.24),radius:state.pressed ? 1 : 2.5,y:1)
        .accessibilityHidden(true)
        .onAppear {
            withAnimation(.easeInOut(duration:0.8).repeatForever(autoreverses:true)) {
                state.pulse=true
            }
        }
    }
}

import ApplicationServices
import ScreenCaptureKit

extension ActionPointer {
    private func attr(_ element:AXUIElement,_ name:String)->CFTypeRef? {
        var value:CFTypeRef?
        guard AXUIElementCopyAttributeValue(element,name as CFString,&value) == .success else {return nil}
        return value
    }
    private func button(_ window:AXUIElement,_ label:String) throws ->AXUIElement {
        var stack=[window],matches=[AXUIElement]()
        var count=0
        while let node=stack.popLast(){
            count+=1
            if count>500 {throw Problem("窗口控件过多，已停止")}
            if attr(node,kAXRoleAttribute) as? String == kAXButtonRole {
                if attr(node,kAXDescriptionAttribute) as? String == label || attr(node,kAXTitleAttribute) as? String == label {
                    matches.append(node)
                }
            } else if let children=attr(node,kAXChildrenAttribute) as? [AXUIElement] {
                stack+=children
            }
        }
        guard matches.count==1 else {throw Problem("无法唯一定位按钮 "+label)}
        return matches[0]
    }
    private func center(_ node:AXUIElement) throws ->CGPoint {
        var origin=CGPoint.zero,size=CGSize.zero
        guard let pos=attr(node,kAXPositionAttribute),let rect=attr(node,kAXSizeAttribute),
              CFGetTypeID(pos)==AXValueGetTypeID(),CFGetTypeID(rect)==AXValueGetTypeID(),
              AXValueGetValue(pos as! AXValue,.cgPoint,&origin),
              AXValueGetValue(rect as! AXValue,.cgSize,&size),
              size.width>0,size.height>0,let screen=NSScreen.screens.first,
              attr(node,kAXEnabledAttribute) as? Bool==true else {throw Problem("目标按钮不可用")}
        return CGPoint(x:origin.x+size.width/2,y:screen.frame.maxY-origin.y-size.height/2)
    }
    func press(in app:NSRunningApplication,labels:[String],from strip:NSRect) async throws {
        guard AXIsProcessTrusted() else {throw Problem("请在系统设置的辅助功能中允许 Groudig")}
        let root=AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root,0.35)
        guard let window=attr(root,kAXMainWindowAttribute) ?? (attr(root,kAXWindowsAttribute) as? [AXUIElement])?.first,
              CFGetTypeID(window)==AXUIElementGetTypeID() else {throw Problem("找不到应用窗口")}
        let target=window as! AXUIElement
        try await performClicks(app,from:strip,count:labels.count){i in
            let node=try self.button(target,labels[i])
            return (node,labels[i],try self.center(node))
        }
    }
    func glide(from origin:CGPoint,to tip:CGPoint,label:String,pressed:Bool=false,preview:Bool=false) async throws {
        if !preview {endPreview(keepPosition:true)}
        motion?.cancel()
        hideTask?.cancel();hideTask=nil
        stopHover()
        guard enabled else {return}
        let freshlyDeploying = !(isVisible && alphaValue>0.2)
        let startPt=freshlyDeploying ? (homeAnchor ?? origin) : self.tip
        let cp=curveControl(from:startPt,to:tip)
        let dist=hypot(tip.x-startPt.x,tip.y-startPt.y)
        let baseDur=speed.glideDuration
        let duration=NSWorkspace.shared.accessibilityDisplayShouldReduceMotion || (!freshlyDeploying && dist<3) ? 0.0 : min(baseDur*1.35,max(baseDur*0.65,baseDur*Double(dist)/520.0))
        let bankSign:Double = tip.x>=startPt.x ? 1.0 : -1.0
        visual.label=String(label.prefix(8))
        visual.pressed=pressed
        visual.thinking=false
        let start=now()
        while true {
            try Task.checkCancellation()
            guard enabled else {hideImmediately();return}
            let raw=duration<=0 ? 1.0 : min(1.0,(now()-start)/duration)
            let eased=1.0-pow(1.0-raw,3.0)
            let pt=quadBezier(startPt,cp,tip,t:CGFloat(eased))
            moveTip(to:pt)
            visual.scale=freshlyDeploying ? CGFloat(0.45+0.55*eased) : 1.0
            visual.tilt=sin(raw * .pi)*9.5*bankSign
            alphaValue=freshlyDeploying ? CGFloat(min(1.0,raw*3.5)) : 1.0
            if !isVisible {orderFrontRegardless()}
            if dist>28 && raw<0.96 {ScreenAnnotator.shared.appendCursorTrail(pt)}
            if raw>=1.0 {
                visual.scale=1.0
                visual.tilt=0
                alphaValue=1.0
                break
            }
            try await Task.sleep(nanoseconds:10_000_000)
        }
    }
    func animateTap(label:String,count:Int=1) async throws {
        guard enabled else {return}
        hideTask?.cancel();hideTask=nil
        stopHover()
        let short=String(label.prefix(8))
        let taps=max(1,min(2,count))
        for i in 0..<taps {
            try Task.checkCancellation()
            visual.label=short;visual.pressed=true
            try await Task.sleep(nanoseconds:80_000_000)
            visual.pressed=false
            if i+1 < taps {
                try await Task.sleep(nanoseconds:55_000_000)
            }
        }
    }
    func setBadge(label:String,pressed:Bool) {
        guard enabled else {return}
        hideTask?.cancel();hideTask=nil
        stopHover()
        visual.label=String(label.prefix(8))
        visual.pressed=pressed
        visual.scale=1.0
        visual.tilt=0
        alphaValue=1
        if !isVisible {orderFrontRegardless()}
    }
    func moveDuringDrag(to cocoaTip:CGPoint){
        guard enabled else {return}
        moveTip(to:cocoaTip)
        ScreenAnnotator.shared.appendCursorTrail(cocoaTip)
    }
    func clickWindow(_ window:NSWindow,at point:CGPoint) throws {
        guard window.isVisible,window.isOnActiveSpace,!window.isMiniaturized else {throw Problem("浏览窗口不可见")}
        let local=window.convertPoint(fromScreen:point)
        func event(_ type:NSEvent.EventType)throws->NSEvent {
            guard let event=NSEvent.mouseEvent(with:type,location:local,modifierFlags:[],timestamp:now(),windowNumber:window.windowNumber,context:nil,eventNumber:0,clickCount:1,pressure:type == .leftMouseDown ? 1:0) else {throw Problem("无法创建鼠标事件")}
            return event
        }
        let down=try event(.leftMouseDown),up=try event(.leftMouseUp)
        guard let view=window.contentView?.hitTest(local) else {throw Problem("未定位到网页内容")}
        view.mouseDown(with:down)
        view.mouseUp(with:up)
    }

    private func checkedWindow(_ app:NSRunningApplication,node:AXUIElement,at tip:CGPoint)throws->CGWindowID {
        guard let screen=NSScreen.screens.first else {throw Problem("无法确认显示器")}
        let p=CGPoint(x:tip.x,y:screen.frame.maxY-tip.y)
        var hit:AXUIElement?
        guard AXUIElementCopyElementAtPosition(AXUIElementCreateApplication(app.processIdentifier),Float(p.x),Float(p.y),&hit) == .success,
              let hit, CFEqual(node,hit) || attr(hit,kAXParentAttribute).map({CFEqual(node,$0)})==true,
              let rows=CGWindowListCopyWindowInfo([.optionOnScreenOnly,.excludeDesktopElements],kCGNullWindowID) as? [[String:Any]] else {throw Problem("光标下的控件已变化，停止点击")}
        for row in rows {
            guard row[kCGWindowOwnerPID as String] as? pid_t==app.processIdentifier,
                  row[kCGWindowLayer as String] as? Int==0,
                  let bounds=row[kCGWindowBounds as String] as? [String:Any],
                  let rect=CGRect(dictionaryRepresentation:bounds as CFDictionary),rect.contains(p),
                  let id=row[kCGWindowNumber as String] as? CGWindowID else {continue}
            return id
        }
        throw Problem("目标窗口已不可见")
    }
    private func performClicks(_ app:NSRunningApplication,from strip:NSRect,count:Int,
                               resolve:(Int)throws->(AXUIElement,String,CGPoint)) async throws {
        motion?.cancel()
        defer {rest()}
        for i in 0..<count {
            try Task.checkCancellation()
            let (node,label,tip)=try resolve(i)
            onStep?(label,i+1,count,tip)
            guard !app.isTerminated,try center(node)==tip else {throw Problem("按钮已移动或无法点击 "+label)}
            let window=try checkedWindow(app,node:node,at:tip)
            try Task.checkCancellation()
            try await DesktopEngine.shared.performClick(at:DesktopEngine.cgPoint(fromCocoa:tip),app:app,windowID:window,label:label,stripFrame:strip)
            try await Task.sleep(nanoseconds:115_000_000)
        }
        try await Task.sleep(nanoseconds:280_000_000)
    }
}

extension ActionPointer {
    struct Hit {
        let node:AXUIElement
        let label:String
        let center:CGPoint
    }
    private func name(_ node:AXUIElement)->String? {
        for key in [kAXTitleAttribute,kAXDescriptionAttribute,kAXIdentifierAttribute] {
            if let value=attr(node,key) as? String,!value.isEmpty {return value}
        }
        return nil
    }
    // Bind the selected application's main AX window to its matching image.
    // No other window, AX label, or desktop content is included in the prompt.
    struct Scene {
        let windowID:CGWindowID
        let png:Data
        let points:[[Int]]
        let hits:[Hit]
    }
    func look(_ app:NSRunningApplication,task:String,he:Helium,from strip:NSRect,
              review:([String])->Bool) async throws ->String {
        let scene=try await capture(app)
        guard case .click(let ids,_,_,_,_,_)=try await he.decide(task,image:scene.png,points:scene.points,desktop:false),
              !ids.isEmpty else {throw Problem("没有可执行的点击")}
        return try await apply(ids,scene:scene,app:app,strip:strip,review:review)
    }
    func capture(_ app:NSRunningApplication) async throws ->Scene {
        guard AXIsProcessTrusted() else {throw Problem("请允许 Groudig 使用辅助功能")}
        guard CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess() else {throw Problem("请允许 Groudig 录制屏幕")}
        let pid=app.processIdentifier
        let root=AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(root,0.3)
        guard let ref=attr(root,kAXMainWindowAttribute) ?? (attr(root,kAXWindowsAttribute) as? [AXUIElement])?.first,
              CFGetTypeID(ref)==AXUIElementGetTypeID(),let primary=NSScreen.screens.first else {throw Problem("找不到主窗口")}
        let window=ref as! AXUIElement
        guard let pos=attr(window,kAXPositionAttribute),let size=attr(window,kAXSizeAttribute),
              CFGetTypeID(pos)==AXValueGetTypeID(),CFGetTypeID(size)==AXValueGetTypeID() else {throw Problem("无法确认窗口位置")}
        var origin=CGPoint.zero,extent=CGSize.zero
        guard AXValueGetValue(pos as! AXValue,.cgPoint,&origin),AXValueGetValue(size as! AXValue,.cgSize,&extent) else {throw Problem("无法读取窗口边界")}
        let content=try await SCShareableContent.excludingDesktopWindows(true,onScreenWindowsOnly:true)
        let windows=content.windows.filter { w in
            w.owningApplication?.processID==pid && w.windowLayer==0 &&
            abs(w.frame.minX-origin.x)<2 && abs(w.frame.minY-origin.y)<2 &&
            abs(w.frame.width-extent.width)<2 && abs(w.frame.height-extent.height)<2
        }
        guard windows.count==1,let w=windows.first else {throw Problem("请让目标主窗口可见，保持位置不变")}
        var stack=[window],hits=[Hit](),points=[[Int]](),seen=0
        while let node=stack.popLast(),seen<1500,hits.count<180 {
            seen+=1
            if seen%30==0 {try Task.checkCancellation();await Task.yield()}
            if let children=attr(node,kAXChildrenAttribute) as? [AXUIElement] {stack+=children}
            guard let role=attr(node,kAXRoleAttribute) as? String,
                  ["AXButton","AXRadioButton","AXCheckBox","AXLink","AXPopUpButton","AXMenuButton","AXDisclosureTriangle"].contains(role),
                  let label=name(node),let center=try? center(node) else {continue}
            let pt=CGPoint(x:center.x,y:primary.frame.maxY-center.y)
            guard w.frame.contains(pt) else {continue}
            points.append([hits.count,Int(1000*(pt.x-w.frame.minX)/w.frame.width),Int(1000*(pt.y-w.frame.minY)/w.frame.height)])
            hits.append(Hit(node:node,label:label,center:center))
        }

        let config=SCStreamConfiguration()
        let scale=min(2,1440/max(extent.width,extent.height))
        config.width=Int(extent.width*scale);config.height=Int(extent.height*scale)
        config.showsCursor=false;config.ignoreShadowsSingleWindow=true
        let shot=try await SCScreenshotManager.captureImage(contentFilter:SCContentFilter(desktopIndependentWindow:w),configuration:config)
        try Task.checkCancellation()
        guard let png=NSBitmapImageRep(cgImage:shot).representation(using:.png,properties:[:]) else {throw Problem("截图失败")}
        return Scene(windowID:w.windowID,png:png,points:points,hits:hits)
    }
    func apply(_ ids:[Int],scene:Scene,app:NSRunningApplication,strip:NSRect,review:([String])->Bool) async throws ->String {
        try Task.checkCancellation()
        let selection=ids.map{scene.hits[$0]}
        let labels=selection.map(\.label)
        guard review(labels) else {throw Problem("已取消点击")}
        try await performClicks(app,from:strip,count:selection.count){i in
            let hit=selection[i]
            guard self.name(hit.node)==hit.label,try self.center(hit.node)==hit.center else {throw Problem("窗口已变化，停止操作")}
            return (hit.node,hit.label,hit.center)
        }
        return "已发送点击 "+labels.joined(separator:" → ")
    }
}
