import AppKit
import AVFoundation
import SwiftUI

func ms(_ d:Double)->String {String(Int((1000*d).rounded()))}
enum Route:String,CaseIterable {case he="He 流式判断",offline="仅本地"}
struct Entry:Identifiable {
    let id=UUID()
    let label:String, time:String, icon:String
}
struct JITDeoptError: Error {}
@MainActor
final class Session:ObservableObject {
    @Published var route=Route.he {didSet {syncWatch()}}
    private var syncingExecutionMode=false
    @Published var executionMode:ExecutionMode=ExecutionModeStore.load() {
        didSet {
            ExecutionModeStore.save(executionMode)
            if !executionMode.allowsActuation {cancelPrewarm()}
            guard !syncingExecutionMode else {return}
            let target=executionMode.allowsActuation
            if autoExecute != target {
                syncingExecutionMode=true
                autoExecute=target
                syncingExecutionMode=false
            }
        }
    }
    @Published var autoExecute=UserDefaults.standard.object(forKey:"GroudigAutoExecute") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(autoExecute,forKey:"GroudigAutoExecute")
            if !autoExecute {cancelPrewarm()}
        }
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
        didSet {PrivacyShield.shared.enabled=privacyShieldEnabled;syncWatch()}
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
    @Published var micOn=false {
        didSet {
            if !oldValue && micOn {watchSuspended=false}
            syncWatch()
        }
    }
    @Published var requesting=false
    @Published var thinking=false
    @Published var appBusy=false
    @Published var heReady=false {
        didSet {
            syncWatch()
            AppReadinessRecord.write(AppReadinessRecord.current(heReady:heReady))
        }
    }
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
    private(set) var lastCaptionTone:CaptionTone = .normal
    private(set) var lastCaptionActions:[CaptionQuickAction] = []
    var currentReplyNumber:Int { replyNumber }
    var orbVisualState:OrbVisualState {
        if !proposal.isEmpty || steeringPaused || lastCaptionTone == .alert || pendingQuestion != nil {
            return .attention
        }
        if appBusy {return .acting}
        if thinking {return .thinking}
        if micOn {return .listening}
        return .idle
    }
    func dismissReply(_ number:Int){
        guard number==replyNumber else {return}
        dismissedReply=number
        pendingQuestion=nil
        lastCaptionTone = .normal
        lastCaptionActions = []
    }
    func dismissCurrentReply(){
        dismissReply(replyNumber)
    }
    private func resolveQuestion(){
        guard pendingQuestion != nil else {return}
        pendingQuestion=nil
        lastCaptionTone = .normal
        lastCaptionActions = []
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
    private final class WatchSpecBox: @unchecked Sendable {
        var spec:Helium.WatchSpec?
    }
    func decideDesktop(
        _ he:Helium,
        words:String,
        image:Data?,
        mimeType:String="image/jpeg",
        points:[[Int]],
        controls:[String]=[],
        context:String?=nil,
        observedUI:String?=nil,
        audioHint:String?=nil,
        alternative:String?=nil,
        progress:[String]=[],
        priorControl:Int?=nil,
        allowStream:(()->Bool)?=nil,
        onVerified:(()->Void)?=nil,
        onWatch:((Helium.WatchSpec)->Void)?=nil,
        onLiveStep:(@MainActor (Helium.Decision)->Void)?=nil,
        onQueuedSteps:(@MainActor ([Helium.Decision])->Void)?=nil
    ) async throws ->Helium.Decision {
        let id=turn
        let sent=now()
        var finished=false
        defer {finished=true}
        let watchBox=WatchSpecBox()
        let replyAge:Int? = lastAssistantReplyAt.flatMap {
            let delta=Int((now()-$0).rounded())
            return (delta<=90 || pendingQuestion != nil) ? max(0,delta) : nil
        }
        let recentReply:String? = replyAge != nil ? lastAssistantReplyText.map{String($0.prefix(90))} : nil
        let steeringPayload=activeSteering
        activeSteering=nil
        let memoryPayload=MemoryStore.shared.promptContext()
        let desktopCtxPayload=DesktopContextBridge.contextualSnippet(forUtterance:words)
        let forwardedLiveStep:(@MainActor (Helium.Decision)->Void)? = onLiveStep.map { handler in
            { [weak self] step in
                guard let self,!finished,self.turn==id,allowStream?() ?? true else {return}
                handler(step)
            }
        }
        let forwardedQueuedSteps:(@MainActor ([Helium.Decision])->Void)? = onQueuedSteps.map { handler in
            { [weak self] steps in
                guard let self,self.turn==id,allowStream?() ?? true else {return}
                handler(steps)
            }
        }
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
            observedUI:observedUI,
            audioHint:audioHint,
            lastReplyAge:replyAge,
            lastReply:recentReply,
            steering:steeringPayload,
            pendingQuestion:pendingQuestion,
            alternative:alternative,
            progress:progress,
            onWatch:{ spec in watchBox.spec=spec },
            onReply:{ [weak self] partial in
                guard let self,!finished,self.turn==id,(self.micOn || self.allowOfflineTextStream),
                      allowStream?() ?? true else {return}
                if self.streamNumber==nil {
                    self.heFirst=now()-sent
                    self.replyNumber+=1
                    self.streamNumber=self.replyNumber
                    self.lastCaptionTone = .normal
                    self.lastCaptionActions = []
                }
                self.captionChanged?(partial,self.replyNumber,nil)
            },
            onLiveStep:forwardedLiveStep,
            onQueuedSteps:forwardedQueuedSteps
        )
        try Task.checkCancellation()
        guard turn==id,allowStream?() ?? true else {throw CancellationError()}
        if result.answered,case .ignore=result.decision {resolveQuestion()}
        if result.verified,case .answer(let reply)=result.decision,result.seconds != 0,
           !Self.needsUserResponse(reply) {onVerified?()}
        if let watch=watchBox.spec,case .answer(let reply)=result.decision,result.seconds != 0,
           !Self.needsUserResponse(reply) {onWatch?(watch)}
        captionSeconds=result.seconds
        return result.decision
    }
    static func needsUserResponse(_ text:String)->Bool {
        let value=text.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !value.isEmpty else {return false}
        if value.contains("？") || value.contains("?") {return true}
        return value.range(
            of:#"请确认|确认一下|需要确认|需要你确认|是否继续|是否需要|要不要|请告诉我|请补充|请说明|请选择|请指定|说[「“"']?继续[」”"']?|等你回复|等你确认|能再说一遍|可以再说一遍|请先.{1,16}(?:再|后)|please confirm|would you like|which one|let me know|waiting for your|say\s+continue"#,
            options:[.regularExpression,.caseInsensitive]
        ) != nil
    }
    static func shouldKeepCaption(_ text:String,isAnswer:Bool=false,confirmation:Bool=false,modelSeconds:Double?=nil)->Bool {
        let value=text.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !value.isEmpty else {return false}
        return isAnswer || confirmation || modelSeconds==0 || needsUserResponse(value)
    }
    static func transientCaptionDuration(for text:String,modelSeconds:Double?=nil)->Double {
        let fallback=2.8+Double(text.count)/6.0
        return min(20,max(3.5,modelSeconds ?? fallback))
    }
    private func reply(
        _ message:String,
        confirmation:Bool=false,
        keep:Bool=false,
        speak:Bool=true,
        tone:CaptionTone?=nil,
        actions:[CaptionQuickAction]?=nil
    ){
        let value=message.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !value.isEmpty else {return}
        if !proposal.isEmpty && !confirmation {proposal=[]}
        if streamNumber==nil {replyNumber+=1}
        streamNumber=nil
        let waiting=confirmation || captionSeconds==0 || Self.needsUserResponse(value)
        let pinned=Self.shouldKeepCaption(value,isAnswer:keep,confirmation:confirmation,modelSeconds:captionSeconds)
        let seconds=pinned ? 0:Self.transientCaptionDuration(for:value,modelSeconds:captionSeconds)
        pendingQuestion=waiting && dismissedReply != replyNumber ? value:nil
        lastAssistantReplyAt=now()
        lastAssistantReplyText=value
        let resolvedTone:CaptionTone = tone ?? (waiting ? .prompt : .normal)
        let resolvedActions:[CaptionQuickAction] = actions ?? (
            (waiting && confirmation)
                ? [
                    CaptionQuickAction(title:"继续",command:"继续",isPrimary:true),
                    CaptionQuickAction(title:"取消",command:"取消")
                ]
                : []
        )
        lastCaptionTone=resolvedTone
        lastCaptionActions=resolvedActions
        captionSeconds=nil
        let historyTone:HistoryTone = {
            switch resolvedTone {
            case .normal: return .normal
            case .prompt: return .prompt
            case .alert: return .alert
            }
        }()
        let latestMs:Int? = lastActionClock?.totalMs.map { Int($0.rounded()) }
        ReplyHistoryStore.shared.record(
            text:value,
            tone:historyTone,
            elapsedMs:latestMs,
            appName:activeTaskApp?.localizedName,
            modeLabel:executionMode.shortLabel
        )
        captionChanged?(value,replyNumber,seconds)
        if speak && speakReplies {
            VoiceSpeaker.shared.speak(value)
        }
    }
    func publishExternalCaption(_ message:String,speak:Bool=true){
        reply(message,speak:speak)
    }
    func publishOutcomeAlert(_ message:String){
        status=message
        reply(
            message,
            confirmation:true,
            keep:true,
            speak:true,
            tone:.alert,
            actions:[
                CaptionQuickAction(title:"重试",command:"重试刚才失败的操作",isPrimary:true),
                CaptionQuickAction(title:"忽略",command:"__dismiss__")
            ]
        )
    }
    private var outcomeWatcher:OutcomeWatcher?
    var canRunOutcomeWatch:Bool {
        heReady && route != .offline && !appBusy && !thinking && !speaking &&
            !steeringPaused && visionApp==nil && !TeachCoach.shared.active
    }
    func isActiveOutcomeWatcher(_ watcher:OutcomeWatcher)->Bool {
        outcomeWatcher===watcher
    }
    func clearOutcomeWatcher(_ watcher:OutcomeWatcher){
        if outcomeWatcher===watcher {outcomeWatcher=nil}
    }
    func stopOutcomeWatch(){
        outcomeWatcher?.stop()
        outcomeWatcher=nil
    }
    func startOutcomeWatch(spec:Helium.WatchSpec,app:NSRunningApplication,windowID:CGWindowID,baseline:CGImage?){
        stopOutcomeWatch()
        guard !app.isTerminated,app.processIdentifier != getpid(),
              PrivacyShield.shared.blockReason(app:app,windowTitle:"")==nil else {return}
        let watcher=OutcomeWatcher(owner:self,spec:spec,app:app,windowID:windowID,baseline:baseline)
        outcomeWatcher=watcher
        log("将静默盯屏 \(Int(spec.seconds.rounded())) 秒以防后续异常","eye")
        watcher.start()
    }
    struct WatchHeliumLease {
        let client:Helium
        let release:@MainActor ()->Void
    }
    func acquireIdleWatchHelium()->WatchHeliumLease? {
        if speculativeReady,!speculativeBusy,let client=speculative,!client.isBusy {
            nextBusyToken+=1
            let busyToken=nextBusyToken
            speculativeBusy=true
            speculativeToken=busyToken
            return WatchHeliumLease(client:client){ [weak self,weak client] in
                guard let self,let client else {return}
                if self.speculative===client && self.speculativeToken==busyToken {
                    self.speculativeBusy=false
                }
            }
        }
        if heReady,!appBusy,!thinking,!speaking,let client=link,!client.isBusy {
            return WatchHeliumLease(client:client){}
        }
        return nil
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
    @Published var visionApp:NSRunningApplication? {didSet {syncWatch()}}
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
    var instantDesktopAction:((NSRunningApplication?,String,Helium.Decision) async throws ->String)?
    private(set) var instantSingleShot=false
    // Separate ACP sessions prevent an obsolete partial from delaying a correction.
    private var speculative:Helium?
    private var speculativeReady=false
    private var speculativeBusy=false
    private var speculativeToken=0
    // Dedicated, tool-free first-click predictions. Never promote this client
    // to the main model on barge-in or block the next-step model on it.
    private var clickClient:Helium?
    private var clickReady=false
    private var clickBusy=false
    private var clickToken=0
    private var nextUtteranceID=0
    private var nextBusyToken=0
    private var earlyPlanning=true
    // Only a front window, never a desktop fallback. No partial response has an execution path.
    @Published var earlyVision=UserDefaults.standard.object(forKey:"GroudigEarlyVision") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(earlyVision,forKey:"GroudigEarlyVision")
            if !earlyVision {resetDraft()}
            syncWatch()
        }
    }
    var previewWindow:((NSRunningApplication) async throws ->DesktopSnapshot)? {didSet {syncWatch()}}
    var prewarmApp:((URL) async -> Void)?
    private(set) var screenWatch:ScreenWatch?
    @Published var watchLabel=""
    var watchChanged:((Bool)->Void)?
    @Published var automaticWatch=UserDefaults.standard.object(forKey:"GroudigAutomaticWatch") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(automaticWatch,forKey:"GroudigAutomaticWatch")
            if automaticWatch {watchSuspended=false}
            watchChanged?(automaticWatch)
            syncWatch()
        }
    }
    private var watchSuspended=false
    var watchEnabled:Bool {screenWatch != nil}
    var canWatch:Bool {
        automaticWatch && !watchSuspended && micOn && route == .he && heReady && visionApp==nil &&
            earlyVision && privacyShieldEnabled && PrivacyShield.shared.enabled && previewWindow != nil
    }
    // The microphone, capture provider and ACP connection can finish in any order.
    // A reconnect must not restart a session that was explicitly stopped.
    func syncWatch(){
        guard canWatch != watchEnabled else {return}
        if canWatch {
            let watch=ScreenWatch(self)
            screenWatch=watch
            watchLabel="聆听 · 看屏"
            watch.start()
        } else {
            screenWatch?.stop();screenWatch=nil
            watchLabel=""
        }
    }
    func showObservation(){
        guard let watch=screenWatch,!appBusy else {return}
        Task { @MainActor [weak self] in
            let note=await watch.verifiedNote()
            guard let self,self.screenWatch===watch,!self.appBusy else {return}
            if let note {self.reply(note,speak:false)}
            else {self.showTask("暂无当前画面的描述",brief:true)}
        }
    }
    enum VisionDraftKind: Equatable {
        case compact(Int)
        case fullWindow
        var tag:String {
            switch self {
            case .compact(let id): return "compact:\(id)"
            case .fullWindow: return "full"
            }
        }
    }
    enum VisionDispatchAction: Equatable {
        case wait
        case sendCompact(Int)
        case sendFullWindow
        case replaceWithCompact(Int)
        case replaceWithFullWindow
    }
    struct VisionDispatchInput {
        let text:String
        let controls:[NextStepPlan.Control]
        let target:Int?
        let hasUtterance:Bool
        let stableFor:Double
        let silence:Double
        let elapsedSinceStart:Double
        let pendingClickElapsed:Double
        let canCompact:Bool
        let clickReady:Bool
        let clickAvailable:Bool
        let speculativeAvailable:Bool
        let requestCount:Int
        let activeKind:VisionDraftKind?
        let activeText:String
        let activeFinished:Bool
        let activeHasResult:Bool
    }
    struct DraftCommitStats: Equatable {
        let utteranceID:Int
        let earlyRequests:Int
        let resends:Int
        let source:String
    }
    private(set) var lastFirstClickStats:DraftCommitStats?
    private(set) var lastActionClock:ActionClock?
    private var pendingActionClock:ActionClock?
    private var instantState=InstantCommandState()
    private(set) var initialSnapshot:DesktopSnapshot?
    final class VisualDraft {
        let utteranceID:Int
        let app:NSRunningApplication
        let question:String?
        let started=now()
        var frame:DesktopSnapshot?
        var frameCapturedAt:Double?
        var text=""
        var capture:Task<Void,Never>?
        var request:Task<Void,Never>?
        var result:Helium.Outcome?
        var resultReceivedAt:Double?
        var finished=false
        var compactID:Int?
        var activeKind:VisionDraftKind?
        var activeRequestID=0
        var activeSentAt:Double?
        var pendingClickSince:Double?
        var requestCount=0
        var resendCount=0
        var invalidated=false
        var committed=false
        var followUp:NextStepPlan?
        var previewID:Int?
        var endpoint:EndpointHint?
        var pendingEndpoint:(endpoint:EndpointHint,text:String,end:Double,target:Int)?
        init(utteranceID:Int,_ app:NSRunningApplication,_ question:String?){
            self.utteranceID=utteranceID;self.app=app;self.question=question
        }
        @MainActor func beginRequest(kind:VisionDraftKind,text:String,at sentAt:Double=now())->Int {
            request?.cancel()
            activeRequestID+=1
            requestCount+=1
            self.text=text
            activeKind=kind
            if case .compact(let id)=kind {compactID=id} else {compactID=nil}
            activeSentAt=sentAt
            result=nil
            resultReceivedAt=nil
            finished=false
            return activeRequestID
        }
        @MainActor func applyResult(_ outcome:Helium.Outcome?,for requestID:Int)->Bool {
            guard !invalidated,activeRequestID==requestID else {return false}
            result=outcome
            resultReceivedAt=outcome != nil ? now() : nil
            return true
        }
        @MainActor func markFinished(for requestID:Int)->Bool {
            guard activeRequestID==requestID else {return false}
            finished=true
            return true
        }
        @MainActor func commitOnce()->Bool {
            guard !committed else {return false}
            committed=true
            return true
        }
        private func cancelPreview(){
            endpoint?.revoke()
            pendingEndpoint?.endpoint.revoke()
            pendingEndpoint=nil
            capture?.cancel()
            request?.cancel()
        }
        @MainActor func cancel(){
            activeRequestID+=1
            invalidated=true
            cancelPreview()
            request=nil
            result=nil
            resultReceivedAt=nil
            finished=false
            compactID=nil
            activeKind=nil
            activeSentAt=nil
            followUp?.cancel()
            followUp=nil
        }
        deinit {cancelPreview()}
    }
    private var visualDraft:VisualDraft?
    private var shortTurn:Int?
    private(set) var nextStepPlan:NextStepPlan?
    private var mayPlanAhead=false
    private var otherTranscript:String?

    func planAhead(in frame:DesktopSnapshot,words:String) {
        guard mayPlanAhead,nextStepPlan==nil else {return}
        forecast(in:frame,words:words,alternative:otherTranscript,draft:nil)
    }

    private func forecast(in frame:DesktopSnapshot,words:String,alternative:String?,draft:VisualDraft?) {
        guard earlyPlanning,earlyVision,autoExecute,
              !steeringPaused,!TeachCoach.shared.active,pendingQuestion==nil,
              !frame.isFullScreen,frame.windowID != nil,let app=frame.app,app.isActive,
              speculativeReady,let client=speculative,client !== link,
              PrivacyShield.shared.blockReason(app:app,windowTitle:frame.windowTitle)==nil else {return}
        let controls=frame.hits.map{($0.role,$0.label)}
        guard let request=NextStepPlan.request(words,alternative:alternative,controls:controls) else {return}
        let plan=NextStepPlan(frame:frame,order:request.order)
        // A spoken continuation stays private to this utterance until both
        // transcripts agree. It is never visible to the executor while speaking.
        if let draft {
            guard case .click(let id)=request.order.start,id==draft.compactID else {return}
            draft.followUp=plan
        } else {nextStepPlan=plan}
        plan.task=Task { @MainActor [weak self,weak plan,weak draft] in
            guard let self,let plan else {return}
            defer {if !plan.ready {plan.finish(nil)}}
            // A superseded speech preview may still be releasing the standby session.
            while self.speculativeBusy && now()-plan.started<1.5 && !Task.isCancelled {
                try? await Task.sleep(nanoseconds:20_000_000)
            }
            guard !Task.isCancelled,self.nextStepPlan===plan || draft?.followUp===plan,!self.speculativeBusy,
                  self.speculative===client,app.isActive,self.earlyVision,self.autoExecute,
                  PrivacyShield.shared.blockReason(app:app,windowTitle:frame.windowTitle)==nil else {return}
            self.nextBusyToken+=1
            let busyToken=self.nextBusyToken
            self.speculativeBusy=true
            self.speculativeToken=busyToken
            defer {
                if self.speculative===client && self.speculativeToken==busyToken {
                    self.speculativeBusy=false
                }
            }
            self.log("并行预判后续操作","arrow.triangle.branch")
            let outcome=try? await client.timedDecision(request.words,image:nil,points:frame.points,
                controls:frame.controlSummary,context:frame.appName,preview:true,afterControl:request.order.first,
                afterAction:request.order.start.name,
                alternative:request.alternative)
            guard !Task.isCancelled,self.nextStepPlan===plan || draft?.followUp===plan else {return}
            plan.finish(outcome?.decision)
            self.log(plan.valid ? "后续操作已预判，等待界面核对":"预判不确定，按新画面判断","viewfinder")
        }
    }

    // Decide only whether a window is relevant. He still chooses the action and the target.
    static func windowRequest(_ text:String)->Bool {
        guard !text.contains("[unk]") else {return false}
        let positive = text.range(
            of:#"^(?:嗯|请|麻烦你?|帮我|给我|你|能不能|可以|现在|小助手|groudig|please\s+)*(?:先)?(?:点击|点一下|点开|点按|轻点|双击|右击|右键|单击|选中|勾选|拖动|拖拽|滚动|(?:向|往|朝)[上下左右](?:滚|滑|翻)|滑动|悬停|把(?:鼠标|光标)(?:移到|移动到|放在)|把(?:这个|这|它|上面|下面).{0,10}(?:发给|发出去|发送|填进去|写进去|关掉|关闭)|输入|填入|键入|写进去|写一下|打字|发送|发出去|发给|回复|提交|关掉|关闭(?:这个|当前)?(?:弹窗|窗口|页面|标签)|做(?:一下)?(?:这个|这道)?(?:作业|题|编程题)|看看?(?:一下)?(?:当前|这个|这里|屏幕|页面|窗口|报错|错误|消息|作业|题目)|在哪里|在哪儿|哪里可以|哪儿可以|指给我看|教我(?:怎么)?(?:操作|点|找)|在(?:当前|这个|屏幕|窗口|[\p{Han}]{1,8}框[中里]?(?:输入|填入|键入|写))|click\b|scroll\b|drag\b|hover\b)"#,
            options:[.regularExpression,.caseInsensitive]
        ) != nil || text.range(
            of:#"(?:帮我(?:填|写|发|提交|回复|找一下|看一眼)|在哪里|在哪儿|哪里可以|哪儿可以|指给我看|教我(?:怎么)?(?:操作|点|找))"#,
            options:.regularExpression
        ) != nil
        guard positive else {return false}
        guard text.range(
            of:#"^(?:请|麻烦你?|帮我|给我|你|能不能|可以|现在|小助手|groudig)*(?:打开|启动|切到|切换到)(?![^，,。]*(?:这个|当前|屏幕|窗口|页面|弹窗|按钮|输入框|报错|作业|题目))"#,
            options:[.regularExpression,.caseInsensitive]
        ) == nil else {return false}
        guard text.range(
            of:#"^(?:请|麻烦你?|帮我|给我|你|能不能|可以|现在|小助手|groudig)*(?:搜索|搜一下|查一下|查查|查询|百度|谷歌)(?![^，,。]*(?:这个|当前|屏幕|窗口|页面|搜索框|输入框))"#,
            options:[.regularExpression,.caseInsensitive]
        ) == nil else {return false}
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

    // Local matching is only a visual suggestion. No actuator consumes its ID.
    static func previewTarget(_ text:String, controls:[(role:String,label:String)]) -> Int? {
        guard windowRequest(text),!text.contains("[unk]"),
              text.range(of:#"提交|发送|确定|确认|同意|允许|授权|发布|保存|退出|关闭|安装|重置|清除|购买|支付|\b(send|submit|post|save|confirm|allow|agree|buy|install|quit|close|reset)\b"#,options:[.regularExpression,.caseInsensitive]) == nil
        else {return nil}
        let labels=controls.map{$0.label}
        let unique=controls.indices.filter { i in
            let item=controls[i]
            return ["btn","radio","chk"].contains(item.role) && item.label.count>=2 &&
                text.localizedCaseInsensitiveContains(item.label) && sameButtonIntent(text,label:item.label,labels:labels)
        }
        return unique.count==1 ? unique[0]:nil
    }

    private func withdrawPreview(_ plan:VisualDraft) {
        plan.endpoint?.revoke()
        plan.pendingEndpoint?.endpoint.revoke()
        plan.pendingEndpoint=nil
        if plan.previewID != nil {
            ActionPointer.desktop.endPreview()
            plan.previewID=nil
        }
    }

    private func updatePreview(_ sample:Sample,plan:VisualDraft,frame:DesktopSnapshot,target:Int?) {
        guard autoExecute,!plan.invalidated,plan.question==nil,pendingQuestion==nil,
              sample.snr>=3.6,sample.speechTime>=0.30,!frame.isFullScreen,frame.windowID != nil else {
            withdrawPreview(plan);return
        }
        guard let id=target else {
            // During a brief ASR rewrite keep the drawing still, but revoke
            // short-pause permission immediately. A correction clears both.
            plan.endpoint?.revoke()
            plan.pendingEndpoint?.endpoint.revoke()
            plan.pendingEndpoint=nil
            if sample.stableFor>=0.18 || Self.hasCorrection(sample.free) {withdrawPreview(plan)}
            return
        }
        if let result=plan.result {
            guard case .click(let ids,let xy,false,1,let mods,_)=result.decision,
                  ids==[id],xy.isEmpty,mods.isEmpty else {withdrawPreview(plan);return}
        }
        let hit=frame.hits[id]
        if plan.previewID != id && sample.stableFor>=0.08 {
            plan.previewID=id
            if ActionPointer.desktop.enabled {
                log("预览目标位置，等待 He 核对","cursorarrow")
                ActionPointer.desktop.preview(at:hit.cocoaCenter)
            }
        }
        guard sample.silence>=0.10,let end=sample.lastSpeech else {
            plan.pendingEndpoint=nil
            return
        }
        if plan.result != nil {
            guard plan.compactID==id || Self.sameButtonIntent(plan.text,label:hit.label,labels:frame.hits.map(\.label)) else {return}
            plan.pendingEndpoint=nil
            plan.endpoint=sample.endpoint
            sample.endpoint.allow(sample.free,through:end)
        } else if plan.compactID==id {
            plan.pendingEndpoint=(sample.endpoint,sample.free,end,id)
        } else {
            plan.pendingEndpoint=nil
        }
    }

    static func isLikelyClickPendingTarget(_ text:String,controls:[NextStepPlan.Control],target:Int?)->Bool {
        guard target==nil,!hasCorrection(text),!text.contains("[unk]") else {return false}
        if controls.contains(where:{$0.label.count>=2 && text.localizedCaseInsensitiveContains($0.label)}) {return false}
        guard text.range(of:#"然后|接着|随后|之后|最后|再|滚动|滑动|翻|悬停|移到|移动到|放在|输入|填入|键入|拖动|拖拽|右键|右击|双击|看看|查看"#,options:.regularExpression)==nil else {
            return false
        }
        return text.range(of:#"^(?:嗯|请|麻烦你?|帮我|给我|你|能不能|可以|现在|小助手|groudig|please\s+)*(?:先)?(?:点击|点一下|点开|点按|轻点|单击|选中|勾选|click\b)"#,options:[.regularExpression,.caseInsensitive]) != nil
    }

    static func decideVisionDispatch(_ input:VisionDispatchInput)->VisionDispatchAction {
        guard input.elapsedSinceStart<5,
              !hasCorrection(input.text),
              SafetyGuard.riskReason(action:"click",detail:input.text)==nil else {return .wait}
        let named=input.controls.contains{$0.label.count>=2 && input.text.localizedCaseInsensitiveContains($0.label)}
        if input.requestCount==0 {
            if let target=input.target {
                if input.canCompact {
                    if input.clickAvailable {return .sendCompact(target)}
                    if input.speculativeAvailable && (input.silence>=0.20 || input.stableFor>=0.26) {
                        return .sendFullWindow
                    }
                    return .wait
                }
                return input.speculativeAvailable ? .sendFullWindow:.wait
            }
            if isLikelyClickPendingTarget(input.text,controls:input.controls,target:nil) {
                let settled=input.silence>=0.24 || input.stableFor>=0.55
                let longNonControl=input.text.count>=12 && input.pendingClickElapsed>=0.55 && input.stableFor>=0.14
                guard input.text.count>=5 && (settled || longNonControl),input.speculativeAvailable else {return .wait}
                return .sendFullWindow
            }
            guard named || (input.hasUtterance && input.text.count>=5) || input.text.count>=10 else {return .wait}
            return input.speculativeAvailable ? .sendFullWindow:.wait
        }
        guard input.requestCount==1 else {return .wait}
        if let target=input.target,input.canCompact {
            switch input.activeKind {
            case .fullWindow:
                let matchedSameTarget=NextStepPlan.firstClick(input.activeText,controls:input.controls)==target
                let stale = !matchedSameTarget || (input.activeFinished && !input.activeHasResult)
                if stale && input.clickAvailable {return .replaceWithCompact(target)}
            case .compact(let oldID):
                if oldID != target && input.clickReady && input.stableFor>=0.08 {
                    return .replaceWithCompact(target)
                }
            case nil:
                break
            }
        }
        if input.activeKind == .fullWindow,input.target==nil,
           input.activeFinished,!input.activeHasResult,
           input.text.count>=input.activeText.count+3,
           input.stableFor>=0.16,input.speculativeAvailable {
            return .replaceWithFullWindow
        }
        return .wait
    }

    static func visionWaitBudget(sentAt:Double,isCompact:Bool,at currentTime:Double)->Double {
        let elapsed=max(0,currentTime-sentAt)
        let totalBudget=isCompact ? 4.5:3.5
        let maxWait=isCompact ? 1.8:1.3
        let minWait=isCompact ? 0.35:0.20
        if elapsed>=totalBudget {return minWait}
        return min(maxWait,max(minWait,totalBudget-elapsed))
    }

    nonisolated static func hasCorrection(_ text:String)->Bool {
        let normalized=text.replacingOccurrences(of:"’",with:"'").replacingOccurrences(of:"‘",with:"'")
        return normalized.range(of:#"不|别|勿|取消|停止|改为|等一下|先等等|撤销|暂停|算了|\b(no|not|never|stop|cancel|instead|don't|dont|do\s+not)\b"#,options:[.regularExpression,.caseInsensitive]) != nil
    }

    // Only a uniquely identified AX button may tolerate a change away from its
    // target. Pointer coordinates, scrolls and ambiguous actions require exact frames.
    static func stableTarget(before:CGImage,after:CGImage,point:CGPoint,allowOutsideChange:Bool=false)->Bool {
        guard before.width==after.width,before.height==after.height,
              let a=FrameMonitor.fingerprint(of:before),let b=FrameMonitor.fingerprint(of:after),
              allowOutsideChange || FrameMonitor.diffScore(from:a,to:b)<0.06 else {return false}
        let area=CGRect(x:point.x-65,y:point.y-65,width:130,height:130)
        guard FrameMonitor.regionDiffScore(from:a,to:b,normRect:area)<0.008 else {return false}
        let rect=CGRect(x:area.minX*CGFloat(before.width)/1000,y:area.minY*CGFloat(before.height)/1000,
                        width:area.width*CGFloat(before.width)/1000,height:area.height*CGFloat(before.height)/1000)
            .integral.intersection(CGRect(x:0,y:0,width:before.width,height:before.height))
        guard !rect.isEmpty,let old=before.cropping(to:rect),let new=after.cropping(to:rect),
              let left=FrameMonitor.fingerprint(of:old),let right=FrameMonitor.fingerprint(of:new) else {return false}
        return !FrameMonitor.isMeaningfulChange(from:left,to:right,threshold:0.004)
    }

    private func prepareVision(_ sample:Sample) {
        guard let capture=previewWindow,let front=NSWorkspace.shared.frontmostApplication,
              front.processIdentifier != ProcessInfo.processInfo.processIdentifier else {return}
        if visualDraft==nil {
            nextUtteranceID+=1
            let plan=VisualDraft(utteranceID:nextUtteranceID,front,pendingQuestion)
            visualDraft=plan
            plan.capture=Task { @MainActor [weak self,weak plan] in
                guard let frame=try? await capture(front),!Task.isCancelled,let self,let plan,
                      !plan.invalidated,self.visualDraft===plan else {return}
                plan.frame=frame
                plan.frameCapturedAt=now()
                self.log("语音中已预取前台窗口","camera.viewfinder")
            }
        }
        guard let plan=visualDraft,!plan.invalidated,let snap=plan.frame else {return}
        guard plan.app.processIdentifier==front.processIdentifier,now()-plan.started<8,
              PrivacyShield.shared.blockReason(app:front,windowTitle:snap.windowTitle)==nil else {
            withdrawPreview(plan)
            if plan.app.processIdentifier != front.processIdentifier ||
               PrivacyShield.shared.blockReason(app:front,windowTitle:snap.windowTitle) != nil {
                plan.cancel()
            }
            return
        }
        let text=sample.free
        let controls=snap.hits.map{($0.role,$0.label)}
        let target=NextStepPlan.firstClick(text,controls:controls)
        updatePreview(sample,plan:plan,frame:snap,target:target)
        if let id=plan.compactID,id==target,plan.request?.isCancelled==false,
           plan.followUp==nil,sample.stableFor>=0.08,text.count>plan.text.count,
           sample.silence>=0.10 || text.range(of:#"输入|填入|键入"#,options:.regularExpression)==nil {
            forecast(in:snap,words:text,alternative:nil,draft:plan)
        }
        let pendingClick=Self.isLikelyClickPendingTarget(text,controls:controls,target:target)
        if pendingClick {
            if plan.pendingClickSince==nil {plan.pendingClickSince=now()}
        } else {
            plan.pendingClickSince=nil
        }
        let canCompact=autoExecute && plan.question==nil && pendingQuestion==nil && !snap.isFullScreen && snap.windowID != nil
        let dispatch=Self.decideVisionDispatch(VisionDispatchInput(
            text:text,
            controls:controls,
            target:target,
            hasUtterance:!sample.utterance.isEmpty,
            stableFor:sample.stableFor,
            silence:sample.silence,
            elapsedSinceStart:now()-plan.started,
            pendingClickElapsed:plan.pendingClickSince.map{now()-$0} ?? 0,
            canCompact:canCompact,
            clickReady:clickReady && clickClient != nil,
            clickAvailable:clickReady && !clickBusy && clickClient != nil,
            speculativeAvailable:speculativeReady && !speculativeBusy && speculative != nil,
            requestCount:plan.requestCount,
            activeKind:plan.activeKind,
            activeText:plan.text,
            activeFinished:plan.finished,
            activeHasResult:plan.result != nil
        ))
        let kind:VisionDraftKind
        let client:Helium
        let replacing:Bool
        switch dispatch {
        case .wait:
            return
        case .sendCompact(let id):
            guard let fast=clickClient else {return}
            kind = .compact(id);client=fast;replacing=false
        case .replaceWithCompact(let id):
            guard let fast=clickClient else {return}
            kind = .compact(id);client=fast;replacing=true
        case .sendFullWindow:
            guard let early=speculative else {return}
            kind = .fullWindow;client=early;replacing=false
        case .replaceWithFullWindow:
            guard let early=speculative else {return}
            kind = .fullWindow;client=early;replacing=true
        }
        let compact:Bool
        if case .compact=kind {compact=true} else {compact=false}
        if replacing {
            plan.followUp?.cancel();plan.followUp=nil
            if compact,case .compact(let newID)=kind,plan.previewID != newID {withdrawPreview(plan)}
        }
        let sentAt=now()
        let reqID=plan.beginRequest(kind:kind,text:text,at:sentAt)
        nextBusyToken+=1
        let busyToken=nextBusyToken
        if compact {
            clickBusy=true;clickToken=busyToken
            log(replacing ? "目标明确，替换过时预判为首击精简请求":"流式语音与控件列表已送入 He 预判首击","paperplane")
        } else {
            speculativeBusy=true;speculativeToken=busyToken
            log(replacing ? "更新流式语义，替换过时窗口预判":"流式语音与窗口同时送入 He","paperplane")
        }
        let hint=sample.audioHint(for:listeningRange)
        let question=plan.question
        let utteranceID=plan.utteranceID
        plan.request=Task { @MainActor [weak self,weak plan] in
            defer {
                if let plan { _ = plan.markFinished(for:reqID) }
                if self?.speculative===client && self?.speculativeToken==busyToken {self?.speculativeBusy=false}
                if self?.clickClient===client && self?.clickToken==busyToken {self?.clickBusy=false}
            }
            guard !Task.isCancelled,let self,let plan,!plan.invalidated,
                  plan.utteranceID==utteranceID,plan.activeRequestID==reqID,
                  NSWorkspace.shared.frontmostApplication?.processIdentifier==front.processIdentifier else {return}
            let observed=compact ? nil:self.screenWatch?.note(for:snap)
            let result=try? await client.timedDecision(text,image:compact ? nil:snap.imageData,mimeType:snap.mimeType,
                points:snap.points,controls:snap.controlSummary,context:snap.appName,priorControl:compact ? nil:self.priorControl(snap,words:text),
                observedUI:observed,audioHint:hint,
                pendingQuestion:question,preview:true)
            guard !Task.isCancelled,!plan.invalidated,plan.utteranceID==utteranceID,plan.activeRequestID==reqID else {return}
            if compact {
                guard let id=plan.compactID,let result,
                      case .click(let ids,let xy,false,1,let mods,_)=result.decision,
                      ids==[id],xy.isEmpty,mods.isEmpty else {
                    self.withdrawPreview(plan)
                    return
                }
                guard plan.applyResult(result,for:reqID) else {return}
                if self.visualDraft===plan,let pending=plan.pendingEndpoint,pending.target==id {
                    plan.pendingEndpoint=nil
                    plan.endpoint=pending.endpoint
                    pending.endpoint.allow(pending.text,through:pending.end)
                }
                return
            }
            guard plan.applyResult(result,for:reqID) else {return}
            if let result,case .click(let ids,_,_,_,_,_)=result.decision,
               let id=plan.previewID,ids != [id] {self.withdrawPreview(plan)}
        }
    }

    func validateReusableResult(
        plan:VisualDraft,
        old:DesktopSnapshot,
        fresh:DesktopSnapshot,
        result:Helium.Outcome,
        words:String,
        alternative:String?
    )->(decision:Helium.Decision,stableRegion:Bool)? {
        guard !plan.invalidated,
              old.cgRect==fresh.cgRect,old.windowTitle==fresh.windowTitle,old.points==fresh.points,
              old.controlSummary==fresh.controlSummary else {return nil}
        let utterances=[words,alternative ?? words]
        let identical=old.imageData==fresh.imageData
        let sameRequest=utterances.allSatisfy{Self.requestKey($0)==Self.requestKey(plan.text)}
        switch result.decision {
        case .click(let ids,let coords,false,1,let mods,_) where mods.isEmpty && coords.isEmpty && ids.count==1 && fresh.hits.indices.contains(ids[0]):
            let hit=fresh.hits[ids[0]]
            let labels=fresh.hits.map(\.label)
            let id=ids[0]
            let sameTarget:Bool
            if let expected=plan.compactID {
                sameTarget=autoExecute && expected==id && NextStepPlan.sameWindow(old,fresh) &&
                    old.hits.indices.contains(id) && CFEqual(old.hits[id].node,hit.node) &&
                    old.hits[id].cgCenter==hit.cgCenter &&
                    NextStepPlan.firstClick(words,alternative:alternative,controls:fresh.hits.map{($0.role,$0.label)})==id
            } else {
                sameTarget=["btn","radio","chk"].contains(hit.role) &&
                    ([plan.text]+utterances).allSatisfy{Self.sameButtonIntent($0,label:hit.label,labels:labels)}
            }
            let stableRegion = !identical && sameTarget && old.hits.indices.contains(id) &&
                CFEqual(old.hits[id].node,hit.node) && fresh.points.indices.contains(id) &&
                fresh.points[id].count>=3 && (plan.compactID==id || Self.previewTarget(words,controls:fresh.hits.map{($0.role,$0.label)})==id) &&
                Self.stableTarget(before:old.cgImage,after:fresh.cgImage,point:CGPoint(x:fresh.points[id][1],y:fresh.points[id][2]))
            let reusable=(identical || stableRegion) && ((plan.compactID==nil && sameRequest) || sameTarget) &&
                SafetyGuard.riskReason(action:"click",detail:words+hit.label)==nil
            if !reusable || plan.previewID != id {withdrawPreview(plan)}
            return reusable ? (result.decision,stableRegion):nil
        case .hover,.scroll:
            withdrawPreview(plan)
            return identical && sameRequest ? (result.decision,false):nil
        default:
            return nil
        }
    }

    private func recordFirstClickCommit(_ plan:VisualDraft?,source:String) {
        lastFirstClickStats=DraftCommitStats(
            utteranceID:plan?.utteranceID ?? 0,
            earlyRequests:plan?.requestCount ?? 0,
            resends:plan?.resendCount ?? 0,
            source:source
        )
    }

    private static func isActuatorDecision(_ decision:Helium.Decision)->Bool {
        switch decision {
        case .open,.screen,.click,.hover,.type,.hotkey,.menubar,.scroll,.drag,.zoom,.annotate,.teach,.wait:
            return true
        default:
            return false
        }
    }

    private static func activeWindowTitle(for app:NSRunningApplication)->String {
        guard !app.isTerminated else {return ""}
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

    private func stageActionClock(
        turn:Int,
        command:String,
        source:ActionClock.Source,
        earlyRequests:Int,
        resends:Int,
        frameAt:Double?,
        requestAt:Double?,
        decisionDoneAt:Double?
    ) {
        pendingActionClock=ActionClock(
            turn:turn,
            command:command,
            source:source,
            earlyRequests:earlyRequests,
            resends:resends,
            frameAt:frameAt,
            requestAt:requestAt,
            decisionDoneAt:decisionDoneAt
        )
    }

    private func firstVisualDecision(_ he:Helium,app:NSRunningApplication,words:String,alternative:String?,
                                     hint:String?,plan:VisualDraft?) async throws ->Helium.Decision? {
        guard let capture=previewWindow else {return nil}
        watchInput(in:app)
        let pid=app.processIdentifier
        if let plan,plan.app.processIdentifier != pid {throw Problem("前台应用已切换，请重新说明目标。")}
        let utterances=[words,alternative ?? words]
        let canReuse=plan.map { draft in
            guard !draft.invalidated,draft.request != nil,draft.question==pendingQuestion,now()-draft.started<8,
                  let frame=draft.frame else {return false}
            if let id=draft.compactID {
                return autoExecute && pendingQuestion==nil &&
                    NextStepPlan.firstClick(words,alternative:alternative,controls:frame.hits.map{($0.role,$0.label)})==id
            }
            let labels=frame.hits.map(\.label)
            let all=[draft.text]+utterances
            return all.allSatisfy{Self.requestKey($0)==Self.requestKey(words)} ||
                Set(labels.filter{$0.count>=2 && draft.text.localizedCaseInsensitiveContains($0)}).contains { label in
                    all.allSatisfy{Self.sameButtonIntent($0,label:label,labels:labels)}
                }
        } ?? false
        if canReuse,let plan {
            if let frame=plan.frame,plan.compactID != nil {planAhead(in:frame,words:words)}
            if !plan.finished {
                let sentAt=plan.activeSentAt ?? plan.started
                let waitStart=now()
                let waitBudget=Self.visionWaitBudget(sentAt:sentAt,isCompact:plan.compactID != nil,at:waitStart)
                let limit=waitStart+waitBudget
                while !plan.finished && !plan.invalidated && now()<limit {
                    try await Task.sleep(nanoseconds:15_000_000)
                }
                _ = (waitBudget, now()-waitStart, now()-sentAt)
            }
        }
        try Task.checkCancellation()
        guard earlyVision,NSWorkspace.shared.frontmostApplication?.processIdentifier==pid else {throw Problem("前台应用已切换或预判已关闭。")}
        let fresh=try await capture(app)
        let freshCapturedAt=now()
        try Task.checkCancellation()
        if let previous=plan?.frame,previous.windowID != fresh.windowID {throw Problem("前台窗口已切换，请重新说明目标。")}
        if canReuse,let plan,let old=plan.frame,let result=plan.result,
           let validated=validateReusableResult(plan:plan,old:old,fresh:fresh,result:result,words:words,alternative:alternative) {
            guard plan.commitOnce() else {throw CancellationError()}
            if validated.stableRegion {log("目标未变，忽略窗口其他区域的小幅更新","viewfinder")}
            log("终稿、控件与画面核对通过，复用视觉预判","checkmark.circle")
            recordFirstClickCommit(plan,source:"early")
            if Self.isActuatorDecision(validated.decision) {
                stageActionClock(
                    turn:sentenceCount,
                    command:words,
                    source:.early,
                    earlyRequests:plan.requestCount,
                    resends:plan.resendCount,
                    frameAt:plan.frameCapturedAt ?? plan.started,
                    requestAt:plan.activeSentAt ?? plan.started,
                    decisionDoneAt:plan.resultReceivedAt ?? now()
                )
            }
            initialSnapshot=fresh
            captionSeconds=result.seconds
            return validated.decision
        }
        let hadEarlyRequest=(plan?.requestCount ?? 0) > 0
        let keepEarly=canReuse && plan != nil && plan?.invalidated==false && plan?.finished==false && plan?.request != nil
        if let plan,!keepEarly {withdrawPreview(plan);plan.cancel()}
        planAhead(in:fresh,words:words)
        let tracker=WindowTracker()
        tracker.start(fresh)
        defer {tracker.stop()}
        if hadEarlyRequest {plan?.resendCount+=1}
        let fallbackSource=hadEarlyRequest ? "resend":"direct"
        log("完整指令与窗口一次送入 He","paperplane")
        if keepEarly,let plan,let old=plan.frame {
            let earlyReqID=plan.activeRequestID
            let fallbackRequestAt=now()
            var fallbackDecisionAt:Double?
            var fallbackDone=false
            var fallbackOutcome:Result<Helium.Decision,Error>?
            let fallback=Task { @MainActor [weak self,weak plan] in
                guard let self else {return}
                do {
                    let decision=try await self.decideDesktop(he,words:words,image:fresh.imageData,mimeType:fresh.mimeType,
                        points:fresh.points,controls:fresh.controlSummary,context:fresh.appName,observedUI:self.screenWatch?.note(for:fresh),
                        audioHint:hint,alternative:alternative,
                        priorControl:self.priorControl(fresh,words:words),
                        allowStream:{ !(plan?.committed ?? true) })
                    guard !(plan?.committed ?? true) else {throw CancellationError()}
                    fallbackDecisionAt=now()
                    fallbackOutcome = .success(decision)
                } catch {
                    fallbackOutcome = .failure(error)
                }
                fallbackDone=true
            }
            defer {
                fallback.cancel()
                if !plan.committed {
                    withdrawPreview(plan)
                    plan.cancel()
                }
            }
            var earlyChecked=false
            while !fallbackDone {
                try Task.checkCancellation()
                if !earlyChecked && plan.finished && plan.activeRequestID==earlyReqID {
                    earlyChecked=true
                    if !plan.invalidated,let lateResult=plan.result {
                        let latest=try await capture(app)
                        try Task.checkCancellation()
                        guard earlyVision,NSWorkspace.shared.frontmostApplication?.processIdentifier==pid else {
                            throw Problem("前台应用已切换或已关闭预判，已停止。")
                        }
                        if old.windowID != latest.windowID {throw Problem("前台窗口已切换，请重新说明目标。")}
                        if !fallbackDone,
                           let validated=validateReusableResult(plan:plan,old:old,fresh:latest,result:lateResult,words:words,alternative:alternative),
                           plan.commitOnce() {
                            fallback.cancel()
                            if validated.stableRegion {log("目标未变，忽略窗口其他区域的小幅更新","viewfinder")}
                            log("迟到视觉预判通过核对，复用视觉预判","checkmark.circle")
                            recordFirstClickCommit(plan,source:"late")
                            if Self.isActuatorDecision(validated.decision) {
                                stageActionClock(
                                    turn:sentenceCount,
                                    command:words,
                                    source:.late,
                                    earlyRequests:plan.requestCount,
                                    resends:plan.resendCount,
                                    frameAt:plan.frameCapturedAt ?? plan.started,
                                    requestAt:plan.activeSentAt ?? plan.started,
                                    decisionDoneAt:plan.resultReceivedAt ?? now()
                                )
                            }
                            initialSnapshot=latest
                            captionSeconds=lateResult.seconds
                            return validated.decision
                        }
                    }
                    withdrawPreview(plan)
                    plan.cancel()
                }
                try await Task.sleep(nanoseconds:15_000_000)
            }
            _ = await fallback.value
            try Task.checkCancellation()
            guard plan.commitOnce() else {throw CancellationError()}
            withdrawPreview(plan)
            plan.cancel()
            guard let fallbackOutcome else {throw CancellationError()}
            let decision=try fallbackOutcome.get()
            guard earlyVision,NSWorkspace.shared.frontmostApplication?.processIdentifier==pid else {throw Problem("前台应用已切换或已关闭预判，已停止。")}
            switch decision {
            case .click,.type,.hover,.drag,.scroll,.hotkey,.menubar:
                if try await tracker.changed(fresh,near:nil) {return .screen(full:false)}
            default:break
            }
            recordFirstClickCommit(plan,source:fallbackSource)
            if Self.isActuatorDecision(decision) {
                stageActionClock(
                    turn:sentenceCount,
                    command:words,
                    source:hadEarlyRequest ? .resend : .direct,
                    earlyRequests:plan.requestCount,
                    resends:plan.resendCount,
                    frameAt:freshCapturedAt,
                    requestAt:fallbackRequestAt,
                    decisionDoneAt:fallbackDecisionAt ?? now()
                )
            }
            initialSnapshot=fresh
            return decision
        }
        let directRequestAt=now()
        let decision=try await decideDesktop(he,words:words,image:fresh.imageData,mimeType:fresh.mimeType,
            points:fresh.points,controls:fresh.controlSummary,context:fresh.appName,observedUI:screenWatch?.note(for:fresh),
            audioHint:hint,alternative:alternative,
            priorControl:priorControl(fresh,words:words))
        let directDecisionAt=now()
        try Task.checkCancellation()
        guard earlyVision,NSWorkspace.shared.frontmostApplication?.processIdentifier==pid else {throw Problem("前台应用已切换或已关闭预判，已停止。")}
        if let plan {guard plan.commitOnce() else {throw CancellationError()}}
        switch decision {
        case .click,.type,.hover,.drag,.scroll,.hotkey,.menubar:
            if try await tracker.changed(fresh,near:nil) {return .screen(full:false)}
        default:break
        }
        recordFirstClickCommit(plan,source:fallbackSource)
        if Self.isActuatorDecision(decision) {
            stageActionClock(
                turn:sentenceCount,
                command:words,
                source:hadEarlyRequest ? .resend : .direct,
                earlyRequests:plan?.requestCount ?? 0,
                resends:plan?.resendCount ?? 0,
                frameAt:freshCapturedAt,
                requestAt:directRequestAt,
                decisionDoneAt:directDecisionAt
            )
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
        let request:Task<(Helium.Outcome,String?)?,Never>
    }
    private func checkedPreview(_ draft:Draft) async ->Helium.Outcome? {
        guard let (outcome,note)=await draft.request.value else {return nil}
        if let note {
            // An observed summary may answer a question, never authorize an action.
            guard case .answer=outcome.decision,await screenWatch?.verifiedNote()==note else {return nil}
        }
        return outcome
    }
    private var draft:Draft?
    private var audioDraft:(end:Double,words:Task<String?,Never>)?
    private var prewarmedAppPath:String?
    private var prewarmTask:Task<Void,Never>?
    private func cancelPrewarm(){
        prewarmTask?.cancel()
        prewarmTask=nil
        prewarmedAppPath=nil
    }
    private func resetDraft(){
        cancelPrewarm()
        nextStepPlan?.cancel()
        if let plan=visualDraft {withdrawPreview(plan);plan.cancel();visualDraft=nil}
        ActionPointer.desktop.endPreview()
        draft?.request.cancel();draft=nil
        audioDraft?.words.cancel();audioDraft=nil
        if !appBusy && !thinking && !speaking {
            link?.refreshSessionIfNeeded()
            speculative?.refreshSessionIfNeeded()
        }
    }
    static func comparable(_ text:String)->String {
        text.trimmingCharacters(in:.whitespacesAndNewlines)
            .trimmingCharacters(in:CharacterSet(charactersIn:"。！!.,，")).lowercased()
    }
    // Bias the local recognizer with a small vocabulary, never with a proposed
    // transcript, a selected target or free-form window content.
    static func controlVocabulary(_ controls:[NextStepPlan.Control])->String? {
        let labels=Set(controls.compactMap { item -> String? in
            guard ["btn","radio","chk","tab","search","input"].contains(item.role),
                  item.label.range(of:#"^[\p{Han}A-Za-z]{2,10}$"#,options:.regularExpression) != nil,
                  SafetyGuard.riskReason(action:"click",detail:item.label)==nil else {return nil}
            return item.label
        })
        guard !labels.isEmpty,labels.count<=12 else {return nil}
        return "简体中文与英文混合的 macOS 语音操作，常见术语：点击、按钮、光标、输入框、滚动。界面词汇："+labels.sorted().joined(separator:"、")+"。"
    }

    private func prepareSpeech(_ sample:Sample){
        if let end=sample.lastSpeech,audioDraft?.end != end,!sample.utterance.isEmpty {
            let pcm=sample.utterance
            var prompt=WhisperModelCatalog.bilingualPrompt
            if let plan=visualDraft,plan.compactID != nil,let frame=plan.frame,plan.app.isActive,
               Self.windowRequest(sample.free),!Self.hasCorrection(sample.free),
               let vocabulary=Self.controlVocabulary(frame.hits.map{($0.role,$0.label)}) {
                prompt=vocabulary
            }
            let localPrompt=prompt
            audioDraft?.words.cancel()
            audioDraft=(end,Task.detached(priority:.userInitiated){try? WebSearch.recognize(pcm,prompt:localPrompt)})
        }
        let text=sample.free
        if earlyPlanning,earlyVision,autoExecute,executionMode.allowsActuation,micOn,
           !TeachCoach.shared.active,pendingQuestion==nil,!appBusy,!steeringPaused,visualDraft==nil,
           let match=EarlyAppPrewarmPolicy.extractAppCandidate(free:sample.free,fast:sample.fast,
               knownNames:ApplicationNames.knownDisplayNames(),snr:sample.snr,
               speechTime:sample.speechTime,audibleTime:sample.audible[listeningRange] ?? 0),
           let url=ApplicationNames.resolveInstalled(match.appName),
           let bundle=Bundle(url:url),bundle.bundleIdentifier != Bundle.main.bundleIdentifier,
           PrivacyShield.shared.blockReason(appName:match.appName,bundleID:bundle.bundleIdentifier ?? "",windowTitle:"")==nil {
            let targetPath=url.standardizedFileURL.path
            if prewarmedAppPath != targetPath {
                prewarmTask?.cancel()
                prewarmedAppPath=targetPath
                log("提前后台预热 · \(match.appName)","bolt.fill")
                prewarmTask=Task { @MainActor [weak self] in
                    guard let self,!Task.isCancelled,self.earlyPlanning,self.earlyVision,self.autoExecute,
                          self.executionMode.allowsActuation,!self.appBusy,!self.steeringPaused,
                          !TeachCoach.shared.active,self.pendingQuestion==nil,self.micOn,
                          self.prewarmedAppPath==targetPath else {return}
                    await self.prewarmApp?(url)
                }
            }
        } else if prewarmTask != nil {
            cancelPrewarm()
        }
        if earlyPlanning,earlyVision,previewWindow != nil,!TeachCoach.shared.active,
           sample.snr>=3.6,(sample.audible[listeningRange] ?? 0)>=sample.speechTime*0.24,
           Self.windowRequest(text) {
            draft?.request.cancel()
            draft=nil
            prepareVision(sample)
            return
        }
        if let plan=visualDraft {withdrawPreview(plan);return}
        // No text planning round for a clear request to operate a window.
        if Self.windowRequest(text) {return}
        guard earlyPlanning,speculativeReady,!speculativeBusy,let client=speculative,
              !text.contains("[unk]"),!Self.quietInput(text),
              !Self.isNonDirectedFiller(text,hasPendingQuestion:pendingQuestion != nil),
              sample.snr>=3.2,
              draft?.text != text,
              text.count>=4 else {return}
        let question=pendingQuestion
        let hint=sample.audioHint(for:listeningRange)
        let replyAge:Int? = lastAssistantReplyAt.flatMap {
            let delta=Int((now()-$0).rounded())
            return (delta<=90 || pendingQuestion != nil) ? max(0,delta) : nil
        }
        let recentReply:String? = replyAge != nil ? lastAssistantReplyText.map{String($0.prefix(90))} : nil
        nextBusyToken+=1
        let busyToken=nextBusyToken
        speculativeBusy=true
        speculativeToken=busyToken
        let request=Task { @MainActor [weak self] () ->(Helium.Outcome,String?)? in
            defer {if self?.speculative === client && self?.speculativeToken==busyToken {self?.speculativeBusy=false}}
            let note=await self?.screenWatch?.verifiedNote()
            guard !Task.isCancelled,let result=try? await client.timedDecision(text,image:nil,points:[],observedUI:note,
                audioHint:hint,lastReplyAge:replyAge,lastReply:recentReply,pendingQuestion:question,preview:true) else {return nil}
            return (result,note)
        }
        draft=Draft(text:text,question:question,request:request)
        log("流式转写提前送入 He","paperplane")
    }
    private static func isStopPhrase(_ text:String)->Bool {
        let clean=comparable(text)
        return ["停","停止","停下","停下来","别动","别点了","算了","取消","不用了","中止","stop"].contains(clean)
    }
    static func shouldPauseForVoiceInterrupt(
        text:String,
        snr:Double,
        speechTime:Double,
        audibleTime:Double
    )->Bool {
        let clean=comparable(text)
        guard !clean.isEmpty,!text.contains("[unk]"),!quietInput(clean) else {return false}
        if isStopPhrase(clean) {
            return snr>=4.2 && speechTime>=0.14 && audibleTime>=0.08
        }
        guard !isNonDirectedFiller(clean,hasPendingQuestion:false) else {return false}
        return clean.count>=3
            && snr>=5.2
            && speechTime>=0.28
            && audibleTime>=max(0.18,speechTime*0.35)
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
        speculativeReady=false;speculativeBusy=false;speculativeToken=0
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
            self.reply("已暂停操作。说“继续”后，我会重新查看窗口。",confirmation:true,speak:false)
        }
    }

    @discardableResult
    func pauseForSteering(reason:String="正在听你插话…",userTookOver:Bool=false)->Bool {
        stopOutcomeWatch()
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
        nextStepPlan?.cancel()
        nextStepPlan=nil
        initialSnapshot=nil
        pendingActionClock=nil
        instantSingleShot=false
        mayPlanAhead=false
        otherTranscript=nil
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
        pressing?.cancel();pressing=nil
        appBusy=false
        GlobalHotkeys.shared.setAutomating(false)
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
        stopOutcomeWatch()
        watchSuspended=true;syncWatch()
        stopResearch()
        VoiceSpeaker.shared.stop()
        if TeachCoach.shared.active {TeachCoach.shared.stop(reason:reason)}
        ScreenAnnotator.shared.clearAnnotations()
        ScreenAnnotator.shared.clearDragTrail()
        ScreenAnnotator.shared.clearTargetHalos()
        WindowFrameCache.shared.invalidate(reason:"emergencyStop")
        GlobalHotkeys.shared.setAutomating(false)
        resetDraft()
        instantState.clear()
        pendingActionClock=nil
        instantSingleShot=false
        initialSnapshot=nil
        mayPlanAhead=false
        otherTranscript=nil
        lastCaptionTone = .normal
        lastCaptionActions = []
        pendingQuestion=nil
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
        stopOutcomeWatch()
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
        cancelPrewarm()
        stopOutcomeWatch()
        initialSnapshot=nil
        pendingActionClock=nil
        instantSingleShot=false
        lastCaptionTone = .normal
        lastCaptionActions = []
        nextStepPlan?.cancel()
        nextStepPlan=nil
        mayPlanAhead=steering==nil && seededProgress.isEmpty && directDecision==nil
        otherTranscript=alternative
        if let visual,let staged=visual.followUp {
            let controls=staged.frame.hits.map{($0.role,$0.label)}
            if mayPlanAhead,earlyPlanning,earlyVision,autoExecute,now()-staged.started<6,
               NextStepPlan.firstClick(words,alternative:alternative,controls:controls)==visual.compactID,
               NextStepPlan.order(words,controls:controls)==staged.order {
                nextStepPlan=staged
            } else {staged.cancel()}
            visual.followUp=nil
        }
        defer {
            visual?.cancel()
            candidate?.request.cancel()
            if turn==id && sentenceCount==number {
                initialSnapshot=nil
                pendingActionClock=nil
                instantSingleShot=false
                mayPlanAhead=false
                otherTranscript=nil
                nextStepPlan?.cancel()
                nextStepPlan=nil
            }
        }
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
                self.link?.refreshSessionIfNeeded()
                self.speculative?.refreshSessionIfNeeded()
            }
        }
        guard self.turn==id,(self.micOn || allowWhenMicOff),!Task.isCancelled else {return}
        self.streamNumber=nil;self.captionSeconds=nil
        self.heFirst=nil
        self.transcript=displayWords
        self.status=steering != nil ? "正在按插话纠偏…" : "He 正在判断"
        self.showTask(self.connecting ? "正在连接 He" : (steering != nil ? "正在转向处理" : "正在思考"))
        do {
            let canRunInstant = directDecision==nil && steering==nil && seededProgress.isEmpty &&
                !TeachCoach.shared.active && pendingQuestion==nil && autoExecute && executionMode.allowsActuation &&
                (self.instantDesktopAction != nil || self.desktopAction != nil)
            if canRunInstant,
               let app,!app.isTerminated,app.processIdentifier != getpid(),
               let instant=InstantCommands.match(
                   words,
                   alternative:alternative,
                   bundleID:app.bundleIdentifier,
                   state:instantState,
                   at:now()
               ) {
                let instantAt=now()
                if let visual {withdrawPreview(visual);visual.cancel()}
                candidate?.request.cancel()
                if let blocked=PrivacyShield.shared.blockReason(app:app,windowTitle:Self.activeWindowTitle(for:app)) {
                    WindowFrameCache.shared.invalidate(reason:"privacy")
                    self.log("隐私保护已拦截本地直达操作","lock.shield.fill")
                    self.status=blocked
                    self.reply(blocked)
                    return
                }
                if let capture=self.previewWindow {
                    do {
                        let snap=try await capture(app)
                        try Task.checkCancellation()
                        guard self.turn==id else {return}
                        if let blocked=PrivacyShield.shared.blockReason(app:snap.app ?? app,windowTitle:snap.windowTitle) {
                            WindowFrameCache.shared.invalidate(reason:"privacy")
                            self.log("隐私保护已拦截敏感窗口","lock.shield.fill")
                            self.status=blocked
                            self.reply(blocked)
                            return
                        }
                        self.initialSnapshot=snap
                    } catch is CancellationError {
                        return
                    } catch {
                        // Fail closed on any privacy/security block; allow fullscreen or non-privacy preview miss to fall back.
                        if let blocked=PrivacyShield.shared.blockReason(app:app,windowTitle:Self.activeWindowTitle(for:app)) {
                            WindowFrameCache.shared.invalidate(reason:"privacy")
                            self.log("隐私保护已拦截本地直达操作","lock.shield.fill")
                            self.status=blocked
                            self.reply(blocked)
                            return
                        }
                        let msg=error.localizedDescription
                        let isFullscreenFallback = msg.contains("全屏") || msg.contains("窗口已切换或受隐私保护")
                        if !isFullscreenFallback && (msg.contains("隐私") || msg.contains("密码") || msg.contains("安全")) {
                            throw error
                        }
                        self.initialSnapshot=nil
                    }
                }
                self.activeTaskOnScreen=true
                self.instantSingleShot=true
                self.log("本地直达 · "+instant.label,"bolt.fill")
                self.stageActionClock(
                    turn:number,
                    command:words,
                    source:.instant,
                    earlyRequests:0,
                    resends:0,
                    frameAt:instantAt,
                    requestAt:nil,
                    decisionDoneAt:now()
                )
                if var clock=self.pendingActionClock {
                    clock.markDispatched()
                    self.pendingActionClock=clock
                }
                let result:String
                if let instantAction=self.instantDesktopAction {
                    result=try await instantAction(app,words,instant.decision)
                } else if let action=self.desktopAction {
                    let runner=self.link ?? Helium()
                    result=try await action(app,words,runner,instant.decision)
                } else {
                    throw Problem("没有可用的操作窗口")
                }
                if var clock=self.pendingActionClock {
                    clock.markAppResponse()
                    self.pendingActionClock=clock
                }
                guard self.turn==id,!Task.isCancelled else {return}
                if result != "未执行" {
                    self.instantState.record(instant,at:now(),bundleID:app.bundleIdentifier)
                }
                self.status=result
                if result != "未执行" {self.reply(result)}
                self.log(result,"sparkles")
                if var clock=self.pendingActionClock {
                    self.pendingActionClock=nil
                    clock.markFeedback()
                    self.lastActionClock=clock
                    ActionClockLog.shared.record(clock)
                }
                return
            }

            if canRunInstant,
               let instantAction=self.instantDesktopAction,
               let app,!app.isTerminated,app.processIdentifier != getpid(),
               InterfaceMemory.shared.enabled,
               !InterfaceMemory.shared.routes.isEmpty,
               InterfaceMemory.isJITEligiblePhrase(words),
               PrivacyShield.shared.blockReason(app:app,windowTitle:Self.activeWindowTitle(for:app)) == nil {
                var jitSnap:DesktopSnapshot?=nil
                if let frame=visual?.frame,
                   frame.app?.processIdentifier == app.processIdentifier,
                   !frame.isFullScreen,
                   PrivacyShield.shared.blockReason(app:frame.app ?? app,windowTitle:frame.windowTitle) == nil {
                    jitSnap=frame
                } else if let capture=self.previewWindow {
                    do {
                        let captured=try await capture(app)
                        try Task.checkCancellation()
                        guard self.turn==id else {return}
                        if PrivacyShield.shared.blockReason(app:captured.app ?? app,windowTitle:captured.windowTitle) == nil,
                           !captured.isFullScreen {
                            jitSnap=captured
                        }
                    } catch is CancellationError {
                        return
                    } catch {
                        let msg=error.localizedDescription
                        if msg.contains("隐私保护") || msg.contains("密码") || msg.contains("安全") {
                            WindowFrameCache.shared.invalidate(reason:"privacy")
                            throw error
                        }
                        jitSnap=nil
                    }
                }
                if let snap=jitSnap,
                   let page=InterfaceMemory.shared.page(snap),
                   let jit=InterfaceMemory.shared.distilledClick(for:page,words:words,alternative:alternative),
                   snap.hits.indices.contains(jit.controlID),
                   SafetyGuard.riskReason(action:"click",detail:snap.hits[jit.controlID].label) == nil {
                    let hit=snap.hits[jit.controlID]
                    let jitAt=now()
                    if let visual {withdrawPreview(visual);visual.cancel()}
                    candidate?.request.cancel()
                    self.initialSnapshot=snap
                    self.activeTaskOnScreen=true
                    self.instantSingleShot=true
                    self.log("JIT 记忆直达 · \(hit.label)（已核验 \(jit.uses) 次）","bolt.circle.fill")
                    self.stageActionClock(
                        turn:number,
                        command:words,
                        source:.instant,
                        earlyRequests:0,
                        resends:0,
                        frameAt:jitAt,
                        requestAt:nil,
                        decisionDoneAt:now()
                    )
                    if var clock=self.pendingActionClock {
                        clock.markDispatched()
                        self.pendingActionClock=clock
                    }
                    do {
                        let jitDecision=Helium.Decision.click(
                            ids:[jit.controlID],
                            coords:[],
                            right:false,
                            clickCount:1,
                            modifiers:[],
                            label:hit.label
                        )
                        let result=try await instantAction(app,words,jitDecision)
                        if var clock=self.pendingActionClock {
                            clock.markAppResponse()
                            self.pendingActionClock=clock
                        }
                        guard self.turn==id,!Task.isCancelled else {return}
                        if result != "未执行" {
                            InterfaceMemory.shared.recordJITOutcome(page:page,words:words,controlID:jit.controlID,succeeded:true)
                        }
                        self.status=result
                        if result != "未执行" {self.reply(result)}
                        self.log(result,"sparkles")
                        if var clock=self.pendingActionClock {
                            self.pendingActionClock=nil
                            clock.markFeedback()
                            self.lastActionClock=clock
                            ActionClockLog.shared.record(clock)
                        }
                        return
                    } catch is JITDeoptError {
                        InterfaceMemory.shared.recordJITOutcome(page:page,words:words,controlID:jit.controlID,succeeded:false)
                        self.instantSingleShot=false
                        self.pendingActionClock=nil
                        self.initialSnapshot=snap
                        self.log("JIT 未确认生效，已自动降级交给 He","arrow.triangle.branch")
                    }
                }
            }

            while self.connecting {try await Task.sleep(nanoseconds:80_000_000)}
            guard let he=self.link,self.heReady else {throw Problem("He 未连接，请打开设置重连")}
            // A partial transcript may already have a privacy-checked window.
            // If its named controls disambiguate the two transcripts, give both
            // to the primary model with that window. It still selects the first action.
            let windowTask=(Self.windowRequest(words) && (alternative.map(Self.windowRequest) ?? true)) ||
                (visual?.frame.map { frame in
                    NextStepPlan.request(words,alternative:alternative,controls:frame.hits.map{($0.role,$0.label)}) != nil
                } ?? false)
            let decision:Helium.Decision
            if let directDecision {
                self.log("中途纠偏 · 直接看屏执行","arrow.triangle.branch")
                decision=directDecision
            } else if self.earlyVision,self.earlyPlanning,steering==nil,seededProgress.isEmpty,
                      let app,app.processIdentifier != ProcessInfo.processInfo.processIdentifier,
                      windowTask,
                      let first=try await self.firstVisualDecision(he,app:app,words:words,alternative:alternative,hint:audioHint,plan:visual) {
                self.activeTaskOnScreen=true
                decision=first
            } else if steering==nil,seededProgress.isEmpty,self.desktopAction != nil,
                      let app,!app.isTerminated,app.processIdentifier != getpid(),
                      windowTask {
                // This path is reached only after the final transcript. Respect the
                // pre-send preference and the normal per-window privacy checks.
                self.log("完整指令直接进入窗口规划","viewfinder")
                decision = .screen(full:false)
            } else if let candidate,steering==nil,candidate.question==self.pendingQuestion,
               Self.requestKey(candidate.text)==Self.requestKey(words),
               alternative.map({Self.requestKey($0)==Self.requestKey(words)}) ?? true,
               let outcome=await self.checkedPreview(candidate),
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
            var keepCaption=false
            switch decision {
            case .ignore:
                self.status=self.micOn ? "正在聆听":"等待指令";self.log("He 判断无需回应");return
            case .answer(let message):result=message;keepCaption=true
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
                if var clock=self.pendingActionClock {
                    clock.markDispatched()
                    self.pendingActionClock=clock
                }
                result=try await action(app,words,he,decision)
                if var clock=self.pendingActionClock {
                    clock.markAppResponse()
                    self.pendingActionClock=clock
                }
            }
            guard self.turn==id,!Task.isCancelled else {return}
            self.status=result
            if result != "未执行" {self.reply(result,keep:keepCaption)}
            self.log(result,"sparkles")
            if var clock=self.pendingActionClock {
                self.pendingActionClock=nil
                clock.markFeedback()
                self.lastActionClock=clock
                ActionClockLog.shared.record(clock)
            }
        } catch is CancellationError {
            return
        } catch {
            guard self.turn==id,!Task.isCancelled else {return}
            self.status=error.localizedDescription;self.reply(self.status);self.log(self.status)
        }
    }
    static func shouldBypassWhisper(sample: Sample, range: ListeningRange, bundleID: String?,
                                    hasPendingQuestion: Bool, allowsInstantExecution: Bool = true,
                                    instantState: InstantCommandState = InstantCommandState(),
                                    now: Double = 0) -> Bool {
        guard allowsInstantExecution, !hasPendingQuestion, !sample.free.contains("[unk]"),
              !Target.blocked(sample.fast), !Target.blocked(sample.free),
              !hasCorrection(sample.fast), !hasCorrection(sample.free),
              sample.snr >= 5.0, sample.speechTime >= 0.18,
              (sample.audible[range] ?? 0) >= max(0.14, sample.speechTime * 0.32),
              SafetyGuard.riskReason(action: "click", detail: sample.free) == nil else { return false }
        return InstantCommands.match(sample.free, bundleID: bundleID, state: instantState, at: now) != nil
    }

    private func online(_ sample:Sample){
        if prewarmTask != nil, Self.hasCorrection(sample.free) || Self.hasCorrection(sample.fast)
            || Target.blocked(sample.free) || Target.blocked(sample.fast) {
            cancelPrewarm()
        }
        if let plan=visualDraft,Self.hasCorrection(sample.free) {
            withdrawPreview(plan)
            plan.cancel()
            plan.result=nil
        }
        if appBusy,shortTurn==sentenceCount,!sample.finished,sample.began != nil,
           sample.closeEnough(listeningRange),
           Self.shouldPauseForVoiceInterrupt(
               text:sample.free,
               snr:sample.snr,
               speechTime:sample.speechTime,
               audibleTime:sample.audible[listeningRange] ?? 0
           ) {
            shortTurn=nil
            pauseForSteering(reason:"正在听你插话…")
        }
        guard !sample.cancelled,sample.began != nil,sample.closeEnough(listeningRange) else {
            if sample.finished {
                resetDraft();speaking=false
                if steeringPaused {resumePausedTask()}
            }
            return
        }
        if !sample.finished {
            if !Self.quietInput(sample.free) {
                if !speaking {detected=sample.began}
                speaking=true
                // True Skydive barge-in: freeze active multi-step task the moment the user begins speaking clearly.
                if appBusy && !steeringPaused {
                    if Self.shouldPauseForVoiceInterrupt(
                        text:sample.free,
                        snr:sample.snr,
                        speechTime:sample.speechTime,
                        audibleTime:sample.audible[listeningRange] ?? 0
                    ) {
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
        if sample.shortEndpoint {log("目标已核对，短停顿断句","waveform")}
        if let visual,let frame=visual.frame,
           NextStepPlan.firstClick(sample.free,controls:frame.hits.map{($0.role,$0.label)}) != visual.previewID {
            withdrawPreview(visual)
        }
        let audio=audioDraft?.end==sample.lastSpeech ? audioDraft?.words:nil
        draft=nil;audioDraft=nil
        func discardStagedDrafts(){
            candidate?.request.cancel()
            if let visual {withdrawPreview(visual);visual.cancel()}
        }
        guard !Self.quietInput(sample.free) || !Self.quietInput(sample.fast) else {
            discardStagedDrafts()
            if steeringPaused {resumePausedTask()}
            return
        }

        if (appBusy || steeringPaused) && (Self.isStopPhrase(sample.free) || Self.isStopPhrase(sample.fast)) {
            discardStagedDrafts()
            emergencyStop(reason:"已根据语音停止操作")
            return
        }
        if TeachCoach.shared.active {
            if TeachCoach.isTeachExitPhrase(sample.free) || TeachCoach.isTeachExitPhrase(sample.fast) {
                discardStagedDrafts()
                TeachCoach.shared.stop(reason:"好的，已退出教学指引。")
                return
            }
            if TeachCoach.isTeachHandoffPhrase(sample.free) || TeachCoach.isTeachHandoffPhrase(sample.fast) {
                discardStagedDrafts()
                let handoff=TeachCoach.shared.handoffToAuto()
                handleTeachHandoff(handoff,allowWhenMicOff:false)
                return
            }
        }
        if !appBusy && (Self.isUndoPhrase(sample.free) || Self.isUndoPhrase(sample.fast)) {
            discardStagedDrafts()
            triggerUndoLast()
            return
        }
        if steeringPaused && (Self.isResumePhrase(sample.free) || Self.isResumePhrase(sample.fast)) {
            discardStagedDrafts()
            resumePausedTask(explicit:true)
            return
        }

        // Ignore ultra-brief clicks/coughs and standalone filler/exclamations locally without calling Whisper/He.
        if sample.speechTime < 0.16 {
            discardStagedDrafts()
            if steeringPaused {resumePausedTask()}
            return
        }
        if !appBusy && Self.isNonDirectedFiller(sample.free,hasPendingQuestion:pendingQuestion != nil)
            && (sample.fast.isEmpty || Self.isNonDirectedFiller(sample.fast,hasPendingQuestion:pendingQuestion != nil)) {
            discardStagedDrafts()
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
            discardStagedDrafts()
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
        if visual != nil {
            activeGoal=sample.free;activeProgress=[]
            watchInput(in:app)
        }
        shortTurn=sample.shortEndpoint ? number:nil
        let bypassWhisper = paused == nil && !TeachCoach.shared.active && Self.shouldBypassWhisper(
            sample: sample, range: listeningRange, bundleID: app?.bundleIdentifier,
            hasPendingQuestion: pendingQuestion != nil, allowsInstantExecution: autoExecute && executionMode.allowsActuation,
            instantState: instantState, now: now())
        if bypassWhisper {
            audio?.cancel()
            log("CWS 跳过 Whisper 复核","bolt.horizontal")
        }
        pressing=Task { @MainActor [weak self] in
            var handedOffToExecute=false
            defer {
                if !handedOffToExecute {
                    candidate?.request.cancel()
                    if let visual {self?.withdrawPreview(visual);visual.cancel()}
                }
                if self?.turn==id,self?.sentenceCount==number {
                    self?.appBusy=false
                    self?.pressing=nil
                    ActionPointer.desktop.endPreview()
                    GlobalHotkeys.shared.setAutomating(false)
                }
            }
            var revised: String? = nil
            if !bypassWhisper {
                let early=await audio?.value
                revised=early
                // Extra trailing silence does not require a second Whisper process.
                if early==nil {
                    revised=await Task.detached(priority:.userInitiated){try? WebSearch.recognize(pcm)}.value
                }
            }
            guard let self,self.turn==id,self.micOn,!Task.isCancelled else {return}
            let words=revised ?? sample.free
            if let visual,let frame=visual.frame,
               NextStepPlan.firstClick(words,alternative:sample.free,controls:frame.hits.map{($0.role,$0.label)}) != visual.previewID {
                self.withdrawPreview(visual)
            }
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
            if paused != nil {
                candidate?.request.cancel()
                if let visual {self.withdrawPreview(visual);visual.cancel()}
            }
            handedOffToExecute=true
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
        heReady=false
        resetDraft()
        link?.close()
        clickClient?.close()
        clickReady=false;clickBusy=false;clickToken=0
        let fast=Helium(compact:true)
        clickClient=fast
        fast.connect { [weak self,weak fast] result in
            guard let self,self.clickClient===fast else {return}
            if case .success=result {self.clickReady=true}
        }
        speculative?.close()
        speculativeReady=false;speculativeBusy=false;speculativeToken=0
        let early=Helium()
        speculative=early
        early.connect { [weak self,weak early] result in
            guard let self,self.speculative === early else {return}
            if case .success=result {self.speculativeReady=true}
        }
        extra=""
        connecting=true;heStatus="连接中"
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
    func quit(){stopOutcomeWatch();watchSuspended=true;syncWatch();cancelWhisperDownload();stopResearch();VoiceSpeaker.shared.stop();if TeachCoach.shared.active {TeachCoach.shared.stop(reason:"")};ScreenAnnotator.shared.clearAnnotations();ScreenAnnotator.shared.clearTargetHalos();WindowFrameCache.shared.invalidate(reason:"quit");GlobalHotkeys.shared.setAutomating(false);pressing?.cancel();serial+=1;turn+=1;microphone?.stop();resetDraft();instantState.clear();pendingActionClock=nil;clickClient?.close();speculative?.close();link?.close()}
    func cancel(){
        stopOutcomeWatch()
        stopResearch()
        VoiceSpeaker.shared.stop()
        if TeachCoach.shared.active {TeachCoach.shared.stop(reason:"已退出教学指引")}
        ScreenAnnotator.shared.clearAnnotations()
        ScreenAnnotator.shared.clearDragTrail()
        ScreenAnnotator.shared.clearTargetHalos()
        WindowFrameCache.shared.invalidate(reason:"cancel")
        GlobalHotkeys.shared.setAutomating(false)
        pausedTask=nil;steeringPaused=false
        activeGoal="";activeProgress=[];activeTaskOnScreen=false;activeTaskApp=nil;activeSteering=nil
        initialSnapshot=nil;mayPlanAhead=false;otherTranscript=nil
        lastCaptionTone = .normal
        lastCaptionActions = []
        pendingQuestion=nil
        showTask("")
        report("")
        visionApp=nil;visionMessage="";continueAfterVision=false
        resetDraft()
        instantState.clear()
        pendingActionClock=nil
        instantSingleShot=false
        streamNumber=nil;captionSeconds=nil
        link?.cancelCurrentTurn()
        pressing?.cancel();pressing=nil
        ActionPointer.desktop.hideImmediately()
        pointToApplication?(nil)
        serial+=1;microphone?.stop();microphone=nil
        micOn=false;voiceLevel=0;speaking=false;requesting=false;appBusy=false;allowOfflineTextStream=false;proposal=[];turn+=1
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
