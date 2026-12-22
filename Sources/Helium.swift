import Foundation

func now() -> Double { ProcessInfo.processInfo.systemUptime }
struct Problem: LocalizedError {
    var message:String
    init(_ message:String) { self.message = message }
    var errorDescription:String? { message }
}
typealias Obj = [String:Any]

// Single ACP client. No filesystem, terminal or permission capabilities are offered.
final class Helium {
    let queue = DispatchQueue(label:"groudig.acp",qos:.userInitiated)
    private let agent:String
    init(research:Bool=false,compact:Bool=false,observing:Bool=false){
        agent=observing ? "screen-watch":(compact ? "ax-preview":(research ? "research":"desktop-guide"))
    }
    private var process: Process?
    private let lock = NSLock()
    private let writeLock = NSLock()
    private var input:FileHandle?
    private var output:FileHandle!
    private var pending=Data()
    private var counter=0
    private var session=""
    private var root:URL?
    private var closed=false
    private final class CallHandle {
        var cancelled = false
    }
    private var activeCancelToken:Int=0
    private var inFlight=false
    private var activeCall:CallHandle?
    private var pendingDrainID:Int?
    private var turnsSinceReset=0
    private var imageTurnsSinceReset=0
    static func shouldRotateSession(turns:Int,imageTurns:Int,maxTurns:Int=6,maxImageTurns:Int=2)->Bool {
        let turnHit = maxTurns > 0 && turns >= maxTurns
        let imageHit = maxImageTurns > 0 && imageTurns >= maxImageTurns
        return imageHit || turnHit
    }
    private func resetTurnCounters() {
        lock.lock()
        turnsSinceReset=0
        imageTurnsSinceReset=0
        lock.unlock()
    }
    private func setPendingDrainID(_ id:Int?) {
        lock.lock()
        pendingDrainID=id
        lock.unlock()
    }
    private func currentPendingDrainID()->Int? {
        lock.lock()
        defer {lock.unlock()}
        return pendingDrainID
    }
    private func currentSessionID()->String {
        lock.lock()
        defer {lock.unlock()}
        return session
    }
    private func setSessionID(_ sid:String) {
        lock.lock()
        session=sid
        lock.unlock()
    }
    private func writeFrame(_ data:Data) throws {
        writeLock.lock()
        defer {writeLock.unlock()}
        lock.lock()
        let handle=closed ? nil : input
        lock.unlock()
        guard let handle else {throw Problem("AGY 已断开，请检查 agy 登录状态")}
        try handle.write(contentsOf:data)
    }
    func close() {
        lock.lock()
        closed=true
        activeCancelToken+=1
        let p=process
        let handle=input
        input=nil
        lock.unlock()
        if let p, p.isRunning { p.terminate() }
        queue.async { [self] in
            writeLock.lock()
            try? handle?.close()
            writeLock.unlock()
            if let root { try? FileManager.default.removeItem(at:root) }
        }
    }
    /// Atomically cancels an active turn (optionally scoped to a specific `CallHandle`)
    /// and transmits `session/cancel` serialized through `writeLock`.
    private func cancelTurn(ifActive targetCall:CallHandle?) {
        lock.lock()
        if let targetCall {
            targetCall.cancelled=true
            guard activeCall === targetCall else {
                lock.unlock()
                return
            }
        }
        activeCancelToken+=1
        let sid=session
        let running=inFlight && !closed
        lock.unlock()
        guard running,!sid.isEmpty else {return}
        if var data=try? JSONSerialization.data(withJSONObject:["jsonrpc":"2.0","method":"session/cancel","params":["sessionId":sid]]) {
            data.append(10)
            try? writeFrame(data)
        }
    }
    /// Immediately cancels an in-flight ACP prompt via `session/cancel` notification.
    func cancelCurrentTurn() {
        cancelTurn(ifActive:nil)
    }
    private func isClosed()->Bool {
        lock.lock()
        defer {lock.unlock()}
        return closed
    }
    var isBusy:Bool {
        lock.lock()
        defer {lock.unlock()}
        return inFlight
    }
    private func send(_ obj:Obj) throws {
        var data=try JSONSerialization.data(withJSONObject:obj)
        data.append(10)
        try writeFrame(data)
    }
    private func line(_ deadline:Double,cancelToken:Int?=nil) throws -> Obj {
        while now()<deadline {
            if let cancelToken {
                lock.lock()
                let aborted=closed || activeCancelToken != cancelToken
                lock.unlock()
                if aborted {throw CancellationError()}
            }
            if let end=pending.firstIndex(of:10) {
                let line=Data(pending[..<end])
                pending.removeSubrange(...end)
                if let value=(try? JSONSerialization.jsonObject(with:line)) as? Obj {return value}
                continue
            }
            var fd=pollfd(fd:output.fileDescriptor,events:Int16(POLLIN),revents:0)
            if poll(&fd,1,35) <= 0 {continue}
            let data=output.availableData
            guard !data.isEmpty else {throw Problem("AGY 已断开，请检查 agy 登录状态")}
            pending.append(data)
            if pending.count>4_000_000 {
                pending.removeAll(keepingCapacity:false)
                // Discard the remainder of the oversized frame if it is already readable,
                // then fail cleanly without poisoning subsequent calls.
                while true {
                    var drainFD=pollfd(fd:output.fileDescriptor,events:Int16(POLLIN),revents:0)
                    if poll(&drainFD,1,10) <= 0 {break}
                    let extra=output.availableData
                    if extra.isEmpty {break}
                    if let nl=extra.firstIndex(of:10) {
                        let tailStart=extra.index(after:nl)
                        if tailStart < extra.endIndex {
                            pending.append(extra[tailStart...])
                        }
                        break
                    }
                }
                throw Problem("ACP 消息过大")
            }
        }
        throw Problem("AGY 响应超时，请检查网络或配额")
    }
    private func resetSession() throws {
        let dirPath = root?.path ?? FileManager.default.temporaryDirectory.path
        let info = try rpc("session/new", ["cwd": dirPath, "mcpServers": []])
        guard let sid = info["sessionId"] as? String else { throw Problem("AGY 会话重建失败") }
        setSessionID(sid)
        for (id, val) in [("model", "gemini-helium"), ("thought_level", "low")] {
            let result = try rpc("session/set_config_option", ["sessionId": sid, "configId": id, "value": val])
            guard let opts = result["configOptions"] as? [Obj],
                  opts.contains(where: { $0["id"] as? String == id && $0["currentValue"] as? String == val }) else {
                throw Problem("无法确认 Helium Low 选择")
            }
        }
        resetTurnCounters()
    }
    func refreshSessionIfNeeded(maxTurns: Int = 6, maxImageTurns: Int = 2) {
        lock.lock()
        let shouldRefresh = !closed && !inFlight && pendingDrainID == nil && !session.isEmpty &&
            Self.shouldRotateSession(
                turns: turnsSinceReset,
                imageTurns: imageTurnsSinceReset,
                maxTurns: maxTurns,
                maxImageTurns: maxImageTurns
            )
        lock.unlock()
        guard shouldRefresh else { return }
        queue.async { [self] in
            self.lock.lock()
            let canRun = !self.closed && !self.inFlight && self.pendingDrainID == nil && !self.session.isEmpty &&
                Self.shouldRotateSession(
                    turns: self.turnsSinceReset,
                    imageTurns: self.imageTurnsSinceReset,
                    maxTurns: maxTurns,
                    maxImageTurns: maxImageTurns
                )
            guard canRun else {
                self.lock.unlock()
                return
            }
            self.inFlight = true
            self.lock.unlock()
            defer {
                self.lock.lock()
                self.inFlight = false
                self.lock.unlock()
            }
            try? self.resetSession()
        }
    }
    private func drainStaleTurn(maxWait: Double, cancelToken: Int?, allowSessionReset: Bool) throws {
        guard let staleID = currentPendingDrainID() else { return }
        let deadline = now() + maxWait
        do {
            while true {
                let m = try line(deadline, cancelToken: cancelToken)
                if let name = m["method"] as? String {
                    if let id = m["id"] {
                        try send(["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "Client capability unavailable"]])
                    } else if name == "session/update" {
                        continue
                    }
                    continue
                }
                if m["id"] as? Int == staleID {
                    setPendingDrainID(nil)
                    return
                }
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let problem as Problem where problem.message.contains("超时") {
            if allowSessionReset {
                setPendingDrainID(nil)
                try resetSession()
            }
        }
    }
    private func rpc(_ method:String,_ params:Obj,cancelToken:Int?=nil,chunk:((String)->Void)?=nil) throws -> Obj {
        if method=="session/prompt", currentPendingDrainID() != nil {
            try drainStaleTurn(maxWait:1.5,cancelToken:cancelToken,allowSessionReset:true)
        }
        var reqParams=params
        if method=="session/prompt" {
            reqParams["sessionId"]=currentSessionID()
        }
        counter+=1
        let sentID=counter
        try send(["jsonrpc":"2.0","id":sentID,"method":method,"params":reqParams])
        let deadline=now()+(agent=="research" ? 55:35)
        let activeSID=currentSessionID()
        do {
            while true {
                let m=try line(deadline,cancelToken:cancelToken)
                if let name=m["method"] as? String {
                    if let id=m["id"] {
                        try send(["jsonrpc":"2.0","id":id,"error":["code":-32601,"message":"Client capability unavailable"]])
                    } else if name=="session/update", let arg=m["params"] as? Obj, arg["sessionId"] as? String == activeSID,
                              let up=arg["update"] as? Obj {
                        if up["sessionUpdate"] as? String == "agent_message_chunk",
                              let part=up["content"] as? Obj, let text=part["text"] as? String {chunk?(text)}
                    }
                    continue
                }
                guard m["id"] as? Int == sentID else {continue}
                if let error=m["error"] as? Obj {
                    let reason=(error["message"] as? String ?? "").lowercased()
                    if reason.contains("cancel") {throw CancellationError()}
                    if reason.contains("auth") {throw Problem("请在终端登录 agy 后重试")}
                    if reason.contains("quota") {throw Problem("AGY 配额不足")}
                    throw Problem("AGY 调用失败（\(method)），请重连")
                }
                return m["result"] as? Obj ?? [:]
            }
        } catch is CancellationError {
            if method=="session/prompt" { setPendingDrainID(sentID) }
            throw CancellationError()
        } catch let problem as Problem where method=="session/prompt" && problem.message.contains("超时") {
            setPendingDrainID(sentID)
            cancelCurrentTurn()
            throw problem
        } catch let problem as Problem where method=="session/prompt" && problem.message.contains("消息过大") {
            setPendingDrainID(sentID)
            cancelCurrentTurn()
            throw problem
        }
    }
    func connect(_ callback:@escaping(Result<Void,Error>)->Void) {
        queue.async { [self] in
            do {
                let fm=FileManager.default
                let bin=fm.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/agy")
                guard fm.isExecutableFile(atPath:bin.path) else {throw Problem("未找到 ~/.local/bin/agy")}
                let dir=fm.temporaryDirectory.appendingPathComponent("Groudig-"+UUID().uuidString)
                root=dir
                let agents=dir.appendingPathComponent(".agents/agents")
                try fm.createDirectory(at:agents,withIntermediateDirectories:true)
                guard let spec=Bundle.main.url(forResource:agent,withExtension:"md") else {throw Problem("缺少 He 配置")}
                try fm.copyItem(at:spec,to:agents.appendingPathComponent(agent+".md"))
                let p=Process(),sendPipe=Pipe(),recvPipe=Pipe()
                p.executableURL=bin
                p.currentDirectoryURL=dir
                p.arguments=["acp","--stdio","--agent",agent,"--include-default-customizations=false"]
                var env=ProcessInfo.processInfo.environment
                env["PATH"]=bin.deletingLastPathComponent().path+":/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
                p.environment=env
                p.standardInput=sendPipe;p.standardOutput=recvPipe;p.standardError=FileHandle.nullDevice
                output=recvPipe.fileHandleForReading
                lock.lock()
                if closed {lock.unlock();return}
                input=sendPipe.fileHandleForWriting
                do {try p.run();process=p;lock.unlock()} catch {input=nil;lock.unlock();throw error}
                _=try rpc("initialize",["protocolVersion":1,"clientCapabilities":Obj(),"clientInfo":["name":"Groudig","version":"0.1"]])
                let info=try rpc("session/new",["cwd":dir.path,"mcpServers":[]])
                guard let sid=info["sessionId"] as? String else {throw Problem("AGY 会话创建失败")}
                setSessionID(sid)
                for (id,val) in [("model","gemini-helium"),("thought_level","low")] {
                    let result=try rpc("session/set_config_option",["sessionId":sid,"configId":id,"value":val])
                    guard let opts=result["configOptions"] as? [Obj], opts.contains(where:{$0["id"] as? String==id && $0["currentValue"] as? String==val}) else {throw Problem("无法确认 Helium Low 选择")}
                }
                resetTurnCounters()
                DispatchQueue.main.async{callback(.success(()))}
            } catch {DispatchQueue.main.async{callback(.failure(error))}}
        }
    }
    func webPrompt(_ data:Obj) async throws ->Obj {
        let body=try JSONSerialization.data(withJSONObject:data)
        let call=CallHandle()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let work=DispatchWorkItem { [self] in
                    self.lock.lock()
                    if call.cancelled || self.closed {
                        self.lock.unlock()
                        continuation.resume(throwing:CancellationError())
                        return
                    }
                    let token=self.activeCancelToken
                    self.activeCall=call
                    self.inFlight=true
                    self.lock.unlock()
                    func releaseCall() {
                        self.lock.lock()
                        if self.activeCall === call {
                            self.activeCall=nil
                            self.inFlight=false
                        }
                        self.lock.unlock()
                    }
                    do {
                        guard agent=="research" else {throw Problem("检索会话无效")}
                        var text=""
                        let response=try rpc("session/prompt",["sessionId":currentSessionID(),"prompt":[["type":"text","text":String(decoding:body,as:UTF8.self)]]],cancelToken:token){text+=$0}
                        guard response["stopReason"] as? String=="end_turn",
                              let begin=text.firstIndex(of:"{"),let end=text.lastIndex(of:"}"),begin<end,
                              let value=try JSONSerialization.jsonObject(with:Data(text[begin...end].utf8)) as? Obj
                        else {throw Problem("没有收到有效的阅读结果")}
                        releaseCall()
                        continuation.resume(returning:value)
                    } catch {
                        if error is CancellationError, self.currentPendingDrainID() != nil, !self.isClosed() {
                            try? self.drainStaleTurn(maxWait:0.45,cancelToken:nil,allowSessionReset:false)
                        }
                        releaseCall()
                        continuation.resume(throwing:error)
                    }
                }
                queue.async(execute:work)
            }
        } onCancel: {
            self.cancelTurn(ifActive:call)
        }
    }
    struct Plan {let apps:[Target];let first:Double?;let elapsed:Double}
    static func parse(_ text:String) throws -> [Target] {
        let clean=text.trimmingCharacters(in:.whitespacesAndNewlines)
        guard let data=clean.data(using:.utf8),let obj=(try? JSONSerialization.jsonObject(with:data)) as? Obj,
              let ids=obj["apps"] as? [String],ids.count<=3,ids.allSatisfy({Target(rawValue:$0) != nil}) else {throw Problem("He 未返回可执行的应用列表")}
        var targets=[Target]()
        for id in ids {if let a=Target(rawValue:id),!targets.contains(a) {targets.append(a)}}
        return targets
    }
    func plan(_ transcript:String,done:[Target],callback:@escaping(Result<Plan,Error>)->Void) {
        let call=CallHandle()
        queue.async { [self] in
            self.lock.lock()
            if call.cancelled || self.closed {
                self.lock.unlock()
                DispatchQueue.main.async{callback(.failure(CancellationError()))}
                return
            }
            let token=self.activeCancelToken
            self.activeCall=call
            self.inFlight=true
            self.lock.unlock()
            func releaseCall() {
                self.lock.lock()
                if self.activeCall === call {
                    self.activeCall=nil
                    self.inFlight=false
                }
                self.lock.unlock()
            }
            do {
                let body=try JSONSerialization.data(withJSONObject:["语音转写":transcript,"已打开":done.map(\.rawValue)] as Obj)
                let start=now()
                var first:Double?,text=""
                let response=try rpc("session/prompt",["sessionId":currentSessionID(),"prompt":[["type":"text","text":String(decoding:body,as:UTF8.self)]]],cancelToken:token){ part in
                    if first==nil && !part.isEmpty {first=now()-start}
                    text+=part
                }
                guard response["stopReason"] as? String=="end_turn" else {throw Problem("He 未完成规划")}
                let plan=Plan(apps:try Self.parse(text),first:first,elapsed:now()-start)
                releaseCall()
                DispatchQueue.main.async {callback(.success(plan))}
            } catch {
                if error is CancellationError, self.currentPendingDrainID() != nil, !self.isClosed() {
                    try? self.drainStaleTurn(maxWait:0.45,cancelToken:nil,allowSessionReset:false)
                }
                releaseCall()
                DispatchQueue.main.async{callback(.failure(error))}
            }
        }
    }
}

extension Helium {
    struct AnnotationSpec: Decodable {
        let x: Int
        let y: Int
        let w: Int?
        let h: Int?
        let label: String?
        let shape: String?
        let fromX: Int?
        let fromY: Int?

        init(
            x: Int,
            y: Int,
            w: Int? = nil,
            h: Int? = nil,
            label: String? = nil,
            shape: String? = nil,
            fromX: Int? = nil,
            fromY: Int? = nil
        ) {
            self.x = x
            self.y = y
            self.w = w
            self.h = h
            self.label = label
            self.shape = shape
            self.fromX = fromX
            self.fromY = fromY
        }
    }
    struct WatchSpec: Equatable, Sendable {
        static let defaultSeconds: Double = 18
        static let minSeconds: Double = 8
        static let maxSeconds: Double = 45
        static let maxGoalChars: Int = 120

        let seconds: Double
        let goal: String

        static func clamped(seconds: Double?, goal: String?) -> WatchSpec {
            let rawSec = seconds ?? defaultSeconds
            let clampedSec = rawSec.isFinite ? min(maxSeconds, max(minSeconds, rawSec)) : defaultSeconds
            let cleaned = (goal ?? "")
                .replacingOccurrences(of: "\r", with: " ")
                .replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedGoal: String
            if cleaned.isEmpty {
                resolvedGoal = "确认刚才的操作没有出现发送失败、提交失败或异常报错"
            } else if cleaned.count > maxGoalChars {
                resolvedGoal = String(cleaned.prefix(maxGoalChars - 1)) + "…"
            } else {
                resolvedGoal = cleaned
            }
            return WatchSpec(seconds: clampedSec, goal: resolvedGoal)
        }
    }
    enum InputMode: String {
        case text, voice
    }
    enum Decision {
        case search(String, label: String)
        case open(String, followUp: Bool)
        case click(ids: [Int], coords: [(Int, Int)], right: Bool, clickCount: Int, modifiers: [String], label: String?)
        case hover(id: Int?, x: Int?, y: Int?, label: String?)
        case type(text: String, id: Int?, x: Int?, y: Int?, clear: Bool, submit: Bool, label: String?)
        case hotkey(keys: String, label: String?)
        case menubar(path: [String])
        case scroll(direction: String, amount: Int, x: Int?, y: Int?)
        case drag(fromX: Int, fromY: Int, toX: Int, toY: Int, label: String?)
        case zoom(x: Int, y: Int, span: Int, label: String?)
        case annotate(items: [AnnotationSpec], reply: String?)
        case teach(items: [AnnotationSpec], instruction: String, done: Bool)
        case undo
        case remember(key: String, value: String)
        case forget(query: String)
        case wait(Double)
        case mode(InputMode)
        case dismiss
        case answer(String)
        case ignore
        case screen(full: Bool)
        case cursor(Bool)
    }
    typealias Outcome = (decision: Decision, seconds: Double?, answered: Bool, verified: Bool)

    static let maxAnswerChars = 4000
    static let maxTypeChars = 4000

    // Accept only an answer envelope. Never expose a partial action or JSON syntax.
    static func answerPrefix(_ raw: String) -> String? {
        guard raw.utf8.count <= 32768,
              let start = raw.range(of: #"^\s*(?:```(?:json)?\s*)?\{\s*"action"\s*:\s*"answer"\s*,\s*"reply"\s*:\s*""#, options: .regularExpression) else { return nil }
        var escaped = false
        var value = "\""
        for c in raw[start.upperBound...] {
            if c == "\"" && !escaped { break }
            value.append(c)
            escaped = c == "\\" && !escaped
        }
        guard let result = try? JSONDecoder().decode(String.self, from: Data((value + "\"").utf8)),
              !result.isEmpty else { return nil }
        if result.count > maxAnswerChars {
            return String(result.prefix(maxAnswerChars - 1)) + "…"
        }
        return result
    }

    private static func extractJSON(_ raw: String, strictEnvelope: Bool = false) -> Data? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("{"), trimmed.hasSuffix("}") {
            return Data(trimmed.utf8)
        }
        if strictEnvelope {
            guard LineCommandParser.isLikelyJSON(trimmed) else { return nil }
        }
        guard let start = trimmed.firstIndex(of: "{"),
              let end = trimmed.lastIndex(of: "}"),
              start < end else { return nil }
        return Data(trimmed[start...end].utf8)
    }

    func decide(_ task: String, image: Data?, points: [[Int]], desktop: Bool = true) async throws -> Decision {
        try await timedDecision(task, image: image, points: points, desktop: desktop).decision
    }

    func timedDecision(
        _ task: String,
        image: Data?,
        mimeType: String = "image/png",
        points: [[Int]],
        controls: [String] = [],
        context: String? = nil,
        memory: String? = nil,
        priorControl: Int? = nil,
        desktopContext: String? = nil,
        observedUI: String? = nil,
        audioHint: String? = nil,
        lastReplyAge: Int? = nil,
        lastReply: String? = nil,
        steering: Obj? = nil,
        desktop: Bool = true,
        pendingQuestion: String? = nil,
        preview: Bool = false,
        afterControl: Int? = nil,
        afterAction: String? = nil,
        alternative: String? = nil,
        progress: [String] = [],
        outcomeWatch: String? = nil,
        onWatch: (@Sendable (WatchSpec) -> Void)? = nil,
        onReply: (@MainActor (String) -> Void)? = nil,
        onLineAction: (@MainActor (Helium.Decision) -> Void)? = nil,
        onLiveStep: (@MainActor (Helium.Decision) -> Void)? = nil,
        onQueuedSteps: (@MainActor ([Helium.Decision]) -> Void)? = nil
    ) async throws -> Outcome {
        let call = CallHandle()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let work = DispatchWorkItem { [self] in
                    self.lock.lock()
                    if call.cancelled || self.closed {
                        self.lock.unlock()
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    let token = self.activeCancelToken
                    self.activeCall = call
                    self.inFlight = true
                    self.lock.unlock()
                    func releaseCall(recordTurn: Bool = false) {
                        self.lock.lock()
                        if recordTurn {
                            self.turnsSinceReset += 1
                            if image != nil {
                                self.imageTurnsSinceReset += 1
                            }
                        }
                        if self.activeCall === call {
                            self.activeCall = nil
                            self.inFlight = false
                        }
                        self.lock.unlock()
                    }
                    var completedPromptTurn = false
                    do {
                        var request: Obj = [desktop ? "desktop" : "vision": task, "points": points]
                        if !controls.isEmpty { request["controls"] = controls }
                        if image != nil,let priorControl,controls.indices.contains(priorControl) {
                            request["priorControl"] = priorControl
                        }
                        if let context, !context.isEmpty { request["context"] = context }
                        if let memory, !memory.isEmpty { request["memory"] = memory }
                        if let desktopContext, !desktopContext.isEmpty { request["desktopContext"] = desktopContext }
                        if let observedUI {request["observedUI"]=observedUI}
                        if let audioHint, !audioHint.isEmpty { request["audioHint"] = audioHint }
                        if let lastReplyAge { request["lastReplyAgeSec"] = lastReplyAge }
                        if let lastReply, !lastReply.isEmpty { request["lastReply"] = lastReply }
                        if let steering { request["steering"] = steering }
                        if let alternative { request["alternative"] = alternative }
                        if !progress.isEmpty { request["progress"] = progress }
                        if preview { request["preview"] = true }
                        if let afterControl {request["afterControl"]=afterControl}
                        if let afterAction {request["afterAction"]=afterAction}
                        if let pendingQuestion { request["pendingQuestion"] = pendingQuestion }
                        if let outcomeWatch, !outcomeWatch.isEmpty { request["outcomeWatch"] = outcomeWatch }
                        let body = try JSONSerialization.data(withJSONObject: request)
                        var items = [Obj]()
                        if let image {
                            items.append(["type": "image", "data": image.base64EncodedString(), "mimeType": mimeType])
                        }
                        items.append(["type": "text", "text": String(decoding: body, as: UTF8.self)])
                        let hasModernStreaming = onLiveStep != nil || onQueuedSteps != nil
                        let lineStreaming = (onLineAction != nil || hasModernStreaming) &&
                            agent == "desktop-guide" &&
                            !preview &&
                            afterAction == nil &&
                            afterControl == nil &&
                            outcomeWatch == nil
                        var streamGuard = StreamGuard()
                        var liveEmittedCount = 0
                        var liveEligible = (lineStreaming && onLiveStep != nil)
                        var text = ""
                        let reply = try rpc("session/prompt", ["sessionId": currentSessionID(), "prompt": items], cancelToken: token) { chunk in
                            text += chunk
                            if let onReply, let value = Self.answerPrefix(text) {
                                DispatchQueue.main.async { onReply(value) }
                            }
                            if lineStreaming, !streamGuard.isDiverged {
                                if LineCommandParser.isLikelyJSON(text) {
                                    liveEligible = false
                                } else {
                                    let completedLines = streamGuard.feed(chunk)
                                    if streamGuard.isDiverged {
                                        liveEligible = false
                                    } else if liveEligible, let onLiveStep {
                                        for rawLine in completedLines {
                                            let trimmedLine = rawLine.trimmingCharacters(in: .whitespaces)
                                            if trimmedLine.isEmpty { continue }
                                            if trimmedLine.hasPrefix("```") {
                                                liveEligible = false
                                                break
                                            }
                                            guard liveEmittedCount < StreamBatchPolicy.maxBatchSteps,
                                                  let parsed = LineCommandParser.parse(trimmedLine, points: points),
                                                  StreamBatchPolicy.isLiveStreamable(parsed, controls: controls) else {
                                                liveEligible = false
                                                break
                                            }
                                            if !desktop {
                                                guard case .click = parsed else {
                                                    liveEligible = false
                                                    break
                                                }
                                            }
                                            self.lock.lock()
                                            let aborted = call.cancelled || self.closed
                                            self.lock.unlock()
                                            guard !aborted else {
                                                liveEligible = false
                                                break
                                            }
                                            liveEmittedCount += 1
                                            DispatchQueue.main.async {
                                                onLiveStep(parsed)
                                            }
                                            if liveEmittedCount >= StreamBatchPolicy.maxBatchSteps {
                                                liveEligible = false
                                                break
                                            }
                                        }
                                    }
                                }
                            }
                        }
                        completedPromptTurn = true
                    struct Answer: Decodable {
                        let mode: String?
                        let visible: Bool?
                        let action: String?
                        let clicks: [Int]?
                        let coords: [[Int]]?
                        let x: Int?
                        let y: Int?
                        let right: Bool?
                        let double: Bool?
                        let triple: Bool?
                        let clicksCount: Int?
                        let clickCount: Int?
                        let modifiers: [String]?
                        let text: String?
                        let id: Int?
                        let clear: Bool?
                        let submit: Bool?
                        let keys: String?
                        let path: [String]?
                        let direction: String?
                        let amount: Int?
                        let fromX: Int?
                        let fromY: Int?
                        let toX: Int?
                        let toY: Int?
                        let span: Int?
                        let boxes: [AnnotationSpec]?
                        let instruction: String?
                        let done: Bool?
                        let key: String?
                        let value: String?
                        let full: Bool?
                        let followUp: Bool?
                        let query: String?
                        let topic: String?
                        let label: String?
                        let app: String?
                        let reply: String?
                        let answered: Bool?
                        let watch: Bool?
                        let watchSeconds: Double?
                        let watchGoal: String?
                    }
                    struct Timing: Decodable { let seconds: Double }
                    guard reply["stopReason"] as? String == "end_turn" else {
                        throw Problem("He 未返回有效操作")
                    }
                    let strictJSON = lineStreaming
                    let decodedJSON: (Data, Answer)? = {
                        guard let jsonData = Self.extractJSON(text, strictEnvelope: strictJSON),
                              let answer = try? JSONDecoder().decode(Answer.self, from: jsonData) else {
                            return nil
                        }
                        if strictJSON {
                            if desktop {
                                guard answer.action != nil else { return nil }
                            } else {
                                let hasClickTarget = !(answer.clicks ?? []).isEmpty ||
                                    !(answer.coords ?? []).isEmpty ||
                                    (answer.x != nil && answer.y != nil)
                                guard answer.action != nil || hasClickTarget else { return nil }
                            }
                        }
                        return (jsonData, answer)
                    }()
                    guard let (jsonData, answer) = decodedJSON else {
                        if lineStreaming,
                           !streamGuard.isDiverged,
                           !streamGuard.hasPendingGap,
                           let decisions = LineCommandParser.parseScript(text, points: points),
                           !decisions.isEmpty {
                            _ = streamGuard.finish()
                            let trimmedDecisions = StreamBatchPolicy.trimBatch(decisions)
                            guard !trimmedDecisions.isEmpty else {
                                throw Problem("He 未返回有效操作")
                            }
                            if !desktop {
                                let allClicks = trimmedDecisions.allSatisfy {
                                    if case .click = $0 { return true }
                                    return false
                                }
                                guard allClicks else { throw Problem("He 未返回有效操作") }
                            }
                            if hasModernStreaming {
                                let remaining: [Helium.Decision] = liveEmittedCount < trimmedDecisions.count
                                    ? Array(trimmedDecisions.dropFirst(liveEmittedCount))
                                    : []
                                let finalDecision: Helium.Decision
                                let queuedPrefix: [Helium.Decision]
                                if remaining.isEmpty {
                                    finalDecision = .ignore
                                    queuedPrefix = []
                                } else if remaining.count == 1 {
                                    finalDecision = remaining[0]
                                    queuedPrefix = []
                                } else {
                                    queuedPrefix = Array(remaining.dropLast())
                                    finalDecision = remaining[remaining.count - 1]
                                }
                                releaseCall(recordTurn: true)
                                // Dispatch on main queue so all earlier `onLiveStep` blocks execute
                                // strictly before `onQueuedSteps` and continuation resumption (FIFO).
                                DispatchQueue.main.async {
                                    if let onQueuedSteps, !queuedPrefix.isEmpty {
                                        onQueuedSteps(queuedPrefix)
                                    }
                                    continuation.resume(returning: (finalDecision, nil, false, false))
                                }
                                return
                            }
                            // Legacy `onLineAction`-only path: preserve exact existing behavior.
                            guard let legacyLast = decisions.last else {
                                throw Problem("He 未返回有效操作")
                            }
                            if let onLineAction {
                                let hasRisk = decisions.contains { LineCommandParser.riskReason(for: $0) != nil }
                                let streamedSteps = decisions.dropLast()
                                if !hasRisk, !streamedSteps.isEmpty {
                                    self.lock.lock()
                                    let aborted = call.cancelled || self.closed
                                    self.lock.unlock()
                                    if !aborted {
                                        let steps = Array(streamedSteps)
                                        DispatchQueue.main.async {
                                            for decision in steps {
                                                onLineAction(decision)
                                            }
                                        }
                                    }
                                }
                            }
                            releaseCall(recordTurn: true)
                            continuation.resume(returning: (legacyLast, nil, false, false))
                            return
                        }
                        throw Problem("He 未返回有效操作")
                    }
                    if agent=="screen-watch" {
                        guard image != nil,let raw=try? JSONSerialization.jsonObject(with:jsonData) as? Obj,
                              (answer.action=="answer" && Set(raw.keys)==["action","reply"]) ||
                              (answer.action=="none" && Set(raw.keys)==["action"]) else {
                            throw Problem("已忽略非描述性看屏结果")
                        }
                    } else if agent=="ax-preview" {
                        // Check the raw response before generic click decoding can
                        // filter bad IDs or normalize a more complex action.
                        guard preview,image==nil,answer.action=="click",let clicks=answer.clicks,
                              clicks.count==1,points.indices.contains(clicks[0]),
                              let raw=try? JSONSerialization.jsonObject(with:jsonData) as? Obj,
                              Set(raw.keys)==["action","clicks"] else {throw Problem("首击预判需要重新判断")}
                    } else if afterAction != nil || afterControl != nil {
                        // A speculative result must survive decoding without dropping
                        // invalid IDs, coordinates or any part of a compound action.
                        let plain = answer.coords==nil && answer.x==nil && answer.y==nil &&
                            answer.right != true && answer.double != true && answer.triple != true &&
                            (answer.clickCount ?? 1)==1 && (answer.clicksCount ?? 1)==1 &&
                            (answer.modifiers ?? []).isEmpty && answer.submit != true && answer.clear != true
                        let clicks=answer.clicks ?? []
                        let click=answer.action=="click" && (1...4).contains(clicks.count) &&
                            clicks.allSatisfy{points.indices.contains($0)} && answer.text==nil
                        let type=answer.action=="type" && afterControl != nil && answer.id==afterControl && clicks.isEmpty &&
                            (1...120).contains(answer.text?.count ?? 0)
                        let hover=answer.action=="hover" && clicks.isEmpty && answer.text==nil &&
                            answer.id.map{points.indices.contains($0)}==true
                        let scroll=answer.action=="scroll" && clicks.isEmpty && answer.id==nil && answer.text==nil &&
                            ["up","down","left","right"].contains(answer.direction ?? "") && (1...4).contains(answer.amount ?? 4)
                        guard plain && (click || type || hover || scroll) else {throw Problem("后续操作需要重新判断")}
                    }
                    let timing = try? JSONDecoder().decode(Timing.self, from: jsonData)
                    let seconds = timing.map { answer.action == "answer" && $0.seconds == 0 ? 0 : min(180, max(2, $0.seconds)) }
                    struct Verification: Decodable {let verified: Bool}
                    let verified = answer.action == "answer" && image != nil && !progress.isEmpty &&
                        (try? JSONDecoder().decode(Verification.self, from:jsonData))?.verified == true
                    func finish(_ decision: Decision) {
                        releaseCall(recordTurn: true)
                        continuation.resume(returning: (decision, seconds, answer.answered == true, verified))
                    }
                    switch desktop ? answer.action : "click" {
                    case "answer":
                        guard let msg = answer.reply?.trimmingCharacters(in: .whitespacesAndNewlines),
                              !msg.isEmpty else { throw Problem("未收到有效回答") }
                        let finalMsg = msg.count > Self.maxAnswerChars ? (String(msg.prefix(Self.maxAnswerChars - 1)) + "…") : msg
                        if answer.watch == true, !preview, outcomeWatch == nil, agent == "desktop-guide", seconds != 0 {
                            onWatch?(WatchSpec.clamped(seconds: answer.watchSeconds, goal: answer.watchGoal))
                        }
                        finish(.answer(finalMsg))
                    case "search":
                        guard let q = answer.query?.trimmingCharacters(in: .whitespacesAndNewlines),
                              WebSearch.url(q) != nil else { throw Problem("搜索词无效") }
                        if !task.localizedCaseInsensitiveContains(q) {
                            guard image == nil, let topic = answer.topic, topic.filter({ $0.isLetter }).count >= 2,
                                  task.localizedCaseInsensitiveContains(topic),
                                  q.localizedCaseInsensitiveContains(topic) || q.allSatisfy({ $0.isASCII }),
                                  q.count <= 64, q.allSatisfy({ $0.isLetter || $0 == " " || $0 == "-" || $0 == "+" || topic.contains($0) }) else {
                                throw Problem("无法核对搜索主题，你想查什么？")
                            }
                        }
                        let label = answer.label?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                        let valid = (1...40).contains(label.count) && !label.contains("\n") &&
                            (label == q || label.unicodeScalars.contains { (0x4e00...0x9fff).contains($0.value) })
                        finish(.search(q, label: valid ? label : (task.localizedCaseInsensitiveContains(q) ? q : answer.topic ?? "相关资料")))
                    case "open":
                        guard let name = answer.app, (1...80).contains(name.count), !name.contains("/") else {
                            throw Problem("应用名无效")
                        }
                        finish(.open(name, followUp: answer.followUp == true))
                    case "click":
                        let validIDs = (answer.clicks ?? []).filter { points.indices.contains($0) }
                        var xyList = [(Int, Int)]()
                        if let rawCoords = answer.coords {
                            for pair in rawCoords where pair.count == 2 && (0...1000).contains(pair[0]) && (0...1000).contains(pair[1]) {
                                xyList.append((pair[0], pair[1]))
                            }
                        }
                        if xyList.isEmpty, let x = answer.x, let y = answer.y, (0...1000).contains(x), (0...1000).contains(y) {
                            xyList.append((x, y))
                        }
                        guard !validIDs.isEmpty || !xyList.isEmpty else { throw Problem("未找到可点击目标") }
                        let cappedIDs = Array(validIDs.prefix(8))
                        let cappedXY = Array(xyList.prefix(4))
                        let resolvedClickCount: Int = {
                            if answer.triple == true { return 3 }
                            if let explicit = answer.clicksCount ?? answer.clickCount {
                                return max(1, min(3, explicit))
                            }
                            return answer.double == true ? 2 : 1
                        }()
                        let cleanedModifiers = (answer.modifiers ?? [])
                            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                            .filter { !$0.isEmpty }
                        finish(.click(
                            ids: cappedIDs,
                            coords: cappedXY,
                            right: answer.right == true,
                            clickCount: resolvedClickCount,
                            modifiers: cleanedModifiers,
                            label: answer.label
                        ))
                    case "hover":
                        let validID = answer.id.flatMap { points.indices.contains($0) ? $0 : nil }
                        let vx = answer.x.flatMap { (0...1000).contains($0) ? $0 : nil }
                        let vy = answer.y.flatMap { (0...1000).contains($0) ? $0 : nil }
                        guard validID != nil || (vx != nil && vy != nil) else { throw Problem("未找到悬停目标") }
                        finish(.hover(id: validID, x: vx, y: vy, label: answer.label))
                    case "type":
                        let content = answer.text ?? ""
                        guard !content.isEmpty || answer.submit == true || answer.clear == true else {
                            throw Problem("输入内容为空")
                        }
                        let validID = answer.id.flatMap { points.indices.contains($0) ? $0 : nil }
                        let vx = answer.x.flatMap { (0...1000).contains($0) ? $0 : nil }
                        let vy = answer.y.flatMap { (0...1000).contains($0) ? $0 : nil }
                        finish(.type(text: String(content.prefix(Self.maxTypeChars)), id: validID, x: vx, y: vy, clear: answer.clear == true, submit: answer.submit == true, label: answer.label))
                    case "hotkey":
                        guard let keys = answer.keys?.trimmingCharacters(in: .whitespacesAndNewlines),
                              (1...40).contains(keys.count) else { throw Problem("快捷键无效") }
                        finish(.hotkey(keys: keys, label: answer.label))
                    case "menubar":
                        let segments = (answer.path ?? [])
                            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                            .filter { !$0.isEmpty }
                        guard !segments.isEmpty, segments.count <= 6 else { throw Problem("菜单路径无效") }
                        finish(.menubar(path: segments))
                    case "scroll":
                        let dir = (answer.direction ?? "down").lowercased()
                        guard ["up", "down", "left", "right"].contains(dir) else { throw Problem("滚动方向无效") }
                        let amt = max(1, min(12, answer.amount ?? 4))
                        let vx = answer.x.flatMap { (0...1000).contains($0) ? $0 : nil }
                        let vy = answer.y.flatMap { (0...1000).contains($0) ? $0 : nil }
                        finish(.scroll(direction: dir, amount: amt, x: vx, y: vy))
                    case "drag":
                        guard let fx = answer.fromX, let fy = answer.fromY, let tx = answer.toX, let ty = answer.toY,
                              (0...1000).contains(fx), (0...1000).contains(fy),
                              (0...1000).contains(tx), (0...1000).contains(ty) else {
                            throw Problem("拖拽坐标无效")
                        }
                        finish(.drag(fromX: fx, fromY: fy, toX: tx, toY: ty, label: answer.label))
                    case "zoom":
                        guard let x = answer.x, let y = answer.y, (0...1000).contains(x), (0...1000).contains(y) else {
                            throw Problem("放大区域坐标无效")
                        }
                        let span = min(600, max(120, answer.span ?? 260))
                        finish(.zoom(x: x, y: y, span: span, label: answer.label))
                    case "annotate":
                        let validBoxes = (answer.boxes ?? []).filter { (0...1000).contains($0.x) && (0...1000).contains($0.y) }
                        guard !validBoxes.isEmpty else { throw Problem("未提供标注区域") }
                        finish(.annotate(items: Array(validBoxes.prefix(4)), reply: answer.reply))
                    case "teach":
                        let isDone = answer.done == true
                        let validBoxes = (answer.boxes ?? []).filter { (0...1000).contains($0.x) && (0...1000).contains($0.y) }
                        let instr = (answer.instruction ?? answer.reply ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                        guard isDone || (!validBoxes.isEmpty && !instr.isEmpty) else {
                            throw Problem("教学指引信息不完整")
                        }
                        let finalInstr = instr.isEmpty ? "所有步骤都已完成！" : String(instr.prefix(240))
                        finish(.teach(items: Array(validBoxes.prefix(4)), instruction: finalInstr, done: isDone))
                    case "undo":
                        finish(.undo)
                    case "remember":
                        let k = (answer.key ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                        let v = (answer.value ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !k.isEmpty, !v.isEmpty else { throw Problem("记忆内容不完整") }
                        finish(.remember(key: String(k.prefix(40)), value: String(v.prefix(120))))
                    case "forget":
                        let q = (answer.query ?? answer.key ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !q.isEmpty else { throw Problem("请说明要忘记的内容") }
                        finish(.forget(query: String(q.prefix(60))))
                    case "wait":
                        let secs = min(4.0, max(0.4, timing?.seconds ?? 1.2))
                        finish(.wait(secs))
                    case "cursor":
                        guard image == nil, let visible = answer.visible else { throw Problem("未更改助手光标") }
                        finish(.cursor(visible))
                    case "mode":
                        guard let raw = answer.mode?.lowercased(), let target = InputMode(rawValue: raw) else {
                            throw Problem("未识别的目标输入模式")
                        }
                        finish(.mode(target))
                    case "dismiss":
                        finish(.dismiss)
                    case "screen":
                        finish(.screen(full: answer.full == true))
                    case "none":
                        finish(.ignore)
                    default:
                        throw Problem("He 没有选出可验证的操作")
                    }
                } catch {
                    if error is CancellationError, self.currentPendingDrainID() != nil, !self.isClosed() {
                        try? self.drainStaleTurn(maxWait: 0.45, cancelToken: nil, allowSessionReset: false)
                    }
                    releaseCall(recordTurn: completedPromptTurn && !(error is CancellationError))
                    continuation.resume(throwing: error)
                }
                }
                queue.async(execute: work)
            }
        } onCancel: {
            self.cancelTurn(ifActive: call)
        }
    }

    /// Read-only post-action visual check. Ignores any non-answer decisions so it can never trigger input.
    func checkOutcomeWatch(
        goal: String,
        image: Data,
        mimeType: String,
        appName: String,
        windowTitle: String,
        elapsedSec: Int,
        changedRegionNote: String? = nil
    ) async throws -> OutcomeWatchVerdict {
        var ctx = "目标应用：\(appName)\(windowTitle.isEmpty ? "" : "（\(windowTitle)）")；已过 \(max(0, elapsedSec)) 秒"
        if let changedRegionNote, !changedRegionNote.isEmpty {
            ctx += "；\(changedRegionNote)"
        }
        let outcome = try await timedDecision(
            "只读复核刚才的操作结果，仅返回 [OK] / [PENDING] / [ISSUE] 状态",
            image: image,
            mimeType: mimeType,
            points: [],
            controls: [],
            context: ctx,
            outcomeWatch: goal
        )
        guard case .answer(let text) = outcome.decision else { return .pending }
        return OutcomeWatchPolicy.parseVerdict(text)
    }
}
