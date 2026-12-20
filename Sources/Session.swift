import AppKit
import AVFoundation
import SwiftUI

func ms(_ d:Double)->String {String(Int((1000*d).rounded()))}
enum Route:String,CaseIterable {case he="He 流式判断",offline="仅本地"}
struct Entry:Identifiable {
    let id=UUID()
    let label:String, time:String, icon:String
}
@MainActor
final class Session:ObservableObject {
    @Published var route=Route.he
    @Published var autoExecute=UserDefaults.standard.object(forKey:"GroudigAutoExecute") as? Bool ?? true {
        didSet {UserDefaults.standard.set(autoExecute,forKey:"GroudigAutoExecute")}
    }
    @Published var speakReplies=VoiceSpeaker.shared.enabled {
        didSet {VoiceSpeaker.shared.enabled=speakReplies}
    }
    @Published var pointerSpeed=ActionPointer.desktop.speed {
        didSet {ActionPointer.desktop.speed=pointerSpeed}
    }
    @Published var listeningRange=ListeningRange(rawValue:UserDefaults.standard.string(forKey:"GroudigListeningRange") ?? "") ?? .normal {
        didSet {UserDefaults.standard.set(listeningRange.rawValue,forKey:"GroudigListeningRange")}
    }
    @Published var privacyShieldEnabled=PrivacyShield.shared.enabled {
        didSet {PrivacyShield.shared.enabled=privacyShieldEnabled}
    }
    @Published var whisperTier=WhisperModelCatalog.shared.selectedTier {
        didSet {
            WhisperModelCatalog.shared.selectedTier=whisperTier
            refreshWhisperModelStatus()
        }
    }
    @Published var whisperDownloadProgress:Double?=nil
    @Published var whisperDownloadingTier:WhisperTier?=nil
    @Published var whisperModelStatus:String=WhisperModelCatalog.shared.activeModelDescription()
    private var whisperDownloadTask:Task<Void,Never>?

