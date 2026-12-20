import AppKit
import SwiftUI
import ScreenCaptureKit

// Sum local contrast so fine text, icons and borders carry more cost than flat areas.
// The small grayscale buffer is used locally for this one placement only.
struct CaptionDetail {
    private let sums:[Int]
    private let bounds:CGRect
    private let w:Int,h:Int
    init?(_ image:CGImage,screen:CGRect){
        let width=image.width,height=image.height
        guard width>1,height>1,let context=CGContext(data:nil,width:width,height:height,
            bitsPerComponent:8,bytesPerRow:width,space:CGColorSpaceCreateDeviceGray(),
            bitmapInfo:CGImageAlphaInfo.none.rawValue),let data=context.data else {return nil}
        context.draw(image,in:CGRect(x:0,y:0,width:width,height:height))
        let pixels=data.assumingMemoryBound(to:UInt8.self)
        var table=[Int](repeating:0,count:(width+1)*(height+1))
        for y in 0..<height {
            var row=0
            for x in 0..<width {
                let i=y*width+x
                let v=Int(pixels[i])
                let dx=x==0 ? 0:abs(v-Int(pixels[i-1]))
                let dy=y==0 ? 0:abs(v-Int(pixels[i-width]))
                row+=min(55,max(0,dx+dy-3))
                table[(y+1)*(width+1)+x+1]=row+table[y*(width+1)+x+1]
            }
        }
        bounds=screen;w=width;h=height;sums=table
    }
    func density(_ r:CGRect)->CGFloat {
        func x(_ px:CGFloat)->Int {min(w,max(0,Int((px-bounds.minX)*CGFloat(w)/bounds.width)))}
        func y(_ py:CGFloat)->Int {min(h,max(0,Int((bounds.maxY-py)*CGFloat(h)/bounds.height)))}
        let a=x(r.minX),b=x(r.maxX),c=y(r.maxY),d=y(r.minY)
        let total=sums[d*(w+1)+b]-sums[d*(w+1)+a]-sums[c*(w+1)+b]+sums[c*(w+1)+a]
        return CGFloat(total)/CGFloat(max(1,(b-a)*(d-c)))
    }
}

