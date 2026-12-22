import AppKit
import ApplicationServices

/// A forecast cannot dispatch events. The observed action, model prediction and
/// refreshed AX tree must all agree before the normal executor can consume it.
@MainActor
final class NextStepPlan {
    enum Step: Equatable {
        case click(Int), hover(Int), scroll(String), type(Int,String)

        var id:Int? {
            switch self {
            case .click(let id),.hover(let id),.type(let id,_):return id
            case .scroll:return nil
            }
        }
        var name:String {
            switch self {
            case .click:return "click"
            case .hover:return "hover"
            case .scroll(let dir):return "scroll-"+dir
            case .type:return "type"
            }
        }
        var clickID:Int? {if case .click(let id)=self {return id};return nil}
    }

    struct Order: Equatable {
        let start:Step
        let next:[Step]
        var first:Int? {start.id}
        var clicks:[Int]? {
            let ids=next.compactMap(\.clickID)
            return ids.count==next.count ? ids:nil
        }
        func accepts(_ decision:Helium.Decision) -> Bool {
            switch decision {
            case .click(let ids,let xy,false,1,let mods,_):
                return !ids.isEmpty && ids==clicks && xy.isEmpty && mods.isEmpty
            case .type(let content,let id?,nil,nil,false,false,_):
                return next == [.type(id,content)]
            case .hover(let id?,nil,nil,_):
                return next == [.hover(id)]
            case .scroll(let dir,let amount,nil,nil):
                return next == [.scroll(dir)] && (1...4).contains(amount)
            default:return false
            }
        }
    }