    func refreshWhisperModelStatus(){
        whisperModelStatus=WhisperModelCatalog.shared.activeModelDescription()
    }
    func downloadWhisperModel(_ tier:WhisperTier){
        guard tier.isDownloadable else {
            refreshWhisperModelStatus()
            return
        }
        if WhisperModelCatalog.shared.isInstalled(tier) {
            whisperTier=tier
            refreshWhisperModelStatus()
            status="语音模型 \(tier.shortName) 已就绪"
            return
        }
        cancelWhisperDownload()
        whisperDownloadingTier=tier
        whisperDownloadProgress=0.0
        whisperModelStatus="正在下载 \(tier.shortName)…"
        whisperDownloadTask=Task { @MainActor [weak self] in
            guard let self else {return}
            do {
                try await WhisperModelCatalog.shared.download(tier){ [weak self] fraction in
                    DispatchQueue.main.async {
                        guard let self,self.whisperDownloadingTier==tier else {return}
                        self.whisperDownloadProgress=fraction
                        let pct=Int((fraction*100).rounded())
                        self.whisperModelStatus="正在下载 \(tier.shortName)（\(pct)%）"
                    }
                }
                guard !Task.isCancelled else {return}
                self.whisperDownloadProgress=nil
                self.whisperDownloadingTier=nil
                self.whisperDownloadTask=nil
                self.whisperTier=tier
                self.refreshWhisperModelStatus()
                self.status="已安装语音模型 \(tier.shortName)"
                self.log("已安装语音模型 \(tier.shortName)","arrow.down.circle.fill")
            } catch is CancellationError {
                self.whisperDownloadProgress=nil
                self.whisperDownloadingTier=nil
                self.whisperDownloadTask=nil
                self.refreshWhisperModelStatus()
            } catch {
                self.whisperDownloadProgress=nil
                self.whisperDownloadingTier=nil
                self.whisperDownloadTask=nil
                self.refreshWhisperModelStatus()
                self.status=error.localizedDescription
                self.log(error.localizedDescription,"exclamationmark.triangle")
            }
        }
    }
    func cancelWhisperDownload(){
        whisperDownloadTask?.cancel()
        whisperDownloadTask=nil
        if let tier=whisperDownloadingTier {
            WhisperModelCatalog.shared.cancelDownload(tier)
        } else {
            WhisperModelCatalog.shared.cancelDownload()
        }
        whisperDownloadProgress=nil
        whisperDownloadingTier=nil
        refreshWhisperModelStatus()
    }
    struct PausedTask {
        let originalGoal:String
        let completed:[String]
        let app:NSRunningApplication?
        let wasOnScreen:Bool
        let userTookOver:Bool
    }
    @Published var steeringPaused=false
    var activeGoal=""
    var activeProgress=[String]()
    var activeTaskOnScreen=false
    var activeTaskApp:NSRunningApplication?
    var activeSteering:Obj?
    private var pausedTask:PausedTask?
    private let bargeInGate=BargeInGate()
    private var lastBargeInAt = -10.0
    private var ttsQuietUntil=0.0
    private var allowOfflineTextStream=false
    @Published var micOn=false
    @Published var requesting=false
    @Published var thinking=false
    @Published var appBusy=false
    @Published var heReady=false
    @Published var connecting=false
    @Published var denied=false
    @Published var heStatus="未连接"
    @Published var status="正在加载中文识别模型"
    var captionChanged:((String,Int,Double?)->Void)?
    var onSwitchMode:((Helium.InputMode)->Void)?
    var onDismissToDock:(()->Void)?
    var onUndoLast:(() async throws ->String)?
    var activeHelium:Helium? { heReady ? link : nil }
    private var captionSeconds:Double?
    private var pendingQuestion:String?
    private var dismissedReply:Int?
    private var lastAssistantReplyAt:Double?
    private var lastAssistantReplyText:String?
    func dismissReply(_ number:Int){
        guard number==replyNumber else {return}
        dismissedReply=number
        pendingQuestion=nil
    }
    private func resolveQuestion(){
        guard pendingQuestion != nil else {return}
        pendingQuestion=nil
        captionChanged?("",replyNumber,nil)
    }
    func ignoreProposal(){
        proposal=[]
        resolveQuestion()
        status="继续聆听"
    }
    @Published var transcript=""
    private var replyNumber=0
    private var streamNumber:Int?
    func priorControl(_ frame:DesktopSnapshot, words:String, after prefix:[InterfaceMemory.Step]=[]) -> Int? {
        let memory=InterfaceMemory.shared
        guard memory.enabled,!memory.routes.isEmpty,
              let id=memory.suggestion(for:memory.page(frame),words:words,after:prefix) else {return nil}
        log("已匹配本机操作经验，交给 He 核对当前控件 #\(id)","brain")
        return id
    }
    func decideDesktop(
        _ he:Helium,
        words:String,
        image:Data?,
        mimeType:String="image/jpeg",
        points:[[Int]],
        controls:[String]=[],
        context:String?=nil,
        audioHint:String?=nil,
        alternative:String?=nil,
        progress:[String]=[],
        priorControl:Int?=nil,
        onVerified:(()->Void)?=nil
    ) async throws ->Helium.Decision {
        let id=turn
        let sent=now()
        var finished=false
        defer {finished=true}
        let replyAge:Int? = lastAssistantReplyAt.flatMap {
            let delta=Int((now()-$0).rounded())
            return delta<=90 ? max(0,delta) : nil
        }
        let recentReply:String? = replyAge != nil ? lastAssistantReplyText.map{String($0.prefix(90))} : nil
        let steeringPayload=activeSteering
        activeSteering=nil
        let memoryPayload=MemoryStore.shared.promptContext()
        let desktopCtxPayload=DesktopContextBridge.contextualSnippet(forUtterance:words)
        let result=try await he.timedDecision(
            words,
            image:image,
            mimeType:mimeType,
            points:points,
            controls:controls,
            context:context,
            memory:memoryPayload,
            priorControl:priorControl,
            desktopContext:desktopCtxPayload,
            audioHint:audioHint,
            lastReplyAge:replyAge,
            lastReply:recentReply,
            steering:steeringPayload,
            pendingQuestion:pendingQuestion,
            alternative:alternative,
            progress:progress
        ){ [weak self] partial in
            guard let self,!finished,self.turn==id,(self.micOn || self.allowOfflineTextStream) else {return}
            if self.streamNumber==nil {
                self.heFirst=now()-sent
                self.replyNumber+=1
                self.streamNumber=self.replyNumber
            }
            self.captionChanged?(partial,self.replyNumber,nil)
        }
        try Task.checkCancellation()
        guard turn==id else {throw CancellationError()}
        if result.answered,case .ignore=result.decision {resolveQuestion()}
        if result.verified,case .answer(let reply)=result.decision,result.seconds != 0,
           !reply.hasSuffix("？"),!reply.hasSuffix("?") {onVerified?()}
        captionSeconds=result.seconds
        return result.decision
    }
    private func reply(_ message:String,confirmation:Bool=false,speak:Bool=true){
        let value=message.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !value.isEmpty else {return}
        if !proposal.isEmpty && !confirmation {proposal=[]}
        if streamNumber==nil {replyNumber+=1}
        streamNumber=nil
        let waiting=confirmation || captionSeconds==0 || value.hasSuffix("？") || value.hasSuffix("?")
        let seconds=waiting ? 0:(captionSeconds ?? min(150,max(4,2+Double(value.count)/4)))
        pendingQuestion=waiting && dismissedReply != replyNumber ? value:nil
        lastAssistantReplyAt=now()
        lastAssistantReplyText=value
        captionSeconds=nil
        captionChanged?(value,replyNumber,seconds)
        if speak && speakReplies {
            VoiceSpeaker.shared.speak(value)
        }
    }
    func publishExternalCaption(_ message:String,speak:Bool=true){
        reply(message,speak:speak)
    }
    @Published var extra=""
    @Published var trace:[Entry]=[]
    @Published var voiceLevel=0.0
    @Published var bars=Array(repeating:0.0,count:66)
    @Published var firstAction:Double?
    @Published var lastVoice:Double?
    @Published var detected:Double?
    @Published var heFirst:Double?
    @Published var applied:Double?
    @Published var proposal:[Target]=[]
    @Published var model:SpeechModel?
    @Published var visionApp:NSRunningApplication?
    @Published var visionMessage=""
    @Published var feedback=""
    var taskChanged:((String)->Void)?
    @Published private(set) var taskLabel="" {
        didSet {if taskLabel != oldValue {taskChanged?(taskLabel)}}
    }
    private var clearTask:Task<Void,Never>?
    func showTask(_ label:String,brief:Bool=false){
        clearTask?.cancel()
        clearTask=nil
        taskLabel=label
        if brief {
            clearTask=Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds:1_500_000_000)
                guard !Task.isCancelled else {return}
                self?.showTask("")
            }
        }
    }
    private var clearFeedback:Task<Void,Never>?
    private func report(_ message:String){
        clearFeedback?.cancel()
        feedback=message
        if !message.isEmpty {
            clearFeedback=Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds:3_500_000_000)
                if !Task.isCancelled {self?.feedback=""}
            }
        }
    }
    var openSearch:((URL)->Bool)?
    var desktopAction:((NSRunningApplication?,String,Helium,Helium.Decision) async throws ->String)?
    // Separate ACP sessions prevent an obsolete partial from delaying a correction.
    private var speculative:Helium?
    private var speculativeReady=false
    private var speculativeBusy=false
    private var earlyPlanning=true
    // Only a front window, never a desktop fallback. No partial response has an execution path.
    @Published var earlyVision=UserDefaults.standard.object(forKey:"GroudigEarlyVision") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(earlyVision,forKey:"GroudigEarlyVision")
            if !earlyVision {resetDraft()}
        }
    }
    var previewWindow:((NSRunningApplication) async throws ->DesktopSnapshot)?
    private(set) var initialSnapshot:DesktopSnapshot?
    private final class VisualDraft {
        let app:NSRunningApplication
        let question:String?
        let started=now()
        var frame:DesktopSnapshot?
        var text=""
        var capture:Task<Void,Never>?
        var request:Task<Void,Never>?
        var result:Helium.Outcome?
        var finished=false
        init(_ app:NSRunningApplication,_ question:String?){self.app=app;self.question=question}
        func cancel(){capture?.cancel();request?.cancel()}
        deinit {cancel()}
    }
    private var visualDraft:VisualDraft?

    // Decide only whether a window is relevant. He still chooses the action and the target.
    static func windowRequest(_ text:String)->Bool {
        guard !text.contains("[unk]"),
              text.range(of:#"^(?:嗯|请|麻烦你?|帮我|给我|你|能不能|可以|现在|小助手|groudig|please\s+)*(?:点击|点一下|点开|双击|右击|右键|单击|选中|勾选|拖动|拖拽|滚动|向[上下左右]滚|滑动|悬停|看看?(?:一下)?(?:当前|这个|屏幕|窗口)|在(?:当前|这个|屏幕|窗口)|click\b|scroll\b|drag\b|hover\b)"#,options:[.regularExpression,.caseInsensitive]) != nil else {return false}
        return text.range(of:#"不要|先别|别点|停止|取消|不许|无需|不需要|不用|桌面|全屏|菜单栏|程序坞|\bdock\b|剪贴板|密码|验证码|银行卡|\b(?:cancel|stop|password)\b"#,options:[.regularExpression,.caseInsensitive])==nil
    }

    // Retain negations, arguments and punctuation inside a command. Only normalize
    // courtesy words at its boundaries and pauses between Chinese characters.
    static func requestKey(_ text:String)->String {
        comparable(text)
            .replacingOccurrences(of:#"^(?:请|麻烦你|帮我|给我)+"#,with:"",options:.regularExpression)
            .replacingOccurrences(of:#"(?<=\p{Han})[,，、 ]+(?=\p{Han})"#,with:"",options:.regularExpression)
            .replacingOccurrences(of:#"(?:谢谢|吧)$"#,with:"",options:.regularExpression)
    }

    // Intent equivalence is conservative. Only one model-selected, uniquely named, low-risk
    // button may survive a wording change. Never match by edit distance or mere prefix.
    static func sameButtonIntent(_ text:String,label:String,labels:[String])->Bool {
        guard label.count>=2,labels.filter({$0==label}).count==1,
              windowRequest(text),SafetyGuard.riskReason(action:"click",detail:text+label)==nil,
              !labels.contains(where:{$0 != label && !$0.isEmpty && text.contains($0) && !label.contains($0)}) else {return false}
        let target=NSRegularExpression.escapedPattern(for:label.replacingOccurrences(of:" ",with:""))
        let action=#"^(?:请|麻烦你?|帮我|给我|你|现在)*(?:点击|点一下|单击|选中)(?:一下)?"#
        let location=#"(?:(?:当前|这个)?(?:屏幕|窗口|界面)(?:上|中|里|上的|中的|里的)?)?(?:这个|那个)?"#
        let restatement=#"(?:[,，、]?(?:把|将)[\p{Han}]{1,6}(?:换成|改成|设为|设置为|切换到)\1)?(?:吧|谢谢)?$"#
        let pattern=action+location+"("+target+")(?:的)?(?:按钮|选项|按键)?"+restatement
        let clean=comparable(text).replacingOccurrences(of:" ",with:"")
        guard clean.range(of:#"不|别|取消|如果|但是|然后|再|而是|先|暂停|撤销|除了|并且|或者|也许|等一下"#,options:.regularExpression)==nil else {return false}
        return clean.range(of:pattern,options:[.regularExpression,.caseInsensitive]) != nil
    }

    private func prepareVision(_ sample:Sample) {
        guard let capture=previewWindow,let front=NSWorkspace.shared.frontmostApplication,
              front.processIdentifier != ProcessInfo.processInfo.processIdentifier else {return}
        if visualDraft==nil {
            let plan=VisualDraft(front,pendingQuestion)
            visualDraft=plan
            plan.capture=Task { @MainActor [weak self,weak plan] in
                guard let frame=try? await capture(front),!Task.isCancelled,let self,let plan,self.visualDraft===plan else {return}
                plan.frame=frame
                self.log("语音中已预取前台窗口","camera.viewfinder")
            }
        }
        guard let plan=visualDraft,plan.request==nil,plan.app.processIdentifier==front.processIdentifier,
              let snap=plan.frame,now()-plan.started<5,speculativeReady,!speculativeBusy,let client=speculative else {return}
        let text=sample.free
        let named=snap.hits.contains{$0.label.count>=2 && text.localizedCaseInsensitiveContains($0.label)}
        guard named || (!sample.utterance.isEmpty && text.count>=5) || text.count>=10 else {return}
        guard PrivacyShield.shared.blockReason(app:front,windowTitle:snap.windowTitle)==nil,
              SafetyGuard.riskReason(action:"click",detail:text)==nil else {return}
        let hint=sample.audioHint(for:listeningRange)
        let question=plan.question
        plan.text=text
        speculativeBusy=true
        log("流式语音与窗口同时送入 He","paperplane")
        plan.request=Task { @MainActor [weak self,weak plan] in
            defer {
                plan?.finished=true
                if self?.speculative===client {self?.speculativeBusy=false}
            }
            guard !Task.isCancelled,plan != nil,self?.visualDraft===plan,
                  NSWorkspace.shared.frontmostApplication?.processIdentifier==front.processIdentifier else {return}
            let result=try? await client.timedDecision(text,image:snap.imageData,mimeType:snap.mimeType,
                points:snap.points,controls:snap.controlSummary,context:snap.appName,priorControl:self?.priorControl(snap,words:text),audioHint:hint,
                pendingQuestion:question,preview:true)
            if !Task.isCancelled {plan?.result=result}
        }
    }

    private func firstVisualDecision(_ he:Helium,app:NSRunningApplication,words:String,alternative:String?,
                                     hint:String?,plan:VisualDraft?) async throws ->Helium.Decision? {
        guard let capture=previewWindow else {return nil}
        watchInput(in:app)
        let pid=app.processIdentifier
        if let plan,plan.app.processIdentifier != pid {throw Problem("前台应用已切换，请重新说明目标。")}
        let utterances=[words,alternative ?? words]
        let canReuse=plan.map { draft in
            guard draft.request != nil,draft.question==pendingQuestion,now()-draft.started<8,
                  let frame=draft.frame else {return false}
            let labels=frame.hits.map(\.label)
            let all=[draft.text]+utterances
            return all.allSatisfy{Self.requestKey($0)==Self.requestKey(words)} ||
                Set(labels.filter{$0.count>=2 && draft.text.localizedCaseInsensitiveContains($0)}).contains { label in
                    all.allSatisfy{Self.sameButtonIntent($0,label:label,labels:labels)}
                }
        } ?? false
        if canReuse,let plan {
            let limit=now()+2.4
            while !plan.finished && now()<limit {try await Task.sleep(nanoseconds:20_000_000)}
        }
        try Task.checkCancellation()
        guard earlyVision,NSWorkspace.shared.frontmostApplication?.processIdentifier==pid else {throw Problem("前台应用已切换或预判已关闭。")}
        let fresh=try await capture(app)
        try Task.checkCancellation()
        if let previous=plan?.frame,previous.windowID != fresh.windowID {throw Problem("前台窗口已切换，请重新说明目标。")}
        if canReuse,let plan,let old=plan.frame,let result=plan.result,
           old.cgRect==fresh.cgRect,old.windowTitle==fresh.windowTitle,old.points==fresh.points,
           old.controlSummary==fresh.controlSummary,old.imageData==fresh.imageData {
            let sameRequest=utterances.allSatisfy{Self.requestKey($0)==Self.requestKey(plan.text)}
            let reusable:Bool
            switch result.decision {
            case .click(let ids,let coords,false,1,let mods,_) where mods.isEmpty && coords.isEmpty && ids.count==1 && fresh.hits.indices.contains(ids[0]):
                let hit=fresh.hits[ids[0]]
                let labels=fresh.hits.map(\.label)
                let sameTarget=["btn","radio","chk"].contains(hit.role) &&
                    ([plan.text]+utterances).allSatisfy{Self.sameButtonIntent($0,label:hit.label,labels:labels)}
                reusable=(sameRequest || sameTarget) && SafetyGuard.riskReason(action:"click",detail:words+hit.label)==nil
            case .hover,.scroll: reusable=sameRequest
            default: reusable=false
            }
            if reusable {
                log("终稿、控件与画面核对通过，复用视觉预判","checkmark.circle")
                initialSnapshot=fresh
                captionSeconds=result.seconds
                return result.decision
            }
        }
        plan?.cancel()
        let tracker=WindowTracker()
        tracker.start(fresh)
        defer {tracker.stop()}
        log("完整指令与窗口一次送入 He","paperplane")
        let decision=try await decideDesktop(he,words:words,image:fresh.imageData,mimeType:fresh.mimeType,
            points:fresh.points,controls:fresh.controlSummary,context:fresh.appName,audioHint:hint,alternative:alternative,
            priorControl:priorControl(fresh,words:words))
        try Task.checkCancellation()
        guard earlyVision,NSWorkspace.shared.frontmostApplication?.processIdentifier==pid else {throw Problem("前台应用已切换或已关闭预判，已停止。")}
        switch decision {
        case .click,.type,.hover,.drag,.scroll,.hotkey,.menubar:
            if try await tracker.changed(fresh,near:nil) {return .screen(full:false)}
        default:break
        }
        initialSnapshot=fresh
        return decision
    }

    private static func canReuseText(_ decision:Helium.Decision,preview:String,final:String,alternative:String?)->Bool {
        if alternative==nil && comparable(preview)==comparable(final) {return true}
        switch decision {
        case .answer,.screen: return true
        default: return false
        }
    }

    private struct Draft {
        let text:String
        let question:String?
        let request:Task<Helium.Outcome?,Never>
    }
    private var draft:Draft?
    private var audioDraft:(end:Double,words:Task<String?,Never>)?
    private func resetDraft(){
        visualDraft?.cancel();visualDraft=nil
        draft?.request.cancel();draft=nil
        audioDraft?.words.cancel();audioDraft=nil
    }
    static func comparable(_ text:String)->String {
        text.trimmingCharacters(in:.whitespacesAndNewlines)
            .trimmingCharacters(in:CharacterSet(charactersIn:"。！!.,，")).lowercased()
    }
    private func prepareSpeech(_ sample:Sample){
        if let end=sample.lastSpeech,audioDraft?.end != end,!sample.utterance.isEmpty {
            let pcm=sample.utterance
            audioDraft?.words.cancel()
            audioDraft=(end,Task.detached(priority:.userInitiated){try? WebSearch.recognize(pcm)})
        }
        let text=sample.free
        if earlyPlanning,earlyVision,previewWindow != nil,!TeachCoach.shared.active,
           sample.snr>=3.6,(sample.audible[listeningRange] ?? 0)>=sample.speechTime*0.24,
           Self.windowRequest(text) {
            prepareVision(sample)
            return
        }
        guard visualDraft==nil,earlyPlanning,speculativeReady,!speculativeBusy,let client=speculative,
              !text.contains("[unk]"),!Self.quietInput(text),
              !Self.isNonDirectedFiller(text,hasPendingQuestion:pendingQuestion != nil),
              sample.snr>=3.2,
              draft?.text != text,
              text.count>=4 else {return}
        let question=pendingQuestion
        let hint=sample.audioHint(for:listeningRange)
        let replyAge:Int? = lastAssistantReplyAt.flatMap {
            let delta=Int((now()-$0).rounded())
            return delta<=90 ? max(0,delta) : nil
        }
        let recentReply:String? = replyAge != nil ? lastAssistantReplyText.map{String($0.prefix(90))} : nil
        speculativeBusy=true
        let request=Task { @MainActor [weak self] () ->Helium.Outcome? in
            defer {if self?.speculative === client {self?.speculativeBusy=false}}
            guard !Task.isCancelled else {return nil}
            return try? await client.timedDecision(text,image:nil,points:[],audioHint:hint,lastReplyAge:replyAge,lastReply:recentReply,pendingQuestion:question,preview:true)
        }
        draft=Draft(text:text,question:question,request:request)
        log("流式转写提前送入 He","paperplane")
    }
    private static func isStopPhrase(_ text:String)->Bool {
        let clean=comparable(text)
        return ["停","停止","停下","停下来","别动","别点了","算了","取消","不用了","中止","stop"].contains(clean)
    }
    private static func isResumePhrase(_ text:String)->Bool {
        let clean=comparable(text)
        return ["继续","接着做","接着来","你继续","继续吧","没事继续","没事你继续","好的继续","恢复","resume","continue"].contains(clean)
    }
    static func isUndoPhrase(_ text:String)->Bool {
        let clean=comparable(text).replacingOccurrences(of:" ",with:"")
        return ["撤销刚才那步","撤销上一步","撤销刚刚那步","撤销刚才的操作","撤销上一部","撤回刚才那步","撤回上一步","撤销刚才","undo"].contains(clean)
    }
    func triggerUndoLast(){
        guard let undo=onUndoLast else {
            let msg="当前无法执行撤销。"
            status=msg;reply(msg)
            return
        }
        let id=turn
        appBusy=true
        showTask("正在撤销上一步…")
        pressing=Task { @MainActor [weak self] in
            guard let self else {return}
            defer {
                if self.turn==id {
                    self.appBusy=false;self.pressing=nil
                    if self.clearTask==nil && !TeachCoach.shared.active {self.showTask("")}
                }
            }
            do {
                let msg=try await undo()
                guard self.turn==id,!Task.isCancelled else {return}
                self.status=msg
                self.showTask("已撤销",brief:true)
                self.reply(msg)
                self.log(msg,"arrow.uturn.backward.circle")
            } catch is CancellationError {
                return
            } catch {
                guard self.turn==id,!Task.isCancelled else {return}
                self.status=error.localizedDescription
                self.reply(self.status)
                self.log(self.status,"exclamationmark.triangle")
            }
        }
    }
    private func handleTeachHandoff(_ handoff:(goal:String,completed:[String],app:NSRunningApplication?)?,allowWhenMicOff:Bool){
        guard let handoff else {return}
        pausedTask=nil;steeringPaused=false
        let id=turn
        sentenceCount+=1
        let number=sentenceCount
        appBusy=true
        pressing=Task { @MainActor [weak self] in
            await self?.executeCommand(
                id:id,
                number:number,
                words:handoff.goal,
                displayWords:"接管 · "+handoff.goal,
                audioHint:"用户要求从教学模式切换为助手自动接管完成剩余步骤",
                alternative:nil,
                candidate:nil,
                app:handoff.app,
                allowWhenMicOff:allowWhenMicOff,
                seededProgress:handoff.completed,
                steering:nil,
                directDecision:.screen(full:false)
            )
        }
        log("从教学指引无缝接管自动执行","hand.point.up.left.fill")
    }
    private func reconnectStandby(){
        speculative?.close()
        speculativeReady=false;speculativeBusy=false
        let fresh=Helium()
        speculative=fresh
        fresh.connect { [weak self,weak fresh] result in
            guard let self,self.speculative === fresh else {return}
            if case .success=result {self.speculativeReady=true}
        }
    }
    private func swapToWarmClientIfBusy(){
        link?.cancelCurrentTurn()
        guard let current=link,current.isBusy,speculativeReady,!speculativeBusy,let warm=speculative else {return}
        current.close()
        link=warm
        speculative=nil
        speculativeReady=false
        heReady=true
        log("无缝切换热备通道，0 等待响应插话","bolt.fill")
        reconnectStandby()
    }
    func watchInput(in app:NSRunningApplication?,fullScreen:Bool=false) {
        activeTaskApp=app
        activeTaskOnScreen=true
        GlobalHotkeys.shared.setAutomating(true,app:app,fullScreen:fullScreen) { [weak self] in
            guard let self,self.appBusy,!self.steeringPaused else {return}
            self.pauseForSteering(reason:"你已接管 · 说「继续」恢复",userTookOver:true)
            ActionPointer.desktop.hideImmediately()
            self.captionSeconds=5
            self.reply("已暂停操作。说“继续”后，我会重新查看窗口。",speak:false)
        }
    }

    @discardableResult
    func pauseForSteering(reason:String="正在听你插话…",userTookOver:Bool=false)->Bool {
        guard appBusy,!steeringPaused else {return steeringPaused}
        let snapshot=PausedTask(
            originalGoal:activeGoal.isEmpty ? transcript : activeGoal,
            completed:activeProgress,
            app:activeTaskApp ?? NSWorkspace.shared.frontmostApplication,
            wasOnScreen:activeTaskOnScreen,
            userTookOver:userTookOver
        )
        pausedTask=snapshot
        steeringPaused=true
        pressing?.cancel();pressing=nil
        swapToWarmClientIfBusy()
        VoiceSpeaker.shared.stop()
        GlobalHotkeys.shared.setAutomating(false)
        appBusy=false
        turn+=1
        status=reason
        showTask(reason)
        ActionPointer.desktop.setThinking(true,label:"听你插话…")
        log(reason,"hand.raised")
        return true
    }
    func resumePausedTask(explicit:Bool=false){
        guard steeringPaused,let saved=pausedTask,explicit || !saved.userTookOver else {return}
        pausedTask=nil
        steeringPaused=false
        let id=turn
        sentenceCount+=1
        let number=sentenceCount
        appBusy=true
        let directDecision:Helium.Decision? = saved.wasOnScreen ? .screen(full:false) : nil
        pressing=Task { @MainActor [weak self] in
            await self?.executeCommand(
                id:id,
                number:number,
                words:saved.originalGoal,
                displayWords:"继续 · "+saved.originalGoal,
                audioHint:"用户要求继续刚才暂停的任务",
                alternative:nil,
                candidate:nil,
                app:saved.app,
                allowWhenMicOff:true,
                seededProgress:saved.completed,
                steering:nil,
                directDecision:directDecision
            )
        }
        log("继续执行原任务","play.fill")
    }
    static func detectModeCommand(_ text:String)->Helium.InputMode? {
        let clean=comparable(text)
        guard clean.count<=16,!Target.blocked(clean) else {return nil}
        let textPatterns=["转成文字模式","切换文字模式","切换到文字模式","切换为文字模式","切到文字模式","进入文字模式","文字模式","打字模式","切换打字模式","切换到打字模式","转成打字模式","改用文字","用文字输入","我想打字","我要打字","闭麦打字"]
        if textPatterns.contains(where:{clean==$0 || clean.hasSuffix($0)}) {return .text}
        let voicePatterns=["转成语音模式","切换语音模式","切换到语音模式","切换为语音模式","切回语音模式","切到语音模式","进入语音模式","语音模式","开启语音模式","打开语音模式","改用语音","我想说话","我要说话","恢复语音"]
        if voicePatterns.contains(where:{clean==$0 || clean.hasSuffix($0)}) {return .voice}
        return nil
    }
    func stopListeningForTextMode(){
        VoiceSpeaker.shared.stop()
        resetDraft()
        serial+=1;microphone?.stop();microphone=nil
        micOn=false;voiceLevel=0;speaking=false;requesting=false
        status="文字模式 · 等待输入"
        showTask("文字模式",brief:true)
        log("已切换到文字模式","keyboard")
    }
    func showModeMessage(_ message:String){
        status=message
        reply(message,speak:false)
    }
    func emergencyStop(reason:String="已急停当前操作"){
        stopResearch()
        VoiceSpeaker.shared.stop()
        if TeachCoach.shared.active {TeachCoach.shared.stop(reason:reason)}
        ScreenAnnotator.shared.clearAnnotations()
        ScreenAnnotator.shared.clearDragTrail()
        GlobalHotkeys.shared.setAutomating(false)
        resetDraft()
        link?.cancelCurrentTurn()
        pressing?.cancel();pressing=nil
        ActionPointer.desktop.hideImmediately()
        pausedTask=nil;steeringPaused=false
        activeGoal="";activeProgress=[];activeTaskOnScreen=false;activeTaskApp=nil;activeSteering=nil
        appBusy=false;thinking=false;allowOfflineTextStream=false
        streamNumber=nil;captionSeconds=nil
        turn+=1
        status=reason
        showTask(reason,brief:true)
        report(reason)
        log(reason,"hand.raised.fill")
    }
    func submitText(_ raw:String){
        let text=raw.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !text.isEmpty else {return}
        if Self.isStopPhrase(text) {
            emergencyStop(reason:"已停止当前操作")
            return
        }
        if TeachCoach.shared.active {
            if TeachCoach.isTeachExitPhrase(text) {
                TeachCoach.shared.stop(reason:"好的，已退出教学指引。")
                return
            }
            if TeachCoach.isTeachHandoffPhrase(text) {
                let handoff=TeachCoach.shared.handoffToAuto()
                handleTeachHandoff(handoff,allowWhenMicOff:true)
                return
            }
        }
        if Self.isUndoPhrase(text) {
            triggerUndoLast()
            return
        }
        if steeringPaused && Self.isResumePhrase(text) {
            resumePausedTask(explicit:true)
            return
        }
        if let targetMode=Self.detectModeCommand(text),let switcher=onSwitchMode {
            pausedTask=nil;steeringPaused=false
            switcher(targetMode)
            return
        }
        var paused=pausedTask
        if appBusy && paused==nil {
            pauseForSteering(reason:"文字插话改向")
            paused=pausedTask
        }
        pausedTask=nil;steeringPaused=false
        VoiceSpeaker.shared.stop()
        if TeachCoach.shared.active {TeachCoach.shared.stop(reason:"")}
        ScreenAnnotator.shared.clearAnnotations()
        ScreenAnnotator.shared.clearDragTrail()
        resetDraft()
        let app=paused?.app ?? NSWorkspace.shared.frontmostApplication
        let steeringObj:Obj? = paused.map { p in
            ["originalGoal":p.originalGoal,"completed":Array(p.completed.suffix(6))]
        }
        let directDecision:Helium.Decision? = (paused?.wasOnScreen == true) ? .screen(full:false) : nil
        let id=turn
        sentenceCount+=1
        let number=sentenceCount
        appBusy=true
        pressing=Task { @MainActor [weak self] in
            await self?.executeCommand(
                id:id,
                number:number,
                words:text,
                displayWords:text,
                audioHint:"文字直接输入（确定对助手说话）",
                alternative:nil,
                candidate:nil,
                app:app,
                allowWhenMicOff:true,
                seededProgress:paused?.completed ?? [],
                steering:steeringObj,
                directDecision:directDecision
            )
        }
    }
    private func executeCommand(
        id:Int,
        number:Int,
        words:String,
        displayWords:String,
        audioHint:String?,
        alternative:String?,
        candidate:Draft?,
        visual:VisualDraft?=nil,
        app:NSRunningApplication?,
        allowWhenMicOff:Bool,
        seededProgress:[String]=[],
        steering:Obj?=nil,
        directDecision:Helium.Decision?=nil
    ) async {
        initialSnapshot=nil
        defer {visual?.cancel();if turn==id {initialSnapshot=nil}}
        allowOfflineTextStream=allowWhenMicOff
        activeGoal=words
        activeProgress=seededProgress
        activeTaskOnScreen=directDecision != nil
        activeTaskApp=app
        activeSteering=steering
        defer {
            if self.turn==id && self.sentenceCount==number {
                self.appBusy=false;self.pressing=nil;self.allowOfflineTextStream=false
                self.activeProgress=[];self.activeTaskOnScreen=false;self.activeSteering=nil
                GlobalHotkeys.shared.setAutomating(false)
                if self.clearTask==nil && !TeachCoach.shared.active {self.showTask(!self.researching ? "":"正在交叉检索")}
            }
        }
        guard self.turn==id,(self.micOn || allowWhenMicOff),!Task.isCancelled else {return}
        self.streamNumber=nil;self.captionSeconds=nil
        self.heFirst=nil
        self.transcript=displayWords
        self.status=steering != nil ? "正在按插话纠偏…" : "He 正在判断"
        self.showTask(self.connecting ? "正在连接 He" : (steering != nil ? "正在转向处理" : "正在思考"))
        do {
            while self.connecting {try await Task.sleep(nanoseconds:80_000_000)}
            guard let he=self.link,self.heReady else {throw Problem("He 未连接，请打开设置重连")}
            let decision:Helium.Decision
            if let directDecision {
                self.log("中途纠偏 · 直接看屏执行","arrow.triangle.branch")
                decision=directDecision
            } else if self.earlyVision,self.earlyPlanning,steering==nil,seededProgress.isEmpty,
                      let app,app.processIdentifier != ProcessInfo.processInfo.processIdentifier,
                      Self.windowRequest(words),alternative.map(Self.windowRequest) ?? true,
                      let first=try await self.firstVisualDecision(he,app:app,words:words,alternative:alternative,hint:audioHint,plan:visual) {
                self.activeTaskOnScreen=true
                decision=first
            } else if let candidate,steering==nil,candidate.question==self.pendingQuestion,
               Self.requestKey(candidate.text)==Self.requestKey(words),
               alternative.map({Self.requestKey($0)==Self.requestKey(words)}) ?? true,
               let outcome=await candidate.request.value,
               Self.canReuseText(outcome.decision,preview:candidate.text,final:words,alternative:alternative) {
                try Task.checkCancellation()
                guard self.turn==id else {return}
                self.log("终稿一致，复用 He 判断","checkmark.circle")
                self.captionSeconds=outcome.seconds
                if outcome.answered,case .ignore=outcome.decision {self.resolveQuestion()}
                decision=outcome.decision
            } else {
                self.log(allowWhenMicOff ? "文字指令送入 He":"完整转写送入 He","paperplane")
                let frontName=app?.processIdentifier==ProcessInfo.processInfo.processIdentifier ? nil:app?.localizedName
                let ctx=frontName.map{"当前前台应用：\($0)"}
                decision=try await self.decideDesktop(he,words:words,image:nil,points:[],context:ctx,audioHint:audioHint,alternative:alternative)
            }
            try Task.checkCancellation()
            guard self.turn==id else {return}
            switch decision {
            case .ignore,.teach: break
            default:
                if TeachCoach.shared.active {TeachCoach.shared.stop(reason:"")}
            }
            let result:String
            switch decision {
            case .ignore:
                self.status=self.micOn ? "正在聆听":"等待指令";self.log("He 判断无需回应");return
            case .answer(let message):result=message
            case .cursor(let visible):result=ActionPointer.desktop.setEnabled(visible)
            case .mode(let target):
                if let switcher=self.onSwitchMode {switcher(target);return}
                result=target == .text ? "已切换到文字模式。" : "已切回语音模式。"
            case .dismiss:
                if let dismiss=self.onDismissToDock {dismiss();return}
                result="已收起。"
            case .search:result=try self.executeSearch(decision)
            case .undo:
                if let undo=self.onUndoLast {
                    result=try await undo()
                } else {
                    result="暂无可撤销的操作。"
                }
            case .remember(let key,let value):
                MemoryStore.shared.remember(key:key,value:value)
                result="已记住：\(key)（\(value)）。"
            case .forget(let query):
                let removed=MemoryStore.shared.forget(matching:query)
                result=removed>0 ? "已忘掉关于「\(query)」的 \(removed) 条记忆。" : "没有找到关于「\(query)」的偏好记忆。"
            case .open,.screen,.click,.hover,.type,.hotkey,.menubar,.scroll,.drag,.zoom,.annotate,.teach,.wait:
                guard let action=self.desktopAction else {throw Problem("没有可用的操作窗口")}
                result=try await action(app,words,he,decision)
            }
            guard self.turn==id,!Task.isCancelled else {return}
            self.status=result
            if result != "未执行" {self.reply(result)}
            self.log(result,"sparkles")
        } catch is CancellationError {
            return
        } catch {
            guard self.turn==id,!Task.isCancelled else {return}
            self.status=error.localizedDescription;self.reply(self.status);self.log(self.status)
        }
    }
    private func online(_ sample:Sample){
        guard !sample.cancelled,sample.began != nil,sample.closeEnough(listeningRange) else {
            if sample.finished {resetDraft();speaking=false}
            return
        }
        if !sample.finished {
            if !Self.quietInput(sample.free) {
                if !speaking {detected=sample.began}
                speaking=true
                // True Skydive barge-in: freeze active multi-step task the moment the user begins speaking clearly.
                if appBusy && !steeringPaused {
                    let clean=Self.comparable(sample.free)
                    if clean.count>=2 && sample.snr>=2.8 && !Self.isNonDirectedFiller(clean,hasPendingQuestion:false) {
                        pauseForSteering(reason:"正在听你插话…")
                    }
                } else if !appBusy && !steeringPaused {
                    prepareSpeech(sample)
                }
            }
            return
        }
        speaking=false
        let candidate=draft
        let visual=visualDraft;visualDraft=nil
        let audio=audioDraft?.end==sample.lastSpeech ? audioDraft?.words:nil
        draft=nil;audioDraft=nil
        guard !Self.quietInput(sample.free) || !Self.quietInput(sample.fast) else {
            if steeringPaused {resumePausedTask()}
            return
        }

        if (appBusy || steeringPaused) && (Self.isStopPhrase(sample.free) || Self.isStopPhrase(sample.fast)) {
            emergencyStop(reason:"已根据语音停止操作")
            return
        }
        if TeachCoach.shared.active {
            if TeachCoach.isTeachExitPhrase(sample.free) || TeachCoach.isTeachExitPhrase(sample.fast) {
                TeachCoach.shared.stop(reason:"好的，已退出教学指引。")
                return
            }
            if TeachCoach.isTeachHandoffPhrase(sample.free) || TeachCoach.isTeachHandoffPhrase(sample.fast) {
                let handoff=TeachCoach.shared.handoffToAuto()
                handleTeachHandoff(handoff,allowWhenMicOff:false)
                return
            }
        }
        if !appBusy && (Self.isUndoPhrase(sample.free) || Self.isUndoPhrase(sample.fast)) {
            triggerUndoLast()
            return
        }
        if steeringPaused && (Self.isResumePhrase(sample.free) || Self.isResumePhrase(sample.fast)) {
            resumePausedTask(explicit:true)
            return
        }

        // Ignore ultra-brief clicks/coughs and standalone filler/exclamations locally without calling Whisper/He.
        if sample.speechTime < 0.16 {
            if steeringPaused {resumePausedTask()}
            return
        }
        if !appBusy && Self.isNonDirectedFiller(sample.free,hasPendingQuestion:pendingQuestion != nil)
            && (sample.fast.isEmpty || Self.isNonDirectedFiller(sample.fast,hasPendingQuestion:pendingQuestion != nil)) {
            if steeringPaused {
                resumePausedTask()
            } else {
                log("忽略语气词/自言自语 · \(sample.free)","ear.trianglebadge.exclamationmark")
            }
            return
        }

        // Fast local mode switching (e.g. "转成文字模式").
        if let mode=Self.detectModeCommand(sample.free) ?? Self.detectModeCommand(sample.fast),
           let switcher=onSwitchMode {
            pausedTask=nil;steeringPaused=false
            switcher(mode)
            return
        }

        var paused=pausedTask
        if appBusy && paused==nil {
            pauseForSteering(reason:"语音中途插话改向")
            paused=pausedTask
        }
        pausedTask=nil;steeringPaused=false

        let app=paused?.app ?? NSWorkspace.shared.frontmostApplication
        let pcm=sample.utterance
        let hint=sample.audioHint(for:listeningRange)
        let id=turn
        sentenceCount+=1
        let number=sentenceCount
        appBusy=true
        pressing=Task { @MainActor [weak self] in
            let early=await audio?.value
            var revised=early
            // audioDraft is keyed by the final voiced sample. Extra trailing silence
            // does not require a second Whisper process for the same speech.
            if early==nil {
                revised=await Task.detached(priority:.userInitiated){try? WebSearch.recognize(pcm)}.value
            }
            guard let self,self.turn==id,self.micOn,!Task.isCancelled else {return}
            let words=revised ?? sample.free
            if Self.isStopPhrase(words) {
                self.emergencyStop(reason:"已根据语音停止操作")
                return
            }
            if TeachCoach.shared.active {
                if TeachCoach.isTeachExitPhrase(words) {
                    if self.turn==id && self.sentenceCount==number {self.appBusy=false;self.pressing=nil}
                    TeachCoach.shared.stop(reason:"好的，已退出教学指引。")
                    return
                }
                if TeachCoach.isTeachHandoffPhrase(words) {
                    if self.turn==id && self.sentenceCount==number {self.appBusy=false;self.pressing=nil}
                    let handoff=TeachCoach.shared.handoffToAuto()
                    self.handleTeachHandoff(handoff,allowWhenMicOff:false)
                    return
                }
            }
            if paused==nil && Self.isUndoPhrase(words) {
                if self.turn==id && self.sentenceCount==number {self.appBusy=false;self.pressing=nil}
                self.triggerUndoLast()
                return
            }
            if let paused,Self.isResumePhrase(words) {
                self.pausedTask=paused;self.steeringPaused=true
                self.appBusy=false;self.pressing=nil
                self.resumePausedTask(explicit:true)
                return
            }
            if let mode=Self.detectModeCommand(words),let switcher=self.onSwitchMode {
                if self.turn==id && self.sentenceCount==number {self.appBusy=false;self.pressing=nil}
                switcher(mode)
                return
            }
            let alternative=Self.quietInput(sample.free) || Self.comparable(words)==Self.comparable(sample.free) ? nil:sample.free
            guard !Self.quietInput(words),!words.contains("[unk]"),
                  !Self.isNonDirectedFiller(words,hasPendingQuestion:self.pendingQuestion != nil) else {
                if self.turn==id && self.sentenceCount==number {self.appBusy=false;self.pressing=nil}
                if let paused {
                    self.pausedTask=paused;self.steeringPaused=true
                    self.resumePausedTask()
                } else {
                    self.log("本地过滤非指向语音 · \(words)","ear.trianglebadge.exclamationmark")
                }
                return
            }
            self.lastVoice=sample.lastSpeech
            let steeringObj:Obj? = paused.map { p in
                ["originalGoal":p.originalGoal,"completed":Array(p.completed.suffix(6))]
            }
            let directDecision:Helium.Decision? = (paused?.wasOnScreen == true) ? .screen(full:false) : nil
            await self.executeCommand(
                id:id,
                number:number,
                words:words,
                displayWords:words,
                audioHint:hint,
                alternative:alternative,
                candidate:paused==nil ? candidate:nil,
                visual:paused==nil ? visual:nil,
                app:app,
                allowWhenMicOff:false,
                seededProgress:paused?.completed ?? [],
                steering:steeringObj,
                directDecision:directDecision
            )
        }
    }
    private var reader:WebReader?
    private var researching=false
    private func stopResearch(){reader?.close();reader=nil;researching=false}
    func executeSearch(_ decision:Helium.Decision) throws ->String {
        try Task.checkCancellation()
        guard case .search(let query,let label)=decision,let url=WebSearch.url(query) else {throw Problem("无法打开搜索")}
        showTask("正在搜索 "+label)
        if let openSearch {
            guard openSearch(url) else {throw Problem("无法打开搜索")}
            return "已在浏览器中搜索「"+label+"」。"
        }
        stopResearch()
        let client=WebReader()
        reader=client;researching=true
        let expected=replyNumber+1
        client.sourceRead={ [weak self] url,count in self?.log("正文 "+String(count)+" 字符 · "+url.absoluteString,"book") }
        client.update={ [weak self,weak client] text in
            guard let self,self.reader===client else {return}
            self.log(text,"globe")
            if !self.appBusy || self.replyNumber<expected {self.showTask(text)}
        }
        client.finished={ [weak self,weak client] message in
            guard let self,self.reader===client else {return}
            self.researching=false
            self.log(message,"magnifyingglass")
            if !self.appBusy {self.showTask("")}
            guard self.micOn,self.replyNumber==expected,!self.appBusy,self.route != .offline else {return}
            self.status=message
            self.reply(message)
        }
        client.run(query)
        return "正在查阅「"+label+"」的网页正文。"
    }
    var visualClick:((NSRunningApplication,String,Helium) async throws ->String)?
    private var continueAfterVision=false
    var canArmVision:Bool {
        model != nil && heReady && route != .offline && !appBusy && !thinking && !requesting && !speaking && visionApp==nil
    }
    func armVision(_ app:NSRunningApplication){
        guard canArmVision else {return}
        continueAfterVision=micOn
        visionMessage=""
        visionApp=app
        if !micOn {start()}
    }
    private func disarmVision(){
        visionApp=nil
        if continueAfterVision {continueAfterVision=false;status="正在聆听"}
        else {cancel()}
    }
    private func inspect(_ app:NSRunningApplication,_ words:String){
        let id=turn
        if !continueAfterVision {
            microphone?.stop();microphone=nil;micOn=false;voiceLevel=0
        }
        continueAfterVision=false
        visionApp=nil
        appBusy=true
        showTask("正在查看 "+(app.localizedName ?? "目标窗口"))
        pressing=Task { @MainActor [weak self] in
            guard let self,!Task.isCancelled else {return}
            do {
                guard let client=self.link,let visual=self.visualClick else {throw Problem("He 未连接")}
                let result=try await visual(app,words,client)
                guard self.turn==id else {return}
                self.status=result;self.visionMessage=""
            } catch {
                guard self.turn==id else {return}
                self.status=error.localizedDescription;self.visionMessage="查看详情"
            }
            self.showTask("")
            self.reply(self.status)
            self.log(self.status,"cursorarrow.click")
            self.appBusy=false
        }
    }
    var pressButtons:((NSRunningApplication,[String]) async throws ->Void)?
    private var pressing:Task<Void,Never>?
    var pointToApplication:((Target?)->Void)?
    private var link:Helium?
    private var microphone:Microphone?
    @Published var speaking=false
    @Published var sentenceCount=0
    private var turn=0
    private var serial=0
    private var origin=0.0
    private var planned:[Target]=[]
    private var confirmed=[Target]()
    private var lastMeter=0.0
    var busy:Bool {micOn || requesting || thinking || appBusy}
    var beforeEnd:Double? {guard let a=firstAction, let b=lastVoice else{return nil};return b-a}
    func log(_ s:String,_ icon:String="circle.fill",at t:Double=now()) {
        trace.append(Entry(label:s,time:"+"+ms(max(0,t-(detected ?? origin)))+" ms",icon:icon))
        if trace.count>12 {trace.removeFirst()}
    }
    func load(){
        bargeInGate.onBargeIn={ [weak self] in
            self?.lastBargeInAt=now()
            self?.ttsQuietUntil=0
        }
        VoiceSpeaker.shared.onSpeakingChanged={ [weak self] speaking in
            guard let self else {return}
            self.bargeInGate.setSpeaking(speaking)
            if !speaking && (now()-self.lastBargeInAt) > 0.8 {
                self.ttsQuietUntil=now()+0.22
            }
        }
        connect()
        DispatchQueue.global(qos:.userInitiated).async {
            let outcome=Result{try SpeechModel()}
            DispatchQueue.main.async {
                switch outcome {
                case .success(let model):self.model=model;self.start()
                case .failure(let error):self.status=error.localizedDescription
                }
            }
        }
    }
    func connect(){
        resetDraft()
        link?.close()
        speculative?.close()
        speculativeReady=false;speculativeBusy=false
        let early=Helium()
        speculative=early
        early.connect { [weak self,weak early] result in
            guard let self,self.speculative === early else {return}
            if case .success=result {self.speculativeReady=true}
        }
        extra=""
        heReady=false;connecting=true;heStatus="连接中"
        let client=Helium()
        link=client
        client.connect { [weak self,weak client] result in
            guard let self, self.link === client else{return}
            self.connecting=false
            switch result {
            case .success:
                self.heReady=true;self.heStatus="已连接"
            case .failure(let error):
                self.heStatus="未连接";self.thinking=false
                self.extra=error.localizedDescription
            }
        }
    }
    func quit(){cancelWhisperDownload();stopResearch();VoiceSpeaker.shared.stop();if TeachCoach.shared.active {TeachCoach.shared.stop(reason:"")};ScreenAnnotator.shared.clearAnnotations();GlobalHotkeys.shared.setAutomating(false);pressing?.cancel();serial+=1;turn+=1;microphone?.stop();resetDraft();speculative?.close();link?.close()}
    func cancel(){
        stopResearch()
        VoiceSpeaker.shared.stop()
        if TeachCoach.shared.active {TeachCoach.shared.stop(reason:"已退出教学指引")}
        ScreenAnnotator.shared.clearAnnotations()
        ScreenAnnotator.shared.clearDragTrail()
        GlobalHotkeys.shared.setAutomating(false)
        activeProgress=[]
        showTask("")
        report("")
        visionApp=nil;visionMessage="";continueAfterVision=false
        resetDraft()
        streamNumber=nil;captionSeconds=nil
        pressing?.cancel();pressing=nil
        pointToApplication?(nil)
        serial+=1;microphone?.stop();microphone=nil
        micOn=false;voiceLevel=0;speaking=false;requesting=false;appBusy=false;proposal=[];turn+=1
        if thinking {thinking=false;connect()}
        status="已停止聆听";log("已停止聆听","mic.slash")
    }
    func toggleMic(){
        if busy {cancel()} else {start()}
    }
    func start(){
        guard !busy,model != nil else{return}
        visionMessage=""
        serial+=1
        let id=serial
        requestedReset()
        sentenceCount=0;speaking=false
        requesting=true
        status="正在请求麦克风权限"
        AVCaptureDevice.requestAccess(for:.audio){ [weak self] allowed in
            DispatchQueue.main.async { [weak self] in
                guard let self,self.serial==id else{return}
                self.requesting=false;self.denied = !allowed
                if allowed {self.listen(id)}
                else {self.visionApp=nil;self.status="请在系统设置中允许 Groudig 使用麦克风"}
            }
        }
    }
    private func requestedReset(){
        stopResearch()
        visionMessage=""
        showTask("")
        report("")
        resetDraft()
        streamNumber=nil;captionSeconds=nil
        pressing?.cancel();pressing=nil
        origin=now();detected=nil;lastVoice=nil;firstAction=nil;applied=nil;heFirst=nil
        planned=[];confirmed=[];trace=[];transcript="";extra=""
        bars=Array(repeating:0,count:66)
    }
    private func listen(_ id:Int) {
        guard let model else{return}
        let mic=Microphone()
        microphone=mic;micOn=true;origin=now()
        status="正在听，停顿后可以接着说"
        do {
            try mic.start(model,onLevel:{[weak self] level in
                guard let self,self.serial==id,self.micOn else {return}
                if VoiceSpeaker.shared.isSpeaking {
                    self.bargeInGate.shouldBargeIn(energy:level,isSpeaking:true){
                        VoiceSpeaker.shared.stop()
                    }
                }
                if self.voiceLevel != level {self.voiceLevel=level}
            }){[weak self] result in
                guard let self,self.serial==id,self.micOn else{return}
                switch result {
                case .success(let s):self.receive(s)
                case .failure(let error):self.cancel();self.status=error.localizedDescription
                }
            }
        }catch {cancel();status=error.localizedDescription}
    }
    static func choose(_ s:Sample)->String {
        if Target.blocked(s.free) || Target.blocked(s.fast) {return Target.blocked(s.free) ? s.free : s.fast}
        if buttonCommand(s.fast) != nil {return s.fast}
        if Target.leading(s.fast) != nil && !s.fast.contains("[unk]") {return s.fast}
        if s.fast.contains("日程") && s.fast.contains("明天") {return s.fast}
        return s.free.isEmpty ? s.fast : s.free
    }
    // Only complete, bounded commands can press controls. Never take
    // arbitrary button names from the model or from an interim transcript.
    private static func buttonCommand(_ text:String)->[String]? {
        if text.hasPrefix("点击") {
            let label=String(text.dropFirst(2))
            return ["显示边栏","隐藏边栏","放大","缩小","上一页","下一页"].contains(label) ? [label]:nil
        }
        guard text.hasPrefix("计算器"),text.hasSuffix("等于") else {return nil}
        let digits=Array("零一二三四五六七八九")
        var keys=[String](),operators=0
        for c in text.dropFirst(3).dropLast(2) {
            if let n=digits.firstIndex(of:c) {keys.append(String(n))}
            else if c.isASCII && c.isNumber {keys.append(String(c))}
            else if "加减乘除".contains(c),!keys.isEmpty {operators+=1;keys.append(String(c))}
            else {return nil}
        }
        guard operators==1,keys.count<=11,keys.last?.first?.isNumber==true else {return nil}
        return keys+["等于"]
    }
    private func click(_ labels:[String],calculator:Bool){
        let app=calculator ? NSRunningApplication.runningApplications(withBundleIdentifier:Target.calculator.spec.1).first:NSWorkspace.shared.frontmostApplication
        guard let app,let pressButtons else {status="请先打开目标应用";reply(status);return}
        let id=turn
        appBusy=true
        status="正在点击 "+labels.joined(separator:" ")
        showTask("正在定位 "+labels.joined(separator:" "))
        pressing=Task { @MainActor [weak self] in
            guard let self,!Task.isCancelled else {return}
            do {
                try await pressButtons(app,labels)
                guard self.turn==id,!Task.isCancelled else {return}
                self.status="已点击 "+labels.joined(separator:" ")
            } catch {
                guard self.turn==id,!Task.isCancelled else {return}
                self.status=error.localizedDescription
            }
            self.showTask("")
            self.reply(self.status)
            self.log(self.status,"cursorarrow.click")
            self.appBusy=false
        }
    }
    // A new, intelligible utterance supersedes any older pending plan. Silence
    // and empty 15-second decoder rollovers must never invalidate a plan.
    static func quietInput(_ words:String)->Bool {
        let meaningful=words.replacingOccurrences(of:"[unk]",with:"").filter{$0.isLetter || $0.isNumber}
        return meaningful.isEmpty || meaningful.allSatisfy{"啊嗯哦额呃唔哎呀哈诶噢嘶啧哇哟喂哼".contains($0)}
    }
    static func isNonDirectedFiller(_ words:String,hasPendingQuestion:Bool)->Bool {
        let clean=comparable(words).replacingOccurrences(of:" ",with:"")
        if clean.isEmpty || quietInput(clean) {return true}
        let alwaysFiller:Set<String>=[
            "嗯嗯","哦哦","啊啊","呃呃","额额","哈哈","哈哈哈","哈哈哈哈","呵呵",
            "哎呀","哎哟","我去","我靠","卧槽","天哪","天呐","哇塞","咦","奇怪",
            "让我想想","等我想想","我想想","嗯那个","额那个","就是那个","怎么说呢",
            "um","uh","hmm","ah","oh","haha","hahaha"
        ]
        if alwaysFiller.contains(clean) {return true}
        guard !hasPendingQuestion else {return false}
        let passiveAck:Set<String>=[
            "好的","好吧","行","行吧","对","对的","对对对","是的","是吗","没错",
            "明白","明白了","知道了","了解","没事","没啥","没关系","算了","不用了",
            "谢谢","好的谢谢","谢谢你","不客气","拜拜","再见","ok","okay","alright","thanks"
        ]
        return passiveAck.contains(clean)
    }
    private func unclear(_ words:String,explicit:Bool=false){
        guard !Self.quietInput(words),!Target.blocked(words),
              explicit || ["请帮我","帮我","麻烦你","你能不能","你可以帮","小助手","groudig"].contains(where:words.lowercased().hasPrefix) else {return}
        status="我没听清你的要求，能再说一遍吗？"
        reply(status)
    }
    private func receive(_ s:Sample){
        guard micOn else {return}
        if s.cancelled && s.closeEnough(listeningRange) {
            VoiceSpeaker.shared.stop()
            resolveQuestion()
            if s.free=="取消" || (s.fast=="取消" && s.free != "停止") {
                emergencyStop(reason:"已取消任务")
                if visionApp != nil {disarmVision()}
            } else {cancel()}
            return
        }
        if VoiceSpeaker.shared.isSpeaking {
            let barged=bargeInGate.shouldBargeIn(sample:s,isSpeaking:true){
                VoiceSpeaker.shared.stop()
            }
            if !barged {
                if s.finished {resetDraft();speaking=false}
                return
            }
            log("检测到近距离插话，已打断语音播报","waveform.badge.exclamationmark")
        } else if now() < ttsQuietUntil {
            if s.finished {resetDraft();speaking=false}
            return
        }
        if route != .offline && visionApp==nil {
            online(s)
            return
        }
        guard s.closeEnough(listeningRange) else {if s.finished {speaking=false};return}
        if visionApp != nil && s.finished && !speaking && (s.began==nil || Self.quietInput(Self.choose(s))) {disarmVision();return}
        if now()-lastMeter>0.045 {bars.removeFirst();bars.append(s.energy);lastMeter=now()}
        let text=Self.choose(s)
        if !speaking {
            guard s.began != nil,!Self.quietInput(text) else {return}
            turn+=1
            thinking=false;appBusy=false
            requestedReset()
            speaking=true
            status="正在听…"
        }
        update(s)
        if s.finished {
            speaking=false
            sentenceCount+=1
        }
    }
    private func update(_ s:Sample){
        if let t=s.began,detected==nil {detected=t;log("检测到语音","waveform",at:t)}
        lastVoice=s.lastSpeech
        let text=Self.choose(s)
        if text != transcript {transcript=text}
        if let app=visionApp {
            guard s.finished else {return}
            let words=s.fast.hasPrefix("请点击") && s.fast.hasSuffix("等于") && !s.fast.contains("[unk]") ? s.fast:s.free
            guard !words.isEmpty,!words.contains("[unk]"),!Target.blocked(s.free),!Target.blocked(s.fast) else {
                disarmVision();if !Target.blocked(s.fast) {unclear(words,explicit:true)};return
            }
            transcript=words
            inspect(app,words)
            return
        }
        if let cmd=s.command,route == .offline,!Target.blocked(text),planned.isEmpty {
            log("本地命中 · "+cmd.title,"bolt.fill")
            launch([cmd],trigger:s.heardAt ?? now())
        }
        guard s.finished,!Self.quietInput(text),detected != nil else {return}
        if Target.blocked(s.fast) || Target.blocked(s.free) {
            status="已停止后续动作"
            return
        }
        if route == .offline,planned.isEmpty,let keys=Self.buttonCommand(text) {
            click(keys,calculator:text.hasPrefix("计算器"))
            return
        }
        if route == .offline,planned.isEmpty,let first=Target.leading(text) {
            log("本地命中 · "+first.title,"bolt.fill")
            launch([first],trigger:now())
        }
        if planned.isEmpty {status="没有匹配到本地口令";unclear(text)}
        else if !appBusy {status="本地处理完成"}
    }
    func accept(){
        guard !proposal.isEmpty,!appBusy else{return}
        let apps=proposal;proposal=[]
        resolveQuestion()
        launch(apps,trigger:now())
    }
    private func launch(_ apps:[Target],trigger:Double){
        guard let a=apps.first else{return}
        appBusy=true;planned.append(a)
        let id=turn
        status="正在打开"+a.title
        showTask(status)
        Self.activate(a){ [weak self] ok in
            guard let self,self.turn==id else{return}
            let t=now()
            self.appBusy=false
            if ok {
                self.confirmed.append(a)
                if self.firstAction==nil {self.firstAction=t;self.applied=t-trigger}
                self.log(a.title+"已激活 · "+ms(t-trigger)+" ms","checkmark.circle.fill")
                if self.proposal.isEmpty {self.reply("已打开"+a.title+"。")}
                self.pointToApplication?(a)
                if apps.count>1 {self.launch(Array(apps.dropFirst()),trigger:now());return}
                self.showTask("已打开"+a.title,brief:true)
                if self.thinking {self.status="Helium 正在规划"}
                else if !self.proposal.isEmpty {self.status="请确认 He 建议的应用"}
                else {self.status=self.speaking ? a.title+"已激活" : "已激活 "+self.confirmed.map(\.title).joined(separator:"、")}
            } else {self.showTask("未能激活"+a.title,brief:true);self.status=a.title+" 未确认激活";self.reply(self.status);self.log(self.status,"exclamationmark.circle")}
        }
    }
    static func activate(_ a:Target, completion:@escaping (Bool)->Void){
        let ws=NSWorkspace.shared
        guard let url=ws.urlForApplication(withBundleIdentifier:a.spec.1) else {completion(false);return}
        let config=NSWorkspace.OpenConfiguration()
        config.activates=true
        ws.openApplication(at:url,configuration:config){app,_ in
            DispatchQueue.main.async {
                guard let app else {completion(false);return}
                func poll(_ remaining:Int){
                    if app.isActive || NSWorkspace.shared.frontmostApplication?.processIdentifier==app.processIdentifier {completion(true)}
                    else if remaining==0 {completion(false)}
                    else {DispatchQueue.main.asyncAfter(deadline:.now()+0.015){poll(remaining-1)}}
                }
                poll(160)
            }
        }
    }
}