@MainActor final class LiveLyrics:NSPanel {
    private var monitor:Task<Void,Never>?
    var onDismiss:((Int)->Void)?
    private var dismissed:Int?
    private var closing=false
    private let hover=CaptionHover()
    private var revision=0
    private var generation=0
    private var reveal:Task<Void,Never>?
    private var manualCenter:NSPoint?
    private var dragOffset:NSPoint?
    private var face:NSHostingView<ReplyCaption>? {contentView as? NSHostingView<ReplyCaption>}
    private func bounded(_ center:NSPoint,in area:NSRect)->NSPoint {
        let x=min(max(center.x-frame.width/2,area.minX),area.maxX-frame.width)
        let y=min(max(center.y-frame.height/2,area.minY),area.maxY-frame.height)
        return NSPoint(x:round(x),y:round(y))
    }
    private var target:(point:CGPoint,time:Double)?
    func avoidClick(_ point:CGPoint){
        target=(point,now())
        guard isVisible,manualCenter==nil,dragOffset==nil,!hover.inside,let screen,
              frame.insetBy(dx:-55,dy:-38).contains(point) else {return}
        place(on:screen)
        choosePosition(on:screen)
    }
    private func place(on display:NSScreen,avoiding window:NSRect?=nil,detail:CaptionDetail?=nil){
        let area=display.visibleFrame.insetBy(dx:8,dy:8)
        if let manualCenter {
            setFrameOrigin(bounded(manualCenter,in:area))
            return
        }
        let mouse=NSEvent.mouseLocation
        let near=NSRect(x:mouse.x-110,y:mouse.y-65,width:220,height:130)
        let click=target.flatMap {now()-$0.time<4 ? $0.point:nil}
        let dx=max(0,area.width-frame.width-32)
        let dy=max(0,area.height-frame.height-112)
        var best=CGFloat.infinity
        var origin=frame.origin
        // Prefer the margins, then compare whitespace across the usable display.
        for row in 0...10 {
            for column in 0...16 {
                let fx=CGFloat(column)/16,fy=CGFloat(row)/10
                let center=NSPoint(x:area.minX+16+frame.width/2+dx*fx,
                                   y:area.minY+16+frame.height/2+dy*fy)
                let rect=NSRect(origin:bounded(center,in:area),size:frame.size)
                var cost=0.24*fy+0.20*abs(fx-0.5)
                cost+=min(fy,1-fy,fx,1-fx)*1.8
                if rect.intersects(near) {cost+=100}
                if let click,rect.insetBy(dx:-55,dy:-38).contains(click) {cost+=200}
                if let window,rect.intersects(window) {
                    let overlap=rect.intersection(window)
                    cost+=1.5*overlap.width*overlap.height/(rect.width*rect.height)
                }
                if let detail {cost+=detail.density(rect.insetBy(dx:-6,dy:-6))}
                if isVisible,rect.intersects(frame) {
                    let overlap=rect.intersection(frame)
                    cost-=0.7*overlap.width*overlap.height/(rect.width*rect.height)
                }
                if cost<best {best=cost;origin=rect.origin}
            }
        }
        if frame.origin != origin {setFrameOrigin(origin)}
    }
    private func overClose(_ point:NSPoint)->Bool {
        hover.inside && hypot(point.x-10,frame.height-point.y-10)<=11
    }
    override func sendEvent(_ event:NSEvent){
        let mouse=convertPoint(toScreen:event.locationInWindow)
        switch event.type {
        case .leftMouseDown:
            if overClose(event.locationInWindow) {
                closing=true
                return
            }
            if event.clickCount==2,let screen {
                manualCenter=nil;dragOffset=nil
                place(on:screen)
                choosePosition(on:screen)
            } else {
                dragOffset=NSPoint(x:mouse.x-frame.midX,y:mouse.y-frame.midY)
            }
        case .leftMouseDragged:
            guard let dragOffset,let display=NSScreen.screens.first(where:{$0.frame.contains(mouse)}) ?? screen else {return}
            if manualCenter==nil || monitor != nil {stopPlacement()}
            manualCenter=NSPoint(x:mouse.x-dragOffset.x,y:mouse.y-dragOffset.y)
            place(on:display)
        case .leftMouseUp:
            if closing {
                closing=false
                if overClose(event.locationInWindow) {dismissed=generation;onDismiss?(generation);clear()}
                return
            }
            dragOffset=nil
            if let screen,manualCenter != nil {choosePosition(on:screen)}
        default:super.sendEvent(event)
        }
    }
    override var canBecomeKey:Bool {false}
    override var canBecomeMain:Bool {false}
    init(){
        super.init(contentRect:NSRect(x:0,y:0,width:1,height:1),
                   styleMask:[.borderless,.nonactivatingPanel],backing:.buffered,defer:false)
        isOpaque=false;hasShadow=false;isReleasedWhenClosed=false
        backgroundColor = .clear
        level = .floating
        collectionBehavior=[.canJoinAllSpaces,.fullScreenAuxiliary,.ignoresCycle,.stationary]
        ignoresMouseEvents=false;hidesOnDeactivate=false;animationBehavior = .none
        contentView=nil
    }
    private func stopPlacement(){
        revision+=1
        monitor?.cancel();monitor=nil
    }
    func clear(){
        reveal?.cancel();reveal=nil;dragOffset=nil;closing=false
        stopPlacement()
        hover.inside=false
        orderOut(nil)
        contentView=nil
    }
    func show(_ text:String,turn:Int,screen:NSScreen?,seconds:Double?=nil){
        guard dismissed != turn else {return}
        let message=text.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !message.isEmpty,let screen=screen ?? NSScreen.main else {return}
        let display=manualCenter.flatMap { point in NSScreen.screens.first{$0.frame.contains(point)} } ?? screen
        if let point=manualCenter,!display.frame.contains(point){manualCenter=nil}
        let area=display.visibleFrame
        let font=NSFont.systemFont(ofSize:18,weight:.semibold)
        let natural=ceil((message as NSString).size(withAttributes:[.font:font]).width)+30
        let limit:CGFloat=message.count<=20 ? 210:(message.count<=60 ? 330:(message.count<=150 ? 460:680))
        let width=min(area.width-36,limit,max(62,natural))
        let previous=face?.rootView
        let continuing=generation==turn && previous != nil
        if continuing,previous?.message==message,seconds==nil {return}
        generation=turn
        let count=continuing ? min(previous?.shown ?? 0,message.count):1
        let caption=ReplyCaption(message:message,width:width,shown:count,hover:hover)
        let layout=NSHostingView(rootView:caption)
        let size=layout.fittingSize
        let view=face ?? layout
        view.sizingOptions=[]
        view.rootView=caption
        if contentView==nil {contentView=view}
        let old=frame
        let w=ceil(size.width),h=min(ceil(size.height),area.height-16)
        setFrame(NSRect(x:old.minX,y:old.minY,width:w,height:h),display:false)
        if continuing,manualCenter==nil {
            setFrameOrigin(bounded(NSPoint(x:old.midX,y:old.minY+h/2),in:area.insetBy(dx:8,dy:8)))
        } else {place(on:display)}
        if !continuing || old != frame {choosePosition(on:display)}
        reveal?.cancel()
        reveal=Task { @MainActor [weak self,weak view] in
            while let view,!Task.isCancelled,view.rootView.shown<view.rootView.message.count {
                try? await Task.sleep(nanoseconds:26_000_000)
                guard !Task.isCancelled else {return}
                let remaining=view.rootView.message.count-view.rootView.shown
                view.rootView.shown+=max(1,remaining/42)
            }
            if seconds==0 {return} // A question waits for a reply.
            // A new chunk cancels this task. Allow an interrupted stream to expire too.
            let delay=min(180,max(2,seconds ?? 45))
            try? await Task.sleep(nanoseconds:UInt64(delay*1e9))
            while !Task.isCancelled,self?.dragOffset != nil || self?.closing==true {
                try? await Task.sleep(nanoseconds:200_000_000)
            }
            guard !Task.isCancelled,let self,self.generation==turn else {return}
            self.clear()
        }
    }
    private func choosePosition(on screen:NSScreen){
        stopPlacement()
        guard manualCenter==nil,dragOffset==nil,CGPreflightScreenCaptureAccess(),
              let id=screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID else {
            if !isVisible {orderFrontRegardless()}
            return
        }
        let token=revision
        let pid=NSWorkspace.shared.frontmostApplication?.processIdentifier
        monitor=Task { @MainActor [weak self] in
            defer {
                if let self,self.revision==token,!self.isVisible,self.contentView != nil {self.orderFrontRegardless()}
            }
            guard let source=try? await SCShareableContent.excludingDesktopWindows(false,onScreenWindowsOnly:true),
                  !Task.isCancelled else {return}
            var bounds:NSRect?
            if let pid,let front=source.windows.first(where:{$0.isOnScreen && $0.windowLayer==0 && $0.owningApplication?.processID==pid}),
               let primary=NSScreen.screens.first {
                bounds=NSRect(x:front.frame.minX,y:primary.frame.maxY-front.frame.maxY,
                              width:front.frame.width,height:front.frame.height)
            }
            var detail:CaptionDetail?
            if let display=source.displays.first(where:{$0.displayID==id}),
               let own=source.applications.first(where:{$0.processID==ProcessInfo.processInfo.processIdentifier}) {
                let filter=SCContentFilter(display:display,excludingApplications:[own],exceptingWindows:[])
                let config=SCStreamConfiguration()
                config.width=480
                config.height=max(2,Int(480*screen.frame.height/screen.frame.width))
                config.showsCursor=false
                if let image=try? await SCScreenshotManager.captureImage(contentFilter:filter,configuration:config),!Task.isCancelled {
                    detail=CaptionDetail(image,screen:screen.frame)
                }
            }
            guard let self,self.revision==token,self.manualCenter==nil,self.dragOffset==nil,
                  !self.closing,!self.hover.inside else {return}
            self.place(on:screen,avoiding:bounds,detail:detail)
        }
    }
}