    private static func clauses(_ words:String) -> [String]? {
        guard !Session.hasCorrection(words), !words.contains("[unk]"),!words.contains("\n"),!words.contains("\r"),
              SafetyGuard.riskReason(action:"click",detail:words)==nil,
              words.range(of:#"如果|假如|除非|或者|是否|才|吗|？|\?|发送|提交|发布|授权|确认|允许|回车|密码|验证码|覆盖|清空|保存|同意|替换|清除|分享|上传|退出|关闭|安装|重置|登录|\b(send|submit|confirm|allow|password|publish|enter|upload|share|replace|post|install|reset|save|quit|close)\b"#,options:[.regularExpression,.caseInsensitive])==nil else {return nil}
        let original=words.trimmingCharacters(in:.whitespacesAndNewlines)
            .trimmingCharacters(in:CharacterSet(charactersIn:"。！!.,，"))
        let parts=original
            .replacingOccurrences(of:#"^(请|帮我|麻烦你)?先"#,with:"$1",options:.regularExpression)
            .replacingOccurrences(of:#"[，,、。 ]*(?:然后再?|接着再?|随后再?|之后再?|最后再?|再)\s*"#,with:"\n",options:.regularExpression)
            .components(separatedBy:"\n")
        guard (2...5).contains(parts.count),!parts.contains(where:{$0.isEmpty}) else {return nil}
        return parts
    }

    typealias Control=(role:String,label:String)
    private static func target(_ name:String,controls:[Control],field:Bool=false)->Int? {
        let roles=field ? ["input","search","text"]:["btn","radio","chk","tab"]
        let eligible=controls.map { (roles.contains($0.role) ? "btn":"other",$0.label) }
        guard let id=Session.previewTarget(name,controls:eligible) else {return nil}
        let label=controls[id].label
        guard controls.filter({$0.label.caseInsensitiveCompare(label) == .orderedSame}).count==1 else {return nil}
        return id
    }
    private static func literal(_ raw:String)->String? {
        let text=raw.trimmingCharacters(in:.whitespaces)
        guard (1...120).contains(text.count),text.range(of:#"^[\p{L}\p{N} ]+$"#,options:.regularExpression) != nil else {return nil}
        return text
    }
    private static func step(_ clause:String,controls:[Control])->Step? {
        let part=clause.replacingOccurrences(of:#"^(?:请|麻烦你?|帮我|你|现在|给我)+"#,with:"",options:.regularExpression)
        if part.range(of:#"^(?:(?:向|往|朝)?[上下左右](?:滚动?|滑动?|翻)|滚动到?[上下左右])(?:一?下|一点|一些|一页)?$"#,options:.regularExpression) != nil {
            let directions:[Character:String]=["上":"up","下":"down","左":"left","右":"right"]
            if let dir=part.compactMap({directions[$0]}).first {
                return .scroll(dir)
            }
        }
        let hover=part.replacingOccurrences(of:#"^(?:悬停(?:在|到)?|把(?:鼠标|光标)(?:移到|移动到|放在))"#,with:"",options:.regularExpression)
        if hover != part {
            let name=hover.replacingOccurrences(of:#"(?:上面|上)$"#,with:"",options:.regularExpression)
            return target("点击"+name,controls:controls).map(Step.hover)
        }
        if part.hasPrefix("在"),let verb=part.range(of:#"输入|填入|键入"#,options:.regularExpression) {
            let name=String(part[..<verb.lowerBound].dropFirst()).replacingOccurrences(of:#"(里|中)$"#,with:"",options:.regularExpression)
            guard let id=target("点击"+name,controls:controls,field:true),
                  let text=literal(String(part[verb.upperBound...])) else {return nil}
            return .type(id,text)
        }
        let click=part.replacingOccurrences(of:#"^(?:点按|点开|轻点|切换到|选择|勾选|点(?!击|一下))"#,with:"点击",options:.regularExpression)
        return target(click,controls:controls).map(Step.click)
    }

    static func order(_ words:String,controls:[Control])->Order? {
        guard let parts=clauses(words) else {return nil}
        if parts.count==2,let verb=parts[1].range(of:#"^(?:输入|填入|键入)"#,options:.regularExpression) {
            guard let first=target(parts[0],controls:controls,field:true),
                  let text=literal(String(parts[1][verb.upperBound...])) else {return nil}
            return Order(start:.click(first),next:[.type(first,text)])
        }
        var steps=parts.compactMap{step($0,controls:controls)}
        // ASR may merge the polite prefix into a short unclear sound. Accept only
        // an unambiguous directional suffix for the *first* proposed action.
        // No action happens unless the main model independently selects that scroll.
        if steps.count==parts.count-1,step(parts[0],controls:controls)==nil,
           parts[0].range(of:#"^[\p{Han}]{1,2}[上下左右]滚动$"#,options:.regularExpression) != nil,
           parts[0].range(of:#"说|问|[上下左右].*[上下左右]"#,options:.regularExpression)==nil,
           let scroll=step(String(parts[0].suffix(3)),controls:controls) {
            steps.insert(scroll,at:0)
        }
        guard steps.count==parts.count else {return nil}
        let next=Array(steps.dropFirst())
        if case .click=steps[0],next.count==1 {
            switch next[0] {
            case .scroll,.hover:return Order(start:steps[0],next:next)
            default:break
            }
        }
        let ids=next.compactMap(\.clickID)
        guard ids.count==next.count,Set(ids).count==ids.count else {return nil}
        if case .click(let first)=steps[0],ids.contains(first) {return nil}
        return Order(start:steps[0],next:next)
    }

    // The early model only sees the start of the sentence. A longer request can
    // keep that click only if we understand *all* its clauses, in the same order.
    // In particular, request()'s relaxed first-label rule is for forecasting
    // later steps only. It cannot authorize the first click.
    static func firstClick(_ words:String,alternative:String?=nil,controls:[Control])->Int? {
        func parse(_ text:String)->Order? {
            guard Session.windowRequest(text),!Session.hasCorrection(text) else {return nil}
            if let chain=order(text,controls:controls) {return chain}
            let single=text.replacingOccurrences(of:#"^(请|帮我|麻烦你)?先"#,with:"$1",options:.regularExpression)
            guard let id=target(single,controls:controls) ?? target(single,controls:controls,field:true) else {return nil}
            return Order(start:.click(id),next:[])
        }
        guard let parsed=parse(words),case .click(let id)=parsed.start else {return nil}
        if let alternative,parse(alternative) != parsed {return nil}
        return id
    }

    static func request(_ words:String,alternative:String?,controls:[Control])
        -> (order:Order,words:String,alternative:String?)? {
        let main=order(words,controls:controls)
        guard let alternative else {return main.map{($0,words,nil)}}
        let other=order(alternative,controls:controls)
        if let main,let other {return main==other ? (main,words,alternative):nil}
        // Only the first click can be resolved by the primary model. Each subsequent
        // action, including the exact text or scroll direction, needs both transcripts.
        guard let candidate=main ?? other,case .click(let id)=candidate.start else {return nil}
        let unmatched=main==nil ? words:alternative
        let matched=main==nil ? alternative:words
        guard let parts=clauses(unmatched),let known=clauses(matched),
              parts.count==known.count,parts[0].count>=3,
              parts[0].range(of:#"转述|说|提到|问|滚动|悬停|移到|输入|拖动|右键|双击|快捷键"#,options:.regularExpression)==nil,
              order(([known[0]]+parts.dropFirst()).joined(separator:"然后"),controls:controls)==candidate else {return nil}
        let mentioned=controls.indices.filter { !controls[$0].label.isEmpty && parts[0].localizedCaseInsensitiveContains(controls[$0].label) }
        if mentioned.isEmpty {
            guard parts[0].range(of:#"^(?:请|帮我|麻烦你?|你)*(?:点击|单击|点一下|选中)"#,options:.regularExpression) != nil else {return nil}
        } else if mentioned != [id] {return nil}
        return (candidate,main==nil ? alternative:words,unmatched)
    }

    let frame:DesktopSnapshot
    let order:Order
    let started=now()
    var task:Task<Void,Never>?
    private(set) var ready=false
    private(set) var valid=false
    private var scrollAmount:Int?
    private var index=0
    private(set) var advanced=false
    private var stopped=false

    init(frame:DesktopSnapshot,order:Order) {self.frame=frame;self.order=order}
    func finish(_ decision:Helium.Decision?) {
        guard !stopped else {return}
        valid=decision.map(order.accepts) ?? false
        if valid,case .scroll(_,let amount,_,_)=decision {scrollAmount=amount}
        ready=true
    }
    func cancel() {
        stopped=true
        advanced=false
        if !ready {task?.cancel()}
        task=nil
    }
    deinit {task?.cancel()}

    func didPerform(_ step:Step?,changed:Bool,stable:Bool) {
        guard !stopped,!advanced,stable,let step,
              step == (index==0 ? order.start:order.next[index-1]) else {cancel();return}
        // Hover can succeed without drawing anything. An empty focused field can
        // likewise have only a thin caret. Both are checked again on consumption.
        if !changed {
            switch (step,order.next[index]) {
            case (.hover,_),(.click,.type):break
            default:cancel();return
            }
        }
        advanced=true
    }

    static func sameWindow(_ old:DesktopSnapshot,_ fresh:DesktopSnapshot) -> Bool {
        !old.isFullScreen && !fresh.isFullScreen && old.windowID != nil && old.windowID==fresh.windowID &&
        old.app?.processIdentifier==fresh.app?.processIdentifier && old.windowTitle==fresh.windowTitle &&
        old.cgRect==fresh.cgRect && old.controlSummary==fresh.controlSummary && old.points==fresh.points
    }

    func consume(_ fresh:DesktopSnapshot) async throws -> Helium.Decision? {
        guard !stopped,advanced,Self.sameWindow(frame,fresh) else {cancel();return nil}
        advanced=false
        // With a fast first click the next model may have had less than a
        // second. Keep its original total budget, bounded by time since arrival.
        let until=min(now()+3.2,started+5.8)
        while !ready && !stopped && now()<until {try await Task.sleep(nanoseconds:15_000_000)}
        try Task.checkCancellation()
        guard !stopped,ready,valid,now()-started<12,let app=fresh.app,app.isActive,
              NSWorkspace.shared.frontmostApplication?.processIdentifier==app.processIdentifier else {cancel();return nil}
        let step=order.next[index]
        if case .scroll(let direction)=step,let amount=scrollAmount {
            cancel()
            return .scroll(direction:direction,amount:amount,x:nil,y:nil)
        }
        guard let id=step.id,frame.hits.indices.contains(id),fresh.hits.indices.contains(id),
              CFEqual(frame.hits[id].node,fresh.hits[id].node),frame.hits[id].cgCenter==fresh.hits[id].cgCenter
        else {cancel();return nil}
        let hit=fresh.hits[id]
        if case .type(_,let text)=step {
            cancel()
            let root=AXUIElementCreateApplication(app.processIdentifier)
            var focused:CFTypeRef?,value:CFTypeRef?
            guard AXUIElementCopyAttributeValue(root,kAXFocusedUIElementAttribute as CFString,&focused) == .success,
                  let focused,CFEqual(focused,hit.node),
                  AXUIElementCopyAttributeValue(hit.node,kAXValueAttribute as CFString,&value) == .success,
                  value as? String == "" else {return nil}
            return .type(text:text,id:id,x:nil,y:nil,clear:false,submit:false,label:nil)
        }
        guard fresh.points.indices.contains(id),fresh.points[id].count>=3,
              Session.stableTarget(before:frame.cgImage,after:fresh.cgImage,
                 point:CGPoint(x:fresh.points[id][1],y:fresh.points[id][2]),allowOutsideChange:true)
        else {cancel();return nil}
        index+=1
        if index==order.next.count {cancel()}
        if case .hover=step {return .hover(id:id,x:nil,y:nil,label:hit.label)}
        return .click(ids:[id],coords:[],right:false,clickCount:1,modifiers:[],label:hit.label)
    }
}
