import AppKit

/// One optional, read-only ACP connection. Only a small pixel fingerprint and
/// a short description survive a completed observation. No event dispatcher.
@MainActor
final class ScreenWatch {
    struct Scene {
        let pid:pid_t
        let id:CGWindowID
        let bounds:CGRect
        let title:String
        let pixels:FrameFingerprint

        func matches(_ other:Scene)->Bool {
            pid==other.pid && id==other.id && bounds==other.bounds && title==other.title &&
                !FrameMonitor.isMeaningfulChange(from:pixels,to:other.pixels)
        }
    }
    struct Gate {
        private var candidate:Scene?
        private var sent:Scene?
        private var lastSend = -Double.infinity

        // A second sample must agree. Compare against the last *sent* scene
        // too, so gradual changes eventually accumulate and static views stop.
        mutating func sample(_ scene:Scene,at time:Double)->Bool {
            defer {candidate=scene}
            return candidate?.matches(scene)==true && sent?.matches(scene) != true && time-lastSend>=5
        }
        mutating func sending(_ scene:Scene,at time:Double) {sent=scene;lastSend=time}
        mutating func invalidate(){candidate=nil;sent=nil}
    }
    private weak var owner:Session?
    private var timer:Task<Void,Never>?
    private var pending:Task<Void,Never>?
    private var client:Helium?
    private var connected=false
    private var clientPID:pid_t?
    private var sentCount=0
    private var gate=Gate()
    private var current:Scene?
    private var description:String?
    private var revision=0
    private var retryAfter=0.0

    init(_ owner:Session){self.owner=owner}
    func start(){
        timer=Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard self != nil else {return}
                await self?.sample()
                try? await Task.sleep(nanoseconds:1_000_000_000)
            }
        }
    }
    func stop(){
        timer?.cancel();timer=nil
        clear()
    }
    private func clear(){
        revision+=1
        pending?.cancel();pending=nil
        client?.close();client=nil;connected=false;clientPID=nil;sentCount=0
        current=nil;description=nil;gate.invalidate()
    }
    private func status(_ value:String){
        guard let owner,owner.screenWatch===self,owner.watchLabel != value else {return}
        owner.watchLabel=value
    }
    private func eligible(_ owner:Session)->Bool {
        owner.screenWatch===self && owner.canWatch && !owner.appBusy && !owner.speaking &&
            !owner.thinking && !owner.steeringPaused && owner.visionApp==nil && !TeachCoach.shared.active
    }
    private func scene(_ frame:DesktopSnapshot)->Scene? {
        guard let app=frame.app,let id=frame.windowID,DesktopEngine.shared.canObserve(app,frame:frame),
              let pixels=FrameMonitor.fingerprint(of:frame.cgImage) else {return nil}
        return Scene(pid:app.processIdentifier,id:id,bounds:frame.cgRect,title:frame.windowTitle,pixels:pixels)
    }
    func note(for frame:DesktopSnapshot)->String? {
        guard let owner,owner.screenWatch===self,owner.canWatch,let description,
              let verified=scene(frame),current?.matches(verified)==true else {return nil}
        return description
    }
    func verifiedNote() async ->String? {
        guard description != nil,let owner,owner.screenWatch===self,owner.canWatch,
              let app=NSWorkspace.shared.frontmostApplication,app.processIdentifier==current?.pid,
              DesktopEngine.shared.canObserve(app),let capture=owner.previewWindow,
              let frame=try? await capture(app) else {return nil}
        return note(for:frame)
    }
    private func connect(_ pid:pid_t){
        let he=Helium(observing:true)
        client=he;clientPID=pid
        he.connect { [weak self,weak he] result in
            guard let self,let he,self.client===he else {return}
            if case .success=result {self.connected=true}
            else {self.clear();self.retryAfter=now()+15;self.status("看屏重试")}
        }
    }
    private func sample() async {
        guard let owner,owner.screenWatch===self else {return}
        guard owner.canWatch else {owner.syncWatch();return}
        guard eligible(owner) else {return}
        guard now()>=retryAfter else {return}
        guard let capture=owner.previewWindow,let app=NSWorkspace.shared.frontmostApplication,
              DesktopEngine.shared.canObserve(app),let frame=try? await capture(app),
              let next=scene(frame) else {
            clear();status("看屏暂停");return
        }
        guard !Task.isCancelled,eligible(owner) else {return}
        // A persistent ACP conversation also has history. Retire it when a
        // different window or document opens, even inside the same process.
        if let current,current.pid != next.pid || current.id != next.id || current.title != next.title ||
            (sentCount>=8 && pending==nil && !current.matches(next)) {
            clear()
        }
        if clientPID==nil {connect(next.pid)}
        if current?.matches(next) != true {
            revision+=1;current=next;description=nil
            pending?.cancel();pending=nil
            gate.invalidate()
            status("看屏中")
        }
        guard gate.sample(next,at:now()),pending==nil,connected,let he=client else {return}
        gate.sending(next,at:now())
        let token=revision
        sentCount+=1
        status("He 看屏中")
        pending=Task { @MainActor [weak self] in
            guard let self,let owner=self.owner,self.revision==token,self.eligible(owner),
                  DesktopEngine.shared.canObserve(app,frame:frame) else {
                if let self,self.revision==token {self.pending=nil;self.gate.invalidate()}
                return
            }
            let result=try? await he.timedDecision("观察当前窗口",image:frame.imageData,
                mimeType:frame.mimeType,points:[])
            guard !Task.isCancelled,self.revision==token,self.client===he,owner.screenWatch===self else {return}
            self.pending=nil
            guard DesktopEngine.shared.canObserve(app,frame:frame) else {self.clear();self.status("看屏暂停");return}
            guard let result else {
                self.clear();self.retryAfter=now()+15;self.status("看屏重试");return
            }
            if case .answer(let text)=result.decision {self.description=String(text.prefix(160))}
            self.status(self.description==nil ? "看屏暂停":"He 已看屏")
        }
    }
}