final class CaptionHover:ObservableObject {
    @Published var inside=false
}

struct ReplyCaption:View {
    @ObservedObject var hover:CaptionHover
    init(message:String,width:CGFloat,shown:Int=Int.max,hover:CaptionHover=CaptionHover()){
        self.message=message
        self.width=width
        self.shown=shown
        self.hover=hover
    }
    let message:String
    let width:CGFloat
    var shown:Int=Int.max
    var body:some View {
        ZStack(alignment:.topLeading) {
            (Text(verbatim:String(message.prefix(shown))) + Text(verbatim:String(message.dropFirst(shown))).foregroundColor(.clear))
                .font(.system(size:18,weight:.semibold))
                .foregroundStyle(.white)
                .multilineTextAlignment(.leading)
                .lineSpacing(9)
                .lineLimit(nil)
                .fixedSize(horizontal:false,vertical:true)
                .padding(.horizontal,14).padding(.vertical,9)
                .frame(width:width,alignment:.leading)
                .background(Color.black,in:RoundedRectangle(cornerRadius:21,style:.continuous))
                .padding(.leading,8).padding(.top,26)
                .help("拖动调整位置，双击恢复自动选位")
            Image(systemName:"xmark")
                .font(.system(size:10,weight:.medium))
                .foregroundStyle(Color(white:0.68))
                .frame(width:20,height:20)
                .background(Color(white:0.18),in:Circle())
                .overlay(Circle().strokeBorder(.black.opacity(0.35),lineWidth:0.5))
                .opacity(hover.inside ? 1:0)
                .allowsHitTesting(hover.inside)
                .animation(.easeOut(duration:0.14),value:hover.inside)
                .help("关闭这条字幕")
        }
        .contentShape(Rectangle())
        .onHover {hover.inside=$0}
    }
}
